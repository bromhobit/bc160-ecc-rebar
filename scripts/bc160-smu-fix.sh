#!/usr/bin/env bash
# Re-sync AMD BC-160 (Navi 12, 1002:7360, subsys 1002:0a34) SMU pp_features
# after custom pp_table upload (e.g. apply-navi12-pp-table.service / lactd.service).
#
# On VBIOS 113-D3050100-06G + custom pp_table:
# - Clears DS_SOCCLK (bit 11) and DS_DCEFCLK (bit 13) while keeping
#   DS_GFXCLK (bit 10), GFX_ULV (bit 15), and GFXOFF (bit 17) enabled,
#   fixing the 99% / ~40 W stuck idle telemetry lock (-> 0% / ~9-10 W).
# - Re-toggles TDC (bit 24) OFF -> ON so SMU latches the custom TdcLimitGfx
#   from the uploaded pp_table instead of staying stuck on boot VBIOS 150 A.
set -euo pipefail

detect_bc160_pci() {
  local dev
  for dev in /sys/bus/pci/devices/*; do
    [[ -r "${dev}/vendor" && -r "${dev}/device" && -r "${dev}/subsystem_device" ]] || continue
    if [[ "$(cat "${dev}/vendor")" == "0x1002" && \
          "$(cat "${dev}/device")" == "0x7360" && \
          "$(cat "${dev}/subsystem_device")" == "0x0a34" ]]; then
      basename "$dev"
      return 0
    fi
  done
  return 1
}

TARGET_PCI="$(detect_bc160_pci || true)"
if [[ -z "$TARGET_PCI" ]]; then
  echo "bc160-smu-fix: no AMD BC-160 (1002:7360, subsys 0x0a34) found, skipping."
  exit 0
fi

SYSFS="/sys/bus/pci/devices/${TARGET_PCI}"
PP_FEATURES="${SYSFS}/pp_features"

if [[ ! -w "$PP_FEATURES" ]]; then
  echo "ERROR: ${PP_FEATURES} is not writable (run as root)." >&2
  exit 1
fi

# Wait for lactd to finish initial startup and custom pp_table upload if active/activating.
if command -v systemctl >/dev/null 2>&1; then
  LACT_STATE="$(systemctl is-active lactd.service 2>/dev/null || true)"
  if [[ "$LACT_STATE" == "active" || "$LACT_STATE" == "activating" ]]; then
    for _ in $(seq 1 30); do
      [[ -S /run/lactd.sock ]] && break
      sleep 0.5
    done
    sleep 2
  fi
fi

echo "bc160-smu-fix: target=${TARGET_PCI}"
echo "Before: $(head -n 1 "$PP_FEATURES")"

python3 - "$PP_FEATURES" <<'PYEOF'
import re, sys, time

path = sys.argv[1]
txt = open(path, "r", encoding="utf-8").read()
m = re.search(r"features high:\s*(0x[0-9a-fA-F]+)\s+low:\s*(0x[0-9a-fA-F]+)", txt)
if not m:
    print(f"ERROR: Could not parse pp_features header from:\n{txt[:200]}", file=sys.stderr)
    sys.exit(1)

high = int(m.group(1), 16)
low = int(m.group(2), 16)
cur_mask = (high << 32) | low

# Bits: 10=DS_GFXCLK, 11=DS_SOCCLK, 13=DS_DCEFCLK, 15=GFX_ULV, 17=GFXOFF, 24=TDC
clear_bits = (1 << 11) | (1 << 13)
set_bits = (1 << 10) | (1 << 15) | (1 << 17)
tdc_bit = 1 << 24

final_mask = (cur_mask & ~clear_bits) | set_bits
if cur_mask & tdc_bit:
    step1_mask = final_mask & ~tdc_bit
    s1 = f"0x{step1_mask:016x}"
    s2 = f"0x{final_mask:016x}"
    print(f"Parsed current mask: 0x{cur_mask:016x}")
    print(f"Writing step 1 (sync DS/GFXOFF, clear TDC bit 24): {s1}")
    with open(path, "w", encoding="utf-8") as f:
        f.write(s1 + "\n")
    time.sleep(0.2)
    print(f"Writing step 2 (re-enable TDC bit 24):             {s2}")
    with open(path, "w", encoding="utf-8") as f:
        f.write(s2 + "\n")
else:
    s_only = f"0x{final_mask:016x}"
    print(f"Parsed current mask: 0x{cur_mask:016x} (TDC bit 24 already disabled)")
    print(f"Writing mask:                                      {s_only}")
    with open(path, "w", encoding="utf-8") as f:
        f.write(s_only + "\n")
PYEOF

sleep 1
echo "After : $(head -n 1 "$PP_FEATURES")"
BUSY="$(cat "${SYSFS}/gpu_busy_percent" 2>/dev/null || echo 'n/a')"
echo "gpu_busy_percent: ${BUSY}%"
for f in freq1_input in0_input power1_average; do
  for p in "${SYSFS}"/hwmon/hwmon*/"${f}"; do
    [[ -r "$p" ]] && echo "${f}: $(cat "$p" 2>/dev/null || echo 'n/a')"
  done
done
