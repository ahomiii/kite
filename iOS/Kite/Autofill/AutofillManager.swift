import UIKit
import WebKit

/// Where the Mac's AutofillStore (compiled unchanged) keeps `autofill.json`. On iOS the
/// store reads it on first use only, never at launch. Its own folder, kept out of backups
/// (addresses, and the names, last four digits and expiry of cards, stay on this device;
/// the folder's flag survives the store's atomic writes, a file's would not). An earlier
/// version's file in BrowserData moves there.
enum AppPaths {
    static let support: URL = {
        let manager = FileManager.default
        var folder = BrowserData.directory.appendingPathComponent("Autofill", isDirectory: true)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        let old = BrowserData.directory.appendingPathComponent("autofill.json"), new = folder.appendingPathComponent("autofill.json")
        if manager.fileExists(atPath: old.path), !manager.fileExists(atPath: new.path) { try? manager.moveItem(at: old, to: new) }
        return folder
    }()
}

/// Fills saved addresses and payment cards into forms, and offers to save new ones, with
/// the Mac's rules (docs/autofill.md, docs/ios-data.md). The Mac's store and page script
/// run unchanged; iOS shows the suggestions in the AutoFill bar above the keyboard
/// (PasswordUI) instead of a dropdown under the field, and asks for Face ID / Touch ID /
/// the passcode before a card number is filled.
@MainActor
final class AutofillManager: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = AutofillManager()
    private static let handlerName = "kiteAutofill"
    private lazy var loader = WKUserScript(source: AutofillScript.loader, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: PasswordManager.world)
    private lazy var source = Self.source

    /// The Mac's script without its close on scroll and resize: on iOS the keyboard does both,
    /// and the bar above it must stay.
    static var source: String {
        AutofillScript.source(test: false).replacingOccurrences(of: """
              addEventListener('scroll', close, { capture: true, passive: true });
              addEventListener('resize', close, { capture: true, passive: true });

            """, with: "")
    }

    static func install() {
        PageScripts.register { controller, _ in shared.install(on: controller) }
        // Settings ▸ AutoFill (PasswordManager): the lists after Passwords, the switches after its.
        SettingsRegistry.register(order: SettingsRegistry.Order.autofill + 5) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .link(title: "Addresses", symbol: "house.fill", detail: { count(AutofillStore.shared.addresses.count) },
                      open: { AddressesViewController() }),
                .link(title: "Payment Cards", symbol: "creditcard.fill", detail: { count(AutofillStore.shared.cards.count) },
                      open: { CardsViewController() }),
            ], joinsPrevious: true)
        }
        SettingsRegistry.register(order: SettingsRegistry.Order.autofill + 15) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .toggle(title: "Save and Fill Addresses", symbol: "person.text.rectangle",
                        get: { AutofillSettings.value("addresses") }, set: { AutofillSettings.set("addresses", $0) }),
                .toggle(title: "Save and Fill Payment Cards", symbol: "creditcard.and.123",
                        get: { AutofillSettings.value("cards") }, set: { AutofillSettings.set("cards", $0) }),
            ], joinsPrevious: true)
        }
        #if DEBUG
        AutofillUITestHooks.start()
        #endif
    }

    private static func count(_ n: Int) -> String? { n == 0 ? nil : "\(n)" }

    /// Every tab, private ones too: they fill, and never save.
    func install(on controller: WKUserContentController) {
        controller.addUserScript(loader)
        controller.addScriptMessageHandler(self, contentWorld: PasswordManager.world, name: Self.handlerName)
    }

    // MARK: Messages

    private struct Frame {
        let webView: WKWebView
        let info: WKFrameInfo
        let origin: SiteOrigin
        var isPrivate: Bool { !webView.configuration.websiteDataStore.isPersistent }
        /// The page itself, or a frame of the same site as the page.
        @MainActor var isPage: Bool { info.isMainFrame || PasswordManager.shared.isFillable(subframe: origin, in: webView) }
        /// Encrypted, frame and page, and no certificate warning was skipped for either.
        @MainActor var isSafe: Bool {
            guard let page = PasswordManager.shared.document(of: webView)?.origin else { return false }
            return [origin, page].allSatisfy { $0.isSecure && !CertificateExceptions.isBypassed(host: $0.host, isPrivate: isPrivate) }
        }
        /// The tab on screen in the app in front (never a preloaded page nobody sees).
        @MainActor var isUsers: Bool { PasswordManager.shared.isOnScreen(webView) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        // The loader saw the user type into this document (once per document, trusted input only,
        // any frame, also one without an origin): the tab is protected from sleeping until its next
        // navigation (TabLifecycle.protection), as on the Mac.
        if message.world == PasswordManager.world, let webView = message.webView,
           (message.body as? [String: Any])?["t"] as? String == "edit" {
            Self.pageEdited(webView)
            replyHandler(nil, nil)
            return
        }
        guard message.world == PasswordManager.world, let webView = message.webView, PasswordManager.fills(pageAt: webView.url),
              let body = message.body as? [String: Any],
              let origin = SiteOrigin(message.frameInfo.securityOrigin) else { replyHandler(nil, nil); return }
        let frame = Frame(webView: webView, info: message.frameInfo, origin: origin)
        switch body["t"] as? String {
        case "load":
            if AutofillSettings.keys.contains(where: AutofillSettings.value) {
                webView.evaluateJavaScript(source, in: frame.info, in: PasswordManager.world) { _ in }
            }
            replyHandler(nil, nil)
        case "focus": replyHandler(suggest(frame, body), nil)
        case "hide": PasswordUI.hideBar(for: webView, autofill: true); replyHandler(nil, nil)
        case "submit": submitted(frame, body); replyHandler(nil, nil)
        default: replyHandler(nil, nil)   // "key": arrow keys move through a dropdown, and there is none
        }
    }

    /// The user typed into `webView`'s page: its tab (if it still shows that page) is protected.
    static func pageEdited(_ webView: WKWebView) {
        if let tab = (webView as? KiteWebView)?.tab, tab.webView === webView { tab.hadUserEdits = true }
    }

    // MARK: Filling

    private func suggest(_ frame: Frame, _ body: [String: Any]) -> Bool {
        guard frame.isUsers else { return false }
        let card = body["card"] as? Bool == true
        let items: [PasswordUI.Suggestion]
        if card {
            // A frame of another site (an ad, a provider's field) only for a card number field:
            // an ad must not collect the name and expiry by asking for them alone.
            guard AutofillSettings.value("cards"), frame.isSafe,
                  Self.offersCards(inPage: frame.isPage, numberField: body["number"] as? Bool == true) else { return false }
            let site = frame.isPage ? nil : frame.origin.display
            items = AutofillStore.shared.cards.prefix(6).map { .card($0, site: site) }
        } else {
            // Never an address for a frame of another site.
            guard AutofillSettings.value("addresses"), frame.isPage else { return false }
            items = AutofillStore.shared.addresses.prefix(6).map { .address($0) }
        }
        guard !items.isEmpty else { return false }
        let needsNumber = body["number"] as? Bool == true
        let manage: (String, (BrowserViewController) -> Void) = card
            ? ("Payment Cards", { Self.present(CardsViewController(), in: $0) })
            : ("Addresses", { Self.present(AddressesViewController(), in: $0) })
        PasswordUI.showBar(items, for: frame.webView, site: frame.origin.display, manage: manage) { [weak self] choice in
            switch choice {
            case .address(let address): self?.fill(frame, card: false, address.fields)
            case .card(let card, _): self?.fill(frame, card, withNumber: needsNumber)
            default: break
            }
        }
        return true
    }

    /// Cards are offered in the page (or a frame of its site), and in a frame of another site
    /// only for a card number field.
    static func offersCards(inPage: Bool, numberField: Bool) -> Bool { inPage || numberField }

    /// A card fill asks for Face ID / the passcode when it holds the number, and always in a
    /// frame of another site.
    static func cardFillAsks(inPage: Bool, withNumber: Bool) -> Bool { withNumber || !inPage }

    static func present(_ list: UIViewController, in browser: BrowserViewController) {
        let navigation = UINavigationController(rootViewController: list)
        navigation.view.tintColor = Design.accent
        list.navigationItem.rightBarButtonItems = (list.navigationItem.rightBarButtonItems ?? []) + [
            UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak navigation] _ in navigation?.dismiss(animated: true) })]
        browser.presentOnTop(navigation)
    }

    private func fill(_ frame: Frame, _ card: SavedCard, withNumber: Bool) {
        var values: [String: Any] = ["name": card.name, "month": card.month, "year": card.year]
        // On the page's own site the expiry and name alone (a provider's separate fields) aren't
        // secret; in another site's frame every card field asks.
        guard Self.cardFillAsks(inPage: frame.isPage, withNumber: withNumber) else { fill(frame, card: true, values); return }
        let view = frame.webView, document = PasswordManager.shared.document(of: view)?.id
        let eligible = { frame.isUsers && frame.isSafe && PasswordManager.shared.document(of: view)?.id === document }
        guard eligible() else { return }
        let site = frame.isPage ? "" : " on \(frame.origin.display)"
        // Every card asks, whatever was unlocked a moment ago.
        PasswordAuth.authenticate("Fill your \(card.network) card ending in \(card.last4)\(site)", force: true) { ok in
            guard ok, eligible() else { return }
            guard withNumber else { self.fill(frame, card: true, values); return }
            AutofillStore.shared.number(of: card, context: nil) { number in
                guard eligible() else { return }
                guard let number else { Self.explainUnreadable(card, in: view); return }
                values["number"] = number
                self.fill(frame, card: true, values)
            }
        }
    }

    private static func explainUnreadable(_ card: SavedCard, in view: WKWebView) {
        guard let tab = (view as? KiteWebView)?.tab, let store = tab.store, let browser = BrowserViewController.forStore(store) else { return }
        let alert = UIAlertController(title: "Kite Couldn’t Read This Card’s Number",
                                      message: "Type it on the page, and enter it again for \(card.title) in Settings.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        browser.presentOnTop(alert)
    }

    private func fill(_ frame: Frame, card: Bool, _ values: [String: Any]) {
        // The script checks location.origin again, and fills only fields the user can see.
        frame.webView.callAsyncJavaScript("return window.__kiteAf ? window.__kiteAf.fill(o, c, v) : false",
                                          arguments: ["o": frame.origin.string, "c": card, "v": values],
                                          in: frame.info, in: PasswordManager.world) { _ in }
    }

    // MARK: Offering to save

    /// What a sent form holds that is worth saving. A provider may split the card over
    /// several frames: what each one had adds up.
    @MainActor struct Submission {
        var address: SavedAddress?
        var card = SavedCard()
        var number = ""

        var isEmpty: Bool { address == nil && number.isEmpty && card.month == 0 }

        mutating func add(_ body: [String: Any], addresses: Bool, cards: Bool) {
            if addresses, let a = body["a"] as? [String: String] {
                var fields = a
                if fields["street"] == nil { fields["street"] = [a["line1"], a["line2"]].compactMap { $0 }.joined(separator: "\n") }
                var address = SavedAddress(fields: fields)
                address.country = AutofillStore.countryCode(address.country)
                if address.country.isEmpty { address.country = Locale.current.region?.identifier ?? "" }
                if address.name.isEmpty, let name = a["name"] { address.setName(name) }
                if address.isComplete { self.address = address }
            }
            if cards, let c = body["c"] as? [String: String] {
                let number = SavedCard.digits(c["ccnumber"] ?? "")
                if SavedCard.isValid(number) {
                    self.number = number
                    card.last4 = String(number.suffix(4))
                    card.network = SavedCard.network(of: number)
                }
                if let name = c["ccname"] { card.name = name }
                let parts = (c["ccexp"] ?? "\(c["ccmonth"] ?? "")/\(c["ccyear"] ?? "")").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                if parts.count >= 2 { AutofillManager.setExpiry(&card, parts[0], parts[1]) }
            }
        }
    }

    /// Month and year in either order ("04/29", "2029-04").
    static func setExpiry(_ card: inout SavedCard, _ a: Int, _ b: Int) {
        let (month, year) = a > 12 ? (b, a) : (a, b)
        guard (1...12).contains(month), year > 0 else { return }
        card.month = month
        card.year = year < 100 ? 2000 + year : year
    }

    @MainActor private final class Pending {
        var submission = Submission()
        var observation: NSKeyValueObservation?
        let started = Date()
    }
    /// What was typed into a form that was sent, until the page moves on (5 minutes at most).
    private let pending = NSMapTable<WKWebView, Pending>.weakToStrongObjects()
    /// Turned down since Kite started: not asked again.
    private var declined = Set<String>()

    private func submitted(_ frame: Frame, _ body: [String: Any]) {
        guard frame.isUsers, !frame.isPrivate, frame.isSafe else { return }
        let entry = pending.object(forKey: frame.webView).flatMap { Date().timeIntervalSince($0.started) < 300 ? $0 : nil } ?? Pending()
        entry.submission.add(body, addresses: AutofillSettings.value("addresses") && frame.isPage, cards: AutofillSettings.value("cards"))
        guard !entry.submission.isEmpty else { return }
        if entry.observation == nil {
            // The page moving on is the sign that the form was accepted.
            entry.observation = frame.webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { MainActor.assumeIsolated { self?.offer(in: webView) } }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self, weak view = frame.webView, weak entry] in
                MainActor.assumeIsolated {
                    guard let self, let view, let entry, self.pending.object(forKey: view) === entry else { return }
                    self.pending.removeObject(forKey: view)
                }
            }
        }
        pending.setObject(entry, forKey: frame.webView)
    }

    private func offer(in webView: WKWebView) {
        guard let entry = pending.object(forKey: webView), let tab = (webView as? KiteWebView)?.tab, let tabs = tab.store,
              tabs.selected === tab, let browser = BrowserViewController.forStore(tabs) else { return }
        guard !PasswordUI.isShowingSavePrompt else {   // a password comes first
            PasswordUI.afterSavePrompt { [weak self, weak webView] in webView.map { self?.offer(in: $0) } }
            return
        }
        let store = AutofillStore.shared
        func show(_ title: String, _ detail: String, symbol: String, save saveTitle: String, key: String, _ save: @escaping () -> Void) {
            guard !declined.contains(key) else { offer(in: webView); return }
            let banner = SaveBanner(symbol: symbol, title: title, detail: detail, actions: [
                .init("Not Now", .gray) { [weak self] in self?.declined.insert(key) },
                .init(saveTitle, .filled, run: save),
            ])
            banner.accessibilityIdentifier = "saveAutofillBanner"
            banner.onDismiss = { [weak self, weak webView] in webView.map { self?.offer(in: $0) } }
            PasswordUI.show(banner, in: browser)
        }
        let submission = entry.submission
        if !submission.number.isEmpty {
            var card = submission.card
            let number = submission.number
            entry.submission.number = ""
            let same = store.cards.first { $0.last4 == card.last4 && $0.network == card.network }
            if let same, card.month == 0 || (same.month, same.year) == (card.month, card.year) { offer(in: webView); return }
            if let same { card.id = same.id; if card.name.isEmpty { card.name = same.name } }
            let detail = [card.title, card.expiry.isEmpty ? "" : "Expires \(card.expiry)"].filter { !$0.isEmpty }.joined(separator: " · ")
            show(same == nil ? "Save Card?" : "Update Card?", detail, symbol: "creditcard.fill", save: same == nil ? "Save" : "Update",
                 key: "\(card.title) \(card.expiry)") { store.save(card, number: number) { _ in } }
        } else if let address = submission.address {
            entry.submission.address = nil
            if store.addresses.contains(where: { $0.isSamePlace(as: address) }) { offer(in: webView); return }
            show("Save Address?", [address.name, address.summary].filter { !$0.isEmpty }.joined(separator: "\n"), symbol: "house.fill",
                 save: "Save", key: address.name + address.summary) { store.save(address) }
        } else {
            pending.removeObject(forKey: webView)
        }
    }
}
