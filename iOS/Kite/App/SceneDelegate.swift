import UIKit

/// One browser window per scene (iPad: several side by side, Stage Manager; iPhone: one).
/// Each scene restores its own tabs (`SessionStore`, keyed by the scene's persistent id).
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private(set) var browser: BrowserViewController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let store = TabStore(sceneIdentifier: session.persistentIdentifier)
        Bench.seedNewScene(session.persistentIdentifier)
        SessionStore.shared.restore(into: store)
        Launch.mark("sessionRestored")
        // A page will load: WebKit and the blocker now (the start page waits for its first frame).
        if let selected = store.selected, !selected.isBlank { WebEngine.shared.start() }
        let browser = BrowserViewController(store: store)
        self.browser = browser
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = browser
        window.tintColor = Design.accent
        Appearance.apply(to: window)
        window.makeKeyAndVisible()
        self.window = window
        Launch.mark("windowVisible")

        var urls = connectionOptions.urlContexts.compactMap { OpenFiles.openable($0.url) }
        if let activity = connectionOptions.userActivities.first, !WindowActivity.handle(activity, in: browser),
           let url = SpotlightIndex.url(for: activity) ?? activity.webpageURL { urls.append(url) }
        if let shortcut = connectionOptions.shortcutItem { browser.handle(shortcut: shortcut) }
        for url in urls { if url.isFileURL { browser.open(file: url) } else { browser.open(external: url) } }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        // Files from other apps are copied into Kite first (OpenFiles); links are web pages only.
        for context in URLContexts {
            guard let browser, let url = OpenFiles.openable(context.url) else { continue }
            if url.isFileURL { browser.open(file: url) } else { browser.open(external: url) }
        }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        if let url = SpotlightIndex.url(for: userActivity) ?? userActivity.webpageURL { browser?.open(external: url) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        browser?.handle(shortcut: shortcutItem)
        completionHandler(true)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if let store = browser?.store { SessionStore.shared.save(store, now: true) }
    }

    func sceneWillResignActive(_ scene: UIScene) {
        browser?.sceneWillResignActive()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        browser?.sceneDidBecomeActive()
    }
}
