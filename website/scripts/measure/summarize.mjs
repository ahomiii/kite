// The website table from a run-all.sh output folder: best of 3 for every timed or memory row.
//   node summarize.mjs <out dir>
import { readFileSync, existsSync } from 'node:fs';
const out = process.argv[2];
const rows = (f) => existsSync(`${out}/${f}`) ? readFileSync(`${out}/${f}`, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [];
const B = ['kite', 'safari', 'chrome', 'brave'];
const min = (a) => a.length ? Math.min(...a) : null;
const r = {};
// Pages every browser opened at least once (a run where the page never painted doesn't count).
const valid = rows('links.jsonl').filter((x) => x.clickToLoadMs != null && x.clickToFcpMs != null);
const COMMON = [...new Set(valid.map((x) => x.start))].filter((s) => B.every((b) => valid.some((x) => x.browser === b && x.start === s)));
for (const b of B) {
  const launch = rows('launch.jsonl').filter((x) => x.browser === b && x.round > 1 && x.windowMs);
  const links = rows('links.jsonl').filter((x) => x.browser === b && x.clickToLoadMs != null && x.clickToFcpMs != null && COMMON.includes(x.start));
  const perPage = [...new Set(links.map((x) => x.start))].map((s) => min(links.filter((x) => x.start === s).map((x) => x.clickToLoadMs)));
  const sites = rows('sites.jsonl').filter((x) => x.browser === b && x.memoryMB);
  const ads = rows(`ads/${b}.jsonl`);
  r[b] = {
    launchMs: min(launch.map((x) => x.windowMs)), launchRuns: launch.map((x) => x.windowMs),
    launchLoadedMs: min(launch.map((x) => x.loadedMs).filter(Boolean)),
    linkMs: perPage.length ? Math.round(perPage.reduce((s, x) => s + x, 0) / perPage.length) : null, linkPerPage: perPage, linkErrors: rows('links.jsonl').filter((x) => x.browser === b && x.error).length,
    memoryMB: min(sites.map((x) => x.memoryMB)), memoryRuns: sites.map((x) => x.memoryMB),
    adsShown: ads.length ? ads.reduce((s, x) => s + (x.visibleAds || 0), 0) : null, adRequests: ads.length ? ads.reduce((s, x) => s + (x.adRequests || 0), 0) : null, adPages: ads.length,
  };
}
const sizes = existsSync(`${out}/sizes.txt`) ? readFileSync(`${out}/sizes.txt`, 'utf8') : '';
for (const [b, re] of [['kite', /Kite\.app/], ['chrome', /Chrome\.app/], ['brave', /Brave/], ['safari', /Safari\.app/]]) {
  const line = sizes.split('\n').find((l) => re.test(l));
  if (line) r[b].sizeMB = Math.round(+line.split(/\s+/)[0] / 1024);
}
console.log(JSON.stringify(r, null, 2));
