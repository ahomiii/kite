// Where a Kite page load spends its time: `sample` on the tab's web content process (and the
// networking and UI processes) from just before the navigation until after `load`.
//
//   node profile.mjs --out DIR --browser kite|kite-off|kite-plain --url URL [--warm 1] [--seconds 6]
//
// The tab first loads about:blank (WebKit keeps that process for the navigation), so the sampler
// is attached before the page starts. Timings of a sampled run are not benchmark numbers.
import { mkdirSync, writeFileSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { join } from 'node:path';
import { make, sleep, sh, COLLECT, ROOT } from './lib.mjs';

const argv = process.argv.slice(2);
const opt = (name, fallback) => { const i = argv.indexOf('--' + name); return i < 0 ? fallback : argv[i + 1]; };
const out = opt('out'); mkdirSync(out, { recursive: true });
const url = opt('url'), seconds = +opt('seconds', 6), warm = +opt('warm', 1);
const b = make(opt('browser', 'kite'), join(out, 'profiles'), { app: opt('app') });
const TOOL = join(ROOT, '.build-perf/benchtool');
const procs = () => sh(TOOL, ['procs', String(b.pid)]).stdout.split('\n').filter(Boolean).map(l => l.split('\t'));
try {
  await b.launch();
  await sleep(+opt('wait', 2) * 1000);   // a first launch of a profile compiles its lists: --wait 30
  for (let i = 0; i < warm; i++) { await b.load(url); await sleep(4000); }   // warm: caches, lists mapped, generic-cosmetics memory
  await b.load('about:blank'); await sleep(1500);
  const rows = procs();
  writeFileSync(join(out, 'procs.txt'), rows.map(r => r.join('\t')).join('\n'));
  const samplers = [];
  for (const r of rows) {
    const pid = r[0], name = (r[r.length - 1] || '').split('/').pop();
    const kind = /WebContent/.test(name) ? 'web' : /Networking/.test(name) ? 'net' : /GPU/.test(name) ? 'gpu' : +pid === b.pid ? 'ui' : null;
    if (!kind) continue;
    samplers.push(new Promise(res => { const c = spawn('sample', [pid, String(seconds), '1', '-mayDie', '-file', join(out, `${opt('tag', b.key)}-${kind}-${pid}.sample.txt`)], { stdio: 'ignore' }); c.on('close', res); }));
  }
  await sleep(700);
  const res = await b.load(url);
  await sleep(1500);
  let page = await b.js(COLLECT); try { page = JSON.parse(page); } catch (e) {}
  writeFileSync(join(out, `${opt('tag', b.key)}-load.json`), JSON.stringify({ res, page, actions: await b.actions(), procsAfter: procs() }));
  await Promise.all(samplers);
  console.log(b.key, url, res.outcome, 'fcp', page.fcp, 'dcl', page.nav && page.nav.dclEnd, 'load', page.nav && page.nav.loadEnd, JSON.stringify(res.events));
} finally { await b.quit(); }
