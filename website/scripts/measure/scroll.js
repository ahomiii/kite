// Step 1 of the page measurement, the same in every browser: scroll through the page so lazy
// ad slots get their chance to load, then return to the top. Sets window.__kiteScroll = 'done'.
(() => {
  try { performance.setResourceTimingBufferSize(20000); } catch (e) {}
  if (window.__kiteScroll) return window.__kiteScroll;
  window.__kiteScroll = 'running';
  const step = Math.round(innerHeight * 0.8);
  let n = 0;
  const timer = setInterval(() => {
    n++;
    const max = Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0) - innerHeight;
    if (n > 14 || scrollY >= max - 2) {
      clearInterval(timer);
      scrollTo(0, 0);
      setTimeout(() => { window.__kiteScroll = 'done'; }, 600);
      return;
    }
    scrollBy(0, step);
  }, 450);
  return 'started';
})()
