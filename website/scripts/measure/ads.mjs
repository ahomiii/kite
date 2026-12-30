// Ad-blocking comparison: the same page, the same viewport, the same steps in each browser.
//   node ads.mjs <kite|chrome|brave|safari> <out dir> [--viewport 1280x800] [--warmup S] URL...
// Per URL: load, wait 7 s, decline non-essential cookies (decline.js) and load the page again,
// wait 10 s, screenshot the first screen, scroll through the page (scroll.js), wait 6 s, count
// (adcount.js). Appends one JSON line per page to <out>/<browser>.jsonl.
import { appendFileSync, mkdirSync } from 'node:fs';
import { make, sleep, script, parse, setWindow, getWindow, raise, screenshot, watchWindow, usage, osa } from './lib.mjs';

const args = process.argv.slice(2);
const key = args.shift(), out = args.shift();
let vw = 1280, vh = 760, warmup = null; const urls = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--viewport') [vw, vh] = args[++i].split('x').map(Number);
  else if (args[i] === '--warmup') warmup = +args[++i];
  else urls.push(args[i]);
}
mkdirSync(out, { recursive: true });
const slug = u => new URL(u).hostname.replace(/^www\./, '').replace(/\W+/g, '-');
const b = make(key);
const seen = watchWindow(b.name, 40);
b.launch(['about:blank']);
const win = await seen;
if (!win) { console.error(`${key}: no window`); process.exit(1); }
await sleep(2500);
// Fresh profiles fetch (Brave) or compile (Kite) their filter lists on first launch.
await sleep((warmup ?? (key === 'brave' ? 60 : key === 'kite' ? 30 : 2)) * 1000);
await b.attach();

async function fit() {
  setWindow(b.name, 110, 40, vw, vh + 100);
  await sleep(700);
  for (let i = 0; i < 3; i++) {
    const inner = parse(await b.js('JSON.stringify([innerWidth, innerHeight])'));
    const f = getWindow(b.name);
    if (!Array.isArray(inner) || !f) return null;
    if (inner[0] === vw && inner[1] === vh) return { frame: f, inner };
    setWindow(b.name, 110, 40, f[2] + (vw - inner[0]), f[3] + (vh - inner[1]));
    await sleep(700);
  }
  return { frame: getWindow(b.name), inner: parse(await b.js('JSON.stringify([innerWidth, innerHeight])')) };
}

try {
  await fit();            // once before the first page, so a first-run window has settled
  await sleep(1000);
  for (const url of urls) {
    await b.navigate(url);
    // As early as each browser allows: keep every Resource Timing entry (the default keeps 250).
    for (let i = 0; i < (key === 'safari' ? 2 : 6); i++) { await sleep(key === 'safari' ? 100 : 400); await b.js('(() => { try { performance.setResourceTimingBufferSize(20000); return 1; } catch (e) { return 0; } })()'); }
    await sleep(7000);
    const fitted = await fit();
    // Decline non-essential cookies, then load the page again so every browser shows the page
    // as it opens once that choice is stored.
    let declined = parse(await b.js(script('decline.js')));
    await sleep(3500);
    if (Array.isArray(declined) && declined.length) {
      const again = parse(await b.js(script('decline.js')));   // a second layer, where there is one
      if (Array.isArray(again) && again.length && again[0] !== declined[0]) { declined = declined.concat(again); await sleep(3000); }
      const landed = String(parse(await b.js('location.href')));
      await b.navigate(/consent\./.test(landed) ? url : landed.startsWith('http') ? landed : url);
      for (let i = 0; i < (key === 'safari' ? 2 : 6); i++) { await sleep(key === 'safari' ? 100 : 400); await b.js('(() => { try { performance.setResourceTimingBufferSize(20000); return 1; } catch (e) { return 0; } })()'); }
      await sleep(10000);
    } else {
      await sleep(3000);
    }
    await b.js(script('popups.js'));
    await sleep(1500);
    raise(b.name);
    await sleep(600);
    // Brave asks to install Widevine on sites with video. Escape closes that prompt (nothing is installed).
    if (key === 'brave') { osa(['tell application "System Events" to key code 53']); await sleep(800); }
    const f = fitted?.frame || getWindow(b.name);
    const shots = {};
    if (f) {
      const x = f[0] + Math.round((f[2] - vw) / 2), y = f[1] + f[3] - vh;
      shots.page = `${out}/${key}-${slug(url)}.png`; screenshot(shots.page, [x, y, vw, vh]);
      shots.window = `${out}/${key}-${slug(url)}-window.png`; screenshot(shots.window, f);
    }
    await b.js(script('scroll.js'));
    for (let i = 0; i < 30; i++) { await sleep(key === 'safari' ? 2500 : 600); if (String(await b.js('window.__kiteScroll')).includes('done')) break; }
    await sleep(6000);
    const m = parse(await b.js(script('adcount.js')));
    if (b.loadedRequests && typeof m === 'object') {
      // Chrome and Brave: count what really loaded (see lib.mjs), with the same host list.
      const pattern = new RegExp(script('adcount.js').match(/const AD_HOSTS = \/(.+)\/i;/)[1], 'i');
      const site = new URL(url).hostname.split('.').slice(-2).join('.');
      const hosts = b.loadedRequests(pattern).filter(h => h !== new URL(m.url || url).hostname);
      m.adRequestsResourceTiming = m.adRequests; m.adHostsResourceTiming = m.adHosts;
      m.adRequests = hosts.length; m.adHosts = [...new Set(hosts)].sort();
    }
    const pid = b.mainPid();
    const line = { browser: key, requested: url, declined, at: new Date().toISOString(), viewport: fitted?.inner, frame: f, shots, ...(typeof m === 'object' ? m : { raw: String(m).slice(0, 300) }), usage: pid ? usage(pid) : null };
    appendFileSync(`${out}/${key}.jsonl`, JSON.stringify(line) + '\n');
    console.log(JSON.stringify({ browser: key, site: slug(url), title: line.title, viewport: line.viewport, visibleAds: line.visibleAds, first: line.firstScreenAds, adRequests: line.adRequests, hosts: line.adHosts?.length, cookieBanner: line.cookieBanner, declined: line.declined, resources: line.resources, load: line.load, ads: (line.ads || []).map(a => `${a.w}x${a.h}@${a.y}`).join(' ') }));
  }
} finally {
  if (!process.env.KEEP) await b.quit();
}
