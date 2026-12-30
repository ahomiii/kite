#!/bin/bash
# WebKit's `redirect` and `modify-headers` content-rule actions in an app's WKWebView, without and
# with -[WKWebpagePreferences _setActiveContentRuleListActionPatterns:] (SPI). Offline (loopback only),
# no window. Prints what the page and the server saw in each case.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="$(mktemp -d)"; PORT="${1:-18770}"
swiftc -O "$HERE/test.swift" -o "$OUT/redirtest" 2>/dev/null
python3 -I "$HERE/server.py" "$PORT" "$OUT/server.log" & SERVER=$!
trap 'kill $SERVER 2>/dev/null; rm -rf "$OUT"' EXIT
sleep 1
echo "== without the patterns (WebKit's default for an app)";                "$OUT/redirtest" "$PORT"
echo "== with the patterns";                                                 "$OUT/redirtest" "$PORT" patterns
echo "== with the patterns, cross-site subframe";                            "$OUT/redirtest" "$PORT" patterns outer.html
echo "== with the patterns, page with script-src 'nonce-…' 'self'";          "$OUT/redirtest" "$PORT" patterns "csp.html?fbclid=1&keep=1"
echo "== requests the server received"; cat "$OUT/server.log"
