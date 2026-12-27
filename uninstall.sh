#!/usr/bin/env bash
# Remove pathwatch. Keeps data in /var/lib/pathwatch and /etc/pathwatch.conf unless --purge.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }
systemctl disable --now pathwatch.timer 2>/dev/null || true
rm -f /etc/systemd/system/pathwatch.service /etc/systemd/system/pathwatch.timer /etc/logrotate.d/pathwatch
rm -rf /opt/pathwatch
systemctl daemon-reload
if [[ ${1:-} == --purge ]]; then rm -rf /var/lib/pathwatch /etc/pathwatch.conf; echo "Purged data and config."; fi
echo "pathwatch removed."
