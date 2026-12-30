import Foundation

/// The page side of Net C (docs/predict-nets/link-net.md): runs in Kite's content world, main
/// frame only. The page cannot see or call any of it.
///
/// Every page gets only `loader`; the first movement asks Swift, which sends the script and the model. A live model scores up to eight
/// candidates on every move and reports a change of leader or of confidence (10 % steps).
/// The prediction holds while the pointer is on its link.
/// When the pointer enters a candidate it reports the probability the link had just before
/// (`enter`): Swift lets the hover load the page only when that was high enough.
/// Logging snapshots are spaced 100 ms apart. Only snapshots from before hover
/// teach the model which link was clicked.
///
/// Features (schema 1), per candidate link; pointer p, smoothed velocity v (EMA, τ = 40 ms),
/// heading u = v/|v| (none below 30 px/s), viewport diagonal D:
///   0  distance from p to the link's nearest point / D
///   1  cos(angle between v and the direction to that point) (1 inside, 0 without heading)
///   2  along-track distance to the link's near edge / D (±1; 0 without heading)
///   3  cross-track distance from the heading ray to the link / D (distance without heading)
///   4  speed / 3000 px/s
///   5  speed / peak speed of this movement (the deceleration phase)
///   6  time to reach the near edge at this speed / 1 s (1: behind, too slow)
///   7  pointer inside the link's rectangle grown by 16 px
///   8  √(link area / viewport area)
///   9  link centre y / viewport height
///  10  (along-track distance to the link centre − the remaining travel a symmetric speed
///      profile predicts) / D (±1)
///  11  time since the movement started / 1 s
///  12  next page (rel=next, a pager's link)        13  in nav/header/footer/aside
///  14  in main/article                               15  a known engine's search result
///  16  its rank / 10                                 17  image link (no text)
///  18  button-like role (button, menuitem, tab…)     19  same site as the page
///  20  has a query                                   21  time since the last scroll / 2 s
///  22  log1p(seconds on the page) / log(601)         23  log1p(visible links) / log(501)
///  24  rank in the geometric pass / 8                25  the baseline's pick ("nearest along the heading")
enum LinkNetScript {
    static let featureCount = 26
    static let candidates = 8

    /// What pages get: two listeners that wait for the first pointer movement, and say when the page last
    /// scrolled (feature 21) and when it began (feature 22). Most pages (opened in the background, left by
    /// keyboard, read without the mouse) never need the rest. `window.__kiteLinkNet` is this until the script replaces it.
    static let loader = #"""
    (() => {
    if (window.__kiteLinkNet) { window.__kiteLinkNet.resume(); return; }
    const start = performance.now(), passive = { capture: true, passive: true };
    let state = 0, scrolled = -1e9;
    const onMove = (e) => { if (e.isTrusted && !document.fullscreenElement) hello(); };
    const onScroll = () => { scrolled = performance.now(); };
    const listen = (on) => {
      const f = on ? addEventListener : removeEventListener;
      f('mousemove', onMove, passive); f('scroll', onScroll, passive);
    };
    const stop = () => { state = -1; listen(false); };
    const resume = () => { if (state === -1) { state = 0; listen(true); } };
    const hello = () => {
      if (state) return;
      state = 1;
      removeEventListener('mousemove', onMove, passive);
      webkit.messageHandlers.kiteLinkNet.postMessage({ k: 'hello', load: true }).then((r) => { if (r && !r.on) stop(); }, stop);
    };
    listen(true);
    Object.defineProperty(window, '__kiteLinkNet', { configurable: true, value: Object.freeze({
      loader: true, start, scrolled: () => scrolled, stop, resume, config() {}, loaded() {}, forget() {}, _hello: hello, _state: () => state }) });
    })();
    """#

    /// The script itself, without its comment lines and indentation, which every page that gets it
    /// would otherwise parse again. (No string in the script spans lines.)
    static let source = script.utf8.split(separator: UInt8(ascii: "\n")).compactMap { line -> String? in
        let code = line.drop { $0 == UInt8(ascii: " ") }
        return code.isEmpty || code.starts(with: "//".utf8) ? nil : String(Substring(code))
    }.joined(separator: "\n")

    private static let script = #"""
    (() => {
      const early = window.__kiteLinkNet;      // the loader
      if (early) { if (!early.loader) { early.resume(); return; } early.stop(); }
      const post = (m) => { try { return webkit.messageHandlers.kiteLinkNet.postMessage(m); } catch (_) { return null; } };
      const F = \#(featureCount), K = \#(candidates), CAP = 150, RING = 16, H1 = 32, H2 = 16;
      const LN601 = Math.log(601), LN501 = Math.log(501);

      // 0 waiting for the first move, 1 asking Swift, 2 running, -1 off.
      let state = 0;
      let cfg = { live: false, theta: 0.95, a: 1, b: 0, streak: 3, streakMs: 40, log: true, test: false, baseline: false };
      let W = null;                       // weights: { w1, b1, w2, b2, w3, b3 }
      let testClock = 0;
      const testLog = [], testEntered = new Map();   // the links entered: href to probability
      let testEntries = 0;
      const clock = () => cfg.test ? testClock : performance.now();
      const pageStart = early ? early.start : performance.now();

      // ---- Links ------------------------------------------------------------------------------
      const bare = (u) => { const i = u.indexOf('#'); return i < 0 ? u : u.slice(0, i); };
      const site = (host) => {
        if (/^[0-9.]+$/.test(host) || host.indexOf(':') >= 0) return host;
        const p = host.split('.');
        if (p.length <= 2) return host;
        const two = p[p.length - 1].length === 2 && /^(co|com|org|net|ac|gov|edu|ne|or)$/.test(p[p.length - 2]);
        return p.slice(two ? -3 : -2).join('.');
      };
      const here = site(location.hostname);
      const engines = [
        [/(^|\.)google\.[a-z.]+$/, () => Array.from(document.querySelectorAll('#search a h3, #rso a h3'), (h) => h.closest('a'))],
        [/(^|\.)bing\.com$/, () => document.querySelectorAll('#b_results > li.b_algo h2 a')],
        [/(^|\.)duckduckgo\.com$/, () => document.querySelectorAll('a[data-testid="result-title-a"], a.result__a')],
        [/^search\.brave\.com$/, () => document.querySelectorAll('#results .snippet[data-type="web"] a[href^="http"]')],
        [/(^|\.)kagi\.com$/, () => document.querySelectorAll('a.__sri_title_link, .search-result h3 a')],
        [/(^|\.)startpage\.com$/, () => document.querySelectorAll('a.result-title, a.w-gl__result-title')],
      ];
      const engine = /[?&](q|query)=/.test(location.search) ? engines.find((e) => e[0].test(location.hostname)) : null;
      let results = null, resultsAt = -1e9;
      const rankOf = (a, t) => {
        if (!engine) return 0;
        if (!results || t - resultsAt > 2000) { results = Array.from(engine[1]()); resultsAt = t; }
        const i = results.indexOf(a);
        return i < 0 ? 0 : i + 1;
      };

      const info = new WeakMap();
      const visible = new Set();
      // Where an element sits: 1 in nav/header/footer/aside, 2 in a pager, 4 in main/article. Links
      // that come together share most ancestors: while one observer callback runs (no page script
      // can), `zones` remembers each ancestor's answer instead of matching it again per link.
      const CHROME = 'nav, header, footer, aside, [role="navigation"], [role="banner"], [role="contentinfo"], [role="complementary"]';
      const PAGER = '[class*="pagination" i], [class*="pager" i], nav[aria-label*="pagination" i]';
      const MAIN = 'main, article, [role="main"]';
      let zones = null;
      const zoneOf = (e) => {
        if (!zones) return (e.closest(CHROME) ? 1 : 0) | (e.closest(PAGER) ? 2 : 0) | (e.closest(MAIN) ? 4 : 0);
        let zone = zones.get(e);
        if (zone === undefined) {
          const up = e.parentElement;
          zone = (up ? zoneOf(up) : 0) | (e.matches(CHROME) ? 1 : 0) | (e.matches(PAGER) ? 2 : 0) | (e.matches(MAIN) ? 4 : 0);
          zones.set(e, zone);
        }
        return zone;
      };
      const meta = (a) => {
        let m = info.get(a);
        if (m) return m;
        const href = typeof a.href === 'string' ? a.href : '';
        const web = /^https?:/i.test(href) && !a.hasAttribute('download') && bare(href) !== bare(location.href);
        const host = href ? a.hostname : '', query = href !== '' && a.search.length > 1;
        const zone = zoneOf(a);
        const same = host !== '' && site(host) === here;
        const rank = rankOf(a, performance.now());
        const role = (a.getAttribute('role') || '').toLowerCase();
        m = {
          a, x0: 0, y0: 0, x1: 0, y1: 0,
          p: -1,                                          // under the pointer: its probability just before (-1: none)
          // Worth predicting: what hovering would load (same site without a query, a result).
          ok: web && (rank > 0 ? !same : (same && !query)),
          next: (a.relList && a.relList.contains('next')) || a.id === 'pnnext' || a.classList.contains('sb_pagN') || (zone & 2) ? 1 : 0,
          chrome: zone & 1 ? 1 : 0,
          main: zone & 4 ? 1 : 0,
          result: rank > 0 ? 1 : 0, rank: Math.min(rank, 10) / 10,
          img: a.querySelector('img, svg, picture') && !/\S/.test(a.textContent || '') ? 1 : 0,
          button: /^(button|menuitem|tab|switch|option)$/.test(role) || a.hasAttribute('aria-haspopup') || a.hasAttribute('aria-expanded') ? 1 : 0,
          same: same ? 1 : 0, query: query ? 1 : 0,
        };
        info.set(a, m);
        return m;
      };

      let io = null, rectsDirty = true, rectsAt = -1e9, lastLinks = -1, scannedAt = -1e9, vw = innerWidth, vh = innerHeight, diag = 1;
      const ents = [], box = new Float64Array(CAP * 4);   // box: x0, y0, x1, y1 of each entry
      let far = null, near = null, taken = null, nearest = null;   // for sorting, made by the first page with more than CAP
      const observe = (t) => {
        if (!io) {
          io = new IntersectionObserver((entries) => {
            zones = entries.length >= 6 ? new Map() : null;
            for (const e of entries) {
              const m = meta(e.target);
              if (e.isIntersecting) visible.add(m); else visible.delete(m);
            }
            zones = null;
            rectsDirty = true;
          });
        }
        const links = document.links;
        if (links.length === lastLinks && t - scannedAt < 5000) return;
        lastLinks = links.length; scannedAt = t;
        for (let i = 0; i < links.length && i < 5000; i++) {
          const a = links[i];
          if (!info.has(a)) { info.set(a, null); io.observe(a); }
        }
      };
      // The rectangles of the visible links, nearest the pointer first when there are more than CAP.
      // Cap layout reads at 2*CAP so giant SPAs never force layout thrashing on thousands of nodes.
      const refresh = (t, px, py) => {
        ents.length = 0;
        vw = innerWidth; vh = innerHeight; diag = Math.hypot(vw, vh) || 1;
        let checked = 0;
        const limit = CAP * 2;
        for (const m of visible) {
          if (!m.a.isConnected) { visible.delete(m); continue; }
          if (++checked > limit) break;
          const r = m.a.getBoundingClientRect();
          if (r.width < 1 || r.height < 1 || r.bottom < 0 || r.right < 0 || r.top > vh || r.left > vw) continue;
          m.x0 = r.left; m.y0 = r.top; m.x1 = r.right; m.y1 = r.bottom;
          ents.push(m);
        }
        if (ents.length > CAP) {
          if (!far) {
            far = new Float64Array(CAP * 2); near = new Float64Array(CAP * 2); taken = new Uint16Array(CAP); nearest = new Array(CAP).fill(null);
          }
          for (let i = 0; i < ents.length; i++) {
            const m = ents[i];
            const dx = px < m.x0 ? m.x0 - px : (px > m.x1 ? px - m.x1 : 0), dy = py < m.y0 ? m.y0 - py : (py > m.y1 ? py - m.y1 : 0);
            far[i] = near[i] = dx * dx + dy * dy;
          }
          // A stable sort by distance without calling back into JS: the sorted numbers give each
          // entry its place, entries at the same distance follow in their order.
          const sorted = near.subarray(0, ents.length).sort();
          taken.fill(0);
          for (let i = 0; i < ents.length; i++) {
            const d2 = far[i];
            if (d2 > sorted[CAP - 1]) continue;
            let lo = 0, hi = CAP - 1;
            while (lo < hi) { const mid = (lo + hi) >> 1; if (sorted[mid] < d2) lo = mid + 1; else hi = mid; }
            const at = lo + taken[lo]++;
            if (at < CAP) nearest[at] = ents[i];
          }
          for (let i = 0; i < CAP; i++) ents[i] = nearest[i];
          nearest.fill(null);
          ents.length = CAP;
        }
        for (let i = 0, o = 0; i < ents.length; i++, o += 4) {
          const m = ents[i];
          box[o] = m.x0; box[o + 1] = m.y0; box[o + 2] = m.x1; box[o + 3] = m.y1;
        }
        rectsAt = t; rectsDirty = false;
      };

      // ---- Pointer ----------------------------------------------------------------------------
      let px = -1, py = -1, lt = -1e9, vx = 0, vy = 0, speed = 0, peak = 0, mStart = 0, path = 0, pathAtPeak = 0;
      let moving = false, lastScroll = early ? early.scrolled() : -1e9, lastScore = -1e9, lastSnap = -1e9;

      // Scratch, allocated once.
      const rows = new Float32Array(K * F);
      for (let i = 0; i < K; i++) rows[i * F + 24] = i / K;
      // By rank: the candidates, their cost and the slot that holds their geometry.
      const cand = new Array(K).fill(null), cost = new Float64Array(K), slot = new Int32Array(K);
      // By slot: index in `ents`, then the distances along and across the heading.
      const entry = new Int32Array(K), amin = new Float64Array(K), across = new Float64Array(K), amaxs = new Float64Array(K);
      // The net: a layer's non-zero inputs, where their weights start, and its sums.
      const z = new Float64Array(K), inX = new Float64Array(H1), inAt = new Int32Array(H1), sums = new Float64Array(H1);
      let linksSize = -1, linksFeature = 0;
      let n = 0, basePick = -1;
      const ring = [];
      for (let i = 0; i < RING; i++) ring.push({ t: -1e9, n: 0, inside: -1, ents: new Array(K).fill(null), rows: new Float32Array(K * F) });
      let ringNext = 0, loaded = null;
      const noteLoad = (href, excluded) => {
        if (excluded) { if (loaded?.href === href) loaded = null; return; }
        for (let k = 1; k <= RING; k++) {
          const s = ring[(ringNext - k + RING) % RING];
          if (s.prediction !== href || s.t < 0) continue;
          loaded = { ...s, href, ents: s.ents.slice(), rows: s.rows.slice() };
          return;
        }
      };

      // Decision state.
      // zmax: the highest of z and "none"; scored: z is of the candidates and rows of the last pass.
      let zmax = 0, scored = false;
      let streakEnt = null, streak = 0, streakStart = 0, lastPostEnt = null, lastStep = 0;
      let pendingNone = null, rests = 0, misses = 0;

      // One layer: sums[o] = bias[o] + sum of x * w over the `count` non-zero inputs in inX, whose
      // weights start at inAt. Every sum is rounded to Float32 after each input, in input order
      // (TinyNet's math to the bit); eight sums at a time stay in registers, not in an array.
      const fround = Math.fround;
      const layer = (count, w, bias, size) => {
        for (let o = 0; o < size; o += 8) {
          let a = bias[o], b = bias[o + 1], c = bias[o + 2], d = bias[o + 3], e = bias[o + 4], f = bias[o + 5], g = bias[o + 6], h = bias[o + 7];
          for (let k = 0; k < count; k++) {
            const x = inX[k], j = inAt[k] + o;
            a = fround(a + x * w[j]); b = fround(b + x * w[j + 1]); c = fround(c + x * w[j + 2]); d = fround(d + x * w[j + 3]);
            e = fround(e + x * w[j + 4]); f = fround(f + x * w[j + 5]); g = fround(g + x * w[j + 6]); h = fround(h + x * w[j + 7]);
          }
          sums[o] = a; sums[o + 1] = b; sums[o + 2] = c; sums[o + 3] = d; sums[o + 4] = e; sums[o + 5] = f; sums[o + 6] = g; sums[o + 7] = h;
        }
      };
      const forward = (off) => {
        const w = W;
        let count = 0;
        for (let i = 0; i < F; i++) {
          const x = rows[off + i];
          if (x !== 0) { inX[count] = x; inAt[count++] = i * H1; }
        }
        layer(count, w.w1, w.b1, H1);
        count = 0;
        for (let i = 0; i < H1; i++) {
          const x = sums[i];
          if (!(x <= 0)) { inX[count] = x; inAt[count++] = i * H2; }
        }
        layer(count, w.w2, w.b2, H2);
        let out = w.b3[0];
        for (let i = 0; i < H2; i++) if (sums[i] > 0) out += sums[i] * w.w3[i];
        return out;
      };

      const gapX = (b) => px < box[b] ? box[b] - px : (px > box[b + 2] ? box[b + 2] - px : 0);
      const gapY = (b) => py < box[b + 1] ? box[b + 1] - py : (py > box[b + 3] ? box[b + 3] - py : 0);
      const distance = (b) => { const dx = gapX(b), dy = gapY(b); return Math.sqrt(dx * dx + dy * dy); };

      // The geometric pass, the features of its best K and (live) the net.
      const score = (t) => {
        if (rectsDirty ? t - rectsAt >= 100 : t - rectsAt >= 500) refresh(t, px, py);
        const count = ents.length;
        n = 0; basePick = -1;
        if (!count) return;
        const headed = speed >= 30;
        const ux = headed ? vx / speed : 0, uy = headed ? vy / speed : 0;
        // Along / across the heading the extremes of a rectangle are at its corners: the heading's
        // signs tell which (offsets into `box`).
        const nearX = ux >= 0 ? 0 : 2, farX = 2 - nearX, nearY = uy >= 0 ? 1 : 3, farY = 4 - nearY;
        const leftX = uy >= 0 ? 2 : 0, rightX = 2 - leftX, leftY = ux >= 0 ? 1 : 3, rightY = 4 - leftY;
        let worst = Infinity;               // the last candidate's cost once there are K
        for (let e = 0; e < count; e++) {
          const b = e * 4;
          let c, lo = 0, hi = 0, cr = 0;
          if (headed) {
            hi = (box[b + farX] - px) * ux + (box[b + farY] - py) * uy;
            if (hi < 0 && worst <= 1e6) continue;
            const cmin = (box[b + leftY] - py) * ux - (box[b + leftX] - px) * uy;
            if (cmin > 0) {
              cr = cmin;
            } else {
              const cmax = (box[b + rightY] - py) * ux - (box[b + rightX] - px) * uy;
              if (cmax < 0) cr = -cmax;
            }
            if (cr >= worst) continue;      // the cost is never below it
            lo = (box[b + nearX] - px) * ux + (box[b + nearY] - py) * uy;
            c = hi < 0 ? 1e6 + distance(b) : cr + 0.1 * (lo > 0 ? lo : 0);
          } else {
            c = cr = distance(b);
          }
          if (c >= worst) continue;
          let i = n < K ? n : K - 1;
          const s = n < K ? n++ : slot[i];
          while (i > 0 && cost[i - 1] > c) { cost[i] = cost[i - 1]; slot[i] = slot[i - 1]; i--; }
          cost[i] = c; slot[i] = s;
          entry[s] = e; amin[s] = lo; amaxs[s] = hi; across[s] = cr;
          if (n === K) worst = cost[K - 1];
        }
        // The baseline: the nearest link along the heading (within a 15 % cone), else the cheapest.
        basePick = 0;
        if (headed) {
          let best = Infinity;
          for (let i = 0; i < n; i++) {
            const s = slot[i], ahead = amin[s] > 0 ? amin[s] : 0;
            if (amaxs[s] >= 0 && across[s] <= 0.15 * ahead + 8 && ahead < best) { best = ahead; basePick = i; }
          }
        }
        const remaining = speed < peak * 0.95 ? Math.max(0, 2 * pathAtPeak - path) : path;
        const scrolled = Math.min(1, (t - lastScroll) / 2000);
        const dwell = Math.log1p(Math.max(0, performance.now() - pageStart) / 1000) / LN601;
        if (visible.size !== linksSize) { linksSize = visible.size; linksFeature = Math.log1p(linksSize) / LN501; }
        const area = vw * vh || 1;
        const fast = Math.min(1, speed / 3000), phase = peak > 0 ? speed / peak : 1, age = Math.min(1, (t - mStart) / 1000);
        for (let i = 0; i < n; i++) {
          const s = slot[i], b = entry[s] * 4, m = ents[entry[s]], o = i * F;
          const x0 = box[b], y0 = box[b + 1], x1 = box[b + 2], y1 = box[b + 3];
          const dx = gapX(b), dy = gapY(b), d = Math.sqrt(dx * dx + dy * dy), lo = amin[s];
          rows[o] = Math.min(1, d / diag);
          rows[o + 1] = !headed ? 0 : (d < 0.5 ? 1 : (dx * ux + dy * uy) / d);
          rows[o + 2] = headed ? Math.max(-1, Math.min(1, lo / diag)) : 0;
          rows[o + 3] = Math.min(1, across[s] / diag);
          rows[o + 4] = fast;
          rows[o + 5] = phase;
          rows[o + 6] = !headed || amaxs[s] < 0 ? 1 : Math.min(1, Math.max(0, lo) / speed);
          rows[o + 7] = px >= x0 - 16 && px <= x1 + 16 && py >= y0 - 16 && py <= y1 + 16 ? 1 : 0;
          rows[o + 8] = Math.min(1, Math.sqrt((x1 - x0) * (y1 - y0) / area));
          rows[o + 9] = Math.max(0, Math.min(1, (y0 + y1) / 2 / vh));
          rows[o + 10] = headed ? Math.max(-1, Math.min(1, (((x0 + x1) / 2 - px) * ux + ((y0 + y1) / 2 - py) * uy - remaining) / diag)) : 0;
          rows[o + 11] = age;
          if (cand[i] !== m) {              // else the row holds this link's own features already
            cand[i] = m;
            rows[o + 12] = m.next; rows[o + 13] = m.chrome; rows[o + 14] = m.main; rows[o + 15] = m.result; rows[o + 16] = m.rank;
            rows[o + 17] = m.img; rows[o + 18] = m.button; rows[o + 19] = m.same; rows[o + 20] = m.query;
          }
          rows[o + 21] = scrolled; rows[o + 22] = dwell; rows[o + 23] = linksFeature;
          rows[o + 25] = i === basePick ? 1 : 0;
        }
      };

      const inside = (m) => px >= m.x0 && px <= m.x1 && py >= m.y0 && py <= m.y1;

      const snapshot = (t) => {
        const s = ring[ringNext];
        ringNext = (ringNext + 1) % RING;
        s.t = t; s.n = n; s.prediction = null; s.inside = -1;
        for (let i = 0; i < K; i++) {
          s.ents[i] = i < n ? cand[i] : null;
          if (i < n && s.inside < 0 && inside(cand[i])) s.inside = i;
        }
        s.rows.set(rows);
        lastSnap = t;
      };

      // Every change of the top guess is posted at once (the owner's rule, Dec 11: load and
      // unload on every change of the prediction): a new link loads, and when there is none any
      // more ('unpred') the page loaded for the last one goes. Each 10 % step also updates the same link.
      const emit = (m, p, t) => {
        const step = Math.floor(p * 10);
        if (m === lastPostEnt && lastStep === step) return;
        lastStep = step;
        lastPostEnt = m;
        if (!m) { post({ k: 'unpred' }); return; }
        const href = m.a.href;
        if (cfg.log && n) {
          if (t !== lastSnap) snapshot(t);
          ring[(ringNext - 1 + RING) % RING].prediction = href;
        }
        const msg = { k: 'pred', href, p };
        if (cfg.test) testLog.push({ t, href, p });
        post(msg);
      };

      // No candidate could be posted: whatever the net would say, there is no prediction.
      const anyEligible = () => {
        for (let i = 0; i < n; i++) if (cand[i].ok && !inside(cand[i])) return true;
        return false;
      };

      // The net on the candidates of the last pass.
      const run = () => {
        zmax = 0;
        for (let i = 0; i < n; i++) { z[i] = forward(i * F); if (z[i] > zmax) zmax = z[i]; }
        scored = true;
      };
      // Candidate i's calibrated share of the softmax over the candidates and "none".
      const chance = (i) => {
        let sum = Math.exp(-zmax);
        for (let k = 0; k < n; k++) sum += Math.exp(z[k] - zmax);
        const raw = Math.exp(z[i] - zmax) / sum;
        const logit = Math.log(Math.max(1e-6, raw) / Math.max(1e-6, 1 - raw));
        return 1 / (1 + Math.exp(-(cfg.a * logit + cfg.b)));
      };

      // Runs before a move's own pass, while candidates, rows and z are still the last pass's: did
      // this move take the pointer into a candidate that was outside it then (distance > 0)? Posts
      // every candidate under the pointer, so a link inside another one keeps its probability. Only
      // an entry computes anything: a move that enters nothing costs these comparisons.
      const enter = () => {
        let entered = false;
        for (let i = 0; i < n; i++) {
          const m = cand[i];
          if (!inside(m)) { m.p = -1; continue; }
          if (rows[i * F] === 0) continue;
          if (!scored) run();           // the last pass stopped at the predicted link
          m.p = chance(i);
          entered = true;
        }
        if (!entered) return;
        const links = [];
        for (let i = 0; i < n; i++) if (cand[i].p >= 0) links.push({ href: cand[i].a.href, p: cand[i].p });
        if (cfg.test) { testEntries++; for (const l of links) testEntered.set(l.href, l.p); }
        post({ k: 'enter', links });
      };

      const decide = (t) => {
        // The pointer reached the predicted link: right so far. Its page stays until the pointer
        // leaves again, so the hover and the click find it.
        if (lastPostEnt && inside(lastPostEnt) && lastPostEnt.a.isConnected) { streak = 0; streakEnt = null; return; }
        let top = -1, p = 0;
        if (cfg.baseline) {
          if (n && speed >= 30) { top = basePick; p = 1; }
        } else if (W && anyEligible()) {
          run();
          top = 0;
          for (let i = 1; i < n; i++) if (z[i] > z[top]) top = i;
          if (cand[top].ok && !inside(cand[top])) p = chance(top);   // else it is not posted at any confidence
        }
        const m = top >= 0 ? cand[top] : null;
        if (!m || p < cfg.theta || !m.ok || inside(m)) { streak = 0; streakEnt = null; if (lastPostEnt) emit(null, 0, t); return; }
        if (m === streakEnt) streak++; else { streakEnt = m; streak = 1; streakStart = t; }
        if (streak >= cfg.streak && t - streakStart >= cfg.streakMs) emit(m, p, t);
      };

      const move = (x, y, t) => {
        if (x === px && y === py) return;
        const dt = t - lt;
        if (dt > 150 || dt <= 0 || !moving) {
          // A new movement (after a rest, or the first).
          moving = true; vx = 0; vy = 0; speed = 0; peak = 0; path = 0; pathAtPeak = 0; mStart = t;
          streak = 0; streakEnt = null;
          if (pendingNone) flushNone(t, true);
          observe(t);
        } else {
          const sx = x - px, sy = y - py, a = dt / (dt + 40);
          vx += a * (sx / dt * 1000 - vx); vy += a * (sy / dt * 1000 - vy);
          path += Math.sqrt(sx * sx + sy * sy);
          speed = Math.sqrt(vx * vx + vy * vy);
          if (speed > peak) { peak = speed; pathAtPeak = path; }
        }
        px = x; py = y; lt = t;
        const live = cfg.baseline || (cfg.live && W);
        // Live: scored on every pointer event (was every 15 ms); logging only: every 100 ms.
        if (live || t - lastScore >= 100) {
          lastScore = t;
          if (cfg.live && W) enter();
          score(t);
          scored = false;
          if (live) decide(t);
          if (cfg.log && t - lastSnap >= 100 && n) snapshot(t);
        }
        if (!cfg.test) arm();
      };

      // ---- Learning ---------------------------------------------------------------------------
      const pack = (s) => Array.from(s.rows.subarray(0, s.n * F), (v) => Math.round(v * 1e4) / 1e4);

      const down = (a, t) => {
        pendingNone = null;
        if (!cfg.log) return;
        const groups = [];
        const admitted = loaded;
        loaded = null;
        if (admitted && t - admitted.t <= 1500) {
          const label = a ? admitted.ents.findIndex(m => m && m.a === a) : -1;
          if (label < 0 || (label !== admitted.inside && admitted.rows[label * F] !== 0))
            groups.push({ label, rows: pack(admitted), loaded: true });
        }
        for (let k = 1; k <= RING && groups.length < 4; k++) {
          const s = ring[(ringNext - k + RING) % RING];
          if (t - s.t > 1500 || !s.n) break;
          if (s.t === admitted?.t) continue;
          let label = -1;
          for (let i = 0; i < s.n; i++) if (s.ents[i] && s.ents[i].a === a) { label = i; break; }
          if (label < 0) { misses++; groups.push({ label, rows: pack(s) }); continue; }
          if (s.inside === label || s.rows[label * F] === 0) continue;
          groups.push({ label, rows: pack(s) });
        }
        for (const s of ring) s.t = -1e9;
        if (groups.length) post({ k: 'learn', click: a ? 1 : 0, groups });
      };

      // The pointer came to rest: every 2nd rest after a real movement (>= 80 px) may become "none"
      // groups (its last 2 snapshots of the second before), sent 1.5 s later if no button went
      // down meanwhile. Swift weighs them by what was left out.
      const rest = (t) => {
        moving = false; streak = 0; streakEnt = null;
        if (!cfg.log || (!loaded && path < 80)) return;
        const s = ring[(ringNext - 1 + RING) % RING];
        if (!s.n || lt - s.t > 300) return;
        if (loaded || ++rests % 2 === 0) pendingNone = { at: t, end: lt };
      };
      const flushNone = (t, force) => {
        if (!pendingNone || (!force && t - pendingNone.at < 1500)) return;
        const end = pendingNone.end;
        pendingNone = null;
        if (loaded && end - loaded.t <= 1500) {
          post({ k: 'learn', click: 0, groups: [{ label: -1, rows: pack(loaded), loaded: true }] });
          loaded = null;
          for (const s of ring) s.t = -1e9;
          return;
        }
        loaded = null;
        const groups = [];
        for (let k = 1; k <= RING && groups.length < 2; k++) {
          const s = ring[(ringNext - k + RING) % RING];
          if (end - s.t > 1000 || !s.n) break;
          groups.push({ label: -1, rows: pack(s) });
        }
        if (groups.length) post({ k: 'learn', click: 0, groups });
      };
      const idle = (t) => {
        if (moving && t - lt >= 200) rest(t);
        flushNone(t, false);
      };

      let armed = false;
      const arm = () => {
        if (armed) return;
        armed = true;
        setTimeout(function tick() {
          armed = false;
          if (state !== 2) return;
          idle(performance.now());
          if (moving || pendingNone) { armed = true; setTimeout(tick, moving ? 250 : 1600); }
        }, 250);
      };

      // ---- Events -----------------------------------------------------------------------------
      const accept = (e) => e.isTrusted || cfg.test;
      const onMove = (e) => {
        if (document.fullscreenElement) return;
        if (state === 2) { if (accept(e)) move(e.clientX, e.clientY, cfg.test ? testClock : e.timeStamp); return; }
        if (state === 0 && e.isTrusted) hello();
      };
      // The pointer left the page: nothing in it is about to be clicked.
      const onOut = (e) => { if (state === 2 && accept(e) && !e.relatedTarget && lastPostEnt) emit(null, 0, e.timeStamp); };
      const onDown = (e) => {
        if (state !== 2 || !accept(e) || e.button > 1) return;
        const a = e.target && e.target.closest ? e.target.closest('a[href], area[href]') : null;
        const t = cfg.test ? testClock : e.timeStamp;
        if (a || loaded || lastPostEnt) down(a, t); else pendingNone = null;
      };
      const onScroll = () => { lastScroll = clock(); rectsDirty = true; };
      const onResize = () => { rectsDirty = true; };
      const listen = (on) => {
        const f = on ? addEventListener : removeEventListener;
        f('mousemove', onMove, { capture: true, passive: true });
        f('mouseout', onOut, { capture: true, passive: true });
        f('mousedown', onDown, { capture: true, passive: true });
        f('scroll', onScroll, { capture: true, passive: true });
        f('resize', onResize, { passive: true });
      };

      const config = (c) => {
        if (!c || !c.on) { stop(); return; }
        cfg = { live: !!c.live, theta: +c.theta || 0.95, a: +c.a || 1, b: +c.b || 0, streak: +c.streak || 3, streakMs: c.streakMs >= 0 ? +c.streakMs : 40,
                log: c.log !== false, test: !!c.test, baseline: !!c.baseline };
        W = null;
        if (Array.isArray(c.w) && c.w.length === F * H1 + H1 + H1 * H2 + H2 + H2 + 1) {
          const w = Float64Array.from(Float32Array.from(c.w));   // Float32 values, widened once
          let o = 0;
          const take = (k) => { const s = w.subarray(o, o + k); o += k; return s; };
          W = { w1: take(F * H1), b1: take(H1), w2: take(H1 * H2), b2: take(H2), w3: take(H2), b3: take(1) };
        }
        streak = 0; streakEnt = null; scored = false;
        if (state !== 2) { state = 2; observe(clock()); }
      };
      const hello = () => {
        if (state === 1 || state === -1) return;
        state = 1;
        const reply = post({ k: 'hello' });
        if (reply && reply.then) reply.then(config, stop); else stop();
      };
      const stop = () => {
        state = -1; loaded = null;
        listen(false);
        if (io) { io.disconnect(); io = null; }
        visible.clear(); ents.length = 0; lastLinks = -1;
        for (const s of ring) { s.t = -1e9; s.ents.fill(null); }
        cand.fill(null); n = 0; scored = false; streakEnt = null; lastPostEnt = null; pendingNone = null; W = null;
      };
      const resume = () => {
        if (state !== -1) return;
        state = 0;
        listen(true);
      };
      listen(true);

      Object.defineProperty(window, '__kiteLinkNet', { value: Object.freeze({
        config, stop, resume, loaded: noteLoad,
        forget() { loaded = null; for (const s of ring) { s.t = -1e9; s.ents.fill(null); } pendingNone = null; },
        // Self-tests (only with cfg.test, which only a debug build's test run sets).
        _hello: hello,
        _state: () => state,
        _clock(t) { if (cfg.test) testClock = t; },
        _idle(t) { if (cfg.test) { testClock = t; idle(t); } },
        _log: () => cfg.test ? testLog.splice(0) : [],
        _entered: testEntered,
        _entries: () => testEntries,
        _stats: () => ({ state, visible: visible.size, ents: ents.length, links: document.links.length, misses, live: !!(cfg.live && W),
                         predicted: lastPostEnt ? lastPostEnt.a.href : '',
                         theta: cfg.theta, rings: RING * K * F * 4, scratch: (rows.length + slot.length + entry.length + inAt.length) * 4 + (far ? CAP * 34 : 0) +
                                  (box.length + cost.length + amin.length + across.length + amaxs.length + z.length + inX.length + sums.length) * 8,
                         weights: W ? (F * H1 + H1 + H1 * H2 + H2 + H2 + 1) * 8 : 0 }),
        _refreshCost(times) {
          const t0 = performance.now();
          for (let i = 0; i < times; i++) refresh(clock(), px, py);
          return (performance.now() - t0) / times;
        },
      }) });
    })();
    """#
}
