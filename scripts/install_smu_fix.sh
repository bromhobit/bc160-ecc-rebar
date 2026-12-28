#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HELPER_SRC="${SCRIPT_DIR}/bc160-smu-fix.sh"
UNIT_SRC="${REPO_DIR}/systemd/bc160-smu-fix.service"
HELPER_DST="/usr/local/sbin/bc160-smu-fix"
UNIT_DST="/etc/systemd/system/bc160-smu-fix.service"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo: sudo $0" >&2
  exit 1
fi

for f in "$HELPER_SRC" "$UNIT_SRC"; do
  if [[ ! -f "$f" ]]; then
    echo "ERROR: Missing source file: $f" >&2
    exit 1
  fi
done

echo "=== [1/3] Install ${HELPER_DST} and ${UNIT_DST} ==="
rm -f /etc/systemd/system/multi-user.target.wants/bc160-smu-fix.service 2>/dev/null || true
install -D -m 0755 "$HELPER_SRC" "$HELPER_DST"
install -D -m 0644 "$UNIT_SRC" "$UNIT_DST"

echo "=== [2/3] Reload systemd and enable --now bc160-smu-fix.service ==="
systemctl daemon-reload
systemctl enable --now bc160-smu-fix.service

echo "=== [3/3] Status ==="
systemctl status bc160-smu-fix.service --no-pager || true
echo "DONE: bc160-smu-fix.service installed and enabled (WantedBy=graphical.target)."
