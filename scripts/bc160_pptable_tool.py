#!/usr/bin/env python3
"""Offline Navi 12 (AMD BC-160) PowerPlay table (1674-byte smu_11_0_powerplay_table)
inspector and selective unlocker.

Never touches hardware directly and refuses to overwrite the input file in place.
Dump your live table first:
    cp /sys/bus/pci/devices/0000:03:00.0/pp_table ./stock.pp_table
"""
from __future__ import annotations

import argparse
import os
import struct
import sys
from pathlib import Path

EXPECTED_SIZE = 1674
SMC_OFFSET = 0x01E2

# Driver-portion offsets (struct smu_11_0_powerplay_table)
OFF_PSC_MAX_GFX = 0x0036   # power_saving_clock.max[PPCLOCK_GFXCLK=0] (u32)
OFF_PSC_MAX_UCLK = 0x004A  # power_saving_clock.max[PPCLOCK_UCLK=5]   (u32)
OFF_PSC_MIN_GFX = 0x0076   # power_saving_clock.min[PPCLOCK_GFXCLK=0] (u32)

OFF_OD_CAP = 0x00C2        # overdrive_table.cap[0..14] (15 bytes)
STOCK_BC160_OD_CAPS = bytes([1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, 1, 1])

OFF_OD_MAX = 0x00E2        # overdrive_table.max[0..31] (u32 each)
OFF_OD_MIN = 0x0162        # overdrive_table.min[0..31] (u32 each)
OD_IDX_GFXCLK_FMAX = 0
OD_IDX_GFXCLK_FMIN = 1
OD_IDX_FREQ_P1 = 2
OD_IDX_VOLT_P1 = 3
OD_IDX_FREQ_P2 = 4
OD_IDX_VOLT_P2 = 5
OD_IDX_FREQ_P3 = 6
OD_IDX_VOLT_P3 = 7
OD_IDX_UCLK_FMAX = 8
OD_IDX_POWER_PCT = 9

# PPTable_t offsets (relative to SMC_OFFSET = 0x01E2)
OFF_FEATURES0 = SMC_OFFSET + 0x0004      # FeaturesToRun[0] (u32)
OFF_FEATURES1 = SMC_OFFSET + 0x0008      # FeaturesToRun[1] (u32)
OFF_PPT_AC0 = SMC_OFFSET + 0x000C        # SocketPowerLimitAc[0] (u16, W)
OFF_PPT_DC0 = SMC_OFFSET + 0x001C        # SocketPowerLimitDc[0] (u16, W)
OFF_TDC_SOC = SMC_OFFSET + 0x002C        # TdcLimitSoc (u16, A)
OFF_TDC_GFX = SMC_OFFSET + 0x0030        # TdcLimitGfx (u16, A)
OFF_MIN_VOLT_GFX = SMC_OFFSET + 0x0068   # MinVoltageGfx (u16, Q2 mV = mV*4)
OFF_MIN_VOLT_SOC = SMC_OFFSET + 0x006A   # MinVoltageSoc (u16, Q2 mV)
OFF_MAX_VOLT_GFX = SMC_OFFSET + 0x006C   # MaxVoltageGfx (u16, Q2 mV)
OFF_MAX_VOLT_SOC = SMC_OFFSET + 0x006E   # MaxVoltageSoc (u16, Q2 mV)
OFF_FREQ_GFX0 = SMC_OFFSET + 0x014C      # FreqTableGfx[0] (u16, MHz)
OFF_FREQ_GFX1 = SMC_OFFSET + 0x014E      # FreqTableGfx[1] (u16, MHz)
OFF_FREQ_UCLK0 = SMC_OFFSET + 0x019C     # FreqTableUclk[0..3] (4 x u16, MHz)
OFF_FREQ_UCLK3 = SMC_OFFSET + 0x01A2     # FreqTableUclk[3] (u16, MHz)
OFF_DC_MAX_GFX = SMC_OFFSET + 0x0224     # DcModeMaxFreq[PPCLK_GFXCLK=0] (u16, MHz)
OFF_DC_MAX_UCLK = SMC_OFFSET + 0x0228    # DcModeMaxFreq[PPCLK_UCLK=2]   (u16, MHz)
OFF_MEM_VDDCI0 = SMC_OFFSET + 0x0244     # MemVddciVoltage[0..3] (4 x u16, Q2 mV)
OFF_MEM_MVDD0 = SMC_OFFSET + 0x024C      # MemMvddVoltage[0..3]  (4 x u16, Q2 mV)
OFF_MEM_MVDD3 = SMC_OFFSET + 0x0252      # MemMvddVoltage[3]     (u16, Q2 mV) == 0x0434


def validate_pptable(data: bytes | bytearray) -> None:
    if len(data) != EXPECTED_SIZE:
        raise ValueError(
            f"Expected {EXPECTED_SIZE}-byte Navi 12 smu_11_0_powerplay_table, got {len(data)} bytes"
        )
    hdr_size, frev, crev, tbl_rev, smc_off = struct.unpack_from("<HBBBH", data, 0)
    if hdr_size != EXPECTED_SIZE or smc_off != SMC_OFFSET:
        raise ValueError(
            f"Unexpected PowerPlay header: size={hdr_size}, rev={frev}.{crev}, "
            f"table_rev={tbl_rev}, smc_offset=0x{smc_off:x} (expected 0x{SMC_OFFSET:x})"
        )


def cmd_inspect(args: argparse.Namespace) -> int:
    data = Path(args.pp_table).read_bytes()
    validate_pptable(data)

    f0, f1 = struct.unpack_from("<II", data, OFF_FEATURES0)
    ppt_ac = struct.unpack_from("<H", data, OFF_PPT_AC0)[0]
    ppt_dc = struct.unpack_from("<H", data, OFF_PPT_DC0)[0]
    tdc_soc = struct.unpack_from("<H", data, OFF_TDC_SOC)[0]
    tdc_gfx = struct.unpack_from("<H", data, OFF_TDC_GFX)[0]
    vmin_g, vmin_s, vmax_g, vmax_s = [
        x / 4.0 for x in struct.unpack_from("<4H", data, OFF_MIN_VOLT_GFX)
    ]
    gfx_f = struct.unpack_from("<2H", data, OFF_FREQ_GFX0)
    uclk_f = struct.unpack_from("<4H", data, OFF_FREQ_UCLK0)
    dc_gfx = struct.unpack_from("<H", data, OFF_DC_MAX_GFX)[0]
    dc_uclk = struct.unpack_from("<H", data, OFF_DC_MAX_UCLK)[0]
    vddci = [x / 4.0 for x in struct.unpack_from("<4H", data, OFF_MEM_VDDCI0)]
    mvdd = [x / 4.0 for x in struct.unpack_from("<4H", data, OFF_MEM_MVDD0)]
    od_caps = list(data[OFF_OD_CAP : OFF_OD_CAP + 15])
    od_max = struct.unpack_from("<10I", data, OFF_OD_MAX)
    od_min = struct.unpack_from("<10I", data, OFF_OD_MIN)
    psc_max_g = struct.unpack_from("<I", data, OFF_PSC_MAX_GFX)[0]
    psc_max_u = struct.unpack_from("<I", data, OFF_PSC_MAX_UCLK)[0]
    psc_min_g = struct.unpack_from("<I", data, OFF_PSC_MIN_GFX)[0]

    print(f"File: {args.pp_table} ({len(data)} bytes)")
    print(f"FeaturesToRun    : high=0x{f1:08x} low=0x{f0:08x}")
    print(f"PPT (AC / DC)    : {ppt_ac} W / {ppt_dc} W")
    print(f"TDC (GFX / SOC)  : {tdc_gfx} A / {tdc_soc} A")
    print(f"VDDGFX min / max : {vmin_g:.2f} mV / {vmax_g:.2f} mV")
    print(f"VDDSOC min / max : {vmin_s:.2f} mV / {vmax_s:.2f} mV")
    print(f"FreqTableGfx     : min={gfx_f[0]} MHz, max={gfx_f[1]} MHz (DcMax={dc_gfx}, PSC={psc_min_g}..{psc_max_g})")
    print(f"FreqTableUclk    : {list(uclk_f)} MHz (DcMax={dc_uclk}, PSCMax={psc_max_u})")
    print(f"MemVddciVoltage  : {[round(x, 2) for x in vddci]} mV")
    print(f"MemMvddVoltage   : {[round(x, 2) for x in mvdd]} mV  (P3 @ 0x{OFF_MEM_MVDD3:04x} = {mvdd[3]:.2f} mV)")
    print(f"OverDrive caps   : {od_caps} (enabled={sum(1 for c in od_caps if c)}/15)")
    print(f"OD SCLK range    : {od_min[OD_IDX_GFXCLK_FMIN]}..{od_max[OD_IDX_GFXCLK_FMAX]} MHz")
    print(f"OD UCLK max      : {od_min[OD_IDX_UCLK_FMAX]}..{od_max[OD_IDX_UCLK_FMAX]} MHz")
    print(
        f"OD VDDC volt max : P1={od_max[OD_IDX_VOLT_P1]} mV, "
        f"P2={od_max[OD_IDX_VOLT_P2]} mV, P3={od_max[OD_IDX_VOLT_P3]} mV "
        f"(min={od_min[OD_IDX_VOLT_P1]} mV)"
    )
    print(f"OD Power limit % : -{od_min[OD_IDX_POWER_PCT]}% .. +{od_max[OD_IDX_POWER_PCT]}%")
    return 0


def cmd_patch(args: argparse.Namespace) -> int:
    in_path = Path(args.in_table).resolve()
    out_path = Path(args.out_table).resolve()
    if in_path == out_path or (out_path.exists() and os.path.samefile(in_path, out_path)):
        print("ERROR: Refusing to overwrite input PowerPlay table in place.", file=sys.stderr)
        return 2

    orig = in_path.read_bytes()
    validate_pptable(orig)
    b = bytearray(orig)

    if args.enable_od_caps:
        b[OFF_OD_CAP : OFF_OD_CAP + len(STOCK_BC160_OD_CAPS)] = STOCK_BC160_OD_CAPS

    if args.ppt is not None:
        if not (50 <= args.ppt <= 999):
            raise ValueError("--ppt must be between 50 and 999 W")
        struct.pack_into("<H", b, OFF_PPT_AC0, args.ppt)
        struct.pack_into("<H", b, OFF_PPT_DC0, args.ppt)

    if args.tdc_gfx is not None:
        if not (50 <= args.tdc_gfx <= 999):
            raise ValueError("--tdc-gfx must be between 50 and 999 A")
        struct.pack_into("<H", b, OFF_TDC_GFX, args.tdc_gfx)

    if args.tdc_soc is not None:
        if not (10 <= args.tdc_soc <= 999):
            raise ValueError("--tdc-soc must be between 10 and 999 A")
        struct.pack_into("<H", b, OFF_TDC_SOC, args.tdc_soc)

    if args.max_sclk is not None:
        if not (1000 <= args.max_sclk <= 2500):
            raise ValueError("--max-sclk must be between 1000 and 2500 MHz")
        struct.pack_into("<H", b, OFF_FREQ_GFX1, args.max_sclk)
        struct.pack_into("<H", b, OFF_DC_MAX_GFX, args.max_sclk)
        struct.pack_into("<I", b, OFF_PSC_MAX_GFX, args.max_sclk)
        for idx in (
            OD_IDX_GFXCLK_FMAX,
            OD_IDX_GFXCLK_FMIN,
            OD_IDX_FREQ_P1,
            OD_IDX_FREQ_P2,
            OD_IDX_FREQ_P3,
        ):
            struct.pack_into("<I", b, OFF_OD_MAX + 4 * idx, args.max_sclk)

    if args.min_sclk is not None:
        if not (300 <= args.min_sclk <= 1800):
            raise ValueError("--min-sclk must be between 300 and 1800 MHz")
        struct.pack_into("<H", b, OFF_FREQ_GFX0, args.min_sclk)
        struct.pack_into("<I", b, OFF_PSC_MIN_GFX, args.min_sclk)

    if args.max_uclk is not None:
        if not (800 <= args.max_uclk <= 1600):
            raise ValueError("--max-uclk must be between 800 and 1600 MHz")
        struct.pack_into("<H", b, OFF_FREQ_UCLK3, args.max_uclk)
        struct.pack_into("<H", b, OFF_DC_MAX_UCLK, args.max_uclk)
        struct.pack_into("<I", b, OFF_PSC_MAX_UCLK, args.max_uclk)
        cur_od_uclk = struct.unpack_from("<I", b, OFF_OD_MAX + 4 * OD_IDX_UCLK_FMAX)[0]
        if cur_od_uclk < args.max_uclk:
            struct.pack_into("<I", b, OFF_OD_MAX + 4 * OD_IDX_UCLK_FMAX, args.max_uclk)

    if args.od_uclk_max is not None:
        if not (950 <= args.od_uclk_max <= 2200):
            raise ValueError("--od-uclk-max must be between 950 and 2200 MHz")
        struct.pack_into("<I", b, OFF_OD_MAX + 4 * OD_IDX_UCLK_FMAX, args.od_uclk_max)

    if args.max_vddgfx is not None:
        if not (1000 <= args.max_vddgfx <= 1350):
            raise ValueError("--max-vddgfx must be between 1000 and 1350 mV")
        struct.pack_into("<H", b, OFF_MAX_VOLT_GFX, args.max_vddgfx * 4)
        for idx in (OD_IDX_VOLT_P1, OD_IDX_VOLT_P2, OD_IDX_VOLT_P3):
            struct.pack_into("<I", b, OFF_OD_MAX + 4 * idx, args.max_vddgfx)

    if args.max_vddsoc is not None:
        if not (900 <= args.max_vddsoc <= 1150):
            raise ValueError("--max-vddsoc must be between 900 and 1150 mV")
        struct.pack_into("<H", b, OFF_MAX_VOLT_SOC, args.max_vddsoc * 4)

    if args.hbm_mvdd is not None:
        if not (1150 <= args.hbm_mvdd <= 1350):
            raise ValueError("--hbm-mvdd must be between 1150 and 1350 mV")
        struct.pack_into("<H", b, OFF_MEM_MVDD3, args.hbm_mvdd * 4)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(b)

    diffs = [(i, orig[i], b[i]) for i in range(len(orig)) if orig[i] != b[i]]
    print(f"Wrote {out_path} ({len(b)} bytes, {len(diffs)} byte(s) changed):")
    for off, old_v, new_v in diffs:
        print(f"  0x{off:04x}: 0x{old_v:02x} -> 0x{new_v:02x}")
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)

    pi = sub.add_parser("inspect", help="Inspect a 1674-byte Navi 12 PowerPlay table")
    pi.add_argument("pp_table", help="Path to pp_table file (e.g. /sys/bus/pci/devices/.../pp_table)")
    pi.set_defaults(func=cmd_inspect)

    pp = sub.add_parser("patch", help="Selectively unlock limits in a copy of a Navi 12 pp_table")
    pp.add_argument("in_table", help="Input 1674-byte pp_table")
    pp.add_argument("out_table", help="Output patched pp_table (must differ from input)")
    pp.add_argument("--enable-od-caps", action="store_true",
                    help="Enable OverDrive cap flags (required on 113-D3050100-06G)")
    pp.add_argument("--ppt", type=int, help="SocketPowerLimitAc/Dc[0] in Watts (50..999)")
    pp.add_argument("--tdc-gfx", type=int, help="TdcLimitGfx in Amps (50..999)")
    pp.add_argument("--tdc-soc", type=int, help="TdcLimitSoc in Amps (10..999)")
    pp.add_argument("--max-sclk", type=int, help="Max GFXCLK + OD SCLK ceiling in MHz (1000..2500)")
    pp.add_argument("--min-sclk", type=int, help="FreqTableGfx[0] min SCLK in MHz (300..1800)")
    pp.add_argument("--max-uclk", type=int,
                    help="FreqTableUclk[3] / DcModeMaxFreq / PSC max in MHz (800..1600; fixes high-profile 800 MHz clamp)")
    pp.add_argument("--od-uclk-max", type=int, help="OD UCLKFMAX slider ceiling in MHz (950..2200)")
    pp.add_argument("--max-vddgfx", type=int, help="MaxVoltageGfx + OD VDDC curve ceiling in mV (1000..1350)")
    pp.add_argument("--max-vddsoc", type=int, help="MaxVoltageSoc in mV (900..1150)")
    pp.add_argument("--hbm-mvdd", type=int, help="HBM2 P3 MemMvddVoltage[3] @ 0x0434 in mV (1150..1350)")
    pp.set_defaults(func=cmd_patch)

    args = p.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
