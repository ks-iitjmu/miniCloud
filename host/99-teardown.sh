#!/usr/bin/env bash
# Destroy all MiniCloud VMs, disks and the management network.
# Keeps keys/ and the downloaded base image so a rebuild is fast.
#   --yes    skip confirmation
#   --purge  also delete the storage pool and base image
source "$(dirname "$0")/../lib/common.sh"

yes=0 purge=0
for a in "$@"; do
  case $a in --yes) yes=1 ;; --purge) purge=1 ;; *) die "unknown option $a" ;; esac
done
if [[ $yes -eq 0 ]]; then
  read -rp "Destroy all MiniCloud nodes? [y/N] " r
  [[ $r == [yY] ]] || exit 0
fi

for entry in "${NODES[@]}"; do
  load_node "$entry"
  if virsh dominfo "$NODE_DOMAIN" &>/dev/null; then
    log "Removing $NODE_DOMAIN"
    virsh destroy "$NODE_DOMAIN" &>/dev/null || true
    virsh undefine "$NODE_DOMAIN" --nvram &>/dev/null || virsh undefine "$NODE_DOMAIN" >/dev/null
  fi
  for v in "$NODE_DOMAIN.qcow2" "$NODE_DOMAIN-seed.iso"; do
    virsh vol-delete --pool "$LIBVIRT_POOL" "$v" &>/dev/null || true
  done
done

if virsh net-info "$MGMT_NET_NAME" &>/dev/null; then
  log "Removing network $MGMT_NET_NAME"
  virsh net-destroy "$MGMT_NET_NAME" &>/dev/null || true
  virsh net-undefine "$MGMT_NET_NAME" >/dev/null
fi

if [[ $purge -eq 1 ]] && virsh pool-info "$LIBVIRT_POOL" &>/dev/null; then
  log "Purging pool $LIBVIRT_POOL"
  virsh vol-delete --pool "$LIBVIRT_POOL" "$BASE_IMAGE_NAME" &>/dev/null || true
  virsh pool-destroy "$LIBVIRT_POOL" &>/dev/null || true
  virsh pool-delete "$LIBVIRT_POOL" &>/dev/null || true
  virsh pool-undefine "$LIBVIRT_POOL" >/dev/null
fi

rm -rf "$STATE_DIR/seed"
ok "Teardown complete"
