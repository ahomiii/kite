import UIKit
import LocalAuthentication

/// Locked Private Browsing (Safari's "Require Face ID to Unlock Private Browsing"). When
/// the app goes to the background or the device locks while private tabs are open, they
/// lock: a window showing private tabs is covered until Face ID, Touch ID or the device
/// passcode unlocks them. Normal tabs stay usable (the cover leads back to them).
///
/// The cover is a window of its own above the browser's (above sheets and the tab overview
/// too), shown the moment a scene stops being active, so the app switcher's picture of a
/// private window never shows its pages. A device without a passcode or biometrics has
/// nothing to unlock with: nothing locks there, and the setting is dimmed.
///
/// State is app-wide (one lock for all windows) and lives here, never in a view: the
/// chrome switching (folding, rotating) doesn't touch it.
@MainActor
final class PrivateLock {
    static let shared = PrivateLock()
    static let didChange = Notification.Name("KitePrivateLockDidChange")
    static let enabledKey = "lockPrivateBrowsing"

    /// Settings: on by default, as in Safari.
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            if !newValue { isLocked = false }
            NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
            refreshAll(animated: true)
        }
    }

    private(set) var isLocked = false {
        didSet { if isLocked != oldValue { NotificationCenter.default.post(name: Self.didChange, object: self) } }
    }

    /// Scenes not active right now (app switcher, Control Center, on the way to the background).
    private var inactiveScenes: Set<ObjectIdentifier> = []
    private var covers: [ObjectIdentifier: PrivateLockWindow] = [:]
    private var observed: Set<ObjectIdentifier> = []
    private var authenticating = false

    static func install() { shared.start() }

    private func start() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: .main) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            MainActor.assumeIsolated { PrivateLock.shared.sceneWillDeactivate(scene) }
        }
        center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            MainActor.assumeIsolated { PrivateLock.shared.sceneDidActivate(scene) }
        }
        // A scene going to the background is enough (several windows, or a device with more
        // than one display keep the app itself in the foreground).
        center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PrivateLock.shared.lockIfNeeded() }
        }
        // A closed window's cover goes with it.
        center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            MainActor.assumeIsolated { PrivateLock.shared.sceneDidDisconnect(scene) }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PrivateLock.shared.lockIfNeeded() }
        }
        center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PrivateLock.shared.lockIfNeeded() }
        }
        #if DEBUG
        // UI tests: lock as if the app had been to the background (`-KitePrivateLockNow YES`
        // after private tabs open is driven through `lockForTesting`).
        center.addObserver(forName: Notification.Name("KitePrivateLockNow"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PrivateLock.shared.lockIfNeeded() }
        }
        #endif
    }

    // MARK: State

    private var hasPrivateTabs: Bool { TabLifecycle.shared.allStores.contains { !$0.privateTabs.isEmpty } }

    /// Whether the device can unlock (biometrics or a passcode).
    var canAuthenticate: Bool {
        #if DEBUG
        if Self.forcedResult != nil { return true }
        #endif
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// "Face ID", "Touch ID", "Optic ID" or "Passcode": what unlocks on this device.
    var methodName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode"
        }
    }

    var methodSymbol: String {
        switch methodName {
        case "Face ID": return "faceid"
        case "Touch ID": return "touchid"
        case "Optic ID": return "opticid"
        default: return "lock.fill"
        }
    }

    /// Locks private tabs (the app left the foreground or the device locked).
    func lockIfNeeded() {
        guard isEnabled, hasPrivateTabs, canAuthenticate else { return }
        isLocked = true
        refreshAll(animated: false)
        // Whatever was being typed in a private window goes with the lock (and the field
        // doesn't come back still editing behind the cover).
        for browser in BrowserViewController.all where browser.store.isPrivate {
            browser.view.window?.endEditing(true)
        }
    }

    /// Whether `store`'s window must hide its pages now.
    func covers(_ store: TabStore, sceneActive: Bool) -> Bool {
        guard isEnabled, store.isPrivate, !store.privateTabs.isEmpty, canAuthenticate else { return false }
        return isLocked || !sceneActive
    }

    // MARK: Scenes

    private func sceneWillDeactivate(_ scene: UIWindowScene) {
        inactiveScenes.insert(ObjectIdentifier(scene))
        refresh(scene, animated: false)
    }

    private func sceneDidDisconnect(_ scene: UIWindowScene) {
        let id = ObjectIdentifier(scene)
        inactiveScenes.remove(id)
        covers.removeValue(forKey: id)?.isHidden = true
    }

    private func sceneDidActivate(_ scene: UIWindowScene) {
        inactiveScenes.remove(ObjectIdentifier(scene))
        refresh(scene, animated: true)
    }

    private func browser(for scene: UIWindowScene) -> BrowserViewController? {
        BrowserViewController.all.first { $0.view.window?.windowScene === scene }
    }

    func refreshAll(animated: Bool) {
        if !hasPrivateTabs { isLocked = false }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            refresh(scene, animated: animated)
        }
    }

    private func refresh(_ scene: UIWindowScene, animated: Bool) {
        guard let browser = browser(for: scene) else { return }
        observe(browser.store)
        if !hasPrivateTabs { isLocked = false }
        let active = !inactiveScenes.contains(ObjectIdentifier(scene))
        let cover = covers(browser.store, sceneActive: active)
        let id = ObjectIdentifier(scene)
        if cover {
            let window = covers[id] ?? PrivateLockWindow(windowScene: scene, browser: browser)
            covers[id] = window
            window.show(locked: isLocked, animated: animated)
        } else if let window = covers[id] {
            covers[id] = nil
            window.dismiss(animated: animated)
        }
    }

    private func observe(_ store: TabStore) {
        let id = ObjectIdentifier(store)
        guard !observed.contains(id) else { return }
        observed.insert(id)
        store.observe { [weak store] event in
            switch event {
            case .modeChanged, .reset, .removed, .inserted:
                guard let store, let scene = BrowserViewController.forStore(store)?.view.window?.windowScene else { return }
                MainActor.assumeIsolated { PrivateLock.shared.refresh(scene, animated: true) }
            default: break
            }
        }
    }

    // MARK: Unlocking

    /// Face ID / Touch ID / passcode, then every window shows its private tabs again.
    func unlock(completion: ((Bool) -> Void)? = nil) {
        guard isLocked else { completion?(true); return }
        guard !authenticating else { return }
        authenticating = true
        let finish: @MainActor (Bool) -> Void = { ok in
            self.authenticating = false
            if ok {
                self.isLocked = false
                self.refreshAll(animated: true)
            }
            completion?(ok)
        }
        #if DEBUG
        if let forced = Self.forcedResult {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { MainActor.assumeIsolated { finish(forced) } }
            return
        }
        #endif
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Private Browsing") { ok, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { finish(ok) } }
        }
    }

    #if DEBUG
    /// `-KitePrivateLockAuth succeed|fail` (UI tests): the answer instead of LocalAuthentication.
    static var forcedResult: Bool? {
        switch UserDefaults.standard.string(forKey: "KitePrivateLockAuth") {
        case "succeed": return true
        case "fail": return false
        default: return nil
        }
    }
    #endif

    // MARK: Settings

    /// "Require Face ID to Unlock Private Browsing", with the privacy rows.
    static func registerSettings() {
        SettingsRegistry.register(order: SettingsRegistry.Order.privacy + 7) {   // joins the Privacy group, as in Safari
            let lock = PrivateLock.shared
            let row = SettingsRegistry.Row.toggle(title: "Require \(lock.methodName) to Unlock Private Browsing",
                                                  symbol: "lock", get: { lock.isEnabled }, set: { lock.isEnabled = $0 })
            return SettingsRegistry.Section(title: nil, footer: nil, rows: [lock.canAuthenticate ? row : .disabled(row)],
                                            keywords: ["Private", "Lock", "Face ID", "Touch ID", "Passcode"], joinsPrevious: true)
        }
    }
}

/// The cover over one window: Kite's private backdrop, the lock, Unlock, and a way back to
/// the normal tabs. A window of its own, so it sits above sheets and the tab overview.
@MainActor
final class PrivateLockWindow: UIWindow {
    private let controller: PrivateLockViewController

    init(windowScene: UIWindowScene, browser: BrowserViewController) {
        controller = PrivateLockViewController(browser: browser)
        super.init(windowScene: windowScene)
        windowLevel = .normal + 1
        rootViewController = controller
        isHidden = true
        accessibilityIdentifier = "privateLockWindow"
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The window that had the keyboard before the lock took it.
    private weak var keyWindowBefore: UIWindow?

    func show(locked: Bool, animated: Bool) {
        controller.setLocked(locked)
        let appearing = isHidden
        isHidden = false
        // Locked: the cover takes the keyboard, so a hardware keyboard's shortcuts and
        // typing can't reach the private pages under it (⌘A ⌘C, ⌘L, switching tabs).
        if locked, !isKeyWindow {
            if let key = windowScene?.keyWindow, key !== self { keyWindowBefore = key }
            makeKey()
        }
        guard appearing else { return }
        if animated, UIView.areAnimationsEnabled {
            controller.view.alpha = 0
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.controller.view.alpha = 1
            }
        } else {
            controller.view.alpha = 1
        }
    }

    func dismiss(animated: Bool) {
        guard !isHidden else { return }
        // The keyboard goes back to the window under the cover (its browser's, when the window
        // that had it is gone or there was none: a lock that came while the app was away).
        if isKeyWindow { (keyWindowBefore ?? controller.browserWindow)?.makeKey() }
        keyWindowBefore = nil
        guard animated, UIView.areAnimationsEnabled else { isHidden = true; return }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) {
            self.controller.view.alpha = 0
        } completion: { _ in
            self.isHidden = true
            self.controller.view.alpha = 1
        }
    }
}

@MainActor
final class PrivateLockViewController: UIViewController {
    /// Weak: the cover can outlive its window's browser for a moment when the window closes.
    private weak var browser: BrowserViewController?
    private let backdrop = CAGradientLayer()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let unlockButton = UIButton(type: .system)
    private let tabsButton = UIButton(type: .system)
    private var locked = true

    init(browser: BrowserViewController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    var browserWindow: UIWindow? { browser?.view.window }

    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.overrideUserInterfaceStyle = .dark
        view.backgroundColor = Design.privateChrome
        backdrop.colors = [Design.startPagePrivateTop.cgColor, Design.startPagePrivateBottom.cgColor]
        backdrop.actions = ["bounds": NSNull(), "position": NSNull()]
        view.layer.addSublayer(backdrop)
        view.accessibilityIdentifier = "privateLock"

        icon.contentMode = .center
        icon.tintColor = Design.privateAccent
        icon.isAccessibilityElement = false
        view.addSubview(icon)

        titleLabel.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold), maximumPointSize: 32)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        titleLabel.text = "Private Browsing Is Locked"
        titleLabel.accessibilityTraits = .header
        view.addSubview(titleLabel)

        var unlock = UIButton.Configuration.filled()
        unlock.cornerStyle = .capsule
        unlock.baseBackgroundColor = Design.privateAccent
        unlock.baseForegroundColor = Design.privateChrome
        unlock.title = "Unlock"
        unlock.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = Design.font(.body, weight: .semibold)
            return attributes
        }
        unlock.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 32, bottom: 12, trailing: 32)
        unlockButton.configuration = unlock
        unlockButton.accessibilityIdentifier = "unlockPrivate"
        unlockButton.addAction(UIAction { [weak self] _ in self?.unlockTapped() }, for: .primaryActionTriggered)
        view.addSubview(unlockButton)

        var tabs = UIButton.Configuration.plain()
        tabs.baseForegroundColor = UIColor.white.withAlphaComponent(0.75)
        tabs.title = "Back to Tabs"
        tabs.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = Design.font(.subheadline, weight: .medium)
            return attributes
        }
        tabsButton.configuration = tabs
        tabsButton.accessibilityIdentifier = "lockBackToTabs"
        tabsButton.addAction(UIAction { [weak self] _ in self?.backToTabs() }, for: .primaryActionTriggered)
        view.addSubview(tabsButton)
        applyState()
    }

    func setLocked(_ locked: Bool) {
        self.locked = locked
        if isViewLoaded { applyState() }
    }

    /// Not yet locked (the app switcher's picture): only the backdrop and the mark.
    private func applyState() {
        icon.image = Design.symbol(locked ? PrivateLock.shared.methodSymbol : "hand.raised.fill", size: 40, weight: .regular)
        for view in [titleLabel, unlockButton, tabsButton] as [UIView] { view.isHidden = !locked }
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds
        let bounds = view.bounds, safe = view.safeAreaInsets
        let width = min(bounds.width - safe.left - safe.right - 48, 420)
        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: width, height: 400)).height)
        let unlockSize = unlockButton.sizeThatFits(CGSize(width: width, height: 60))
        let tabsSize = tabsButton.sizeThatFits(CGSize(width: width, height: 44))
        let group: CGFloat = 56 + 20 + titleHeight + 28 + unlockSize.height + 12 + tabsSize.height
        let visible = bounds.height - safe.top - safe.bottom
        var y = safe.top + max(24, (visible - group) / 2 - visible * 0.06).rounded()
        let midX = safe.left + (bounds.width - safe.left - safe.right) / 2
        icon.frame = CGRect(x: midX - 28, y: y, width: 56, height: 56)
        y += 56 + 20
        titleLabel.frame = CGRect(x: midX - width / 2, y: y, width: width, height: titleHeight)
        y += titleHeight + 28
        unlockButton.frame = CGRect(x: midX - max(unlockSize.width, 160) / 2, y: y, width: max(unlockSize.width, 160), height: unlockSize.height)
        y += unlockSize.height + 12
        tabsButton.frame = CGRect(x: midX - tabsSize.width / 2, y: y, width: tabsSize.width, height: tabsSize.height)
    }

    private func unlockTapped() {
        KiteHaptics.light()
        PrivateLock.shared.unlock()
    }

    /// Leaves private mode (the normal tabs on screen; a new tab when there are none).
    private func backToTabs() {
        guard let store = browser?.store else { return }
        store.showGroup(store.currentGroupID, openIfEmpty: true)
    }
}
