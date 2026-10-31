"""MiniCloud control-plane operations, shared by the `mc` CLI and the web console.

Everything that touches a compute node goes through SSH to the agent commands
in node/compute/bin. All user-supplied names are validated here, because they
end up in remote shell commands.
"""

import fcntl
import json
import os
import re
import subprocess
import time

import scheduler

STATE_DIR = "/var/lib/minicloud"
DB_FILE = f"{STATE_DIR}/instances.json"
LOCK_FILE = f"{STATE_DIR}/scheduler.lock"
SECURITY_LOG = "/var/log/minicloud/security.log"
PUBLIC_HOST_FILE = f"{STATE_DIR}/public_host"   # operator laptop's LAN IP, written by host/sites-proxy.sh
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,30}$")
POWER_ACTIONS = ("start", "stop", "reboot")


class CloudError(Exception):
    pass


def check_name(kind, value):
    if not isinstance(value, str) or not NAME_RE.match(value):
        raise CloudError(f"invalid {kind} '{value}': use 1-31 lowercase letters, digits or '-'")
    return value


def node_env():
    env = {}
    with open("/etc/minicloud/node.env") as fh:
        for line in fh:
            k, _, v = line.strip().partition("=")
            env[k] = v.strip('"')
    return env


def compute_nodes():
    return node_env()["COMPUTE_NODES"].split()


def images():
    cfg = scheduler._read_ini(f"{scheduler.ETC_DIR}/images.conf")
    return {name: dict(cfg[name]) for name in cfg.sections()}


def site_url(port):
    try:
        with open(PUBLIC_HOST_FILE) as fh:
            host = fh.read().strip()
    except FileNotFoundError:
        host = "<laptop-ip>"
    return f"http://{host}:{port}"


def load_db():
    try:
        with open(DB_FILE) as fh:
            return json.load(fh)
    except FileNotFoundError:
        return {}


def save_db(db):
    tmp = DB_FILE + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(db, fh, indent=2)
    os.replace(tmp, DB_FILE)


def agent(node, command, timeout=60):
    """Run an agent command on a compute node and parse its last JSON line."""
    r = scheduler.ssh(node, command, timeout)
    try:
        return json.loads(r.stdout.strip().splitlines()[-1])
    except (IndexError, json.JSONDecodeError):
        return {"ok": False, "error": r.stderr.strip() or "no output from node"}


# ------------------------------------------------------------------- read views

def node_view(cfg, flavors, flavor_name="small", strategy=None):
    """Live metrics per compute node plus what the scheduler would do with them."""
    flavor = flavors[flavor_name]
    strategy = strategy or cfg["scheduler"]["strategy"]
    view = []
    for m in scheduler.collect_all(compute_nodes(), cfg):
        reason = scheduler.filter_node(m, flavor, cfg)
        entry = {"node": m["node"], "metrics": m, "rejected": reason}
        if "error" not in m:
            entry["vcpu_cap"] = scheduler.vcpu_cap(m, cfg)
            entry["ram_capacity_mb"] = int(scheduler.ram_capacity_mb(m, cfg["filters"]))
        if not reason:
            score, parts = scheduler.weigh_node(m, flavor, cfg, strategy)
            entry.update(score=round(score, 4), parts={k: round(v, 4) for k, v in parts.items()})
        view.append(entry)
    return {"flavor": flavor_name, "strategy": strategy, "nodes": view}


def list_instances():
    db = load_db()
    live = {}
    for node in compute_nodes():
        r = scheduler.ssh(node, "mc-guest-list", timeout=20)
        for line in r.stdout.splitlines():
            g = json.loads(line)
            live[g["instance"]] = g
    out = []
    for name, inst in sorted(db.items(), key=lambda kv: kv[1]["created"]):
        g = live.pop(name, {})
        out.append({"name": name, **inst, "image": inst.get("image", "cirros"),
                    "state": g.get("state", "missing"), "ip": g.get("ip") or inst["ip"],
                    "urls": [site_url(p) for p in inst.get("published", {})], "tracked": True})
    for name, g in live.items():   # running on a node but unknown to the controller
        out.append({"name": name, "node": g["node"], "flavor": "?", "image": "?", "state": g["state"],
                    "ip": g["ip"], "secgroup": "?", "created": "", "urls": [], "tracked": False})
    return out


def secgroups():
    """[{name, inbound}] parsed from mc-secgroup-list on the first compute node."""
    r = scheduler.ssh(compute_nodes()[0], "mc-secgroup-list", timeout=20)
    groups = []
    for line in r.stdout.splitlines():
        m = re.match(r"^(\S+)\s+inbound allowed: (.*)$", line)
        if m:
            groups.append({"name": m.group(1), "inbound": [x.strip() for x in m.group(2).split(",")]})
    return groups


def decisions(cfg, limit=20):
    try:
        with open(cfg["scheduler"]["json_log_file"]) as fh:
            lines = fh.readlines()[-limit:]
    except FileNotFoundError:
        return []
    return [json.loads(line) for line in reversed(lines)]


# ---------------------------------------------------------------------- actions

def launch(cfg, flavors, name, flavor_name="small", secgroup="default",
           strategy=None, host=None, dry_run=False, image="cirros"):
    """Schedule and boot an instance. Returns {"decision": ..., "instance": ...}."""
    check_name("instance name", name)
    check_name("security group", secgroup)
    if flavor_name not in flavors:
        raise CloudError(f"unknown flavor '{flavor_name}'")
    if strategy not in (None, "", "spread", "pack"):
        raise CloudError(f"unknown strategy '{strategy}'")
    flavor = flavors[flavor_name]
    img = images().get(image)
    if not img:
        raise CloudError(f"unknown image '{image}'")
    if flavor["ram_mb"] < int(img["min_ram_mb"]) or flavor["disk_gb"] < int(img["min_disk_gb"]):
        raise CloudError(f"image {image} needs at least {img['min_ram_mb']} MB RAM and "
                         f"{img['min_disk_gb']} GB disk; try --flavor site")

    # One placement at a time: otherwise two concurrent requests could both
    # see the same free RAM and overbook a node.
    with open(LOCK_FILE, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if name in load_db():
            raise CloudError(f"instance {name} already exists")
        nodes = compute_nodes()
        if host:   # admin pin: filters still run, but only this node is a candidate
            if host not in nodes:
                raise CloudError(f"unknown compute node {host}")
            nodes = [host]
        decision = scheduler.schedule(name, flavor_name, flavor, nodes, cfg, strategy or None)
        if dry_run:
            return {"decision": decision, "instance": None}

        node, req = decision["chosen"], decision["request"]
        log = scheduler.get_logger(cfg)
        t0 = time.time()
        result = agent(node, f"mc-guest-create {name} {flavor['vcpus']} {flavor['ram_mb']} "
                             f"{flavor['disk_gb']} {secgroup} {image}", timeout=180)
        if not result.get("ok"):
            log.info(f"[{req}] FAILED to boot {name} on {node}: {result.get('error')}")
            raise CloudError(f"boot failed on {node}: {result.get('error')}")

        log.info(f"[{req}] LAUNCHED {name} on {node} ip={result['ip']} "
                 f"secgroup={result['secgroup']} hostkey={result.get('hostkey', '?')} "
                 f"in {time.time() - t0:.1f}s")
        db = load_db()
        db[name] = {"node": node, "flavor": flavor_name, "image": image, "ip": result["ip"],
                    "secgroup": result["secgroup"], "request": req, "published": {},
                    "created": time.strftime("%Y-%m-%d %H:%M:%S")}
        save_db(db)
        return {"decision": decision, "instance": {"name": name, **db[name]}}


def _node_of(name):
    check_name("instance name", name)
    db = load_db()
    if name not in db:
        raise CloudError(f"no such instance {name}")
    return db[name]["node"]


def delete(cfg, name):
    with open(LOCK_FILE, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        node = _node_of(name)
        result = agent(node, f"mc-guest-delete {name}")
        # Keep the record unless the VM is really gone, so nothing is orphaned
        if not result.get("ok") and "no such instance" not in result.get("error", ""):
            raise CloudError(f"delete failed on {node}: {result.get('error')}")
        db = load_db()
        del db[name]
        save_db(db)
        scheduler.get_logger(cfg).info(f"DELETED {name} from {node}")
        return result


def power(cfg, name, action):
    if action not in POWER_ACTIONS:
        raise CloudError(f"unknown action '{action}'")
    node = _node_of(name)
    result = agent(node, f"mc-guest-power {name} {action}", timeout=90)
    if not result.get("ok"):
        raise CloudError(result.get("error", "power action failed"))
    scheduler.get_logger(cfg).info(f"POWER {action.upper()} {name} on {node}")
    return result


def console_log(name, lines=120):
    node = _node_of(name)
    r = scheduler.ssh(node, f"mc-guest-console {name} {int(lines)}", timeout=20)
    return r.stdout


# --------------------------------------------------------------------- websites

def _port_range(node):
    """computeN publishes on 8N01..8N(SITE_PORTS_PER_NODE)."""
    n = int(node.removeprefix("compute"))
    per_node = int(node_env().get("SITE_PORTS_PER_NODE", 10))
    return range(8000 + 100 * n + 1, 8000 + 100 * n + 1 + per_node)


def publish(cfg, name, guest_port=80):
    """Expose a guest port through the compute node and the operator's LAN relay."""
    guest_port = int(guest_port)
    if not 1 <= guest_port <= 65535:
        raise CloudError(f"invalid port {guest_port}")
    with open(LOCK_FILE, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        db = load_db()
        node = _node_of(name)
        inst = db[name]
        allowed = next((g["inbound"] for g in secgroups() if g["name"] == inst["secgroup"]), [])
        if f"tcp:{guest_port}" not in allowed:
            raise CloudError(f"security group '{inst['secgroup']}' does not allow tcp:{guest_port}; "
                             f"launch with --secgroup web")
        published = inst.setdefault("published", {})
        for public, port in published.items():
            if port == guest_port:
                return {"instance": name, "port": int(public), "url": site_url(public)}
        used = {int(p) for i in db.values() if i["node"] == node for p in i.get("published", {})}
        free = [p for p in _port_range(node) if p not in used]
        if not free:
            raise CloudError(f"all website ports on {node} are in use")
        public = free[0]
        result = agent(node, f"mc-guest-publish add {public} {name} {guest_port}")
        if not result.get("ok"):
            raise CloudError(result.get("error", "publish failed"))
        published[str(public)] = guest_port
        save_db(db)
        scheduler.get_logger(cfg).info(f"PUBLISHED {name} port {guest_port} as {node}:{public}")
        return {"instance": name, "port": public, "url": site_url(public)}


def unpublish(cfg, name):
    with open(LOCK_FILE, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        db = load_db()
        node = _node_of(name)
        for public in list(db[name].get("published", {})):
            agent(node, f"mc-guest-publish remove {public}")
        db[name]["published"] = {}
        save_db(db)
        scheduler.get_logger(cfg).info(f"UNPUBLISHED {name}")
        return {"ok": True, "instance": name}


def show(name):
    _node_of(name)
    inst = next(i for i in list_instances() if i["name"] == name)
    return inst


# --------------------------------------------------------------------- security

_FIREWALL_RE = re.compile(r"(MC-[A-Z-]+): .*SRC=(\S+) DST=(\S+) .*?PROTO=(\S+)(?: .*?DPT=(\d+))?")


def classify(line):
    """Turn one central-security-log line into {time, node, type, summary}."""
    parts = line.rstrip("\n").split(" ", 3)
    if len(parts) < 4:
        return None
    ts, node, tag, msg = parts
    ev = {"time": ts, "node": node, "source": tag.rstrip(":")}
    if (m := _FIREWALL_RE.search(msg)):
        port = f":{m.group(5)}" if m.group(5) else ""
        ev.update(type="firewall", summary=f"{m.group(1)} {m.group(2)} → {m.group(3)}{port} {m.group(4)}")
    elif "RESOURCE_ALERT" in msg or "RESOURCE_OK" in msg:
        ev.update(type="resource", summary=msg.strip())
    elif tag.startswith("fail2ban"):
        if not re.search(r" (Ban|Unban|Found) ", msg):
            return None   # restart chatter from before the forwarding filter was narrowed
        ev.update(type="ban", summary=msg.strip())
    elif 'key="mc-' in msg:
        key = re.search(r'key="(mc-[a-z-]+)"', msg).group(1)
        comm = re.search(r'comm="([^"]*)"', msg)
        ev.update(type="audit", summary=f"{key} changed by {comm.group(1) if comm else '?'}")
    elif tag.startswith("minicloud-web"):
        ev.update(type="web", summary=msg.strip())
    elif tag.startswith("sshd"):
        kind = "login" if "Accepted" in msg else "ssh-fail"
        ev.update(type=kind, summary=re.sub(r" port \d+.*", "", msg.strip()))
    else:
        ev.update(type="other", summary=msg.strip())
    return ev


def security_events(limit=400):
    try:
        with open(SECURITY_LOG, errors="replace") as fh:
            lines = fh.readlines()
    except OSError as e:
        raise CloudError(f"cannot read {SECURITY_LOG}: {e}")
    events = [e for e in map(classify, lines) if e]
    counts = {}
    for e in events:
        counts[e["type"]] = counts.get(e["type"], 0) + 1
    recent = events[-limit:] if limit else []
    return {"total": len(events), "counts": counts, "events": list(reversed(recent))}


def bans():
    def ask(node):
        cmd = "sudo fail2ban-client get sshd banip 2>/dev/null"
        if node == "controller":
            out = subprocess.run(cmd, shell=True, capture_output=True, text=True).stdout
        else:
            out = scheduler.ssh(node, cmd, timeout=15).stdout
        return out.split()
    return [{"node": n, "banned": ask(n)} for n in ["controller", *compute_nodes()]]


def unban(ip):
    if not re.match(r"^\d{1,3}(\.\d{1,3}){3}$", ip or ""):
        raise CloudError(f"invalid IP '{ip}'")
    subprocess.run(["sudo", "fail2ban-client", "unban", ip], capture_output=True)
    for node in compute_nodes():
        scheduler.ssh(node, f"sudo fail2ban-client unban {ip}", timeout=15)
    return {"ok": True, "unbanned": ip}
