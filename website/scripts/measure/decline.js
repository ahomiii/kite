// Declines non-essential cookies, the same way in every browser: the consent tool's own
// "reject" call or button, never "accept". Returns a JSON list of what it used ([] = nothing found).
(() => {
  const used = [];
  const norm = el => (el.innerText || el.value || el.getAttribute('aria-label') || '').trim().replace(/\s+/g, ' ');
  try { if (window.OneTrust && typeof OneTrust.RejectAll === 'function') { OneTrust.RejectAll(); used.push('OneTrust.RejectAll()'); } } catch (e) {}
  if (!used.length) {
    for (const sel of ['#onetrust-reject-all-handler', '.ot-pc-refuse-all-handler', '#CybotCookiebotDialogBodyButtonDecline', '#didomi-notice-disagree-button', '.fc-cta-do-not-consent',
      'button[data-testid="reject-all"]', '[data-tracking-opt-in-reject]', 'button.reject-all', 'button[name="reject"]', '.cmp-intro_rejectAll', '#truste-consent-required']) {
      const el = document.querySelector(sel);
      if (el) { el.click(); used.push(sel); break; }
    }
  }
  if (!used.length) {
    const wanted = /^(reject all( non-(required|essential))?( cookies)?|reject non-essential|reject( and close)?|decline( all)?( cookies)?|refuse( all)?|deny( all)?|(use )?(only )?(strictly )?(necessary|essential)( cookies)?( only)?|continue without (accepting|agreeing)|do not (accept|consent)|(i )?disagree|i do not agree|nem fogadom el|az összes elutasítása|elutasít(om|ás)?( mindet| az összeset)?)$/i;   // and the Hungarian ones (this Mac is in Hungary)
    for (const el of document.querySelectorAll('button, [role="button"], input[type="button"], input[type="submit"], a')) {
      const text = norm(el);
      if (text && text.length < 40 && wanted.test(text)) { el.click(); used.push('button: ' + text); break; }
    }
  }
  return JSON.stringify(used);
})()
