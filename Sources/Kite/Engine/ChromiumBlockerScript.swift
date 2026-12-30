import Foundation

/// The JavaScript `ChromiumBlocker` runs in uBlock Origin's own page (`chrome-extension://<id>/blank.html`, a
/// hidden tab) to read and set its filter lists, trusted sites and user filters, through uBlock Origin's dashboard
/// messages (the ones its settings pages send) as Ardia does.
///
/// The readiness wait, the dashboard client and the reload bookkeeping are ported from Ardia
/// (github.com/ardia-browser/ardia, `crates/ardia-app/src/content_blocker/scripts.rs`):
///
///     Copyright the Ardia authors. Licensed under the Apache License, Version 2.0
///     (http://www.apache.org/licenses/LICENSE-2.0). Changed for Kite: one `apply` that sets everything Kite
///     decides (lists, imports, trusted sites, user filters, auto-update), and a `state` read.
///
/// `ChromiumBlocker.script(_:timeout:)` puts the call (`kite.apply({...})`, `kite.state()`) and the deadline in
/// and the engine's `evaluate` answers with what the script `post`s: `{"value": …}` or `{"error": "…"}`.
/// The marker lines let `scripts/` checks extract the text unchanged.
enum ChromiumBlockerScript {
    static let offDirective = "/^(?:kite-blocking-off|)/"
    static let pageFile = "blank.html"

    // BEGIN CHROMIUM BLOCKER DRIVER
    static let driver = #"""
    const offDirective = %OFF%;
    const extensionOrigin = %ORIGIN%;
    const deadline = Date.now() + %LEFT%;
    const left = () => Math.max(0, deadline - Date.now());
    let expired = false;
    const withDeadline = (promise, what) => new Promise((resolve, reject) => {
      const timer = setTimeout(() => { expired = true; reject(new Error(`${what}: timed out`)); }, left());
      promise.then((v) => { clearTimeout(timer); resolve(v); }, (e) => { clearTimeout(timer); reject(e); });
    });
    const background = () => chrome.extension.getBackgroundPage();
    const ready = () => new Promise((resolve, reject) => {
      let settled = false;
      let watched = null;
      const settle = (finish) => (value) => { if (!settled) { settled = true; finish(value); } };
      const done = settle(resolve);
      const fail = settle(reject);
      const look = () => {
        if (settled) return;
        const ublock = background()?.µBlock;
        if (ublock?.readyToFilter) return done();
        if (ublock?.isReadyPromise && ublock.isReadyPromise !== watched) {
          watched = ublock.isReadyPromise;
          watched.then(done, (e) => ublock.readyToFilter ? done() : fail(e));
        }
        if (left() === 0) return fail(new Error('uBlock Origin never started'));
        setTimeout(look, 10);
      };
      look();
    });
    const loadScript = (src) => new Promise((resolve, reject) => {
      const element = document.createElement('script');
      element.src = src;
      element.onload = resolve;
      element.onerror = () => reject(new Error(`${src} didn't load`));
      document.head.append(element);
    });
    let loadingClient = null;
    const client = () => {
      if (self.vAPI?.messaging) {
        if (self.vAPI.messaging.shuttingDown) return Promise.reject(new Error('no reply'));
        return Promise.resolve();
      }
      if (!loadingClient) {
        loadingClient = ['js/vapi.js', 'js/vapi-common.js', 'js/vapi-client.js']
          .reduce((p, src) => p.then(() => loadScript(src)), Promise.resolve())
          .catch((e) => { loadingClient = null; throw e; });
      }
      return loadingClient;
    };
    const send = (message) => {
      if (expired) return Promise.reject(new Error(`${message.what}: timed out`));
      return client().then(() => {
        if (expired) throw new Error(`${message.what}: timed out`);
        return vAPI.messaging.send('dashboard', message);
      }).then((reply) => {
        if (reply === undefined && message.what !== 'setWhitelist' && message.what !== 'reloadAllFilters'
            && message.what !== 'applyFilterListSelection') throw new Error(`${message.what}: no reply`);
        return reply;
      });
    };
    const lists = () => send({what: 'getLists'}).then((l) => {
      if (!l || !l.available || typeof l.available !== 'object') throw new Error('getLists: no answer');
      return l;
    });
    const trusted = () => send({what: 'getWhitelist'}).then((t) => {
      if (!t || !Array.isArray(t.whitelist)) throw new Error('getWhitelist: no answer');
      return t;
    });
    const userFilters = () => send({what: 'readUserFilters'}).then((u) => {
      if (!u || typeof u.content !== 'string') throw new Error('readUserFilters: no answer');
      return u;
    });
    const selected = (l) => Object.keys(l.available).filter((k) => l.available[k] && l.available[k].off !== true);
    const imported = (l) => Object.keys(l.available).filter((k) => l.available[k] && l.available[k].group === 'custom').sort();
    const sameSet = (a, b) => [...new Set(a)].sort().join('\n') === [...new Set(b)].sort().join('\n');
    const storageCall = (name, arg) => expired ? Promise.reject(new Error(`storage ${name}: timed out`))
      : new Promise((resolve, reject) => chrome.storage.local[name](arg, (v) =>
        chrome.runtime.lastError ? reject(new Error(chrome.runtime.lastError.message)) : resolve(v || {})));
    const local = {get: (k) => storageCall('get', k), set: (v) => storageCall('set', v), remove: (k) => storageCall('remove', k)};
    // A reload asked for and not known to be done is redone by the next call (the page may close mid-way).
    const pendingReload = () => local.get('kiteReloadPending').then((b) => b.kiteReloadPending);
    const reloadLists = () => pendingReload().then((asked) => send({what: 'reloadAllFilters'})
      .then(pendingReload)
      .then((now) => now === asked ? local.remove('kiteReloadPending') : reloadLists()));
    const askReload = () => local.set({kiteReloadPending: `${Date.now()}-${Math.random()}`});
    const reloadWait = (ms) => new Promise((resolve) => setTimeout(() => resolve(false), Math.min(ms, Math.max(0, left() - 500))));
    const resumePendingReload = () => { pendingReload().then((asked) => asked ? reloadLists() : null).catch(() => {}); };
    const ownDirective = (d, defaults) => d !== offDirective && !defaults.includes(d);

    const kite = {
      state: () => Promise.all([lists(), trusted(), userFilters()]).then(([l, t, u]) => {
        const ublock = background().µBlock;
        const defaults = t.whitelistDefault || [];
        return {
          lists: selected(l).sort(),
          imported: imported(l),
          failed: Object.keys(l.cache || {}).filter((k) => l.cache[k] && l.cache[k].error !== undefined && selected(l).includes(k)),
          netFilters: l.netFilterCount || 0,
          cosmeticFilters: l.cosmeticFilterCount || 0,
          entries: Object.fromEntries(selected(l).map((k) => [k, (l.available[k] && l.available[k].entryCount) || 0])),
          whitelist: t.whitelist.filter((d) => ownDirective(d, defaults)).sort(),
          off: t.whitelist.includes(offDirective),
          autoUpdate: l.autoUpdate !== false,
          autoUpdatePeriodHours: ublock.hiddenSettings.autoUpdatePeriod,
          userFiltersTrusted: u.trusted === true,
          userFiltersEnabled: u.enabled === true,
          userFilterLines: u.content.split('\n').filter((x) => x.trim() && !x.trim().startsWith('!')).length,
          userFiltersUsed: (l.available['user-filters'] && l.available['user-filters'].entryUsedCount) || 0,
          reloadPending: false,
          version: chrome.runtime.getManifest().version,
        };
      }).then((s) => pendingReload().then((p) => ({...s, reloadPending: !!p}))),

      // want: {stock: [{keys: [...], url}], imports: [url], whitelist: [site], synced: [site], off: bool,
      //        keepLists: bool, userFilters: text, autoUpdate: bool, reloadWaitMs: n}
      apply: (want) => Promise.all([lists(), trusted(), userFilters()]).then(([l, t, u]) => {
        const changed = [];
        // Lists: stock ones by key; a key this uBlock Origin doesn't have falls back to importing the list's URL.
        const wantedLists = ['user-filters'];
        const wantedImports = [...want.imports];
        for (const entry of want.stock) {
          if (entry.keys.every((k) => l.available[k])) wantedLists.push(...entry.keys);
          else if (entry.url) wantedImports.push(entry.url);
        }
        const mine = imported(l);
        const findImport = (avail, url) => avail[url] ? url : Object.keys(avail).find((k) =>
          [].concat(avail[k] && avail[k].contentURL || []).some((x) => typeof x === 'string' && x === url));
        const toImport = wantedImports.filter((url) => !findImport(l.available, url));
        const keepImports = wantedImports.map((url) => findImport(l.available, url)).filter(Boolean);
        const toRemove = mine.filter((k) => !keepImports.includes(k));
        // Trusted sites: Kite's sites, uBlock Origin's defaults kept; a site added or removed in uBlock Origin itself
        // since the last sync (`synced`) is kept that way and reported back so Kite's switch follows.
        const defaults = t.whitelistDefault || [];
        const current = [...new Set(t.whitelist.filter((d) => ownDirective(d, defaults)))];
        const added = current.filter((d) => !want.synced.includes(d) && !want.whitelist.includes(d) && !d.includes('/'));
        const removed = want.synced.filter((d) => !current.includes(d) && want.whitelist.includes(d));
        const sites = [...new Set([...want.whitelist, ...added])].filter((d) => !removed.includes(d)).sort();
        const nextWhitelist = [...t.whitelist.filter((d) => defaults.includes(d)), ...sites, ...(want.off ? [offDirective] : [])];
        let written = Promise.resolve();
        let reload = false;
        if (!sameSet(t.whitelist, nextWhitelist)) {
          changed.push('whitelist');
          written = written.then(() => send({what: 'setWhitelist', whitelist: nextWhitelist.join('\n')}));
        }
        // Everything off (`keepLists`): only trusting every site; the lists stay as they are for turning it on again.
        const keep = want.keepLists === true;
        if (!keep && (toImport.length || toRemove.length)) {
          changed.push('imports');
          reload = true;
          written = written.then(() => send({what: 'applyFilterListSelection', toImport: toImport.join('\n'), toRemove}));
        }
        if (!keep) written = written.then(() => (toImport.length || toRemove.length) ? lists() : l).then((now) => {
          const finalLists = [...wantedLists, ...wantedImports.map((url) => findImport(now.available, url) || url)];
          if (!sameSet(selected(now), finalLists)) {
            changed.push('lists');
            reload = true;
            return send({what: 'applyFilterListSelection', toSelect: finalLists});
          }
        });
        if (!keep && (u.content.trim() !== want.userFilters.trim() || u.trusted !== true || u.enabled !== true)) {
          changed.push('userFilters');
          reload = true;
          written = written.then(() => send({what: 'writeUserFilters', content: want.userFilters, enabled: true, trusted: true}));
        }
        if ((l.autoUpdate !== false) !== (want.autoUpdate !== false)) {
          changed.push('autoUpdate');
          written = written.then(() => send({what: 'userSettings', name: 'autoUpdate', value: want.autoUpdate !== false}));
        }
        return written.then(() => {
          if (!reload) return pendingReload().then((p) => !p);
          return askReload().then(() => Promise.race([reloadLists().then(() => true), reloadWait(want.reloadWaitMs)]));
        }).then((reloaded) => ({changed, reloaded, sites, added, removed, imported: toImport, dropped: toRemove}));
      }),
    };

    Promise.resolve().then(() => { if (location.origin !== extensionOrigin) throw new Error(`not the extension page: ${location.href}`); })
    .then(() => withDeadline(ready(), 'uBlock Origin'))
    .then(() => { resumePendingReload(); return withDeadline(Promise.resolve().then(() => (%EXPRESSION%)), 'the call'); })
    .then((v) => post('result', JSON.stringify({value: v === undefined ? null : v})),
    (e) => post('result', JSON.stringify({error: String(e && e.message || e)})))
    """#
    // END CHROMIUM BLOCKER DRIVER

    /// The driver with `expression` (e.g. `kite.state()`) to run once uBlock Origin is ready, within `milliseconds`.
    static func script(_ expression: String, extensionId: String, milliseconds: Int) -> String {
        func json(_ text: String) -> String {
            (try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }
        return driver
            .replacingOccurrences(of: "%OFF%", with: json(offDirective))
            .replacingOccurrences(of: "%ORIGIN%", with: json("chrome-extension://\(extensionId)"))
            .replacingOccurrences(of: "%LEFT%", with: String(milliseconds))
            .replacingOccurrences(of: "%EXPRESSION%", with: expression)
    }
}
