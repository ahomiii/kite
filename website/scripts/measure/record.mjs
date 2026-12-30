// Screen recordings of a launch: the app starts and opens the first site, in one take.
//   node record.mjs <out dir> <bench dir with profiles.json> [takes=3] [browsers=kite,safari]
// For each take: start a 60 fps full-screen recording (ffmpeg, avfoundation), wait 2 s, let
// `marker` flip its square and run `open` in the same instant, wait for the page, read the page's
// own timings, stop the recording. Writes <out>/<browser>-<n>.mov and a line in <out>/takes.jsonl.
import { spawn } from 'node:child_process';
import { appendFileSync, mkdirSync, readFileSync } from 'node:fs';
import { make, sleep, parse, sh, watchWindow, waitLoaded, setWindow, here } from './lib.mjs';
import { join } from 'node:path';

const [out, benchDir, takesArg, browsersArg] = process.argv.slice(2);
const MARKER = process.env.MARKER || join(here, 'marker');
const FFMPEG = process.env.FFMPEG || '/opt/homebrew/bin/ffmpeg';
const SCREEN = process.env.SCREEN_DEVICE || '3';          // "Capture screen 0" in `ffmpeg -f avfoundation -list_devices true -i ""`
const FRAME = (process.env.FRAME || '156,110,1200,770').split(',').map(Number);
const URL0 = process.env.SITE || 'https://edition.cnn.com/';
const profiles = JSON.parse(readFileSync(`${benchDir}/profiles.json`, 'utf8'));
mkdirSync(out, { recursive: true });
const TIMING = `JSON.stringify((() => { const n = performance.getEntriesByType('navigation')[0]; const p = performance.getEntriesByName('first-contentful-paint')[0];
  return { url: location.href, origin: performance.timeOrigin, load: n ? n.loadEventEnd : 0, dcl: n ? n.domContentLoadedEventEnd : 0, fcp: p ? p.startTime : null }; })())`;

for (const key of (browsersArg || 'kite,safari').split(',')) {
  const b = make(key, profiles[key]);
  // Once, off the record: put the window where the recording expects it; the app reopens it there.
  { const seen = watchWindow(b.name, 40); b.launch([URL0]); await seen; await sleep(4000); setWindow(b.name, ...FRAME); await sleep(1500); await b.quit(); await sleep(4000); }
  for (let take = 1; take <= (+takesArg || 3); take++) {
    const file = `${out}/${key}-${take}.mov`;
    const rec = spawn(FFMPEG, ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'avfoundation', '-framerate', '60', '-capture_cursor', '0', '-pixel_format', 'nv12', '-i', `${SCREEN}:none`,
      '-c:v', 'h264_videotoolbox', '-b:v', '40M', '-realtime', '1', file], { stdio: ['pipe', 'ignore', 'inherit'] });
    await sleep(3000);
    const seen = watchWindow(b.name, 40);
    const marker = spawn(MARKER, ['2', '25', ...b.launchArgs([URL0])]);
    let text = '';
    marker.stdout.on('data', d => { text += d; });
    const win = await seen;
    const t0 = +(text.match(/t0 ([\d.]+)/) || [])[1] * 1000;
    const line = { browser: key, take, file, at: new Date().toISOString(), loadavg: sh('sysctl', ['-n', 'vm.loadavg']).stdout.trim(), t0, windowMs: win ? Math.round(win.time * 1000 - t0) : null, frame: win?.frame };
    await sleep(key === 'safari' ? 12000 : 9000);            // the page loads on camera, untouched
    rec.stdin.write('q');                                    // stop recording before anything else opens
    await new Promise(r => rec.on('close', r));
    try {
      await b.attach(new URL(URL0).hostname);
      await waitLoaded(b, null, 20);
      const t = parse(await b.js(TIMING));
      if (t && typeof t === 'object') Object.assign(line, { loadedMs: t.load ? Math.round(t.origin + t.load - t0) : null, dclMs: Math.round(t.origin + t.dcl - t0), fcpMs: t.fcp ? Math.round(t.origin + t.fcp - t0) : null, navStartMs: Math.round(t.origin - t0) });
      else line.error = String(t).slice(0, 200);
    } catch (e) { line.error = String(e).slice(0, 200); }
    appendFileSync(`${out}/takes.jsonl`, JSON.stringify(line) + '\n');
    console.log(JSON.stringify(line));
    marker.kill();
    await b.quit();
    await sleep(5000);
  }
}
