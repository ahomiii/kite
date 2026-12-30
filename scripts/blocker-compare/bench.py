#!/usr/bin/env python3
"""Real-site ad-blocker benchmark (NETWORK): Kite with the blocker on vs off.

For every site of a fixed set it loads the page in a fresh background tab, waits for
network idle, scrolls through the page (lazy ad slots), and records:

  blocked     requests the blocker stopped (Kite's per-tab counter)
  adReq       ad/tracker requests that still loaded: Resource Timing hosts matched
              against Disconnect's tracking-protection list (Advertising, Analytics,
              FingerprintingInvasive, Cryptomining), a list Kite does not use
  ads         visible ad elements (known ad selectors, at least 30x20 px, not hidden)
  cookie      a consent banner is visible
  breakage    signals vs the blocker-off run: much less text, an "ad blocker detected"
              wall, a scroll lock that is not there without the blocker, new uncaught
              JS errors, a missing/stalled YouTube player
  load, fcp   `load` event and first contentful paint (ms)
  mem         phys_footprint of the page's web content processes + Kite's UI (MB)

Kite always runs with `-KiteBackground YES -KiteDataDir <tmp>`: no window on screen, no
focus, its own data (never the user's profile, lists or defaults).

  python3 -I scripts/blocker-compare/bench.py run   --out DIR [--label L] [--app Kite.app]
                                                   [--sites FILE] [--only on|off] [--settle S] [URL...]
  python3 -I scripts/blocker-compare/bench.py report label=DIR [label=DIR ...]

`run` writes DIR/on.jsonl, DIR/off.jsonl and DIR/report.md. `report` compares runs
(e.g. before=… after=…) side by side.
"""
import hashlib, json, os, re, signal, socket, subprocess, sys, tempfile, time, urllib.request
from urllib.parse import urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
DISCONNECT = 'https://raw.githubusercontent.com/disconnectme/disconnect-tracking-protection/master/services.json'
CATEGORIES = ('Advertising', 'Analytics', 'FingerprintingInvasive', 'Cryptomining')

def _state_format():
    """FilterUpdater.format of the source tree (BlockerKit drops an update state of another format)."""
    try: return int(re.search(r'static let format = (\d+)', open(ROOT + '/Sources/BlockerKit/FilterUpdater.swift').read()).group(1))
    except Exception: return 4
STATE_FORMAT = int(os.environ.get('KITE_BLOCKER_FORMAT') or _state_format())

DEFAULT_SITES = """
https://index.hu/
https://telex.hu/
https://24.hu/
https://www.origo.hu/
https://hvg.hu/
https://444.hu/
https://www.blikk.hu/
https://www.portfolio.hu/
https://www.idokep.hu/
https://www.nemzetisport.hu/
https://www.forbes.com/
https://edition.cnn.com/
https://www.dailymail.co.uk/home/index.html
https://www.theverge.com/
https://www.speedtest.net/
https://www.theguardian.com/international
https://www.bbc.com/news
https://www.nytimes.com/
https://www.independent.co.uk/
https://www.allrecipes.com/recipe/10813/best-chocolate-chip-cookies/
https://www.simplyrecipes.com/recipes/perfect_guacamole/
https://www.foodnetwork.com/recipes/food-network-kitchen/pancakes-recipe-1913844
https://weather.com/
https://www.accuweather.com/
https://www.imdb.com/
https://www.fandom.com/
https://www.yahoo.com/
https://www.msn.com/
https://www.tomshardware.com/
https://www.w3schools.com/js/default.asp
https://stackoverflow.com/questions/11227809/why-is-processing-a-sorted-array-faster-than-processing-an-unsorted-array
https://www.reddit.com/r/programming/
https://www.twitch.tv/directory
https://www.youtube.com/
https://www.youtube.com/watch?v=jNQXAC9IVRw
https://www.youtube.com/watch?v=dQw4w9WgXcQ
https://www.youtube.com/watch?v=0e3GPea1Tyg
https://adblock-tester.com/
https://canyoublockit.com/extreme-test/
""".split()

MEASURE = r"""
(() => {
  const AD_SELECTORS = ['ins.adsbygoogle', '[id^="div-gpt-ad"]', '[id^="google_ads_iframe"]', 'iframe[id^="google_ads"]', '[data-google-query-id]',
    '[id*="taboola" i]', '[class*="taboola" i]', '.OUTBRAIN', '[data-widget-id][class*="outbrain" i]', '[id^="adocean"]', '[class^="adverticum"]',
    '[id^="ad-"]', '[id^="ad_"]', '[class*="ad-slot"]', '[class*="adslot"]', '[class*="ad-container"]', '[class*="ad-wrapper"]', '[class*="advert"]',
    '[class*="sponsor"]', '[data-ad]', '[data-ad-slot]', '[data-adunit]', 'amp-ad', 'iframe[src*="ads"]', 'iframe[src*="doubleclick"]',
    'iframe[src*="adform"]', 'iframe[src*="gemius"]', '[class*="hirdetes" i]', '[id*="hirdetes" i]', '[class*="banner-ad"]', '[class*="ad-banner"]',
    '[id^="adzone"]', '[class*="adzone"]', '[id^="zone-ad"]', '.ad', '.ads', '.adbox', '.ad-unit', '[class^="ad_"]', '[aria-label="Advertisement" i]',
    '[data-testid*="ad-slot" i]', '[id^="dfp-"]', '[class*="dfp-ad"]', '[id^="bsa-zone"]', '[id^="ezoic-pub-ad"]', '[id^="carbonads"]',
    'ytd-ad-slot-renderer', 'ytd-in-feed-ad-layout-renderer', 'ytd-promoted-sparkles-web-renderer', '#masthead-ad', '#player-ads',
    '.ytp-ad-module .ytp-ad-player-overlay', 'shreddit-ad-post', '[data-testid="ad"]', '.promotedlink', '[data-ad-placement]',
    '[class*="AdSlot"]', '[class*="adUnit"]', '[class*="AdContainer"]', '[class*="AdWrapper"]', '[id^="AdSlot"]', '[class*="native-ad"]'];
  const CMP_SELECTORS = ['#onetrust-banner-sdk', '#onetrust-consent-sdk .ot-sdk-container', '#CybotCookiebotDialog', '.qc-cmp2-container', '#qc-cmp2-ui',
    '#didomi-host .didomi-popup-container', '#didomi-notice', '.fc-consent-root', '#usercentrics-root', '[id^="sp_message_container"]', '#cmpbox',
    '.cky-consent-container', '#cookie-law-info-bar', '.cc-window', '#cookie-notice', '#cookieConsent', '.cookie-consent', '#gdpr-consent',
    '.cmp-root', '#cmp-app-container', '.truste_box_overlay', '#truste-consent-track', '#iubenda-cs-banner', '.osano-cm-dialog',
    '#ccc', '.cmplz-cookiebanner', '#BorlabsCookieBox', '.t-consentPrompt', '#consent-banner', '[aria-label*="cookie" i][role="dialog"]',
    '[class*="cookie-banner" i]', '[id*="cookie-banner" i]', '[class*="consent-banner" i]', '#sncmp-banner', '.sn-b-def',
    '#adnet-cmp', '.gdpr-banner', '#gdpr', '[id^="cmp-"]', '.message-container[id^="sp_"]', 'ytd-consent-bump-v2-lightbox', '#gdpr-new-container',
    'tp-yt-paper-dialog:has(form[action*="consent"])', '[class*="cookie-consent" i]', '[id*="cookie-consent" i]', '[class*="cookieConsent"]',
    '[id*="cookiebar" i]', '[class*="cookiebar" i]', '[class*="cookie-notice" i]', '[data-testid*="cookie" i]', '[class*="gdpr-consent" i]'];
  const WALL = /ad ?block(er|ing)? (detected|is enabled|is on)|disable (your )?ad ?block|turn off (your )?ad ?block|whitelist (us|this site)|allow ads on|rekl[aá]mblokkol|hirdet[eé]sblokkol|rekl[aá]msz[uű]r|kapcsold ki a hirdet/i;
  const visible = el => {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 30 || r.height < 20) return false;
    if (el.checkVisibility && !el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return false;
    const s = getComputedStyle(el);
    if (s.display === 'none' || s.visibility === 'hidden' || +s.opacity === 0) return false;
    return true;
  };
  // An ad container that collapsed to an empty box is not an ad: it must show something.
  const filled = el => {
    if (el.tagName === 'IFRAME' || el.tagName === 'IMG' || el.tagName === 'VIDEO') return true;
    for (const c of el.querySelectorAll('iframe, img, video, canvas, a[href]')) if (visible(c)) return true;
    return (el.innerText || '').trim().length > 20;
  };
  // Substring selectors that hit something else: <html>/<body> state classes, "lazyload-container",
  // an "Advertise with us" footer section.
  const falseHit = (el, sel) => {
    if (el === document.documentElement || el === document.body) return true;
    const m = /^\[class\*="([^"]+)"/.exec(sel);
    if (!m) return false;
    const tokens = String(el.className || '').split(/\s+/).filter(t => t.toLowerCase().includes(m[1].toLowerCase()));
    return tokens.length > 0 && tokens.every(t => /load-container|advertis/i.test(t));
  };
  const count = (sels, needFilled, accept) => {
    const seen = new Set(); const hits = [];
    for (const sel of sels) {
      let nodes = [];
      try { nodes = document.querySelectorAll(sel); } catch (e) {}
      for (const n of nodes) {
        if (seen.has(n)) continue;
        let inner = false;
        for (let p = n.parentElement; p; p = p.parentElement) if (seen.has(p)) { inner = true; break; }
        if (inner) continue;
        if (visible(n) && !falseHit(n, sel) && (!needFilled || filled(n)) && (!accept || accept(n))) { seen.add(n); hits.push(sel); }
      }
    }
    return hits;
  };
  // Visible text, open shadow roots included (innerText stops at them).
  const deepText = root => {
    let n = 0;
    const walk = node => {
      for (let c = node.firstChild; c; c = c.nextSibling) {
        if (c.nodeType === 3) n += c.nodeValue.trim().length;
        else if (c.nodeType === 1 && !/^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|SVG)$/i.test(c.tagName)) {
          if (c.checkVisibility && !c.checkVisibility()) continue;
          if (c.shadowRoot) walk(c.shadowRoot);
          walk(c);
        }
      }
    };
    if (root.body) walk(root.body);
    return n;
  };
  const res = performance.getEntriesByType('resource');
  const hosts = {};
  for (const e of res) {
    try { const u = new URL(e.name); if (u.protocol.startsWith('http')) (hosts[u.hostname] = hosts[u.hostname] || []).push(u.pathname.slice(0, 60)); } catch (e) {}
  }
  const nav = performance.getEntriesByType('navigation')[0];
  const fcp = performance.getEntriesByType('paint').find(p => p.name === 'first-contentful-paint');
  // A consent notice is a box of some size inside the page, not <html>/<body> carrying a
  // class like "cookie-banner-closed" or a 24 px placeholder.
  const notice = el => {
    if (el === document.documentElement || el === document.body) return false;
    const r = el.getBoundingClientRect();
    if (r.height < 40 || r.width < 200) return false;
    if ((el.innerText || '').trim().length > 20) return true;
    return el.tagName === 'IFRAME' || [...el.querySelectorAll('iframe')].some(visible);   // Sourcepoint & co. live in an iframe
  };
  const ads = count(AD_SELECTORS, true), cmp = count(CMP_SELECTORS, false, notice);
  // Empty ad gaps: an ad container that is still laid out as a blank box (at least 100x50
  // px) with nothing in it, a hole the blocker left in the page.
  const gaps = count(AD_SELECTORS, false, el => {
    const r = el.getBoundingClientRect();
    return r.width >= 100 && r.height >= 50 && !filled(el);
  });
  // Consent dialogs no selector list knows: an overlay (fixed / sticky / high z-index box, or
  // an iframe of a consent platform) of some size whose text or address is about consent.
  const CONSENT_TEXT = /cookie|consent|s\u00fcti|adatv\u00e9d|datenschutz|privatsph|privacy|zustimm|akzeptier|gdpr|rgpd|einwillig|partner(ek|s|eink)|elfogad|accept all|alle akzeptieren|tout accepter|aceptar|accetta/i;
  const CONSENT_FRAME = /privacy-mgmt|sourcepoint|sp_message|consent|cmp\.|\/cmp|cookie|trustarc|onetrust|didomi|usercentrics|quantcast|consensu/i;
  if (!cmp.length) {
    const vw = innerWidth, vh = innerHeight;
    for (const el of document.querySelectorAll('div, section, aside, dialog, form, iframe')) {
      const st = getComputedStyle(el);
      const overlay = st.position === 'fixed' || st.position === 'sticky' || (+st.zIndex > 999 && st.position !== 'static');
      if (!overlay || !visible(el)) continue;
      const r = el.getBoundingClientRect();
      if (r.width < 280 || r.height < 70 || r.bottom < 0 || r.top > vh || r.width * r.height < 0.04 * vw * vh) continue;
      let hit = false;
      if (el.tagName === 'IFRAME') hit = CONSENT_FRAME.test((el.src || '') + ' ' + el.id + ' ' + (el.title || '') + ' ' + el.name);
      else {
        const frame = [...el.querySelectorAll('iframe')].find(f => visible(f) && CONSENT_FRAME.test((f.src || '') + ' ' + f.id + ' ' + (f.title || '')));
        const text = (el.innerText || '').slice(0, 1500);
        hit = !!frame || (text.length > 40 && text.length < 1500 && CONSENT_TEXT.test(text) && el.querySelectorAll('button, a, [role=button]').length > 0);
      }
      if (hit) { cmp.push('overlay:' + el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + '.' + String(el.className).split(' ')[0].slice(0, 30)); break; }
    }
  }
  let wall = null;
  for (const el of document.querySelectorAll('div, section, aside, dialog, p, h1, h2, h3')) {
    if (el.children.length > 12) continue;
    const t = (el.innerText || '').slice(0, 400);
    if (t.length < 400 && WALL.test(t) && visible(el)) { wall = t.replace(/\s+/g, ' ').slice(0, 120); break; }
  }
  const de = document.documentElement, body = document.body;
  const out = {
    url: location.href, title: document.title.slice(0, 80),
    resources: res.length, hosts,
    visibleAds: ads.length, adSelectors: [...new Set(ads)].slice(0, 12),
    gaps: gaps.length, gapSelectors: [...new Set(gaps)].slice(0, 8),
    cookieBanner: cmp.length > 0, cookieSelectors: [...new Set(cmp)].slice(0, 4),
    load: nav && nav.loadEventEnd ? Math.round(nav.loadEventEnd - nav.startTime) : null,
    dcl: nav && nav.domContentLoadedEventEnd ? Math.round(nav.domContentLoadedEventEnd - nav.startTime) : null,
    fcp: fcp ? Math.round(fcp.startTime) : null,
    text: deepText(document),
    elements: document.getElementsByTagName('*').length,
    images: [...document.images].filter(i => i.naturalWidth > 60 && visible(i)).length,
    links: document.links.length,
    height: de.scrollHeight,
    scrollLocked: getComputedStyle(de).overflowY === 'hidden' || (body && getComputedStyle(body).overflowY === 'hidden') || false,
    wall,
  };
  const text = s => { const e = document.querySelector(s); return e ? e.innerText.trim().replace(/\s+/g, ' ').slice(0, 200) : null; };
  if (location.host === 'adblock-tester.com') out.score = text('.final-score') || text('.final-score-value');
  if (location.host.endsWith('canyoublockit.com')) out.score = 'iframes ' + [...document.querySelectorAll('iframe')].filter(visible).filter(f => !/youtube|vimeo/.test(f.src)).length;
  if (location.host.endsWith('youtube.com')) {
    const pr = window.ytInitialPlayerResponse, player = document.querySelector('#movie_player'), v = document.querySelector('video');
    out.yt = {
      watch: location.pathname === '/watch', player: !!player,
      adShowing: player ? player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting') : null,
      adPlacements: pr ? (pr.adPlacements || []).length : null, playerAds: pr ? (pr.playerAds || []).length : null, adSlots: pr ? (pr.adSlots || []).length : null,
      video: v ? { duration: Math.round(v.duration || 0), time: Math.round(v.currentTime * 10) / 10, paused: v.paused, ready: v.readyState } : null,
      items: document.querySelectorAll('ytd-rich-item-renderer, ytd-video-renderer, ytd-compact-video-renderer, yt-lockup-view-model').length,
      adRequests: res.filter(e => /\/pagead\/|doubleclick\.net|\/api\/stats\/ads|googleadservices|\/ptracking|get_midroll/.test(e.name)).length,
      error: text('.ytp-error-content, yt-playability-error-supported-renderers'),
    };
  }
  return JSON.stringify(out);
})()
"""

SCROLL = r"""
(async () => {
  const h = () => document.documentElement.scrollHeight;
  for (let i = 1; i <= 6; i++) { window.scrollTo(0, Math.min(h(), i * innerHeight * 1.5)); await new Promise(r => setTimeout(r, 350)); }
  window.scrollTo(0, 0);
  return 1;
})()
"""


# --- the independent list ----------------------------------------------------

def tracker_domains(cache_dir):
    path = os.path.join(cache_dir, 'disconnect-services.json')
    if not os.path.exists(path) or time.time() - os.path.getmtime(path) > 30 * 86400:
        try:   # curl: the system's certificates (python.org builds have none)
            os.makedirs(cache_dir, exist_ok=True)
            data = subprocess.run(['curl', '-sSfL', '-m', '40', DISCONNECT], capture_output=True, check=True).stdout
            json.loads(data)
            open(path, 'wb').write(data)
        except Exception as e:
            if not os.path.exists(path): raise SystemExit('cannot fetch the Disconnect list: %s' % e)
    services = json.load(open(path))
    domains = {}
    for category in CATEGORIES:
        for entry in services['categories'].get(category, []):
            for organisation, org in entry.items():
                for value in org.values():
                    if isinstance(value, list):
                        for d in value: domains.setdefault(d.lower(), (category, organisation))
    return domains


def tracker(host, domains):
    """(category, organisation) of a host on the list, else None."""
    parts = host.lower().split('.')
    for i in range(len(parts) - 1):
        d = '.'.join(parts[i:])
        if d in domains: return domains[d]
    return None


def base_domain(host):
    parts = host.lower().split('.')
    n = 3 if len(parts) >= 3 and len(parts[-1]) == 2 and parts[-2] in ('co', 'com', 'org', 'net', 'ac', 'gov', 'edu') else 2
    return '.'.join(parts[-n:])


def third_party_trackers(page_url, hosts, domains):
    """{host: requests} for listed hosts that are not the page's own site or company."""
    page = urlparse(page_url).hostname or ''
    own = tracker(page, domains)
    leaked = {}
    for host, count in hosts.items():
        hit = tracker(host, domains)
        if not hit or base_domain(host) == base_domain(page) or (own and own[1] == hit[1]): continue
        leaked[host] = count
    return leaked


# --- driving Kite ---------------------------------------------------------------

class Kite:
    def __init__(self, app, data, blocking, extra=(), tool=None):
        self.data, self.nid, self.sid = data, 1, None
        os.makedirs(data + '/Support', exist_ok=True)
        # Measure the bundled lists: a list update 10-25 minutes into a run would swap them
        # mid-run. A fresh "last checked" date keeps the daily check from being overdue.
        lists = data + '/Support/Blocker/BlockerKit/Lists'
        os.makedirs(lists, exist_ok=True)
        json.dump({'format': STATE_FORMAT, 'lastCheck': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'lists': {}, 'components': {}},
                  open(lists + '/state.json', 'w'))
        s = socket.socket(); s.bind(('127.0.0.1', 0)); port = s.getsockname()[1]; s.close()
        self.cfg = data + '/Support/agent.json'
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        json.dump({'token': self.token}, open(self.cfg, 'w')); os.chmod(self.cfg, 0o600)
        acc = data + '/Support/agent-access.json'
        json.dump({'token': hashlib.sha256(self.token.encode()).hexdigest()[:16], 'allowed': [], 'requireApproval': False}, open(acc, 'w'))
        os.chmod(acc, 0o600)
        cmd = [app + '/Contents/MacOS/Kite', '-KiteBackground', 'YES', '-KiteDataDir', data, '-agentPort', str(port),
               '-KitePasswordStore', 'memory', '-restoreSession', 'NO', '-KiteMuteAll', 'YES',   # silent: video pages are muted
               '-adBlocking', 'YES' if blocking else 'NO'] + list(extra)
        if tool:   # its own "responsible" process, so its WebKit helpers can be found (memory)
            self.proc = None
            self.pid = int(subprocess.run([tool, 'spawn', data + '/kite.log'] + cmd, capture_output=True, text=True).stdout.strip())
        else:
            self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=open(data + '/kite.log', 'w'))
            self.pid = self.proc.pid
        end = time.time() + 40
        while time.time() < end and not (self.config().get('pid') == self.pid and self.config().get('url')): time.sleep(0.2)
        self.url = self.config().get('url')
        if not self.url: self.stop(); raise SystemExit('Kite agent server did not start (see %s/kite.log)' % data)
        self.rpc('initialize', {'protocolVersion': '2025-11-25', 'capabilities': {}, 'clientInfo': {'name': 'blocker-bench', 'version': '1'}})

    def config(self):
        try: return json.load(open(self.cfg))
        except Exception: return {}

    def rpc(self, method, params=None, timeout=120):
        body = json.dumps({'jsonrpc': '2.0', 'id': self.nid, 'method': method, 'params': params or {}}).encode(); self.nid += 1
        h = {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream', 'Authorization': 'Bearer ' + self.token}
        if self.sid: h['Mcp-Session-Id'] = self.sid
        req = urllib.request.Request(self.url, data=body, headers=h, method='POST')
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                if method == 'initialize': self.sid = r.headers.get('Mcp-Session-Id')
                return json.loads(r.read())
        except Exception as e:
            return {'error': {'message': str(e)}}

    def call(self, name, a=None, timeout=120):
        r = self.rpc('tools/call', {'name': name, 'arguments': a or {}}, timeout)
        if 'error' in r: return 'ERROR ' + str(r['error'].get('message', ''))
        res = r.get('result') or {}
        return '\n'.join(x.get('text', '') for x in res.get('content') or [] if x.get('type') == 'text')

    def js(self, script, timeout=30):
        t = self.call('evaluate_js', {'script': 'return ' + script.strip(), 'world': 'page', 'timeout': timeout}, timeout + 20)
        try:   # the first JSON value; newer builds append a note that page content is untrusted
            v = json.JSONDecoder().raw_decode(t.lstrip())[0]
            return json.loads(v) if isinstance(v, str) and v[:1] in '{[' else v
        except Exception: return t

    def wait_blocker(self, timeout=90):
        """First launch: WebKit compiles the rule lists (3 files appear, one per list)."""
        store = self.data + '/Support/Blocker/BlockerKit/ContentRuleLists'
        end, last, stable = time.time() + timeout, -1, 0
        while time.time() < end:
            n = len(os.listdir(store)) if os.path.isdir(store) else 0
            stable = stable + 1 if n == last and n >= 3 else 0
            last = n
            if stable >= 4: return n
            time.sleep(1)
        return last

    def stop(self):
        try: os.kill(self.pid, signal.SIGTERM)
        except ProcessLookupError: return
        end = time.time() + 15
        while time.time() < end:
            try:
                if self.proc: self.proc.wait(0.3)
                os.kill(self.pid, 0)
            except subprocess.TimeoutExpired: continue
            except ProcessLookupError: return
            if self.proc and self.proc.returncode is not None: return
            time.sleep(0.3)
        try: os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError: pass

    def is_frontmost(self):
        out = subprocess.run(['lsappinfo', 'info', '-only', 'pid', subprocess.run(['lsappinfo', 'front'], capture_output=True, text=True).stdout.strip()],
                             capture_output=True, text=True).stdout
        return ('=%d' % self.pid) in out.replace(' ', '')


def footprints(tool, pid):
    """(UI MB, web content MB, other helpers MB) of a Kite and the processes it is responsible for."""
    try: out = subprocess.run([tool, 'procs', str(pid)], capture_output=True, text=True, timeout=10).stdout
    except Exception: return None
    ui = web = other = 0
    for line in out.splitlines():
        parts = line.split('\t', 7)
        if len(parts) < 8: continue
        mb = int(parts[1]) / 1048576
        if int(parts[0]) == pid: ui += mb
        elif 'WebContent' in parts[7]: web += mb
        else: other += mb
    return round(ui, 1), round(web, 1), round(other, 1)


def measure_site(kite, url, tool, settle, domains):
    row = {'requested': url}
    t0 = time.time()
    tab = None
    try: tab = json.JSONDecoder().raw_decode(kite.call('new_tab', {'url': 'about:blank'}).lstrip())[0].get('id')
    except Exception: pass
    kite.call('console_log', {'clear': True})                      # installs the console capture before the page
    nav = kite.call('navigate', {'url': url, 'timeout': 45000}, timeout=90)
    if nav.startswith('ERROR'): row['navError'] = nav[:200]
    kite.call('wait_for_load', {'until': 'networkidle', 'idle_ms': 1500, 'timeout': 20000}, timeout=45)
    kite.js(SCROLL, timeout=20)
    kite.call('wait_for_load', {'until': 'networkidle', 'idle_ms': 1000, 'timeout': 8000}, timeout=30)
    time.sleep(settle)
    m = kite.js(MEASURE)
    if not isinstance(m, dict):
        row['error'] = str(m)[:300]
        m = {}
    hosts = m.pop('hosts', {}) or {}
    row.update(m)
    leaked = third_party_trackers(row.get('url') or url, {host: len(paths) for host, paths in hosts.items()}, domains)
    row['adRequests'] = sum(leaked.values())
    row['adHosts'] = dict(sorted(leaked.items(), key=lambda kv: -kv[1])[:40])
    row['adPaths'] = {host: hosts[host][:3] for host in list(row['adHosts'])[:12]}
    row['hostCount'] = len(hosts)
    try: row['blocked'] = json.JSONDecoder().raw_decode(kite.call('shields').lstrip())[0].get('blockedOnPage')
    except Exception: row['blocked'] = None
    console = kite.call('console_log', {'max': 300})
    row['jsErrors'] = len(re.findall(r'Uncaught |Unhandled rejection', console))
    row['jsErrorSample'] = [l.strip()[:160] for l in console.splitlines() if 'Uncaught ' in l or 'Unhandled rejection' in l][:4]
    fp = footprints(tool, kite.pid) if tool else None
    if fp: row['memUI'], row['memWeb'], row['memOther'] = fp
    row['elapsed'] = round(time.time() - t0, 1)
    if kite.is_frontmost(): row['tookFocus'] = True
    if tab is not None: kite.call('close_tab', {'tab': tab})
    time.sleep(1.0)
    return row


def run(args):
    out = label = None
    app = os.environ.get('KITE_APP', ROOT + '/build/Kite.app')
    only, settle, urls, extra = None, 3.0, [], []
    i = 0
    while i < len(args):
        a = args[i]
        if a == '--out': out = args[i + 1]; i += 1
        elif a == '--label': label = args[i + 1]; i += 1
        elif a == '--app': app = args[i + 1]; i += 1
        elif a == '--only': only = args[i + 1]; i += 1
        elif a == '--settle': settle = float(args[i + 1]); i += 1
        elif a == '--arg': extra += args[i + 1].split(); i += 1
        elif a == '--sites': urls += [l.strip() for l in open(args[i + 1]) if l.strip() and not l.startswith('#')]; i += 1
        else: urls.append(a)
        i += 1
    if not out: raise SystemExit(__doc__)
    urls = urls or DEFAULT_SITES
    os.makedirs(out, exist_ok=True)
    domains = tracker_domains(os.path.join(out, 'cache'))
    tool = os.path.join(out, 'cache', 'benchtool')
    if not os.path.exists(tool):
        r = subprocess.run(['clang', '-O2', '-framework', 'CoreGraphics', '-framework', 'CoreFoundation',
                            ROOT + '/scripts/bench/benchtool.c', '-o', tool], capture_output=True)
        if r.returncode != 0: tool = None
    for mode in ('on', 'off'):
        if only and only != mode: continue
        data = tempfile.mkdtemp(prefix='kite-blocker-bench.')
        kite = Kite(app, data, mode == 'on', extra, tool)
        try:
            if mode == 'on':
                lists = kite.wait_blocker()
                print('# blocker lists compiled: %s' % lists, file=sys.stderr)
            with open(os.path.join(out, mode + '.jsonl'), 'w') as f:
                for u in urls:
                    try: row = measure_site(kite, u, tool, settle, domains)
                    except Exception as e: row = {'requested': u, 'error': str(e)[:200]}
                    row['mode'] = mode
                    if row.get('tookFocus'): print('WARNING: Kite became the frontmost app', file=sys.stderr)
                    f.write(json.dumps(row) + '\n'); f.flush()
                    print('%-3s %-46s blocked=%-4s adReq=%-3s ads=%-2s gaps=%-2s cookie=%-5s load=%-6s mem=%s' % (
                        mode, short(u), row.get('blocked'), row.get('adRequests'), row.get('visibleAds'), row.get('gaps'),
                        row.get('cookieBanner'), row.get('load'), row.get('memWeb')), file=sys.stderr, flush=True)
        finally:
            kite.stop()
            subprocess.run(['rm', '-rf', data])
    text = report([(label or 'run', out)])
    open(os.path.join(out, 'report.md'), 'w').write(text)
    print(text)


# --- report -------------------------------------------------------------------

def short(u):
    p = urlparse(u)
    path = p.path if len(p.path) > 1 else ''
    if p.query and 'youtube' in p.netloc: path += '?' + p.query
    return (p.netloc.replace('www.', '') + path)[:44]


def load_rows(directory, mode):
    rows = {}
    path = os.path.join(directory, mode + '.jsonl')
    domains = None
    if os.path.exists(os.path.join(directory, 'cache', 'disconnect-services.json')):
        domains = tracker_domains(os.path.join(directory, 'cache'))
    if os.path.exists(path):
        for line in open(path):
            try: r = json.loads(line)
            except Exception: continue
            if domains and isinstance(r.get('adHosts'), dict):   # the same first-party rule for every run
                r['adHosts'] = third_party_trackers(r.get('url') or r.get('requested'), r['adHosts'], domains)
                r['adRequests'] = sum(r['adHosts'].values())
            rows[r.get('requested')] = r
    return rows


def breakage(on, off):
    """Signals that the blocker broke the page (compared with the same page unblocked)."""
    if not on: return []
    if on.get('error') or (on.get('navError') and on.get('text', 0) < 200): return ['load failed']
    flags = []
    if off and not off.get('error'):
        a, b = on.get('text', 0), off.get('text', 0)
        if base_domain(urlparse(on.get('url') or '').hostname or '') != base_domain(urlparse(off.get('url') or '').hostname or ''):
            flags.append('redirected to ' + (urlparse(on.get('url') or '').hostname or '?'))
        elif b > 800 and a < 0.15 * b: flags.append('blank page (text %d→%d)' % (b, a))
        elif a < 0.4 * b and b - a > 3000: flags.append('text %d→%d' % (b, a))     # more than a consent dialog's text
        if off.get('images', 0) >= 8 and on.get('images', 0) < 0.3 * off['images']: flags.append('images %d→%d' % (off['images'], on['images']))
        if on.get('scrollLocked') and not off.get('scrollLocked'): flags.append('scroll locked')
        if on.get('jsErrors', 0) > off.get('jsErrors', 0) + 2: flags.append('JS errors %d→%d' % (off.get('jsErrors', 0), on['jsErrors']))
    if on.get('wall'): flags.append('adblock wall')
    yt = on.get('yt')
    if yt and yt.get('watch'):
        if not yt.get('player') or not yt.get('video'): flags.append('no player')
        elif yt.get('error'): flags.append('player error')
        elif not (yt['video'].get('duration') or 0) > 0: flags.append('video not loaded')
        elif not yt['video'].get('time') and ((off or {}).get('yt') or {}).get('video', {}).get('time'): flags.append('video not playing')
    return flags


def report(runs):
    loaded = [(label, load_rows(d, 'on'), load_rows(d, 'off')) for label, d in runs]
    sites = []
    for _, on, off in loaded:
        for u in list(on) + list(off):
            if u not in sites: sites.append(u)
    lines = []
    cols = ['blocked', 'ad req left', 'ads visible', 'ad gaps', 'cookie', 'breakage', 'load ms', 'web MB']
    def cell(on, off):
        if not on: return ['—'] * len(cols)
        def pair(key, fmt='%s'):
            a, b = on.get(key), (off or {}).get(key)
            return (fmt % a if a is not None else '?') + (' (%s)' % (fmt % b) if b is not None else '')
        flags = breakage(on, off)
        cookie = ('yes' if on.get('cookieBanner') else 'no') + (' (%s)' % ('yes' if off.get('cookieBanner') else 'no') if off else '')
        extra = ''
        if on.get('score'): extra = ' · ' + str(on['score'])[:40]
        yt = on.get('yt')
        if yt and yt.get('watch'): extra = ' · player ads %s/%s/%s%s' % (yt.get('adPlacements'), yt.get('playerAds'), yt.get('adSlots'), ', AD SHOWING' if yt.get('adShowing') else '')
        return [str(on.get('blocked', '?')), pair('adRequests'), pair('visibleAds') + extra, pair('gaps'), cookie,
                ', '.join(flags) or 'none', pair('load'), pair('memWeb', '%.0f')]
    for label, on, off in loaded:
        lines += ['### %s — blocker on (blocker off in brackets)' % label, '',
                  '| Site | ' + ' | '.join(cols) + ' |', '|---|' + '---|' * len(cols)]
        tot = dict(blocked=0, adReq=0, adReqOff=0, ads=0, adsOff=0, gaps=0, gapsOff=0, cookie=0, cookieOff=0, broken=0, load=[], loadOff=[], mem=[], memOff=[], n=0)
        for u in sites:
            a, b = on.get(u), off.get(u)
            lines.append('| %s | ' % short(u) + ' | '.join(cell(a, b)) + ' |')
            if not a or a.get('error'): continue
            tot['n'] += 1
            tot['blocked'] += a.get('blocked') or 0
            tot['adReq'] += a.get('adRequests') or 0; tot['ads'] += a.get('visibleAds') or 0; tot['gaps'] += a.get('gaps') or 0
            tot['cookie'] += 1 if a.get('cookieBanner') else 0
            tot['broken'] += 1 if breakage(a, b) else 0
            if b:
                tot['adReqOff'] += b.get('adRequests') or 0; tot['adsOff'] += b.get('visibleAds') or 0; tot['gapsOff'] += b.get('gaps') or 0
                tot['cookieOff'] += 1 if b.get('cookieBanner') else 0
                if a.get('load') and b.get('load'): tot['load'].append(a['load']); tot['loadOff'].append(b['load'])
                if a.get('memWeb') and b.get('memWeb'): tot['mem'].append(a['memWeb']); tot['memOff'].append(b['memWeb'])
        med = lambda v: sorted(v)[len(v) // 2] if v else 0
        lines.append('| **Total (%d sites)** | **%d** | **%d (%d)** | **%d (%d)** | **%d (%d)** | **%d (%d)** | **%d sites** | median %d (%d) | median %.0f (%.0f) |' % (
            tot['n'], tot['blocked'], tot['adReq'], tot['adReqOff'], tot['ads'], tot['adsOff'], tot['gaps'], tot['gapsOff'], tot['cookie'], tot['cookieOff'],
            tot['broken'], med(tot['load']), med(tot['loadOff']), med(tot['mem']), med(tot['memOff'])))
        lines.append('')
    return '\n'.join(lines)


if __name__ == '__main__':
    if len(sys.argv) >= 2 and sys.argv[1] == 'run': run(sys.argv[2:])
    elif len(sys.argv) >= 3 and sys.argv[1] == 'report': print(report([a.split('=', 1) for a in sys.argv[2:]]))
    else: raise SystemExit(__doc__)
