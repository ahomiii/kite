import AppKit
import WebKit

/// Page-info bubble from the omnibox's site-info button (Brave 1.100, 320 wide):
/// host title, then "Connection is secure", "Cookies and site data" (sub-page
/// that deletes the site's data) and "Site settings" (opens kite://settings).
@MainActor
final class SiteInfoPanel {
    static let shared = SiteInfoPanel()

    enum Page { case main, connection, cookies }

    private lazy var window = BubbleWindow(radius: 12)
    private weak var tab: Tab?
    private weak var controller: BrowserWindowController?
    private let width: CGFloat = 320
    private let root = SurfaceView(fill: nil)
    private var cookieStatus: String?
    private var page: Page = .main
    private var observation: ModelObservation?

    func show(for tab: Tab, controller: BrowserWindowController, anchor: NSView) {
        if window.isShown, self.tab === tab { window.dismiss(); return }
        if window.isShown { window.dismiss() }
        self.tab = tab
        self.controller = controller
        cookieStatus = nil
        build(.main)
        // The connection state follows the page (`.security` after commit, mixed content later).
        observation?.cancel()
        observation = ModelObservation(controller.model) { [weak self] event in
            guard let self, self.window.isShown, case .tab(let changed, let field) = event, changed === self.tab,
                  field == .security || field == .url, self.page != .cookies else { return }
            self.build(self.page)
        }
        window.onClose = { [weak self] in
            self?.observation?.cancel()
            self?.observation = nil
            self?.tab = nil
        }
        window.show(root, below: anchor, alignment: .leading,
                    appearance: controller.model.isPrivate ? NSAppearance(named: .darkAqua) : nil)
    }

    // MARK: Security

    private enum Security { case secure, mixed, insecure, internalPage, file, unknown }

    /// From the page on screen: https alone isn't "secure" — it also needs the
    /// server's trust and nothing loaded over plain http (else "not fully secure").
    private var security: Security {
        switch tab?.security ?? .none {
        case .secure: return .secure
        case .mixedContent: return .mixed
        case .internalPage: return .internalPage
        case .file: return .file
        case .insecure: return .insecure
        case .none: return tab?.displayURL?.scheme?.lowercased() == "https" ? .unknown : .insecure
        }
    }

    private var host: String {
        guard let url = tab?.displayURL else { return "" }
        if url.scheme == InternalPages.scheme { return "\(InternalPages.scheme)://\(url.host ?? "")" }
        let parts = URLDisplay.parts(url)
        return parts.hostLength > 0 ? (parts.text as NSString).substring(to: parts.hostLength) : displayHost(url)
    }

    /// `host` for a one-line label of `width` at `font`: elided from the left so the
    /// registrable domain stays visible.
    private func host(fitting width: CGFloat, font: NSFont) -> String {
        guard tab?.displayURL?.scheme != InternalPages.scheme else { return host }
        return URLDisplay.elideHost(host, font: font, width: width)
    }

    // MARK: Pages

    func build(_ page: Page) {
        self.page = page
        root.subviews.forEach { $0.removeFromSuperview() }
        let w = width
        var y: CGFloat
        switch page {
        case .main:
            root.place(makeLabel(host(fitting: w - 76 - 4, font: .systemFont(ofSize: 16, weight: .semibold)), size: 16, weight: .semibold),
                       x: 20, midY: 33.5, size: NSSize(width: w - 76, height: 21))
            addClose(midY: 33.5)
            y = 55.5
            let (connTitle, connIcon): (String, BraveIcons.Name) = {
                switch security {
                case .secure: return ("Connection is secure", .lock)
                case .mixed: return ("Connection is not fully secure", .warningOutline)
                case .unknown: return ("Connection not checked yet", .infoOutline)
                case .insecure: return ("Connection is not secure", .warningOutline)
                case .internalPage: return ("You're viewing a secure \(AppInfo.name) page", .lock)
                case .file: return ("You're viewing a local file", .file)
                }
            }()
            let insecure = security == .insecure || security == .mixed
            y = addRow(y: y, icon: connIcon, title: connTitle, trailing: .caratRight,
                       titleColor: insecure ? PanelColors.warning : BraveTheme.textPrimary,
                       iconTint: insecure ? PanelColors.warning : BraveTheme.icon) { [weak self] in self?.build(.connection) }
            if security == .secure || security == .mixed || security == .insecure || security == .unknown {
                y = addRow(y: y, icon: .cookie, title: "Cookies and site data", trailing: .caratRight) { [weak self] in
                    self?.build(.cookies)
                }
            }
            // Per-site ad blocker switch (the blocker has no toolbar button).
            if SiteBlocking.isAvailable(for: tab), let site = SiteBlocking.site(of: tab) {
                let on = SiteBlocking.isOn(for: tab)
                y = addRow(y: y, icon: on ? .shieldDone : .shieldDisable, title: "Block ads and trackers",
                           subtitle: on ? "On for \(site)" : "Off for \(site)", trailing: nil, height: 52) { [weak self] in
                    guard let self, let tab = self.tab else { return }
                    SiteBlocking.toggle(for: tab)
                    self.build(.main)
                }
            }
            y = addRow(y: y, icon: .settings, title: "Site settings", trailing: .launch) { [weak self] in
                self?.openSettings()
            }
            y += 8.5
        case .connection, .cookies:
            let back = IconButton(icon: .arrowLeft, size: 28, iconSize: 18, label: "Back")
            back.onClick = { [weak self] in self?.build(.main) }
            root.place(back, x: 15, midY: 31.5, size: NSSize(width: 28, height: 28))
            let title: String
            if page == .cookies { title = "Cookies and site data" }
            else {
                switch security {
                case .secure: title = "Connection is secure"
                case .mixed: title = "Connection is not fully secure"
                case .unknown: title = "Connection not checked yet"
                case .insecure: title = "Connection is not secure"
                case .internalPage: title = "Secure \(AppInfo.name) page"
                case .file: title = "Local file"
                }
            }
            root.place(makeLabel(title, size: 16, weight: .semibold), x: 51.5, midY: 31.5,
                       size: NSSize(width: w - 51.5 - 52, height: 21))
            root.place(makeLabel(host(fitting: w - 51.5 - 20 - 4, font: .systemFont(ofSize: 13)), size: 13, color: BraveTheme.textSecondary), x: 51.5, midY: 52,
                       size: NSSize(width: w - 51.5 - 20, height: 17))
            addClose(midY: 31.5)
            let divider = SurfaceView(fill: PanelColors.divider)
            divider.frame = NSRect(x: 0, y: 77, width: w, height: 1)
            root.addSubview(divider)
            y = 78
            if page == .connection {
                let text: String
                switch security {
                case .secure: text = "Your information (for example, passwords or credit card numbers) is private when it is sent to this site."
                case .unknown: text = "The page hasn't loaded in this tab yet. Reload it to check its connection."
                case .mixed: text = "This site contains content that isn't secure (such as images or scripts loaded over http). Others may be able to see or change parts of this page."
                case .insecure: text = "You should not enter any sensitive information on this site (for example, passwords or credit cards), because it could be stolen by attackers."
                case .internalPage: text = "This page is part of \(AppInfo.name) and runs on your device."
                case .file: text = "This page is stored on your computer or a shared drive."
                }
                let body = PassiveLabel(wrappingLabelWithString: text)
                body.font = .systemFont(ofSize: 13)
                body.textColor = BraveTheme.textSecondary
                let size = body.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: w - 40, height: 400))
                body.frame = NSRect(x: 20, y: y + 16, width: w - 40, height: size.height)
                root.addSubview(body)
                y += 16 + size.height + 20
            } else {
                y = addRow(y: y + 8, icon: .database, title: "Delete cookies and site data",
                           subtitle: cookieStatus ?? "Signs you out of \(host)", trailing: .trash, height: 60) { [weak self] in
                    self?.deleteSiteData()
                }
                y += 8
            }
        }
        root.frame = NSRect(x: 0, y: 0, width: w, height: y)
        if window.isShown { window.setContentHeight(y) }
    }

    private func addClose(midY: CGFloat) {
        let close = IconButton(icon: .close, size: 28, iconSize: 18, label: "Close")
        close.onClick = { [weak self] in self?.window.dismiss() }
        root.place(close, x: width - 45, midY: midY, size: NSSize(width: 28, height: 28))
    }

    @discardableResult
    private func addRow(y: CGFloat, icon: BraveIcons.Name, title: String, subtitle: String? = nil, trailing: BraveIcons.Name?,
                        titleColor: NSColor? = nil, iconTint: NSColor? = nil,
                        height: CGFloat = 40, action: @escaping () -> Void) -> CGFloat {
        let row = HoverRow()
        row.frame = NSRect(x: 0, y: y, width: width, height: height)
        row.action = action
        row.setAccessibilityRole(.button)
        row.setAccessibilityLabel(title)
        let mid = height / 2
        let iconView = makeIcon(icon, size: 20, tint: iconTint)
        row.place(iconView, x: 19, midY: mid, size: NSSize(width: 20, height: 20))
        let label = makeLabel(title, size: 14, weight: .medium, color: titleColor)
        if let subtitle {
            row.place(label, x: 47.5, midY: mid - 9, size: NSSize(width: width - 47.5 - 52, height: 18))
            row.place(makeLabel(subtitle, size: 13, color: BraveTheme.textSecondary), x: 47.5, midY: mid + 10,
                      size: NSSize(width: width - 47.5 - 52, height: 17))
        } else {
            row.place(label, x: 47.5, midY: mid, size: NSSize(width: width - 47.5 - 52, height: 18))
        }
        if let trailing {
            row.place(makeIcon(trailing, size: 16), x: width - 41, midY: mid, size: NSSize(width: 20, height: 20))
        }
        root.addSubview(row)
        return y + height
    }

    // MARK: Actions

    private func openSettings() {
        window.dismiss()
        controller?.openSettings(section: "permissions")
    }

    /// Removes every data record (cookies, storage, caches) of the site's domain.
    private func deleteSiteData() {
        guard let tab, let host = tab.displayURL?.host?.lowercased() else { return }
        // The tab's own store: the profile's, or the private window's ephemeral one
        // (never the default store, which isn't this profile's or this window's).
        let store = tab.webView?.configuration.websiteDataStore
            ?? WebEngine.shared.dataStore(isPrivate: tab.isPrivate, group: tab.owner?.privateGroup ?? .user)
        // Memory caches live in the web processes; asking them stalls while a busy or
        // suspended page doesn't answer. Everything that persists is in the other types.
        let types = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([WKWebsiteDataTypeMemoryCache])
        func matches(_ domain: String) -> Bool {
            let name = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == name || host.hasSuffix("." + name) || name.hasSuffix("." + host)
        }
        cookieStatus = "Deleting…"
        if !tab.isPrivate {
            LoginSync.shared.willClearLocally(sites: [SiteOrigin.registrable(host)])   // stays on this Mac
        }
        build(.cookies)
        ChromiumData.clear(sites: [SiteOrigin.registrable(host)], isPrivate: tab.isPrivate)
        // Cookies first: the cookie store answers at once, while fetching data
        // records waits on every web process (can take long with busy pages).
        var deletedCookies = false
        store.httpCookieStore.getAllCookies { [weak self] cookies in
            let doomed = cookies.filter { matches($0.domain) }
            deletedCookies = !doomed.isEmpty
            let group = DispatchGroup()
            for cookie in doomed {
                group.enter()
                store.httpCookieStore.delete(cookie) { group.leave() }
            }
            group.notify(queue: .main) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Cookies are what sign you out; the rest of the site's storage keeps
                    // going in the background (WebKit can take a while to collect it).
                    self.cookieStatus = "Site data deleted"
                    if self.window.isShown { self.build(.cookies) }
                }
            }
        }
        store.fetchDataRecords(ofTypes: types) { [weak self] records in
            let matching = records.filter { matches($0.displayName) }
            store.removeData(ofTypes: types, for: matching) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.cookieStatus == "Deleting…" {
                        self.cookieStatus = matching.isEmpty && !deletedCookies ? "No site data stored" : "Site data deleted"
                        if self.window.isShown { self.build(.cookies) }
                    }
                    tab.reload()
                }
            }
        }
    }
}
