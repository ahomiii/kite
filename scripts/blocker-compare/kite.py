#!/usr/bin/env python3
"""Kite side of the ad-blocker comparison (NETWORK: loads real sites).

Starts the debug Kite headless with its own data dir (-KiteDataDir), drives it through
the agent API (MCP over loopback HTTP), loads each URL, waits for network idle and runs
measure.js in the page world. Prints one JSON line per URL.

  python3 -I scripts/blocker-compare/kite.py [--off] [--data DIR] [--settle S] URL...

--off: Kite with ad blocking turned off (-adBlocking NO), for the baseline and timings.
--data DIR: reuse a data dir (compiled lists stay cached: warm launch).
"""
import hashlib, json, os, signal, socket, subprocess, sys, tempfile, time, urllib.request, urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
KITE = os.environ.get('KITE_APP', ROOT + '/build/Kite.app') + '/Contents/MacOS/Kite'
MEASURE = '\n'.join(l for l in open(HERE + '/measure.js').read().splitlines() if not l.startswith('//'))

args = sys.argv[1:]
off = '--off' in args
data = None
settle = 4.0
extra = []
custom_js = None
urls = []
i = 0
while i < len(args):
    a = args[i]
    if a == '--off': pass
    elif a == '--data': data = args[i + 1]; i += 1
    elif a == '--settle': settle = float(args[i + 1]); i += 1
    elif a == '--arg': extra += args[i + 1].split(); i += 1
    elif a == '--js': custom_js = args[i + 1]; i += 1
    elif a == '--js-file': custom_js = '\n'.join(l for l in open(args[i + 1]).read().splitlines() if not l.startswith('//')); i += 1
    else: urls.append(a)
    i += 1

data = data or tempfile.mkdtemp(prefix='kite-blocker-compare.')
os.makedirs(data + '/Support', exist_ok=True)
s = socket.socket(); s.bind(('127.0.0.1', 0)); port = s.getsockname()[1]; s.close()
cfg = data + '/Support/agent.json'
token = None
if os.path.exists(cfg):
    try: token = json.load(open(cfg)).get('token')
    except Exception: token = None
if not token:
    token = hashlib.sha256(os.urandom(32)).hexdigest()
    json.dump({'token': token}, open(cfg, 'w')); os.chmod(cfg, 0o600)
acc = data + '/Support/agent-access.json'
json.dump({'token': hashlib.sha256(token.encode()).hexdigest()[:16], 'allowed': [], 'requireApproval': False}, open(acc, 'w'))
os.chmod(acc, 0o600)

cmd = [KITE, '--headless', '-KiteDataDir', data, '-agentPort', str(port), '-KitePasswordStore', 'memory',
       '-restoreSession', 'NO', '-KiteHeadlessIdleQuit', '600', '-KiteMuteAll', 'YES'] + (['-adBlocking', 'NO'] if off else []) + extra
front = lambda: subprocess.run(['lsappinfo', 'front'], capture_output=True, text=True).stdout.strip()
front_before = front()
kite = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=open(data + '/kite.log', 'w'))

def config():
    try: return json.load(open(cfg))
    except Exception: return {}

end = time.time() + 30
while time.time() < end and not (config().get('pid') == kite.pid and config().get('url')): time.sleep(0.2)
c = config()
URL, sid, nid = c.get('url'), None, [1]

def rpc(method, params=None, timeout=120):
    global sid
    body = json.dumps({'jsonrpc': '2.0', 'id': nid[0], 'method': method, 'params': params or {}}).encode(); nid[0] += 1
    h = {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream', 'Authorization': 'Bearer ' + token}
    if sid: h['Mcp-Session-Id'] = sid
    req = urllib.request.Request(URL, data=body, headers=h, method='POST')
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            if method == 'initialize': sid = r.headers.get('Mcp-Session-Id')
            return json.loads(r.read())
    except Exception as e:
        return {'error': {'message': str(e)}}

def call(name, a=None, timeout=120):
    r = rpc('tools/call', {'name': name, 'arguments': a or {}}, timeout)
    res = r.get('result') or {}
    text = '\n'.join(x.get('text', '') for x in res.get('content') or [] if x.get('type') == 'text')
    return ('ERROR ' + r['error'].get('message', '')) if 'error' in r else text

def js(script):
    t = call('evaluate_js', {'script': 'return ' + script.strip(), 'world': 'page', 'timeout': 30})
    if os.environ.get('DEBUG'): print('JS RAW', t[:500], file=sys.stderr)
    try: return json.loads(t)
    except Exception: return t

try:
    if not URL: raise SystemExit('Kite agent server did not start (see %s/kite.log)' % data)
    rpc('initialize', {'protocolVersion': '2025-11-25', 'capabilities': {}, 'clientInfo': {'name': 'blocker-compare', 'version': '1'}})
    # Give a first launch time to compile the lists (warm launches are ready in ms).
    call('new_tab', {'url': 'about:blank'})
    first = not os.path.exists(data + '/.warm')
    if first and not off: time.sleep(25)
    open(data + '/.warm', 'w').close()
    for u in urls:
        t0 = time.time()
        nav = call('navigate', {'url': u, 'timeout': 45000}, timeout=90)
        call('wait_for_load', {'until': 'networkidle', 'idle_ms': 1500, 'timeout': 20000}, timeout=40)
        if 'turtlecute' in u and not custom_js:
            js("document.querySelector('#start_test') && document.querySelector('#start_test').click(); 1")
            time.sleep(25)
        time.sleep(settle)
        m = js(custom_js or MEASURE)
        try: m = json.loads(m) if isinstance(m, str) else m
        except Exception: m = {'raw': str(m)[:300]}
        if not isinstance(m, dict): m = {'raw': str(m)[:300]}
        m['browser'] = 'kite-off' if off else 'kite'
        m['requested'] = u
        m['wall'] = round(time.time() - t0, 1)
        if os.environ.get('CONSOLE'): print(call('console_log', {'max': 40})[:4000], file=sys.stderr)
        if os.environ.get('NETLOG'): print(call('network_log', {'filter': os.environ['NETLOG'], 'max': 40})[:4000], file=sys.stderr)
        print(json.dumps(m), flush=True)
finally:
    if front() != front_before: print('WARNING: frontmost app changed', front_before, '->', front(), file=sys.stderr)
    kite.send_signal(signal.SIGTERM)
    try: kite.wait(15)
    except Exception: kite.kill()
