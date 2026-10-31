#!/usr/bin/env bash
# Phase 3: push node/ code to every node and run its role setup script.
# Safe to re-run after any change under node/.   Usage: host/03-deploy.sh [node...]
source "$(dirname "$0")/../lib/common.sh"
require_cmd rsync

targets=("$@")
[[ ${#targets[@]} -gt 0 ]] || mapfile -t targets < <(nodes_with_role)

controller_ip=$(load_node "$(node_entry controller)"; echo "$NODE_IP")

for name in "${targets[@]}"; do
  load_node "$(node_entry "$name")"
  log "Deploying $NODE_ROLE code to $NODE_NAME"

  # Node-local settings derived from cluster.conf
  env_file=$(mktemp)
  cat >"$env_file" <<EOF
NODE_NAME=$NODE_NAME
NODE_ROLE=$NODE_ROLE
NODE_IP=$NODE_IP
CONTROLLER_IP=$controller_ip
MGMT_SUBNET=$MGMT_SUBNET
ADMIN_USER=$ADMIN_USER
GUEST_IMAGE_URL=$GUEST_IMAGE_URL
TENANT_BRIDGE=$TENANT_BRIDGE
EOF
  if [[ $NODE_ROLE == compute ]]; then
    echo "TENANT_PREFIX=192.168.$((TENANT_OCTET_BASE + ${NODE_NAME#compute}))" >>"$env_file"
  fi
  printf 'COMPUTE_NODES="%s"\n' "$(nodes_with_role compute | paste -sd' ')" >>"$env_file"
  compute_ips=$(for c in $(nodes_with_role compute); do load_node "$(node_entry "$c")"; echo "$NODE_IP"; done | paste -sd,)
  load_node "$(node_entry "$name")"   # restore this node's variables
  cat >>"$env_file" <<EOF
HOST_IP=$MGMT_GATEWAY
COMPUTE_IPS="$compute_ips"
TENANT_SUPERNET=$TENANT_SUPERNET
SITE_PORTS_PER_NODE=$SITE_PORTS_PER_NODE
EOF
  for entry in "${NODES[@]}"; do   # NODEIP_<name>=<ip> lookup table for node scripts
    IFS=: read -r n _ ip _ <<<"$entry"; echo "NODEIP_$n=$ip"
  done >>"$env_file"
  mc_ssh "$NODE_NAME" 'sudo install -D -m 0644 /dev/stdin /etc/minicloud/node.env' <"$env_file"
  rm -f "$env_file"

  rsync -a --delete --rsync-path="sudo rsync" -e "ssh -F $SSH_CONFIG" \
    "$MC_ROOT/node/" "$NODE_NAME:/opt/minicloud/"

  if [[ $NODE_ROLE == compute ]]; then
    # Website image: downloaded once on the host, copied over the management network
    web_img="$STATE_DIR/images/ubuntu-web-base.qcow2"
    if [[ ! -f $web_img ]]; then
      log "Downloading the Ubuntu website image"
      curl -fL --progress-bar -o "$web_img.part" "$WEB_IMAGE_URL" && mv "$web_img.part" "$web_img"
    fi
    mc_ssh "$NODE_NAME" 'sudo mkdir -p /var/lib/libvirt/images/guests'
    rsync --ignore-existing --rsync-path="sudo rsync" -e "ssh -F $SSH_CONFIG" \
      "$web_img" "$NODE_NAME:/var/lib/libvirt/images/guests/ubuntu-web-base.qcow2"
  fi
  # Same timezone as the host so log timestamps line up across the cluster
  mc_ssh "$NODE_NAME" "sudo timedatectl set-timezone $(timedatectl show -p Timezone --value) &&
    sudo chmod -R a+rX /opt/minicloud && sudo bash /opt/minicloud/$NODE_ROLE/setup.sh &&
    sudo bash /opt/minicloud/common/setup-security.sh"
  if [[ $NODE_ROLE == controller ]]; then
    # First deploy only: create the web console admin from a generated password
    [[ -f $KEY_DIR/web_admin_password ]] ||
      (umask 077; head -c 12 /dev/urandom | base64 | tr -d '/+=' >"$KEY_DIR/web_admin_password")
    mc_ssh controller 'test -s /var/lib/minicloud/web_users.json || mc-web-passwd admin --stdin' \
      <"$KEY_DIR/web_admin_password"
  fi
  ok "$NODE_NAME deployed"
done

if printf '%s\n' "${targets[@]}" | grep -qx controller; then
  load_node "$(node_entry controller)"
  ok "Web console: http://$NODE_IP:8080  (user admin, password in keys/web_admin_password)"
fi
