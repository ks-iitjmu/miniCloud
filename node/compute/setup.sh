#!/usr/bin/env bash
# Configure a compute node: tenant network, guest image pool, agent commands.
# Runs as root on the compute node (pushed by host/03-deploy.sh). Idempotent.
set -euo pipefail
source /etc/minicloud/node.env
export LIBVIRT_DEFAULT_URI=qemu:///system

GUEST_POOL=guests
GUEST_POOL_DIR=/var/lib/libvirt/images/guests
GUEST_BASE=cirros-base.qcow2

log() { echo "[$(hostname)] $*"; }

[[ -e /dev/kvm ]] || { echo "no /dev/kvm — nested virtualisation is not enabled" >&2; exit 1; }
command -v stress-ng >/dev/null || apt-get install -y -qq stress-ng >/dev/null   # load generator for demos

install -d -o "$ADMIN_USER" -g "$ADMIN_USER" /var/lib/minicloud   # pinned guest host keys

# Key injected into every guest on this node (via the NoCloud seed) so the
# operator can reach guests without passwords
if [[ ! -f /etc/minicloud/guest_key ]]; then
  ssh-keygen -q -t ed25519 -N '' -C "minicloud-guest@$(hostname)" -f /etc/minicloud/guest_key
  chown "$ADMIN_USER:$ADMIN_USER" /etc/minicloud/guest_key /etc/minicloud/guest_key.pub
  log "generated guest SSH key"
fi

# libvirt's stock 192.168.122.0/24 network is not part of our design
if virsh net-info default &>/dev/null; then
  virsh net-destroy default &>/dev/null || true
  virsh net-undefine default >/dev/null
  log "removed libvirt default network"
fi

# Tenant network: NAT bridge with port isolation (guest ports cannot talk to
# each other at L2; they can only reach the gateway)
if ! virsh net-info mc-tenant &>/dev/null; then
  cat >/tmp/mc-tenant.xml <<EOF
<network>
  <name>mc-tenant</name>
  <forward mode='nat'/>
  <bridge name='$TENANT_BRIDGE' stp='on' delay='0'/>
  <port isolated='yes'/>
  <ip address='$TENANT_PREFIX.1' netmask='255.255.255.0'>
    <dhcp><range start='$TENANT_PREFIX.10' end='$TENANT_PREFIX.200'/></dhcp>
  </ip>
</network>
EOF
  virsh net-define /tmp/mc-tenant.xml >/dev/null
  virsh net-autostart mc-tenant >/dev/null
  log "defined tenant network $TENANT_PREFIX.0/24 on $TENANT_BRIDGE"
fi
[[ $(virsh net-info mc-tenant) =~ Active:\ +yes ]] || virsh net-start mc-tenant >/dev/null

# Guest storage pool + CirrOS base image shared by all guests (CoW overlays)
if ! virsh pool-info "$GUEST_POOL" &>/dev/null; then
  virsh pool-define-as "$GUEST_POOL" dir --target "$GUEST_POOL_DIR" >/dev/null
  virsh pool-build "$GUEST_POOL" >/dev/null
  virsh pool-autostart "$GUEST_POOL" >/dev/null
fi
[[ $(virsh pool-info "$GUEST_POOL") =~ State:\ +running ]] || virsh pool-start "$GUEST_POOL" >/dev/null
if [[ ! -f $GUEST_POOL_DIR/$GUEST_BASE ]]; then
  log "downloading guest image"
  curl -fsSL -o "$GUEST_POOL_DIR/$GUEST_BASE" "$GUEST_IMAGE_URL"
  virsh pool-refresh "$GUEST_POOL" >/dev/null
fi

# Security groups = libvirt nwfilters applied to each guest NIC (re-defining
# an existing filter updates running guests immediately)
for f in /opt/minicloud/compute/secgroups/*.xml; do
  name=$(grep -oP "<filter name='\K[^']+" "$f")
  uuid=$(virsh nwfilter-dumpxml "$name" 2>/dev/null | grep -oP '<uuid>\K[^<]+' || true)
  # libvirt only accepts a redefinition that carries the existing UUID
  sed "s|<filter name='$name' chain='root'>|&<uuid>$uuid</uuid>|; s|<uuid></uuid>||" "$f" >/tmp/mc-sg.xml
  virsh nwfilter-define /tmp/mc-sg.xml >/dev/null
done
log "security groups: $(virsh nwfilter-list | awk '/mc-sg-/{print $2}' | paste -sd' ')"

# Website image (pushed by host/03-deploy.sh) becomes a backing volume
[[ -f $GUEST_POOL_DIR/ubuntu-web-base.qcow2 ]] && virsh pool-refresh "$GUEST_POOL" >/dev/null

# Website port relay: published.json -> guests (firewall set synced by setup-security.sh)
[[ -f /var/lib/minicloud/published.json ]] ||
  install -o "$ADMIN_USER" -g "$ADMIN_USER" -m 0644 <(echo '{}') /var/lib/minicloud/published.json
install -m 0644 /opt/minicloud/compute/systemd/mc-portproxy.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable mc-portproxy >/dev/null 2>&1
systemctl restart mc-portproxy

# Agent commands used by the controller over SSH
for f in /opt/minicloud/compute/bin/*; do
  ln -sf "$f" "/usr/local/bin/$(basename "$f")"
done

log "compute node ready"
