// Headless look at candidate pages (no window): how many ads and tracker requests does each
// show in Chrome or Brave with a fresh profile?   node explore.mjs chrome|brave URL...
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { Chromium, APPS, sleep, script, parse, waitLoaded } from './lib.mjs';
const [key, ...urls] = process.argv.slice(2);
const b = new Chromium(key);
const bin = `${APPS[key].app}/Contents/MacOS/${APPS[key].name}`;
const child = spawn(bin, ['--headless=new', '--use-mock-keychain', `--user-data-dir=${b.profile}`, `--remote-debugging-port=${b.port}`, '--no-first-run', '--no-default-browser-check', '--window-size=1280,800',
  '--user-agent=' + (process.env.UA || ''), 'about:blank'].filter(a => a !== '--user-agent='), { stdio: 'ignore' });
try {
  await b.json('/json/version');
  if (key === 'brave') await sleep(45000);
  await b.attach();
  for (const url of urls) {
    await b.navigate(url);
    await sleep(1500);
    await waitLoaded(b, null, 40);
    await sleep(6000);
    if (process.env.SHOT) { const r = await b.session.send('Page.captureScreenshot', { format: 'jpeg', quality: 60 }); (await import('node:fs')).writeFileSync(`${process.env.SHOT}/${key}-${new URL(url).hostname}.jpg`, Buffer.from(r.result.data, 'base64')); }
    await b.js(script('scroll.js'));
    for (let i = 0; i < 40; i++) { if ((await b.js('window.__kiteScroll')) === 'done') break; await sleep(500); }
    await sleep(5000);
    const m = parse(await b.js(script('adcount.js')));
    console.log(JSON.stringify({ browser: key, requested: url, title: m.title, visibleAds: m.visibleAds, first: m.firstScreenAds, adRequests: m.adRequests, hosts: m.adHosts?.length, cookieBanner: m.cookieBanner, resources: m.resources, load: m.load, h: m.pageHeight, ads: (m.ads || []).map(a => `${a.w}x${a.h}@${a.y}`).join(' ') }));
  }
} finally {
  b.session?.close(); child.kill('SIGTERM'); await sleep(1500); rmSync(b.profile, { recursive: true, force: true });
}
