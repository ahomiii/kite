// Page-world measurement shared by the Kite (agent API) and Brave (CDP) drivers.
// Returns a JSON string: ad/tracker resources that loaded, visible ad slots,
// visible cookie banners, test-page scores, timing. No network, read-only.
(() => {
  const AD_HOSTS = /(^|\.)(doubleclick\.net|googlesyndication\.com|googleadservices\.com|adservice\.google\.[a-z.]+|google-analytics\.com|googletagmanager\.com|googletagservices\.com|amazon-adsystem\.com|criteo\.(com|net)|taboola\.com|outbrain\.com|adform\.net|rubiconproject\.com|pubmatic\.com|openx\.net|adnxs\.com|casalemedia\.com|smartadserver\.com|gemius\.pl|hotjar\.com|scorecardresearch\.com|quantserve\.com|quantcount\.com|moatads\.com|adsrvr\.org|teads\.tv|connect\.facebook\.net|facebook\.com\/tr|bat\.bing\.com|clarity\.ms|yandex\.ru\/(metrika|watch)|mc\.yandex\.ru|an\.yandex\.ru|adverticum\.net|ad\.depo\.hu|hirdetes|adocean\.pl|onetag-sys\.com|3lift\.com|sharethrough\.com|media\.net|yieldmo\.com|lijit\.com|sovrn\.com|indexww\.com|bidswitch\.net|smaato\.net|adition\.com|everesttech\.net|demdex\.net|omtrdc\.net|chartbeat\.(com|net)|newrelic\.com|nr-data\.net|sentry\.io|sentry-cdn\.com|bugsnag\.com|doubleverify\.com|adsafeprotected\.com|imasdk\.googleapis\.com|tiktok\.com\/i18n\/pixel|analytics\.tiktok\.com|snap\.licdn\.com|ads\.linkedin\.com|static\.ads-twitter\.com|ads-twitter\.com|pinimg\.com\/ct|ct\.pinterest\.com|adskeeper|mgid\.com|propellerads|popads\.net|exoclick\.com|juicyads\.com|trafficjunky|cookielaw\.org|onetrust\.com|cookiebot\.com|consensu\.org|privacy-mgmt\.com|quantcast\.com)/i;
  const AD_SELECTORS = ['ins.adsbygoogle', '[id^="div-gpt-ad"]', '[id^="google_ads_iframe"]', 'iframe[id^="google_ads"]', '[data-google-query-id]',
    '[id*="taboola"]', '[class*="taboola"]', '.OUTBRAIN', '[data-widget-id][class*="outbrain"]', '[id^="adocean"]', '[class^="adverticum"]',
    '[id^="ad-"]', '[id^="ad_"]', '[class*="ad-slot"]', '[class*="adslot"]', '[class*="ad-container"]', '[class*="ad-wrapper"]', '[class*="advert"]',
    '[class*="sponsor"]', '[data-ad]', '[data-ad-slot]', '[data-adunit]', 'amp-ad', 'iframe[src*="ads"]', 'iframe[src*="doubleclick"]',
    'ytd-ad-slot-renderer', 'ytd-in-feed-ad-layout-renderer', 'ytd-promoted-sparkles-web-renderer', '.ytp-ad-module .ytp-ad-player-overlay',
    'shreddit-ad-post', '[data-testid="ad"]', '.promotedlink'];
  const CMP_SELECTORS = ['#onetrust-banner-sdk', '#onetrust-consent-sdk .ot-sdk-container', '#CybotCookiebotDialog', '.qc-cmp2-container', '#qc-cmp2-ui',
    '#didomi-host .didomi-popup-container', '#didomi-notice', '.fc-consent-root', '#usercentrics-root', '[id^="sp_message_container"]', '#cmpbox',
    '.cky-consent-container', '#cookie-law-info-bar', '.cc-window', '#cookie-notice', '#cookieConsent', '.cookie-consent', '#gdpr-consent',
    '.cmp-root', '#cmp-app-container', '.truste_box_overlay', '#truste-consent-track', '#iubenda-cs-banner', '.osano-cm-dialog',
    '#ccc', '.cmplz-cookiebanner', '#BorlabsCookieBox', '.t-consentPrompt', '#consent-banner', '[aria-label*="cookie" i][role="dialog"]',
    '[class*="cookie-banner"]', '[id*="cookie-banner"]', '[class*="CookieBanner"]', '[class*="consent-banner"]', '#sncmp-banner', '.sn-b-def',
    '#adnet-cmp', '.gdpr-banner', '#gdpr'];
  const visible = el => {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 30 || r.height < 20) return false;
    const s = getComputedStyle(el);
    if (s.display === 'none' || s.visibility === 'hidden' || +s.opacity === 0) return false;
    for (let p = el.parentElement; p; p = p.parentElement) {
      const ps = getComputedStyle(p);
      if (ps.display === 'none' || ps.visibility === 'hidden') return false;
    }
    return true;
  };
  const count = sels => {
    const seen = new Set(); const hits = [];
    for (const sel of sels) {
      let nodes = [];
      try { nodes = document.querySelectorAll(sel); } catch (e) {}
      for (const n of nodes) {
        if (seen.has(n)) continue;
        // count the outermost matching element only
        let outer = false;
        for (let p = n.parentElement; p; p = p.parentElement) if (seen.has(p)) { outer = true; break; }
        if (outer) continue;
        if (visible(n)) { seen.add(n); hits.push(sel); }
      }
    }
    return hits;
  };
  const res = performance.getEntriesByType('resource');
  const leaked = [];
  for (const e of res) {
    try {
      const u = new URL(e.name);
      if (AD_HOSTS.test(u.hostname) || AD_HOSTS.test(u.hostname + u.pathname)) leaked.push(u.hostname);
    } catch (e) {}
  }
  const nav = performance.getEntriesByType('navigation')[0];
  const out = {
    url: location.href,
    title: document.title.slice(0, 80),
    resources: res.length,
    adResources: leaked.length,
    adHosts: [...new Set(leaked)].slice(0, 25),
    visibleAds: count(AD_SELECTORS).length,
    visibleAdSelectors: [...new Set(count(AD_SELECTORS))].slice(0, 15),
    cookieBanner: count(CMP_SELECTORS).length > 0,
    cookieSelectors: [...new Set(count(CMP_SELECTORS))].slice(0, 5),
    load: nav ? Math.round(nav.loadEventEnd - nav.startTime) : null,
    dcl: nav ? Math.round(nav.domContentLoadedEventEnd - nav.startTime) : null,
    bodyText: (document.body ? document.body.innerText.length : 0),
  };
  // Test-page scores.
  const text = s => { const e = document.querySelector(s); return e ? e.innerText.trim().replace(/\s+/g, ' ').slice(0, 300) : null; };
  if (location.host === 'adblock-tester.com') out.score = text('.final-score') || text('.final-score-value');
  if (location.host === 'adblock.turtlecute.org') out.score = text('#adb_test_r') || text('#m_test');
  if (location.host.endsWith('canyoublockit.com')) {
    out.score = 'ad iframes visible: ' + [...document.querySelectorAll('iframe')].filter(visible).filter(f => !/youtube|vimeo/.test(f.src)).length
      + ', adsbygoogle visible: ' + [...document.querySelectorAll('ins.adsbygoogle')].filter(visible).length;
  }
  return JSON.stringify(out);
})()
