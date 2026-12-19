#!/usr/bin/env bash
# Read-only verification of HBM2 ECC and 8 GiB Resizable BAR on AMD BC-160 (Navi 12, 1002:7360).
# SAFETY: Never writes SPI flash, never modifies GPU registers, never unbinds amdgpu.
set -euo pipefail

detect_target_pci() {
  local dev
  for dev in /sys/bus/pci/devices/*; do
    [[ -r "${dev}/vendor" && -r "${dev}/device" ]] || continue
    if [[ "$(cat "${dev}/vendor")" == "0x1002" && "$(cat "${dev}/device")" == "0x7360" ]]; then
      basename "$dev"
      return 0
    fi
  done
  return 1
}

if [[ $# -ge 1 ]]; then
  TARGET_PCI="$1"
else
  TARGET_PCI="$(detect_target_pci || true)"
  if [[ -z "$TARGET_PCI" ]]; then
    echo "ERROR: No AMD Navi 12 (1002:7360) PCI device found. Pass PCI address explicitly (e.g. 0000:03:00.0)." >&2
    exit 1
  fi
fi

SYSFS="/sys/bus/pci/devices/${TARGET_PCI}"
if [[ ! -d "$SYSFS" ]]; then
  echo "ERROR: ${SYSFS} does not exist." >&2
  exit 1
fi

VENDOR="$(cat "${SYSFS}/vendor" 2>/dev/null || echo '')"
DEVICE="$(cat "${SYSFS}/device" 2>/dev/null || echo '')"
if [[ "$VENDOR" != "0x1002" || "$DEVICE" != "0x7360" ]]; then
  echo "ERROR: ${TARGET_PCI} is ${VENDOR}:${DEVICE}, expected 0x1002:0x7360 (Navi 12)." >&2
  exit 1
fi

UMR=""
if command -v umr >/dev/null 2>&1; then
  UMR="$(command -v umr)"
elif [[ -x /usr/local/bin/umr ]]; then
  UMR="/usr/local/bin/umr"
fi

echo "# BC-160 (Navi 12) ECC & ReBAR verification for ${TARGET_PCI} at $(date -Iseconds)"

echo ""
echo "=== [1/4] PCIe Enumeration ==="
lspci -nn -s "${TARGET_PCI#0000:}" || lspci -nn -s "$TARGET_PCI" || true

echo ""
echo "=== [2/4] Kernel Log (bc160_rebar / VRAM / amdgpu) ==="
read_klog() {
  if dmesg >/dev/null 2>&1; then
    dmesg
  elif command -v journalctl >/dev/null 2>&1; then
    journalctl -b -k --no-pager
  fi
}
read_klog | grep -iE "bc160_rebar|${TARGET_PCI}|Detected VRAM" | tail -n 60 || true

echo ""
echo "=== [3/4] Sysfs & ReBAR Status (${SYSFS}) ==="
VRAM_TOTAL=""
VIS_VRAM_TOTAL=""
for attr in revision vbios_version subsystem_vendor subsystem_device mem_info_vram_total mem_info_vis_vram_total resource0_resize resource2_resize; do
  if [[ -r "${SYSFS}/${attr}" ]]; then
    val="$(cat "${SYSFS}/${attr}" 2>/dev/null || echo '<unreadable>')"
    printf "  %-24s: %s\n" "$attr" "$val"
    if [[ "$attr" == "mem_info_vram_total" ]]; then VRAM_TOTAL="$val"; fi
    if [[ "$attr" == "mem_info_vis_vram_total" ]]; then VIS_VRAM_TOTAL="$val"; fi
  else
    printf "  %-24s: <absent>\n" "$attr"
  fi
done
if [[ -r "${SYSFS}/ras/features" ]]; then
  printf "  %-24s: %s\n" "ras/features" "$(cat "${SYSFS}/ras/features" 2>/dev/null || echo '<unreadable>')"
else
  printf "  %-24s: %s\n" "ras/features" "<absent (expected on Navi 12 Linux amdgpu)>"
fi

echo ""
echo "=== ReBAR Verdict ==="
if [[ "$VIS_VRAM_TOTAL" =~ ^[0-9]+$ && "$VRAM_TOTAL" =~ ^[0-9]+$ ]]; then
  VIS_MIB=$((VIS_VRAM_TOTAL / 1048576))
  TOT_MIB=$((VRAM_TOTAL / 1048576))
  if (( VIS_MIB >= 8000 )); then
    echo "VERDICT: REBAR 8 GiB ENABLED (visible=${VIS_MIB} MiB / total=${TOT_MIB} MiB)"
  else
    echo "VERDICT: REBAR NOT AT 8 GiB (visible=${VIS_MIB} MiB / total=${TOT_MIB} MiB)"
  fi
else
  echo "VERDICT: INCONCLUSIVE (mem_info_vis_vram_total=${VIS_VRAM_TOTAL:-<absent>}, mem_info_vram_total=${VRAM_TOTAL:-<absent>})"
fi

echo ""
echo "=== [4/4] Hardware ECC Registers (via umr) ==="
if [[ -z "$UMR" ]]; then
  echo "NOTE: 'umr' not found; skipping direct MMIO ECC register check."
  echo "      Install umr and re-run with sudo to verify 0x59a04 / 0x50124 / 0x1c850."
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "NOTE: Run with sudo to read hardware ECC registers via umr."
  exit 0
fi

RAW_FILE="$(mktemp)"
trap 'rm -f "$RAW_FILE"' EXIT
for entry in \
  "0x59a04:DWORD 0x16681 (SMUIO ECC gate; GPUINIT tests bit 31)" \
  "0x50c18:DWORD 0x14306 (UMCCH0_0_UmcLocalCap; often 0xffffffff over BAR5)" \
  "0x5014c:DWORD 0x14053 (UMCCH0_0_EccCtrl; often 0xffffffff over BAR5)" \
  "0x50124:DWORD 0x14049 (GPUINIT sets bit 11 = 0x800 when ECC on)" \
  "0x5413c:DWORD 0x1504f (GPUINIT sets bits 0x402; often 0xffffffff over BAR5)" \
  "0x1c850:DWORD 0x7214  (DF ch0 ECC bits [2:1])"
do
  addr="${entry%%:*}"
  desc="${entry#*:}"
  raw="$("$UMR" --pci "$TARGET_PCI" --gfxoff 0 -r "$addr" 2>&1 || true)"
  printf "%s  %s  =>  %s\n" "$addr" "$desc" "$(echo "$raw" | tr '\n' ' ')" | tee -a "$RAW_FILE"
done

python3 - "$RAW_FILE" <<'PYEOF'
import re, sys

text = open(sys.argv[1]).read()
stock = {
    "0x59a04": (0x00000404, "bit31=0"),
    "0x50c18": (0xffffffff, "BAR5 blocked"),
    "0x5014c": (0xffffffff, "BAR5 blocked"),
    "0x50124": (0x00009011, "bit11=0"),
    "0x5413c": (0xffffffff, "BAR5 blocked"),
    "0x1c850": (0x3bce0e08, "bits[2:1]=0b00"),
}
vals = {}
print("\nDecoded comparison vs stock BC-160 (113-D3050301-X00):")
for line in text.splitlines():
    m = re.match(r"(0x[0-9a-fA-F]+)\s+.*=>\s*(.*)", line)
    if not m:
        continue
    addr, rhs = m.group(1).lower(), m.group(2)
    vm = re.search(r"0x([0-9a-fA-F]{8})", rhs) or re.search(r"=>\s*([0-9a-fA-F]{8})\b", rhs)
    if not vm:
        print(f"  {addr}: COULD NOT PARSE ({rhs.strip()})")
        continue
    val = int(vm.group(1), 16)
    vals[addr] = val
    sval, sdesc = stock.get(addr, (None, ""))
    sstr = f"0x{sval:08x} ({sdesc})" if sval is not None else "n/a"
    if addr == "0x59a04":
        dec = f"bit31={(val>>31)&1} ({'GATE CLOSED' if (val>>31)&1 else 'GATE OPEN'})"
    elif addr == "0x50124":
        dec = f"bit11={(val>>11)&1} (expect 1 when ECC on)"
    elif addr == "0x1c850":
        dec = f"bits[2:1]=0b{(val>>1)&3:02b} (expect 0b11 when DF ECC on)"
    elif val == 0xffffffff:
        dec = "0xffffffff (not readable over host BAR5)"
    else:
        dec = f"raw=0x{val:08x}"
    print(f"  {addr}: NOW=0x{val:08x} [{dec}]  |  STOCK={sstr}")

v50124 = vals.get("0x50124")
v1c850 = vals.get("0x1c850")
ok_50124 = (v50124 is not None and v50124 != 0xffffffff)
ok_1c850 = (v1c850 is not None and v1c850 != 0xffffffff)

print("\n=== Hardware ECC Verdict ===")
if ok_50124 and ok_1c850:
    b11 = (v50124 >> 11) & 1
    df_ecc = (v1c850 >> 1) & 3
    if b11 == 1 and df_ecc == 3:
        print("VERDICT: ECC ENABLED (0x50124 bit11=1 AND 0x1c850 bits[2:1]=0b11)")
    elif b11 == 0 and df_ecc == 0:
        print("VERDICT: ECC NOT ENABLED (0x50124 bit11=0 AND 0x1c850 bits[2:1]=0b00)")
    else:
        print(f"VERDICT: INCONCLUSIVE (0x50124 bit11={b11}, 0x1c850 bits[2:1]=0b{df_ecc:02b})")
else:
    print(
        f"VERDICT: INCONCLUSIVE "
        f"(0x50124={None if v50124 is None else hex(v50124)}, "
        f"0x1c850={None if v1c850 is None else hex(v1c850)})"
    )
PYEOF
