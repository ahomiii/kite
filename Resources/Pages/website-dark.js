// Force dark mode in WebKit tabs. Decides whether a page is light (website-dark.css then recolors it
// while painting) and marks the few big blocks that need something else than the page: a dark header on a
// light page, a light panel on a dark one. Runs in Kite's isolated world, in every frame. It never
// watches the DOM (a childList observer costs every innerHTML): new content inherits the page's filter,
// and a change of size is what has it look for new blocks, before they are painted.
(() => {
  'use strict';
  if (globalThis.kiteDark) return globalThis.kiteDark();
  const root = document.documentElement, attr = 'data-kite-dark';
  if (!root || !/^(https?:$|about:)/.test(location.protocol)) return;
  if (!(document instanceof HTMLDocument)) {
    // A drawing or feed: it expects a white page.
    if (root.style && self === top) root.style.background = '#fff';
    return;
  }

  const parsed = new Map();
  // [red, green, blue, alpha], 0 to 255 and 0 to 1.
  function color(text) {
    let c = parsed.get(text);
    if (c) return c;
    const n = (text.match(/-?[\d.]+(?:e-?\d+)?/g) || []).map(Number);
    if (text.startsWith('rgb')) c = [n[0], n[1], n[2], n[3] ?? 1];
    else if (text.startsWith('color(')) {
      const at = /p3|2020|rgb-/.test(text) ? n.length > 4 || /p3|2020/.test(text) ? 1 : 0 : 0;
      c = [n[at] * 255, n[at + 1] * 255, n[at + 2] * 255, n[at + 3] ?? 1];
    } else {
      // lab, lch, oklab, oklch: the lightness is all that is needed.
      const l = n[0] * (text.startsWith('ok') ? 1 : .01) * 255;
      c = [l, l, l, n[3] ?? 1];
    }
    if (parsed.size > 500) parsed.clear();
    parsed.set(text, c);
    return c;
  }
  const luma = c => (.213 * c[0] + .715 * c[1] + .072 * c[2]) / 255;
  const opaque = c => c[3] > .6;
  const vivid = c => Math.max(c[0], c[1], c[2]) - Math.min(c[0], c[1], c[2]) > 110;

  let mode = null, marked = new Set();
  function set(el, value) {
    if (value ? el.getAttribute(attr) === value : !el.hasAttribute(attr)) return;
    if (value) { el.setAttribute(attr, value); marked.add(el); } else { el.removeAttribute(attr); marked.delete(el); }
  }

  // The site offers a dark style of its own (the view asks for one).
  function offersDark(style) {
    return /dark/.test(style.colorScheme) ||
      /dark/.test(document.querySelector('meta[name=color-scheme]')?.content || '');
  }

  // The page's background (html's, else body's), its text color, and whether that makes it a dark page.
  function read() {
    const html = getComputedStyle(root), body = getComputedStyle(document.body);
    const paper = [color(html.backgroundColor), color(body.backgroundColor)].find(opaque) || null;
    const ink = luma(color(body.color)), light = paper && luma(paper);
    return { paper, turned: !!paper && light <= .3 && ink >= .5,
             dark: paper ? light < .3 || (light < .5 && ink > .7) : offersDark(html) || ink > .6 };
  }

  // Light, or dark by itself? Every page starts as a light one (below): changing the root later restyles all of it.
  function decide() {
    const now = read(), ours = root.hasAttribute(attr);
    if (mode === 'scheme' && (!now.paper || now.dark)) return;
    if (mode === 'on' && !now.turned) return tone(now.paper);
    if (mode === null && ours && now.paper && !now.dark) { mode = 'on'; return tone(now.paper); }
    // Dark, or no telling with our color-scheme on it: look at the page as it is.
    set(root, null);
    const own = ours ? read() : now;
    if (own.dark) mode = 'own';
    else if (ours && now.turned) { mode = 'scheme'; set(root, 'scheme'); }   // dark under a dark color-scheme: its own style
    else { mode = 'on'; tone(own.paper); }
  }
  function tone(paper) {
    const light = paper ? luma(paper) : 1;
    set(root, light > .975 || light < .7 ? 'on' : light > .92 ? 'on gray' : 'on grayer');
  }

  const skip = new Set(['script', 'style', 'link', 'template', 'noscript', 'svg', 'canvas', 'video', 'iframe', 'object',
                        'p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'pre', 'span', 'img', 'picture', 'br', 'hr', 'select', 'textarea']);
  const controls = new Set(['button', 'input']);

  // Walks down from the body through big blocks only, reading first and marking afterwards.
  function blocks() {
    const marks = [], page = mode === 'on', limit = 1500;
    const gray = page && /gray/.test(root.getAttribute(attr));
    const queue = [[document.body, page, page ? 'page' : 'own', getComputedStyle(document.body).color]];
    for (let at = 0; at < queue.length && at < limit; at++) {
      const [parent, filtered, around, inherited] = queue[at];
      const children = (parent.shadowRoot || parent).children;
      for (let i = 0; i < children.length && queue.length < limit; i++) {
        let el = children[i];
        const tag = el.localName;
        if (skip.has(tag)) continue;
        const width = el.offsetWidth, height = el.offsetHeight;
        // A box without a size of its own can hold floating or fixed ones.
        const empty = width === 0 || height === 0;
        if (!empty && (width < 120 || height < 36 || width * height < 12000)) continue;
        const style = getComputedStyle(el);
        let on = filtered, place = around, mark = null;
        if (!empty && !controls.has(tag)) {
          const own = style.color, ink = color(own), image = style.backgroundImage;
          let back = color(style.backgroundColor);
          if (!opaque(back) && image.includes('gradient(')) back = color(image.match(paints)?.[0] || 'rgb(0, 0, 0, 0)');
          const light = luma(back), text = luma(ink);
          if (on) {
            const isDark = opaque(back) ? light < .3 || (light < .75 && vivid(back)) : text > .75 && opaque(ink) && own !== inherited;
            if (isDark || backdrop(back, width, height)) { on = false; mark = 'off'; }
            else if (image !== 'none' && picture(style, width)) mark = 'dim';
            else if (gray && place === 'page' && opaque(back) && light > .975 && width < innerWidth * .97) mark = place = 'card';
          } else if (opaque(back) && light > .7 && !image.includes('url(') && (page ? height >= 50 : width >= 180 && height >= 76 && width * height >= 28000)) {
            on = true; mark = 'on'; place = 'panel';
          }
          // Marked before: the mark itself hides the shadow.
          if (on && opaque(back) && (/flat/.test(el.getAttribute(attr)) || glows(style.boxShadow))) mark = mark ? mark + ' flat' : 'flat';
        }
        if (mark || el.hasAttribute(attr)) marks.push(el, mark);
        queue.push([el, on, place, style.color]);
      }
    }
    for (let i = 0; i < marks.length; i += 2) set(marks[i], marks[i + 1]);
    pictures();
  }
  // Pictures are never recolored, but two kinds need help on a darkened page.
  const seen = new WeakSet();
  let canvas = null, checks = 0, settled = false;
  function pictures() {
    for (const img of [...document.images, ...backdrops()]) {
      if (seen.has(img)) continue;
      const width = img.offsetWidth, height = img.offsetHeight;
      const small = width >= 12 && height >= 8 && height <= 130 && width <= 420, large = width >= 240 && height >= 140;
      if (!width || !height || (small && img.complete === false)) continue;
      // While the page comes in, headings are still being placed and faded in.
      if (small || settled) seen.add(img);
      if (!(small || large)) continue;
      const style = getComputedStyle(img);
      if ((style.filter !== 'none' && !img.hasAttribute(attr)) || style.getPropertyValue('-apple-color-filter') === 'none') continue;
      if (large) captioned(img, width, height);
      if (small && img.currentSrc && img.localName === 'img' && checks < 40 && !/\.jpe?g|^data:image\/jpe?g/i.test(img.currentSrc)) { checks++; if (black(img)) set(img, 'ink'); }
    }
  }
  // A silent video behind a headline is a picture too.
  const backdrops = () => [...document.getElementsByTagName('video')].filter(video => video.muted && !video.controls);
  // Text on top of a picture. White text: the block stays as the site made it. Dark text turns light: the picture is dimmed.
  function captioned(img, width, height) {
    let block = img;
    for (let up = img.parentElement; up && up !== document.body && up.offsetHeight <= height * 1.2 && up.offsetWidth <= width * 1.2; up = up.parentElement) block = up;
    if (block === img) return;
    const box = img.getBoundingClientRect();
    for (const text of block.querySelectorAll('h1,h2,h3,h4')) {
      if (!text.textContent.trim()) continue;
      const at = text.getBoundingClientRect(), y = at.top + at.height / 2, x = at.left + at.width / 2;
      // Hidden headings (for screen readers) are tiny or clipped.
      if (at.width < 60 || at.height < 18 || y < box.top || y > box.bottom || x < box.left || x > box.right) continue;
      const style = getComputedStyle(text);
      if (style.visibility !== 'visible' || style.opacity === '0' || style.clip !== 'auto' || style.clipPath !== 'none') continue;
      if (luma(color(style.color)) > .6) set(block, 'off'); else set(img, 'shade');
      return;
    }
  }
  // A black logo or icon on a transparent ground would vanish. Only pictures the page may read itself.
  function black(img) {
    canvas ??= new OffscreenCanvas(32, 32).getContext('2d', { willReadFrequently: true });
    canvas.clearRect(0, 0, 32, 32);
    try {
      canvas.drawImage(img, 0, 0, 32, 32);
      const data = canvas.getImageData(0, 0, 32, 32).data;
      let solid = 0, dark = 0;
      for (let i = 0; i < data.length; i += 4) {
        if (data[i + 3] < 60) continue;
        solid++;
        if (luma([data[i], data[i + 1], data[i + 2]]) < .36) dark++;
      }
      return solid > 8 && solid < 820 && dark > solid * .7;
    } catch { return false; }   // another site's picture
  }
  const paints = /(?:rgba?|color|lab|lch|oklab|oklch)\([^)]*\)/;
  // The dimmed layer behind a dialog.
  const backdrop = (back, width, height) =>
    back[3] > .1 && luma(back) < .3 && width >= innerWidth * .9 && height >= innerHeight * .9;
  // A background picture that fills its block, not an icon in it.
  function picture(style, width) {
    if (!style.backgroundImage.includes('url(')) return false;
    const size = style.backgroundSize;
    return size === 'cover' || size === 'contain' || /%/.test(size) || parseFloat(size) >= Math.min(300, width / 2) ||
      (size === 'auto' && style.backgroundRepeat === 'repeat');
  }
  // A blurred dark shadow. A ring or a line drawn as a shadow stays.
  function glows(shadow) {
    for (const [, r, g, b, blur] of shadow.matchAll(/rgba?\((\d+), (\d+), (\d+)[^)]*\) -?[\d.]+px -?[\d.]+px ([\d.]+)px/g)) {
      if (blur > 3 && luma([+r, +g, +b]) < .5) return true;
    }
    return false;
  }

  let last = -1e9, timer = 0, cost = 0;
  function look() {
    clearTimeout(timer);
    timer = 0;
    if (!document.body) return;
    const start = performance.now();
    decide();
    blocks();
    last = performance.now();
    cost = last - start;
  }
  // At once when the page was quiet, else once more a little later. A slow look waits longer for the next: at most
  // about 3 % of the time goes into it.
  function soon(delay = 400) {
    delay = Math.max(delay, cost * 30);
    if (performance.now() - last > delay) look();
    else timer ||= setTimeout(look, delay);
  }

  const events = new AbortController(), options = { capture: true, passive: true, signal: events.signal };
  const sizes = new ResizeObserver(() => soon());
  sizes.observe(root);
  set(root, 'on');
  // Before the first frame that shows any of the page, and every frame while it comes in.
  let frames = 0;
  function frame() {
    if (events.signal.aborted) return;
    if (document.body) {
      if (!frames++) sizes.observe(document.body);
      soon();
    }
    if (document.readyState === 'loading' || !document.body) requestAnimationFrame(frame);
  }
  requestAnimationFrame(frame);
  addEventListener('load', () => {
    soon();
    // Dialogs and banners that change no size.
    for (const wait of [700, 2000, 5000]) setTimeout(() => { if (!events.signal.aborted) soon(); settled = wait === 5000; }, wait);
  }, { signal: events.signal });
  // Pictures that come in later.
  document.addEventListener('load', event => { if (event.target.localName === 'img') soon(); }, options);
  addEventListener('pageshow', event => { if (event.persisted) look(); }, options);
  // A site's own theme switch or menu.
  addEventListener('click', event => { if (event.isTrusted) for (const wait of [60, 500]) setTimeout(() => events.signal.aborted || soon(), wait); }, options);

  globalThis.kiteDark = look;
  globalThis.kiteDarkOff = () => {
    events.abort();
    sizes.disconnect();
    clearTimeout(timer);
    for (const el of marked) el.removeAttribute(attr);
    marked = null;
    delete globalThis.kiteDark;
    delete globalThis.kiteDarkOff;
  };
})();
