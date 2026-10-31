#!/usr/bin/env bash
# Expose published MiniCloud websites to the local network (Wi-Fi/LAN).
#   host/sites-proxy.sh          start (or refresh) the relay
#   host/sites-proxy.sh --stop   stop exposing websites
#
# A user-level systemd service relays laptop ports 8N01..8N10 to computeN's
# management IP, where mc-portproxy relays them on to the guest:
#   phone -> laptop:8101 -> compute1 10.10.0.11:8101 -> guest:80
# Only ports a site has been published on answer; the rest are refused by the
# compute node's firewall.
source "$(dirname "$0")/../lib/common.sh"

UNIT=minicloud-sites.service
UNIT_FILE="$HOME/.config/systemd/user/$UNIT"
RULES="$STATE_DIR/sites-proxy.json"

if [[ ${1:-} == --stop ]]; then
  systemctl --user disable --now "$UNIT" 2>/dev/null || true
  ok "website relay stopped; sites are no longer reachable from the LAN"
  exit 0
fi

# Port map: laptop port -> same port on the compute node that owns it
ranges=()
{
  echo "{"
  first=1
  for c in $(nodes_with_role compute); do
    load_node "$(node_entry "$c")"
    n=${NODE_NAME#compute}
    lo=$((8000 + 100 * n + 1)) hi=$((8000 + 100 * n + SITE_PORTS_PER_NODE))
    ranges+=("$lo:$hi")
    for p in $(seq "$lo" "$hi"); do
      ((first)) || echo ","
      first=0
      printf '  "%s": {"host": "%s", "port": %s, "instance": "%s"}' "$p" "$NODE_IP" "$p" "$NODE_NAME"
    done
  done
  echo
  echo "}"
} >"$RULES"

mkdir -p "$(dirname "$UNIT_FILE")"
cat >"$UNIT_FILE" <<EOF
[Unit]
Description=MiniCloud website relay (LAN -> compute nodes)

[Service]
ExecStart=/usr/bin/python3 $MC_ROOT/node/common/bin/mc-portproxy $RULES --bind 0.0.0.0
Restart=on-failure

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable "$UNIT" >/dev/null 2>&1
systemctl --user restart "$UNIT"

# Tell the controller which address to print in website URLs
lan_ip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' || true)
lan_dev=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' || true)
lan_net=$(ip -o -4 addr show dev "$lan_dev" 2>/dev/null | awk '{print $4}' | head -1)
[[ -n $lan_ip ]] && mc_ssh controller "echo $lan_ip > /var/lib/minicloud/public_host"
ok "website relay running: ports ${ranges[*]} -> compute nodes"
echo "    sites open at http://${lan_ip:-<laptop-ip>}:<port> from devices on your network"

# Host firewall: only the LAN may reach the relay ports
if systemctl is-active --quiet ufw; then
  net=$(python3 -c "import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)" "$lan_net")
  missing=()
  for r in "${ranges[@]}"; do
    sudo -n ufw status 2>/dev/null | grep -q "^${r}/tcp .*ALLOW.*$net" || missing+=("$r")
  done
  if ((${#missing[@]})); then
    warn "ufw is active. Allow the website ports from your LAN ($net) once with:"
    for r in "${missing[@]}"; do echo "    sudo ufw allow from $net to any port $r proto tcp"; done
  fi
fi
