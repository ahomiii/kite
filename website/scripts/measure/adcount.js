// Step 2 of the page measurement, the same in every browser (page world, read-only, no network).
// Returns a JSON string:
//   adRequests   requests to ad and tracker hosts that loaded in the top frame (Resource Timing)
//   adHosts      the distinct hosts among them
//   visibleAds   ad frames and ad widgets that are on the page with a visible size of 50 x 50 or more
//   cookieBanner a consent banner is showing
(() => {
  const AD_HOSTS = /(^|\.)(doubleclick\.net|googlesyndication\.com|googleadservices\.com|adservice\.google\.[a-z.]+|google-analytics\.com|googletagmanager\.com|googletagservices\.com|amazon-adsystem\.com|criteo\.(com|net)|taboola\.com|outbrain\.com|adform\.net|rubiconproject\.com|pubmatic\.com|openx\.net|adnxs\.com|casalemedia\.com|smartadserver\.com|gemius\.pl|hotjar\.com|scorecardresearch\.com|quantserve\.com|quantcount\.com|moatads\.com|adsrvr\.org|teads\.tv|connect\.facebook\.net|facebook\.com\/tr|bat\.bing\.com|clarity\.ms|yandex\.ru\/(metrika|watch)|mc\.yandex\.ru|an\.yandex\.ru|onetag-sys\.com|3lift\.com|sharethrough\.com|media\.net|yieldmo\.com|lijit\.com|sovrn\.com|indexww\.com|bidswitch\.net|smaato\.net|adition\.com|everesttech\.net|demdex\.net|omtrdc\.net|chartbeat\.(com|net)|newrelic\.com|nr-data\.net|sentry\.io|sentry-cdn\.com|bugsnag\.com|doubleverify\.com|adsafeprotected\.com|imasdk\.googleapis\.com|analytics\.tiktok\.com|snap\.licdn\.com|ads\.linkedin\.com|ads-twitter\.com|ct\.pinterest\.com|mgid\.com|exoclick\.com|cookielaw\.org|onetrust\.com|cookiebot\.com|consensu\.org|privacy-mgmt\.com|quantcast\.com|id5-sync\.com|liadm\.com|crwdcntrl\.net|bluekai\.com|krxd\.net|rlcdn\.com|agkn\.com|tapad\.com|adsymptotic\.com|33across\.com|gumgum\.com|triplelift\.com|yahoo\.com\/(p|sync)|ads\.yahoo\.com|advertising\.com|contextweb\.com|btloader\.com|permutive\.(com|app)|parsely\.com|mookie1\.com|turn\.com|zemanta\.com|amplitude\.com|segment\.(io|com)|mxpnl\.com|branch\.io|optimizely\.com|pbxai\.com|a-mo\.net|aniview\.com|primis\.tech|connatix\.com|jwpltx\.com|adthrive\.com|mediavine\.com|ezoic\.(com|net)|ezodn\.com|nitropay\.com|pub\.network|freestar\.com|venatusmedia\.com|adlightning\.com|confiant-integrations\.net|fwmrm\.net|springserve\.com|spotxchange\.com|flashtalking\.com|serving-sys\.com|2mdn\.net|adtrafficquality\.google|app\.link|iasds01\.com|omnitagjs\.com|seedtag\.com|richaudience\.com|e-planning\.net|stackadapt\.com|simpli\.fi|bidr\.io|dotomi\.com|undertone\.com|kargo\.com|minutemedia-prebid\.com|ad\.gt|intentiq\.com|uidapi\.com|pippio\.com|brandmetrics\.com|cxense\.com|piano\.io|tinypass\.com|zeotap\.com|eyeota\.net|exelator\.com|creativecdn\.com|rtbhouse\.com|adkernel\.com|yieldlab\.net|emxdgt\.com|inmobi\.com|vidazoo\.com|unrulymedia\.com|smilewanted\.com|4dex\.io|adgrx\.com|geoedge\.be|hadron\.ad\.gt|ingest\.sentry\.io|privacymanager\.io|sp-prod\.net|sourcepoint|fundingchoicesmessages\.google\.com|pagead2|securepubads)/i;
  const AD_FRAME = /google_ads_iframe|doubleclick\.net|googlesyndication\.com|safeframe|amazon-adsystem|adnxs\.com|criteo|taboola|outbrain|teads|pubmatic|rubiconproject|openx\.net|adform|smartadserver|adsrvr|connatix|primis|aniview|vidazoo|\/ads?[\/?_.-]|[_-]ads?[_-]|^ad[_-]/i;
  const AD_WIDGETS = ['ins.adsbygoogle[data-ad-status="filled"]', '.trc_related_container', '[id^="taboola-"] .trc_rbox', '.OUTBRAIN[data-widget-id]', '.OB-REACT-WRAPPER',
    '[data-google-query-id]', 'amp-ad', '.cnx-main-container', '[id^="primis"]', '.vdb_player'];
  const CMP = ['#onetrust-banner-sdk', '#onetrust-consent-sdk .ot-sdk-container', '#CybotCookiebotDialog', '.qc-cmp2-container', '#qc-cmp2-ui',
    '#didomi-host .didomi-popup-container', '#didomi-notice', '.fc-consent-root', '#usercentrics-root', '[id^="sp_message_container"]', '#cmpbox',
    '.cky-consent-container', '#cookie-law-info-bar', '.cc-window', '#cookie-notice', '#cookieConsent', '.cookie-consent', '#gdpr-consent',
    '.cmp-root', '#cmp-app-container', '.truste_box_overlay', '#truste-consent-track', '#iubenda-cs-banner', '.osano-cm-dialog',
    '.cmplz-cookiebanner', '#BorlabsCookieBox', '#consent-banner', '[aria-label*="cookie" i][role="dialog"]',
    '[class*="cookie-banner"]', '[id*="cookie-banner"]', '[class*="CookieBanner"]', '[class*="consent-banner"]', '.gdpr-banner', '#gdpr',
    '[data-tracking-opt-in-overlay]', '[class*="NN0_TB_DIsNmMHgJWgT7U"]'];
  const visible = (el, minW, minH) => {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect();
    if (r.width < minW || r.height < minH) return false;
    for (let p = el; p; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (s.display === 'none' || s.visibility === 'hidden' || +s.opacity === 0) return false;
    }
    return true;
  };
  const ads = [];
  const inside = el => ads.some(a => a !== el && (a.contains(el) || el.contains(a)));
  for (const f of document.querySelectorAll('iframe')) {
    const sig = [f.id, f.name, f.getAttribute('src') || '', f.title, f.getAttribute('aria-label') || ''].join(' ');
    if (!AD_FRAME.test(sig) && !/advertisement|3rd party ad/i.test(f.title + ' ' + (f.getAttribute('aria-label') || ''))) continue;
    if (visible(f, 50, 50) && !inside(f)) ads.push(f);
  }
  for (const sel of AD_WIDGETS) {
    let nodes = [];
    try { nodes = document.querySelectorAll(sel); } catch (e) {}
    for (const n of nodes) if (visible(n, 50, 50) && !inside(n)) ads.push(n);
  }
  const top = scrollY;
  const describe = el => {
    const r = el.getBoundingClientRect();
    return { tag: el.tagName.toLowerCase(), id: (el.id || el.className || '').toString().slice(0, 60), x: Math.round(r.left), y: Math.round(r.top + top), w: Math.round(r.width), h: Math.round(r.height) };
  };
  const res = performance.getEntriesByType('resource');
  const hits = [];
  for (const e of res) {
    try {
      const u = new URL(e.name);
      if (u.hostname === location.hostname) continue;
      if (AD_HOSTS.test(u.hostname) || AD_HOSTS.test(u.hostname + u.pathname)) hits.push(u.hostname);
    } catch (err) {}
  }
  const thirdParty = new Set();
  const site = location.hostname.split('.').slice(-2).join('.');
  for (const e of res) { try { const h = new URL(e.name).hostname; if (!h.endsWith(site)) thirdParty.add(h); } catch (err) {} }
  const nav = performance.getEntriesByType('navigation')[0];
  const banner = CMP.some(sel => { try { return [...document.querySelectorAll(sel)].some(n => visible(n, 100, 40)); } catch (e) { return false; } });
  return JSON.stringify({
    url: location.href, title: document.title.slice(0, 80),
    inner: [innerWidth, innerHeight], pageHeight: document.documentElement.scrollHeight,
    resources: res.length, thirdPartyHosts: thirdParty.size,
    adRequests: hits.length, adHosts: [...new Set(hits)].sort(),
    visibleAds: ads.length, firstScreenAds: ads.filter(a => { const r = a.getBoundingClientRect(); return r.top + top < innerHeight && r.bottom + top > 0; }).length,
    ads: ads.map(describe).slice(0, 40),
    cookieBanner: banner,
    load: nav ? Math.round(nav.loadEventEnd - nav.startTime) : null,
    dcl: nav ? Math.round(nav.domContentLoadedEventEnd - nav.startTime) : null,
    scroll: window.__kiteScroll || null,
  });
})()
