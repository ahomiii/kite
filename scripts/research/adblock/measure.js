// What is on the page after it settled: requests that loaded (top frame, Resource Timing), frames,
// consent / cookie notices (known tools and anything that looks like one), ad containers, scroll lock.
const AD_HOSTS = /(^|\.)(doubleclick\.net|googlesyndication\.com|googleadservices\.com|adservice\.google\.[a-z.]+|google-analytics\.com|googletagmanager\.com|googletagservices\.com|amazon-adsystem\.com|criteo\.(com|net)|taboola\.com|outbrain\.com|adform\.net|rubiconproject\.com|pubmatic\.com|openx\.net|adnxs\.com|casalemedia\.com|smartadserver\.com|gemius\.pl|hotjar\.com|scorecardresearch\.com|quantserve\.com|quantcount\.com|moatads\.com|adsrvr\.org|teads\.tv|connect\.facebook\.net|bat\.bing\.com|clarity\.ms|mc\.yandex\.ru|an\.yandex\.ru|onetag-sys\.com|3lift\.com|sharethrough\.com|media\.net|yieldmo\.com|lijit\.com|sovrn\.com|indexww\.com|bidswitch\.net|smaato\.net|adition\.com|everesttech\.net|demdex\.net|omtrdc\.net|chartbeat\.(com|net)|newrelic\.com|nr-data\.net|sentry\.io|sentry-cdn\.com|bugsnag\.com|doubleverify\.com|adsafeprotected\.com|imasdk\.googleapis\.com|analytics\.tiktok\.com|snap\.licdn\.com|ads\.linkedin\.com|ads-twitter\.com|ct\.pinterest\.com|mgid\.com|exoclick\.com|cookielaw\.org|onetrust\.com|cookiebot\.com|consensu\.org|privacy-mgmt\.com|quantcast\.com|id5-sync\.com|liadm\.com|crwdcntrl\.net|bluekai\.com|krxd\.net|rlcdn\.com|agkn\.com|tapad\.com|adsymptotic\.com|33across\.com|gumgum\.com|triplelift\.com|ads\.yahoo\.com|advertising\.com|contextweb\.com|btloader\.com|permutive\.(com|app)|parsely\.com|mookie1\.com|turn\.com|zemanta\.com|amplitude\.com|segment\.(io|com)|mxpnl\.com|branch\.io|optimizely\.com|pbxai\.com|a-mo\.net|aniview\.com|primis\.tech|connatix\.com|jwpltx\.com|adthrive\.com|mediavine\.com|ezoic\.(com|net)|ezodn\.com|nitropay\.com|pub\.network|freestar\.com|venatusmedia\.com|adlightning\.com|confiant-integrations\.net|fwmrm\.net|springserve\.com|spotxchange\.com|flashtalking\.com|serving-sys\.com|2mdn\.net|adtrafficquality\.google|app\.link|iasds01\.com|omnitagjs\.com|seedtag\.com|richaudience\.com|e-planning\.net|stackadapt\.com|simpli\.fi|bidr\.io|dotomi\.com|undertone\.com|kargo\.com|minutemedia-prebid\.com|ad\.gt|intentiq\.com|uidapi\.com|pippio\.com|brandmetrics\.com|cxense\.com|piano\.io|tinypass\.com|zeotap\.com|eyeota\.net|exelator\.com|creativecdn\.com|rtbhouse\.com|adkernel\.com|yieldlab\.net|emxdgt\.com|inmobi\.com|vidazoo\.com|unrulymedia\.com|smilewanted\.com|4dex\.io|adgrx\.com|geoedge\.be|privacymanager\.io|sp-prod\.net|sourcepoint|fundingchoicesmessages\.google\.com|pagead2|securepubads)/i;
const AD_FRAME = /google_ads_iframe|doubleclick\.net|googlesyndication\.com|safeframe|amazon-adsystem|adnxs\.com|criteo|taboola|outbrain|teads|pubmatic|rubiconproject|openx\.net|adform|smartadserver|adsrvr|connatix|primis|aniview|vidazoo|\/ads?[\/?_.-]|[_-]ads?[_-]|^ad[_-]/i;
const AD_WIDGETS = ['ins.adsbygoogle[data-ad-status="filled"]', '.trc_related_container', '[id^="taboola-"] .trc_rbox', '.OUTBRAIN[data-widget-id]', '.OB-REACT-WRAPPER', '[data-google-query-id]', 'amp-ad', '.cnx-main-container', '[id^="primis"]', '.vdb_player'];
const CMP = ['#onetrust-banner-sdk', '#onetrust-consent-sdk .ot-sdk-container', '#CybotCookiebotDialog', '.qc-cmp2-container', '#qc-cmp2-ui', '#didomi-host .didomi-popup-container', '#didomi-notice', '.fc-consent-root', '#usercentrics-root', '[id^="sp_message_container"]', '#cmpbox',
  '.cky-consent-container', '#cookie-law-info-bar', '.cc-window', '#cookie-notice', '#cookieConsent', '.cookie-consent', '#gdpr-consent', '.cmp-root', '#cmp-app-container', '.truste_box_overlay', '#truste-consent-track', '#iubenda-cs-banner', '.osano-cm-dialog',
  '.cmplz-cookiebanner', '#BorlabsCookieBox', '#consent-banner', '[aria-label*="cookie" i][role="dialog"]', '[class*="cookie-banner"]', '[id*="cookie-banner"]', '[class*="CookieBanner"]', '[class*="consent-banner"]', '.gdpr-banner', '#gdpr', '[data-tracking-opt-in-overlay]', '[class*="NN0_TB_DIsNmMHgJWgT7U"]',
  '#ketch-banner', '#lanyard_root', '[id^="ketch-consent"]', '#cmp-banner', '.message-container', '#pmc-pp-tou--notice', '[data-testid="cookie-banner"]', '#fides-banner', '#truste-consent-content', '#consent_blackbar', '.evidon-banner', '#_evidon_banner', '#qc-cmp-ui-container'];
const visible = (el, minW, minH) => {
  if (!el || !el.isConnected) return false;
  const r = el.getBoundingClientRect();
  if (r.width < minW || r.height < minH) return false;
  for (let p = el; p; p = p.parentElement) { const s = getComputedStyle(p); if (s.display === 'none' || s.visibility === 'hidden' || +s.opacity === 0) return false; }
  return true;
};
const top = scrollY;
const describe = el => { const r = el.getBoundingClientRect(); return { tag: el.tagName.toLowerCase(), id: el.id || '', cls: String(el.className && el.className.baseVal != null ? el.className.baseVal : el.className || '').slice(0, 80), x: Math.round(r.left), y: Math.round(r.top + top), w: Math.round(r.width), h: Math.round(r.height) }; };
const ads = [];
const inside = el => ads.some(a => a !== el && (a.contains(el) || el.contains(a)));
const frames = [];
for (const f of document.querySelectorAll('iframe')) {
  const sig = [f.id, f.name, f.getAttribute('src') || '', f.title, f.getAttribute('aria-label') || ''].join(' ');
  const vis = visible(f, 20, 20);
  frames.push({ ...describe(f), src: (f.getAttribute('src') || '').slice(0, 200), name: (f.name || '').slice(0, 60), title: (f.title || '').slice(0, 60), visible: vis });
  if (!AD_FRAME.test(sig) && !/advertisement|3rd party ad/i.test(f.title + ' ' + (f.getAttribute('aria-label') || ''))) continue;
  if (visible(f, 50, 50) && !inside(f)) ads.push(f);
}
for (const sel of AD_WIDGETS) { let nodes = []; try { nodes = document.querySelectorAll(sel); } catch (e) {} for (const n of nodes) if (visible(n, 50, 50) && !inside(n)) ads.push(n); }
// Consent notices: known tools' containers, present and visible.
const cmp = [];
for (const sel of CMP) { let nodes = []; try { nodes = document.querySelectorAll(sel); } catch (e) {} for (const n of nodes) cmp.push({ sel, ...describe(n), visible: visible(n, 100, 40), display: getComputedStyle(n).display, text: (n.innerText || '').trim().replace(/\s+/g, ' ').slice(0, 120) }); }
// …and anything fixed / sticky that talks about cookies or consent (unknown tools, first-party banners).
const overlays = [];
for (const el of document.querySelectorAll('body *')) {
  const s = getComputedStyle(el);
  if (s.position !== 'fixed' && s.position !== 'sticky') continue;
  if (!visible(el, 200, 40)) continue;
  const text = (el.innerText || '').trim().replace(/\s+/g, ' ');
  const frame = el.tagName === 'IFRAME' || el.querySelector('iframe');
  if (/cookie|consent|privacy (choices|settings|preferences)|your privacy|we value your privacy|gdpr|accept all|reject all|personalis|personaliz/i.test(text) || (frame && /sp_message|consent|cmp|privacy|cookie/i.test(el.outerHTML.slice(0, 600))))
    overlays.push({ ...describe(el), position: s.position, z: s.zIndex, text: text.slice(0, 160), frame: !!frame });
}
const outer = overlays.filter(o => !overlays.some(p => p !== o && p.w * p.h > o.w * o.h && p.x <= o.x && p.y <= o.y && p.x + p.w >= o.x + o.w && p.y + p.h >= o.y + o.h));
const res = performance.getEntriesByType('resource');
const urls = res.map(e => [e.name.slice(0, 400), e.initiatorType, Math.round(e.startTime), Math.round(e.responseEnd), e.transferSize || 0, e.responseStatus || 0]);
const hits = [];
for (const e of res) { try { const u = new URL(e.name); if (u.hostname === location.hostname) continue; if (AD_HOSTS.test(u.hostname) || AD_HOSTS.test(u.hostname + u.pathname)) hits.push(u.hostname); } catch (err) {} }
const html = getComputedStyle(document.documentElement), body = document.body ? getComputedStyle(document.body) : {};
const nav = performance.getEntriesByType('navigation')[0];
return JSON.stringify({
  url: location.href, title: document.title.slice(0, 80), inner: [innerWidth, innerHeight], pageHeight: document.documentElement.scrollHeight, vis: document.visibilityState,
  resources: urls, adRequests: hits.length, adHosts: [...new Set(hits)].sort(),
  visibleAds: ads.map(describe).slice(0, 40), frames: frames.slice(0, 80),
  cmp, overlays: outer.slice(0, 10), cookieBanner: cmp.some(c => c.visible) || outer.length > 0,
  scrollLock: html.overflowY === 'hidden' || body.overflowY === 'hidden' || body.position === 'fixed', htmlClass: document.documentElement.className.slice(0, 160), bodyClass: (document.body && document.body.className || '').slice(0, 160),
  text: (document.body && document.body.innerText || '').length, dom: document.getElementsByTagName('*').length,
  load: nav ? Math.round(nav.loadEventEnd) : null, cookies: document.cookie.split(';').map(c => c.trim().split('=')[0]).filter(Boolean).slice(0, 80),
});
