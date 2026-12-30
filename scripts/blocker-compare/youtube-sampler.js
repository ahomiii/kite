// YouTube ad sampler (page world). Installed right after a watch / Shorts page loads; samples
// the player four times a second and keeps a summary in window.__kiteYT. Read it back with
// `JSON.stringify(window.__kiteYT.report())`. Used by youtube-ads.py (Kite) and youtube-brave.mjs.
//
// An ad is counted when the player itself says so, by any of:
//   ad-showing / ad-interrupting   the player's own classes while an ad break runs
//   ssap-ad                        "stats for nerds" reports a server-stitched ad segment
//   ad-ui                          a visible ad overlay inside the player (skip button, ad badge, countdown)
//   is-ad                          the playing item is not the page's video and is flagged as an ad
// Reported apart, as evidence (not a verdict): ad placements left in the player response,
// ad pings in Resource Timing, the anti-adblock wall, player errors, and how long the content
// took to start and how far it played.
(() => {
  if (window.__kiteYT) return 'installed';
  const visible = el => {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) return false;
    const s = getComputedStyle(el);
    return s.display !== 'none' && s.visibility !== 'hidden' && +s.opacity !== 0;
  };
  const AD_UI = ['.ytp-ad-player-overlay', '.ytp-ad-player-overlay-layout', '.ytp-skip-ad-button', '.ytp-ad-skip-button-container',
    '.ytp-ad-skip-button-modern', '.ytp-ad-preview-container', '.ytp-ad-badge', '.ytp-ad-simple-ad-badge', '.ytp-ad-duration-remaining',
    '.ytp-ad-visit-advertiser-button', '.ytp-ad-persistent-progress-bar-container', '.ytp-ad-message-container',
    '.ytp-ad-player-overlay-instream-info', '.ytp-ad-survey', '.ytp-ad-action-interstitial', '.ytp-ad-overlay-container .ytp-ad-overlay-slot > *',
    '.ytp-ad-image-overlay', '.ytp-ad-text-overlay', '.ytp-ad-avatar-lockup-card', 'ad-badge-view-model'];
  const WALL = ['ytd-enforcement-message-view-model', 'tp-yt-paper-dialog ytd-enforcement-message-view-model', '#error-screen ytd-enforcement-message-view-model'];
  const PAGE_ADS = ['ytd-ad-slot-renderer', 'ytd-in-feed-ad-layout-renderer', 'ytd-promoted-sparkles-web-renderer', 'ytd-promoted-video-renderer',
    'ytd-display-ad-renderer', 'ytd-banner-promo-renderer', '#masthead-ad', 'ytd-companion-slot-renderer', 'ytd-action-companion-ad-renderer',
    'ytd-player-legacy-desktop-watch-ads-renderer', '#player-ads > *', 'ytd-search-pyv-renderer', 'ytd-statement-banner-renderer',
    'ytd-engagement-panel-section-list-renderer[target-id="engagement-panel-ads"]', 'ytd-video-masthead-ad-v3-renderer',
    'ytd-primetime-promo-renderer', 'ytd-brand-video-singleton-renderer', 'ytd-brand-video-shelf-renderer', 'ytm-promoted-sparkles-web-renderer',
    'ytd-reel-video-renderer ytd-ad-slot-renderer', 'ad-slot-renderer', '.ytwReelsPlayerOverlayLayoutViewModelHostSponsored',
    '.ytd-rich-item-renderer ytd-ad-inline-playback-meta-block', 'feed-ad-metadata-view-model', 'ytd-ad-inline-playback-renderer'];
  const fresh = () => ({
    t0: performance.now(), samples: 0, adSamples: 0, adMs: 0, signals: {}, firstAdMs: null, firstContentMs: null,
    played: 0, lastTime: null, contentTime: 0, wall: false, error: null, playability: null, bufferingMs: 0, mismatch: 0, timeline: [],
  });
  const st = window.__kiteYT = fresh();
  // A new video in the same document (an in-page navigation): start counting again.
  st.reset = () => { Object.assign(st, fresh()); return 'reset'; };
  const pageVideoId = () => new URLSearchParams(location.search).get('v') || (location.pathname.match(/\/(?:shorts|embed|live)\/([\w-]{6,})/) || [])[1] || null;
  let last = performance.now();
  const tick = () => {
    const nowAbs = performance.now(), now = Math.round(nowAbs - st.t0), dt = nowAbs - last; last = nowAbs;
    const p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
    const v = (p && p.querySelector('video')) || document.querySelector('video');
    st.samples++;
    if (!p) return;
    let stats = null, data = null, response = null, state = null;
    try { stats = p.getStatsForNerds && p.getStatsForNerds(); } catch (e) {}
    try { data = p.getVideoData && p.getVideoData(); } catch (e) {}
    try { response = p.getPlayerResponse && p.getPlayerResponse(); } catch (e) {}
    try { state = p.getPlayerState && p.getPlayerState(); } catch (e) {}
    const signals = [];
    const cls = ' ' + p.className + ' ';
    if (cls.includes(' ad-showing ')) signals.push('ad-showing');
    if (cls.includes(' ad-interrupting ')) signals.push('ad-interrupting');
    if (stats && /^SSAP, AD/.test(stats.debug_info || '')) signals.push('ssap-ad');
    for (const sel of AD_UI) { let el = null; try { el = p.querySelector(sel); } catch (e) {} if (visible(el)) { signals.push('ad-ui:' + sel); break; } }
    const want = pageVideoId();
    if (data && data.video_id && want && data.video_id !== want && (data.isAd || cls.includes(' ad-'))) signals.push('is-ad');
    // After a click on another video the old one keeps playing for a moment: only the page's video counts.
    const current = !want || !data || !data.video_id || data.video_id === want;
    const playing = v && !v.paused && v.readyState >= 2 && current;
    if (signals.length) {
      st.adSamples++; st.adMs += dt;
      if (st.firstAdMs === null) st.firstAdMs = now;
      for (const s of signals) st.signals[s] = (st.signals[s] || 0) + 1;
      st.lastTime = null;
    } else if (playing && v.currentTime > 0.3) {
      if (st.firstContentMs === null) st.firstContentMs = now;
      // Seconds of content that really played: forward steps between samples (a seek is not playback).
      if (st.lastTime !== null && v.currentTime > st.lastTime && v.currentTime - st.lastTime < 2) st.played += v.currentTime - st.lastTime;
      st.lastTime = st.contentTime = v.currentTime;
      // The element plays something whose length is not the page video's: a stitched or swapped-in item.
      const length = response && response.videoDetails && +response.videoDetails.lengthSeconds;
      const live = response && response.videoDetails && response.videoDetails.isLiveContent;
      if (length && !live && isFinite(v.duration) && Math.abs(v.duration - length) > 5) st.mismatch++;
    }
    if (state === 3) st.bufferingMs += dt;
    if (!st.wall) for (const sel of WALL) if (visible(document.querySelector(sel))) { st.wall = true; break; }
    const err = p.querySelector('.ytp-error');
    if (visible(err)) st.error = (err.innerText || 'player error').trim().replace(/\s+/g, ' ').slice(0, 160);
    const status = response && response.playabilityStatus && response.playabilityStatus.status;
    if (status && status !== 'OK') st.playability = status + ': ' + (response.playabilityStatus.reason || '').slice(0, 120);
    const mark = (signals[0] || (playing ? 'play' : 'idle')) + (state === 3 ? '+buffering' : '');
    const prev = st.timeline[st.timeline.length - 1];
    if (!prev || prev[1] !== mark) { if (st.timeline.length < 60) st.timeline.push([now, mark]); }
  };
  st.timer = setInterval(tick, 250);
  st.report = () => {
    const p = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
    const v = (p && p.querySelector('video')) || document.querySelector('video');
    let response = null, data = null;
    try { response = p.getPlayerResponse(); } catch (e) {}
    try { data = p.getVideoData(); } catch (e) {}
    const entries = performance.getEntriesByType('resource').map(e => e.name);
    const count = re => entries.filter(n => re.test(n)).length;
    const pageAds = [];
    for (const sel of PAGE_ADS) { let nodes = []; try { nodes = document.querySelectorAll(sel); } catch (e) {} for (const n of nodes) if (visible(n)) { pageAds.push(sel); break; } }
    return {
      url: location.href, title: document.title.slice(0, 70), watchedMs: Math.round(performance.now() - st.t0),
      player: !!p, videoId: data && data.video_id, samples: st.samples,
      ad: st.adSamples > 0, adMs: Math.round(st.adMs), firstAdMs: st.firstAdMs, signals: st.signals,
      firstContentMs: st.firstContentMs, contentPlayed: Math.round(st.played * 10) / 10,
      contentTime: Math.round(st.contentTime * 10) / 10, bufferingMs: Math.round(st.bufferingMs), durationMismatch: st.mismatch,
      video: v ? { time: Math.round(v.currentTime * 10) / 10, duration: Math.round(v.duration || 0), paused: v.paused, readyState: v.readyState, muted: v.muted } : null,
      wall: st.wall, error: st.error, playability: st.playability || null,
      response: response ? { adPlacements: (response.adPlacements || []).length, adSlots: (response.adSlots || []).length, playerAds: (response.playerAds || []).length,
        length: response.videoDetails && +response.videoDetails.lengthSeconds, adBreakHeartbeat: !!response.adBreakHeartbeatParams } : null,
      pageAds,
      requests: { total: entries.length, statsAds: count(/\/api\/stats\/ads/), pagead: count(/\/pagead\/(?!id\b)/), doubleclick: count(/doubleclick\.net/),
        activeview: count(/\/pcs\/activeview|\/activeview\?/), adHost: count(/googleadservices|googlesyndication|innovid|\/get_midroll_info/), videoplayback: count(/googlevideo\.com\/videoplayback/) },
      timeline: st.timeline,
    };
  };
  return 'installed';
})()
