# MiniCloud — Architecture

## Topology

```mermaid
flowchart TB
  subgraph HOST["Physical host — Ubuntu 26.04, KVM + libvirt (qemu:///system)"]
    direction TB
    RELAY["Operator laptop — minicloud-sites relay<br/>:8101–8110, :8201–8210"]
    MGMT["mcbr-mgmt — libvirt NAT network mc-mgmt<br/>10.10.0.0/24, gw 10.10.0.1, no DHCP"]
    subgraph CTRL["mc-controller 10.10.0.10<br/>2 vCPU / 2 GB"]
      SCHED["Scheduler + API scripts"]
      AUD["Central security log"]
    end
    subgraph C1["mc-compute1 10.10.0.11<br/>4 vCPU / 6 GB, nested KVM"]
      T1["mcbr-tenant 192.168.101.0/24"]
      PP1["mc-portproxy :8101–8110"]
      G1a["guest VM"]
      G1b["site VM (ubuntu-web, nginx)"]
    end
    subgraph C2["mc-compute2 10.10.0.12<br/>4 vCPU / 6 GB, nested KVM"]
      T2["mcbr-tenant 192.168.102.0/24"]
      G2a["guest VM"]
    end
    CTRL --- MGMT
    C1 --- MGMT
    C2 --- MGMT
    G1a --- T1
    G1b --- T1
    G2a --- T2
  end
  MGMT -->|NAT| NET(("Internet<br/>apt only"))
  SCHED -.->|"SSH (key) — metrics + virsh"| C1
  SCHED -.->|"SSH (key) — metrics + virsh"| C2
  LAN(("LAN visitor<br/>phone / laptop")) -->|"http :8101 (ufw: LAN only)"| RELAY
  RELAY -->|"10.10.0.11:8101 (nftables set published)"| PP1
  PP1 -->|":80 (sg: web)"| G1b
```

## Networks

| Network | Where | Subnet | Purpose | Notes |
|---|---|---|---|---|
| `mc-mgmt` / `mcbr-mgmt` | host | 10.10.0.0/24 | Management plane: SSH, scheduler RPC, log shipping | NAT for package installs; static IPs; DNS names served by libvirt |
| `mcbr-tenant` | each compute node | 192.168.(100+N).0/24 | Guest (tenant) workloads | Port-isolated bridge; firewall blocks guest → management plane |
| LAN (Wi-Fi) | operator laptop | the laptop's LAN | Published websites only, ports 8N01–8N10 (N = compute node) | Userspace relays, not DNAT: libvirt NAT rejects new inbound connections |

## Nodes

| Node | IP | vCPU | RAM | Disk | Role |
|---|---|---|---|---|---|
| mc-controller | 10.10.0.10 | 2 | 2 GB | 20 GB | Scheduler, instance API, central audit log |
| mc-compute1 | 10.10.0.11 | 4 | 6 GB | 40 GB | Hypervisor (nested KVM) for guests |
| mc-compute2 | 10.10.0.12 | 4 | 6 GB | 40 GB | Hypervisor (nested KVM) for guests |

All node disks are qcow2 copy-on-write overlays over a single Ubuntu 24.04 cloud image.

## SSH trust model

| Key | Lives on | Can log into |
|---|---|---|
| `host_admin` | operator's host | every node |
| `controller_id` | controller | compute nodes only |
| per-node host keys | each node (pre-generated) | — (pinned in `known_hosts`, `StrictHostKeyChecking yes`) |

The compute nodes hold no keys at all, so a compromised compute node cannot reach the controller or another compute node.

## Traffic policy

| From → To | Allowed? | Enforced by |
|---|---|---|
| Operator host → any node :22 | yes | nftables `admin_hosts` set |
| Operator host → controller :8080 (web console) | yes, login required | nftables `admin_hosts` set + PBKDF2 login + fail2ban `minicloud-web` |
| Controller → compute :22 | yes (scheduler RPC) | nftables `admin_hosts` set |
| Compute → controller :514/tcp | yes (log shipping) | nftables `compute_nodes` set |
| Compute → compute, compute → controller :22 | **no**, logged `MC-DROP-IN` | nftables input policy drop |
| Guest → guest (same node) | **no** | bridge `<port isolated='yes'/>` |
| Guest → 10.10.0.0/24, other tenant subnets | **no**, logged `MC-GUEST-TO-MGMT` | nftables forward (priority −10) |
| Guest → its hypervisor (except DHCP/DNS) | **no**, logged `MC-GUEST-TO-HOST` | nftables input on `mcbr-tenant` |
| Guest → internet | yes (NAT) | libvirt NAT |
| Anyone → guest | per security group | libvirt nwfilter `mc-sg-*` |
| LAN → laptop :8N01–8N10 | yes, LAN subnet only | ufw on the laptop |
| Operator host → compute :8N01–8N10 | only published ports | nftables set `published` (kept by `mc-guest-publish`) |
| Compute → published guest port | only ports its security group allows | `mc publish` refuses others; nwfilter `mc-sg-web` |

Guests boot from a NoCloud seed disk, which carries JSON meta-data with the compute node's guest SSH key. Guest logins are therefore key-based too.

Each guest's SSH host keys are pinned the way OpenStack does it. CirrOS prints them to its serial console, and libvirt logs that console on the compute node. `mc-guest-create` copies the keys from the log into `/var/lib/minicloud/guest_known_hosts`. The console is out-of-band, so a spoofed guest on the tenant network can't inject keys there. SSH to guests then runs with `StrictHostKeyChecking yes`, which means no host key in MiniCloud is ever accepted on first use.
On every node, sshd allows key authentication only (no passwords), no root login, only the `cloudadmin` user, `MaxAuthTries 3`, and logs at `LogLevel VERBOSE`.
