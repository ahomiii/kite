#!/usr/bin/env python3
"""Real sites, one at a time: memory and CPU of the web content process in Kite
against a plain WKWebView (scripts/bench/plainweb.swift: the same WebKit as Safari
with nothing added) and other Kite builds. Driven by scripts/bench-pages.sh.

Per site and browser, `--reps` fresh launches (cold website data each time):
load the page, wait `--settle` s after `load`, sample every process
(phys_footprint, as `footprint` and Activity Monitor's "Memory" show), then
measure CPU time and wakeups over `--idle` s of rest. Medians over repetitions;
browsers interleave per repetition so network and machine load hit all alike.
"""
import argparse
import json
import os
import plistlib
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import BENCH_STORE, Kite, Procs, alive, delta, front_app, log, process_info, stop  # noqa: E402

PLAIN_STORE_ROOT = os.path.expanduser("~/Library/WebKit/plainweb/WebsiteDataStore")


def groups(procs, rows, main_pid):
    out = dict(ui=0, content=0, content_procs=0, gpu=0, network=0, other=0)
    content_pids = []
    for pid, row in rows.items():
        kind = "ui" if pid == main_pid else procs.classify(pid, row["name"])
        out[kind] += row["footprint"]
        if kind == "content":
            out["content_procs"] += 1
            content_pids.append(pid)
    out["total"] = sum(r["footprint"] for r in rows.values())
    return out, content_pids


def kind_delta(procs, before, after, main_pid):
    """CPU ms and wakeups per process kind over the idle window."""
    out = {}
    for pid in set(before) & set(after):
        kind = "ui" if pid == main_pid else procs.classify(pid, after[pid]["name"])
        d = out.setdefault(kind, dict(cpu_ms=0.0, wakeups=0))
        d["cpu_ms"] += (after[pid]["cpu"] - before[pid]["cpu"]) / 1e6
        d["wakeups"] += (after[pid]["idlew"] + after[pid]["intw"] - before[pid]["idlew"] - before[pid]["intw"])
    return out


def vmmap_summary(pid):
    """A few vmmap -summary lines of the content process (best effort)."""
    out = subprocess.run(["vmmap", "-summary", str(pid)], capture_output=True, text=True, timeout=60).stdout
    keep = {}
    for line in out.splitlines():
        s = line.strip()
        for key in ("Physical footprint:", "Physical footprint (peak):"):
            if s.startswith(key):
                keep[key.rstrip(":")] = s[len(key):].strip()
        for region in ("MALLOC_SMALL", "MALLOC_TINY", "MALLOC_LARGE", "MALLOC_MEDIUM", "WebKit Malloc",
                       "JS JIT generated code", "IOSurface", "IOAccelerator", "CoreAnimation", "JS VM Gigacage",
                       "WebAssembly memory", "__DATA_DIRTY", "TOTAL"):
            if s.startswith(region + " ") or s.startswith(region + "\t"):
                keep.setdefault(region, " ".join(s.split()))
    return keep


class Plain:
    def __init__(self, binary, tool):
        self.label, self.binary, self.tool = "plain", binary, tool
        self.procs = Procs(tool)
        self.pid = None
        self.identity = None
        self.dir = tempfile.mkdtemp(prefix="kite-bench-plain-")

    def run(self, url, settle, idle):
        store = str(uuid.uuid4()).upper()
        logf = os.path.join(self.dir, "out.log")
        if os.path.exists(logf):
            os.remove(logf)
        start = time.time()
        out = subprocess.run([self.tool, "spawn", logf, self.binary, url, store], capture_output=True, text=True, check=True)
        self.pid = int(out.stdout.strip())
        self.identity = process_info(self.tool, self.pid)
        load_ms = None
        deadline = time.time() + 60
        while time.time() < deadline and alive(self.pid):
            if os.path.exists(logf):
                for line in open(logf):
                    if line.startswith("load "):
                        load_ms = (time.time() - start) * 1000
                if load_ms:
                    break
            time.sleep(0.2)
        result = measure(self, settle, idle, load_ms) if load_ms else dict(load_ms=None, failed=True)
        self.quit()
        shutil.rmtree(os.path.join(PLAIN_STORE_ROOT, store.lower()), ignore_errors=True)
        shutil.rmtree(os.path.join(PLAIN_STORE_ROOT, store), ignore_errors=True)
        return result

    def sample(self):
        return self.procs.sample(self.pid)

    def quit(self):
        if self.pid:
            stop(self.pid, self.tool, self.label, self.identity)
        self.pid = None


def display_asleep():
    """Pages don't paint (and timers barely run) while the display sleeps or the
    screen is locked: such samples say nothing about CPU and little about memory."""
    try:
        import ctypes
        cg = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cg.CGMainDisplayID.restype = ctypes.c_uint32
        return bool(cg.CGDisplayIsAsleep(cg.CGMainDisplayID()))
    except OSError:
        return False


def measure(browser, settle, idle, load_ms):
    time.sleep(settle)
    asleep = display_asleep()
    rows = browser.sample()
    mem, content = groups(browser.procs, rows, browser.pid)
    result = dict(load_ms=load_ms, mem=mem, display_asleep=asleep)
    if content:
        biggest = max(content, key=lambda p: rows[p]["footprint"])
        try:
            result["vmmap"] = vmmap_summary(biggest)
        except Exception as error:  # noqa: BLE001
            result["vmmap"] = {"error": str(error)}
    time.sleep(idle)
    after = browser.sample()
    result["idle"] = delta(rows, after, idle, browser.pid)
    result["idle_kinds"] = kind_delta(browser.procs, rows, after, browser.pid)
    result["display_asleep"] = result["display_asleep"] or display_asleep()
    return result


def ls_environment(kite):
    """The environment Launch Services gives the app (Info.plist LSEnvironment): a
    benchmark spawns the binary directly, so it adds it itself."""
    try:
        with open(os.path.join(kite.app, "Contents/Info.plist"), "rb") as f:
            return {k: str(v) for k, v in plistlib.load(f).get("LSEnvironment", {}).items()}
    except (OSError, plistlib.InvalidFileException):
        return {}


def run_kite(kite, url, settle, idle):
    shutil.rmtree(BENCH_STORE, ignore_errors=True)
    start = kite.launch([url], ls_environment(kite))
    load_ms = None
    if kite.wait_mark("firstFinish", 60):
        load_ms = kite.marks()["firstFinish"]
    # A page that never loaded (timeout, network) says nothing about memory: dropped.
    result = measure(kite, settle, idle, load_ms) if load_ms else dict(load_ms=None, failed=True)
    kite.quit()
    return result


def mb(v):
    return v / 1048576


def med(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tool", required=True)
    parser.add_argument("--plain", required=True, help="compiled plainweb binary")
    parser.add_argument("--kite", action="append", default=[], help="label=path/to/Kite.app[::-arg::value]")
    parser.add_argument("--sites", required=True)
    parser.add_argument("--reps", type=int, default=3)
    parser.add_argument("--settle", type=float, default=20)
    parser.add_argument("--idle", type=float, default=30)
    parser.add_argument("--json")
    args = parser.parse_args()

    kites = [Kite(*spec.split("=", 1), args.tool) for spec in args.kite]
    plain = Plain(args.plain, args.tool)
    browsers = kites + [plain]
    sites = [s for s in args.sites.replace(",", " ").split() if s]
    front = front_app()
    results = {}
    try:
        # A first launch compiles the ad-block lists into each fresh Kite profile (~13 s): do it once.
        for k in kites:
            k.launch(["about:blank"], ls_environment(k))
            k.wait_mark("blockerReady", 90)
            time.sleep(5)   # engines and generic index follow the native lists
            k.quit()
        for rep in range(args.reps):
            for site in sites:
                for b in browsers:
                    r = run_kite(b, site, args.settle, args.idle) if isinstance(b, Kite) else b.run(site, args.settle, args.idle)
                    if r.get("failed"):
                        log(f"  {b.label} #{rep} {site}: did not load within 60 s, dropped")
                        continue
                    results.setdefault(site, {}).setdefault(b.label, []).append(r)
                    m = r["mem"]
                    log(f"  {b.label} #{rep} {site}{' [display asleep]' if r['display_asleep'] else ''}: load {r['load_ms'] or 0:.0f} ms, content {mb(m['content']):.1f} MB "
                        f"in {m['content_procs']}, ui {mb(m['ui']):.1f}, gpu {mb(m['gpu']):.1f}, net {mb(m['network']):.1f}, "
                        f"total {mb(m['total']):.1f}; idle cpu {r['idle']['cpu_ms']:.0f} ms, wakeups {r['idle']['wakeups']} "
                        f"{json.dumps(r['idle_kinds'])}")
                    if front_app() != front:
                        log(f"  !! frontmost app changed: {front} -> {front_app()}")
                    time.sleep(1)
    finally:
        for b in browsers:
            b.quit()
        for k in kites:
            k.cleanup()
        shutil.rmtree(plain.dir, ignore_errors=True)
        shutil.rmtree(BENCH_STORE, ignore_errors=True)
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)

    labels = [b.label for b in browsers]
    print("\n### Web content process (MB, phys_footprint, median of %d)\n" % args.reps)
    print("| Site | " + " | ".join(labels) + " |")
    print("|---|" + "---|" * len(labels))
    for site in sites:
        cells = []
        for label in labels:
            rs = results.get(site, {}).get(label, [])
            cells.append(f"{mb(med([r['mem']['content'] for r in rs]) or 0):.0f}")
        print(f"| {site} | " + " | ".join(cells) + " |")
    for title, key in (("UI process (MB)", "ui"), ("All processes (MB)", "total"), ("GPU (MB)", "gpu")):
        print(f"\n### {title}\n")
        print("| Site | " + " | ".join(labels) + " |")
        print("|---|" + "---|" * len(labels))
        for site in sites:
            cells = [f"{mb(med([r['mem'][key] for r in results.get(site, {}).get(l, [])]) or 0):.0f}" for l in labels]
            print(f"| {site} | " + " | ".join(cells) + " |")
    print(f"\n### Idle after load, {args.idle:.0f} s: CPU ms / wakeups (all processes; web content in brackets; display awake only)\n")
    print("| Site | " + " | ".join(labels) + " |")
    print("|---|" + "---|" * len(labels))
    for site in sites:
        cells = []
        for l in labels:
            rs = [r for r in results.get(site, {}).get(l, []) if not r.get("display_asleep")]
            cpu = med([r["idle"]["cpu_ms"] for r in rs]) or 0
            wk = med([r["idle"]["wakeups"] for r in rs]) or 0
            ccpu = med([r["idle_kinds"].get("content", {}).get("cpu_ms", 0) for r in rs]) or 0
            cwk = med([r["idle_kinds"].get("content", {}).get("wakeups", 0) for r in rs]) or 0
            cells.append(f"{cpu:.0f} / {wk:.0f} ({ccpu:.0f} / {cwk:.0f})")
        print(f"| {site} | " + " | ".join(cells) + " |")


if __name__ == "__main__":
    main()
