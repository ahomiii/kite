import AppKit
import WebKit

/// Reads the colors along the left (or right, or top) edge of the page in front, from the page's own styles, in a
/// script world the page cannot see, Kite's one world (after Thunder's PageEdge.swift, matyasrathonyi/thunder).
/// It decides the ink only: the render server draws the colors themselves.
///
/// It reads while followed, and then only in the animation frame after something that can
/// change the edge: a scroll (of the page or a scroller in it), a resize, a style or class
/// change of the root or body, a transition, a click or a key. It reports changes only. Where
/// the edge is a picture, a gradient or a video it reports nil, and a small snapshot stands in.
@MainActor
final class ArcPageEdge: NSObject, WKScriptMessageHandler, PageMessageReceiver {
    static let shared = ArcPageEdge()
    private static var world: WKContentWorld { FeatureWorld.world }
    private let registered = NSHashTable<WKUserContentController>.weakObjects()
    private let followers = NSMapTable<WKWebView, ArcPageInk>.weakToWeakObjects()
    private var inFlight: [ObjectIdentifier: Int] = [:]
    private var nextToken = 0

    /// Starts (or goes on) reporting `page`'s edge to `ink`, beginning with a reading now.
    /// `freshDocument`: a new document just committed, so send the script in one round trip.
    func follow(_ page: WKWebView, _ edge: PageEdge, for ink: ArcPageInk, freshDocument: Bool = false) {
        let controller = page.configuration.userContentController
        if !registered.contains(controller) {
            controller.add(self, contentWorld: Self.world, name: "kiteEdge")
            registered.add(controller)
        }
        followers.setObject(ink, forKey: page)
        let id = ObjectIdentifier(page)
        if !freshDocument, inFlight[id] != nil { return }
        nextToken += 1
        let token = nextToken
        inFlight[id] = token
        // The script's argument: true along the top, 'trailing' down the right edge, false down the left.
        let along = edge == .top ? "true" : edge == .trailing ? "'trailing'" : "false"
        let finish: @MainActor (Result<Any, Error>) -> Void = { [weak self, weak page, weak ink] result in
            guard let self else { return }
            if self.inFlight[id] == token { self.inFlight[id] = nil }
            guard let page, let ink, self.followers.object(forKey: page) === ink else { return }
            ink.edgeRead(Self.rows(try? result.get()), in: page)
        }
        if freshDocument {
            page.evaluateJavaScript(Self.script + "\nwindow.__kiteEdge.read(\(along))", in: nil, in: Self.world, completionHandler: finish)
            return
        }
        page.evaluateJavaScript("window.__kiteEdge ? window.__kiteEdge.read(\(along)) : '__need_init__'", in: nil, in: Self.world) { [weak self, weak page, weak ink] result in
            guard let self else { return }
            guard let page, let ink, self.followers.object(forKey: page) === ink else {
                if self.inFlight[id] == token { self.inFlight[id] = nil }
                return
            }
            let value = try? result.get()
            if let marker = value as? String, marker == "__need_init__" {
                page.evaluateJavaScript(Self.script + "\nwindow.__kiteEdge.read(\(along))", in: nil, in: Self.world, completionHandler: finish)
                return
            }
            if self.inFlight[id] == token { self.inFlight[id] = nil }
            ink.edgeRead(Self.rows(value), in: page)
        }
    }

    func stop(_ page: WKWebView, for ink: ArcPageInk) {
        guard followers.object(forKey: page) === ink else { return }
        followers.removeObject(forKey: page)
        // The reading under way was asked for before this `off()`: the next `follow` must send its own, or the
        // page stays off (a switch away and back before the first reading came).
        inFlight[ObjectIdentifier(page)] = nil
        page.evaluateJavaScript("window.__kiteEdge?.off()", in: nil, in: Self.world, completionHandler: nil)
    }

    /// The document shows something its styles don't tell: from now on it only says when it moves.
    func distrust(_ page: WKWebView) {
        page.evaluateJavaScript("window.__kiteEdge?.distrust()", in: nil, in: Self.world, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let page = message.webView else { return }
        followers.object(forKey: page)?.edgeRead(Self.rows(message.body), in: page)
    }

    /// The same from a Chromium tab (ChromiumWebView.deliver).
    func receive(_ message: PageMessage) async throws -> Any? {
        guard message.isMainFrame, let page = message.webView else { return nil }
        followers.object(forKey: page)?.edgeRead(Self.rows(message.body), in: page)
        return nil
    }

    private static func rows(_ value: Any?) -> [ArcRGB]? {
        guard let rows = value as? [[NSNumber]], rows.count == ArcGlassRead.rowCount, rows.allSatisfy({ $0.count == 3 }) else { return nil }
        return rows.map { ArcRGB(CGFloat($0[0].doubleValue / 255), CGFloat($0[1].doubleValue / 255), CGFloat($0[2].doubleValue / 255)) }
    }

    static let script = #"""
    (() => {
    if (window.__kiteEdge) return;
    const D = document, MEDIA = /^(img|video|canvas|iframe|svg|embed|object|picture)$/;
    const NUM = /[-+]?(?:\d+\.?\d*|\.\d+)(?:e[-+]?\d+)?%?|none/gi;
    const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));
    const parsedCache = new Map();
    let pixel = null;
    const ROWS = 72;
    let blind = false, echoed = 0, echoTimer = 0;
    let on = false, top = false, right = false, frame = 0, until = 0, sent = '', dirty = false, mutated = 0, later = 0, watching = [];
    function parseNum(tok, scale) {
      if (tok.toLowerCase() === 'none') return 0;
      return tok.endsWith('%') ? (parseFloat(tok) / 100) * scale : parseFloat(tok);
    }
    // Returns a fresh [r, g, b, a] array (0..255, alpha 0..1), or null if unrecognized.
    function parseColor(s) {
      if (!s || s === 'transparent' || s === 'rgba(0, 0, 0, 0)') return [0, 0, 0, 0];
      if (s.startsWith('rgb')) {
        const m = s.match(NUM);
        if (!m || m.length < 3) return null;
        const r = clamp(parseNum(m[0], 255), 0, 255);
        const g = clamp(parseNum(m[1], 255), 0, 255);
        const b = clamp(parseNum(m[2], 255), 0, 255);
        const a = m.length > 3 ? clamp(parseNum(m[3], 1), 0, 1) : 1;
        return Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b) && Number.isFinite(a) ? [r, g, b, a] : null;
      }
      const srgb = s.match(/^color\(\s*srgb\s+([^)]+)\)$/i);
      if (srgb) {
        const m = srgb[1].match(NUM);
        if (!m || m.length < 3) return null;
        const r = clamp(parseNum(m[0], 1) * 255, 0, 255);
        const g = clamp(parseNum(m[1], 1) * 255, 0, 255);
        const b = clamp(parseNum(m[2], 1) * 255, 0, 255);
        const a = m.length > 3 ? clamp(parseNum(m[3], 1), 0, 1) : 1;
        return Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b) && Number.isFinite(a) ? [r, g, b, a] : null;
      }
      if (parsedCache.has(s)) {
        const cached = parsedCache.get(s);
        return cached ? [cached[0], cached[1], cached[2], cached[3]] : null;
      }
      let resolved = null;
      try {
        if (!pixel) {
          const c = D.createElement('canvas');
          c.width = 1; c.height = 1;
          pixel = c.getContext('2d', { willReadFrequently: true });
        }
        if (pixel) {
          pixel.fillStyle = '#010203';
          pixel.fillStyle = s;
          let accepted = pixel.fillStyle !== '#010203';
          if (!accepted) {
            pixel.fillStyle = '#040506';
            pixel.fillStyle = s;
            accepted = pixel.fillStyle !== '#040506';
          }
          if (accepted) {
            pixel.clearRect(0, 0, 1, 1);
            pixel.fillRect(0, 0, 1, 1);
            const d = pixel.getImageData(0, 0, 1, 1).data;
            resolved = [d[0], d[1], d[2], d[3] / 255];
          }
        }
      } catch (e) {}
      if (parsedCache.size > 256) parsedCache.clear();
      parsedCache.set(s, resolved);
      return resolved ? [resolved[0], resolved[1], resolved[2], resolved[3]] : null;
    }
    // A subtle opaque gradient counts as its first color: the mirror draws the real one.
    function subtleGradient(image) {
      if (image.length > 1024 || !image.startsWith('linear-gradient(')) return null;
      const stops = image.slice(16, -1).split(/,(?![^()]*\))/);
      if (/^(to |[-.0-9]+(deg|turn|rad))/.test(stops[0])) stops.shift();
      if (stops.length < 2 || stops.length > 16) return null;
      const colors = [];
      for (const stop of stops) {
        const match = stop.trim().match(/^([a-z0-9-]+\([^()]+\))(?:\s+[-.0-9]+(?:%|px)?)*$/i);
        const color = match && parseColor(match[1]);
        if (!color || color[3] !== 1) return null;
        colors.push(color);
      }
      for (let i = 0; i < 3; i++) {
        const channel = colors.map(c => c[i]);
        if (Math.max(...channel) - Math.min(...channel) > 24) return null;
      }
      return colors[0];
    }
    function complex(s, gradient = false) {
      return (!gradient && s.backgroundImage !== 'none')
        || s.filter !== 'none'
        || (s.mixBlendMode && s.mixBlendMode !== 'normal')
        || (s.backdropFilter && s.backdropFilter !== 'none')
        || (s.webkitBackdropFilter && s.webkitBackdropFilter !== 'none');
    }
    // One reading hits the same containers at many points: their colors are kept for that reading only.
    function layer(e, layers) {
      if (layers.has(e)) return layers.get(e);
      const s = getComputedStyle(e);
      const gradient = s.backgroundImage !== 'none' && subtleGradient(s.backgroundImage);
      const c = complex(s, gradient) ? null : gradient || parseColor(s.backgroundColor);
      const op = +s.opacity;
      if (c && op < 1) c[3] *= op;
      const result = c && { c, op };
      layers.set(e, result);
      return result;
    }
    function at(x, y, sample) {
      let r = 0, g = 0, b = 0, a = 0, inBody = false;
      const add = c => { if (!c[3]) return false; const k = (1 - a) * c[3]; r += c[0] * k; g += c[1] * k; b += c[2] * k; a += k; return a > 0.99; };
      const root = D.documentElement, body = D.body;
      const stack = typeof D.elementsFromPoint === 'function' ? D.elementsFromPoint(x, y) : (() => {
        const list = [];
        for (let e = D.elementFromPoint(x, y); e; e = e.parentElement) list.push(e);
        return list;
      })();
      for (const e of stack) {
        if (e === root) break;
        if (e === body) { inBody = true; continue; }
        if (MEDIA.test(e.localName)) return null;
        const item = layer(e, sample.layers);
        if (!item || (item.op < 1 && a > 0)) return null;
        if (add(item.c)) return [r, g, b];
      }
      if (!root) return null;
      if (!sample.base) {
        const rs = getComputedStyle(root), bs = body && getComputedStyle(body);
        const rc = parseColor(rs.backgroundColor), bc = bs ? parseColor(bs.backgroundColor) : [0, 0, 0, 0];
        if (!rc || !bc || complex(rs)) return null;
        sample.base = { rs, bs, rc, bc, complexBody: bs && complex(bs) };
      }
      const { rs, bs, rc, bc, complexBody } = sample.base;
      if (complexBody && (inBody || !rc[3])) return null;
      if (rc[3]) { if (inBody && bs && add(bc)) return [r, g, b]; add(rc); }
      else if (bs) add(bc);
      if (a < 0.99) {
        const scheme = (rs.colorScheme || '') + ' ' + (bs ? (bs.colorScheme || '') : '');
        if (/dark/.test(scheme) && matchMedia('(prefers-color-scheme: dark)').matches) return null;
        add([255, 255, 255, 1]);
      }
      return [r, g, b];
    }
    const close = (a, b) => Math.abs(a[0] - b[0]) <= 36 && Math.abs(a[1] - b[1]) <= 36 && Math.abs(a[2] - b[2]) <= 36;
    // The strip the sidebar shows (the page's first 11 pt or so), top to bottom, or the one the
    // tab strip and toolbar show (its first 4 pt), left to right: twelve probes, and a search for the section break wherever two neighbors differ.
    function read() {
      if (blind) return null;
      const h = top ? innerWidth : innerHeight, w = top ? innerHeight : innerWidth;
      if (!h || !w) return null;
      const x1 = Math.min(top ? 1.5 : 3, w * 0.01), x2 = Math.min(top ? 4.5 : 9, w * 0.025);
      const spot = (x, y) => top ? at(y, x, sample) : at(right ? w - x : x, y, sample);
      const sample = { layers: new Map(), base: null }, probes = 12, ys = [], colors = [];
      for (let i = 0; i < probes; i++) {
        const y = Math.max(1, Math.min(h - 1, h * (i + 0.5) / probes));
        const c = spot(x1, y), d = c && spot(x2, y);
        if (!d || !close(c, d)) return null;
        ys.push(y); colors.push(c.map(Math.round));
      }
      const rows = [];
      for (let i = 1; i < probes; i++) {
        let lo = ys[i - 1], hi = ys[i];
        if (!close(colors[i - 1], colors[i])) {
          for (let step = 0; step < 4; step++) {
            const mid = (lo + hi) / 2, c = spot(x1, mid);
            if (!c) return null;
            if (close(c, colors[i - 1])) lo = mid; else hi = mid;
          }
        }
        const end = Math.round((lo + hi) / 2 / h * ROWS);
        while (rows.length < end) rows.push(colors[i - 1]);
      }
      while (rows.length < ROWS) rows.push(colors[probes - 1]);
      return rows;
    }
    let lastFrameAt = 0;
    function tick() {
      frame = 0;
      if (!on || D.hidden) return;
      const now = performance.now();
      lastFrameAt = now;
      const rows = read(), key = JSON.stringify(rows);
      // An unknown edge is reported again whenever it may have changed: only a snapshot can tell.
      if (key !== sent || (!rows && dirty)) {
        sent = key;
        try { webkit.messageHandlers.kiteEdge.postMessage(rows); } catch (e) {}
      } else if (dirty && !echoTimer) {
        // Moved, and still the same to the styles: said again now and then, so the app can look at the pixels.
        echoTimer = setTimeout(echo, Math.max(30, 150 - (now - echoed)));
      }
      dirty = false;
      if (now < until) frame = requestAnimationFrame(tick);
    }
    function echo() {
      echoTimer = 0;
      echoed = performance.now();
      if (!on || !sent) return;
      try { webkit.messageHandlers.kiteEdge.postMessage(JSON.parse(sent)); } catch (e) {}
    }
    const kick = () => { if (on && !frame) frame = requestAnimationFrame(tick); };
    const moved = () => { dirty = true; kick(); };
    // A click or a key: the page may react at once or a little later. A burst shares one set of later reads,
    // counted from its last event. A late image or frame is there when it has loaded: one more read is enough
    // (an edge that can't be read here makes the app take a picture each time).
    const STEPS = [100, 250, 500, 1000];
    let inputAt = -1e9, step = 0, last = 0, soonTimer = 0;
    function settle() {
      const passed = performance.now() - inputAt;
      if (passed + 1 >= STEPS[step]) { step++; moved(); }
      soonTimer = step < last ? setTimeout(settle, Math.max(1, STEPS[step] - passed)) : 0;
    }
    function soon(e) {
      if (!on) return;
      const load = e.type === 'load';
      inputAt = performance.now(); step = load ? 1 : 0;
      if (!load) last = STEPS.length; else if (!soonTimer) last = 2;
      if (inputAt - lastFrameAt >= 120) moved(); else kick();
      if (!soonTimer) soonTimer = setTimeout(settle, STEPS[step]);
    }
    // A transition or animation anywhere may recolor the edge (a hero that changes its picture, a theme that
    // fades). The document's own is read along with at every change of a frame. Most others are a link's or a
    // button's hover: a few reads, without keeping the page drawing frames.
    const follow = e => {
      if (!on) return;
      if (e.target !== D.documentElement && e.target !== D.body) { soon(e); return; }
      until = Math.max(until, performance.now() + 1200);
      moved();
    };
    function changed() {
      const wait = 100 - (performance.now() - mutated);
      if (wait <= 0) { mutated = performance.now(); moved(); }
      else if (!later) later = setTimeout(() => { later = 0; mutated = performance.now(); moved(); }, wait);
    }
    const watch = { passive: true, capture: true };
    for (const type of ['scroll', 'resize']) addEventListener(type, moved, watch);
    for (const type of ['load', 'pointerup', 'keydown']) addEventListener(type, soon, watch);
    for (const type of ['transitionrun', 'transitionend', 'animationstart']) addEventListener(type, follow, watch);
    D.addEventListener('visibilitychange', moved, watch);
    function observe() {
      if (watching.length || !D.documentElement) return;
      // Avoid childList and subtree observers: in WebKit, attaching any childList observer
      // permanently enables slow mutation-record bookkeeping for every DOM edit in the document,
      // and WebsiteDarkMode already forces uniform dark ink in ArcPageInk.
      const page = new MutationObserver(changed);
      watching = [page];
      page.observe(D.documentElement, { attributes: true });
      const parts = () => {
        if (!watching.includes(page)) return;
        if (D.body) page.observe(D.body, { attributes: true });
        moved();
      };
      parts();
      if (D.readyState === 'loading') D.addEventListener('DOMContentLoaded', parts, { once: true });
    }
    window.__kiteEdge = {
      read(along) { top = along === true; right = along === 'trailing'; on = true; observe(); const rows = read(); sent = JSON.stringify(rows); dirty = false; return rows; },
      distrust() { blind = true; moved(); },
      off() { on = false; until = 0; clearTimeout(echoTimer); echoTimer = 0; if (soonTimer) { clearTimeout(soonTimer); soonTimer = 0; } for (const o of watching) o.disconnect(); watching = []; }
    };
    })();
    """#
}
