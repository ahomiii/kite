import WebKit

/// Kite's WKUserContentController: WebKit's, plus a record of the message handlers and scripts installed on it,
/// so a Chromium tab (ChromiumWebView) can run the same scripts and deliver its messages to the same handlers
/// (WKUserContentController doesn't list its handlers, nor a script's world, publicly).
final class KiteUserContentController: WKUserContentController {
    struct Handler {
        let name: String
        let world: PageWorld
        let handler: AnyObject   // WKScriptMessageHandler or WKScriptMessageHandlerWithReply
        let withReply: Bool
    }

    private(set) var handlers: [String: Handler] = [:]

    override func add(_ scriptMessageHandler: any WKScriptMessageHandler, name: String) {
        super.add(scriptMessageHandler, name: name)
        handlers[name] = Handler(name: name, world: .page, handler: scriptMessageHandler, withReply: false)
    }

    override func add(_ scriptMessageHandler: any WKScriptMessageHandler, contentWorld world: WKContentWorld, name: String) {
        super.add(scriptMessageHandler, contentWorld: world, name: name)
        handlers[name] = Handler(name: name, world: PageWorld(world), handler: scriptMessageHandler, withReply: false)
    }

    override func addScriptMessageHandler(_ scriptMessageHandlerWithReply: any WKScriptMessageHandlerWithReply,
                                          contentWorld world: WKContentWorld, name: String) {
        super.addScriptMessageHandler(scriptMessageHandlerWithReply, contentWorld: world, name: name)
        handlers[name] = Handler(name: name, world: PageWorld(world), handler: scriptMessageHandlerWithReply, withReply: true)
    }

    override func removeScriptMessageHandler(forName name: String) {
        super.removeScriptMessageHandler(forName: name)
        handlers[name] = nil
    }

    override func removeScriptMessageHandler(forName name: String, contentWorld: WKContentWorld) {
        super.removeScriptMessageHandler(forName: name, contentWorld: contentWorld)
        handlers[name] = nil
    }

    override func removeAllScriptMessageHandlers() {
        super.removeAllScriptMessageHandlers()
        handlers.removeAll()
    }

    override func removeAllScriptMessageHandlers(from contentWorld: WKContentWorld) {
        super.removeAllScriptMessageHandlers(from: contentWorld)
        let world = PageWorld(contentWorld)
        handlers = handlers.filter { $0.value.world != world }
    }
}

/// The script worlds Kite uses, engine-neutral. In WebKit each is a WKContentWorld. In Chromium `page` is the
/// page's main world (the engine's page script) and every other world is the Kite bridge extension's isolated
/// world (docs/chromium-engine.md, "Scripts and messages").
enum PageWorld: Hashable, Sendable {
    case page
    case defaultClient
    case named(String)

    init(_ world: WKContentWorld) {
        if world === WKContentWorld.page { self = .page }
        else if world === WKContentWorld.defaultClient { self = .defaultClient }
        else { self = .named(world.name ?? "") }
    }

    var isPage: Bool { self == .page }
}

extension WKUserScript {
    /// The script's world (private `_contentWorld`; `.page` when WebKit doesn't say).
    var kiteWorld: PageWorld {
        guard responds(to: NSSelectorFromString("_contentWorld")),
              let world = value(forKey: "_contentWorld") as? WKContentWorld else { return .page }
        return PageWorld(world)
    }
}
