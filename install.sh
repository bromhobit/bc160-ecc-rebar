#!/usr/bin/env bash
set -euo pipefail

PKG_NAME="bc160-rebar"
PKG_VER="1.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="${SCRIPT_DIR}/dkms"
DKMS_SRC="/usr/src/${PKG_NAME}-${PKG_VER}"
MODPROBE_CONF="/etc/modprobe.d/90-bc160-rebar.conf"
MKINITCPIO_CONF="/etc/mkinitcpio.conf.d/90-bc160-rebar.conf"
DRACUT_CONF="/etc/dracut.conf.d/90-bc160-rebar.conf"
INITRAMFS_TOOLS_MODULES="/etc/initramfs-tools/modules"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo $0" >&2
  exit 1
fi

if ! command -v dkms >/dev/null 2>&1; then
  echo "ERROR: 'dkms' is not installed. Install dkms and kernel headers first." >&2
  exit 1
fi

for f in bc160_rebar.c Makefile dkms.conf; do
  if [[ ! -f "${SRC_DIR}/${f}" ]]; then
    echo "ERROR: Missing source file: ${SRC_DIR}/${f}" >&2
    exit 1
  fi
done

echo "=== [1/5] Remove previous ${PKG_NAME}/${PKG_VER} DKMS registration (if any) ==="
if [[ -d "/var/lib/dkms/${PKG_NAME}/${PKG_VER}" ]]; then
  dkms remove "${PKG_NAME}/${PKG_VER}" --all
fi
rm -rf "$DKMS_SRC"

echo ""
echo "=== [2/5] Install clean sources to ${DKMS_SRC} ==="
install -d -m 755 "$DKMS_SRC"
install -m 644 "${SRC_DIR}/bc160_rebar.c" "${SRC_DIR}/Makefile" "${SRC_DIR}/dkms.conf" "$DKMS_SRC/"

echo ""
echo "=== [3/5] Register and build DKMS module for installed kernels with headers ==="
dkms add -m "$PKG_NAME" -v "$PKG_VER"
BUILT_COUNT=0
for kdir in /lib/modules/*/build; do
  [[ -d "$kdir" ]] || continue
  kver="$(basename "$(dirname "$kdir")")"
  echo "--- Building/installing for ${kver} ---"
  dkms install -m "$PKG_NAME" -v "$PKG_VER" -k "$kver"
  BUILT_COUNT=$((BUILT_COUNT + 1))
done
if [[ "$BUILT_COUNT" -eq 0 ]]; then
  echo "ERROR: No kernel headers found under /lib/modules/*/build." >&2
  exit 1
fi
dkms status -m "$PKG_NAME" || true
modinfo bc160_rebar 2>/dev/null | grep -E '^(filename|srcversion|vermagic):' || true

echo ""
echo "=== [4/5] Configure modprobe softdep and early initramfs loading ==="
install -d -m 755 /etc/modprobe.d
cat > "$MODPROBE_CONF" <<'EOF'
# Load BC-160 8 GiB ReBAR quirk strictly before amdgpu
softdep amdgpu pre: bc160_rebar
EOF
chmod 644 "$MODPROBE_CONF"
echo "Wrote ${MODPROBE_CONF}."

INITRAMFS_TOOL=""
if command -v mkinitcpio >/dev/null 2>&1; then
  INITRAMFS_TOOL="mkinitcpio"
  install -d -m 755 /etc/mkinitcpio.conf.d
  cat > "$MKINITCPIO_CONF" <<'EOF'
# Include BC-160 8 GiB ReBAR quirk in initramfs (loads before amdgpu)
MODULES+=(bc160_rebar)
EOF
  chmod 644 "$MKINITCPIO_CONF"
  echo "Wrote ${MKINITCPIO_CONF}."
elif command -v dracut >/dev/null 2>&1; then
  INITRAMFS_TOOL="dracut"
  install -d -m 755 /etc/dracut.conf.d
  cat > "$DRACUT_CONF" <<'EOF'
# Include BC-160 8 GiB ReBAR quirk in initramfs (loads before amdgpu)
force_drivers+=" bc160_rebar "
EOF
  chmod 644 "$DRACUT_CONF"
  echo "Wrote ${DRACUT_CONF}."
elif command -v update-initramfs >/dev/null 2>&1; then
  INITRAMFS_TOOL="initramfs-tools"
  install -d -m 755 /etc/initramfs-tools
  touch "$INITRAMFS_TOOLS_MODULES"
  if ! grep -qxF "bc160_rebar" "$INITRAMFS_TOOLS_MODULES"; then
    echo "bc160_rebar" >> "$INITRAMFS_TOOLS_MODULES"
  fi
  echo "Ensured 'bc160_rebar' is listed in ${INITRAMFS_TOOLS_MODULES}."
else
  echo "WARNING: No supported initramfs tool detected (mkinitcpio/dracut/update-initramfs)."
  echo "         Add 'bc160_rebar' to your initramfs manually so it loads before amdgpu."
fi

echo ""
echo "=== [5/5] Rebuild initramfs and verify contents ==="
case "$INITRAMFS_TOOL" in
  mkinitcpio)
    mkinitcpio -P
    if command -v lsinitcpio >/dev/null 2>&1; then
      for img in /boot/initramfs-*.img; do
        [[ -f "$img" ]] || continue
        echo "--- Checking ${img} ---"
        lsinitcpio "$img" | grep -E "bc160_rebar|90-bc160-rebar" || echo "  (not matched in ${img})"
      done
    fi
    ;;
  dracut)
    dracut --regenerate-all --force
    ;;
  initramfs-tools)
    update-initramfs -u -k all
    ;;
  *)
    echo "Skipping automatic initramfs rebuild."
    ;;
esac

echo ""
echo "DONE: ${PKG_NAME}/${PKG_VER} installed into DKMS (${BUILT_COUNT} kernel(s))."
echo "Next: reboot and verify both 8 GiB ReBAR and HBM2 ECC:"
echo "  sudo reboot"
echo "  sudo ${SCRIPT_DIR}/scripts/verify_ecc_rebar.sh"
