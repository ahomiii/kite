import AppKit
import WebKit

/// Settings ▸ Force dark mode. Sites with a dark style of their own show it (they see a dark system); light
/// sites are recolored while the engine paints, so nothing walks or changes the page's elements.
///
/// Chromium has this built in (`ac_adaptive_dark_set`, Blink's forced dark mode): one call for the engine, live.
/// WebKit has the color filter Mail uses (`-apple-color-filter`), switched on by the user style sheet
/// `website-dark.css`; `website-dark.js` decides which pages are light and marks the few blocks that differ.
@MainActor
enum WebsiteDarkMode {
    static let key = "websiteDarkMode"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }
    private static var world: WKContentWorld { FeatureWorld.world }
    private static let views = NSHashTable<WKWebView>.weakObjects()
    /// WebKit views set up for it, with the observation of their page's background color.
    private static let installed = NSMapTable<WKWebView, PageBackgroundObserver>.weakToStrongObjects()
    private static let overridden = NSHashTable<WKWebView>.weakObjects()
    private static let script = FeatureWorld.script("website-dark.js").map {
        WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    private static let sheet = FeatureWorld.script("website-dark.css").flatMap(WebKitDarkSPI.styleSheet)

    static func attach(_ view: WKWebView, url: URL?) {
        views.add(view)
        if enabled, !view.isChromium {
            install(in: view)
            updateAppearance(view, url: url)
        }
    }

    static func setEnabled(_ active: Bool) {
        guard enabled != active else { return }
        UserDefaults.standard.set(active, forKey: key)
        applyToChromium()
        for view in views.allObjects {
            if view.isChromium {
                if active { committed(view) }
                else if everOnChromium { view.evaluateJavaScript("globalThis.kiteDarkOff?.()", in: nil, in: world, completionHandler: nil) }
                continue
            }
            if active { install(in: view) } else { remove(from: view) }
            updateAppearance(view, url: view.url)
        }
        NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
    }

    // MARK: Chromium

    /// At engine start and when the setting changes: every tab of every profile follows at once.
    static func applyToChromium() {
        // An engine never told anything has it off.
        guard ChromiumRuntime.shared.isStarted, enabled || toldChromium else { return }
        toldChromium = true
        let args: [String: Any] = ["dark": enabled, "everywhere": enabled, "sites": [String: Bool]()]
        Task { @MainActor in
            do { _ = try await ArdiaServices.call("ac_adaptive_dark_set", profile: "", args) }
            catch { NSLog("Kite: Chromium's dark mode didn't change: \(error.localizedDescription)") }
        }
    }
    private static var toldChromium = false

    /// A Chromium page committed. The engine leaves two things light, which `website-dark-chromium.js` mends: whatever
    /// asks for `color-scheme: only light` (all of alza.hu and apple.com, some blocks of cnn.com), and gradients no
    /// bigger than an icon (the white fades at the ends of Google Translate's language rows).
    static func committed(_ view: WKWebView) {
        guard enabled, view.isChromium, view.url?.scheme == "https" || view.url?.scheme == "http", let chromiumScript else { return }
        everOnChromium = true
        view.evaluateJavaScript(chromiumScript, in: nil, in: world, completionHandler: nil)
    }
    private static let chromiumScript = FeatureWorld.script("website-dark-chromium.js")
    private static var everOnChromium = false

    // MARK: WebKit

    private static func install(in view: WKWebView) {
        guard installed.object(forKey: view) == nil, let script, let sheet else { return }
        let controller = view.configuration.userContentController
        WebKitDarkSPI.setColorFilter(true, in: view)
        // What shows before a page has painted anything: the dark ground, not white.
        WebKitDarkSPI.setBackground(ground, of: view)
        // A popup shares its opener's controller.
        if !controller.userScripts.contains(where: { $0 === script || $0.source == script.source }) { controller.addUserScript(script) }
        if !WebKitDarkSPI.styleSheets(of: controller).contains(where: { $0 === sheet }) { WebKitDarkSPI.add(sheet, to: controller) }
        run(script.source, in: view)
        // A site's own theme switch changes the page's background: decide again.
        installed.setObject(PageBackgroundObserver(view) { view in
            view.evaluateJavaScript("globalThis.kiteDark?.()", in: nil, in: world, completionHandler: nil)
        }, forKey: view)
    }

    private static func remove(from view: WKWebView) {
        guard installed.object(forKey: view) != nil, let script, let sheet else { return }
        installed.object(forKey: view)?.stop()
        installed.removeObject(forKey: view)
        let controller = view.configuration.userContentController
        let others = controller.userScripts.filter { $0 !== script && $0.source != script.source }
        if others.count != controller.userScripts.count {
            controller.removeAllUserScripts()
            others.forEach(controller.addUserScript)
        }
        WebKitDarkSPI.remove(sheet, from: controller)
        WebKitDarkSPI.setBackground(nil, of: view)
        WebKitDarkSPI.setColorFilter(false, in: view)
        run("globalThis.kiteDarkOff?.()", in: view)
    }

    /// WebKit's own page color in dark mode, which an unstyled page keeps.
    private static let ground = NSColor(srgbRed: 0x1E / 255, green: 0x1E / 255, blue: 0x1E / 255, alpha: 1)

    static func updateAppearance(_ view: WKWebView, url: URL?) {
        guard !view.isChromium else { return }
        if enabled && (url?.scheme == "https" || url?.scheme == "http") {
            if view.appearance == nil {
                view.appearance = NSAppearance(named: .darkAqua)
                overridden.add(view)
            }
        } else if overridden.contains(view) {
            if view.appearance?.name == .darkAqua { view.appearance = nil }
            overridden.remove(view)
        }
    }

    /// A page from the back/forward cache ran no document-start script: it may be from before the setting changed.
    static func refresh(_ view: WKWebView) {
        guard !view.isChromium, let script else { return }
        if enabled { run(script.source, in: view) } else if everOn { run("globalThis.kiteDarkOff?.()", in: view) }
    }
    private static var everOn = enabled

    private static func run(_ source: String, in view: WKWebView) {
        everOn = true
        guard view.url?.scheme == "https" || view.url?.scheme == "http" else { return }
        let active = enabled
        view.evaluateJavaScript(source, in: nil, in: world, completionHandler: nil)
        Task { @MainActor [weak view] in
            guard let view else { return }
            let frames = await AgentFrames.subframes(view, limit: 200)
            guard enabled == active else { return }
            for frame in frames { view.evaluateJavaScript(source, in: frame.info, in: world, completionHandler: nil) }
        }
    }
}

/// The private WebKit calls behind it. A WebKit without one of them leaves pages as they are.
@MainActor
private enum WebKitDarkSPI {
    private typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void

    static func setColorFilter(_ on: Bool, in view: WKWebView) {
        let preferences = view.configuration.preferences, selector = NSSelectorFromString("_setColorFilterEnabled:")
        guard preferences.responds(to: selector) else { return }
        unsafeBitCast(preferences.method(for: selector), to: SetBool.self)(preferences, selector, on)
    }

    static func setBackground(_ color: NSColor?, of view: WKWebView) {
        let selector = NSSelectorFromString("_setBackgroundColor:")
        guard view.responds(to: selector) else { return }
        view.perform(selector, with: color)
    }

    /// A `_WKUserStyleSheet` for every frame, at user level.
    static func styleSheet(_ source: String) -> NSObject? {
        let initialize = NSSelectorFromString("initWithSource:forMainFrameOnly:")
        guard let type = NSClassFromString("_WKUserStyleSheet") as? NSObject.Type, type.instancesRespond(to: initialize),
              let raw = (type as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject else { return nil }
        typealias Initialize = @convention(c) (AnyObject, Selector, NSString, Bool) -> Unmanaged<NSObject>?
        return unsafeBitCast(raw.method(for: initialize), to: Initialize.self)(raw, initialize, source as NSString, false)?.takeRetainedValue()
    }

    static func styleSheets(of controller: WKUserContentController) -> [NSObject] {
        let selector = NSSelectorFromString("_userStyleSheets")
        guard controller.responds(to: selector) else { return [] }
        return controller.perform(selector)?.takeUnretainedValue() as? [NSObject] ?? []
    }

    static func add(_ sheet: NSObject, to controller: WKUserContentController) {
        let selector = NSSelectorFromString("_addUserStyleSheet:")
        if controller.responds(to: selector) { controller.perform(selector, with: sheet) }
    }

    static func remove(_ sheet: NSObject, from controller: WKUserContentController) {
        let selector = NSSelectorFromString("_removeUserStyleSheet:")
        if controller.responds(to: selector) { controller.perform(selector, with: sheet) }
    }
}

/// Watches `_pageExtendedBackgroundColor`, the background of the page's html and body as painted. WebKit works it
/// out and reports it to the app anyway, so this costs the page nothing.
private final class PageBackgroundObserver: NSObject {
    private static let keyPath = "_pageExtendedBackgroundColor"
    private weak var view: WKWebView?
    private let changed: @MainActor (WKWebView) -> Void

    init(_ view: WKWebView, changed: @escaping @MainActor (WKWebView) -> Void) {
        self.changed = changed
        super.init()
        guard view.responds(to: NSSelectorFromString(Self.keyPath)) else { return }
        self.view = view
        view.addObserver(self, forKeyPath: Self.keyPath, options: [], context: nil)
    }

    func stop() {
        view?.removeObserver(self, forKeyPath: Self.keyPath)
        view = nil
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        MainActor.assumeIsolated { if let view { changed(view) } }
    }
}
