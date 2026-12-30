// Brave vs Kite on the same pages, request and DOM level. One JSON line per (site, browser) in
// <out>/pages.jsonl: every request each browser blocked or loaded (all frames), and measure.js's
// view of the page after a scroll. No consent is given or refused: the page is left as it opens.
//
//   node diff.mjs --out DIR [--browsers kite,brave] [--sites "URL URL"] [--wait 8]
import { appendFileSync, existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { make, sleep, frontPid } from '../xb/lib.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const opt = (name, fallback) => { const i = argv.indexOf('--' + name); return i < 0 ? fallback : argv[i + 1]; };
const out = opt('out'); mkdirSync(out, { recursive: true });
export const TWENTY = ['https://edition.cnn.com/', 'https://www.yahoo.com/', 'https://harrypotter.fandom.com/wiki/Harry_Potter', 'https://www.speedtest.net/', 'https://www.theverge.com/', 'https://www.forbes.com/',
  'https://www.dailymail.co.uk/home/index.html', 'https://www.theguardian.com/international', 'https://www.nytimes.com/', 'https://www.independent.co.uk/',
  'https://www.allrecipes.com/recipe/10813/best-chocolate-chip-cookies/', 'https://weather.com/', 'https://www.accuweather.com/', 'https://www.imdb.com/',
  'https://www.msn.com/', 'https://www.tomshardware.com/', 'https://www.reuters.com/', 'https://www.espn.com/', 'https://www.telegraph.co.uk/', 'https://www.foxnews.com/'];
const sites = opt('sites') ? opt('sites').split(/[ ,]+/).filter(Boolean) : TWENTY;
const wait = +opt('wait', 8) * 1000;
const browsers = opt('browsers', 'kite,brave').split(',').map(s => make(s, join(out, 'profiles'), { net: true, app: opt('app') }));
const file = join(out, opt('name', 'pages') + '.jsonl');
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const quitAll = async () => { for (const b of browsers) { try { await b.quit(); } catch (e) {} } };
process.on('SIGINT', async () => { await quitAll(); process.exit(130); });
process.on('SIGTERM', async () => { await quitAll(); process.exit(143); });
try {
  for (const b of browsers) {
    await b.launch();
    const marker = join(b.dir, '.prepped');
    if (!existsSync(marker)) { const w = b.kind === 'brave' ? 80000 : b.kind === 'kite' ? 30000 : 12000; log(`${b.key}: first launch, waiting ${w / 1000} s`); await sleep(w); writeFileSync(marker, ''); } else await sleep(b.kind === 'kite' ? 2000 : 8000);
  }
  if (browsers.some(b => b.pid && b.pid === frontPid())) throw new Error('one of the launched browsers is frontmost');
  for (let i = 0; i < sites.length; i++) {
    for (const b of i % 2 ? [...browsers].reverse() : browsers) {
      const res = await b.load(sites[i]);
      await sleep(wait);
      const scroll = await b.js(join(here, 'scroll.js'));
      await sleep(5000);
      let page = await b.js(join(here, 'measure.js'));
      try { page = JSON.parse(page); } catch (e) { page = { error: String(page).slice(0, 300) }; }
      const actions = await b.actions();
      await b.load('about:blank');
      appendFileSync(file, JSON.stringify({ at: new Date().toISOString(), site: sites[i], browser: b.key, kind: b.kind, outcome: res.outcome, ms: Math.round(res.ms || 0), page, actions }) + '\n');
      const blocked = b.kind === 'kite' ? actions.filter(a => /blockedLoad/.test(a[2])).length : actions.filter(a => a.blocked || /BLOCKED_BY_CLIENT/.test(a.failed || '')).length;
      log(`${b.key.padEnd(6)} ${new URL(sites[i]).hostname.padEnd(26)} ${res.outcome} blocked ${blocked} adReq ${page.adRequests} ads ${(page.visibleAds || []).length} banner ${page.cookieBanner} cmp ${(page.cmp || []).filter(c => c.visible).map(c => c.sel).join(',')} overlays ${(page.overlays || []).length} lock ${page.scrollLock}${page.error ? ' ' + page.error : ''}`);
    }
  }
} catch (e) { log('ERROR', String(e && e.stack || e)); process.exitCode = 1; }
await quitAll();
