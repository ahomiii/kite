// Force dark mode in Chromium tabs. The engine recolors the page while painting; this mends what it leaves light:
// - `color-scheme: only light` asks it to keep out. The `only` goes, the light stays (what the engine darkens).
// - Gradients in boxes no bigger than an icon are taken for icons and keep their colors: a white fade at the end
//   of a row glows. Their light grays are replaced by the dark ones the engine would have painted.
// - It turns dark text light, but not what is behind it when that is a picture or a strong color: white on yellow.
//   Such a block is told to keep out: it stays as the site made it.
// Runs in Kite's isolated world. Changes go through one constructed sheet and a few inline styles, taken back by kiteDarkOff.
(() => {
  'use strict';
  if (globalThis.kiteDark) return globalThis.kiteDark();
  const root = document.documentElement;
  if (!root || !(document instanceof HTMLDocument)) return;
  const attr = 'data-kite-fade', undo = [], sheet = new CSSStyleSheet(), done = new Set();
  let count = 0, off = false;
  document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];

  const only = text => /\bonly\b/.test(text) && !/dark/.test(text);
  const lift = el => scheme(el, 'light'), keep = el => scheme(el, 'only light');
  function scheme(el, value) {
    const style = el.style, before = [style.getPropertyValue('color-scheme'), style.getPropertyPriority('color-scheme')];
    style.setProperty('color-scheme', value, 'important');
    undo.push(() => {
      style.setProperty('color-scheme', ...before);
      if (!el.getAttribute('style')) el.removeAttribute('style');
    });
  }
  // As a meta tag it doesn't show in the root's style.
  let rootDone = false;
  function page() {
    if (rootDone) return;
    const meta = document.querySelector('meta[name="color-scheme"]')?.content || '';
    if (only(getComputedStyle(root).colorScheme) || only(meta)) { rootDone = true; lift(root); }
  }

  // White and light grays turned as the engine turns them: white to #121212. Colors stay.
  function dark(image) {
    let changed = false;
    const text = image.replace(/rgba?\(([\d.]+), ([\d.]+), ([\d.]+)(?:, ([\d.]+))?\)/g, (all, r, g, b, a) => {
      const high = Math.max(r, g, b), low = Math.min(r, g, b);
      if (low < 150 || high - low > 40 || a === '0') return all;
      changed = true;
      const turn = v => Math.round(18 + (255 - v) * .9);
      return `rgba(${turn(r)}, ${turn(g)}, ${turn(b)}, ${a ?? 1})`;
    });
    return changed ? text : null;
  }
  const parts = ['', '::before', '::after'];
  function fade(el, part, style, selector) {
    const image = style.backgroundImage;
    if (!image.includes('gradient(') || image.includes('url(')) return;
    const width = part ? parseFloat(style.width) : el.offsetWidth, height = part ? parseFloat(style.height) : el.offsetHeight;
    if (!(width > 0 && height > 0) || Math.min(width, height) > 100) return;
    const to = dark(image);
    if (!to) return;
    if (!selector) {
      if (!el.hasAttribute(attr)) { el.setAttribute(attr, ++count); undo.push(() => el.removeAttribute(attr)); }
      selector = `[${attr}="${el.getAttribute(attr)}"]${part}`;
    }
    try { sheet.insertRule(`${selector} { background-image: ${to} !important }`, sheet.cssRules.length); return true; } catch { }
  }

  // The page's own rules, where they may be read: a rule holds for what comes later too.
  function rules(list) {
    for (const rule of list) {
      const style = rule.style;
      if (style && !done.has(rule)) {
        const scheme = style.colorScheme;
        if (scheme && only(scheme)) {
          done.add(rule);
          style.colorScheme = 'light';
          undo.push(() => { style.colorScheme = scheme; });
        }
        if (rule.selectorText && style.backgroundImage.includes('gradient(')) {
          for (const selector of rule.selectorText.split(/,(?![^(]*\))/).map(s => s.trim())) {
            const part = selector.match(/::?(before|after)$/), base = part ? selector.slice(0, part.index) || '*' : selector;
            let el;
            try { el = document.querySelector(base); } catch { continue; }
            if (!el) continue;
            const pseudo = part ? '::' + part[1] : '';
            if (fade(el, pseudo, getComputedStyle(el, pseudo || null), selector)) done.add(rule);
          }
        }
      }
      if (rule.cssRules?.length) rules(rule.cssRules);
    }
  }
  function sheets() {
    for (const each of [...document.styleSheets, ...document.adoptedStyleSheets]) {
      if (each === sheet) continue;
      try { rules(each.cssRules); } catch { }   // another server's: `walk` finds what it styles
    }
  }

  // [red, green, blue, alpha] of a computed color; other notations: null.
  const color = text => { const n = /^rgb/.test(text) && text.match(/[\d.]+/g).map(Number); return n ? [n[0], n[1], n[2], n[3] ?? 1] : null; };
  const luma = c => (.213 * c[0] + .715 * c[1] + .072 * c[2]) / 255;
  const inky = style => { const c = color(style.color); return !!c && c[3] > .5 && luma(c) < .4; };

  // A strong light color (a yellow button, a banner) with dark text on it.
  function strong(el, style) {
    const c = color(style.backgroundColor);
    if (!c || c[3] < .9 || luma(c) < .5 || Math.max(c[0], c[1], c[2]) - Math.min(c[0], c[1], c[2]) < 100) return false;
    if (el.offsetHeight > innerHeight * 1.2) return false;
    if (inky(style) && el.textContent.trim()) return true;
    const text = el.querySelector('h1,h2,h3,h4,p,span,a');
    return !!text && inky(getComputedStyle(text));
  }
  // A picture with a dark headline on it: the picture must be light there. The block of the two, or null.
  function captioned(el, style) {
    const picture = el.localName === 'img' || (style.backgroundImage.includes('url(') && /cover|contain|%|\d{3}px/.test(style.backgroundSize));
    if (!picture) return null;
    const width = el.offsetWidth, height = el.offsetHeight;
    if (width < 240 || height < 140 || height > innerHeight * 1.5) return null;
    let block = el;
    for (let up = el.parentElement; up && up !== document.body && up.offsetHeight <= height * 1.2 && up.offsetWidth <= width * 1.2; up = up.parentElement) block = up;
    const box = el.getBoundingClientRect();
    for (const text of [...block.querySelectorAll('h1,h2,h3,h4')].slice(0, 12)) {
      const at = text.getBoundingClientRect(), x = at.left + at.width / 2, y = at.top + at.height / 2;
      // Hidden headings (for screen readers) are tiny or clipped.
      if (at.width < 60 || at.height < 18 || x < box.left || x > box.right || y < box.top || y > box.bottom || !text.textContent.trim()) continue;
      const own = getComputedStyle(text);
      if (own.visibility !== 'visible' || own.opacity === '0' || own.clip !== 'auto' || own.clipPath !== 'none') continue;
      return inky(own) ? block : null;
    }
    return null;
  }

  // The elements themselves, a few at a time while the page is idle, each once: when it was changed, or looked at
  // with the page's style sheets there.
  const seen = new WeakSet();
  let walking = false;
  function walk() {
    if (walking || !document.body) return;
    walking = true;
    const loaded = document.readyState === 'complete';
    const all = document.body.getElementsByTagName('*');
    let at = 0, looked = 0;
    // A page that is never idle still gets a little done twice a second.
    const wait = () => requestIdleCallback(step, { timeout: 500 });
    const step = deadline => {
      const least = looked + (deadline.didTimeout ? 150 : 0);
      while (!off && at < all.length && looked < 6000 && (looked < least || deadline.timeRemaining() > 2)) {
        const el = all[at++];
        if (seen.has(el)) continue;
        looked++;
        const style = getComputedStyle(el);
        if (style.display === 'none') continue;
        if (loaded) seen.add(el);
        if (only(style.colorScheme)) {
          // Inherited from a block that keeps out: so does this.
          if (el.parentElement && only(getComputedStyle(el.parentElement).colorScheme)) continue;
          lift(el);
          seen.add(el);
        }
        if (strong(el, style)) { keep(el); seen.add(el); continue; }
        const block = captioned(el, style);
        if (block && !only(getComputedStyle(block).colorScheme)) { keep(block); seen.add(block); continue; }
        for (const part of parts) if (fade(el, part, part ? getComputedStyle(el, part) : style)) seen.add(el);
      }
      if (!off && at < all.length && looked < 6000) wait(); else walking = false;
    };
    wait();
  }

  function look() {
    if (off) return;
    page();
    sheets();
    walk();
  }
  // Before the first frames: a page that is light until it has loaded would flash.
  const events = new AbortController();
  function frame() {
    if (off) return;
    if (document.body) page();
    if (document.readyState === 'loading') requestAnimationFrame(frame);
  }
  frame();
  if (document.readyState === 'loading') addEventListener('DOMContentLoaded', look, { once: true, signal: events.signal }); else look();
  addEventListener('load', () => { look(); for (const wait of [1000, 4000]) setTimeout(look, wait); }, { once: true, signal: events.signal });
  let soon = 0;
  addEventListener('click', event => {
    if (event.isTrusted) { clearTimeout(soon); soon = setTimeout(look, 500); }
  }, { capture: true, passive: true, signal: events.signal });

  globalThis.kiteDark = look;
  globalThis.kiteDarkOff = () => {
    off = true;
    events.abort();
    document.adoptedStyleSheets = document.adoptedStyleSheets.filter(each => each !== sheet);
    for (const back of undo.reverse()) back();
    delete globalThis.kiteDark;
    delete globalThis.kiteDarkOff;
  };
})();
