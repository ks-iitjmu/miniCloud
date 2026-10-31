#!/usr/bin/env bash
# Phase 2: generate key material, build cloud-init seeds and boot the
# controller + compute VMs (nested KVM enabled via host-passthrough CPU).
source "$(dirname "$0")/../lib/common.sh"
require_cmd virsh virt-install cloud-localds ssh-keygen curl

SEED_DIR="$STATE_DIR/seed"
mkdir -p "$STATE_DIR/images" "$SEED_DIR"

# ---- Keys ---------------------------------------------------------------------
# host_admin      : operator (this laptop) -> every node
# controller_id   : controller -> compute nodes only (least privilege)
# hostkeys/<node> : pre-generated SSH *host* keys, so known_hosts is pinned
#                   before first boot and nobody ever has to trust-on-first-use
ensure_keys() {
  mkdir -p "$KEY_DIR/hostkeys"
  chmod 700 "$KEY_DIR"
  [[ -f $KEY_DIR/host_admin ]] ||
    ssh-keygen -q -t ed25519 -N '' -C "minicloud-host-admin" -f "$KEY_DIR/host_admin"
  [[ -f $KEY_DIR/controller_id ]] ||
    ssh-keygen -q -t ed25519 -N '' -C "minicloud-controller" -f "$KEY_DIR/controller_id"
  # Console-only password (SSH password auth is disabled) for emergency `virsh console`
  [[ -f $KEY_DIR/console_password ]] ||
    (umask 077; head -c 12 /dev/urandom | base64 >"$KEY_DIR/console_password")

  local entry
  for entry in "${NODES[@]}"; do
    load_node "$entry"
    [[ -f $KEY_DIR/hostkeys/$NODE_NAME ]] ||
      ssh-keygen -q -t ed25519 -N '' -C "root@$NODE_NAME" -f "$KEY_DIR/hostkeys/$NODE_NAME"
  done
}

known_hosts_for() {   # $1 = role filter ("" for all)
  local entry
  for entry in "${NODES[@]}"; do
    load_node "$entry"
    [[ -z $1 || $NODE_ROLE == "$1" ]] || continue
    echo "$NODE_NAME,$NODE_IP $(cut -d' ' -f1,2 "$KEY_DIR/hostkeys/$NODE_NAME.pub")"
  done
}

write_ssh_config() {
  known_hosts_for "" >"$STATE_DIR/known_hosts"
  : >"$SSH_CONFIG"
  local entry
  for entry in "${NODES[@]}"; do
    load_node "$entry"
    cat >>"$SSH_CONFIG" <<EOF
Host $NODE_NAME
  HostName $NODE_IP
  User $ADMIN_USER
  IdentityFile $KEY_DIR/host_admin
  IdentitiesOnly yes
  UserKnownHostsFile $STATE_DIR/known_hosts
  StrictHostKeyChecking yes

EOF
  done
}

# ---- Base image -----------------------------------------------------------------
upload_vol() {   # $1 = local file, $2 = volume name
  virsh vol-info --pool "$LIBVIRT_POOL" "$2" &>/dev/null &&
    virsh vol-delete --pool "$LIBVIRT_POOL" "$2" >/dev/null
  virsh vol-create-as "$LIBVIRT_POOL" "$2" "$(stat -c %s "$1")" --format raw >/dev/null
  virsh vol-upload --pool "$LIBVIRT_POOL" "$2" "$1"
}

ensure_base_image() {
  local img="$STATE_DIR/images/$BASE_IMAGE_NAME"
  if [[ ! -f $img ]]; then
    log "Downloading Ubuntu cloud image"
    curl -fL --progress-bar -o "$img.part" "$BASE_IMAGE_URL"
    mv "$img.part" "$img"
  fi
  if ! virsh vol-info --pool "$LIBVIRT_POOL" "$BASE_IMAGE_NAME" &>/dev/null; then
    log "Uploading base image into pool $LIBVIRT_POOL"
    upload_vol "$img" "$BASE_IMAGE_NAME"
    virsh pool-refresh "$LIBVIRT_POOL" >/dev/null
  fi
}

# ---- cloud-init -------------------------------------------------------------------
render_user_data() {
  local packages="nftables, fail2ban, auditd, sysstat, jq, rsync"
  [[ $NODE_ROLE == compute ]] &&
    packages+=", qemu-system-x86, qemu-utils, libvirt-daemon-system, libvirt-clients, virtinst, cloud-image-utils"

  cat <<EOF
#cloud-config
hostname: $NODE_NAME
fqdn: $NODE_NAME.$CLUSTER_DOMAIN
manage_etc_hosts: false
disable_root: true
ssh_pwauth: false
ssh_deletekeys: true
ssh_genkeytypes: [ed25519]   # already supplied below, so nothing is regenerated
ssh_keys:
  ed25519_private: |
$(indent 4 <"$KEY_DIR/hostkeys/$NODE_NAME")
  ed25519_public: $(cut -d' ' -f1,2 "$KEY_DIR/hostkeys/$NODE_NAME.pub")

users:
  - name: $ADMIN_USER
    groups: [sudo, adm]
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: false
    ssh_authorized_keys:
      - $(cat "$KEY_DIR/host_admin.pub")
EOF
  [[ $NODE_ROLE == compute ]] && echo "      - $(cat "$KEY_DIR/controller_id.pub")"

  cat <<EOF
chpasswd:
  expire: false
  users:
    - {name: $ADMIN_USER, password: "$(cat "$KEY_DIR/console_password")", type: text}

package_update: true
packages: [$packages]

write_files:
  - path: /etc/ssh/sshd_config.d/10-minicloud-hardening.conf
    permissions: "0644"
    content: |
      # MiniCloud SSH policy: keys only, single admin user, short grace period
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
      PubkeyAuthentication yes
      AllowUsers $ADMIN_USER
      MaxAuthTries 3
      LoginGraceTime 30
      X11Forwarding no
      LogLevel VERBOSE
  - path: /etc/hosts
    content: |
      127.0.0.1 localhost
$(for e in "${NODES[@]}"; do IFS=: read -r n _ ip _ <<<"$e"; echo "      $ip $n.$CLUSTER_DOMAIN $n"; done)
EOF

  if [[ $NODE_ROLE == controller ]]; then
    cat <<EOF
  - path: /home/$ADMIN_USER/.ssh/id_ed25519
    owner: $ADMIN_USER:$ADMIN_USER
    permissions: "0600"
    defer: true
    content: |
$(indent 6 <"$KEY_DIR/controller_id")
  - path: /home/$ADMIN_USER/.ssh/id_ed25519.pub
    owner: $ADMIN_USER:$ADMIN_USER
    permissions: "0644"
    defer: true
    content: $(cat "$KEY_DIR/controller_id.pub")
  - path: /home/$ADMIN_USER/.ssh/known_hosts
    owner: $ADMIN_USER:$ADMIN_USER
    permissions: "0644"
    defer: true
    content: |
$(known_hosts_for compute | indent 6)
  - path: /home/$ADMIN_USER/.ssh/config
    owner: $ADMIN_USER:$ADMIN_USER
    permissions: "0600"
    defer: true
    content: |
      Host compute*
        User $ADMIN_USER
        IdentityFile ~/.ssh/id_ed25519
        IdentitiesOnly yes
        StrictHostKeyChecking yes
        ConnectTimeout 5
EOF
  fi

  echo "runcmd:"
  [[ $NODE_ROLE == compute ]] && echo "  - usermod -aG libvirt,kvm $ADMIN_USER"
  cat <<EOF
  - systemctl restart ssh
  - mkdir -p /var/log/minicloud
  - echo "$NODE_ROLE" > /etc/minicloud-role
EOF
}

render_network_config() {
  cat <<EOF
version: 2
ethernets:
  mgmt0:
    match: {macaddress: "$NODE_MAC"}
    set-name: mgmt0
    addresses: [$NODE_IP/$MGMT_PREFIX_LEN]
    routes: [{to: default, via: $MGMT_GATEWAY}]
    nameservers: {addresses: [$MGMT_GATEWAY], search: [$CLUSTER_DOMAIN]}
EOF
}

os_variant() {
  if osinfo-query os short-id=ubuntu24.04 2>/dev/null | grep -q ubuntu24.04; then
    echo ubuntu24.04
  else
    echo linux2022
  fi
}

create_node() {
  if virsh dominfo "$NODE_DOMAIN" &>/dev/null; then
    ok "$NODE_DOMAIN already exists — skipping"
    return
  fi
  log "Building $NODE_DOMAIN ($NODE_ROLE, $NODE_IP, ${NODE_VCPUS}vCPU, ${NODE_RAM_MB}MB, ${NODE_DISK_GB}G)"

  local dir="$SEED_DIR/$NODE_NAME"
  mkdir -p "$dir"
  render_user_data >"$dir/user-data"
  render_network_config >"$dir/network-config"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$NODE_DOMAIN-$(date +%s)" "$NODE_NAME" >"$dir/meta-data"
  chmod 600 "$dir/user-data"   # contains private keys
  cloud-localds --network-config="$dir/network-config" "$dir/seed.iso" "$dir/user-data" "$dir/meta-data"
  upload_vol "$dir/seed.iso" "$NODE_DOMAIN-seed.iso"

  # Copy-on-write overlay on top of the shared base image
  virsh vol-info --pool "$LIBVIRT_POOL" "$NODE_DOMAIN.qcow2" &>/dev/null ||
    virsh vol-create-as "$LIBVIRT_POOL" "$NODE_DOMAIN.qcow2" "${NODE_DISK_GB}G" \
      --format qcow2 --backing-vol "$BASE_IMAGE_NAME" --backing-vol-format qcow2 >/dev/null

  virt-install \
    --name "$NODE_DOMAIN" \
    --memory "$NODE_RAM_MB" --vcpus "$NODE_VCPUS" \
    --cpu host-passthrough \
    --osinfo "$(os_variant)" \
    --disk "vol=$LIBVIRT_POOL/$NODE_DOMAIN.qcow2,bus=virtio" \
    --disk "vol=$LIBVIRT_POOL/$NODE_DOMAIN-seed.iso,device=cdrom" \
    --network "network=$MGMT_NET_NAME,model=virtio,mac=$NODE_MAC" \
    --graphics none --console pty,target_type=serial \
    --import --noautoconsole --autostart >/dev/null
  ok "$NODE_DOMAIN started"
}

wait_for_node() {
  log "Waiting for SSH on $NODE_NAME ($NODE_IP)"
  local i
  for i in $(seq 1 120); do
    mc_ssh "$NODE_NAME" true 2>/dev/null && break
    sleep 5
  done
  mc_ssh "$NODE_NAME" true || die "$NODE_NAME never became reachable (try: virsh console $NODE_DOMAIN)"
  log "Waiting for cloud-init on $NODE_NAME (package install takes a few minutes)"
  local status
  status=$(mc_ssh "$NODE_NAME" 'cloud-init status --wait --long' 2>&1 || true)
  if grep -q 'status: done' <<<"$status"; then
    ok "$NODE_NAME bootstrapped"
  else
    warn "$NODE_NAME cloud-init did not finish cleanly:"; echo "$status" >&2
  fi
}

# ---- Main -------------------------------------------------------------------------
virsh net-info "$MGMT_NET_NAME" &>/dev/null || die "run host/01-create-networks.sh first"
ensure_keys
write_ssh_config
ensure_base_image
for entry in "${NODES[@]}"; do load_node "$entry"; create_node; done
for entry in "${NODES[@]}"; do load_node "$entry"; wait_for_node; done

ok "Cluster is up. SSH in with: host/ssh.sh controller"
