# bc160-ecc-rebar

Enable **hardware HBM2 ECC**, **full 8 GiB Resizable BAR (`BAR=8192M`)**, **full PowerPlay / voltage / frequency unlocks**, and **clean SMU idle & telemetry fixes** on the **AMD BC-160** (Navi 12, PCI `1002:7360`, subsystem `1002:0a34`, 8 GB SK Hynix HBM2) under Linux — **without an external SPI programmer and without rebuilding the kernel**.

> **Disclaimer:** This repository contains **no proprietary AMD VBIOS ROMs, no binary PowerPlay tables, and no `amdvbflash` binaries**. Flashing VBIOS or lifting voltage/power/current ceilings carries a risk of permanent hardware damage. Always keep a verified full SPI backup (e.g. `P25Q80H`, 1 MiB) and monitor `junction`, `mem`, and `vrgfx` temperatures. Use at your own risk.

## Why This Is Needed

1. **Stock BC-160 VBIOS (`113-D3050301-X00` / `X04`)** enables 8 GiB ReBAR, but disables HBM2 ECC (`umc_config=0x04`, `umc_config1=0x00000000`, `firmware_capability=0x00000000`).
2. **Official AMD-signed Navi 12 VBIOS `113-D3050100-06G`** (`017.003.000.007.013654`, `02/26/20`, 512 KiB) enables hardware HBM2 ECC (`umc_config=0x06`) and SRAM ECC (`0x00000204`), passes RSASSA-PSS-SHA256 verification, and boots cleanly on BC-160 hardware — **but**:
   - advertises a broken `PCI_REBAR_CAP` mask (`0x700`: 256M / 512M / 1G only), capping Linux `amdgpu` to `BAR=1024M`;
   - ships with OverDrive capability flags zeroed (`overdrive_table.cap = [0..0]`), `OD UCLK max = 950 MHz`, `MaxVoltageGfx = 1100 mV`, `PPT = 175 W`, `TDC_GFX = 150 A`;
   - enables `DS_SOCCLK` / `DS_DCEFCLK` in SMU, which causes `gpu_busy_percent = 99%` (~40 W idle) and stale `TDC_GFX = 150 A` when paired with custom PowerPlay tables.
3. Just like the Sapphire RX 5600 XT Pulse (`0x731f`) quirk in mainline Linux `drivers/pci/rebar.c`, the Navi 12 silicon actually **accepts `BAR_SIZE=13` (8192 MiB)** in `PCI_REBAR_CTRL` (`probe_BAR0 = 0xfffffffe_0000000c`).
4. `bc160_rebar` is a small GPL-2.0 **DKMS kernel module** loaded in initramfs strictly before `amdgpu` (`softdep amdgpu pre: bc160_rebar`) that unlocks the 8 GiB BAR0 window without modifying or rebuilding your kernel.

## VBIOS Comparison

| Configuration | VBIOS P/N | PCI Rev | HBM2 ECC | ReBAR (BAR0) | Notes |
| --- | --- | --- | --- | --- | --- |
| Stock BC-160 | `113-D3050301-X00` (`07/27/21`) | `0xc7` | OFF | 8192 MiB | Default mining ROM |
| Alternate BC-160 dump | `113-D3050301-X04` (`07/11/21`) | — | OFF | 8192 MiB | Internally a BC-160 ROM (`umc_config=0x04`) |
| Official signed ECC ROM | `113-D3050100-06G` (`02/26/20`) | `0xc3` | **ON** | 1024 MiB | Broken `PCI_REBAR_CAP=0x700`, OD caps disabled |
| **This solution** | `113-D3050100-06G` + `bc160_rebar` + fixes | `0xc3` | **ON** | **8192 MiB** | Full HBM2 ECC + 8 GiB ReBAR + unlocked OC + 9–10 W idle |

## Verified Water-Cooled Overclocking Benchmark (`bromhobit`)

Hardware-verified configuration on an AMD BC-160 (Navi 12, 8 GB SK Hynix HBM2, custom water cooling) running Linux with **HBM2 ECC ON** and **8 GiB ReBAR ON** (`113-D3050100-06G`):

| Parameter | Stock (`113-D3050100-06G`) | Verified Water-Cooled Daily / OC (`bromhobit`) | Notes |
| --- | --- | --- | --- |
| **Core Clock (`SCLK`)** | 1650 MHz | **1956 MHz** (`1955 MHz` sustained, OD ceiling `2300 MHz`) | V/F curve P2 `1956 MHz @ 1300 mV` |
| **Core Voltage (`VDDGFX`)** | 1100 mV max | **1300 mV** unlocked (`750–1300 mV` OD range) | `MaxVoltageGfx` + `OD VOLT_P1..P3` unlocked |
| **HBM2 Clock (`MCLK`)** | 1000 MHz (`2.0 Gbps`) | **1300 MHz** locked (`2.6 Gbps`, `665.6 GB/s` bus) | `FreqTableUclk[3]=1300` so `high` locks 1300 MHz |
| **HBM2 Voltage (`MVDD` P3)** | 1200 mV | **1300 mV** (`MemMvddVoltage[3]` @ `0x0434`) | Tested `1330 MHz`: `650.6 GB/s` write / `310.0 GB/s` check @ `51 °C HBM2` / `71 °C Hotspot` (1 bit error at 51 s → dialed back to `1300 MHz` for 0-error stability) |
| **Power / Current (`PPT` / `TDC`)** | 175 W / 150 A | **999 W / 999 A** unlocked | Watch VRM/junction under FurMark; `bc160-smu-fix` required to latch custom `TdcLimitGfx` |
| **HBM2 ECC** | ON | **ON** (`0x50124 bit11=1`, `0x1c850 bits[2:1]=0b11`) | Verified via `umr` |
| **Resizable BAR** | 1024 MiB | **8192 MiB** (`BAR=8192M`) | Via `bc160_rebar` DKMS |
| **Idle Power (`auto` + fixes)** | ~40 W (bugged `99%`) | **9–10 W** (`0%`, `0 MHz`, `6 mV`, `30–31 °C`) | With `bc160-smu-fix` + `disable_lact_clinfo` + iGPU VA-API offload |

> **Silicon lottery & cooling warning:** Do not blindly jump to `1300 mV` VDDGFX / `1300 mV` HBM MVDD / `999 W` on stock blower cooling. Step up voltage by 25 mV at a time and keep `junction < 90–95 °C` and `mem < 80–85 °C`.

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

## PowerPlay Table Unlocks (`scripts/bc160_pptable_tool.py`)

Because `113-D3050100-06G` ships with OverDrive disabled (`overdrive_table.cap = 0`) and strict stock limits (`175 W`, `150 A`, `1100 mV`, `950 MHz` OD UCLK), you can dump your own card's 1674-byte `pp_table` and selectively unlock any limit offline without Windows or MorePowerTool:

### Verified Navi 12 `smu_11_0_powerplay_table` Offsets (1674 bytes, `smc_pptable` at `0x01e2`)

| File Offset | Field | Type / Units | Stock (`06G`) | Unlocked Example | Purpose |
| --- | --- | --- | --- | --- | --- |
| `0x0036` | `power_saving_clock.max[GFX]` | `u32` (MHz) | `1888` | `2300` | Driver max GFX clock |
| `0x004a` | `power_saving_clock.max[UCLK]` | `u32` (MHz) | `1000` | `1300` | Driver max HBM2 clock |
| `0x0076` | `power_saving_clock.min[GFX]` | `u32` (MHz) | `300` | `300` (or `1570`) | Driver min GFX clock |
| `0x00c2..0x00d0` | `overdrive_table.cap[0..14]` | `15 x u8` | all `0` | stock BC-160 mask | Enables `pp_od_clk_voltage` / LACT OC |
| `0x00e2..0x0105` | `overdrive_table.max[0..9]` | `10 x u32` | `SCLK 2300`, `VOLT 1200`, `UCLK 950` | `SCLK 2300`, `VOLT 1300`, `UCLK 2000` | OverDrive slider ceilings (`VOLT_P1/P2/P3` = idx `3, 5, 7`; `UCLKFMAX` = idx `8`) |
| `0x01ee`, `0x01fe` | `SocketPowerLimitAc/Dc[0]` | `u16` (W) | `175` | `210` / `999` | Board PPT limit (`hwmon` `power1_cap` defaults here, ±20% slider) |
| `0x020e`, `0x0212` | `TdcLimitSoc`, `TdcLimitGfx` | `u16` (A) | `13`, `150` | `60` / `999`, `220` / `999` | VRM current (TDC) limits |
| `0x024e`, `0x0250` | `MaxVoltageGfx`, `MaxVoltageSoc` | `u16` (`mV * 4`, Q2) | `1100 mV`, `975 mV` | `1300 mV`, `1031 mV` | Hard SMU voltage ceilings |
| `0x032e`, `0x0330` | `FreqTableGfx[0..1]` | `u16` (MHz) | `300`, `1650` | `300`, `2300` | Base DPM SCLK range |
| `0x037e..0x0385` | `FreqTableUclk[0..3]` | `4 x u16` (MHz) | `334, 350, 800, 1000` | `334, 350, 800, 1300` | Discrete HBM2 DPM levels (fixes `high` → `800 MHz` clamp!) |
| `0x0406`, `0x040a` | `DcModeMaxFreq[GFX]`, `[UCLK]` | `u16` (MHz) | `1650`, `1000` | `2300`, `1300` | DC max clocks |
| `0x0434` (`smc+0x252`) | `MemMvddVoltage[3]` (P3) | `u16` (`mV * 4`, Q2) | `1200 mV` (`4800`) | `1250–1300 mV` (`5000–5200`) | HBM2 top P-state MVDD voltage |

### Usage Example

```bash
# 1. Dump your own card's 1674-byte PowerPlay table
cp /sys/bus/pci/devices/0000:03:00.0/pp_table ./stock.pp_table

# 2. Inspect current limits
./scripts/bc160_pptable_tool.py inspect ./stock.pp_table

# 3. Selectively unlock (example: 210 W safe air/moderate, or 999 W / 1300 mV for water cooling)
./scripts/bc160_pptable_tool.py patch ./stock.pp_table ./unlocked.pp_table \
  --enable-od-caps \
  --ppt 999 --tdc-gfx 999 --tdc-soc 999 \
  --max-sclk 2300 --min-sclk 300 \
  --max-uclk 1300 --od-uclk-max 2000 \
  --max-vddgfx 1300 --max-vddsoc 1031 \
  --hbm-mvdd 1300
```

Load your patched `unlocked.pp_table` **once at boot** (before LACT/monitoring tools) via a systemd oneshot writing it to `/sys/bus/pci/devices/<PCI>/pp_table`, and enable `amdgpu.ppfeaturemask=0xfff7ffff` (or `0xffffffff`) on the kernel command line to expose OverDrive.

> **Important:** Do **not** repeatedly hot-write `pp_table` after boot — on Navi 12, reloading `pp_table` in runtime can drop `GFXOFF` until the next reboot. Edit the file and reboot cleanly.

## Known Quirks & Fixes on `113-D3050100-06G`

### 1. Stuck `99%` / `~40 W` Idle & `TDC_GFX` Stuck at `150 A`
When a custom `pp_table` is uploaded via sysfs on Navi 12, the Linux kernel (`amdgpu_smu.c`) skips disabling already-active SMU features (`uploading_custom_pp_table = true`). As a result:
- `DS_SOCCLK` (bit 11) and `DS_DCEFCLK` (bit 13) from VBIOS `113-D3050100-06G` remain active and wedge `AverageGfxActivity` at `99%`, pinning `SCLK` to max (~40 W idle even with zero GFX ring activity).
- `TDC` (bit 24) stays latched on the boot VBIOS `150 A` limit (~185 W at 1.0 V in FurMark) instead of reading `TdcLimitGfx` from your custom `pp_table`.

**Fix:** Install the included `bc160-smu-fix` systemd oneshot (ordered after `apply-navi12-pp-table.service` and `lactd.service`, `WantedBy=graphical.target` to avoid the `multi-user.target` ordering cycle with `lactd`):

```bash
sudo ./scripts/install_smu_fix.sh
```

It clears `DS_SOCCLK` / `DS_DCEFCLK`, ensures `DS_GFXCLK` / `GFX_ULV` / `GFXOFF` stay enabled (dropping idle from **99% / 40 W → 0% / 9–10 W**), and re-toggles `TDC` (bit 24) OFF→ON so SMU latches your custom `TdcLimitGfx`. Remove anytime with `sudo ./scripts/uninstall_smu_fix.sh`.

### 2. LACT GUI `clinfo` Probe Wedging Idle at `99%`
When opening the LACT GUI, `lactd` spawns `clinfo --json` to query OpenCL/KFD capabilities. On Navi 12 (`113-D3050100-06G`), that KFD/OpenCL probe leaves the idle state stuck at `99%` / ~45 W until reboot.

**Fix:** Mask `clinfo` strictly inside `lactd.service` (does not affect `clinfo` elsewhere):

```bash
sudo ./scripts/disable_lact_clinfo.sh
```

### 3. `performance_level = high` Clamping HBM2 to `800 MHz`
In Linux `smu_v11_0.c`, `performance_level = high` sends `SetSoftMaxByFreq(UCLK, uclk_table.max)` where `uclk_table.max` comes from `FreqTableUclk[3]` in `pp_table` (NOT from `OD_MCLK`). If you overclock memory via `OD_MCLK` above `FreqTableUclk[3]` (e.g. `1307 MHz` when `FreqTableUclk[3] = 1200`), SMU rejects `1307 > soft_max(1200)` and falls back to the next discrete level: **`800 MHz`**.

**Two clean fixes:**
- **For `high` / `manual` mode:** Patch `FreqTableUclk[3]` directly to your target clock (`./scripts/bc160_pptable_tool.py patch ... --max-uclk 1300`) and do not set `max_memory_clock` higher than `FreqTableUclk[3]`.
- **For `auto` mode (keeps 10 W idle without MCLK dropping to 334–350 MHz under 3D load):** Switch `pp_power_profile_mode` (Power Profile Mode in LACT) to **`VR`** — its `MEMCLK MinActiveFreq = 1000 MHz` snaps HBM2 straight to the top state under any active load while still dropping to `334 MHz` at idle.

### 4. KDE Plasma Live Video Wallpapers Using BC-160 (`/dev/dri/renderD128`)
On headless BC-160 + iGPU desktop setups, the BC-160 often enumerates as `/dev/dri/renderD128`. Qt6 Multimedia (`libffmpegmediaplugin.so`) opens the first render node for VA-API, keeping ~376 MiB VRAM and VCN awake on the BC-160 and transferring 4K frames over PCIe to the iGPU.

Optional shim in [`vaapi-igpu-shim/`](vaapi-igpu-shim/) redirects `av_hwdevice_ctx_create(..., AV_HWDEVICE_TYPE_VAAPI, NULL, ...)` **strictly inside `plasmashell`** to your display iGPU:

```bash
make -C vaapi-igpu-shim
install -D -m 755 vaapi-igpu-shim/libvaapi_igpu_shim.so ~/.local/lib/libvaapi_igpu_shim.so
mkdir -p ~/.config/systemd/user/plasma-plasmashell.service.d
cat > ~/.config/systemd/user/plasma-plasmashell.service.d/90-vaapi-igpu.conf <<'EOF'
[Service]
Environment=PLASMA_VAAPI_DEVICE=/dev/dri/by-path/pci-0000:08:00.0-render
Environment=LD_PRELOAD=%h/.local/lib/libvaapi_igpu_shim.so
EOF
systemctl --user daemon-reload && systemctl --user restart plasma-plasmashell.service
```
*(Adjust `pci-0000:08:00.0-render` to match your display iGPU under `/dev/dri/by-path/`.)*

## Repository Layout

- `dkms/` — `bc160_rebar.c`, `Makefile`, `dkms.conf` (8 GiB ReBAR initramfs DKMS module)
- `install.sh` / `uninstall.sh` — DKMS + `modprobe` softdep + initramfs installer/uninstaller (`mkinitcpio`, `dracut`, `update-initramfs`)
- `patches/linux-pci-rebar-navi12.patch` — alternative mainline kernel patch for `drivers/pci/rebar.c`
- `systemd/bc160-smu-fix.service` — boot service for SMU `pp_features` / `TDC` re-sync
- `scripts/bc160_pptable_tool.py` — offline 1674-byte Navi 12 PowerPlay table inspector & selective unlocker (PPT, TDC, VDDGFX, HBM MVDD, SCLK/UCLK, OD caps)
- `scripts/bc160-smu-fix.sh`, `install_smu_fix.sh`, `uninstall_smu_fix.sh` — SMU 99%/40 W idle & TDC latch fix
- `scripts/disable_lact_clinfo.sh` — disables LACT's `clinfo` OpenCL probe that wedges BC-160 idle
- `scripts/verify_ecc_rebar.sh` — read-only verifier for ReBAR (`sysfs`/kernel log) and HBM2 ECC (`umr`)
- `scripts/probe_rebar_8g.sh` — non-persistent hardware probe confirming `BAR_SIZE=13` acceptance
- `scripts/ecc_vbios_tool.py` — offline ROM header, ECC flag, and PSP directory inspector/patcher
- `vaapi-igpu-shim/` — optional `LD_PRELOAD` shim moving KDE `plasmashell` VA-API decode to display iGPU

## Quick Start (ECC + 8 GiB ReBAR)

### 1. Flash the Official Signed ECC VBIOS (Obtained Separately)

Obtain the official AMD-signed `113-D3050100-06G` VBIOS (`524288` bytes, `017.003.000.007.013654`, `02/26/20`, SHA-256 `9e5370538c58f9128899c1961fe8b9b882466a913f7301671a8c9245019da9ca`) separately and verify it offline:

1. Dump and keep a verified full 1 MiB backup of your original SPI flash (`P25Q80H`).
2. Inspect the ROM offline with `./scripts/ecc_vbios_tool.py inspect <path.rom>`.
3. Verify the RSA signature reports `PASS` in your AMD flash tool before flashing.
4. Flash the 512 KiB image, read back and verify its SHA-256, then perform a **full cold power-off** (`sudo poweroff`, wait 10–15 seconds, power back on) so PSP and `GPUINIT` re-initialize from SPI flash.

> If you use custom LACT builds or helper scripts that hardcode `113-D3050301-X00`, update their VBIOS allowlist to also include `113-D3050100-06G`.

### 2. Install the 8 GiB ReBAR DKMS Quirk

Prerequisites: `dkms`, kernel headers matching your installed kernel(s), and Above 4G Decoding enabled in motherboard UEFI.

```bash
sudo ./install.sh
sudo reboot
```

### 3. Verify ECC and 8 GiB ReBAR

```bash
sudo ./scripts/verify_ecc_rebar.sh
```

Install [`umr`](https://gitlab.freedesktop.org/tomstdenis/umr) to enable the direct register-level ECC check (`0x59a04`, `0x50124`, `0x1c850`).

### 4. Uninstall ReBAR DKMS

```bash
sudo ./uninstall.sh
sudo reboot
```

## Alternative: Kernel Patch

If you already compile your own Linux kernel, you can apply [`patches/linux-pci-rebar-navi12.patch`](patches/linux-pci-rebar-navi12.patch) instead of using DKMS. It adds `0x7360` alongside the existing Sapphire RX 5600 XT (`0x731f`) entry in `drivers/pci/rebar.c`.

## License

GPL-2.0-only — see [`LICENSE`](LICENSE).
