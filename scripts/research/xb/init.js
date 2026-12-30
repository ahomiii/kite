// Document start, page world, main frame: the same in every browser.
(() => {
  if (window.__xb) return;
  const xb = window.__xb = { vis: [[0, document.visibilityState]], lcp: null, cls: 0, long: [] };
  try { performance.setResourceTimingBufferSize(6000); } catch (e) {}
  // Never a sound from a measured page (the browsers are muted as well: --mute-audio, _setPageMuted:).
  document.addEventListener('play', e => { try { e.target.muted = true; e.target.volume = 0; } catch (err) {} }, true);
  document.addEventListener('visibilitychange', () => xb.vis.push([Math.round(performance.now()), document.visibilityState]), true);
  try { new PerformanceObserver(l => { for (const e of l.getEntries()) xb.lcp = { t: Math.round(e.startTime), size: e.size, tag: e.element ? e.element.tagName : '', url: (e.url || '').slice(0, 120) }; }).observe({ type: 'largest-contentful-paint', buffered: true }); } catch (e) {}
  try { new PerformanceObserver(l => { for (const e of l.getEntries()) xb.long.push([Math.round(e.startTime), Math.round(e.duration)]); }).observe({ type: 'longtask', buffered: true }); } catch (e) {}
})();
