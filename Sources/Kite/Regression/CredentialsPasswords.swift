#if DEBUG
import AppKit
@preconcurrency import LocalAuthentication
import WebKit

/// Regression tests: saved logins, the keychain, addresses and cards. Made-up logins, the memory store or a keychain
/// in memory (FakeKeychain) only.
@MainActor
enum CredentialsPasswords {
    nonisolated static let signIn = """
        <!doctype html><meta charset=utf-8><style>input{width:200px;height:24px}</style>
        <form action=/done><input name=u autocomplete=username><input name=p type=password><button>Sign in</button></form>
        """
    nonisolated static let signUp = """
        <!doctype html><meta charset=utf-8><style>input{display:block;width:200px;height:24px}</style>
        <form action=/done><input name=u autocomplete=username><input name=p type=password autocomplete=new-password><button>Sign up</button></form>
        """
    nonisolated static let checkout = """
        <!doctype html><meta charset=utf-8><style>input{display:block;width:200px;height:24px}</style>
        <form action=/done><input name=a1 autocomplete=name><input name=a2 autocomplete=street-address><input name=a3 autocomplete=postal-code>
        <input name=a4 autocomplete=address-level2><input name=k1 autocomplete=cc-number><input name=k2 autocomplete=cc-exp><button>Pay</button></form>
        """

    /// Sends a checkout form as a user leaves it.
    static func pay(_ t: RegressionTest, _ tab: Tab, _ values: [String: String]) async {
        _ = await t.run(tab, """
            const f = document.querySelector('[name=k1]'); f.focus(); f.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true })); return 1
            """)
        _ = await t.poll(2) { await t.run(tab, "return typeof window.__kiteAf", world: FeatureWorld.world) == "object" }
        let fields = values.map { "set('\($0)', '\($1)');" }.joined()
        _ = await t.run(tab, """
            const set = (n, v) => { const e = document.querySelector(`[name=${n}]`); e.value = v; e.dispatchEvent(new Event('input', { bubbles: true })); };
            \(fields) document.querySelector('button').click(); return 1
            """)
    }

    /// By class: an orphaned bubble has nothing behind its window any more.
    static func bubbles(_ window: NSWindow?) -> [NSWindow] {
        (window?.childWindows ?? []).filter { "\(type(of: $0))" == "BubblePanel" }
    }

    static func ask(_ command: String, _ args: [String: Any], _ view: WKWebView?) async -> (value: Any?, error: String?) {
        await withCheckedContinuation { done in
            PasswordsPage.handle(command, args, webView: view) { nonisolated(unsafe) let answer = ($0, $1); done.resume(returning: answer) }
        }
    }

    static func save(_ store: PasswordStore, _ login: Login, _ password: String) async -> Bool {
        await withCheckedContinuation { done in store.save([(login, password)]) { done.resume(returning: $0) } }
    }

    /// The password store with another backend, until the case ends.
    static func use(_ backend: CredentialBackend, _ t: RegressionTest) async -> Bool {
        let store = PasswordStore.shared
        // Last of all (these run in reverse): its own backend is back, and lists its own logins.
        t.afterwards {
            StoredProperty.pointer(store, "loaded", as: Bool.self)?.pointee = false
            store.whenLoaded {}
        }
        let set = t.setStored(store, "backend", backend) && t.setStored(store, "loaded", false)
        guard set else { return false }
        await withCheckedContinuation { done in store.whenLoaded { done.resume() } }
        return true
    }

    static func fakeKeychain(_ t: RegressionTest) -> FakeKeychain? {
        let keychain = FakeKeychain()
        t.afterwards { FakeKeychain.remove() }
        return t.check(keychain.install(), "the keychain calls go to the test's own keychain") ? keychain : nil
    }

    static let cases: [RegressionCase] = [
        // MARK: The keychain

        RegressionCase("0e4d2deb locked-logins-can-be-unlocked", "Logins another build of Kite saved could be neither filled nor read, and nothing offered to approve them") { t in
            guard let keychain = fakeKeychain(t), let origin = SiteOrigin(string: "https://locked.example") else { return }
            let login = Login(origin: origin, username: "older-build")
            keychain.put(login, "fixture-1")
            nonisolated(unsafe) var approved = false
            keychain.refuse = { call, query in
                call == "copy" && query[kSecReturnData as String] != nil && !approved ? errSecAuthFailed : nil
            }
            guard await use(KeychainBackend(accessGroup: nil), t) else { return }
            let store = PasswordStore.shared
            t.equal(store.logins, [login], "the locked login is listed")
            let locked = await t.password(login)
            t.check(locked == nil, "it can't be read")
            let page = await ask("passwords.list", [:], nil)
            t.equal((page.value as? [String: Any])?["canUnlock"] as? Bool, true, "Passwords offers to unlock it")
            approved = true   // the user's Always Allow
            let result = await withCheckedContinuation { done in store.unlockLegacyLogins { done.resume(returning: [$0, $1]) } }
            t.equal(result, [1, 0], "approving it unlocks it (unlocked, still locked)")
            let read = await t.password(login)
            t.equal(read, "fixture-1", "it can be read then")
            let after = await ask("passwords.list", [:], nil)
            t.equal((after.value as? [String: Any])?["canUnlock"] as? Bool, false, "nothing is left to unlock")
        },
        RegressionCase("2c047c03 filling-never-asks-the-keychain", "Filling a login another build saved raised the login keychain's password dialog") { t in
            guard let keychain = fakeKeychain(t), let origin = SiteOrigin(string: "https://silent.example") else { return }
            let login = Login(origin: origin, username: "ada")
            keychain.put(login, "fixture-1")
            for group in [nil, "TEST.kite"] as [String?] {
                let backend = KeychainBackend(accessGroup: group)
                let before = keychain.calls.count
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    PasswordStore.shared.queue.async {
                        _ = backend.list()
                        _ = backend.read(login, context: nil)
                        _ = backend.write(login, password: "fixture-2", context: nil)
                        _ = backend.writeSynced(login, password: "fixture-3")
                        _ = backend.delete(Login(origin: origin, username: "nobody"), context: nil)
                        done.resume()
                    }
                }
                let calls = keychain.calls.dropFirst(before)
                t.check(calls.count >= 5, "the keychain was used", "\(calls.count) calls")
                let loud = calls.filter(\.mayAsk).map(\.name)
                t.check(loud.isEmpty, "no call may show a dialog (\(group == nil ? "older items" : "Kite's own group"))", "\(loud)")
            }
        },
        RegressionCase("c5770402 locked-login-is-not-overwritten", "Importing over a login another build saved left a keychain item no app could read") { t in
            guard let keychain = fakeKeychain(t), let origin = SiteOrigin(string: "https://trap.example") else { return }
            let login = Login(origin: origin, username: "ada")
            keychain.put(login, "fixture-old")
            keychain.refuse = { call, query in call == "copy" && query[kSecReturnData as String] != nil ? errSecInteractionNotAllowed : nil }
            guard await use(KeychainBackend(accessGroup: nil), t) else { return }
            let ok = await save(.shared, login, "fixture-new")
            t.check(!ok, "saving over it is reported as failed")
            t.equal(keychain.secret("ada"), "fixture-old", "the item is untouched")
        },
        RegressionCase("bad7c79a synced-login-keeps-its-password", "A synced login could appear without its password when the keychain refused it") { t in
            guard let keychain = fakeKeychain(t), let origin = SiteOrigin(string: "https://sync.example") else { return }
            let old = Login(origin: origin, username: "protected"), new = Login(origin: origin, username: "arrived")
            keychain.put(old, "fixture-old")
            // Replacing the protected item isn't allowed without Touch ID, and nothing can be added now.
            keychain.refuse = { call, _ in call == "update" || call == "add" ? errSecInteractionNotAllowed : nil }
            guard await use(KeychainBackend(accessGroup: "TEST.kite"), t) else { return }
            let store = PasswordStore.shared
            @MainActor func apply() async -> Set<Login> {
                await withCheckedContinuation { done in store.applySynced(saving: [(old, "fixture-2"), (new, "fixture-3")], deleting: []) { done.resume(returning: $0) } }
            }
            let written = await apply()
            t.check(written.isEmpty, "a refused login is not reported as written", "\(written.map(\.username))")
            t.equal(keychain.secret("protected"), "fixture-old", "the old password is still there")
            t.equal(store.logins.map(\.username), ["protected"], "the login that couldn't be stored isn't listed")
            // The keychain takes new items again: both arrive.
            keychain.refuse = { call, query in call == "update" && query[kSecAttrAccount as String] as? String == "protected" ? errSecInteractionNotAllowed : nil }
            let later = await apply()
            t.equal(later.count, 2, "both are written on the next try")
            let secrets = [await t.password(old), await t.password(new)]
            t.equal(secrets, ["fixture-2", "fixture-3"], "with their passwords")
        },
        RegressionCase("6d1d1d77 failed-delete-keeps-usage", "A login that couldn't be deleted lost when it was last used") { t in
            guard let keychain = fakeKeychain(t), let origin = SiteOrigin(string: "https://usage.example") else { return }
            let login = Login(origin: origin, username: "ada")
            keychain.put(login, "fixture-1")
            keychain.refuse = { call, _ in call == "delete" ? errSecAuthFailed : nil }
            guard await use(KeychainBackend(accessGroup: nil), t) else { return }
            let store = PasswordStore.shared
            store.markUsed(login)
            let deleted = await withCheckedContinuation { done in store.delete(login) { done.resume(returning: $0) } }
            t.check(!deleted && store.logins == [login], "the refused delete leaves the login")
            t.equal(store.timesUsed(login), 1, "its use count stays")
            t.check(store.lastUsed(login) != nil, "and when it was used")
        },
        RegressionCase("e9393900 overlapping-reloads", "A password saved while the list was loading was missing from it") { t in
            final class Slow: CredentialBackend, @unchecked Sendable {
                let memory = MemoryBackend()
                func list() -> [Login] { let list = memory.list(); usleep(150_000); return list }
                func read(_ login: Login, context: LAContext?) -> String? { memory.read(login, context: context) }
                func addIfMissing(_ login: Login, password: String, context: LAContext?) -> Bool { memory.addIfMissing(login, password: password, context: context) }
                func write(_ login: Login, password: String, context: LAContext?) -> Bool { memory.write(login, password: password, context: context) }
                func delete(_ login: Login, context: LAContext?) -> Bool { memory.delete(login, context: context) }
            }
            guard let origin = SiteOrigin(string: "https://reload.example"), await use(Slow(), t) else { return }
            let store = PasswordStore.shared
            let first = Login(origin: origin, username: "first"), second = Login(origin: origin, username: "second")
            async let one = save(store, first, "fixture-1")
            await t.sleep(0.05)   // the list is being read for it
            let ok = await save(store, second, "fixture-2")
            _ = await one
            t.check(ok, "saved")
            t.equal(Set(store.logins.map(\.username)), ["first", "second"], "the list has both")
        },

        // MARK: Settings ▸ Passwords

        RegressionCase("b5d84686 deleting-a-password-asks", "A saved password could be deleted without Touch ID") { t in
            guard let login = await t.saveLogin("https://delete.example", "ada", "fixture-1") else { return }
            t.setDefault("passwords.requireAuth", true)
            // A background run refuses for the user when the store isn't the memory one.
            guard let memory = StoredProperty.pointer(PasswordStore.shared, "isMemory", as: Bool.self) else { t.check(false, "isMemory"); return }
            memory.pointee = false
            let refused = await ask("passwords.delete", ["id": login.id], nil)
            memory.pointee = true
            t.equal(refused.error, "auth", "deleting asks the user")
            t.check(PasswordStore.shared.logins.contains(login), "the login is still there")
            let allowed = await ask("passwords.delete", ["id": login.id], nil)
            t.check(allowed.error == nil && !PasswordStore.shared.logins.contains(login), "with the user's yes it goes")
        },
        RegressionCase("e9393900 protection-needs-the-user", "The password settings could be weakened without Touch ID, and one page's Touch ID counted for every page") { t in
            let port = await t.pages("<title>page</title>")
            guard let login = await t.saveLogin("https://grace.example", "ada", "fixture-1") else { return }
            let window = t.window()
            guard let a = await t.tab("http://127.0.0.1:\(port)/a", in: window), let b = await t.tab("http://127.0.0.1:\(port)/b", in: window),
                  let viewA = a.webView, let viewB = b.webView else { return }
            t.setDefault("passwords.requireAuth", true)
            t.setDefault("passwords.autofillOnLoad", false)
            t.setDefault("passwords.privateAutofill", false)
            guard let memory = StoredProperty.pointer(PasswordStore.shared, "isMemory", as: Bool.self) else { t.check(false, "isMemory"); return }
            memory.pointee = false   // the user says no (see above)
            t.afterwards { memory.pointee = true }
            for (key, value) in [("requireAuth", false), ("autofillOnLoad", true), ("privateAutofill", true)] {
                let answer = await ask("passwords.settings.set", ["key": key, "value": value], viewA)
                t.check(answer.error == "auth" && PasswordSettings.value(key) != value, "\(key) isn't weakened without the user", "\(answer.error ?? "no error")")
            }
            // View A's user has just confirmed.
            typealias Grace = [ObjectIdentifier: (webView: WeakBox<WKWebView>, time: Date, context: LAContext)]
            t.setStored(PasswordManager.shared, "authGrace", [ObjectIdentifier(viewA): (WeakBox(viewA), Date(), LAContext())] as Grace)
            let inA = await ask("passwords.reveal", ["id": login.id], viewA), inB = await ask("passwords.reveal", ["id": login.id], viewB)
            t.check(inA.value as? String == "fixture-1", "the page the user confirmed in needs no second Touch ID", inA.error ?? "")
            t.check(inB.error == "auth" && inB.value == nil, "another page does")
            let off = await ask("passwords.settings.set", ["key": "requireAuth", "value": false], viewA)
            t.equal(off.error, "auth", "turning the question off always asks")
            a.load(URL(string: "http://127.0.0.1:\(port)/next")!)
            _ = await t.until { viewA.url?.path == "/next" && !viewA.isLoading }
            let left = await ask("passwords.reveal", ["id": login.id], a.webView)
            t.equal(left.error, "auth", "and the page the tab went to asks again")
        },

        // MARK: Filling

        RegressionCase("62adfeb4 late-sign-in-form", "A sign-in form that appeared some seconds after the page was not filled", timeout: 24) { t in
            let port = await t.pages("<!doctype html><title>late</title><div id=s></div><script>setTimeout(() => s.innerHTML = `\(signIn)`, 8000)</script>")
            guard await t.saveLogin("http://127.0.0.1:\(port)", "ada", "fixture-1") != nil,
                  let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()) else { return }
            await t.sleep(7.5)
            let filled = await t.poll(7) { await t.run(tab, "const e = document.querySelector('[name=p]'); return e ? e.value : ''") == "fixture-1" }
            t.check(filled, "a form added after 8 s is filled")
        },
        RegressionCase("b7248ba4 woken-tab-is-filled", "A sleeping tab Kite woke ahead of the click never filled its saved login") { t in
            let port = await t.pages(signIn)
            guard await t.saveLogin("http://127.0.0.1:\(port)", "ada", "fixture-1") != nil else { return }
            let mode = Preferences.shared.performanceMode
            Preferences.shared.performanceMode = .performance
            t.afterwards { Preferences.shared.performanceMode = mode }
            let window = t.window(), model = window.model
            guard await t.tab("http://127.0.0.1:\(port)/done", in: window) != nil else { return }
            // The page is in nobody's front window while it wakes (a background run says so without the memory store).
            guard let memory = StoredProperty.pointer(PasswordStore.shared, "isMemory", as: Bool.self) else { t.check(false, "isMemory"); return }
            memory.pointee = false
            t.afterwards { memory.pointee = true }
            let sleeping = model.newTab(url: URL(string: "http://127.0.0.1:\(port)/signin")!, select: false)
            Preloader.shared.preloadTabs([sleeping], in: model, wakeFirst: true)
            t.afterwards { Preloader.shared.dropAll() }
            guard t.check(await t.until { sleeping.webView?.isLoading == false && sleeping.committedURL != nil }, "the tab wakes") else { return }
            await t.sleep(0.6)
            let early = await t.value(sleeping, "p")
            t.equal(early, "", "nothing is filled before the user is there")
            memory.pointee = true
            model.select(sleeping)
            let filled = await t.poll(3) { await t.value(sleeping, "p") == "fixture-1" }
            t.check(filled, "the login is filled once the tab is selected")
        },
        RegressionCase("b5d84686 agent-in-another-tab", "A saved password was filled where an agent's script in another tab of the site could read it") { t in
            guard let port = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data((path.hasPrefix("/start") ? "<title>start</title>" : signIn).utf8)
                return response
            })?.1 else { return }
            guard await t.saveLogin("http://127.0.0.1:\(port)", "ada", "fixture-1") != nil,
                  await t.saveLogin("http://localhost:\(port)", "ada", "fixture-2") != nil else { return }
            let window = t.window()
            guard let scripted = await t.tab("http://127.0.0.1:\(port)/start", in: window), let view = scripted.webView else { return }
            t.check(await AgentHooks.mark(view, .scripted), "an agent ran a script in the first tab")
            guard let other = await t.tab("http://127.0.0.1:\(port)/signin", in: window) else { return }
            await t.sleep(1)
            let same = await t.value(other, "p")
            t.equal(same, "", "another tab of that site isn't filled")
            guard let elsewhere = await t.tab("http://localhost:\(port)/signin", in: window) else { return }
            let filled = await t.poll(3) { await t.value(elsewhere, "p") == "fixture-2" }
            t.check(filled, "another site is")
        },
        RegressionCase("b5d84686 no-generated-password-for-agents", "A suggested password went into a page an agent had scripted") { t in
            let port = await t.pages(signUp)
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return }
            let mark = await AgentHooks.mark(view, .scripted)
            t.check(mark, "an agent ran a script in the page")
            t.check(await t.pickFirst(tab, "p"), "a strong password is suggested")
            await t.sleep(0.5)
            let scripted = await t.value(tab, "p")
            t.equal(scripted, "", "the scripted page gets no password")
            guard let clean = await t.tab("http://localhost:\(port)/", in: window), let cleanView = clean.webView else { return }
            t.check(await t.pickFirst(clean, "p"), "a strong password is suggested in a page of its own")
            let filled = await t.poll(2) { await t.value(clean, "p").count > 10 }
            t.check(filled, "an ordinary page gets it")
            let secret = await AgentHooks.isMarked(cleanView, .secret)
            t.check(secret, "and agents' scripts are off there")
        },
        RegressionCase("6d1d1d77 suggested-password-does-not-replace", "A suggested password replaced a saved one without asking") { t in
            let port = await t.pages(signUp)
            guard let login = await t.saveLogin("http://127.0.0.1:\(port)", "carol", "fixture-old"),
                  let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()) else { return }
            t.afterwards { PasswordUI.prompt?.close() }
            t.check(await t.pickFirst(tab, "p"), "a strong password is suggested")
            t.check(await t.poll(2) { await t.value(tab, "p").count > 10 }, "it is filled")
            _ = await t.run(tab, "document.querySelector('[name=u]').value = 'carol'; document.querySelector('button').click(); return 1")
            t.check(await t.until(4) { PasswordManager.shared.offer(for: tab) != nil }, "Kite asks")
            let mode = PasswordManager.shared.offer(for: tab)?.mode
            t.check(mode == .update, "whether to update the saved login", "\(String(describing: mode))")
            let kept = await t.password(login)
            t.equal(kept, "fixture-old", "the saved password stays until the answer")
        },
        RegressionCase("e9393900 offer-goes-with-the-site", "An offer to save a password stayed after the tab went to another site") { t in
            let port = await t.pages(signIn)
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()) else { return }
            t.afterwards { PasswordUI.prompt?.close() }
            _ = await t.run(tab, "document.querySelector('[name=u]').value = 'eve'; document.querySelector('[name=p]').value = 'fixture-1'; document.querySelector('button').click(); return 1")
            t.check(await t.until(4) { PasswordManager.shared.offer(for: tab) != nil }, "Kite offers to save the login")
            tab.load(URL(string: "http://127.0.0.1:\(port)/account")!)
            _ = await t.until { tab.webView?.url?.path == "/account" && tab.webView?.isLoading == false }
            t.check(PasswordManager.shared.offer(for: tab) != nil, "the offer stays on the same site")
            tab.load(URL(string: "http://localhost:\(port)/")!)
            _ = await t.until { tab.webView?.url?.host == "localhost" && tab.webView?.isLoading == false }
            t.check(PasswordManager.shared.offer(for: tab) == nil, "it is gone on another site")
        },

        // MARK: Addresses and cards

        RegressionCase("63761a26 one-save-bubble", "A password's save bubble covered an address's, which then stayed behind") { t in
            let port = await t.pages(checkout)
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            t.afterwards { PasswordUI.prompt?.close(); PasswordUI.prompt?.close() }
            await pay(t, tab, ["a1": "Ada Test", "a2": "1 Test Street", "a3": "10115", "a4": "Berlin", "k1": "4242424242424242", "k2": "04/31"])
            guard t.check(await t.until(5) { PasswordUI.prompt is AutofillPrompt }, "the card is offered, the address waits") else { return }
            PasswordUI.showSavePrompt(PasswordSaveRequest(origin: SiteOrigin(string: "http://127.0.0.1:\(port)")!, username: "ada", password: "fixture-1",
                                                          mode: .save, webView: tab.webView), controller: window)
            await t.sleep(0.2)
            let shown = bubbles(window.window)
            t.equal(shown.count, 1, "one bubble is open")
            t.check(shown.first === PasswordUI.prompt?.panel && !(PasswordUI.prompt is AutofillPrompt), "and it is the password's")
            // The address really was waiting: it comes at the page's next move.
            PasswordUI.prompt?.close()
            _ = await t.run(tab, "history.pushState({}, '', '/later'); return 1")
            t.check(await t.until(3) { PasswordUI.prompt is AutofillPrompt }, "the address is offered later")
        },
        RegressionCase("6d1d1d77 cards-with-the-same-ending", "Saving a new card overwrote another of the same network and last four digits") { t in
            let port = await t.pages(checkout)
            // Two valid Visa numbers that end in 4242.
            let numbers = (0..<100).map { String(format: "4000000000%02d4242", $0) }.filter(SavedCard.isValid).prefix(2).map { $0 }
            guard numbers.count == 2, let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()) else { return }
            let store = AutofillStore.shared
            let before = Set(store.cards.map(\.id))
            t.afterwards {
                PasswordUI.prompt?.close()
                for card in store.cards where !before.contains(card.id) { store.deleteCard(card.id) }
            }
            for (index, number) in numbers.enumerated() {
                if index > 0 {
                    tab.load(URL(string: "http://127.0.0.1:\(port)/again")!)
                    _ = await t.until { tab.webView?.url?.path == "/again" && tab.webView?.isLoading == false }
                }
                await pay(t, tab, ["k1": number, "k2": "0\(index + 4)/31"])
                guard t.check(await t.until(5) { PasswordUI.prompt is AutofillPrompt }, "card \(index + 1) is offered") else { return }
                (PasswordUI.prompt as? AutofillPrompt)?.save()
                _ = await t.until(2) { store.cards.filter { !before.contains($0.id) }.count == index + 1 }
            }
            let cards = store.cards.filter { !before.contains($0.id) }
            t.equal(cards.map(\.expiry), ["04/31", "05/31"], "both cards are saved")
            var saved: [String?] = []
            for card in cards { saved.append(await withCheckedContinuation { done in store.number(of: card, context: nil) { done.resume(returning: $0) } }) }
            t.equal(saved, numbers, "each with its own number")
        },
        RegressionCase("c2446b9a card-number-survives-a-failed-save", "Changing a card lost its number when the file couldn't be written") { t in
            let store = AutofillStore.shared
            var card = SavedCard()
            (card.name, card.month, card.year) = ("Ada Test", 4, 2031)
            @MainActor func save(_ card: SavedCard, _ number: String) async -> Bool {
                await withCheckedContinuation { done in store.save(card, number: number) { done.resume(returning: $0) } }
            }
            @MainActor func number(_ card: SavedCard) async -> String? {
                await withCheckedContinuation { done in store.number(of: card, context: nil) { done.resume(returning: $0) } }
            }
            let known = Set(store.cards.map(\.id))
            t.check(await save(card, "4242424242424242"), "a card is saved")
            guard let old = store.cards.first(where: { !known.contains($0.id) }), let place = StoredProperty.pointer(store, "canWrite", as: Bool.self) else {
                t.check(false, "the card is listed"); return
            }
            place.pointee = false   // the file can't be written
            t.afterwards { place.pointee = true; for card in store.cards where !known.contains(card.id) { store.deleteCard(card.id) } }
            let changed = await save(old, "5555555555554444")
            t.check(!changed, "the change is reported as failed")
            let listed = store.cards.first { $0.id == old.id }
            t.equal(listed?.last4, "4242", "the old card is still listed")
            let kept = await number(old)
            t.equal(kept, "4242424242424242", "with its number")
        },
    ]

    /// Leaves a certificate exception for "localhost" until Kite quits: the group's last case.
    static let last: [RegressionCase] = [
        RegressionCase("c2446b9a agent-login-on-a-bad-certificate", "An agent could fill a saved password on a site whose bad certificate the user had accepted") { t in
            let port = await t.pages(signIn)
            guard await t.saveLogin("http://127.0.0.1:\(port)", "ada", "fixture-1") != nil, await t.saveLogin("http://localhost:\(port)", "ada", "fixture-2") != nil else { return }
            t.setDefault("passwords.autofillOnLoad", false)
            CertificateExceptions.allow(host: "localhost", fingerprint: Data([1, 2, 3]), isPrivate: false)
            let window = t.window(), tools = AgentTools()
            for (host, allowed) in [("localhost", false), ("127.0.0.1", true)] {
                guard let tab = await t.tab("http://\(host):\(port)/", in: window) else { return }
                let answer = await tools.call("fill_saved_login", ["tab": tools.number(tab)])
                let text = answer.content.first?["text"] as? String ?? ""
                t.check(answer.isError != allowed, "\(host): \(allowed ? "filled" : "refused")", text)
                if !allowed { t.check(text.contains("certificate"), "because of the certificate", text) }
                let value = await t.value(tab, "p")
                t.equal(value, allowed ? "fixture-1" : "", "the field on \(host)")
            }
        },
    ]
}
#endif
