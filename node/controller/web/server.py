#!/usr/bin/env python3
"""MiniCloud web console: JSON API + static single-page app (stdlib only).

Security model
  * Listens on the controller's management IP; nftables lets only the
    operator host reach port 8080.
  * Users live in /var/lib/minicloud/web_users.json with PBKDF2-SHA256 hashes
    (create/change with `mc-web-passwd`).
  * Session cookie: random 256-bit token, HttpOnly, SameSite=Strict, 8 h.
  * Every state-changing request must carry the session's CSRF token in the
    X-CSRF-Token header.
  * Logins and actions go to syslog as "minicloud-web", which feeds the
    central security log and a fail2ban jail.
"""

import hashlib
import hmac
import json
import os
import re
import secrets
import sys
import syslog
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
import cloud  # noqa: E402
import scheduler  # noqa: E402

STATIC_DIR = os.path.join(HERE, "static")
USERS_FILE = "/var/lib/minicloud/web_users.json"
SESSION_TTL = 8 * 3600
PORT = 8080
CONTENT_TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
                 ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml"}
SECURITY_HEADERS = {
    "Content-Security-Policy": "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; "
                               "base-uri 'none'; form-action 'self'",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Cache-Control": "no-store",
}

syslog.openlog("minicloud-web", syslog.LOG_PID, syslog.LOG_AUTH)
sessions = {}            # token -> {"user", "csrf", "expires"}
sessions_lock = threading.Lock()
metrics_cache = {}       # (flavor, strategy) -> (timestamp, view); node metrics cost ~1.6 s
metrics_lock = threading.Lock()


def audit(message):
    syslog.syslog(syslog.LOG_NOTICE, message)


def verify_password(user, password):
    try:
        with open(USERS_FILE) as fh:
            rec = json.load(fh).get(user)
    except FileNotFoundError:
        return False
    if not rec:
        hashlib.pbkdf2_hmac("sha256", b"x", b"x" * 16, 200_000)   # same cost for unknown users
        return False
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(rec["salt"]), rec["iterations"])
    return hmac.compare_digest(digest.hex(), rec["hash"])


def cached_node_view(cfg, flavors, flavor, strategy):
    key = (flavor, strategy)
    with metrics_lock:
        hit = metrics_cache.get(key)
        if hit and time.time() - hit[0] < 4:
            return hit[1]
    view = cloud.node_view(cfg, flavors, flavor, strategy)
    with metrics_lock:
        metrics_cache[key] = (time.time(), view)
    return view


class Handler(BaseHTTPRequestHandler):
    server_version = "MiniCloud"
    sys_version = ""

    # ------------------------------------------------------------ plumbing
    def log_message(self, fmt, *args):   # keep the journal readable
        pass

    def client_ip(self):
        return self.client_address[0]

    def send(self, status, body=b"", content_type="application/json", headers=None):
        self.send_response(status)
        for k, v in {**SECURITY_HEADERS, **(headers or {})}.items():
            self.send_header(k, v)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def json(self, obj, status=HTTPStatus.OK, headers=None):
        self.send(status, json.dumps(obj).encode(), headers=headers)

    def error(self, status, message):
        self.json({"error": message}, status)

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > 64 * 1024:
            raise cloud.CloudError("request too large")
        if not length:
            return {}
        if not self.headers.get("Content-Type", "").startswith("application/json"):
            raise cloud.CloudError("expected application/json")
        return json.loads(self.rfile.read(length))

    def session(self):
        m = re.search(r"(?:^|;\s*)mc_session=([A-Za-z0-9_-]+)", self.headers.get("Cookie", ""))
        if not m:
            return None
        with sessions_lock:
            s = sessions.get(m.group(1))
            if s and s["expires"] > time.time():
                return {**s, "token": m.group(1)}
            sessions.pop(m.group(1), None)
        return None

    # ------------------------------------------------------------- routing
    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def do_DELETE(self):
        self.dispatch("DELETE")

    def dispatch(self, method):
        url = urlparse(self.path)
        path, query = url.path, {k: v[0] for k, v in parse_qs(url.query).items()}
        if not path.startswith("/api/"):
            return self.static(path) if method == "GET" else self.error(405, "method not allowed")

        if path == "/api/login" and method == "POST":
            return self.login()
        sess = self.session()
        if not sess:
            return self.error(401, "not signed in")
        if method != "GET" and not hmac.compare_digest(self.headers.get("X-CSRF-Token", ""), sess["csrf"]):
            audit(f"CSRF_REJECT user={sess['user']} src={self.client_ip()} path={path}")
            return self.error(403, "missing or invalid CSRF token")

        cfg, flavors = scheduler.load_config(), scheduler.load_flavors()
        try:
            return self.route(method, path, query, sess, cfg, flavors)
        except scheduler.NoValidHost as e:
            return self.json({"error": str(e), "decision": e.decision}, 409)
        except cloud.CloudError as e:
            return self.error(400, str(e))
        except (ValueError, KeyError) as e:
            return self.error(400, f"bad request: {e}")

    def route(self, method, path, q, sess, cfg, flavors):
        user, ip = sess["user"], self.client_ip()
        inst = re.match(r"^/api/instances/([a-z0-9-]+)(?:/(console|action))?$", path)

        if path == "/api/session" and method == "GET":
            return self.json({"user": user, "csrf": sess["csrf"]})
        if path == "/api/logout" and method == "POST":
            with sessions_lock:
                sessions.pop(sess["token"], None)
            audit(f"LOGOUT user={user} src={ip}")
            return self.json({"ok": True}, headers={"Set-Cookie": "mc_session=; Max-Age=0; Path=/"})

        if path == "/api/overview" and method == "GET":
            return self.json({"nodes": cached_node_view(cfg, flavors, "small", None),
                              "instances": cloud.list_instances(),
                              "decisions": cloud.decisions(cfg, 5),
                              "security": {k: v for k, v in cloud.security_events(0).items() if k != "events"}})
        if path == "/api/nodes" and method == "GET":
            flavor = q.get("flavor", "small")
            if flavor not in flavors:
                raise cloud.CloudError(f"unknown flavor '{flavor}'")
            strategy = q.get("strategy") if q.get("strategy") in ("spread", "pack") else None
            return self.json(cached_node_view(cfg, flavors, flavor, strategy))
        if path == "/api/flavors" and method == "GET":
            return self.json(flavors)
        if path == "/api/images" and method == "GET":
            return self.json(cloud.images())
        if path == "/api/secgroups" and method == "GET":
            return self.json(cloud.secgroups())
        if path == "/api/config" and method == "GET":
            return self.json({s: dict(cfg[s]) for s in cfg.sections()})
        if path == "/api/decisions" and method == "GET":
            return self.json(cloud.decisions(cfg, min(int(q.get("limit", 30)), 200)))
        if path == "/api/security" and method == "GET":
            return self.json(cloud.security_events(min(int(q.get("limit", 400)), 2000)))
        if path == "/api/security/bans" and method == "GET":
            return self.json(cloud.bans())
        if path == "/api/security/unban" and method == "POST":
            ipaddr = self.body().get("ip", "")
            audit(f"ACTION user={user} src={ip} unban ip={ipaddr}")
            return self.json(cloud.unban(ipaddr))

        if path == "/api/instances" and method == "GET":
            return self.json(cloud.list_instances())
        if path == "/api/instances" and method == "POST":
            b = self.body()
            if not b.get("dry_run"):
                audit(f"ACTION user={user} src={ip} launch name={b.get('name')} "
                      f"flavor={b.get('flavor')} secgroup={b.get('secgroup')}")
            with metrics_lock:
                metrics_cache.clear()
            return self.json(cloud.launch(cfg, flavors, b.get("name"), b.get("flavor", "small"),
                                          b.get("secgroup", "default"), b.get("strategy"),
                                          b.get("host") or None, bool(b.get("dry_run")),
                                          b.get("image") or "cirros"))
        if inst and inst.group(2) is None and method == "DELETE":
            audit(f"ACTION user={user} src={ip} terminate name={inst.group(1)}")
            with metrics_lock:
                metrics_cache.clear()
            return self.json(cloud.delete(cfg, inst.group(1)))
        if inst and inst.group(2) == "action" and method == "POST":
            action = self.body().get("action")
            audit(f"ACTION user={user} src={ip} {action} name={inst.group(1)}")
            if action == "publish":
                return self.json(cloud.publish(cfg, inst.group(1), 80))
            if action == "unpublish":
                return self.json(cloud.unpublish(cfg, inst.group(1)))
            return self.json(cloud.power(cfg, inst.group(1), action))
        if inst and inst.group(2) == "console" and method == "GET":
            return self.json({"log": cloud.console_log(inst.group(1), min(int(q.get("lines", 150)), 2000))})

        return self.error(404, "no such endpoint")

    # ------------------------------------------------------------- handlers
    def login(self):
        ip = self.client_ip()
        try:
            b = self.body()
        except (cloud.CloudError, ValueError):
            return self.error(400, "bad request")
        user, password = str(b.get("username", ""))[:64], str(b.get("password", ""))
        if not verify_password(user, password):
            safe_user = re.sub(r"[^A-Za-z0-9_.-]", "?", user) or "-"
            audit(f"AUTH_FAIL user={safe_user} src={ip}")
            time.sleep(1)   # slow down online guessing; fail2ban handles the rest
            return self.error(401, "invalid username or password")
        token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        with sessions_lock:
            now = time.time()
            for t in [t for t, s in sessions.items() if s["expires"] < now]:
                del sessions[t]
            sessions[token] = {"user": user, "csrf": csrf, "expires": now + SESSION_TTL}
        audit(f"AUTH_OK user={user} src={ip}")
        cookie = f"mc_session={token}; HttpOnly; SameSite=Strict; Path=/; Max-Age={SESSION_TTL}"
        return self.json({"user": user, "csrf": csrf}, headers={"Set-Cookie": cookie})

    def static(self, path):
        rel = "index.html" if path in ("/", "") else path.lstrip("/")
        full = os.path.realpath(os.path.join(STATIC_DIR, rel))
        if not full.startswith(STATIC_DIR + os.sep) or not os.path.isfile(full):
            return self.send(404, b"not found", "text/plain")
        with open(full, "rb") as fh:
            data = fh.read()
        self.send(200, data, CONTENT_TYPES.get(os.path.splitext(full)[1], "application/octet-stream"))


def main():
    bind = cloud.node_env().get("NODE_IP", "127.0.0.1")
    httpd = ThreadingHTTPServer((bind, PORT), Handler)
    print(f"MiniCloud console on http://{bind}:{PORT}", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
