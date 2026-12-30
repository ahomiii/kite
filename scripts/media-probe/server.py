#!/usr/bin/env python3
"""Tiny loopback server for the media capability probe.

Serves Tests/MediaProbe/ and stores each POSTed report as <out>/<who>.json.
http://127.0.0.1 is a secure context, so EME and friends are available.
Usage: server.py <port> <out dir>
"""
import http.server
import json
import os
import re
import sys
import urllib.parse

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Tests", "MediaProbe")
PORT = int(sys.argv[1])
OUT = sys.argv[2]


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)

    def log_message(self, *args):
        pass

    def do_POST(self):
        query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        who = re.sub(r"[^a-z0-9_-]", "", (query.get("who") or ["unknown"])[0].lower()) or "unknown"
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        try:
            data = json.loads(body)
        except ValueError:
            self.send_response(400)
            self.end_headers()
            return
        with open(os.path.join(OUT, who + ".json"), "w") as f:
            json.dump(data, f, indent=1, sort_keys=True)
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
