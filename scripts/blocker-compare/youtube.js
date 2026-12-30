// YouTube / Twitch probe (page world): ad state of the player and promoted items, read once.
// It does not start the player (and a signed-out EU visit has a consent dialog that keeps it
// paused), so it cannot see a pre-roll: for "does YouTube show ads" use youtube-ads.py.
(() => {
  const vis = el => { if (!el) return false; const r = el.getBoundingClientRect(); const s = getComputedStyle(el); return r.width > 20 && r.height > 20 && s.display !== 'none' && s.visibility !== 'hidden'; };
  const q = s => [...document.querySelectorAll(s)];
  const out = { url: location.href, title: document.title.slice(0, 60) };
  if (location.host.includes('youtube')) {
    const player = document.querySelector('#movie_player, .html5-video-player');
    const pr = window.ytInitialPlayerResponse;
    out.playerFound = !!player;
    out.adShowing = player ? player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting') : null;
    out.adModuleChildren = q('.ytp-ad-module *').length;
    out.adPlacements = pr ? (pr.adPlacements ? pr.adPlacements.length : 0) : 'no-response';
    out.playerAds = pr ? (pr.playerAds ? pr.playerAds.length : 0) : 'no-response';
    out.adSlots = pr ? (pr.adSlots ? pr.adSlots.length : 0) : 'no-response';
    const v = document.querySelector('video');
    out.video = v ? { src: !!(v.src || v.currentSrc), duration: Math.round(v.duration || 0), time: Math.round(v.currentTime * 10) / 10, paused: v.paused, readyState: v.readyState } : null;
    out.promoted = q('ytd-ad-slot-renderer, ytd-in-feed-ad-layout-renderer, ytd-promoted-sparkles-web-renderer, ytd-promoted-video-renderer, ytd-display-ad-renderer, ytd-banner-promo-renderer, #masthead-ad, ytd-companion-slot-renderer, ytd-player-legacy-desktop-watch-ads-renderer, ytd-engagement-panel-section-list-renderer[target-id="engagement-panel-ads"]').filter(vis).length;
    out.items = q('ytd-rich-item-renderer, ytd-video-renderer, ytd-compact-video-renderer, yt-lockup-view-model').filter(vis).length;
    out.adRequests = performance.getEntriesByType('resource').filter(e => /\/pagead\/|doubleclick\.net|\/api\/stats\/ads|googleadservices|\/ptracking|get_midroll/.test(e.name)).length;
    out.consent = !!document.querySelector('ytd-consent-bump-v2-lightbox, tp-yt-paper-dialog #consent, form[action*="consent"]');
  } else if (location.host.includes('twitch')) {
    const v = document.querySelector('video');
    out.video = v ? { time: Math.round(v.currentTime * 10) / 10, paused: v.paused, readyState: v.readyState } : null;
    out.adBanner = q('[data-a-target="video-ad-label"], [data-a-target="video-ad-countdown"], .stream-display-ad__wrapper, [data-test-selector="sad-overlay"]').filter(vis).length;
    out.adRequests = performance.getEntriesByType('resource').filter(e => /amazon-adsystem|imasdk|doubleclick|\/ads\/|spade/.test(e.name)).length;
  }
  return JSON.stringify(out);
})()
