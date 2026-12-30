import AppKit
import WebKit

/// The channel between Kite and its scripts in Chromium tabs (docs/chromium-engine.md, "Scripts and messages").
///
/// - Page world: the engine's page script (ChromiumScripts.pageScript) posts `kite.msg` through the engine
///   (`tab:didReceivePageMessage:`, with the frame and origin the browser reports); answers go back with
///   `callFrame(…, "kite.reply", …)`.
/// - Isolated world: Kite's scripts are content scripts of the Kite bridge extension, a component extension Kite
///   writes and loads at start. They message the extension; its page `bridge.html`, open in a hidden tab, queues
///   the messages and Kite reads the queue with a pending `evaluate` that resolves as soon as one arrives (no
///   polling). Kite runs code in a frame's isolated world with `chrome.tabs.executeScript` from that page.
@MainActor
final class ChromiumBridge {
    static let shared = ChromiumBridge()

    private(set) var extensionId: String?
    private var bridgeTab: ACTab?
    private var bridgeTabObject: NSObject?
    private var installed: ChromiumScripts.Set?
    private var nextId = 0
    private var polling = false
    private var ready = false
    private var waitingForReady: [CheckedContinuation<Void, Never>] = []

    /// A stable extension id: the manifest's public key (Kite's own, see `manifestKey`).
    static let manifestKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAuksfANl1DisLCyO/yq9Svd6l6d9wYbkhffzFGq98Ht1NQw6EZ/C7DO/yUOyCtylZZXPCFjzX85vYPaeU6w7uLtkCaCbURTyKNiVzoTeZWlE/nCvnM3JbyPaBzACpmfxrqciVQLPkQqbKrb5Z47cinp7od9z71H241wwxKluksXhPA6gQXLRDGaTZT/G1MpSkuPD0oAm7BNF/vapfGsfwsL31mzDuaW8Utbvon3nz2l7T0N2OBZjWRuGQ2gBBvS3zvS+6IdiQbbo3ySSs3nXfqibrWfD5JPAw5D9AeHZ91Yxp14g9elt2r0wdxB7dfV6eG7xPrFldpSOpWKy0eSa7iwIDAQAB"

    var folder: URL { EngineStore.userDataDirectory.deletingLastPathComponent().appendingPathComponent("Chromium Extensions/kite-bridge", isDirectory: true) }

    // MARK: Start

    func start(_ runtime: ChromiumRuntime) {
        guard let profile = runtime.defaultProfile else { return }
        let set = ChromiumScripts.current()
        install(set, profile: profile, engine: runtime.engine)
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ChromiumBridge.shared.refresh() }
        }
    }

    /// Settings changed: rebuild the scripts; new documents get them (pages already open keep theirs, as in WebKit
    /// where a configuration's scripts are fixed when the tab is made).
    func refresh() {
        guard let runtime = Optional(ChromiumRuntime.shared), runtime.isStarted, let profile = runtime.defaultProfile else { return }
        for view in ChromiumWebView.all { view.refreshFrameSettings() }
        let set = ChromiumScripts.current()
        guard set != installed else { return }
        install(set, profile: profile, engine: runtime.engine)
    }

    private func install(_ set: ChromiumScripts.Set, profile: ACProfile, engine: ACEngine?) {
        let pageScriptChanged = set.page != installed?.page || set.replyHandlers != installed?.replyHandlers
        let contentChanged = set.isolated != installed?.isolated || set.replyHandlers != installed?.replyHandlers
        installed = set
        ChromiumScripts.globalSources = Swift.Set((set.page + set.isolated).map(\.source))
        if pageScriptChanged { ArdiaCore.set(engine, "pageScript", ChromiumScripts.pageScript(set)) }
        guard contentChanged || extensionId == nil else { return }
        do {
            try writeExtension(set)
        } catch {
            NSLog("Kite: couldn't write the Chromium bridge extension: \(error)")
            return
        }
        let reloading = extensionId != nil
        if reloading, let tab = bridgeTab {
            // Reloading the extension closes its pages; the next poll's failure reopens the bridge page.
            tab.evaluate?("chrome.runtime.reload(); post('result', 'true')") { _ in }
        }
        let id = profile.loadComponentExtension?(folder.path) ?? nil
        guard let id, !id.isEmpty else {
            NSLog("Kite: the engine refused the Chromium bridge extension")
            return
        }
        extensionId = id
        if !reloading { openBridgePage() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.openBridgePage() } }
    }

    private func writeExtension(_ set: ChromiumScripts.Set) throws {
        let fm = FileManager.default
        let dir = folder
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var contentScripts: [[String: Any]] = [
            ["matches": ["http://*/*", "https://*/*"], "js": ["prelude.js"], "run_at": "document_start",
             "all_frames": true, "match_about_blank": true],
        ]
        try ChromiumScripts.contentPrelude(set).write(to: dir.appendingPathComponent("prelude.js"), atomically: true, encoding: .utf8)
        for (index, script) in set.isolated.enumerated() {
            let file = "kite-\(index).js"
            try script.source.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
            contentScripts.append(["matches": ["http://*/*", "https://*/*"], "js": [file],
                                   "run_at": script.atDocumentStart ? "document_start" : "document_end",
                                   "all_frames": !script.mainFrameOnly, "match_about_blank": !script.mainFrameOnly])
        }
        let manifest: [String: Any] = [
            "manifest_version": 2,
            "name": "Kite",
            "version": "1.0",
            "description": "Kite's own scripts in Chromium tabs.",
            "key": Self.manifestKey,
            // `debugger`: persistent DevTools sessions on the tabs agents drive (ChromiumAgent); `downloads`: agents' downloads.
            "permissions": ["tabs", "webNavigation", "downloads", "debugger", "http://*/*", "https://*/*"],
            "content_scripts": contentScripts,
            "incognito": "spanning",
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: dir.appendingPathComponent("manifest.json"))
        try "<!doctype html><meta charset=utf-8><script src=bridge.js></script>"
            .write(to: dir.appendingPathComponent("bridge.html"), atomically: true, encoding: .utf8)
        try Self.bridgeScript.write(to: dir.appendingPathComponent("bridge.js"), atomically: true, encoding: .utf8)
    }

    private func openBridgePage() {
        guard let id = extensionId else { return }
        if let old = bridgeTab { old.close?() }
        guard let tab = ChromiumRuntime.shared.openHiddenTab("chrome-extension://\(id)/bridge.html") else { return }
        bridgeTab = tab
        bridgeTabObject = tab as? NSObject
        ready = false
        polling = false
        // The page needs a moment to run its script: checked until it has.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.checkReady() }
    }

    /// The bridge page has run its script: commands can go, and the long poll starts.
    private func checkReady(attempt: Int = 0) {
        guard let tab = bridgeTab else { return }
        tab.evaluate?("post('result', JSON.stringify(typeof kiteNext === 'function'))") { [weak self] json in
            MainActor.assumeIsolated {
                guard let self, tab === self.bridgeTab else { return }
                guard json == "true" else {
                    if tab.closed == true || attempt > 200 { self.openBridgePage(); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.checkReady(attempt: attempt + 1) }
                    return
                }
                self.ready = true
                for waiter in self.waitingForReady { waiter.resume() }
                self.waitingForReady.removeAll()
                self.poll()
            }
        }
    }

    // MARK: Messages from isolated worlds

    private func poll() {
        guard !polling, let tab = bridgeTab else { return }
        polling = true
        tab.evaluate?("typeof kiteNext === 'function' ? kiteNext().then(q => post('result', JSON.stringify(q))) : post('result', 'null')") { [weak self] json in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.polling = false
                guard let json, let data = json.data(using: .utf8),
                      let batch = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                    // Not loaded yet, or the page went away (extension reload): retry shortly.
                    self.ready = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        guard let self else { return }
                        if self.bridgeTab?.closed == true { self.openBridgePage() } else { self.checkReady() }
                    }
                    return
                }
                self.poll()
                for item in batch { self.dispatchIsolated(item) }
            }
        }
    }

    /// Waits for the bridge page (at most 10 s: a call made meanwhile then fails instead of hanging).
    private func whenReady() async {
        if ready { return }
        await withCheckedContinuation { continuation in
            waitingForReady.append(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.waitingForReady.isEmpty, !self.ready else { return }
                    let waiters = self.waitingForReady
                    self.waitingForReady.removeAll()
                    for waiter in waiters { waiter.resume() }
                }
            }
        }
    }

    private func dispatchIsolated(_ item: [String: Any]) {
        if item["debugger"] != nil { ChromiumAgent.debuggerEvent(item); return }
        guard let name = item["name"] as? String, let tabId = (item["tab"] as? NSNumber)?.int32Value,
              let webView = ChromiumWebView.find(tabId: tabId) else { return }
        let frameId = (item["frame"] as? NSNumber)?.intValue ?? 0
        let message = PageMessage(name: name, body: item["body"] ?? NSNull(), world: .named("chromium-isolated"),
                                  isMainFrame: frameId == 0, origin: (item["origin"] as? String).flatMap(PageOrigin.init(string:)),
                                  frame: .chromium(extensionFrameId: frameId, engineFrame: nil), webView: webView)
        message.documentURL = (item["url"] as? String).flatMap(URL.init(string:))
        let id = item["id"] as? NSNumber
        let wantsReply = (item["reply"] as? Bool) ?? false
        webView.deliver(message, isolated: true) { [weak self] value, error in
            guard wantsReply, let id else { return }
            self?.reply(tab: tabId, frame: frameId, id: id, value: value, error: error)
        }
    }

    private func reply(tab: Int32, frame: Int, id: NSNumber, value: Any?, error: String?) {
        var reply: [String: Any] = ["tab": tab, "frame": frame, "id": id, "value": Self.jsonSafe(value)]
        if let error { reply["error"] = error }
        run("kiteReply(\(ChromiumScripts.json(reply)))") { _ in }
    }

    // MARK: Running code in an isolated world

    /// Runs `code` (a script whose completion value is ignored; it answers by messaging `{k: 'ret', id, value}`)
    /// in the isolated world of frame `frame` (0: the main frame) of Chromium tab `tab`.
    func executeIsolated(tab: Int32, frame: Int?, allFrames: Bool = false, atDocumentEnd: Bool = false, body: String, arguments: [String: Any],
                         timeout: TimeInterval = 30) async throws -> Any? {
        await whenReady()
        nextId += 1
        let id = nextId
        let names = arguments.keys.sorted()
        let values = names.map { Self.jsonSafe(arguments[$0]) }
        let code = """
        (() => { const __kiteId = \(id);
          (async function (\(names.joined(separator: ", "))) {
        \(body)
          }).apply(null, \(ChromiumScripts.json(values))).then(
            (v) => chrome.runtime.sendMessage({ k: "ret", id: __kiteId, value: v === undefined ? null : v }),
            (e) => chrome.runtime.sendMessage({ k: "ret", id: __kiteId, error: String((e && e.message) || e) }));
        })();
        """
        var command: [String: Any] = ["id": id, "tab": tab, "code": code, "timeout": Int(timeout * 1000)]
        if atDocumentEnd { command["atEnd"] = true }
        if allFrames { command["allFrames"] = true } else { command["frame"] = frame ?? 0 }
        let answer = await runAsync("kiteExec(\(ChromiumScripts.json(command)))")
        guard let answer = answer as? [String: Any] else { throw PageScriptError.failed("The Kite bridge didn't answer") }
        if let error = answer["error"] as? String { throw PageScriptError.failed(error) }
        return answer["value"]
    }

    /// The frames of Chromium tab `tab` below its main frame: extension frame ids (for `executeIsolated`) and addresses.
    func subframes(tab: Int32, limit: Int = 48) async -> [(id: Int, url: URL)] {
        await whenReady()
        let list = await runAsync("kiteFrames(\(tab))") as? [[String: Any]] ?? []
        return list.compactMap { entry -> (Int, URL)? in
            guard let id = (entry["id"] as? NSNumber)?.intValue, id != 0,
                  let text = entry["url"] as? String, let url = URL(string: text) else { return nil }
            return (id, url)
        }.prefix(limit).map { $0 }
    }

    /// A `chrome.debugger` command from the bridge page (ChromiumAgent): `op` attach, detach or send
    /// (`method`, `params`, optional child `session`). Its events come back through the message queue.
    func debugger(_ command: [String: Any]) async throws -> [String: Any] {
        await whenReady()
        let answer = await runAsync("kiteDebug(\(ChromiumScripts.json(command)))")
        guard let answer = answer as? [String: Any] else { throw PageScriptError.failed("The Kite bridge didn't answer") }
        #if DEBUG
        lastDebuggerMilliseconds = answer["ms"] as? Int ?? -1
        #endif
        if let error = answer["error"] as? String { throw PageScriptError.failed(error) }
        return answer["value"] as? [String: Any] ?? [:]
    }

    #if DEBUG
    /// How long Chromium took for the last `debugger` command (the rest is the bridge's own round trip).
    var lastDebuggerMilliseconds = 0
    #endif

    /// Evaluates `expression` in the bridge page (the extension's own page, with `chrome.*`), which must
    /// resolve to something JSON can carry.
    func run(_ expression: String, completion: @escaping @MainActor (Any?) -> Void) {
        guard let tab = bridgeTab else { completion(nil); return }
        tab.evaluate?("Promise.resolve(\(expression)).then(r => post('result', JSON.stringify(r === undefined ? null : r)), e => post('result', JSON.stringify({ error: String(e) })))") { json in
            MainActor.assumeIsolated {
                guard let json, let data = json.data(using: .utf8) else { completion(nil); return }
                completion(try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
            }
        }
    }

    func runAsync(_ expression: String) async -> Any? {
        await withCheckedContinuation { continuation in
            run(expression) { continuation.resume(returning: $0) }
        }
    }

    /// `value` as something JSON can carry (WebKit replies with any property-list value).
    static func jsonSafe(_ value: Any?) -> Any {
        guard let value, !(value is NSNull) else { return NSNull() }
        if JSONSerialization.isValidJSONObject([value]) { return value }
        if let date = value as? Date { return date.timeIntervalSince1970 * 1000 }
        if let url = value as? URL { return url.absoluteString }
        if let data = value as? Data { return data.base64EncodedString() }
        return String(describing: value)
    }

    // The extension's page: a queue of messages from Kite's content scripts that Kite drains with a pending
    // `kiteNext()`, and the commands Kite runs (`kiteExec`, `kiteReply`).
    static let bridgeScript = """
    "use strict";
    const queue = [];
    let waiter = null;
    const deliver = (item) => { queue.push(item); if (waiter) { const w = waiter; waiter = null; w(); } };
    window.kiteNext = () => queue.length ? Promise.resolve(queue.splice(0))
      : new Promise((resolve) => { waiter = resolve; }).then(() => queue.splice(0));
    const returns = new Map();
    chrome.runtime.onMessage.addListener((m, sender) => {
      if (!m || typeof m !== "object" || sender.id !== chrome.runtime.id) return;
      if (m.k === "ret") { const r = returns.get(m.id); if (r) { returns.delete(m.id); r(m); } return; }
      if (m.k !== "msg" || !sender.tab) return;
      deliver({ name: String(m.name), body: m.body, id: m.id, reply: !!m.reply,
                tab: sender.tab.id, frame: sender.frameId === undefined ? 0 : sender.frameId,
                origin: sender.origin || "", url: sender.url || "" });
    });
    window.kiteExec = (c) => new Promise((resolve) => {
      let done = false;
      const finish = (v) => { if (!done) { done = true; returns.delete(c.id); resolve(v); } };
      returns.set(c.id, (m) => finish(m.error !== undefined ? { error: m.error } : { value: m.value }));
      const options = { code: c.code, runAt: c.atEnd ? "document_end" : "document_start", matchAboutBlank: true };
      if (c.allFrames) options.allFrames = true; else options.frameId = c.frame || 0;
      try {
        chrome.tabs.executeScript(c.tab, options, () => { const e = chrome.runtime.lastError; if (e) finish({ error: e.message }); });
      } catch (e) { finish({ error: String(e) }); }
      if (c.timeout) setTimeout(() => finish({ error: "timed out" }), c.timeout);
    });
    // A download Kite starts (agents' `download`): Chromium's own, in the normal profile (ChromiumDownloads lists it).
    window.kiteDownload = (url) => new Promise((resolve) => {
      try {
        chrome.downloads.download({ url, saveAs: false, conflictAction: "uniquify" }, (id) => {
          const e = chrome.runtime.lastError;
          resolve(e ? { error: e.message } : { id });
        });
      } catch (e) { resolve({ error: String(e) }); }
    });
    // Every frame of a tab (extension frame ids, parent first): Kite reads its scripts' state frame by frame.
    window.kiteFrames = (tab) => new Promise((resolve) => {
      try {
        chrome.webNavigation.getAllFrames({ tabId: tab }, (frames) => {
          void chrome.runtime.lastError;
          resolve((frames || []).map((f) => ({ id: f.frameId, parent: f.parentFrameId, url: f.url })));
        });
      } catch (e) { resolve([]); }
    });
    // chrome.debugger for ChromiumAgent: events of the domains it enabled join the queue.
    if (chrome.debugger) {
      const forwarded = new Set(["Page.javascriptDialogOpening", "Page.javascriptDialogClosed", "Page.frameNavigated",
        "Runtime.bindingCalled", "Target.attachedToTarget", "Target.detachedFromTarget", "Target.targetInfoChanged",
        "Inspector.targetCrashed"]);
      chrome.debugger.onEvent.addListener((source, method, params) => {
        if (!forwarded.has(method)) return;
        deliver({ debugger: "event", tab: source.tabId, session: source.sessionId || "", method, params: params || {} });
      });
      chrome.debugger.onDetach.addListener((source, reason) => deliver({ debugger: "detach", tab: source.tabId, reason }));
    }
    window.kiteDebug = (c) => new Promise((resolve) => {
      if (!chrome.debugger) { resolve({ error: "no chrome.debugger" }); return; }
      const t0 = performance.now();
      const done = (v) => { const e = chrome.runtime.lastError; const ms = Math.round(performance.now() - t0); resolve(e ? { error: e.message, ms } : { value: v === undefined ? null : v, ms }); };
      const target = { tabId: c.tab };
      if (c.session) target.sessionId = c.session;
      try {
        if (c.op === "attach") chrome.debugger.attach({ tabId: c.tab }, "1.3", () => done({}));
        else if (c.op === "detach") chrome.debugger.detach({ tabId: c.tab }, () => done({}));
        else chrome.debugger.sendCommand(target, c.method, c.params || {}, (r) => done(r || {}));
      } catch (e) { resolve({ error: String(e) }); }
    });
    window.kiteReply = (r) => new Promise((resolve) => {
      try {
        chrome.tabs.sendMessage(r.tab, { k: "reply", id: r.id, value: r.value, error: r.error }, { frameId: r.frame },
          () => { void chrome.runtime.lastError; resolve(true); });
      } catch (e) { resolve(false); }
    });
    """
}
