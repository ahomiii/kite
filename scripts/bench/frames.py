#!/usr/bin/env python3
"""What each of Kite's page scripts costs a web content process (scripts/bench-frames.sh).

Takes the scripts a Kite tab had (a bench build's KITE_BENCH_DUMP_SCRIPTS file), puts them
into a bare WKWebView one by one, all together and not at all (bench/frameprobe.swift), on
local pages, interleaved, and prints medians of the added instructions, CPU and memory.
"""
import argparse
import http.server
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import threading

NAMES = [
    ("pwd", r"__kitePw\b.*kitePasswords|messageHandlers\.kitePasswords"), ("autofill", r"kiteAutofill"),
    ("fullscreen", r"__kiteVideoFEnabled"), ("linknet", r"__kiteLinkNet\b"), ("linkpreload", r"__kitePreload\b"),
    ("storage", r"kiteStorage|localStorage"), ("sniffer", r"drmDetected"), ("video", r"kiteVideoReady"), ("safari", r"pushNotification"),
    ("generic", r"blockerKitGeneric|pendingParents"), ("bootstrap", r"blockerKitFrame"), ("plan", r"blockerkit:navigation"),
    ("embed", r"blockerkit:embed"), ("gpc", r"globalPrivacyControl"),
]


def name_of(source):
    for name, pattern in NAMES:
        if re.search(pattern, source, re.S):
            return name
    return "?"


def handlers(dump):
    """A handler for every messageHandlers.<name> the scripts mention, in the world that mentions it."""
    found = {}
    for s in dump["scripts"]:
        for name in re.findall(r"messageHandlers\s*\??\.\s*(\w+)", s["source"]):
            # Generic hiding's first answer to a frame is the real one, later ones bring nothing new.
            found[(name, s["world"])] = dump.get("generic", "") if "eneric" in name else None
    return [dict(name=n, world=w, reply=r) for (n, w), r in sorted(found.items())]


LOREM = "Kite keeps the interface in AppKit and leaves the web to WebKit. This is text to shape, wrap and paint. "


def page(kind, port):
    head = f"<!doctype html><meta charset=utf-8><title>{kind}</title><style>.c{{display:inline-block;margin:4px;padding:4px}}</style>"
    if kind == "blank":
        return "<!doctype html><title>blank</title><p>blank"
    if kind == "trivial":
        return head + f"<h1>Trivial</h1><p>{LOREM * 3}</p><a href=/other.html>link</a>"
    if kind == "inner":
        return head + "<p id=ad>frame</p><a href=/x>x</a><script>window.n = 1</script>"
    if kind == "frames":
        # Half of another origin (as ad frames are), half of the page's own.
        return head + "".join(
            f"<iframe width=200 height=90 src='http://{'localhost' if i % 2 else '127.0.0.1'}:{port}/inner.html?{i}'></iframe>" for i in range(30))
    if kind == "frames200":
        return head + "".join(
            f"<iframe width=120 height=40 src='http://{'localhost' if i % 2 else '127.0.0.1'}:{port}/inner.html?{i}'></iframe>" for i in range(200))
    if kind == "heavy":
        rows = "".join(
            f"<div class='c row-{i % 40} k{i}' id=r{i}><a href='/p/{i}'>Item {i}</a><span class=label>{LOREM[:40]}</span><button class='b{i % 7}'>Go</button></div>"
            for i in range(1500))
        # Typing, clicking and DOM churn as a web app does them, timed inside the page.
        probe = """<script>
        window.__probe = async () => {
          const out = {}, list = document.getElementById('list'), input = document.getElementById('in');
          const frame = () => new Promise(r => { document.body.offsetHeight; setTimeout(r, 0); });
          let t = performance.now();
          for (let i = 0; i < 300; i++) {
            input.dispatchEvent(new KeyboardEvent('keydown', { key: 'a', bubbles: true, composed: true }));
            input.value += 'a';
            input.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: 'a' }));
            input.dispatchEvent(new KeyboardEvent('keyup', { key: 'a', bubbles: true, composed: true }));
          }
          out.type_ms = performance.now() - t; input.value = '';
          t = performance.now();
          for (let i = 0; i < 300; i++) for (const e of ['pointermove', 'mousemove'])
            document.body.dispatchEvent(new MouseEvent(e, { clientX: i, clientY: i, bubbles: true }));
          out.move_ms = performance.now() - t;
          t = performance.now();
          for (let i = 0; i < 300; i++) list.children[i].querySelector('button').click();
          out.click_ms = performance.now() - t;
          t = performance.now();
          for (let r = 0; r < 20; r++) {
            const box = document.createElement('div');
            list.appendChild(box);
            for (let i = 0; i < 100; i++) { const d = document.createElement('div'); d.className = 'todo t' + i; d.innerHTML = '<label>x</label><input type=checkbox>'; box.appendChild(d); }
            await frame();
            box.remove();
          }
          out.churn_ms = performance.now() - t;
          t = performance.now();
          for (let i = 0; i < 60; i++) { scrollTo(0, i * 120); await frame(); }
          out.scroll_ms = performance.now() - t; scrollTo(0, 0);
          return out;
        };</script>"""
        return head + "<input id=in><div id=list>" + rows + "</div>" + probe
    return "<!doctype html>404"


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = page(self.path.split("?")[0].strip("/").removesuffix(".html"), self.server.server_port).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--probe", required=True)
    parser.add_argument("--dump", action="append", required=True, help="label=dump.json (the first one is also measured script by script with --each)")
    parser.add_argument("--pages", default="trivial,heavy,frames")
    parser.add_argument("--reps", type=int, default=5)
    parser.add_argument("--idle", type=float, default=0)
    parser.add_argument("--each", action="store_true", help="every script alone, as well")
    parser.add_argument("--without", action="store_true", help="all but one, for every script, as well")
    parser.add_argument("--json")
    args = parser.parse_args()

    variants = [dict(name="plain", scripts=[], styles=[], handlers=[])]
    for spec in args.dump:
        label, path = spec.split("=", 1)
        dump = json.load(open(path))
        for s in dump["scripts"]:
            s["name"] = s.get("name") or name_of(s["source"])
        every = handlers(dump)
        variants.append(dict(name=label, scripts=dump["scripts"], styles=dump.get("styles", []), handlers=every))
        print(f"\n### Scripts of `{label}`\n\n| Script | Bytes | World | Time | Frames |\n|---|---:|---|---|---|")
        for s in dump["scripts"]:
            print(f"| {s['name']} | {len(s['source'].encode())} | {s['world']} | {'start' if s['time'] == 0 else 'end'} | {'main' if s['main'] else 'all'} |")
        if label == args.dump[0].split("=", 1)[0]:
            for s in dump["scripts"]:
                if args.each:
                    variants.append(dict(name="+" + s["name"], scripts=[s], styles=[], handlers=every))
                if args.without:
                    variants.append(dict(name="-" + s["name"], scripts=[x for x in dump["scripts"] if x is not s], styles=dump.get("styles", []), handlers=every))

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    out = {}
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(variants, f)
        f.flush()
        for kind in args.pages.split(","):
            run = subprocess.run([args.probe, f.name, f"http://127.0.0.1:{server.server_port}/{kind}.html", str(args.reps), str(args.idle)],
                                 capture_output=True, text=True, timeout=1800)
            rows = [json.loads(line) for line in run.stdout.splitlines() if line.startswith("{")]
            if not rows:
                sys.exit(run.stderr)
            out[kind] = rows
            by = {}
            for r in rows:
                by.setdefault(r["variant"], []).append(r)

            def values(name, key):
                return [r["probe"][key[1]] if isinstance(key, tuple) else r[key] for r in by[name] if (not isinstance(key, tuple) or "probe" in r) and (isinstance(key, tuple) or key in r)]

            def med(name, key):
                return statistics.median(values(name, key) or [float("nan")])

            def spread(name, key):
                v = values(name, key)
                return f" {min(v):.2f}..{max(v):.2f}" if len(v) > 1 else ""
            keys = [("cold M instr", "cold_mi"), ("warm M instr", "warm_mi"), ("warm CPU ms", "warm_cpu"), ("MB after load", "cold_mb"), ("MB after GC", "gc_mb")]
            if args.idle:
                keys += [("idle CPU ms", "idle_cpu"), ("idle wakeups", "idle_wakeups")]
            if any("probe" in r for r in rows):
                keys += [("interaction M instr", "probe_mi")] + [(k, ("probe", k)) for k in ("type_ms", "move_ms", "click_ms", "churn_ms", "scroll_ms")]
            print(f"\n### {kind} (median of {args.reps}; in brackets: over plain; then lowest..highest)\n")
            print("| Variant | " + " | ".join(k for k, _ in keys) + " |\n|---|" + "---:|" * len(keys))
            for name in by:
                cells = []
                for _, key in keys:
                    v, p = med(name, key), med("plain", key)
                    cells.append(f"{v:.2f}" + ("" if name == "plain" else f" ({v - p:+.2f})") + spread(name, key))
                print(f"| {name} | " + " | ".join(cells) + " |")
            sys.stdout.flush()
    if args.json:
        json.dump(out, open(args.json, "w"), indent=1)


if __name__ == "__main__":
    main()
