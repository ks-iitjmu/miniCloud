#!/usr/bin/env bash
# Shared helpers for MiniCloud host-side scripts. Source, don't execute.
set -euo pipefail

MC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../config/cluster.conf
source "$MC_ROOT/config/cluster.conf"

STATE_DIR="$MC_ROOT/.state"          # generated artefacts (seeds, ssh_config, images)
KEY_DIR="$MC_ROOT/keys"              # all key material, never committed
SSH_CONFIG="$STATE_DIR/ssh_config"
export LIBVIRT_DEFAULT_URI="qemu:///system"

# Freshly added to the libvirt group but this shell predates it? Re-run the
# calling script under `sg libvirt` instead of forcing a logout.
if ! id -nG | grep -qw libvirt && getent group libvirt | cut -d: -f4 | tr ',' '\n' | grep -qx "$USER"; then
  exec sg libvirt -c "$(printf '%q ' "$0" "$@")"
fi

log()  { printf '\e[1;34m[%s]\e[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
ok()   { printf '\e[1;32m[ OK ]\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m[WARN]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31m[FAIL]\e[0m %s\n' "$*" >&2; exit 1; }

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null || die "missing command '$c' — run host/00-install-host-deps.sh"
  done
}

# Parse one NODES entry into NODE_* variables.
load_node() {
  IFS=: read -r NODE_NAME NODE_ROLE NODE_IP NODE_VCPUS NODE_RAM_MB NODE_DISK_GB <<<"$1"
  NODE_DOMAIN="${CLUSTER_PREFIX}-${NODE_NAME}"
  # Deterministic MAC derived from the last IP octet, e.g. 10.10.0.11 -> 52:54:00:10:00:0b
  NODE_MAC=$(printf '52:54:00:10:00:%02x' "${NODE_IP##*.}")
}

nodes_with_role() {
  local entry
  for entry in "${NODES[@]}"; do
    load_node "$entry"
    [[ -z ${1:-} || $NODE_ROLE == "$1" ]] && echo "$NODE_NAME"
  done
}

node_entry() {
  local entry
  for entry in "${NODES[@]}"; do
    [[ ${entry%%:*} == "$1" ]] && { echo "$entry"; return; }
  done
  die "unknown node '$1'"
}

indent() { sed "s/^/$(printf '%*s' "$1" '')/"; }

mc_ssh() { ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 "$@"; }
