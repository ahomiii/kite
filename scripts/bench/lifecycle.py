#!/usr/bin/env python3
"""Who owns every WebKit process of a Kite with tabs the user looked at, and what each one
holds over time (BenchScenario "lifecycle", App/BenchLifecycle.swift). Driven by
scripts/bench-lifecycle.sh. One launch per run and build, never longer than 5 minutes.

`{name}` in a step's URL is the base of a page served here on a site of its own: {heavy}/1 (40,000
elements, ~60 MB of live objects, garbage and compiled code), {timer}/1 and {worker}/1 (the same small
page allocating 2 MB twice a second, from a timer / in a worker), {animated}/1, {sw}/1 (a service worker).
"""
import argparse
import http.server
import json
import os
import re
import shutil
import statistics
import sys
import threading
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import BENCH_STORE, Kite, log  # noqa: E402
from pages import ls_environment  # noqa: E402

LIMIT = 290   # seconds a test Kite may live
# Website data of its own: memory runs overlap other benchmarks, which delete the shared store.
STORE_ID = str(uuid.uuid4())
STORE = os.path.join(os.path.dirname(BENCH_STORE), STORE_ID)


GROW = "const kept=[];setInterval(()=>{const a=new Float64Array(262144);a.fill(Math.random());kept.push(a)},500);"
SCRIPTS = dict(
    heavy="""const f=document.createDocumentFragment();for(let i=0;i<20000;i++){const d=document.createElement('div');d.className='c'+i%50;
d.innerHTML='<span>Row '+i+' with some text</span>';f.appendChild(d)}document.body.appendChild(f);
window.live=[];for(let i=0;i<600000;i++)live.push({i,s:'v'+i,a:[i,i+1]});
function work(n){let g=[];for(let i=0;i<n;i++)g.push({x:Math.sqrt(i),y:[i]});return g.length}for(let i=0;i<40;i++)work(100000);""",
    timer=GROW,
    worker="new Worker(URL.createObjectURL(new Blob([" + json.dumps(GROW) + "])));",
    animated="""const c=document.createElement('canvas');c.width=1200;c.height=700;document.body.appendChild(c);const g=c.getContext('2d');
(function draw(t){for(let i=0;i<300;i++){g.fillStyle='hsl('+(t/10+i)%360+' 70% 60%)';g.fillRect((i*37+t/5)%1200,(i*13)%700,30,30)}requestAnimationFrame(draw)})(0);""",
    # The growing page in shapes that might keep WebKit from suspending it.
    hanging=GROW + "new Image().src='/hang';",
    stream=GROW + "new EventSource('/stream').onmessage=()=>{};",
    audio=GROW + "const ac=new AudioContext();const o=ac.createOscillator();const z=ac.createGain();z.gain.value=0;o.connect(z).connect(ac.destination);o.start();",
    video=GROW + """const k=document.createElement('canvas');k.width=k.height=64;const kx=k.getContext('2d');setInterval(()=>kx.fillRect(Math.random()*60,9,9,9),40);
const v=document.createElement('video');v.muted=true;v.srcObject=k.captureStream(25);document.body.appendChild(v);v.play();""",
    lock=GROW + "navigator.locks.request('x',()=>new Promise(()=>{}));",
    worked=GROW + "navigator.serviceWorker.register('/sw.js');",
    hop="addEventListener('load',()=>setTimeout(()=>{location.href=location.href.replace('hop','plain9')},300));",
    sw="navigator.serviceWorker.register('/sw.js');")


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        site = self.headers.get("Host", "").split(".")[0]
        if self.path == "/hang":
            time.sleep(600)
            return
        if self.path == "/stream":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            try:
                while True:
                    self.wfile.write(b"data: x\n\n")
                    time.sleep(1)
            except OSError:
                return
        if self.path == "/sw.js":
            kind, body = "text/javascript", "addEventListener('fetch',e=>e.respondWith(fetch(e.request)));addEventListener('activate',e=>e.waitUntil(clients.claim()))"
        else:
            kind, body = "text/html", f"<!doctype html><meta charset=utf-8><title>{site}</title><body><h1>{site}</h1><script>{SCRIPTS.get(site.rstrip('0123456789'), '')}</script>"
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def run(kite, steps, keep_store, predict):
    if not keep_store:
        shutil.rmtree(STORE, ignore_errors=True)
    env = ls_environment(kite)
    env.update(KITE_BENCH_SCENARIO="lifecycle", KITE_BENCH_STEPS=steps)
    if predict:
        env["KITE_BENCH_PREDICT"] = "1"
    started = time.time()
    kite.launch(["about:blank"], env)
    kite.wait_window()
    done = kite.wait_mark("scenarioDone", LIMIT - (time.time() - started))
    if "blockerReady" not in kite.marks():
        raise SystemExit(f"{kite.label}: did not start")
    results = kite.results()
    kite.quit()
    if not done:
        log(f"  {kite.label}: stopped after {LIMIT} s, the steps did not finish")
    return results


def show(results):
    labels = []
    for r in results:
        if r["metric"] == "process" and r["label"] not in labels:
            labels.append(r["label"])
    roles, cells = {}, {}
    for r in results:
        if r["metric"] != "process":
            continue
        key = (r["kind"], r["pid"])
        roles.setdefault(key, []).append(r["role"])
        mark = {0: "", 1: "b", 2: "s"}.get(r.get("state", 0), "")
        cells[key, r["label"]] = f"{r['mb']:.0f}{mark}"
    at = {r["label"]: r["at"] for r in results if r["metric"] == "process"}
    log("    " + "pid".ljust(8) + "".join(f"{l}@{at[l]:.0f}".rjust(15) for l in labels) + "  role, first → last")
    for key in sorted(roles, key=lambda k: (k[0] != "content", k[1])):
        names = roles[key]
        name = names[0] if names[0] == names[-1] else f"{names[0]} → {names[-1]}"
        log("    " + str(key[1]).ljust(8) + "".join(cells.get((key, l), "·").rjust(15) for l in labels) + f"  {name}")
    for a, b in zip(labels, labels[1:]):   # CPU time between two snapshots, processes alive at both
        first = {r["pid"]: r for r in results if r["metric"] == "process" and r["label"] == a}
        busy = {r["pid"]: (r["cpu"] - first[r["pid"]]["cpu"], r["kind"]) for r in results
                if r["metric"] == "process" and r["label"] == b and r["pid"] in first}
        seconds = at[b] - at[a]
        if seconds >= 5:
            log(f"    CPU {a} → {b} ({seconds:.0f} s): " + ", ".join(f"{pid} {kind} {ms:.0f} ms" for pid, (ms, kind) in
                                                                      sorted(busy.items(), key=lambda i: -i[1][0]) if ms >= 5))
    for kind in ("content", "total"):
        row = [sum(r["mb"] for r in results if r["metric"] == "process" and r["label"] == l and (kind == "total" or r["kind"] == kind))
               for l in labels]
        log("    " + kind.ljust(8) + "".join(f"{v:.0f}".rjust(15) for v in row))
    for r in results:
        if r["metric"] == "switchBack":
            log(f"    {r['label']} {r['url']}: switch {r['switchMs']:.1f}, presented {r['presentedMs']:.0f}, two frames {r['twoFramesMs']:.0f} ms")
        elif r["metric"] == "closed":
            log(f"    {r['how']} {r['host']}: process gone after {r['exitMs']:.0f} ms")
        elif r["metric"] == "click":
            log(f"    click: {'took the preloaded page over' if r['adopted'] else 'NOT adopted'}")
        elif r["metric"] == "page" and r["label"] in (labels[0], labels[-1]):
            log(f"    {r['label']} {r['host']}: {r['title'][:40]!r} {'loading ' if r['loading'] else 'loaded '}{r['progress']:.2f}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tool", required=True)
    parser.add_argument("--kite", action="append", default=[], help="label=path/to/Kite.app[::-arg::value]")
    parser.add_argument("--steps", required=True)
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--keep-store", action="store_true", help="website data of earlier runs stays (registered service workers)")
    parser.add_argument("--predict", action="store_true", help="preloading on")
    parser.add_argument("--json")
    args = parser.parse_args()
    os.environ["KITE_BENCH_STORE_ID"] = STORE_ID
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    args.steps = re.sub(r"\{(\w+)\}", lambda m: f"http://{m[1]}.localhost:{server.server_port}", args.steps)
    kites = [Kite(*spec.split("=", 1), args.tool) for spec in args.kite]
    results = {k.label: [] for k in kites}
    try:
        for k in kites:   # compiles the ad-block lists once per fresh profile
            k.launch(["about:blank"], ls_environment(k))
            if not k.wait_mark("blockerReady", 120):   # never launch a build again that dies at launch
                raise SystemExit(f"{k.label}: did not start")
            time.sleep(4)
            k.quit()
        for n in range(args.runs):
            for k in kites if n % 2 == 0 else list(reversed(kites)):
                r = run(k, args.steps, args.keep_store, args.predict)
                results[k.label].append(r)
                log(f"  {k.label} #{n}")
                show(r)
    finally:
        for k in kites:
            k.quit()
            k.cleanup()
        shutil.rmtree(STORE, ignore_errors=True)
    if args.json:
        with open(args.json, "w") as f:
            json.dump(dict(steps=args.steps, results=results), f, indent=1)
    print("\n| Build | Label | n | Presented ms | Two frames ms |\n|---|---|---|---|---|")
    for k in kites:
        rows = [r for run_ in results[k.label] for r in run_ if r["metric"] == "switchBack"]
        for label in dict.fromkeys(r["label"] for r in rows):
            def stat(key):
                values = sorted(r[key] for r in rows if r["label"] == label and r[key] >= 0)
                return f"{statistics.median(values):.0f} ({values[0]:.0f}–{values[-1]:.0f})" if values else "–"
            print(f"| {k.label} | {label} | {sum(r['label'] == label for r in rows)} | {stat('presentedMs')} | {stat('twoFramesMs')} |")


if __name__ == "__main__":
    main()
