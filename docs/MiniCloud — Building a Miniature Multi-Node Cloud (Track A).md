# MiniCloud — Building a Miniature Multi-Node Cloud (Track A)

Oct 31, 2026 · @Kunal Sharma

**Assignment:** Cloud Computing, Assignment 2: a miniature multi-node cloud built from scratch

**Track:** A (Bash, KVM/virsh and a custom scheduler)


**Viva and demonstration:** 19 November 2026, final lab

## Abstract

MiniCloud is a working three-node private cloud built on one laptop with Bash, KVM/libvirt and a scheduler we wrote ourselves. A controller and two compute nodes run as nested KVM virtual machines. Tenants launch CirrOS guest VMs on the compute nodes from a CLI (`mc`) or an AWS-style web console.

The scheduler filters every compute node on RAM, vCPU overcommit, disk, CPU utilisation and latency. It then scores the survivors on three live metrics: CPU idle, unallocated RAM and controller-to-node latency. Every decision is logged with each node's score.

Security is layered:

- **SSH:** key-only access with pinned host keys.
- **Firewall:** nftables isolates the management plane.
- **Security groups:** libvirt nwfilter rules on each guest's network interface.
- **Guest isolation:** bridge port isolation stops guests talking to each other.
- **Detection:** fail2ban, auditd and a resource-exhaustion monitor all feed one central security log on the controller.

Every claim in this report was verified on the running system, and the logs are in the repository under `docs/logs/`.

## Architecture

One physical host runs three nested KVM virtual machines: a controller (management plane) and two compute nodes (hypervisors). Guest VMs run nested inside the compute nodes. The host has 32 CPU threads and 61 GB RAM, runs Ubuntu 26.04 with libvirt 12.0 and QEMU 10.2, and has nested virtualisation enabled (`kvm_intel nested=Y`).

&#91;embedded content: MiniCloud topology · 1 host, 3 nested nodes, 2 networks\]

Only the controller can SSH into a compute node, and only the operator can reach the controller. Guest traffic toward the management plane is dropped at each compute node before it is NATed.

### Nodes

| Node | Management IP | vCPU | RAM | Disk | Role |
| --- | --- | --- | --- | --- | --- |
| mc-controller | 10.10.0.10 | 2 | 2 GB | 20 GB | Scheduler, `mc` CLI, web console (:8080), central security log |
| mc-compute1 | 10.10.0.11 | 4 | 6 GB | 40 GB | Hypervisor for guests (libvirt inside the VM, CPU host-passthrough) |
| mc-compute2 | 10.10.0.12 | 4 | 6 GB | 40 GB | Hypervisor for guests |

All three nodes run Ubuntu 24.04. Their disks are copy-on-write qcow2 overlays on one shared cloud image. Guests run CirrOS 0.6.2.

### Network layout

| Network | Bridge | Where | Subnet | Purpose |
| --- | --- | --- | --- | --- |
| mc-mgmt | mcbr-mgmt | host | 10.10.0.0/24, gateway 10.10.0.1 | Management plane: SSH, scheduler RPC, log shipping. Static IPs, no DHCP, NAT for package installs only |
| mc-tenant | mcbr-tenant | compute1 | 192.168.101.0/24 | Guest network on compute1. DHCP, NAT egress, `port isolated='yes'` |
| mc-tenant | mcbr-tenant | compute2 | 192.168.102.0/24 | Guest network on compute2, configured like compute1 |

Each compute node's tenant network is NATed through that node. The firewall rules in the Security section stop guest traffic from ever reaching the 10.10.0.0/24 management plane.

## Automated provisioning

Four idempotent Bash scripts build the whole cloud from a bare Ubuntu host in about 5 minutes. All of them read one file, `config/cluster.conf`, which defines the nodes, IPs, sizes, networks and images.

1. `host/00-install-host-deps.sh` installs QEMU/KVM, libvirt, virt-install and cloud-image-utils, then adds the operator to the `libvirt` group.
2. `host/01-create-networks.sh` defines the `mc-mgmt` NAT network, with static DNS entries for every node and no DHCP, and the `minicloud` storage pool. It also opens Docker's `DOCKER-USER` chain for the bridge, because Docker's default FORWARD DROP policy silently breaks libvirt NAT.
3. `host/02-create-nodes.sh` generates all key material, renders a cloud-init seed per node (user, sshd hardening, packages, static network config) and boots each VM with `virt-install --cpu host-passthrough`. It then waits for SSH and cloud-init to finish.
4. `host/03-deploy.sh` copies `node/` to `/opt/minicloud` on every node with rsync and runs each node's setup scripts:
   - the role-specific script: tenant network, guest image pool and security groups on the compute nodes; the scheduler and web console on the controller
   - the shared security baseline: firewall, fail2ban, auditd, monitor and log shipping

   Re-running it applies any change.

Key material is created once and pinned before first boot:

| Key | Lives on | Opens |
| --- | --- | --- |
| `host_admin` (ed25519) | operator host | every node |
| `controller_id` (ed25519) | controller | compute nodes only |
| per-node SSH host keys | each node, injected by cloud-init | nothing (pinned in `known_hosts`) |
| per-compute guest key | compute nodes | that node's guests (injected via the NoCloud seed) |

`host/99-teardown.sh` removes everything, and `host/status.sh` reports each node's state and whether it is reachable over SSH.

## Scheduler

The scheduler places each new instance in two stages, modelled on OpenStack Nova's FilterScheduler. First it drops every node that cannot host the instance. Then it scores the remaining nodes on three live metrics, and the highest score wins. It is written in Python's standard library (`node/controller/lib/scheduler.py`), configured in `scheduler.conf`, and runs on the controller.

### Metrics

For each request, the controller runs `mc-node-metrics` on every compute node in parallel over SSH. That agent script samples `/proc/stat` over 1 s for CPU utilisation and reads `MemAvailable`, disk space, and the vCPUs and RAM already promised to running guests. The controller also pings each node three times to measure latency. Collection takes about 1.7 s for both nodes.

### Stage 1: filters

| Filter | Rejects a node when | Default |
| --- | --- | --- |
| ComputeFilter | metrics cannot be collected (node down, SSH refused or banned) | — |
| RamFilter | flavor RAM > capacity − reserve − RAM already allocated, or > RAM actually free | ratio 1.0, 768 MB reserve |
| CoreFilter | allocated vCPUs + flavor vCPUs > cores × ratio | 4.0× overcommit |
| DiskFilter | free disk − flavor disk < minimum | 2 GB |
| CpuUtilFilter | current CPU utilisation > limit | 90 % |
| LatencyFilter | no ping reply, or RTT > limit | 50 ms |

### Stage 2: weighing

Each surviving node gets a score between 0 and 1:

```latex
\text{score} = \frac{w_{cpu}\left(1-\frac{u_{cpu}}{100}\right) + w_{ram}\,\frac{R_{cap}-R_{alloc}-R_{flavor}}{R_{cap}} + w_{lat}\left(1-\frac{rtt}{rtt_{max}}\right)}{w_{cpu}+w_{ram}+w_{lat}}
```

The default weights are CPU 0.4, RAM 0.4 and latency 0.2. Ties go to the node with fewer guests.

There are two strategies, selected in the config or per request:

- **spread** (the default) favours the emptiest node, which balances load and limits the damage if one node fails.
- **pack** inverts the CPU and RAM terms. The fullest node that still passes every filter wins, which consolidates load and leaves whole nodes free.

An administrator can pin a request to a node with `--host`, but the filters still run against that node.

### Correctness under concurrency

Placement and boot run under an exclusive file lock on the controller, so two simultaneous requests cannot both see the same free RAM and overbook a node. Every decision is written twice:

- `scheduler.log`, readable text
- `scheduler.jsonl`, one JSON record per decision, which the web console reads

An excerpt from the demo, with compute1 held at about 70 % CPU by `stress-ng`:

```
[req-8a129d] REQUEST instance=demo-cpu1 flavor=small (1 vCPU, 256MB RAM, 2GB disk) strategy=spread
[req-8a129d]   compute1  cpu= 70.2%  ram_alloc=512/5925MB  vcpu=2/16  lat=0.374ms  -> PASS  score=0.658 (cpu 0.119 + ram 0.340 + latency 0.199)
[req-8a129d]   compute2  cpu=  0.2%  ram_alloc=512/5925MB  vcpu=2/16  lat=0.375ms  -> PASS  score=0.938 (cpu 0.399 + ram 0.340 + latency 0.199)
[req-8a129d] DECISION demo-cpu1 -> compute2 (score 0.938, margin 0.280 over compute1)
[req-8a129d] LAUNCHED demo-cpu1 on compute2 ip=192.168.102.98 secgroup=default in 11.0s
```

## Security

Security is layered so that no single control is the only protection, and every layer reports to one central log on the controller.

### Secure SSH between nodes

- **Keys only.** `sshd_config.d/10-minicloud-hardening.conf` on every node sets:
  - `PasswordAuthentication no` and `KbdInteractiveAuthentication no`
  - `PermitRootLogin no` and `AllowUsers cloudadmin`
  - `MaxAuthTries 3`, `LoginGraceTime 30` and `LogLevel VERBOSE`
- **No trust on first use.** Every node's ed25519 host key is generated on the operator host and injected by cloud-init, and all clients run with `StrictHostKeyChecking yes`. Guest host keys are read from the guest's serial console log (out-of-band, as OpenStack does) and pinned too.
- **Least privilege.** Only the controller holds a key to the compute nodes, and the compute nodes hold no keys at all. A compromised compute node therefore cannot reach the controller or its peer.

### Isolation: firewall and security groups

| Traffic | Result | Enforced by |
| --- | --- | --- |
| Operator host → any node :22, controller :8080 | allowed | nftables `admin_hosts` set |
| Controller → compute :22 | allowed (scheduler RPC) | nftables |
| Compute → controller :514/tcp | allowed (log shipping) | nftables |
| Compute → compute or controller :22 | dropped, logged `MC-DROP-IN` | nftables input, policy drop |
| Guest → guest on the same node | dropped | bridge `<port isolated='yes'/>` |
| Guest → 10.10.0.0/24 or another node's tenant subnet | dropped, logged `MC-GUEST-TO-MGMT` | nftables forward, priority −10 |
| Guest → its own hypervisor (except DHCP/DNS) | dropped, logged `MC-GUEST-TO-HOST` | nftables input on `mcbr-tenant` |
| Guest → internet | allowed | libvirt NAT |
| Anyone → guest | per security group | libvirt nwfilter `mc-sg-*` |

Security groups are libvirt nwfilters attached to each guest's network interface. All three are stateful, allow all outbound traffic, and include libvirt's `clean-traffic` filter against MAC, IP and ARP spoofing.

| Security group | Inbound allowed |
| --- | --- |
| default | ICMP, TCP 22 |
| web | ICMP, TCP 22, 80, 443 |
| locked | nothing (replies to the guest's own connections only) |

MiniCloud only replaces its own nftables table, so libvirt's and fail2ban's rules are never flushed.

### Detection and audit

| Mechanism | Watches | Response |
| --- | --- | --- |
| fail2ban `sshd` jail (all nodes) | failed SSH logins, aggressive mode | 3 failures in 10 min → 10 min nftables ban. The operator host is exempt so it can't be locked out |
| fail2ban `minicloud-web` jail (controller) | failed web console logins | 5 failures → ban on port 8080 |
| auditd watch rules | `/etc/passwd`, `shadow`, `group`, `sudoers`, sshd config, `authorized_keys`, nftables and fail2ban config, libvirt daemon config | SYSCALL record with key `mc-*`, including the original login user (`auid`) |
| `mc-resource-monitor` (systemd timer, 30 s) | CPU > 90 %, free RAM < 10 %, disk > 90 %, load > 2 per CPU | `RESOURCE_ALERT` on crossing, `RESOURCE_OK` on recovery. Edge-triggered, so it doesn't flood the log |
| nftables `log` rules | every dropped probe, rate-limited | `MC-*` kernel log lines |

rsyslog on each compute node filters these events and forwards them over TCP 514, with a disk-backed queue, to `/var/log/minicloud/security.log` on the controller. Each compute node's filter keeps only security events, and drops routine noise such as the controller's own scheduler logins. `mc-security report [--since]` and the web console summarise the log by type and source.

## Web console

An AWS-style web console at `http://10.10.0.10:8080` puts every operation of the cloud in the browser. It uses the same Python library (`lib/cloud.py`) as the `mc` CLI, so the two can never disagree.

- **Backend:** `web/server.py`, a JSON API on Python's standard-library HTTP server.
- **Frontend:** a framework-free single-page app with light and dark themes.

| Page | What the operator can do |
| --- | --- |
| Dashboard | See instance, node, vCPU, RAM and security-event totals; per-node CPU, RAM and vCPU meters; recent scheduler decisions |
| Instances | Search; start, stop, reboot or terminate; open an instance's details, its placement breakdown and its serial console log |
| Launch instance | Choose name, instance type, security group, strategy and an optional node pin. **Preview placement** runs the scheduler as a dry run and shows each node's filter result and score bar before anything boots |
| Compute nodes | See live metrics, and what the scheduler would decide right now for any flavor and strategy |
| Scheduler | View the weights and filters, and decision history with a per-node score breakdown |
| Security groups | View inbound and outbound rules per group |
| Security events | See the central log by type, and fail2ban bans with an Unban button |

&#91;image: Dashboard: resource totals, per-node meters, recent scheduler decisions\]

*Dashboard: totals, per-node CPU, RAM and vCPU meters, and the latest placements.*

&#91;image: Launch wizard with placement preview showing per-node filter results and score bars\]

*Launch wizard. **Preview placement** shows why the scheduler picks compute1 (0.959) over compute2 (0.939) before anything boots.*

The console is protected like the rest of the cloud:

- **Network:** port 8080 is reachable only from the operator host.
- **Passwords:** stored as PBKDF2-SHA256 hashes with 200,000 iterations and a per-user salt.
- **Sessions:** a 256-bit token in an HttpOnly, SameSite=Strict cookie that lasts 8 hours.
- **Requests:** every change must carry the session's CSRF token, and instance names are validated before they reach any remote command.
- **Browser hardening:** a strict Content-Security-Policy, `X-Frame-Options: DENY` and `nosniff` headers.
- **Audit:** sign-ins, failed sign-ins and every action are written to the central security log with the username.

## Testing and results

Two scripted demos exercise every requirement on the live cluster, and both pass end to end. Their transcripts are saved in `docs/logs/`.

### Scheduler demo (`mc-demo-scheduler`, clean cluster)

| Scenario | Setup | Placement | Evidence |
| --- | --- | --- | --- |
| Spread, idle cluster | 4 × small | compute2, compute1, compute2, compute1 | the node with more unallocated RAM wins each time (margin about 0.02) |
| CPU-aware | compute1 at about 70 % CPU | both new VMs on compute2 | 0.938 vs 0.658 (margin 0.280) |
| CpuUtilFilter | compute1 at 100 % CPU | compute1 rejected, VM on compute2 | `REJECT CpuUtilFilter: CPU 100.0% > 90%` |
| Pack strategy | 2 × medium | both on compute2, the fuller node | 0.338 vs 0.278 |
| RamFilter | 1 × xlarge (8 GB) | refused: no valid host | both nodes `REJECT RamFilter: needs 8192MB` |

### Security demo (`host/demo-security.sh`)

| Check | Result |
| --- | --- |
| Password login to the controller | `Permission denied (publickey)` |
| compute2 → compute1:22, compute1 → controller:22 | blocked and logged `MC-DROP-IN` |
| Isolation matrix, run on compute1 against three guests | 9 of 9 probes as expected: `default` reachable by ping and SSH; `locked` reachable by neither; guest → guest, guest → controller and guest → hypervisor blocked; guest → internet allowed |
| 4 bad SSH logins from the controller to compute2 | fail2ban bans 10.10.0.10. The scheduler then sees compute2 as unreachable (ComputeFilter) until the operator unbans it |
| `useradd mallory && userdel mallory` on compute1 | audit records `auid=cloudadmin comm=useradd` and `comm=userdel`, received centrally |
| `stress-ng` saturates compute1 | `RESOURCE_ALERT metric=cpu value=100%` within 30 s, then `RESOURCE_OK` |

In the web console, a full instance lifecycle (dry run, launch, stop, start, terminate) was also tested through the API, together with its defences:

- an unauthenticated request returns 401
- a request without the CSRF token returns 403
- `x; rm -rf /` as an instance name is rejected
- `/../../etc/passwd` returns 404

## Challenges and lessons

| Problem | Root cause | Fix |
| --- | --- | --- |
| Guests took about 7 minutes before SSH answered | CirrOS hunts for an EC2 metadata server (20 retries) before starting dropbear | Attach a NoCloud seed disk. CirrOS parses only JSON meta-data, which we found in its serial console log (`json2fstree failed`). SSH is now ready about 6 s after DHCP, and the seed also injects the SSH key |
| Nodes lost internet access | Docker sets the iptables FORWARD policy to DROP | Accept rules for the bridge in Docker's `DOCKER-USER` chain |
| Deploys failed on compute nodes only, and not every time | `virsh net-info … \| grep -q` under `pipefail`: `grep` exits early, `virsh` gets SIGPIPE, so the check fails and the script tries to restart a running network | Match with `[[ $(virsh …) =~ … ]]` instead of a pipe |
| Security log filled with about 1,000 lines in minutes | Every PAM, session and BPF audit record, plus every scheduler SSH login, was forwarded | Forward only security events: failures, foreign logins, keyed SYSCALL records, Ban/Unban, firewall drops |
| `ausearch` found nothing over SSH | With no terminal attached, `ausearch` reads stdin instead of the log | `ausearch --input-logs` |
| Redefining a security group failed | libvirt accepts a redefinition only with the existing UUID | Copy the UUID into the XML before `nwfilter-define`; running guests pick up the change live |

The main lesson: verify each control by attacking it. Several of the problems above passed every syntax check and appeared only when we ran the scripted attacks.

## Conclusion and future work

MiniCloud meets every requirement of the assignment on a single laptop:

- **Topology:** a scripted three-node topology with a documented network layout.
- **Scheduler:** places workloads on live CPU, RAM and latency metrics, and explains each decision.
- **Access:** key-only SSH with pinned host keys.
- **Isolation:** guest isolation from each other and from the management plane.
- **Monitoring:** central security monitoring that caught every attack in the demo.

The AWS-style console makes all of it usable without a terminal.

With more time, we would add:

- live migration between compute nodes (`virsh migrate`), so the scheduler can rebalance
- a shared tenant overlay network (VXLAN), so guests on different nodes can talk when a security group allows it
- TLS on the web console, and per-tenant users and quotas
- metric history (time series) so the scheduler can use averages rather than a 1-second sample

## Appendix: repository and how to run

```
config/cluster.conf            nodes, networks, images (single source of truth)
lib/common.sh                  shared Bash helpers
host/00..03-*.sh               install, networks, nodes, deploy
host/demo-security.sh          end-to-end security demo
node/common/                   nftables, fail2ban, auditd, monitor, rsyslog (all nodes)
node/compute/                  tenant network, security groups, guest agent commands
node/controller/lib/           scheduler.py, cloud.py
node/controller/bin/           mc, mc-security, mc-demo-scheduler, mc-web-passwd
node/controller/web/           web console (server.py + static/)
docs/                          architecture notes, logs
```

```
./host/00-install-host-deps.sh   # once, needs sudo
./host/01-create-networks.sh
./host/02-create-nodes.sh
./host/03-deploy.sh
./host/ssh.sh controller         # then: mc nodes, mc launch web1, mc-demo-scheduler
```

The web console is at `http://10.10.0.10:8080`.
