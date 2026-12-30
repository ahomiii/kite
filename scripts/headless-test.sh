#!/bin/bash
# Headless Kite as an agent gets it, on each engine: `Kite --headless` without the test mode, driven over MCP.
#
#   KITE_APP=<debug or release Kite.app> scripts/headless-test.sh [webkit] [chromium] [automatic]     (default: all three)
#
# Checks that pages load, render, take input and stay live in several tabs at once, that run_script works
# (loops, many tabs, errors, endless loops, `store`), that nothing is ever on screen, and that Kite quits when told.
# Isolated like agent-test.sh: a copy of the app with its own bundle id, a data folder and port per run, passwords in
# memory; everything is deleted afterwards. The engine is cloned from $KITE_TEST_ENGINE (default /Applications/Ardia.app).
# Prints "HEADLESS TEST (<engine>): n passed, m failed"; exit status 0 when nothing failed.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${KITE_APP:-$ROOT/build/Kite.app}"
ENGINE_APP="${KITE_TEST_ENGINE:-/Applications/Ardia.app}"
[ -x "$APP/Contents/MacOS/Kite" ] || { echo "no app at $APP (set KITE_APP)" >&2; exit 2; }
[ $# -gt 0 ] || set -- webkit chromium automatic
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/kite-headless-test.XXXXXX")" && pwd -P)"
BUNDLE_ID="local.kite.headlesstest"
cleanup() {
  pkill -f "$WORK" 2>/dev/null; sleep 0.7; pkill -9 -f "$WORK" 2>/dev/null
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1
  rm -rf "$HOME/Library/WebKit/$BUNDLE_ID" "$HOME/Library/Caches/$BUNDLE_ID" "$HOME/Library/HTTPStorages/$BUNDLE_ID" \
         "$HOME/Library/HTTPStorages/$BUNDLE_ID.binarycookies" "$HOME/Library/Preferences/$BUNDLE_ID.plist" \
         "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
  for app in "$WORK"/*.app; do
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$app" >/dev/null 2>&1
  done
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/www"
for n in 0 1 2 3 4 5 6 7; do
  printf '<!doctype html><title>Item %s</title><h1>Item %s</h1><p id="price">%s</p><script>fetch("/data.json?n=%s").then(r => r.json()).then(d => document.body.append(d.word));</script>' $n $n $((n * 10)) $n > "$WORK/www/item$n.html"
done
printf '{"word":"kite-body-%s"}' "0123456789" > "$WORK/www/data.json"
cat > "$WORK/www/form.html" <<'HTML'
<!doctype html><title>Form</title><body style="background:#2a6">
<form onsubmit="event.preventDefault(); out.textContent = 'sent ' + document.getElementById('name').value + ' ' + event.isTrusted"><input id="name"><button id="go">Send</button></form>
<p id="out">ready</p><p id="ticks">0</p><script>let n = 0; (function tick() { ticks.textContent = ++n; requestAnimationFrame(tick); })();</script>
HTML
# Lists the on-screen windows of a process (needs swiftc; skipped without it).
cat > "$WORK/windows.swift" <<'SWIFT'
import CoreGraphics
let pid = Int(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
CGGetActiveDisplayList(16, &ids, &count)
let screens = ids.prefix(Int(count)).map(CGDisplayBounds)
print(list.filter { w in
    guard w[kCGWindowOwnerPID as String] as? Int == pid, let b = w[kCGWindowBounds as String] as? NSDictionary,
          let r = CGRect(dictionaryRepresentation: b) else { return false }
    return screens.contains { $0.intersects(r) }
}.count)
SWIFT
swiftc -O "$WORK/windows.swift" -o "$WORK/windows" 2>/dev/null
cat > "$WORK/drive.py" <<'PY'
import base64, hashlib, http.server, json, os, socket, struct, subprocess, sys, threading, time, urllib.request, zlib
WORK, KITE, MODE = sys.argv[1:4]
passed = failed = 0
def check(ok, name, detail=''):
    global passed, failed
    if ok: passed += 1; print('  ok   ' + name)
    else: failed += 1; print('  FAIL ' + name + ('  -- ' + str(detail)[:500].replace('\n', ' | ') if detail != '' else ''))
    sys.stdout.flush()
class Pages(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a): super().__init__(*a, directory=WORK + '/www')
    def log_message(self, *a): pass
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = 'http://127.0.0.1:%d' % server.server_port
s = socket.socket(); s.bind(('127.0.0.1', 0)); PORT = s.getsockname()[1]; s.close()
D = WORK + '/data-' + MODE
os.makedirs(D + '/Support', exist_ok=True)
token = hashlib.sha256(os.urandom(32)).hexdigest()
with open(D + '/Support/agent.json', 'w') as f: json.dump({'token': token}, f)
os.chmod(D + '/Support/agent.json', 0o600)
with open(D + '/Support/agent-access.json', 'w') as f:
    json.dump({'token': hashlib.sha256(token.encode()).hexdigest()[:16], 'allowed': [], 'requireApproval': False}, f)
start = time.time()
kite = subprocess.Popen([KITE, '--headless', '-KiteDataDir', D, '-agentPort', str(PORT), '-KitePasswordStore', 'memory', '-KiteMuteAll', 'YES',
                         '-KiteEngineMode', MODE], stdin=subprocess.DEVNULL, stdout=open(D + '/log', 'w'), stderr=subprocess.STDOUT)
def config():
    try: return json.load(open(D + '/Support/agent.json'))
    except Exception: return {}
while time.time() - start < 25 and not (config().get('pid') == kite.pid and config().get('url')): time.sleep(0.05)
c = config()
check(c.get('pid') == kite.pid, 'headless Kite is ready (%.1f s)' % (time.time() - start), open(D + '/log').read()[-600:])
if c.get('pid') != kite.pid: kite.kill(); print('HEADLESS TEST (%s): %d passed, %d failed' % (MODE, passed, failed)); sys.exit(1)
sid, n = None, 0
def request(method, params, timeout=90):
    global sid, n
    n += 1
    h = {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream', 'Authorization': 'Bearer ' + c['token']}
    if sid: h['Mcp-Session-Id'] = sid
    body = json.dumps({'jsonrpc': '2.0', 'id': n, 'method': method, 'params': params}).encode()
    with urllib.request.urlopen(urllib.request.Request(c['url'], data=body, headers=h), timeout=timeout) as r:
        if method == 'initialize': sid = r.headers.get('Mcp-Session-Id')
        return json.loads(r.read())
request('initialize', {'protocolVersion': '2025-11-25', 'capabilities': {}, 'clientInfo': {'name': 'headless-test', 'version': '1'}})
def call(name, args=None):
    r = request('tools/call', {'name': name, 'arguments': args or {}}).get('result') or {}
    content = [x for x in r.get('content', []) if not x.get('text', '').startswith('[Kite: the above')]
    return '\n'.join(x['text'] for x in content if 'text' in x), [x for x in content if x.get('type') == 'image'], r.get('isError')
def script(code, **more): return call('run_script', {'code': code, **more})
def windows():
    try: return subprocess.run([WORK + '/windows', str(kite.pid)], capture_output=True, text=True, timeout=5).stdout.strip()
    except Exception: return '0'
def pixel(png):
    # The colour near the bottom right of an 8-bit RGB(A) PNG.
    data, i, idat = base64.b64decode(png), 8, b''
    while i < len(data):
        size, kind = struct.unpack('>I4s', data[i:i+8]); chunk = data[i+8:i+8+size]
        if kind == b'IHDR': w, h, depth, color = struct.unpack('>IIBB', chunk[:10])
        if kind == b'IDAT': idat += chunk
        i += 12 + size
    raw, bpp, prev = zlib.decompress(idat), (4 if color == 6 else 3) * depth // 8, None
    stride = w * bpp; prev = bytearray(stride)
    for y in range(h - 5):
        f, line = raw[y*(stride+1)], bytearray(raw[y*(stride+1)+1:(y+1)*(stride+1)])
        for x in range(stride):
            a = line[x-bpp] if x >= bpp else 0; b = prev[x]; cc = prev[x-bpp] if x >= bpp else 0
            if f == 1: line[x] = (line[x] + a) & 255
            elif f == 2: line[x] = (line[x] + b) & 255
            elif f == 3: line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - cc; pa, pb, pc = abs(p-a), abs(p-b), abs(p-cc)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else cc)) & 255
        prev = line
    at = (w - 10) * bpp
    return tuple(prev[at + k * depth // 8] for k in range(3))

text, _, bad = call('new_tab', {'url': BASE + '/form.html'})
check(not bad and '"title":"Form"' in text, 'a page opens', text)
form = json.loads(text)['id'] if not bad else 1
engine = call('evaluate_js', {'script': "navigator.userAgent.includes('Chrome') ? 'chromium' : 'webkit'"})[0]
check(engine == ('webkit' if MODE == 'webkit' else 'chromium'), 'on the expected engine (%s)' % engine, open(D + '/log').read()[-400:])
check(call('evaluate_js', {'script': 'document.visibilityState + document.hasFocus()'})[0] == 'visibletrue', 'visible and focused')
a = int(call('evaluate_js', {'script': 'Number(ticks.textContent)', 'world': 'page'})[0]); time.sleep(0.5)
b = int(call('evaluate_js', {'script': 'Number(ticks.textContent)', 'world': 'page'})[0])
check(b - a > 5, 'it renders frames (%d in half a second)' % (b - a))
call('type', {'selector': '#name', 'text': 'Ada', 'submit': True})
text = call('evaluate_js', {'script': 'out.textContent', 'world': 'page'})[0]
check(text == 'sent Ada true', 'typing and Enter are real input', text)
text, images, bad = call('screenshot', {'max_size': 400})
color = pixel(images[0]['data']) if images else None
check(color is not None and abs(color[1] - 0xaa) < 24 and color[0] < 80, 'the screenshot shows the page (%s)' % (color,), text)
text, _, _ = call('snapshot'); check('Send' in text and '[ref=' in text, 'snapshot', text)
check(windows() == '0', 'nothing on screen (%s windows)' % windows())

# run_script
text, _, bad = script('1 + 1'); check(text == '2' and not bad, 'script: an expression', text)
t = time.time()
text, _, bad = script("""
const urls = Array.from({length: 8}, (_, i) => base + '/item' + i + '.html');
const rows = await each(urls, u => withTab(u, async t => {
  await t.waitFor('#price');
  return { title: await t.evaluate(() => document.title), price: await t.evaluate((k) => Number(document.getElementById('price').textContent) * k, 2) };
}), 4);
store.rows = rows;
return rows.map(r => r.title + '=' + r.price).join();
""".replace('base', json.dumps(BASE)))
check(text == ','.join('Item %d=%d' % (i, i * 20) for i in range(8)), 'script: 8 pages, 4 at a time (%.1f s)' % (time.time() - t), text)
text, _, _ = script('return store.rows.length + " " + (await tabs()).length')
check(text == '8 1', 'script: `store` is kept, and withTab closed its tabs', text)
text, images, bad = script("const t = tab(%d); await t.fill({'#name': 'Grace'}); await t.click('text=Send'); show(await t.screenshot({max_size: 300})); log('shot'); return await t.evaluate(() => document.getElementById('out').textContent)" % form)
check(text == 'shot\nsent Grace true' and len(images) == 1, 'script: fill, click, screenshot, log', text)
text, images, bad = script("const a = await open('%s/item1.html'), b = await open('%s/form.html'); const shots = await Promise.all([a.screenshot({max_size: 300}), b.screenshot({max_size: 300}), tab(%d).screenshot({max_size: 300})]); shots.forEach(show); await a.close(); await b.close(); return shots.length" % (BASE, BASE, form))
colors = [pixel(i['data']) for i in images]
check(len(colors) == 3 and min(colors[0]) > 240 and all(abs(c[1] - 0xaa) < 24 for c in colors[1:]), 'script: screenshots of three tabs at once', (colors, text))
text, _, bad = script("const x = 1;\nawait tab(%d).click('#nothing-here')" % form)
check(bad and 'Error' in text, 'script: a failed step throws', text)
text, _, bad = script("let a = 1;\nnull.foo"); check(bad and 'line 2' in text, 'script: an error names its line', text)
text, _, bad = script('let ('); check(bad and 'yntax' in text, 'script: a syntax error', text)
text, _, bad = script('await new Promise(() => {})'); check(bad and 'never happen' in text, 'script: waiting for nothing ends at once', text)
t = time.time(); text, _, bad = script('while (true) {}', timeout=2)
check(bad and 'out of time' in text and time.time() - t < 4, 'script: an endless loop ends (%.1f s)' % (time.time() - t), text)
time.sleep(1)
def cpu():
    out = subprocess.run(['ps', '-o', 'time=', '-p', str(kite.pid)], capture_output=True, text=True).stdout.strip().replace(',', '.').split(':')
    return float(out[-1]) + 60 * float(out[-2])
x = cpu(); time.sleep(1); check(cpu() - x < 0.6, 'script: the loop really stopped (%.2f s of CPU in 1 s)' % (cpu() - x))
text, _, bad = script('const a = []; while (true) a.push(new Array(100000).fill(a.length + 0.5))', timeout=30)
check(bad and ('memory' in text), 'script: one that fills the memory ends', text)
text, _, bad = script('return [typeof fetch, typeof document, typeof process, typeof require, typeof __call].join()')
check(text == 'undefined,undefined,undefined,undefined,undefined', 'script: no way out but the tools', text)
text, _, bad = script("await kite.run_script({code: '1'})"); check(bad, 'script: no script in a script', text)
text, _, bad = script("await withTab('%s/item1.html', async t => { await sleep(60000); })" % BASE, timeout=3)
time.sleep(0.5); left = len(json.loads(call('list_tabs')[0])); check(bad and left == 1, 'script: out of time, its withTab tab is closed (%d left)' % left, text)
check(windows() == '0', 'still nothing on screen (%s windows)' % windows())
kite.terminate()
try: kite.wait(10); check(True, 'quits when told')
except subprocess.TimeoutExpired: check(False, 'quits when told'); kite.kill()
check(not any(os.path.exists(D + '/Support/Session.' + e) for e in ('plist', 'kses')), 'saved no session')
print('HEADLESS TEST (%s): %d passed, %d failed' % (MODE, passed, failed))
sys.exit(1 if failed else 0)
PY
STATUS=0; PIDS=()
for mode in "$@"; do
  # A copy of the app for each run: Kite keeps the engine inside its bundle (EngineBundle).
  CLONE="$WORK/Kite-$mode.app"
  cp -c -R "$APP" "$CLONE"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$CLONE/Contents/Info.plist"
  codesign --force --sign - --entitlements "$ROOT/Resources/Kite.entitlements" "$CLONE" 2>/dev/null
  if [ "$mode" != webkit ]; then
    V="$(defaults read "$ENGINE_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null)"; V="${V//[^A-Za-z0-9._-]/}"
    E="$WORK/data-$mode/Support/Engine"
    mkdir -p "$E/versions/$V/Extensions"
    cp -c -R "$ENGINE_APP/Contents/Frameworks/Chromium Framework.framework" "$E/versions/$V/" || { echo "no engine in $ENGINE_APP"; exit 2; }
    cp -c -R "$ENGINE_APP/Contents/Resources/Extensions/ublock" "$E/versions/$V/Extensions/" 2>/dev/null
    printf '{"version":"%s","installed":"2026-01-01T00:00:00Z"}' "$V" > "$E/active.json"
  fi
  python3 -I "$WORK/drive.py" "$WORK" "$CLONE/Contents/MacOS/Kite" "$mode" > "$WORK/$mode.txt" 2>&1 & PIDS+=($!)
done
for pid in "${PIDS[@]}"; do wait "$pid" || STATUS=1; done
for mode in "$@"; do echo "[$mode]"; cat "$WORK/$mode.txt"; done
exit $STATUS
