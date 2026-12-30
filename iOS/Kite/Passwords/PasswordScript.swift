import WebKit

/// The password content script, the Mac app's (Sources/Kite/Passwords/PasswordScript.swift)
/// with one change (`hide` says why: scroll / resize, which iOS ignores). It runs in an isolated content world (page scripts cannot see it, call it
/// or read its messages), in every frame, at document end. On a page without a password
/// field it does one `querySelector`, repeats it 7 times with back-off over the first
/// 20 s (forms rendered late by SPAs; not in cross-origin frames, which are never
/// filled) and keeps a single `focusin` listener; nothing else runs until a password
/// field shows up. (A subtree MutationObserver makes DOM-heavy pages ~3x slower.)
///
/// Messages (`kitePasswords` handler, same world): init, focus, hide, key, submit, done.
/// Native code checks the sending frame's security origin for every message and only
/// ever fills through `__kitePw.fill`, called in this world and frame. On iOS the
/// "focus" reply shows Kite's AutoFill bar above the keyboard instead of a dropdown.
enum PasswordScript {
    static func source(capture: Bool, test: Bool) -> String {
        body.replacingOccurrences(of: "__CAPTURE__", with: capture ? "true" : "false")
            .replacingOccurrences(of: "__TEST__", with: test ? "true" : "false")
            .replacingOccurrences(of: "__RECT__", with: rect)
    }

    /// Also part of the address and card script (Sources/Kite/Autofill/AutofillScript.swift).
    static let rect = #"""
// Field rect in the top frame's visual viewport (CSS px × pinch scale), or null
// for a cross-origin frame (never filled anyway).
function rect(e) {
  const r = e.getBoundingClientRect();
  let x = r.left, y = r.top, w = window;
  try {
    while (w !== w.top) {
      const f = w.frameElement;
      if (!f) return null;
      const fr = f.getBoundingClientRect();
      x += fr.left + f.clientLeft; y += fr.top + f.clientTop;
      w = w.parent;
    }
  } catch (_) { return null; }
  const v = w.visualViewport, s = v ? v.scale : 1;
  return [(x - (v ? v.offsetLeft : 0)) * s, (y - (v ? v.offsetTop : 0)) * s, r.width * s, r.height * s];
}
"""#

    private static let body = #"""
(() => {
'use strict';
if (window.__kitePw || !/^https?:$/.test(location.protocol) || !document.documentElement) return;
const C = __CAPTURE__, T = __TEST__, t0 = T ? performance.now() : 0;
const H = window.webkit.messageHandlers.kitePasswords;
const post = (m) => H.postMessage(m).catch(() => null);
const OTP = /one.?time|otp|2fa|mfa|totp|verification|security.?code|sms|captcha|cvc|cvv|card|\bpin\b/i;
const NEW = /new|regist|sign.?up|create|confirm|repeat|retype|again/i;
const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
const known = new Set();          // password fields seen (some toggle to type=text on "show")
let active = false, cur = null, kind = '', open = false, sel = -1, sent = '', timer = 0, watching = 0;
const stats = { checks: 0, ms: 0 };

const ac = (e) => (e.getAttribute('autocomplete') || '').toLowerCase();
const desc = (e) => [e.name, e.id, ac(e), e.placeholder, e.getAttribute('aria-label')].join(' ');
const skip = (e) => ac(e) === 'one-time-code' || ac(e).startsWith('cc-') || OTP.test(desc(e)) || (e.maxLength > 0 && e.maxLength <= 6);
const isPw = (e) => e instanceof HTMLInputElement && (e.type === 'password' || known.has(e)) && !skip(e);
const visible = (e) => e.isConnected && e.offsetWidth > 1 && e.offsetHeight > 1 && getComputedStyle(e).visibility !== 'hidden';
const pws = (scope) => {
  const list = [...scope.querySelectorAll('input')].filter(isPw);
  list.forEach((e) => known.add(e));
  const shown = list.filter(visible);
  return shown.length ? shown : list.filter((e) => e.value);
};
const scopeOf = (e) => (e && e.form) || document;

function userField(scope, pw) {
  let last = null;
  for (const e of scope.querySelectorAll('input')) {
    if (e === pw) break;
    if (!/^(text|email|tel)$/.test(e.type) || skip(e) || /search/i.test(desc(e))) continue;
    if (/username|email/.test(ac(e))) return e;
    if (visible(e) || e.value) last = e;
  }
  return last || scope.querySelector('input[autocomplete~=username]');
}

// Roles of the password fields of one form: current, new, confirmation.
function roles(ps) {
  const cur = ps.find((e) => ac(e).includes('current-password'));
  const nw = ps.filter((e) => e !== cur && (ac(e).includes('new-password') || (!cur && !ac(e).includes('current') && NEW.test(desc(e)))));
  if (nw.length) return { cur: cur || ps.find((e) => !nw.includes(e)), nw: nw[0], conf: nw[1] };
  if (ps.length === 2) return { amb: ps };
  if (ps.length >= 3) return { cur: ps[0], nw: ps[1], conf: ps[2] };
  return { cur: ps[0] };
}

function snapshot(scope) {
  const ps = pws(scope);
  if (!ps.some((e) => e.value)) return null;
  const r = roles(ps);
  let p, old = '', isNew = true;
  if (r.amb) {
    const [a, b] = r.amb;
    if (a.value === b.value) p = a.value; else { old = a.value; p = b.value; }
  } else if (r.nw) {
    p = r.nw.value;
    if (r.conf && r.conf.value !== p) return null;
    old = r.cur ? r.cur.value : '';
  } else { p = r.cur.value; isNew = false; }
  if (!p) return null;
  const u = userField(scope, ps[0]);
  return { u: u ? u.value.trim() : '', p, old, n: isNew };
}

function capture(scope) {
  if (!C) return;
  scope = scope || document;
  const s = snapshot(scope);
  if (!s) return;
  const key = s.u + '\n' + s.p;
  if (key === sent) return;
  sent = key;
  post({ t: 'submit', u: s.u, p: s.p, old: s.old, n: s.n });
  // Success signals for logins that never submit a form (fetch/XHR): the password
  // field goes away or the URL changes. Navigations are seen natively.
  const fields = pws(scope), href = location.href;
  clearInterval(watching);
  let ticks = 0;
  watching = setInterval(() => {
    if (++ticks > 30) { clearInterval(watching); return; }
    if (location.href !== href || fields.every((e) => !visible(e))) { clearInterval(watching); post({ t: 'done' }); }
  }, 300);
}

__RECT__

function close(ev) {
  if (!open) return;
  open = false; sel = -1;
  removeEventListener('scroll', close, true);
  removeEventListener('resize', close, true);
  // iOS: the keyboard scrolls and resizes the viewport; the AutoFill bar stays for those.
  post({ t: 'hide', r: ev && ev.type ? ev.type : '' });
}

async function focus(ev) {
  const e = ev.composedPath ? ev.composedPath()[0] : ev.target;
  if (!(e instanceof HTMLInputElement)) return;
  if (!active) { if (isPw(e) || document.querySelector('input[type=password]')) activate(); else return; }
  const scope = scopeOf(e), ps = pws(scope);
  if (!ps.length) return;
  let k = '';
  if (ps.includes(e)) {
    const r = roles(ps);
    k = e === r.nw || (r.amb && e === r.amb[0]) ? 'new' : e === r.conf || (r.amb && e === r.amb[1]) ? '' : 'pass';
  } else if (e === userField(scope, ps[0])) k = 'user';
  if (!k) return;
  const box = rect(e);
  if (!box) return;
  cur = e; kind = k;
  const shown = await post({ t: 'focus', k, r: box });
  if (!shown) return;
  if (cur !== e || e.getRootNode().activeElement !== e) { post({ t: 'hide' }); return; }
  open = true; sel = -1;
  addEventListener('scroll', close, { capture: true, passive: true });
  addEventListener('resize', close, { capture: true, passive: true });
}

async function key(ev) {
  if (open && ev.target === cur && (ev.isTrusted || T)) {
    const k = ev.key;
    if (k === 'ArrowDown' || k === 'ArrowUp' || (k === 'Enter' && sel >= 0)) {
      ev.preventDefault(); ev.stopImmediatePropagation();
      const r = await post({ t: 'key', k });
      if (k === 'Enter') { open = false; sel = -1; } else sel = typeof r === 'number' ? r : -1;
      return;
    }
    if (k === 'Escape' || k === 'Tab') close();
  }
  if (ev.key === 'Enter' && ev.target instanceof HTMLInputElement) capture(scopeOf(ev.target));
}

function click(ev) {
  const b = ev.target instanceof Element && ev.target.closest('button,input[type=submit],input[type=button],input[type=image],[role=button],a');
  if (b) capture(b.form || b.closest('form') || document);
}

function fill(origin, u, p, mode) {
  if (location.origin !== origin) return false;
  const set = (e, v) => {
    if (!e || e.disabled || e.readOnly) return;
    setter.call(e, v);
    e.dispatchEvent(new Event('input', { bubbles: true }));
    e.dispatchEvent(new Event('change', { bubbles: true }));
  };
  let target = mode !== 'load' && cur && cur.isConnected ? cur : null;
  if (!target) target = pws(document).find(visible);
  if (!target) return false;
  const scope = scopeOf(target), ps = pws(scope);
  if (mode === 'gen') {
    const r = roles(ps);
    [r.nw, r.conf, ...(r.amb || [])].forEach((e) => set(e, p));
    return true;
  }
  const r = roles(ps), pw = r.cur || (ps.includes(target) ? target : ps[0]);
  const uf = userField(scope, ps[0]);
  if (mode === 'load' && ((uf && uf.value) || (pw && pw.value))) return false;   // never overwrite typing
  if (uf && u && uf !== pw) set(uf, u);
  set(pw, p);
  sent = (u || '') + '\n' + p;   // filled as saved: nothing new to offer on submit
  return true;
}

async function activate() {
  if (active) return;
  active = true;
  clearTimeout(timer);
  addEventListener('keydown', key, true);
  addEventListener('focusout', (ev) => { if (open && ev.target === cur) close(); }, true);
  addEventListener('input', (ev) => { if (open && ev.target === cur) close(); }, true);
  if (C) {
    addEventListener('submit', (ev) => capture(ev.target instanceof HTMLFormElement ? ev.target : document), true);
    addEventListener('click', click, true);
    addEventListener('pagehide', () => { if (sent) post({ t: 'done' }); }, true);
  }
  await init();
}

// Also again when a tab takes over a page loaded hidden (PasswordManager.webViewDidAdopt).
async function init() {
  const ps = pws(document), pw = ps.find(visible) || ps[0];
  if (!pw) return;
  const r = roles(pws(scopeOf(pw)));
  // For fill-on-load (see PasswordManager.handleInit): has the page had a user
  // gesture, and is this the only visible login form of a top-level page?
  const forms = new Set(pws(document).filter(visible).map(scopeOf));
  const g = !!(navigator.userActivation && navigator.userActivation.hasBeenActive);
  const res = await post({ t: 'init', v: visible(pw), login: !r.nw && !r.amb, one: forms.size === 1 && window === window.top, g });
  if (res && res.f) fill(location.origin, res.f[0], res.f[1], 'load');
  const a = document.activeElement;
  if (a instanceof HTMLInputElement && !open) focus({ target: a });
}

// A field of a sign-in form: addresses and cards aren't offered there.
const claims = (e) => { const ps = pws(scopeOf(e)); return ps.length > 0 && (ps.includes(e) || e === userField(scopeOf(e), ps[0])); };
window.__kitePw = { fill, claims, close: () => { open = false; sel = -1; }, reinit: () => { if (active) init(); }, stats: () => Object.assign({ active, setup: stats.setup }, stats) };
addEventListener('focusin', focus, true);
// Forms rendered late (SPAs) are found by a few checks with back-off rather than a
// subtree MutationObserver, which would make WebKit record every DOM mutation of the
// page (measured: 3x slower DOM churn). Later forms are caught by focusin.
const check = (i) => {
  if (active) return;
  const s = T ? performance.now() : 0;
  if (T) stats.checks++;
  if (document.querySelector('input[type=password]')) activate();
  else if (i < delays.length) timer = setTimeout(() => check(i + 1), delays[i]);
  if (T) stats.ms += performance.now() - s;
};
// Cross-origin frames (ads, widgets) are never filled, so nothing needs the form before
// the user focuses it: one check, no timers (focusin still activates capture).
const crossOrigin = (() => { if (window === window.top) return false; try { return !window.top.location.href; } catch (e) { return true; } })();
const delays = crossOrigin ? [] : [300, 400, 800, 1500, 3000, 6000, 8000];   // until ~20 s after load
check(0);
if (T) stats.setup = performance.now() - t0;
})();
"""#
}
