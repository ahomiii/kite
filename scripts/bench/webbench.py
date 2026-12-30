#!/usr/bin/env python3
"""Standard web benchmarks (Speedometer 3.1, JetStream, MotionMark) from a local server:
Kite builds and configurations against a plain WKWebView, interleaved, off-screen, muted.
Called by scripts/bench-web.sh; see there for usage.

Per launch: the score, every suite's time, and what the page's web content process (and the GPU
process) executed between the benchmark's start and end: instructions and cycles (proc_pid_rusage)
hardly move with other work on the machine, wall time does. The pages are the official ones; one
script is added at the end of <body> in every variant alike, to start the run and report it.
"""
import argparse, contextlib, ctypes, http.server, json, math, mimetypes, os, pathlib, re, shutil, signal, socket
import statistics, subprocess, sys, tempfile, threading, time, urllib.parse, uuid

REPORT = """
const post=(ev,body)=>fetch('/__report?id=__ID__&ev='+ev,{method:'POST',body:JSON.stringify(body||{})});
addEventListener('error',e=>post('note',{error:e.message||String(e.target&&e.target.src),at:(e.filename||'')+':'+e.lineno}),true);
addEventListener('unhandledrejection',e=>post('note',{rejected:String(e.reason)+' '+String(e.reason&&e.reason.stack).slice(0,300)}));
"""
HOOKS = {
    # benchmarkClient: resources/main.mjs. Metrics: one per suite ("TodoMVC-…"), Geomean, Score, per iteration.
    "speedometer": """<script type="module">""" + REPORT + """
const c=globalThis.benchmarkClient, start=c.willStartFirstIteration, end=c.didFinishLastIteration, error=c.handleError;
c.willStartFirstIteration=function(...a){const x=new XMLHttpRequest();x.open('POST','/__report?id=__ID__&ev=start',false);x.send(JSON.stringify({focus:document.hasFocus()}));return start.apply(this,a);};
c.didFinishLastIteration=function(m){const suites={};for(const k in m)if(!k.startsWith('Iteration-'))suites[k]=m[k].values;
  post('done',{score:m.Score.mean,suites});return end.apply(this,arguments);};
c.handleError=function(e){post('done',{error:String(e)});return error.apply(this,arguments);};
</script>""",
    "jetstream": """<script>""" + REPORT + """
addEventListener('JetStreamReady',()=>post('start').then(()=>setTimeout(()=>JetStream.start(),300)));
addEventListener('JetStreamDone',e=>post('done',{detail:e.detail}));
</script>""",
    "motionmark": """<script>""" + REPORT + """
addEventListener('load',()=>setTimeout(async()=>{
  const show=benchmarkController.showResults;
  benchmarkController.showResults=function(){const s=this.runnerClient.scoreCalculator,suites={};
    for(const it of s.results)for(const suite in it.testsResults)for(const t in it.testsResults[suite])suites[t]=[it.testsResults[suite][t].score];
    const stage=document.querySelector('#test-container iframe')||{};
    post('done',{page:{width:innerWidth,height:innerHeight,dpr:devicePixelRatio,stage:[stage.clientWidth,stage.clientHeight],size:document.body.className,
      gamut:matchMedia('(color-gamut: p3)').matches,dark:matchMedia('(prefers-color-scheme: dark)').matches,visible:document.visibilityState},score:s.score,suites,fps:s.targetFrameRate,low:s.scoreLowerBound,high:s.scoreUpperBound});return show.apply(this,arguments);};
  // The start button comes alive once the page has measured the display's frame rate (300 frames).
  const button=document.getElementById('start-button');
  while(button.disabled)await new Promise(r=>setTimeout(r,100));
  const interval=new URLSearchParams(location.search).get('interval');
  if(interval)benchmarkController.benchmarkDefaultParameters['test-interval']=+interval;
  // `tests=Leaves,Multiply`: only these, in this order.
  const only=new URLSearchParams(location.search).get('tests');
  if(only)Suites[0].tests=only.split(',').map(n=>Suites[0].tests.find(t=>t.name===n));
  await post('start',{focus:document.hasFocus()});benchmarkController.startBenchmark();},500));
</script>""",
}
# Pages of our own (scripts/bench/pages): each calls `await benchStart()` and `benchDone({name: milliseconds})`. With
# several (`--page a,b`) the reply to "done" names the next one, opened in the same tab.
HOOKS["page"] = """<script>""" + REPORT + """
globalThis.benchStart=()=>post('start',{focus:document.hasFocus()});
globalThis.benchDone=async t=>{const next=await(await post('done',{suites:Object.fromEntries(Object.entries(t).map(([k,v])=>[k,[].concat(v)]))})).text();
  if(next!=='ok')location.href=next;};
</script>"""
HOOKS["site"] = ""   # public sites, untouched: what their processes cost from launch to `--seconds` later
PAGES = {"site": (None, None), "page": (None, None), "speedometer": ("Speedometer/index.html", "Speedometer"), "jetstream": ("JetStream/index.html", "JetStream"),
         "motionmark": ("MotionMark/MotionMark/index.html", "MotionMark")}


class Server:
    def __init__(self, root, hook):
        outer = self
        self.reports, self.lock = {}, threading.Condition()
        self.on_start = self.on_done = None
        self.next = {}   # run id -> address of the page after it

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def reply(self, body, ctype, code=200, cache="no-cache"):
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", cache)
                self.end_headers()
                try:
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def do_POST(self):
                url = urllib.parse.urlparse(self.path)
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                q = dict(urllib.parse.parse_qsl(url.query))
                reply = b"ok"
                if url.path == "/__report":
                    if q["ev"] == "start" and outer.on_start:
                        outer.on_start(q["id"])
                    if q["ev"] == "note":
                        print("  page:", body.decode()[:500], file=sys.stderr, flush=True)
                    if q["ev"] == "done" and outer.on_done:
                        outer.on_done(q["id"])
                        reply = outer.next.get(q["id"], "ok").encode()
                    with outer.lock:
                        outer.reports[(q["id"], q["ev"])] = json.loads(body or b"{}")
                        outer.lock.notify_all()
                self.reply(reply, "text/plain")

            def do_GET(self):
                url = urllib.parse.urlparse(self.path)
                path = urllib.parse.unquote(url.path)
                match = re.match(r"/r/([^/]+)/(.*)", path)
                run, path = match.groups() if match else (None, path.lstrip("/"))
                file = (root / path).resolve()
                if file.is_dir() and path.endswith("/"):
                    file = file / "index.html"
                if run and file.suffix == ".svg" and "/pixel-" in path:   # pages/images.html
                    return self.reply(b'<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><circle cx="10" cy="10" r="9"/></svg>',
                                      "image/svg+xml", cache="max-age=600")
                if not str(file).startswith(str(root.resolve())) or not file.is_file():
                    return self.reply(b"", "text/plain", 404)
                data = file.read_bytes()
                ctype = {".mjs": "text/javascript", ".js": "text/javascript", ".wasm": "application/wasm"}.get(
                    file.suffix, mimetypes.guess_type(file.name)[0] or "application/octet-stream")
                if run and path in outer.pages:
                    # Before a page's own scripts, after a benchmark's.
                    at = b"<body>" if b"benchStart" in data else b"</body>"
                    script = hook.replace("__ID__", run).encode()
                    data = data.replace(at, at + script if at == b"<body>" else script + at, 1)
                self.reply(data, ctype, cache="max-age=600")

        class DualStack(http.server.ThreadingHTTPServer):
            address_family = socket.AF_INET6

            def handle_error(self, request, client_address):
                pass   # the browser closed a connection

            def server_bind(self):
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                super().server_bind()

        self.httpd = DualStack(("::", 0), Handler)
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def wait(self, run, event, timeout, alive):
        end = time.time() + timeout
        with self.lock:
            while (run, event) not in self.reports:
                if time.time() > end or not alive():
                    return None
                self.lock.wait(0.5)
            return self.reports[(run, event)]


libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
FIELDS = ["user", "system", "pkg", "intr", "pageins", "wired", "resident", "footprint", "start", "exit", "cu", "cs", "cp", "ci", "cpg",
          "ce", "dr", "dw", "q_default", "q_maintenance", "q_background", "q_utility", "q_legacy", "q_initiated", "q_interactive",
          "billed", "serviced", "lw", "peak", "instructions", "cycles", "be", "se", "imax", "runnable", "flags", "uptime", "sptime",
          "pinstructions", "pcycles", "energy", "penergy"]


def rusage(pid):
    raw = (ctypes.c_uint8 * 1024)()
    if libproc.proc_pid_rusage(pid, 6, ctypes.byref(raw)) != 0:
        return None
    values = (ctypes.c_uint64 * len(FIELDS)).from_buffer_copy(bytes(raw)[16:16 + 8 * len(FIELDS)])
    return dict(zip(FIELDS, values))


class Browser:
    """One launch of a variant: `spec` = name|plain|args… or name|/path/Kite.app|args…|ENV=value…"""

    def __init__(self, spec, options, work, store):
        parts = spec.split("|")
        self.name, self.target, self.extra = parts[0], parts[1], parts[2:]
        self.options, self.store = options, store
        self.host = next((p[5:] for p in self.extra if p.startswith("host=")), options.host)
        # Variants of one build can share a data folder (compiled filter lists): `dir=<name>`.
        self.dir = work / next((p[4:] for p in self.extra if p.startswith("dir=")), self.name)
        self.extra = [p for p in self.extra if not p.startswith(("host=", "dir="))]
        self.dir.mkdir(parents=True, exist_ok=True)
        self.chromium = "-KiteEngineMode chromium" in self.extra
        if self.chromium:
            self.install_engine()

    def install_engine(self, source=pathlib.Path(os.environ.get("KITE_TEST_ENGINE", "/Applications/Ardia.app")) / "Contents"):
        """`-KiteEngineMode chromium`: the engine goes where EngineInstaller would put it (as scripts/chromium-test.sh does)."""
        version = subprocess.run(["defaults", "read", str(source / "Info.plist"), "CFBundleShortVersionString"], capture_output=True, text=True).stdout.strip()
        engine = self.dir / "Support/Engine"
        target = engine / "versions" / version
        if target.exists():
            return
        (target / "Extensions").mkdir(parents=True)
        subprocess.run(["cp", "-c", "-R", str(source / "Frameworks/Chromium Framework.framework"), str(target)], check=True)
        if (source / "Resources/Extensions/ublock").exists():
            subprocess.run(["cp", "-c", "-R", str(source / "Resources/Extensions/ublock"), str(target / "Extensions")], check=True)
        (engine / "active.json").write_text(json.dumps({"version": version, "installed": "2026-01-01T00:00:00Z"}))

    def spawn(self, url):
        env = dict(os.environ)
        if self.target == "plain":
            argv = [self.options.plain, url, self.store] + self.extra
        else:
            env.update({"KITE_BENCH": "1", "KITE_BENCH_URLS": url, "KITE_PROFILE_DIR": str(self.dir),
                        "KITE_BENCH_LOG": str(self.dir / "bench.log"), "KITE_BENCH_STORE_ID": self.store})
            argv = [self.target + "/Contents/MacOS/Kite", "-KiteBackground", "YES", "-KiteDataDir", str(self.dir), "-restoreSession", "NO",
                    "-agentAPIEnabled", "NO", "-KitePasswordStore", "memory"]
            for item in self.extra:
                if re.match(r"[A-Z][A-Z0-9_]*=", item):
                    key, value = item.split("=", 1)
                    env[key] = value
                else:
                    argv += item.split(" ")
        out = subprocess.run([self.options.tool, "spawn", str(self.dir / "stdout.log")] + argv, env=env, capture_output=True, text=True)
        self.pid = int(out.stdout.strip())

    def alive(self):
        try:
            os.kill(self.pid, 0)
            return True
        except OSError:
            return False

    def procs(self):
        out = subprocess.run([self.options.tool, "procs", str(self.pid)], capture_output=True, text=True).stdout
        found = {}
        for line in out.splitlines():
            fields = line.split("\t")
            pid = int(fields[0])
            # Chromium: its renderers are the web content, its other helpers (GPU, network, …) count as GPU.
            kind = ("ui" if pid == self.pid else "WebContent" if "Renderer)" in fields[-1] else "GPU" if "Chromium Helper" in fields[-1]
                    else next((k for k in ("WebContent", "GPU", "Networking") if k in fields[-1]), "other"))
            usage = rusage(pid)
            if usage:
                found[pid] = (kind, usage)
        return found

    def quit(self):
        for sig, wait in ((signal.SIGTERM, 8), (signal.SIGKILL, 3)):
            if not self.alive():
                return
            os.kill(self.pid, sig)
            end = time.time() + wait
            while self.alive() and time.time() < end:
                time.sleep(0.1)

    def needs_prime(self):
        return self.target != "plain" and not self.chromium and not (self.dir / "primed").exists()

    def prime(self, port):
        """First launch of a data folder: compiles the blocker's lists (seconds of CPU), not measured."""
        (self.dir / "bench.log").unlink(missing_ok=True)
        self.spawn(f"http://{self.host}:{port}/blank")
        end = time.time() + 290   # minutes when the machine is busy
        while time.time() < end and self.alive():
            time.sleep(0.5)
            log = self.dir / "bench.log"
            if log.exists() and "blockerReady" in log.read_text():
                (self.dir / "primed").touch()
                break
        time.sleep(6)
        self.quit()
        if not (self.dir / "primed").exists():
            sys.exit(f"{self.name}: the ad blocker's lists were not ready after 290 s")

    def run(self, server, query):
        ids = [uuid.uuid4().hex[:10] for _ in server.pages]
        urls = [f"http://{self.host}:{server.port}/r/{run}/{page}{query}" for run, page in zip(ids, server.pages)]
        server.next = dict(zip(ids, urls[1:]))
        marks, log = {}, self.dir / "bench.log"
        log.unlink(missing_ok=True)
        server.on_start = lambda run: marks.setdefault((run, "start"), (time.time(), self.procs()))
        server.on_done = lambda run: marks.setdefault((run, "done"), (time.time(), self.procs()))
        self.spawn(urls[0])
        try:
            end = time.time() + self.options.timeout
            reports = [server.wait(run, "done", end - time.time(), self.alive) for run in ids]
        finally:
            status = "" if self.alive() else " (process gone)"
            self.quit()
        if not all(reports) or any((run, "start") not in marks for run in ids):
            print(f"  {self.name}: no result{status}", file=sys.stderr)
            return None
        if not self.blocked_from_start():
            return None
        costs = [self.cost(marks[(run, "start")], marks[(run, "done")]) for run in ids]
        cost, report = costs[0], reports[0]
        if len(ids) > 1:
            cost = {key: sum(c.get(key, 0) for c in costs) for key in set().union(*costs)}
            stems = [pathlib.PurePath(page).stem for page in server.pages]
            report = {"suites": {f"{stem}.{k}": v for stem, r in zip(stems, reports) for k, v in r["suites"].items()},
                      "instructions": {stem: c.get("WebContent.instructions", 0) for stem, c in zip(stems, costs)}}
        return {"variant": self.name, "report": report, "focus": server.reports.get((ids[0], "start"), {}).get("focus"), "cost": cost, "load": os.getloadavg()[0]}

    def blocked_from_start(self):
        """A page that started without the filter lists says nothing about the ad blocker's cost."""
        if self.target == "plain" or self.chromium or "adBlocking NO" in " ".join(self.extra):
            return True
        times = dict(line.split("\t")[:2] for line in (self.dir / "bench.log").read_text().splitlines() if line.count("\t") == 1)
        if "blockerReady" in times and float(times["blockerReady"]) <= float(times.get("firstCommit", "inf")):
            return True
        print(f"  {self.name}: dropped, the page opened before the ad blocker was ready", file=sys.stderr)
        return False

    def visit(self, sites, place):
        """Each public site in its own launch, from the launch on: the CPU work of all web content processes."""
        suites, total = {}, {}
        for site in sites:
            name = urllib.parse.urlparse(site).netloc.removeprefix("www.")
            with place():
                log = self.dir / "bench.log"
                log.unlink(missing_ok=True)
                started = time.time()
                self.spawn(site)
                for second in (8, self.options.seconds):
                    time.sleep(max(0, started + second - time.time()))
                    cost = self.cost((started, {}), (time.time(), self.procs()))
                    suites[f"{name} Ginstr at {second:g} s"] = [cost.get("WebContent.instructions", 0) / 1e9]
                loaded = (self.dir / "stdout.log").read_text() + (log.read_text() if log.exists() else "")
                self.quit()
            if not self.blocked_from_start():
                return None
            if not re.search(r"^(load|firstFinish)\b", loaded, re.M):
                print(f"  {self.name}: {name} did not finish loading", file=sys.stderr)
            total = {key: total.get(key, 0) + cost.get(key, 0) for key in set(total) | set(cost)}
        return {"variant": self.name, "report": {"suites": suites}, "focus": None, "cost": total, "load": os.getloadavg()[0]}

    @staticmethod
    def cost(start, done):
        (t0, before), (t1, after) = start, done
        cost = {"seconds": t1 - t0}
        for pid, (kind, usage) in after.items():
            base = before.get(pid, (kind, dict.fromkeys(FIELDS, 0)))[1]
            for field in ("instructions", "cycles", "pinstructions", "pcycles", "runnable", "user", "system"):
                cost[f"{kind}.{field}"] = cost.get(f"{kind}.{field}", 0) + usage[field] - base[field]
            cost[f"{kind}.footprint"] = cost.get(f"{kind}.footprint", 0) + usage["footprint"]
        return cost


def median(values):
    return statistics.median(values) if values else float("nan")


def scores(benchmark, report):
    """(score, {suite: value}) of one launch."""
    if benchmark == "jetstream":
        suites = {}

        def walk(prefix, node):
            for key, value in node.items():
                if isinstance(value, dict) and "Score" in (value.get("metrics") or {}):
                    metric = value["metrics"]["Score"]
                    found = metric.get("current") if isinstance(metric, dict) else None
                    if found:
                        suites[key] = statistics.mean(found)
                if isinstance(value, dict) and value.get("tests"):
                    walk(key, value["tests"])
        walk("", report["detail"])
        values = [v for v in suites.values() if v > 0]
        return (math.exp(statistics.mean(map(math.log, values))) if values else float("nan")), suites
    if benchmark == "site":   # the inverse of the work of all sites: higher is better
        suites = {k: v[0] for k, v in report["suites"].items()}
        return 1000 / max(0.001, sum(list(suites.values())[1::2])), suites
    if benchmark == "page":   # runs per minute of the sum, like Speedometer: higher is better
        # Means: the page's clock has a resolution of 1 ms.
        suites = {k: statistics.mean(v) for k, v in report["suites"].items()}
        score = 60000 / max(0.001, sum(suites.values()))
        return score, suites | {f"{k} (M instructions)": v / 1e6 for k, v in report.get("instructions", {}).items()}
    if benchmark == "speedometer":
        return report["score"], {k: median(v) for k, v in report["suites"].items() if k not in ("Score",) and "/" not in k}
    return report["score"], {k: v[0] for k, v in report["suites"].items()}


def summary(benchmark, rows, names, reference):
    print(f"\n{'variant':16s} {'n':>3s} {'score':>7s} {'p25':>7s} {'p75':>7s} {'max':>7s} {'vs ref':>8s}   paired diff [quartiles]   "
          f"WebContent Ginstr  Gcycles  P-core%   GPU Ginstr   UI Ginstr")
    by = {name: [r for r in rows if r["variant"] == name] for name in names}
    score = {name: [scores(benchmark, r["report"])[0] for r in by[name]] for name in names}
    base = median(score.get(reference, []))
    for name in names:
        s = sorted(score[name])
        if not s:
            continue
        cost = lambda key: median([r["cost"].get(key, 0) for r in by[name]])
        pairs = [(a["round"], scores(benchmark, a["report"])[0]) for a in by[name]]
        ref = {b["round"]: scores(benchmark, b["report"])[0] for b in by.get(reference, [])}
        diffs = sorted((v / ref[k] - 1) * 100 for k, v in pairs if k in ref)
        quart = (f"{median(diffs):+5.1f} % [{diffs[len(diffs) // 4]:+.1f} {diffs[(3 * len(diffs)) // 4 if len(diffs) > 1 else 0]:+.1f}]" if diffs else "")
        print(f"{name:16s} {len(s):3d} {median(s):7.2f} {s[len(s) // 4]:7.2f} {s[min(len(s) - 1, (3 * len(s)) // 4)]:7.2f} {s[-1]:7.2f} "
              f"{(median(s) / base - 1) * 100:+7.1f}%   {quart:26s} {cost('WebContent.instructions') / 1e9:12.1f} {cost('WebContent.cycles') / 1e9:10.1f} "
              f"{100 * cost('WebContent.pcycles') / max(1, cost('WebContent.cycles')):7.0f} {cost('GPU.instructions') / 1e9:12.1f} {cost('ui.instructions') / 1e9:10.2f}")
    per = {name: [scores(benchmark, r["report"])[1] for r in by[name]] for name in names}
    keys = sorted({k for name in names for s in per[name] for k in s})
    print(f"\n{'suite (median)':44s}" + "".join(f"{n[:15]:>17s}" for n in names))
    for key in keys:
        med = {n: median([s[key] for s in per[n] if key in s]) for n in names}
        line = f"{key[:43]:44s}"
        for n in names:
            rel = "" if n == reference or not med.get(reference) else f"{(med[n] / med[reference] - 1) * 100:+6.1f}%"
            line += f"{med[n]:9.2f} {rel:7s}"
        print(line)


def score_table(files):
    """One Markdown table over several benchmarks: medians with quartiles, each build against plain, `new` against `base`."""
    print("| benchmark | variant | n | score, median [quartiles] | against plain | against base, paired [quartiles] | web content Ginstr |\n|---|---|---|---|---|---|---|")
    for file in files:
        data = json.loads(pathlib.Path(file).read_text())
        rounds = {}
        for row in data["rows"]:
            rounds.setdefault(row["variant"], {})[row["round"]] = (scores(data["benchmark"], row["report"])[0], row["cost"].get("WebContent.instructions", 0) / 1e9)
        quartiles = lambda values: statistics.quantiles(values, n=4, method="inclusive") if len(values) > 1 else [values[0]] * 3
        plain = median([v[0] for v in rounds.get("plain", {}).values()])
        for name, found in rounds.items():
            low, middle, high = quartiles([v[0] for v in found.values()])
            pairs = [(found[k][0] / rounds["base"][k][0] - 1) * 100 for k in found if k in rounds.get("base", {})] if name == "new" else []
            against = "{1:+.1f} % [{0:+.1f}, {2:+.1f}]".format(*quartiles(pairs)) if pairs else ""
            print(f"| {data['benchmark']} | {name} | {len(found)} | {middle:.2f} [{low:.2f}-{high:.2f}] | "
                  f"{'' if name == 'plain' else f'{(middle / plain - 1) * 100:+.1f} %'} | {against} | {median([v[1] for v in found.values()]):.1f} |")
        idle = sorted({row["variant"] for row in data["rows"] if row["focus"] is False})
        if idle:
            print(f"\nNot comparable: the page was not the active one in {', '.join(idle)} (a build without -KiteBenchActive?).\n")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--tool"), p.add_argument("--plain"), p.add_argument("--root")
    p.add_argument("--benchmark", default="speedometer", choices=list(PAGES))
    p.add_argument("--variant", action="append", default=[])
    p.add_argument("--reference", default=None)
    p.add_argument("--rounds", type=int, default=4)
    p.add_argument("--iterations", type=int, default=10)
    p.add_argument("--query", default="", help="extra query of the benchmark page, e.g. &suites=…")
    p.add_argument("--page", default=None, help="with --benchmark page: its path below --root, or several with commas, opened one after the other; with --benchmark site: addresses")
    p.add_argument("--seconds", type=float, default=30, help="with --benchmark site: how long each site is open")
    p.add_argument("--host", default="speed.localhost")
    p.add_argument("--timeout", type=float, default=285)
    p.add_argument("--json", default=None)
    p.add_argument("--work", default=None)
    p.add_argument("--queue", default=None, help="a command that runs its arguments when the machine has room: one launch at a time goes through it")
    p.add_argument("--report", nargs="*", help="print the summary of saved runs")
    p.add_argument("--retry", action="store_true", help="a launch without a result is repeated once")
    p.add_argument("--pause", type=float, default=0, help="seconds of rest before each launch")
    p.add_argument("--scores", nargs="*", help="one table of the saved runs of several benchmarks (bench-scores.sh)")
    o = p.parse_args()
    if o.scores:
        return score_table(o.scores)
    if o.report:
        rows = []
        for i, file in enumerate(o.report):
            data = json.loads(pathlib.Path(file).read_text())
            rows += [dict(r, round=(i, r["round"])) for r in data["rows"]]
        names = list(dict.fromkeys(r["variant"] for r in rows))
        return summary(data["benchmark"], rows, names, o.reference or names[0])
    root = pathlib.Path(o.root)
    server = Server(root, HOOKS[o.benchmark])
    server.pages = (o.page or PAGES[o.benchmark][0]).split(",")
    query = {"speedometer": f"?startAutomatically&iterationCount={o.iterations}", "jetstream": "?", "motionmark": "?", "page": "?", "site": ""}[o.benchmark] + o.query
    work = pathlib.Path(o.work or tempfile.mkdtemp(prefix="kite-webbench."))
    store = str(uuid.uuid4()).upper()
    variants = [Browser(v, o, work, store) for v in o.variant]
    names, rows = [v.name for v in variants], []
    stop = lambda *_: sys.exit(130)
    signal.signal(signal.SIGTERM, stop), signal.signal(signal.SIGINT, stop)

    @contextlib.contextmanager
    def place():
        """One place of the machine's test queue (`--queue`), for one launch; given up with this process,
        whatever ends it."""
        if not o.queue:
            yield
            return
        # A new name each time: a holder that finds the next launch's token would keep its place for ever.
        token = work / f"place-{time.monotonic_ns()}"
        token.touch()
        script = """
            held='echo held; while [ -e "$TOKEN" ] && kill -0 "$OWNER" 2>/dev/null; do sleep 0.3; done'
            eval "$QUEUE"' sh -c "$held"' 2>/dev/null & child=$!
            while [ -e "$TOKEN" ] && kill -0 "$OWNER" 2>/dev/null && kill -0 $child 2>/dev/null; do sleep 0.3; done
            pkill -P $child; kill $child 2>/dev/null; true"""
        env = dict(os.environ, TOKEN=str(token), OWNER=str(os.getpid()), QUEUE=o.queue)
        holder = subprocess.Popen(["bash", "-c", script], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, env=env, text=True, start_new_session=True)
        holder.stdout.readline()
        try:
            yield
        finally:
            token.unlink(missing_ok=True)
            holder.wait()

    try:
        for v in variants:
            if v.needs_prime():
                with place():
                    v.prime(server.port)
        for index in range(o.rounds):
            # Rotated and reversed every other round: no variant always follows the same one.
            order = variants[index % len(variants):] + variants[:index % len(variants)]
            if index % 2:
                order = order[::-1]
            for v in order:
                if o.benchmark == "site":
                    row = v.visit(o.page.split(","), place)
                else:
                    for _ in range(2 if o.retry else 1):
                        with place():
                            time.sleep(o.pause)
                            row = v.run(server, query)
                        if row:
                            break
                if not row and o.retry and index == 0:
                    sys.exit(f"{v.name}: no result twice in the first round, stopping here")
                if row:
                    row["round"] = index
                    rows.append(row)
                    cost = row["cost"]
                    print(f"round {index} {v.name:16s} {scores(o.benchmark, row['report'])[0]:7.2f}  {cost['seconds']:5.0f} s  "
                          f"{cost.get('WebContent.instructions', 0) / 1e9:7.1f} Ginstr {cost.get('WebContent.cycles', 0) / 1e9:6.1f} Gcyc  load {row['load']:.0f}"
                          f"{' focused' if row['focus'] else ''}", flush=True)
            if o.json:
                pathlib.Path(o.json).write_text(json.dumps({"benchmark": o.benchmark, "variants": o.variant, "rows": rows}))
    finally:
        for token in work.glob("place-*"):
            token.unlink(missing_ok=True)
        for v in variants:
            if getattr(v, "pid", None):
                v.quit()
        if not o.work:
            shutil.rmtree(work, ignore_errors=True)
        for folder in ("com.arturberkovics.kite", "plainweb"):   # this run's own website data store
            shutil.rmtree(pathlib.Path.home() / "Library/WebKit" / folder / "WebsiteDataStore" / store, ignore_errors=True)
    summary(o.benchmark, rows, names, o.reference or names[0])


main()
