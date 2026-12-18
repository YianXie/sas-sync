#!/usr/bin/env python3
"""SAS Sync phone server: a small authenticated HTTP API so the iPhone app can use the Mac's backend.

Everything still runs on the Mac (Gmail token, Hermes cron jobs, Python scripts); the iPhone is a remote
control + reader. Each endpoint shells out to the same *_cli.sh wrappers the macOS app uses, so behaviour
is identical on both devices.

Usage:
  sas_server.py serve               # run the server (launchd runs this)
  sas_server.py info                # JSON: enabled/running, port, token, URLs, pairing link
  sas_server.py enable | disable    # install/remove the LaunchAgent (starts/stops the server)
  sas_server.py rotate-token        # new token (unpairs phones), restarts the server
"""
import hmac, json, os, plistlib, re, secrets, socket, subprocess, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, unquote, urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sas_bulletin as sb  # noqa: E402

SCRIPTS = Path(__file__).resolve().parent
OUTDIR = sb.OUTDIR
SERVER_CFG = OUTDIR / "server.json"
LOG = OUTDIR / "server.log"
LABEL = "com.ianxie.sassync.server"
AGENT = Path.home() / "Library/LaunchAgents" / f"{LABEL}.plist"
DEFAULT_PORT = 8787
CLI = {"bulletin": SCRIPTS / "sas_bulletin_cli.sh", "tasks": SCRIPTS / "sas_tasks_cli.sh",
       "enews": SCRIPTS / "sas_enews_cli.sh"}
FILE_TYPES = {".html": "text/html; charset=utf-8", ".htm": "text/html; charset=utf-8",
              ".md": "text/markdown; charset=utf-8", ".png": "image/png", ".jpg": "image/jpeg",
              ".css": "text/css"}
ENV = {**os.environ, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:"
       + str(Path.home() / ".local/bin") + ":" + os.environ.get("PATH", "")}
ENV.pop("HERMES_HOME", None)   # cron jobs live in the default Hermes home


# ---------- config / token ----------

def server_cfg():
    cfg = sb._load_json(SERVER_CFG, {})
    changed = False
    if not cfg.get("token"):
        cfg["token"], changed = secrets.token_urlsafe(24), True
    if not cfg.get("port"):
        cfg["port"], changed = DEFAULT_PORT, True
    if changed:
        save_cfg(cfg)
    return cfg


def save_cfg(cfg):
    OUTDIR.mkdir(parents=True, exist_ok=True)
    tmp = SERVER_CFG.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg, indent=1))
    tmp.chmod(0o600)
    tmp.replace(SERVER_CFG)


def addresses():
    """(.local hostname, LAN IPv4s, Tailscale IPv4s) for this Mac."""
    host = None
    try:
        host = subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True,
                              timeout=3).stdout.strip() or None
    except Exception:
        pass
    lan, ts = [], []
    try:
        out = subprocess.run(["ifconfig"], capture_output=True, text=True, timeout=3).stdout
        # Only Wi-Fi/Ethernet (en*) and Tailscale (utun*); skips VM bridges like Parallels' 10.211.55.x
        for iface, block in re.findall(r"(?m)^(\w+): flags=(.*(?:\n\t.*)*)", out):
            for ip in re.findall(r"\binet (\d+\.\d+\.\d+\.\d+)", block):
                a, b = (int(x) for x in ip.split(".")[:2])
                if iface.startswith("utun") and a == 100 and 64 <= b <= 127:   # Tailscale CGNAT range
                    ts.append(ip)
                elif iface.startswith("en") and not ip.startswith(("127.", "169.254.")):
                    lan.append(ip)
    except Exception:
        pass
    return host, lan, ts


def info():
    cfg = server_cfg()
    port = cfg["port"]
    host, lan, ts = addresses()
    urls = ([f"http://{host}.local:{port}"] if host else []) + [f"http://{ip}:{port}" for ip in lan + ts]
    pair = "sassync://pair?token=" + quote(cfg["token"], safe="") + "".join(
        "&url=" + quote(u, safe="") for u in urls)
    return {"enabled": AGENT.exists(), "running": _ping(port), "port": port, "token": cfg["token"],
            "urls": urls, "tailscale": bool(ts), "pair_url": pair, "log": str(LOG)}


def _ping(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.5):
            return True
    except OSError:
        return False


# ---------- LaunchAgent ----------

def _launchctl(*args):
    return subprocess.run(["launchctl", *args], capture_output=True, text=True)


def enable():
    server_cfg()
    AGENT.parent.mkdir(parents=True, exist_ok=True)
    plist = {"Label": LABEL,
             "ProgramArguments": ["/bin/bash", str(SCRIPTS / "sas_server_cli.sh"), "serve"],
             "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 10,
             "StandardOutPath": str(LOG), "StandardErrorPath": str(LOG),
             "EnvironmentVariables": {"PATH": ENV["PATH"]}}
    AGENT.write_bytes(plistlib.dumps(plist))
    dom = f"gui/{os.getuid()}"
    _launchctl("bootout", f"{dom}/{LABEL}")
    r = _launchctl("bootstrap", dom, str(AGENT))
    for _ in range(20):            # wait for the port to come up
        if _ping(server_cfg()["port"]):
            break
        time.sleep(0.25)
    return {"ok": r.returncode == 0 or _ping(server_cfg()["port"]), "output": (r.stdout + r.stderr)[-300:]}


def disable():
    r = _launchctl("bootout", f"gui/{os.getuid()}/{LABEL}")
    AGENT.unlink(missing_ok=True)
    return {"ok": True, "output": (r.stdout + r.stderr)[-300:]}


def rotate_token():
    cfg = server_cfg()
    cfg["token"] = secrets.token_urlsafe(24)
    save_cfg(cfg)
    if AGENT.exists():
        _launchctl("kickstart", "-k", f"gui/{os.getuid()}/{LABEL}")
    return {"ok": True, "output": "New token created; pair your phone again."}


# ---------- backend calls ----------

def run_cli(which, *args, timeout=120):
    try:
        r = subprocess.run(["/bin/bash", str(CLI[which]), *args], capture_output=True, text=True,
                           timeout=timeout, env=ENV)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return -1, "", "timed out"


def cli_json(which, *args, timeout=120):
    code, out, err = run_cli(which, *args, timeout=timeout)
    line = out.strip().splitlines()[-1] if out.strip() else ""
    try:
        return json.loads(line), None
    except ValueError:
        msg = " ".join((err or out).strip().splitlines()[-2:])
        return None, msg or "No response from backend"


def rel_file(p):
    """Absolute path under ~/.hermes/sas_bulletins -> 'files/<rel>' URL path for the phone."""
    if not p:
        return p
    try:
        return "files/" + quote(str(Path(p).resolve().relative_to(OUTDIR.resolve())))
    except ValueError:
        return ""


# ---------- HTTP ----------

class Handler(BaseHTTPRequestHandler):
    server_version = "SASSync/1"
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):   # noqa: A002 (base-class signature)
        sys.stderr.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), format % args))

    # --- helpers
    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else (
            json.dumps(body, ensure_ascii=False).encode() if ctype == "application/json" else body.encode())
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _authed(self):
        token = server_cfg()["token"]
        got = self.headers.get("Authorization", "")
        got = got[7:] if got.startswith("Bearer ") else ""
        if got and hmac.compare_digest(got.encode(), token.encode()):
            return True
        self._send(401, {"error": "Not paired: open SAS Sync on your Mac → Settings → iPhone and pair again."})
        return False

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 200_000:
            raise ValueError("body too large")
        raw = self.rfile.read(n) if n else b""
        return json.loads(raw or b"{}")

    def _result(self, data, err):
        if data is None:
            self._send(502, {"error": err})
        else:
            self._send(200, data)

    # --- routes
    def do_GET(self):
        if not self._authed():
            return
        path = urlparse(self.path).path
        if path.startswith("/files/"):
            return self._file(unquote(path[len("/files/"):]))
        if path == "/api/ping":
            return self._send(200, {"ok": True, "name": socket.gethostname(), "time": time.time()})
        if path == "/api/status":
            return self._result(*cli_json("bulletin", "status"))
        if path == "/api/bulletins":
            data, err = cli_json("bulletin", "list")
            for b in data or []:
                b["page"] = rel_file(b.get("page"))
            return self._result(data, err)
        if path == "/api/enews":
            data, err = cli_json("enews", "list")
            for e in (data or {}).get("issues", []):
                e["page"], e["raw"] = rel_file(e.get("page")), rel_file(e.get("raw"))
            return self._result(data, err)
        if path == "/api/enews/status":
            return self._result(*cli_json("enews", "status"))
        if path == "/api/tasks":
            return self._result(*cli_json("tasks", "json-list"))
        if path == "/api/tasks/status":
            return self._result(*cli_json("tasks", "json-status"))
        if path == "/api/config":
            return self._send(200, sb.load_config())
        if path == "/api/profile":
            p = OUTDIR / "profile.md"
            return self._send(200, {"text": p.read_text() if p.exists() else ""})
        self._send(404, {"error": "not found"})

    def do_PUT(self):
        if not self._authed():
            return
        path = urlparse(self.path).path
        try:
            body = self._body()
        except ValueError as e:
            return self._send(400, {"error": str(e)})
        if path == "/api/config":
            if not isinstance(body, dict):
                return self._send(400, {"error": "expected a JSON object"})
            cfg = sb._load_json(sb.CONFIG, {})       # merge: keep keys written by the scripts
            for k, v in body.items():
                d = sb.DEFAULTS.get(k)
                if k in sb.DEFAULTS and type(v) is type(d):
                    cfg[k] = v
            OUTDIR.mkdir(parents=True, exist_ok=True)
            tmp = sb.CONFIG.with_suffix(".tmp")
            tmp.write_text(json.dumps(cfg, indent=2, sort_keys=True))
            tmp.replace(sb.CONFIG)
            return self._send(200, sb.load_config())
        if path == "/api/profile":
            text = body.get("text") if isinstance(body, dict) else None
            if not isinstance(text, str):
                return self._send(400, {"error": "expected {text}"})
            (OUTDIR / "profile.md").write_text(text)
            return self._send(200, {"ok": True})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._authed():
            return
        path = urlparse(self.path).path
        try:
            body = self._body()
        except ValueError as e:
            return self._send(400, {"error": str(e)})
        m = re.fullmatch(r"/api/(bulletins|enews)/([\w-]+)/regen", path)
        if m:
            return self._result(*cli_json("bulletin" if m[1] == "bulletins" else "enews", "regen", m[2]))
        m = re.fullmatch(r"/api/tasks/([\w-]+)/complete", path)
        if m:
            return self._result(*cli_json("tasks", "complete", m[1]))
        if path == "/api/tasks/sync":
            code, out, err = run_cli("tasks", "sync", timeout=300)
            lines = out.splitlines()
            added = sum(l.startswith("ADDED") for l in lines)
            moved = sum(l.startswith("DUE->") for l in lines)
            if code != 0:
                last = (lines or err.splitlines() or ["unknown error"])[-1]
                return self._send(200, {"ok": False, "added": 0, "moved": 0, "message": f"Sync failed: {last}"})
            msg = "Assignments are up to date." if added + moved == 0 else \
                f"Sync done: {added} added, {moved} due date{'' if moved == 1 else 's'} changed."
            return self._send(200, {"ok": True, "added": added, "moved": moved, "message": msg})
        if path == "/api/schedule":
            which, on = body.get("which"), body.get("on")
            if which not in sb.JOBS or not isinstance(on, bool):
                return self._send(400, {"error": "expected {which, on}"})
            return self._result(*cli_json("bulletin", "schedule", "on" if on else "off", which))
        if path == "/api/pause":             # {on: bool, until: epoch seconds or null}
            on, until = body.get("on"), body.get("until")
            if not isinstance(on, bool) or not (until is None or isinstance(until, (int, float))):
                return self._send(400, {"error": "expected {on, until}"})
            args = ["resume"] if not on else ["pause"] + ([str(float(until))] if until is not None else [])
            return self._result(*cli_json("bulletin", *args))
        if path == "/api/auth/url":
            code, out, err = run_cli("bulletin", "auth-url")
            line = out.strip().splitlines()[-1] if out.strip() else ""
            if line.startswith("https://"):
                return self._send(200, {"url": line})
            return self._send(502, {"error": "Couldn't create sign-in link: " + err.strip()[-200:]})
        if path == "/api/auth/code":
            pasted = (body.get("url") or "").strip()
            if "code=" not in pasted:
                return self._send(400, {"error": "Paste the whole localhost address (it contains code=…)"})
            code, out, err = run_cli("bulletin", "auth-code", pasted)
            ok = "OK: token saved" in out
            return self._send(200, {"ok": ok, "output": "Signed in." if ok else
                                    " ".join((err + out).strip().splitlines()[-2:])})
        self._send(404, {"error": "not found"})

    def _file(self, rel):
        base = OUTDIR.resolve()
        try:
            p = (base / rel).resolve()
            p.relative_to(base)
        except ValueError:
            return self._send(403, {"error": "forbidden"})
        ctype = FILE_TYPES.get(p.suffix.lower())
        if not ctype or not p.is_file():
            return self._send(404, {"error": "not found"})
        self._send(200, p.read_bytes(), ctype)


def serve():
    cfg = server_cfg()
    httpd = ThreadingHTTPServer(("0.0.0.0", cfg["port"]), Handler)
    httpd.daemon_threads = True
    sys.stderr.write(f"SAS Sync server listening on :{cfg['port']}\n")
    httpd.serve_forever()


if __name__ == "__main__":
    a = sys.argv[1:]
    cmd = a[0] if a else "info"
    if cmd == "serve": serve()
    elif cmd == "info": print(json.dumps(info()))
    elif cmd == "enable": print(json.dumps(enable()))
    elif cmd == "disable": print(json.dumps(disable()))
    elif cmd == "rotate-token": print(json.dumps(rotate_token()))
    else: raise SystemExit(__doc__)
