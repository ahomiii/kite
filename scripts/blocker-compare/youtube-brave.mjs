// Brave side of the YouTube ad check (NETWORK: plays real YouTube videos, logged out).
// The same steps and sampler as youtube-ads.py (Kite), so the two are comparable: each video
// is loaded directly, played, seeked once; then more videos are reached by clicking a
// related one. Brave runs headless with a throwaway profile and with audio muted
// (--mute-audio): no window, no sound. Only the Brave it started is stopped.
//
//   node scripts/blocker-compare/youtube-brave.mjs [--watch S] [--seek S] [--chain N] [--warmup S]
//        [--json FILE] [VIDEO_ID ...]
//
// Shields stay at Brave's defaults. The baseline that shows these videos carry ads right
// now is `youtube-ads.py --off` (Kite with ad blocking off).
import { spawn, spawnSync } from 'node:child_process';
import { appendFileSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import net from 'node:net';

const here = dirname(fileURLToPath(import.meta.url));
const SAMPLER = readFileSync(join(here, 'youtube-sampler.js'), 'utf8').split('\n').filter(l => !l.startsWith('//')).join('\n');
const DEFAULT_VIDEOS = ['kJQP7kiw5Fk', 'JGwWNGJdvx8', '9bZkp7q19f0', 'OPf0YbXqDm0', '0e3GPea1Tyg', 'aircAruvnKk', 'dQw4w9WgXcQ', 'hY7m5jjJ9mM'];
const args = process.argv.slice(2);
let watch = 30, seek = 15, chain = 6, warmup = 45, out = null; const videos = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--watch') watch = +args[++i];
  else if (args[i] === '--seek') seek = +args[++i];
  else if (args[i] === '--chain') chain = +args[++i];
  else if (args[i] === '--warmup') warmup = +args[++i];
  else if (args[i] === '--json') out = args[++i];
  else videos.push(args[i]);
}
if (!videos.length) videos.push(...DEFAULT_VIDEOS);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const watchURL = v => v.startsWith('http') ? v : 'https://www.youtube.com/watch?v=' + v;
const port = await new Promise(r => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => r(p)); }); });
const profile = mkdtempSync(join(tmpdir(), 'brave-youtube-'));
const front = () => spawnSync('lsappinfo', ['front'], { encoding: 'utf8' }).stdout.trim();
const frontBefore = front();
const brave = spawn('/Applications/Brave Browser.app/Contents/MacOS/Brave Browser', ['--headless=new', '--mute-audio', '--use-mock-keychain',
  `--user-data-dir=${profile}`, `--remote-debugging-port=${port}`, '--no-first-run', '--no-default-browser-check', '--window-size=1280,900',
  '--autoplay-policy=no-user-gesture-required', 'about:blank'], { stdio: 'ignore', detached: false });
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
  return { ready, close: () => ws.close(), send: (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })); }) };
}

const CONSENT = `(() => {
  if (location.host.startsWith('consent.')) {
    const b = [...document.querySelectorAll('button, input[type=submit]')].find(b => /reject|elutas|ablehnen/i.test(b.innerText || b.value || b.getAttribute('aria-label') || ''));
    if (b) { b.click(); return 'rejected'; }
    return 'consent page';
  }
  const box = document.querySelector('ytd-consent-bump-v2-lightbox tp-yt-paper-dialog, ytd-consent-bump-v2-lightbox');
  if (!box || !box.querySelector('button')) return document.cookie.includes('SOCS=') ? 'answered' : 'none';
  const b = [...box.querySelectorAll('button')].find(b => /^reject|elutas|ablehnen/i.test(((b.getAttribute('aria-label') || '') + ' ' + (b.innerText || '')).trim()));
  if (b) { b.click(); return 'rejected'; }
  return 'dialog without a reject button';
})()`;
const PLAY_STATE = `(() => { const p = document.getElementById('movie_player'); const v = p && p.querySelector('video'); return JSON.stringify({ player: !!p, t: v ? v.currentTime : -1 }); })()`;
const NEXT = `(() => {
  const here = new URLSearchParams(location.search).get('v');
  const seen = window.__kiteSeen = window.__kiteSeen || new Set();
  if (here) seen.add(here);
  const links = [...document.querySelectorAll('#secondary a[href^="/watch?v="], ytd-watch-next-secondary-results-renderer a[href^="/watch?v="], #related a[href^="/watch?v="]')];
  for (const a of links) {
    const id = new URL(a.href, location.href).searchParams.get('v');
    if (!id || seen.has(id) || a.href.includes('&list=')) continue;
    const r = a.getBoundingClientRect();
    if (r.width < 10 || r.height < 10) continue;
    seen.add(id);
    if (window.__kiteYT) window.__kiteYT.reset();
    a.click();
    return id;
  }
  return null;
})()`;

const results = [];
function record(r) {
  const problems = [];
  if (r.ad) problems.push(`AD in player (${Object.keys(r.signals).sort().join(',')}, ${r.adMs} ms)`);
  if (r.wall) problems.push('ad-blocker wall');
  if (r.error) problems.push('player error: ' + r.error);
  if (r.playability) problems.push('unplayable: ' + r.playability);
  if (r.pageAds && r.pageAds.length) problems.push('page ads: ' + r.pageAds.join(','));
  if (!r.ad && !(r.contentPlayed >= 3)) problems.push(`content did not play (${r.contentPlayed} s, ${r.start})`);
  r.problems = problems; r.browser = 'brave'; r.at = Date.now() / 1000;
  results.push(r);
  const resp = r.response || {};
  console.log(`${(r.videoId || '').padEnd(11)} ${(r.via || '').padEnd(5)} ${r.ad ? 'AD  ' : 'ok  '} start ${String(r.firstContentMs).padStart(5)} ms  played ${String(r.contentPlayed).padStart(5)} s  buffering ${String(r.bufferingMs).padStart(4)} ms  placements ${resp.adPlacements ?? '-'}/${resp.adSlots ?? '-'}/${resp.playerAds ?? '-'}  ${(r.title || '').slice(0, 34)}  ${problems.join('; ')}`);
  if (out) appendFileSync(out, JSON.stringify(r) + '\n');
}

try {
  await json('/json/version');
  await sleep(warmup * 1000);   // the component updater fetches the Shields lists on a fresh profile
  const target = await json(`/json/new?${encodeURIComponent('about:blank')}`, 'PUT');
  const s = session(target.webSocketDebuggerUrl); await s.ready;
  await s.send('Page.enable');
  const evaluate = async expression => {
    const r = await s.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    const v = r.result?.result?.value;
    try { return typeof v === 'string' && /^[[{]/.test(v) ? JSON.parse(v) : v; } catch (e) { return v; }
  };
  const navigate = async url => {
    await s.send('Page.navigate', { url });
    for (let i = 0; i < 60; i++) { if (await evaluate('document.readyState') === 'complete') break; await sleep(250); }
  };
  const consent = async () => {
    for (let i = 0; i < 9; i++) {
      const state = await evaluate(CONSENT);
      if (state === 'rejected') { await sleep(2500); return true; }
      if (state === 'answered') return false;
      await sleep(700);
    }
    return false;
  };
  const advancing = async () => { const a = await evaluate(PLAY_STATE); await sleep(1600); const b = await evaluate(PLAY_STATE); return a && b && b.t > a.t + 0.2; };
  const startPlayback = async () => {
    if (await advancing()) return 'autoplay';
    await evaluate(`(() => { const b = document.querySelector('.ytp-large-play-button') || document.querySelector('.ytp-play-button'); if (b) b.click(); })()`);
    if (await advancing()) return 'click';
    await evaluate(`(() => { const p = document.getElementById('movie_player'); try { p.playVideo(); } catch (e) {} })()`);
    return await advancing() ? 'playVideo()' : 'did not start';
  };
  const finish = async () => {
    const start = await startPlayback();
    await sleep(watch * 1000);
    let seekedTo = null;
    if (seek > 0) {
      seekedTo = await evaluate(`(() => { const p = document.getElementById('movie_player'); try { const d = p.getDuration(); if (!(d > 60)) return null; p.seekTo(Math.floor(d * 0.55), true); return Math.floor(d * 0.55); } catch (e) { return String(e); } })()`);
      if (seekedTo !== null) await sleep(seek * 1000);
    }
    const report = await evaluate('JSON.stringify(window.__kiteYT ? window.__kiteYT.report() : { missing: true })') || { missing: true };
    return Object.assign(report, { start, seekedTo, kind: 'watch' });
  };
  for (const v of videos) {
    await navigate(watchURL(v));
    if (await consent()) await navigate(watchURL(v));
    for (let i = 0; i < 40; i++) { if (await evaluate(`!!document.getElementById('movie_player')`)) break; await sleep(250); }
    await evaluate(SAMPLER);
    record(Object.assign(await finish(), { via: 'load', requested: watchURL(v) }));
  }
  for (let i = 0; i < chain; i++) {
    if (await evaluate('!!window.__kiteYT') !== true) await evaluate(SAMPLER);
    const id = await evaluate(NEXT);
    if (typeof id !== 'string' || id.length < 6) { console.log('no related video to click'); break; }
    for (let j = 0; j < 30; j++) { if (String(await evaluate('location.href')).includes(id)) break; await sleep(400); }
    record(Object.assign(await finish(), { via: 'click', requested: watchURL(id) }));
  }
  const ads = results.filter(r => r.ad).length;
  console.log(`== ${results.length} watches: ${ads} with an ad, ${results.filter(r => r.contentPlayed >= 3).length} played, ${results.filter(r => r.wall).length} walls, ${results.filter(r => r.error || r.playability).length} errors`);
  s.close();
} finally {
  if (front() !== frontBefore) console.error(`note: frontmost app changed during the run (${frontBefore} -> ${front()})`);
  try { brave.kill('SIGTERM'); } catch (e) {}
  for (const pid of pids()) { try { process.kill(pid, 'SIGTERM'); } catch (e) {} }
  await sleep(2000);
  for (const pid of pids()) { try { process.kill(pid, 'SIGKILL'); } catch (e) {} }
  rmSync(profile, { recursive: true, force: true });
}
