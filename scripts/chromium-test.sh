#!/bin/bash
# Runs one of Kite's self-tests on the Chromium engine, invisibly, muted, with a throwaway profile.
#
#   scripts/chromium-test.sh [--no-build] [--keep] <self-test launch arguments…>
#   e.g. scripts/chromium-test.sh -KiteChromiumSelfTest auto
#        scripts/chromium-test.sh -KiteChromiumMediaSelfTest auto     (downloads, video downloader, sound)
#        scripts/chromium-test.sh -KiteChromiumBlockerSelfTest YES
#
# Builds the debug app (scripts/build-app.sh debug) into $KITE_TEST_DIR (default: a new temporary folder),
# installs the engine into the run's data folder (`<data>/Support/Engine/versions/<v>/`, as EngineInstaller
# would) by cloning it from $KITE_TEST_ENGINE (default: /Applications/Ardia.app, whose Contents/Frameworks
# holds Ardia's signed engine and Contents/Resources/Extensions/ublock its uBlock Origin), starts Kite with
# `-KiteBackground YES -KiteDataDir <data> -restoreSession NO -KiteMuteAll YES -KiteEngineMode chromium`,
# waits for a line containing "SELFTEST:" (at most $KITE_TEST_TIMEOUT seconds, default 240), stops Kite and
# every helper it started, prints the run's ok/FAIL/note lines and exits 0 when no check failed.
# `-KiteChromiumSelfTest auto` serves its two test pages from a loopback server this script starts;
# `-KiteChromiumPreloadSelfTest auto` its pages from scripts/chromium-test-server.py, and
# `-KiteChromiumAgentSelfTest auto` the agent test's pages.
# Everything is deleted afterwards unless --keep (then the folder is printed).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD=1; KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) BUILD=0; shift ;;
    --keep) KEEP=1; shift ;;
    *) break ;;
  esac
done
DIR="${KITE_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/kite-chromium-test.XXXXXX")}"
mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd -P)"   # the real path (/private/var/…): what helper processes show
APP="$DIR/Kite.app"
DATA="$DIR/data"
# Every run starts from an empty profile, also in a kept KITE_TEST_DIR (old downloads and migrated cookies change results).
rm -rf "$DATA"
ENGINE_APP="${KITE_TEST_ENGINE:-/Applications/Ardia.app}"
TIMEOUT="${KITE_TEST_TIMEOUT:-240}"
SERVER_PID=""; KITE_PID=""
cleanup() {
  [ -n "$KITE_PID" ] && { kill "$KITE_PID" 2>/dev/null || true; sleep 1; kill -9 "$KITE_PID" 2>/dev/null || true; }
  pkill -f "$APP/" 2>/dev/null || true
  sleep 0.5; pkill -9 -f "$APP/" 2>/dev/null || true   # Chromium helpers that outlived the app
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  if [ "$KEEP" = 0 ]; then rm -rf "$DIR"; else echo "kept $DIR"; fi
}
trap cleanup EXIT

if [ "$BUILD" = 1 ] || [ ! -d "$APP" ]; then
  (cd "$ROOT" && KITE_APP_OUT="$APP" scripts/build-app.sh debug > "$DIR/build.log" 2>&1) || { tail -30 "$DIR/build.log"; exit 2; }
fi

FRAMEWORK="$ENGINE_APP/Contents/Frameworks/Chromium Framework.framework"
[ -d "$FRAMEWORK" ] || { echo "no engine at $FRAMEWORK (set KITE_TEST_ENGINE)"; exit 2; }
VERSION="$(defaults read "$ENGINE_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo 0.0.0)"
VERSION="${VERSION//[^A-Za-z0-9._-]/}"
if [ ! -d "$DATA/Support/Engine/versions/$VERSION" ]; then
  mkdir -p "$DATA/Support/Engine/versions/$VERSION/Extensions"
  cp -c -R "$FRAMEWORK" "$DATA/Support/Engine/versions/$VERSION/"
  [ -d "$ENGINE_APP/Contents/Resources/Extensions/ublock" ] && cp -c -R "$ENGINE_APP/Contents/Resources/Extensions/ublock" "$DATA/Support/Engine/versions/$VERSION/Extensions/"
  printf '{"version":"%s","installed":"2026-01-01T00:00:00Z"}' "$VERSION" > "$DATA/Support/Engine/active.json"
fi

# The agent self-test's pages: a form, dialogs, an iframe from the other loopback name (cross-site, so out of
# process), a sign-in form and a page that asks before it is left.
agent_pages() {
  cat > "$DIR/www/index.html" <<HTML
<!doctype html><html><head><meta charset="utf-8"><title>Agent Chromium Test</title></head><body>
<h1>Agent test page</h1>
<a href="/page2.html" id="l2">Page two</a> <a href="/page2.html?popup=1" target="_blank" id="blank">New tab link</a>
<form id="f" onsubmit="event.preventDefault(); document.getElementById('out').textContent = 'submitted'">
<label>Name <input id="name" name="name"></label>
<label>Color <select id="color"><option value="red">Red</option><option value="blue">Blue</option></select></label>
<label><input type="checkbox" id="agree"> Agree</label>
<label>Notes <textarea id="notes"></textarea></label>
<label>File <input type="file" id="file" onchange="document.getElementById('out').textContent = 'file ' + this.files[0].name"></label>
<button id="go">Send</button>
</form>
<button id="alert" onclick="alert('hello agent'); document.getElementById('out').textContent = 'after alert'">Alert</button>
<button id="confirm" onclick="document.getElementById('out').textContent = 'confirm ' + confirm('Sure?')">Confirm</button>
<button id="prompt" onclick="document.getElementById('out').textContent = 'prompt ' + prompt('Your name?', 'x')">Prompt</button>
<button id="hoverme" onmouseover="this.textContent = 'hovered'">Hover me</button>
<div id="keys" tabindex="0" onkeydown="this.textContent = 'key ' + event.key">Keys</div>
<p id="out">ready</p>
<iframe id="xf" src="http://localhost:$PORT/frame.html" width="400" height="120"></iframe>
<div style="height: 1600px">tall</div>
<script>window.pageSecret = 42; console.log('hello from page'); fetch('/page2.html').then(r => r.text());</script>
</body></html>
HTML
  printf '<!doctype html><title>Page two</title><h1>Second page</h1>' > "$DIR/www/page2.html"
  printf '<!doctype html><title>Frame</title><button id="inner" onclick="document.getElementById(\x27fo\x27).textContent = \x27clicked inside\x27">Inner button</button><p id="fo">frame ready</p>' > "$DIR/www/frame.html"
  printf '<!doctype html><title>Sign in</title><form onsubmit="event.preventDefault()"><input id="user" name="username" autocomplete="username"><input id="pw" type="password" name="password" autocomplete="current-password"><button>Sign in</button></form>' > "$DIR/www/login.html"
  printf '<!doctype html><title>Leave</title><script>onbeforeunload = (e) => { e.preventDefault(); e.returnValue = ""; };</script><button id="b" onclick="this.textContent = \x27armed\x27">Arm</button>' > "$DIR/www/leave.html"
}

ARGS=("$@")
for i in "${!ARGS[@]}"; do
  if [ "${ARGS[$i]}" = auto ] && [ "$i" -gt 0 ] && { [ "${ARGS[$((i-1))]}" = -KiteChromiumSelfTest ] || [ "${ARGS[$((i-1))]}" = -KiteChromiumAgentSelfTest ]; }; then
    mkdir -p "$DIR/www"
    printf '<!doctype html><title>Page A</title><h1>A</h1><a href="b.html">b</a>' > "$DIR/www/a.html"
    printf '<!doctype html><title>Page B</title><h1>B</h1>' > "$DIR/www/b.html"
    PORT=$((20000 + RANDOM % 20000))
    [ "${ARGS[$((i-1))]}" = -KiteChromiumAgentSelfTest ] && agent_pages
    # Both loopback names (127.0.0.1 and localhost are different sites): bound to all loopback addresses.
    (cd "$DIR/www" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) & SERVER_PID=$!
    sleep 0.5
    ARGS[$i]="http://127.0.0.1:$PORT/"
  fi
  # -KiteChromiumParitySelfTest auto: a page with dialogs, a file input, a fullscreen element, find matches,
  # popups and an icon.
  if [ "${ARGS[$i]}" = auto ] && [ "$i" -gt 0 ] && [ "${ARGS[$((i-1))]}" = -KiteChromiumParitySelfTest ]; then
    mkdir -p "$DIR/www"
    cat > "$DIR/www/p.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>Parity</title><link rel="icon" href="icon.png"></head><body>
<h1>Parity</h1><p>needle one, needle two, needle three</p>
<a href="p2.html?blank" target="_blank" id="blank">New tab link</a>
<input type="file" id="file" onchange="document.getElementById('out').textContent = 'file ' + this.files[0].name">
<div id="fs" style="width:200px;height:120px;background:#345">fullscreen me</div>
<p id="out">ready</p>
</body></html>
HTML
    python3 - "$DIR/www/article.html" <<'PY'
import sys
text = "<p>" + "Kite reads this paragraph as an article, with enough words to pass the check. " * 4 + "</p>"
open(sys.argv[1], "w").write("""<!doctype html><title>Article</title>
<meta http-equiv="Content-Security-Policy" content="style-src 'none'; script-src 'unsafe-inline'">
<article id="story"><h1>Parity article</h1>""" + text * 40 + """</article>
<script>setInterval(() => { const ad = document.createElement('div'); ad.className = 'site-ad';
document.getElementById('story')?.append(ad); }, 50);</script>""")
PY
    printf '<!doctype html><title>Parity two</title><h1>Two</h1>' > "$DIR/www/p2.html"
    # A known color lets the test check the fullscreen window's video pixels as well as the DOM.
    PLAYER=""
    if command -v ffmpeg >/dev/null && ffmpeg -y -loglevel error -f lavfi -i 'color=c=0x339966:size=800x450:rate=24:duration=6' \
        -pix_fmt yuv420p -c:v libx264 -movflags +faststart -an "$DIR/www/movie.mp4"; then
      PLAYER='src="movie.mp4" muted autoplay loop'
      ARGS+=(-KiteChromiumParityVideo YES)
    fi
    printf '<!doctype html><title>Player</title><video id="child" width="380" height="200" controls %s></video>' "$PLAYER" > "$DIR/www/frame.html"
    python3 -c 'import base64,sys; open(sys.argv[1],"wb").write(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAAFklEQVR42mNk+M9Qz0AEYBxVSF+FAP0VD/F1n9bUAAAAAElFTkSuQmCC"))' "$DIR/www/icon.png"
    PORT=$((20000 + RANDOM % 20000))
    (cd "$DIR/www" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) & SERVER_PID=$!
    sleep 0.5
    ARGS[$i]="http://127.0.0.1:$PORT/"
    # The engine hands its context menus to Kite instead of opening them (off screen nothing could pick an item).
    ARGS+=(-KiteChromiumHostMenus YES)
  fi
  # -KiteChromiumPreloadSelfTest auto: link pages, a slow folder, request counts and a preconnect probe
  # (scripts/chromium-test-server.py).
  if [ "${ARGS[$i]}" = auto ] && [ "$i" -gt 0 ] && [ "${ARGS[$((i-1))]}" = -KiteChromiumPreloadSelfTest ]; then
    mkdir -p "$DIR/www/slow"
    for page in a b c d e f; do
      printf '<!doctype html><title>Page %s</title><h1>%s</h1><p><a id="b" href="b.html">b</a> <a id="c" href="c.html">c</a> <a id="sb" href="slow/b.html">slow b</a> <a id="sc" href="slow/c.html">slow c</a></p><input id="field">' "$page" "$page" > "$DIR/www/$page.html"
      printf '<!doctype html><html style="background:#336699"><title>Slow %s</title><h1>slow %s</h1>' "$page" "$page" > "$DIR/www/slow/$page.html"
    done
    # Keep the pointer over the result even as the user scrolls a little farther before clicking.
    cat > "$DIR/www/results.html" <<'HTML'
<!doctype html><title>Results</title>
<div style="height:1800px"></div>
<a style="display:block;height:400px" id="result" href="slow/d.html">Result</a>
<div style="height:2300px"></div>
<script>
if (performance.getEntriesByType('navigation')[0]?.type === 'back_forward') {
  document.body.hidden = true;
  setTimeout(() => document.body.hidden = false, 250);
}
</script>
HTML
    # A page that keeps its renderer busy and holds some memory (the benchmark's tabs).
    printf '<!doctype html><title>Heavy</title><div id="x"></div><script>const a=[];for(let i=0;i<5000;i++){const d=document.createElement("div");d.textContent="row "+i;a.push(d)}document.getElementById("x").append(...a);window.blob=new Array(50000).fill(0).map((_,i)=>({i,s:"item"+i}));setInterval(()=>{let s=0;for(let i=0;i<50000;i++)s+=i;window.sum=s},100)</script>' > "$DIR/www/heavy.html"
    PORT=$((20000 + RANDOM % 20000)); PROBE=$((PORT + 1))
    python3 "$ROOT/scripts/chromium-test-server.py" "$DIR/www" "$PORT" "$PROBE" >/dev/null 2>&1 & SERVER_PID=$!
    sleep 0.7
    ARGS[$i]="http://127.0.0.1:$PORT/"
    # Enable Performance from the test, after the engine started, just like Settings.
    ARGS+=(-KiteChromiumPreconnectProbe "http://127.0.0.1:$PROBE/")
  fi
done
# `-KiteChromiumMediaSelfTest auto`: a short H.264/AAC clip for the video downloader (needs ffmpeg; without it the
# picker download is skipped), and video downloads switched on.
for i in "${!ARGS[@]}"; do
  if [ "${ARGS[$i]}" = auto ] && [ "$i" -gt 0 ] && [ "${ARGS[$((i-1))]}" = -KiteChromiumMediaSelfTest ]; then
    mkdir -p "$DIR/media"
    if command -v ffmpeg >/dev/null; then
      ffmpeg -y -loglevel error -f lavfi -i testsrc2=s=320x180:r=15 -f lavfi -i sine=frequency=330 -t 2 \
        -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -movflags +faststart "$DIR/media/clip.mp4" || true
    fi
    ARGS[$i]="$DIR/media"
    ARGS+=(-videoDownloadsEnabled YES -showVideoDownloadButton YES)
  fi
done

LOG="$DIR/run.log"
"$APP/Contents/MacOS/Kite" -KiteBackground YES -KiteDataDir "$DATA" -restoreSession NO -agentAPIEnabled NO \
  -KitePasswordStore memory -KiteMuteAll YES -KiteEngineMode chromium "${ARGS[@]}" > "$LOG" 2>&1 &
KITE_PID=$!
for _ in $(seq 1 $((TIMEOUT * 2))); do
  sleep 0.5
  grep -q "SELFTEST:" "$LOG" && break
  kill -0 "$KITE_PID" 2>/dev/null || break
done
grep -E "^\s+(ok|FAIL|note)|SELFTEST:|Kite: " "$LOG" || true
if ! grep -q "SELFTEST:" "$LOG"; then
  echo "no result within ${TIMEOUT}s; last lines:"; grep -v '^\[' "$LOG" | tail -15
  if kill -0 "$KITE_PID" 2>/dev/null; then   # still running: where its main thread is (saved next to the log)
    sample "$KITE_PID" 2 -file "$DIR/hang-sample.txt" >/dev/null 2>&1 || true
    echo "main thread (full sample: $DIR/hang-sample.txt, kept with --keep):"
    grep -A60 "DispatchQueue_1: com.apple.main-thread" "$DIR/hang-sample.txt" 2>/dev/null | grep -E "\(in (Kite|AppKit|Foundation)\)" | head -25 | cut -c1-160 || true
  fi
  exit 1
fi
grep -qE "SELFTEST:.* 0 failed" "$LOG"
