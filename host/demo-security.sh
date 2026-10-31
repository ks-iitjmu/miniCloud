#!/usr/bin/env bash
# End-to-end security demonstration, run from the operator host.
#   1. SSH policy          password logins refused, keys only
#   2. Management plane    nodes cannot SSH to each other (nftables)
#   3. Security groups     guest isolation matrix (nwfilter + port isolation + nftables)
#   4. Brute force         fail2ban bans the attacker; scheduler drops the node
#   5. Audit               tampering with /etc/passwd is recorded
#   6. Resource exhaustion monitor raises an alert
#   7. Central report      everything above, as seen in the controller's security log
# Transcript saved to docs/logs/. NO_PAUSE=1 runs straight through.
source "$(dirname "$0")/../lib/common.sh"
set +e

mkdir -p "$MC_ROOT/docs/logs"
OUT="$MC_ROOT/docs/logs/demo-security-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee >(sed 's/\x1b\[[0-9;]*m//g' >"$OUT")) 2>&1

banner() { printf '\n\033[1;36m==== %s ====\033[0m\n' "$*"; }
step()   { printf '\033[1m$ %s\033[0m\n' "$*"; }
pause()  { [[ -t 0 && ${NO_PAUSE:-0} != 1 ]] && read -rp "  [enter] to continue " _ </dev/tty; }
on()     { local n=$1; shift; mc_ssh "$n" "$@"; }
ctrl_ip=$(load_node "$(node_entry controller)"; echo "$NODE_IP")
c1_ip=$(load_node "$(node_entry compute1)"; echo "$NODE_IP")
since=$(mc_ssh controller "date --iso-8601=seconds")   # report only this run's events

banner "1. SSH policy: keys only"
step "ssh -o PubkeyAuthentication=no cloudadmin@controller   (password attempt)"
ssh -F "$SSH_CONFIG" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
  -o BatchMode=yes controller true 2>&1 | tail -1
step "effective sshd settings on compute1"
on compute1 "sudo sshd -T | grep -E '^(passwordauthentication|permitrootlogin|allowusers|maxauthtries) '"
pause

banner "2. Management plane: no lateral movement between nodes"
step "compute2 -> compute1:22"
on compute2 "nc -z -w3 $c1_ip 22 && echo REACHABLE || echo 'BLOCKED (dropped by nftables, logged MC-DROP-IN)'"
step "compute1 -> controller:22"
on compute1 "nc -z -w3 $ctrl_ip 22 && echo REACHABLE || echo 'BLOCKED (dropped by nftables, logged MC-DROP-IN)'"
step "firewall input chain on compute1"
on compute1 "sudo nft list chain inet minicloud input | grep -E 'accept|log|drop' | sed 's/^\s*/  /'"
pause

banner "3. Security groups and guest isolation"
on controller "mc secgroups"
for g in "sec-a default" "sec-b default" "sec-c locked"; do
  set -- $g
  on controller "mc delete $1 >/dev/null 2>&1; mc launch $1 --flavor tiny --secgroup $2 --host compute1 2>&1 | grep -E 'LAUNCHED|ERROR'"
done
ips=$(on controller "mc list | awk '/^sec-/{print \$5}' | paste -sd' '")
step "mc-isolation-test $ips   (on compute1, the guests' gateway)"
on compute1 "mc-isolation-test $ips"
pause

banner "4. SSH brute force -> fail2ban"
step "controller tries 4 logins as 'hacker' on compute2"
on controller "for i in 1 2 3 4; do ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR hacker@compute2 true 2>&1 | head -1; done"
sleep 3
step "ban status (operator host is in ignoreip, so it can still manage compute2)"
on compute2 "sudo fail2ban-client status sshd | grep -E 'Currently|Banned'"
step "scheduler view: compute2 is now unreachable from the controller"
on controller "mc nodes"
step "operator lifts the ban"
on compute2 "sudo fail2ban-client unban $ctrl_ip >/dev/null && echo 'unbanned $ctrl_ip'"
pause

banner "5. Audit trail: tampering with identity files"
step "compute1: useradd mallory && userdel mallory"
on compute1 "sudo useradd -M mallory && sudo userdel mallory"
step "local audit trail (ausearch -k mc-identity), who changed what"
on compute1 "sudo ausearch --input-logs -k mc-identity -i --start recent 2>/dev/null | grep 'type=SYSCALL' | grep -v comm=auditctl | grep -oE 'auid=\S+|comm=\S+|exe=\S+' | paste -d' ' - - - | sort | uniq -c"
step "same events in the controller's central log"
on controller "grep -c 'key=\"mc-identity\"' /var/log/minicloud/security.log | sed 's/$/ mc-identity records received centrally/'"
pause

banner "6. Resource exhaustion"
step "compute1: stress-ng saturates all CPUs for 60s; monitor runs every 30s"
on compute1 "nohup stress-ng --cpu 0 --timeout 60s >/dev/null 2>&1 &"
for _ in $(seq 1 18); do
  sleep 5
  on controller "awk -v s=$since '\$1 >= s' /var/log/minicloud/security.log | grep -q 'compute1.*RESOURCE_ALERT'" && break
done
on controller "awk -v s=$since '\$1 >= s' /var/log/minicloud/security.log | grep RESOURCE_ALERT"
pause

banner "7. Central security report (controller)"
on controller "mc-security report --since $since"

banner "Cleanup"
on controller "for g in sec-a sec-b sec-c; do mc delete \$g >/dev/null 2>&1; done; echo 'test guests removed'"
echo "Transcript saved to $OUT"
