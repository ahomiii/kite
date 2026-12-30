import AppKit

extension Notification.Name {
    /// The new-tab import card was dismissed or an import finished.
    static let importPromptDidChange = Notification.Name("KiteImportPromptDidChange")
}

/// Import stays one obvious step away after the welcome, in every preset, without
/// nagging: File ▸ Import From ▸ <browser>… (Safari-style), "Import from …" in the
/// command bar, the first section of Settings, and one quiet card on the new-tab
/// page (Brave's dashboard) that goes away for good once
/// something was imported or the card was dismissed. Every entry point opens the
/// same flow: `Onboarding.showImport(browser:)`.
@MainActor
enum ImportPrompt {
    static let dismissedKey = "importPromptDismissed"
    static let importedKey = "importCompleted"

    /// A browser with data on this Mac (folders only; nothing is read).
    struct Browser: Equatable { let key: String; let name: String; let bundleIDs: [String] }

    private static var cached: [Browser]?
    private static var cachedRoot: URL?
    private static var suggested: Browser??
    private static var suggestedIcon: NSImage?
    private static var suggesting = false

    /// Browsers with data on this Mac, most used first (Safari last): `BrowserImport.locations`,
    /// the list the import window shows. A few `fileExists` calls, cached; nothing is read or decrypted.
    static func installedBrowsers() -> [Browser] {
        if let cached, cachedRoot == BrowserImport.testRoot { return cached }
        var seen = Set<String>()
        var result: [Browser] = []
        for location in BrowserImport.locations {
            // Variants (Beta, Dev, Canary, Technology Preview, RC) share their browser's entry in menus.
            let family = location.key.components(separatedBy: "-").first ?? location.key
            guard seen.insert(family == "opera" ? location.key : family).inserted else { continue }
            result.append(Browser(key: location.key, name: location.name, bundleIDs: location.bundleIDs))
        }
        cached = result
        cachedRoot = BrowserImport.testRoot
        return result
    }

    /// The browser the card names: the system default (if Kite can import it), else the first found.
    static func suggestedBrowser() -> Browser? {
        if let suggested, cachedRoot == BrowserImport.testRoot, cached != nil { return suggested }
        let pick = suggestion(among: installedBrowsers())
        suggested = .some(pick)
        suggestedIcon = nil
        return pick
    }

    /// `suggestedBrowser` and its icon, looked up off the main thread: asking Launch Services for
    /// the default browser, reading its bundle and its icon was most of a first ⌘T.
    private static func prepareSuggestion(_ done: @escaping @MainActor () -> Void) {
        if suggested != nil, cachedRoot == BrowserImport.testRoot, cached != nil { done(); return }
        guard !suggesting else { return }
        suggesting = true
        let browsers = installedBrowsers(), root = cachedRoot
        DispatchQueue.global(qos: .userInitiated).async {
            let pick = suggestion(among: browsers)
            let icon = UncheckedBox(pick.flatMap(appIcon))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    suggesting = false
                    if suggested == nil, cachedRoot == root, cached != nil {
                        suggested = .some(pick)
                        suggestedIcon = icon.value
                    }
                    done()
                }
            }
        }
    }

    nonisolated private static func suggestion(among browsers: [Browser]) -> Browser? {
        let defaultID = URL(string: "https://example.com").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
        return browsers.first { defaultID.map($0.bundleIDs.contains) ?? false }
            ?? browsers.first { $0.key != "safari" } ?? browsers.first
    }

    nonisolated fileprivate static func appIcon(of browser: Browser) -> NSImage? {
        browser.bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    static var isDismissed: Bool { UserDefaults.standard.bool(forKey: dismissedKey) }
    static var hasImported: Bool { UserDefaults.standard.bool(forKey: importedKey) }

    /// The card is offered until something was imported or it was dismissed.
    static var wantsCard: Bool { !isDismissed && !hasImported && suggestedBrowser() != nil }

    static func markImported() {
        guard !hasImported else { return }
        UserDefaults.standard.set(true, forKey: importedKey)
        changed()
    }

    static func dismiss() {
        UserDefaults.standard.set(true, forKey: dismissedKey)
        changed()
    }

    private static func changed() {
        NotificationCenter.default.post(name: .importPromptDidChange, object: nil)
    }

    #if DEBUG
    /// Self-tests: forget the flags and the detection cache.
    static func reset() {
        UserDefaults.standard.removeObject(forKey: dismissedKey)
        UserDefaults.standard.removeObject(forKey: importedKey)
        cached = nil
        suggested = nil
        suggestedIcon = nil
    }
    #endif

    // MARK: New-tab card

    /// The card, or nil when none is wanted (private windows, already imported or dismissed).
    static func card(private isPrivate: Bool) -> ImportPromptCard? {
        guard !isPrivate, wantsCard, let browser = suggestedBrowser() else { return nil }
        return ImportPromptCard(browser: browser, icon: suggestedIcon)
    }

    /// Brave's dashboard: the card floats at its bottom right, 400 pt wide, narrower in a
    /// small window (24 pt from either edge).
    static func attach(to page: NSView, isPrivate: Bool) {
        let existing = page.subviews.compactMap { $0 as? ImportPromptCard }.first
        guard existing == nil, !isPrivate, !isDismissed, !hasImported else { return }
        // Which browser the card names isn't known yet: the page shows at once, the card follows.
        if suggested == nil {
            prepareSuggestion { [weak page] in
                guard let page, page.window != nil, suggested != nil else { return }
                attach(to: page, isPrivate: isPrivate)
            }
            return
        }
        guard let card = card(private: isPrivate) else { return }
        card.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(card)
        let width = card.widthAnchor.constraint(equalToConstant: 400)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            card.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -24),
            card.bottomAnchor.constraint(equalTo: page.bottomAnchor, constant: -24),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: page.leadingAnchor, constant: 24),
            card.heightAnchor.constraint(equalToConstant: ImportPromptCard.height),
            width,
        ])
    }

    // MARK: Menu and command bar

    /// File ▸ Import From ▸ All Browsers… / <each browser>… / Bookmarks HTML File… / Passwords CSV File…
    static func fileMenuItem(allBrowsers: NSMenuItem) -> NSMenuItem {
        let menu = LazyMenu(title: "Import From") { menu in
            allBrowsers.title = "All Browsers…"
            menu.addItem(allBrowsers)
            let browsers = installedBrowsers()
            if !browsers.isEmpty { menu.addItem(.separator()) }
            for browser in browsers {
                menu.addItem(ClosureMenuItem(browser.name + "…") { Onboarding.showImport(browser: browser.key) })
            }
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Bookmarks HTML File…") { ImportAssistant.importBookmarksFile(for: nil) })
            menu.addItem(ClosureMenuItem("Passwords CSV File…") { ImportAssistant.importPasswordsFile(for: nil) })
        }
        let item = NSMenuItem(title: "Import From", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// Command bar entries: "Import Browser Data…", "Import from <browser>…", "Welcome to Kite…".
    static func commands() -> [(title: String, action: @MainActor () -> Void)] {
        var list: [(String, @MainActor () -> Void)] = [("Import Browser Data…", { Onboarding.showImport() })]
        for browser in installedBrowsers() {
            list.append(("Import from \(browser.name)…", { Onboarding.showImport(browser: browser.key) }))
        }
        list.append(("Welcome to Kite…", { Onboarding.show() }))
        return list
    }
}

/// "Bring your passwords, accounts and bookmarks from Brave — Import  ✕".
/// Glass on Brave's wallpaper.
@MainActor
final class ImportPromptCard: NSView {
    static let height: CGFloat = 64

    let browser: ImportPrompt.Browser
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "Passwords, accounts and bookmarks, in one click.")
    private let importButton = NSButton(title: "Import…", target: nil, action: nil)
    private let close = NSButton()

    init(browser: ImportPrompt.Browser, icon appIcon: NSImage? = nil) {
        self.browser = browser
        super.init(frame: NSRect(x: 0, y: 0, width: 372, height: Self.height))
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        appearance = NSAppearance(named: .darkAqua)

        icon.image = appIcon ?? ImportPrompt.appIcon(of: browser)
            ?? NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
        icon.imageScaling = .scaleProportionallyUpOrDown
        title.stringValue = "Bring your stuff from \(browser.name)"
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11.5)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        importButton.bezelStyle = .push
        importButton.controlSize = .small
        importButton.keyEquivalent = ""
        importButton.target = self
        importButton.action = #selector(importNow)
        importButton.setAccessibilityLabel("Import from \(browser.name)")
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        close.contentTintColor = .tertiaryLabelColor
        close.target = self
        close.action = #selector(dismiss)
        close.toolTip = "Don’t show again"
        [icon, title, subtitle, importButton, close].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Import from \(browser.name)")
        // Selector-based: removed automatically when the card goes away.
        NotificationCenter.default.addObserver(self, selector: #selector(promptChanged), name: .importPromptDidChange, object: nil)
    }

    @objc private func promptChanged() {
        if !ImportPrompt.wantsCard { removeFromSuperview() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 1
    }

    override func layout() {
        super.layout()
        // Too narrow to read: hide rather than squeeze (Brave's stats need the room).
        isHidden = bounds.width < 260
        let h = bounds.height, w = bounds.width
        icon.frame = NSRect(x: 14, y: (h - 32) / 2, width: 32, height: 32)
        let buttonWidth = max(64, ceil(importButton.fittingSize.width))
        close.frame = NSRect(x: w - 26, y: 8, width: 16, height: 16)
        importButton.frame = NSRect(x: w - 34 - buttonWidth, y: (h - 24) / 2, width: buttonWidth, height: 24)
        let textWidth = max(40, importButton.frame.minX - 58 - 8)
        title.frame = NSRect(x: 56, y: h / 2 - 18, width: textWidth, height: 17)
        subtitle.frame = NSRect(x: 56, y: h / 2 + 1, width: textWidth, height: 16)
    }

    @objc private func importNow() { Onboarding.showImport(browser: browser.key) }

    @objc private func dismiss() {
        ImportPrompt.dismiss()
        removeFromSuperview()
    }

    override func accessibilityPerformPress() -> Bool { importNow(); return true }
}
