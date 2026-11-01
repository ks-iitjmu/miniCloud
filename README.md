# MiniCloud — a miniature multi-node cloud

Bash + KVM/libvirt + a custom scheduler. One controller and two compute nodes run as nested KVM virtual machines on a single physical host.
See [docs/architecture.md](docs/architecture.md) for the topology, networks and SSH trust model.

## Layout

```
config/cluster.conf          node list, networks, images (single source of truth)
lib/common.sh                shared helpers
host/00-install-host-deps.sh install KVM/libvirt on the host (sudo)
host/01-create-networks.sh   management network + storage pool
host/02-create-nodes.sh      keys, cloud-init seeds, boot controller + computes
host/03-deploy.sh [node...]  push node/ to /opt/minicloud on nodes and run role setup
host/status.sh               cluster status
host/sites-proxy.sh          relay published websites to the LAN (--stop to close)
host/site-upload.sh <i> <dir> upload a folder as a website's content
sites/hello/                 starter static website
node/compute/setup.sh        tenant network (port-isolated NAT bridge), guest pool, CirrOS image
node/compute/bin/            agent commands the controller calls over SSH:
                             mc-node-metrics, mc-guest-create, mc-guest-delete, mc-guest-list
node/controller/setup.sh     controller setup
node/controller/etc/         scheduler.conf (strategy, weights, filters), flavors.conf
node/controller/lib/scheduler.py   filter + weigh placement engine
node/controller/bin/mc       CLI: nodes | launch | delete | list | flavors
node/controller/bin/mc-demo-scheduler   scripted 5-scenario scheduler demo
node/controller/bin/mc-security          central security log: report | tail | follow | bans | unban
node/compute/secgroups/      security groups (libvirt nwfilter XML): default, web, locked
node/compute/bin/mc-isolation-test       9-probe guest isolation check
node/common/setup-security.sh            per-node nftables, fail2ban, auditd, monitor, rsyslog
node/common/bin/mc-resource-monitor      resource-exhaustion alerts (systemd timer, every 30 s)
host/demo-security.sh        end-to-end security demo (run from the host)
docs/logs/                   captured scheduler and security logs for the report
host/ssh.sh <node>           SSH into a node (pinned host keys)
host/99-teardown.sh          destroy everything (--purge also drops base image)
docs/                        architecture notes + diagram (architecture-diagram.png),
                             console screenshots, demo-runsheet.md, logs/,
                             MiniCloud-report.pdf (the submitted report)
```

Generated, git-ignored: `keys/` (all private keys) and `.state/` (seeds, ssh_config, images).

## Bring-up

```bash
./host/00-install-host-deps.sh     # once; then log out/in for the libvirt group
./host/01-create-networks.sh
./host/02-create-nodes.sh          # ~3–5 min, mostly package installs inside nodes
./host/03-deploy.sh
./host/status.sh
./host/ssh.sh controller
```

From the controller, `ssh compute1` works with no prompts. From a compute node, nothing can SSH back.

## Using the cloud (on the controller)

```bash
mc flavors
mc nodes                         # live metrics + what the scheduler thinks of each node
mc launch web1 --flavor small    # schedule + boot; reasoning printed and logged
mc launch db1 --flavor medium --strategy pack --dry-run
mc list
mc delete web1
mc-demo-scheduler                # interactive demo (NO_PAUSE=1 to run straight through)
```

Logs: `/var/log/minicloud/scheduler.log` (human-readable) and `scheduler.jsonl` (one JSON decision per line).

## Hosting static websites

```bash
# once per laptop (and again whenever you join a different network)
./host/sites-proxy.sh                 # LAN relay; prints the ufw commands to allow your LAN once

# on the controller
mc launch mysite --image ubuntu-web --flavor site --secgroup web
mc publish mysite                     # -> http://<laptop-ip>:8101 (or 82xx on compute2)

# back on the laptop
./host/site-upload.sh mysite ./my-folder    # replaces the site's files (needs index.html)
```

- **Path:** a visitor's browser → laptop `:8N01–8N10` (`minicloud-sites` user service) → `computeN` management IP (the `mc-portproxy` service) → guest nginx `:80`.
- **Why relays:** they are userspace relays, not DNAT, because libvirt's NAT network rejects new inbound connections.
- **Firewall:** each compute node opens only the published ports (the nftables set `published`), and only to the laptop. ufw on the laptop allows only the LAN subnet.
- **Capacity:** each compute node has 10 website ports. Each `site` VM uses 512 MB, and the RamFilter decides how many fit.
- **Closing a site:** `mc unpublish mysite` closes it. `mc delete mysite` removes the VM and closes its ports. `./host/sites-proxy.sh --stop` takes every site off the LAN.
- **The console** shows each site's URL and has Publish/Unpublish actions. Its launch page preselects the right size and security group for `ubuntu-web`.

## Web console

An AWS-style console runs on the controller at **http://10.10.0.10:8080**. Only the operator host can reach it (nftables).
Sign in as `admin` with the password in `keys/web_admin_password`. Add or change users on the controller with `mc-web-passwd <user>`.

| Page | What it does |
|---|---|
| Dashboard | resource totals, per-node CPU / RAM / vCPU meters, recent scheduler decisions |
| Instances | list, search, start / stop / reboot / terminate, details, placement breakdown, serial console log |
| Launch instance | name, instance type, security group, strategy, optional node pin; **Preview placement** (dry run) shows every node's filters and score |
| Compute nodes | live metrics and what the scheduler would decide for any flavor and strategy |
| Scheduler | weights, filters, and decision history with a per-node score breakdown |
| Security groups | inbound and outbound rules per group |
| Security events | central security log by type, plus fail2ban bans with an Unban button |

How it's built:
- **Backend:** `node/controller/web/server.py` uses only the Python standard library. It calls the same `lib/cloud.py` as the `mc` CLI.
- **Frontend:** `web/static/` holds a plain-JavaScript single-page app.
- **Login:** passwords are hashed with PBKDF2. The session cookie is HttpOnly and SameSite=Strict.
- **Requests:** every change needs the session's CSRF token, and instance names are validated before they reach any remote command.
- **Browser hardening:** strict Content-Security-Policy, X-Frame-Options and nosniff headers.
- **Auditing:** logins, failed logins and every action go to the central security log, and fail2ban's `minicloud-web` jail bans repeated failed logins.

## Scheduler

Filter, then weigh, as in Nova's FilterScheduler.

- **Filters:** RAM (allocated against capacity, and RAM actually free), vCPU overcommit (4×), disk, CPU utilisation ≤ 90 %, latency ≤ 50 ms or unreachable.
- **Weights:** CPU 0.4, RAM 0.4, latency 0.2, each metric normalised to 0..1. Change them in `scheduler.conf`.
- **Strategies:** `spread` favours the emptiest node; `pack` inverts the CPU and RAM scores to consolidate workloads.
- **Concurrency:** a lock on the controller lets only one placement run at a time, so two requests can't overbook the same RAM.

## Security

| Layer | Mechanism | Where |
|---|---|---|
| Node access | SSH keys only, `AllowUsers cloudadmin`, pinned host keys | all nodes |
| Management plane | nftables input policy drop: controller SSH only from the operator; compute SSH only from the operator and the controller; no node-to-node SSH | all nodes |
| Guest ↔ guest | bridge port isolation on `mcbr-tenant` | compute |
| Guest → management, hypervisor, other tenants | nftables `forward` and `input` drop rules | compute |
| Per-guest ingress | security groups = libvirt nwfilter (`default`, `web`, `locked`) + anti-spoofing | compute |
| Brute force | fail2ban sshd jail (3 tries / 10 min → 10 min ban, nftables) | all nodes |
| Tampering | auditd watches identity, sudoers, sshd, firewall config | all nodes |
| Exhaustion | `mc-resource-monitor` alerts on CPU, memory, disk and load thresholds | all nodes |
| Central audit | rsyslog → `controller:/var/log/minicloud/security.log`, summarised by `mc-security report` | controller |

```bash
mc launch app1 --secgroup web       # default | web | locked
mc secgroups
mc-security report                  # on the controller
./host/demo-security.sh             # full security demo from the host
```

## Troubleshooting

- A node never gets SSH: `virsh console mc-<node>`, log in as `cloudadmin` with the password in `keys/console_password`.
- Nodes can't reach the internet after a host reboot: re-run `host/fix-docker-forward.sh`, because Docker's FORWARD DROP policy blocks libvirt NAT.
