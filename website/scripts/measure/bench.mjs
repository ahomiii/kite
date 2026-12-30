// Launch, page load, memory and CPU for Kite, Safari, Chrome and Brave, on screen, one at a time.
//   node bench.mjs prep   <out dir>              one profile per browser: visit each site once, decline cookies
//   node bench.mjs launch <out dir> [rounds=8]   launch with the first site; round 1 is the "first launch"
//   node bench.mjs sites  <out dir> [rounds=3]   launch, open the six sites as tabs, read memory and CPU
// Browsers run in turn inside each round (kite, safari, chrome, brave), never two at once.
// Results: <out>/launch.jsonl and <out>/sites.jsonl, one JSON line per run.
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { make, sleep, script, parse, sh, watchWindow, usage, waitLoaded, setWindow, getWindow, raise, osa, here } from './lib.mjs';
import { join } from 'node:path';

export const SITES = [
  'https://edition.cnn.com/',
  'https://www.yahoo.com/',
  'https://harrypotter.fandom.com/wiki/Harry_Potter',
  'https://www.speedtest.net/',
  'https://www.theverge.com/',
  'https://www.forbes.com/',
];
// Opening a link: a start page and the link on it that the pointer moves to, hovers and clicks.
export const LINKS = [
  ['https://en.wikipedia.org/wiki/Kite', '#mw-content-text p a[href$="/wiki/Bridle"]', '/wiki/Bridle'],
  ['https://news.ycombinator.com/', '.pagetop a[href="newest"]', '/newest'],
  ['https://www.apple.com/', 'a[href="/mac/"]', '/mac/'],
];
const ORDER = (process.env.BROWSERS || 'kite,safari,chrome,brave').split(',');
const [phase, out, roundsArg] = process.argv.slice(2);
mkdirSync(out, { recursive: true });
const profilesFile = `${out}/profiles.json`;
const profiles = existsSync(profilesFile) ? JSON.parse(readFileSync(profilesFile, 'utf8')) : {};
const browser = key => {
  if (key !== 'safari' && !profiles[key]) { profiles[key] = { profile: `${out}/profile-${key}`, port: { kite: 9461, chrome: 9562, brave: 9663 }[key] }; writeFileSync(profilesFile, JSON.stringify(profiles)); }
  return make(key, profiles[key]);
};
const load = () => sh('sysctl', ['-n', 'vm.loadavg']).stdout.trim();
const TIMING = `JSON.stringify((() => { const n = performance.getEntriesByType('navigation')[0]; const p = performance.getEntriesByName('first-contentful-paint')[0];
  return { url: location.href, origin: performance.timeOrigin, load: n ? n.loadEventEnd : 0, dcl: n ? n.domContentLoadedEventEnd : 0, fcp: p ? p.startTime : null, state: document.readyState, resources: performance.getEntriesByType('resource').length }; })())`;
const host = u => new URL(u).hostname.replace(/^www\./, '');
const place = b => setWindow(b.name, 110, 40, 1280, 860);

async function start(b, urls) {
  const seen = watchWindow(b.name, 40);
  const t0 = Date.now();
  b.launch(urls);
  const win = await seen;
  return { t0, win };
}

async function prep() {
  for (const key of ORDER) {
    const b = browser(key);
    const { win } = await start(b, ['about:blank']);
    if (!win) throw new Error(`${key}: no window`);
    await sleep(key === 'brave' ? 60000 : key === 'kite' ? 30000 : 3000);   // filter lists: fetched (Brave), compiled (Kite)
    place(b);
    await b.attach();
    for (const url of SITES) {
      await b.navigate(url);
      await sleep(9000);
      let declined = parse(await b.js(script('decline.js')));
      await sleep(3500);
      if (Array.isArray(declined) && declined.length) {
        const again = parse(await b.js(script('decline.js')));
        if (Array.isArray(again) && again.length && again[0] !== declined[0]) { declined = declined.concat(again); await sleep(3000); }
        await b.navigate(url);        // once more with the choice stored, so its files are cached too
        await sleep(8000);
      }
      console.log(JSON.stringify({ phase: 'prep', browser: key, site: host(url), declined }));
    }
    await b.quit();
    await sleep(3000);
  }
}

async function launch(rounds) {
  for (let r = 1; r <= rounds; r++) {
    for (const key of ORDER) {
      const b = browser(key);
      const before = load();
      const { t0, win } = await start(b, [SITES[0]]);
      if (!win) { console.error(`${key}: no window`); continue; }
      const line = { phase: 'launch', browser: key, round: r, first: r === 1, at: new Date().toISOString(), loadavg: before, windowMs: Math.round(win.time * 1000 - t0) };
      await sleep(key === 'safari' ? 9000 : 3000);
      try {
        await b.attach(host(SITES[0]));
        await waitLoaded(b, null, 30);
        await sleep(500);
        const t = parse(await b.js(TIMING));
        if (t && typeof t === 'object') {
          line.navStartMs = Math.round(t.origin - t0);
          line.loadedMs = t.load ? Math.round(t.origin + t.load - t0) : null;
          line.dclMs = t.dcl ? Math.round(t.origin + t.dcl - t0) : null;
          line.fcpMs = t.fcp ? Math.round(t.origin + t.fcp - t0) : null;
          line.pageLoadMs = t.load ? Math.round(t.load) : null;
        } else line.error = String(t).slice(0, 200);
      } catch (e) { line.error = String(e).slice(0, 200); }
      appendFileSync(`${out}/launch.jsonl`, JSON.stringify(line) + '\n');
      console.log(JSON.stringify(line));
      await b.quit();
      await sleep(4000);
    }
  }
}

async function sites(rounds) {
  for (let r = 1; r <= rounds; r++) {
    for (const key of ORDER) {
      const b = browser(key);
      const before = load();
      const { t0, win } = await start(b, [SITES[0]]);
      if (!win) { console.error(`${key}: no window`); continue; }
      await sleep(1500);
      place(b);
      await sleep(8500);
      for (const url of SITES.slice(1)) { await b.newTab(url); await sleep(10000); }
      await sleep(10000);
      const pid = b.mainPid();
      const a = usage(pid);
      await sleep(30000);
      const c = usage(pid);
      const line = { phase: 'sites', browser: key, round: r, at: new Date().toISOString(), loadavg: before, tabs: SITES.length,
        memoryMB: a.memoryMB, processes: a.processes, cpuLoadSeconds: a.cpuSeconds, cpuIdle30s: Math.round((c.cpuSeconds - a.cpuSeconds) * 1000) / 1000, memoryAfterIdleMB: c.memoryMB, pages: {} };
      // Page timings, read only now so nothing was attached while the pages loaded.
      try {
        if (key === 'safari') {
          const n = +osa(['tell application "Safari" to count of tabs of front window']).out || 0;
          for (let i = 1; i <= n; i++) {
            osa([`tell application "Safari" to set current tab of front window to tab ${i} of front window`]);
            await sleep(700);
            const t = parse(await b.js(TIMING));
            if (t && t.url) line.pages[host(t.url)] = { load: Math.round(t.load), dcl: Math.round(t.dcl), fcp: t.fcp && Math.round(t.fcp), resources: t.resources };
          }
        } else if (key === 'kite') {
          for (const tab of await b.tabs()) {
            b.tab = tab;
            const t = parse(await b.js(TIMING));
            if (t && t.url) line.pages[host(t.url)] = { load: Math.round(t.load), dcl: Math.round(t.dcl), fcp: t.fcp && Math.round(t.fcp), resources: t.resources };
          }
        } else {
          for (const page of await b.pages()) {
            if (!/^https?:/.test(page.url)) continue;
            await b.attach(page.url);
            const t = parse(await b.js(TIMING));
            if (t && t.url) line.pages[host(t.url)] = { load: Math.round(t.load), dcl: Math.round(t.dcl), fcp: t.fcp && Math.round(t.fcp), resources: t.resources };
          }
        }
      } catch (e) { line.error = String(e).slice(0, 200); }
      const loads = Object.values(line.pages).map(p => p.load).filter(Boolean);
      line.pagesLoaded = loads.length;
      line.sumLoadMs = loads.reduce((s, x) => s + x, 0);
      appendFileSync(`${out}/sites.jsonl`, JSON.stringify(line) + '\n');
      console.log(JSON.stringify(line));
      await b.quit();
      await sleep(5000);
    }
  }
}

// Opening a link, as a person would: the page is open, the pointer travels to a link (0.45 s), rests
// on it (0.7 s) and clicks. Measured: from the click to the next page's load event (0 when it had
// already loaded, as with a page Kite loaded ahead while the pointer rested on the link).
// Nothing may touch the tab before the click: Kite never swaps in a page it loaded ahead for a tab an
// agent drove, and the scripts reach Kite as an agent. So a first launch of each page finds where the
// link is; every measured run is a new launch of the same page in the same window, the pointer goes to
// that spot, and the page is read only after the click. The same steps in every browser.
const MOUSE = join(here, 'mouse');
const SPOT = (selector) => `JSON.stringify((() => { const a = [...document.querySelectorAll(${JSON.stringify(selector)})].find((e) => {
  const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && r.top >= 0 && r.bottom <= innerHeight; }); if (!a) return null;
  const r = a.getBoundingClientRect(); return [r.x + Math.min(r.width / 2, 40), r.y + r.height / 2, innerWidth, innerHeight]; })())`;
async function openAt(b, url) {
  const { win } = await start(b, [url]);
  if (!win) throw new Error('no window');
  await sleep(1500);
  place(b);
  await sleep(b.key === 'safari' ? 7500 : 6500);    // the page loads; nothing is asked of it
}
async function links(rounds) {
  const spots = {};
  for (let r = 1; r <= rounds; r++) {
    for (const key of ORDER) {
      for (const [url, selector, expect] of LINKS) {
        const b = browser(key);
        const line = { phase: 'links', browser: key, round: r, at: new Date().toISOString(), loadavg: load(), start: url };
        try {
          if (!spots[key + url]) {
            await openAt(b, url);
            await b.attach();
            await waitLoaded(b, null, 30);
            await sleep(1000);
            const spot = parse(await b.js(SPOT(selector)));
            await b.quit();
            await sleep(3000);
            if (!Array.isArray(spot)) throw new Error('link not on the first screen: ' + selector);
            spots[key + url] = spot;
          }
          const spot = spots[key + url];
          await openAt(b, url);
          raise(b.name);
          await sleep(500);
          const f = getWindow(b.name);
          const x = Math.round(f[0] + (f[2] - spot[2]) / 2 + spot[0]), y = Math.round(f[1] + f[3] - spot[3] + spot[1]);
          sh(MOUSE, ['glide', String(x - 260), String(y + 170), String(x), String(y), '450']);
          await sleep(700);
          const click = +sh(MOUSE, ['click', String(x), String(y)]).stdout.trim();
          await sleep(1500);
          await b.attach(expect);
          await waitLoaded(b, expect, 30);
          await sleep(500);
          const t = parse(await b.js(TIMING));
          if (!t || !String(t.url).includes(expect)) throw new Error('did not open ' + expect + ': ' + String(t && t.url).slice(0, 80));
          line.target = t.url;
          line.clickToLoadMs = Math.max(0, Math.round(t.origin + t.load - click));
          line.clickToFcpMs = t.fcp != null ? Math.max(0, Math.round(t.origin + t.fcp - click)) : null;
          line.navStartAfterClickMs = Math.round(t.origin - click);
        } catch (e) { line.error = String(e).slice(0, 200); }
        appendFileSync(`${out}/links.jsonl`, JSON.stringify(line) + '\n');
        console.log(JSON.stringify(line));
        await b.quit();
        await sleep(3000);
      }
    }
  }
}

if (phase === 'prep') await prep();
else if (phase === 'links') await links(+roundsArg || 3);
else if (phase === 'launch') await launch(+roundsArg || 8);
else if (phase === 'sites') await sites(+roundsArg || 3);
else console.error('usage: node bench.mjs prep|launch|sites <out dir> [rounds]');
