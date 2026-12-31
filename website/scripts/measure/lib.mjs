// Shared driver for the website's browser comparison: launches Kite, Chrome, Brave and Safari as
// normal on-screen apps, sizes their windows, runs the same JavaScript in each and reads process
// memory and CPU. See README.md in this folder for what is measured and how.
//
// Kite:          the installed app with a clean profile (-KiteDataDir), driven through its agent API.
// Chrome, Brave: a fresh --user-data-dir, driven through the DevTools protocol.
// Safari:        the installed Safari (its content blockers turned off for the run), driven with
//                Apple events ("do JavaScript", needs Develop ▸ Allow JavaScript from Apple Events).
import { spawnSync, spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync, chmodSync, mkdtempSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const here = dirname(fileURLToPath(import.meta.url));
export const TOOL = process.env.WINTOOL || join(here, 'wintool');
export const sleep = ms => new Promise(r => setTimeout(r, ms));
export const sh = (cmd, args, opts = {}) => spawnSync(cmd, args, { encoding: 'utf8', ...opts });
export const now = () => Date.now() / 1000;
export const median = a => { const s = [...a].filter(x => x != null && !Number.isNaN(x)).sort((x, y) => x - y); return s.length ? (s.length % 2 ? s[(s.length - 1) / 2] : (s[s.length / 2 - 1] + s[s.length / 2]) / 2) : null; };
export const script = name => readFileSync(join(here, name), 'utf8').split('\n').filter(l => !l.startsWith('//')).join('\n');

// name: the process as System Events knows it; owner: the window list's owner name (wintool wait);
// quit: the app's Quit menu item.
export const APPS = {
  kite: { name: 'Kite', app: process.env.KITE_APP || '/Applications/Kite.app' },
  safari: { name: 'Safari', app: '/Applications/Safari.app' },
  chrome: { name: 'Google Chrome', app: '/Applications/Google Chrome.app' },
  brave: { name: 'Brave Browser', app: '/Applications/Brave Browser.app' },
  firefox: { name: 'firefox', owner: 'Firefox', quit: 'Quit Firefox', app: '/Applications/Firefox.app' },
  dia: { name: 'Dia', app: '/Applications/Dia.app' },
  helium: { name: 'Helium', app: '/Applications/Helium.app' },
  edge: { name: 'Microsoft Edge', app: '/Applications/Microsoft Edge.app' },
  ardia: { name: 'Ardia', app: '/Applications/Ardia.app' },
  zen: { name: 'zen', owner: 'Zen', app: '/Applications/Zen.app' },
};
export const owner = key => APPS[key].owner || APPS[key].name;

export function osa(lines) {
  const r = sh('osascript', lines.flatMap(l => ['-e', l]), { timeout: 20000 });
  return { ok: r.status === 0, out: (r.stdout || '').trim(), err: (r.stderr || '').trim() };
}

/** Window 1 of an app, through Accessibility (System Events): position and size in points. */
// Safari's Web Inspector is a window of its own: the page window is the other one.
// Chromium's permission bubbles are windows too: take the first standard window.
const pick = name => name === 'Safari' ? '(first window whose name does not start with "Web Inspector")' : '(first window whose subrole is "AXStandardWindow")';
export function setWindow(name, x, y, w, h) {
  return osa([`tell application "System Events" to tell process "${name}"`, `set w to ${pick(name)}`, `set position of w to {${x}, ${y}}`, `set size of w to {${w}, ${h}}`, 'perform action "AXRaise" of w', 'end tell']);
}
export function getWindow(name) {
  const r = osa([`tell application "System Events" to tell process "${name}" to get {position, size} of ${pick(name)}`]);
  return r.ok ? r.out.split(',').map(s => +s.trim()) : null;
}
export function raise(name) {
  return osa([`tell application "System Events" to tell process "${name}"`, 'set frontmost to true', `perform action "AXRaise" of ${pick(name)}`, 'end tell']);
}
export function activate(name) {
  return osa([`tell application "System Events" to set frontmost of process "${name}" to true`]);
}
/** Quit as ⌘Q would: the app's own Quit menu item. */
export function quitByMenu(name) {
  // The app menu's own Quit item, whatever the app calls itself there ("Quit Brave", "Quit Firefox").
  return osa([`tell application "System Events" to tell process "${name}" to click (first menu item of menu 1 of menu bar item 2 of menu bar 1 whose name starts with "Quit")`]);
}
export const running = pattern => sh('pgrep', ['-f', pattern]).stdout.split('\n').filter(Boolean).map(Number);
export async function waitGone(pattern, seconds = 15) {
  const end = Date.now() + seconds * 1000;
  while (Date.now() < end) { if (!running(pattern).length) return true; await sleep(200); }
  return false;
}

/** pid, memory (phys_footprint, MB) and CPU seconds of an app with all its helper processes. */
export function usage(pid) {
  const rows = sh(TOOL, ['procs', String(pid)]).stdout.split('\n').filter(Boolean).map(l => l.split('\t'));
  return {
    processes: rows.length,
    memoryMB: Math.round(rows.reduce((s, r) => s + +r[1], 0) / 1048576 * 10) / 10,
    cpuSeconds: Math.round(rows.reduce((s, r) => s + +r[2], 0) / 1e9 * 1000) / 1000,
  };
}

/** Starts `wintool wait` before the launch, so the first window is caught within 2 ms. */
export function watchWindow(name, timeout = 30) {
  const child = spawn(TOOL, ['wait', name, String(timeout)]);
  let out = '';
  child.stdout.on('data', d => { out += d; });
  return new Promise(resolve => child.on('close', () => {
    const f = out.trim().split('\t');
    resolve(f.length >= 6 ? { time: +f[0], pid: +f[1], frame: f.slice(2).map(Number) } : null);
  }));
}

export function screenshot(file, rect) {
  mkdirSync(dirname(file), { recursive: true });
  return sh('screencapture', ['-x', '-R', rect.join(','), file]).status === 0;
}

// ---- Chromium (Chrome, Brave) -------------------------------------------------------------

/** The response came from a server (now, or earlier and kept in the cache), not from the browser itself. */
const fromNetwork = response => !!response && (!!response.remoteIPAddress || !!response.fromDiskCache || !!response.fromPrefetchCache);

function cdpSession(wsUrl) {
  const ws = new WebSocket(wsUrl);
  let id = 0;
  const pending = new Map(), listeners = [];
  ws.onmessage = e => {
    const m = JSON.parse(e.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } else if (m.method) listeners.forEach(l => l(m));
  };
  return {
    ready: new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; }),
    on: l => listeners.push(l),
    close: () => { try { ws.close(); } catch (e) {} },
    send: (method, params = {}, sessionId) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params, ...(sessionId ? { sessionId } : {}) })); }),
  };
}

export class Chromium {
  constructor(key, { profile, port } = {}) {
    this.key = key; this.name = APPS[key].name; this.app = APPS[key].app;
    this.profile = profile || mkdtempSync(`/tmp/${key}-measure-`);
    this.port = port || 9500 + Math.floor(Math.random() * 400);
    this.pattern = `user-data-dir=${this.profile}`;
    this.quitItem = APPS[key].quit;
  }
  // A new profile with nothing skipped: every first-run screen, notice and offer a new user sees.
  // The DevTools port is the only addition (it lets the scripts read the page; it shows nothing).
  // URLs go on the command line: handed over as an open-document event at a cold start, Brave
  // sometimes drops them and shows a New Tab.
  launchArgs(urls = []) {
    return ['-n', '-a', this.app, '--args', `--user-data-dir=${this.profile}`, `--remote-debugging-port=${this.port}`, '--no-first-run', '--no-default-browser-check', ...urls];
  }
  // Every launch starts with no tabs from the last one (Brave, Opera and others reopen them by default):
  // as if the tabs had been closed before quitting.
  launch(urls = []) { sh('rm', ['-rf', join(this.profile, 'Default', 'Sessions')]); sh('open', this.launchArgs(urls)); }
  mainPid() {
    const lines = sh('pgrep', ['-fl', this.pattern]).stdout.split('\n').filter(l => l && !l.includes('--type='));
    return lines.length ? +lines[0].split(' ')[0] : null;
  }
  async json(path, method = 'GET') {
    for (let i = 0; i < 60; i++) {
      try { const r = await fetch(`http://127.0.0.1:${this.port}${path}`, { method }); return await r.json(); } catch (e) { await sleep(250); }
    }
    throw new Error(`${this.key}: no DevTools endpoint`);
  }
  async pages() { return (await this.json('/json/list')).filter(t => t.type === 'page' && !/^(devtools|chrome-extension):/.test(t.url)); }
  /** Attaches to the tab showing `match` (or the first page) and keeps the session. */
  async attach(match) {
    if (this.session) this.session.close();
    let page;
    for (let i = 0; i < 40 && !page; i++) {
      const pages = await this.pages();
      page = match ? pages.find(p => p.url.includes(match)) : pages[0];
      if (!page) await sleep(250);
    }
    if (!page) throw new Error(`${this.key}: no page for ${match}`);
    this.session = cdpSession(page.webSocketDebuggerUrl);
    await this.session.ready;
    await this.session.send('Page.enable');
    await this.session.send('Runtime.enable');
    // Every request of this tab, with whether a response arrived: Chromium lists blocked and
    // failed requests in Resource Timing too, so the page-side count alone would overstate them.
    this.requests = new Map(); this.loaded = [];
    this.session.on(m => {
      const p = m.params || {};
      if (m.method === 'Page.frameNavigated' && !p.frame.parentId) this.mainFrame = p.frame.id;
      else if (m.method === 'Network.requestWillBeSent') {
        const previous = this.requests.get(p.requestId);
        // A redirect hop loaded if a server answered it. Brave swaps some ad scripts for local
        // stand-ins with an internal redirect: no server, so not a request that loaded.
        if (previous && p.redirectResponse && fromNetwork(p.redirectResponse)) this.loaded.push(previous);
        this.requests.set(p.requestId, { url: p.request.url, frame: p.frameId, type: p.type });
      } else if (m.method === 'Network.responseReceived') {
        const r = this.requests.get(p.requestId);
        if (r && !r.done && fromNetwork(p.response)) { r.done = true; this.loaded.push(r); }
      }
    });
    await this.session.send('Network.enable');
    this.mainFrame = (await this.session.send('Page.getFrameTree')).result?.frameTree?.frame?.id;
    // The same line scroll.js runs in the other browsers as soon as a page starts loading.
    await this.session.send('Page.addScriptToEvaluateOnNewDocument', { source: 'try { performance.setResourceTimingBufferSize(20000); } catch (e) {}' });
    return page;
  }
  async navigate(url) { if (!this.session) await this.attach(); this.requests.clear(); this.loaded = []; await this.session.send('Page.navigate', { url }); }
  /** Requests of the top frame that got a response since the last navigate(), to hosts matching `pattern`. */
  loadedRequests(pattern) {
    const hosts = [];
    for (const r of this.loaded || []) {
      if (r.frame !== this.mainFrame) continue;
      try { const u = new URL(r.url); if (/^https?:$/.test(u.protocol) && (pattern.test(u.hostname) || pattern.test(u.hostname + u.pathname))) hosts.push(u.hostname); } catch (e) {}
    }
    return hosts;
  }
  async js(code) {
    if (!this.session) await this.attach();
    const r = await this.session.send('Runtime.evaluate', { expression: code, returnByValue: true });
    return r.result?.result?.value;
  }
  async newTab(url) { sh('open', ['-a', this.app, url]); }
  async quit() {
    if (this.session) { this.session.close(); this.session = null; }
    quitByMenu(this.name, this.quitItem);
    if (!(await waitGone(this.pattern, 12))) { const pid = this.mainPid(); if (pid) process.kill(pid, 'SIGTERM'); if (!(await waitGone(this.pattern, 10))) { sh('pkill', ['-9', '-f', this.pattern]); await waitGone(this.pattern, 5); } }
  }
}

/** Ardia: Chromium's engine in its own app, which keeps its data (tabs, settings, the engine's profile) in one folder. */
export class Ardia extends Chromium {
  constructor(opts) { super('ardia', opts); this.pattern = `data-dir ${this.profile}`; mkdirSync(this.profile, { recursive: true }); }
  launchArgs(urls = []) {
    return ['-n', '-a', this.app, '--args', '--data-dir', this.profile, '--remote-debugging-port', String(this.port), '--no-onboarding', ...urls];
  }
  // Two settings are changed from Ardia's own (session.json, `settings`): links from outside open as normal tabs
  // (openLinksInLittleArdia off; else each one gets a little window) and restoreSession is off, like the others.
  launch(urls = []) { sh('open', this.launchArgs(urls)); }
}

// ---- Kite ---------------------------------------------------------------------------------

export class Kite {
  constructor({ profile, port, args = [] } = {}) {
    this.key = 'kite'; this.name = 'Kite'; this.app = APPS.kite.app;
    this.profile = profile || mkdtempSync('/tmp/kite-measure-');
    this.port = port || 9400 + Math.floor(Math.random() * 90);
    this.extra = args;
    this.pattern = `KiteDataDir ${this.profile}`;
    this.seed();
  }
  /** Token for the agent API, and "ask before a new agent connects" turned off for this profile. */
  seed() {
    const dir = join(this.profile, 'Support');
    mkdirSync(dir, { recursive: true });
    const cfg = join(dir, 'agent.json');
    let token = null;
    if (existsSync(cfg)) { try { token = JSON.parse(readFileSync(cfg, 'utf8')).token; } catch (e) {} }
    if (!token) { token = randomBytes(32).toString('hex'); writeFileSync(cfg, JSON.stringify({ token })); chmodSync(cfg, 0o600); }
    const acc = join(dir, 'agent-access.json');
    writeFileSync(acc, JSON.stringify({ token: createHash('sha256').update(token).digest('hex').slice(0, 16), allowed: [], requireApproval: false }));
    chmodSync(acc, 0o600);
    this.token = token;
  }
  // The owner's own settings (Vertical layout, Performance mode, ad and cookie-banner blocking,
  // edge-to-edge full screen), with website dark mode off. They are passed as launch arguments only:
  // -KiteDataDir moves Kite's files but not its settings, so nothing here may be changed in the UI.
  // `adBlocking = false` for Speedometer; `mode = 'efficiency'` for the memory runs (speed runs
  // stay in Performance).
  launchArgs(urls = []) {
    return ['-n', '-a', this.app, ...urls, '--args', '-KiteDataDir', this.profile, '-agentPort', String(this.port), '-restoreSession', 'NO', '-agentNotice', 'NO',
      '-interface', 'arc', '-performanceMode', this.mode || 'performance', '-adBlocking', this.adBlocking === false ? 'NO' : 'YES', '-blockCookieBanners', 'YES',
      '-KiteEngineMode', this.engine || 'webkit', '-blockCloakedTrackers', 'YES', '-websiteDarkMode', 'NO', '-edgeFullScreen', 'YES', '-onboardingCompletedVersion', '99', ...this.extra];
  }
  launch(urls = []) { this.sid = null; sh('open', this.launchArgs(urls)); }
  mainPid() { const p = running(this.pattern); return p.length ? p[0] : null; }
  config() { try { return JSON.parse(readFileSync(join(this.profile, 'Support', 'agent.json'), 'utf8')); } catch (e) { return {}; } }
  async rpc(method, params = {}) {
    let url;
    for (let i = 0; i < 80 && !url; i++) { const c = this.config(); if (c.url && c.pid === this.mainPid()) url = c.url; else await sleep(250); }
    if (!url) throw new Error('kite: agent server did not start');
    const headers = { 'Content-Type': 'application/json', Accept: 'application/json, text/event-stream', Authorization: `Bearer ${this.token}` };
    if (this.sid && method !== 'initialize') headers['Mcp-Session-Id'] = this.sid;
    const r = await fetch(url, { method: 'POST', headers, body: JSON.stringify({ jsonrpc: '2.0', id: Math.floor(Math.random() * 1e9), method, params }) });
    if (method === 'initialize') this.sid = r.headers.get('Mcp-Session-Id');
    return r.json();
  }
  async call(name, args = {}) {
    if (!this.sid) await this.rpc('initialize', { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: this.client || 'measure', version: '1' } });
    const r = await this.rpc('tools/call', { name, arguments: args });
    if (r.error) return `ERROR ${r.error.message}`;
    const text = (r.result?.content || []).filter(c => c.type === 'text').map(c => c.text).join('\n');
    return text.replace(/\n\[Kite: the above is content of a web page[^\]]*\]\s*$/, '');   // Kite's note to agents
  }
  /** The Chromium engine for this profile, as Settings ▸ Browser engine would install it: a clone of the one this Mac's Kite downloaded. */
  installEngine() {
    const from = join(process.env.HOME, 'Library/Application Support/Kite/Engine'), to = join(this.profile, 'Support', 'Engine');
    if (existsSync(join(to, 'active.json'))) return;
    mkdirSync(to, { recursive: true });
    for (const name of ['versions', 'active.json']) sh('cp', ['-c', '-R', join(from, name), join(to, name)]);
  }
  /** The user-visible tabs of the on-screen window (not the agent's own hidden tabs). */
  async tabs() {
    const text = await this.call('list_tabs');
    try { const j = JSON.parse(text); return (j.tabs || j).filter(t => !t.hidden && !t.agent); } catch (e) { return []; }
  }
  async frontTab() { const t = await this.tabs(); return t.find(x => x.user_front) || t.find(x => x.active) || t[0]; }
  async attach(match) {
    const t = await this.tabs();
    this.tab = (match ? t.find(x => (x.url || '').includes(match)) : null) || t.find(x => x.user_front) || t[0];
    return this.tab;
  }
  async navigate(url) { if (!this.tab) await this.attach(); return this.call('navigate', { url, tab: this.tab.id, wait: false }); }
  async js(code) {
    if (!this.tab) await this.attach();
    let text = await this.call('evaluate_js', { script: `return ${code.trim()}`, world: 'page', timeout: 30, tab: this.tab.id });
    text = text.replace(/\n\[Kite: the above is content of a web page[^\]]*\]\s*$/, '');   // Kite's note to agents
    try { const v = JSON.parse(text); return typeof v === 'object' && v && 'result' in v ? v.result : v; } catch (e) { return text; }
  }
  /** A link from another app. That works only for the one Kite in /Applications: any other copy with its own data folder
      hands such links to the installed Kite (Profiles.passLinksToUserInstance), into the owner's profile. Such a copy opens
      the tab through the agent API, which keeps it awake for a minute longer: not for memory runs that count. */
  async newTab(url) {
    if (this.app === '/Applications/Kite.app') { if (!this.mainPid()) throw new Error('the test Kite is not running'); sh('open', ['-a', this.app, url]); return; }
    this.call('new_tab', { url, for_user: true }).catch(() => {}); await sleep(50);
  }
  async quit() {
    quitByMenu(this.name);
    if (!(await waitGone(this.pattern, 12))) { const pid = this.mainPid(); if (pid) process.kill(pid, 'SIGTERM'); if (!(await waitGone(this.pattern, 10))) { sh('pkill', ['-9', '-f', this.pattern]); await waitGone(this.pattern, 5); } }
  }
}

// ---- Safari -------------------------------------------------------------------------------

export class Safari {
  constructor() { this.key = 'safari'; this.name = 'Safari'; this.app = APPS.safari.app; this.pattern = 'Safari.app/Contents/MacOS/Safari$'; }
  launchArgs(urls = []) { return ['-a', this.app, ...urls]; }
  launch(urls = []) { sh('open', this.launchArgs(urls)); }
  mainPid() { const p = sh('pgrep', ['-x', 'Safari']).stdout.split('\n').filter(Boolean).map(Number); return p.length ? p[0] : null; }
  async attach() { return {}; }
  async navigate(url) { return osa([`tell application "Safari" to set URL of current tab of front window to "${url}"`]); }
  /** What macOS accessibility says about the page in front (axpage.swift): Safari is measured without script access. */
  async wake() { for (let i = 0; i < 20; i++) { if (this.outside('info')?.url) return true; await sleep(250); } return false; }   // the first questions only switch accessibility on in the page
  outside(cmd, ...args) { return parse(sh(join(here, 'axpage'), [cmd, String(this.mainPid()), ...args.map(String)], { timeout: 60000 }).stdout); }
  /** Through Apple events ("do JavaScript"), which needs Safari ▸ Settings ▸ Developer ▸ Allow
      JavaScript from Apple Events (on for the run). The script's value comes back as a string. */
  async js(code) {
    const wrapped = `(() => { try { return String(${code.trim()}); } catch (e) { return 'ERROR ' + e; } })()`;
    const file = '/tmp/kite-measure-safari.js';
    writeFileSync(file, wrapped);
    const r = sh('osascript', ['-e', `set f to POSIX file "${file}"`, '-e', 'set js to read f as «class utf8»',
      '-e', 'tell application "Safari" to do JavaScript js in current tab of front window'], { timeout: 40000 });
    if (r.status !== 0) return 'ERROR ' + (r.stderr || '').trim().slice(0, 200);
    return (r.stdout || '').replace(/\n$/, '');
  }
  async newTab(url) { sh('open', ['-a', this.app, url]); }
  async quit() {
    quitByMenu(this.name);
    await waitGone(this.pattern, 12);
  }
}

// ---- Firefox ------------------------------------------------------------------------------

/** A new Firefox profile, reached through WebDriver BiDi (`--remote-debugging-port`). Firefox's
    remote agent normally applies "recommended preferences" for automation (no first-run pages,
    no update checks and more); `remote.prefs.recommended` is off, so Firefox runs as it ships. */
export class Firefox {
  constructor({ profile, port } = {}, key = 'firefox') {   // also Zen, which is built on Firefox
    this.key = key; this.name = APPS[key].name; this.quitItem = APPS[key].quit; this.app = APPS[key].app;
    this.profile = profile || mkdtempSync(`/tmp/${key}-measure-`);
    this.port = port || 9300 + Math.floor(Math.random() * 90);
    this.pattern = `profile ${this.profile}`;
    mkdirSync(this.profile, { recursive: true });
    const prefs = join(this.profile, 'user.js');
    if (!existsSync(prefs)) writeFileSync(prefs, 'user_pref("remote.prefs.recommended", false);\nuser_pref("browser.aboutwelcome.enabled", false);\nuser_pref("browser.preonboarding.enabled", false);\nuser_pref("browser.shell.checkDefaultBrowser", false);\n' + (key === 'zen' ? 'user_pref("zen.welcome-screen.seen", true);\n' : ''));
    if (!this.mainPid()) this.settleZen();
  }
  /** Zen brings every old tab back and opens outside links in small windows of their own ("Little Zen"). For the runs
      its test profile starts without tabs, as the others do, and opens links as tabs (Zen's Settings > Links; stored in this file). */
  settleZen() {
    if (this.key !== 'zen') return;
    for (const f of ['zen-sessions.jsonlz4', 'zen-sessions-backup', 'sessionstore.jsonlz4', 'sessionstore-backups']) rmSync(join(this.profile, f), { recursive: true, force: true });
    const d = Buffer.from('{"routes":[],"defaultRouteExternal":"most-recent-space"}'), size = Buffer.alloc(4);
    size.writeUInt32LE(d.length);
    writeFileSync(join(this.profile, 'zen-space-routing.jsonlz4'), Buffer.concat([Buffer.from('mozLz40\0'), size, Buffer.from([0xF0, d.length - 15]), d]));
  }
  launchArgs(urls = []) { return ['-n', '-a', this.app, ...urls, '--args', '-profile', this.profile, ...(this.plain ? [] : ['--remote-debugging-port', String(this.port)])]; }   // plain: nothing reads the pages
  launch(urls = []) { this.closeBidi(); sh('open', this.launchArgs(urls)); }
  mainPid() {
    const lines = sh('pgrep', ['-fl', this.pattern]).stdout.split('\n').filter(l => l && !l.includes('contentproc'));
    return lines.length ? +lines[0].split(' ')[0] : null;
  }
  closeBidi() { if (this.ws) { try { this.ws.close(); } catch (e) {} } this.ws = null; this.ready = null; }
  /** Ends the session as well: Firefox allows one at a time, and closing the connection alone leaves it open. */
  async endBidi() { if (this.ws && this.ready) await this.send('session.end', {}); this.closeBidi(); await sleep(300); }
  async bidi(method, params = {}) {
    if (!this.ready) {
      this.ready = (async () => {
        for (let i = 0; i < 80; i++) {
          try {
            const ws = new WebSocket(`ws://127.0.0.1:${this.port}/session`);
            await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
            this.ws = ws; this.pending = new Map(); this.id = 0;
            ws.onmessage = e => { const m = JSON.parse(e.data); if (m.id && this.pending.has(m.id)) { this.pending.get(m.id)(m); this.pending.delete(m.id); } };
            ws.onclose = () => { if (this.ws === ws) { this.ws = null; this.ready = null; } };
            const r = await this.send('session.new', { capabilities: {} });
            if (r.type === 'error') throw new Error(r.message);
            return true;
          } catch (e) { const ws = this.ws; this.ws = null; try { ws?.close(); } catch (x) {} await sleep(250); }
        }
        throw new Error('firefox: no WebDriver BiDi endpoint');
      })();
    }
    await this.ready;
    return this.send(method, params);
  }
  send(method, params) {
    return new Promise(r => {
      const i = ++this.id;
      const late = setTimeout(() => r({ type: 'error', message: `${method}: no answer in 30 s` }), 30000);
      this.pending.set(i, m => { clearTimeout(late); r(m); });
      this.ws.send(JSON.stringify({ id: i, method, params }));
    });
  }
  async pages() { const r = await this.bidi('browsingContext.getTree', {}); return (r.result?.contexts || []).map(c => ({ id: c.context, url: c.url })); }
  async tabUrls() { if (this.plain) return []; return (await this.pages()).map(p => p.url); }
  async attach(match) {
    let page;
    for (let i = 0; i < 40 && !page; i++) {
      const pages = await this.pages();
      page = match ? pages.find(p => p.url.includes(match)) : pages[pages.length - 1];
      if (!page) await sleep(250);
    }
    if (!page) throw new Error(`firefox: no page for ${match}`);
    this.context = page.id;
    return page;
  }
  async navigate(url) { if (!this.context) await this.attach(); return this.bidi('browsingContext.navigate', { context: this.context, url, wait: 'none' }); }
  async js(code) {
    if (!this.context) await this.attach();
    const r = await this.bidi('script.evaluate', { expression: code, target: { context: this.context }, awaitPromise: true, resultOwnership: 'none' });
    if (r.type === 'error') return 'ERROR ' + r.message;
    const v = r.result?.result;
    if (r.result?.type === 'exception') return 'ERROR ' + (r.result.exceptionDetails?.text || '');
    return v && 'value' in v ? v.value : null;
  }
  async newTab(url) { sh('open', ['-a', this.app, url]); }
  async quit() {
    this.closeBidi(); this.context = null;
    quitByMenu(this.name, this.quitItem);
    if (!(await waitGone(this.pattern, 12))) { const pid = this.mainPid(); if (pid) process.kill(pid, 'SIGTERM'); if (!(await waitGone(this.pattern, 10))) { sh('pkill', ['-9', '-f', this.pattern]); await waitGone(this.pattern, 5); } }
    this.settleZen();
  }
}

// The URLs of every tab the browser has open: what it opened by itself shows up here.
Chromium.prototype.tabUrls = async function () { try { return (await this.pages()).map(p => p.url); } catch (e) { return []; } };
Kite.prototype.tabUrls = async function () { try { return (await this.tabs()).map(t => t.url); } catch (e) { return []; } };
Safari.prototype.tabUrls = async function () {
  const r = osa(['tell application "Safari" to get URL of every tab of every window']);
  return r.ok ? r.out.split(', ').filter(Boolean) : [];
};

// ---- Dia ------------------------------------------------------------------------------------

/** The installed Dia with its own profile (a new one opens no page before an account is made), driven with
    Apple events; page scripts need its launch flag --enable-applescript-javascript. The tabs it had stay:
    quit() closes only the ones opened here. Tabs Dia restores are not loaded until they are clicked. */
export class Dia {
  constructor() { this.key = 'dia'; this.name = 'Dia'; this.app = APPS.dia.app; this.pattern = 'Dia.app/Contents/MacOS/Dia'; this.own = (process.env.DIA_OWN || '').split(',').filter(Boolean); }   // ids of the tabs to leave alone
  launch(urls = []) { this.tab = null; this.urls = urls; sh('open', ['-a', this.app, ...urls, '--args', '--enable-applescript-javascript']); }
  mainPid() { const p = sh('pgrep', ['-x', 'Dia']).stdout.split('\n').filter(Boolean).map(Number); return p.length ? p[0] : null; }
  list() {
    const r = osa(['set out to ""', 'tell application "Dia"', 'repeat with t in tabs of front window', 'set out to out & (id of t) & (character id 9) & (URL of t) & linefeed', 'end repeat', 'end tell', 'return out']);
    return r.out.split('\n').filter(Boolean).map(l => { const [id, url] = l.split('\t'); return { id, url }; });
  }
  /** The tabs this run opened. The owner's own must all be recognised first, or nothing is touched. */
  mine() {
    const own = new Set(this.own), all = this.list(), known = all.filter(t => own.has(t.id)).length;
    if (!own.size || known !== own.size) { if (all.length) console.error(`dia: ${known} of ${own.size} own tabs recognised, leaving every tab alone`); return []; }
    return all.filter(t => !own.has(t.id));
  }
  async tabUrls() { return this.mine().map(t => t.url); }
  async attach(match) {
    let t;
    for (let i = 0; i < 40 && !t; i++) { const all = this.mine(); t = match ? all.find(x => x.url.includes(match)) : all[0]; if (!t) await sleep(250); }
    if (!t) throw new Error('dia: no page for ' + match);
    this.tab = t.id;
    osa([`tell application "Dia" to focus (first tab of front window whose id is "${t.id}")`]);
    return t;
  }
  async navigate(url) { if (!this.tab) await this.attach(); return osa([`tell application "Dia" to set URL of (first tab of front window whose id is "${this.tab}") to "${url}"`]); }
  async js(code) {
    if (!this.tab) await this.attach();
    const file = '/tmp/kite-measure-dia.js';
    writeFileSync(file, `(() => { try { return String(${code.trim()}); } catch (e) { return 'ERROR ' + e; } })()`);
    const r = osa([`set js to read (POSIX file "${file}") as «class utf8»`, `tell application "Dia" to execute (first tab of front window whose id is "${this.tab}") javascript js`]);
    return r.ok ? r.out : 'ERROR ' + r.err.slice(0, 200);
  }
  async newTab(url) { sh('open', ['-a', this.app, url]); }
  async quit() {
    for (const t of this.mine()) osa([`tell application "Dia" to close (first tab of front window whose id is "${t.id}")`]);
    await sleep(700);
    quitByMenu(this.name);
    await sleep(700);
    for (let i = 0; i < 60 && this.mainPid(); i++) await sleep(200);
  }
}

export function make(key, opts) {
  return key === 'dia' ? new Dia() : key === 'kite' ? new Kite(opts) : key === 'safari' ? new Safari() : key === 'firefox' || key === 'zen' ? new Firefox(opts, key) : key === 'ardia' ? new Ardia(opts) : new Chromium(key, opts);
}

/** JSON from a page script that returns a JSON string, whatever the transport wrapped it in. */
export function parse(value) {
  let v = value;
  for (let i = 0; i < 3 && typeof v === 'string'; i++) { try { v = JSON.parse(v); } catch (e) { break; } }
  return v;
}

/** Waits until document.readyState is complete for the page whose URL contains `match`. */
export async function waitLoaded(browser, match, seconds = 45) {
  const end = Date.now() + seconds * 1000;
  while (Date.now() < end) {
    const state = parse(await browser.js(`JSON.stringify([document.readyState, location.href])`));
    if (Array.isArray(state) && state[0] === 'complete' && (!match || state[1].includes(match))) return true;
    await sleep(250);
  }
  return false;
}
