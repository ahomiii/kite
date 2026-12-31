// Every comparison on the website for one browser at a time, on screen, the way a person uses it:
// a new profile (first run gone through by hand beforehand, declining every data-sharing offer and
// keeping the default browser), each measurement 3 times, the best counting.
//   node suite.mjs <browser> <out dir> open            launch its profile and leave it open (first run by hand)
//   node suite.mjs <browser> <out dir> close           quit it
//   node suite.mjs <browser> <out dir> [phases]        prep,launch,links,sites,ads (default); speedo only when named
// Kite runs in Efficiency mode for memory (sites) and in Performance mode for everything else.
// Results: <out>/<phase>.jsonl, one JSON line per run. Promotions: <out>/peek/<browser>/*.jpg (the
// screen after every launch and before every quit) and <out>/peek-<browser>.jsonl (the tabs open then).
import { appendFileSync, existsSync, mkdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { make, owner, sleep, script, parse, sh, watchWindow, usage, waitLoaded, setWindow, getWindow, raise, osa, here } from './lib.mjs';

// Eight sites a person opens on an ordinary day, all usable without signing in.
export const SITES = [
  'https://www.google.com/',   // not a search: Google answers many in a row with a robot check
  'https://www.youtube.com/',
  'https://en.wikipedia.org/wiki/Kite',
  'https://www.reddit.com/',
  'https://www.amazon.com/',
  'https://www.bbc.com/news',
  'https://www.imdb.com/',
  'https://www.espn.com/',
]
export const AD_SITES = [
  'https://edition.cnn.com/',
  'https://www.yahoo.com/',
  'https://harrypotter.fandom.com/wiki/Harry_Potter',
  'https://www.speedtest.net/',
  'https://www.ign.com/',
];
export const LINKS = [
  ['https://en.wikipedia.org/wiki/Kite', '#mw-content-text p a[href$="/wiki/Bridle"]', '/wiki/Bridle'],
  ['https://news.ycombinator.com/', '.pagetop a[href="newest"]', '/newest'],
];
export const SPEEDOMETER = 'https://browserbench.org/Speedometer3.1/';
const PORTS = { kite: 9461, chrome: 9562, brave: 9663, dia: 9966, helium: 9367, firefox: 9268, edge: 9764, ardia: 9865, zen: 9169 };
const RUNS = +(process.env.RUNS || 3);
const ROUND = +(process.env.ROUND || 1);   // speedo: which of the three runs this is (the browsers take turns)

const [key, out, what = 'links,sites,ads'] = process.argv.slice(2);
mkdirSync(out, { recursive: true });
const b = make(key, key === 'safari' ? undefined : { profile: join(out, `profile-${key}`), port: PORTS[key] });
// Kite's engine for this run: KITE_ENGINE=chromium|webkit (default webkit), noted in every line.
if (key === 'kite') { b.engine = process.env.KITE_ENGINE || 'webkit'; if (b.engine === 'chromium') b.installEngine(); }
const MOUSE = join(here, 'mouse');
const load = () => sh('sysctl', ['-n', 'vm.loadavg']).stdout.trim();
const host = u => new URL(u).hostname.replace(/^www\./, '');
const place = () => setWindow(b.name, 110, 40, 1280, 860);
const write = (phase, line) => { if (key === 'kite') line.engine = b.engine; appendFileSync(join(out, `${phase}.jsonl`), JSON.stringify(line) + '\n'); console.log(JSON.stringify(line)); };
const TIMING = `JSON.stringify((() => { const n = performance.getEntriesByType('navigation')[0]; const p = performance.getEntriesByName('first-contentful-paint')[0];
  return { url: location.href, origin: performance.timeOrigin, load: n ? n.loadEventEnd : 0, dcl: n ? n.domContentLoadedEventEnd : 0, fcp: p ? p.startTime : null, state: document.readyState }; })())`;

// ---- Promotions: what is on screen, and which tabs are open, after each launch and before each quit.
const peekLog = join(out, `peek-${key}.jsonl`);
let peekN = existsSync(peekLog) ? readFileSync(peekLog, 'utf8').split('\n').filter(Boolean).length : 0;
async function peek(label) {
  const dir = join(out, 'peek', key);
  mkdirSync(dir, { recursive: true });
  const file = join(dir, `${String(++peekN).padStart(3, '0')}-${label}.jpg`);
  sh('screencapture', ['-x', '-t', 'jpg', file]);
  sh('sips', ['-Z', '1400', file, '--out', file]);
  const tabs = await Promise.race([b.tabUrls(), sleep(6000).then(() => ['(no answer)'])]);
  const windows = +osa([`tell application "System Events" to count windows of process "${b.name}"`]).out || 0;
  appendFileSync(peekLog, JSON.stringify({ n: peekN, label, at: new Date().toISOString(), windows, tabs }) + '\n');
}

async function start(urls) {
  for (let attempt = 1; ; attempt++) {
    const seen = watchWindow(owner(key), 40);
    const t0 = Date.now();
    b.launch(urls);
    const win = await seen;
    // Kite 1.1.0 on Chromium sometimes loses the address it is started with (a bug of that version): such a start is repeated.
    if (key !== 'kite' || b.engine !== 'chromium' || !win || !urls.length || attempt === 8) return { t0, win };
    await sleep(2500);
    if ((await b.tabs()).length) return { t0, win };
    write('lost', { browser: key, at: new Date().toISOString(), windowMs: Math.round(win.time * 1000 - t0) });
    await quit();
  }
}
async function quit() { await b.quit(); await sleep(1500); }

/** The page's top-left corner on screen: the real pointer moves to a known spot over the page and
    the page reports where in it the pointer landed (clientX, clientY). Works with sidebars, toolbars
    and full-screen layouts alike, and with Brave, which hides the page's real screen position. */
async function viewportOrigin() {
  await b.js(`(() => { window.__vp = null; addEventListener('mousemove', e => { window.__vp = [e.clientX, e.clientY]; }); return 1; })()`);
  raise(b.name);
  await sleep(300);
  const f = getWindow(b.name);
  const cx = Math.round(f[0] + f[2] / 2), cy = Math.round(f[1] + f[3] / 2);
  sh(MOUSE, ['glide', String(cx - 40), String(cy - 30), String(cx), String(cy), '300']);
  await sleep(400);
  const c = parse(await b.js('JSON.stringify(window.__vp)'));
  return Array.isArray(c) ? [cx - c[0], cy - c[1]] : null;
}
/** The middle of the first visible element matching `selector` (or a button whose text matches `text`), in page coordinates. */
const SPOT = (selector, text) => `JSON.stringify((() => { const all = ${selector ? `[...document.querySelectorAll(${JSON.stringify(selector)})]` : `[...document.querySelectorAll('button, a, [role=button]')].filter(e => ${text}.test(e.textContent))`};
  const a = all.find(e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && r.top >= 0 && r.bottom <= innerHeight; }); if (!a) return null;
  const r = a.getBoundingClientRect(); return [r.x + Math.min(r.width / 2, 40), r.y + r.height / 2]; })())`;

// ---- Phases ---------------------------------------------------------------------------------

// Visits every site once and declines non-essential cookies, so every later run finds the same
// state: the choice stored, the files cached.
async function prep() {
  const { win } = await start([SITES[0]]);
  if (!win) throw new Error(`${key}: no window`);
  await sleep(4000);
  await peek('prep-start');
  await sleep(key === 'brave' ? 56000 : key === 'kite' ? 26000 : 3000);   // filter lists: fetched (Brave), compiled (Kite)
  place();
  await b.attach(host(SITES[0]));
  for (const url of [...SITES, ...AD_SITES.filter(u => !SITES.includes(u))]) {
    await b.navigate(url);
    await sleep(9000);
    let declined = parse(await b.js(script('decline.js')));
    await sleep(3500);
    if (Array.isArray(declined) && declined.length) {
      const again = parse(await b.js(script('decline.js')));
      if (Array.isArray(again) && again.length && again[0] !== declined[0]) { declined = declined.concat(again); await sleep(3000); }
      await b.navigate(url);
      await sleep(8000);
    }
    write('prep', { browser: key, site: host(url), declined });
  }
  await quit('prep');
}

// Opens in: from `open` to the app's first window on screen, with the first site. One launch to
// settle, then RUNS that count.
async function launch() {
  for (let r = 0; r <= RUNS; r++) {
    const before = load();
    const { t0, win } = await start([SITES[0]]);
    if (!win) { write('launch', { browser: key, round: r, error: 'no window' }); continue; }
    const line = { browser: key, round: r, warmup: r === 0, at: new Date().toISOString(), loadavg: before, windowMs: Math.round(win.time * 1000 - t0) };
    await sleep(4000);
    if (key !== 'safari') try {
      await b.attach(host(SITES[0]));
      await waitLoaded(b, null, 30);
      const t = parse(await b.js(TIMING));
      if (t && typeof t === 'object') line.loadedMs = t.load ? Math.round(t.origin + t.load - t0) : null;
    } catch (e) { line.error = String(e).slice(0, 200); }
    await peek(`launch-${r}`);
    write('launch', line);
    await quit(`launch-${r}`);
  }
}

// Opens a link in: the page is open, the real pointer travels to a link (0.45 s), rests on it
// (0.7 s) and clicks. From the click to the next page's load event (0 when it was already loaded).
// Nothing touches the tab before the click in a measured run (Kite never swaps in a page it loaded
// ahead for a tab an agent drove), so a first launch of each page finds where the link is on screen.
async function openAt(url) {
  const { t0, win } = await start([url]);
  if (!win) throw new Error('no window');
  win.t0 = t0;
  if (key === 'dia') { await sleep(700); await b.attach(host(url)); }   // Dia opens on the tab it had last
  await sleep(1000);
  place();
  await sleep(4000);
  return win;
}
async function links() {
  for (const [url, selector, expect] of LINKS) {
    let spot;
    try {
      await openAt(url);
      if (key === 'safari') {   // measured from outside: accessibility says where the link is
        await b.wake();
        await sleep(500);
        spot = b.outside('link', expect)?.spot;
        if (!spot) throw new Error('link not found: ' + expect);
      } else {
      await b.attach();
      await waitLoaded(b, null, 30);
      await sleep(1000);
      const vp = await viewportOrigin(), at = parse(await b.js(SPOT(selector)));
      if (!Array.isArray(vp) || !Array.isArray(at)) throw new Error('link not found on the first screen: ' + selector);
      spot = [Math.round(vp[0] + at[0]), Math.round(vp[1] + at[1])];
      }
    } catch (e) { write('links', { browser: key, start: url, error: String(e).slice(0, 200) }); }
    await quit('links-find');
    if (!spot) continue;
    for (let r = 1; r <= RUNS; r++) {
      const line = { browser: key, round: r, at: new Date().toISOString(), loadavg: load(), start: url, spot };
      try {
        const win = await openAt(url);
        line.windowMs = Math.round(win.time * 1000 - win.t0);
        raise(b.name);
        if (key === 'safari') await b.wake();
        await sleep(500);
        const [x, y] = spot;
        sh(MOUSE, ['glide', String(x - 260), String(y + 170), String(x), String(y), '450']);
        await sleep(700);
        const click = +sh(MOUSE, ['click', String(x), String(y)]).stdout.trim();
        if (key === 'safari') {   // the page's own "loaded" mark, asked every 8 ms from the click on
          const w = b.outside('wait', expect, 30);
          if (!w?.at) throw new Error('did not open ' + expect);
          // Read from outside, the mark comes 38 ms late (35 to 41 in six clicks in Kite's WebKit, compared with the page's own clock).
          Object.assign(line, { target: w.url, readMs: w.at - click, clickToLoadMs: Math.max(0, w.at - click - 38), from: 'accessibility' });
          write('links', line);
          await quit(`links-${r}`);
          continue;
        }
        await sleep(1000);
        await b.attach(expect);
        await waitLoaded(b, expect, 30);
        await sleep(500);
        const t = parse(await b.js(TIMING));
        if (!t || !String(t.url).includes(expect)) throw new Error('did not open ' + expect + ': ' + String(t && t.url).slice(0, 80));
        line.target = t.url;
        line.clickToLoadMs = Math.max(0, Math.round(t.origin + t.load - click));
      } catch (e) { line.error = String(e).slice(0, 200); }
      write('links', line);
      await quit(`links-${r}`);
    }
  }
}

// Memory with 8 sites open: launch with the first, open the others as tabs 4 s apart (as a person
// clicking links from elsewhere would: `open -a`), wait 3 minutes, then the app and all its helpers.
// Kite in Efficiency mode, where a tab hidden for a minute gives memory back.
async function sites() {
  if (key === 'kite') b.mode = 'efficiency';
  if (key === 'firefox' || key === 'zen') b.plain = true;   // Google answers an automated Firefox with a "sorry" page instead of results
  for (let r = 1; r <= RUNS; r++) {
    const before = load();
    const { win } = await start([SITES[0]]);
    if (!win) { write('sites', { browser: key, round: r, error: 'no window' }); continue; }
    await sleep(1000);
    place();
    await sleep(2000);
    sh('screencapture', ['-x', '-t', 'jpg', join(out, `sites-${key}-${r}.jpg`)]);
    for (const url of SITES.slice(1)) { await b.newTab(url); await sleep(2500); }
    await sleep(75000);   // with all 8 open, the same for every browser (Kite's Efficiency mode acts after a minute)
    const open = await b.tabUrls();
    const pid = b.mainPid(), a = usage(pid);
    write('sites', { browser: key, round: r, at: new Date().toISOString(), loadavg: before, tabs: open.length, urls: open, memoryMB: a.memoryMB, processes: a.processes, cpuSeconds: a.cpuSeconds });
    await proof(r);
    await quit(`sites-${r}`);
  }
  b.mode = undefined; b.plain = false;
}

/** After the memory was read: did every tab show its site (and not a robot check)? The pages say so themselves;
    Firefox and Zen run without a remote port here and Safari can't be scripted, so a picture of each tab does. */
async function proof(r) {
  if (b.plain || key === 'safari') {
    raise(b.name);
    for (let i = 0; i < SITES.length; i++) {
      osa([`tell application "System Events" to keystroke "${i + 1}" using command down`]);
      await sleep(1800);
      const f = getWindow(b.name), shot = join(out, `sites-${key}-${r}-tab${i}.jpg`);
      if (f) { sh('screencapture', ['-x', '-t', 'jpg', '-R', f.join(','), shot]); sh('sips', ['-Z', '700', shot]); }
    }
    return;
  }
  const pages = [];
  for (const url of SITES) {
    try { await b.attach(host(url).replace(/^edition\./, '')); pages.push([host(url), ...(parse(await b.js('JSON.stringify([document.title.slice(0, 60), (document.body ? document.body.innerText.length : 0), location.href.slice(0, 80)])')) || [])]); }
    catch (e) { pages.push([host(url), 'missing']); }
  }
  write('sites-proof', { browser: key, round: r, pages });
}

// Ads on the big sites: the same steps as ads.mjs (load, decline cookies, reload, screenshot,
// scroll through, count), RUNS times.
async function ads() {
  if (key === 'safari') return adsOutside();
  const vw = 1280, vh = 760;
  const fit = async () => {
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
  };
  const slug = u => new URL(u).hostname.replace(/^www\./, '').replace(/\W+/g, '-');
  const buffer = async () => { for (let i = 0; i < (key === 'safari' ? 2 : 6); i++) { await sleep(key === 'safari' ? 100 : 400); await b.js('(() => { try { performance.setResourceTimingBufferSize(20000); return 1; } catch (e) { return 0; } })()'); } };
  for (let r = 1; r <= RUNS; r++) {
    const { win } = await start([AD_SITES[0]]);
    if (!win) { write('ads', { browser: key, round: r, error: 'no window' }); continue; }
    await sleep(4000);
    
    await b.attach(host(AD_SITES[0]));
    await fit();
    let seen = 0;
    for (const url of AD_SITES) {
      try {
        await b.navigate(url);
        await buffer();
        await sleep(5000);
        const fitted = await fit();
        let declined = parse(await b.js(script('decline.js')));   // every run: Safari forgets the choice
        await sleep(2500);
        if (Array.isArray(declined) && declined.length) {
          const again = parse(await b.js(script('decline.js')));
          if (Array.isArray(again) && again.length && again[0] !== declined[0]) { declined = declined.concat(again); await sleep(3000); }
          const landed = String(parse(await b.js('location.href')));
          await b.navigate(/consent\./.test(landed) ? url : landed.startsWith('http') ? landed : url);
          await buffer();
          await sleep(6000);
        }
        await b.js(script('popups.js'));
        await sleep(500);
        raise(b.name);
        await sleep(600);
        const f = fitted?.frame || getWindow(b.name), shot = join(out, 'ads', `${key}-${r}-${slug(url)}.jpg`);
        if (f) { mkdirSync(join(out, 'ads'), { recursive: true }); sh('screencapture', ['-x', '-t', 'jpg', '-R', f.join(','), shot]); }
        await b.js(script('scroll.js'));
        for (let i = 0; i < 30; i++) { await sleep(key === 'safari' ? 2500 : 600); if (String(await b.js('window.__kiteScroll')).includes('done')) break; }
        await sleep(3000);
        const m = parse(await b.js(script('adcount.js')));
        seen += m?.visibleAds ?? 1;
        write('ads', { browser: key, round: r, site: slug(url), at: new Date().toISOString(), declined, viewport: fitted?.inner, shot,
          visibleAds: m?.visibleAds, firstScreenAds: m?.firstScreenAds, adRequests: m?.adRequests, title: m?.title, ads: (m?.ads || []).map(a => `${a.w}x${a.h}@${a.y}`) });
      } catch (e) { write('ads', { browser: key, round: r, site: slug(url), error: String(e).slice(0, 200) }); }
    }
    await quit(`ads-${r}`);
    if (!seen) break;   // no ads at all: the best of three can't be lower
  }
}

// The same steps in Safari from outside: accessibility finds the "reject" button and the ad frames, the wheel scrolls
// through the page, and every screen of it is kept as a picture, because some sites hide their ads from accessibility.
// Also for one site in Firefox and Zen (ADS_ONLY=<part of its address>): Fandom shows them a robot check while the remote port is open.
async function adsOutside() {
  const REJECT = '^(reject all|reject|decline|decline all|disagree|i do not agree|nem fogadom el|elutasít(om|ás)?( mindet| az összeset)?|az összes elutasítása)$';
  const slug = u => new URL(u).hostname.replace(/^www\./, '').replace(/\W+/g, '-');
  const dir = join(out, 'ads', 'safari');
  mkdirSync(dir, { recursive: true });
  for (let r = 1; r <= RUNS; r++) {
    const { win } = await start([AD_SITES[0]]);
    if (!win) { write('ads', { browser: key, round: r, error: 'no window' }); continue; }
    await sleep(3000);
    place();
    for (const url of AD_SITES) {
      await b.navigate(url);
      await sleep(6000);
      await b.wake();
      let declined = b.outside('button', REJECT, 'press')?.text;
      if (!declined && b.outside('button', '^(show purposes|manage (options|preferences|cookies)|cookie settings)$', 'press')?.text) { await sleep(2500); declined = b.outside('button', REJECT, 'press')?.text; }
      if (declined) { await sleep(3000); await b.navigate(url); await sleep(6000); }
      raise(b.name);
      const picture = n => { const f = getWindow(b.name), shot = join(dir, `${r}-${slug(url)}-${String(n).padStart(2, '0')}.jpg`); sh('screencapture', ['-x', '-t', 'jpg', '-R', f.join(','), shot]); sh('sips', ['-Z', '640', shot]); };
      for (let n = 0; n < 15; n++) { picture(n); sh(MOUSE, ['wheel', '1385', '500', '-608']); await sleep(450); }
      for (let n = 0; n < 4; n++) { sh(MOUSE, ['wheel', '1385', '500', '20000']); await sleep(200); }
      await sleep(3000);
      const m = b.outside('frames');
      write('ads', { browser: key, round: r, site: slug(url), at: new Date().toISOString(), declined: declined ? [declined] : [], from: 'accessibility', page: m?.url, pageFrame: m?.frame,
        labels: b.outside('labels', '^(ad|advertisement|sponsored|hirdetés)$'), frames: (m?.frames || []).filter(f => f.frame[2] >= 50 && f.frame[3] >= 50) });
    }
    await quit(`ads-${r}`);
  }
}

// Speedometer 3.1 on browserbench.org: a fresh start of the browser for every run, the real pointer clicks Start, and
// nothing is attached to the browser or asks it anything while the test runs (a DevTools connection costs speed).
// Kite runs it with its ad blocker off.
async function speedo() {
  if (key === 'kite') b.adBlocking = false;
  const line = { browser: key, round: ROUND, at: new Date().toISOString(), loadavg: load(), adBlocking: key === 'kite' ? false : undefined };
  const stuck = setTimeout(async () => { line.error = 'stopped: nothing for 13 minutes'; write('speedo', line); await quit('speedo'); process.exit(1); }, 13 * 60 * 1000);
  try {
    if (key === 'safari') {   // one start to find the button, a fresh one for the test: nothing asks the page anything while it runs
      const open = async () => { const { win } = await start([SPEEDOMETER]); if (!win) throw new Error('no window'); await sleep(2000); place(); await sleep(6000); raise(b.name); await sleep(500); };
      await open();
      await b.wake();
      await sleep(500);
      const spot = b.outside('button', '^start test')?.spot;
      line.viewport = b.outside('info')?.frame?.slice(2);
      await quit('speedo-find');
      if (!spot) throw new Error('no Start button');
      await open();
      await sleep(6000);
      const [x, y] = spot;
      sh(MOUSE, ['glide', String(x - 200), String(y + 140), String(x), String(y), '450']);
      await sleep(400);
      sh(MOUSE, ['click', String(x), String(y)]);
      await sleep(600);
      sh(MOUSE, ['glide', String(x), String(y), '40', '600', '400']);
      const t0 = Date.now();
      await sleep(60000);
      let done = false;
      while (!done && Date.now() - t0 < 6 * 60 * 1000) { done = (await b.tabUrls()).some(u => u.includes('#summary')); line.asked = (line.asked || 0) + 1; if (!done) await sleep(5000); }
      if (!done) throw new Error('did not finish');
      await sleep(1500);
      await b.wake();
      await sleep(500);
      const lines = sh(join(here, 'axpage'), ['text', String(b.mainPid())]).stdout.split('\n').map(t => t.trim());
      const n = lines.findIndex(t => /±/.test(t)) - 1;   // the score stands right before its "± ..." line
      Object.assign(line, { score: parseFloat(lines[n]), confidence: lines[n + 1] || '', from: 'accessibility', seconds: Math.round((Date.now() - t0) / 1000) });
      const f = getWindow(b.name);
      if (f) sh('screencapture', ['-x', '-t', 'jpg', '-R', f.join(','), join(out, `speedo-safari-${ROUND}.jpg`)]);
      write('speedo', line);
      await quit('speedo');
      clearTimeout(stuck);
      return;
    }
    const { win } = await start([SPEEDOMETER]);
    if (!win) throw new Error('no window');
    await sleep(2000);
    place();
    await sleep(6000);
    await b.attach('browserbench');
    await waitLoaded(b, 'browserbench', 40);
    raise(b.name);
    await sleep(500);
    const vp = await viewportOrigin(), at = parse(await b.js(SPOT(null, '/start test/i')));
    if (!Array.isArray(vp) || !Array.isArray(at)) throw new Error('no Start button');
    line.viewport = parse(await b.js('JSON.stringify([innerWidth, innerHeight])'));
    const detach = async () => { if (b.session) { b.session.close(); b.session = null; } if (b.endBidi) { await b.endBidi(); b.context = null; } };
    await detach();
    await sleep(6000);
    const x = Math.round(vp[0] + at[0]), y = Math.round(vp[1] + at[1]);
    sh(MOUSE, ['glide', String(x - 200), String(y + 140), String(x), String(y), '450']);
    await sleep(400);
    sh(MOUSE, ['click', String(x), String(y)]);
    await sleep(600);
    sh(MOUSE, ['glide', String(x), String(y), '40', '600', '400']);     // out of the window, off the page
    const t0 = Date.now();
    let result = null;
    await sleep(key === 'safari' || key === 'dia' ? 60000 : 75000);
    while (Date.now() - t0 < 10 * 60 * 1000) {
      try {
        await b.attach('browserbench');
        const s = parse(await b.js(`JSON.stringify([location.hash, document.querySelector('#result-number')?.textContent || '', document.querySelector('#confidence-number')?.textContent || ''])`));
        if (Array.isArray(s)) line.asked = (line.asked || 0) + 1;
        if (Array.isArray(s) && s[0] === '#summary' && parseFloat(s[1])) { result = s; break; }
      } catch (e) {}
      await detach();
      await sleep(20000);
    }
    if (!result) throw new Error('no result after 10 minutes');
    line.score = parseFloat(result[1]); line.confidence = result[2].trim(); line.seconds = Math.round((Date.now() - t0) / 1000);
  } catch (e) { line.error = String(e).slice(0, 200); }
  await peek(`speedo-${ROUND}`);
  write('speedo', line);
  await quit('speedo');
  clearTimeout(stuck);
  b.adBlocking = undefined;
}

if (what === 'open') { await start([]); }
else if (what === 'close') { await quit('firstrun'); }
else {
  const phases = { prep, launch, links, sites, ads, speedo };
  for (const p of what.split(',')) {
    console.error(`[${new Date().toTimeString().slice(0, 8)}] ${key} ${p}`);
    try { await phases[p](); } catch (e) { write('errors', { browser: key, phase: p, error: String(e).slice(0, 300) }); try { await b.quit(); } catch (_) {} }
  }
}
process.exit(0);
