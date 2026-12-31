// One ad page in Firefox or Zen without the remote port (Fandom shows a robot check while it is open): scrolled with the
// wheel, a picture of every screen, counted by eye.   node adsplain.mjs <firefox|zen> <out dir> <url>
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { make, sleep, sh, osa, raise, setWindow, getWindow, here } from './lib.mjs';
const [key, out, url] = process.argv.slice(2), M = join(here, 'mouse');
const b = make(key, { profile: join(out, `profile-${key}`), port: 9268 }); b.plain = true;
const dir = join(out, 'ads', key); mkdirSync(dir, { recursive: true });
b.launch([url]); await sleep(5000); setWindow(b.name, 110, 40, 1280, 860); await sleep(7000); raise(b.name);
const shot = n => { const f = getWindow(b.name), p = join(dir, `${new URL(url).hostname}-${String(n).padStart(2, '0')}.jpg`); sh('screencapture', ['-x', '-t', 'jpg', '-R', f.join(','), p]); };
for (let n = 0; n < 16; n++) { shot(n); sh(M, ['wheel', '1000', '500', '-608']); await sleep(700); }
osa(['tell application "System Events" to key code 119']);   // End: the page's last ad
await sleep(5000); shot(90); sh(M, ['wheel', '1000', '500', '608']); await sleep(1500); shot(91);
await b.quit();
