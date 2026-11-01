# Demo-day run sheet (19 Nov)

## Before the lab (10 min)

```bash
cd ~/miniCloud
./host/fix-docker-forward.sh          # needed after every laptop reboot (sudo)
./host/status.sh                      # all three nodes: running, SSH yes
./host/ssh.sh controller 'mc list'    # delete leftovers: mc delete <name>
./host/ssh.sh controller 'mc nodes'   # both PASS, CPU near 0%
./host/sites-proxy.sh                 # LAN relay for websites; run the ufw commands it prints, if any
```

Connect the laptop and your phone to the same Wi-Fi (a phone hotspot works if the lab Wi-Fi isolates clients).

Then:
- Open http://10.10.0.10:8080 in the browser and sign in. The password is in `keys/web_admin_password`.
- Keep two terminals open, one on the host and one on the controller (`./host/ssh.sh controller`).
- If a node is down, run `virsh -c qemu:///system start mc-<node>` and wait about 30 s.

## Demo order (about 10 minutes)

| # | Show | Where | Say |
|---|---|---|---|
| 1 | Architecture diagram | report | 1 host, 3 nested KVM nodes, mgmt NAT bridge + per-node tenant bridges |
| 2 | Dashboard, Compute nodes | browser | live metrics the scheduler uses |
| 3 | Launch → **Preview placement** → Launch | browser | filters, then weighted score; the bars show why |
| 4 | `mc-demo-scheduler` (enter between steps) | controller | spread, CPU-aware, CpuUtilFilter, pack, RamFilter |
| 5 | Scheduler page, click a decision | browser | the same decisions, with a per-node breakdown |
| 6 | `./host/demo-security.sh` (enter between steps) | host | SSH keys only, no lateral movement, 9/9 isolation, fail2ban, audit, resource alert |
| 7 | Security events page | browser | everything above in the central log |
| 8 | Instances → Console log, Stop/Start | browser | AWS-style lifecycle |
| 9 | `mc launch mysite --image ubuntu-web --flavor site --secgroup web`, then `mc publish mysite` | controller | a website is just another scheduled instance |
| 10 | `./host/site-upload.sh mysite sites/hello`, open the printed URL on a phone | host + phone | LAN → laptop relay → compute port-proxy → guest nginx; every hop firewalled |

Launch `mysite` before step 1 if time is short: its first boot installs nginx and takes a few minutes.

## Likely viva questions

**Why nested KVM, not containers?**
The assignment asks for hypervisors. Nested KVM gives each compute node real `/dev/kvm`, so guests are real VMs with their own kernel. The node VMs use `--cpu host-passthrough` to expose VT-x.

**How does the scheduler choose?**
Two stages, like Nova:
- **Filter:** RAM (allocated and actually free), vCPU 4× overcommit, disk, CPU ≤ 90 %, latency ≤ 50 ms.
- **Weigh:** 0.4·CPU idle + 0.4·unallocated RAM + 0.2·latency, each scaled to 0–1. The highest score wins, and ties go to fewer guests.

**Why use allocated RAM, not free RAM, for the score?**
An idle guest barely touches its RAM, so free RAM over-reports capacity. Allocated RAM reflects what has been promised. Free RAM is still checked as a filter.

**What stops two launches from overbooking a node?**
An exclusive `flock` on the controller covers both scheduling and booting.

**What if a compute node dies?**
Collecting its metrics fails, so ComputeFilter rejects it and new instances go to the other node. Guests already on the dead node stay down: there is no live migration (future work).

**How do the security groups work?**
They are libvirt nwfilters on each guest's tap interface, and libvirt turns them into stateful iptables/ebtables rules. They include `clean-traffic`, which blocks MAC, IP and ARP spoofing.

**What's the difference between port isolation and security groups?**
- **Port isolation:** stops guest-to-guest traffic at layer 2 on the bridge, regardless of group.
- **Security groups:** decide who may reach a guest's ports.
- **nftables on the compute node:** stops guests from reaching the management plane and the hypervisor.

**How do you avoid trusting a host key on first use?**
- **Node host keys:** generated on the host and injected by cloud-init, so `known_hosts` is filled before the first boot.
- **Guest host keys:** read from the serial console log, which travels through the hypervisor, not the network, and pinned there.

**Why can't a compromised compute node attack the controller?**
- It holds no SSH keys.
- The controller's firewall accepts SSH only from the operator, and port 514 only for log shipping.
- Every attempt is logged as `MC-DROP-IN`.

**How is the web console secured?**
- Port 8080 is reachable only from the operator.
- Passwords are PBKDF2 hashes.
- The session cookie is HttpOnly and SameSite=Strict.
- Every change needs a CSRF token, and instance names are validated before they reach a shell.
- Strict CSP headers, a fail2ban jail for failed logins, and every action is audited.

**How does a phone reach a website inside a nested guest?**
Through three relays: the laptop's `minicloud-sites` service listens on `:8N01–8N10`, forwards to the same port on compute node N's management IP, where `mc-portproxy` forwards to the guest's port 80. They are userspace relays, not DNAT, because libvirt's NAT network rejects new inbound connections.

**Doesn't publishing a site break guest isolation?**
No. ufw lets only the LAN subnet reach the laptop ports. The compute node's nftables set `published` opens only published ports, and only to the operator host. `mc publish` refuses a port the guest's security group does not allow, and guests still cannot reach each other or the management plane.

**What would you do with more time?**
Live migration, a VXLAN overlay between nodes, TLS on the console, per-tenant quotas, and metric history.
