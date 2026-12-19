#!/usr/bin/env bash
# Non-persistent hardware probe testing whether Navi 12 (1002:7360, 1002:0a34)
# accepts BAR_SIZE=13 (8192 MiB) in PCI_REBAR_CTRL even when PCI_REBAR_CAP=0x700.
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

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo $0 [PCI_ADDR]" >&2
  exit 1
fi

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
LOG_FILE="${PROBE_LOG:-/tmp/bc160_rebar_hw_probe.txt}"
PP_TABLE_FILE="/etc/powerupp/navi12_unlocked.mpt.pp_table"
UMR=""
if command -v umr >/dev/null 2>&1; then
  UMR="$(command -v umr)"
elif [[ -x /usr/local/bin/umr ]]; then
  UMR="/usr/local/bin/umr"
fi

mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee "$LOG_FILE") 2>&1

echo "# Navi 12 ReBAR 8 GiB hardware probe for ${TARGET_PCI} at $(date --iso-8601=seconds)"

if [[ ! -d "$SYSFS" ]]; then
  echo "ERROR: ${SYSFS} does not exist." >&2
  exit 1
fi
VENDOR="$(cat "${SYSFS}/vendor" 2>/dev/null || echo '')"
DEVICE="$(cat "${SYSFS}/device" 2>/dev/null || echo '')"
SUBDEV="$(cat "${SYSFS}/subsystem_device" 2>/dev/null || echo '')"
if [[ "$VENDOR" != "0x1002" || "$DEVICE" != "0x7360" || "$SUBDEV" != "0x0a34" ]]; then
  echo "ERROR: Unexpected PCI IDs at ${TARGET_PCI}: vendor=${VENDOR} device=${DEVICE} subdev=${SUBDEV}" >&2
  echo "       Expected: vendor=0x1002 device=0x7360 subdev=0x0a34" >&2
  exit 1
fi
echo "OK: Verified target ${TARGET_PCI} (vendor=${VENDOR} device=${DEVICE} subdev=${SUBDEV})"

echo ""
echo "=== [1/3] Read-only Baseline (while amdgpu is bound) ==="
echo "--- lspci -vv -s ${TARGET_PCI#0000:} ---"
lspci -vv -s "${TARGET_PCI#0000:}" || true

echo "--- sysfs attributes ---"
for attr in resource0_resize resource2_resize vbios_version revision mem_info_vram_total mem_info_vis_vram_total gpu_busy_percent; do
  if [[ -r "${SYSFS}/${attr}" ]]; then
    printf "  %-24s: %s\n" "$attr" "$(cat "${SYSFS}/${attr}" 2>/dev/null || echo '<unreadable>')"
  else
    printf "  %-24s: <absent>\n" "$attr"
  fi
done

echo "--- NBIO 2.3 strap registers via umr ---"
if [[ -n "$UMR" && -x "$UMR" ]]; then
  NBIO_RAW="$(mktemp)"
  for entry in \
    "0x3480:mmRCC_BIF_STRAP0" \
    "0x34d0:mmRCC_DEV0_EPF0_STRAP2" \
    "0x34e0:mmRCC_DEV0_EPF0_STRAP8" \
    "0x379c:mmRCC_CONFIG_APER_SIZE"
  do
    addr="${entry%%:*}"
    name="${entry#*:}"
    raw="$("$UMR" --pci "$TARGET_PCI" --gfxoff 0 -r "$addr" 2>&1 || true)"
    printf "  %s  %-26s => %s\n" "$addr" "$name" "$(echo "$raw" | tr '\n' ' ')" | tee -a "$NBIO_RAW"
  done
  python3 - "$NBIO_RAW" <<'PYEOF'
import re, sys

text = open(sys.argv[1]).read()
vals = {}
for line in text.splitlines():
    m = re.match(r"\s*(0x[0-9a-fA-F]+)\s+\S+\s*=>\s*(.*)", line)
    if not m:
        continue
    nums = re.findall(r"0x[0-9a-fA-F]+", m.group(2))
    if nums:
        vals[m.group(1).lower()] = int(nums[-1], 16)

if "0x34d0" in vals:
    v = vals["0x34d0"]
    print(f"  Decoded STRAP2 (0x34d0=0x{v:08x}): STRAP_RESIZE_BAR_EN_DEV0_F0(bit8) = {(v >> 8) & 1}")
if "0x34e0" in vals:
    v = vals["0x34e0"]
    ap = (v >> 9) & 0xf
    print(f"  Decoded STRAP8 (0x34e0=0x{v:08x}): STRAP_MEM_AP_SIZE_DEV0_F0(bits[12:9]) = {ap} (0x{ap:x})")
if "0x379c" in vals:
    v = vals["0x379c"]
    print(f"  Decoded RCC_CONFIG_APER_SIZE (0x379c) = 0x{v:08x}")
PYEOF
  rm -f "$NBIO_RAW"
else
  echo "NOTE: umr not found; skipping NBIO register reads."
fi

echo ""
echo "=== [2/3] Active GPU Workload Safety Guard ==="
BUSY="$(cat "${SYSFS}/gpu_busy_percent" 2>/dev/null || echo '0')"
if [[ "$BUSY" =~ ^[0-9]+$ ]] && (( BUSY > 10 )); then
  echo "ABORT: ${TARGET_PCI} is busy (gpu_busy_percent=${BUSY}% > 10%). Stop GPU workloads and retry." >&2
  exit 2
fi
echo "OK: gpu_busy_percent=${BUSY}%"

python3 - "$TARGET_PCI" <<'PYEOF'
import os, sys

target_pci = sys.argv[1]
allowlist = {"systemd", "systemd-logind", "plasmashell", "Xwayland", "kwin_wayland", "lact-hbm", "lactd"}
targets = set()
for suffix in ("card", "render"):
    p = f"/dev/dri/by-path/pci-{target_pci}-{suffix}"
    if os.path.exists(p):
        targets.add(os.path.realpath(p))

if not targets:
    print(f"WARNING: No /dev/dri/by-path nodes found for {target_pci}.")
    sys.exit(0)

print(f"Checking open handles for: {sorted(targets)}")
blockers = []
seen = set()
for entry in os.listdir("/proc"):
    if not entry.isdigit():
        continue
    fd_dir = f"/proc/{entry}/fd"
    try:
        fds = os.listdir(fd_dir)
    except OSError:
        continue
    for fd in fds:
        try:
            tgt = os.readlink(f"{fd_dir}/{fd}")
        except OSError:
            continue
        if tgt in targets:
            try:
                comm = open(f"/proc/{entry}/comm").read().strip()
            except OSError:
                comm = "<unknown>"
            key = (entry, comm, tgt)
            if key in seen:
                continue
            seen.add(key)
            if comm in allowlist:
                print(f"  ALLOW: PID {entry} ({comm}) -> {tgt}")
            else:
                print(f"  BLOCK: PID {entry} ({comm}) -> {tgt}")
                blockers.append(key)

if blockers:
    print("\nABORT: Non-allowlisted process(es) hold the GPU. Close/stop them before running this probe:")
    for pid, comm, tgt in blockers:
        print(f"  PID {pid} ({comm}) holding {tgt}")
    sys.exit(2)

print("OK: No active workload processes holding the GPU.")
PYEOF

echo ""
echo "=== [3/3] Unbind -> PCIe Config ReBAR Probe -> Restore -> Rebind ==="
LACT_WAS_ACTIVE=0
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet lactd.service 2>/dev/null; then
  LACT_WAS_ACTIVE=1
fi
ORIG_POWER_CONTROL="$(cat "${SYSFS}/power/control" 2>/dev/null || echo 'auto')"
CLEANUP_DONE=0
PROBE_RC=0

cleanup() {
  local rc=$?
  if [[ "$CLEANUP_DONE" -eq 1 ]]; then
    return "$rc"
  fi
  CLEANUP_DONE=1
  set +e

  echo ""
  echo "--- Cleanup / Restore ---"
  if [[ -L "${SYSFS}/driver" ]]; then
    CUR_DRV="$(basename "$(readlink -f "${SYSFS}/driver")")"
  else
    CUR_DRV=""
  fi
  if [[ "$CUR_DRV" != "amdgpu" ]]; then
    echo "Rebinding ${TARGET_PCI} to amdgpu..."
    if ! echo "$TARGET_PCI" > /sys/bus/pci/drivers/amdgpu/bind; then
      echo "WARNING: Hot rebind failed (e.g. -EEXIST if a compositor held stale DRM fds). Reboot to restore cleanly."
    fi
    for _ in $(seq 1 50); do
      if [[ -e "${SYSFS}/pp_table" ]]; then
        break
      fi
      sleep 0.1
    done
  fi

  if [[ -f "$PP_TABLE_FILE" && -w "${SYSFS}/pp_table" ]]; then
    echo "Restoring pp_table from ${PP_TABLE_FILE} to ${SYSFS}/pp_table..."
    cat "$PP_TABLE_FILE" > "${SYSFS}/pp_table" || echo "WARNING: Failed to restore pp_table"
  fi

  echo "Restoring power/control to '${ORIG_POWER_CONTROL}'..."
  echo "$ORIG_POWER_CONTROL" > "${SYSFS}/power/control" || echo "WARNING: Failed to restore power/control"

  if [[ "$LACT_WAS_ACTIVE" -eq 1 ]]; then
    echo "Restarting lactd.service..."
    systemctl start lactd.service || echo "WARNING: Failed to restart lactd.service"
    sleep 1
  fi

  DRV_AFTER="<unbound>"
  if [[ -L "${SYSFS}/driver" ]]; then
    DRV_AFTER="$(basename "$(readlink -f "${SYSFS}/driver")")"
  fi
  VIS_AFTER="$(cat "${SYSFS}/mem_info_vis_vram_total" 2>/dev/null || echo '<unreadable>')"
  echo "Final state: driver=${DRV_AFTER} mem_info_vis_vram_total=${VIS_AFTER}"
  echo "Log saved to: ${LOG_FILE}"
  return "$rc"
}
trap cleanup EXIT

if [[ "$LACT_WAS_ACTIVE" -eq 1 ]]; then
  echo "Stopping lactd.service temporarily..."
  systemctl stop lactd.service
fi

echo "Pinning ${TARGET_PCI} power/control='on' (was '${ORIG_POWER_CONTROL}')..."
echo on > "${SYSFS}/power/control"

echo "Unbinding ${TARGET_PCI} from amdgpu..."
if [[ -L "${SYSFS}/driver" ]]; then
  CUR_DRV="$(basename "$(readlink -f "${SYSFS}/driver")")"
  if [[ "$CUR_DRV" != "amdgpu" ]]; then
    echo "ERROR: Unexpected driver '${CUR_DRV}' bound to ${TARGET_PCI}." >&2
    exit 1
  fi
  echo "$TARGET_PCI" > /sys/bus/pci/drivers/amdgpu/unbind
fi
sleep 0.2
if [[ -L "${SYSFS}/driver" ]]; then
  echo "ERROR: ${TARGET_PCI} is still bound to $(basename "$(readlink -f "${SYSFS}/driver")")." >&2
  exit 1
fi
echo "OK: ${TARGET_PCI} unbound."

python3 - "${SYSFS}/config" <<'PYEOF' || PROBE_RC=$?
import os, struct, sys

cfg_path = sys.argv[1]
fd = os.open(cfg_path, os.O_RDWR)

def r16(off):
    return struct.unpack("<H", os.pread(fd, 2, off))[0]

def r32(off):
    return struct.unpack("<I", os.pread(fd, 4, off))[0]

def w16(off, val):
    os.pwrite(fd, struct.pack("<H", val & 0xffff), off)

def w32(off, val):
    os.pwrite(fd, struct.pack("<I", val & 0xffffffff), off)

try:
    vid_did = r32(0x00)
    print(f"Config[0x00] VID:DID = 0x{vid_did:08x}")
    if vid_did != 0x73601002:
        print(f"ERROR: Expected 0x73601002 (device awake in D0), got 0x{vid_did:08x}. Aborting without writes.")
        sys.exit(3)

    pos = 0x100
    visited = set()
    rebar_pos = None
    for _ in range(48):
        if pos < 0x100 or pos >= 0x1000 or pos in visited:
            break
        visited.add(pos)
        hdr = r32(pos)
        if hdr == 0 or hdr == 0xffffffff:
            break
        cap_id = hdr & 0xffff
        next_ptr = (hdr >> 20) & 0xfff
        if cap_id == 0x0015:
            rebar_pos = pos
            break
        pos = next_ptr

    if rebar_pos is None:
        print("ERROR: PCI_EXT_CAP_ID_REBAR (0x0015) not found.")
        sys.exit(3)
    print(f"Found PCI_EXT_CAP_ID_REBAR (0x0015) at config offset 0x{rebar_pos:03x}")

    nbars = (r32(rebar_pos + 8) >> 5) & 0x7
    print(f"Resizable BAR count (NBARS) = {nbars}")
    bar0_entry = None
    for i in range(nbars):
        entry = rebar_pos + i * 8
        ecap = r32(entry + 4)
        ectrl = r32(entry + 8)
        bidx = ectrl & 0x7
        cur_sz = (ectrl >> 8) & 0x3f
        print(f"  entry[{i}] @ 0x{entry:03x}: BAR{bidx}, CAP=0x{ecap:08x} (sizes=0x{ecap >> 4:x}), CTRL=0x{ectrl:08x} (cur_size={cur_sz} -> {1 << cur_sz} MiB)")
        if bidx == 0:
            bar0_entry = entry

    if bar0_entry is None:
        print("ERROR: No ReBAR control entry found for BAR 0.")
        sys.exit(3)

    orig_cmd = r16(0x04)
    orig_bar0_lo = r32(0x10)
    orig_bar0_hi = r32(0x14)
    orig_cap = r32(bar0_entry + 4)
    orig_ctrl = r32(bar0_entry + 8)
    print(f"Saved: CMD=0x{orig_cmd:04x} BAR0=0x{orig_bar0_hi:08x}_{orig_bar0_lo:08x} CAP=0x{orig_cap:08x} CTRL=0x{orig_ctrl:08x}")

    if (orig_bar0_lo & 0x7) != 0x4:
        print(f"ERROR: BAR0 low flags indicate non-64-bit MMIO BAR (0x{orig_bar0_lo & 0x7:x}). Aborting without writes.")
        sys.exit(3)

    def probe_bar0():
        w32(0x10, 0xffffffff)
        w32(0x14, 0xffffffff)
        m_lo = r32(0x10)
        m_hi = r32(0x14)
        w32(0x10, orig_bar0_lo)
        w32(0x14, orig_bar0_hi)
        mask64 = (m_hi << 32) | (m_lo & ~0xf)
        size_bytes = ((~mask64) + 1) & 0xffffffffffffffff
        size_mib = size_bytes // (1024 * 1024)
        return m_hi, m_lo, size_mib

    try:
        w16(0x04, orig_cmd & ~0x0006)

        cap_mask = orig_cap >> 4
        orig_size = (orig_ctrl >> 8) & 0x3f
        bm_hi, bm_lo, base_mib = probe_bar0()
        print(f"\nBaseline: cap_mask=0x{cap_mask:x} orig_size={orig_size} ({1 << orig_size} MiB) probe_BAR0=0x{bm_hi:08x}_{bm_lo:08x} -> {base_mib} MiB")

        def try_size(sz):
            target_ctrl = (orig_ctrl & ~(0x3f << 8)) | ((sz & 0x3f) << 8)
            w32(bar0_entry + 8, target_ctrl)
            rb_ctrl = r32(bar0_entry + 8)
            rb_size = (rb_ctrl >> 8) & 0x3f
            m_hi, m_lo, mib = probe_bar0()
            print(f"  Test BAR_SIZE={sz:2d} ({1 << sz:4d} MiB): wrote CTRL=0x{target_ctrl:08x}, readback CTRL=0x{rb_ctrl:08x} (size={rb_size}), probe_BAR0=0x{m_hi:08x}_{m_lo:08x} -> {mib} MiB")
            return rb_size, mib

        print("\nProbing sizes beyond advertised cap_mask:")
        rb13, mib13 = try_size(13)
        if mib13 == 8192 and rb13 == 13:
            print("\nVERDICT: HARDWARE ACCEPTS 8192 MiB REBAR (size=13)! Use bc160_rebar DKMS or patches/linux-pci-rebar-navi12.patch.")
        else:
            rb12, mib12 = try_size(12)
            rb11, mib11 = try_size(11)
            best = max(mib13, mib12, mib11)
            if best > 1024:
                print(f"\nVERDICT: HARDWARE PARTIALLY ACCEPTS REBAR UP TO {best} MiB (8192 MiB rejected/clamped: rb13={rb13}, mib13={mib13}).")
            else:
                print(f"\nVERDICT: HARDWARE REJECTED/CLAMPED sizes > 1024 MiB (max observed={best} MiB).")
    finally:
        w32(bar0_entry + 8, orig_ctrl)
        w32(0x10, orig_bar0_lo)
        w32(0x14, orig_bar0_hi)
        w16(0x04, orig_cmd)
        v_ctrl = r32(bar0_entry + 8)
        v_lo = r32(0x10)
        v_hi = r32(0x14)
        v_cmd = r16(0x04)
        ok = (v_ctrl == orig_ctrl and v_lo == orig_bar0_lo and v_hi == orig_bar0_hi and v_cmd == orig_cmd)
        print(f"\nRestore check ({'PASS' if ok else 'MISMATCH'}): CMD=0x{v_cmd:04x} BAR0=0x{v_hi:08x}_{v_lo:08x} CTRL=0x{v_ctrl:08x}")
finally:
    os.close(fd)
PYEOF

cleanup
exit "$PROBE_RC"
