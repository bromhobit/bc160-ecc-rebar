// SPDX-License-Identifier: GPL-2.0
/*
 * bc160_rebar - Early initramfs PCIe Resizable BAR quirk for AMD Navi 12
 * (1002:7360, subsystem 1002:0a34) VBIOS images such as 113-D3050100-06G
 * that advertise only 0x700 (256M/512M/1G) in PCI_REBAR_CAP even though
 * the silicon accepts BAR_SIZE=13 (8 GiB) in PCI_REBAR_CTRL.
 *
 * Loaded strictly before amdgpu via modprobe softdep in initramfs.
 * Never returns an error from module init so amdgpu is never blocked.
 */

#include <linux/bitfield.h>
#include <linux/init.h>
#include <linux/ioport.h>
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/sizes.h>

#define BC160_VENDOR_ID		PCI_VENDOR_ID_ATI
#define BC160_DEVICE_ID		0x7360
#define BC160_SUBSYS_VENDOR	0x1002
#define BC160_SUBSYS_DEVICE	0x0a34

#define BC160_BROKEN_CAP_MASK	0x700U
#define BC160_TARGET_BAR_SIZE	13U	/* 1 << (13 + 20) = 8 GiB */
#define BC160_TARGET_BYTES	((resource_size_t)SZ_8G)
#define BC160_MAX_REBAR_BARS	6U
#define BC160_MAX_BRIDGE_DEPTH	16

static void bc160_setup_bridge_mmio_pref(struct pci_dev *bridge)
{
	struct resource *res;
	struct pci_bus_region region;
	u32 l, bu, lu;

	/*
	 * Clear upper 32 bits of limit first so the window is temporarily
	 * disabled while base/limit registers are updated (mirrors mainline
	 * pci_setup_bridge_mmio_pref() in drivers/pci/setup-bus.c).
	 */
	pci_write_config_dword(bridge, PCI_PREF_LIMIT_UPPER32, 0);

	bu = 0;
	lu = 0;
	res = &bridge->resource[PCI_BRIDGE_PREF_MEM_WINDOW];
	pcibios_resource_to_bus(bridge->bus, &region, res);
	if (res->parent && (res->flags & IORESOURCE_PREFETCH)) {
		l = (region.start >> 16) & 0xfff0;
		l |= region.end & 0xfff00000;
		if (res->flags & IORESOURCE_MEM_64) {
			bu = upper_32_bits(region.start);
			lu = upper_32_bits(region.end);
		}
		pci_info(bridge, "bc160_rebar: bridge pref window %pR\n", res);
	} else {
		l = 0x0000fff0;
	}

	pci_write_config_dword(bridge, PCI_PREF_MEMORY_BASE, l);
	pci_write_config_dword(bridge, PCI_PREF_BASE_UPPER32, bu);
	pci_write_config_dword(bridge, PCI_PREF_LIMIT_UPPER32, lu);
}

static int bc160_find_bar0_rebar_pos(struct pci_dev *pdev)
{
	unsigned int pos, nbars, i;
	u32 ctrl;

	pos = pci_find_ext_capability(pdev, PCI_EXT_CAP_ID_REBAR);
	if (!pos)
		return -ENODEV;

	if (pci_read_config_dword(pdev, pos + PCI_REBAR_CTRL, &ctrl))
		return -EIO;

	nbars = FIELD_GET(PCI_REBAR_CTRL_NBAR_MASK, ctrl);
	if (!nbars || nbars > BC160_MAX_REBAR_BARS)
		return -EINVAL;

	for (i = 0; i < nbars; i++, pos += 8) {
		if (pci_read_config_dword(pdev, pos + PCI_REBAR_CTRL, &ctrl))
			return -EIO;
		if ((ctrl & PCI_REBAR_CTRL_BAR_IDX) == 0)
			return (int)pos;
	}

	return -ENOENT;
}

static bool bc160_root_has_above_4g(struct pci_dev *pdev)
{
	struct pci_bus *root = pdev->bus;
	struct resource *res;

	while (root->parent)
		root = root->parent;

	pci_bus_for_each_resource(root, res) {
		if (!res)
			continue;
		if ((res->flags & IORESOURCE_MEM) &&
		    res->start >= 0x100000000ULL &&
		    resource_size(res) >= BC160_TARGET_BYTES)
			return true;
	}

	return false;
}

static void bc160_resize_device(struct pci_dev *pdev)
{
	struct resource *res0 = &pdev->resource[0];
	struct pci_dev *bridges[BC160_MAX_BRIDGE_DEPTH];
	bool bar_released[PCI_BRIDGE_RESOURCES] = {};
	bool bridge_released[BC160_MAX_BRIDGE_DEPTH] = {};
	struct pci_bus *bus, *assign_bus;
	resource_size_t orig_bar0_size;
	u32 cap_reg, cap, orig_ctrl, new_ctrl, rb_ctrl;
	u16 orig_cmd;
	int bar0_pos, n_bridges = 0, i, k;
	bool ok = true;

	if (pdev->subsystem_vendor != BC160_SUBSYS_VENDOR ||
	    pdev->subsystem_device != BC160_SUBSYS_DEVICE)
		return;

	if (pdev->driver) {
		pci_info(pdev, "bc160_rebar: already bound to %s, skipping\n",
			 pdev->driver->name);
		return;
	}

	if ((res0->flags & (IORESOURCE_MEM | IORESOURCE_MEM_64 | IORESOURCE_PREFETCH)) !=
	    (IORESOURCE_MEM | IORESOURCE_MEM_64 | IORESOURCE_PREFETCH)) {
		pci_info(pdev, "bc160_rebar: BAR0 is not 64-bit prefetchable MMIO, skipping\n");
		return;
	}

	orig_bar0_size = resource_size(res0);
	if (orig_bar0_size >= BC160_TARGET_BYTES) {
		pci_info(pdev, "bc160_rebar: BAR0 already %llu MiB, skipping\n",
			 (unsigned long long)(orig_bar0_size >> 20));
		return;
	}

	bar0_pos = bc160_find_bar0_rebar_pos(pdev);
	if (bar0_pos < 0) {
		pci_info(pdev, "bc160_rebar: BAR0 ReBAR capability not found (%d)\n",
			 bar0_pos);
		return;
	}

	if (pci_read_config_dword(pdev, bar0_pos + PCI_REBAR_CAP, &cap_reg))
		return;

	cap = FIELD_GET(PCI_REBAR_CAP_SIZES, cap_reg);
	if (cap != BC160_BROKEN_CAP_MASK) {
		pci_info(pdev, "bc160_rebar: BAR0 CAP mask 0x%x != 0x%x, skipping\n",
			 cap, BC160_BROKEN_CAP_MASK);
		return;
	}

	if (!bc160_root_has_above_4g(pdev)) {
		pci_info(pdev, "bc160_rebar: no 64-bit root window >= 8 GiB above 4G, skipping\n");
		return;
	}

	if (pci_read_config_word(pdev, PCI_COMMAND, &orig_cmd) ||
	    pci_read_config_dword(pdev, bar0_pos + PCI_REBAR_CTRL, &orig_ctrl))
		return;

	/* Disable memory decoding and bus mastering while resizing BAR0 */
	pci_write_config_word(pdev, PCI_COMMAND,
			      orig_cmd & ~(PCI_COMMAND_MEMORY | PCI_COMMAND_MASTER));

	new_ctrl = (orig_ctrl & ~PCI_REBAR_CTRL_BAR_SIZE) |
		   FIELD_PREP(PCI_REBAR_CTRL_BAR_SIZE, BC160_TARGET_BAR_SIZE);
	pci_write_config_dword(pdev, bar0_pos + PCI_REBAR_CTRL, new_ctrl);
	pci_read_config_dword(pdev, bar0_pos + PCI_REBAR_CTRL, &rb_ctrl);

	if (FIELD_GET(PCI_REBAR_CTRL_BAR_SIZE, rb_ctrl) != BC160_TARGET_BAR_SIZE) {
		pci_warn(pdev, "bc160_rebar: hardware rejected BAR_SIZE=%u (readback=%lu)\n",
			 BC160_TARGET_BAR_SIZE,
			 (unsigned long)FIELD_GET(PCI_REBAR_CTRL_BAR_SIZE, rb_ctrl));
		pci_write_config_dword(pdev, bar0_pos + PCI_REBAR_CTRL, orig_ctrl);
		pci_write_config_word(pdev, PCI_COMMAND, orig_cmd);
		return;
	}

	/* Release prefetchable BARs on the GPU (BAR0/BAR2), leaving BAR4/BAR5/ROM intact */
	for (i = 0; i < PCI_BRIDGE_RESOURCES; i++) {
		struct resource *r = &pdev->resource[i];

		if (r->parent && (r->flags & IORESOURCE_MEM) &&
		    (r->flags & IORESOURCE_PREFETCH)) {
			if (pci_release_resource(pdev, i)) {
				pci_warn(pdev, "bc160_rebar: failed to release BAR%d\n", i);
				ok = false;
				break;
			}
			bar_released[i] = true;
		}
	}

	assign_bus = pdev->bus;

	if (!ok)
		goto rollback;

	res0->start = 0;
	res0->end = BC160_TARGET_BYTES - 1;
	res0->flags |= IORESOURCE_UNSET;

	/* Release empty ancestor bridge prefetchable windows up to root bus */
	bus = pdev->bus;
	while (!pci_is_root_bus(bus)) {
		struct pci_dev *bridge = bus->self;
		struct resource *b_res;

		if (!bridge || n_bridges >= BC160_MAX_BRIDGE_DEPTH) {
			pci_warn(pdev, "bc160_rebar: unexpected bridge hierarchy\n");
			ok = false;
			break;
		}

		b_res = &bridge->resource[PCI_BRIDGE_PREF_MEM_WINDOW];
		if (b_res->child) {
			pci_warn(bridge, "bc160_rebar: pref window %pR still has children, aborting resize\n",
				 b_res);
			ok = false;
			break;
		}

		bridges[n_bridges] = bridge;
		if (b_res->parent) {
			if (pci_release_resource(bridge, PCI_BRIDGE_PREF_MEM_WINDOW)) {
				pci_warn(bridge, "bc160_rebar: failed to release pref window\n");
				ok = false;
				break;
			}
			bridge_released[n_bridges] = true;
		}
		n_bridges++;
		assign_bus = bridge->bus;
		bus = bus->parent;
	}

	if (!ok)
		goto rollback;

	pci_assign_unassigned_bus_resources(assign_bus);

	if (!res0->parent || resource_size(res0) != BC160_TARGET_BYTES)
		ok = false;

	for (i = 0; i < PCI_BRIDGE_RESOURCES && ok; i++) {
		if (bar_released[i] && !pdev->resource[i].parent)
			ok = false;
	}

	for (k = 0; k < n_bridges && ok; k++) {
		if (bridge_released[k] &&
		    !bridges[k]->resource[PCI_BRIDGE_PREF_MEM_WINDOW].parent)
			ok = false;
	}

	if (!ok)
		goto rollback;

	/* Reprogram ancestor bridge prefetchable windows top-down */
	for (k = n_bridges - 1; k >= 0; k--)
		bc160_setup_bridge_mmio_pref(bridges[k]);

	pci_write_config_word(pdev, PCI_COMMAND, orig_cmd);
	pci_info(pdev, "bc160_rebar: BAR0 resized %llu MiB -> %llu MiB (%pR)\n",
		 (unsigned long long)(orig_bar0_size >> 20),
		 (unsigned long long)(resource_size(res0) >> 20),
		 res0);
	return;

rollback:
	pci_warn(pdev, "bc160_rebar: 8 GiB resize failed, restoring %llu MiB BAR0\n",
		 (unsigned long long)(orig_bar0_size >> 20));

	/* Restore BAR_SIZE before re-assigning the smaller original window */
	pci_write_config_dword(pdev, bar0_pos + PCI_REBAR_CTRL, orig_ctrl);

	for (i = 0; i < PCI_BRIDGE_RESOURCES; i++) {
		if (bar_released[i] && pdev->resource[i].parent)
			pci_release_resource(pdev, i);
	}
	for (k = 0; k < n_bridges; k++) {
		if (bridge_released[k] &&
		    bridges[k]->resource[PCI_BRIDGE_PREF_MEM_WINDOW].parent)
			pci_release_resource(bridges[k], PCI_BRIDGE_PREF_MEM_WINDOW);
	}

	res0->start = 0;
	res0->end = orig_bar0_size - 1;
	res0->flags |= IORESOURCE_UNSET;

	pci_assign_unassigned_bus_resources(assign_bus);

	for (k = n_bridges - 1; k >= 0; k--)
		bc160_setup_bridge_mmio_pref(bridges[k]);

	pci_write_config_word(pdev, PCI_COMMAND, orig_cmd);
}

static int __init bc160_rebar_init(void)
{
	struct pci_dev *pdev = NULL;

	pci_lock_rescan_remove();
	while ((pdev = pci_get_device(BC160_VENDOR_ID, BC160_DEVICE_ID, pdev)) != NULL)
		bc160_resize_device(pdev);
	pci_unlock_rescan_remove();

	return 0;
}

static void __exit bc160_rebar_exit(void)
{
}

module_init(bc160_rebar_init);
module_exit(bc160_rebar_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("bromhobit");
MODULE_DESCRIPTION("BC-160 / Navi 12 (1002:7360) 8 GiB Resizable BAR initramfs quirk");
MODULE_VERSION("1.0");
