// Screenshots of Kite itself for the website, from a clean profile (no personal tabs).
//   node kite-shots.mjs <out dir>
// Opens well-known pages, puts them in colour-coded tab groups through Kite's own agent API,
// and captures the window in the Horizontal and the Vertical layout. Then connects an agent
// named "Claude Code" with "Show agents' tabs" on and captures its tab group, the bar Kite shows
// while an agent works, and Settings > AI agents with the activity list.
import { mkdirSync } from 'node:fs';
import { Kite, sleep, sh, watchWindow, setWindow, raise, TOOL } from './lib.mjs';

const out = process.argv[2];
mkdirSync(out, { recursive: true });
const FRAME = [116, 60, 1280, 820];
const windowId = name => { const f = sh(TOOL, ['wait', name, '5']).stdout.trim().split('\t'); return f[6]; };
const shot = (name, file) => { raise(name); sh('screencapture', ['-x', '-o', '-l', windowId(name), `${out}/${file}`]); console.log('shot', file); };
const json = t => { try { return JSON.parse(t); } catch (e) { return t; } };

const TABS = [
  ['https://en.wikipedia.org/wiki/Kite', 'Reading', 'blue'],
  ['https://www.theverge.com/', 'Reading', 'blue'],
  ['https://www.wired.com/', 'Reading', 'blue'],
  ['https://github.com/WebKit/WebKit', 'Work', 'green'],
  ['https://developer.apple.com/documentation/webkit', 'Work', 'green'],
  ['https://www.speedtest.net/', 'Later', 'orange'],
  ['https://weather.com/', 'Later', 'orange'],
];

// 1. Layouts, with tab groups. The agent bar is off so the window looks as it does without agents.
{
  const k = new Kite({ args: ['-interface', 'brave'] });
  k.client = 'Website screenshots';
  const seen = watchWindow('Kite', 40);
  k.launch(['https://www.apple.com/mac/']);
  await seen; await sleep(25000);                      // first launch compiles the filter lists
  setWindow('Kite', ...FRAME);
  for (const [url] of TABS) { console.log(await k.call('new_tab', { url, for_user: true, background: true, timeout: 25 })); await sleep(1500); }
  await sleep(6000);
  const tabs = await k.tabs();
  console.log(tabs.map(t => `${t.id} ${t.url}`).join('\n'));
  const groups = {};
  for (const [url, title, color] of TABS) {
    const tab = tabs.find(t => (t.url || '').includes(new URL(url).hostname.replace(/^www\./, '')));
    if (tab) (groups[title] ||= { color, tabs: [] }).tabs.push(tab.id);
  }
  for (const [title, g] of Object.entries(groups)) console.log(await k.call('tab_groups', { action: 'create', tabs: g.tabs, title, color: g.color }));
  const wiki = tabs.find(t => (t.url || '').includes('wikipedia'));
  if (wiki) console.log(await k.call('switch_tab', { tab: wiki.id }));
  await sleep(3000);
  setWindow('Kite', ...FRAME);
  await sleep(1500);
  shot('Kite', 'layout-horizontal.png');
  console.log(await k.call('settings_set', { key: 'interface', value: 'arc' }));
  await sleep(4000);
  setWindow('Kite', ...FRAME);
  await sleep(2000);
  shot('Kite', 'layout-vertical.png');
  await k.quit();
  await sleep(3000);
}

// 2. Agents: tabs shown in a group named after the agent, the bar, and the activity list.
for (const layout of ['arc', 'brave']) {
  const k = new Kite({ args: ['-interface', layout, '-agentTabsVisible', 'YES'] });
  k.extra = k.extra.filter(a => a !== '-agentNotice' && a !== 'NO');
  k.launchArgs = urls => ['-n', '-a', k.app, ...urls, '--args', '-KiteDataDir', k.profile, '-agentPort', String(k.port), '-restoreSession', 'NO', '-interface', layout, '-agentTabsVisible', 'YES'];
  k.client = 'Claude Code';
  const seen = watchWindow('Kite', 40);
  k.launch(['https://en.wikipedia.org/wiki/Kite']);
  await seen; await sleep(25000);
  setWindow('Kite', ...FRAME);
  console.log(await k.call('new_tab', { url: 'https://www.theverge.com/', for_user: true, background: true, timeout: 25 }));
  // The agent's own work: three tabs of its own (no for_user), which Kite puts in its group.
  for (const url of ['https://www.speedtest.net/', 'https://edition.cnn.com/', 'https://github.com/WebKit/WebKit']) { console.log((await k.call('new_tab', { url, timeout: 25 })).slice(0, 200)); await sleep(1200); }
  await k.call('get_text', {});
  await k.call('screenshot', {});
  await sleep(4000);
  setWindow('Kite', ...FRAME);
  await sleep(1500);
  shot('Kite', `agents-tabs-${layout === 'arc' ? 'vertical' : 'horizontal'}.png`);
  if (layout === 'arc') {
    console.log(await k.call('new_tab', { url: 'kite://settings#agents', for_user: true }));
    sh('open', ['-a', k.app, 'kite://settings#agents']);
    await sleep(3500);
    shot('Kite', 'agents-settings.png');
  }
  await k.quit();
  await sleep(3000);
}
