// Breakage probe (page world): does the page's working UI exist? Run with the blocker on and off and compare.
(() => {
  const vis = el => { const r = el.getBoundingClientRect(); const s = getComputedStyle(el); return r.width > 4 && r.height > 4 && s.display !== 'none' && s.visibility !== 'hidden'; };
  const q = s => [...document.querySelectorAll(s)];
  return JSON.stringify({
    url: location.href.slice(0, 90), title: document.title.slice(0, 50),
    inputs: q('input:not([type=hidden]), textarea, select').filter(vis).length,
    password: q('input[type=password]').length,
    buttons: q('button, [role=button], input[type=submit]').filter(vis).length,
    iframes: q('iframe').filter(vis).length,
    videos: q('video').length, canvas: q('canvas').filter(vis).length,
    text: document.body ? document.body.innerText.length : 0,
    scrollLocked: getComputedStyle(document.documentElement).overflow === 'hidden' || (document.body && getComputedStyle(document.body).overflow === 'hidden'),
  });
})()
