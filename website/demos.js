'use strict';
// Feature demos share a 760 by 480 stage and loop only while on screen.
(() => {
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const W = 760, H = 480;
  const STOP = Symbol('stop');

  // ---------- Pieces ----------
  const ICON = {
    back: '<path d="M12.5 4.5 7 10l5.5 5.5"/>',
    fwd: '<path d="M7.5 4.5 13 10l-5.5 5.5"/>',
    reload: '<path d="M15.5 10a5.5 5.5 0 1 1-1.6-3.9"/><path d="M15.5 3.8v3.4h-3.4"/>',
    dl: '<path d="M10 3.5v9m0 0L6.5 9M10 12.5 13.5 9M4.5 16.5h11"/>',
    video: '<rect x="2.5" y="4.5" width="15" height="11" rx="2.5"/><path d="M10 7.3v5m0 0-2-2m2 2 2-2"/>',
  };
  const svg = (name) => `<svg viewBox="0 0 20 20" aria-hidden="true">${ICON[name]}</svg>`;
  // Line icons for the drawn pages (24 x 24).
  const G = {
    sun: '<circle cx="12" cy="12" r="4.2"/><path d="M12 2.8v2M12 19.2v2M2.8 12h2M19.2 12h2M5.5 5.5l1.4 1.4M17.1 17.1l1.4 1.4M5.5 18.5l1.4-1.4M17.1 6.9l1.4-1.4"/>',
    moon: '<path d="M19.5 14.8A8 8 0 0 1 9.2 4.5a8 8 0 1 0 10.3 10.3z"/>',
    cloud: '<path d="M7 18.5h10.5a4 4 0 0 0 .3-8 5.5 5.5 0 0 0-10.6 1.3A3.4 3.4 0 0 0 7 18.5z"/>',
    rain: '<path d="M7 15h10.5a4 4 0 0 0 .3-8 5.5 5.5 0 0 0-10.6 1.3A3.4 3.4 0 0 0 7 15z"/><path d="M9 18l-1 2.5M13 18l-1 2.5M17 18l-1 2.5"/>',
    weather: '<circle cx="9" cy="9" r="3.2"/><path d="M9 3v1.2M3 9h1.2M4.8 4.8l.9.9M13.2 4.8l-.9.9"/><path d="M9 20h8.5a3.3 3.3 0 0 0 .3-6.6 4.6 4.6 0 0 0-8.8 1.2A2.7 2.7 0 0 0 9 20z"/>',
    bowl: '<path d="M3.5 11.5h17a8.5 8.5 0 0 1-17 0z"/><path d="M9 8c0-1.3 1.2-1.7 1.2-3M13.5 8c0-1.3 1.2-1.7 1.2-3"/>',
    pin: '<path d="M12 21s-6.5-6-6.5-11a6.5 6.5 0 0 1 13 0c0 5-6.5 11-6.5 11z"/><circle cx="12" cy="10" r="2.4"/>',
    music: '<path d="M9 18V6l10-2v12"/><circle cx="6.5" cy="18" r="2.5"/><circle cx="16.5" cy="16" r="2.5"/>',
    news: '<rect x="3.5" y="4.5" width="17" height="15" rx="2"/><path d="M7 9h10M7 12.5h10M7 16h6"/>',
    mail: '<rect x="3.5" y="5.5" width="17" height="13" rx="2"/><path d="M4 7l8 6 8-6"/>',
    play: '<path d="M7 4.5v15l12-7.5z"/>',
    doc: '<path d="M7 3h7l4 4v14H7z"/><path d="M14 3v4h4M10 12h5M10 15.5h5"/>',
    star: '<path d="M12 3.5l2.6 5.3 5.9.9-4.3 4.1 1 5.8L12 16.9l-5.2 2.7 1-5.8L3.5 9.7l5.9-.9z"/>',
    clock: '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
    key: '<circle cx="8" cy="15" r="4"/><path d="M11 12l8.5-8.5M16 7l2.5 2.5M13.5 9.5l2 2"/>',
    person: '<circle cx="12" cy="8.5" r="3.8"/><path d="M4.5 20a7.5 7.5 0 0 1 15 0"/>',
    search: '<circle cx="11" cy="11" r="6.5"/><path d="M16 16l4.5 4.5"/>',
    lock: '<rect x="5" y="11" width="14" height="10" rx="2.5"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/>',
    cookie: '<path d="M20.5 12.5A8.5 8.5 0 1 1 11.5 3.5a3 3 0 0 0 4 4 3 3 0 0 0 5 5z"/><circle cx="9" cy="10" r=".8"/><circle cx="14" cy="15" r=".8"/><circle cx="8.5" cy="15.5" r=".8"/>',
    truck: '<path d="M3 6.5h11v9H3zM14 10h4l3 3v2.5h-7"/><circle cx="7" cy="17.5" r="1.8"/><circle cx="17" cy="17.5" r="1.8"/>',
    like: '<path d="M7 11v9H4v-9zM7 11l4-7.5c1.5 0 2.5 1 2.2 2.6L12.6 10H19a2 2 0 0 1 2 2.3l-1.2 6A2 2 0 0 1 17.8 20H7"/>',
    share: '<path d="M12 15V4M8 8l4-4 4 4M5 13v6h14v-6"/>',
    pause: '<path d="M8 5v14M16 5v14"/>',
    next: '<path d="M6 5l9 7-9 7zM18 5v14"/>',
    volume: '<path d="M4 9.5h3.5L12 6v12l-4.5-3.5H4z"/><path d="M15.5 9a4 4 0 0 1 0 6M18 6.5a7.5 7.5 0 0 1 0 11"/>',
    gear: '<circle cx="12" cy="12" r="3"/><path d="M12 3v2.5M12 18.5V21M3 12h2.5M18.5 12H21M5.6 5.6l1.8 1.8M16.6 16.6l1.8 1.8M5.6 18.4l1.8-1.8M16.6 7.4l1.8-1.8"/>',
    full: '<path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5"/>',
    cc: '<rect x="3" y="6" width="18" height="12" rx="2.5"/><path d="M10.5 10.3a2 2 0 1 0 0 3.4M16.5 10.3a2 2 0 1 0 0 3.4"/>',
  };
  const g = (name) => `<svg class="g" viewBox="0 0 24 24" aria-hidden="true">${G[name]}</svg>`;
  const SHIELD = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2.8 4.8 5.6v5.6c0 4.6 3 8.5 7.2 10 4.2-1.5 7.2-5.4 7.2-10V5.6z"/></svg>';
  const POINTER = `<div class="cursor">
    <svg class="arrow" viewBox="0 0 24 24"><path d="M5 2.6v17.1l4.2-4 2.8 6.3 2.8-1.2-2.7-6.2h5.9z" fill="#000" stroke="#fff" stroke-width="1.5" stroke-linejoin="round"/></svg>
    <svg class="hand" viewBox="0 0 24 24"><path d="M9.2 3.6c0-.9.7-1.6 1.6-1.6s1.6.7 1.6 1.6v6.1h.4V8.4c0-.9.7-1.6 1.6-1.6s1.6.7 1.6 1.6v1.4h.4v-.6c0-.9.7-1.6 1.6-1.6s1.6.7 1.6 1.6v6.4c0 3.5-2.7 6.4-6.2 6.4h-1.5c-1.9 0-3.6-.9-4.7-2.5l-3-4.3c-.5-.8-.4-1.8.4-2.4.7-.5 1.8-.4 2.4.3l1.7 2z" fill="#fff" stroke="#000" stroke-width="1.2" stroke-linejoin="round"/></svg>
  </div>`;
  // A tab: its favicon is a small coloured square, with a glyph when it has one.
  const fav = (c, glyph) => `<i style="background:${c}">${glyph ? g(glyph) : ''}</i>`;
  const tab = (t) => `<span class="tab${t.on ? ' on' : ''}">${fav(t.c, t.g)}<span>${t.t}</span></span>`;

  function win({ tabs, url, right = '', view = '' }) {
    return `<div class="win">
      <div class="win-top"><span class="lights"><i></i><i></i><i></i></span><div class="tabs">${tabs.map(tab).join('')}</div><span class="plus">+</span>${g('search')}</div>
      <div class="win-bar">${svg('back')}<span class="fwd">${svg('fwd')}</span>${svg('reload')}
        <div class="url">${g("lock")}<span class="txt">${url}</span>${right}</div>
        <span class="dlbtn">${svg('dl')}<span class="ring"></span></span></div>
      <span class="load"></span>
      <div class="view">${view}</div>
    </div>`;
  }

  // ---------- Drawings, in the hero picture's night blues ----------
  const STARS = [[40, 30], [88, 16], [140, 42], [196, 22], [240, 54], [372, 26], [262, 14], [112, 66], [28, 72], [350, 70]]
    .map(([x, y], i) => `<circle cx="${x}" cy="${y}" r="${i % 3 ? 0.9 : 1.3}" fill="#dfe6ff" opacity="${i % 2 ? 0.45 : 0.8}"/>`).join('');
  // The Daily: the news page of the ad-blocking demo, and the first page the load demo opens (there
  // without ads, as Kite shows it). Its class names are neutral on purpose: ad blockers hide elements
  // called "page-ads" or "ad box", which emptied this demo for visitors with a blocker.
  const DAILY = (ads) => {
    const mostRead = [1, 2, 3, 4].map((n) => `<div class="mr"><b>${n}</b><span class="tile"></span><span class="t"><span class="ln"></span><span class="ln s"></span></span></div>`).join('');
    const spot = (k) => (ads ? `<div class="spot ${k} gone"><span>AD</span><small>Sponsored</small></div>` : '');
    return `<div class="pg-daily">
      <div class="pg-head"><span class="wordmark">The Daily</span><span class="nv"></span><span class="nv"></span><span class="nv"></span><span class="nv"></span>${g('search')}</div>
      ${spot('top')}
      <div class="pg-body">
        <div class="col"><strong class="headline">A weekend in the valley</strong>
          <div class="byline"><i class="av"></i><span class="ln xx"></span><span class="ln xx" style="opacity:.6"></span></div>
          <figure class="photo"></figure><span class="ln photo-cap"></span>
          <span class="ln"></span><span class="ln m"></span><span class="ln s"></span>
          ${spot('mid')}
          <span class="ln"></span><span class="ln m"></span><span class="ln x"></span></div>
        <div class="side">${spot('side')}
          <div class="side-h"><b></b></div>${mostRead}</div>
      </div>
      ${ads ? `<div class="consent">${g('cookie')}<div class="lns"><span class="ln m"></span><span class="ln s"></span></div><em>Settings</em><b>Accept all</b></div>` : ''}
    </div>`;
  };
  // A weather page in the manner of the Mac's Weather app: the place and the temperature large on the
  // sky, then translucent cards (the next hours, the coming days, wind and UV).
  const WEATHER = () => {
    const hours = [['Now', 'moon', '17°'], ['22', 'moon', '16°'], ['23', 'cloud', '15°'], ['00', 'cloud', '14°'], ['01', 'moon', '13°'], ['02', 'moon', '13°'], ['03', 'moon', '12°'], ['04', 'cloud', '12°']];
    const days = [['Today', 'sun', 11, 22], ['Tue', 'cloud', 12, 19], ['Wed', 'rain', 10, 16], ['Thu', 'sun', 9, 20]];
    const lo = 8, hi = 24, pc = (v) => ((v - lo) / (hi - lo) * 100).toFixed(0) + '%';
    return `<div class="wxa"><svg class="wxa-stars" viewBox="0 0 400 90" preserveAspectRatio="xMidYMid slice" aria-hidden="true">${STARS}</svg>
      <div class="wxa-head"><b>Budapest</b><strong>17°</strong><span>Mostly Clear</span><small>H:22°&#8194;L:11°</small></div>
      <div class="wxa-card wxa-hours"><p>${g('clock')}Hourly forecast</p><div>${hours.map(([h, icon, v]) => `<span><small>${h}</small>${g(icon)}<b>${v}</b></span>`).join('')}</div></div>
      <div class="wxa-row">
        <div class="wxa-card wxa-days"><p>${g('star')}4-day forecast</p>${days.map(([d, icon, l, h]) => `<div><b>${d}</b>${g(icon)}<small>${l}°</small><span class="rng"><i style="left:${pc(l)};right:calc(100% - ${pc(h)})"></i></span><b>${h}°</b></div>`).join('')}</div>
        <div class="wxa-tiles"><div class="wxa-card"><p>Wind</p><strong>9<small>km/h</small></strong><span>Gusts 14 km/h</span></div>
          <div class="wxa-card"><p>UV index</p><strong>0</strong><span>Low for the rest of the night</span></div></div>
      </div></div>`;
  };
  // ---------- A scene: the drawing, a pointer, and time ----------
  class Scene {
    constructor(stage, html) {
      stage.innerHTML = `<div class="screen">${html}${POINTER}</div>`;
      this.stage = stage;
      this.screen = stage.querySelector('.screen');
      this.cur = stage.querySelector('.cursor');
      this.home = [W * 0.74, H * 0.9];
      [this.x, this.y] = this.home;
      this.stopped = true;
      this.pending = new Set();
      this.place();
      const fit = (width) => this.screen.style.setProperty('--s', String(width / W));
      fit(stage.getBoundingClientRect().width);
      if ('ResizeObserver' in window) new ResizeObserver(([entry]) => fit(entry.contentRect.width)).observe(stage);
    }
    $(s) { return this.screen.querySelector(s); }
    $$(s) { return [...this.screen.querySelectorAll(s)]; }
    place() { this.cur.style.transform = `translate(${this.x - 4}px, ${this.y - 3}px)`; }
    /** Waits `ms`; stopping the scene ends every wait at once, so a loop never hangs. */
    wait(ms) {
      if (this.stopped) return Promise.reject(STOP);
      return new Promise((resolve, reject) => {
        const entry = { reject, t: setTimeout(() => { this.pending.delete(entry); resolve(); }, ms) };
        this.pending.add(entry);
      });
    }
    stop() {
      this.stopped = true;
      this.gen = (this.gen || 0) + 1;
      for (const e of this.pending) { clearTimeout(e.t); e.reject(STOP); }
      this.pending.clear();
    }
    /** Runs `step(u)` from 0 to 1 over `ms` (u eased), on animation frames. */
    tween(ms, step, ease = (u) => u) {
      if (this.stopped) return Promise.reject(STOP);
      const t0 = performance.now(), gen = this.gen;
      return new Promise((resolve, reject) => {
        const frame = (now) => {
          if (this.stopped || this.gen !== gen) return reject(STOP);
          const u = Math.max(0, Math.min(1, (now - t0) / ms));
          step(ease(u));
          u < 1 ? requestAnimationFrame(frame) : resolve();
        };
        requestAnimationFrame(frame);
      });
    }
    /** The middle of `el` (or a point in it), in the drawing's 760 x 480 units. */
    at(el, fx = 0.5, fy = 0.5) {
      const s = this.screen.getBoundingClientRect(), r = el.getBoundingClientRect(), k = s.width / W;
      return [(r.left - s.left + r.width * fx) / k, (r.top - s.top + r.height * fy) / k];
    }
    /** Travels there as a hand moves a mouse: a slight arc, quick in the middle, settling at the end. */
    async move(target, ms = 650, hand = false) {
      const [tx, ty] = Array.isArray(target) ? target : this.at(target);
      const x0 = this.x, y0 = this.y, dx = tx - x0, dy = ty - y0, dist = Math.hypot(dx, dy) || 1;
      const bend = Math.min(50, dist * 0.16) * (dx > 0 ? -1 : 1);
      const cx = x0 + dx / 2 - (dy / dist) * bend, cy = y0 + dy / 2 + (dx / dist) * bend;
      this.cur.classList.remove('hand');
      await this.tween(Math.max(240, ms * Math.min(1.25, 0.55 + dist / 700)), (e) => {
        const m = 1 - e;
        this.x = m * m * x0 + 2 * m * e * cx + e * e * tx;
        this.y = m * m * y0 + 2 * m * e * cy + e * e * ty;
        this.place();
      }, (u) => (u < 0.5 ? 4 * u * u * u : 1 - Math.pow(-2 * u + 2, 3) / 2));
      this.cur.classList.toggle('hand', hand);
    }
    async click(el) {
      this.cur.classList.add('press');
      el?.classList.add('down');
      await this.wait(120);
      this.cur.classList.remove('press');
      el?.classList.remove('down');
    }
    /** Types one key at a time, at a person's uneven pace. */
    async type(el, text, base = 60, caret = false, from = 0) {
      for (let i = from + 1; i <= text.length; i++) {
        el.innerHTML = esc(text.slice(0, i)) + (caret ? '<i class="caret"></i>' : '');
        await this.wait(base * (0.6 + Math.random() * 0.9));
      }
    }
    /** The load bar under the toolbar of `root` (the scene's window by default). */
    async load(ms, root = this.screen) {
      const p = root.querySelector('.load');
      p.classList.remove('run', 'done');
      p.style.setProperty('--t', ms / 1000 + 's');
      void p.offsetWidth;
      p.classList.add('run');
      await this.wait(ms);
      p.classList.replace('run', 'done');
    }
  }
  /** A step that runs alongside others and is awaited later (or never, when the scene stops). */
  const bg = (p) => { p.catch(() => {}); return p; };
  const esc = (t) => t.replace(/&/g, '&amp;').replace(/</g, '&lt;');

  // Plays `play` on a loop, forever, while the stage is on screen; `reset` draws the first frame.
  function run(scene, reset, play) {
    reset();
    if (reduce) { scene.cur.style.display = 'none'; return; }
    let token = 0;
    const start = async () => {
      const mine = ++token;
      scene.cur.classList.remove('press', 'hand');
      scene.$$('.down').forEach((el) => el.classList.remove('down'));
      scene.stopped = false;
      try {
        for (;;) {
          reset();
          scene.$$('.load').forEach((l) => l.classList.remove('run', 'done'));   // a load cut short by a restart
          [scene.x, scene.y] = scene.home;
          scene.place();
          await play();
        }
      } catch (e) {
        if (e !== STOP) console.error(e);
      }
      if (mine === token) scene.stopped = true;
    };
    if (!('IntersectionObserver' in window)) { start(); return; }
    new IntersectionObserver((entries) => {
      for (const e of entries) {
        if (!e.isIntersecting) scene.stop();
        else if (!document.hidden && scene.stopped && e.intersectionRatio >= 0.25) start();
      }
    }, { threshold: [0, 0.25] }).observe(scene.stage);
    document.addEventListener('visibilitychange', () => {
      if (document.hidden) scene.stop();
      else if (scene.stopped && scene.stage.getBoundingClientRect().top < innerHeight && scene.stage.getBoundingClientRect().bottom > 0) start();
    });
  }

  // ---------- 1. Ad blocking ----------
  (() => {
    const stage = document.getElementById('demoAds');
    if (!stage) return;
    const view = DAILY(true);
    const s = new Scene(stage, win({
      tabs: [{ t: 'The Daily', c: '#34415f', g: 'news', on: true }, { t: 'Weather', c: '#3a58a6', g: 'weather' }, { t: 'Mail', c: '#2d6596', g: 'mail' }],
      url: 'thedaily.example/world', right: `<span class="shield">${SHIELD}<span class="n">27</span></span>`, view,
    }));
    const shield = s.$('.shield'), n = s.$('.shield .n'), cookie = s.$('.consent');
    const [banner, inline, box] = ['.spot.top', '.spot.mid', '.spot.side'].map((q) => s.$(q));
    const reset = () => {
      [banner, inline, box].forEach((a) => a.classList.add('gone'));
      cookie.classList.remove('show'); shield.classList.remove('off'); n.textContent = '27';
    };
    run(s, reset, async () => {
      await s.move(shield, 750);
      await s.click(shield);
      shield.classList.add('off'); n.textContent = 'Off';
      await s.move([s.x + 60, s.y + 190], 450);
      // Without blocking the page loads again: the ads push in one by one, then the cookie pop-up.
      const loading = bg(s.load(1300));
      for (const a of [banner, box, inline]) { await s.wait(300); a.classList.remove('gone'); }
      await s.wait(350);
      cookie.classList.add('show');
      await loading;
      await s.wait(1200);
      await s.move(shield, 700);
      await s.click(shield);
      shield.classList.remove('off');
      [banner, inline, box].forEach((a) => a.classList.add('gone'));
      cookie.classList.remove('show');
      await s.tween(700, (u) => { n.textContent = String(Math.round(27 * u)); });
      await s.move(s.home, 900);
    });
  })();


  // ---------- 2. Pages ready as soon as the address is entered ----------
  (() => {
    const daily = DAILY(false),
      weather = WEATHER();
    const s = new Scene(
      document.getElementById('demoPreload'),
      win({
        tabs: [{ t: 'New Tab', on: true, c: 'transparent' }],
        url: 'Search or enter URL',
      }) + '<div class="sugg"></div>'
    );
    const view = s.$('.view'),
      url = s.$('.url'),
      text = s.$('.txt'),
      tabs = s.$('.tabs'),
      panel = s.$('.sugg');
    const empty = tabs.innerHTML;
    const reset = () => {
      view.innerHTML = '';
      text.textContent = 'Search or enter URL';
      tabs.innerHTML = empty;
      url.classList.remove('focus');
      panel.classList.remove('show');
    };
    async function open(query, title, icon, page, others) {
      const tab = s.$('.tab.on');
      url.classList.add('focus');
      text.innerHTML = '<i class="caret"></i>';
      await s.move([520, 240], 450);
      await s.type(text, query.slice(0, 2), 119, true);
      const host = query + '.example';
      const mark = fav(icon === 'news' ? '#2369b4' : '#437cca', icon);
      panel.innerHTML =
        `<div class="on">${mark}${host}<small>${title}</small></div>` +
        others.map((item) => `<div>${g('search')}${item}</div>`).join('');
      panel.classList.add('show');
      await s.type(text, query, 126, true, 2);
      await s.wait(390);
      panel.classList.remove('show');
      url.classList.remove('focus');
      text.textContent = host;
      view.innerHTML = page;
      tab.innerHTML = mark + '<span>' + title + '</span><b class="x">×</b>';
      await s.wait(1820);
    }
    run(s, reset, async () => {
      await s.move(url, 560);
      await s.click();
      await open('thedaily', 'The Daily', 'news', daily, ['theater tickets', 'the weather']);
      await s.move(s.$('.plus'), 660);
      await s.click(s.$('.plus'));
      s.$('.tab').classList.remove('on');
      tabs.insertAdjacentHTML('beforeend', empty);
      view.innerHTML = '';
      await open('weather', 'Weather', 'weather', weather, ['weather this weekend', 'weather radar']);
      await s.move(s.$('.tab.on .x'), 630);
      await s.click();
      tabs.lastElementChild.remove();
      tabs.firstElementChild.classList.add('on');
      view.innerHTML = daily;
      text.textContent = 'thedaily.example';
      await s.move(s.$('.tab .x'), 570);
      await s.click();
      reset();
      await s.move(s.home, 740);
    });
  })();

  // ---------- 3. Settings ▸ Browser engine on Automatic, then the engine each site got (vertical tabs) ----------
  (() => {
    const stage = document.getElementById('demoEngine');
    if (!stage) return;
    const SITES = [
      { t: 'Settings', url: 'kite://settings', icon: '<img src="assets/kite-logo.svg" alt="">' },
      { t: 'Popcorn', url: 'popcorn.example', icon: '<i style="background:#d81f2a">P</i>', engine: 'WebKit', memory: '186 MB' },
      { t: 'Speed Test', url: 'speedtest.example', icon: `<i style="background:#2b62d9">${g('clock')}</i>`, engine: 'Chromium', memory: '242 MB' },
    ];
    const MODES = [
      ['WebKit', 'Apple’s engine, as in Safari. Uses the least battery and memory.'],
      ['Automatic', 'Chromium for most sites, WebKit for protected streaming.'],
      ['Chromium', 'Chromium for every site, except the ones you choose.'],
    ];
    const settings = `<div class="eng-set"><h4>Browser engine</h4><div class="eng-group">
        ${MODES.map(([t, d]) => `<div class="eng-mode"><span>${t}<small>${d}</small></span><i></i></div>`).join('')}
        <div class="eng-now"><span></span><b>Relaunch Kite</b></div></div></div>`;

    // A streaming site: a film up front, then a row of posters.
    const poster = (sky, art, title, ink = '#fff') => `<svg viewBox="0 0 96 132" aria-hidden="true"><rect width="96" height="132" fill="${sky}"/>${art}<text x="48" y="121" text-anchor="middle" fill="${ink}">${title}</text></svg>`;
    const posters = [
      poster('#123a5c', '<circle cx="60" cy="40" r="17" fill="#f6e3b4"/><path d="M0 74q12-7 24 0t24 0 24 0 24 0v58H0z" fill="#1c6a8c"/><path d="M0 90q12-7 24 0t24 0 24 0 24 0v42H0z" fill="#0e4663"/><path d="M34 72h30l-6 10H40zM48 44v26M48 46l15 20H48z" fill="#f2f0ea" stroke="#f2f0ea"/>', 'Tide'),
      poster('#e88a3c', '<circle cx="34" cy="42" r="15" fill="#fff0c9"/><path d="M0 84q30-26 58-6t38-4v58H0z" fill="#b9502a"/><path d="M0 102q34-18 96 2v28H0z" fill="#7a2f22"/>', 'Dune Road'),
      poster('#2a1c4e', '<path d="M8 132V66h16v66M28 132V44h18v88M50 132V58h14v74M68 132V34h20v98" fill="#5d43a8"/><path d="M33 54h3M40 54h3M33 66h3M40 78h3M73 44h3M80 56h3M73 68h3M55 68h3M13 76h3" stroke="#ffd978" stroke-width="4"/><path d="M0 102h96v30H0z" fill="#170f30"/>', 'Neon 9'),
      poster('#153b2e', '<path d="M20 92l16-44 16 44zM44 96l18-56 18 56zM2 98l14-36 14 36z" fill="#2f7a58"/><path d="M0 92h96v40H0z" fill="#0c241c"/><circle cx="74" cy="26" r="8" fill="#d8f0df"/>', 'Pines'),
      poster('#d9d4c7', '<path d="M48 22c14 12 16 32 10 52H38c-6-20-4-40 10-52z" fill="#c8362f"/><circle cx="48" cy="48" r="7" fill="#22304a"/><path d="M38 66l-11 16 13-5zM58 66l11 16-13-5zM42 78h12l-6 18z" fill="#22304a"/>', 'Liftoff', '#22304a'),
    ].join('');
    const stream = `<div class="eng-pop"><div class="pop-top"><b>popcorn</b><span>Home</span><span>Series</span><span>Films</span>${g('search')}<i></i></div>
        <div class="pop-hero"><strong>The Valley</strong><div><b>${g('play')}Play</b><span>More info</span></div></div>
        <p>Trending now</p><div class="pop-row">${posters}</div></div>`;

    // A benchmark: a dial that runs up to its score.
    const TOP = 40, A0 = -210, SPAN = 240;
    const point = (value, r) => {
      const a = (A0 + SPAN * value / 50) * Math.PI / 180;
      return [180 + r * Math.cos(a), 170 + r * Math.sin(a)].map((v) => v.toFixed(1)).join(' ');
    };
    const ticks = Array.from({ length: 26 }, (_, i) => `<path d="M${point(i * 2, 126)}L${point(i * 2, i % 5 ? 118 : 110)}" stroke="${i % 5 ? '#6f8fdb' : '#dbe6ff'}" stroke-width="${i % 5 ? 2 : 3}"/>`).join('');
    const digits = [0, 10, 20, 30, 40, 50].map((v) => { const [x, y] = point(v, 91).split(' '); return `<text class="tick" x="${x}" y="${+y + 5}">${v}</text>`; }).join('');
    const arc = `M${point(0, 142)}A142 142 0 1 1 ${point(50, 142)}`;
    const bench = `<div class="eng-bench"><h4>Speed Test</h4><svg viewBox="0 0 360 262" aria-hidden="true">
        <path d="${arc}" fill="none" stroke="#1d3f94" stroke-width="12" stroke-linecap="round"/>
        <path class="run" d="${arc}" pathLength="50" stroke-dasharray="0 100" fill="none" stroke="#7fe0b0" stroke-width="12" stroke-linecap="round"/>
        ${ticks}${digits}<g class="needle"><path d="M180 164.5L250 170 180 175.5z" fill="#fff"/></g><circle cx="180" cy="170" r="11" fill="#fff"/>
        <text class="score" x="180" y="240"></text></svg></div>`;

    const s = new Scene(stage, `<div class="win ts-win eng-win">
      <div class="ts-side">
        <div class="ts-tools"><span class="lights"><i></i><i></i><i></i></span><span class="tsb">${g('search')}</span>${svg('back')}${svg('fwd')}</div>
        <div class="ts-address"><span></span>${svg('reload')}</div>
        <div class="ts-space">${g('person')}Personal</div>
        <div class="ts-tab eng-new"><em>+</em>New Tab</div>
        ${SITES.map((site) => `<div class="ts-tab eng-tab">${site.icon}${site.t}</div>`).join('')}
      </div>
      <div class="ts-page"></div>
    </div><div class="eng-card"><b></b><span class="h"></span><span class="m"></span><span class="e"></span></div>`);
    const frame = s.$('.win'), page = s.$('.ts-page'), url = s.$('.ts-address span'), card = s.$('.eng-card'), tabs = s.$$('.eng-tab');
    const dial = (value) => {
      s.$('.needle').setAttribute('transform', `rotate(${A0 + SPAN * value / 50} 180 170)`);
      s.$('.run').setAttribute('stroke-dasharray', value + ' 100');
      s.$('.score').textContent = value.toFixed(1);
    };
    const front = (i) => {
      tabs.forEach((tab, n) => tab.classList.toggle('on', n === i));
      url.textContent = SITES[i].url;
      page.innerHTML = [settings, stream, bench][i];
      if (i === 2) dial(0);
    };
    const choose = (mode, running) => {
      s.$$('.eng-mode').forEach((row, i) => row.classList.toggle('on', i === mode));
      s.$('.eng-now span').textContent = 'Kite is using ' + MODES[running][0];
      s.$('.eng-now b').classList.toggle('ready', mode !== running);
    };
    const showCard = (i) => {
      const site = SITES[i], lines = [site.t, site.url, 'Memory usage: ' + site.memory, site.engine];
      [...card.children].forEach((line, n) => { line.textContent = lines[n]; });
      card.style.top = s.at(tabs[i], 0, 0)[1] + 'px';
      card.classList.add('show');
    };
    const reset = () => {
      card.classList.remove('show');
      frame.classList.remove('relaunch');
      front(0);
      choose(0, 0);
      if (reduce) { front(2); dial(TOP); showCard(2); }
    };
    async function visit(i) {
      await s.move(tabs[i], 620);
      await s.click(tabs[i]);
      front(i);
      const run = i === 2 ? bg(s.tween(1700, (u) => dial(TOP * u), (u) => 1 - Math.pow(1 - u, 3))) : null;
      await s.wait(560);
      showCard(i);
      await run;
      await s.wait(i === 2 ? 900 : 2000);
      card.classList.remove('show');
      await s.move([s.x - 6, s.y + 150], 420);
      await s.wait(1300);
    }
    run(s, reset, async () => {
      const row = s.$$('.eng-mode')[1];
      await s.move(row, 760);
      await s.click(row);
      choose(1, 0);
      await s.wait(520);
      const button = s.$('.eng-now b');
      await s.move(button, 560);
      await s.click(button);
      frame.classList.add('relaunch');
      await s.wait(400);
      choose(1, 1);
      frame.classList.remove('relaunch');
      await s.wait(900);
      await visit(1);
      await visit(2);
      await s.move(s.home, 700);
    });
  })();

  // ---------- 4. Tab search in Kite's vertical layout ----------
  (() => {
    const stage = document.getElementById('demoTabSearch');
    if (!stage) return;
    const tabs = [
      ['New Tab', '', '', ''],
      ['Inbox', 'mail.example', 'mail', '#3479de'],
      ['Evening playlist', 'music.example', 'music', '#c65278'],
      ['Train tickets', 'rail.example', 'pin', '#167c78'],
      ['Urban S2 scooter', 'volt.example', 'V', '#dc1825'],
      ['City guide', 'atlas.example', 'doc', '#7662cc'],
      ['Shopping list', 'notes.example', 'star', '#3479de'],
      ['Lund armchair', 'form.example', 'F', '#1252a2'],
    ];
    const scooterTab = 4, chairTab = 7;
    const icon = ([, , glyph, color]) => {
      if (!glyph) return '<img src="assets/kite-logo.svg" alt="">';
      return glyph.length === 1 ? `<i style="background:${color}">${glyph}</i>` : fav(color, glyph);
    };
    const sidebar = tabs.map((tab, i) => {
      const group = i === 3 ? '<b class="trip">Travel</b>' : i === 6 ? '<b class="food">Home</b>' : '';
      return group + `<div class="ts-tab">${icon(tab)}${tab[0]}</div>`;
    }).join('');
    const s = new Scene(stage, `<div class="win ts-win">
      <div class="ts-side">
        <div class="ts-tools"><span class="lights"><i></i><i></i><i></i></span>
          <span class="tsb">${g('search')}</span>${svg('back')}${svg('fwd')}</div>
        <div class="ts-address"><span></span>${svg('reload')}</div>
        <div class="ts-space">${g('person')}Personal</div>
        ${sidebar}
      </div>
      <div class="ts-page"></div>
      <div class="tsr"><div class="tsr-field">${g('search')}<span></span></div>
        <div class="tsr-title">Open Tabs</div><div class="tsr-list"></div></div>
    </div>`);
    const panel = s.$('.tsr'), field = s.$('.tsr-field span'), list = s.$('.tsr-list');
    const page = s.$('.ts-page'), buttons = s.$$('.ts-tab');
    const chair = `<svg viewBox="0 0 300 300" aria-hidden="true">
      <ellipse cx="149" cy="254" rx="112" ry="12" fill="#dedbda"/>
      <path d="M66 207l-5 41h9l12-40M220 206l6 40h8l2-44M118 211l-3 50h10l10-53M191 207l1 44h9l5-44" fill="#643b2c"/>
      <path fill="#9d1723" d="M36 72Q33 41 59 38L164 29Q193 26 197 51L225 177 62 192Z"/>
      <path fill="#d32934" d="M57 71Q51 49 75 45L174 34Q191 33 195 56L211 156 82 179Z"/>
      <path fill="#f34147" d="M57 67Q53 47 76 43L167 32Q191 28 193 50L203 126Q206 148 185 151L93 163Q72 167 69 143Z"/>
      <path fill="#b01b28" d="M34 140L231 126 262 187Q265 213 251 218L120 239Q111 240 102 236L45 212Q32 208 32 192Z"/>
      <path fill="#d32a34" d="M113 195L259 178V205Q259 215 247 218L116 238Z"/>
      <path fill="#ed3640" d="M70 154L199 140 244 164 112 192Z"/>
      <path fill="#fa4b50" d="M71 154Q71 145 87 143L194 130 243 154Q251 161 239 164L120 183Q106 185 97 177Z"/>
      <path fill="#db232e" d="M110 184L242 163V187L112 207Z"/>
      <path fill="#ad1723" d="M178 125Q179 103 199 102L254 118Q266 121 266 134L263 198Q262 213 250 215L235 217 230 138Z"/>
      <path fill="#f13c46" d="M181 116Q184 100 203 103L255 117Q268 120 265 134L261 189Q259 202 247 203L238 204 232 139Z"/>
      <path fill="#fc5760" d="M182 115Q185 97 206 103L255 117Q267 122 264 130L235 136Z"/>
      <path fill="#b51d2a" d="M26 137Q25 123 40 122L99 143Q112 147 111 164L112 225Q111 243 94 235L40 213Q29 209 29 195Z"/>
      <path fill="#ee3641" d="M29 135Q27 119 43 118L65 117 120 138Q130 141 130 153L132 220Q132 234 119 236L107 237Q95 237 95 224L93 165Q94 154 84 150Z"/>
      <path fill="#ff5960" d="M28 133Q28 119 45 117L65 116 120 136Q133 141 130 154L96 159Q94 152 85 150Z"/>
    </svg>`;
    const scooter = `<svg viewBox="0 0 300 300" aria-hidden="true">
      <ellipse cx="153" cy="263" rx="135" ry="6" fill="#dedfe3"/>
      ${[49, 248].map(x => `<g transform="translate(${x},234)">
        <circle r="30" fill="#191a1d"/><circle r="22" fill="#383b40" stroke="#101115" stroke-width="3"/>
        <circle r="15" fill="#17181a" stroke="#76787a" stroke-width="2"/><circle r="6" fill="#979ba1"/></g>`).join('')}
      <g fill="none" stroke-linecap="round">
        <path d="M21 215A34 34 0 0 1 80 222M218 217A34 34 0 0 1 266 205" stroke="#25282d" stroke-width="8"/>
        <path d="M49 234L92 238H194L234 187" stroke="#17191e" stroke-width="14"/>
        <path d="M215 44C192 68 239 129 222 183" stroke="#34343a" stroke-width="2"/>
        <path d="M248 234L233 176 199 37" stroke="#202225" stroke-width="12"/>
        <path d="M233 182L202 45" stroke="#55595d" stroke-width="3"/>
        <path d="M178 36L225 32M186 39l7 10" stroke="#16181d" stroke-width="9"/>
        <path d="M181 38C221 41 185 87 219 113" stroke="#282a30" stroke-width="2"/>
        <path d="M227 146L231 162M239 201L246 225" stroke="#15171b" stroke-width="17"/>
        <path d="M229 155L230 158" stroke="#fa4341" stroke-width="18" stroke-linecap="butt"/>
        <path d="M86 231H190" stroke="#63656a" stroke-width="6"/>
        <path d="M88 239H181M22 215L26 210" stroke="#f44043" stroke-width="3"/>
      </g>
    </svg>`;
    const product = (bike) => `<div class="ts-store${bike ? ' tech' : ''}">
      <div class="store-nav"><b>${bike ? 'Volt' : 'Form'}</b><span>${g('search')}Search</span>${g('person')}</div>
      <div class="store-path">${bike ? 'Mobility / Electric scooters' : 'Furniture / Armchairs'}</div>
      <div class="store-item"><div class="store-picture">${bike ? scooter : chair}</div>
        <div><strong>${bike ? 'Urban S2' : 'Lund'}</strong>
          <p>${bike ? 'Electric scooter' : 'Armchair, red'}</p>
          <b>${bike ? '€399' : '€179'}</b>
          <small>${bike ? '30 km range' : 'Oak legs'}</small>
          <span>Add to cart</span></div>
      </div>
    </div>`;
    const front = (i) => {
      buttons.forEach((b, n) => b.classList.toggle('on', i === n));
      s.$('.ts-address span').textContent = tabs[i][1] || 'Search or enter URL';
      page.innerHTML = i === 0 ? '' : `<div class="target">${product(i === scooterTab)}</div>`;
    };
    const results = (ids) => {
      list.innerHTML = ids.map(i => `<div class="ts-result">${icon(tabs[i])}
        <span>${tabs[i][0]}<small>${tabs[i][1]}</small></span>×</div>`).join('');
    };
    const reset = () => {
      front(0);
      panel.classList.toggle('show', reduce);
      if (reduce) { field.textContent = 'red furniture'; results([chairTab]); }
    };
    const find = async (query, pick) => {
      await s.move(s.$('.tsb'), 640);
      await s.click(s.$('.tsb'));
      field.innerHTML = '<i class="caret"></i>';
      const open = tabs.map((_, i) => i).filter(i => i && !buttons[i].classList.contains('on'));
      results(open);
      panel.classList.add('show');
      await s.move([470, 302], 420);
      await s.type(field, query, 88, true);
      await s.wait(220);
      // Keep the matching tab in view as the rest of the list folds away.
      const match = list.children[open.indexOf(pick)];
      const timing = { duration: 360, easing: 'cubic-bezier(.42,0,.24,1)' };
      const fold = list.animate({ height: [list.offsetHeight + 'px', match.offsetHeight + 'px'] }, timing);
      match.animate({ transform: ['none', 'translateY(-' + match.offsetHeight * open.indexOf(pick) + 'px)'] }, timing);
      for (const row of list.children) {
        if (row !== match) row.animate({ opacity: [1, 0] }, { duration: 160, fill: 'forwards' });
      }
      await fold.finished;
      if (!panel.classList.contains('show') || !list.contains(match)) throw STOP;
      list.replaceChildren(match);
      await s.wait(600);
      await s.move(list.firstElementChild, 520);
      await s.click(list.firstElementChild);
      panel.classList.remove('show');
      front(pick);
      await s.move([530, 380], 600);
      await s.wait(1450);
    };
    run(s, reset, async () => {
      await find('red furniture', chairTab);
      await find('electric scooter', scooterTab);
      await s.move(buttons[0], 680);
      await s.click(buttons[0]);
      front(0);
      await s.move(s.home, 690);
    });
  })();


  // ---------- 5. Claude Code checks signup validation ----------
  (() => {
    const s = new Scene(
      document.getElementById('demoAgent'),
      `<div class="terminal">
        <div class="term-top"><span class="lights"><i></i><i></i><i></i></span>Claude Code</div>
        <div class="term-log"></div><div class="term-input"></div><div class="term-help">? for shortcuts</div>
      </div>`
    );
    s.cur.style.display = 'none';
    const log = s.$('.term-log'),
      input = s.$('.term-input'),
      help = s.$('.term-help');
    const ask = 'Test email validation on localhost:3000/signup in Kite.';
    const caret = '<i class="caret"></i>';
    function line(cls, html) {
      const el = document.createElement('div');
      el.className = cls;
      el.innerHTML = html;
      log.append(el);
      log.scrollTop = log.scrollHeight;
      return el;
    }
    function reset() {
      log.innerHTML =
        '<div class="term-banner"><b>✻</b> <strong>Claude Code</strong> <span>v2.1.353</span></div><div class="term-dir">~/projects/dashboard</div>';
      input.innerHTML = caret;
      help.textContent = '? for shortcuts';
      if (reduce) {
        line('prompt', ask);
        line('answer', 'The form rejected “alex@” and enabled Sign up after the correction.');
      }
    }
    async function tool(name, args, output) {
      const row = line('tool', '<strong>kite - ' + name + '</strong><span> (' + args + ')</span>');
      await s.wait(620);
      row.classList.add('ok');
      line('out', output);
      await s.wait(540);
    }
    run(s, reset, async () => {
      await s.type(input, ask, 51, true);
      await s.wait(480);
      line('prompt', ask);
      input.innerHTML = caret;
      help.textContent = 'esc to interrupt';
      const think = line('think', '✻ Thinking…');
      await s.wait(760);
      think.remove();
      await tool('navigate', 'url: "http://localhost:3000/signup"', 'Sign up · localhost:3000');
      await tool('fill_form', 'Email: "alex@"', 'Filled 1 field');
      await tool('snapshot', 'tab: 1', '“Enter a valid email address” · Sign up [disabled]');
      await tool('fill_form', 'Email: "alex@example.com"', 'Filled 1 field');
      await tool('snapshot', 'tab: 1', 'No validation errors · Sign up [enabled]');
      line('answer', 'The error cleared. Sign up is enabled. I didn’t submit the form.');
      help.textContent = '? for shortcuts';
      await s.wait(3050);
      await s.type(input, '/clear', 100, true);
      await s.wait(260);
    });
  })();

  // ---------- 6. Download video ----------
  (() => {
    const film = `<svg class="film" viewBox="0 0 720 232" preserveAspectRatio="xMidYMid slice">
        <defs><linearGradient id="dusk" x2="0" y2="1"><stop stop-color="#142b68"/><stop offset=".6" stop-color="#738fda"/><stop offset="1" stop-color="#f6afbf"/></linearGradient></defs>
        <rect width="720" height="232" fill="url(#dusk)"/>
        ${Array.from({ length: 69 }, (_, i) => `<circle cx="${(i * 379) % 720}" cy="${(i * 73) % 123}" r="${i % 4 ? 0.65 : 1.1}" fill="#f3f5ff" opacity=".8"/>`).join('')}
        <circle cx="489" cy="79" r="31" fill="#faf8ff"/>
        <path d="M0 160L87 77 176 132 253 98 296 143 363 101 433 137 533 98 610 133 720 60V232H0Z" fill="#526cac"/>
        <path d="M0 181L87 77 122 120 93 98 69 143 62 130Z M217 125L253 98 277 134 251 114 242 120 237 116Z M333 121L363 101 388 122 367 115 358 120 356 111Z" fill="#d2dcff"/>
        <g class="ridge"><path d="M-50 178L44 124 120 145 171 115 232 135 349 180 439 140 511 163 634 99 704 137 785 126V240H-50Z" fill="#324b8a"/></g>
        <g class="near"><path d="M-30 114Q92 120 249 191T532 182T835 105V245H-30Z" fill="#182e57"/>
          ${Array.from({ length: 120 }, (_, i) => {
            const x = i * 7 - 20,
              y = 137 + Math.sin(x / 250) * 78,
              h = 9 + ((i * 29) % 25);
            return `<path d="M${x} ${y - h}l-9 ${h}h18Z" fill="#182e57"/>`;
          }).join('')}</g>
      </svg>`;
    const player = `<div class="vpage"><div class="tube-head"><b><i>${g('play')}</i>Stream</b><span>Search ${g('search')}</span><i class="avatar"></i></div>
        <div class="player">${film}<span class="shade"></span><span class="bar"><span class="buf"></span><i></i></span>
          <div class="ctrl">${g('pause')}${g('next')}${g('volume')}<span class="time">1:32 / 4:12</span><span class="sp"></span>${g('cc')}${g('gear')}${g('full')}</div></div>
        <strong>Nightfall in the Alps</strong>
        <div class="chan"><i class="avatar"></i>Skyline Films<span class="sub">Subscribe</span><span class="acts"><span>${g('like')}18K</span><span>${g('share')}Share</span></span></div></div>`;
    const row = (label, value, cls = '') =>
      `<div class="choice ${cls}"><span>${label}</span><b><span>${value}</span><i>⌃<br>⌄</i></b></div>`;
    const s = new Scene(
      document.getElementById('demoVideo'),
      win({
        tabs: [{ t: 'Nightfall in the Alps', c: '#f02038', g: 'play', on: true }],
        url: 'stream.example/watch',
        right: `<span class="vdl">${svg('video')}</span>`,
        view: player,
      }) +
        `<div class="vidglass"><img src="assets/browsers/kite.webp" alt=""><h4>Download video</h4>
          ${row('Video', 'Nightfall in the Alps')}${row('Contents', 'Video and sound', 'contents')}
          ${row('Quality', 'Highest available (2160p)', 'quality')}${row('Format', 'Automatic', 'format')}
          <div class="estimate">Estimated size<span></span></div>
          <div class="vid-actions"><span>Cancel</span><span class="save">Download</span></div>
          <div class="options"></div></div>
        <div class="dlpop"><p>Downloads</p><div class="dlrow">${g('play')}<div class="dlinfo"><b>Nightfall in the Alps.mp4</b>
        <span class="pbar"><i></i></span><small class="dlst"></small></div></div></div>`
    );
    const dialog = s.$('.vidglass'),
      menu = s.$('.options'),
      status = s.$('.estimate span'),
      pop = s.$('.dlpop'),
      dl = s.$('.dlbtn');
    const quality = s.$('.quality b span'),
      contents = s.$('.contents b span'),
      format = s.$('.format b span');
    const reset = () => {
      dialog.classList.toggle('open', reduce);
      pop.classList.remove('open');
      menu.classList.remove('show');
      s.$('.dlrow').classList.remove('done');
      dl.style.setProperty('--p', 0);
      s.$('.pbar i').style.width = '0';
      s.$('.dlst').textContent = '';
      quality.textContent = 'Highest available (2160p)';
      contents.textContent = 'Video and sound';
      format.textContent = 'Automatic';
      status.textContent = '1.6 GB';
    };
    async function choose(field, options, index) {
      const target = field.parentElement;
      await s.move(target, 500);
      await s.click(target);
      menu.innerHTML = options.map((x) => `<span>${x === field.textContent ? '✓' : '　'}  ${x}</span>`).join('');
      menu.style.top = target.parentElement.offsetTop + 'px';
      menu.classList.add('show');
      await s.wait(350);
      const item = menu.children[index];
      await s.move(item, 420);
      item.classList.add('sel');
      await s.click(item);
      menu.classList.remove('show');
      field.textContent = options[index];
    }
    const modes = ['Video and sound', 'Video only', 'Sound only'];
    let elapsed = 92,
      ticking = false;
    const ticker = async () => {
      while (!s.stopped) {
        const begin = elapsed;
        await s.tween(1000, (u) => {
          elapsed = begin + u;
          const t = elapsed % 252;
          s.$('.player .bar i').style.width = (t / 252) * 100 + '%';
          s.$('.time').textContent = Math.floor(t / 60) + ':' + String(Math.floor(t % 60)).padStart(2, '0') + ' / 4:12';
        });
      }
    };
    run(s, reset, async () => {
      if (!ticking) {
        ticking = true;
        bg(
          ticker().finally(() => {
            ticking = false;
          })
        );
      }
      await s.move(s.$('.vdl'), 800);
      await s.click(s.$('.vdl'));
      dialog.classList.add('open');
      await s.wait(650);
      await choose(contents, modes, 2);
      quality.textContent = 'Highest available (160 kb/s)';
      status.textContent = '5 MB';
      await s.wait(860);
      await choose(contents, modes, 0);
      quality.textContent = 'Highest available (2160p)';
      status.textContent = '1.6 GB';
      await choose(quality, ['Highest available (2160p)', '1080p', '720p'], 1);
      status.textContent = '412 MB';
      await s.wait(520);
      await s.move(s.$('.save'), 490);
      await s.click(s.$('.save'));
      dialog.classList.remove('open');
      await s.wait(360);
      pop.classList.add('open');
      await s.tween(2100, (u) => {
        dl.style.setProperty('--p', u);
        s.$('.pbar i').style.width = u * 100 + '%';
        s.$('.dlst').textContent = Math.round(412 * u) + ' MB of 412 MB';
      });
      s.$('.dlrow').classList.add('done');
      s.$('.dlst').textContent = '412 MB · Saved to Downloads';
      await s.wait(1500);
      pop.classList.remove('open');
      await s.move(s.home, 660);
    });
  })();

  // ---------- 7. Import from another browser ----------
  (() => {
    const s = new Scene(
      document.getElementById('demoImport'),
      `<div class="win setup">
        <div class="landscape"></div><svg class="sky" aria-hidden="true"><path class="string"/><g class="flow"><path class="halo"/><path class="core"/></g></svg>
        <div class="origin" aria-hidden="true"></div>
        <div class="import-flight" aria-hidden="true">
          <svg class="kite" viewBox="132.5 161.8 779 779" overflow="visible">
            <path class="tail" fill="url(#kg1)"/><use href="#kiteBody"/>
          </svg>
        </div>
        <div class="setup-deck"><span class="lights"><i></i><i></i><i></i></span>
        <div class="setup-step"></div><div class="setup-actions"><span class="cancel"></span><b></b></div></div></div>`
    );
    const $ = (q) => s.$(q),
      win = $('.setup'),
      area = $('.setup-step'),
      go = $('.setup-actions b'),
      cancel = $('.cancel'),
      source = $('.origin');
    const logo = '<img src="assets/browsers/logos/chrome.webp" alt="">';
    source.innerHTML = logo;
    let phase = 'pick';
    const sky = (() => {
      const CENTER = [522, 551.3],
        BRIDLE = [522, 378],
        UNIT = 779;
      const kite = $('.import-flight .kite'),
        tail = $('.tail'),
        string = $('.sky .string'),
        flow = $('.sky .flow');
      const flowLines = [...flow.querySelectorAll('path')];
      let running = false,
        began = 0,
        lastT = 0;
      let stringSince = -1,
        stringLength = 0,
        lift = 0,
        bump = 0,
        level = 0,
        shift = 0;
      let box = null;
      function measure() {
        // The browser's own layout box: its entrance transform must not move the line's end.

        const f = $('.import-flight'),
          o = $('.origin');
        box = {
          cx: f.offsetLeft,
          cy: f.offsetTop,
          k: f.offsetWidth / UNIT,
          ox: o.offsetLeft + o.offsetWidth / 2,
          oy: o.offsetTop + o.offsetHeight / 2,
        };
        string.ownerSVGElement.setAttribute('viewBox', '0 0 760 480');
      }
      function stringWanted() {
        return win.classList.contains('has-source');
      }
      function frame(now) {
        if (!running) return;
        if (s.stopped || document.hidden) {
          running = false;
          return;
        }
        const t = (now - began) / 1000,
          dt = Math.min(0.05, Math.max(0, t - lastT));
        lastT = t;
        // Hover: a slow drift up and back, a little lean; it starts from rest. While data
        // streams up the line the kite rises a touch; when everything has arrived it bobs once.
        const ease = Math.min(1, t / 1.6),
          sway = (1 - Math.cos((2 * Math.PI * t) / 7)) / 2;
        lift += (level * 0.6 - lift) * (1 - Math.exp(-dt * 1.5));
        bump *= Math.exp(-dt * 1.8);
        const x = -3 * sway,
          y = -7 * sway - 6 * lift - 8 * bump * Math.cos(t * 2.4) ** 2,
          rot = -2.5 * sway - 1.5 * lift - 2 * bump;
        kite.style.transform = 'translate(' + f2(x) + 'px,' + f2(y) + 'px) rotate(' + f2(rot) + 'deg)';
        drawKiteTail(tail, t, ease * (1 + 0.5 * lift + 0.8 * bump));
        drawString(t, dt, x, y, rot);
        requestAnimationFrame(frame);
      }

      // The string: from the browser up to the kite's bridle, sagging a little and swaying.
      function drawString(t, dt, x, y, rot) {
        if (!stringWanted()) {
          if (stringSince >= 0) {
            stringSince = -1;
            string.removeAttribute('d');
            for (const line of flowLines) line.removeAttribute('d');
            level = 0;
          }
          return;
        }
        if (!box) measure();
        if (stringSince < 0) stringSince = t;
        const r = (rot * Math.PI) / 180,
          bx = (BRIDLE[0] - CENTER[0]) * box.k,
          by = (BRIDLE[1] - CENTER[1]) * box.k;
        const top = [box.cx + x + bx * Math.cos(r) - by * Math.sin(r), box.cy + y + bx * Math.sin(r) + by * Math.cos(r)];
        const bottom = [box.ox, box.oy];
        const dx = top[0] - bottom[0],
          dy = top[1] - bottom[1],
          len = Math.hypot(dx, dy) || 1;
        // The normal on the downwind, lower side; the sag breathes and a ripple runs up the line.
        const nx = dy / len,
          ny = -dx / len;
        const sag = len * (0.07 + 0.012 * Math.sin(t * 0.8)),
          ripple = len * 0.012;
        const c1 = [
          bottom[0] + dx * 0.33 + nx * (sag + ripple * Math.sin(t * 1.7)),
          bottom[1] + dy * 0.33 + ny * (sag + ripple * Math.sin(t * 1.7)),
        ];
        const c2 = [
          bottom[0] + dx * 0.7 + nx * (sag * 0.7 + ripple * Math.sin(t * 1.7 - 1.3)),
          bottom[1] + dy * 0.7 + ny * (sag * 0.7 + ripple * Math.sin(t * 1.7 - 1.3)),
        ];
        const d =
          'M' +
          f2(bottom[0]) +
          ' ' +
          f2(bottom[1]) +
          'C' +
          f2(c1[0]) +
          ' ' +
          f2(c1[1]) +
          ' ' +
          f2(c2[0]) +
          ' ' +
          f2(c2[1]) +
          ' ' +
          f2(top[0]) +
          ' ' +
          f2(top[1]);
        string.setAttribute('d', d);
        // Paying out: the line runs up from the browser to the kite.
        const shown = Math.min(1, (t - stringSince - 0.15) / 0.9);
        const p = shown <= 0 ? 0 : 1 - Math.pow(1 - shown, 3);
        if (p < 1) {
          stringLength = string.getTotalLength();
          string.style.strokeDasharray = stringLength + ' ' + stringLength;
          string.style.strokeDashoffset = f2(stringLength * (1 - p));
        } else if (string.style.strokeDasharray) string.style.strokeDasharray = string.style.strokeDashoffset = '';
        // While importing, a steady stream of light runs up the line to the kite: one dashed
        // stroke on the same curve, moved along by its dash offset (no per-dot work).
        const want = phase === 'running' && p >= 1 ? 1 : 0;
        level += (want - level) * (1 - Math.exp(-dt * (want ? 3 : 2)));
        if (level < 0.01 && !want) {
          if (flowLines[0].hasAttribute('d')) for (const line of flowLines) line.removeAttribute('d');
          return;
        }
        shift = (shift + dt * 120) % 1000;
        const offset = f2(-(shift % 48));
        for (const line of flowLines) {
          line.setAttribute('d', d);
          line.style.strokeDashoffset = offset;
        }
        flow.style.opacity = f2(level);
      }

      function still() {
        kite.style.transform = '';
        drawKiteTail(tail, 0, 0);
        if (stringWanted()) {
          measure();
          drawString(0, 0, 0, 0, 0);
          string.style.strokeDasharray = string.style.strokeDashoffset = '';
        } else string.removeAttribute('d');
      }

      function run() {
        if (s.stopped || running || document.hidden) return;
        if (reduce) return still();
        running = true;
        requestAnimationFrame((now) => {
          if (!began) began = now;
          else began = now - lastT * 1000;
          frame(now);
        });
      }
      drawKiteTail(tail, 0, 0);
      return {
        start: run,
        // Something changed on the import step: draw it now, even without the loop.
        refresh: () => {
          box = null;
          if (!running) still();
        },
        arrived: () => {
          bump = 1;
        },
      };
    })();

    const types = ['Bookmarks', 'History', 'Passwords', 'Signed-in accounts'];
    const actions = (primary, secondary) => {
      go.textContent = primary;
      cancel.textContent = secondary;
    };
    function reset(opacity = 1) {
      phase = 'pick';
      area.style.opacity = opacity;
      win.classList.remove('has-source');
      source.classList.remove('working', 'done');
      area.innerHTML = `<h4>Bring your browser with you.</h4><div class="source-row">${logo}<span>Chrome<small>Your current browser</small></span><i></i></div><p>Import from another browser</p><p>Import a file instead</p>`;
      actions('Continue', 'Cancel');
      go.classList.add('inactive');
      sky.refresh();
      if (reduce) {
        win.classList.add('has-source');
        source.classList.add('done');
        summary();
        sky.refresh();
      }
    }
    function summary() {
      area.innerHTML = `<h4>Your import is complete.</h4>${types.map((t) => `<div class="result">${t}<b>✓</b></div>`).join('')}`;
      actions('Done', 'Import another browser');
      go.classList.remove('inactive');
    }
    async function proceed() {
      await s.move(go, 600);
      await s.click(go);
    }
    run(s, reset, async () => {
      sky.start();
      await s.move($('.source-row'), 715);
      await s.click($('.source-row'));
      $('.source-row').classList.add('picked');
      go.classList.remove('inactive');
      win.classList.add('has-source');
      sky.refresh();
      await s.wait(820);
      await proceed();
      area.innerHTML = `<h4>Import from Chrome.</h4>${types.map((t) => `<div class="type"><b>✓</b>${t}</div>`).join('')}`;
      actions('Import', 'Cancel');
      await s.move([271, 328], 540);
      await s.wait(580);
      await proceed();
      phase = 'running';
      source.classList.add('working');
      go.classList.add('inactive');
      actions('Importing…', 'Stop');
      area.innerHTML = `<h4>Importing from Chrome.</h4><div class="meter"><i></i></div>${types.map((t) => `<div class="result">${t}<b></b></div>`).join('')}`;
      await s.move([349, 394], 485);
      const meter = $('.meter i');
      for (const [i, label] of s.$$('.result b').entries()) {
        label.textContent = 'Reading';
        await s.tween([850, 1240, 670, 780][i], (u) => (meter.style.transform = 'scaleX(' + (i + u) / 4 + ')'));
        label.textContent = '✓';
      }
      phase = 'done';
      source.classList.remove('working');
      source.classList.add('done');
      sky.arrived();
      summary();
      await s.wait(1700);
      await proceed();
      await s.tween(210, (u) => (area.style.opacity = 1 - u));
      reset(0);
      await s.tween(210, (u) => (area.style.opacity = u));
      await s.move(s.home, 650);
    });
  })();
})();
