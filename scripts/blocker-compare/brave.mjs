// Brave side of the ad-blocker comparison (NETWORK: loads real sites).
// Launches Brave Browser headless with a throwaway profile (--user-data-dir): no
// window, never frontmost. Drives it over the DevTools protocol, runs measure.js on each page
// and prints one JSON line per URL. Quits only the Brave it started.
//
//   node scripts/blocker-compare/brave.mjs [--warmup S] [--settle S] URL...
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import net from 'node:net';

const here = dirname(fileURLToPath(import.meta.url));
const MEASURE = readFileSync(join(here, 'measure.js'), 'utf8').split('\n').filter(l => !l.startsWith('//')).join('\n');
const args = process.argv.slice(2);
let warmup = 45, settle = 4, customJS = null; const urls = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--warmup') warmup = +args[++i];
  else if (args[i] === '--settle') settle = +args[++i];
  else if (args[i] === '--js-file') customJS = readFileSync(args[++i], 'utf8').split('\n').filter(l => !l.startsWith('//')).join('\n');
  else urls.push(args[i]);
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
const port = await new Promise(r => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => r(p)); }); });
const profile = mkdtempSync(join(tmpdir(), 'brave-compare-'));
// Headless (no window, never activates or takes keystrokes); Shields work the same.
const front = () => spawnSync('lsappinfo', ['front'], { encoding: 'utf8' }).stdout.trim();
const frontBefore = front();
const brave = spawn('/Applications/Brave Browser.app/Contents/MacOS/Brave Browser', ['--headless=new', '--use-mock-keychain', `--user-data-dir=${profile}`,
  `--remote-debugging-port=${port}`, '--no-first-run', '--no-default-browser-check', '--window-size=1280,900', 'about:blank'],
  { stdio: 'ignore', detached: false });
const pids = () => spawnSync('pgrep', ['-f', `user-data-dir=${profile}`], { encoding: 'utf8' }).stdout.split('\n').filter(Boolean).map(Number);

async function json(path, method = 'GET') {
  for (let i = 0; i < 100; i++) {
    try { const r = await fetch(`http://127.0.0.1:${port}${path}`, { method }); return await r.json(); } catch (e) { await sleep(300); }
  }
  throw new Error('no DevTools endpoint');
}

function session(wsUrl) {
  const ws = new WebSocket(wsUrl); let id = 0; const pending = new Map();
  ws.onmessage = e => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } };
  const ready = new Promise(r => ws.onopen = r);
  return {
    ready, close: () => ws.close(),
    send: (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })); }),
  };
}

try {
  await json('/json/version');
  await sleep(warmup * 1000);  // component updater fetches the Shields lists on a fresh profile
  for (const url of urls) {
    const t0 = Date.now();
    const target = await json(`/json/new?${encodeURIComponent('about:blank')}`, 'PUT');
    const s = session(target.webSocketDebuggerUrl); await s.ready;
    await s.send('Page.enable');
    await s.send('Page.navigate', { url });
    // wait for load, then for the network to settle
    for (let i = 0; i < 60; i++) {
      const r = await s.send('Runtime.evaluate', { expression: 'document.readyState', returnByValue: true });
      if (r.result?.result?.value === 'complete') break;
      await sleep(500);
    }
    await sleep(2500);
    if (url.includes('turtlecute') && !customJS) {
      await s.send('Runtime.evaluate', { expression: "document.querySelector('#start_test') && document.querySelector('#start_test').click()" });
      await sleep(25000);
    }
    await sleep(settle * 1000);
    const r = await s.send('Runtime.evaluate', { expression: customJS || MEASURE, returnByValue: true });
    let m; try { m = JSON.parse(r.result.result.value); } catch (e) { m = { raw: JSON.stringify(r).slice(0, 300) }; }
    m.browser = 'brave'; m.requested = url; m.wall = Math.round((Date.now() - t0) / 100) / 10;
    console.log(JSON.stringify(m));
    s.close();
    try { await fetch(`http://127.0.0.1:${port}/json/close/${target.id}`); } catch (e) {}
  }
} finally {
  if (front() !== frontBefore) console.error(`WARNING: frontmost app changed (${frontBefore} -> ${front()})`);
  try { brave.kill('SIGTERM'); } catch (e) {}
  for (const pid of pids()) { try { process.kill(pid, 'SIGTERM'); } catch (e) {} }
  await sleep(2000);
  for (const pid of pids()) { try { process.kill(pid, 'SIGKILL'); } catch (e) {} }
  rmSync(profile, { recursive: true, force: true });
}
