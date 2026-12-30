#!/usr/bin/env python3
"""Kite benchmark harness (stdlib only). Driven by scripts/bench-*.sh.

Never disturbs the user: nothing is brought to the front, no window appears on
screen, no system setting is touched.

  Kite      started as `Kite -KiteBackground YES -KiteDataDir <temp>` with
            KITE_BENCH=1 (accessory app, window parked off-screen behind
            everything, never activated) and a bench-only website data store.
            Nothing under the real profile (~/Library/Application Support/Kite) is
            ever read or written: every launch is checked to carry its own
            -KiteDataDir (Kite.launch).
  Brave /   ONE hidden session per browser (`open -g -j -n -a … --args
  Chrome    --user-data-dir=<temp> --window-position=10000,10000`). Tabs are added
            through the DevTools HTTP endpoint (1 → 5 → 20 tabs) inside that
            session, so a full comparison costs one launch per browser.
  Safari    not measured: driving it would change the user's session/history.

Phases
  launch    process start → window ordered in (Kite) → first page `load` event
            (all browsers) → first paint (only where the page can paint)
  memory    phys_footprint of the app + every helper (WebKit WebContent /
            Networking / GPU XPC services, Chromium helpers), idle CPU time,
            wakeups and energy over a quiet window, and (Kite) after sleeping
            background tabs
  size      app bundle and main binary on disk
  ui        (Kite, in-process: KITE_BENCH_SCENARIO=ui) preset switch, new tab, new
            window, kite:// pages, a page load in a new tab; median over runs
  sites     real sites (--sites), loaded one after another in one tab: a cold pass
            (fresh website data) then a warm pass, per browser (Kite; Brave/Chrome
            from --competitors through the DevTools protocol). Needs the network.
"""
import argparse
import random
import base64
import socket
import struct
import http.server
import json
import zlib
import os
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

CHROMIUM = {
    "brave": "/Applications/Brave Browser.app",
    "chrome": "/Applications/Google Chrome.app",
}


def log(*args):
    print(*args, file=sys.stderr, flush=True)


# ---------------------------------------------------------------- test pages

LOREM = ("Kite is a small native browser. It keeps the interface in AppKit and leaves the web to WebKit. "
         "This paragraph exists to give the layout engine some real text to shape, wrap and paint. ")


def article_page(page_id, base, scheme=None, extra=""):
    dark = ("<meta name=\"color-scheme\" content=\"light dark\"><style>@media (prefers-color-scheme: dark)"
            "{body{background:#16161a;color:#ddd}.card{background:hsl(var(--h) 25% 18%)}}</style>") if scheme == "auto" else ""
    paras = "".join(f"<p>{LOREM * (3 + i % 4)}</p>" for i in range(60))
    boxes = "".join(
        f'<div class="card" style="--h:{(i * 37) % 360}"><svg viewBox="0 0 40 40" width="40" height="40">'
        f'<circle cx="20" cy="20" r="{8 + i % 10}" fill="hsl({(i * 53) % 360} 70% 55%)"/></svg>Item {i}</div>'
        for i in range(120))
    return f"""<!doctype html><html><head><meta charset="utf-8"><title>Article {page_id}</title>{dark}
<style>
body{{font:16px/1.5 -apple-system,system-ui;margin:0 auto;max-width:860px;padding:24px;color:#222}}
.hero{{height:140px;border-radius:12px;font:bold 110px/140px monospace;color:#fff;overflow:hidden;background:hsl({zlib.crc32(page_id.encode()) % 360} 65% {20 + zlib.crc32(page_id.encode()) % 61}%)}}
.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(120px,1fr));gap:8px;margin:24px 0}}
.card{{border-radius:10px;padding:8px;background:hsl(var(--h) 60% 94%);box-shadow:0 1px 3px #0002;display:flex;gap:6px;align-items:center}}
h1{{font-size:34px;letter-spacing:-.5px}}
</style></head><body><div class="hero">{page_id[-6:]}</div><h1>Benchmark article {page_id}</h1><a id="next" href="/page/{page_id}-n?kind=article{extra}">Next</a>
<canvas id="c" width="800" height="200"></canvas>
<div class="grid">{boxes}</div>{paras}
<script>{beacon_js(page_id, base)}
const g=document.getElementById('c').getContext('2d');
for(let i=0;i<400;i++){{g.fillStyle=`hsl(${{i*7%360}} 70% 60%)`;g.fillRect((i*37)%800,(i*13)%200,24,24);}}
</script></body></html>"""


def app_page(page_id, base):
    """A 'web app' page: big DOM plus the background timers real sites run."""
    return f"""<!doctype html><html><head><meta charset="utf-8"><title>App {page_id}</title>
<style>body{{font:14px -apple-system,system-ui;margin:0;padding:16px}} li{{padding:2px 0;border-bottom:1px solid #eee}}</style>
</head><body><h1>Benchmark app {page_id} <span id="clock"></span></h1><a id="next" href="/page/{page_id}-n?kind=article">Next</a><ul id="list"></ul>
<script>{beacon_js(page_id, base)}
const list=document.getElementById('list');
const items=[];for(let i=0;i<3000;i++){{items.push({{id:i,name:'Row '+i,value:Math.sin(i)}});}}
const frag=document.createDocumentFragment();
for(const it of items.slice(0,1500)){{const li=document.createElement('li');li.textContent=it.name+' — '+it.value.toFixed(4);frag.appendChild(li);}}
list.appendChild(frag);
// Typical background activity: a clock, a polling 'analytics' timer.
setInterval(()=>{{document.getElementById('clock').textContent=new Date().toLocaleTimeString();}},1000);
setInterval(()=>{{let s=0;for(let i=0;i<20000;i++)s+=Math.sqrt(i);window.__s=s;}},2000);
</script></body></html>"""


def busy_page(page_id, base):
    """A page whose main thread is busy most of the time (a heavy web app)."""
    return f"""<!doctype html><html><head><meta charset="utf-8"><title>Busy {page_id}</title></head>
<body><h1>Busy page {page_id}</h1><script>{beacon_js(page_id, base)}
addEventListener('load',()=>setInterval(()=>{{const t=performance.now();while(performance.now()-t<120){{}}}},150));
</script></body></html>"""


def frames_page(page_id, base, port):
    """A page with 40 iframes from other sites (ads and embeds): every frame runs the
    browser's document-start scripts, so this shows their per-frame cost."""
    frames = "".join(f'<iframe src="http://f{i % 8}.localhost:{port}/frame/{page_id}-{i}" width="300" height="60"></iframe>'
                     for i in range(40))
    return f"""<!doctype html><html><head><meta charset="utf-8"><title>Frames {page_id}</title></head>
<body><h1>Frames {page_id}</h1>{frames}<script>{beacon_js(page_id, base)}</script></body></html>"""


def beacon_js(page_id, base):
    # 'paint': two animation frames after the document started, i.e. the first
    # frame was produced (rAF does not run in hidden tabs, so only the visible
    # tab reports it). 'load': for every tab.
    return f"""
(function(){{const send=(ev,extra)=>{{try{{fetch('{base}/beacon?id={page_id}&ev='+ev+'&t='+performance.now().toFixed(1)+(extra||''),{{keepalive:true,cache:'no-store'}});}}catch(e){{}}}};
requestAnimationFrame(()=>requestAnimationFrame(()=>{{const f=performance.getEntriesByName('first-contentful-paint')[0];send('paint','&fcp='+(f?f.startTime.toFixed(1):-1));}}));
addEventListener('load',()=>send('load'));}})();"""


def favicon_png():
    """A 32x32 RGBA PNG (a gradient with a disc), so pages have a real icon to cache and decode."""
    import zlib
    rows = b""
    for y in range(32):
        rows += b"\x00"
        for x in range(32):
            inside = (x - 16) ** 2 + (y - 16) ** 2 < 170
            rows += bytes([x * 8, y * 8, 180 if inside else 40, 255 if inside else 96])

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 32, 32, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


class Server:
    """Serves /page/<id>?kind=article|app and records /beacon hits."""

    def __init__(self):
        self.beacons = []
        self.favicons = False   # --favicons: /favicon.ico is a real icon, and session tabs are on distinct sites
        self.lock = threading.Lock()
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                received = time.time()
                url = urllib.parse.urlparse(self.path)
                query = dict(urllib.parse.parse_qsl(url.query))
                if url.path == "/beacon":
                    with outer.lock:
                        outer.beacons.append((received, query))
                    body, ctype = b"ok", "text/plain"
                elif url.path.startswith("/page/"):
                    page_id = url.path.rsplit("/", 1)[-1]
                    host = self.headers.get("Host", f"127.0.0.1:{outer.port}")
                    base = f"http://{host}"
                    kind = query.get("kind")
                    page = (app_page(page_id, base) if kind == "app" else busy_page(page_id, base) if kind == "busy"
                            else frames_page(page_id, base, outer.port) if kind == "frames"
                            else article_page(page_id, base, query.get("scheme"),
                                              "".join(f"&{k}={query[k]}" for k in ("delay", "scheme") if k in query)))
                    if query.get("delay"):   # stands in for the network: time to first byte
                        time.sleep(int(query["delay"]) / 1000)
                    body, ctype = page.encode(), "text/html; charset=utf-8"
                elif url.path == "/favicon.ico" and outer.favicons:
                    body, ctype = favicon_png(), "image/png"
                elif url.path == "/favicon.ico":
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                elif url.path.startswith("/frame/"):
                    body, ctype = (b"<!doctype html><title>frame</title><p style='font:13px system-ui'>An embedded frame "
                                   b"with a little text.</p><script>let s=0;for(let i=0;i<1000;i++)s+=i;</script>"), "text/html"
                else:
                    body, ctype = b"<!doctype html><title>blank</title>", "text/html"
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)

        class DualStack(http.server.ThreadingHTTPServer):
            # 127.0.0.1, localhost and *.localhost (::1): every `<name>.localhost` is its own site.
            address_family = socket.AF_INET6

            def server_bind(self):
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                super().server_bind()

        self.httpd = DualStack(("::", 0), Handler)
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def urls(self, count, run, distinct=False):
        """`count` pages; alternating hosts (127.0.0.1 / localhost) so tabs are on two sites,
        or every tab on its own site (`s<i>.localhost`) with `distinct`."""
        out = []
        for i in range(count):
            host = f"s{i}.localhost" if distinct else "127.0.0.1" if i % 2 == 0 else "localhost"
            kind = "article" if i % 2 == 0 else "app"
            out.append(f"http://{host}:{self.port}/page/{run}-{i}?kind={kind}")
        return out

    def wait(self, predicate, timeout):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                hits = [b for b in self.beacons if predicate(b[1])]
            if hits:
                return hits
            time.sleep(0.005)
        return []

    def wait_after(self, predicate, after, timeout):
        """Like wait(), counting only beacons received at or after `after` (epoch seconds)."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                hits = [b for b in self.beacons if b[0] >= after and predicate(b[1])]
            if hits:
                return hits
            time.sleep(0.005)
        return []

    def count(self, predicate):
        with self.lock:
            return len([b for b in self.beacons if predicate(b[1])])

    def stop(self):
        self.httpd.shutdown()


# ------------------------------------------------------------------ processes

class Procs:
    """Resource counters of an app and everything it is responsible for."""

    def __init__(self, tool):
        self.tool = tool
        self.args_cache = {}

    def sample(self, pid):
        out = subprocess.run([self.tool, "procs", str(pid)], capture_output=True, text=True)
        rows = {}
        for line in out.stdout.splitlines():
            p, footprint, cpu, idlew, intw, energy, started, name = line.split("\t", 7)
            rows[int(p)] = dict(footprint=int(footprint), cpu=int(cpu), idlew=int(idlew), intw=int(intw),
                                energy=int(energy), start=float(started), name=name)
        return rows

    def classify(self, pid, name):
        """content / gpu / network / other, from the WebKit service name or Chromium's --type= switch."""
        if "WebContent" in name:
            return "content"
        if name.startswith("com.apple.WebKit.GPU"):
            return "gpu"
        if name.startswith("com.apple.WebKit.Networking"):
            return "network"
        if "Helper" in name:
            if pid not in self.args_cache:
                self.args_cache[pid] = subprocess.run(["ps", "-ww", "-o", "args=", "-p", str(pid)],
                                                      capture_output=True, text=True).stdout
            args = self.args_cache[pid]
            if "--type=renderer" in args:
                return "content"
            if "--type=gpu-process" in args:
                return "gpu"
            if "network.mojom.NetworkService" in args:
                return "network"
        return "other"

    def summarize(self, rows, main_pid):
        groups = dict(ui=0, content=0, gpu=0, network=0, other=0, content_procs=0)
        for pid, row in rows.items():
            kind = "ui" if pid == main_pid else self.classify(pid, row["name"])
            groups[kind] += row["footprint"]
            groups["content_procs"] += kind == "content"
        groups["total"] = sum(r["footprint"] for r in rows.values())
        groups["procs"] = len(rows)
        return groups


def delta(before, after, seconds, main_pid=None):
    keys = set(before) & set(after)
    out = dict(seconds=seconds,
               cpu_ms=sum(after[k]["cpu"] - before[k]["cpu"] for k in keys) / 1e6,
               wakeups=sum(after[k]["idlew"] + after[k]["intw"] - before[k]["idlew"] - before[k]["intw"] for k in keys),
               energy_mj=sum(after[k]["energy"] - before[k]["energy"] for k in keys) / 1e6)
    if main_pid in keys:   # the app (UI) process alone: what Kite's own code costs at rest
        out["ui_cpu_ms"] = (after[main_pid]["cpu"] - before[main_pid]["cpu"]) / 1e6
        out["ui_wakeups"] = (after[main_pid]["idlew"] + after[main_pid]["intw"]
                             - before[main_pid]["idlew"] - before[main_pid]["intw"])
    return out


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except (ProcessLookupError, TypeError):
        return False


def process_info(tool, pid):
    """(start time, executable path) of a live process, straight from the kernel; None if it is gone."""
    out = subprocess.run([tool, "info", str(pid)], capture_output=True, text=True)
    if out.returncode != 0 or not out.stdout.strip():
        return None
    _ppid, _responsible, started, path = out.stdout.rstrip("\n").split("\t", 3)
    return (started, path)


def owned_processes(tool, pid):
    """{pid: (relation, start, path)}: what the kernel attributes to `pid` right now, its children
    (parent PID) and the XPC services it is responsible for. Never found by name or by earlier samples."""
    out = subprocess.run([tool, "owned", str(pid)], capture_output=True, text=True)
    rows = {}
    for line in out.stdout.splitlines():
        p, relation, started, path = line.split("\t", 3)
        rows[int(p)] = (relation, started, path)
    return rows


def is_engine_process(path, app):
    """WebKit's own helper services (WebContent, Networking, GPU: inside WebKit.framework), or a
    helper executable inside the app bundle that was started (Chromium's helpers). Shared system
    services an app's launch also brings up (SafariPlatformSupport.Helper, audio.SandboxHelper,
    SetStoreUpdateService, ...) are neither, and are never signalled."""
    if "/WebKit.framework/" in path and "/XPCServices/" in path:
        return True
    return bool(app) and os.path.realpath(path).startswith(os.path.realpath(app).rstrip("/") + "/")


def stop(pid, tool, label, identity=None, app=None):
    """Ends ONE process this harness started, plus that process's own engine helpers. Nothing else.

    `identity` is (start time, path) of the process as recorded when it was started: a PID that
    now belongs to another process is left alone. Helpers are taken from the kernel while the
    process is still alive: its children (parent PID) and the XPC services it is responsible
    for, and of those only engine processes (is_engine_process) started after it. They normally
    exit by themselves once their app is gone; one that doesn't is killed only if it is still the
    very same process (same PID, start time and path). Anything else is left running and logged.
    """
    if not pid:
        return
    current = process_info(tool, pid)
    if current is None:
        return   # already gone; without the live process nothing can be attributed to it
    if identity is not None and current != identity:
        log(f"  {label}: pid {pid} is no longer the process this harness started; left alone")
        return
    owned = owned_processes(tool, pid)
    engine = {p: (started, path) for p, (_relation, started, path) in owned.items()
              if is_engine_process(path, app) and float(started) >= float(current[0])}
    others = {p: (started, path) for p, (_relation, started, path) in owned.items() if p not in engine}
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    deadline = time.time() + 15
    while process_info(tool, pid) == current and time.time() < deadline:
        time.sleep(0.1)
    if process_info(tool, pid) == current:
        log(f"  {label}: did not quit, SIGKILL")
        os.kill(pid, signal.SIGKILL)
    deadline = time.time() + 5
    while time.time() < deadline and any(process_info(tool, p) == info for p, info in engine.items()):
        time.sleep(0.1)
    for hpid, info in engine.items():
        if process_info(tool, hpid) == info:
            log(f"  {label}: its helper {hpid} ({os.path.basename(info[1])}) outlived it, SIGKILL")
            try:
                os.kill(hpid, signal.SIGKILL)
            except ProcessLookupError:
                pass
    for hpid, info in others.items():
        if process_info(tool, hpid) == info:
            log(f"  {label}: left running (not this launch's engine process): {hpid} {info[1]}")


# ---------------------------------------------------------------------- Kite

def check_isolated(argv):
    """Refuses to start a Kite that could touch the user's profile or screen: every
    benchmark launch must run in background mode on its own temporary data folder."""
    def values(flag):
        return [argv[i + 1] for i, a in enumerate(argv[:-1]) if a == flag]
    data, background = values("-KiteDataDir"), values("-KiteBackground")
    temp = os.path.realpath(tempfile.gettempdir())
    if len(data) != 1 or not os.path.realpath(data[0]).startswith(temp + os.sep):
        raise SystemExit(f"refusing to launch Kite without one temporary -KiteDataDir: {argv}")
    if background != ["YES"]:
        raise SystemExit(f"refusing to launch Kite without -KiteBackground YES: {argv}")
    if any(a in ("--headless", "-KiteOnboarding") for a in argv):
        raise SystemExit(f"refusing to launch Kite with {argv}")


class Kite:
    def __init__(self, label, app, tool):
        # label=path[::-arg1::value1…][::env:NAME=VALUE…]: extra launch arguments (e.g. -adBlocking NO)
        # and environment (bench switches) for A/B runs.
        app, *extra = app.split("::")
        self.label, self.app, self.tool = label, app, tool
        # env:NAME=VALUE items set environment variables of this build's runs (bench switches).
        self.extra_env = dict(e[4:].split("=", 1) for e in extra if e.startswith("env:"))
        self.extra_args = [e for e in extra if not e.startswith("env:")]
        self.profile = tempfile.mkdtemp(prefix=f"kite-bench-{label}-")
        self.log_path = os.path.join(self.profile, "bench.log")
        self.pid = None
        self.identity = None   # (start time, path) of the launched process, for stop()
        self.procs = Procs(tool)

    @property
    def binary(self):
        return os.path.join(self.app, "Contents/MacOS/Kite")

    def launch(self, urls, extra_env=None):
        self.front = front_app()
        env = dict(os.environ, KITE_BENCH="1", KITE_BENCH_URLS=" ".join(urls), KITE_PROFILE_DIR=self.profile,
                   KITE_BENCH_LOG=self.log_path, **self.extra_env, **(extra_env or {}))
        if os.path.exists(self.log_path):
            os.remove(self.log_path)
        argv = [self.binary, "-KiteBackground", "YES", "-KiteDataDir", self.profile] + self.extra_args
        check_isolated(argv)
        start = time.time()
        out = subprocess.run([self.tool, "spawn", os.path.join(self.profile, "stdout.log")] + argv,
                             env=env, capture_output=True, text=True, check=True)
        self.pid = int(out.stdout.strip())
        self.identity = process_info(self.tool, self.pid)
        return start

    def sample(self):
        return self.procs.sample(self.pid)

    def wait_window(self, timeout=20):
        out = subprocess.run([self.tool, "winwait", str(self.pid), str(timeout)], capture_output=True, text=True)
        if out.returncode != 0:
            return None
        when, shown = out.stdout.split()
        if shown != "0":
            # A benchmark window must never be visible, not even an edge (the user is at this Mac).
            self.quit()
            raise SystemExit(f"{self.label}: its window is (partly) on a display; quit it. This build does not keep "
                             "test windows fully off-screen: rebase it onto main (57aa2ba or later).")
        return float(when)

    def marks(self):
        result = {}
        if os.path.exists(self.log_path):
            for line in open(self.log_path):
                name, value = line.rstrip("\n").split("\t", 1)
                if name != "result":
                    try:
                        result[name] = float(value)
                    except ValueError:
                        pass   # other bench log lines (e.g. rule-list actions)
        return result

    def results(self):
        """BenchScenario's "result\t<json>" lines."""
        out = []
        if os.path.exists(self.log_path):
            for line in open(self.log_path):
                name, value = line.rstrip("\n").split("\t", 1)
                if name == "result":
                    out.append(json.loads(value))
        return out

    def wait_mark(self, name, timeout):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if name in self.marks():
                return True
            if not alive(self.pid):
                return False
            time.sleep(0.2)
        return False

    def quit(self):
        if self.pid and getattr(self, "front", None) and front_app() != self.front:
            log(f"  !! frontmost app changed while {self.label} ran: {self.front} -> {front_app()}")
        if self.pid:
            stop(self.pid, self.tool, self.label, self.identity)
            keep = os.environ.get("KITE_BENCH_KEEP_LOGS")   # copy each launch's bench log there
            if keep and os.path.exists(self.log_path):
                os.makedirs(keep, exist_ok=True)
                shutil.copy(self.log_path, os.path.join(keep, f"{self.label}-{time.time():.0f}.log"))
        self.pid = None

    def cleanup(self):
        shutil.rmtree(self.profile, ignore_errors=True)


def helper_starts(kite):
    """When WebKit's helper processes started, in ms since Kite's own process start
    (the first of each kind: `proc:content`, `proc:network`, `proc:gpu`)."""
    rows = kite.sample()
    own = rows.get(kite.pid, {}).get("start")
    out = {}
    if not own:
        return out
    for pid, row in rows.items():
        if pid == kite.pid or not row.get("start"):
            continue
        kind = kite.procs.classify(pid, row["name"])
        if kind == "other":
            continue
        key = f"proc:{kind}"
        value = round((row["start"] - own) * 1000, 2)
        out[key] = min(out.get(key, value), value)
    return out


def kite_seed_session(kite, server, tabs):
    """Saves a session of `tabs` tabs, each with a back list of 3 pages (BenchScenario.runHistory),
    in the Kite's profile; returns the page id the first (selected) tab restores."""
    tag = f"R{kite.label}"
    kite.launch(server.urls(tabs, tag, distinct=server.favicons), dict(KITE_BENCH_SCENARIO="history", KITE_BENCH_SESSION="save"))
    kite.wait_window()
    done = kite.wait_mark("scenarioDone", 60 + tabs * 10)
    kite.quit()
    log(f"  {kite.label}: seeded a session of {tabs} tabs ({'done' if done else 'TIMEOUT'})")
    time.sleep(1)
    return f"{tag}-0-h2"


def kite_launch_runs(kite, server, runs, only_run=None, restore_tabs=0, session_page=None, url=None):
    results = []
    for run in (range(runs + 1) if only_run is None else [only_run]):   # run 0 warms the profile, discarded
        tag = f"L{kite.label}{run}"
        env = dict(KITE_BENCH_RESTORE_TABS=str(restore_tabs)) if restore_tabs else {}
        if session_page:
            env["KITE_BENCH_SESSION"] = "restore"
        start = kite.launch([url] if url else server.urls(1, tag), env)
        window = kite.wait_window()
        if url:
            # A real site (--launch-url, network): its first main-frame `didFinish` (Kite's
            # firstFinish mark, ms since process start), with the website data of earlier runs.
            kite.wait_mark("firstFinish", 45)
            finish = kite.marks().get("firstFinish")
            load = [(start + finish / 1000,)] if finish else []
            paint = []
        else:
            page = session_page or f"{tag}-0"
            # A restored session reloads the same page each launch: only this launch's beacons count.
            load = server.wait_after(lambda q: q.get("id") == page and q.get("ev") == "load", start, 20)
            paint = server.wait_after(lambda q: q.get("id") == page and q.get("ev") == "paint", start, 2)
        helpers = helper_starts(kite)
        # Run 0 also lets the ad blocker compile its rule lists into the fresh profile
        # (one-time, 6–15 s off the main thread): later runs must not compile again.
        if run == 0:
            if not kite.wait_mark("blockerReady", 120):
                log(f"  {kite.label}: ad blocker not ready after 120 s")
            time.sleep(2)
        else:
            time.sleep(0.5)
        marks = kite.marks()
        marks.update(helpers)
        kite.quit()
        r = dict(window_ms=(window - start) * 1000 if window else None,
                 load_ms=(load[0][0] - start) * 1000 if load else None,
                 paint_ms=(paint[0][0] - start) * 1000 if paint else None, marks=marks)
        log(f"  {kite.label} launch #{run}: window {fmt(r['window_ms'])}, load {fmt(r['load_ms'])}, "
            f"paint {fmt(r['paint_ms'])} ms; {marks}")
        if run:
            results.append(r)
        time.sleep(1)
    return results


def kite_memory(kite, server, tabs, settle, idle, sleep_tabs):
    tag = f"M{kite.label}{tabs}"
    kite.launch(server.urls(tabs, tag) if tabs else [])
    kite.wait_window()
    # A fresh profile compiles the ad blocker's lists first (6–15 s of CPU, ~150 MB of temporaries).
    kite.wait_mark("blockerReady", 120)
    loaded = wait_loads(server, tag, tabs)
    time.sleep(settle)
    rows = kite.sample()
    result = dict(tabs=tabs, loaded=loaded, mem=kite.procs.summarize(rows, kite.pid))
    time.sleep(idle)
    result["idle"] = delta(rows, kite.sample(), idle, kite.pid)
    if sleep_tabs and tabs > 1:
        os.kill(kite.pid, signal.SIGUSR1)
        time.sleep(settle)
        result["slept"] = kite.procs.summarize(kite.sample(), kite.pid)
        # WebKit sometimes keeps a discarded page's process for 20–40 s; sample again.
        time.sleep(30)
        result["slept_late"] = kite.procs.summarize(kite.sample(), kite.pid)
    kite.quit()
    log_memory(kite.label, result)
    time.sleep(1.5)
    return result


BENCH_STORE = os.path.expanduser("~/Library/WebKit/com.arturberkovics.kite/WebsiteDataStore/"
                                  "6b1d2c3a-0000-4000-8000-00000000be4c")


def kite_ui_runs(kite, server, runs):
    """In-process UI timings (BenchScenario.runUI), `runs` launches after a warm-up one."""
    out = []
    for run in range(runs + 1):
        tag = f"U{kite.label}{run}"
        page = server.urls(2, tag)[1]
        kite.launch(server.urls(1, tag), dict(KITE_BENCH_SCENARIO="ui", KITE_BENCH_PAGE=page))
        kite.wait_window()
        done = kite.wait_mark("scenarioDone", 180)
        results = kite.results()
        marks = kite.marks()
        kite.quit()
        log(f"  {kite.label} ui #{run}: {'done' if done else 'TIMEOUT'}, {len(results)} results, "
            f"blockerReady {marks.get('blockerReady')}")
        if run:
            out.append(results)
        time.sleep(1)
    return out


def kite_input_runs(kite, server, runs):
    """Input → committed frame (BenchScenario.runInput), `runs` launches after a warm-up one."""
    out = []
    for run in range(runs + 1):
        tag = f"I{kite.label}{run}"
        kite.launch(server.urls(1, tag), dict(KITE_BENCH_SCENARIO="input", KITE_BENCH_PAGE=server.urls(2, tag)[1],
                                              KITE_BENCH_BUSY_PAGE=f"http://127.0.0.1:{server.port}/page/{tag}-busy?kind=busy"))
        kite.wait_window()
        done = kite.wait_mark("scenarioDone", 300)
        results = kite.results()
        kite.quit()
        setup = next((r for r in results if r["metric"] == "inputSetup"), {})
        missing = sorted({r["action"] for r in results if r.get("missing")})
        log(f"  {kite.label} input #{run}: {'done' if done else 'TIMEOUT'}, {len(results)} results, "
            f"key window {setup.get('keyWindow')}{', missing ' + ', '.join(missing) if missing else ''}")
        if run:
            out.append(results)
        time.sleep(1)
    return out


def kite_interact_once(kite, server, run):
    """The owner's setup (20 tabs, 4 groups, 2 spaces) in both layouts (BenchScenario.runInteract), one launch."""
    tag = f"X{kite.label}{run}"
    kite.launch(server.urls(1, tag), dict(KITE_BENCH_SCENARIO="interact", KITE_BENCH_PAGE=server.urls(2, tag)[1]))
    kite.wait_window()
    done = kite.wait_mark("scenarioDone", 400)
    results = kite.results()
    kite.quit()
    missing = sorted({r["action"] for r in results if r.get("missing")})
    log(f"  {kite.label} interact #{run}: {'done' if done else 'TIMEOUT'}, {len(results)} results"
        f"{', missing ' + ', '.join(missing) if missing else ''}")
    time.sleep(1)
    return results


def kite_loads_once(kite, server, run, rounds=5):
    """Everyday navigations on local pages (BenchScenario.runLoads) in one launch."""
    tag = f"N{kite.label}{run}"
    kite.launch(server.urls(1, tag), dict(KITE_BENCH_SCENARIO="loads", KITE_BENCH_PAGE=server.urls(1, tag)[0],
                                          KITE_BENCH_ROUNDS=str(rounds)))
    kite.wait_window()
    done = kite.wait_mark("scenarioDone", 120 + rounds * 30)
    everything = kite.results()
    results = [r for r in everything if r["metric"] == "load"]
    ready = [r["ready"] for r in everything if r["metric"] == "prewarm"]
    kite.quit()
    if ready:
        log(f"  {kite.label}: a prewarmed process was ready before {sum(ready)} of {len(ready)} new-site navigations")
    log(f"  {kite.label} loads #{run}: {'done' if done else 'TIMEOUT'}, {len(results)} results, "
        + ", ".join(f"{r['action']} {r['ms']:.0f}/{r.get('render', -1):.0f}" for r in results[:7]))
    time.sleep(1)
    return results


def kite_perceived_once(kite, server, run, rounds, query):
    """What the user sees after everyday navigations (BenchScenario.runPerceived), one launch."""
    tag = f"V{kite.label}{run}"
    url = server.urls(1, tag)[0].replace("kind=app", "kind=article") + (f"&{query}" if query else "")
    env = dict(KITE_BENCH_SCENARIO="perceived", KITE_BENCH_PAGE=url, KITE_BENCH_ROUNDS=str(rounds))
    if os.environ.get("KITE_BENCH_ACTIONS"):
        env["KITE_BENCH_ACTIONS"] = os.environ["KITE_BENCH_ACTIONS"]
    kite.launch([url], env)
    kite.wait_window()
    done = kite.wait_mark("scenarioDone", 120 + rounds * 60)
    results = [r for r in kite.results() if r["metric"] == "perceived"]
    kite.quit()
    log(f"  {kite.label} perceived #{run}: {'done' if done else 'TIMEOUT'}, {len(results)} results")
    time.sleep(1)
    return results


def kite_preconnect(kite, server, sites, reps):
    out = []
    for rep in range(reps):
        tag = f"P{kite.label}{rep}"
        kite.launch(server.urls(1, tag), dict(KITE_BENCH_SCENARIO="preconnect", KITE_BENCH_SITES=" ".join(sites),
                                              KITE_BENCH_PARITY=str(rep)))
        kite.wait_window()
        done = kite.wait_mark("scenarioDone", 60 + len(sites) * 50)
        results = [r for r in kite.results() if r["metric"] == "preconnect"]
        kite.quit()
        for r in results:
            log(f"  {kite.label} preconnect #{rep} {r['mode']:10} {r['url']} ttfb {r['nav'].get('ttfb', -1):.0f} "
                f"load {r['ms']:.0f}{'' if r['ok'] else ' FAILED'}")
        if not done:
            log(f"  {kite.label} preconnect #{rep}: TIMEOUT")
        out.append(results)
        time.sleep(1)
    return out


def expand_local(sites, server, tag):
    """`local:article` / `local:app` → a fresh test page on the harness server (deterministic, no network)."""
    out = []
    for i, site in enumerate(sites):
        if site.startswith("local:"):
            host = "127.0.0.1" if i % 2 == 0 else "localhost"
            site = f"http://{host}:{server.port}/page/{tag}-{i}?kind={site.split(':', 1)[1]}"
        out.append(site)
    return out


def kite_sites(kite, sites, reps, server=None):
    out = []
    for rep in range(reps):
        if server:
            sites = expand_local(sites, server, f"S{kite.label}{rep}{time.time():.0f}")
        shutil.rmtree(BENCH_STORE, ignore_errors=True)   # cold: no cache, no cookies
        kite.launch([], dict(KITE_BENCH_SCENARIO="sites", KITE_BENCH_SITES=" ".join(sites)))
        kite.wait_window()
        done = kite.wait_mark("scenarioDone", 60 + 2 * len(sites) * 50)
        results = kite.results()
        # Memory at the end of the run (all processes), e.g. for cache-size A/Bs.
        memory = kite.procs.summarize(kite.sample(), kite.pid)
        log(f"  {kite.label} sites #{rep} memory at end: total {mb(memory['total'])}, content {mb(memory['content'])} "
            f"({memory['content_procs']} procs), network {mb(memory['network'])}, ui {mb(memory['ui'])} MB")
        results.append(dict(metric="memory", **memory))
        kite.quit()
        for r in results:
            if r.get("metric") == "memory":
                continue
            log(f"  {kite.label} sites #{rep} pass {r['pass']}: {r['url']} {r['ms']:.0f} ms "
                f"(load {r['nav'].get('load', -1):.0f}, fcp {r['nav'].get('fcp', -1):.0f}){'' if r['ok'] else ' FAILED'}")
        if not done:
            log(f"  {kite.label} sites #{rep}: TIMEOUT")
        out.append(results)
        time.sleep(1)
    return out


def kite_launchsite(kite, site, warm=True, first=False):
    """Launch → a real site loaded (Kite's own marks, ms since process start). The bench
    store is kept between launches (a warm cache, as when the user starts Kite every day)."""
    if not warm:
        shutil.rmtree(BENCH_STORE, ignore_errors=True)
    kite.launch([site])
    window = kite.wait_window()
    done = kite.wait_mark("firstFinish", 45)
    if first and not kite.wait_mark("blockerReady", 120):   # the lists compile once per profile
        log(f"  {kite.label}: ad blocker not ready after 120 s")
    time.sleep(1)
    marks = kite.marks()
    kite.quit()
    log(f"  {kite.label} launch→{site}: {'ok' if done else 'TIMEOUT'} commit {fmt(marks.get('firstCommit'))} "
        f"visual {fmt(marks.get('firstVisualLayout'))} finish {fmt(marks.get('firstFinish'))} ms")
    time.sleep(1)
    return dict(site=site, ok=done, marks=marks)


def kite_realtabs(kite, sites, settle):
    """Real sites opened as tabs of one window, each in front and loaded before the next
    (BenchScenario.runTabs), then the memory of every process after `settle` seconds."""
    shutil.rmtree(BENCH_STORE, ignore_errors=True)   # every build starts from the same (empty) cache
    kite.launch([], dict(KITE_BENCH_SCENARIO="tabs", KITE_BENCH_SITES=" ".join(sites)))
    kite.wait_window()
    done = kite.wait_mark("scenarioDone", 90 + 40 * len(sites))
    time.sleep(settle)
    mem = kite.procs.summarize(kite.sample(), kite.pid)
    loads = kite.results()
    kite.quit()
    log(f"  {kite.label} realtabs: {'done' if done else 'TIMEOUT'}, loads "
        f"{[round(r['ms']) if r['ok'] else 'x' for r in loads]}; MB total {mb(mem['total'])}, content {mb(mem['content'])} "
        f"in {mem['content_procs']}, gpu {mb(mem['gpu'])}, ui {mb(mem['ui'])}, net {mb(mem['network'])}")
    time.sleep(1)
    return dict(mem=mem, loads=loads, done=done)


# ------------------------------------------------------------- DevTools (CDP)

class WebSocket:
    """Minimal RFC 6455 client (text frames), enough for the DevTools protocol."""

    def __init__(self, url, timeout=60):
        u = urllib.parse.urlparse(url)
        self.sock = socket.create_connection((u.hostname, u.port), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET {u.path} HTTP/1.1\r\nHost: {u.hostname}:{u.port}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise IOError("websocket handshake failed")
            head += chunk
        self.buffer = head.split(b"\r\n\r\n", 1)[1]
        self.next_id = 0
        self.backlog = []   # events received while waiting for something else

    def _read(self, n):
        while len(self.buffer) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise IOError("websocket closed")
            self.buffer += chunk
        data, self.buffer = self.buffer[:n], self.buffer[n:]
        return data

    def send(self, obj):
        data = json.dumps(obj).encode()
        mask = os.urandom(4)
        n = len(data)
        header = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else
                                  bytes([0x80 | 126]) + struct.pack(">H", n) if n < 65536 else
                                  bytes([0x80 | 127]) + struct.pack(">Q", n))
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def recv(self):
        message = b""
        while True:
            b0, b1 = self._read(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._read(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._read(8))[0]
            payload = self._read(n)
            opcode = b0 & 0x0F
            if opcode == 8:
                raise IOError("websocket closed by peer")
            if opcode in (0, 1, 2):
                message += payload
                if b0 & 0x80:
                    return json.loads(message)

    def call(self, method, params=None, timeout=60):
        self.next_id += 1
        my_id = self.next_id
        self.send(dict(id=my_id, method=method, params=params or {}))
        return self.wait(lambda m: m.get("id") == my_id, timeout, keep_others=True)

    def wait(self, predicate, timeout, keep_others=False):
        for i, message in enumerate(self.backlog):
            if predicate(message):
                del self.backlog[i]
                return message
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.sock.settimeout(max(0.05, deadline - time.time()))
            try:
                message = self.recv()
            except socket.timeout:
                break
            if predicate(message):
                return message
            if keep_others and "method" in message:
                self.backlog.append(message)
        return None

    def drain(self):
        """Drops queued events (a previous page's late load events)."""
        self.backlog = []
        while self.wait(lambda m: False, 0.2) is not None:
            pass


NAV_TIMING_JS = """(() => { const n = performance.getEntriesByType('navigation')[0];
  const f = performance.getEntriesByName('first-contentful-paint')[0];
  return JSON.stringify({ ttfb: n ? n.responseStart : -1, dcl: n ? n.domContentLoadedEventEnd : -1,
    load: n ? n.loadEventEnd : -1, fcp: f ? f.startTime : -1,
    resources: performance.getEntriesByType('resource').length }); })()"""


def front_app():
    """The frontmost application (Launch Services ASN), to prove no launch took focus."""
    return subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()


class FocusChanged(Exception):
    pass


def check_front(before, label):
    after = front_app()
    if after != before:
        log(f"  !! frontmost app changed during {label}: {before} -> {after}; stopping competitor runs")
        raise FocusChanged(label)


def chromium_sites(kind, sites, reps, tool):
    """Same sequence as BenchScenario.runSites, in one hidden session per repetition."""
    app = CHROMIUM[kind]
    out = []
    for rep in range(reps):
        profile = tempfile.mkdtemp(prefix=f"kite-bench-{kind}-sites-")
        procs = Procs(tool)
        pid = None
        results = []
        front = front_app()
        try:
            subprocess.run(["open", "-g", "-j", "-n", "-a", app, "--args", f"--user-data-dir={profile}",
                            "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-sync",
                            "--remote-debugging-port=0", "--window-size=1280,820", "--window-position=10000,10000",
                            # Hidden on purpose (never on screen); keep it scheduled like a visible window.
                            "--disable-renderer-backgrounding", "--disable-background-timer-throttling",
                            "--disable-backgrounding-occluded-windows", "about:blank"], check=True)
            deadline = time.time() + 20
            while time.time() < deadline and pid is None:
                pid = find_chromium(profile)
                time.sleep(0.05)
            time.sleep(1)
            check_front(front, f"{kind} launch")
            port_file = os.path.join(profile, "DevToolsActivePort")
            deadline = time.time() + 15
            while not os.path.exists(port_file) and time.time() < deadline:
                time.sleep(0.1)
            if not os.path.exists(port_file):
                log(f"  {kind}: no DevTools port; skipping sites")
                return out
            port = open(port_file).read().split()[0]
            time.sleep(4)   # let the browser's own startup work (Shields lists, components) settle
            targets = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=10).read())
            page = next(t for t in targets if t.get("type") == "page")
            ws = WebSocket(page["webSocketDebuggerUrl"])
            ws.call("Page.enable")
            ws.call("Page.setLifecycleEventsEnabled", dict(enabled=True))
            for pass_no in (1, 2):
                for site in sites:
                    ws.drain()
                    start = time.time()
                    nav = (ws.call("Page.navigate", dict(url=site), 45) or {}).get("result", {})
                    frame, loaders = nav.get("frameId"), {nav.get("loaderId")}

                    def is_load(m):
                        # The main frame's `load` for this navigation (or the one a redirect replaced it with).
                        p = m.get("params", {})
                        if m.get("method") == "Page.frameNavigated" and p.get("frame", {}).get("id") == frame:
                            loaders.add(p["frame"].get("loaderId"))
                        return (m.get("method") == "Page.lifecycleEvent" and p.get("name") == "load"
                                and p.get("frameId") == frame and p.get("loaderId") in loaders)
                    fired = ws.wait(is_load, 45)
                    elapsed = (time.time() - start) * 1000
                    value = ws.call("Runtime.evaluate", dict(expression=NAV_TIMING_JS, returnByValue=True), 10)
                    try:
                        nav = json.loads(value["result"]["result"]["value"])
                    except (TypeError, KeyError, ValueError):
                        nav = {}
                    check_front(front, f"{kind} navigation")
                    r = dict(metric="site", url=site, ok=fired is not None, ms=elapsed, nav=nav)
                    r["pass"] = pass_no
                    results.append(r)
                    log(f"  {kind} sites #{rep} pass {pass_no}: {site} {elapsed:.0f} ms "
                        f"(load {nav.get('load', -1):.0f}, fcp {nav.get('fcp', -1):.0f}){'' if fired else ' FAILED'}")
                    time.sleep(2)
        finally:
            if pid:
                stop(pid, tool, kind, app=CHROMIUM[kind])
            shutil.rmtree(profile, ignore_errors=True)
        out.append(results)
        time.sleep(1)
    return out


def chromium_open(kind, profile, url):
    """A hidden Chromium session (throwaway profile): (pid, DevTools websocket of its page)."""
    subprocess.run(["open", "-g", "-j", "-n", "-a", CHROMIUM[kind], "--args", f"--user-data-dir={profile}",
                    "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-sync",
                    "--remote-debugging-port=0", "--window-size=1280,820", "--window-position=10000,10000",
                    "--disable-renderer-backgrounding", "--disable-background-timer-throttling",
                    "--disable-backgrounding-occluded-windows", url], check=True)
    pid = None
    deadline = time.time() + 20
    while time.time() < deadline and pid is None:
        pid = find_chromium(profile)
        time.sleep(0.05)
    port_file = os.path.join(profile, "DevToolsActivePort")
    deadline = time.time() + 15
    while not os.path.exists(port_file) and time.time() < deadline:
        time.sleep(0.1)
    if not os.path.exists(port_file):
        return pid, None, None
    port = open(port_file).read().split()[0]
    time.sleep(4)   # the browser's own startup work (Shields lists, components)
    targets = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=10).read())
    page = next(t for t in targets if t.get("type") == "page")
    ws = WebSocket(page["webSocketDebuggerUrl"])
    ws.call("Page.enable")
    ws.call("Page.setLifecycleEventsEnabled", dict(enabled=True))
    return pid, ws, port


def chromium_wait_load(ws, frame, loaders, timeout=30):
    """Wall time when the main frame's `load` for this navigation fired, or when it was restored
    from the back/forward cache (no `load` then); plus the first contentful paint event time."""
    marks = {}

    def done(m):
        p = m.get("params", {})
        method = m.get("method")
        if method == "Page.frameNavigated" and p.get("frame", {}).get("id") == frame:
            loaders.add(p["frame"].get("loaderId"))
            if p.get("type") == "BackForwardCacheRestore":
                marks["bfcache"] = time.time()
                return True
        if method == "Page.lifecycleEvent" and p.get("frameId") == frame and p.get("loaderId") in loaders:
            if p.get("name") == "firstContentfulPaint":
                marks.setdefault("fcp", time.time())
            if p.get("name") == "load":
                return True
        return False
    fired = ws.wait(done, timeout)
    return (time.time() if fired else None), marks


def chromium_loads(kind, server, runs, rounds, tool):
    """BenchScenario.runLoads in a hidden Chromium session: typed (same / other site), link click,
    back, forward, reload, new tab."""
    out = []
    for run in range(runs):
        profile = tempfile.mkdtemp(prefix=f"kite-bench-{kind}-loads-")
        tag = f"N{kind}{run}"
        first = server.urls(1, tag)[0]
        pid, ws, port = None, None, None
        results = []
        front = front_app()
        serial = [0]

        def fresh(host):
            serial[0] += 1
            return f"http://{host}:{server.port}/page/{tag}-x-{serial[0]}?kind=article"
        try:
            pid, ws, port = chromium_open(kind, profile, first)
            check_front(front, f"{kind} launch")
            if not ws:
                log(f"  {kind}: no DevTools port; skipping loads")
                return out
            frame = ws.call("Page.getFrameTree")["result"]["frameTree"]["frame"]["id"]

            def measure(action, command, params, target_ws=None):
                w = target_ws or ws
                w.drain()
                start = time.time()
                reply = (w.call(command, params, 30) or {}).get("result", {})
                loaders = {reply.get("loaderId")}
                end, marks = chromium_wait_load(w, frame if target_ws is None else w.frame, loaders)
                value = w.call("Runtime.evaluate", dict(expression=NAV_TIMING_JS, returnByValue=True), 10)
                try:
                    nav = json.loads(value["result"]["result"]["value"])
                except (TypeError, KeyError, ValueError):
                    nav = {}
                r = dict(metric="load", action=action, ok=end is not None, ms=((end or time.time()) - start) * 1000, nav=nav)
                if "fcp" in marks:
                    r["render"] = (marks["fcp"] - start) * 1000
                elif "bfcache" in marks:
                    r["render"] = (marks["bfcache"] - start) * 1000
                results.append(r)
                time.sleep(0.5)

            measure("first", "Page.navigate", dict(url=first))
            for _ in range(rounds):
                time.sleep(1.5)
                measure("typed (new site)", "Page.navigate", dict(url=fresh(f"n{serial[0]}.localhost")))
                host = "127.0.0.1"
                measure("typed (same site)", "Page.navigate", dict(url=fresh(host)))
                measure("typed (other site)", "Page.navigate", dict(url=fresh("localhost")))
                measure("link click", "Runtime.evaluate", dict(expression="document.getElementById('next').click()"))
                history = ws.call("Page.getNavigationHistory")["result"]
                measure("back", "Page.navigateToHistoryEntry",
                        dict(entryId=history["entries"][history["currentIndex"] - 1]["id"]))
                history = ws.call("Page.getNavigationHistory")["result"]
                measure("forward", "Page.navigateToHistoryEntry",
                        dict(entryId=history["entries"][history["currentIndex"] + 1]["id"]))
                measure("reload", "Page.reload", {})
                # A new tab with a typed address (Target.createTarget then navigate, like ⌘T + Return).
                target = ws.call("Target.createTarget", dict(url="about:blank"))["result"]["targetId"]
                time.sleep(0.5)
                info = next(t for t in json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list",
                                                                           timeout=10).read()) if t.get("id") == target)
                tab = WebSocket(info["webSocketDebuggerUrl"])
                tab.call("Page.enable")
                tab.call("Page.setLifecycleEventsEnabled", dict(enabled=True))
                tab.frame = tab.call("Page.getFrameTree")["result"]["frameTree"]["frame"]["id"]
                measure("new tab", "Page.navigate", dict(url=fresh("localhost")), target_ws=tab)
                tab.call("Page.close")
                time.sleep(0.5)
            check_front(front, f"{kind} loads")
        finally:
            if pid:
                stop(pid, tool, kind, app=CHROMIUM[kind])
            shutil.rmtree(profile, ignore_errors=True)
        results = [r for r in results if r["action"] != "first"]
        log(f"  {kind} loads #{run}: {len(results)} results, "
            + ", ".join(f"{r['action']} {r['ms']:.0f}/{r.get('render', -1):.0f}" for r in results[:7]))
        out.append(results)
        time.sleep(1)
    return out


# ------------------------------------------------------------------ Chromium

def find_chromium(profile):
    """Main browser process started with --user-data-dir=<profile> (not a helper)."""
    found = subprocess.run(["pgrep", "-f", "--", f"--user-data-dir={profile}"], capture_output=True, text=True).stdout.split()
    for candidate in found:
        args = subprocess.run(["ps", "-ww", "-o", "args=", "-p", candidate], capture_output=True, text=True).stdout
        if args and "--type=" not in args:
            return int(candidate)
    return None


def chromium_session(kind, server, tool, tab_counts, settle, idle, attach_profile=None):
    """One hidden launch (or an already running bench instance, `attach_profile`);
    tabs added via DevTools; memory + idle at each count; then quit."""
    app = CHROMIUM[kind]
    profile = attach_profile or tempfile.mkdtemp(prefix=f"kite-bench-{kind}-")
    procs = Procs(tool)
    pid = None
    out = dict(launch=None, memory=[])
    try:
        tag = f"C{kind}"
        urls = server.urls(max(tab_counts), tag)
        start = time.time()
        if attach_profile:
            pid = find_chromium(profile)
        else:
            subprocess.run(["open", "-g", "-j", "-n", "-a", app, "--args", f"--user-data-dir={profile}",
                            "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-sync",
                            "--remote-debugging-port=0", "--window-size=1280,820", "--window-position=10000,10000",
                            urls[0]], check=True)
            deadline = time.time() + 20
            while time.time() < deadline and pid is None:
                pid = find_chromium(profile)
                time.sleep(0.05)
        if pid is None:
            log(f"  {kind}: not running")
            return out
        port_file = os.path.join(profile, "DevToolsActivePort")
        deadline = time.time() + 10
        while not os.path.exists(port_file) and time.time() < deadline:
            time.sleep(0.1)
        port = open(port_file).read().split()[0]
        devtools = f"http://127.0.0.1:{port}"
        opened = 1
        if attach_profile:
            # Replace whatever tabs it has with the first test page.
            old = [t["id"] for t in json.loads(urllib.request.urlopen(f"{devtools}/json/list", timeout=10).read())
                   if t.get("type") == "page"]
            urllib.request.urlopen(urllib.request.Request(f"{devtools}/json/new?{urls[0]}", method="PUT"), timeout=10).read()
            for target in old:
                urllib.request.urlopen(f"{devtools}/json/close/{target}", timeout=10).read()
            log(f"  {kind}: attached to pid {pid}")
        else:
            load = server.wait(lambda q: q.get("id") == f"{tag}-0" and q.get("ev") == "load", 30)
            out["launch"] = dict(load_ms=(load[0][0] - start) * 1000 if load else None,
                                 note="single hidden launch, fresh profile")
            log(f"  {kind}: launched pid {pid}, first page load {fmt(out['launch']['load_ms'])} ms")
        for count in tab_counts:
            for url in urls[opened:count]:
                req = urllib.request.Request(f"{devtools}/json/new?{url}", method="PUT")
                urllib.request.urlopen(req, timeout=10).read()
            opened = max(opened, count)
            loaded = wait_loads(server, tag, count)
            time.sleep(settle)
            rows = procs.sample(pid)
            result = dict(tabs=count, loaded=loaded, mem=procs.summarize(rows, pid))
            time.sleep(idle)
            after = procs.sample(pid)
            result["idle"] = delta(rows, after, idle)
            log_memory(kind, result)
            out["memory"].append(result)
    finally:
        if pid:
            stop(pid, tool, kind, app=CHROMIUM[kind])
        shutil.rmtree(profile, ignore_errors=True)
    return out


# -------------------------------------------------------------------- shared

def wait_loads(server, tag, count, timeout=60):
    match = lambda q: q.get("id", "").startswith(tag + "-") and q.get("ev") == "load"
    deadline = time.time() + timeout
    while time.time() < deadline and server.count(match) < count:
        time.sleep(0.1)
    return server.count(match)


def log_memory(label, r):
    m = r["mem"]
    log(f"  {label} {r['tabs']} tabs (loaded {r['loaded']}): {mb(m['total'])} MB in {m['procs']} procs "
        f"(ui {mb(m['ui'])}, content {mb(m['content'])} x{m['content_procs']}); idle {r['idle']['cpu_ms']:.0f} ms CPU"
        + (f"; after tab sleep {mb(r['slept']['total'])} MB" if "slept" in r else ""))


def size_phase(kites):
    def du(path):
        total = 0
        for dirpath, _, files in os.walk(path):
            for f in files:
                fp = os.path.join(dirpath, f)
                if not os.path.islink(fp):
                    total += os.path.getsize(fp)
        return total

    out = {}
    for k in kites:
        out[k.label] = dict(bundle=du(k.app), binary=os.path.getsize(k.binary))
    for name, app in CHROMIUM.items():
        if os.path.exists(app):
            out[name] = dict(bundle=du(app), binary=None)
    return out


def fmt(v, digits=0):
    return "—" if v is None else f"{v:.{digits}f}"


def mb(v):
    return f"{v / 1048576:.1f}"


def median(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def report(results):
    lines = []
    if results.get("launch"):
        lines += ["", "### Launch (process spawn → event, ms; Kite: median of runs)", "",
                  "| Browser | Runs | Window ordered in | First page `load` event | First paint |", "|---|---|---|---|---|"]
        for name, runs in results["launch"].items():
            lines.append(f"| {name} | {len(runs)} | {fmt(median([r.get('window_ms') for r in runs]))} | "
                         f"{fmt(median([r.get('load_ms') for r in runs]))} | {fmt(median([r.get('paint_ms') for r in runs]))} |")
        for name, runs in results["launch"].items():
            if runs and runs[0].get("marks"):
                keys = list(runs[0]["marks"].keys())
                lines += ["", f"{name} milestones (ms since process creation, median): " +
                          ", ".join(f"{k} {fmt(median([r['marks'].get(k) for r in runs]))}" for k in keys)]
                def spread(k):
                    v = sorted(x for x in (r["marks"].get(k) for r in runs) if x is not None)
                    return f"{k} {fmt(median(v))} [{fmt(v[len(v) // 4])}–{fmt(v[(3 * len(v)) // 4])}] n={len(v)}" if v else f"{k} —"
                lines += ["", f"{name} key milestones, median [quartiles]: " + ", ".join(
                    spread(k) for k in ("windowFlushed", "firstPolicy", "firstCommit", "firstVisualLayout", "firstMeaningfulPaint", "firstFinish"))]
    if results.get("memory"):
        lines += ["", "### Memory (phys_footprint, MB) and idle cost per 30 s", "",
                  "| Browser | Tabs | Total | UI process | Web content (procs) | GPU | Network | Other | Idle CPU ms | Wakeups | Energy mJ | UI process idle CPU ms / wakeups | Total after tab sleep |",
                  "|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
        for name, entries in results["memory"].items():
            for e in entries:
                m, i = e["mem"], e["idle"]
                k = 30.0 / i["seconds"]
                slept = (mb(e["slept"]["total"]) + (f" (+30 s: {mb(e['slept_late']['total'])})" if "slept_late" in e else "")
                         if "slept" in e else "—")
                lines.append(f"| {name} | {e['tabs']} | {mb(m['total'])} | {mb(m['ui'])} | {mb(m['content'])} ({m['content_procs']}) | "
                             f"{mb(m['gpu'])} | {mb(m['network'])} | {mb(m['other'])} | {i['cpu_ms'] * k:.0f} | "
                             f"{i['wakeups'] * k:.0f} | {i['energy_mj'] * k:.0f} | "
                             + (f"{i['ui_cpu_ms'] * k:.1f} / {i['ui_wakeups'] * k:.0f}" if "ui_cpu_ms" in i else "—")
                             + f" | {slept} |")
    if results.get("ui"):
        lines += ["", "### UI (in-process, ms until committed to the window server; median)", "",
                  "| Build | Metric | Median | Min | Max | n |", "|---|---|---|---|---|---|"]
        for name, runs in results["ui"].items():
            groups = {}
            for r in [r for run in runs for r in run]:
                key = r["metric"] + (f" {r['preset']}" if "preset" in r else "") + (f" kite://{r['page']}" if "page" in r else "")
                groups.setdefault(key, []).append(r["ms"])
            for key in sorted(groups):
                v = groups[key]
                lines.append(f"| {name} | {key} | {fmt(median(v), 1)} | {fmt(min(v), 1)} | {fmt(max(v), 1)} | {len(v)} |")
    if results.get("input"):
        lines += ["", "### Input → committed frame (ms, in-process; median over all events and runs)", ""]
        builds = list(results["input"])
        table = {}
        for name, runs in results["input"].items():
            for r in [r for run in runs for r in run if r["metric"] == "input" and "ms" in r]:
                action = r["action"].split(" ⌘")[0] if r["action"].startswith("selectTab") else r["action"]
                table.setdefault((action, r["preset"]), {}).setdefault(name, []).append(r["ms"])
        lines += ["| Action | Preset | " + " | ".join(f"{b} median (p90)" for b in builds) + " |",
                  "|---|---|" + "---|" * len(builds)]
        for (action, preset) in sorted(table):
            cells = []
            for b in builds:
                v = sorted(table[(action, preset)].get(b, []))
                cells.append(f"{fmt(median(v), 1)} ({fmt(v[int(len(v) * 0.9) - 1] if v else None, 1)})" if v else "—")
            lines.append(f"| {action} | {preset} | " + " | ".join(cells) + " |")
    if results.get("interact"):
        lines += ["", "### Interactions, 20 tabs / 4 groups (ms, event → committed frame; median, p95, n over all events and runs)", ""]
        builds = list(results["interact"])
        table = {}
        for name, runs in results["interact"].items():
            for r in [r for run in runs for r in run if r.get("metric") == "interact" and "ms" in r]:
                action = r["action"] + (" (page not loaded yet)" if r.get("lazy") else "")
                table.setdefault((action, r["preset"]), {}).setdefault(name, []).append(r["ms"])
                if r.get("first") is not None and "pageFrame" in r:
                    table.setdefault((action + " → first frame", r["preset"]), {}).setdefault(name, []).append(r["first"])
                if r.get("pageFrame") is not None:
                    table.setdefault((action + " → page frame", r["preset"]), {}).setdefault(name, []).append(r["pageFrame"])
            for r in [r for run in runs for r in run if r.get("metric") == "stall" and "ms" in r]:
                table.setdefault(("stall after " + r["action"], r["preset"]), {}).setdefault(name, []).append(r["ms"])
            misses = sum(1 for run in runs for r in run if r.get("missed"))
            if misses:
                lines.append(f"{name}: {misses} clicks missed their tab")
        lines += ["| Action | Layout | " + " | ".join(f"{b} median / p95 (n)" for b in builds) + " |",
                  "|---|---|" + "---|" * len(builds)]
        for (action, preset) in sorted(table):
            cells = []
            for b in builds:
                v = sorted(table[(action, preset)].get(b, []))
                cells.append(f"{fmt(median(v), 1)} / {fmt(v[max(0, int(len(v) * 0.95 + 0.5) - 1)], 1)} ({len(v)})" if v else "—")
            lines.append(f"| {action} | {preset} | " + " | ".join(cells) + " |")
    if results.get("loads"):
        lines += ["", "### Page loads on local pages (ms from the action; median over rounds × launches)", "",
                  "| Action | " + " | ".join(f"{b} first paint / load" for b in results["loads"]) + " |",
                  "|---|" + "---|" * len(results["loads"])]
        actions = list(dict.fromkeys(r["action"] for runs in results["loads"].values() for run in runs for r in run))
        for action in actions:
            cells = []
            for b, runs in results["loads"].items():
                rows = [r for run in runs for r in run if r["action"] == action and r["ok"]]
                cells.append(f"{fmt(median([r.get('render') for r in rows]), 1)} / {fmt(median([r['ms'] for r in rows]), 1)}"
                             f" (n={len(rows)})")
            lines.append(f"| {action} | " + " | ".join(cells) + " |")
    if results.get("perceived"):
        builds = list(results["perceived"])
        lines += ["", "### Perceived (ms from the action, window-server frames; median [p25–p75] over rounds × launches)", "",
                  "| Action | Build | n | Window changes | Page changes | First content | Visually complete | Blank | White flash | WebKit paint |",
                  "|---|---|---|---|---|---|---|---|---|---|"]
        def spread(values):
            values = sorted(v for v in values if v is not None)
            if not values:
                return "—"
            q = lambda p: values[min(len(values) - 1, int(p * len(values)))]
            return f"{median(values):.0f} [{q(0.25):.0f}–{q(0.75):.0f}]"
        actions = list(dict.fromkeys(r["action"] for runs in results["perceived"].values() for run in runs for r in run))
        for action in actions:
            for b in builds:
                rows = [r for run in results["perceived"][b] for r in run if r["action"] == action and r.get("ok", True)]
                lines.append(f"| {action} | {b} | {len(rows)} | {spread([r.get('windowChange') for r in rows])} | "
                             f"{spread([r.get('pageChange') for r in rows])} | {spread([r.get('contentful') for r in rows])} | "
                             f"{spread([r.get('complete') for r in rows])} | {spread([r.get('blank') for r in rows])} | "
                             f"{spread([r.get('flash') for r in rows])} | {spread([r.get('render') for r in rows])} |")
    if results.get("preconnect"):
        lines += ["", "### Preconnect (real sites, ms; median over sites × launches)", "",
                  "| Build | Hint 0.8 s before | n | Time to first byte | Load event (JS) | Navigation → `load` |",
                  "|---|---|---|---|---|---|"]
        for name, reps in results["preconnect"].items():
            flat = [r for rep in reps for r in rep if r["ok"]]
            for mode in ("none", "preconnect", "dns"):
                rows = [r for r in flat if r["mode"] == mode]
                lines.append(f"| {name} | {mode} | {len(rows)} | {fmt(median([r['nav'].get('ttfb') for r in rows]))} | "
                             f"{fmt(median([r['nav'].get('load') for r in rows]))} | {fmt(median([r['ms'] for r in rows]))} |")
    if results.get("sites"):
        lines += ["", "### Real sites (ms from navigation request to `load` event; median of repetitions)", "",
                  "| Browser | Site | Cold | Warm | Cold load (JS) | Cold FCP (JS) | Warm load (JS) | Warm FCP (JS) | Failures |",
                  "|---|---|---|---|---|---|---|---|---|"]
        for name, reps in results["sites"].items():
            memory = [r for rep in reps for r in rep if r.get("metric") == "memory"]
            reps = [[r for r in rep if r.get("metric") != "memory"] for rep in reps]
            flat = [r for rep in reps for r in rep]
            for site in dict.fromkeys(r["url"] for r in flat):
                def pick(p, f):
                    return median([f(r) for r in flat if r["url"] == site and r["pass"] == p and r["ok"]])
                fails = sum(1 for r in flat if r["url"] == site and not r["ok"])
                lines.append(f"| {name} | {site} | {fmt(pick(1, lambda r: r['ms']))} | {fmt(pick(2, lambda r: r['ms']))} | "
                             f"{fmt(pick(1, lambda r: r['nav'].get('load')))} | {fmt(pick(1, lambda r: r['nav'].get('fcp')))} | "
                             f"{fmt(pick(2, lambda r: r['nav'].get('load')))} | {fmt(pick(2, lambda r: r['nav'].get('fcp')))} | {fails} |")
            for p in (1, 2):
                total = [sum(r["ms"] for r in rep if r["pass"] == p) for rep in reps if all(r["ok"] for r in rep if r["pass"] == p)]
                lines.append(f"| {name} | **sum, pass {p}** | {fmt(median(total))} | | | | | | |")
            if memory:
                lines.append(f"| {name} | memory at end, total / content (MB) | {mb(median([m['total'] for m in memory]))} | "
                             f"{mb(median([m['content'] for m in memory]))} | | | | | |")
    if results.get("size"):
        lines += ["", "### Size on disk", "", "| Browser | App bundle (MB) | Main binary (KB) |", "|---|---|---|"]
        for name, s in results["size"].items():
            binary = f"{s['binary'] / 1024:.0f}" if s.get("binary") else "—"
            lines.append(f"| {name} | {mb(s['bundle'])} | {binary} |")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("phases", nargs="*", default=["launch", "memory", "size"],
                        choices=["launch", "memory", "size", "ui", "input", "sites", "preconnect", "loads", "perceived",
                                 "realtabs", "launchsite", "interact"])
    parser.add_argument("--tool", required=True, help="path to the compiled benchtool")
    parser.add_argument("--kite", action="append", default=[],
                        help="label=path/to/Kite.app (repeatable, for A/B runs); default kite=build/Kite.app")
    parser.add_argument("--competitors", default="", help="comma list of brave,chrome (one hidden session each)")
    parser.add_argument("--attach", action="append", default=[],
                        help="kind=profile: measure an already running bench Chromium (started with that "
                             "--user-data-dir and --remote-debugging-port) instead of launching one")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--tabs", default="0,1,5,20")
    parser.add_argument("--settle", type=float, default=10)
    parser.add_argument("--idle", type=float, default=30)
    parser.add_argument("--no-sleep", action="store_true", help="skip Kite's tab-sleeping measurement")
    parser.add_argument("--json", help="write raw results here")
    parser.add_argument("--restore-tabs", type=int, default=0,
                        help="launch phase: open a restored-session window of this many tabs (first selected)")
    parser.add_argument("--session", type=int, default=0,
                        help="launch phase: save a real session of this many tabs (with back lists), then restore it")
    parser.add_argument("--favicons", action="store_true",
                        help="pages have a favicon, and --session puts every tab on its own site (a real profile's icon loads)")
    parser.add_argument("--launch-url", help="launch phase: open this real site (network) instead of a local page; "
                        "load = its first didFinish, website data kept across runs (warm)")
    parser.add_argument("--sites", default="", help="space or comma separated URLs for the sites phase")
    parser.add_argument("--reps", type=int, default=3, help="repetitions of the sites phase")
    parser.add_argument("--rounds", type=int, default=5, help="loads/perceived phase: rounds of navigations per launch")
    parser.add_argument("--page-query", default="delay=80",
                        help="perceived phase: extra query for the test pages (delay=<ms> before each document, scheme=auto)")
    parser.add_argument("--warmup", type=int, default=1, choices=[0, 1], help="interact phase: discard a first launch per build")
    parser.add_argument("--offset", type=int, default=0, help="interact phase: start the A/B order alternation here")
    args = parser.parse_args()

    specs = args.kite or [f"kite={os.path.join(ROOT, 'build/Kite.app')}"]
    kites = [Kite(*spec.split("=", 1), args.tool) for spec in specs]
    counts = [int(t) for t in args.tabs.split(",") if t != ""]
    server = Server()
    server.favicons = args.favicons
    results = dict(launch={}, memory={}, ui={}, input={}, sites={}, preconnect={}, loads={}, perceived={}, interact={})
    sites = [u for u in args.sites.replace(",", " ").split() if u]
    # The user's profile is never touched, not even to "protect" it: every Kite started
    # here has its own -KiteDataDir (check_isolated), and bench mode neither restores nor
    # saves a session outside it.
    try:
        # Launch: builds interleaved run by run, so background load (other builds) hits all alike.
        if "launch" in args.phases:
            pages = {k.label: kite_seed_session(k, server, args.session) for k in kites} if args.session else {}
            for run in range(args.runs + 1):
                for k in kites:
                    results["launch"].setdefault(k.label, []).extend(
                        kite_launch_runs(k, server, args.runs, only_run=run, restore_tabs=args.restore_tabs,
                                         session_page=pages.get(k.label), url=args.launch_url))
        for k in kites:
            if "memory" in args.phases:
                results["memory"][k.label] = [kite_memory(k, server, n, args.settle, args.idle, not args.no_sleep)
                                              for n in counts]
            if "ui" in args.phases:
                results["ui"][k.label] = kite_ui_runs(k, server, args.runs)
            if "input" in args.phases:
                results["input"][k.label] = kite_input_runs(k, server, args.runs)
            if "preconnect" in args.phases and sites:
                results["preconnect"][k.label] = kite_preconnect(k, server, sites, args.reps)
        # Interact: builds interleaved launch by launch (run 0 warms each profile up, discarded).
        # The scenario starts once the ad blocker is ready, so no warm-up launch is needed
        # (--warmup 0: short chunks that fit a shared benchmark slot; --offset alternates order).
        if "interact" in args.phases:
            for run in range(1 - args.warmup, args.runs + 1):
                order = kites if (run + args.offset) % 2 == 0 else list(reversed(kites))
                for k in order:
                    once = kite_interact_once(k, server, run)
                    if run > 0:
                        results["interact"].setdefault(k.label, []).append(once)
        # Loads: builds and competitors interleaved launch by launch.
        if "loads" in args.phases:
            for run in range(args.runs + 1):   # run 0 warms each profile up, discarded
                for k in kites:
                    once = kite_loads_once(k, server, run, args.rounds)
                    if run:
                        results["loads"].setdefault(k.label, []).append(once)
                for kind in [c for c in args.competitors.split(",") if c]:
                    if run and os.path.exists(CHROMIUM.get(kind, "")):
                        try:
                            results["loads"].setdefault(kind, []).extend(chromium_loads(kind, server, 1, args.rounds, args.tool))
                        except FocusChanged:
                            args.competitors = ""
        if "perceived" in args.phases:
            for run in range(args.runs + 1):   # run 0 warms each profile up, discarded
                for k in kites:
                    once = kite_perceived_once(k, server, run, args.rounds, args.page_query)
                    if run:
                        results["perceived"].setdefault(k.label, []).append(once)
        # Sites: interleave the builds per repetition so network conditions hit all alike.
        if "sites" in args.phases and sites:
            for rep in range(args.reps):
                # A new order each repetition: the build that runs second finds the system's DNS cache warm.
                for k in (kites if rep % 2 == 0 else kites[::-1]):
                    results["sites"].setdefault(k.label, []).extend(kite_sites(k, sites, 1, server))
                for kind in [c for c in args.competitors.split(",") if c]:
                    if os.path.exists(CHROMIUM.get(kind, "")):
                        try:
                            results["sites"].setdefault(kind, []).extend(chromium_sites(kind, sites, 1, args.tool))
                        except FocusChanged:
                            args.competitors = ""
                            break
        if "launchsite" in args.phases and sites:
            for k in kites:   # run 0 per build: compiles the ad-block lists into the store, discarded
                kite_launchsite(k, sites[0], first=True)
            for rep in range(args.reps):
                for k in random.sample(kites, len(kites)):
                    for site in sites:
                        results.setdefault("launchsite", {}).setdefault(k.label, []).append(kite_launchsite(k, site))
        if "realtabs" in args.phases and sites:
            for rep in range(args.reps):
                for k in random.sample(kites, len(kites)):   # interleaved, in a new order each repetition
                    results.setdefault("realtabs", {}).setdefault(k.label, []).append(kite_realtabs(k, sites, args.settle))
        for spec in args.attach:
            kind, profile = spec.split("=", 1)
            results["memory"][kind] = chromium_session(kind, server, args.tool, [n for n in counts if n > 0],
                                                       args.settle, args.idle, attach_profile=profile)["memory"]
        for kind in [c for c in args.competitors.split(",") if c if "memory" in args.phases]:
            if not os.path.exists(CHROMIUM.get(kind, "")):
                log(f"skipping {kind}: not installed")
                continue
            session = chromium_session(kind, server, args.tool, [n for n in counts if n > 0], args.settle, args.idle)
            if session["launch"]:
                results["launch"][kind] = [session["launch"]]
            results["memory"][kind] = session["memory"]
        if "size" in args.phases:
            results["size"] = size_phase(kites)
    finally:
        for k in kites:
            k.quit()
            k.cleanup()
        server.stop()
        # Kite's bench-only website data store (Bench.swift); never the real one.
        shutil.rmtree(os.path.expanduser("~/Library/WebKit/com.arturberkovics.kite/WebsiteDataStore/"
                                          "6b1d2c3a-0000-4000-8000-00000000be4c"), ignore_errors=True)
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)
    print(report(results))


if __name__ == "__main__":
    main()
