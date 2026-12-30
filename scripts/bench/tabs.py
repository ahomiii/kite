#!/usr/bin/env python3
"""Real sites, many tabs at once: memory of every Kite process with N real pages open,
A/B between Kite builds, interleaved. Driven by scripts/bench-tabs.sh.

Per run and build: one launch with all sites as tabs of one window (the first one
selected, the others loaded in the background as a user opening them would), cold
website data. Samples phys_footprint of the app and every helper process `--settle` s
after the ad blocker is ready (pages loaded), then again `--later` s after that
(WebKit's and Kite's delayed cleanups of hidden pages), then after a simulated
memory-pressure warning (SIGUSR2, Kite's handler) if `--pressure`. Builds alternate
order every run, so network and machine load hit all alike. Medians and spread.
"""
import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import BENCH_STORE, Kite, front_app, log  # noqa: E402
from pages import display_asleep, ls_environment  # noqa: E402


def mb(v):
    return v / 1048576


def snapshot(kite):
    rows = kite.sample()
    out = dict(ui=0, content=0, gpu=0, network=0, other=0, content_each=[], others={})
    for pid, row in rows.items():
        kind = "ui" if pid == kite.pid else kite.procs.classify(pid, row["name"])
        out[kind] += row["footprint"]
        if kind == "content":
            out["content_each"].append(row["footprint"])
        if kind == "other":
            out["others"][row["name"]] = out["others"].get(row["name"], 0) + row["footprint"]
    out["content_each"].sort(reverse=True)
    out["content_procs"] = len(out["content_each"])
    out["total"] = sum(r["footprint"] for r in rows.values())
    out["display_asleep"] = display_asleep()
    return out


def vmmap_regions(pid, top=8):
    """The biggest regions by dirty+swapped size (vmmap -summary), best effort."""
    try:
        out = subprocess.run(["vmmap", "-summary", str(pid)], capture_output=True, text=True, timeout=60).stdout
    except subprocess.TimeoutExpired:
        return {}
    units = dict(K=1 / 1024, M=1, G=1024)
    def size(v):
        v = v.strip()
        return float(v[:-1]) * units.get(v[-1], 0) if v and v[-1] in units else 0.0
    regions, started = [], False
    for line in out.splitlines():
        if line.startswith("REGION TYPE"):
            started = True
            continue
        if not started or not line.strip() or line.startswith("=") or line.startswith("TOTAL"):
            if line.startswith("TOTAL"):
                break
            continue
        # name, VIRTUAL, RESIDENT, DIRTY, SWAPPED, ... (columns are right-aligned sizes)
        parts = line.split()
        sizes = [p for p in parts if p[-1:] in "KMG" and p[:-1].replace(".", "").isdigit()]
        if len(sizes) < 4:
            continue
        name = line[:line.find(sizes[0])].strip()
        regions.append((name, round(size(sizes[2]) + size(sizes[3]), 1)))
    regions.sort(key=lambda r: -r[1])
    return dict(regions[:top])


def run(kite, sites, settle, later, pressure, vmmap=False, switch=False):
    shutil.rmtree(BENCH_STORE, ignore_errors=True)   # cold: no cache, no cookies
    env = ls_environment(kite)
    if switch:   # BenchScenario "switch": back to each tab once `settle + later` + 5 s have passed
        env.update(KITE_BENCH_SCENARIO="switch", KITE_BENCH_SWITCH_AFTER=str(settle + later + 5))
    kite.launch(sites, env)
    kite.wait_window()
    kite.wait_mark("blockerReady", 120)
    time.sleep(settle)
    result = dict(loaded=snapshot(kite))
    if later:
        time.sleep(later)
        result["later"] = snapshot(kite)
    def diagnose(phase):
        rows = kite.sample()
        result["vmmap_" + phase] = {f"{pid} {'ui' if pid == kite.pid else kite.procs.classify(pid, row['name'])} "
                                    f"{mb(row['footprint']):.0f}MB": vmmap_regions(pid)
                                    for pid, row in sorted(rows.items(), key=lambda r: -r[1]["footprint"])[:8]}
        for key, regions in result["vmmap_" + phase].items():
            log(f"    vmmap {phase} {key}: " + ", ".join(f"{n} {v:.0f}" for n, v in regions.items()))
    if vmmap:
        diagnose("later")
    if switch:
        kite.wait_mark("scenarioDone", 120)
        result["switch"] = [r for r in kite.results() if r.get("metric") == "switchBack"]
        for r in result["switch"]:
            log(f"    switch back to {r['url']}: switch {r['switchMs']:.1f} ms, presented {r['presentedMs']:.0f} ms, "
                f"two frames {r['twoFramesMs']:.0f} ms")
    if pressure:
        os.kill(kite.pid, 31)   # SIGUSR2: Kite's memory-pressure-warning handler
        time.sleep(15)
        result["pressure"] = snapshot(kite)
        if vmmap:
            diagnose("pressure")
    kite.quit()
    return result


def fmt_row(label, phase, rs):
    def stat(key):
        vals = [mb(r[phase][key]) for r in rs if phase in r]
        if not vals:
            return "–"
        return f"{statistics.median(vals):.0f} ({min(vals):.0f}–{max(vals):.0f})"
    return (f"| {label} | {phase} | {len(rs)} | {stat('total')} | {stat('content')} | {stat('ui')} | {stat('gpu')} | "
            f"{stat('network')} | {stat('other')} |")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tool", required=True)
    parser.add_argument("--kite", action="append", default=[], help="label=path/to/Kite.app[::-arg::value]")
    parser.add_argument("--sites", required=True)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--settle", type=float, default=45)
    parser.add_argument("--later", type=float, default=150)
    parser.add_argument("--pressure", action="store_true")
    parser.add_argument("--vmmap", action="store_true", help="vmmap -summary of the biggest processes (diagnosis)")
    parser.add_argument("--switch", action="store_true", help="then switch back to every tab, timed (BenchScenario)")
    parser.add_argument("--json")
    args = parser.parse_args()

    kites = [Kite(*spec.split("=", 1), args.tool) for spec in args.kite]
    sites = [s for s in args.sites.replace(",", " ").split() if s]
    front = front_app()
    results = {k.label: [] for k in kites}
    try:
        # A first launch compiles the ad-block lists into each fresh profile: do it once.
        for k in kites:
            k.launch(["about:blank"], ls_environment(k))
            k.wait_mark("blockerReady", 120)
            time.sleep(5)
            k.quit()
        for n in range(args.runs):
            order = kites if n % 2 == 0 else list(reversed(kites))
            for k in order:
                r = run(k, sites, args.settle, args.later, args.pressure, args.vmmap, args.switch)
                results[k.label].append(r)
                for phase in ("loaded", "later", "pressure"):
                    if phase not in r:
                        continue
                    s = r[phase]
                    log(f"  {k.label} #{n} {phase}{' [display asleep]' if s['display_asleep'] else ''}: total {mb(s['total']):.0f} MB, "
                        f"content {mb(s['content']):.0f} in {s['content_procs']} "
                        f"[{', '.join(f'{mb(c):.0f}' for c in s['content_each'])}], ui {mb(s['ui']):.1f}, "
                        f"gpu {mb(s['gpu']):.0f}, net {mb(s['network']):.0f}, other {mb(s['other']):.0f}")
                if front_app() != front:
                    log(f"  !! frontmost app changed: {front} -> {front_app()}")
                time.sleep(2)
    finally:
        for k in kites:
            k.quit()
            k.cleanup()
        shutil.rmtree(BENCH_STORE, ignore_errors=True)
    if args.json:
        with open(args.json, "w") as f:
            json.dump(dict(sites=sites, results=results), f, indent=1)
    print(f"\n### {len(sites)} real tabs, MB phys_footprint, median (min–max)\n")
    print("| Build | Phase | n | Total | Web content | UI | GPU | Networking | Other |")
    print("|---|---|---|---|---|---|---|---|---|")
    for k in kites:
        for phase in ("loaded", "later", "pressure"):
            if any(phase in r for r in results[k.label]):
                print(fmt_row(k.label, phase, results[k.label]))
    if args.switch:
        print("\n### Switch back to a background tab (ms, median (min–max) over all tabs and runs)\n")
        print("| Build | n | Switch (main thread) | Presented | Two frames |")
        print("|---|---|---|---|---|")
        for k in kites:
            rows = [s for r in results[k.label] for s in r.get("switch", [])]
            def stat(key):
                vals = [s[key] for s in rows if s[key] >= 0]
                return f"{statistics.median(vals):.0f} ({min(vals):.0f}–{max(vals):.0f})" if vals else "–"
            print(f"| {k.label} | {len(rows)} | {stat('switchMs')} | {stat('presentedMs')} | {stat('twoFramesMs')} |")


if __name__ == "__main__":
    main()
