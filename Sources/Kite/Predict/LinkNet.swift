import WebKit

/// Net C, the link net (docs/predict-nets/link-net.md): predicts which link of the page the user
/// is about to click while the pointer is still on its way, before it hovers the link, so the
/// Preloader can load that page hidden early (`onPredict` → `Preloader.predictedLink`).
///
/// - Page side (`LinkNetScript`): a script in Kite's content world, main frame of every normal
///   tab's page in Performance mode, loaded when the pointer first moves. It keeps the visible links, the pointer's kinematics, and
///   runs the net itself on the 8 best candidates (weights from here), so nothing is posted per
///   mouse event. It posts `hello` (once, at the first pointer move: may it run, and the net),
///   `pred` (a link passed θ for 3 updates in a row), `enter` (the pointer reached a candidate:
///   the probability it had just before, which decides whether the hover loads its page) and
///   `learn` (labelled feature rows, no URL or text).
/// - Swift side (here): the gate (Performance, `Predict.allowed`, never private windows, agents'
///   tabs or hidden pages), the samples and the training (LinkNetLearning.swift), the weights
///   sent to the pages.
///
/// Wiring (the main session): `LinkNet.install(on:isPrivate:)` from WebEngine.configureFresh,
/// `LinkNet.installInOpenTabs()` where the mode becomes Performance (next to LinkPreload's), and
/// `LinkNet.onPredict` set to call `Preloader.shared.predictedLink`.
@MainActor
enum LinkNet {
    static let handlerName = "kiteLinkNet"

    /// Called for a prediction the page made: the link's URL, its calibrated probability, the web
    /// view of the page (a normal tab's, in Performance, `Predict.allowed` checked).
    static var onPredict: (@MainActor (URL, Float, WKWebView) -> Void)?
    /// The page's net no longer predicts any link (`Predict.start`: the Preloader drops its page).
    static var onUnpredict: (@MainActor (WKWebView) -> Void)?

    /// The content controllers that have the script (a handler name can be added only once).
    private static let installed = NSHashTable<WKUserContentController>.weakObjects()
    /// The pages that run the script (said hello and were let in): new weights go to them.
    private static let pages = NSHashTable<WKWebView>.weakObjects()
    /// The config the pages should have, its number, and the number each page was last given.
    private static var currentConfig = ""
    private static var configNumber = 0
    private static let givenConfig = NSMapTable<WKWebView, NSNumber>.weakToStrongObjects()
    private static let handler = LinkNetHandler()
    /// The pages whose document runs the script now, each with the links the pointer reached last
    /// and the probability they had just before. No entry: the net has no say about a hover there.
    private static let entered = NSMapTable<WKWebView, EnteredLinks>.weakToStrongObjects()

    private final class EnteredLinks {
        let links: [(url: URL, p: Float)]
        init(_ links: [(url: URL, p: Float)] = []) { self.links = links }
    }

    /// WebEngine.configureFresh: every normal configuration, in Balanced and Performance (it only
    /// logs in Balanced). Efficiency mode and private windows get nothing.
    static func install(on controller: WKUserContentController, isPrivate: Bool) {
        guard !isPrivate, Predict.mode.learns, !installed.contains(controller) else { return }
        start()
        installed.add(controller)
        controller.addScriptMessageHandler(handler, contentWorld: FeatureWorld.world, name: handlerName)
        controller.addUserScript(userScript)
    }

    private static let userScript = WKUserScript(source: LinkNetScript.loader, injectionTime: .atDocumentEnd,
                                                 forMainFrameOnly: true, in: FeatureWorld.world)

    /// The mode became Performance: the open tabs' pages get the script now (their next pages
    /// through the user script). Pages that had it before (stopped by Efficiency) run again.
    static func installInOpenTabs() {
        guard Predict.mode.learns else { return }
        start()
        forEachPage { webView in
            let contents = webView.configuration.userContentController
            // A Chromium tab may have loaded a new page in Efficiency. Its loader
            // resumes an existing listener or installs it if the page has none.
            if installed.contains(contents), !webView.isChromium {
                webView.evaluateJavaScript("window.__kiteLinkNet && window.__kiteLinkNet.resume()", in: nil, in: FeatureWorld.world,
                                           completionHandler: nil)
            } else {
                install(on: contents, isPrivate: false)
                webView.evaluateJavaScript(LinkNetScript.loader, in: nil, in: FeatureWorld.world, completionHandler: nil)
            }
        }
    }

    /// Every normal (non-private, not an agent's) tab's web view.
    private static func forEachPage(_ body: (WKWebView) -> Void) {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            let model = controller.model
            guard !model.isPrivate, !AgentHeadless.isAgentModel(model), !AgentHeadless.isHiddenWindow(controller.window) else { continue }
            for tab in model.allTabs where !tab.isPrivate && tab.agentClient == nil && !model.isAgentTab(tab) {
                if let webView = tab.webView { body(webView) }
            }
        }
    }

    // MARK: Lifecycle

    private static var started = false

    /// Registers with `Predict` (mode changes, forget). Called by the first install; the main
    /// session may also call it from `Predict.start`. Costs nothing in Efficiency mode.
    static func start() {
        guard !started else { return }
        started = true
        Predict.onModeChange { mode in LinkNet.modeChanged(mode) }
        Predict.onForget { LinkNet.forget() }
    }

    private static var activeMode = false

    private static func modeChanged(_ mode: PerformanceMode) {
        if mode.learns, !AgentHeadless.isHidden {
            // Balanced ⇄ Performance: the pages keep logging; whether they predict changed.
            guard !activeMode else { pushConfig(); return }
            activeMode = true
            LinkLearning.shared.activate()
        } else {
            guard activeMode else { return }
            activeMode = false
            LinkLearning.shared.deactivate()
            // The pages stop listening (they stay quiet until `installInOpenTabs` resumes them).
            for webView in pages.allObjects {
                webView.evaluateJavaScript("window.__kiteLinkNet && window.__kiteLinkNet.stop()", in: nil, in: FeatureWorld.world,
                                           completionHandler: nil)
            }
            pages.removeAllObjects()
            entered.removeAllObjects()
        }
    }

    /// `Predict.forget()`: the net and the samples go (LinkLearning), the pages drop their
    /// snapshots and the weights they had.
    static func forget() {
        LinkLearning.shared.forget()
        for webView in pages.allObjects where entered.object(forKey: webView) != nil { entered.setObject(EnteredLinks(), forKey: webView) }
        for webView in pages.allObjects {
            webView.evaluateJavaScript("window.__kiteLinkNet && window.__kiteLinkNet.forget()", in: nil, in: FeatureWorld.world,
                                       completionHandler: nil)
        }
        pushConfig(everywhere: true)
    }

    // MARK: Pages

    /// May `webView`'s page run the script? A normal tab's page on screen side (not a hidden
    /// preload), not private, not an agent's, in Balanced or Performance while collecting (`Predict.collects`,
    /// also in Low Power Mode: it then logs only, `config()`'s `live` is off).
    static func mayRun(in webView: WKWebView) -> Bool {
        guard Predict.mode.learns, Predict.collects, !Preloader.isHidden(webView), !AgentHooks.isControlled(webView),
              let tab = Features.tab(for: webView), !tab.isPrivate, tab.agentClient == nil, let model = tab.owner,
              !model.isPrivate, !model.isAgentTab(tab), !AgentHeadless.isAgentModel(model) else { return false }
        return true
    }

    /// What a page gets: whether it may run, the net (when there is one) and its decision values.
    static func config() -> [String: Any] {
        var config = LinkLearning.shared.pageConfig()
        // No predicting in Low Power Mode or Balanced: the page only logs what is clicked.
        if ProcessInfo.processInfo.isLowPowerModeEnabled || !Predict.mode.preloads { config["live"] = false }
        #if DEBUG
        if testing.acceptsSyntheticEvents { config["test"] = true }
        if testing.baseline { config["baseline"] = true; config["live"] = true }
        if let theta = testing.theta { config["theta"] = theta }
        if let b = testing.plattB { config["b"] = b }
        if let streak = testing.streak { config["streak"] = streak.count; config["streakMs"] = streak.ms }
        #endif
        return config
    }

    /// The net or its verdict changed: the running pages on screen get the new config. Every
    /// click trains, and a script run in a hidden tab can wake its suspended web content process, so
    /// hidden tabs get theirs when they are shown (`pageShown`): the pointer can't be in them before.
    /// `everywhere`: hidden tabs too, at once (`forget`: the old weights go now).
    /// A page that has only the loader ignores it, and gets the config of the moment with the script.
    static func pushConfig(everywhere: Bool = false) {
        guard pages.anyObject != nil else { return }
        updateConfig()
        for webView in pages.allObjects where everywhere || webView.window != nil { giveConfig(to: webView, again: everywhere) }
    }

    /// A web view came into a window (KiteWebView): its page gets what changed while it was hidden.
    static func pageShown(_ webView: WKWebView) {
        guard configNumber > 0, pages.contains(webView) else { return }
        updateConfig()
        giveConfig(to: webView)
    }

    private static func giveConfig(to webView: WKWebView, again: Bool = false) {
        guard again || givenConfig.object(forKey: webView)?.intValue != configNumber else { return }
        givenConfig.setObject(NSNumber(value: configNumber), forKey: webView)
        #if DEBUG
        testing.configsGiven += 1
        #endif
        webView.evaluateJavaScript("window.__kiteLinkNet && window.__kiteLinkNet.config(\(currentConfig))", in: nil, in: FeatureWorld.world,
                                   completionHandler: nil)
    }

    /// `config()` as JSON, numbered anew when it differs from the last one.
    private static func updateConfig() {
        var config = config()
        // The weights as text made once per net: half the size JSONSerialization makes of Floats, 8 times faster.
        let weights = config.removeValue(forKey: "w") == nil ? "" : ",\"w\":" + LinkLearning.shared.weightsJSON
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: .sortedKeys),
              let json = String(data: data, encoding: .utf8) else { return }
        let text = String(json.dropLast()) + weights + "}"
        guard text != currentConfig else { return }
        currentConfig = text
        configNumber += 1
    }

    // Keep the list that actually cost a load until a click or an idle outcome resolves it.
    static func preloaded(_ url: URL, in view: WKWebView, excluded: Bool) {
        guard pages.contains(view), mayRun(in: view) else { return }
        let call = "window.__kiteLinkNet?.loaded(\(Preloader.jsString(url.absoluteString)), \(excluded))"
        view.evaluateJavaScript(call, in: nil, in: FeatureWorld.world, completionHandler: nil)
    }

    // MARK: Hover

    /// What the net says about a link the pointer rests on.
    enum HoverOpinion: Equatable {
        /// The net is not live on this page (Efficiency, not taken over yet, the script not loaded).
        case notLive
        /// The net is live, but the link was not among its candidates just before the pointer reached it.
        case unscored
        /// The link's calibrated probability just before the pointer reached it.
        case probability(Float)
    }

    static func hoverOpinion(of url: URL, in webView: WKWebView) -> HoverOpinion {
        guard let last = entered.object(forKey: webView), pages.contains(webView), LinkLearning.shared.isLive,
              Predict.modelsAllowed, mayRun(in: webView) else { return .notLive }
        guard let link = last.links.first(where: { Preloader.sameTarget($0.url, url) }) else { return .unscored }
        return .probability(link.p)
    }

    /// `webView` shows another document: it has only the loader until the pointer moves.
    static func didCommit(_ webView: WKWebView) {
        entered.removeObject(forKey: webView)
    }

    // MARK: Messages

    fileprivate static func received(_ message: PageMessage, reply: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.isMainFrame, message.world == PageWorld(FeatureWorld.world), let webView = message.webView,
              let body = message.body as? [String: Any], let kind = body["k"] as? String else { reply(nil, nil); return }
        switch kind {
        case "hello":
            guard mayRun(in: webView) else { reply(["on": false], nil); return }
            pages.add(webView)
            entered.setObject(EnteredLinks(), forKey: webView)
            updateConfig()
            guard body["load"] as? Bool == true else {
                givenConfig.setObject(NSNumber(value: configNumber), forKey: webView)
                reply(config(), nil)
                return
            }
            // The first movement on a page that has only the loader: the script, then the config of
            // this moment. What is sent later (new weights, `forget`) runs in the page after these two.
            webView.evaluateJavaScript(LinkNetScript.source, in: nil, in: FeatureWorld.world, completionHandler: nil)
            giveConfig(to: webView, again: true)
            #if DEBUG
            testing.onLoad?()
            #endif
            reply(nil, nil)
        case "pred":
            reply(nil, nil)
            guard pages.contains(webView), mayRun(in: webView), Predict.modelsAllowed, let href = body["href"] as? String, href.utf8.count <= 4096,
                  let url = URL(string: href), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let p = (body["p"] as? NSNumber)?.floatValue, p.isFinite else { return }
            predictions += 1
            onPredict?(url, min(max(p, 0), 1), webView)
        case "enter":
            reply(nil, nil)
            // Also from a page that came back from the back/forward cache, which says no hello.
            guard pages.contains(webView), let links = body["links"] as? [[String: Any]], links.count <= LinkNetScript.candidates else { return }
            entered.setObject(EnteredLinks(links.compactMap { link in
                guard let href = link["href"] as? String, href.utf8.count <= 4096, let url = URL(string: href),
                      let p = (link["p"] as? NSNumber)?.floatValue, p.isFinite else { return nil }
                return (url, min(max(p, 0), 1))
            }), forKey: webView)
        case "unpred":
            reply(nil, nil)
            guard pages.contains(webView) else { return }
            onUnpredict?(webView)
        case "learn":
            reply(nil, nil)
            guard pages.contains(webView), mayRun(in: webView), let groups = body["groups"] as? [[String: Any]] else { return }
            LinkLearning.shared.log(groups: groups, click: (body["click"] as? NSNumber)?.intValue == 1)
        default:
            reply(nil, nil)
        }
    }

    /// Predictions passed to `onPredict` in this run (self-tests).
    private(set) static var predictions = 0

    #if DEBUG
    /// Self-tests only: synthetic (untrusted) events count, the in-page clock is the test's, and
    /// optionally the baseline predicts (for the comparison bench).
    struct Testing {
        var acceptsSyntheticEvents = false
        var baseline = false
        var theta: Float?
        /// The calibration's offset: far up or down makes every link likely or unlikely.
        var plattB: Float?
        var streak: (count: Int, ms: Int)?
        /// Called when a page was just sent the script and its config, before either has run.
        var onLoad: (() -> Void)?
        /// Configs sent to pages with `giveConfig`.
        var configsGiven = 0
    }
    static var testing = Testing()
    static var runningPages: [WKWebView] { pages.allObjects }
    static func isInstalled(on controller: WKUserContentController) -> Bool { installed.contains(controller) }
    #endif
}

/// The script's message handler (a reply handler: `hello` gets the config back).
@MainActor
final class LinkNetHandler: NSObject, WKScriptMessageHandlerWithReply, PageMessageReceiver {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        LinkNet.received(PageMessage(message), reply: replyHandler)
    }

    /// Chromium pages (ChromiumWebView.deliver): the same messages, the answer returned.
    func receive(_ message: PageMessage) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            LinkNet.received(message) { value, error in
                if let error { continuation.resume(throwing: PageScriptError.failed(error)) } else { continuation.resume(returning: value) }
            }
        }
    }
}
