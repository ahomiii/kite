// Interleaved page loads: every browser loads the same site within seconds of the others, the
// order rotating per site and per round. One JSON line per load in <out>/loads.jsonl.
//
//   node loads.mjs --out DIR [--browsers kite,kite-off,kite-plain,chrome,brave] [--sites "URL URL"]
//                  [--rounds 3] [--settle 4] [--cold] [--net] [--offset 0] [--passes 1]
//
// A round = launch every browser (data kept from the round before: warm disk cache, new
// processes), load each site once per browser, quit. --cold wipes cookies / cache / storage
// before the first round (filter lists stay). --passes 2 loads each site a second time in the same
// session right after the first pass. Run inside the bench slot:
//   KITE_SLOT_POOL=bench KITE_BUILD_SLOTS=1 scripts/build-slot.sh node scripts/research/xb/loads.mjs …
import { appendFileSync, existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { make, sleep, frontPid, screenState, COLLECT, here } from './lib.mjs';
const DECLINE = join(here, 'decline.js');

const argv = process.argv.slice(2);
const opt = (name, fallback) => { const i = argv.indexOf('--' + name); return i < 0 ? fallback : argv[i + 1]; };
const flag = name => argv.includes('--' + name);
const out = opt('out'); if (!out) { console.error('--out DIR'); process.exit(2); }
mkdirSync(out, { recursive: true });
const SIX = 'https://edition.cnn.com/ https://www.yahoo.com/ https://harrypotter.fandom.com/wiki/Harry_Potter https://www.speedtest.net/ https://www.theverge.com/ https://www.forbes.com/';
const sites = opt('sites', SIX).split(/[ ,]+/).filter(Boolean);
const specs = opt('browsers', 'kite,kite-off,kite-plain,chrome,brave').split(',');
const rounds = +opt('rounds', 3), settle = +opt('settle', 4) * 1000, offset = +opt('offset', 0), passes = +opt('passes', 1);
const browsers = specs.map(s => make(s, join(out, 'profiles'), { net: flag('net'), app: opt('app') }));
const file = join(out, opt('name', 'loads') + '.jsonl');
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);

async function launchAll() {
  for (const b of browsers) {
    await b.launch();
    const marker = join(b.dir, '.prepped');
    if (!existsSync(marker)) {   // first launch of this profile: filter lists are fetched (Brave) or compiled (Kite)
      const wait = b.kind === 'brave' ? 80000 : b.kind === 'kite' ? 30000 : 12000;
      log(`${b.key}: first launch, waiting ${wait / 1000} s`);
      await sleep(wait); writeFileSync(marker, '');
    } else await sleep(b.kind === 'kite' ? 2000 : 6000);
  }
}
async function quitAll() { for (const b of browsers) { try { await b.quit(); } catch (e) { log('quit', b.key, String(e)); } } }

let stopping = false;
process.on('SIGINT', async () => { if (stopping) return; stopping = true; await quitAll(); process.exit(130); });
process.on('SIGTERM', async () => { if (stopping) return; stopping = true; await quitAll(); process.exit(143); });

try {
  for (let r = 0; r < rounds && !stopping; r++) {
    const round = r + offset;
    const cold = flag('cold') && r === 0;
    if (cold) for (const b of browsers) b.wipeData();
    await launchAll();
    // A launching app can be the "front" one for a moment without taking the screen (it is launched with -g): only a lasting change stops the run.
    if (browsers.some(b => b.pid && b.pid === frontPid())) throw new Error('one of the launched browsers is frontmost: stopping');
    for (let pass = 1; pass <= passes; pass++) {
      for (let i = 0; i < sites.length && !stopping; i++) {
        const order = browsers.map((_, k) => browsers[(k + round + i) % browsers.length]);
        for (const b of order) {
          const state = screenState();
          const res = await b.load(sites[i]);
          await sleep(settle);
          let page = await b.js(COLLECT);
          try { page = JSON.parse(page); } catch (e) { page = { error: String(page).slice(0, 300) }; }
          const actions = flag('net') || b.kind === 'kite' ? await b.actions() : undefined;
          // --decline (cold round): refuse non-essential cookies once, so later rounds load the page as it opens with that choice stored.
          let declined;
          if (flag('decline') && cold && pass === 1) {
            try { declined = JSON.parse(await b.js(DECLINE)); } catch (e) { declined = ['ERROR ' + e]; }
            if (declined.length) { await sleep(3000); await b.load(sites[i]); await sleep(settle); }
          }
          const line = { at: new Date().toISOString(), round, pass, temp: cold && pass === 1 ? 'cold' : pass > 1 ? 'session' : 'relaunch', site: sites[i], browser: b.key, position: order.indexOf(b),
            ...state, outcome: res.outcome, ms: Math.round(res.ms || 0), events: res.events, page, actions, declined };
          await b.load('about:blank');
          appendFileSync(file, JSON.stringify(line) + '\n');
          const n = page.nav || {};
          log(`r${round} p${pass} ${b.key.padEnd(11)} ${new URL(sites[i]).hostname.padEnd(24)} ${res.outcome} ttfb ${n.responseStart} fcp ${page.fcp} dcl ${n.dclEnd} load ${n.loadEnd} res ${(page.resources || []).length} vis ${page.vis}${page.error ? ' ' + page.error : ''}`);
        }
      }
    }
    await quitAll();
    await sleep(2000);
  }
} catch (e) { log('ERROR', String(e && e.stack || e)); await quitAll(); process.exitCode = 1; }
