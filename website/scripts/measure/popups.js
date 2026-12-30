// Closes Google's "Sign in with Google" prompt (One Tap) where a site shows it, the same way in
// every browser, so no pop-up covers the page in a screenshot. Returns how many it removed.
(() => {
  let n = 0;
  for (const el of document.querySelectorAll('#credential_picker_container, #credential_picker_iframe, iframe[src*="accounts.google.com/gsi/iframe"]')) { el.remove(); n++; }
  return n;
})()
