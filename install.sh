#!/usr/bin/env bash
# Install pathwatch:  sudo ./install.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo ./install.sh)"; exit 1; }
SRC="$(cd "$(dirname "$0")" && pwd)"

PKGS="curl mtr-tiny iproute2 procps util-linux"
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  # word splitting of the package list is intended
  # shellcheck disable=SC2086
  apt-get update -qq && apt-get install -y -qq $PKGS >/dev/null
elif command -v dnf >/dev/null; then
  dnf install -y -q curl mtr iproute procps-ng util-linux >/dev/null
else
  echo ">>> Unknown package manager. Install manually: curl, mtr, iproute2 (ss, ip), procps, flock"
fi

install -d -m 755 /opt/pathwatch /var/lib/pathwatch
install -m 755 "$SRC/pathwatch.sh" "$SRC/pathwatch-snapshot.sh" /opt/pathwatch/
install -m 644 "$SRC/systemd/pathwatch.service" "$SRC/systemd/pathwatch.timer" /etc/systemd/system/
install -m 644 "$SRC/logrotate/pathwatch" /etc/logrotate.d/pathwatch
systemctl daemon-reload

if [[ ! -f /etc/pathwatch.conf ]]; then
  install -m 600 "$SRC/pathwatch.conf.example" /etc/pathwatch.conf
  echo ">>> Created /etc/pathwatch.conf — edit PROBES before enabling the timer"
else
  echo ">>> /etc/pathwatch.conf already exists, left as is"
fi

cat <<'NEXT'

Next:
  1) sudo nano /etc/pathwatch.conf          # define your probes
  2) sudo /opt/pathwatch/pathwatch.sh       # test run, prints a summary
  3) sudo systemctl enable --now pathwatch.timer
NEXT
