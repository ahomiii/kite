// Which filter of which list decides a request (or styles / scripts a page), for Brave's own
// lists (copied from a fresh Brave profile's components) and for Kite's bundled sources.
// The matcher is Ghostery's adblocker library (uBO / EasyList / AdGuard syntax, MPL-2.0),
// installed outside the repo: ORACLE_MODULES=<dir with node_modules/@ghostery/adblocker>.
//
//   node oracle.mjs req <page URL> <request URL> [type=script]
//   node oracle.mjs site <page URL>                 site-specific cosmetic + scriptlet filters per list
//   node oracle.mjs batch <file.jsonl>              lines of {page, url, type}; prints verdict per line
import { readFileSync, readdirSync, existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const require = createRequire(join(process.env.ORACLE_MODULES || here, 'x.js'));
const { FiltersEngine, Request } = require('@ghostery/adblocker');
export const BRAVE = process.env.BRAVE_LISTS;
export const KITE = join(here, '..', '..', '..', 'ThirdParty', 'filters', 'sources');

const cache = new Map();
function engine(file) {
  if (!cache.has(file)) cache.set(file, FiltersEngine.parse(readFileSync(file, 'utf8'), { debug: true, loadCosmeticFilters: true, loadNetworkFilters: true, enableHtmlFiltering: true, loadExtendedSelectors: true }));
  return cache.get(file);
}
export function lists(which) {
  const out = [];
  if (which !== 'kite' && BRAVE) for (const n of ['default', 'privacy', 'firstparty', 'cookie', 'cookie-exceptions', 'mobile-promo']) if (existsSync(join(BRAVE, n + '.txt'))) out.push(['brave:' + n, join(BRAVE, n + '.txt')]);
  if (which !== 'brave') for (const f of readdirSync(KITE).filter(f => f.endsWith('.txt')).sort()) out.push(['kite:' + f.replace('.txt', ''), join(KITE, f)]);
  if (which !== 'brave') out.push(['kite:local', join(KITE, '..', 'local-rules.txt')]);
  return out;
}
/** Per list: the blocking filter, the exception, the redirect, if any. */
export function verdict(page, url, type = 'script', which) {
  const request = Request.fromRawDetails({ url, sourceUrl: page, type });
  const out = {};
  for (const [name, file] of lists(which)) {
    const r = engine(file).match(request);
    const csp = [];
    if (r.filter || r.exception || r.redirect) out[name] = { match: r.match, filter: r.filter && r.filter.rawLine, exception: r.exception && r.exception.rawLine, redirect: r.redirect && r.redirect.filename };
  }
  return out;
}
/** Combined decision of one browser's lists (an exception in any list of a component lifts a block of that component: lists are merged per browser here). */
export function decide(page, url, type, which) {
  const v = verdict(page, url, type, which);
  const mine = Object.entries(v).filter(([k]) => k.startsWith(which + ':'));
  const blocks = mine.filter(([, x]) => x.filter).map(([k, x]) => `${k} ${x.filter}`);
  const exceptions = mine.filter(([, x]) => x.exception).map(([k, x]) => `${k} ${x.exception}`);
  const important = blocks.some(b => /\$(.*,)?important/.test(b));
  return { blocked: blocks.length > 0 && (exceptions.length === 0 || important), blocks, exceptions, redirect: mine.map(([, x]) => x.redirect).find(Boolean) || null };
}
export function site(page, which) {
  const u = new URL(page);
  const out = {};
  for (const [name, file] of lists(which)) {
    const e = engine(file);
    const { filters } = e.getCosmeticsFilters({ url: page, hostname: u.hostname, domain: u.hostname.split('.').slice(-2).join('.'), getBaseRules: false, getInjectionRules: true, getExtendedRules: true, getRulesFromDOM: false, getRulesFromHostname: true, callerContext: { tabId: 1 } }) || {};
    const m = e.matchCosmeticFilters ? null : null;
    const specific = (e.cosmetics.getCosmeticsFilters ? e.cosmetics.getCosmeticsFilters({ domain: u.hostname.split('.').slice(-2).join('.'), hostname: u.hostname, getBaseRules: false, getInjectionRules: true, getExtendedRules: true, getRulesFromHostname: true, getRulesFromDOM: false, allowGenericHides: true, allowSpecificHides: true, hidingStyle: undefined }) : null);
    if (specific) {
      const raws = [...(specific.injections || []), ...(specific.extended || []), ...(specific.stylesheet ? [] : [])];
      out[name] = { injections: (specific.injections || []).map(f => f.rawLine), extended: (specific.extended || []).length, styles: (specific.stylesheet || '').length };
    }
  }
  return out;
}
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [cmd, a, b, c] = process.argv.slice(2);
  if (cmd === 'req') console.log(JSON.stringify(verdict(a, b, c || 'script'), null, 1));
  else if (cmd === 'site') console.log(JSON.stringify(site(a), null, 1));
  else if (cmd === 'batch') for (const line of readFileSync(a, 'utf8').split('\n').filter(Boolean)) { const j = JSON.parse(line); console.log(JSON.stringify({ ...j, brave: decide(j.page, j.url, j.type || 'script', 'brave'), kite: decide(j.page, j.url, j.type || 'script', 'kite') })); }
}
