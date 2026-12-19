#!/usr/bin/env bash
set -euo pipefail

PKG_NAME="bc160-rebar"
PKG_VER="1.0"
DKMS_SRC="/usr/src/${PKG_NAME}-${PKG_VER}"
MODPROBE_CONF="/etc/modprobe.d/90-bc160-rebar.conf"
MKINITCPIO_CONF="/etc/mkinitcpio.conf.d/90-bc160-rebar.conf"
DRACUT_CONF="/etc/dracut.conf.d/90-bc160-rebar.conf"
INITRAMFS_TOOLS_MODULES="/etc/initramfs-tools/modules"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo $0" >&2
  exit 1
fi

echo "=== [1/3] Remove modprobe and initramfs config ==="
rm -f "$MODPROBE_CONF" "$MKINITCPIO_CONF" "$DRACUT_CONF"
if [[ -f "$INITRAMFS_TOOLS_MODULES" ]]; then
  TMP_FILE="$(mktemp)"
  grep -vxF "bc160_rebar" "$INITRAMFS_TOOLS_MODULES" > "$TMP_FILE" || true
  cat "$TMP_FILE" > "$INITRAMFS_TOOLS_MODULES"
  rm -f "$TMP_FILE"
fi

echo "=== [2/3] Remove DKMS module ${PKG_NAME}/${PKG_VER} ==="
if [[ -d "/var/lib/dkms/${PKG_NAME}/${PKG_VER}" ]] && command -v dkms >/dev/null 2>&1; then
  dkms remove "${PKG_NAME}/${PKG_VER}" --all
fi
rm -rf "$DKMS_SRC"

echo "=== [3/3] Rebuild initramfs ==="
if command -v mkinitcpio >/dev/null 2>&1; then
  mkinitcpio -P
elif command -v dracut >/dev/null 2>&1; then
  dracut --regenerate-all --force
elif command -v update-initramfs >/dev/null 2>&1; then
  update-initramfs -u -k all
else
  echo "WARNING: No supported initramfs tool detected; rebuild your initramfs manually."
fi

echo "DONE: ${PKG_NAME}/${PKG_VER} removed cleanly. Reboot to restore default BAR sizing."
