#!/usr/bin/env bash
set -euo pipefail
source /etc/minicloud/node.env
SRC=/opt/minicloud/common
log() { echo "[$(hostname)] $*"; }

nft_header() {
  cat <<EOF
#!/usr/sbin/nft -f
table inet minicloud
delete table inet minicloud
EOF
}

controller_rules() {
  cat <<EOF
table inet minicloud {
  set admin_hosts   { type ipv4_addr; elements = { $HOST_IP } }
  set compute_nodes { type ipv4_addr; elements = { $COMPUTE_IPS } }

  chain input {
    type filter hook input priority filter; policy drop;
    iif lo accept
    ct state established,related accept
    ct state invalid drop
    meta l4proto ipv6-icmp accept
    ip saddr $MGMT_SUBNET icmp type echo-request limit rate 20/second accept
    tcp dport 22  ip saddr @admin_hosts   accept comment "operator SSH only"
    tcp dport 514 ip saddr @compute_nodes accept comment "central security log"
    tcp dport 8080 ip saddr @admin_hosts  accept comment "web console, operator only"
    limit rate 30/minute log prefix "MC-DROP-IN: " level warn
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
}
EOF
}

compute_rules() {
  cat <<EOF
table inet minicloud {
  set admin_hosts { type ipv4_addr; elements = { $HOST_IP, $CONTROLLER_IP } }
  set published   { type inet_service; comment "website ports, filled by mc-guest-publish"; }

  chain input {
    type filter hook input priority filter; policy drop;
    iif lo accept
    ct state established,related accept
    ct state invalid drop
    meta l4proto ipv6-icmp accept
    iifname "$TENANT_BRIDGE" udp dport { 53, 67 } accept
    iifname "$TENANT_BRIDGE" tcp dport 53 accept
    ip saddr ${TENANT_PREFIX}.1 iifname "$TENANT_BRIDGE" accept
    iifname "$TENANT_BRIDGE" limit rate 30/minute log prefix "MC-GUEST-TO-HOST: " level warn
    iifname "$TENANT_BRIDGE" drop
    ip saddr $MGMT_SUBNET icmp type echo-request limit rate 20/second accept
    tcp dport 22 ip saddr @admin_hosts accept comment "controller + operator only"
    tcp dport @published ip saddr $HOST_IP accept comment "published websites, via the operator's LAN relay"
    limit rate 30/minute log prefix "MC-DROP-IN: " level warn
  }
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    iifname "$TENANT_BRIDGE" ip daddr { $MGMT_SUBNET, $TENANT_SUPERNET } log prefix "MC-GUEST-TO-MGMT: " level warn drop
  }
}
EOF
}

{ nft_header; "${NODE_ROLE}_rules"; } >/etc/nftables.conf.new
nft -c -f /etc/nftables.conf.new
mv /etc/nftables.conf.new /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable nftables >/dev/null 2>&1
if [[ $NODE_ROLE == compute && -x /opt/minicloud/compute/bin/mc-guest-publish ]]; then
  sudo -u "$ADMIN_USER" /opt/minicloud/compute/bin/mc-guest-publish sync >/dev/null
fi
log "firewall loaded ($(nft list chain inet minicloud input | grep -c accept) accept rules in input)"

cat >/etc/fail2ban/jail.d/minicloud.conf <<EOF
[DEFAULT]
banaction = nftables-multiport
banaction_allports = nftables-allports
ignoreip = 127.0.0.1/8 ::1 $HOST_IP
bantime  = 10m
findtime = 10m
maxretry = 3

[sshd]
enabled = true
mode    = aggressive
EOF
if [[ $NODE_ROLE == controller ]]; then
  cat >/etc/fail2ban/filter.d/minicloud-web.conf <<'F2B'
[Definition]
failregex = AUTH_FAIL user=\S* src=<HOST>$
journalmatch = SYSLOG_IDENTIFIER=minicloud-web
F2B
  cat >>/etc/fail2ban/jail.d/minicloud.conf <<'F2B'

[minicloud-web]
enabled  = true
backend  = systemd
filter   = minicloud-web
port     = 8080
maxretry = 5
F2B
fi
printf '[Definition]\nlogtarget = SYSLOG\n' >/etc/fail2ban/fail2ban.local
systemctl enable fail2ban >/dev/null 2>&1
systemctl restart fail2ban
for _ in $(seq 1 20); do fail2ban-client ping &>/dev/null && break; sleep 0.5; done
log "fail2ban jails: $(fail2ban-client status | sed -n 's/.*Jail list:\s*//p')"

install -m 0640 "$SRC/etc/audit-minicloud.rules" /etc/audit/rules.d/50-minicloud.rules
if [[ $NODE_ROLE == compute ]]; then
  printf -- "-w /etc/libvirt/libvirtd.conf -p wa -k mc-hypervisor\n-w /etc/libvirt/qemu.conf -p wa -k mc-hypervisor\n" >>/etc/audit/rules.d/50-minicloud.rules
fi
augenrules --load >/dev/null
sed -i -e 's/^active = .*/active = yes/' -e 's/^args = .*/args = LOG_INFO LOG_LOCAL6/' \
  /etc/audit/plugins.d/syslog.conf
pkill -HUP -x auditd || true
log "auditd: $(auditctl -l | grep -c -- '-k mc-') watch rules loaded"

install -m 0644 "$SRC/etc/monitor.conf" /etc/minicloud/monitor.conf
ln -sf "$SRC/bin/mc-resource-monitor" /usr/local/bin/mc-resource-monitor
install -m 0644 "$SRC/systemd/mc-resource-monitor.service" "$SRC/systemd/mc-resource-monitor.timer" \
  /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now mc-resource-monitor.timer >/dev/null 2>&1
log "resource monitor: every 30s"

SSHD_EVENTS="\$msg contains 'Invalid user' or \$msg contains 'Failed ' or \$msg contains 'authenticating user' or \$msg contains 'invalid user' or \$msg contains 'maximum authentication' or (\$msg contains 'Accepted publickey' and not (\$msg contains 'from $CONTROLLER_IP '))"
SECURITY_FILTER="(\$programname startswith 'sshd' and ($SSHD_EVENTS)) \
or (\$programname == 'fail2ban.actions' and (\$msg contains ' Ban ' or \$msg contains ' Unban ')) or (\$programname == 'fail2ban.filter' and \$msg contains 'Found ') \
or (\$syslogfacility-text == 'local6' and \$msg contains 'type=SYSCALL' and \$msg contains 'key=\"mc-') \
or \$msg contains 'MC-' or \$programname == 'minicloud-monitor' or \$programname == 'minicloud-web'"
SEC_LOG=/var/log/minicloud/security.log
FMT='template(name="McSecFmt" type="string" string="%timegenerated:::date-rfc3339% %HOSTNAME% %syslogtag%%msg:::sp-if-no-1st-sp%%msg:::drop-last-lf%\n")'

if [[ $NODE_ROLE == controller ]]; then
  [[ -f $SEC_LOG ]] || install -o syslog -g adm -m 0640 /dev/null "$SEC_LOG"
  cat >/etc/rsyslog.d/40-minicloud.conf <<EOF
$FMT
module(load="imtcp")
ruleset(name="mc-remote") {
  action(type="omfile" file="$SEC_LOG" template="McSecFmt")
  stop
}
input(type="imtcp" port="514" ruleset="mc-remote")
if ($SECURITY_FILTER) then {
  action(type="omfile" file="$SEC_LOG" template="McSecFmt")
}
EOF
  cat >/etc/logrotate.d/minicloud <<'EOF'
/var/log/minicloud/*.log /var/log/minicloud/*.jsonl {
  weekly
  rotate 8
  compress
  missingok
  notifempty
  copytruncate
}
EOF
else
  cat >/etc/rsyslog.d/40-minicloud.conf <<EOF
if ($SECURITY_FILTER) then {
  action(type="omfwd" target="$CONTROLLER_IP" port="514" protocol="tcp"
         queue.type="LinkedList" queue.filename="mc_fwd" queue.saveOnShutdown="on"
         action.resumeRetryCount="-1")
}
EOF
fi
rsyslogd -N1 -f /etc/rsyslog.conf >/dev/null 2>&1 || { echo "rsyslog config invalid" >&2; exit 1; }
systemctl restart rsyslog
log "security events -> $([[ $NODE_ROLE == controller ]] && echo "$SEC_LOG" || echo "controller:514")"
