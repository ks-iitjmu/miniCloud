#!/usr/bin/env bash
# Show the state of the MiniCloud infrastructure from the host's point of view.
source "$(dirname "$0")/../lib/common.sh"

echo "== Networks";  virsh net-list --all | grep -E "Name|$MGMT_NET_NAME" || true
echo "== Pool";      virsh pool-list --all | grep -E "Name|$LIBVIRT_POOL" || true
echo "== Nodes"
printf '%-14s %-11s %-12s %-10s %s\n' DOMAIN ROLE IP STATE SSH
for entry in "${NODES[@]}"; do
  load_node "$entry"
  state=$(virsh domstate "$NODE_DOMAIN" 2>/dev/null | head -1) || true
  [[ -n $state ]] || state=absent
  if mc_ssh "$NODE_NAME" true 2>/dev/null; then ssh_ok=yes; else ssh_ok=no; fi
  printf '%-14s %-11s %-12s %-10s %s\n' "$NODE_DOMAIN" "$NODE_ROLE" "$NODE_IP" "$state" "$ssh_ok"
done
