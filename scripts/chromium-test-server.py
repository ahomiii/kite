#!/usr/bin/env python3
"""Loopback server for scripts/chromium-test.sh (Kite's Chromium preload self-test and benchmark).

    chromium-test-server.py <folder> <port> <probe port>

Serves <folder> on 127.0.0.1:<port>. Paths under /slow/ answer after 300 ms (a far server). /__hits?path=/x
returns how many times /x was requested. <probe port> accepts connections and counts them without answering:
/__conns on the main port returns that count (a preconnect shows up there).
"""
import http.server
import json
import os
import socket
import sys
import threading
import time
import urllib.parse

folder, port, probe_port = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
hits = {}
conns = [0]
lock = threading.Lock()


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=folder, **kwargs)

    def log_message(self, *args):
        pass

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/__hits":
            path = urllib.parse.parse_qs(parsed.query).get("path", [""])[0]
            with lock:
                return self.answer(str(hits.get(path, 0)))
        if parsed.path == "/__conns":
            with lock:
                return self.answer(str(conns[0]))
        with lock:
            hits[parsed.path] = hits.get(parsed.path, 0) + 1
        if parsed.path.startswith("/slow/"):
            time.sleep(0.3)
        return super().do_GET()

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def answer(self, text):
        body = text.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def probe():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", probe_port))
    server.listen(16)
    held = []
    while True:
        client, _ = server.accept()
        with lock:
            conns[0] += 1
        held.append(client)   # kept open, never answered: a preconnected socket waits for its request


threading.Thread(target=probe, daemon=True).start()
http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
