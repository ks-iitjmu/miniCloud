#!/usr/bin/env bash
# SSH into a node with the pinned host keys: host/ssh.sh <node> [command...]
source "$(dirname "$0")/../lib/common.sh"
[[ $# -ge 1 ]] || die "usage: $0 <$(nodes_with_role | paste -sd'|')> [command...]"
exec ssh -F "$SSH_CONFIG" "$@"
