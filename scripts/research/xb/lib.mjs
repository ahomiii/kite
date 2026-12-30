// Cross-browser research driver: Kite (bench build, `research` scenario over a FIFO), Chrome and
// Brave (DevTools protocol), all off-screen, never focused, throwaway profiles. See README.md.
import { spawn, spawnSync } from 'node:child_process';
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, readSync, rmSync, statSync, writeFileSync, writeSync, cpSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';

export const here = dirname(fileURLToPath(import.meta.url));
export const ROOT = join(here, '..', '..', '..');
export const sleep = ms => new Promise(r => setTimeout(r, ms));
export const sh = (cmd, args, opts = {}) => spawnSync(cmd, args, { encoding: 'utf8', ...opts });
export const INIT = join(here, 'init.js');
export const COLLECT = join(here, 'collect.js');
const strip = text => text.split('\n').filter(l => !l.startsWith('//')).join('\n');
export const readScript = file => strip(readFileSync(file, 'utf8'));

export const median = a => { const s = a.filter(x => x != null && !Number.isNaN(x)).sort((x, y) => x - y); return s.length ? (s.length % 2 ? s[(s.length - 1) / 2] : (s[s.length / 2 - 1] + s[s.length / 2]) / 2) : null; };
export const quantile = (a, q) => { const s = a.filter(x => x != null && !Number.isNaN(x)).sort((x, y) => x - y); if (!s.length) return null; const i = (s.length - 1) * q; const lo = Math.floor(i), hi = Math.ceil(i); return s[lo] + (s[hi] - s[lo]) * (i - lo); };
export const front = () => sh('lsappinfo', ['front']).stdout.trim();
/** The pid of the frontmost app (other people's apps come and go on a shared machine: only ours matter). */
export const frontPid = () => { const m = /"?pid"?\s*=\s*(\d+)/.exec(sh('lsappinfo', ['info', '-only', 'pid', front()]).stdout); return m ? +m[1] : null; };
export const alive = pid => { try { process.kill(pid, 0); return true; } catch (e) { return false; } };
export const screenState = () => {
  const out = sh('ioreg', ['-n', 'Root', '-d1', '-a']).stdout;
  return { locked: /CGSSessionScreenIsLocked<\/key>\s*<true/.test(out), loadavg: sh('sysctl', ['-n', 'vm.loadavg']).stdout.trim() };
};

// ---- Kite -----------------------------------------------------------------------------------

export class Kite {
  /** `variant`: { args: [...], env: {...} } on top of the bench defaults; `dir` persists compiled lists. */
  constructor(key, { app, dir, args = [], env = {}, storeId } = {}) {
    this.key = key; this.kind = 'kite';
    this.app = app || process.env.KITE_APP || join(ROOT, '.build-perf/apps/bench/Kite.app');
    this.dir = dir; this.args = args; this.env = env;
    this.storeId = storeId || null;
    mkdirSync(dir, { recursive: true });
    this.log = join(dir, 'bench.log'); this.fifo = join(dir, 'cmd');
    this.offset = 0; this.pending = ''; this.results = [];
  }
  get storePath() { return this.storeId ? join(homedir(), 'Library/WebKit/com.arturberkovics.kite/WebsiteDataStore', this.storeId) : null; }
  /** Cold: no cache, cookies or storage (the lists stay compiled in `dir`). */
  wipeData() { if (this.storePath) rmSync(this.storePath, { recursive: true, force: true }); }
  async launch() {
    rmSync(this.log, { force: true }); rmSync(this.fifo, { force: true });
    if (sh('mkfifo', [this.fifo]).status !== 0) throw new Error('mkfifo failed');
    this.offset = 0; this.pending = ''; this.results = [];
    const env = { ...process.env, KITE_BENCH: '1', KITE_BENCH_SCENARIO: 'research', KITE_BENCH_CMD: this.fifo, KITE_BENCH_LOG: this.log,
      KITE_BENCH_INIT_JS: INIT, KITE_PROFILE_DIR: this.dir, ...(this.storeId ? { KITE_BENCH_STORE_ID: this.storeId } : {}), ...this.env };
    const argv = ['-KiteBackground', 'YES', '-KiteDataDir', this.dir, '-agentAPIEnabled', 'NO', '-restoreSession', 'NO', ...this.args];
    this.t0 = Date.now();
    // scripts/bench/benchtool.c `spawn` starts the app as its own responsible process, as Launch Services does: WebKit's
    // helper processes are then attributed to it (`benchtool procs`), not to this script's terminal.
    const tool = join(ROOT, '.build-perf/benchtool');
    if (existsSync(tool)) {
      const out = sh(tool, ['spawn', join(this.dir, 'stdout.log'), join(this.app, 'Contents/MacOS/Kite'), ...argv], { env });
      this.pid = +out.stdout.trim();
      if (!this.pid) throw new Error(`${this.key}: spawn failed ${out.stderr}`);
    } else {
      const child = spawn(join(this.app, 'Contents/MacOS/Kite'), argv, { env, stdio: ['ignore', openSync(join(this.dir, 'stdout.log'), 'a'), openSync(join(this.dir, 'stderr.log'), 'a')], detached: true });
      child.unref();
      this.pid = child.pid;
    }
    this.fd = openSync(this.fifo, 'r+');
    const ready = await this.wait(r => r.metric === 'ready', 180000);   // a first launch compiles the lists
    if (!ready) throw new Error(`${this.key}: not ready`);
    return this;
  }
  poll() {
    if (!existsSync(this.log)) return;
    const size = statSync(this.log).size;
    if (size <= this.offset) return;
    const fd = openSync(this.log, 'r'); const buf = Buffer.alloc(size - this.offset);
    readSync(fd, buf, 0, buf.length, this.offset); closeSync(fd);
    this.offset = size;
    const text = this.pending + buf.toString('utf8'); const lines = text.split('\n'); this.pending = lines.pop();
    for (const line of lines) {
      if (line.startsWith('result\t')) { try { this.results.push(JSON.parse(line.slice(7))); } catch (e) {} }
      else { const [name, ms] = line.split('\t'); (this.marks ||= {})[name] = +ms; }
    }
  }
  async wait(match, timeout) {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      this.poll();
      const i = this.results.findIndex(match);
      if (i >= 0) return this.results.splice(i, 1)[0];
      if (!alive(this.pid)) return null;
      await sleep(15);
    }
    return null;
  }
  send(...fields) { writeSync(this.fd, fields.join('\t') + '\n'); }
  /** Navigates and waits for WebKit's didFinish. Returns { outcome, ms, events }. */
  async load(url) {
    const id = randomUUID().slice(0, 8);
    this.send('load', id, url);
    return await this.wait(r => r.metric === 'load' && r.id === id, 60000) || { outcome: 'lost' };
  }
  /** Runs an async function body (a file) in the page world; returns its string result. */
  async js(file) {
    const id = randomUUID().slice(0, 8);
    this.send('js', id, file);
    const r = await this.wait(x => x.metric === 'js' && x.id === id, 40000);
    return r ? r.value : 'ERROR no reply';
  }
  async actions() {
    const id = randomUUID().slice(0, 8);
    this.send('actions', id);
    const r = await this.wait(x => x.metric === 'actions' && x.id === id, 10000);
    return r ? r.actions : [];
  }
  async quit() {
    if (!this.pid) return;
    try { this.send('quit'); } catch (e) {}
    for (let i = 0; i < 60 && alive(this.pid); i++) await sleep(100);
    if (alive(this.pid)) { try { process.kill(this.pid, 'SIGTERM'); } catch (e) {} for (let i = 0; i < 50 && alive(this.pid); i++) await sleep(100); }
    if (alive(this.pid)) { try { process.kill(this.pid, 'SIGKILL'); } catch (e) {} }
    try { closeSync(this.fd); } catch (e) {}
    this.pid = null;
  }
}

// ---- Chromium (Chrome, Brave) ---------------------------------------------------------------

const CHROMIUM = { chrome: '/Applications/Google Chrome.app', brave: '/Applications/Brave Browser.app' };

function cdp(wsUrl) {
  const ws = new WebSocket(wsUrl);
  let id = 0; const pending = new Map(), listeners = new Set();
  ws.onmessage = e => {
    const m = JSON.parse(e.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } else if (m.method) for (const l of listeners) l(m);
  };
  return {
    ready: new Promise((res, rej) => { ws.onopen = res; ws.onerror = () => rej(new Error('websocket')); }),
    on: l => { listeners.add(l); return () => listeners.delete(l); },
    close: () => { try { ws.close(); } catch (e) {} },
    send: (method, params = {}, sessionId) => new Promise(r => {
      const i = ++id; pending.set(i, r);
      try { ws.send(JSON.stringify({ id: i, method, params, ...(sessionId ? { sessionId } : {}) })); } catch (e) { pending.delete(i); r({ error: { message: String(e) } }); }
      setTimeout(() => { if (pending.has(i)) { pending.delete(i); r({ error: { message: 'timeout' } }); } }, 60000);
    }),
  };
}

export class Chromium {
  /** `dir` persists (Brave's Shields components); `net`: record every request through the Network domain. */
  constructor(key, { dir, kind, net = false, flags = [], headless = false } = {}) {
    this.key = key; this.kind = kind || key; this.app = CHROMIUM[this.kind]; this.dir = dir; this.net = net; this.flags = flags; this.headless = headless;
    mkdirSync(dir, { recursive: true });
    const state = join(dir, 'Local State');
    if (this.kind === 'brave' && !existsSync(state)) writeFileSync(state, JSON.stringify({ brave: { p3a: { notice_acknowledged: true } } }));
  }
  /** Cold: the profile's own data goes, the browser's components (filter lists) stay. */
  wipeData() { rmSync(join(this.dir, 'Default'), { recursive: true, force: true }); }
  mainPid() {
    const lines = sh('pgrep', ['-fl', `user-data-dir=${this.dir}`]).stdout.split('\n').filter(l => l && !l.includes('--type='));
    return lines.length ? +lines[0].split(' ')[0] : null;
  }
  async launch() {
    rmSync(join(this.dir, 'DevToolsActivePort'), { force: true });
    this.t0 = Date.now();
    const common = [`--user-data-dir=${this.dir}`, '--remote-debugging-port=0', '--no-first-run', '--no-default-browser-check', '--use-mock-keychain', '--disable-sync', '--mute-audio',
      '--disable-search-engine-choice-screen', '--window-size=1280,820', ...this.flags, 'about:blank'];
    if (this.headless) {
      // No window at all (someone is using the Mac): the new headless mode is the same browser without a window; the
      // user agent is the normal one, so sites serve their normal page. Not for timing comparisons.
      const binary = join(this.app, 'Contents/MacOS', this.kind === 'brave' ? 'Brave Browser' : 'Google Chrome');
      const version = (sh(binary, ['--version']).stdout.match(/(\d+)\./) || [0, '158'])[1];
      const child = spawn(binary, ['--headless=new', `--user-agent=Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${version}.0.0.0 Safari/537.36`, ...common],
        { stdio: 'ignore', detached: true });
      child.unref();
    } else {
      // -g: never frontmost. Not -j: a hidden app's pages are `hidden` and never paint. Only with the screen locked or
      // nobody at the Mac: the window is placed off the display, but that placement was not verified.
      sh('open', ['-g', '-n', '-a', this.app, '--args', '--window-position=10000,10000', '--disable-renderer-backgrounding', '--disable-background-timer-throttling',
        '--disable-backgrounding-occluded-windows', ...common]);
    }
    const portFile = join(this.dir, 'DevToolsActivePort');
    for (let i = 0; i < 300 && !existsSync(portFile); i++) await sleep(100);
    if (!existsSync(portFile)) throw new Error(`${this.key}: no DevTools port`);
    this.pid = this.mainPid();
    this.port = readFileSync(portFile, 'utf8').split('\n')[0].trim();
    let targets;
    for (let i = 0; i < 80; i++) { try { targets = await (await fetch(`http://127.0.0.1:${this.port}/json/list`)).json(); if (targets.some(t => t.type === 'page')) break; } catch (e) {} await sleep(150); }
    const page = targets.find(t => t.type === 'page');
    this.s = cdp(page.webSocketDebuggerUrl); await this.s.ready;
    this.requests = new Map(); this.sessions = new Map();
    this.s.on(m => this.onEvent(m));
    await this.s.send('Page.enable');
    await this.s.send('Page.setLifecycleEventsEnabled', { enabled: true });
    await this.s.send('Page.addScriptToEvaluateOnNewDocument', { source: readScript(INIT) });
    if (this.net) {
      await this.s.send('Network.enable');
      await this.s.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true });
    }
    return this;
  }
  onEvent(m) {
    const p = m.params || {};
    if (m.method === 'Target.attachedToTarget') {
      this.sessions.set(p.sessionId, p.targetInfo);
      this.s.send('Network.enable', {}, p.sessionId);
      this.s.send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, p.sessionId);
      return;
    }
    if (!this.navStart) return;
    const key = (m.sessionId || '') + ':' + p.requestId;
    const t = p.timestamp != null ? Math.round((p.timestamp - this.navMono) * 10000) / 10 : null;
    if (m.method === 'Network.requestWillBeSent') {
      if (this.navMono == null) { this.navMono = p.timestamp; }
      const prev = this.requests.get(key);
      if (prev && p.redirectResponse) { prev.redirectedTo = p.request.url; this.requests.set(key + ':r' + (prev.hop || 0), prev); }
      this.requests.set(key, { url: p.request.url, type: p.type, frame: p.frameId, session: m.sessionId ? (this.sessions.get(m.sessionId) || {}).type : 'page',
        start: p.timestamp != null ? Math.round((p.timestamp - this.navMono) * 10000) / 10 : null, priority: p.request.initialPriority, initiator: p.initiator && p.initiator.type,
        hop: prev ? (prev.hop || 0) + 1 : 0, method: p.request.method });
    } else if (m.method === 'Network.responseReceived') {
      const r = this.requests.get(key); if (!r) return;
      const x = p.response;
      Object.assign(r, { status: x.status, protocol: x.protocol, ip: x.remoteIPAddress || '', fromDisk: !!x.fromDiskCache, fromSW: !!x.fromServiceWorker, fromPrefetch: !!x.fromPrefetchCache,
        reused: !!x.connectionReused, mime: x.mimeType, response: t, timing: x.timing ? { dns: [x.timing.dnsStart, x.timing.dnsEnd], connect: [x.timing.connectStart, x.timing.connectEnd],
          ssl: [x.timing.sslStart, x.timing.sslEnd], send: [x.timing.sendStart, x.timing.sendEnd], headers: x.timing.receiveHeadersEnd } : null });
    } else if (m.method === 'Network.loadingFinished') {
      const r = this.requests.get(key); if (r) { r.end = t; r.bytes = p.encodedDataLength; }
    } else if (m.method === 'Network.loadingFailed') {
      const r = this.requests.get(key); if (r) { r.end = t; r.failed = p.errorText; r.blocked = p.blockedReason || null; r.canceled = !!p.canceled; }
    } else if (m.method === 'Network.requestServedFromCache') {
      const r = this.requests.get(key); if (r) r.memoryCache = true;
    } else if (m.method === 'Network.resourceChangedPriority') {
      const r = this.requests.get(key); if (r) r.priorityChanged = p.newPriority;
    }
  }
  /** Navigates and waits for the main frame's `load` (45 s). */
  async load(url) {
    this.requests = new Map(); this.navMono = null; this.navStart = Date.now();
    const events = [];
    let frame = null, done;
    const finished = new Promise(r => { done = r; });
    const off = this.s.on(m => {
      if (m.sessionId) return;
      const p = m.params || {};
      if (m.method === 'Page.lifecycleEvent' && (!frame || p.frameId === frame)) {
        events.push([p.name, Date.now() - this.navStart, '']);
        if (p.name === 'load' && events.some(e => e[0] === 'init')) done('ok');
      }
    });
    const start = Date.now();
    const nav = await this.s.send('Page.navigate', { url });
    frame = nav.result && nav.result.frameId;
    if (nav.result && nav.result.errorText) { off(); return { outcome: 'failed', ms: Date.now() - start, events, error: nav.result.errorText }; }
    const outcome = await Promise.race([finished, sleep(45000).then(() => 'timeout')]);
    off();
    return { outcome, ms: Date.now() - start, events };
  }
  async js(file) {
    const body = readScript(file);
    const r = await this.s.send('Runtime.evaluate', { expression: `(async () => { ${body}\n})()`, awaitPromise: true, returnByValue: true });
    if (r.error) return 'ERROR ' + r.error.message;
    if (r.result && r.result.exceptionDetails) return 'ERROR ' + (r.result.exceptionDetails.exception && r.result.exceptionDetails.exception.description || r.result.exceptionDetails.text);
    return r.result && r.result.result ? r.result.result.value : 'ERROR no value';
  }
  async actions() { return [...this.requests.values()]; }
  async quit() {
    if (!this.pid) return;
    try {
      const v = await (await fetch(`http://127.0.0.1:${this.port}/json/version`)).json();
      const b = cdp(v.webSocketDebuggerUrl); await b.ready; b.send('Browser.close'); await sleep(300); b.close();
    } catch (e) {}
    if (this.s) this.s.close();
    for (let i = 0; i < 80 && alive(this.pid); i++) await sleep(100);
    if (alive(this.pid)) { try { process.kill(this.pid, 'SIGTERM'); } catch (e) {} for (let i = 0; i < 50 && alive(this.pid); i++) await sleep(100); }
    this.pid = null;
  }
}

/** Browser specs: `kite`, `kite-off`, `kite-plain`, `kite:<label>:<arg>,<arg>…`, `chrome`, `brave`. */
export function make(spec, base, opts = {}) {
  const [key] = spec.split('=');
  const dir = join(base, key);
  const storeId = id => `6B1D2C3A-0000-4000-8000-0000000000${id}`;
  if (key === 'chrome' || key === 'brave') return new Chromium(key, { dir, net: !!opts.net, headless: !!opts.headless || process.env.XB_HEADLESS === '1' });
  if (key === 'brave-headless' || key === 'chrome-headless') return new Chromium(key, { dir, kind: key.split('-')[0], net: !!opts.net, headless: true });
  if (key === 'kite') return new Kite(key, { dir, storeId: storeId('A1'), app: opts.app });
  if (key === 'kite-off') return new Kite(key, { dir, args: ['-adBlocking', 'NO'], storeId: storeId('A2'), app: opts.app });
  if (key === 'kite-plain') return new Kite(key, { dir, args: ['-KiteBenchPlain', 'YES'], storeId: storeId('A3'), app: opts.app });
  // kite-<label>=<app path>[::arg…][::env:NAME=VALUE…]
  if (key.startsWith('kite-')) {
    const [app, ...extra] = spec.slice(key.length + 1).split('::');
    const env = Object.fromEntries(extra.filter(e => e.startsWith('env:')).map(e => e.slice(4).split(/=(.*)/s).slice(0, 2)));
    const n = [...key].reduce((s, c) => (s * 31 + c.charCodeAt(0)) % 200, 7) + 16;
    return new Kite(key, { dir, app: app || opts.app, args: extra.filter(e => !e.startsWith('env:')), env, storeId: storeId(n.toString(16).toUpperCase().padStart(2, '0')) });
  }
  throw new Error('unknown browser ' + spec);
}
