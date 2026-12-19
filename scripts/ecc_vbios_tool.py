#!/usr/bin/env python3
"""Offline Navi 12 (BC-160) VBIOS ECC inspection and patching tool.

Never executes ROM code, never accesses hardware, and never overwrites the
original ROM file during patching.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import struct
import sys
from pathlib import Path

VALID_FULL_SIZES = (524288, 1048576)  # 512 KiB or 1 MiB (e.g. P25Q80H)
CHECKSUM_BYTE_OFFSET = 0x21

UMC_CONFIG_DEFAULT_MEM_ECC_ENABLE = 0x02
UMC_CONFIG1_ENABLE_ECC_CAPABLE = 0x00010000
ATOM_FIRMWARE_CAP_SRAM_ECC = 0x00000200

VRAM_TYPES = {
    0x50: "GDDR5",
    0x60: "HBM2",
    0x61: "HBM2E",
    0x70: "GDDR6",
    0x80: "HBM3",
    0x81: "HBM3E",
}

DATA_IDX_FIRMWARE_INFO = 4
DATA_IDX_UMC_INFO = 24


def sha256_hex(data: bytes | bytearray) -> str:
    return hashlib.sha256(data).hexdigest()


def u8(data: bytes | bytearray, off: int) -> int:
    return data[off]


def u16(data: bytes | bytearray, off: int) -> int:
    return struct.unpack_from("<H", data, off)[0]


def u32(data: bytes | bytearray, off: int) -> int:
    return struct.unpack_from("<I", data, off)[0]


def parse_pci_images(data: bytes | bytearray) -> list[dict]:
    images: list[dict] = []
    pos = 0
    for idx in range(8):
        if pos + 0x1A > len(data):
            break
        if data[pos : pos + 2] != b"\x55\xaa":
            break
        legacy_len = data[pos + 2] * 512
        pcir_rel = u16(data, pos + 0x18)
        pcir_off = pos + pcir_rel
        if pcir_off + 0x18 > len(data) or data[pcir_off : pcir_off + 4] != b"PCIR":
            images.append(
                {
                    "index": idx,
                    "offset": pos,
                    "size": legacy_len,
                    "pcir_valid": False,
                }
            )
            break
        vendor = u16(data, pcir_off + 0x04)
        device = u16(data, pcir_off + 0x06)
        img_len = u16(data, pcir_off + 0x10) * 512
        code_type = u8(data, pcir_off + 0x14)
        indicator = u8(data, pcir_off + 0x15)
        end = min(pos + img_len, len(data))
        csum_mod256 = sum(data[pos:end]) & 0xFF
        images.append(
            {
                "index": idx,
                "offset": pos,
                "header_blocks_size": legacy_len,
                "size": img_len,
                "pcir_valid": True,
                "pcir_offset": pcir_off,
                "vendor": vendor,
                "device": device,
                "code_type": code_type,
                "indicator": indicator,
                "last": bool(indicator & 0x80),
                "checksum_mod256": csum_mod256,
            }
        )
        if indicator & 0x80 or img_len == 0:
            break
        pos += img_len
    return images


def parse_atom_and_psp(data: bytes | bytearray) -> dict:
    if len(data) < 0x100:
        raise ValueError(f"ROM file too small ({len(data)} bytes)")
    if data[0:2] != b"\x55\xaa":
        raise ValueError(f"Missing 0x55 0xAA ROM signature (got {data[0:2].hex()})")

    images = parse_pci_images(data)
    legacy_size = data[2] * 512
    atom_hdr = u16(data, 0x48)
    if atom_hdr + 40 > len(data):
        raise ValueError(f"ATOM header offset 0x{atom_hdr:x} out of range")

    atom_hdr_size = u16(data, atom_hdr)
    atom_ver = (u8(data, atom_hdr + 2), u8(data, atom_hdr + 3))
    atom_sig = data[atom_hdr + 4 : atom_hdr + 8]
    if atom_sig != b"ATOM":
        raise ValueError(f"Invalid ATOM signature at 0x{atom_hdr + 4:x}: {atom_sig!r}")

    master_cmd_off = u16(data, atom_hdr + 30)
    master_data_off = u16(data, atom_hdr + 32)
    psp_dir_off = u32(data, atom_hdr + 36) if atom_hdr_size >= 40 else 0

    if master_data_off + 4 > len(data):
        raise ValueError(f"Master data table offset 0x{master_data_off:x} out of range")
    master_data_size = u16(data, master_data_off)
    num_data_slots = (master_data_size - 4) // 2

    def get_data_table(slot: int) -> dict | None:
        if slot >= num_data_slots:
            return None
        ptr_off = master_data_off + 4 + slot * 2
        tbl_off = u16(data, ptr_off)
        if tbl_off == 0:
            return None
        if tbl_off + 4 > len(data):
            raise ValueError(f"Data table[{slot}] offset 0x{tbl_off:x} out of range")
        return {
            "slot": slot,
            "pointer_offset": ptr_off,
            "offset": tbl_off,
            "size": u16(data, tbl_off),
            "format_rev": u8(data, tbl_off + 2),
            "content_rev": u8(data, tbl_off + 3),
        }

    fw_tbl = get_data_table(DATA_IDX_FIRMWARE_INFO)
    umc_tbl = get_data_table(DATA_IDX_UMC_INFO)
    if fw_tbl is None:
        raise ValueError("firmwareinfo (data[4]) table missing")
    if umc_tbl is None:
        raise ValueError("umc_info (data[24]) table missing")

    fw_off = fw_tbl["offset"]
    fw_tbl["firmware_revision"] = u32(data, fw_off + 0x04)
    fw_tbl["firmware_capability"] = u32(data, fw_off + 0x10)

    umc_off = umc_tbl["offset"]
    if umc_off + 0x38 > len(data):
        raise ValueError(f"umc_info table at 0x{umc_off:x} truncated")
    umc_tbl["vram_type"] = u8(data, umc_off + 0x1A)
    umc_tbl["umc_config"] = u8(data, umc_off + 0x1B)
    umc_tbl["umc_config1"] = u32(data, umc_off + 0x34)

    psp_info: dict = {
        "offset": psp_dir_off,
        "valid": False,
        "magic": b"",
        "total_entries": 0,
        "entries": [],
    }
    if psp_dir_off and psp_dir_off + 16 <= len(data):
        magic = data[psp_dir_off : psp_dir_off + 4]
        psp_checksum = u32(data, psp_dir_off + 4)
        total_entries = u32(data, psp_dir_off + 8)
        psp_info["magic"] = magic
        psp_info["checksum"] = psp_checksum
        psp_info["total_entries"] = total_entries
        if magic in (b"$PSP", b"$PL2") and psp_dir_off + 16 + total_entries * 16 <= len(data):
            psp_info["valid"] = True
            for i in range(total_entries):
                eoff = psp_dir_off + 16 + i * 16
                etype_raw, esize, eloc, erersv = struct.unpack_from("<IIII", data, eoff)
                psp_info["entries"].append(
                    {
                        "index": i,
                        "entry_offset": eoff,
                        "type_raw": etype_raw,
                        "type": etype_raw & 0xFF,
                        "size": esize,
                        "offset": eloc,
                        "reserved": erersv,
                    }
                )

    return {
        "size": len(data),
        "sha256": sha256_hex(data),
        "legacy_size": legacy_size,
        "legacy_checksum_byte_0x21": data[CHECKSUM_BYTE_OFFSET],
        "legacy_checksum_mod256": sum(data[: min(legacy_size, len(data))]) & 0xFF,
        "atom_header": atom_hdr,
        "atom_header_size": atom_hdr_size,
        "atom_version": atom_ver,
        "master_cmd_offset": master_cmd_off,
        "master_data_offset": master_data_off,
        "images": images,
        "firmwareinfo": fw_tbl,
        "umc_info": umc_tbl,
        "psp": psp_info,
    }


def find_psp_entry(psp: dict, entry_type: int) -> dict | None:
    for entry in psp["entries"]:
        if entry["type"] == entry_type:
            return entry
    return None


def inside_range(offset: int, size: int, start: int, length: int) -> bool:
    return start <= offset and (offset + size) <= (start + length)


def cmd_inspect(args: argparse.Namespace) -> int:
    path = Path(args.rom)
    data = path.read_bytes()
    info = parse_atom_and_psp(data)

    print(f"File: {path}")
    print(f"Size: {info['size']} bytes (0x{info['size']:x})")
    if info["size"] not in VALID_FULL_SIZES:
        print(
            f"WARNING: Expected full SPI ROM (524288 / 0x80000 or 1048576 / 0x100000 bytes); "
            f"got {info['size']} bytes (may be truncated Expansion ROM / VFCT copy)!"
        )
    print(f"SHA-256: {info['sha256']}")
    if info["size"] == 1048576:
        lo_sha = sha256_hex(data[:0x80000])
        hi_non_ff = sum(1 for b in data[0x80000:] if b != 0xFF)
        print(f"SHA-256 (lower 512 KiB 0x0..0x80000): {lo_sha}")
        print(
            f"Upper 512 KiB (0x80000..0x100000): "
            f"{'ALL 0xFF (blank)' if hi_non_ff == 0 else f'{hi_non_ff} non-0xFF bytes'}"
        )
    sum16_legacy = sum(data[: min(info["legacy_size"], len(data))]) & 0xFFFF
    sum16_full = sum(data) & 0xFFFF
    print(f"sum16(0..0x{info['legacy_size']:x}): 0x{sum16_legacy:04x}")
    print(f"sum16(0..0x{info['size']:x}): 0x{sum16_full:04x}")

    # Basic ASCII identifiers
    if len(data) >= 0x180:
        for label, needle in [
            ("ATOMBIOS_VER", b"ATOMBIOSBK-AMD"),
            ("PN_113", b"113-"),
        ]:
            idx = data.find(needle, 0, min(len(data), 0x400))
            if idx != -1:
                end = data.find(b"\x00", idx, min(len(data), idx + 80))
                txt = data[idx : end if end != -1 else idx + 64].decode("ascii", errors="replace").strip()
                print(f"{label} @ 0x{idx:x}: {txt}")

    print("\n--- Legacy / PCI ROM Header ---")
    print(f"Legacy size (rom[2]*512): {info['legacy_size']} bytes (0x{info['legacy_size']:x})")
    print(f"Legacy checksum sum(rom[0:0x{info['legacy_size']:x}]) & 0xff = 0x{info['legacy_checksum_mod256']:02x}")
    print(f"Byte at 0x21 (legacy checksum adjust): 0x{info['legacy_checksum_byte_0x21']:02x}")
    print(f"Bytes 0x1c..0x27: {data[0x1C:0x28].hex(' ')}")
    print(
        f"ATOM header @ 0x{info['atom_header']:x} (size={info['atom_header_size']}, "
        f"ver={info['atom_version'][0]}.{info['atom_version'][1]}), "
        f"master_cmd=0x{info['master_cmd_offset']:x}, master_data=0x{info['master_data_offset']:x}"
    )

    print("\n--- PCI Image Chain ---")
    for img in info["images"]:
        if not img["pcir_valid"]:
            print(f"  Image[{img['index']}]: offset=0x{img['offset']:x}, size=0x{img['size']:x}, PCIR=INVALID")
        else:
            print(
                f"  Image[{img['index']}]: offset=0x{img['offset']:x}, size=0x{img['size']:x} "
                f"(end=0x{img['offset'] + img['size']:x}), VID:DID={img['vendor']:04x}:{img['device']:04x}, "
                f"code_type=0x{img['code_type']:02x}, indicator=0x{img['indicator']:02x} (last={img['last']}), "
                f"sum_mod256=0x{img['checksum_mod256']:02x}"
            )

    umc = info["umc_info"]
    vram_name = VRAM_TYPES.get(umc["vram_type"], "UNKNOWN")
    umc_cfg = umc["umc_config"]
    umc_cfg1 = umc["umc_config1"]
    print("\n--- umc_info (data[24]) ---")
    print(
        f"Offset: 0x{umc['offset']:x}, size: {umc['size']} bytes, "
        f"version: {umc['format_rev']}.{umc['content_rev']} (ptr @ 0x{umc['pointer_offset']:x})"
    )
    print(f"  vram_type   @ 0x{umc['offset'] + 0x1A:x} (+0x1a): 0x{umc['vram_type']:02x} ({vram_name})")
    print(
        f"  umc_config  @ 0x{umc['offset'] + 0x1B:x} (+0x1b): 0x{umc_cfg:02x} "
        f"(DEFAULT_MEM_ECC_ENABLE bit1/0x02 = {bool(umc_cfg & UMC_CONFIG_DEFAULT_MEM_ECC_ENABLE)})"
    )
    print(
        f"  umc_config1 @ 0x{umc['offset'] + 0x34:x} (+0x34): 0x{umc_cfg1:08x} "
        f"(ENABLE_ECC_CAPABLE bit16/0x00010000 = {bool(umc_cfg1 & UMC_CONFIG1_ENABLE_ECC_CAPABLE)})"
    )

    fw = info["firmwareinfo"]
    fw_cap = fw["firmware_capability"]
    print("\n--- firmwareinfo (data[4]) ---")
    print(
        f"Offset: 0x{fw['offset']:x}, size: {fw['size']} bytes, "
        f"version: {fw['format_rev']}.{fw['content_rev']} (ptr @ 0x{fw['pointer_offset']:x})"
    )
    print(f"  firmware_revision   @ 0x{fw['offset'] + 0x04:x} (+0x04): 0x{fw['firmware_revision']:08x}")
    print(
        f"  firmware_capability @ 0x{fw['offset'] + 0x10:x} (+0x10): 0x{fw_cap:08x} "
        f"(SRAM_ECC bit9/0x0200 = {bool(fw_cap & ATOM_FIRMWARE_CAP_SRAM_ECC)})"
    )

    psp = info["psp"]
    print("\n--- PSP Directory ---")
    print(
        f"Offset: 0x{psp['offset']:x}, magic: {psp['magic']!r}, valid: {psp['valid']}, "
        f"total_entries: {psp['total_entries']}"
    )
    if psp["valid"]:
        t4 = find_psp_entry(psp, 4)
        t5 = find_psp_entry(psp, 5)
        if t4:
            end4 = min(t4["offset"] + t4["size"], len(data))
            region4 = data[t4["offset"] : end4]
            umc_in = inside_range(umc["offset"], umc["size"], t4["offset"], t4["size"])
            fw_in = inside_range(fw["offset"], fw["size"], t4["offset"], t4["size"])
            print(
                f"  type 4 (Legacy VBIOS): offset=0x{t4['offset']:x}, size=0x{t4['size']:x} ({t4['size']} bytes), "
                f"end=0x{t4['offset'] + t4['size']:x}"
            )
            print(f"    SHA-256(type 4): {sha256_hex(region4)}")
            print(f"    umc_info inside type 4: {umc_in}")
            print(f"    firmwareinfo inside type 4: {fw_in}")
        else:
            print("  type 4 (Legacy VBIOS): NOT FOUND")

        if t5:
            end5 = min(t5["offset"] + t5["size"], len(data))
            sig5 = data[t5["offset"] : end5]
            print(
                f"  type 5 (RSA sig / BIOS_RTM_SIGNATURE): offset=0x{t5['offset']:x}, "
                f"size=0x{t5['size']:x} ({t5['size']} bytes)"
            )
            print(f"    SHA-256(type 5): {sha256_hex(sig5)}")
            print(f"    head(32B): {sig5[:32].hex()}")
            print(f"    tail(32B): {sig5[-32:].hex()}")
        else:
            print("  type 5 (RSA sig): NOT FOUND")
    return 0


def cmd_patch(args: argparse.Namespace) -> int:
    orig_path = Path(args.orig_rom).resolve()
    out_path = Path(args.out_rom).resolve()
    if orig_path == out_path:
        print("ERROR: Refusing to overwrite original ROM file.", file=sys.stderr)
        return 2
    if out_path.exists() and os.path.samefile(orig_path, out_path):
        print("ERROR: Output path resolves to the same file as original ROM.", file=sys.stderr)
        return 2

    orig = orig_path.read_bytes()
    info = parse_atom_and_psp(orig)

    if info["size"] not in VALID_FULL_SIZES:
        print(
            f"ERROR: Expected full SPI ROM (524288 or 1048576 bytes), got {info['size']} bytes.",
            file=sys.stderr,
        )
        return 2

    umc = info["umc_info"]
    if (umc["format_rev"], umc["content_rev"]) != (3, 3):
        print(
            f"ERROR: Expected umc_info version 3.3, got {umc['format_rev']}.{umc['content_rev']}.",
            file=sys.stderr,
        )
        return 2

    legacy_size = info["legacy_size"]
    if legacy_size <= CHECKSUM_BYTE_OFFSET or legacy_size > len(orig):
        print(f"ERROR: Invalid legacy_size 0x{legacy_size:x}.", file=sys.stderr)
        return 2

    # Sanity-check checksum byte location (0x21 is in legacy ROM header padding before 0x30)
    if not (0x20 <= CHECKSUM_BYTE_OFFSET < 0x30):
        print("ERROR: Checksum byte offset outside header padding range.", file=sys.stderr)
        return 2
    pcir_off = u16(orig, 0x18)
    atom_off = u16(orig, 0x48)
    if pcir_off <= CHECKSUM_BYTE_OFFSET or atom_off <= CHECKSUM_BYTE_OFFSET:
        print(
            f"ERROR: Checksum byte 0x{CHECKSUM_BYTE_OFFSET:x} overlaps PCIR (0x{pcir_off:x}) "
            f"or ATOM header (0x{atom_off:x}).",
            file=sys.stderr,
        )
        return 2

    mod = bytearray(orig)
    field_notes: dict[int, str] = {}

    umc_cfg_off = umc["offset"] + 0x1B
    old_cfg = mod[umc_cfg_off]
    new_cfg = old_cfg | UMC_CONFIG_DEFAULT_MEM_ECC_ENABLE
    if new_cfg != old_cfg:
        mod[umc_cfg_off] = new_cfg
        field_notes[umc_cfg_off] = "umc_info.umc_config (set bit1 DEFAULT_MEM_ECC_ENABLE)"

    umc_cfg1_off = umc["offset"] + 0x34
    old_cfg1 = u32(mod, umc_cfg1_off)
    new_cfg1 = old_cfg1 | UMC_CONFIG1_ENABLE_ECC_CAPABLE
    if new_cfg1 != old_cfg1:
        struct.pack_into("<I", mod, umc_cfg1_off, new_cfg1)
        for i in range(4):
            if mod[umc_cfg1_off + i] != orig[umc_cfg1_off + i]:
                field_notes[umc_cfg1_off + i] = (
                    f"umc_info.umc_config1+{i} (set bit16 ENABLE_ECC_CAPABLE)"
                )

    if args.enable_sram_ecc:
        fw = info["firmwareinfo"]
        fw_cap_off = fw["offset"] + 0x10
        old_fw_cap = u32(mod, fw_cap_off)
        new_fw_cap = old_fw_cap | ATOM_FIRMWARE_CAP_SRAM_ECC
        if new_fw_cap != old_fw_cap:
            struct.pack_into("<I", mod, fw_cap_off, new_fw_cap)
            for i in range(4):
                if mod[fw_cap_off + i] != orig[fw_cap_off + i]:
                    field_notes[fw_cap_off + i] = (
                        f"firmwareinfo.firmware_capability+{i} (set bit9 SRAM_ECC)"
                    )

    # Recalculate legacy ROM 8-bit checksum byte at 0x21
    old_csum_byte = mod[CHECKSUM_BYTE_OFFSET]
    sum_without_0x21 = (sum(mod[:legacy_size]) - old_csum_byte) & 0xFF
    new_csum_byte = (-sum_without_0x21) & 0xFF
    mod[CHECKSUM_BYTE_OFFSET] = new_csum_byte
    final_sum = sum(mod[:legacy_size]) & 0xFF
    assert final_sum == 0, f"Checksum recalc failed: 0x{final_sum:02x}"
    if new_csum_byte != old_csum_byte:
        field_notes[CHECKSUM_BYTE_OFFSET] = "legacy_header.checksum_byte (0x21)"

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(mod)

    print(f"Original ROM: {orig_path}")
    print(f"  Size:    {len(orig)} bytes")
    print(f"  SHA-256: {sha256_hex(orig)}")
    print(f"  Legacy sum(0..0x{legacy_size:x}) mod 256: 0x{info['legacy_checksum_mod256']:02x}")
    print(f"  umc_config  (0x{umc_cfg_off:x}): 0x{old_cfg:02x} -> 0x{new_cfg:02x}")
    print(f"  umc_config1 (0x{umc_cfg1_off:x}): 0x{old_cfg1:08x} -> 0x{new_cfg1:08x}")
    if args.enable_sram_ecc:
        fw = info["firmwareinfo"]
        print(
            f"  firmware_capability (0x{fw['offset'] + 0x10:x}): "
            f"0x{fw['firmware_capability']:08x} -> 0x{u32(mod, fw['offset'] + 0x10):08x}"
        )
    print(f"  Checksum byte 0x21: 0x{old_csum_byte:02x} -> 0x{new_csum_byte:02x}")
    print(f"\nPatched ROM: {out_path}")
    print(f"  Size:    {len(mod)} bytes")
    print(f"  SHA-256: {sha256_hex(mod)}")
    print(f"  Legacy sum(0..0x{legacy_size:x}) mod 256: 0x{final_sum:02x}")

    diffs = [i for i in range(len(orig)) if orig[i] != mod[i]]
    print(f"\nByte-by-byte diff ({len(diffs)} bytes changed):")
    print(f"{'Offset':>10}  {'Orig':>6}  {'New':>6}  Field")
    print("-" * 72)
    for off in diffs:
        note = field_notes.get(off, "UNEXPECTED!")
        print(f"0x{off:08x}  0x{orig[off]:02x}    0x{mod[off]:02x}    {note}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_ins = sub.add_parser("inspect", help="Inspect ROM header, ECC flags, and PSP directory")
    p_ins.add_argument("rom", help="Path to VBIOS ROM file")
    p_ins.set_defaults(func=cmd_inspect)

    p_pat = sub.add_parser("patch", help="Patch HBM2 ECC flags in a copy of the VBIOS ROM")
    p_pat.add_argument("orig_rom", help="Path to original 512 KiB VBIOS ROM file")
    p_pat.add_argument("out_rom", help="Path to output patched VBIOS ROM file")
    p_pat.add_argument(
        "--enable-sram-ecc",
        action="store_true",
        help="Also set ATOM_FIRMWARE_CAP_SRAM_ECC (0x0200) in firmwareinfo.firmware_capability",
    )
    p_pat.set_defaults(func=cmd_patch)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
