// After load + settle: an async function body (Kite: callAsyncJavaScript; Chromium: wrapped). Returns a JSON string.
const n = performance.getEntriesByType('navigation')[0] || {};
const r = x => x == null ? null : Math.round(x * 10) / 10;
const paint = name => { const p = performance.getEntriesByName(name)[0]; return p ? r(p.startTime) : null; };
const phases = e => [r(e.startTime), r(e.fetchStart), r(e.domainLookupStart), r(e.domainLookupEnd), r(e.connectStart), r(e.secureConnectionStart), r(e.connectEnd),
  r(e.requestStart), r(e.responseStart), r(e.responseEnd), e.nextHopProtocol || '', e.transferSize || 0, e.encodedBodySize || 0, e.decodedBodySize || 0, e.initiatorType || '',
  e.renderBlockingStatus || '', e.deliveryType || '', String(e.name).slice(0, 300)];
const xb = window.__xb || {};
// Ad hiding outcome: elements hidden (display:none) and ad-like elements still showing (the blocker benchmark's detector).
let hidden = 0, adVisible = 0;
const adLike = '[id^="div-gpt-ad"],[id^="google_ads"],iframe[src*="doubleclick"],iframe[src*="googlesyndication"],ins.adsbygoogle,[class*="ad-slot"],[class*="adslot"],[data-ad-slot],[id*="taboola"],[class*="outbrain"]';
try {
  for (const e of document.body ? document.body.getElementsByTagName('*') : []) if (getComputedStyle(e).display === 'none') hidden++;
  for (const e of document.querySelectorAll(adLike)) { const b = e.getBoundingClientRect(); if (b.width >= 30 && b.height >= 30 && getComputedStyle(e).visibility !== 'hidden') adVisible++; }
} catch (e) {}
return JSON.stringify({
  url: location.href, title: document.title.slice(0, 80), text: (document.body && document.body.innerText || '').length, state: document.readyState, vis: document.visibilityState, visLog: xb.vis || null, focus: document.hasFocus(),
  nav: { type: n.type, redirect: r(n.redirectEnd - n.redirectStart), fetchStart: r(n.fetchStart), dnsStart: r(n.domainLookupStart), dnsEnd: r(n.domainLookupEnd),
    connectStart: r(n.connectStart), tlsStart: r(n.secureConnectionStart), connectEnd: r(n.connectEnd), requestStart: r(n.requestStart), responseStart: r(n.responseStart),
    responseEnd: r(n.responseEnd), domInteractive: r(n.domInteractive), dclStart: r(n.domContentLoadedEventStart), dclEnd: r(n.domContentLoadedEventEnd),
    domComplete: r(n.domComplete), loadStart: r(n.loadEventStart), loadEnd: r(n.loadEventEnd), protocol: n.nextHopProtocol || '', transfer: n.transferSize || 0,
    encoded: n.encodedBodySize || 0, decoded: n.decodedBodySize || 0 },
  fp: paint('first-paint'), fcp: paint('first-contentful-paint'), lcp: xb.lcp || null, long: xb.long || null,
  dom: document.getElementsByTagName('*').length, hidden, adVisible, frames: document.getElementsByTagName('iframe').length, scripts: document.scripts.length,
  resources: performance.getEntriesByType('resource').map(phases),
});
