# bc160-ecc-rebar

Enable **hardware HBM2 ECC** and **full 8 GiB Resizable BAR (`BAR=8192M`)** simultaneously on the **AMD BC-160** (Navi 12, PCI `1002:7360`, subsystem `1002:0a34`, 8 GB SK Hynix HBM2) under Linux — **without an external SPI programmer and without rebuilding the kernel**.

> **Disclaimer:** This repository contains **no proprietary AMD VBIOS ROMs and no `amdvbflash` binaries**. VBIOS flashing carries a risk of bricking your GPU — always dump and verify a full backup of your original SPI flash (e.g. `P25Q80H`, 1 MiB) before flashing anything. Use at your own risk.

## Why This Is Needed

1. **Stock BC-160 VBIOS (`113-D3050301-X00` / `X04`)** enables 8 GiB ReBAR, but disables HBM2 ECC (`umc_config=0x04`, `umc_config1=0x00000000`, `firmware_capability=0x00000000`).
2. **Official AMD-signed Navi 12 VBIOS `113-D3050100-06G`** (`017.003.000.007.013654`, `02/26/20`, 512 KiB) enables hardware HBM2 ECC (`umc_config=0x06`) and SRAM ECC (`0x00000204`), passes RSASSA-PSS-SHA256 verification, and boots cleanly on BC-160 hardware — **but** advertises a broken `PCI_REBAR_CAP` mask (`0x700`: 256M / 512M / 1G only), capping Linux `amdgpu` to `BAR=1024M`.
3. Just like the Sapphire RX 5600 XT Pulse (`0x731f`) quirk in mainline Linux `drivers/pci/rebar.c`, the Navi 12 silicon actually **accepts `BAR_SIZE=13` (8192 MiB)** in `PCI_REBAR_CTRL` (`probe_BAR0 = 0xfffffffe_0000000c`).
4. `bc160_rebar` is a small GPL-2.0 **DKMS kernel module** loaded in initramfs strictly before `amdgpu` (`softdep amdgpu pre: bc160_rebar`) that unlocks the 8 GiB BAR0 window without modifying or rebuilding your kernel.

## VBIOS Comparison

| Configuration | VBIOS P/N | PCI Rev | HBM2 ECC | ReBAR (BAR0) | Notes |
| --- | --- | --- | --- | --- | --- |
| Stock BC-160 | `113-D3050301-X00` (`07/27/21`) | `0xc7` | OFF | 8192 MiB | Default mining ROM |
| Alternate BC-160 dump | `113-D3050301-X04` (`07/11/21`) | — | OFF | 8192 MiB | Internally a BC-160 ROM (`umc_config=0x04`) |
| Official signed ECC ROM | `113-D3050100-06G` (`02/26/20`) | `0xc3` | **ON** | 1024 MiB | Broken `PCI_REBAR_CAP=0x700` |
| **This solution** | `113-D3050100-06G` + `bc160_rebar` | `0xc3` | **ON** | **8192 MiB** | Full HBM2 ECC + 8 GiB ReBAR |

## Hardware-Verified ECC Proof (Register Level)

Linux `amdgpu` does not expose `ras/features` in sysfs on Navi 12, so ECC status is verified directly against Navi 12 hardware registers via `umr`:

| Register | DWORD | Stock (`113-D3050301-X00`) | With `113-D3050100-06G` | Meaning |
| --- | --- | --- | --- | --- |
| `0x59a04` | `0x16681` | `0x00000404` (`bit31=0`) | `0x00000404` (`bit31=0`) | SMUIO ECC gate open (allows ECC) |
| `0x50124` | `0x14049` | `0x00009011` (`bit11=0`) | **`0x00009811`** (**`bit11=1`**) | GPUINIT UMC ECC enable bit set |
| `0x1c850` | `0x7214` | `0x3bce0e08` (`bits[2:1]=0b00`) | **`0x3bce0e0e`** (**`bits[2:1]=0b11`**) | DF channel 0 ECC enabled |

> Note: `0x50c18` (`0x14306`), `0x5014c` (`0x14053`), and `0x5413c` (`0x1504f`) return `0xffffffff` when read over host BAR5 on Navi 12.

Verified post-reboot kernel output with `bc160_rebar` active:

```text
pcieport 0000:00:01.1: bc160_rebar: bridge pref window [mem 0x5f0000000-0x7ffffffff 64bit pref]
pcieport 0000:01:00.0: bc160_rebar: bridge pref window [mem 0x5f0000000-0x7ffffffff 64bit pref]
pcieport 0000:02:00.0: bc160_rebar: bridge pref window [mem 0x5f0000000-0x7ffffffff 64bit pref]
pci 0000:03:00.0: bc160_rebar: BAR0 resized 1024 MiB -> 8192 MiB ([mem 0x600000000-0x7ffffffff 64bit pref])
amdgpu 0000:03:00.0: [drm] Detected VRAM RAM=8176M, BAR=8192M
```

Sysfs confirms:

- `mem_info_vram_total`: `8573157376`
- `mem_info_vis_vram_total`: `8573157376`
- `vbios_version`: `113-D3050100-06G`

## How `bc160_rebar` Works

- Matches only PCI `1002:7360` with subsystem `1002:0a34`, and only when unbound (`!pdev->driver`).
- Acts only if `BAR0` is 64-bit prefetchable MMIO, currently `< 8 GiB`, and advertises exactly the broken `PCI_REBAR_CAP == 0x700` mask.
- Verifies that an ancestor root bus window >= 8 GiB exists above 4 GiB (`res->start >= 0x100000000ULL && (res->flags & IORESOURCE_MEM)` — intentionally does not require `IORESOURCE_MEM_64`, because x86 ACPI root windows often omit that flag).
- Temporarily disables `PCI_COMMAND_MEMORY | PCI_COMMAND_MASTER`, writes `BAR_SIZE=13` (8 GiB) to `PCI_REBAR_CTRL`, verifies readback, releases empty ancestor bridge prefetchable windows, calls `pci_assign_unassigned_bus_resources()`, and reprograms bridge windows top-down (mirroring `pci_setup_bridge_mmio_pref()`).
- Rolls back cleanly on any failure and **always returns `0`** from `module_init`, so `amdgpu` is never blocked from loading.
- Tested on GCC and Clang/LLD (`LLVM=1`) kernels (`6.18`, `7.2`, `7.3`) with `-Wall -Werror` and zero warnings.

## Repository Layout

- `dkms/` — `bc160_rebar.c`, `Makefile`, `dkms.conf`
- `install.sh` / `uninstall.sh` — DKMS + `modprobe` softdep + initramfs installer/uninstaller (`mkinitcpio`, `dracut`, `update-initramfs`)
- `patches/linux-pci-rebar-navi12.patch` — alternative mainline kernel patch for `drivers/pci/rebar.c`
- `scripts/verify_ecc_rebar.sh` — read-only verifier for ReBAR (`sysfs`/kernel log) and HBM2 ECC (`umr`)
- `scripts/probe_rebar_8g.sh` — non-persistent hardware probe confirming `BAR_SIZE=13` acceptance
- `scripts/ecc_vbios_tool.py` — offline ROM header, ECC flag, and PSP directory inspector/patcher

## Quick Start

### 1. Flash the Official Signed ECC VBIOS (Obtained Separately)

Obtain the official AMD-signed `113-D3050100-06G` VBIOS (`524288` bytes, `017.003.000.007.013654`, `02/26/20`, SHA-256 `9e5370538c58f9128899c1961fe8b9b882466a913f7301671a8c9245019da9ca`) separately and verify it offline:

1. Dump and keep a verified full 1 MiB backup of your original SPI flash (`P25Q80H`).
2. Inspect the ROM offline with `./scripts/ecc_vbios_tool.py inspect <path.rom>`.
3. Verify the RSA signature reports `PASS` in your AMD flash tool before flashing.
4. Flash the 512 KiB image, read back and verify its SHA-256, then perform a **full cold power-off** (`sudo poweroff`, wait 10–15 seconds, power back on) so PSP and `GPUINIT` re-initialize from SPI flash.

> If you use tools such as custom LACT builds or helper scripts that hardcode `113-D3050301-X00`, update their VBIOS allowlist to also include `113-D3050100-06G`.

### 2. Install the 8 GiB ReBAR DKMS Quirk

Prerequisites: `dkms`, kernel headers matching your installed kernel(s), and Above 4G Decoding enabled in motherboard UEFI.

```bash
sudo ./install.sh
sudo reboot
```

`install.sh` automatically:
- installs sources to `/usr/src/bc160-rebar-1.0/`,
- builds and installs via DKMS for every kernel with `/lib/modules/*/build`,
- adds `softdep amdgpu pre: bc160_rebar` in `/etc/modprobe.d/90-bc160-rebar.conf`,
- adds `bc160_rebar` to initramfs (`mkinitcpio`, `dracut`, or `update-initramfs`) and rebuilds it.

### 3. Verify ECC and 8 GiB ReBAR

```bash
sudo ./scripts/verify_ecc_rebar.sh
```

You can also pass an explicit PCI address (e.g. `sudo ./scripts/verify_ecc_rebar.sh 0000:03:00.0`). Install [`umr`](https://gitlab.freedesktop.org/tomstdenis/umr) to enable the direct register-level ECC check (`0x59a04`, `0x50124`, `0x1c850`).

### 4. Uninstall

```bash
sudo ./uninstall.sh
sudo reboot
```

## Optional: Hardware Probe & Offline ROM Tool

### ReBAR Hardware Probe

To test non-persistently whether a Navi 12 card (`1002:7360`, `1002:0a34`) accepts `BAR_SIZE=13`:

```bash
sudo ./scripts/probe_rebar_8g.sh
```

Note: on systems where a Wayland/X11 compositor holds DRM handles to the BC-160, hot-rebinding `amdgpu` after the probe may fail with `-EEXIST` even though hardware registers are restored cleanly — a normal reboot brings `amdgpu` back up.

### Offline VBIOS Inspector

```bash
./scripts/ecc_vbios_tool.py inspect path/to/vbios.rom
```

> **About `patch`:** `ecc_vbios_tool.py patch` can flip `umc_config` / `umc_config1` / `firmware_capability` and update the legacy 8-bit checksum in a copy of a ROM. However, modifying any byte inside PSP directory `type 4` invalidates the RSASSA-PSS-SHA256 (`type 5`) signature. `amdvbflash` 4.71+ rejects unsigned ROMs, and it is unverified whether Navi 12 PSP accepts an unsigned VBIOS even if written with an external 3.3V SPI programmer.

## Alternative: Kernel Patch

If you already compile your own Linux kernel, you can apply [`patches/linux-pci-rebar-navi12.patch`](patches/linux-pci-rebar-navi12.patch) instead of using DKMS. It adds `0x7360` alongside the existing Sapphire RX 5600 XT (`0x731f`) entry in `drivers/pci/rebar.c`.

## License

GPL-2.0-only — see [`LICENSE`](LICENSE).
