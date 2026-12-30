import Foundation
import WebKit

/// Receives the subframe bootstrap's message. `WKUserContentController` retains its
/// handlers strongly, so this proxy only holds the blocker weakly.
@MainActor
final class FrameMessageProxy: NSObject, WKScriptMessageHandler {
    nonisolated static let name = "blockerKitFrame"
    weak var blocker: ContentBlocker?

    init(blocker: ContentBlocker) {
        self.blocker = blocker
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        blocker?.handleFrameMessage(message, controller: userContentController)
    }
}

/// BlockerKit's content worlds, out of the page's sight. Scriptlets and JS rules that must run
/// with the page run in `.page`.
@MainActor
enum BlockerWorld {
    /// For code the filter lists steer: ExtendedCss and uBlock Origin's isolated scriptlets. Only
    /// the frames with such rules get it, and nothing of the app's is ever in it.
    static let world = WKContentWorld.world(name: "BlockerKit")
    /// For BlockerKit's own code, which needs no more than the DOM: the bootstrap, generic hiding and plain CSS.
    /// `ContentBlocker.ownScriptsWorld` can make it the app's world: a world costs every frame ~0.35 MB.
    static var own = world
}

extension ContentBlocker {
    /// The content world of BlockerKit's own scripts (never of code the filter lists steer), by default one of
    /// its own. An app that has scripts of its own in every frame sets its world here, before the first `attach`.
    public static var ownScriptsWorld: WKContentWorld {
        get { BlockerWorld.own }
        set { BlockerWorld.own = newValue }
    }
}
