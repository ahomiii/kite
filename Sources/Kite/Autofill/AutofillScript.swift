import Foundation

/// The address and card content script (Kite's isolated world, every frame). Pages only get
/// `loader`: one listener. The rest arrives the first time a form field gets the focus.
enum AutofillScript {
    static let loader = #"""
(() => {
'use strict';
// The user typed into this document (any field, editor or chat box): Kite then doesn't sleep the
// tab (TabLifecycle protections, Chrome's HadUserEdits). Once per document, trusted input only.
addEventListener('input', function edit(e) {
  if (!e.isTrusted) return;
  removeEventListener('input', edit, true);
  window.webkit.messageHandlers.kiteAutofill.postMessage({ t: 'edit' }).catch(() => {});
}, true);
if (!/^https?:$/.test(location.protocol)) return;
addEventListener('focusin', function load(e) {
  let t = e.target;
  if (t && t.shadowRoot) t = e.composedPath()[0];
  if (!t || !/^(INPUT|SELECT|TEXTAREA)$/.test(t.tagName)) return;
  removeEventListener('focusin', load, true);
  window.webkit.messageHandlers.kiteAutofill.postMessage({ t: 'load' }).catch(() => {});
}, true);
})();
"""#

    static func source(test: Bool) -> String {
        body.replacingOccurrences(of: "__RECT__", with: PasswordScript.rect).replacingOccurrences(of: "__TEST__", with: test ? "true" : "false")
    }

    private static let body = #"""
(() => {
'use strict';
if (window.__kiteAf) return;
const T = __TEST__;
const post = (m) => window.webkit.messageHandlers.kiteAutofill.postMessage(m).catch(() => null);
const TOKENS = { 'name': 'name', 'given-name': 'given', 'family-name': 'family', 'organization': 'org', 'street-address': 'street', 'address-line1': 'line1', 'address-line2': 'line2',
  'address-level2': 'city', 'address-level1': 'region', 'postal-code': 'postal', 'country': 'country', 'country-name': 'country', 'tel': 'tel', 'tel-national': 'tel', 'email': 'email',
  'cc-name': 'ccname', 'cc-number': 'ccnumber', 'cc-exp': 'ccexp', 'cc-exp-month': 'ccmonth', 'cc-exp-year': 'ccyear', 'cc-csc': 'cccsc' };
// First match wins. English, Hungarian, German, French, Spanish, Italian; accents are gone by then.
const CARD = '(?:card|cc|bankkartya|kartya|karten|carte|tarjeta|carta)';
const RULES = [
  ['', /search|keres[eo]|coupon|kupon|promo|gift|captcha|otp|one time/],
  ['cccsc', /\b(cvc|cvv|csc|cvn)\d?\b|security code|card code|biztonsagi kod|ellenorzo kod|prufnummer|cryptogramme/],
  ['ccnumber', new RegExp(CARD + ' ?(number|num|no|nr|szam\\w*|nummer)\\b|\\bpan\\b|numero de (la )?(carte|tarjeta)|numero (della )?carta')],
  ['ccname', /card ?holder|name on (the )?card|cc ?name|kartyabirtokos|kartyan (szereplo|levo) nev|karteninhaber|titulaire|titular/],
  ['ccmonth', new RegExp('(exp\\w*|lejarat\\w*|' + CARD + ') ?(date)? ?(month|mm\\b|honap|monat|mois|mes\\b)(?!.*(yy|year|ev\\b))')],
  ['ccyear', new RegExp('(exp\\w*|lejarat\\w*|' + CARD + ') ?(date)? ?(year|yyyy|yy\\b|ev\\b|jahr|annee|ano\\b)')],
  ['ccexp', /expir|\bexp\b|valid (thru|until)|mm ?\/ ?(yy|jj|aa|ee)|lejarat|gultig bis|caducidad|scadenza/],
  ['email', /e ?mail/],
  ['org', /company|organi[sz]ation|business name|\bceg|firma|societe|empresa|azienda/],
  ['tel', /phone|\btel\b|mobile|telefon|\bmobil\b/],
  ['postal', /\bzip|post(al)? ?code|iranyitoszam|\birsz\b|\bplz\b|postleitzahl|code postal|codigo postal/],
  ['country', /country|orszag|\bland\b|\bpays\b|\bpais\b|paese/],
  ['region', /\bstate\b|province|\bregion\b|\bcounty\b|megye|bundesland|provincia/],
  ['city', /\bcity|\btown\b|locality|\bvaros|telepules|\bort\b|stadt|\bville\b|ciudad|citta/],
  ['line2', /address ?(line)? ?2|apartment|\bapt\b|\bsuite\b|\bemelet|\bajto\b/],
  ['line1', /address|street|\butca|\bcim\b|lakcim|strasse|adresse|direccion|indirizzo/],
  ['given', /(first|given|fore) ?name|keresztnev|utonev|vorname|prenom/],
  ['family', /(last|family|sur) ?name|vezeteknev|csaladnev|nachname/],
  ['', /(user|nick|login|file|domain) ?name|felhasznalo/],
  ['name', /\bname\b|full ?name|\bnev\b|teljes nev/],
];
const plain = (s) => String(s || '').replace(/([a-z])([A-Z])/g, '$1 $2').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[_\-.:\[\]]+/g, ' ');
const explicit = (e) => {
  const value = e.getAttribute('autocomplete');
  if (!value) return '';
  for (const t of value.toLowerCase().split(/\s+/).reverse()) {
    if (TOKENS[t]) return TOKENS[t];
    if (/^(one-time-code|username|new-password|current-password|bday|sex|url|transaction)/.test(t)) return '-';
  }
  return '';
};
// The type a field's own words give it, or null. Remembered: pages make the same field over and over (a grid's
// cell editor, the rows of a list), and these are some 25 expressions.
const worded = new Map();
function byWords(text) {
  let type = worded.get(text);
  if (type !== undefined) return type;
  const words = plain(text), rule = RULES.find((r) => r[1].test(words));
  type = rule ? rule[0] : null;
  if (worded.size >= 200) worded.clear();
  if (text.length <= 500) worded.set(text, type);
  return type;
}
/** The first label of each field of one form (or document), from one walk over its labels, when the first field asks. */
function labels() {
  let first = null;
  return (e) => {
    if (!first) {
      first = new Map();
      for (const l of e.getRootNode().querySelectorAll('label')) { const f = l.control; if (f && !first.has(f)) first.set(f, l); }
    }
    return first.get(e);
  };
}
// `labels` of a field is a live list: WebKit walks the whole document for it, and then keeps it current while the page
// changes. So only a field that can have a label is asked (it has an id, or is inside one), and a form's fields share `labels()`.
function labelText(e, labelOf) {
  if (!e.id && !e.closest('label')) return '';
  const own = labelOf ? null : e.labels, l = labelOf ? labelOf(e) : own && own[0];
  return l ? l.textContent.slice(0, 80) : '';
}
function classify(e, labelOf) {
  const input = e instanceof HTMLInputElement;
  if (!input && !(e instanceof HTMLSelectElement) && !(e instanceof HTMLTextAreaElement)) return '';
  const kind = input ? e.type : '';
  if ((input && !/^(text|tel|email|number|month|password)$/.test(kind)) || e.disabled || e.readOnly) return '';
  let type = explicit(e);
  if (!type) {
    type = byWords([e.name, e.id, e.placeholder, e.getAttribute('aria-label'), labelText(e, labelOf)].join(' ; '));
    if (type === null) type = kind === 'email' ? 'email' : '';
  }
  if (kind === 'password' && !type.startsWith('cc')) return '';
  return type === '-' ? '' : type;
}
// Rendered at all (what a sent form is read from): its box, or null.
function shown(e) {
  if (!e.isConnected || (e.checkVisibility && !e.checkVisibility({ opacityProperty: true, visibilityProperty: true, checkOpacity: true, checkVisibilityCSS: true }))) return null;
  const r = e.getBoundingClientRect();
  return r.width > 8 && r.height > 8 && r.right + scrollX > 0 && r.bottom + scrollY > 0 && r.left < Math.max(innerWidth, document.documentElement.scrollWidth) ? r : null;
}
/** What `visible` reads of a field (`own`) or of something around it. */
function look(n, own) {
  const s = getComputedStyle(n), v = { opacity: +s.opacity, cut: (s.clipPath && s.clipPath !== 'none') || (s.clip && s.clip !== 'auto'), x: false, y: false, box: null };
  if (own) return v;
  v.x = /hidden|clip/.test(s.overflowX); v.y = /hidden|clip/.test(s.overflowY);
  if (v.x || v.y) v.box = n.getBoundingClientRect();
  return v;
}
const clear = (s) => s.backgroundImage === 'none' && /^(transparent|rgba\(.*,\s*0\))$/.test(s.backgroundColor);
// Only what the user can see is ever filled: a page can't collect more through fields that are
// hidden, nearly transparent (opacity under 0.1 through every ancestor), tiny (under 12 px),
// clipped away by an ancestor or covered by something else (when on screen: off screen it
// can't be hit-tested; `group` keeps far-away fields out). `around` keeps what was read of the
// ancestors, which a form's fields share: only for calls in a row, with nothing in between that could change the page.
function visible(e, around) {
  const r = shown(e);
  if (!r || r.width < 12 || r.height < 12) return false;
  let opacity = 1;
  for (let n = e, depth = 0; n && n.nodeType === 1 && depth < 40; depth++) {
    let s = n === e ? look(n, true) : around.get(n);
    if (!s) around.set(n, s = look(n, false));
    opacity *= s.opacity;
    if (opacity < 0.1 || s.cut) return false;
    if (s.x && Math.min(r.right, s.box.right) - Math.max(r.left, s.box.left) < 12) return false;
    if (s.y && Math.min(r.bottom, s.box.bottom) - Math.max(r.top, s.box.top) < 12) return false;
    n = n.parentElement || (n.getRootNode().host || null);
  }
  const cx = r.left + r.width / 2, cy = r.top + r.height / 2;
  if (cx < 0 || cy < 0 || cx >= innerWidth || cy >= innerHeight) return true;
  const root = e.getRootNode();
  let own = null;   // its labels, asked only when something is over it
  for (const top of (root.elementsFromPoint ? root : document).elementsFromPoint(cx, cy)) {
    if (top === e || e.contains(top) || top.contains(e)) return true;
    own = own || [...(e.labels || [])];
    if (own.some((l) => l.contains(top)) || clear(getComputedStyle(top))) continue;   // a label over it, an empty box
    return false;
  }
  return true;
}
// Fields that belong together follow each other: one this far from its neighbours (a field
// 5000 px down a newsletter form) is no part of it.
const FAR = 800;
const isCard = (t) => t.startsWith('cc');

/** The first 300 of a list, without touching the rest. */
function some(list) {
  const out = [];
  for (const f of list) if (out.push(f) === 300) break;
  return out;
}
/** The fields that belong with `e` (which the caller has just found `visible`, with the same `around`): the same kind,
    in its form, up to a field type that repeats (shipping, then billing). What follows that isn't looked at. */
function group(e, card, around) {
  const labelOf = labels();
  let run = [], seen = new Set(), last = '', found = false;
  for (const f of some(e.form ? e.form.elements : e.getRootNode().querySelectorAll('input,select,textarea'))) {
    const type = classify(f, labelOf);
    if (!type || isCard(type) !== card || !(f === e || visible(f, around))) continue;
    if (seen.has(type) && type !== last) { if (found) break; run = []; seen = new Set(); }
    run.push({ f, type }); seen.add(type); last = type;
    if (f === e) found = true;
  }
  return found ? near(run, e) : [];
}
/** The fields of `run` reachable from `e` without a gap of more than FAR px between neighbours. */
function near(run, e) {
  const rects = run.map((x) => x.f.getBoundingClientRect()), at = run.findIndex((x) => x.f === e);
  const gap = (a, b) => Math.max(0, b.top - a.bottom, a.top - b.bottom);
  let from = at, to = at;
  while (from > 0 && gap(rects[from - 1], rects[from]) <= FAR) from--;
  while (to < run.length - 1 && gap(rects[to], rects[to + 1]) <= FAR) to++;
  return run.slice(from, to + 1);
}

__RECT__
let cur = null, open = false, sel = -1, sent = '';
function close() {
  if (!open) return;
  open = false; sel = -1;
  removeEventListener('scroll', close, true);
  removeEventListener('resize', close, true);
  post({ t: 'hide' });
}

// The field an event is about. `composedPath` makes an object of every ancestor, so it is asked only about a field
// inside a component; for any other event its first entry is the target.
const fieldOf = (ev) => ev.target && ev.target.shadowRoot && ev.composedPath ? ev.composedPath()[0] : ev.target;

async function focus(ev) {
  const e = fieldOf(ev);
  const type = e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement ? classify(e) : '', around = new Map();
  if (!type || type === 'cccsc' || e.value || !visible(e, around)) return;
  if (window.__kitePw && window.__kitePw.claims(e)) return;   // a sign-in form's field
  const card = isCard(type), fields = group(e, card, around), kinds = new Set(fields.map((x) => x.type));
  if (card ? !(kinds.has('ccnumber') || explicit(e)) : kinds.size < (explicit(e) ? 2 : 3)) return;
  const r = e.getBoundingClientRect(), page = rect(e);
  cur = e;
  // A frame of another site can't know where it is in the page: the app works that out.
  if (!await post({ t: 'focus', card, number: kinds.has('ccnumber'), inFrame: !page, r: page || [r.left, r.top, r.width, r.height] })) return;
  if (cur !== e || e.getRootNode().activeElement !== e) { post({ t: 'hide' }); return; }
  open = true; sel = -1;
  addEventListener('scroll', close, { capture: true, passive: true });
  addEventListener('resize', close, { capture: true, passive: true });
}

async function key(ev) {
  if (open && ev.composedPath()[0] === cur && (ev.isTrusted || T)) {
    const k = ev.key;
    if (k === 'ArrowDown' || k === 'ArrowUp' || (k === 'Enter' && sel >= 0)) {
      ev.preventDefault(); ev.stopImmediatePropagation();
      const r = await post({ t: 'key', k });
      sel = typeof r === 'number' ? r : -1;
      if (k === 'Enter' && sel < 0) open = false;   // still open: pressed too soon after it appeared
      return;
    }
    if (k === 'Escape' || k === 'Tab') close();
  }
  if (ev.key === 'Enter' && ev.target instanceof HTMLInputElement) capture(ev.target.form || document);
}

// ---------- Filling ----------
const countryNames = (code) => [document.documentElement.lang, navigator.language, 'en', 'hu'].map((l) => {
  try { return new Intl.DisplayNames([l], { type: 'region' }).of(code); } catch (_) { return ''; }
}).filter(Boolean);
/** The values a field would accept, best first. */
function values(f, type, v) {
  const [line1, ...more] = (v.street || '').split('\n');
  const mm = v.month ? String(v.month).padStart(2, '0') : '', yy = v.year ? String(v.year) : '';
  switch (type) {
    case 'street': return [f instanceof HTMLTextAreaElement ? v.street : [line1, ...more].join(', ')];
    case 'line1': return [line1];
    case 'line2': return [more.join(', ')];
    case 'country': return v.country ? (f instanceof HTMLSelectElement ? [v.country, ...countryNames(v.country)] : countryNames(v.country)) : [];
    case 'ccnumber': return [v.number];
    case 'ccname': return [v.name];
    case 'ccmonth': return mm ? [mm, String(v.month)] : [];
    case 'ccyear': return yy ? (f.maxLength === 2 || /^yy$/i.test(f.placeholder || '') ? [yy.slice(2)] : [yy, yy.slice(2)]) : [];
    case 'ccexp': {
      if (!mm || !yy) return [];
      if (f.type === 'month') return [yy + '-' + mm];
      if (f.maxLength === 4) return [mm + yy.slice(2)];
      return [mm + '/' + (f.maxLength === 7 || /y{4}|j{4}|a{4}|e{4}/.test(plain(f.placeholder)) ? yy : yy.slice(2))];
    }
    default: return [v[type]];
  }
}
function set(f, options) {
  options = options.filter(Boolean);
  if (!options.length) return;
  let value = options[0];
  if (f instanceof HTMLSelectElement) {
    const list = [...f.options].filter((o) => !o.disabled);
    const hit = options.map(plain).map((want) => list.find((o) => plain(o.text).trim() === want || plain(o.value).trim() === want)).find(Boolean);
    if (!hit || f.value === hit.value) return;
    value = hit.value;
  }
  Object.getOwnPropertyDescriptor(Object.getPrototypeOf(f), 'value').set.call(f, value);
  f.dispatchEvent(new Event('input', { bubbles: true }));
  f.dispatchEvent(new Event('change', { bubbles: true }));
}
function fill(origin, card, v) {
  const around = new Map();
  if (location.origin !== origin || !cur || !visible(cur, around)) return false;
  const fields = group(cur, card, around);
  for (const { f, type } of fields) if (type !== 'cccsc' && (f === cur || !f.value || f instanceof HTMLSelectElement)) set(f, values(f, type, v));
  sent = JSON.stringify(snapshot(parts(cur.form || document)));   // filled as saved: nothing to offer
  const code = fields.find((x) => x.type === 'cccsc');
  if (code && !code.f.value) code.f.focus();   // never saved, so it is the one left to type
  return true;
}

// ---------- Offering to save (never the security code) ----------
/** The address and card fields of a form (or document) that have a value, rendered or not. */
function parts(scope) {
  const out = [], labelOf = labels();
  for (const f of some(scope.elements || scope.querySelectorAll('input,select,textarea'))) {
    const type = f.value ? classify(f, labelOf) : '';
    if (type && type !== 'cccsc') out.push({ f, type });
  }
  return out;
}
/** Enough to offer saving: part of a card, or a city and a street. */
const enough = (has) => has('ccnumber') || has('ccexp') || has('ccmonth') || (has('city') && (has('street') || has('line1')));
function snapshot(list) {
  const out = { a: {}, c: {} };
  for (const { f, type } of list) {
    if (!shown(f)) continue;
    const value = f instanceof HTMLSelectElement && !/^cc/.test(type) && !(type === 'country' && /^[A-Za-z]{2}$/.test(f.value)) ? f.selectedOptions[0].text : f.value;
    const to = isCard(type) ? out.c : out.a;
    if (!to[type]) to[type] = value.trim().slice(0, 300);
  }
  return out;
}
// Fields that changed (typed, picked, set with an input event) and are an address or card part. Only a form with one
// is read when it is sent: reading a form classifies every field and its label, which on every Enter and button click
// made DOM-heavy pages 2-4x slower (Speedometer's TodoMVC apps). Each field is classified once, at its first change.
const edited = new Set(), judged = new WeakSet();
function edit(ev) {
  const f = fieldOf(ev);
  if (open && f === cur) close();
  if (!f || judged.has(f) || !(f instanceof HTMLInputElement || f instanceof HTMLSelectElement || f instanceof HTMLTextAreaElement)) return;
  judged.add(f);
  if (classify(f)) edited.add(f);
}
const touched = (scope) => {
  for (const f of edited) {
    if (!f.isConnected) edited.delete(f);
    else if (scope === document || scope.contains(f) || f.form === scope) return true;
  }
  return false;
};
function capture(scope) {
  if (!edited.size || !touched(scope)) return;
  const list = parts(scope), kinds = new Set(list.map((x) => x.type));
  if (!enough((t) => kinds.has(t))) return;   // before `shown`, which makes WebKit lay the page out
  const s = snapshot(list), key = JSON.stringify(s);
  if (key === sent || !enough((t) => s.c[t] || s.a[t])) return;
  sent = key;
  post({ t: 'submit', ...s });
}

window.__kiteAf = { fill, close: () => { open = false; sel = -1; } };
addEventListener('focusin', focus, true);
addEventListener('keydown', key, true);
addEventListener('focusout', (ev) => { if (open && ev.composedPath()[0] === cur) close(); }, true);
addEventListener('input', edit, true);
addEventListener('change', edit, true);
addEventListener('submit', (ev) => capture(ev.target instanceof HTMLFormElement ? ev.target : document), true);
addEventListener('click', (ev) => {
  if (!edited.size) return;   // `capture` would do nothing
  const b = ev.target instanceof Element && ev.target.closest('button,input[type=submit],input[type=button],input[type=image],[role=button]');
  if (b) capture(b.form || b.closest('form') || document);
}, true);
// A payment provider's frame never sees the shop's Pay button.
if (window !== window.top) addEventListener('change', () => capture(document), true);
let a = document.activeElement;
while (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
if (a) focus({ target: a });
})();
"""#
}
