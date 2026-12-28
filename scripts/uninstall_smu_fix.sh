#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo $0" >&2
  exit 1
fi

systemctl disable --now bc160-smu-fix.service 2>/dev/null || true
rm -f /etc/systemd/system/bc160-smu-fix.service \
      /etc/systemd/system/graphical.target.wants/bc160-smu-fix.service \
      /etc/systemd/system/multi-user.target.wants/bc160-smu-fix.service \
      /usr/local/sbin/bc160-smu-fix
systemctl daemon-reload
echo "DONE: bc160-smu-fix.service removed."
