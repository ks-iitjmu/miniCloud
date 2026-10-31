#!/usr/bin/env bash
# Configure the controller node. Runs as root (pushed by host/03-deploy.sh). Idempotent.
set -euo pipefail
source /etc/minicloud/node.env

install -d -o "$ADMIN_USER" -g "$ADMIN_USER" /var/lib/minicloud /var/log/minicloud

for f in /opt/minicloud/controller/bin/*; do
  [[ -e $f ]] && ln -sf "$f" "/usr/local/bin/$(basename "$f")"
done

# Web console (restarted on every deploy so new code is picked up)
install -m 0644 /opt/minicloud/controller/systemd/mc-web.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable mc-web >/dev/null 2>&1
systemctl restart mc-web

echo "[$(hostname)] controller ready (web console on http://$NODE_IP:8080)"
