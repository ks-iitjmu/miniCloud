#!/usr/bin/env bash
set -euo pipefail
source /etc/minicloud/node.env
export LIBVIRT_DEFAULT_URI=qemu:///system

GUEST_POOL=guests
GUEST_POOL_DIR=/var/lib/libvirt/images/guests
GUEST_BASE=cirros-base.qcow2

log() { echo "[$(hostname)] $*"; }

[[ -e /dev/kvm ]] || { echo "no /dev/kvm — nested virtualisation is not enabled" >&2; exit 1; }
command -v stress-ng >/dev/null || apt-get install -y -qq stress-ng >/dev/null

install -d -o "$ADMIN_USER" -g "$ADMIN_USER" /var/lib/minicloud

if [[ ! -f /etc/minicloud/guest_key ]]; then
  ssh-keygen -q -t ed25519 -N '' -C "minicloud-guest@$(hostname)" -f /etc/minicloud/guest_key
  chown "$ADMIN_USER:$ADMIN_USER" /etc/minicloud/guest_key /etc/minicloud/guest_key.pub
  log "generated guest SSH key"
fi

if virsh net-info default &>/dev/null; then
  virsh net-destroy default &>/dev/null || true
  virsh net-undefine default >/dev/null
  log "removed libvirt default network"
fi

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

for f in /opt/minicloud/compute/secgroups/*.xml; do
  name=$(grep -oP "<filter name='\K[^']+" "$f")
  uuid=$(virsh nwfilter-dumpxml "$name" 2>/dev/null | grep -oP '<uuid>\K[^<]+' || true)
  sed "s|<filter name='$name' chain='root'>|&<uuid>$uuid</uuid>|; s|<uuid></uuid>||" "$f" >/tmp/mc-sg.xml
  virsh nwfilter-define /tmp/mc-sg.xml >/dev/null
done
log "security groups: $(virsh nwfilter-list | awk '/mc-sg-/{print $2}' | paste -sd' ')"

[[ -f $GUEST_POOL_DIR/ubuntu-web-base.qcow2 ]] && virsh pool-refresh "$GUEST_POOL" >/dev/null

[[ -f /var/lib/minicloud/published.json ]] ||
  install -o "$ADMIN_USER" -g "$ADMIN_USER" -m 0644 <(echo '{}') /var/lib/minicloud/published.json
install -m 0644 /opt/minicloud/compute/systemd/mc-portproxy.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable mc-portproxy >/dev/null 2>&1
systemctl restart mc-portproxy

for f in /opt/minicloud/compute/bin/*; do
  ln -sf "$f" "/usr/local/bin/$(basename "$f")"
done

log "compute node ready"
