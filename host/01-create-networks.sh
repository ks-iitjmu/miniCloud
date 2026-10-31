#!/usr/bin/env bash
# Phase 1: create the management network (libvirt NAT bridge) and storage pool.
source "$(dirname "$0")/../lib/common.sh"
require_cmd virsh

mkdir -p "$STATE_DIR"

# ---- Management network -------------------------------------------------------
if virsh net-info "$MGMT_NET_NAME" &>/dev/null; then
  ok "network $MGMT_NET_NAME already exists"
else
  log "Defining management network $MGMT_NET_NAME ($MGMT_SUBNET on $MGMT_BRIDGE)"
  xml="$STATE_DIR/$MGMT_NET_NAME.xml"
  {
    echo "<network>"
    echo "  <name>$MGMT_NET_NAME</name>"
    echo "  <bridge name='$MGMT_BRIDGE' stp='on' delay='0'/>"
    echo "  <forward mode='nat'/>"          # nodes reach the internet for apt only
    echo "  <domain name='$CLUSTER_DOMAIN' localOnly='yes'/>"
    echo "  <dns>"
    for entry in "${NODES[@]}"; do
      load_node "$entry"
      echo "    <host ip='$NODE_IP'><hostname>$NODE_NAME</hostname></host>"
    done
    echo "  </dns>"
    # No <dhcp>: every node gets a static address from cloud-init
    echo "  <ip address='$MGMT_GATEWAY' prefix='$MGMT_PREFIX_LEN'/>"
    echo "</network>"
  } >"$xml"
  virsh net-define "$xml"
  virsh net-autostart "$MGMT_NET_NAME"
fi
[[ $(virsh net-info "$MGMT_NET_NAME") =~ Active:\ +yes ]] || virsh net-start "$MGMT_NET_NAME"

# ---- Storage pool --------------------------------------------------------------
if virsh pool-info "$LIBVIRT_POOL" &>/dev/null; then
  ok "storage pool $LIBVIRT_POOL already exists"
else
  log "Creating storage pool $LIBVIRT_POOL at $LIBVIRT_POOL_DIR"
  virsh pool-define-as "$LIBVIRT_POOL" dir --target "$LIBVIRT_POOL_DIR"
  virsh pool-build "$LIBVIRT_POOL"
  virsh pool-autostart "$LIBVIRT_POOL"
fi
[[ $(virsh pool-info "$LIBVIRT_POOL") =~ State:\ +running ]] || virsh pool-start "$LIBVIRT_POOL"

# ---- Docker coexistence ------------------------------------------------------------
# Docker sets the iptables FORWARD policy to DROP, which silently kills libvirt NAT.
"$MC_ROOT/host/fix-docker-forward.sh"

ok "Networking ready:"
virsh net-list --all
