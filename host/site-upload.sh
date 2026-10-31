#!/usr/bin/env bash
# Upload a folder from this laptop as a website instance's content.
#   host/site-upload.sh <instance> <folder>
# Replaces everything in the guest's /var/www/html. The archive travels
# laptop -> compute node -> guest over SSH with pinned host keys at each hop.
source "$(dirname "$0")/../lib/common.sh"
[[ $# -eq 2 ]] || die "usage: $0 <instance> <folder>"
name=$1 dir=$2
[[ -d $dir ]] || die "$dir is not a folder"
[[ -f $dir/index.html ]] || warn "$dir has no index.html; visitors will see a directory error"
[[ $name =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || die "invalid instance name '$name'"

info=$(mc_ssh controller "mc show $name --json") || die "no such instance $name"
node=$(jq -r .node <<<"$info")
log "Uploading $(find "$dir" -type f | wc -l) files to $name on $node (waits for first boot to finish)"
result=$(tar -C "$dir" -cf - . | mc_ssh "$node" "mc-guest-upload $name")
[[ $(jq -r .ok <<<"$result") == true ]] || die "$(jq -r .error <<<"$result")"
ok "$name now serves $(jq -r .files <<<"$result") files"
jq -r '.urls[]? // empty' <<<"$info" | sed 's/^/    /'
