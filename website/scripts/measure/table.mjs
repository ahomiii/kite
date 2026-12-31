// The website table from suite.mjs's results: the best of three valid runs for every row.
//   node table.mjs <results dir> [--write]     prints the table; --write also saves summary.json and RESULTS.md there
// invalid.json (optional) lists runs that don't count, each with the reason:
//   [{ "phase": "sites", "browser": "dia", "round": 2, "site": "...", "at": "...", "why": "Amazon showed a robot check" }]
// (site and at only where needed). speedo-owner.jsonl (optional): the owner's own Speedometer runs; they are the table's
// scores then, and the suite's runs stay beside them. Kite's lines carry the engine they ran on.
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
const [dir, flag] = process.argv.slice(2);
const ORDER = ['kite', 'safari', 'chrome', 'brave', 'firefox', 'dia', 'helium', 'edge', 'ardia', 'zen'];
const json = f => existsSync(join(dir, f)) ? JSON.parse(readFileSync(join(dir, f), 'utf8')) : null;
const invalid = json('invalid.json') || [], sizes = json('sizes.json') || {};
const rows = phase => !existsSync(join(dir, `${phase}.jsonl`)) ? [] : readFileSync(join(dir, `${phase}.jsonl`), 'utf8').split('\n').filter(Boolean).map(l => JSON.parse(l))
  .filter(x => !x.error && !invalid.some(i => i.phase === phase && i.browser === x.browser && (i.round == null || i.round === x.round) && (!i.site || i.site === x.site) && (!i.at || i.at === x.at) && (!i.engine || i.engine === x.engine)));
const min = a => a.length ? Math.min(...a) : null, max = a => a.length ? Math.max(...a) : null;
const L = { launch: rows('launch'), links: rows('links'), sites: rows('sites'), ads: rows('ads'), speedo: rows('speedo') };
const owner = Object.fromEntries(rows('speedo-owner').map(x => [x.browser, x.score]));
/** One browser's best values; Kite's per engine. */
function values(b, engine) {
  const of = p => L[p].filter(x => x.browser === b && (!engine || x.engine === engine));
  const launch = of('launch').filter(x => !x.warmup && x.windowMs).map(x => x.windowMs);
  const pages = {};
  for (const x of of('links')) if (x.clickToLoadMs != null) (pages[new URL(x.start).hostname] ||= []).push(x.clickToLoadMs);
  const best = Object.values(pages).map(min), memory = of('sites').map(x => x.memoryMB).filter(Boolean);
  const rounds = {};
  for (const x of of('ads')) if (x.visibleAds != null) (rounds[x.round] ||= []).push(x.visibleAds);
  const adRuns = Object.values(rounds).filter(r => r.length === 5).map(r => r.reduce((s, n) => s + n, 0)), speed = of('speedo').map(x => x.score).filter(Boolean);
  return { launchMs: min(launch), launchRuns: launch, linkMs: best.length === 2 ? (best[0] + best[1]) / 2 : null, linkRuns: pages, memoryMB: min(memory), memoryRuns: memory, ads: min(adRuns), adRuns, speedometer: owner[b] ?? max(speed), speedometerSuite: max(speed), speedometerRuns: speed };
}
const out = {};
for (const b of ORDER) {
  out[b] = values(b);
  if (b === 'kite') { const w = values(b, 'webkit'), c = values(b, 'chromium'); out[b] = { ...out[b], webkit: w, chromium: c }; }
  if (sizes[b] != null) out[b].size = sizes[b];
}
const md = ['| | Opens in | Opens a link in | Memory, 8 sites | Ads, 5 sites | Speedometer 3.1, owner | Speedometer 3.1, suite | App size |', '|---|---|---|---|---|---|---|---|'];
const line = (name, key, v, size, engine) => `| ${name} | ${v.launchMs ?? ''} ms (${v.launchRuns.join(', ')}) | ${v.linkMs ?? ''} ms (${Object.values(v.linkRuns).map(r => r.join(', ')).join(' / ')}) | ${v.memoryMB ?? ''} MB (${v.memoryRuns.join(', ')}) | ${v.ads ?? ''} (${v.adRuns.join(', ')}) | ${engine === 'webkit' ? '' : owner[key] ?? ''} | ${v.speedometerSuite ?? ''} (${v.speedometerRuns.join(', ')}) | ${size ?? ''} |`;
for (const b of ORDER) {
  if (b === 'kite') { md.push(line('Kite, WebKit', 'kite', out.kite.webkit, sizes.kite, 'webkit'), line('Kite, Chromium', 'kite', out.kite.chromium)); }
  else md.push(line(b[0].toUpperCase() + b.slice(1), b, out[b], sizes[b]));
}
console.log(md.join('\n'));
if (flag === '--write') { writeFileSync(join(dir, 'summary.json'), JSON.stringify(out, null, 1) + '\n'); writeFileSync(join(dir, 'RESULTS.md'), `# Results\n\nThe best run counts; every valid run is in brackets. Links: Wikipedia / Hacker News, best of each averaged.${Object.keys(owner).length ? ' Speedometer: the table shows the owner\'s runs (speedo-owner.jsonl); the suite\'s runs used new test profiles.' : ''}\n\n${md.join('\n')}\n` + (invalid.length ? `\nNot counted:\n\n${invalid.map(i => `- ${i.browser}, ${i.phase}${i.round ? `, run ${i.round}` : ''}${i.site ? `, ${i.site}` : ''}: ${i.why}`).join('\n')}\n` : '')); }
