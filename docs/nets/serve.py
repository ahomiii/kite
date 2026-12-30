#!/usr/bin/env python3
"""Shows docs/nets/index.html with this Mac's own trained nets: python3 docs/nets/serve.py

Pass --history to also use search terms and site names from this Mac in the local demo.
"""
import argparse
import json
import os
import sqlite3
import struct
import time
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("port", type=int, nargs="?", default=4174)
parser.add_argument("--history", action="store_true")
args = parser.parse_args()
PORT = args.port
PAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")
PREDICT = os.path.expanduser("~/Library/Application Support/Kite/Predict")
FILES = {"/": (PAGE, "text/html; charset=utf-8")}
for name in ("search", "pointer", "links", "nextsite"):
    FILES[f"/{name}.net"] = (os.path.join(PREDICT, f"{name}.net"), "application/octet-stream")


def vocabulary(hosts):
    # Match the saved classes locally using PredictHash.key(.host, ...). Neither the
    # salt nor the vocabulary's host keys go to the page.
    try:
        folder = Path(PREDICT)
        salt = (folder / "salt").read_bytes()
        raw = (folder / "nextsite.vocab").read_bytes()
    except OSError:
        return None
    if len(salt) != 8 or len(raw) != 396 or raw[:8] != b"KTVD0\0\0\0":
        return None
    checksum = 0x811C9DC5
    for byte in raw[:-4]:
        checksum = ((checksum ^ byte) * 0x01000193) & 0xFFFFFFFF
    if checksum != int.from_bytes(raw[-4:], "little"):
        return None

    mask = (1 << 64) - 1
    def host_key(host):
        value = 0xCBF29CE484222325
        for byte in salt + bytes([16]) + host.encode():
            value = ((value ^ byte) * 0x100000001B3) & mask
        value = ((value ^ (value >> 30)) * 0xBF58476D1CE4E5B9) & mask
        value = ((value ^ (value >> 27)) * 0x94D049BB133111EB) & mask
        return (value ^ (value >> 31)) or 1

    names = {host_key(host): host for host in hosts}
    keys = struct.unpack_from("<48Q", raw, 8)
    check = 0xCBF29CE484222325
    for key in keys:
        check = ((check ^ key) * 0x100000001B3) & mask
    return {"check": (check ^ (check >> 32)) & 0xFFFFF, "names": [names.get(key) for key in keys]}


def history():
    # Visit data stays on this machine. Never return paths, raw URLs, titles, or timestamps.
    database = Path(PREDICT).parent / "History.sqlite"
    engines = {"google.com", "google.at", "google.hu", "google.de", "google.co.uk",
               "bing.com", "duckduckgo.com", "search.brave.com", "kagi.com", "startpage.com"}
    terms, sites, hosts = {}, {}, set()
    now = time.time()
    db = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=1)
    try:
        for url, count, last in db.execute("SELECT url, count, last FROM visits ORDER BY last DESC LIMIT 20000"):
            try:
                parsed = urlsplit(url)
                host = (parsed.hostname or "").removeprefix("www.")
            except ValueError:
                continue
            if parsed.scheme not in ("http", "https") or "." not in host or host.endswith(".local"):
                continue
            hosts.add(host)
            hours = max(0, round((now - last) / 3600))
            if host in engines:
                query = parse_qs(parsed.query)
                text = (query.get("q") or query.get("query") or [""])[0].strip()
                if not text or len(text) > 240 or "://" in text:
                    continue
                dest = terms
            else:
                if host.replace(".", "").isnumeric():
                    continue
                text, dest = host, sites
            row = dest.setdefault(text.casefold(), {"text": text, "visits": 0, "hoursAgo": hours})
            row["visits"] += count
    finally:
        db.close()
    return json.dumps({"terms": list(terms.values()), "sites": list(sites.values()),
                       "vocabulary": vocabulary(hosts)}).encode()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        # A website whose name was pointed at 127.0.0.1 sends its own Host: refused.
        if self.headers.get("Host") not in (f"localhost:{PORT}", f"127.0.0.1:{PORT}"):
            return self.send_error(403)
        path, kind = FILES.get(self.path.split("?")[0], (None, None))
        if self.path == "/history" and args.history:
            # A custom header forces other origins to preflight. No CORS or OPTIONS handler.
            if self.headers.get("X-Kite-Demo") != "history" or self.headers.get("Sec-Fetch-Site", "same-origin") != "same-origin":
                return self.send_error(403)
            try:
                return self.respond(history(), "application/json", time.time())
            except (OSError, sqlite3.Error):
                return self.send_error(503)
        if path is None:
            return self.send_error(404)
        try:
            with open(path, "rb") as file:
                body, changed = file.read(), os.fstat(file.fileno()).st_mtime
        except OSError:
            return self.send_error(404)
        self.respond(body, kind, changed)

    def respond(self, body, kind, changed):
        self.send_response(200)
        self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Last-Modified", formatdate(changed, usegmt=True))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


print(f"http://localhost:{PORT}")
try:
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
except KeyboardInterrupt:
    pass
