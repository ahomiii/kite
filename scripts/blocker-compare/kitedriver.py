"""Shared driver for the blocker checks: a headless debug Kite with its own data dir,
driven through the agent API (MCP over loopback HTTP). Never touches the user's Kite:
its own -KiteDataDir, its own port, and only the process it started is stopped. Always
silent: every page is muted (-KiteMuteAll YES) and no window is on screen.

    with Kite(data_dir, blocking=True) as kite:
        kite.navigate(url); kite.js('document.title')
"""
import hashlib, json, os, plistlib, shutil, signal, socket, subprocess, sys, tempfile, time, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))


def strip_comments(path):
    return '\n'.join(l for l in open(path).read().splitlines() if not l.startswith('//'))


def remove_profile(data, app=None):
    """Deletes a throwaway data dir and the website data WebKit keeps for it outside that folder
    (`Profiles.overrideStoreID`: a store named after the folder's path, so only this dir's own)."""
    app = app or os.environ.get('KITE_APP') or ROOT + '/build/Kite.app'
    with open(app + '/Contents/Info.plist', 'rb') as f: bundle = plistlib.load(f)['CFBundleIdentifier']
    path = os.path.abspath(data)
    for name in {path, path.replace('/private/', '/', 1) if path.startswith(('/private/tmp/', '/private/var/')) else path}:
        b = bytearray(hashlib.sha256(name.encode()).digest()[:16])
        b[6], b[8] = (b[6] & 0x0F) | 0x50, (b[8] & 0x3F) | 0x80
        store = str(uuid.UUID(bytes=bytes(b)))
        for spelling in (store, store.upper()):
            shutil.rmtree(os.path.expanduser('~/Library/WebKit/%s/WebsiteDataStore/%s' % (bundle, spelling)), ignore_errors=True)
    shutil.rmtree(path, ignore_errors=True)


class Kite:
    def __init__(self, data=None, blocking=True, extra=(), app=None, first_launch_wait=25, mode=None):
        self.app = (app or os.environ.get('KITE_APP') or ROOT + '/build/Kite.app') + '/Contents/MacOS/Kite'
        self.owns_data = data is None
        self.data = data or tempfile.mkdtemp(prefix='kite-blocker-check.')
        self.blocking = blocking
        self.extra = list(extra)
        self.first_launch_wait = first_launch_wait
        # 'headless' (--headless) or 'background' (-KiteBackground YES: debug test mode, windows off-screen).
        # 'screen': windows on screen, only for youtube-ads.py --sign-in, which the owner runs to sign in by hand.
        # A -KiteDataDir run on screen or headless keeps its website data (cookies) in a store of its own that
        # lasts from launch to launch; -KiteBackground keeps it in memory.
        self.mode = mode or os.environ.get('KITE_MODE', 'headless')
        self.sid = None
        self.nid = 1
        self.proc = None

    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *exc):
        self.stop()

    def start(self):
        data = self.data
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
        self.token = token
        acc = data + '/Support/agent-access.json'
        json.dump({'token': hashlib.sha256(token.encode()).hexdigest()[:16], 'allowed': [], 'requireApproval': False}, open(acc, 'w'))
        os.chmod(acc, 0o600)
        flags = {'headless': ['--headless'], 'background': ['-KiteBackground', 'YES'], 'screen': []}[self.mode]
        cmd = [self.app] + flags + ['-KiteDataDir', data, '-agentPort', str(port), '-KitePasswordStore', 'memory',
               '-restoreSession', 'NO', '-KiteHeadlessIdleQuit', '900', '-KiteMuteAll', 'YES'] + ([] if self.blocking else ['-adBlocking', 'NO']) + self.extra
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=open(data + '/kite.log', 'w'))

        def config():
            try: return json.load(open(cfg))
            except Exception: return {}
        end = time.time() + 30
        while time.time() < end and not (config().get('pid') == self.proc.pid and config().get('url')): time.sleep(0.2)
        self.url = config().get('url')
        if not self.url:
            self.stop()
            raise SystemExit('Kite agent server did not start (see %s/kite.log)' % data)
        self.rpc('initialize', {'protocolVersion': '2025-11-25', 'capabilities': {}, 'clientInfo': {'name': 'blocker-check', 'version': '1'}})
        self.call('new_tab', {'url': 'about:blank'})
        # A first launch compiles the lists (warm launches are ready in milliseconds).
        # Only a run with blocking on compiles them.
        if self.blocking:
            if not os.path.exists(data + '/.warm'): time.sleep(self.first_launch_wait)
            open(data + '/.warm', 'w').close()

    def stop(self):
        if self.proc:
            self.proc.send_signal(signal.SIGTERM)
            try: self.proc.wait(15)
            except Exception: self.proc.kill()
            self.proc = None
        if self.owns_data:
            remove_profile(self.data)

    def rpc(self, method, params=None, timeout=120):
        body = json.dumps({'jsonrpc': '2.0', 'id': self.nid, 'method': method, 'params': params or {}}).encode(); self.nid += 1
        h = {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream', 'Authorization': 'Bearer ' + self.token}
        if self.sid: h['Mcp-Session-Id'] = self.sid
        req = urllib.request.Request(self.url, data=body, headers=h, method='POST')
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                if method == 'initialize': self.sid = r.headers.get('Mcp-Session-Id')
                return json.loads(r.read())
        except Exception as e:
            return {'error': {'message': str(e)}}

    def call(self, name, a=None, timeout=120, all_text=False):
        r = self.rpc('tools/call', {'name': name, 'arguments': a or {}}, timeout)
        if 'error' in r: return 'ERROR ' + r['error'].get('message', '')
        texts = [x.get('text', '') for x in (r.get('result') or {}).get('content') or [] if x.get('type') == 'text']
        # The last text item of page-content tools is the "untrusted content" reminder.
        return '\n'.join(texts) if all_text else (texts[0] if texts else '')

    def js(self, script, world='page', timeout=30):
        """Evaluates an expression; a JSON string result is decoded."""
        t = self.call('evaluate_js', {'script': 'return ' + script.strip(), 'world': world, 'timeout': timeout}, timeout=timeout + 15)
        try: v = json.loads(t)
        except Exception: return t
        if isinstance(v, str):
            try: return json.loads(v)
            except Exception: return v
        return v

    def navigate(self, url, timeout=45000):
        return self.call('navigate', {'url': url, 'timeout': timeout}, timeout=timeout / 1000 + 45)

    def idle(self, idle_ms=1500, timeout=20000):
        return self.call('wait_for_load', {'until': 'networkidle', 'idle_ms': idle_ms, 'timeout': timeout}, timeout=timeout / 1000 + 20)
