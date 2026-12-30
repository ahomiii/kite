// Reads diff.mjs's pages.jsonl and explains every difference between Brave and Kite with the filter
// that causes it (oracle.mjs over Brave's own list files and Kite's bundled sources).
//
//   ORACLE_MODULES=<dir> BRAVE_LISTS=<dir> node analyze.mjs <out dir> [--name pages] [--md]
//
// Per site: requests Brave blocked that loaded in Kite ("Kite misses"), requests Kite blocked that
// loaded in Brave ("Kite ahead"), consent notices, visible ads, scroll lock. A request is keyed by
// host + path (queries differ per load). "Loaded" in Brave = a server answered (or the disk cache
// did); a request Brave answered itself with a stand-in resource counts as blocked ("redirected").
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { decide } from './oracle.mjs';

const argv = process.argv.slice(2);
const opt = (name, fallback) => { const i = argv.indexOf('--' + name); return i < 0 ? fallback : argv[i + 1]; };
const dir = argv[0];
const rows = readFileSync(join(dir, opt('name', 'pages') + '.jsonl'), 'utf8').split('\n').filter(Boolean).map(l => JSON.parse(l));
const TRACKER = /(^|\.)(doubleclick\.net|googlesyndication\.com|googleadservices\.com|google-analytics\.com|googletagmanager\.com|googletagservices\.com|amazon-adsystem\.com|criteo\.(com|net)|taboola\.com|outbrain\.com|adform\.net|rubiconproject\.com|pubmatic\.com|openx\.net|adnxs\.com|casalemedia\.com|smartadserver\.com|hotjar\.com|scorecardresearch\.com|quantserve\.com|quantcount\.com|moatads\.com|adsrvr\.org|teads\.tv|connect\.facebook\.net|bat\.bing\.com|clarity\.ms|3lift\.com|sharethrough\.com|media\.net|indexww\.com|demdex\.net|omtrdc\.net|chartbeat\.(com|net)|newrelic\.com|nr-data\.net|sentry\.io|doubleverify\.com|adsafeprotected\.com|imasdk\.googleapis\.com|id5-sync\.com|liadm\.com|crwdcntrl\.net|bluekai\.com|krxd\.net|rlcdn\.com|permutive\.(com|app)|parsely\.com|amplitude\.com|segment\.(io|com)|optimizely\.com|connatix\.com|jwpltx\.com|cxense\.com|piano\.io|tinypass\.com|privacy-mgmt\.com|cookielaw\.org|onetrust\.com|ml314\.com|brightline\.tv|mediamelon\.com|zeotap\.com|adtrafficquality\.google|btloader\.com|pub\.network|ad\.gt|privacymanager\.io)$/i;
const key = u => { try { const x = new URL(u); return x.hostname + x.pathname; } catch (e) { return u; } };
const host = u => { try { return new URL(u).hostname; } catch (e) { return ''; } };
const TYPE = { Script: 'script', XHR: 'xhr', Fetch: 'xhr', Image: 'image', Stylesheet: 'stylesheet', Document: 'sub_frame', Font: 'font', Media: 'media', Ping: 'ping', Other: 'other', script: 'script', img: 'image', xmlhttprequest: 'xhr', fetch: 'xhr', iframe: 'sub_frame', link: 'stylesheet', css: 'image', beacon: 'ping' };

function braveSets(row) {
  const blocked = new Map(), loaded = new Map(), redirected = new Map();
  for (const r of row.actions || []) {
    if (!/^https?:/.test(r.url)) continue;
    const k = key(r.url), t = TYPE[r.type] || 'other';
    if (r.blocked || /BLOCKED_BY_CLIENT/.test(r.failed || '')) blocked.set(k, { url: r.url, type: t });
    else if (r.status && (r.ip || r.fromDisk)) loaded.set(k, { url: r.url, type: t });
    else if (r.status && !r.ip && !r.fromDisk && !r.memoryCache) redirected.set(k, { url: r.url, type: t });   // answered without a server: a stand-in
    else if (r.status) loaded.set(k, { url: r.url, type: t });
  }
  return { blocked, loaded, redirected };
}
function kiteSets(row) {
  const blocked = new Map(), loaded = new Map();
  for (const a of row.actions || []) if (/blockedLoad/.test(a[2]) && /^https?:/.test(a[3])) blocked.set(key(a[3]), { url: a[3], list: a[1].split('.').slice(0, 3).join('.') });
  for (const r of (row.page.resources || [])) if (/^https?:/.test(r[0])) loaded.set(key(r[0]), { url: r[0], type: TYPE[r[1]] || 'other' });
  return { blocked, loaded };
}
const sites = [...new Set(rows.map(r => r.site))];
const totals = { kiteMiss: 0, kiteAhead: 0, kiteTrackers: 0, braveTrackers: 0, kiteBanners: 0, braveBanners: 0 };
const reasons = new Map();
for (const site of sites) {
  const k = rows.find(r => r.site === site && r.kind === 'kite'), b = rows.find(r => r.site === site && r.kind === 'brave');
  if (!k || !b) continue;
  const K = kiteSets(k), B = braveSets(b);
  const page = site;
  const kiteMiss = [...K.loaded].filter(([x]) => B.blocked.has(x) || B.redirected.has(x));
  const kiteAhead = [...B.loaded].filter(([x]) => K.blocked.has(x));
  const kTrack = [...K.loaded.values()].filter(v => TRACKER.test(host(v.url)) && host(v.url) !== host(site));
  // Brave: top-frame and subframe requests both; trackers that got an answer from a server.
  const bTrack = [...B.loaded.values()].filter(v => TRACKER.test(host(v.url)) && host(v.url) !== host(site));
  totals.kiteMiss += kiteMiss.length; totals.kiteAhead += kiteAhead.length; totals.kiteTrackers += kTrack.length; totals.braveTrackers += bTrack.length;
  totals.kiteBanners += k.page.cookieBanner ? 1 : 0; totals.braveBanners += b.page.cookieBanner ? 1 : 0;
  console.log(`\n### ${host(site)}`);
  console.log(`Kite: ${K.blocked.size} blocked, ${K.loaded.size} loaded (top frame), ${kTrack.length} tracker requests loaded, banner ${k.page.cookieBanner}, visible ads ${(k.page.visibleAds || []).length}, scroll lock ${k.page.scrollLock}`);
  console.log(`Brave: ${B.blocked.size} blocked, ${B.redirected.size} answered with a stand-in, ${B.loaded.size} loaded (all frames), ${bTrack.length} tracker requests loaded, banner ${b.page.cookieBanner}, visible ads ${(b.page.visibleAds || []).length}, scroll lock ${b.page.scrollLock}`);
  const cmp = p => [...(p.cmp || []).filter(c => c.visible).map(c => `${c.sel} ${c.w}x${c.h}`), ...(p.overlays || []).map(o => `overlay ${o.tag}#${o.id}.${o.cls.slice(0, 30)} ${o.w}x${o.h} "${o.text.slice(0, 50)}"`)].join('; ');
  if (k.page.cookieBanner || b.page.cookieBanner) console.log(`Consent UI — Kite: ${cmp(k.page) || 'none'} | Brave: ${cmp(b.page) || 'none'}`);
  if (kiteMiss.length) console.log(`Kite misses (${kiteMiss.length}): Brave blocked these, Kite loaded them`);
  const seen = new Set();
  for (const [x, v] of kiteMiss) {
    const h = host(v.url); if (seen.has(h + '|' + v.type)) continue; seen.add(h + '|' + v.type);
    const bd = decide(page, v.url, v.type, 'brave'), kd = decide(page, v.url, v.type, 'kite');
    const why = bd.blocks[0] || (bd.redirect ? 'redirect ' + bd.redirect : 'no Brave list rule found (CNAME / other Shields feature?)');
    const kwhy = kd.blocked ? `Kite's sources block it too (${kd.blocks[0]}): lost in conversion or shadowed` : kd.exceptions.length ? `Kite source exception: ${kd.exceptions[0]}` : kd.blocks.length ? `blocked but excepted: ${kd.exceptions[0]}` : 'no rule in Kite\'s sources';
    console.log(`  - ${B.redirected.has(x) ? '[stand-in] ' : ''}${v.type} ${x.slice(0, 90)}\n      Brave: ${why.slice(0, 200)}\n      Kite: ${kwhy.slice(0, 200)}`);
    const tag = (bd.blocks[0] || '').split(' ')[0] || 'other'; reasons.set(tag, (reasons.get(tag) || 0) + 1);
  }
  if (kiteAhead.length) console.log(`Kite ahead (${kiteAhead.length}): Kite blocked these, Brave loaded them`);
  const seen2 = new Set();
  for (const [x, v] of kiteAhead) {
    const h = host(v.url); if (seen2.has(h)) continue; seen2.add(h);
    const bd = decide(page, v.url, v.type, 'brave'), kd = decide(page, v.url, v.type, 'kite');
    console.log(`  - ${v.type} ${x.slice(0, 90)}  [${K.blocked.get(x).list}]\n      Kite: ${(kd.blocks[0] || '?').slice(0, 160)}\n      Brave: ${(bd.exceptions[0] ? 'exception ' + bd.exceptions[0] : bd.blocks[0] ? 'has a rule (' + bd.blocks[0] + ') but loaded: first-party / standard mode?' : 'no rule').slice(0, 200)}`);
  }
  if (kTrack.length) console.log(`Trackers still loading in Kite: ${[...new Set(kTrack.map(v => host(v.url)))].join(', ')}`);
  if (bTrack.length) console.log(`Trackers still loading in Brave: ${[...new Set(bTrack.map(v => host(v.url)))].join(', ')}`);
}
console.log('\n## Totals', JSON.stringify(totals), '\nBrave lists behind Kite\'s misses:', JSON.stringify([...reasons]));
