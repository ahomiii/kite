import AppKit
import WebKit

/// Fills saved addresses and payment cards into forms, and offers to save new ones
/// (docs/autofill.md). Nothing is ever filled without the user picking it from the dropdown
/// under a field; a card number also needs Touch ID.
@MainActor
final class AutofillManager: NSObject, WKScriptMessageHandlerWithReply, PageMessageReceiver {
    static let shared = AutofillManager()
    private static let handlerName = "kiteAutofill"
    private static let loader = WKUserScript(source: AutofillScript.loader, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: FeatureWorld.world)
    private lazy var source = AutofillScript.source(test: PasswordManager.shared.testMode && PasswordStore.shared.isMemory)

    func install(on controller: WKUserContentController) {
        controller.addUserScript(Self.loader)
        controller.addScriptMessageHandler(self, contentWorld: FeatureWorld.world, name: Self.handlerName)
    }

    // MARK: Messages

    @MainActor private struct Frame {
        let webView: WKWebView
        let info: PageFrame
        let isMainFrame: Bool
        let origin: SiteOrigin
        /// Chromium: the frame's document address (for placing the dropdown under a field in a frame).
        let documentURL: URL?
        var isPrivate: Bool { PasswordManager.locate(webView)?.1.isPrivate ?? true }
        /// The page itself, or a frame of the same site as the page.
        var isPage: Bool { isMainFrame || PasswordManager.isFillable(subframe: origin, in: webView) }
        /// Encrypted, frame and page, and no certificate warning was skipped for either.
        var isSafe: Bool {
            guard let page = PasswordManager.shared.document(of: webView)?.origin else { return false }
            return [origin, page].allSatisfy { $0.isSecure && !CertificateExceptions.isBypassed(host: $0.host, isPrivate: isPrivate) }
        }
        /// An agent's tab, or a page nobody sees yet: nothing is offered, filled or saved.
        var isUsers: Bool { !AgentHooks.isDriving(webView) && !Preloader.isHidden(webView) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.world == FeatureWorld.world else { replyHandler(nil, nil); return }
        handle(PageMessage(message), reply: replyHandler)
    }

    /// A Chromium tab's message (only Kite's isolated world's reach this handler there).
    func receive(_ message: PageMessage) async throws -> Any? {
        try await PageMessage.awaitReply { handle(message, reply: $0) }
    }

    private func handle(_ message: PageMessage, reply replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        // Typing seen in any frame, also one without an origin (an editor in an about:blank frame).
        if let webView = message.webView, (message.body as? [String: Any])?["t"] as? String == "edit" {
            Features.pageEdited(webView)
            replyHandler(nil, nil)
            return
        }
        guard let webView = message.webView, let body = message.body as? [String: Any],
              let origin = SiteOrigin(message.origin) else { replyHandler(nil, nil); return }
        let frame = Frame(webView: webView, info: message.frame, isMainFrame: message.isMainFrame, origin: origin,
                          documentURL: message.documentURL)
        switch body["t"] as? String {
        case "load":
            if AutofillSettings.keys.contains(where: AutofillSettings.value) {
                if case .webkit(let info) = frame.info {
                    webView.evaluateJavaScript(source, in: info, in: FeatureWorld.world) { _ in }
                } else {
                    let source = source
                    Task { @MainActor in _ = try? await webView.kiteCallAsync(source, frame: frame.info, world: PageWorld(FeatureWorld.world)) }
                }
            }
            replyHandler(nil, nil)
        case "focus":
            guard let r = body["r"] as? [Double], r.count == 4 else { replyHandler(false, nil); return }
            let rect = NSRect(x: r[0], y: r[1], width: r[2], height: r[3])
            guard body["inFrame"] as? Bool == true else { replyHandler(suggest(frame, body, at: rect), nil); return }
            Task { @MainActor in
                let origin: CGPoint?
                switch frame.info {
                case .webkit(let info): origin = await AgentFrames.toMain(rect.origin, from: info, in: webView)
                case .chromium:
                    origin = await (webView as? ChromiumWebView)?.frameOriginInPage(documentURL: frame.documentURL)
                        .map { CGPoint(x: $0.x + rect.origin.x, y: $0.y + rect.origin.y) }
                }
                replyHandler(origin.map { self.suggest(frame, body, at: NSRect(origin: $0, size: rect.size)) } ?? false, nil)
            }
        case "key": replyHandler(PasswordUI.dropdownKey(body["k"] as? String ?? ""), nil)
        case "hide": PasswordUI.hideDropdown(); replyHandler(nil, nil)
        case "submit": submitted(frame, body); replyHandler(nil, nil)
        default: replyHandler(nil, nil)
        }
    }

    // MARK: Filling

    private func suggest(_ frame: Frame, _ body: [String: Any], at rect: NSRect) -> Bool {
        guard frame.isUsers else { return false }
        let card = body["card"] as? Bool == true
        let items: [PasswordUI.Suggestion]
        if card {
            // Another site's frame (an ad) only for a card number field, never for name and expiry alone.
            guard AutofillSettings.value("cards"), frame.isSafe, frame.isPage || body["number"] as? Bool == true else { return false }
            items = AutofillStore.shared.cards.prefix(6).map { .card($0, site: frame.isPage ? nil : frame.origin.display) }
        } else {
            guard AutofillSettings.value("addresses"), frame.isPage else { return false }
            items = AutofillStore.shared.addresses.prefix(6).map { .address($0) }
        }
        guard !items.isEmpty else { return false }
        let needsNumber = body["number"] as? Bool == true
        return PasswordUI.showDropdown(items, fieldRect: rect, in: frame.webView, frame: frame.info,
                                       manage: card ? "Manage cards…" : "Manage addresses…") { [weak self] choice in
            switch choice {
            case .address(let address): self?.fill(frame, card: false, address.fields)
            case .card(let card, _): self?.fill(frame, card, withNumber: needsNumber)
            case .manage: Settings.open(section: "autofill")
            default: break
            }
        }
    }

    private func fill(_ frame: Frame, _ card: SavedCard, withNumber: Bool) {
        var values: [String: Any] = ["name": card.name, "month": card.month, "year": card.year]
        // The expiry and name alone (a provider's separate fields) aren't secret on the page's own
        // site; in another site's frame every card field asks.
        guard withNumber || !frame.isPage else { fill(frame, card: true, values); return }
        let view = frame.webView, document = PasswordManager.shared.document(of: view)?.id
        let eligible = { frame.isUsers && frame.isSafe && PasswordManager.shared.document(of: view)?.id == document && PasswordManager.isInFront(view) }
        AgentHooks.unlessScripted(view) {
            guard eligible() else { return }
            PasswordManager.shared.authenticateLogin("fill your \(card.network) card ending in \(card.last4) on \(frame.origin.display)") { ok, context in
                guard ok, eligible() else { return }
                guard withNumber else { self.fill(frame, card: true, values); return }
                AutofillStore.shared.number(of: card, context: context) { number in
                    guard eligible() else { return }
                    guard let number else { Self.explainUnreadable(card, in: view); return }
                    AgentHooks.unlessScripted(view) {
                        guard eligible() else { return }
                        AgentHooks.markSecret(view)
                        values["number"] = number
                        self.fill(frame, card: true, values)
                    }
                }
            }
        }
    }

    private static func explainUnreadable(_ card: SavedCard, in view: WKWebView) {
        guard !AppDelegate.isBackground, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Kite couldn’t read this card’s number"
        alert.informativeText = "Type it here, and enter it again for \(card.title) in Settings ▸ Passwords & autofill."
        alert.beginSheetModal(for: window)
    }

    private func fill(_ frame: Frame, card: Bool, _ values: [String: Any]) {
        // The script checks location.origin again, and fills only fields the user can see.
        let view = frame.webView, target = frame.info, origin = frame.origin.string
        Task { @MainActor in
            _ = try? await view.kiteCallAsync("return window.__kiteAf ? window.__kiteAf.fill(o, c, v) : false",
                                              arguments: ["o": origin, "c": card, "v": values],
                                              frame: target, world: PageWorld(FeatureWorld.world))
        }
    }

    // MARK: Offering to save

    private final class Pending {
        var address: SavedAddress?
        var card = SavedCard()
        var number = ""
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
        if AutofillSettings.value("addresses"), frame.isPage, let a = body["a"] as? [String: String] {
            var fields = a
            if fields["street"] == nil { fields["street"] = [a["line1"], a["line2"]].compactMap { $0 }.joined(separator: "\n") }
            var address = SavedAddress(fields: fields)
            address.country = AutofillStore.countryCode(address.country)
            if address.country.isEmpty { address.country = Locale.current.region?.identifier ?? "" }
            if address.name.isEmpty, let name = a["name"] { address.setName(name) }
            if address.isComplete { entry.address = address }
        }
        // A provider may split the card over several frames: what each one had adds up.
        if AutofillSettings.value("cards"), let c = body["c"] as? [String: String] {
            let number = SavedCard.digits(c["ccnumber"] ?? "")
            if SavedCard.isValid(number) {
                entry.number = number
                entry.card.last4 = String(number.suffix(4))
                entry.card.network = SavedCard.network(of: number)
            }
            if let name = c["ccname"] { entry.card.name = name }
            let parts = (c["ccexp"] ?? "\(c["ccmonth"] ?? "")/\(c["ccyear"] ?? "")").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if parts.count >= 2 { Self.setExpiry(&entry.card, parts[0], parts[1]) }
        }
        guard entry.address != nil || !entry.number.isEmpty || entry.card.month > 0 else { return }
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

    /// Month and year in either order ("04/29", "2029-04").
    static func setExpiry(_ card: inout SavedCard, _ a: Int, _ b: Int) {
        let (month, year) = a > 12 ? (b, a) : (a, b)
        guard (1...12).contains(month), year > 0 else { return }
        card.month = month
        card.year = year < 100 ? 2000 + year : year
    }

    private func offer(in webView: WKWebView) {
        guard let entry = pending.object(forKey: webView), PasswordUI.prompt == nil,   // a password comes first
              let (controller, tab) = PasswordManager.locate(webView), tab === controller.model.selectedTab else { return }
        let store = AutofillStore.shared
        func show(_ title: String, _ lines: [String], key: String, save: @escaping @MainActor () -> Void) {
            guard !declined.contains(key) else { offer(in: webView); return }
            let bubble = AutofillPrompt(title: title, lines: lines, controller: controller, webView: webView)
            bubble.onSave = save
            bubble.onDecline = { [weak self] in self?.declined.insert(key) }
            bubble.onClose = { [weak self, weak webView] in webView.map { self?.offer(in: $0) } }
            PasswordUI.show(bubble)
        }
        if !entry.number.isEmpty {
            let card = entry.card
            let number = entry.number
            entry.number = ""
            let same = store.cards.first { $0.last4 == card.last4 && $0.network == card.network }
            if let same, card.month == 0 || (same.month, same.year) == (card.month, card.year) { offer(in: webView); return }
            // The network and last four digits do not uniquely identify a card.
            // Replacements are explicit edits in Settings.
            show("Save card?", [card.title, card.expiry.isEmpty ? "" : "Expires \(card.expiry)", "The security code isn’t saved."],
                 key: "\(card.title) \(card.expiry)") { store.save(card, number: number) { _ in } }
        } else if let address = entry.address {
            entry.address = nil
            if store.addresses.contains(where: { $0.isSamePlace(as: address) }) { offer(in: webView); return }
            show("Save address?", [address.name, address.summary, address.phone], key: address.name + address.summary) { store.save(address) }
        } else {
            pending.removeObject(forKey: webView)
        }
    }

    func webViewDidClose(_ webView: WKWebView) { pending.removeObject(forKey: webView) }
}

/// "Save card?" / "Save address?".
@MainActor
final class AutofillPrompt: PasswordBubble {
    var onSave: (@MainActor () -> Void)?
    var onDecline: (@MainActor () -> Void)?
    var onClose: (@MainActor () -> Void)?

    init(title: String, lines: [String], controller: BrowserWindowController, webView: WKWebView) {
        super.init(controller: controller, webView: webView)
        let root = makeRoot(title)
        var y: CGFloat = 50
        for line in lines where !line.isEmpty { y = addText(line, to: root, at: y) }
        finish(root, buttons: [PasswordButton("No thanks", primary: false, target: self, action: #selector(decline)),
                               PasswordButton("Save", primary: true, target: self, action: #selector(save))], at: y + 12)
    }

    @objc func save() { onSave?(); close() }
    @objc func decline() { onDecline?(); close() }

    override func close() {
        guard !closed else { return }
        super.close()
        onClose?()
    }
}

/// `autofill.*` commands of Settings ▸ Passwords & autofill (InternalPages: never from an agent's tab).
/// Card numbers go in, and never come back out.
@MainActor
enum AutofillPage {
    static func handle(_ cmd: String, _ args: [String: Any], reply: @escaping @MainActor (Any?, String?) -> Void) {
        let store = AutofillStore.shared
        let id = (args["id"] as? String).flatMap(UUID.init(uuidString:))
        switch cmd {
        case "autofill.list":
            let english = Locale(identifier: "en")
            reply(["addresses": store.addresses.map { $0.fields.merging(["id": $0.id.uuidString, "summary": $0.summary]) { $1 } },
                   "cards": store.cards.map { ["id": $0.id.uuidString, "title": $0.title, "name": $0.name, "expiry": $0.expiry, "month": $0.month, "year": $0.year] as [String: Any] },
                   "settings": Dictionary(uniqueKeysWithValues: AutofillSettings.keys.map { ($0, AutofillSettings.value($0)) }),
                   "country": Locale.current.region?.identifier ?? "",
                   "countries": AutofillStore.codes.compactMap { code in english.localizedString(forRegionCode: code).map { [code, $0] } }
                       .sorted { $0[1].localizedCompare($1[1]) == .orderedAscending }] as [String: Any], nil)
        case "autofill.saveAddress":
            let address = SavedAddress(id: id ?? UUID(), fields: args)
            guard !address.name.isEmpty, !address.street.isEmpty else { reply(nil, "incomplete"); return }
            let saved = store.save(address)
            reply(saved ? true : nil, saved ? nil : "write")
        case "autofill.saveCard":
            let typed = SavedCard.digits(args["number"] as? String ?? "")
            var card = store.cards.first { $0.id == id } ?? SavedCard()
            guard typed.isEmpty ? !card.last4.isEmpty : SavedCard.isValid(typed) else { reply(nil, "number"); return }
            card.name = String((args["name"] as? String ?? "").prefix(200))
            AutofillManager.setExpiry(&card, args["month"] as? Int ?? 0, args["year"] as? Int ?? 0)
            store.save(card, number: typed.isEmpty ? nil : typed) { reply($0 ? true : nil, $0 ? nil : "keychain") }
        case "autofill.delete":
            if let id { store.deleteAddress(id); if store.cards.contains(where: { $0.id == id }) { store.deleteCard(id) } }
            reply(true, nil)
        case "autofill.set":
            AutofillSettings.set(args["key"] as? String ?? "", args["value"] as? Bool ?? false)
            reply(true, nil)
        default:
            reply(nil, "unknown command")
        }
    }
}
