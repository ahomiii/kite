#!/bin/bash
# Login sync between two Kite processes (two "devices"), without iCloud: both run in the background
# with their own data folders (-KiteDataDir) and sync through a shared folder (-KiteLoginSyncFolder),
# the test transport. A loopback test site (python, 127.0.0.1) has a cookie session (HttpOnly) and a
# localStorage token. Fake accounts only; nothing appears on screen; every process is ended at the end.
#
#   scripts/login-sync-test.sh        (builds the debug app first unless NOBUILD=1)
#
# Checks: signing in on A signs B in (cookie and storage), a new tab on B opens signed in, signing out
# on A signs B out, and nothing is sent once both agree (no loop).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
[ -n "${NOBUILD:-}" ] || KITE_SLOT_POOL=run scripts/build-slot.sh scripts/build-app.sh debug >/dev/null 2>&1 || { echo "BUILD FAILED"; exit 1; }
KITE="$ROOT/build/Kite.app/Contents/MacOS/Kite"
D="$(mktemp -d)"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; [ -n "${KEEP:-}" ] && echo "kept $D" || rm -rf "$D"; }
trap cleanup EXIT
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); echo "  ok   $1"; else fail=$((fail+1)); echo "  FAIL $1"; fi; }
wait_for() { # file pattern seconds
  local end=$((SECONDS + $3)); while [ $SECONDS -lt $end ]; do grep -q "$2" "$1" 2>/dev/null && return 0; sleep 0.3; done; return 1; }

cat > "$D/server.py" <<'PY'
import http.server, sys, uuid, urllib.parse
sessions = {}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def page(self, title, script="", cookie=None):
        body = f"<!doctype html><meta charset=utf-8><title>{title}</title><body>{title}<script>{script}</script>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        if cookie: self.send_header("Set-Cookie", cookie)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(url.query)
        jar = dict(p.strip().split("=", 1) for p in self.headers.get("Cookie", "").split(";") if "=" in p)
        if url.path == "/login":
            token = uuid.uuid4().hex
            sessions[token] = q.get("u", ["x"])[0]
            self.page("Signed in", f"localStorage.setItem('kiteTestToken', 'tok-{sessions[token]}')",
                      f"sid={token}; Path=/; Max-Age=3600; HttpOnly; SameSite=Lax")
        elif url.path == "/home":
            user = sessions.get(jar.get("sid", ""))
            if user: self.page(f"Home {user}", "document.title += localStorage.getItem('kiteTestToken') ? ' +storage' : ''")
            else: self.page("Sign in")
        elif url.path == "/logout":
            self.page("Signed out", "", "sid=gone; Path=/; Max-Age=0")
        else:
            self.send_response(404); self.end_headers()
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)   # WebKit preconnects idle sockets
print(s.server_address[1], flush=True)
s.serve_forever()
PY
python3 -I "$D/server.py" > "$D/port" 2>/dev/null &
PIDS+=($!)
for _ in $(seq 50); do [ -s "$D/port" ] && break; sleep 0.1; done
SITE="http://127.0.0.1:$(head -1 "$D/port")"
ARGS=(-KiteBackground YES -KiteMuteAll YES -KitePasswordStore memory -restoreSession NO -agentAPIEnabled NO -loginSync YES -KiteLoginSyncFolder "$D/cloud"
      -KiteLoginSyncAllowLocal YES -KiteLoginSyncRejectWindow 2 -KiteLoginSyncProbe YES)
echo "login sync between two Kite processes ($SITE)"

"$KITE" "${ARGS[@]}" -KiteDataDir "$D/a" "$SITE/login?u=alice" > "$D/a.log" 2>&1 &
PIDS+=($!)
check "A signs in" 'wait_for "$D/a.log" "TAB Signed in" 15'
sleep 3
"$KITE" "${ARGS[@]}" -KiteDataDir "$D/b" "$SITE/home" > "$D/b.log" 2>&1 &
PIDS+=($!)
check "B opens the site signed in as A's user, with its storage" 'wait_for "$D/b.log" "TAB Home alice +storage" 20'
sleep 3
"$KITE" "${ARGS[@]}" -KiteDataDir "$D/b" "$SITE/home?again" >/dev/null 2>&1   # hands the URL to the running B
count_for() { # file pattern count seconds
  local end=$((SECONDS + $4)); while [ $SECONDS -lt $end ]; do [ "$(grep -c "$2" "$1" 2>/dev/null)" -ge "$3" ] && return 0; sleep 0.3; done; return 1; }
check "a new tab on B is signed in" 'count_for "$D/b.log" "TAB Home alice +storage" 2 15'
REC_BEFORE="$(ls -l "$D/cloud" | md5)"
sleep 4
check "no sync loop: the shared records don't change while nothing happens" '[ "$(ls -l "$D/cloud" | md5)" = "$REC_BEFORE" ]'
"$KITE" "${ARGS[@]}" -KiteDataDir "$D/a" "$SITE/logout" >/dev/null 2>&1   # A signs out
check "A signs out" 'wait_for "$D/a.log" "TAB Signed out" 15'
sleep 4
SIGNIN_BEFORE=$(grep -c "TAB Sign in" "$D/b.log")
"$KITE" "${ARGS[@]}" -KiteDataDir "$D/b" "$SITE/home?after" >/dev/null 2>&1
# B's first tab showed "Sign in" once before its sync had started (then reloaded signed in): this is the second.
check "B is signed out too" 'count_for "$D/b.log" "TAB Sign in" $((SIGNIN_BEFORE + 1)) 15'
check "both report sync status" 'grep -q "STATUS Synced" "$D/a.log" && grep -q "STATUS Synced" "$D/b.log"'
echo "LOGIN SYNC TWO-PROCESS TEST: $pass passed, $fail failed"
[ $fail -eq 0 ]
