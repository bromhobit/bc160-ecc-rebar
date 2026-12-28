#!/usr/bin/env bash
# Prevent lactd from running `clinfo --json` (OpenCL/KFD probe).
# On AMD BC-160 (Navi 12) with VBIOS 113-D3050100-06G, OpenCL probing via KFD
# can leave SMU idle telemetry wedged at 99% / ~45 W until reboot.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo $0" >&2
  exit 1
fi

SHIM_DIR="/usr/local/lib/bc160/shim"
DROPIN_DIR="/etc/systemd/system/lactd.service.d"

install -d -m 755 "$SHIM_DIR" "$DROPIN_DIR"
cat > "${SHIM_DIR}/clinfo" <<'EOF'
#!/bin/sh
# Disabled on purpose for lactd: OpenCL/KFD probe wedges BC-160 idle state.
echo "clinfo disabled for lactd" >&2
exit 1
EOF
chmod 755 "${SHIM_DIR}/clinfo"

cat > "${DROPIN_DIR}/91-bc160-no-clinfo.conf" <<EOF
[Service]
Environment=PATH=${SHIM_DIR}:/usr/local/sbin:/usr/local/bin:/usr/bin
EOF
chmod 644 "${DROPIN_DIR}/91-bc160-no-clinfo.conf"

systemctl daemon-reload
echo "Installed ${DROPIN_DIR}/91-bc160-no-clinfo.conf."
echo "Reboot to clear any already-wedged 99% idle state."
echo "Rollback: sudo rm -rf ${SHIM_DIR} ${DROPIN_DIR}/91-bc160-no-clinfo.conf && sudo systemctl daemon-reload"
