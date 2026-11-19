#!/usr/bin/env bash
source "$(dirname "$0")/../lib/common.sh"

if ! sudo -n true 2>/dev/null && [[ ! -t 0 ]]; then
  warn "sudo needs a password and no terminal is attached — run this yourself: $0"
  exit 0
fi
if ! command -v iptables >/dev/null || ! sudo iptables -nL DOCKER-USER &>/dev/null; then
  ok "No DOCKER-USER chain found — nothing to fix"
  exit 0
fi

add_rule() { sudo iptables -C DOCKER-USER "$@" 2>/dev/null || sudo iptables -I DOCKER-USER "$@"; }
add_rule -i "$MGMT_BRIDGE" -j ACCEPT
add_rule -o "$MGMT_BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
add_rule -i "$TENANT_BRIDGE" -j ACCEPT
add_rule -o "$TENANT_BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
ok "DOCKER-USER allows forwarding for $MGMT_BRIDGE and $TENANT_BRIDGE"
