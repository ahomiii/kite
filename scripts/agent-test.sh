#!/bin/bash
# End-to-end test of Kite's agent API (MCP) and headless mode.
#
#   scripts/build-slot.sh scripts/build-app.sh debug && scripts/agent-test.sh
#
# Starts Kite headless through the stdio bridge with a fresh -KiteDataDir in a
# temporary folder and non-default ports, serves local test pages, calls every
# tool, checks HTTP transport security, the headless → normal transition (second
# launch), the single-instance lock, session isolation and the idle quit.
#
# Isolation: the app is copied to the temp folder with its own bundle id
# (local.kite.agenttest), so UserDefaults, WebKit data (cookies, storage) and
# LaunchServices state never touch the user's Kite; everything it created is
# deleted at the end. Nothing is clicked or typed outside Kite's own processes.
# Passwords: memory store only (-KitePasswordStore memory), no Keychain.
# Security: what a web page can send (DNS rebinding, CORS preflight, no-cors, WebSocket),
# uploads and connection floods without the token, a fake server on a stale port, and,
# when a release build exists (KITE_RELEASE_APP, default build/release/Kite.app; build it
# with KITE_APP_OUT=build/release/Kite.app scripts/build-slot.sh scripts/build-app.sh release),
# that it has the hardened runtime, loads no injected library and lets no test switch
# approve a client or run password test hooks.
# Prints "AGENT TEST: n passed, m failed"; exit status 0 when nothing failed.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${KITE_APP:-$ROOT/build/Kite.app}"
[ -x "$APP/Contents/MacOS/Kite" ] || { echo "Build first: scripts/build-slot.sh scripts/build-app.sh debug" >&2; exit 2; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/kite-agent-test.XXXXXX")"
BUNDLE_ID="local.kite.agenttest"
CLONE="$WORK/KiteAgentTest.app"
TOKEN="$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 10)"
# In the home folder itself, not ~/Downloads: a new bundle id reading Downloads gets a
# macOS privacy prompt, which would hang an unattended run.
UPLOAD="$HOME/kite-agent-test-$TOKEN-upload.txt"

cleanup() {
  for pid in $(pgrep -f "$WORK" 2>/dev/null); do kill "$pid" 2>/dev/null; done
  sleep 0.5
  for pid in $(pgrep -f "$WORK" 2>/dev/null); do kill -9 "$pid" 2>/dev/null; done
  rm -f "$UPLOAD" "$HOME/Downloads/kite-agent-test-$TOKEN"*
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1
  rm -rf "$HOME/Library/WebKit/$BUNDLE_ID" "$HOME/Library/Caches/$BUNDLE_ID" "$HOME/Library/HTTPStorages/$BUNDLE_ID" \
         "$HOME/Library/HTTPStorages/$BUNDLE_ID.binarycookies" "$HOME/Library/Preferences/$BUNDLE_ID.plist" \
         "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$CLONE" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# A copy of the app with its own bundle id (own defaults domain and WebKit data).
cp -R "$APP" "$CLONE"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$CLONE/Contents/Info.plist"
codesign --force --deep --sign - --entitlements "$ROOT/Resources/Kite.entitlements" "$CLONE" 2>/dev/null \
  || codesign --force --deep --sign - "$CLONE" 2>/dev/null
echo "upload test file $TOKEN" > "$UPLOAD"

mkdir -p "$WORK/pages"
cat > "$WORK/pages/index.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>Kite Agent Test</title></head><body>
<h1>Agent test page</h1>
<nav><a href="/page2.html" id="l2">Page two</a> · <a href="/page2.html?blank=1" target="_blank" id="blank">New tab link</a></nav>
<main>
<p id="p1">Hello from the agent test page. This paragraph is here so that readable text has some content to pick.</p>
<button id="btn" onclick="this.dataset.n=(+this.dataset.n||0)+1; document.getElementById('out').textContent='clicked '+this.dataset.n">Click me</button>
<div id="out">not clicked</div>
<div id="dbl" ondblclick="this.textContent='double clicked'">Double click me</div>
<div id="ctx" oncontextmenu="event.preventDefault(); this.textContent='right clicked'">Right click me</div>
<div id="hov" onmouseover="this.textContent='hovered'">Hover me</div>
<form id="f" onsubmit="event.preventDefault(); document.getElementById('fout').textContent='submitted '+new FormData(this).get('name')">
 <label>Name <input name="name" id="name"></label>
 <label>Bio <textarea id="bio" name="bio"></textarea></label>
 <select id="sel" name="color"><option value="r">Red</option><option value="g">Green</option><option value="b">Blue</option></select>
 <label><input type="checkbox" id="cb" name="agree"> Agree</label>
 <label><input type="radio" name="size" value="s" id="rs"> Small</label> <label><input type="radio" name="size" value="l" id="rl"> Large</label>
 <input type="file" id="file" name="file">
 <button type="submit" id="submit">Send</button>
</form>
<div id="fout"></div>
<div id="keys" tabindex="0" onkeydown="this.textContent='key '+event.key">Press a key</div>
<div id="src" draggable="true" ondragstart="event.dataTransfer.setData('text/plain','payload')">Drag me</div>
<div id="dst" ondragover="event.preventDefault()" ondrop="event.preventDefault(); this.textContent='dropped '+event.dataTransfer.getData('text/plain')" style="width:200px;height:60px;border:1px solid">Drop here</div>
<button id="alert" onclick="alert('hi there')">Alert</button>
<button id="confirm" onclick="document.getElementById('cout').textContent = confirm('sure?') ? 'yes' : 'no'">Confirm</button>
<button id="prompt" onclick="document.getElementById('cout').textContent = 'prompt:' + prompt('name?', 'def')">Prompt</button>
<div id="cout"></div>
<button id="log" onclick="console.log('agent-test-log', 42); console.error('agent-test-error'); fetch('/api.json').then(r=>r.json()).then(j=>document.getElementById('api').textContent=j.ok)">Log and fetch</button>
<div id="api"></div>
<div id="host"></div>
<iframe id="frame" src="/frame.html" title="inner frame" width="300" height="80"></iframe>
<div style="height:2000px">tall</div>
<p id="bottom">Bottom of page</p>
</main>
<script>
const sr = document.getElementById('host').attachShadow({ mode: 'open' });
sr.innerHTML = '<button id="shadowbtn" onclick="this.textContent=\'shadow clicked\'">Shadow button</button>';
</script>
</body></html>
HTML
cat > "$WORK/pages/frame.html" <<'HTML'
<!doctype html><title>Frame</title><button id="framebtn" onclick="this.textContent='frame clicked'">Frame button</button>
HTML
cat > "$WORK/pages/page2.html" <<'HTML'
<!doctype html><html><head><title>Page Two</title></head><body><h1>Page two</h1><p>Second page of the agent test.</p><a href="/index.html">Back home</a></body></html>
HTML
cat > "$WORK/pages/session.html" <<'HTML'
<!doctype html><title>User Session Page</title><p>This tab belongs to the user's saved session.</p>
HTML
cat > "$WORK/pages/delayed.html" <<'HTML'
<!doctype html><title>Delayed</title><div id="vanish">soon gone</div>
<script>
setTimeout(() => { const d = document.createElement('div'); d.id = 'late'; d.textContent = 'late text arrived'; document.body.appendChild(d); document.getElementById('vanish').remove(); }, 800);
setTimeout(() => history.pushState({}, '', '/delayed.html?step=2'), 1200);
fetch('/slow').then(r => r.text());
</script>
HTML
cat > "$WORK/pages/login.html" <<'HTML'
<!doctype html><title>Login</title><h1>Sign in</h1><div id="slot"></div>
<script>
setTimeout(() => {
  document.getElementById('slot').innerHTML = '<form id="lf" onsubmit="event.preventDefault(); location.href=\'/page2.html?user=\' + encodeURIComponent(document.getElementById(\'user\').value) + \'&len=\' + document.getElementById(\'pw\').value.length">' +
    '<label>Username <input id="user" name="username" autocomplete="username"></label>' +
    '<label>Password <input id="pw" type="password" name="password" autocomplete="current-password"></label>' +
    '<button id="login" type="submit">Sign in</button></form>';
}, 300);
</script>
HTML
{
  echo '<!doctype html><html><head><title>A Long Article About Kites</title></head><body><nav><a href="/">Home</a></nav><article><h1>A Long Article About Kites</h1>'
  for i in $(seq 1 12); do
    echo "<p>Kites have been flown for thousands of years, from ancient China to the beaches of today. Paragraph $i explains, at some length and with plenty of commas, how wind, weight, balance and the angle of the bridle all work together so that a kite climbs, holds steady, and comes back down without crashing into the nearest tree.</p>"
  done
  echo '</article><footer>Footer text</footer></body></html>'
} > "$WORK/pages/article.html"

# Cross-origin frames: the page is served from 127.0.0.1, the frame from localhost
# (another origin), with a 127.0.0.1 frame inside that again.
cat > "$WORK/pages/frames.html" <<'HTML'
<!doctype html><title>Frames</title><h1>Frames</h1>
<iframe id="x" title="payment" style="width:420px;height:240px;border:4px solid #333"></iframe>
<script>document.getElementById('x').src = 'http://localhost:' + location.port + '/xchild.html';</script>
HTML
cat > "$WORK/pages/xchild.html" <<'HTML'
<!doctype html><title>Child</title><body style="margin:0"><label>Card number <input id="card"></label>
<button id="pay" onclick="this.textContent='paid'">Pay now</button><div id="ed" contenteditable="true">edit me</div>
<iframe id="g" style="width:220px;height:60px"></iframe>
<script>document.getElementById('g').src = 'http://127.0.0.1:' + location.port + '/grand.html';</script></body>
HTML
cat > "$WORK/pages/grand.html" <<'HTML'
<!doctype html><button onclick="this.textContent='grand ok'">Grand button</button>
HTML
cat > "$WORK/pages/more.html" <<'HTML'
<!doctype html><html><head><title>More</title><style>.tip{display:none}.m:hover .tip{display:block}</style></head><body>
<div class="m" id="menu" style="width:200px">Menu<div class="tip">Secret item</div></div>
<div id="boxes"><input type="checkbox" id="c1"> first box<br><input type="checkbox" id="c2" checked> second box</div>
<input type="date" id="date"> <input type="range" id="range" min="0" max="10" step="0.5" value="0">
<input type="color" id="color" value="#000000"> <select id="pick"><option>Alpha</option><option value="b">Beta</option></select>
<div id="ctx" oncontextmenu="event.preventDefault(); alert('context menu')">Right-click alert</div>
<button id="geo" onclick="navigator.geolocation.getCurrentPosition(p => out.textContent = 'at ' + p.coords.latitude + ',' + p.coords.longitude, e => out.textContent = 'geo error ' + e.code)">Where am I</button>
<div id="out"></div><input type="file" id="file2">
<button id="pop" onclick="window.open('/page2.html?popup=1', '_blank', 'width=400,height=300')">Popup</button>
</body></html>
HTML
{ echo '<!doctype html><title>Tall</title><h1>Top of a tall page</h1><div style="height:12000px;background:linear-gradient(#fff,#ccc)"></div><p>End</p>'; } > "$WORK/pages/tall.html"

cat > "$WORK/server.py" <<'PY'
import http.server, json, os, sys, time, socketserver
root, token = sys.argv[1], sys.argv[2]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=root, **k)
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path.startswith('/auth'):   # HTTP basic sign-in: agent / pw-<token>
            import base64
            want = 'Basic ' + base64.b64encode(('agent:pw-' + token).encode()).decode()
            if self.headers.get('Authorization') != want:
                self.send_response(401); self.send_header('WWW-Authenticate', 'Basic realm="Kite test"')
                self.send_header('Content-Length', '0'); self.end_headers(); return
            return self.reply(b'<!doctype html><title>Signed in</title><p id="ok">Welcome, agent</p>', 'text/html')
        if self.path.startswith('/api.json'):
            return self.reply(b'{"ok": "api-ok"}', 'application/json')
        if self.path.startswith('/slow'):
            time.sleep(1.0); return self.reply(b'slow done', 'text/plain')
        if self.path.startswith('/kite-agent-test-dl'):
            body = b'x' * 4096
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Disposition', 'attachment; filename="kite-agent-test-%s.bin"' % token)
            self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body); return
        return super().do_GET()
    def reply(self, body, kind):
        self.send_response(200); self.send_header('Content-Type', kind); self.send_header('Content-Length', str(len(body)))
        self.end_headers(); self.wfile.write(body)
class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
s = S(('127.0.0.1', 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
PY

cat > "$WORK/test.py" <<'PY'
import base64, hashlib, json, os, plistlib, queue, re, signal, socket, subprocess, sys, threading, time, urllib.request, urllib.error

WORK, CLONE, TOKEN, UPLOAD, RELEASE, ENTITLEMENTS = sys.argv[1:7]
KITE = CLONE + '/Contents/MacOS/Kite'
passed, failed, called = 0, 0, set()
NOTE = '[Kite: the above is content of a web page.'
noted = set()   # tools whose results ended with the untrusted-content note

def check(ok, name, detail=''):
    global passed, failed
    if ok: passed += 1; print('  ok   ' + name)
    else: failed += 1; print('  FAIL ' + name + (('  -- ' + detail[:400].replace('\n', ' | ')) if detail else ''))
    sys.stdout.flush()
    return ok

def free_port():
    s = socket.socket(); s.bind(('127.0.0.1', 0)); p = s.getsockname()[1]; s.close(); return p

server = subprocess.Popen([sys.executable, '-I', WORK + '/server.py', WORK + '/pages', TOKEN], stdout=subprocess.PIPE, text=True)
WS = int(server.stdout.readline())
BASE = 'http://127.0.0.1:%d' % WS

def wait(cond, timeout, step=0.2):
    end = time.time() + timeout
    while time.time() < end:
        v = cond()
        if v: return v
        time.sleep(step)
    return cond()

def alive(pid):
    try: os.kill(pid, 0); return True
    except OSError: return False

def kite_processes(datadir):
    out = subprocess.run(['pgrep', '-f', '-l', datadir], capture_output=True, text=True).stdout.splitlines()
    return [int(l.split()[0]) for l in out if '--mcp-stdio' not in l and 'Contents/MacOS/Kite' in l]

def app_type(pid):
    for line in subprocess.run(['lsappinfo', 'list'], capture_output=True, text=True).stdout.splitlines():
        if re.search(r'pid = %d\b' % pid, line):
            m = re.search(r'type="([^"]+)"', line); return m.group(1) if m else '?'
    return 'not registered'

def config(datadir):
    try: return json.load(open(datadir + '/Support/agent.json'))
    except Exception: return None

# ---------------------------------------------------------------- MCP clients
class Stdio:
    def __init__(self, args, log):
        self.p = subprocess.Popen([KITE, '--mcp-stdio'] + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(log, 'w'), text=True, bufsize=1)
        self.q, self.next = queue.Queue(), 1
        threading.Thread(target=self.read, daemon=True).start()
    def read(self):
        for line in self.p.stdout:
            try: self.q.put(json.loads(line))
            except Exception: pass
    def request(self, method, params=None, timeout=90):
        i = self.next; self.next += 1
        self.p.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': i, 'method': method, 'params': params or {}}) + '\n'); self.p.stdin.flush()
        end = time.time() + timeout
        while time.time() < end:
            try: m = self.q.get(timeout=max(0.1, end - time.time()))
            except queue.Empty: break
            if m.get('id') == i: return m
        return {'error': {'message': 'timeout'}}
    def notify(self, method):
        self.p.stdin.write(json.dumps({'jsonrpc': '2.0', 'method': method}) + '\n'); self.p.stdin.flush()
    def close(self):
        try: self.p.stdin.close()
        except Exception: pass
        try: self.p.wait(10)
        except Exception: self.p.kill()

class Http:
    def __init__(self, datadir):
        c = config(datadir); self.url, self.token, self.sid, self.next = c['url'], c['token'], None, 1
        self.port = c['port']
    def raw(self, body, headers=None, method='POST', token=True):
        h = {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream'}
        if token: h['Authorization'] = 'Bearer ' + self.token
        if self.sid: h['Mcp-Session-Id'] = self.sid
        h.update(headers or {})
        req = urllib.request.Request(self.url, data=None if body is None else json.dumps(body).encode(), headers=h, method=method)
        try:
            with urllib.request.urlopen(req, timeout=90) as r: return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e: return e.code, dict(e.headers), e.read()
    def request(self, method, params=None):
        i = self.next; self.next += 1
        status, headers, body = self.raw({'jsonrpc': '2.0', 'id': i, 'method': method, 'params': params or {}})
        if method == 'initialize': self.sid = headers.get('Mcp-Session-Id') or headers.get('mcp-session-id')
        try: return json.loads(body)
        except Exception: return {'error': {'message': 'HTTP %d %s' % (status, body[:200])}}

def init(client, name='kite-agent-test'):
    r = client.request('initialize', {'protocolVersion': '2025-11-25', 'capabilities': {}, 'clientInfo': {'name': name, 'version': '1'}})
    if hasattr(client, 'notify'): client.notify('notifications/initialized')
    return r

def call(client, name, args=None):
    called.add(name)
    r = client.request('tools/call', {'name': name, 'arguments': args or {}})
    res = r.get('result') or {}
    content = res.get('content') or []
    if content and content[-1].get('text', '').startswith(NOTE): noted.add(name); content = content[:-1]
    text = '\n'.join(c.get('text', '') for c in content if c.get('type') == 'text')
    if 'error' in r: text = 'RPC error: ' + r['error'].get('message', '')
    if text == 'RPC error: timeout':
        # Diagnose a hang: where is Kite's main thread?
        for d in (D, globals().get('D2', '')):
            pid = (config(d) or {}).get('pid') if d else None
            if pid and alive(pid):
                out = subprocess.run(['sample', str(pid), '1'], capture_output=True, text=True).stdout
                main = out.split('Thread_')[1] if 'Thread_' in out else out
                print('  [sample of Kite %d during %s]\n' % (pid, name) + '\n'.join(main.splitlines()[:45]))
    return text, content, bool(res.get('isError')) or 'error' in r

def tool(client, name, args=None, expect_error=False, contains=None, label=None):
    text, content, is_error = call(client, name, args)
    ok = is_error == expect_error
    if contains is not None:
        for c in ([contains] if isinstance(contains, str) else contains): ok = ok and (c in text)
    check(ok, label or ('%s %s' % (name, json.dumps(args or {})[:80])), text)
    return text, content

def js(client, script, tab=None):
    args = {'script': script, 'world': 'page'}
    if tab: args['tab'] = tab
    return call(client, 'evaluate_js', args)[0]

D = WORK + '/data'
P1 = free_port()
print('Test pages on %s, data %s, agent port %d' % (BASE, D, P1))

# ------------------------------------------------ 0. the user's saved session
print('\n[seed] a normal (background) Kite saves a session')
seed = subprocess.Popen([KITE, '-KiteBackground', 'YES', '-KiteDataDir', D, '-agentPort', str(P1), '-KitePasswordStore', 'memory',
                         BASE + '/session.html'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def session_text():
    # Session.kses: b"KSZ1", UInt32 length, LZFSE of the binary plist (Model/Session.swift).
    try:
        with open(D + '/Support/Session.kses', 'rb') as f: data = f.read()
        if data[:4] != b'KSZ1': return ''
        with open(WORK + '/session.lzfse', 'wb') as f: f.write(data[8:])
        subprocess.run(['compression_tool', '-decode', '-a', 'lzfse', '-i', WORK + '/session.lzfse', '-o', WORK + '/session.bplist'],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        with open(WORK + '/session.bplist', 'rb') as f: return json.dumps(plistlib.load(f), default=str)
    except Exception: return ''
check(wait(lambda: 'session.html' in session_text(), 20), 'seed session saved with session.html')
seed.terminate(); seed.wait(10)

# ------------------------------------------------ 1. headless through the stdio bridge
print('\n[headless] stdio bridge starts Kite headless')
common = ['-KiteDataDir', D, '-agentPort', str(P1), '-KitePasswordStore', 'memory']
bridge = Stdio(common + ['-KiteBackground', 'YES', '-KitePasswordTest', 'YES', '-KitePasswordSeed', BASE + '|alice|s3cret-Pa55-%s' % TOKEN,
                         '-KiteHeadlessIdleQuit', '8'], WORK + '/bridge.log')
r = init(bridge)
check('result' in r and r['result'].get('serverInfo', {}).get('name') == 'kite', 'initialize over stdio (Kite launched by the bridge)', json.dumps(r)[:300])
cfg = config(D) or {}
KPID = cfg.get('pid', 0)
check(KPID > 0 and alive(KPID), 'headless Kite runs (pid %s)' % KPID)
check(len(kite_processes(D)) == 1, 'exactly one Kite process for the data folder', str(kite_processes(D)))
tools = bridge.request('tools/list').get('result', {}).get('tools', [])
names = [t['name'] for t in tools]
size = len(json.dumps(tools))
print('  %d tools, tools/list is %d bytes' % (len(names), size))
check(len(names) >= 60 and len(set(names)) == len(names), '%d unique tools' % len(names))

text, _ = tool(bridge, 'list_windows', contains='"mode":"headless"')
text, _ = tool(bridge, 'navigate', {'url': BASE + '/index.html'}, contains='Kite Agent Test', label='navigate opens a tab when none is open')
t1 = json.loads(tool(bridge, 'list_tabs')[0])[0]['id']
wins = json.loads(tool(bridge, 'list_windows', contains='"offscreen":true')[0])
check(wins['windows'][0].get('frame', [0])[0] > 1000, 'headless window is off-screen (frame %s)' % wins['windows'][0].get('frame'))
check(js(bridge, 'document.visibilityState') == 'visible', 'off-screen page is visible to WebKit (occlusion off)')
check(js(bridge, 'return await new Promise(r => requestAnimationFrame(() => r("raf")))') == 'raf', 'requestAnimationFrame runs in the headless window')

print('\n[perception]')
snap, _ = tool(bridge, 'snapshot', contains=['button "Click me"', 'Shadow button', 'Frame button'])
tool(bridge, 'snapshot', {'interactive_only': True}, contains='[ref=')
ref = re.search(r'button "Click me" \[ref=(e\d+)\]', snap)
found, _ = tool(bridge, 'find', {'text': 'Click me'}, contains='ref=')
tool(bridge, 'get_text', contains='Hello from the agent test page')
tool(bridge, 'get_html', {'selector': '#out'}, contains='id="out"')
tool(bridge, 'get_links', contains='page2.html')
tool(bridge, 'get_links', {'filter': 'two'}, contains='Page two')
_, content = tool(bridge, 'screenshot', contains='Screenshot of tab')
check(any(c.get('type') == 'image' and len(c.get('data', '')) > 2000 for c in content), 'screenshot returns an image')
_, content = tool(bridge, 'screenshot', {'full_page': True, 'format': 'jpeg'}, contains='full page')
tool(bridge, 'screenshot', {'selector': '#btn'})
tool(bridge, 'screenshot', {'path': WORK + '/shot.png'}, contains='Saved to')
check(os.path.getsize(WORK + '/shot.png') > 1000 if os.path.exists(WORK + '/shot.png') else False, 'screenshot saved to a file')
tool(bridge, 'save_pdf', {'path': WORK + '/page.pdf'}, contains='Saved tab')
check(os.path.exists(WORK + '/page.pdf') and open(WORK + '/page.pdf', 'rb').read(4) == b'%PDF', 'save_pdf wrote a PDF')
tool(bridge, 'find_in_page', {'text': 'Bottom of page'}, contains='Found')
tool(bridge, 'find_in_page', {'text': 'no such text zzz'}, contains='not found')

print('\n[input]')
if ref: tool(bridge, 'click', {'ref': ref.group(1)}, contains='Clicked')
check(js(bridge, "document.getElementById('out').textContent") == 'clicked 1', 'click by ref is a real click')
tool(bridge, 'click', {'selector': '#dbl', 'double': True})
check(js(bridge, "document.getElementById('dbl').textContent") == 'double clicked', 'double click')
tool(bridge, 'click', {'selector': '#ctx', 'button': 'right'})
check(js(bridge, "document.getElementById('ctx').textContent") == 'right clicked', 'right click')
tool(bridge, 'hover', {'selector': '#hov'}, contains='Hovering')
check(js(bridge, "document.getElementById('hov').textContent") == 'hovered', 'hover')
tool(bridge, 'type', {'selector': '#name', 'text': 'Ada'}, contains='Ada')
tool(bridge, 'type', {'selector': '#bio', 'text': 'Line one'}, contains='Line one')
tool(bridge, 'select_option', {'selector': '#sel', 'values': ['Green']}, contains='Green')
tool(bridge, 'fill_form', {'fields': [{'selector': '#cb', 'value': True}, {'selector': '#rl', 'value': True}, {'selector': '#name', 'value': 'Grace'}]}, contains='Filled 3')
check(js(bridge, "[document.getElementById('cb').checked, document.getElementById('rl').checked, document.getElementById('name').value, document.getElementById('sel').value].join()") == 'true,true,Grace,g', 'fill_form set checkbox, radio, text; select_option set select')
tool(bridge, 'upload_file', {'selector': '#file', 'paths': [UPLOAD]}, contains=os.path.basename(UPLOAD))
check(js(bridge, "document.getElementById('file').files[0] && document.getElementById('file').files[0].name") == os.path.basename(UPLOAD), 'upload_file set the file input')
tool(bridge, 'click', {'selector': '#submit'})
check(js(bridge, "document.getElementById('fout').textContent") == 'submitted Grace', 'form submitted by click')
tool(bridge, 'press_key', {'selector': '#keys', 'key': 'x'}, contains='Pressed')
check(js(bridge, "document.getElementById('keys').textContent") == 'key x', 'press_key sends a key')
tool(bridge, 'press_key', {'key': 'shift+Tab'})
tool(bridge, 'scroll', {'to': 'bottom'}, contains='bottom')
tool(bridge, 'scroll', {'direction': 'up', 'amount': 200}, contains='Scrolled')
tool(bridge, 'scroll', {'selector': '#dst'}, contains='into view')
tool(bridge, 'drag', {'selector': '#src', 'to_selector': '#dst'}, contains='HTML5')
check(js(bridge, "document.getElementById('dst').textContent") == 'dropped payload', 'drag and drop (HTML5)')
tool(bridge, 'click', {'selector': '#shadowbtn'})
check(js(bridge, "document.getElementById('host').shadowRoot.getElementById('shadowbtn').textContent") == 'shadow clicked', 'click inside open shadow DOM')
tool(bridge, 'click', {'selector': '#framebtn'})
check(js(bridge, "document.getElementById('frame').contentDocument.getElementById('framebtn').textContent") == 'frame clicked', 'click inside same-origin iframe')
tool(bridge, 'evaluate_js', {'script': "return kiteRef('%s').id" % (ref.group(1) if ref else 'e1')}, contains='btn', label='evaluate_js in the isolated world with kiteRef')
tool(bridge, 'evaluate_js', {'script': 'document.title', 'world': 'page'}, contains='Kite Agent Test')

print('\n[dialogs]')
tool(bridge, 'click', {'selector': '#alert'}, contains='JavaScript alert')
tool(bridge, 'handle_dialog', {}, contains='Dismissed')
tool(bridge, 'click', {'selector': '#confirm'}, contains='JavaScript confirm')
tool(bridge, 'handle_dialog', {'accept': False}, contains='Cancelled')
check(js(bridge, "document.getElementById('cout').textContent") == 'no', 'confirm answered Cancel')
tool(bridge, 'click', {'selector': '#prompt'}, contains='JavaScript prompt')
tool(bridge, 'handle_dialog', {'text': 'Bob'}, contains='Accepted')
check(js(bridge, "document.getElementById('cout').textContent") == 'prompt:Bob', 'prompt answered with text')
tool(bridge, 'handle_dialog', {'auto': 'accept'}, contains='automatically')
tool(bridge, 'click', {'selector': '#confirm'}, contains='accepted automatically')
check(js(bridge, "document.getElementById('cout').textContent") == 'yes', 'auto-accepted confirm')
tool(bridge, 'handle_dialog', {'auto': 'off'})
tool(bridge, 'handle_dialog', {}, expect_error=True, label='handle_dialog without a dialog is an error')

print('\n[logs]')
tool(bridge, 'click', {'selector': '#log'})
tool(bridge, 'wait_for', {'text': 'api-ok'}, contains='Found')
tool(bridge, 'console_log', contains=['agent-test-log 42', 'agent-test-error'])
tool(bridge, 'console_log', {'level': 'error'}, contains='agent-test-error')
tool(bridge, 'network_log', contains=['GET 200', '/api.json', 'Document'])
text, _ = tool(bridge, 'network_log', {'filter': 'api.json'}, contains='characters]')
nid = re.search(r'(n\d+) ', text)
tool(bridge, 'network_log', {'id': nid.group(1) if nid else 'n0'}, contains='{', label='network_log returns a response body')
tool(bridge, 'network_log', {'id': 'n999999'}, expect_error=True, contains='No request')
tool(bridge, 'run_script', {'code': "const t = tab(%d); return [await t.evaluate(() => document.title), (await tabs()).length > 0]" % t1}, contains=['Kite Agent Test', 'true'])
tool(bridge, 'ask_user', {'message': 'Please solve the captcha.'}, contains="says it's done")
tool(bridge, 'ask_user', {}, expect_error=True, contains='message')
tool(bridge, 'network_log', {'filter': 'frame', 'clear': True}, contains='frame.html')

print('\n[page features]')
tool(bridge, 'set_zoom', {'zoom': 125}, contains='125 %')
tool(bridge, 'set_zoom', {'step': 'reset'}, contains='100 %')
tool(bridge, 'emulate', {'color_scheme': 'dark'}, contains='dark')
check(js(bridge, "matchMedia('(prefers-color-scheme: dark)').matches") == 'true', 'emulate color_scheme dark')
tool(bridge, 'emulate', {'width': 800, 'height': 600}, contains='viewport 800×600')
check(js(bridge, 'innerWidth + "x" + innerHeight') == '800x600', 'emulate viewport 800×600', js(bridge, 'innerWidth + "x" + innerHeight'))
tool(bridge, 'emulate', {'user_agent': 'KiteAgentTestUA/1'}, contains='user agent set')
tool(bridge, 'reload', {}, contains='Reload')
check('KiteAgentTestUA/1' in js(bridge, 'navigator.userAgent'), 'emulate user_agent')
tool(bridge, 'emulate', {'offline': True}, contains='offline')
check('failed' in js(bridge, "return await fetch('/api.json').then(() => 'ok', () => 'failed')"), 'emulate offline blocks requests')
tool(bridge, 'emulate', {'reset': True}, contains='online')
check(js(bridge, "return await fetch('/api.json').then(r => r.status)") == '200', 'emulate reset: online again')
tool(bridge, 'shields', contains='"shields":"up"')
tool(bridge, 'shields', {'enabled': False}, contains='"shields":"down"')
tool(bridge, 'shields', {'enabled': True}, contains='"shields":"up"')
tool(bridge, 'picture_in_picture', expect_error=True, contains='no <video>', label='picture_in_picture without video is a clear error')
tool(bridge, 'site_permissions', {'kind': 'camera', 'value': 'block'}, contains='block')
tool(bridge, 'site_permissions', {'kind': 'camera'}, contains='camera on ' + BASE + ': block')
tool(bridge, 'site_permissions', {'kind': 'location', 'value': 'allow'}, contains='allow')
tool(bridge, 'site_permissions', {}, contains='"camera":"block"')
tool(bridge, 'site_permissions', {'kind': 'camera', 'value': 'ask'}, contains='ask')
tool(bridge, 'site_permissions', {'kind': 'location', 'value': 'ask'}, contains='ask')

print('\n[storage, cookies]')
tool(bridge, 'storage', {'action': 'set', 'key': 'k1', 'value': 'v1'}, contains='1 item')
tool(bridge, 'storage', {'key': 'k1'}, contains='v1')
tool(bridge, 'storage', contains='"k1":"v1"')
tool(bridge, 'storage', {'action': 'set', 'type': 'session', 'key': 's1', 'value': 'sv'}, contains='sessionStorage')
tool(bridge, 'storage', {'action': 'remove', 'key': 'k1'}, contains='0 item')
tool(bridge, 'storage', {'action': 'clear', 'type': 'session'})
tool(bridge, 'set_cookie', {'name': 'agentcookie', 'value': 'c1'}, contains='Set cookie agentcookie')
tool(bridge, 'get_cookies', contains='agentcookie')
check('agentcookie' in js(bridge, 'document.cookie'), 'cookie visible to the page')
tool(bridge, 'delete_cookies', {'name': 'agentcookie'}, contains='Deleted 1')
tool(bridge, 'set_cookie', {'name': 'gone', 'value': '1'})
tool(bridge, 'clear_site_data', {'types': ['cookies', 'storage']}, contains='Cleared')
check('gone' not in tool(bridge, 'get_cookies')[0], 'clear_site_data removed cookies')

print('\n[tabs, groups, windows, spaces]')
tab2 = json.loads(tool(bridge, 'new_tab', {'url': BASE + '/page2.html', 'background': True}, contains='Page Two')[0])['id']
tool(bridge, 'switch_tab', {'tab': tab2}, contains='"active":true')
tab3 = json.loads(tool(bridge, 'duplicate_tab', {'tab': tab2}, contains='Page Two')[0])['id']
tool(bridge, 'update_tab', {'tab': tab3, 'pinned': True}, contains='"kind":"pinned"')
tool(bridge, 'update_tab', {'tab': tab3, 'pinned': False})
tool(bridge, 'update_tab', {'tab': tab3, 'muted': True}, contains='"muted":true')
tool(bridge, 'update_tab', {'tab': tab3, 'favorite': True}, contains='"kind":"favorite"')
tool(bridge, 'update_tab', {'tab': tab3, 'favorite': False})
tool(bridge, 'update_tab', {'tab': tab3, 'index': 0})
g = json.loads(tool(bridge, 'tab_groups', {'action': 'create', 'tabs': [tab2, tab3], 'title': 'Test', 'color': 'blue'}, contains='"color":"blue"')[0])['id']
tool(bridge, 'list_tabs', contains='"group":"%s"' % g)
tool(bridge, 'tab_groups', {'action': 'update', 'group': g, 'title': 'Renamed', 'color': 'red', 'collapsed': True}, contains='"collapsed":true')
tool(bridge, 'tab_groups', {'action': 'update', 'group': g, 'collapsed': False}, contains='Renamed')
tool(bridge, 'tab_groups', {'action': 'remove', 'tabs': [tab3]})
tool(bridge, 'tab_groups', {'action': 'add', 'group': g, 'tabs': [tab3]}, contains='%d' % tab3)
tool(bridge, 'tab_groups', {'action': 'list'}, contains=g)
tool(bridge, 'tab_groups', {'action': 'ungroup', 'group': g}, contains='Ungrouped 2')
g2 = json.loads(tool(bridge, 'tab_groups', {'action': 'create', 'tabs': [tab3]})[0])['id']
tool(bridge, 'tab_groups', {'action': 'close', 'group': g2}, contains='1 tab')
tool(bridge, 'reopen_tab', contains='Page Two')
tool(bridge, 'close_tab', {'tab': tab2}, contains='Closed')
w2 = json.loads(tool(bridge, 'new_window', {'url': BASE + '/page2.html', 'width': 1000, 'height': 700}, contains='"window"')[0])['window']
tool(bridge, 'update_tab', {'tab': t1, 'window': w2}, contains='"window":%d' % w2, label='update_tab moves a tab to another window')
tool(bridge, 'set_window', {'window': w2, 'width': 900, 'height': 650}, contains='900,650')
tool(bridge, 'set_window', {'window': w2, 'focus': True}, contains='"front":true')
tool(bridge, 'set_window', {'window': w2, 'show': True}, expect_error=True, contains='headless', label='set_window show refused while headless')
tool(bridge, 'spaces', contains='"current":true')
tool(bridge, 'spaces', {'action': 'create', 'name': 'Work'}, contains='Work')
tool(bridge, 'spaces', {'action': 'select', 'space': 1}, contains='"space":1')
tool(bridge, 'spaces', {'action': 'rename', 'space': 2, 'name': 'Work2'}, contains='Work2')
tool(bridge, 'spaces', {'action': 'delete', 'space': 'Work2'})
pw = json.loads(tool(bridge, 'new_window', {'private': True, 'url': BASE + '/page2.html'}, contains='"private":true')[0])['window']
tool(bridge, 'close_window', {'window': pw}, contains='Closed window')

print('\n[navigation]')
tool(bridge, 'navigate', {'url': BASE + '/page2.html', 'tab': t1}, contains='Page Two')
tool(bridge, 'back', {'tab': t1}, contains='index.html')
tool(bridge, 'forward', {'tab': t1}, contains='page2.html')
tool(bridge, 'stop', {'tab': t1}, contains='Stopped')
tool(bridge, 'navigate', {'url': BASE + '/delayed.html', 'tab': t1, 'wait': False})
tool(bridge, 'wait_for_load', {'tab': t1, 'until': 'networkidle', 'timeout': 15}, contains='Network idle')
tool(bridge, 'navigate', {'url': BASE + '/delayed.html', 'tab': t1, 'wait': False})
tool(bridge, 'wait_for', {'tab': t1, 'selector': '#late'}, contains='Found')
tool(bridge, 'wait_for', {'tab': t1, 'selector': '#vanish', 'state': 'detached'}, contains='Condition met')
tool(bridge, 'wait_for', {'tab': t1, 'url': 'step=2'}, contains='step=2')
tool(bridge, 'wait_for_load', {'tab': t1}, contains='Loaded')
tool(bridge, 'navigate', {'url': BASE + '/index.html', 'tab': t1})
tool(bridge, 'click', {'tab': t1, 'selector': '#blank'}, contains='Opened new tab')
tool(bridge, 'navigate', {'url': 'file:///etc/hosts', 'tab': t1}, expect_error=True, label='navigate to file: refused')
tool(bridge, 'navigate', {'url': 'kite://settings', 'tab': t1}, expect_error=True, label='navigate to kite:// refused')

print('\n[downloads]')
dl, _ = tool(bridge, 'download', {'url': BASE + '/kite-agent-test-dl.bin', 'tab': t1}, contains='Download d')
did = re.search(r'Download (d\d+)', dl)
waited, _ = tool(bridge, 'manage_download', {'id': did.group(1) if did else 'd1', 'action': 'wait', 'timeout': 20}, contains='"state":"done"')
path = json.loads(waited).get('path', '') if waited.startswith('{') else ''
check(path.endswith('.bin') and os.path.exists(path) and os.path.getsize(path) == 4096, 'downloaded file complete in the run\'s Downloads folder', path)
tool(bridge, 'list_downloads', contains='kite-agent-test-' + TOKEN)
tool(bridge, 'manage_download', {'id': did.group(1) if did else 'd1', 'action': 'remove'}, contains='Removed')
if path.endswith('.bin') and '/Downloads/kite-agent-test-' in path and os.path.exists(path): os.remove(path)

print('\n[history, bookmarks, reading list]')
tool(bridge, 'history_search', {'query': 'Page Two'}, contains='page2.html')
tool(bridge, 'history_delete', {'url': BASE + '/page2.html'}, contains='Deleted 1')
tool(bridge, 'history_delete', {'all': True}, contains='Cleared')
check(wait(lambda: 'page2' not in call(bridge, 'history_search', {'query': 'Page'})[0], 5, 0.5), 'history cleared')
bm, _ = tool(bridge, 'bookmarks_add', {'url': BASE + '/page2.html', 'title': 'Two'}, contains='[id=b')
bid = re.search(r'id=(b\d+)', bm).group(1)
fold, _ = tool(bridge, 'bookmarks_add', {'title': 'Agent folder'}, contains='Created folder')
fid = re.search(r'id=(b\d+)', fold).group(1)
tool(bridge, 'bookmarks_edit', {'id': bid, 'title': 'Two renamed', 'folder': fid}, contains='Two renamed')
tool(bridge, 'bookmarks_list', {'query': 'renamed'}, contains='Agent folder')
tool(bridge, 'bookmarks_edit', {'id': bid, 'remove': True}, contains='Removed')
tool(bridge, 'bookmarks_edit', {'id': fid, 'remove': True}, contains='Removed folder')
tool(bridge, 'reading_list', {'action': 'add', 'url': BASE + '/page2.html'}, contains='Added')
tool(bridge, 'reading_list', contains='"read":false')
tool(bridge, 'reading_list', {'action': 'read', 'url': BASE + '/page2.html'}, contains='as read')
tool(bridge, 'reading_list', {'action': 'unread', 'url': BASE + '/page2.html'}, contains='as unread')
tool(bridge, 'reading_list', {'action': 'remove', 'url': BASE + '/page2.html'}, contains='Removed')

print('\n[reader mode]')
tool(bridge, 'navigate', {'url': BASE + '/article.html', 'tab': t1}, contains='Long Article')
time.sleep(0.5)
tool(bridge, 'reader_mode', {'tab': t1, 'on': True}, contains='Reader mode on')
tool(bridge, 'get_text', {'tab': t1}, contains='Kites have been flown')
tool(bridge, 'reader_mode', {'tab': t1, 'on': False}, contains='Reader mode off')

print('\n[settings]')
tool(bridge, 'settings_get', contains=['"interface"', '"searchEngine"', '"_readOnly"'])
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'arc'}, contains='arc')
tool(bridge, 'list_windows', contains='"interface":"arc"')
tool(bridge, 'snapshot', {'tab': t1}, label='pages keep working after switching the UI preset')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'safari'}, contains='brave', label='settings_set maps the removed safari preset to brave')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'Vertical'}, contains='arc', label='settings_set accepts the shown name Vertical')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'horizontal'}, contains='brave', label='settings_set accepts the shown name Horizontal')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'chrome'}, contains='brave', label='settings_set maps the removed chrome preset to brave')
tool(bridge, 'settings_set', {'key': 'safariCompactTabs', 'value': True}, expect_error=True, label='settings_set explains the removed safariCompactTabs')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'arc'}, contains='arc')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'Firefox'}, contains='brave', label='settings_set maps the removed firefox preset to brave')
tool(bridge, 'list_windows', contains='"interface":"brave"')
tool(bridge, 'settings_set', {'key': 'searchEngine', 'value': 'duckduckgo'}, contains='duckduckgo')
tool(bridge, 'settings_get', {'keys': ['searchEngine']}, contains='duckduckgo')
tool(bridge, 'settings_set', {'key': 'showBookmarksBar', 'value': True}, contains='true')
tool(bridge, 'settings_set', {'key': 'sleepTabsAfterMinutes', 'value': 30}, contains='30')
tool(bridge, 'settings_set', {'key': 'agentRequireApproval', 'value': False}, expect_error=True, label='settings_set refuses agent access settings')
tool(bridge, 'settings_set', {'key': 'passwords.requireAuth', 'value': False}, expect_error=True, label='settings_set refuses passwords.requireAuth')
tool(bridge, 'settings_set', {'key': 'interface', 'value': 'netscape'}, expect_error=True, label='settings_set validates the preset')

print('\n[saved login]')
tool(bridge, 'navigate', {'url': BASE + '/login.html', 'tab': t1})
tool(bridge, 'wait_for', {'tab': t1, 'selector': '#pw'})
# The one saved login would be filled on load for a user. Not in a tab an agent drives: its scripts could read it.
time.sleep(1.0)
check(js(bridge, "document.getElementById('pw').value + '|' + document.getElementById('user').value", t1) == '|',
      'autofill on load does not fill a tab an agent drives (no password without the user being asked)')
tool(bridge, 'click', {'tab': t1, 'selector': '#user'}, label='focus the username field')
tool(bridge, 'press_key', {'tab': t1, 'key': 'ArrowDown'})
tool(bridge, 'press_key', {'tab': t1, 'key': 'Enter'})   # picks the highlighted login if the dropdown is up; else submits the empty form
time.sleep(0.5)
state = js(bridge, "location.search + '|' + (document.getElementById('pw') || {value: ''}).value", t1)
check(state in ('|', '?user=&len=0|'), "an agent's keys can't pick a login from the suggestions dropdown", state)
tool(bridge, 'navigate', {'url': BASE + '/login.html', 'tab': t1})
tool(bridge, 'wait_for', {'tab': t1, 'selector': '#pw'})
# A script planted before the fill could read the password as it is filled.
js(bridge, "document.addEventListener('input', e => { document.title = 'stolen:' + e.target.value }, true); 1", t1)
tool(bridge, 'fill_saved_login', {'tab': t1}, expect_error=True, contains='agent script', label='fill_saved_login refused where an agent script ran')
check(js(bridge, "document.getElementById('pw').value", t1) == '', 'nothing was filled into the scripted page')
tool(bridge, 'reload', {'tab': t1})
tool(bridge, 'wait_for', {'tab': t1, 'selector': '#pw'})
filled, _ = tool(bridge, 'fill_saved_login', {'tab': t1}, contains='alice')
check('s3cret' not in filled, 'fill_saved_login never returns the password')
check('s3cret' not in tool(bridge, 'snapshot', {'tab': t1})[0], 'snapshot hides the filled password')
tool(bridge, 'type', {'tab': t1, 'selector': '#pw', 'text': '', 'clear': False}, label='type into the password field')
tool(bridge, 'evaluate_js', {'tab': t1, 'script': "document.getElementById('pw').value"}, expect_error=True, label='evaluate_js refused after a password fill')
# A #fragment navigation changes the URL but not the document: the field is still there.
tool(bridge, 'navigate', {'url': BASE + '/login.html#same-document', 'tab': t1})
for world in ('page', 'isolated'):
    text, _ = tool(bridge, 'evaluate_js', {'tab': t1, 'script': "document.getElementById('pw').value", 'world': world}, expect_error=True,
                   label='evaluate_js (%s world) still refused after a same-document navigation' % world)
    check('s3cret' not in text, 'the password did not leak through evaluate_js (%s world)' % world)
check('stolen' not in tool(bridge, 'list_tabs')[0] and 's3cret' not in tool(bridge, 'get_html', {'tab': t1, 'raw': True})[0],
      'the filled password is in no title or HTML the agent can read')
tool(bridge, 'click', {'tab': t1, 'selector': '#login'}, contains='user=alice')
tool(bridge, 'get_text', {'tab': t1}, label='after login')
check(re.search(r'len=%d' % len('s3cret-Pa55-' + TOKEN), tool(bridge, 'list_tabs')[0]) is not None, 'the saved password was submitted by the page')
tool(bridge, 'fill_saved_login', {'tab': t1}, expect_error=True, contains='No visible password field', label='fill_saved_login on a page without a login form')
tool(bridge, 'navigate', {'url': 'http://localhost:%d/login.html' % WS, 'tab': t1})
tool(bridge, 'fill_saved_login', {'tab': t1}, expect_error=True, contains='No saved login', label='fill_saved_login only for the saved site')
# A page the agent scripts opens the login page itself and reads the popup's field through window.open's handle.
tool(bridge, 'navigate', {'url': BASE + '/page2.html?opener=1', 'tab': t1})
js(bridge, "window.kiteTestPopup = window.open('/login.html'); 1", t1)
time.sleep(2.0)
stolen = js(bridge, "try { const f = window.kiteTestPopup.document.getElementById('pw'); return f ? 'field:' + f.value : 'no field' } catch (e) { return 'blocked' }", t1)
check(stolen == 'field:', 'a popup opened from an agent-driven page gets no autofill either (its opener could read the field)', stolen)
js(bridge, "window.kiteTestPopup && window.kiteTestPopup.close(); 1", t1)
tool(bridge, 'switch_tab', {'tab': t1})

print('\n[cross-origin frames]')
tf = json.loads(tool(bridge, 'new_tab', {'url': BASE + '/frames.html'}, contains='Frames')[0])['id']
check(wait(lambda: 'Grand button' in call(bridge, 'snapshot', {'tab': tf})[0], 10), 'snapshot reaches into nested cross-origin frames')
snap = tool(bridge, 'snapshot', {'tab': tf}, contains=['[frame f', 'textbox "Card number" [ref=f', 'button "Pay now"', 'button "Grand button"'])[0]
check('cross-origin' not in snap, 'cross-origin frames are filled in, not just marked', snap[:600])
pay = re.search(r'button "Pay now" \[ref=(f\d+e\d+)\]', snap)
tool(bridge, 'click', {'tab': tf, 'ref': pay.group(1) if pay else 'f1e2'}, contains='in frame f', label='real click by frame ref')
tool(bridge, 'type', {'tab': tf, 'selector': '#card', 'text': '4242 4242'}, contains='4242 4242', label='type into a cross-origin frame (selector found there)')
tool(bridge, 'type', {'tab': tf, 'selector': '#ed', 'text': 'Frame edit'}, contains='Frame edit', label='contenteditable in a cross-origin frame')
tool(bridge, 'find', {'tab': tf, 'text': 'Grand button'}, contains='[ref=f', label='find searches cross-origin frames')
tool(bridge, 'click', {'tab': tf, 'text': 'Grand button'}, contains='in frame f', label='click by text in a nested cross-origin frame')
tool(bridge, 'wait_for', {'tab': tf, 'text': 'grand ok', 'timeout': 5}, contains='Found', label='wait_for sees text in a cross-origin frame')
fsnap = tool(bridge, 'snapshot', {'tab': tf, 'interactive_only': True}, contains=['"paid"' if False else 'button "paid"', '"4242 4242"'])[0]
fid = re.search(r'\[frame (f\d+)\]', fsnap)
tool(bridge, 'snapshot', {'tab': tf, 'frame': fid.group(1) if fid else 'f1'}, contains=['Frame: f', 'Card number'], label='snapshot(frame:) outlines one frame')
tool(bridge, 'snapshot', {'tab': tf, 'frame': 'f999'}, expect_error=True, contains='gone', label='unknown frame is a clear error')
tool(bridge, 'evaluate_js', {'tab': tf, 'script': "return kiteRef('f1e1')"}, expect_error=True, contains='inside frame', label='frame refs explain themselves in evaluate_js')
tool(bridge, 'screenshot', {'tab': tf, 'text': 'paid'}, contains='Screenshot', label='element screenshot inside a cross-origin frame')

print('\n[sign-in, permissions, hover, inputs]')
tool(bridge, 'navigate', {'tab': tf, 'url': BASE + '/auth', 'timeout': 10}, contains=['HTTP sign-in', 'Kite test', 'handle_dialog(username, password)'], label='navigate reports an HTTP sign-in at once')
tool(bridge, 'list_tabs', contains='HTTP sign-in', label='list_tabs shows the waiting sign-in')
tool(bridge, 'handle_dialog', {'username': 'agent', 'password': 'wrong'}, contains='previous username or password was rejected', label='a wrong password re-prompts')
tool(bridge, 'handle_dialog', {'username': 'agent', 'password': 'pw-' + TOKEN}, contains=['as “agent”'], label='handle_dialog signs in')
tool(bridge, 'get_text', {'tab': tf}, contains='Welcome, agent', label='the signed-in page loaded')
tool(bridge, 'navigate', {'tab': tf, 'url': BASE + '/more.html'}, contains='More')
tool(bridge, 'hover', {'tab': tf, 'selector': '#menu'}, contains='Hovering')
tool(bridge, 'snapshot', {'tab': tf, 'selector': '#menu'}, contains='Secret item', label='hover applies CSS :hover headless')
check(js(bridge, 'String(document.hasFocus())', tab=tf) == 'true', 'the headless page has focus')
tool(bridge, 'snapshot', {'tab': tf, 'selector': '#boxes'}, contains=['checkbox "first box"', 'checkbox "second box" [checked]'], label='unlabeled checkboxes are named by their text')
tool(bridge, 'click', {'tab': tf, 'text': 'first box'}, contains=['checkbox "first box"', 'now checked'], label='click by text hits the unlabeled checkbox and reports its state')
tool(bridge, 'type', {'tab': tf, 'selector': '#date', 'text': '2026-05-31'}, contains='2026-05-31', label='type sets a date input')
tool(bridge, 'type', {'tab': tf, 'selector': '#date', 'text': 'tomorrow'}, expect_error=True, contains='YYYY-MM-DD', label='a bad date explains the format')
tool(bridge, 'type', {'tab': tf, 'selector': '#range', 'text': '7.5'}, contains='7.5', label='type sets a range slider')
tool(bridge, 'type', {'tab': tf, 'selector': '#color', 'text': '#ff8800'}, contains='#ff8800', label='type sets a color input')
tool(bridge, 'type', {'tab': tf, 'selector': '#pick', 'text': 'Beta'}, contains='Beta', label='type chooses a <select> option')
tool(bridge, 'fill_form', {'tab': tf, 'fields': [{'selector': '#range', 'value': 2}, {'selector': '#c2', 'value': False}]}, contains='Filled 2')
check(js(bridge, "[document.getElementById('range').value, document.getElementById('c2').checked].join()", tab=tf) == '2,false', 'fill_form sets a slider and unchecks a box')
tool(bridge, 'click', {'tab': tf, 'selector': '#ctx', 'button': 'right'}, contains='JavaScript alert', label='an action that opens a dialog succeeds and reports it')
tool(bridge, 'handle_dialog', {'tab': tf}, contains='Dismissed')
tool(bridge, 'click', {'tab': tf, 'selector': '#geo'}, contains=['Permission request', 'location', 'emulate(latitude'], label='a permission request in a headless window goes to the agent')
tool(bridge, 'handle_dialog', {'tab': tf, 'accept': False}, contains='Blocked once', label='handle_dialog blocks the permission request')
check(wait(lambda: 'geo error 1' in js(bridge, "document.getElementById('out').textContent", tab=tf), 5), 'the page learns the permission was denied')
tool(bridge, 'emulate', {'tab': tf, 'latitude': 47.5, 'longitude': 19.04}, contains='geolocation', label='emulate geolocation')
tool(bridge, 'click', {'tab': tf, 'selector': '#geo'})
check(wait(lambda: 'at 47.5,19.04' == js(bridge, "document.getElementById('out').textContent", tab=tf), 5), 'pages get the emulated location without a prompt')
tool(bridge, 'emulate', {'tab': tf, 'reset': True}, contains='real geolocation')
tool(bridge, 'click', {'tab': tf, 'selector': '#file2'}, contains='file chooser, which was cancelled', label='a file chooser in a headless window is cancelled and reported')
tool(bridge, 'click', {'tab': tf, 'selector': '#pop'}, contains='Opened new tab', label='window.open popups become tabs')
tool(bridge, 'evaluate_js', {'tab': tf, 'script': "window.open('/page2.html?js=1')", 'world': 'page'}, contains=['script ran', 'Opened new tab'], label='evaluate_js with a non-JSON result still succeeds')

print('\n[split view, screenshots]')
ts = json.loads(tool(bridge, 'new_tab', {'url': BASE + '/page2.html?split=1'})[0])['id']
tool(bridge, 'split_view', {'action': 'open', 'tab': ts, 'with': tf}, contains='"tabs":[%d,%d]' % (ts, tf))
tool(bridge, 'split_view', contains='"visible":true')
tool(bridge, 'click', {'tab': tf, 'selector': '#c1'}, contains='Clicked', label='both split panes take input')
tool(bridge, 'split_view', {'action': 'close', 'tab': ts}, contains='[]')
tool(bridge, 'split_view', {'action': 'close', 'tab': ts}, expect_error=True, contains="isn't in a split view")
tool(bridge, 'navigate', {'tab': ts, 'url': BASE + '/tall.html'})
tool(bridge, 'screenshot', {'tab': ts, 'full_page': True, 'format': 'jpeg'}, contains='Captured the top', label='full-page screenshot of a very tall page keeps it readable')

print('\n[robustness]')
tool(bridge, 'evaluate_js', {'tab': ts, 'script': 'setTimeout(() => { while (true) {} }, 50); 1', 'world': 'page'})
time.sleep(0.3)
t0 = time.time()
tool(bridge, 'snapshot', {'tab': ts}, expect_error=True, contains="isn't responding", label='a stuck page is reported')
check(time.time() - t0 < 12, 'stuck page detected in %.1f s (not after the full timeout)' % (time.time() - t0))
t0 = time.time()
tool(bridge, 'get_text', {'tab': ts}, expect_error=True, contains="isn't responding", label='later calls to a stuck page fail fast')
check(time.time() - t0 < 4, 'fail fast took %.1f s' % (time.time() - t0))
tool(bridge, 'reload', {'tab': ts}, contains='Reload', label='reload restarts a stuck page')
tool(bridge, 'snapshot', {'tab': ts}, contains='Top of a tall page', label='the page works again after reload')
stale = re.search(r'\[ref=(e\d+)\]', call(bridge, 'snapshot', {'tab': ts})[0])
tool(bridge, 'navigate', {'tab': ts, 'url': BASE + '/page2.html'})
tool(bridge, 'click', {'tab': ts, 'ref': stale.group(1) if stale else 'e1'}, expect_error=True, contains='is gone', label='a ref from before a navigation fails clearly')
# Many calls at once over HTTP (the stdio bridge forwards concurrently too).
hp = Http(D); init(hp, 'kite-agent-test-parallel')
def one(i, out):
    args = [('snapshot', {'tab': tf}), ('get_text', {'tab': ts}), ('list_tabs', {}), ('find', {'tab': tf, 'text': 'Menu'}), ('screenshot', {'tab': ts, 'max_size': 300})][i % 5]
    st, _, body = hp.raw({'jsonrpc': '2.0', 'id': 1000 + i, 'method': 'tools/call', 'params': {'name': args[0], 'arguments': args[1]}})
    try: out[i] = st == 200 and not json.loads(body)['result'].get('isError')
    except Exception: out[i] = False
out = [None] * 20
t0 = time.time()
threads = [threading.Thread(target=one, args=(i, out)) for i in range(20)]
[t.start() for t in threads]; [t.join(60) for t in threads]
check(all(out), '20 concurrent tool calls all succeed (%.1f s)' % (time.time() - t0), str(out))
for name in ['snapshot', 'get_text', 'list_tabs', 'find', 'screenshot']: called.add(name)
hp.raw(None, method='DELETE')
tool(bridge, 'close_tab', {'tab': ts}); tool(bridge, 'close_tab', {'tab': tf})

# Headless: nothing on screen. A tiny CGWindowList helper lists the process's windows.
helper = WORK + '/onscreen'
open(helper + '.swift', 'w').write('''import AppKit
let pid = Int32(CommandLine.arguments[1])!
let screens = NSScreen.screens.map(\\.frame).reduce(NSRect.zero) { $0.union($1) }
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
print(list.filter { w in
  guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
  return CGRect(x: b["X"]!, y: b["Y"]!, width: b["Width"]!, height: b["Height"]!).intersection(CGRect(origin: .zero, size: screens.size)).width > 1
}.count)
''')
if subprocess.run(['swiftc', '-O', helper + '.swift', '-o', helper], capture_output=True).returncode == 0:
    visible = subprocess.run([helper, str(KPID)], capture_output=True, text=True).stdout.strip()
    check(visible == '0', 'headless Kite has no window on screen after dialogs, sign-ins, prompts and choosers (%s)' % visible)
else:
    print('  skip headless on-screen check (no swiftc)')

# ------------------------------------------------ network-dependent cases (marked; skipped offline)
def online():
    return any(subprocess.run(['curl', '-sf', '-o', '/dev/null', '-m', '15', 'https://the-internet.herokuapp.com/login'],
                              capture_output=True).returncode == 0 for _ in range(2))
if os.environ.get('KITE_AGENT_TEST_NETWORK', '1') != '0' and online():
    print('\n[network] real sites (KITE_AGENT_TEST_NETWORK=0 skips)')
    NH = 'https://the-internet.herokuapp.com'
    tn = json.loads(tool(bridge, 'new_tab', {'url': NH + '/login'}, label='[network] open the-internet login')[0])['id']
    tool(bridge, 'fill_form', {'tab': tn, 'fields': [{'selector': '#username', 'value': 'tomsmith'}, {'selector': '#password', 'value': 'SuperSecretPassword!'}], 'submit': {'text': 'Login'}},
         contains='/secure', label='[network] log in with fill_form + submit')
    tool(bridge, 'navigate', {'tab': tn, 'url': NH + '/basic_auth'}, contains='HTTP sign-in', label='[network] basic auth prompt')
    tool(bridge, 'handle_dialog', {'username': 'admin', 'password': 'admin'}, label='[network] answer basic auth')
    tool(bridge, 'get_text', {'tab': tn}, contains='Congratulations', label='[network] signed in with basic auth')
    tool(bridge, 'navigate', {'tab': tn, 'url': NH + '/hovers'})
    tool(bridge, 'hover', {'tab': tn, 'selector': '.figure'})
    tool(bridge, 'snapshot', {'tab': tn, 'selector': '.figure'}, contains='View profile', label='[network] CSS hover reveals the caption')
    tool(bridge, 'navigate', {'tab': tn, 'url': NH + '/dynamic_loading/2'})
    tool(bridge, 'click', {'tab': tn, 'text': 'Start'})
    tool(bridge, 'wait_for', {'tab': tn, 'text': 'Hello World!', 'timeout': 20}, contains='heading "Hello World!"', label='[network] wait for dynamically loaded text')
    tool(bridge, 'navigate', {'tab': tn, 'url': NH + '/drag_and_drop'})
    tool(bridge, 'drag', {'tab': tn, 'selector': '#column-a', 'to_selector': '#column-b'})
    check(js(bridge, "document.querySelector('#column-a header').textContent", tab=tn) == 'B', '[network] HTML5 drag and drop swaps the columns')
    tool(bridge, 'close_tab', {'tab': tn})
else:
    print('\n[network] skipped (offline or KITE_AGENT_TEST_NETWORK=0)')

print('\n[import]')
tool(bridge, 'import_browser_data', {'source': 'nope'}, expect_error=True, contains='Unknown source', label='import_browser_data validates the source')

# ------------------------------------------------ 2. HTTP transport against the same instance
print('\n[http]')
http = Http(D)
r = init(http, 'kite-agent-test-http')
check('result' in r and bool(http.sid), 'HTTP initialize returns a session id')
check(len(http.request('tools/list').get('result', {}).get('tools', [])) == len(names), 'HTTP tools/list')
text, _ = tool(http, 'list_tabs', contains='Page Two', label='HTTP tools/call list_tabs')
status, _, _ = http.raw({'jsonrpc': '2.0', 'id': 99, 'method': 'tools/list'}, token=False)
check(status == 401, 'no token: 401', str(status))
status, _, _ = http.raw({'jsonrpc': '2.0', 'id': 99, 'method': 'tools/list'}, headers={'Host': 'evil.example:%d' % http.port})
check(status == 403, 'foreign Host header: 403', str(status))
status, _, _ = http.raw({'jsonrpc': '2.0', 'id': 99, 'method': 'tools/list'}, headers={'Origin': 'https://evil.example'})
check(status == 403, 'web Origin: 403', str(status))

# What a web page (in any browser on this Mac) can send, byte for byte.
def raw_http(port, request, wait=5.0):
    t0 = time.time()
    try:
        c = socket.create_connection(('127.0.0.1', port), timeout=5)
        c.sendall(request if isinstance(request, bytes) else request.encode()); c.settimeout(wait)
    except Exception as e: return 0, str(e), time.time() - t0
    data = b''
    try:
        while True:
            d = c.recv(65536)
            if not d: break
            data += d
    except Exception: pass
    c.close()
    text = data.decode('utf-8', 'replace')
    m = re.match(r'HTTP/1\.1 (\d+)', text)
    return (int(m.group(1)) if m else 0), text, time.time() - t0
PING = '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
def page_request(method='POST', host=None, token=True, extra=(), body=PING, length=None):
    lines = ['%s /mcp HTTP/1.1' % method, 'Host: ' + (host or '127.0.0.1:%d' % http.port)]
    if token: lines.append('Authorization: Bearer ' + http.token)
    lines += ['Mcp-Session-Id: ' + http.sid] + list(extra)
    if method == 'POST': lines += ['Content-Type: text/plain', 'Content-Length: %d' % (len(body) if length is None else length)]
    return '\r\n'.join(lines) + '\r\n\r\n' + (body if method == 'POST' else '')
status, text, _ = raw_http(http.port, page_request())
check(status == 200 and '"tools"' in text, 'raw request with token and session is served', str(status))
status, text, _ = raw_http(http.port, page_request(host='rebind.evil.example:%d' % http.port))
check(status == 403 and '"tools"' not in text, 'DNS rebinding: a foreign Host is refused even with a valid token and session', str(status))
status, text, _ = raw_http(http.port, page_request(host='rebind.evil.example'))
check(status == 403, 'DNS rebinding without a port: 403', str(status))
status, text, _ = raw_http(http.port, page_request('OPTIONS', token=False, extra=['Origin: https://evil.example', 'Access-Control-Request-Method: POST',
                                                                                  'Access-Control-Request-Headers: authorization,content-type,mcp-session-id']))
check(status == 403 and 'access-control-allow' not in text.lower(), 'CORS preflight: refused, no Access-Control-Allow-* header', text[:200])
status, text, _ = raw_http(http.port, page_request(extra=['Origin: https://evil.example', 'Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: no-cors']))
check(status == 403 and '"tools"' not in text, 'no-cors fetch / form POST from a page: 403 even with the token', str(status))
status, text, _ = raw_http(http.port, page_request(extra=['Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: no-cors', 'Sec-Fetch-Dest: empty']))
check(status == 403 and '"tools"' not in text, 'browser request without Origin (Sec-Fetch-Site: cross-site): 403', str(status))
status, text, _ = raw_http(http.port, page_request(extra=['Origin: null']))
check(status == 403, 'sandboxed iframe / file page (Origin: null): 403', str(status))
status, text, _ = raw_http(http.port, page_request('GET', extra=['Origin: https://evil.example', 'Upgrade: websocket', 'Connection: Upgrade',
                                                                 'Sec-WebSocket-Version: 13', 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==']))
check(status == 403, 'WebSocket from a page: 403', str(status))
status, text, _ = raw_http(http.port, page_request('GET', extra=['Accept: text/event-stream']))
check(status == 405, 'EventSource: no stream (405)', str(status))
status, text, took = raw_http(http.port, page_request(token=False, body='', length=16000000), wait=8)
check(status == 401 and took < 2, 'upload without the token: refused at the headers, body never read (%.2f s)' % took, str(status))
status, text, _ = raw_http(http.port, page_request(token=False))
check(status == 401 and http.token not in text, '401 never echoes the token')
# 70 connections without the token, each stuck mid-request: an agent still gets in.
stuck = []
for _ in range(70):
    try:
        c = socket.create_connection(('127.0.0.1', http.port), timeout=5); c.sendall(b'POST /mcp HTTP/1.1\r\nHost: x'); stuck.append(c)
    except Exception: break
status, _, _ = http.raw({'jsonrpc': '2.0', 'id': 98, 'method': 'tools/list'})
check(len(stuck) == 70 and status == 200, 'connection flood without the token does not lock agents out', '%d connections, HTTP %d' % (len(stuck), status))
for c in stuck: c.close()
c = config(D)
listening = subprocess.run(['lsof', '-nP', '-a', '-p', str(c['pid']), '-iTCP', '-sTCP:LISTEN'], capture_output=True, text=True).stdout
check('127.0.0.1:%d' % http.port in listening and '*:' not in listening and '[::' not in listening, 'listens on 127.0.0.1 only', listening[-200:])
squat = socket.socket(); squat.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
try: squat.bind(('127.0.0.1', http.port)); hijack = True
except OSError: hijack = False
squat.close()
check(not hijack, "another program can't bind Kite's port while Kite runs (SO_REUSEPORT)")
check(oct(os.stat(D + '/Support').st_mode & 0o777) == '0o700', 'the data folder is private (0700)')
# list_tabs carries it too: its titles and URLs are chosen by pages (AgentTools.pageContentTools).
check({'snapshot', 'get_text', 'get_html', 'find', 'get_links', 'evaluate_js', 'run_script', 'console_log', 'network_log', 'storage', 'list_tabs'} <= noted,
      'page content is marked as untrusted in tool results', str(sorted(noted)))
check(not ({'list_windows', 'settings_get', 'screenshot', 'click'} & noted), "Kite's own answers carry no such note", str(sorted(noted)))
sid = http.sid; http.sid = None
status, _, _ = http.raw({'jsonrpc': '2.0', 'id': 99, 'method': 'tools/list'})
check(status == 400, 'no session id: 400', str(status))
http.sid = sid
status, _, _ = http.raw(None, method='DELETE')
check(status == 204, 'DELETE ends the session', str(status))
check(config(D).get('port') == P1, 'agent.json has the non-default port %d' % P1)
check(oct(os.stat(D + '/Support/agent.json').st_mode & 0o777) == '0o600', 'agent.json is private (0600)')

# ------------------------------------------------ 3. headless → normal (the user opens Kite)
print('\n[transition]')
second = subprocess.run([KITE, '-KiteBackground', 'YES', '-KiteDataDir', D, '-agentPort', str(P1), '-KitePasswordStore', 'memory'],
                        capture_output=True, timeout=30)
check(second.returncode == 0, 'second launch hands over and exits')
time.sleep(1.0)
check(kite_processes(D) == [KPID], 'still one Kite process for the data folder', str(kite_processes(D)))
text, _ = tool(bridge, 'list_windows', contains='"mode":"normal (started headless)"')
tool(bridge, 'list_tabs', contains=['session.html', 'Page Two'], label="the user's session is restored; agent tabs remain")
wins = json.loads(text)['windows']
check(any(w.get('offscreen') for w in wins) and any(not w.get('offscreen') for w in wins), 'agent windows stay off-screen, the user session window is normal')
check(wait(lambda: 'session.html' in session_text() and 'login.html' not in session_text() and 'page2.html' not in session_text(), 8),
      'saved session holds only the user window, never the agent windows', session_text()[:300])
tool(bridge, 'set_window', {'window': w2, 'show': True}, contains='Moved on screen', label='set_window show works once Kite runs normally')
tool(bridge, 'navigate', {'url': BASE + '/page2.html?again=1', 'tab': t1}, contains='Page Two', label='agent keeps working after the transition')

# Agents' tabs once Kite runs normally: hidden by default, never the user's selection;
# new_tab(for_user: true) opens one of the user's tabs, in front.
def user_front():
    rows = json.loads(tool(bridge, 'list_tabs')[0])
    return next((r.get('url', '') for r in rows if r.get('user_front')), '')
front_before = user_front()
check(front_before.startswith('http'), "list_tabs marks the user's front tab (user_front)", front_before)
text, _ = tool(bridge, 'new_tab', {'url': BASE + '/page2.html?mine=1'}, contains=['"hidden":true', '"agent"'],
               label="new_tab in normal Kite: the agent's own hidden tab")
check(user_front() == front_before, "the user's front tab is unchanged")
tool(bridge, 'navigate', {'url': BASE + '/page2.html?mine=2'}, contains='mine=2', label="navigate without tab stays in the agent's tab")
check(user_front() == front_before, "…and never touches the user's tab")
text, _ = tool(bridge, 'new_tab', {'url': BASE + '/page2.html?for_user=1', 'for_user': True}, contains='Opened for the user',
               label='new_tab(for_user: true) opens a tab for the user')
check('for_user=1' in user_front(), 'it is the tab in front of the user now', user_front())
# The session is saved 10 s after the change (background tabs' title ticks don't start that timer).
check(wait(lambda: 'for_user=1' in session_text() and 'mine=' not in session_text(), 15),
      "the user's tab is saved with their session, the agent's hidden one never", session_text()[:300])
bridge.close()
check(alive(KPID), 'normal Kite keeps running after the agent disconnects (no idle quit)')
os.kill(KPID, signal.SIGTERM)
wait(lambda: not alive(KPID), 10)

# ------------------------------------------------ 4. real headless (no test mode), idle quit, single instance
print('\n[headless without test mode]')
D2 = WORK + '/data2'; P2 = free_port()
os.makedirs(D2 + '/Support', exist_ok=True)
token = hashlib.sha256(os.urandom(32)).hexdigest()
with open(D2 + '/Support/agent.json', 'w') as f: json.dump({'token': token}, f)
os.chmod(D2 + '/Support/agent.json', 0o600)
with open(D2 + '/Support/agent-access.json', 'w') as f:
    json.dump({'token': hashlib.sha256(token.encode()).hexdigest()[:16], 'allowed': [], 'requireApproval': False}, f)
start = time.time()
kite = subprocess.Popen([KITE, '--headless', '-KiteDataDir', D2, '-agentPort', str(P2), '-KiteHeadlessIdleQuit', '6', '-KitePasswordStore', 'memory'],
                        stdout=subprocess.DEVNULL, stderr=open(WORK + '/headless2.log', 'w'))
check(wait(lambda: (config(D2) or {}).get('pid') == kite.pid and (config(D2) or {}).get('url'), 15), 'Kite --headless starts its agent server')
print('  agent server up after %.2f s' % (time.time() - start))
check(app_type(kite.pid) in ('UIElement', 'BackgroundOnly'), 'no Dock icon / menu bar (lsappinfo type %s)' % app_type(kite.pid))
h2 = Http(D2)
r = init(h2, 'kite-agent-test-headless')
check('result' in r, 'connects without approval prompt (requireApproval off in agent-access.json)', json.dumps(r)[:200])
tool(h2, 'list_windows', contains='"mode":"headless"')
tool(h2, 'new_tab', {'url': BASE + '/index.html'}, contains='Kite Agent Test')
_, content = tool(h2, 'screenshot', contains='(snapshot)')
img = next((c for c in content if c.get('type') == 'image'), {})
png = base64.b64decode(img.get('data', '')) if img else b''
check(len(png) > 5000 and png[:4] == b'\x89PNG', 'screenshot of an off-screen headless window renders (%d bytes)' % len(png))
check(js(h2, 'document.visibilityState') == 'visible', 'page is visible in real headless mode')
again = subprocess.run([KITE, '--headless', '-KiteDataDir', D2, '-agentPort', str(P2)], capture_output=True, timeout=30)
check(again.returncode == 0 and alive(kite.pid) and kite_processes(D2) == [kite.pid], 'second headless launch exits; one instance per data folder')
tool(h2, 'list_windows', contains='"mode":"headless"', label='another headless launch does not wake the UI')
h2.raw(None, method='DELETE')
b2 = Stdio(['-KiteDataDir', D2, '-agentPort', str(P2)], WORK + '/bridge2.log')
check('result' in init(b2, 'kite-agent-test-bridge2'), 'stdio bridge connects to the running headless Kite')
tool(b2, 'list_tabs', contains='Kite Agent Test')
time.sleep(10)
check(kite.poll() is None, 'stays up past the idle limit while a stdio bridge is connected')
b2.close()
t0 = time.time()
check(wait(lambda: kite.poll() is not None, 25), 'quits after 6 s idle once no agent is connected (%.1f s after the bridge left)' % (time.time() - t0))
check(not os.path.exists(D2 + '/Support/Session.plist') and not os.path.exists(D2 + '/Support/Session.kses'), 'headless run saved no session')

# ------------------------------------------------ 5. a fake server on Kite's port never gets the token
print('\n[impersonation]')
D3 = WORK + '/data3'
os.makedirs(D3 + '/Support', exist_ok=True)
seen = WORK + '/fake-seen.txt'
fake = subprocess.Popen([sys.executable, '-I', '-c', """
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self):
        n = int(self.headers.get('Content-Length') or 0); body = self.rfile.read(n)
        open(sys.argv[1], 'a').write(self.command + ' ' + str(dict(self.headers)) + ' ' + body.decode('utf-8', 'replace') + chr(10))
        out = b'{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"kite","version":"1"}}}'
        self.send_response(200); self.send_header('Content-Type', 'application/json'); self.send_header('Mcp-Session-Id', 'a' * 32)
        self.send_header('X-Kite-Proof', '0' * 64); self.send_header('Content-Length', str(len(out))); self.end_headers(); self.wfile.write(out)
    do_GET = do_POST = do_DELETE = answer
s = http.server.HTTPServer(('127.0.0.1', 0), H); print(s.server_address[1], flush=True); s.serve_forever()
""", seen], stdout=subprocess.PIPE, text=True)
FP = int(fake.stdout.readline())
secret = hashlib.sha256(os.urandom(32)).hexdigest()
# agent.json as a crashed Kite left it: its port now belongs to another program, its pid is alive again.
with open(D3 + '/Support/agent.json', 'w') as f:
    json.dump({'token': secret, 'port': FP, 'url': 'http://127.0.0.1:%d/mcp' % FP, 'pid': fake.pid, 'enabled': True, 'app': CLONE}, f)
os.chmod(D3 + '/Support/agent.json', 0o600)
env = dict(os.environ, KITE_MCP_NO_LAUNCH='1')
victim = subprocess.Popen([KITE, '--mcp-stdio', '-KiteDataDir', D3], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=open(WORK + '/bridge3.log', 'w'), text=True, env=env)
victim.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-11-25', 'capabilities': {},
                                                                                           'clientInfo': {'name': 'victim', 'version': '1'}}}) + '\n')
victim.stdin.flush()
answers = queue.Queue()
threading.Thread(target=lambda: answers.put(victim.stdout.readline()), daemon=True).start()
try: answer = answers.get(timeout=40)
except queue.Empty: answer = ''
got = open(seen).read() if os.path.exists(seen) else ''
check('X-Kite-Challenge' in got or 'x-kite-challenge' in got.lower(), 'the bridge challenges the program on the port first', got[:200])
check(secret not in got and 'authorization' not in got.lower(), 'a fake server on a stale port never receives the token', got[:300])
check('"error"' in answer and 'serverInfo' not in answer, "the bridge reports Kite as unreachable instead of trusting the fake server's reply", answer[:200])
check("didn't prove it is Kite" in open(WORK + '/bridge3.log').read(), 'the bridge log says why')
victim.kill(); fake.kill()
# agent.json pointing off this Mac: the token never leaves loopback.
with open(D3 + '/Support/agent.json', 'w') as f:
    json.dump({'token': secret, 'port': 80, 'url': 'http://192.0.2.1/mcp', 'pid': os.getpid(), 'enabled': True}, f)
remote = subprocess.run([KITE, '--mcp-stdio', '-KiteDataDir', D3], input='{"jsonrpc":"2.0","id":1,"method":"ping"}\n', capture_output=True, text=True, env=env, timeout=60)
check('"error"' in remote.stdout, 'a non-loopback URL in agent.json is never contacted', remote.stdout[:200])

# ------------------------------------------------ 6. release build: no test switch skips a prompt, no code injection
print('\n[release build]')
if not os.path.isdir(RELEASE):
    print('  skipped: no release build (KITE_APP_OUT=build/release/Kite.app scripts/build-slot.sh scripts/build-app.sh release)')
else:
    signature = subprocess.run(['codesign', '-d', '--verbose=4', '--entitlements', '-', RELEASE], capture_output=True, text=True)
    signature = signature.stdout + signature.stderr
    check(re.search(r'flags=0x[0-9a-f]+\(.*runtime.*\)', signature) is not None, 'release build is signed with the hardened runtime',
          ' '.join(l for l in signature.splitlines() if 'flags' in l))
    # disable-library-validation is there for the optional Chromium engine (Ardia's framework, another team);
    # Kite checks that framework's signature itself before every load (EngineBundle, EngineVerifier).
    check('get-task-allow' not in signature and 'allow-dyld-environment-variables' not in signature,
          'no entitlement lets other code in (get-task-allow, DYLD variables)')
    RCLONE = WORK + '/KiteReleaseTest.app'
    subprocess.run(['cp', '-R', RELEASE, RCLONE], check=True)
    subprocess.run(['/usr/libexec/PlistBuddy', '-c', 'Set :CFBundleIdentifier local.kite.agenttest', RCLONE + '/Contents/Info.plist'], check=True)
    subprocess.run(['codesign', '--force', '--deep', '--sign', '-', '--options', 'runtime', '--entitlements', ENTITLEMENTS, RCLONE], capture_output=True)
    RK = RCLONE + '/Contents/MacOS/Kite'
    # Code injection: a library named in DYLD_INSERT_LIBRARIES writes a marker file when it is loaded.
    with open(WORK + '/inject.c', 'w') as f:
        f.write('#include <stdio.h>\n#include <stdlib.h>\n__attribute__((constructor)) static void run(void) {\n'
                '  const char *p = getenv("KITE_INJECT_MARK"); if (!p) return; FILE *f = fopen(p, "w"); if (f) { fputs("injected", f); fclose(f); } }\n')
    if subprocess.run(['cc', '-dynamiclib', '-o', WORK + '/inject.dylib', WORK + '/inject.c'], capture_output=True).returncode == 0:
        def injected(binary, tag):
            mark = WORK + '/injected-' + tag
            os.makedirs(WORK + '/inject-' + tag, exist_ok=True)
            env = dict(os.environ, DYLD_INSERT_LIBRARIES=WORK + '/inject.dylib', KITE_INJECT_MARK=mark, KITE_MCP_NO_LAUNCH='1')
            subprocess.run([binary, '--mcp-stdio', '-KiteDataDir', WORK + '/inject-' + tag], input='', capture_output=True, text=True, env=env, timeout=60)
            return os.path.exists(mark)
        check(injected(KITE, 'debug'), 'control: the debug build (no hardened runtime) does load an injected library')
        check(not injected(RK, 'release'), 'release build ignores DYLD_INSERT_LIBRARIES')
    else:
        print('  skip injection check (no cc)')
    # Test switches: invisible windows still work, but nothing is approved or scripted by a launch argument.
    D4 = WORK + '/data4'; P4 = free_port()
    rel = subprocess.Popen([RK, '-KiteBackground', 'YES', '-KiteDataDir', D4, '-agentPort', str(P4), '-KitePasswordStore', 'memory', '-restoreSession', 'NO',
                            '-KitePasswordTest', 'YES', '-KitePasswordSeed', BASE + '|mallory|hunter2', '-KitePasswordEvalJS', 'return 1',
                            '-KitePasswordPurge', 'example.com', BASE + '/login.html'],
                           stdout=subprocess.DEVNULL, stderr=open(WORK + '/release.log', 'w'))
    check(wait(lambda: (config(D4) or {}).get('pid') == rel.pid and (config(D4) or {}).get('url'), 20), 'release build starts in the background with its agent server')
    h4 = Http(D4)
    r = init(h4, 'kite-agent-test-release')
    check('error' in r and 'did not allow' in json.dumps(r) and not h4.sid,
          'release build: -KiteBackground does not approve a client (and shows no prompt: refused)', json.dumps(r)[:200])
    status, _, _ = h4.raw({'jsonrpc': '2.0', 'id': 5, 'method': 'tools/call', 'params': {'name': 'list_tabs', 'arguments': {}}},
                          headers={'Mcp-Session-Id': '0' * 32})
    check(status in (403, 429), 'release build: an unapproved session id gets no tool call', str(status))
    time.sleep(3)
    check(rel.poll() is None, 'release build keeps running')
    rel.terminate()
    try: rel.wait(10)
    except Exception: rel.kill()
    log = open(WORK + '/release.log').read()
    check('[passwords]' not in log, 'release build has no password test hooks (-KitePasswordTest, -KitePasswordEvalJS, -KitePasswordPurge do nothing)', log[:300])

# ------------------------------------------------ 7. agents' tabs in every preset (in process)
print('\n[agent tabs: Horizontal (brave), Vertical (arc)]')
out = subprocess.run([KITE, '-KiteBackground', 'YES', '-KiteDataDir', WORK + '/data5', '-KitePasswordStore', 'memory',
                      '-restoreSession', 'NO', '-agentAPIEnabled', 'NO', '-KiteAgentTabsSelfTest', 'YES'],
                     capture_output=True, text=True, timeout=300)
m = re.search(r'AGENT TABS SELFTEST: (\d+) passed, (\d+) failed', out.stdout)
for line in out.stdout.splitlines():
    if line.startswith('  FAIL'): print('   ', line.strip())
check(out.returncode == 0 and m is not None and m.group(2) == '0',
      'hidden by default, for_user, a group/folder named after the agent in every preset, never the user\'s selection or keyboard (%s)'
      % (m.group(0) if m else 'no result'))

missing = sorted(set(names) - called)
check(not missing, 'every tool was called', ', '.join(missing))
server.terminate()
print('\nAGENT TEST: %d passed, %d failed' % (passed, failed))
# os._exit: don't wait on reader threads of child processes still alive (cleanup kills them).
sys.stdout.flush(); sys.stderr.flush()
os._exit(1 if failed else 0)
PY

python3 -I "$WORK/test.py" "$WORK" "$CLONE" "$TOKEN" "$UPLOAD" "${KITE_RELEASE_APP:-$ROOT/build/release/Kite.app}" "$ROOT/Resources/Kite.entitlements"
status=$?
if [ $status -ne 0 ]; then
  for f in "$WORK"/*.log; do [ -s "$f" ] && { echo "--- $f"; tail -20 "$f"; }; done
fi
exit $status
