'use strict';
const params = new URLSearchParams(location.search);
const standalone = params.get('mode') === 'import';
const inWindow = document.documentElement.classList.contains('inWindow');
const pages = standalone ? ['import'] : ['welcome', 'layout', 'color', 'import', 'performance', 'agents', 'analytics'];
const call = (name, args) => kite.call('onboarding.' + name, args);
const body = $('#importBody'),
  primary = $('#primary'),
  secondary = $('#secondary');
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
let current = pages[0],
  state = {},
  ready = false,
  busy = false,
  accepted = false;
let browsers = [],
  picked = null,
  profiles = [],
  selected = [],
  report = null,
  phase = 'pick',
  lockedByMacOS = false,
  filterText = '';
let options = new Set(),
  passwords = {},
  activeType = '';
let fraction = 0, reads = new Map();
const typeNames = {
  bookmarks: 'Bookmarks',
  history: 'History',
  passwords: 'Passwords',
  cookies: 'Signed-in accounts',
  settings: 'Settings',
  readingList: 'Reading list',
  spaces: 'Spaces and pinned tabs'
};
function error(message) {
  const el = $('#error');
  el.textContent = message || '';
  el.hidden = !message;
}
function lead(text) {
  const el = $('#importLead');
  el.textContent = text || '';
  el.hidden = !text;
}
function actions(main, alt, disabled = false) {
  primary.textContent = main;
  primary.disabled = busy || disabled;
  secondary.textContent = alt || '';
  secondary.hidden = !alt;
  secondary.disabled = busy;
  $('#back').hidden =
    current === 'welcome' ||
    (standalone && phase === 'pick') ||
    (phase === 'running' && current === 'import');
  $('#back').disabled = busy;
}
function choice(id, title, inside, chosen, fn, cls = '', role = 'radio') {
  return h(
    'button.choice' + cls,
    { type: 'button', role, 'data-id': id, 'aria-checked': String(chosen), 'aria-label': title, onclick: fn },
    ...inside
  );
}
function text(title) {
  return h('span.text', null, h('strong', null, title));
}
// Browsers that are not installed have no app icon: a tile in their colour with their initial.
const tints = {
  chrome: '#3d8af7', brave: '#fb542b', edge: '#1f9fe0', arc: '#e8505b', vivaldi: '#ef3939', opera: '#e2262f',
  'opera-gx': '#d81e5b', chromium: '#4c8bf5', firefox: '#ff7139', zen: '#f76f53', librewolf: '#00acff',
  floorp: '#4a6cf7', waterfox: '#3b82c4', safari: '#1a8cff', dia: '#5b6cff', helium: '#7a8cff', comet: '#20808d',
  orion: '#6e56cf', duckduckgo: '#de5833'
};
function initial(b, cls = 'span.initial') {
  const tint = tints[b.key] || tints[(b.key || '').split('-')[0]] || '#5a5f7a';
  const el = h(cls, { 'aria-hidden': 'true', text: (b.name || '?').replace(/^(Google|Microsoft) /, '')[0] });
  el.style.setProperty('--tint', tint);
  return el;
}
function updateProgress() {
  const bar = $('#transfer');
  if (!bar) return;
  bar.firstChild.style.transform = 'scaleX(' + fraction + ')';
  bar.setAttribute('aria-valuenow', String(Math.round(fraction * 100)));
}

function symbol(name) {
  const el = h('span.symbol', { 'aria-hidden': 'true' });
  el.style.maskImage = 'url("' + state.symbols[name] + '")';
  return el;
}

// ---------- Pages ----------

function progress(page) {
  const steps = $('#steps'),
    at = pages.indexOf(page);
  steps.hidden = pages.length < 2;
  steps.setAttribute('aria-valuemax', pages.length);
  steps.setAttribute('aria-valuenow', at + 1);
  if (!steps.childElementCount) steps.append(...pages.map(() => h('span')));
  [...steps.children].forEach((item, i) => item.classList.toggle('done', i <= at));
}
// The title always crosses the same point in the sky. Move the outgoing text
// separately so its controls stop accepting clicks as soon as the step changes.
function enterQuestion(back, oldTitle) {
  const section = $('#content section:not([hidden])');
  const title = section.querySelector('h1');
  const reduced = reduceMotion.matches;
  const offset = (back ? -1 : 1) * (reduced || standalone ? 0 : innerWidth * .85);
  const timing = { duration: offset ? 460 : 140, easing: 'cubic-bezier(.42, 0, .22, 1)' };
  const slide = x => 'translateX(' + x + 'px)';
  $('#deck .departing')?.remove();
  if (oldTitle && offset) {
    const outgoing = oldTitle.cloneNode(true);
    outgoing.removeAttribute('id');
    outgoing.setAttribute('aria-hidden', 'true');
    outgoing.classList.add('departing');
    $('#deck').append(outgoing);
    const exit = outgoing.animate([
      { opacity: 1, transform: slide(0) },
      { opacity: 0, transform: slide(-offset) }
    ], { ...timing, fill: 'forwards' });
    exit.onfinish = () => outgoing.remove();
  }
  title.getAnimations().forEach(animation => animation.cancel());
  title.animate([
    { opacity: 0, transform: slide(offset) },
    { opacity: 1, transform: slide(0) }
  ], timing);
  for (const element of section.children) {
    if (element === title) continue;
    element.getAnimations().forEach(animation => animation.cancel());
    element.animate([{ opacity: 0 }, { opacity: 1 }],
      { delay: reduced || standalone ? 0 : 140, duration: reduced ? 140 : 260, fill: 'backwards' });
  }
}

function step(page) {
  if (!pages.includes(page) || (!standalone && page !== 'welcome' && !accepted)) return;
  if (page !== 'welcome') endDawn();
  const previous = current;
  const oldTitle = $('#content section:not([hidden]) h1');
  current = page;
  error();
  $('#content').scrollTop = 0;
  document.body.dataset.step = page;
  document.querySelectorAll('section[data-step]').forEach((s) => (s.hidden = s.dataset.step !== page));
  progress(page);
  $('#consent').hidden = page !== 'welcome';
  render();
  syncDemo();
  if (ready && page !== previous) {
    enterQuestion(pages.indexOf(page) < pages.indexOf(previous), oldTitle);
    const heading = document.querySelector('section[data-step="' + page + '"] h1');
    heading.tabIndex = -1;
    heading.focus({ preventScroll: true });
  }
  if (page === 'import' && !browsers.length && phase === 'pick') loadBrowsers();
  // Performance is the recommended pace: picked for you until you choose.
  if (page === 'performance' && !state.performanceModeChosen && state.performanceMode !== 'performance') {
    state.performanceModeChosen = true;
    choose('setPerformanceMode', 'performanceMode', 'performance');
  }
}

// A choice shows at once; the calls go out one after another and the last one wins, so a
// quick second click is never lost.
const pending = {};
function choose(name, key, id, extra = {}) {
  state[key] = id;
  render();
  const queue = pending[name] || (pending[name] = { want: null, running: false });
  queue.want = { id, ...extra };
  if (queue.running) return;
  queue.running = true;
  (async () => {
    try {
      while (queue.want !== null) {
        const want = queue.want;
        queue.want = null;
        try {
          const applied = await call(name, want);
          if (queue.want === null) state[key] = applied;
        } catch (e) {
          error(String(e));
        }
      }
    } finally {
      queue.running = false;
      render();
    }
  })();
}

function render() {
  if (current === 'layout' || current === 'color') {
    const vertical = state.interface === 'arc';
    const key = vertical ? 'vertical' : 'horizontal';
    const tint = state.spaceColors.find(c => c.id === state[key + 'Tint'] && c.id !== 'gray');
    const mode = state[key + 'Mode'];
    setDemoLayout(vertical ? state.sidebarSide : 'top');
    demo.dataset.color = mode === 'space' && !tint ? 'neutral' : mode;
    demo.style.setProperty('--fixed', tint?.ink || '#74a0ff');
  }
  switch (current) {
    case 'welcome':
      actions('Continue', null);
      break;
    case 'layout': {
      const defs = [
        ['arc', 'Vertical'],
        ['brave', 'Horizontal']
      ];
      const right = state.sidebarSide === 'right';
      const preview = (id) =>
        id === 'arc'
          ? h('span.mini.vertical' + (right ? '.right' : ''), { 'aria-hidden': 'true' }, h('span.side', null, h('i'), h('i'), h('i'), h('i')), h('span.page', null, h('i'), h('i'), h('i')))
          : h('span.mini.horizontal', { 'aria-hidden': 'true' }, h('span.bar', null, h('i'), h('i'), h('i')), h('span.page', null, h('i'), h('i'), h('i')));
      keepFocus('#layouts', () =>
        $('#layouts').replaceChildren(
          ...defs.map(([id, title]) =>
            choice(id, title, [preview(id), text(title)], state.interface === id, () => choose('setInterface', 'interface', id))
          )
        )
      );
      // Vertical only; its room stays reserved under Horizontal so nothing moves.
      const vertical = state.interface === 'arc';
      $('#sideRow').classList.toggle('off', !vertical);
      keepFocus('#sidebarSide', () =>
        $('#sidebarSide').replaceChildren(
          ...[['left', 'Left'], ['right', 'Right']].map(([id, title]) =>
            h('button', {
              type: 'button', role: 'radio', 'data-id': id, 'aria-checked': String((state.sidebarSide || 'left') === id), text: title,
              disabled: !vertical, onclick: () => choose('setSidebarSide', 'sidebarSide', id)
            })
          )
        )
      );
      actions('Continue', null);
      break;
    }
    case 'color': {
      const layout = state.interface === 'arc' ? 'vertical' : 'horizontal';
      const mode = layout + 'Mode', tint = layout + 'Tint';
      const selectedMode = state[mode] === 'space' && state[tint] === 'gray' ? 'neutral' : state[mode];
      const pick = (id, color = state[tint]) => {
        if (id === 'space' && color === 'gray') color = 'blue';
        state[tint] = color;
        choose('setColor', mode, id, { color });
      };
      const modes = [['neutral', 'Black and white'], ['space', 'Fixed color'], ['page', 'Adaptive color']];
      keepFocus('#colors', () => $('#colors').replaceChildren(...modes.map(([id, title]) => {
        const sample = h('span.sample.' + id, { 'aria-hidden': 'true' });
        sample.style.setProperty('--tint', state.spaceColors.find(c => c.id === state[tint] && c.id !== 'gray')?.ink || '#74a0ff');
        return choice(id, title, [sample, text(title)], selectedMode === id, () => pick(id));
      })));
      $('#swatches').classList.toggle('off', selectedMode !== 'space');
      keepFocus('#swatches', () => $('#swatches').replaceChildren(
        ...state.spaceColors.filter(c => c.id !== 'gray').map(c => {
          const b = h('button.swatch', {
            type: 'button', role: 'radio', 'data-id': c.id, title: c.title, 'aria-label': c.title,
            'aria-checked': String(state[tint] === c.id), onclick: () => pick('space', c.id)
          });
          b.style.setProperty('--c', c.ink);
          return b;
        })
      ));
      actions('Continue', null);
      break;
    }
    case 'import':
      renderImport();
      break;
    case 'performance': {
      const descriptions = {
        efficiency: 'Free up memory from inactive tabs.',
        balanced: 'Load pages only when you open them.',
        performance: 'Preload pages you’re likely to open next.'
      };
      keepFocus('#modes', () => $('#modes').replaceChildren(...state.performanceModes.map(m =>
        choice(m.id, m.title + (m.id === 'performance' ? ', recommended' : ''), [
          symbol(m.id),
          h('span.text', null, h('strong', null, m.title, m.id === 'performance' && h('span.badge', null, 'Recommended')),
            h('small', null, descriptions[m.id]))
        ],
          state.performanceMode === m.id, () => {
            state.performanceModeChosen = true;
            choose('setPerformanceMode', 'performanceMode', m.id);
          })
      )));
      actions('Continue', null);
      break;
    }
    case 'agents':
      if (!$('#copyPrompt .symbol')) $('#copyPrompt').prepend(symbol('copy'));
      $('#agentEnabled').checked = !!state.agent?.enabled;
      $('#agentTabs').checked = !!state.agent?.tabsVisible;
      $('#agentTabs').disabled = $('#copyPrompt').disabled = !state.agent?.enabled;
      actions('Continue', null);
      break;
    case 'analytics': {
      // On until the user decides; "Start browsing" stores it.
      $('#shareTelemetry').checked = !!state.improve?.telemetry || !state.improve?.chosen;
      actions('Start browsing', null);
      break;
    }
  }
}
/** Rebuilds a radio group, keeping the keyboard on the same choice. */
function keepFocus(group, rebuild) {
  const focused = document.activeElement?.closest(group) ? document.activeElement.dataset.id : null;
  rebuild();
  if (focused) document.querySelector(group + ' [data-id="' + CSS.escape(focused) + '"]')?.focus();
}

async function advance() {
  if (current === 'analytics' && !state.improve?.chosen) {
    try {
      state.improve = await call('setImprove', { key: 'telemetry', on: $('#shareTelemetry').checked });
    } catch (e) {
      error(String(e));
      return;
    }
  }
  if (current === 'import' && !standalone) {
    renderedPhase = phase = 'pick';
    passwords = {};
  }
  const page = pages[pages.indexOf(current) + 1];
  if (page) step(page);
  else await finish();
}
/** The end: the page dissolves while the browser assembles around the user's choices. */
async function finish() {
  if (inWindow) {
    document.body.classList.add('leaving');
  }
  try {
    await call('finish');
  } catch (e) {
    document.body.classList.remove('leaving');
    error(String(e));
  }
}

// ---------- Import ----------

async function loadBrowsers() {
  try {
    browsers = await call('browsers');
    const preferred = params.get('browser') || state.browser || state.defaultBrowserKey;
    picked = browsers.find((b) => b.key === preferred) || null;
    if (picked) browsers = [picked, ...browsers.filter(b => b !== picked)];
    if (current === 'import' && phase === 'pick') renderImport();
  } catch (e) {
    error(String(e));
  }
}
function initialOptions() {
  const keys = ['bookmarks', 'history', 'passwords', 'cookies', 'settings'];
  if (picked.readingList) keys.push('readingList');
  if (picked.spaces) keys.push('spaces');
  return keys;
}
function available(p) {
  return {
    bookmarks: p.canBookmarks,
    history: p.canHistory,
    passwords: p.hasPasswords && p.engine !== 'safari',
    cookies: p.hasCookies,
    settings: p.hasSettings,
    readingList: p.hasReadingList,
    spaces: p.hasSpaces
  };
}
function optionsView(keys) {
  const group = h('div.options');
  for (const key of keys) {
    const input = h('input', { type: 'checkbox', 'data-type': key });
    input.checked = options.has(key);
    input.onchange = () => {
      input.checked ? options.add(key) : options.delete(key);
      if (phase === 'review') {
        renderImport();
        return;
      }
      primary.disabled = !options.size;
    };
    group.append(h('label.option', null, input, typeNames[key]));
  }
  return group;
}
function fileButtons() {
  const box = h('div.fileActions');
  for (const [cmd, label] of [
    ['importBookmarksFile', 'Bookmarks HTML…'],
    ['importPasswordsFile', 'Passwords CSV…']
  ])
    box.append(
      h('button.textButton', {
        text: label,
        onclick: async () => {
          try {
            const result = await call(cmd);
            if (result) lead(result);
          } catch (e) {
            error(String(e));
          }
        }
      })
    );
  return box;
}
const logo = (b) => (b.icon ? h('img', { src: b.icon, alt: '' }) : initial(b));
/** Every browser with data on this Mac: default first, with search for long lists. */
function browserGrid() {
  const grid = h('div.grid', { role: 'radiogroup', 'aria-label': 'Browser' });
  const query = filterText.trim().toLowerCase();
  const shown = browsers.filter((b) => !query || b.name.toLowerCase().includes(query) || b.key.includes(query));
  for (const b of shown)
    grid.append(choice(b.key, b.name, [logo(b), h('span', { text: b.name })], picked?.key === b.key, () => {
      picked = b;
      renderImport();
      gridFocus(b.key);
    }));
  if (!shown.length) grid.append(h('p.note', { text: 'No browser matches “' + filterText.trim() + '”.' }));
  return grid;
}
let renderedPhase = 'pick';
function renderImport() {
  if (renderedPhase !== phase) {
    $('#content').scrollTop = 0;
    enterQuestion(phase === 'pick', $('#importTitle'));
    renderedPhase = phase;
  }
  const title = $('#importTitle');
  body.replaceChildren();
  lead('');
  if (phase === 'pick') {
    title.textContent = 'Bring your browser with you.';
    if (!browsers.length) lead('Import an exported bookmarks or passwords file.');
    else {
      if (browsers.length > 8) {
        const field = h('input.filter', { type: 'search', placeholder: 'Search browsers', 'aria-label': 'Search browsers', autocomplete: 'off' });
        field.value = filterText;
        field.oninput = () => {
          filterText = field.value;
          const grid = browserGrid();
          $('#importBody .grid').replaceWith(grid);
          primary.disabled = !grid.querySelector('[aria-checked=true]');
        };
        body.append(field);
      }
      body.append(browserGrid());
    }
    body.append(h('details', null, h('summary', { text: 'Import a file instead' }), fileButtons()));
    actions('Continue', standalone ? 'Cancel' : 'Skip', !body.querySelector('[aria-checked=true]'));
    return;
  }
  if (phase === 'access') {
    title.textContent = 'Import from ' + picked.name + '.';
    body.append(optionsView(initialOptions().filter((k) => !(k === 'passwords' && picked.key === 'safari'))));
    // Safari never shares its passwords: the user needs to know before choosing.
    if (picked.key === 'safari') body.append(h('p.note', { text: 'Safari passwords come from a CSV file you export in Safari.' }));
    actions('Continue', standalone ? 'Cancel' : 'Skip', !options.size);
    return;
  }
  if (phase === 'review') {
    title.textContent = 'Choose your profiles.';
    const list = h('div.stack', { role: 'group', 'aria-label': picked.name + ' profiles' });
    profiles.forEach((p) => {
      const name = p.profile || p.displayName;
      list.append(
        choice(p.id, name, [logo(picked), text(name)], selected.includes(p.id), () => {
          selected = selected.includes(p.id) ? selected.filter((id) => id !== p.id) : [...selected, p.id];
          renderImport();
          gridFocus(p.id);
        }, '', 'checkbox')
      );
      if (selected.includes(p.id) && p.needsPrimaryPassword && options.has('passwords')) {
        const field = h('input.pp', {
          type: 'password',
          'aria-label': 'Primary password for ' + p.profile,
          placeholder: 'Firefox primary password',
          autocomplete: 'off'
        });
        field.value = passwords[p.id] || '';
        field.oninput = () => (passwords[p.id] = field.value);
        list.append(field);
      }
    });
    const keys = Object.keys(typeNames).filter((k) =>
      profiles.some((p) => selected.includes(p.id) && available(p)[k])
    );
    body.append(list, h('div.spacer'), optionsView(keys));
    actions(
      'Import',
      standalone ? 'Cancel' : 'Skip',
      !selected.length || !keys.some((k) => options.has(k))
    );
    return;
  }
  if (phase === 'blocked' && lockedByMacOS) {
    // macOS 27 lets only the browser itself and apps with Full Disk Access read its data, and never asks.
    title.textContent = 'macOS is protecting ' + picked.name + '’s data.';
    lead(
      'Only ' + picked.name + ' itself and apps with Full Disk Access can read it. Turn on Kite in Full Disk Access, then choose Try again. Or export your bookmarks from ' +
      picked.name + ' as an HTML file and import that.'
    );
    body.append(
      h('button.textButton', { text: 'Open Full Disk Access settings', onclick: () => call('fullDiskAccess') }),
      fileButtons()
    );
    actions('Try again', standalone ? 'Done' : 'Skip');
    return;
  }
  if (phase === 'blocked') {
    title.textContent = 'Browser data unavailable.';
    lead('Kite could not read profiles in the selected folder. Try another browser or bring an exported file.');
    body.append(fileButtons());
    actions('Choose another browser', standalone ? 'Done' : 'Skip');
    return;
  }
  if (phase === 'running') {
    title.textContent = 'Importing from ' + picked.name + '.';
    lead(activeType || 'Reading the selected profiles…');
    const bar = h(
      'div.progress',
      { id: 'transfer', role: 'progressbar', 'aria-label': 'Import progress', 'aria-valuemin': '0', 'aria-valuemax': '100' },
      h('span.fill')
    );
    const rows = h('ul.results');
    for (const [id, item] of reads) {
      const row = h(
        'li.result',
        { id: 'read-' + id },
        h('span', { text: item.title }),
        h('strong', { text: item.status })
      );
      row.classList.toggle('reading', item.status === 'Reading');
      rows.append(row);
    }
    body.append(bar, rows);
    updateProgress();
    actions('Importing…', 'Stop', true);
    return;
  }
  const skippedItems = report.results.flatMap((r) => r.skipped);
  title.textContent = report.cancelled
    ? 'Import stopped.'
    : skippedItems.length
      ? 'Import finished with skips.'
      : 'Your import is complete.';
  if (report.cancelled) lead('Items already imported are available in Kite.');
  for (const r of report.results) {
    if (report.results.length > 1) body.append(h('p.groupTitle', { text: r.displayName }));
    for (const x of r.imported)
      body.append(
        h(
          'div.result',
          null,
          h('span', { text: x.text }),
          h('strong', { text: '✓', 'aria-label': 'Imported' })
        )
      );
    for (const x of r.skipped)
      body.append(
        h(
          'div.result',
          null,
          h('span', null, x.title, h('small', { text: x.reason })),
          h('strong', { text: 'Skipped' })
        )
      );
  }
  if (!body.children.length) body.append(h('p.note', { text: 'No new items were added.' }));
  if (report.notes?.length) {
    body.append(
      h(
        'details',
        null,
        h('summary', { text: 'Import details' }),
        ...report.notes.map((text) => h('p', { text }))
      )
    );
  }
  if (report.needsFullDiskAccess)
    body.append(
      h('button.textButton', {
        text: 'Open Full Disk Access settings',
        onclick: () => call('fullDiskAccess')
      })
    );
  if (report.safariPasswordsNeedExport || picked.key === 'safari') body.append(fileButtons());
  actions(standalone ? 'Done' : 'Continue', 'Import another browser');
}
function gridFocus(key) {
  document.querySelector('#importBody [data-id="' + CSS.escape(key) + '"]')?.focus();
}
async function allowFolder(again) {
  const result = await call(again ? 'rescan' : 'allowFolder', { key: picked.key, passwords: options.has('passwords') });
  if (result.cancelled) return;
  lockedByMacOS = result.sources.some((p) => p.needsAccess && p.engine !== 'safari');
  profiles = result.sources.filter((p) => !p.needsAccess || p.engine === 'safari');
  selected = profiles.map((p) => p.id);
  passwords = {};
  if (!profiles.length) {
    phase = 'blocked';
    return;
  }
  if (profiles.length > 1 || profiles.some((p) => p.needsPrimaryPassword && options.has('passwords'))) {
    phase = 'review';
    return;
  }
  await beginImport();
}
async function beginImport() {
  const types = [...options].filter((k) => profiles.some((p) => selected.includes(p.id) && available(p)[k]));
  if (!types.length) {
    phase = 'review';
    return;
  }
  for (const p of profiles.filter(
    (p) => selected.includes(p.id) && p.needsPrimaryPassword && types.includes('passwords')
  )) {
    if (!(await call('checkPrimaryPassword', { id: p.id, password: passwords[p.id] || '' }))) {
      error('Check the primary password for ' + p.profile + ' or deselect Passwords.');
      return;
    }
  }
  fraction = 0;
  reads = new Map();
  for (const p of profiles.filter((p) => selected.includes(p.id))) {
    for (const key of types.filter((k) => available(p)[k])) {
      reads.set(p.id + '-' + key, {
        title: (selected.length > 1 ? p.profile + ' · ' : '') + typeNames[key],
        status: 'Waiting'
      });
    }
  }
  phase = 'running';
  activeType = '';
  renderImport();
  try {
    await call('import', { sources: selected, types, primaryPasswords: passwords });
    passwords = {};
  } catch (e) {
    phase = 'review';
    throw e;
  }
}
async function commit() {
  if (busy || primary.disabled || $('#deck').inert) return;
  busy = true;
  primary.disabled = true;
  secondary.disabled = true;
  $('#back').disabled = true;
  error();
  try {
    if (current === 'welcome') {
      await call('acceptTerms', { version: state.termsVersion });
      accepted = true;
      await advance();
    } else if (current === 'import') {
      if (phase === 'pick') {
        phase = 'access';
        options = new Set(initialOptions());
      } else if (phase === 'access') await allowFolder();
      else if (phase === 'review') await beginImport();
      else if (phase === 'blocked' && lockedByMacOS) await allowFolder(true);
      else if (phase === 'blocked') phase = 'pick';
      else if (phase === 'done') await advance();
    } else await advance();
  } catch (e) {
    error(String(e));
  } finally {
    busy = false;
    render();
  }
}
function previous() {
  if (busy || (current === 'import' && phase === 'running')) return;
  if (current === 'import' && phase !== 'pick') {
    call('leaveImport');
    phase = 'pick';
    passwords = {};
    error();
    render();
    return;
  }
  const page = pages[pages.indexOf(current) - 1];
  if (page) step(page);
}
function alternative() {
  if (busy) return;
  if (current === 'import') {
    if (phase === 'running') {
      call('stopImport');
      return;
    }
    if (phase === 'done') {
      phase = 'pick';
      render();
      return;
    }
    if (standalone) {
      call('dismiss');
      return;
    }
    call('leaveImport');
  }
  advance();
}
primary.onclick = commit;
secondary.onclick = alternative;
$('#back').onclick = previous;
async function legal(section) {
  try {
    const html = await call('terms');
    const article = new DOMParser().parseFromString(html, 'text/html').querySelector('article');
    if (!article) throw Error('Terms unavailable.');
    $('#legalBody').replaceChildren(article);
    $('#legal').showModal();
    $('#closeLegal').focus();
    const anchor = section && document.getElementById(section);
    if (anchor) anchor.scrollIntoView();
    else $('#legal').scrollTop = 0;
  } catch (e) {
    error(String(e));
  }
}
$('#termsLink').onclick = () => legal('terms');
$('#privacyLink').onclick = () => legal('privacy');
$('#improveDetails').onclick = () => legal('telemetry');
$('#closeLegal').onclick = () => $('#legal').close();
for (const [id, key] of [
  ['agentEnabled', 'enabled'],
  ['agentTabs', 'tabsVisible']
]) {
  $('#' + id).onchange = async (e) => {
    try {
      state.agent[key] = await call('setAgent', { key, on: e.target.checked });
    } catch (err) {
      error(String(err));
    }
    render();
  };
}
$('#shareTelemetry').onchange = async (e) => {
  try {
    state.improve = await call('setImprove', { key: 'telemetry', on: e.target.checked });
  } catch (err) {
    error(String(err));
  }
  render();
};
$('#copyPrompt').onclick = async () => {
  try {
    await call('copyAgentPrompt');
    $('#copyPrompt span:last-child').textContent = 'Copied';
    $('#copyPrompt').classList.add('done');
    setTimeout(() => {
      $('#copyPrompt span:last-child').textContent = 'Copy setup prompt';
      $('#copyPrompt').classList.remove('done');
    }, 2400);
  } catch (e) {
    error(String(e));
  }
};
addEventListener('keydown', (e) => {
  if (!ready || busy || $('#legal').open || e.isComposing) return;
  const target = document.activeElement;
  if (
    ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(e.key) &&
    target?.getAttribute('role') === 'radio'
  ) {
    const peers = [...target.parentElement.querySelectorAll('[role=radio]')];
    const delta = e.key === 'ArrowLeft' || e.key === 'ArrowUp' ? -1 : 1;
    const next = peers[(peers.indexOf(target) + delta + peers.length) % peers.length];
    e.preventDefault();
    next.click();
    next.focus();
    return;
  }
  if (e.key === 'Escape') {
    e.preventDefault();
    if (current === 'welcome' || (standalone && phase === 'pick')) call('dismiss');
    else if (current === 'import' && phase === 'running') alternative();
    else previous();
  }
  if (
    e.key === 'Enter' &&
    !e.metaKey &&
    !['BUTTON', 'A', 'INPUT', 'SUMMARY'].includes(document.activeElement?.tagName)
  ) {
    e.preventDefault();
    commit();
  }
});
addEventListener('kite:onboarding', async (e) => {
  const d = e.detail || {};
  if (d.type === 'importProgress' && phase === 'running') {
    activeType = d.text;
    lead(d.text);
    fraction = Math.max(fraction, d.fraction || 0);
    updateProgress();
  }
  if (d.type === 'importRead' && phase === 'running') {
    const id = d.id + '-' + d.category,
      item = reads.get(id),
      row = document.getElementById('read-' + id);
    if (item) item.status = d.status;
    if (row) {
      row.lastChild.textContent = d.status;
      row.classList.toggle('reading', d.status === 'Reading');
    }
  }
  if (d.type === 'importDone') {
    report = d;
    phase = 'done';
    passwords = {};
    if (current === 'import') renderImport();
  }
  if (d.type === 'preselect' && current === 'import' && phase !== 'running' && !busy) {
    filterText = '';
    picked = browsers.find((b) => b.key === d.browser) || null;
    phase = 'pick';
    renderImport();
  }
  if (d.type === 'interface' && d.id && state.interface !== d.id && !pending.setInterface?.running) {
    state.interface = d.id;
    render();
  }
  if (d.type === 'windowControls') {
    document.documentElement.style.setProperty('--controls-bottom', (d.hidden ? 0 : d.bottom) + 'px');
    // Vertical's window buttons rest as dim dots until hovered: drawn here, in their place.
    const lights = $('.lights');
    lights.classList.toggle('on', !!d.dimmed && !d.hidden);
    Object.assign(lights.style, { left: d.left + 'px', top: d.top + 'px', gap: Math.max(0, d.pitch / 2 - d.size) + 'px' });
    lights.style.setProperty('--size', d.size + 'px');
  }
});

// All three tabs are local illustrations. No browser content enters this preview.
const demo = $('#demo');
const demoSize = matchMedia('(min-width: 700px) and (min-height: 520px)');
let demoTimer;
// Move each tab from its old position, including when a click interrupts a move.
function setDemoLayout(layout) {
  if (demo.dataset.layout === layout) return;
  const animate = demo.dataset.layout && demoSize.matches && !reduceMotion.matches;
  const parts = animate ? [...demo.querySelectorAll('.demoTools, .demoAddress, .demoTabs span, .demoPage')] : [];
  const before = parts.map(el => el.getBoundingClientRect());
  for (const el of parts) el.getAnimations().forEach(a => a.cancel());
  demo.dataset.layout = layout;
  parts.forEach((el, i) => {
    const from = before[i], to = el.getBoundingClientRect();
    const move = 'translate(' + (from.x - to.x) + 'px,' + (from.y - to.y) + 'px)';
    const size = el.classList.contains('demoPage') ? ' scale(' + from.width / to.width + ',' + from.height / to.height + ')' : '';
    el.animate([{ transform: move + size }, { transform: 'none' }], { duration: 280, easing: 'cubic-bezier(.2,.8,.2,1)' });
  });
}

function showTab(tab) {
  demo.dataset.tab = tab;
  $('.demoAddress').textContent = { new: 'kite://newtab', radio: 'valley.fm', weather: 'weather.test' }[tab];
  for (const el of demo.querySelectorAll('[data-tab]')) el.classList.toggle('active', el.dataset.tab === tab);
}

function syncDemo() {
  clearInterval(demoTimer);
  if (!['layout', 'color'].includes(current) || !demoSize.matches || document.hidden) return;
  showTab('new');
  if (!reduceMotion.matches) {
    demoTimer = setInterval(() => {
      showTab({ new: 'radio', radio: 'weather', weather: 'new' }[demo.dataset.tab]);
    }, 3200);
  }
}
demoSize.addEventListener('change', syncDemo);
reduceMotion.addEventListener('change', syncDemo);
document.addEventListener('visibilitychange', syncDemo);

// One frame loop for the drifting kite, its tail and the river.
const sky = (() => {
  // The logo's tail (kite-logo.svg units, y down): centre line and ribbon width.
  const rest = [
    [613.0, 743.3, 7.2], [610.3, 771.0, 15.6], [605.5, 798.5, 23.0], [597.2, 825.2, 26.9],
    [584.0, 850.0, 25.1], [565.1, 870.7, 23.1], [541.4, 885.7, 21.5], [515.1, 895.4, 19.8],
    [487.6, 901.4, 17.9], [459.7, 904.7, 15.8], [431.6, 906.3, 13.8], [403.5, 906.4, 12.0],
    [384.0, 906.2, 11.0]
  ];
  const lengths = [], angles = [];
  for (let i = 1; i < rest.length; i++) {
    const dx = rest[i][0] - rest[i - 1][0], dy = rest[i][1] - rest[i - 1][1];
    lengths.push(Math.hypot(dx, dy));
    angles.push(Math.atan2(dy, dx));
  }
  const kite = $('.flight .kite'), tail = $('#tail');
  let running = false, began = 0, lastT = 0;
  const f2 = (n) => n.toFixed(2);

  function ribbon(points, widths) {
    const n = points.length, left = [], right = [];
    let tx = 1, ty = 0;
    for (let i = 0; i < n; i++) {
      const a = points[Math.max(0, i - 1)], b = points[Math.min(n - 1, i + 1)];
      const m = Math.hypot(b[0] - a[0], b[1] - a[1]) || 1;
      tx = (b[0] - a[0]) / m;
      ty = (b[1] - a[1]) / m;
      const h = widths[i] / 2, p = points[i];
      left.push([p[0] - ty * h, p[1] + tx * h]);
      right.push([p[0] + ty * h, p[1] - tx * h]);
    }
    const through = (p) => {
      let d = '';
      for (let i = 0; i < p.length - 1; i++) {
        const p0 = p[Math.max(0, i - 1)], p1 = p[i], p2 = p[i + 1], p3 = p[Math.min(p.length - 1, i + 2)];
        d += 'C' + f2(p1[0] + (p2[0] - p0[0]) / 6) + ' ' + f2(p1[1] + (p2[1] - p0[1]) / 6) + ' ' +
          f2(p2[0] - (p3[0] - p1[0]) / 6) + ' ' + f2(p2[1] - (p3[1] - p1[1]) / 6) + ' ' + f2(p2[0]) + ' ' + f2(p2[1]);
      }
      return d;
    };
    const r = (widths[n - 1] / 2) * (4 / 3), L = left[n - 1], R = right[n - 1];
    return 'M' + f2(left[0][0]) + ' ' + f2(left[0][1]) + through(left) +
      'C' + f2(L[0] + tx * r) + ' ' + f2(L[1] + ty * r) + ' ' + f2(R[0] + tx * r) + ' ' + f2(R[1] + ty * r) + ' ' + f2(R[0]) + ' ' + f2(R[1]) +
      through(right.reverse()) + 'Z';
  }

  // The tail: the logo's curve with a wave of wind running down it, gusting now and then.
  function drawTail(t, strength) {
    const n = angles.length, points = [[rest[0][0], rest[0][1]]];
    const gust = 0.75 + 0.25 * Math.sin(t * 0.41) * Math.sin(t * 0.23 + 1);
    for (let i = 0; i < n; i++) {
      const f = i / (n - 1);
      const wave = 0.26 * strength * gust * Math.pow(f, 1.1) * Math.sin(2 * Math.PI * (0.95 * t - 0.9 * f));
      const a = angles[i] + wave, p = points[i];
      points.push([p[0] + Math.cos(a) * lengths[i], p[1] + Math.sin(a) * lengths[i]]);
    }
    tail.setAttribute('d', ribbon(points, rest.map((r) => r[2])));
  }

  function frame(now) {
    if (!running) return;
    if (document.hidden) { running = false; return; }
    const t = (now - began) / 1000;
    lastT = t;
    if (current === 'welcome') river(t);
    const sway = (1 - Math.cos((2 * Math.PI * t) / 7)) / 2;
    kite.style.transform = 'translate(' + f2(-3 * sway) + 'px,' + f2(-7 * sway) + 'px) rotate(' + f2(-2.5 * sway) + 'deg)';
    drawTail(t, Math.min(1, t / 1.6));
    requestAnimationFrame(frame);
  }

  function still() {
    kite.style.transform = '';
    drawTail(0, 0);
  }

  function run() {
    if (running || document.hidden) return;
    if (reduceMotion.matches) return still();
    running = true;
    requestAnimationFrame((now) => {
      if (!began) began = now;
      else began = now - lastT * 1000;
      frame(now);
    });
  }
  document.addEventListener('visibilitychange', run);
  reduceMotion.addEventListener('change', () => {
    if (!reduceMotion.matches) return run();
    running = false;
    endDawn();
    still();
  });
  drawTail(0, 0);
  return { start: run };
})();

// River center and half-width in the original painting at 1100 × 641.
// Interpolate both so the reflections follow each bend without jumping at it.
const bends = [[415, 526, 4], [437, 450, 6], [452, 491, 8], [475, 439, 8],
  [486, 525, 16], [505, 620, 35], [530, 650, 50], [553, 623, 63],
  [584, 549, 58], [598, 530, 67], [617, 604, 90], [641, 704, 110]];
const water = inWindow && $('.valley .river').getContext('2d');
if (water) water.scale(2, 2);

function river(time) {
  if (!water) return;
  water.clearRect(0, 0, 550, 250);
  for (let i = 0; i < 180; i++) {
    const t = (i * .618 + time * .064) % 1;
    const y = 415 + 226 * t;
    const j = bends.findIndex(b => b[0] > y);
    const [y0, x0, w0] = bends[j - 1], [y1, x1, w1] = bends[j];
    const f = (y - y0) / (y1 - y0);
    const x = x0 + (x1 - x0) * f + Math.sin(i * 19) * (w0 + (w1 - w0) * f) * .75;
    const light = (.5 + .5 * Math.sin(i + time * 3)) * Math.sin(t * Math.PI);
    water.fillStyle = 'rgba(255,235,180,' + light * .68 + ')';
    water.beginPath();
    water.ellipse(x - 350, y - 400, (2 + 9 * t) * light, .45 + t, 0, 0, 2 * Math.PI);
    water.fill();
  }
}

function endDawn() {
  if (!document.body.classList.contains('dawn')) return;
  document.body.classList.remove('dawn');
  sunrise.finish();
  $('#deck').inert = false;
  if (current === 'welcome') primary.focus({ preventScroll: true });
}

async function startDawn() {
  $('#deck').inert = true;
  // A suspended WebKit frame loop must never strand someone on the opening scene.
  setTimeout(endDawn, 5600);
  try {
    if (await sunrise.prepare() && document.body.classList.contains('dawn')) await sunrise.play();
  } catch {}
  endDawn();
}

sky.start();

(async () => {
  try {
    state = await call('state');
    step(current);
    ready = true;
    if (document.body.classList.contains('dawn')) startDawn();
    else if (!standalone) primary.focus({ preventScroll: true });
    await call('ready');
  } catch (e) {
    endDawn();
    error('Kite could not load setup. You can retry or close this window and keep browsing.');
    primary.textContent = 'Retry setup';
    primary.disabled = false;
    primary.onclick = () => location.reload();
  }
})();
window.KiteWelcome = {
  state: () => ({
    ready,
    interactive: ready && !$('#deck').inert,
    step: current,
    steps: pages,
    importState: phase,
    browserKeys: browsers.map((b) => b.key),
    selected,
    browser: picked?.key,
    report,
    accepted,
    termsOpen: $('#legal').open,
    pending: Object.values(pending).some((q) => q.running)
  }),
  go: step
};
