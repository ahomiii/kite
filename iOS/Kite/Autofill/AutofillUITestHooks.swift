#if DEBUG
import UIKit

/// Debug builds only, with `-KiteUITestData YES` (docs/ios-data.md, "UI-test hooks"): the
/// store is in memory (no file, no keychain) and gets two addresses and a card;
/// `-KiteOpenPanel addresses | cards | addressPrompt | cardPrompt` opens that screen.
@MainActor
enum AutofillUITestHooks {
    static func start() {
        guard BrowserData.isUITestRun else { return }
        DispatchQueue.main.async { seed() }
        guard let panel = UserDefaults.standard.string(forKey: "KiteOpenPanel"),
              ["addresses", "cards", "addressPrompt", "cardPrompt"].contains(panel) else { return }
        whenBrowserShows { open(panel, in: $0) }
    }

    private static func seed() {
        let store = AutofillStore.shared
        guard store.addresses.isEmpty, store.cards.isEmpty else { return }
        store.save(SavedAddress(fields: ["given": "Alex", "family": "Morgan", "street": "1 Infinite Loop", "city": "Cupertino",
                                         "region": "CA", "postal": "95014", "country": "US", "tel": "+1 408 555 0134", "email": "alex@example.com"]))
        store.save(SavedAddress(fields: ["given": "Anna", "family": "Kovács", "street": "Váci utca 1.", "city": "Budapest",
                                         "postal": "1052", "country": "HU", "tel": "+36 30 123 4567"]))
        var card = SavedCard()
        card.name = "Alex Morgan"
        AutofillManager.setExpiry(&card, 4, 2031)
        store.save(card, number: "4242424242424242") { _ in }
    }

    private static func whenBrowserShows(_ body: @escaping (BrowserViewController) -> Void, attempt: Int = 0) {
        if let browser = BrowserViewController.all.first, browser.view.window != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { body(browser) }
        } else if attempt < 50 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { whenBrowserShows(body, attempt: attempt + 1) }
        }
    }

    private static func open(_ panel: String, in browser: BrowserViewController) {
        switch panel {
        case "addresses": AutofillManager.present(AddressesViewController(), in: browser)
        case "cards": AutofillManager.present(CardsViewController(), in: browser)
        case "addressPrompt":
            let banner = SaveBanner(symbol: "house.fill", title: "Save Address?", detail: "Anna Kovács\nVáci utca 1., 1052 Budapest",
                                    actions: [.init("Not Now", .gray) {}, .init("Save", .filled) {}])
            banner.accessibilityIdentifier = "saveAutofillBanner"
            PasswordUI.show(banner, in: browser)
        default:
            let banner = SaveBanner(symbol: "creditcard.fill", title: "Save Card?", detail: "Visa •••• 4242 · Expires 04/31",
                                    actions: [.init("Not Now", .gray) {}, .init("Save", .filled) {}])
            banner.accessibilityIdentifier = "saveAutofillBanner"
            PasswordUI.show(banner, in: browser)
        }
    }
}
#endif
