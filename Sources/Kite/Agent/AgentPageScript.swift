import WebKit

/// The in-page half of the agent API. It runs only in the isolated `KiteAgent`
/// content world (the page's own scripts can't see it), is evaluated lazily on the
/// first agent call in a document, and keeps element refs in a WeakMap there, so
/// nothing is injected into normal browsing.
enum AgentPageScript {
    static let world = WKContentWorld.world(name: "KiteAgent")

    /// Prefix of every agent script: it refuses to run in one of Kite's own pages
    /// (kite://, InternalPages.scheme) or a local file. AgentTools.checkAccess checks
    /// the tab's URL first, but a back/forward navigation (history.back() from a page)
    /// can commit such a page before the script reaches the web process.
    static let ownPagesGuard = "if (/^(kite|file):$/i.test(location.protocol)) throw new Error(\"Kite's own pages and local files are off-limits to agents.\"); "

    /// Body for `callAsyncJavaScript`; arguments: `op` (String), `a` (object).
    static let call = ownPagesGuard + "const K =globalThis.__kiteAgent1 || (globalThis.__kiteAgent1 = (" + library + ")()); return await K.run(op, a);"

    static let library = #"""
function () {
'use strict';
const refs = new Map();          // "e12" -> WeakRef(Element)
const ids = new WeakMap();       // Element -> "e12"
let nextRef = 1;
let PREFIX = '';                 // "f2" in a cross-origin frame: refs look like "f2e5"
const SKIP = new Set(['script','style','noscript','template','head','meta','link','title','base','datalist']);
const norm = s => (s || '').replace(/\s+/g, ' ').trim();
const clip = (s, n) => s.length > n ? s.slice(0, n - 1) + '…' : s;
const q = s => JSON.stringify(s);

function refOf(el) {
  let r = ids.get(el);
  if (!r) { r = 'e' + (nextRef++); ids.set(el, r); refs.set(r, new WeakRef(el)); }
  return PREFIX + r;
}
function byRef(r) {
  r = String(r).trim().replace(/^\[?ref=/, '').replace(/\]$/, '');
  const m = r.match(/^(f\d+)(e\d+)$/);
  if (m) {
    if (m[1] !== PREFIX) throw new Error(`Element ${r} is inside frame ${m[1]}; pass the ref to a tool (click, type, snapshot…) instead.`);
    r = m[2];
  }
  const w = refs.get(r), el = w && w.deref();
  if (!el || !el.isConnected) throw new Error(`Element ${r} is gone (the page changed or navigated). Take a new snapshot and use a fresh ref.`);
  return el;
}

// ---------- element lookup ----------
function deepQuery(sel, root = document) {
  if (root === document && testsSecretValue(sel)) {
    throw new Error('Selectors on the value attribute are off while a password field on this page holds a password (it could be guessed through them). Use a ref from snapshot.');
  }
  let el;
  try { el = root.querySelector(sel); } catch (e) { throw new Error('Invalid CSS selector: ' + sel); }
  if (el) return el;
  for (const host of root.querySelectorAll('*')) {
    if (host.shadowRoot) { const hit = deepQuery(sel, host.shadowRoot); if (hit) return hit; }
    if (host.localName === 'iframe') { try { const d = host.contentDocument; if (d) { const hit = deepQuery(sel, d); if (hit) return hit; } } catch (e) {} }
  }
  return null;
}
// Text nodes under `root`, also inside open shadow roots and same-origin frames.
function eachText(root, cb) {
  const filter = { acceptNode: n => n.nodeType === 1 && SKIP.has(n.localName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT };
  const walk = r => {
    const doc = r.nodeType === 9 ? r : r.ownerDocument;
    const w = doc.createTreeWalker(r, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, filter);
    for (let n = w.nextNode(); n; n = w.nextNode()) {
      if (n.nodeType === 3) { if (cb(n) === false) return false; continue; }
      if (n.shadowRoot && walk(n.shadowRoot) === false) return false;
      if (n.localName === 'iframe' || n.localName === 'frame') {
        let d = null; try { d = n.contentDocument; } catch (e) {}
        if (d && d.body && walk(d.body) === false) return false;
      }
    }
  };
  walk(root);
}
// Elements matching `sel` in the document, open shadow roots and same-origin frames.
function deepAll(sel, root = document, out = []) {
  for (const el of root.querySelectorAll(sel)) out.push(el);
  for (const host of root.querySelectorAll('*')) {
    if (host.shadowRoot) deepAll(sel, host.shadowRoot, out);
    if (host.localName === 'iframe') { try { const d = host.contentDocument; if (d) deepAll(sel, d, out); } catch (e) {} }
  }
  return out;
}
const CLICKY = 'a,button,label,summary,select,textarea,input,option,[role=button],[role=link],[role=tab],[role=menuitem],[role=menuitemcheckbox],[role=menuitemradio],[role=option],[role=checkbox],[role=radio],[role=switch],[role=treeitem],[role=combobox],[onclick],[contenteditable=""],[contenteditable=true],[tabindex]:not([tabindex="-1"])';
function sibEl(n, dir) {
  for (let s = dir < 0 ? n.previousSibling : n.nextSibling; s; s = dir < 0 ? s.previousSibling : s.nextSibling) {
    if (s.nodeType === 3 && !norm(s.data)) continue;
    return s.nodeType === 1 ? s : null;
  }
  return null;
}
const isToggle = el => el && el.localName === 'input' && /^(checkbox|radio)$/i.test(el.type) && !(el.labels && el.labels.length);
// The element a text node stands for: an unlabeled checkbox/radio right before
// (or after) it, the clickable control around it, or its parent.
function textTarget(n) {
  const el = n.parentElement;
  const prev = sibEl(n, -1), next = sibEl(n, 1);
  if (isToggle(prev)) return prev;
  if (isToggle(next) && !prev) return next;
  const c = el.closest(CLICKY);
  if (c && norm(c.innerText || c.textContent).length <= Math.max(200, norm(n.data).length * 4)) return c;
  return el;
}
function byText(text) {
  const needle = norm(text).toLowerCase();
  if (!needle) throw new Error('Pass non-empty text.');
  let best = null, bestScore = Infinity;
  const consider = (el, label) => {
    if (!el || !visible(el)) return;
    const t = norm(label).toLowerCase();
    // Exact matches first, then the smallest element; on-screen ones win ties.
    let score = (t === needle ? 0 : 1e6) + t.length;
    const r = el.getBoundingClientRect();
    if (r.bottom < 0 || r.top > innerHeight) score += 0.5;
    if (score < bestScore) { best = el; bestScore = score; }
  };
  eachText(document.body || document.documentElement, n => {
    if (!norm(n.data).toLowerCase().includes(needle)) return;
    const el = textTarget(n);
    if (el) consider(el, el.localName === 'input' ? n.data : (el.innerText || el.textContent || n.data));
  });
  for (const el of deepAll('input[type=submit],input[type=button],input[type=reset],input[type=image],[aria-label],[placeholder],[title],img[alt]')) {
    const label = el.getAttribute('aria-label') || (/^(submit|button|reset)$/i.test(el.type || '') ? el.value : '') || el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('alt') || '';
    if (label && norm(label).toLowerCase().includes(needle)) consider(el.localName === 'img' ? (el.closest(CLICKY) || el) : el, label);
  }
  if (!best) throw new Error('No visible element contains text ' + q(text) + '. Check the spelling against a snapshot, or use a ref.');
  return best;
}
function target(a) {
  if (a.ref) return byRef(a.ref);
  if (a.selector) { const el = deepQuery(a.selector); if (!el) throw new Error('No element matches selector ' + q(a.selector)); return el; }
  if (a.text) return byText(a.text);
  throw new Error('Pass ref (from snapshot), selector, or text.');
}

// ---------- visibility, roles, names ----------
// 'yes' | 'no' (skip subtree) | 'pass' (not rendered itself, children may be)
function vis(el) {
  if (el.checkVisibility ? el.checkVisibility({ visibilityProperty: true, checkVisibilityCSS: true }) : true) {
    if (!el.checkVisibility) { const cs = getComputedStyle(el); if (cs.display === 'none') return 'no'; if (cs.visibility === 'hidden') return 'hidden'; }
    return 'yes';
  }
  const cs = getComputedStyle(el);
  if (cs.display === 'none') return 'no';
  if (cs.display === 'contents') return 'pass';
  if (cs.visibility === 'hidden' || cs.visibility === 'collapse') return 'hidden';
  return 'no';   // ancestor display:none / content-visibility
}
function visible(el) { return vis(el) === 'yes'; }

const INTERACTIVE = new Set(['link','button','textbox','searchbox','checkbox','radio','combobox','listbox','option','slider','spinbutton','switch','tab','menuitem','menuitemcheckbox','menuitemradio','treeitem','clickable','file']);
const LEAF = new Set(['link','button','textbox','searchbox','checkbox','radio','combobox','option','slider','spinbutton','switch','tab','menuitem','menuitemcheckbox','menuitemradio','img','separator','progressbar','meter','file','clickable']);
const TEXTY = new Set(['paragraph','listitem','cell','columnheader','rowheader','blockquote','caption','term','definition','heading','label','figcaption','legend','code','emphasis','strong']);
const LANDMARK_SCOPES = 'article,aside,main,nav,section,[role=article],[role=complementary],[role=main],[role=navigation],[role=region]';

function inputRole(el) {
  const t = (el.getAttribute('type') || 'text').toLowerCase();
  switch (t) {
    case 'button': case 'submit': case 'reset': case 'image': return 'button';
    case 'checkbox': return el.getAttribute('role') === 'switch' ? 'switch' : 'checkbox';
    case 'radio': return 'radio';
    case 'range': return 'slider';
    case 'number': return 'spinbutton';
    case 'search': return el.hasAttribute('list') ? 'combobox' : 'searchbox';
    case 'file': return 'file';
    case 'hidden': return null;
    default: return el.hasAttribute('list') ? 'combobox' : 'textbox';
  }
}
function roleOf(el, ctx) {
  const explicit = (el.getAttribute('role') || '').trim().split(/\s+/)[0].toLowerCase();
  if (explicit && explicit !== 'none' && explicit !== 'presentation' && explicit !== 'generic') return explicit;
  const tag = el.localName;
  // A leaf with a pointer cursor (that its parent doesn't have) is usually a script-driven control.
  if (ctx && ctx.cs && !ctx.pointer && ctx.cs.cursor === 'pointer' && el.firstElementChild === null
      && /^(p|li|td|th|dt|dd|span|div|em|strong|b|i|small)$/.test(tag) && norm(el.textContent)) return 'clickable';
  switch (tag) {
    case 'a': case 'area': return el.hasAttribute('href') ? 'link' : (el.hasAttribute('onclick') ? 'clickable' : null);
    case 'button': return 'button';
    case 'input': return inputRole(el);
    case 'textarea': return 'textbox';
    case 'select': return (el.multiple || el.size > 1) ? 'listbox' : 'combobox';
    case 'option': return 'option';
    case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': return 'heading';
    case 'img': return el.getAttribute('alt') === '' && !el.title ? null : 'img';
    case 'svg': return (el.getAttribute('aria-label') || el.querySelector(':scope > title')) ? 'img' : null;
    case 'nav': return 'navigation';
    case 'main': return 'main';
    case 'header': return el.closest(LANDMARK_SCOPES) ? null : 'banner';
    case 'footer': return el.closest(LANDMARK_SCOPES) ? null : 'contentinfo';
    case 'aside': return 'complementary';
    case 'form': return 'form';
    case 'search': return 'search';
    case 'section': return (el.hasAttribute('aria-label') || el.hasAttribute('aria-labelledby')) ? 'region' : null;
    case 'article': return 'article';
    case 'dialog': return 'dialog';
    case 'ul': case 'ol': case 'menu': return 'list';
    case 'li': return 'listitem';
    case 'dl': return 'list';
    case 'dt': return 'term';
    case 'dd': return 'definition';
    case 'table': return 'table';
    case 'tr': return 'row';
    case 'td': return 'cell';
    case 'th': return el.getAttribute('scope') === 'row' ? 'rowheader' : 'columnheader';
    case 'caption': return 'caption';
    case 'p': return 'paragraph';
    case 'blockquote': return 'blockquote';
    case 'pre': return 'code';
    case 'figure': return 'figure';
    case 'details': return 'group';
    case 'summary': return 'button';
    case 'fieldset': return 'group';
    case 'legend': return 'legend';
    case 'iframe': case 'frame': return 'iframe';
    case 'video': return 'video';
    case 'audio': return 'audio';
    case 'hr': return 'separator';
    case 'progress': return 'progressbar';
    case 'meter': return 'meter';
    case 'label': return 'label';
  }
  if (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable)) return 'textbox';
  if (el.hasAttribute('onclick') || (el.hasAttribute('tabindex') && el.tabIndex >= 0)) return 'clickable';
  if (ctx && !ctx.pointer && ctx.cs && ctx.cs.cursor === 'pointer' && el.firstElementChild === null && norm(el.textContent)) return 'clickable';
  return null;
}
function textName(el) {
  let t = norm(el.innerText !== undefined ? el.innerText : el.textContent);
  if (!t) {
    const alt = el.querySelector('img[alt]:not([alt=""]),[aria-label],svg title');
    if (alt) t = norm(alt.getAttribute('alt') || alt.getAttribute('aria-label') || alt.textContent);
  }
  return t;
}
function nameOf(el, role) {
  const by = el.getAttribute('aria-labelledby');
  if (by) {
    const root = el.getRootNode();
    const t = by.split(/\s+/).map(id => { const n = (root.getElementById ? root : document).getElementById(id); return n ? norm(n.textContent) : ''; }).join(' ').trim();
    if (t) return t;
  }
  const aria = el.getAttribute('aria-label');
  if (aria && norm(aria)) return norm(aria);
  const tag = el.localName;
  if (tag === 'input' || tag === 'textarea' || tag === 'select') {
    const type = (el.type || '').toLowerCase();
    if (['button','submit','reset'].includes(type)) return el.value || (type === 'submit' ? 'Submit' : type === 'reset' ? 'Reset' : '');
    if (type === 'image') return el.alt || el.value || 'Submit';
    if (el.labels && el.labels.length) { const t = norm([...el.labels].map(l => l.innerText).join(' ')); if (t) return t; }
    const own = norm(el.getAttribute('title') || el.getAttribute('placeholder') || '');
    if (!own && isToggle(el)) { const t = adjacentText(el); if (t) return clip(norm(t.data), 80); }
    return own;
  }
  if (tag === 'img' || tag === 'area') return norm(el.getAttribute('alt') || el.getAttribute('title') || '');
  if (tag === 'svg') { const t = el.querySelector(':scope > title'); return norm(t ? t.textContent : ''); }
  if (tag === 'iframe' || tag === 'frame') return norm(el.getAttribute('title') || el.getAttribute('name') || '');
  if (['link','button','heading','option','tab','menuitem','menuitemcheckbox','menuitemradio','treeitem','clickable','switch','checkbox','radio','cell','columnheader','rowheader','legend','caption','term','label'].includes(role)) {
    const t = textName(el);
    if (t) return t;
  }
  if (['fieldset','details'].includes(tag)) { const l = el.querySelector(':scope > legend, :scope > summary'); if (l) return norm(l.textContent); }
  if (role === 'dialog' || role === 'region' || role === 'form' || role === 'navigation' || role === 'group') {
    const h = el.querySelector('h1,h2,h3,h4,h5,h6,legend'); if (h && role === 'dialog') return norm(h.textContent);
  }
  return norm(el.getAttribute('title') || '');
}
// "☐ Remember me": the text right after (else before) an unlabeled checkbox.
function adjacentText(el) {
  for (const dir of [1, -1]) {
    for (let s = dir > 0 ? el.nextSibling : el.previousSibling; s; s = dir > 0 ? s.nextSibling : s.previousSibling) {
      if (s.nodeType === 3) { if (norm(s.data)) return s; continue; }
      break;
    }
  }
  return null;
}
// A focusable or clickable box around other controls or a lot of text (a scrolling pane, a card, GitHub's repository
// page): it is listed, and what it holds under it. A small one is a control of its own, named by its text.
const CONTROLS = 'a[href],button,input:not([type=hidden]),select,textarea,summary,iframe,h1,h2,h3,h4,h5,h6,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=heading],[contenteditable=""],[contenteditable=true],[tabindex]:not([tabindex^="-"]),[onclick]';
function isContainer(el, role) {
  return role === 'clickable' && (!!el.shadowRoot || !!el.querySelector(CONTROLS) || (el.firstElementChild !== null && norm(el.textContent).length > 200));
}
function hrefOf(el) {
  const href = el.href && typeof el.href === 'string' ? el.href : (el.getAttribute('href') || '');
  if (!href) return '';
  try {
    const u = new URL(href, location.href);
    if (u.protocol === 'javascript:') return 'javascript:';
    if (u.origin === location.origin) return clip(u.pathname + u.search + u.hash, 160);
    return clip(u.href, 160);
  } catch (e) { return clip(href, 160); }
}
function describe(el) {
  const role = roleOf(el, null) || el.localName;
  const name = nameOf(el, role);
  return role + (name ? ' ' + q(clip(name, 80)) : '');
}
function props(el, role) {
  const p = [];
  if (role === 'heading') p.push('level=' + (el.localName.match(/^h(\d)$/) ? el.localName[1] : (el.getAttribute('aria-level') || 2)));
  const checked = el.getAttribute('aria-checked');
  if ((role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'menuitemcheckbox' || role === 'menuitemradio')) {
    if ((el.localName === 'input' && el.checked) || checked === 'true') p.push('checked');
    else if (checked === 'mixed' || el.indeterminate) p.push('mixed');
  }
  if (el.disabled || el.getAttribute('aria-disabled') === 'true') p.push('disabled');
  const exp = el.getAttribute('aria-expanded');
  if (exp) p.push('expanded=' + exp);
  else if (el.localName === 'summary' && el.parentElement && el.parentElement.localName === 'details') p.push('expanded=' + el.parentElement.open);
  if (el.getAttribute('aria-selected') === 'true' || (el.localName === 'option' && el.selected)) p.push('selected');
  if (el.getAttribute('aria-pressed')) p.push('pressed=' + el.getAttribute('aria-pressed'));
  if (el.required || el.getAttribute('aria-required') === 'true') p.push('required');
  if (el.readOnly) p.push('readonly');
  if (role === 'textbox' || role === 'searchbox' || role === 'combobox' || role === 'spinbutton') {
    if (document.activeElement === el) p.push('focused');
  }
  if (el.localName === 'input' && /^(date|time|datetime-local|month|week|color|email|tel|url|password)$/i.test(el.type || '')) p.push('type=' + el.type.toLowerCase());
  if (el.localName === 'input' && el.type === 'range') p.push('min=' + (el.min || 0) + ' max=' + (el.max || 100) + (el.step && el.step !== '1' && el.step !== 'any' ? ' step=' + el.step : ''));
  if (el.localName === 'input' && el.placeholder && !el.value && !nameOf(el, role).includes(el.placeholder)) p.push('placeholder=' + q(clip(el.placeholder, 60)));
  return p.map(s => ' [' + s + ']').join('');
}
// A payment card number in a field (typed, or filled by Kite): agents see its last four digits.
function maskCard(text) {
  const d = text.replace(/[ -]/g, '');
  if (!/^\d{12,19}$/.test(d) || /^(\d)\1+$/.test(d)) return text;
  const sum = [...d].reverse().reduce((s, c, i) => s + (i % 2 ? (c * 2 > 9 ? c * 2 - 9 : c * 2) : +c), 0);
  return sum % 10 ? text : '•••• ' + d.slice(-4);
}
// Password inputs stay masked after a "show password" control switches their type to
// text: every field seen as a password is remembered for the document's lifetime.
const pwSeen = new WeakSet();
try {
  for (const el of document.querySelectorAll('input[type=password]')) pwSeen.add(el);
  new MutationObserver(ms => { for (const m of ms) if ((m.oldValue || '').toLowerCase() === 'password') pwSeen.add(m.target); })
    .observe(document, { attributes: true, attributeFilter: ['type'], attributeOldValue: true, subtree: true });
} catch (e) {}
function isPw(el) {
  if (!el || el.localName !== 'input') return false;
  if ((el.type || '').toLowerCase() === 'password') { pwSeen.add(el); return true; }
  // Revealed before this script first ran in the document: go by how the field is labelled.
  return pwSeen.has(el) || /password/i.test(el.getAttribute('autocomplete') || '') || /passw|pwd/i.test((el.name || '') + ' ' + (el.id || ''));
}
// Pages that mirror a field's value into its `value` attribute (React does, for every controlled
// input) put the password in the markup: get_html shows those attributes as bullets, and a
// selector that tests the attribute ([value^="a"], also escaped as [v\61lue…]) is refused while a
// password field holds a value, since its matches would spell the password out one guess at a time.
function testsSecretValue(sel) {
  const plain = String(sel).replace(/\\([0-9a-fA-F]{1,6}[ \t\n]?|[^])/g, (m, e) =>
    /^[0-9a-fA-F]/.test(e) ? String.fromCodePoint(Math.min(parseInt(e, 16) || 0xFFFD, 0x10FFFF)) : e).toLowerCase();
  if (!/\[\s*(?:[^\]|=]*\|)?\s*value\s*(?:[\]~|^$*]|=)/.test(plain)) return false;
  return deepAll('input').some(el => isPw(el) && el.value);
}
function maskSecretAttributes(orig, copy) {
  const a = orig.localName === 'input' ? [orig, ...orig.querySelectorAll('input')] : [...orig.querySelectorAll('input')];
  const b = copy.localName === 'input' ? [copy, ...copy.querySelectorAll('input')] : [...copy.querySelectorAll('input')];
  a.forEach((el, i) => { if (b[i] && isPw(el) && b[i].hasAttribute('value')) b[i].setAttribute('value', '••••••••'); });
}
// Bullets of the real length: the type tool compares before/after to see whether typing landed.
function shownValue(el) { return isPw(el) ? '•'.repeat(valueText(el).length) : maskCard(valueText(el)); }
function valueOf(el, role) {
  const tag = el.localName;
  if (tag === 'select') { const o = el.selectedOptions; return o && o.length ? [...o].map(x => norm(x.text)).join(', ') : ''; }
  if (tag === 'input' || tag === 'textarea') {
    const type = (el.type || '').toLowerCase();
    if (['checkbox','radio','button','submit','reset','image'].includes(type)) return null;
    if (type === 'file') return el.files && el.files.length ? [...el.files].map(f => f.name).join(', ') : '';
    if (isPw(el)) return el.value ? '•'.repeat(Math.min(el.value.length, 8)) : '';
    return maskCard(clip(el.value || '', 200));
  }
  if (role === 'textbox' && el.isContentEditable) return clip(norm(el.innerText), 200);
  if (['slider','spinbutton','progressbar','meter'].includes(role)) return el.getAttribute('aria-valuetext') || el.getAttribute('aria-valuenow') || (el.value !== undefined ? String(el.value) : null);
  return null;
}

// ---------- snapshot ----------
function childNodesOf(el) {
  if (el.shadowRoot) return el.shadowRoot.childNodes;
  if (el.localName === 'slot') { const a = el.assignedNodes({ flatten: true }); return a.length ? a : el.childNodes; }
  return el.childNodes;
}
function walk(parent, out, ctx) {
  for (const n of childNodesOf(parent)) {
    if (n.nodeType === 3) { if (!ctx.noText && !(ctx.used && ctx.used.has(n))) { const t = norm(n.data); if (t) pushText(out, t); } continue; }
    if (n.nodeType === 1) visit(n, out, ctx);
  }
}
function pushText(out, t) {
  const last = out[out.length - 1];
  if (last && last.text !== undefined) last.text += ' ' + t; else out.push({ text: t });
}
function visit(el, out, ctx) {
  const tag = el.localName;
  if (SKIP.has(tag) || el.getAttribute('aria-hidden') === 'true' || el.inert) return;
  if (tag === 'input' && el.type === 'hidden') return;
  const v = vis(el);
  if (v === 'no') return;
  if (ctx.viewport && v === 'yes') {
    const r = el.getBoundingClientRect();
    if (r.width + r.height > 0 && (r.bottom < -40 || r.top > ctx.vh + 40 || r.right < 0 || r.left > ctx.vw)) {
      const cs = getComputedStyle(el); if (cs.position !== 'fixed' && cs.position !== 'sticky') return;
    }
  }
  let cs = null, pointer = ctx.pointer;
  if (v === 'yes' && !el.hasAttribute('role') && (el.firstElementChild === null
      ? !/^(a|button|input|select|textarea|option|img|label|iframe|br|hr|svg)$/.test(tag)
      : !/^(a|button|input|select|textarea|option|h\d|img|li|ul|ol|p|td|tr|th|table|nav|main|header|footer|aside|form|section|article|label|iframe)$/.test(tag))) {
    cs = getComputedStyle(el);
  }
  if (v === 'hidden') { walk(el, out, { ...ctx, noText: true }); return; }
  // A <label> already names its (visible) control: don't repeat its text.
  if (tag === 'label' && el.control && el.control !== el && vis(el.control) === 'yes') {
    if (el.contains(el.control)) walk(el, out, { ...ctx, noText: true });
    return;
  }
  const role = v === 'yes' ? roleOf(el, { pointer, cs }) : null;
  if (cs) pointer = cs.cursor === 'pointer';
  if (!role) { walk(el, out, { ...ctx, pointer }); return; }
  if (ctx.interactive && !INTERACTIVE.has(role) && role !== 'heading' && role !== 'iframe' && role !== 'dialog') { walk(el, out, { ...ctx, pointer }); return; }
  const container = isContainer(el, role);
  // Its text comes with its content: only a name the page gave it.
  const name = container ? norm(el.getAttribute('aria-label') || el.getAttribute('title') || '') : nameOf(el, role);
  const item = { role, ref: refOf(el), name: clip(name, 150), props: props(el, role), children: [] };
  if (isToggle(el) && !el.getAttribute('aria-label') && !el.getAttribute('title')) { const t = adjacentText(el); if (t && ctx.used) ctx.used.add(t); }
  if (role === 'link') { const h = hrefOf(el); if (h) item.href = h; }
  const value = valueOf(el, role);
  if (value !== null && value !== undefined && value !== '') item.value = value;
  if (role === 'iframe') {
    let d = null, blocked = false;
    try { d = el.contentDocument; } catch (e) { blocked = true; }
    if (d && d.documentElement) walk(d.body || d.documentElement, item.children, { ...ctx, viewport: false });
    else if (!blocked && !d && !el.src && !el.srcdoc) item.props += ' [empty]';
    else {
      // Another origin (or sandboxed): Kite fills it in from the frame itself (AgentFrames).
      const o = frameOrigin(el);
      item.xframe = { x: o.x, y: o.y, w: o.w, h: o.h, src: el.src || '' };
      item.props += ' [cross-origin ' + clip(el.src || '', 100) + ']';
    }
  } else if (tag === 'select') {
    const opts = [...el.options];
    for (const o of opts.slice(0, 25)) item.children.push({ role: 'option', ref: refOf(o), name: clip(norm(o.text), 80), props: o.selected ? ' [selected]' : '', children: [] });
    if (opts.length > 25) item.children.push({ text: `… ${opts.length - 25} more options (use select_option with the value or label)` });
  } else if (container || !LEAF.has(role)) {
    walk(el, item.children, { ...ctx, pointer, noText: ctx.noText || role === 'heading' });
  }
  out.push(item);
}
function inlineText(item) {
  return item.children.map(c => c.text !== undefined ? c.text : (c.name || '')).join(' ').replace(/\s+([,.;:!?)])/g, '$1');
}
const WRAP = new Set(['listitem', 'paragraph', 'group', 'form', 'figure', 'label']);
function serialize(items, depth, lines, marks) {
  const pad = '  '.repeat(depth);
  for (let it of items) {
    // An unnamed wrapper around a single element ("listitem > link") says nothing: show the element.
    while (it.text === undefined && WRAP.has(it.role) && !it.name && !it.props && it.value === undefined && !it.xframe
           && it.children.length === 1 && it.children[0].text === undefined) it = it.children[0];
    if (it.text !== undefined) { lines.push(pad + '- text: ' + clip(it.text, 400)); continue; }
    if (it.xframe && marks) marks.push(Object.assign({ line: lines.length, depth }, it.xframe));
    let line = pad + '- ' + it.role + (it.name ? ' ' + q(it.name) : '') + it.props + ' [ref=' + it.ref + ']';
    if (it.href) line += ' -> ' + it.href;
    let kids = it.children;
    const onlyInline = kids.length && kids.every(c => c.text !== undefined || LEAF.has(c.role));
    if (it.value !== undefined) line += ': ' + q(it.value);
    else if (kids.length === 1 && kids[0].text !== undefined) { line += ': ' + clip(kids[0].text, 400); kids = []; }
    else if (onlyInline && TEXTY.has(it.role) && kids.some(c => c.text !== undefined)) {
      line += ': ' + clip(inlineText(it), 400);
      kids = kids.filter(c => c.text === undefined);
    }
    if (!kids.length && !it.name && it.value === undefined && !INTERACTIVE.has(it.role) && !['img','separator','iframe','heading'].includes(it.role) && !line.includes(': ')) continue;
    lines.push(kids.length ? line + ':' : line);
    if (kids.length) serialize(kids, depth + 1, lines, marks);
  }
}
function snapshot(a) {
  if (a.base && nextRef < a.base) nextRef = a.base;
  const root = a.ref || a.selector ? target(a) : (document.body || document.documentElement);
  const items = [];
  const ctx = { interactive: !!a.interactive, viewport: !!a.viewport, vw: innerWidth, vh: innerHeight, pointer: false, noText: !!a.interactive, used: new WeakSet() };
  if (root === document.body || root === document.documentElement) walk(root, items, ctx); else visit(root, items, ctx);
  const lines = [], marks = [];
  serialize(items, 0, lines, marks);
  const max = a.max || 20000, offset = Math.max(0, a.offset || 0);
  const outLines = [];
  let size = 0, i = offset;
  for (; i < lines.length; i++) {
    if (size + lines[i].length + 1 > max && outLines.length) break;
    outLines.push(lines[i]); size += lines[i].length + 1;
  }
  const dialogs = [...document.querySelectorAll('dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true]')].filter(visible).length;
  return { text: outLines.join('\n'), total: lines.length, from: offset, next: i < lines.length ? i : null, nextRef,
           xframes: marks.filter(m => m.line >= offset && m.line < i && m.w * m.h > 4),
           title: document.title, url: location.href, scrollY: Math.round(scrollY),
           scrollHeight: Math.round(document.documentElement.scrollHeight), viewportHeight: innerHeight, modals: dialogs };
}

// ---------- geometry & actions ----------
// Top-left of an iframe's content box in this document's top viewport (CSS px).
function frameOrigin(el) {
  const r = el.getBoundingClientRect(), cs = getComputedStyle(el);
  let x = r.left + el.clientLeft + parseFloat(cs.paddingLeft || 0), y = r.top + el.clientTop + parseFloat(cs.paddingTop || 0);
  let win = el.ownerDocument.defaultView;
  while (win && win !== window && win.frameElement) {
    const fe = win.frameElement, fr = fe.getBoundingClientRect();
    x += fr.left + fe.clientLeft; y += fr.top + fe.clientTop;
    win = win.parent;
  }
  return { x, y, w: el.clientWidth, h: el.clientHeight };
}
function point(el, scroll) {
  if (scroll !== false) {
    const r0 = el.getBoundingClientRect();
    if (r0.top < 0 || r0.left < 0 || r0.bottom > innerHeight || r0.right > innerWidth || r0.width === 0)
      el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
  }
  const rects = [...el.getClientRects()].filter(r => r.width > 0 && r.height > 0);
  let r = rects[0] || el.getBoundingClientRect();
  if (rects.length > 1) { // multi-line link: first rect visible in viewport
    r = rects.find(x => x.top >= 0 && x.bottom <= innerHeight) || r;
  }
  let x = r.left + r.width / 2, y = r.top + r.height / 2;
  const localX = x, localY = y;
  let win = el.ownerDocument.defaultView;
  while (win && win !== window && win.frameElement) {
    const fe = win.frameElement, fr = fe.getBoundingClientRect();
    x += fr.left + fe.clientLeft; y += fr.top + fe.clientTop;
    win = win.parent;
  }
  const vv = window.visualViewport;
  if (vv && vv.scale !== 1) { x = (x - vv.offsetLeft) * vv.scale; y = (y - vv.offsetTop) * vv.scale; }
  let covered = null;
  const hit = el.ownerDocument.elementFromPoint(localX, localY);
  if (r.width === 0 || r.height === 0) covered = 'element has no size (hidden?)';
  else if (hit && hit !== el && !el.contains(hit) && !(hit.shadowRoot && hit.contains(el)) && !(el.labels && [...el.labels].some(l => l.contains(hit)))) {
    let h = hit; while (h && h.shadowRoot && h.shadowRoot.elementFromPoint) { const inner = h.shadowRoot.elementFromPoint(localX, localY); if (!inner || inner === h) break; h = inner; }
    if (!(h === el || el.contains(h))) covered = describe(hit);
  }
  const inView = x >= 0 && y >= 0 && x <= innerWidth && y <= innerHeight;
  const role = el.getAttribute('role');
  const toggle = (el.localName === 'input' && /^(checkbox|radio)$/i.test(el.type)) || role === 'checkbox' || role === 'radio' || role === 'switch'
    || (el.localName === 'label' && el.control && /^(checkbox|radio)$/i.test(el.control.type || ''));
  return { x, y, w: r.width, h: r.height, vw: innerWidth, covered, inView, desc: describe(el), tag: el.localName, ref: refOf(el),
           type: (el.type || '').toLowerCase(), editable: isEditable(el), toggle };
}
function isEditable(el) {
  if (el.isContentEditable) return true;
  if (el.localName === 'textarea') return !el.readOnly && !el.disabled;
  if (el.localName === 'input') return !['checkbox','radio','button','submit','reset','image','file','range','color','hidden'].includes((el.type || 'text').toLowerCase()) && !el.readOnly && !el.disabled;
  return false;
}
function editableIn(el) {
  if (isEditable(el)) return el;
  const inner = el.querySelector('input:not([type=hidden]):not([type=checkbox]):not([type=radio]),textarea,[contenteditable=""],[contenteditable=true]');
  if (inner) return inner;
  if (el.localName === 'label' && el.control && isEditable(el.control)) return el.control;
  return null;
}
function jsClick(el, x, y, a) {
  const o = { bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, button: a.button === 'right' ? 2 : 0,
              ctrlKey: !!a.ctrl, shiftKey: !!a.shift, altKey: !!a.alt, metaKey: !!a.meta };
  if (a.button === 'right') { el.dispatchEvent(new MouseEvent('contextmenu', o)); return; }
  el.dispatchEvent(new PointerEvent('pointerover', o)); el.dispatchEvent(new MouseEvent('mouseover', o));
  el.dispatchEvent(new PointerEvent('pointerdown', { ...o, buttons: 1 })); el.dispatchEvent(new MouseEvent('mousedown', { ...o, buttons: 1 }));
  if (el.focus) el.focus({ preventScroll: true });
  el.dispatchEvent(new PointerEvent('pointerup', o)); el.dispatchEvent(new MouseEvent('mouseup', o));
  el.click();
  if (a.count === 2) el.dispatchEvent(new MouseEvent('dblclick', { ...o, detail: 2 }));
}
function setNativeValue(el, value) {
  const proto = el.localName === 'textarea' ? HTMLTextAreaElement.prototype : el.localName === 'select' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
  const d = Object.getOwnPropertyDescriptor(proto, 'value');
  d.set.call(el, value);
}
// CSS :hover where WebKit doesn't apply it (a window in an inactive app): rules of
// readable style sheets are copied with :hover → [data-kite-hover], set on the element
// and its ancestors until the next hover.
let hoverSheet = null;
function hoverCSS(el) {
  for (const n of document.querySelectorAll('[data-kite-hover]')) n.removeAttribute('data-kite-hover');
  if (hoverSheet) { hoverSheet.remove(); hoverSheet = null; }
  if (el.matches(':hover')) return false;
  const rules = [];
  const scan = list => { for (const r of list) {
    if (r.cssRules && !r.selectorText) { try { if (r.media) rules.push('@media ' + r.media.mediaText + '{'); scan(r.cssRules); if (r.media) rules.push('}'); } catch (e) {} continue; }
    if (r.selectorText && r.selectorText.includes(':hover')) rules.push(r.cssText.replace(/:hover/g, '[data-kite-hover]'));
  } };
  for (const sheet of document.styleSheets) { try { scan(sheet.cssRules); } catch (e) {} }
  if (!rules.length) return false;
  for (let n = el; n && n.nodeType === 1; n = n.parentElement || (n.getRootNode() && n.getRootNode().host)) n.setAttribute('data-kite-hover', '');
  hoverSheet = document.createElement('style');
  hoverSheet.textContent = rules.join('\n');
  (document.head || document.documentElement).appendChild(hoverSheet);
  return true;
}
const VALUE_TYPES = /^(date|time|datetime-local|month|week|color|range)$/i;
function fire(el, type) { el.dispatchEvent(new Event(type, { bubbles: true, composed: true })); }
function valueText(el) { return el.isContentEditable ? el.innerText : (el.value !== undefined ? String(el.value) : ''); }

const ops = {
  // A password field showing its value in clear text (after a reveal control): screenshots and PDFs would show it.
  secretShown: () => ({ shown: [...document.querySelectorAll('input')].some(el => (el.type || '').toLowerCase() !== 'password' && el.value && isPw(el)) }),
  ping: () => ({ ok: true, url: location.href, title: document.title, readyState: document.readyState, vw: innerWidth, vh: innerHeight, sh: Math.round(document.documentElement.scrollHeight) }),
  scrollBy(a) { window.scrollBy({ left: a.x || 0, top: a.y || 0, behavior: 'instant' }); return { scrollY: Math.round(scrollY) }; },
  snapshot,
  resolve(a) { return point(target(a), a.scroll); },
  pointInfo(a) {
    const el = document.elementFromPoint(a.x, a.y);
    return { vw: innerWidth, desc: el ? describe(el) : null, ref: el ? refOf(el) : null };
  },
  jsClick(a) {
    let el;
    if (a.ref || a.selector || a.text) el = target(a);
    else el = document.elementFromPoint(a.x, a.y);
    if (!el) throw new Error('Nothing at that point.');
    const p = point(el, true);
    jsClick(el, p.x, p.y, a);
    return { desc: describe(el) };
  },
  jsHover(a) {
    const el = target(a), p = point(el, true);
    const o = { bubbles: true, cancelable: true, composed: true, view: window, clientX: p.x, clientY: p.y };
    if (!el.matches(':hover')) {   // native moves already fired these when they reached the page
      for (const t of ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove'])
        el.dispatchEvent(t.startsWith('pointer') ? new PointerEvent(t, o) : new MouseEvent(t, o));
    }
    return { desc: describe(el), emulated: hoverCSS(el) };
  },
  focusForTyping(a) {
    const base = target(a);
    if (base.localName === 'input' && VALUE_TYPES.test(base.type)) {
      return { ref: refOf(base), desc: describe(base), value: base.value, setValue: (base.type || '').toLowerCase() };
    }
    if (base.localName === 'select') return { ref: refOf(base), desc: describe(base), select: true };
    const el = editableIn(base);
    if (!el) throw new Error(describe(base) + ' is not a text field. Use click, select_option, or a ref of an input/textarea/contenteditable.');
    el.scrollIntoView({ block: 'center', behavior: 'instant' });
    el.focus({ preventScroll: true });
    if (a.clear) {
      if (el.isContentEditable) { const r = document.createRange(); r.selectNodeContents(el); const s = getSelection(); s.removeAllRanges(); s.addRange(r); }
      else if (el.select) el.select();
    } else if (!el.isContentEditable && el.setSelectionRange) {
      try { const n = el.value.length; el.setSelectionRange(n, n); } catch (e) {}
    } else if (el.isContentEditable) {
      const r = document.createRange(); r.selectNodeContents(el); r.collapse(false); const s = getSelection(); s.removeAllRanges(); s.addRange(r);
    }
    return { ref: refOf(el), desc: describe(el), value: shownValue(el), secret: isPw(el),
             focused: document.activeElement === el || (el.getRootNode().activeElement === el) };
  },
  focus(a) { const el = target(a); el.scrollIntoView({ block: 'center', behavior: 'instant' }); if (el.focus) el.focus({ preventScroll: true }); return { desc: describe(el) }; },
  setValue(a) {
    const el = byRef(a.ref);
    if (el.focus) el.focus({ preventScroll: true });
    setNativeValue(el, String(a.value));
    fire(el, 'input'); fire(el, 'change');
    return { value: el.value, desc: describe(el) };
  },
  readValue(a) { const el = byRef(a.ref); return { value: shownValue(el), focused: el.getRootNode().activeElement === el }; },
  clearValue(a) {
    const el = byRef(a.ref);
    if (el.isContentEditable) { el.focus(); document.execCommand('selectAll'); document.execCommand('delete'); }
    else { setNativeValue(el, ''); fire(el, 'input'); }
    return { value: valueText(el) };
  },
  insertText(a) {
    const el = byRef(a.ref);
    el.focus({ preventScroll: true });
    let ok = false;
    try { ok = document.execCommand('insertText', false, a.text); } catch (e) {}
    if (!ok || !valueText(el).includes(a.text)) {
      if (!el.isContentEditable) { setNativeValue(el, (a.replace ? '' : el.value) + a.text); fire(el, 'input'); }
      else el.textContent = (a.replace ? '' : el.textContent) + a.text;
    }
    fire(el, 'change');
    return { value: valueText(el) };
  },
  jsKey(a) {
    const el = document.activeElement && document.activeElement !== document.body ? document.activeElement : (document.body || document.documentElement);
    const init = { key: a.key, code: a.code || '', bubbles: true, cancelable: true, composed: true, shiftKey: !!a.shift, ctrlKey: !!a.ctrl, altKey: !!a.alt, metaKey: !!a.meta };
    const go = el.dispatchEvent(new KeyboardEvent('keydown', init));
    if (go && a.key.length === 1 && !a.ctrl && !a.meta && isEditable(el)) document.execCommand('insertText', false, a.key);
    if (go && a.key === 'Enter') {
      if (el.form && el.localName === 'input') { if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit(); }
      else if (el.localName === 'a' || el.localName === 'button') el.click();
    }
    if (go && a.key === 'Backspace' && isEditable(el)) document.execCommand('delete');
    el.dispatchEvent(new KeyboardEvent('keyup', init));
    return { desc: describe(el) };
  },
  info(a) {
    const el = target(a);
    return { ref: refOf(el), tag: el.localName, type: (el.type || '').toLowerCase(), role: roleOf(el, null), desc: describe(el),
             checked: el.localName === 'label' && el.control ? !!el.control.checked : el.checked === undefined ? (el.getAttribute('aria-checked') === 'true') : el.checked, editable: isEditable(el),
             value: shownValue(el), isSelect: el.localName === 'select', isFile: el.localName === 'input' && el.type === 'file' };
  },
  selectOption(a) {
    const el = target(a);
    const sel = el.localName === 'select' ? el : el.querySelector('select');
    if (!sel) throw new Error(describe(el) + ' is not a <select>. For custom dropdowns, click it and then click the option ref.');
    const wanted = (a.values || []).map(v => String(v).toLowerCase().trim());
    const chosen = [];
    for (const o of sel.options) {
      const hit = wanted.includes(o.value.toLowerCase()) || wanted.includes(norm(o.text).toLowerCase()) || wanted.includes(norm(o.label).toLowerCase());
      if (sel.multiple) o.selected = hit; else if (hit && !chosen.length) { sel.value = o.value; }
      if (hit) chosen.push(norm(o.text));
      if (hit && !sel.multiple) break;
    }
    if (!chosen.length) throw new Error('No option matches ' + q(a.values) + '. Options: ' + [...sel.options].slice(0, 30).map(o => q(norm(o.text)) + (o.value !== norm(o.text) ? ' (value ' + q(o.value) + ')' : '')).join(', '));
    fire(sel, 'input'); fire(sel, 'change');
    return { desc: describe(sel), selected: chosen };
  },
  scroll(a) {
    let el = null;
    if (a.ref || a.selector) el = target(a);
    if (el && !a.direction && !a.to) {
      el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
      return { desc: describe(el), scrollY: Math.round(scrollY) };
    }
    const scrollable = n => { if (!n || n.nodeType !== 1) return false; const cs = getComputedStyle(n); return /(auto|scroll|overlay)/.test(cs.overflowY + cs.overflowX) && (n.scrollHeight > n.clientHeight + 1 || n.scrollWidth > n.clientWidth + 1); };
    let box = el;
    while (box && !scrollable(box)) box = box.parentElement;
    const doc = document.scrollingElement || document.documentElement;
    if (!box) {
      if (doc.scrollHeight > innerHeight + 1 || doc.scrollWidth > innerWidth + 1) box = doc;
      else { let n = document.elementFromPoint(innerWidth / 2, innerHeight / 2); while (n && !scrollable(n)) n = n.parentElement; box = n || doc; }
    }
    const isDoc = box === doc;
    const h = isDoc ? innerHeight : box.clientHeight, w = isDoc ? innerWidth : box.clientWidth;
    const amount = a.amount || Math.round(((a.direction === 'left' || a.direction === 'right') ? w : h) * 0.85);
    if (a.to === 'top') box.scrollTo({ top: 0, behavior: 'instant' });
    else if (a.to === 'bottom') box.scrollTo({ top: box.scrollHeight, behavior: 'instant' });
    else {
      const dx = a.direction === 'left' ? -amount : a.direction === 'right' ? amount : 0;
      const dy = a.direction === 'up' ? -amount : (a.direction === 'down' || !a.direction) ? amount : 0;
      box.scrollBy({ left: dx, top: dy, behavior: 'instant' });
    }
    const top = isDoc ? scrollY : box.scrollTop;
    return { container: isDoc ? 'page' : describe(box), scrollY: Math.round(top), scrollHeight: box.scrollHeight, viewportHeight: h,
             atTop: top <= 0, atBottom: top + h >= box.scrollHeight - 2 };
  },
  setFiles(a) {
    const el = target(a);
    const input = el.localName === 'input' && el.type === 'file' ? el : el.querySelector('input[type=file]');
    if (!input) throw new Error(describe(el) + ' is not a file input.');
    const dt = new DataTransfer();
    for (const f of a.files) {
      const bin = atob(f.b64), bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      dt.items.add(new File([bytes], f.name, { type: f.type || 'application/octet-stream', lastModified: Date.now() }));
    }
    input.files = dt.files;
    fire(input, 'input'); fire(input, 'change');
    return { desc: describe(input), files: [...input.files].map(f => f.name) };
  },
  text: readable,
  html(a) {
    let el = a.selector ? deepQuery(a.selector) : document.documentElement;
    if (a.ref) el = byRef(a.ref);
    if (!el) throw new Error('No element matches selector ' + q(a.selector));
    let html;
    const c = el.cloneNode(true);
    maskSecretAttributes(el, c);
    if (a.raw) html = c.outerHTML;
    else {
      for (const n of c.querySelectorAll('script,style,noscript,template,link[rel=stylesheet],link[rel=preload],meta')) n.remove();
      for (const n of c.querySelectorAll('svg')) n.innerHTML = '';
      for (const n of c.querySelectorAll('[style]')) n.removeAttribute('style');
      html = c.outerHTML.replace(/<!--[\s\S]*?-->/g, '').replace(/\n\s*\n+/g, '\n');
    }
    const max = a.max || 40000, off = a.offset || 0;
    return { html: html.slice(off, off + max), total: html.length, next: off + max < html.length ? off + max : null };
  },
  find(a) {
    const needle = a.caseSensitive ? a.text : a.text.toLowerCase();
    const hits = [];
    let total = 0;
    const scan = root => eachText(root, n => {
        const data = a.caseSensitive ? n.data : n.data.toLowerCase();
        let i = data.indexOf(needle);
        if (i < 0) return;
        const p = n.parentElement;
        if (!p || !visible(p) || SKIP.has(p.localName)) return;
        for (; i >= 0; i = data.indexOf(needle, i + needle.length)) {
          total++;
          if (hits.length >= (a.max || 25)) continue;
          const el = (isToggle(sibEl(n, -1)) ? sibEl(n, -1) : null) || p.closest('a,button,[role=button],[role=link],[role=tab],[role=menuitem],label,summary,input,select,textarea,h1,h2,h3,h4,h5,h6,li,td,th,p') || p;
          const full = norm(n.data), at = Math.max(0, norm(n.data.slice(0, i)).length);
          const ctx = (at > 60 ? '…' : '') + full.slice(Math.max(0, at - 60), at + needle.length + 60) + (at + needle.length + 60 < full.length ? '…' : '');
          hits.push({ ref: refOf(el), desc: describe(el), context: ctx });
        }
      });
    scan(document.body || document.documentElement);
    return { total, hits };
  },
  async waitFor(a) {
    const deadline = Date.now() + (a.timeout || 10000);
    const state = a.state || (a.gone ? 'hidden' : 'visible');
    const check = () => {
      let el = null;
      if (a.selector) el = deepQuery(a.selector);
      else if (a.text) { try { el = byText(a.text); } catch (e) { el = null; } }
      if (state === 'detached') return !el ? { ok: true } : null;
      const shown = el && (state === 'attached' || visible(el));
      if (state === 'hidden') return !shown ? { ok: true } : null;
      return shown ? { ok: true, ref: refOf(el), desc: describe(el) } : null;
    };
    if (a.once) return check() || { ok: false };
    for (;;) {
      const r = check();
      if (r) return r;
      if (Date.now() > deadline) return { ok: false };
      await new Promise(res => setTimeout(res, 100));
    }
  },
  links(a) {
    const f = (a.filter || '').toLowerCase(), out = [];
    let total = 0;
    for (const el of document.querySelectorAll('a[href],area[href]')) {
      const href = el.href;
      if (!href || /^javascript:/i.test(href) || !visible(el)) continue;
      const text = clip(norm(el.innerText || el.getAttribute('aria-label') || el.title || el.getAttribute('alt') || ''), 100);
      if (f && !text.toLowerCase().includes(f) && !href.toLowerCase().includes(f)) continue;
      total++;
      if (out.length < (a.max || 100)) out.push({ ref: refOf(el), text, href: clip(href, 200) });
    }
    return { links: out, total };
  },
  drag(a) {
    // Script events (HTML5 drag and drop and pointer/mouse sequences): a native
    // drag would start a system drag session that could reach other apps.
    const src = target({ ref: a.ref, selector: a.selector, text: a.text });
    const dst = (a.toRef || a.toSelector || a.toText) ? target({ ref: a.toRef, selector: a.toSelector, text: a.toText }) : null;
    if (dst) dst.scrollIntoView({ block: 'center', behavior: 'instant' });
    src.scrollIntoView({ block: 'nearest', behavior: 'instant' });
    const c = (el) => { const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; };
    const p1 = c(src), p2 = dst ? c(dst) : { x: a.x, y: a.y };
    if (p2.x === undefined || p2.y === undefined) throw new Error('Pass to_ref, to_selector, to_text, or to_x and to_y.');
    const at = (p) => document.elementFromPoint(p.x, p.y) || dst || document.body;
    const o = (p, extra) => Object.assign({ bubbles: true, cancelable: true, composed: true, view: window, clientX: p.x, clientY: p.y, screenX: p.x, screenY: p.y }, extra || {});
    src.dispatchEvent(new PointerEvent('pointerdown', o(p1, { buttons: 1, isPrimary: true })));
    src.dispatchEvent(new MouseEvent('mousedown', o(p1, { buttons: 1 })));
    const draggable = src.closest('[draggable=true]') || (src.localName === 'a' && src.href) || (src.localName === 'img');
    const dt = new DataTransfer();
    let cancelled = false;
    if (draggable) cancelled = !src.dispatchEvent(new DragEvent('dragstart', o(p1, { dataTransfer: dt })));
    const steps = 8;
    let last = src;
    for (let i = 1; i <= steps; i++) {
      const p = { x: p1.x + (p2.x - p1.x) * i / steps, y: p1.y + (p2.y - p1.y) * i / steps };
      const el = at(p);
      if (draggable && !cancelled) {
        if (el !== last) { el.dispatchEvent(new DragEvent('dragenter', o(p, { dataTransfer: dt }))); if (last !== src) last.dispatchEvent(new DragEvent('dragleave', o(p, { dataTransfer: dt }))); }
        src.dispatchEvent(new DragEvent('drag', o(p, { dataTransfer: dt })));
        el.dispatchEvent(new DragEvent('dragover', o(p, { dataTransfer: dt })));
      } else {
        el.dispatchEvent(new PointerEvent('pointermove', o(p, { buttons: 1, isPrimary: true })));
        el.dispatchEvent(new MouseEvent('mousemove', o(p, { buttons: 1 })));
      }
      last = el;
    }
    const end = at(p2);
    if (draggable && !cancelled) {
      end.dispatchEvent(new DragEvent('drop', o(p2, { dataTransfer: dt })));
      src.dispatchEvent(new DragEvent('dragend', o(p2, { dataTransfer: dt })));
    }
    end.dispatchEvent(new PointerEvent('pointerup', o(p2, { isPrimary: true })));
    end.dispatchEvent(new MouseEvent('mouseup', o(p2)));
    return { from: describe(src), to: describe(end), html5: !!draggable && !cancelled };
  },
  async networkIdle(a) {
    const idle = a.idle || 500, deadline = Date.now() + (a.timeout || 10000);
    let count = performance.getEntriesByType('resource').length, last = Date.now();
    for (;;) {
      await new Promise(res => setTimeout(res, 100));
      const n = performance.getEntriesByType('resource').length;
      if (n !== count) { count = n; last = Date.now(); }
      if (document.readyState === 'complete' && Date.now() - last >= idle) return { ok: true, resources: n };
      if (Date.now() > deadline) return { ok: false, resources: n };
    }
  },
  storage(a) {
    const s = a.type === 'session' ? sessionStorage : localStorage;
    switch (a.action) {
      case 'set': s.setItem(String(a.key), String(a.value === undefined ? '' : a.value)); return { ok: true, count: s.length };
      case 'remove': s.removeItem(String(a.key)); return { ok: true, count: s.length };
      case 'clear': s.clear(); return { ok: true, count: 0 };
    }
    if (a.key !== undefined && a.key !== null) return { value: s.getItem(String(a.key)) };
    const items = {};
    for (let i = 0; i < s.length && i < 200; i++) { const k = s.key(i), v = s.getItem(k) || ''; items[k] = v.length > 500 ? v.slice(0, 500) + '…' : v; }
    return { items, count: s.length };
  },
  resources(a) {
    const nav = performance.getEntriesByType('navigation')[0];
    const list = performance.getEntriesByType('resource').map(e => ({ u: e.name, t: e.initiatorType, d: Math.round(e.duration), z: e.transferSize || e.encodedBodySize || 0, s: e.responseStatus || 0 }));
    if (a.clear) performance.clearResourceTimings();
    return { nav: nav ? { u: location.href, s: nav.responseStatus || 0, d: Math.round(nav.duration), t: nav.type } : null, list };
  },
  media() {
    const v = [...document.querySelectorAll('video')];
    return { videos: v.length, pip: v.some(x => x.webkitPresentationMode === 'picture-in-picture') || !!document.pictureInPictureElement };
  },
};

// ---------- readable text ----------
function pickMain() {
  const body = document.body || document.documentElement;
  const len = el => (el.innerText || '').length;
  const arts = [...document.querySelectorAll('article')].filter(visible);
  if (arts.length === 1 && len(arts[0]) > 400) return arts[0];
  const main = [...document.querySelectorAll('main,[role=main]')].filter(visible).sort((x, y) => len(y) - len(x))[0];
  if (main && len(main) > 400) return main;
  const scores = new Map();
  const add = (el, s) => { if (el && el !== body.parentElement) scores.set(el, (scores.get(el) || 0) + s); };
  for (const p of document.querySelectorAll('p,pre,blockquote,td')) {
    const t = (p.textContent || '').trim();
    if (t.length < 25) continue;
    const s = 1 + t.split(',').length / 10 + Math.min(t.length / 100, 3);
    add(p.parentElement, s); add(p.parentElement && p.parentElement.parentElement, s / 2);
  }
  let best = null, bestScore = 0;
  for (const [el, s] of scores) {
    const text = (el.textContent || '').length || 1;
    let links = 0; for (const l of el.querySelectorAll('a')) links += (l.textContent || '').length;
    const score = s * (1 - links / text);
    if (score > bestScore) { best = el; bestScore = score; }
  }
  return best && len(best) > 200 ? best : body;
}
const NOISE = new Set(['nav','aside','footer','script','style','noscript','template','svg','canvas','button','select','iframe','dialog','form']);
const NOISE_ROLES = new Set(['navigation','complementary','contentinfo','banner','search','menu','menubar','toolbar','dialog','alert']);
const BLOCK = /^(p|div|section|article|main|header|li|ul|ol|dl|dt|dd|table|tr|blockquote|pre|figure|figcaption|h[1-6]|br|hr|details|summary|address|caption)$/;
function readable(a) {
  const root = a.selector ? deepQuery(a.selector) : (a.all ? (document.body || document.documentElement) : pickMain());
  if (!root) throw new Error('No element matches selector ' + q(a.selector));
  const out = [];
  const links = !!a.links;
  const walkT = (node, inPre) => {
    for (const n of childNodesOf(node)) {
      if (n.nodeType === 3) { out.push(inPre ? n.data : n.data.replace(/\s+/g, ' ')); continue; }
      if (n.nodeType !== 1) continue;
      const tag = n.localName;
      if (!a.all && (NOISE.has(tag) || NOISE_ROLES.has(n.getAttribute('role')))) continue;
      if (SKIP.has(tag) || n.getAttribute('aria-hidden') === 'true') continue;
      if (/(^|\s)(mw-editsection|navbox|noprint|reflist-hidden|sr-only|visually-hidden)(\s|$)/.test(n.className && n.className.baseVal === undefined ? n.className : '')) continue;
      const v = vis(n); if (v === 'no' || v === 'hidden') continue;
      if (tag === 'br') { out.push('\n'); continue; }
      if (tag === 'img') { if (a.images && n.alt) out.push(`![${n.alt}]`); continue; }
      const block = BLOCK.test(tag);
      if (block) out.push('\n');
      if (/^h[1-6]$/.test(tag)) out.push('\n' + '#'.repeat(+tag[1]) + ' ');
      else if (tag === 'li') out.push('- ');
      else if ((tag === 'td' || tag === 'th') && n.previousElementSibling) out.push(' | ');
      if (links && tag === 'a' && n.href) {
        const t = norm(n.innerText); if (t) out.push(`[${t}](${n.href})`); continue;
      }
      walkT(n, inPre || tag === 'pre');
      if (block) out.push(tag === 'p' || /^h[1-6]$/.test(tag) ? '\n\n' : '\n');
    }
  };
  walkT(root, false);
  let text = out.join('').replace(/[ \t ]+/g, ' ').replace(/ *\n */g, '\n').replace(/\n{3,}/g, '\n\n').replace(/^[ |]+$/gm, '').replace(/\n{3,}/g, '\n\n').trim();
  const max = a.max || 20000, off = a.offset || 0;
  return { title: document.title, url: location.href, text: text.slice(off, off + max), total: text.length,
           next: off + max < text.length ? off + max : null,
           root: root === document.body ? 'body' : describe(root) };
}

globalThis.kiteRef = byRef;   // for evaluate_js: kiteRef('e12') -> Element
return {
  byRef,
  async run(op, a) {
    const f = ops[op];
    if (!f) throw new Error('unknown op ' + op);
    a = a || {};
    PREFIX = a.prefix || '';
    if (a.base && nextRef < a.base) nextRef = a.base;
    const r = await f(a);
    return { r: r === undefined ? null : r, n: nextRef };
  },
};
}
"""#
}
