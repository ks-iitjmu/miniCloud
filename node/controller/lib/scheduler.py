"""MiniCloud scheduler: decide which compute node a new instance lands on.

Placement works like OpenStack Nova's FilterScheduler, in two stages:

1. Filter: drop every node that cannot host the instance (not enough
   unallocated RAM, vCPU overcommit exceeded, too little disk, CPU saturated,
   unreachable or too slow).
2. Weigh: score the surviving nodes on three metrics, each normalised to 0..1:
     cpu     = 1 - cpu_util/100                     (idle CPU)
     ram     = unallocated RAM after placement / RAM capacity
     latency = 1 - rtt / max_latency_ms             (controller -> node)
   score = sum(weight_i * metric_i) / sum(weights)
   With strategy "pack" the cpu and ram metrics are inverted, so the fullest
   node that still passes the filters wins.
"""

import configparser
import json
import logging
import re
import subprocess
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

ETC_DIR = "/opt/minicloud/controller/etc"


class NoValidHost(Exception):
    def __init__(self, message, decision):
        super().__init__(message)
        self.decision = decision


def _read_ini(path):
    cfg = configparser.ConfigParser(inline_comment_prefixes=(";", "#"))
    if not cfg.read(path):
        raise SystemExit(f"cannot read {path}")
    return cfg


def load_config(path=f"{ETC_DIR}/scheduler.conf"):
    return _read_ini(path)


def load_flavors(path=f"{ETC_DIR}/flavors.conf"):
    cfg = _read_ini(path)
    return {name: {k: int(v) for k, v in cfg[name].items()} for name in cfg.sections()}


def get_logger(cfg):
    log = logging.getLogger("scheduler")
    if not log.handlers:
        log.setLevel(logging.INFO)
        fmt = logging.Formatter("%(asctime)s %(message)s", "%Y-%m-%d %H:%M:%S")
        for handler in (logging.FileHandler(cfg["scheduler"]["log_file"]), logging.StreamHandler()):
            handler.setFormatter(fmt)
            log.addHandler(handler)
    return log


# ---------------------------------------------------------------- metrics

def ssh(node, command, timeout):
    return subprocess.run(["ssh", "-o", "BatchMode=yes", node, command],
                          capture_output=True, text=True, timeout=timeout)


def ping_ms(node, count):
    r = subprocess.run(["ping", "-q", "-c", str(count), "-i", "0.2", "-W", "1", node],
                       capture_output=True, text=True)
    m = re.search(r"= [\d.]+/([\d.]+)/", r.stdout)
    return float(m.group(1)) if m else None


def collect_node(node, cfg):
    sc = cfg["scheduler"]
    try:
        r = ssh(node, "mc-node-metrics", sc.getint("metrics_timeout"))
        if r.returncode != 0:
            return {"node": node, "error": r.stderr.strip() or f"exit {r.returncode}"}
        metrics = json.loads(r.stdout)
    except subprocess.TimeoutExpired:
        return {"node": node, "error": "metrics timeout"}
    except json.JSONDecodeError:
        return {"node": node, "error": "bad metrics output"}
    metrics["node"] = node
    metrics["latency_ms"] = ping_ms(node, sc.getint("ping_count"))
    return metrics


def collect_all(nodes, cfg):
    with ThreadPoolExecutor(max_workers=len(nodes)) as pool:
        return list(pool.map(lambda n: collect_node(n, cfg), nodes))


# ----------------------------------------------------------------- filters

def ram_capacity_mb(m, f):
    return m["mem_total_mb"] * f.getfloat("ram_allocation_ratio") - f.getint("reserved_host_ram_mb")


def filter_node(m, flavor, cfg):
    """Return None if the node can host the flavor, else the rejection reason."""
    f = cfg["filters"]
    if "error" in m:
        return f"ComputeFilter: node unreachable ({m['error']})"

    unallocated = ram_capacity_mb(m, f) - m["mem_alloc_mb"]
    if flavor["ram_mb"] > unallocated:
        return f"RamFilter: needs {flavor['ram_mb']}MB, {int(unallocated)}MB unallocated"
    actually_free = m["mem_avail_mb"] - f.getint("reserved_host_ram_mb")
    if flavor["ram_mb"] > actually_free:
        return f"RamFilter: needs {flavor['ram_mb']}MB, only {actually_free}MB really free"

    cap = vcpu_cap(m, cfg)
    if m["vcpus_alloc"] + flavor["vcpus"] > cap:
        return f"CoreFilter: {m['vcpus_alloc']}+{flavor['vcpus']} vCPUs > cap {cap:g}"

    disk_left = m["disk_free_gb"] - flavor["disk_gb"]
    if disk_left < f.getint("min_disk_free_gb"):
        return f"DiskFilter: only {m['disk_free_gb']}GB free"

    if m["cpu_util"] > f.getfloat("max_cpu_util"):
        return f"CpuUtilFilter: CPU {m['cpu_util']}% > {f.getfloat('max_cpu_util'):g}%"

    if m["latency_ms"] is None:
        return "LatencyFilter: no ping reply"
    if m["latency_ms"] > f.getfloat("max_latency_ms"):
        return f"LatencyFilter: {m['latency_ms']}ms > {f.getfloat('max_latency_ms'):g}ms"
    return None


# ----------------------------------------------------------------- weights

def weigh_node(m, flavor, cfg, strategy):
    """Return (score, {metric: weighted contribution}) for a node that passed the filters."""
    f, w = cfg["filters"], cfg["weights"]
    capacity = ram_capacity_mb(m, f)
    norm = {
        "cpu": 1 - m["cpu_util"] / 100,
        "ram": max(0.0, (capacity - m["mem_alloc_mb"] - flavor["ram_mb"]) / capacity),
        "latency": 1 - min(m["latency_ms"] / f.getfloat("max_latency_ms"), 1.0),
    }
    if strategy == "pack":
        norm["cpu"], norm["ram"] = 1 - norm["cpu"], 1 - norm["ram"]
    total_weight = sum(w.getfloat(k) for k in norm) or 1.0
    parts = {k: w.getfloat(k) * v / total_weight for k, v in norm.items()}
    return sum(parts.values()), parts


# --------------------------------------------------------------- decision

def vcpu_cap(m, cfg):
    return m["cpus"] * cfg["filters"].getfloat("cpu_allocation_ratio")


def describe(m, cfg):
    if "error" in m:
        return f"{m['node']:<9} unreachable"
    return (f"{m['node']:<9} cpu={m['cpu_util']:5.1f}%  "
            f"ram_alloc={m['mem_alloc_mb']:>5}/{m['mem_total_mb']}MB  "
            f"ram_free={m['mem_avail_mb']:>5}MB  "
            f"vcpu={m['vcpus_alloc']}/{vcpu_cap(m, cfg):g}  guests={m['guests']}  "
            f"lat={m['latency_ms'] if m['latency_ms'] is not None else '-'}ms")


def schedule(name, flavor_name, flavor, nodes, cfg, strategy=None):
    """Pick a compute node for the instance. Logs every step and returns the
    decision record (decision["chosen"] is the node); raises NoValidHost."""
    strategy = strategy or cfg["scheduler"]["strategy"]
    log = get_logger(cfg)
    req = "req-" + uuid.uuid4().hex[:6]
    log.info(f"[{req}] REQUEST instance={name} flavor={flavor_name} "
             f"({flavor['vcpus']} vCPU, {flavor['ram_mb']}MB RAM, {flavor['disk_gb']}GB disk) "
             f"strategy={strategy}")

    t0 = time.time()
    metrics = collect_all(nodes, cfg)
    log.info(f"[{req}] collected metrics from {len(nodes)} nodes in {time.time() - t0:.1f}s")

    candidates, report = [], []
    for m in metrics:
        reason = filter_node(m, flavor, cfg)
        entry = {"node": m["node"], "metrics": m}
        if reason:
            log.info(f"[{req}]   {describe(m, cfg)}  -> REJECT {reason}")
            entry["rejected"] = reason
        else:
            score, parts = weigh_node(m, flavor, cfg, strategy)
            breakdown = " + ".join(f"{k} {v:.3f}" for k, v in parts.items())
            log.info(f"[{req}]   {describe(m, cfg)}  -> PASS  score={score:.3f} ({breakdown})")
            entry.update(score=round(score, 4), parts={k: round(v, 4) for k, v in parts.items()})
            candidates.append(entry)
        report.append(entry)

    # Highest score wins; ties go to the node with fewer guests, then by name
    candidates.sort(key=lambda e: (-e["score"], e["metrics"]["guests"], e["node"]))
    decision = {"request": req, "instance": name, "flavor": flavor_name,
                "strategy": strategy, "time": time.strftime("%Y-%m-%dT%H:%M:%S"),
                "nodes": report, "chosen": candidates[0]["node"] if candidates else None}
    with open(cfg["scheduler"]["json_log_file"], "a") as fh:
        fh.write(json.dumps(decision) + "\n")

    if not candidates:
        log.info(f"[{req}] DECISION no valid host for {name} — request rejected")
        raise NoValidHost(f"no compute node can host flavor '{flavor_name}'", decision)

    best = candidates[0]
    margin = f", margin {best['score'] - candidates[1]['score']:.3f} over {candidates[1]['node']}" \
        if len(candidates) > 1 else ""
    log.info(f"[{req}] DECISION {name} -> {best['node']} (score {best['score']:.3f}{margin})")
    return decision
