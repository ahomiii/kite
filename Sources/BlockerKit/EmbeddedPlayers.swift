import Foundation
import WebKit

/// Players that other sites embed in a frame and that bring their own ads (YouTube).
///
/// A subframe normally gets its rules after it has started (`FrameMessageProxy`: the
/// frame reports its URL, the app looks it up and injects): fine for hiding, too late for
/// a scriptlet that must be in place before the frame's first script, as YouTube's embed
/// rules must (the embed writes its player from an inline script, and its rules rewrite
/// that script). For these few known frames the rules are user scripts WebKit itself
/// injects at document start, in frames whose URL matches the pattern and nowhere else
/// (`-[WKUserScript _initWithSource:…includeMatchPatternStrings:…]`, the initializer Safari's
/// web extensions use). Without that initializer nothing changes: the frame gets its rules
/// the usual way.
///
/// The scripts are built once per rule set from the lookup of the embed URL in a
/// third-party page, and are in a tab only while blocking is on for its site.
enum EmbeddedPlayers {
    struct Site: Sendable {
        /// The frame URL the rules are looked up for.
        var url: String
        /// WebKit match patterns of the frames that get them.
        var patterns: [String]
        var host: String
        var pathPrefix: String
    }

    static let builtin = [
        Site(url: "https://www.youtube.com/embed/kite", patterns: ["*://www.youtube.com/embed/*"],
             host: "www.youtube.com", pathPrefix: "/embed/"),
        Site(url: "https://www.youtube-nocookie.com/embed/kite", patterns: ["*://www.youtube-nocookie.com/embed/*"],
             host: "www.youtube-nocookie.com", pathPrefix: "/embed/"),
    ]

    /// Tests add their own frame here before `ContentBlocker.start`.
    nonisolated(unsafe) static var sites = builtin

    /// Marks BlockerKit's embed scripts (as `InjectionBuilder.navigationMarker` does the per-navigation ones).
    static let marker = "/*blockerkit:embed*/"

    private static let initializer =
        NSSelectorFromString("_initWithSource:injectionTime:forMainFrameOnly:includeMatchPatternStrings:excludeMatchPatternStrings:associatedURL:contentWorld:")

    static var isAvailable: Bool { WKUserScript.instancesRespond(to: initializer) }

    /// Whether `url` is a frame the embed scripts cover (so it is not injected a second time).
    static func covers(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return sites.contains { $0.host == host && url.path.hasPrefix($0.pathPrefix) }
    }

    /// The page the embed frames are looked up in.
    private static let embeddingPage = URL(string: "https://embedding-page.invalid/")

    /// The documents `userScripts` looks up (`AdvancedEngine.warm`).
    static var documents: [(url: URL, topURL: URL)] {
        guard isAvailable, let top = embeddingPage else { return [] }
        return sites.compactMap { site in URL(string: site.url).map { ($0, top) } }
    }

    /// The embed scripts of the engine's current rules (empty without the initializer).
    @MainActor
    static func userScripts(engine: AdvancedEngine) -> [WKUserScript] {
        guard isAvailable, let top = embeddingPage else { return [] }
        var scripts: [WKUserScript] = []
        for site in sites {
            guard let url = URL(string: site.url), let plan = engine.plan(for: url, topURL: top), !plan.isEmpty else { continue }
            // Frames only: a main frame at such a URL has its own per-navigation scripts.
            func framed(_ source: String) -> String { "\(marker)(() => { if (window === window.top) return;\n\(source)\n})();void 0;" }
            if let source = plan.isolatedSource, let script = make(framed(source), patterns: site.patterns, world: plan.isolatedWorld) {
                scripts.append(script)
            }
            if let source = plan.pageSource, let script = make(framed(source), patterns: site.patterns, world: .page) {
                scripts.append(script)
            }
        }
        return scripts
    }

    @MainActor
    private static func make(_ source: String, patterns: [String], world: WKContentWorld) -> WKUserScript? {
        guard let method = class_getInstanceMethod(WKUserScript.self, initializer),
              let allocated = (WKUserScript.self as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else { return nil }
        // `init` consumes the allocated object and returns an owned one.
        typealias Initializer = @convention(c) (AnyObject, Selector, NSString, Int, Bool, NSArray, NSArray, NSURL?, WKContentWorld) -> Unmanaged<AnyObject>?
        let function = unsafeBitCast(method_getImplementation(method), to: Initializer.self)
        let object = function(allocated, initializer, source as NSString, WKUserScriptInjectionTime.atDocumentStart.rawValue, false,
                              patterns as NSArray, [] as NSArray, nil, world)
        return object?.takeRetainedValue() as? WKUserScript
    }
}
