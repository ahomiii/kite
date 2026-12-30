'use strict';
// Kite website: the hero kite (its tail waves like in Kite's welcome) and scroll reveals. The feature demos are in demos.js.
const $ = (s, root = document) => root.querySelector(s);
const $$ = (s, root = document) => [...root.querySelectorAll(s)];
const reduce = matchMedia('(prefers-reduced-motion: reduce)');
const f2 = (n) => n.toFixed(2);

// ---------- The tail ribbon (kite-logo.svg units, y down) ----------
const TAIL = [
  [613.0, 743.3, 7.2], [610.3, 771.0, 15.6], [605.5, 798.5, 23.0], [597.2, 825.2, 26.9],
  [584.0, 850.0, 25.1], [565.1, 870.7, 23.1], [541.4, 885.7, 21.5], [515.1, 895.4, 19.8],
  [487.6, 901.4, 17.9], [459.7, 904.7, 15.8], [431.6, 906.3, 13.8], [403.5, 906.4, 12.0],
  [384.0, 906.2, 11.0]
];
const LENGTHS = [], ANGLES = [];
for (let i = 1; i < TAIL.length; i++) {
  const dx = TAIL[i][0] - TAIL[i - 1][0], dy = TAIL[i][1] - TAIL[i - 1][1];
  LENGTHS.push(Math.hypot(dx, dy));
  ANGLES.push(Math.atan2(dy, dx));
}

function ribbon(points, widths) {
  const n = points.length, left = [], right = [];
  let tx = 1, ty = 0;
  for (let i = 0; i < n; i++) {
    const a = points[Math.max(0, i - 1)], b = points[Math.min(n - 1, i + 1)];
    const m = Math.hypot(b[0] - a[0], b[1] - a[1]) || 1;
    tx = (b[0] - a[0]) / m;
    ty = (b[1] - a[1]) / m;
    const h = widths[i] / 2, p = points[i];
    left.push([p[0] - ty * h, p[1] + tx * h]);
    right.push([p[0] + ty * h, p[1] - tx * h]);
  }
  const through = (p) => {
    let d = '';
    for (let i = 0; i < p.length - 1; i++) {
      const p0 = p[Math.max(0, i - 1)], p1 = p[i], p2 = p[i + 1], p3 = p[Math.min(p.length - 1, i + 2)];
      d += 'C' + f2(p1[0] + (p2[0] - p0[0]) / 6) + ' ' + f2(p1[1] + (p2[1] - p0[1]) / 6) + ' ' +
        f2(p2[0] - (p3[0] - p1[0]) / 6) + ' ' + f2(p2[1] - (p3[1] - p1[1]) / 6) + ' ' + f2(p2[0]) + ' ' + f2(p2[1]);
    }
    return d;
  };
  const r = (widths[n - 1] / 2) * (4 / 3), L = left[n - 1], R = right[n - 1];
  return 'M' + f2(left[0][0]) + ' ' + f2(left[0][1]) + through(left) +
    'C' + f2(L[0] + tx * r) + ' ' + f2(L[1] + ty * r) + ' ' + f2(R[0] + tx * r) + ' ' + f2(R[1] + ty * r) + ' ' + f2(R[0]) + ' ' + f2(R[1]) +
    through(right.reverse()) + 'Z';
}

function drawKiteTail(tail, t, strength, lean = 0) {
  const points = [[TAIL[0][0], TAIL[0][1]]];
  const gust = 0.75 + 0.25 * Math.sin(t * 0.41) * Math.sin(t * 0.23 + 1);
  ANGLES.forEach((a0, i) => {
    const f = i / (ANGLES.length - 1);
    const a = a0 + 0.26 * strength * gust * Math.pow(f, 1.1) * Math.sin(2 * Math.PI * (0.95 * t - 0.9 * f)) + (lean * Math.PI / 180) * 1.6 * f;
    const p = points[i];
    points.push([p[0] + Math.cos(a) * LENGTHS[i], p[1] + Math.sin(a) * LENGTHS[i]]);
  });
  tail.setAttribute('d', ribbon(points, TAIL.map((r) => r[2])));
}

// ---------- The hero kite ----------
// It rests on its spot from the first frame; its tail waves, and scrolling leans it.
(() => {
  const kiteG = $('.kite-g'), tailRest = $('.tail-rest');
  let began = 0, scrollLean = 0, lastScroll = scrollY;

  function drawRest(t, strength, lean) {
    const phase = 2 * Math.PI * t / 6;
    const x = 26 * Math.sin(phase), y = 14 * (Math.cos(2 * phase) - 1);
    const tilt = 5 * Math.sin(phase) + lean;
    kiteG.setAttribute('transform', `translate(${f2(x)} ${f2(y)}) rotate(${f2(tilt)} 522 378)`);

    drawKiteTail(tailRest, t, strength, lean);
  }

  function frame(now) {
    if (!began) began = now;
    const t = (now - began) / 1000;
    // Scrolling leans the kite and stirs its tail, as if the wind picked up.
    const v = scrollY - lastScroll;
    lastScroll = scrollY;
    scrollLean += (Math.max(-6, Math.min(6, v * 0.25)) - scrollLean) * 0.08;
    drawRest(t, Math.min(1, t / 1.6) * (1 + Math.min(1.2, Math.abs(scrollLean) * 0.2)), scrollLean);
    request = requestAnimationFrame(frame);
  }

  // `?still`: no motion (for screenshots), as with reduced motion.
  const still = new URLSearchParams(location.search).has('still');
  let request, visible = false;
  function updateMotion() {
    cancelAnimationFrame(request);
    if (reduce.matches) drawRest(0, 0, 0);
    else if (visible && !document.hidden) {
      lastScroll = scrollY;
      request = requestAnimationFrame(frame);
    }
  }
  drawRest(0, 0, 0);
  if (still) return;
  document.addEventListener('visibilitychange', updateMotion);
  reduce.addEventListener('change', updateMotion);
  whenVisible($('.flight'), () => { visible = true; updateMotion(); }, () => { visible = false; updateMotion(); });
})();

// ---------- Browser previews ----------
// The featured banners of the clamkit apps, on the web: the windows slide sideways in an endless
// loop, one at a time. A swipe settles on the next or last one, a dot brings its own, and
// every seven seconds the next one slides in unless the pointer rests on them.
// The slide is a compositor animation, so it keeps its frame rate whatever else the page does.
(() => {
  const gallery = $('.shot'), strip = $('.windows', gallery), controls = $('.gallery-controls', gallery);
  const slides = $$('.window', strip), dots = $$('.dot', controls), count = slides.length;
  const hover = matchMedia('(hover: hover) and (pointer: fine)');
  const still = new URLSearchParams(location.search).has('still');
  const STAY = 7000;
  const SLIDE = { duration: 540, easing: 'cubic-bezier(0.42, 0, 0.24, 1)' };
  // Skip the slow start when continuing a swipe or a slide already in motion.
  const SETTLE = { duration: 420, easing: 'cubic-bezier(0.32, 0.72, 0, 1)' };
  // `page` is the window in view, or the one on its way there; `position` is where the strip rests
  // or is held, in windows. `run` is the slide under way.
  let page = 0, position = 0, run = null, drag = null, timer = 0, visible = false, scrolled = -1000;

  // Tiny stars in Google Earth's sky, fixed across resize and slide changes.
  let stars = '';
  for (let i = 1; i <= 620; i++) {
    const x = Math.floor(Math.abs(Math.sin(i) * 100000)) % 1390;
    const y = (i * 349) % 823;
    stars += `M${62 + x} ${83 + y}h0.1`;
  }
  $('.stars', strip).setAttribute('d', stars);

  const mod = (n) => ((n % count) + count) % count;
  /** The place of window `i` in the loop nearest to `center`. */
  const near = (i, center) => i + count * Math.round((center - i) / count);
  const stride = () => strip.clientWidth + parseFloat(getComputedStyle(strip).columnGap);

  function place() {
    const spot = (at) => `translate3d(calc(${at.toFixed(5)} * (100% + var(--gap))), 0, 0)`;
    const cover = spot(Math.round(position) - position);
    slides.forEach((slide, i) => {
      const at = near(i, position) - position, waits = Math.abs(at) > 1.6;
      // The one out of sight waits right behind the one in view: there the browser keeps it drawn,
      // so it slides in without a hitch.
      slide.style.transform = waits ? `${cover} scale(0.8)` : spot(at);
      slide.style.zIndex = waits ? 0 : 1;
    });
  }

  function schedule(delay = STAY) {
    clearTimeout(timer);
    if (still || !visible || document.hidden || reduce.matches || drag) return;
    if ((hover.matches && (strip.matches(':hover') || controls.matches(':hover'))) || controls.querySelector(':focus-visible')) return;
    // Never while the page is being scrolled.
    timer = setTimeout(() => (performance.now() - scrolled < 500 ? schedule(700) : go(page + 1)), delay);
  }

  /** Where the strip is right now, partway through a slide included; ends that slide. */
  function halt() {
    if (!run) return;
    position = run.from + (run.to - run.from) * (run.moves[0].effect.getComputedTiming().progress ?? 1);
    run.moves.forEach((move) => move.cancel());
    run = null;
  }

  // Slides to a window, counted on past the last one, from wherever the strip is right now.
  function go(target, timing = SLIDE) {
    if (run && (target - page) * (run.to - run.from) > 0) timing = SETTLE;
    halt();
    const from = position, front = mod(target), step = stride();
    slides.forEach((slide, i) => {
      if (i === front) { slide.removeAttribute('aria-hidden'); dots[i].setAttribute('aria-current', 'true'); }
      else { slide.setAttribute('aria-hidden', 'true'); dots[i].removeAttribute('aria-current'); }
    });
    page = position = front;
    place();
    if (!reduce.matches && !document.hidden && Math.abs(from - target) > 0.001) {
      const at = (windows) => ({ transform: `translate3d(${f2(windows * step)}px, 0, 0)` });
      const middle = (from + target) / 2;
      const moves = slides.map((slide, i) => {
        let a = near(i, from), b = near(i, target);
        // One place for the whole way if it can be; else it changes sides while out of sight.
        if (a !== b && Math.abs(b - from) <= 2.5) a = b;
        else if (a !== b && Math.abs(a - target) <= 2.5) b = a;
        const way = a === b ? [at(a - from), at(b - target)]
          : [at(a - from), { ...at(a - middle), offset: 0.5 }, { ...at(b - middle), offset: 0.5 }, at(b - target)];
        return slide.animate(way, timing);
      });
      // Counted from the window in view, as `page` is.
      const slide = run = { moves, from: from - target + front, to: front };
      moves[0].onfinish = () => { if (run === slide) run = null; };
    }
    schedule();
  }
  // The shorter way around the loop.
  function show(index) {
    const ahead = mod(index - page);
    go(page + (ahead > count / 2 ? ahead - count : ahead));
  }

  // ----- Swiping: the windows follow the fingers, then settle -----
  function grab() {
    halt();
    drag = { from: position, distance: 0, stride: stride() };
    schedule();
  }
  function follow(distance) {
    drag.distance = distance;
    position = drag.from + distance / drag.stride;
    place();
  }
  function letGo() {
    const { distance } = drag, way = Math.sign(distance);
    drag = null;
    // A deliberate swipe turns the page; a short nudge settles back.
    if (Math.abs(distance) <= 40) go(page, SETTLE);
    else go(Math.abs(position - page) > 1 ? Math.round(position + way * 0.3) : page + way, SETTLE);
  }

  let touch = null;
  strip.addEventListener('pointerdown', (e) => {
    if (e.pointerType !== 'mouse' && e.isPrimary) touch = { id: e.pointerId, x: e.clientX };
  });
  strip.addEventListener('pointermove', (e) => {
    if (!touch || e.pointerId !== touch.id) return;
    if (!drag) {
      if (Math.abs(e.clientX - touch.x) < 8) return;
      touch.x = e.clientX;
      strip.setPointerCapture(e.pointerId);
      grab();
    }
    follow(touch.x - e.clientX);
  });
  for (const type of ['pointerup', 'pointercancel']) {
    strip.addEventListener(type, (e) => {
      if (!touch || e.pointerId !== touch.id) return;
      touch = null;
      if (drag) letGo();
    });
  }

  // Two fingers on a trackpad. This only listens, so scrolling the page is never held up or taken
  // over: the windows move once the last few events clearly go sideways. A wheel event says neither
  // when the fingers lift nor what is momentum, so a swipe turns its page once it has gone far
  // enough or slows down; the rest of it is let go, until a new swipe speeds up again.
  const QUIET = 90;
  let x = 0, y = 0, last = 0, held = false, spent = false, peak = 0, low = 0, rising = 0, quiet = 0;
  function rest() {
    if (held) { held = false; letGo(); }
    spent = false;
    x = y = 0;
  }
  strip.addEventListener('wheel', (e) => {
    if (e.ctrlKey || touch) return;   // a pinch
    const unit = e.deltaMode ? 16 : 1, dx = e.deltaX * unit, dy = e.deltaY * unit, speed = Math.abs(dx);
    if (e.timeStamp - last > QUIET) rest();
    last = e.timeStamp;
    clearTimeout(quiet);
    quiet = setTimeout(rest, QUIET);
    x = x * 0.85 + dx;
    y = y * 0.85 + Math.abs(dy);
    if (spent) {
      // Momentum only ebbs: two faster events, or two the other way, are the fingers again.
      if (speed > low * 1.5 + 3 || (speed > 2 && Math.sign(dx) !== spent)) rising++;
      else { rising = 0; low = Math.min(low, speed); }
      if (rising < 2) return;
      spent = false;
      x = dx * 2;
    }
    if (!held) {
      if (Math.abs(x) < 8 || Math.abs(x) < 2 * y) return;
      held = true;
      peak = 0;
      grab();
    }
    follow(drag.distance + dx);
    peak = Math.max(peak, speed);
    const far = Math.abs(drag.distance);
    if (far < drag.stride * 0.22 && (far < 60 || speed > peak * 0.6)) return;
    held = false;
    spent = Math.sign(drag.distance);
    low = speed;
    rising = 0;
    letGo();
  }, { passive: true });

  // ----- Controls -----
  controls.firstElementChild.onclick = () => go(page - 1);
  controls.lastElementChild.onclick = () => go(page + 1);
  dots.forEach((dot, i) => { dot.onclick = () => show(i); });
  controls.addEventListener('keydown', (e) => {
    if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight') return;
    e.preventDefault();
    go(page + (e.key === 'ArrowLeft' ? -1 : 1));
    dots[page].focus({ preventScroll: true });
  });

  strip.classList.add('slides');
  controls.hidden = false;
  place();
  for (const part of [strip, controls]) {
    for (const type of ['pointerenter', 'pointerleave', 'focusin', 'focusout']) part.addEventListener(type, () => schedule());
  }
  addEventListener('scroll', () => { scrolled = performance.now(); }, { passive: true });
  document.addEventListener('visibilitychange', () => schedule());
  reduce.addEventListener('change', () => schedule());
  whenVisible(strip, () => { visible = true; schedule(); }, () => { visible = false; schedule(); });
})();

// ---------- Download: the button splits in two, Apple Silicon and Intel ----------
// The disk images, one per processor, served from Kite's own R2 bucket by the site's Worker at
// /download/<processor> (as clamnotes.app does /download/mac). Without JavaScript the button
// opens the releases page.
const DOWNLOADS = {
  arm: { label: 'Apple Silicon', href: '/download/apple-silicon' },
  intel: { label: 'Intel', href: '/download/intel' }
};
// Which Mac this is, when the browser says (Chrome and Firefox name the GPU). Safari only says
// "Apple GPU" on every Mac, but offers ASTC textures only on Apple Silicon (Intel and AMD GPUs on
// macOS have none), so that marks an Apple Silicon Mac; without it Safari's guess stays open.
const thisMac = (() => {
  try {
    const gl = document.createElement('canvas').getContext('webgl');
    const info = gl && gl.getExtension('WEBGL_debug_renderer_info');
    const name = info ? String(gl.getParameter(info.UNMASKED_RENDERER_WEBGL)) : '';
    if (/Apple M\d/.test(name)) return 'arm';
    if (/Intel|AMD|Radeon/.test(name)) return 'intel';
    if (gl && /^Apple GPU$/.test(name) && (gl.getSupportedExtensions() || []).includes('WEBGL_compressed_texture_astc')) return 'arm';
  } catch {}
  return null;
})();
(() => {
  const all = [];
  for (const main of $$('[data-dl]')) {
    const box = document.createElement('span');
    box.className = 'dl' + (main.dataset.dl ? ' ' + main.dataset.dl : '');
    main.replaceWith(box);
    main.classList.add('dl-main');
    main.setAttribute('aria-expanded', 'false');
    const opts = document.createElement('span');
    opts.className = 'dl-opts';
    opts.setAttribute('role', 'group');
    opts.setAttribute('aria-label', 'Choose your Mac’s processor');
    const small = main.classList.contains('small');
    const first = thisMac || 'arm';
    for (const key of ['arm', 'intel']) {
      const d = DOWNLOADS[key], a = document.createElement('a');
      a.className = 'button dl-opt' + (small ? ' small' : '') + (key === first ? '' : ' ghost');
      a.href = d.href;
      a.setAttribute('download', '');
      a.tabIndex = -1;
      a.innerHTML = '<span>' + d.label + (key === thisMac ? '<small>This Mac</small>' : '') + '</span>';
      opts.append(a);
    }
    box.append(main, opts);
    all.push(box);
    main.addEventListener('click', (e) => { e.preventDefault(); open(box); });
  }

  // A liquid split, as on Apple's pages: the pill pinches in the middle, a neck stretches and
  // snaps, and the halves spring apart into the two choices; closing runs it backwards. The neck
  // is an SVG "goo" filter (a blur, then a hard alpha cut) on the halves' shapes; their labels ride
  // on a layer of their own, so they stay sharp. About 0.45 s to open, 0.35 s to close.
  document.body.insertAdjacentHTML('beforeend', '<svg class="dl-defs" width="0" height="0" aria-hidden="true"><filter id="dl-goo" color-interpolation-filters="sRGB">' +
    '<feGaussianBlur in="SourceGraphic" stdDeviation="7" result="b"/>' +
    '<feColorMatrix in="b" mode="matrix" values="1 0 0 0 0  0 1 0 0 0  0 0 1 0 0  0 0 0 26 -12" result="g"/>' +
    '<feComposite in="SourceGraphic" in2="g" operator="atop"/></filter></svg>');
  const blur = $('#dl-goo feGaussianBlur');
  const PAD_X = 60, PAD_Y = 24;                  // the goo layer reaches past the box, so nothing is cut off
  const spring = (u) => (u >= 1 ? 1 : 1 - Math.exp(-6 * u) * (Math.cos(8 * u) + 0.75 * Math.sin(8 * u)));
  const inOut = (x) => x * x * (3 - 2 * x);
  // Opening: first a pinch (the halves ease a few pixels apart while the neck holds them), then
  // the snap, and a spring out to their places. Closing: a spring straight back together.
  const P1 = 0.14, PINCH = 0.3;
  const opened = (u) => (u < P1 ? PINCH * inOut(u / P1) : PINCH + (1 - PINCH) * spring((u - P1) / (1 - P1)));
  const clamp01 = (x) => Math.min(1, Math.max(0, x));
  const smooth = (a, b, u) => { const x = clamp01((u - a) / (b - a)); return x * x * (3 - 2 * x); };
  const rgb = (c) => (c.match(/[\d.]+/g) || [0, 0, 0]).slice(0, 3).map(Number);
  const mix = (a, b, t) => 'rgb(' + a.map((v, i) => Math.round(v + (b[i] - v) * t)).join(',') + ')';
  const mode = (box) => (box.classList.contains('end') ? 'end' : box.classList.contains('center') ? 'center' : 'start');
  // An x in the box as a distance from the point that stays put while the box grows (its left
  // edge, right edge or middle), and back.
  const toA = (x, w, m) => (m === 'end' ? x - w : m === 'center' ? x - w / 2 : x);
  const fromA = (a, w, m) => (m === 'end' ? a + w : m === 'center' ? a + w / 2 : a);

  function animate(box, opening) {
    box._anim?.cancel();
    const m = mode(box), main = $('.dl-main', box), opts = $('.dl-opts', box), halves = $$('.dl-opt', box);
    const W0 = main.offsetWidth, W1 = opts.offsetWidth, H = main.offsetHeight;
    const cs = getComputedStyle(main), r = parseFloat(cs.borderTopLeftRadius) || H / 3;
    const a0 = toA(0, W0, m), shift = toA(0, W1, m);
    // Closed: two halves meeting at flat inner edges, so together they are exactly the button.
    const closed = [{ a: a0, w: W0 / 2 }, { a: a0 + W0 / 2, w: W0 / 2 }];
    const open = halves.map((h) => ({ a: shift + h.offsetLeft, w: h.offsetWidth }));
    const [A, B] = opening ? [closed, open] : [open, closed];
    const [WA, WB] = opening ? [W0, W1] : [W1, W0];
    const paper = { bg: rgb(cs.backgroundColor), fg: rgb(cs.color) };
    const ends = halves.map((h) => { const c = getComputedStyle(h); return { bg: rgb(c.backgroundColor), fg: rgb(c.color) }; });

    const gooLayer = document.createElement('span'), text = document.createElement('span');
    gooLayer.className = 'dl-goo';
    text.className = 'dl-text';
    const bodies = halves.map(() => gooLayer.appendChild(document.createElement('i')));
    const labels = halves.map((h) => { const l = document.createElement('span'); l.className = 'dl-lab'; l.innerHTML = h.innerHTML; return text.appendChild(l); });
    const mainLab = document.createElement('span');
    mainLab.className = 'dl-lab';
    mainLab.innerHTML = main.innerHTML;
    mainLab.style.color = cs.color;
    mainLab.style.width = W0 + 'px';
    text.append(mainLab);
    for (const el of [...bodies, ...labels, mainLab]) { el.style.height = H + 'px'; el.style.font = cs.font; }
    bodies.forEach((b) => { b.style.top = PAD_Y + 'px'; });
    const STD = H * 0.09;
    box.append(gooLayer, text);
    box.classList.add('anim');
    box.classList.toggle('open', opening);
    main.setAttribute('aria-expanded', String(opening));
    halves.forEach((h) => { h.tabIndex = opening ? 0 : -1; });

    const T = opening ? 450 : 350, t0 = performance.now();
    let live = true;
    const finish = () => {
      live = false;
      gooLayer.remove();
      text.remove();
      box.classList.remove('anim');
      box.style.width = opening ? W1 + 'px' : '';
      box._anim = null;
    };
    box._anim = { cancel: finish };
    const frame = (now) => {
      if (!live) return;
      const u = clamp01((now - t0) / T), p = opening ? opened(u) : spring(u);
      const W = WA + (WB - WA) * Math.min(1, p);          // the box itself doesn't overshoot
      box.style.width = W + 'px';
      // The neck: the goo holds the halves together until they're well apart, then lets go.
      const goo = opening ? 1 - smooth(0.42, 0.6, u) : 1;
      if (goo > 0.01) { blur.setAttribute('stdDeviation', (STD * goo).toFixed(2)); gooLayer.style.filter = ''; } else gooLayer.style.filter = 'none';
      // Their inner corners round as they part (and flatten as they meet).
      const inner = r * (opening ? smooth(0.02, 0.3, u) : 1 - smooth(0.25, 0.6, u));
      // One half turns into the quieter choice once they've come apart (and back before they meet).
      const tint = opening ? smooth(0.22, 0.42, u) : 1 - smooth(0, 0.25, u);
      const show = opening ? smooth(0.2, 0.55, u) : 1 - smooth(0, 0.25, u);
      for (let i = 0; i < 2; i++) {
        const a = A[i].a + (B[i].a - A[i].a) * p, w = Math.max(r + inner, A[i].w + (B[i].w - A[i].w) * p);
        const x = fromA(a, W, m);
        bodies[i].style.borderRadius = i ? `${f2(inner)}px ${r}px ${r}px ${f2(inner)}px` : `${r}px ${f2(inner)}px ${f2(inner)}px ${r}px`;
        bodies[i].style.width = w + 'px';
        bodies[i].style.transform = 'translateX(' + f2(x + PAD_X) + 'px)';
        bodies[i].style.background = mix(paper.bg, ends[i].bg, tint);
        labels[i].style.width = w + 'px';
        labels[i].style.transform = 'translateX(' + f2(x) + 'px) scale(' + (0.94 + 0.06 * show).toFixed(3) + ')';
        labels[i].style.color = mix(paper.fg, ends[i].fg, tint);
        // Fade and scale only: an animated CSS blur() on the labels made WebKit draw a stray
        // magenta line at the blurred layer's edge (and costs a filter pass every frame).
        labels[i].style.opacity = show.toFixed(3);
      }
      const k = opening ? 1 - smooth(0, 0.12, u) : smooth(0.5, 0.9, u);
      mainLab.style.opacity = k.toFixed(3);
      mainLab.style.transform = 'translateX(' + f2(fromA(a0, W, m)) + 'px) scale(' + (0.92 + 0.08 * k).toFixed(3) + ')';
      if (u < 1) requestAnimationFrame(frame); else finish();
    };
    requestAnimationFrame(frame);
  }

  function open(box) {
    all.forEach((b) => b !== box && close(b));
    if (box.classList.contains('open') && !box._anim) return;
    if (reduce.matches) {
      box.classList.add('open');
      box.style.width = $('.dl-opts', box).offsetWidth + 'px';
      $('.dl-main', box).setAttribute('aria-expanded', 'true');
      $$('.dl-opt', box).forEach((a) => { a.tabIndex = 0; });
      $('.dl-opt', box).focus({ preventScroll: true });
      return;
    }
    animate(box, true);
  }
  function close(box) {
    if (!box.classList.contains('open')) return;
    if (reduce.matches) {
      box.classList.remove('open');
      box.style.width = '';
      $('.dl-main', box).setAttribute('aria-expanded', 'false');
      $$('.dl-opt', box).forEach((a) => { a.tabIndex = -1; });
      return;
    }
    animate(box, false);
  }
  document.addEventListener('click', (e) => { for (const b of all) if (!b.contains(e.target)) close(b); });
  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') return;
    for (const b of all) if (b.classList.contains('open')) { close(b); $('.dl-main', b).focus(); }
  });
})();

// ---------- Reveals ----------
(() => {
  if (!('IntersectionObserver' in window)) { $$('.reveal').forEach((el) => el.classList.add('in')); return; }
  const io = new IntersectionObserver((entries) => {
    for (const e of entries) if (e.isIntersecting) { e.target.classList.add('in'); io.unobserve(e.target); countUp(e.target); }
  }, { rootMargin: '0px 0px -12% 0px' });
  $$('.reveal').forEach((el) => io.observe(el));
})();
// ---------- Comparison: the browsers past Kite scroll sideways, with no scroll bar ----------
(() => {
  const view = $('.cmp-view');
  if (!view) return;
  const scroller = $('.cmp-scroll', view);
  // Keep the complete table for screen readers and row sizing. Paint the first two
  // columns outside the scrollport so even a trackpad fling can't move them.
  const fixed = $('.cmp', scroller).cloneNode(true);
  fixed.classList.add('cmp-fixed');
  fixed.setAttribute('aria-hidden', 'true');
  fixed.caption.remove();
  for (const row of fixed.rows) {
    row.removeAttribute('data-row');
    while (row.cells.length > 2) row.deleteCell(-1);
  }
  view.prepend(fixed);

  // The fade by Kite shows once anything has slid under it; the one on the right goes at the end (styles.css).
  const edges = () => {
    const max = scroller.scrollWidth - scroller.clientWidth;
    view.classList.toggle('scrolled', scroller.scrollLeft > 1);
    view.classList.toggle('at-end', scroller.scrollLeft >= max - 1);
  };
  scroller.addEventListener('scroll', edges, { passive: true });
  addEventListener('resize', edges);
  edges();
})();

function countUp(el) {
  const n = $('[data-count]', el);
  if (!n || reduce.matches) return;
  const to = parseFloat(n.dataset.count), dec = +(n.dataset.decimals || 0), t0 = performance.now();
  const tick = (now) => {
    const u = Math.min(1, (now - t0) / 1300), e = 1 - Math.pow(1 - u, 3);
    n.textContent = (to * e).toFixed(dec);
    if (u < 1) requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
}
// Runs `fn` whenever `el` comes into view (and stops it when it leaves).
function whenVisible(el, on, off) {
  if (!('IntersectionObserver' in window)) return on();
  new IntersectionObserver((entries) => {
    for (const e of entries) e.isIntersecting ? on() : off && off();
  }, { threshold: 0.35 }).observe(el);
}
