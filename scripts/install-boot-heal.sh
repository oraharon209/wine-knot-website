#!/usr/bin/env bash
# Arm a oneshot that runs after every boot and heals the shop if the wine
# list is not being served. Idempotent. The copy in /usr/local/bin survives a
# later git reset of /opt/wine-knot.
set -euo pipefail

APP_DIR="${APP_DIR:-/opt/wine-knot}"
SRC="$APP_DIR/scripts/recover.sh"

if [ "$(id -u)" -ne 0 ]; then
  echo "install-boot-heal.sh must run as root" >&2
  exit 1
fi
if [ ! -f "$SRC" ]; then
  echo "Missing $SRC" >&2
  exit 1
fi

install -m 755 "$SRC" /usr/local/bin/wine-knot-recover

cat > /etc/systemd/system/wine-knot-boot-heal.service <<EOF
[Unit]
Description=Bring the Wine Knot shop back after a reboot
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/wine-knot-recover heal
TimeoutStartSec=600

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable wine-knot-boot-heal.service
echo "Boot heal installed: wine-knot-boot-heal.service"
