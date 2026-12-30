// Scrolls through the page (up to 12 screens) and back to the top, so lazy ad slots get their chance.
const pause = ms => new Promise(r => setTimeout(r, ms));
const step = Math.max(400, innerHeight * 0.9);
for (let i = 0; i < 12; i++) {
  if (scrollY + innerHeight >= document.documentElement.scrollHeight - 4) break;
  scrollBy(0, step); await pause(350);
}
scrollTo(0, 0); await pause(300);
return JSON.stringify({ height: document.documentElement.scrollHeight });
