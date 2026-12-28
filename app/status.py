"""Read-only menu snapshot. No request data or command lines are included in the snapshot."""
import ast
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time
from urllib.parse import urlsplit
from collections import defaultdict, Counter

SUPPORT = Path.home() / "Library/Application Support"
HOME = SUPPORT / "Codex Proxy"
LOOP = "127.0.0.1"
RELAY = "io.github.kumaxs.codex-proxy-relay"
APPS = {"ChatGPT": "ChatGPT", "Codex CLI": None, "Antigravity": "Antigravity",
        "Gemini": "Gemini", "Google Chrome": "Google Chrome", "Multica": None}


def run(*args, timeout=4, allow_empty=False):
    proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          text=True, errors="replace", timeout=timeout)
    if proc.returncode and not (allow_empty and proc.returncode == 1 and not proc.stdout):
        raise RuntimeError("read failed")
    return proc.stdout


def endpoints():
    conf = {}
    for line in (HOME / "config/codex-proxy.conf").read_text().splitlines():
        key, sep, value = line.partition("=")
        if sep and not key.startswith("#"):
            conf[key] = value.strip()
    url = urlsplit(conf["UPSTREAM_PROXY_URL"])
    if (url.scheme not in ("http", "https") or url.username is not None or not url.hostname
            or not url.port or url.path or url.query or url.fragment):
        raise ValueError("invalid upstream")
    relay = int(conf["LISTEN_PORT"])
    path = HOME / "config/route.json"
    route = json.loads(path.read_text()) if path.exists() else {}
    role = route.get("role", "local")
    local = url.hostname in (LOOP, "localhost")
    if route and role not in ("client", "gateway"):
        raise ValueError("unknown link role")
    if role in ("client", "gateway"):
        if (Path(route["folder"]).name != route["folder"] or route["folder"] in ("", "..", ".")
                or not route.get("jobRole", role).isalnum() or not route["label"]):
            raise ValueError("invalid link configuration")
        expected = route["linkPort" if role == "client" else "upnetPort"]
        if not local or url.port != expected:
            raise ValueError("profile mismatch")
    return conf["UPSTREAM_PROXY_URL"], url.port, relay, route, local


def sockets(raw):
    pid, name, endpoint = 0, "", ""
    for line in raw.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
            name, endpoint = "", ""
        elif line.startswith("c"):
            name = line[1:]
        elif line.startswith("f"):
            endpoint = ""
        elif line.startswith("n"):
            endpoint = line[1:]
        elif line.startswith("TST=") and endpoint:
            a, _, b = endpoint.partition("->")
            yield pid, name, a, b, line[4:]


def classify(path, name):
    base = os.path.basename(path) or name
    if base == "codex":
        return "Codex CLI"
    if "/ChatGPT.app/" in path or name.startswith(("ChatGPT", "Codex (")):
        return "ChatGPT"
    if "/Antigravity.app/" in path or name.startswith("Antigravity"):
        return "Antigravity"
    if "/Gemini.app/" in path or name == "Gemini":
        return "Gemini"
    if "/Google Chrome.app/" in path or name.startswith("Google Chrome"):
        return "Google Chrome"
    if base.lower() == "multica":
        return "Multica"
    return name[:42] or base[:42] or "其他进程"


def totals(route):
    path = SUPPORT / route["folder"] / (route.get("jobRole", route["role"]) + ".log")
    try:
        with path.open("rb") as f:
            f.seek(max(0, f.seek(0, 2) - 8192))
            for line in reversed(f.read().decode("utf-8", "replace").splitlines()):
                if " listening on " in line:
                    return ""
                if " cumulative {" in line:
                    stats = ast.literal_eval(line.split(" cumulative ", 1)[1])
                    def size(n):
                        for unit in ("B", "KB", "MB", "GB", "TB"):
                            if n < 1000 or unit == "TB":
                                return f"{n:.1f} {unit}"
                            n /= 1000
                    return f'↑ {size(stats.get("tx", 0))}    ↓ {size(stats.get("rx", 0))}'
    except (OSError, ValueError, SyntaxError, TypeError, AttributeError):
        pass
    return ""


def summarize(raw, paths, jobs, route, port, relay, local=True):
    role = route.get("role", "local")
    bridge = jobs.get(route.get("label"), -1)
    relay_pid = jobs.get(RELAY, -1)
    legacy = jobs.get(route.get("legacyLabel"), -1)
    infra = {bridge, relay_pid, legacy}
    link_port = route.get("linkPort", 0)
    peer = route.get("peer", "")
    expected = route.get("server", "") if role == "gateway" else LOOP
    rows = list(sockets(raw))
    listeners = {(a, pid) for pid, _, a, _, state in rows if state == "LISTEN"}
    linked = (f"{expected}:{link_port}", bridge) in listeners
    relay_ok = (f"{LOOP}:{relay}", relay_pid) in listeners or (f"[::1]:{relay}", relay_pid) in listeners
    ports = {relay}
    if local:
        ports.add(port)
    if role == "gateway":
        old = route.get("legacyPort")
        if old and (f"{LOOP}:{old}", legacy) in listeners:
            ports.add(old)
        upnet = {pid for pid, cmd, a, _, state in rows if state == "LISTEN"
                 and cmd.lower() == "upnet" and a == f"{LOOP}:{port}"}
        upstream = bool(upnet)
        ports.update(int(a.rsplit(":", 1)[1]) for a, pid in listeners
                     if pid in upnet and a == f"{LOOP}:{port-1}")
        infra.update(upnet)
    elif role == "client":
        upstream = linked
    else:
        upstream = not local or any(a in (f"{LOOP}:{port}", f"[::1]:{port}") for a, _ in listeners)
    activity = defaultdict(Counter)
    links = 0
    running = {classify(p, os.path.basename(p)) for p in paths.values()}
    for name, app in APPS.items():
        if app and not any(p.endswith(f"/{app}.app/Contents/MacOS/{app}") for p in paths.values()):
            running.discard(name)
    for pid, name, src, dst, state in rows:
        if state != "ESTABLISHED" or not dst:
            continue
        if pid == bridge:
            if (role == "gateway" and src == f"{expected}:{link_port}" and
                    dst.rsplit(":", 1)[0] == route["client"]) or (
                    role == "client" and dst == f'{route["server"]}:{link_port}'):
                links += 1
            continue
        if pid in infra:
            continue
        host, _, n = dst.rpartition(":")
        if host not in (LOOP, "[::1]") or not n.isdigit() or int(n) not in ports:
            continue
        service = classify(paths.get(pid, ""), name)
        activity[service][int(n)] += 1
    services = []
    for name in list(APPS) + sorted(set(activity) - APPS.keys(), key=lambda x: (-sum(activity[x].values()), x)):
        app = APPS.get(name)
        installed = bool(app and Path(f"/Applications/{app}.app").is_dir())
        if name == "Multica" and name not in running and name not in activity:
            continue
        counts = activity[name]
        if app and not installed and not counts and (name != "Gemini" or not route) and name not in running:
            continue
        active = sum(counts.values())
        state = ("已连接" if active else "运行中 · 暂无连接" if name in running else
                 "未安装" if app and not installed else "未运行")
        if name == "Antigravity" and role == "client" and relay in counts:
            state = "已连接 · 经中继"
        services.append(dict(name=name, count=active, state=state, ports=" / ".join(str(p) for p in sorted(counts)),
                             installed=installed, running=name in running))
    return dict(role=role, device=route.get("name", socket.gethostname().split(".")[0]),
                peer=peer, upstream=upstream, linked=linked, relayOK=relay_ok, linkCount=links,
                port=port, relay=relay, linkPort=link_port, target=route.get("upnetPort", port),
                services=services, folder=route.get("folder", ""), traffic=totals(route) if linked else "", sampled=time.time())


def snapshot():
    url, port, relay, route, local = endpoints()
    ports = {port, relay}
    if route:
        ports.add(route["linkPort"])
    if route.get("role") == "gateway":
        ports.update([port-1, route.get("legacyPort", port)])
    jobs = {}
    for line in run("/bin/launchctl", "list").splitlines():
        fields = line.split()
        if len(fields) == 3 and fields[0].isdigit():
            jobs[fields[2]] = int(fields[0])
    paths = {}
    for line in run("/bin/ps", "-axo", "pid=,comm=").splitlines():
        fields = line.strip().split(None, 1)
        if len(fields) == 2 and fields[0].isdigit():
            paths[int(fields[0])] = fields[1]
    raw = run("/usr/sbin/lsof", "-nP", "-w", "-a", "-iTCP:" + ",".join(map(str, sorted(ports))),
              "-sTCP:LISTEN,ESTABLISHED", "-FpcnT", allow_empty=True)
    data = summarize(raw, paths, jobs, route, port, relay, local)
    # Inspect just the main app, discarding all arguments except the match bit.
    for pid, path in paths.items():
        if not path.endswith("/ChatGPT.app/Contents/MacOS/ChatGPT"):
            continue
        try:
            args = run("/bin/ps", "-ww", "-p", str(pid), "-o", "command=").split()
        except (RuntimeError, subprocess.SubprocessError, OSError):
            break
        if f"--proxy-server={url}" not in args:
            app = next((s for s in data["services"] if s["name"] == "ChatGPT"), None)
            if app:
                app["missingArgument"] = True
                app["state"] = "已连接 · 无启动参数" if app["count"] else "运行中 · 无启动参数"
        break
    return data


def check():
    url, port, relay, route, local = endpoints()
    start = time.monotonic()
    response = run("/usr/bin/curl", "-q", "--proxy", url, "--noproxy", "", "--connect-timeout", "5",
                   "--max-time", "8", "-s", "-o", "/dev/null", "-w", "%{http_code}",
                   "https://www.googleapis.com/generate_204", timeout=10)
    if response != "204":
        raise RuntimeError("unexpected HTTP result")
    return round((time.monotonic() - start) * 1000)


if __name__ == "__main__":
    try:
        print(check() if sys.argv[1:] == ["--test-route"] else json.dumps(snapshot()))
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.SubprocessError):
        sys.exit(1)
