#if DEBUG
import AppKit
import WebKit

/// Privacy cases: what the windows show, and ask.
extension PrivacyRegression {
    private typealias Support = PrivacySupport

    static let windowCases: [RegressionCase] = [
        RegressionCase("15a251a5 insecure-shown-secure", "A page without the server's trust, or with insecure content, was shown as secure", engine: .webkit) { t in
            let window = t.window(), tab = window.model.newTab(url: nil), view = tab.makeWebView()
            view.loadSimulatedRequest(URLRequest(url: URL(string: "https://bank.example/")!), responseHTML: "<p>no server</p>")
            guard t.check(await t.until { tab.committedURL?.host == "bank.example" && !view.isLoading }, "an https page no server answered for") else { return }
            t.check(tab.security == .mixedContent, "it isn't secure", "\(tab.security)")
            guard let real = await Support.acceptedCertificate(t, in: window, "<p>secure</p>") else { return }
            CertificateExceptions.reset()   // from here on only the page itself counts
            t.check(real.security == .secure, "one from a server, all over https, is", "\(real.security)")
        },
        RegressionCase("3e99f4f2 delete-site-data", "Delete cookies and site data hung while a page was busy", engine: .webkit) { t in
            let port = await t.pages("<p>page</p>")
            let window = t.window()
            guard let busy = await t.tab("http://localhost:\(port)/busy", in: window), let tab = await t.tab("http://127.0.0.1:\(port)/", in: window),
                  let store = tab.webView?.configuration.websiteDataStore else { return }
            await Support.setCookie("session", "1", host: "127.0.0.1", in: store)
            busy.webView?.evaluateJavaScript("const end = Date.now() + 6000; while (Date.now() < end) {}") { _, _ in }
            await t.sleep(0.2)
            let panel = SiteInfoPanel.shared
            panel.show(for: tab, controller: window, anchor: window.webContainer)
            panel.build(.cookies)
            t.afterwards { for shown in NSApp.windows where !Support.views(HoverRow.self, in: shown.contentView).isEmpty && shown is BubbleWindow { (shown as? BubbleWindow)?.dismiss() } }
            @MainActor func content() -> [NSView] { NSApp.windows.compactMap(\.contentView) }
            guard let row = content().flatMap({ Support.views(HoverRow.self, in: $0) }).first(where: { $0.accessibilityLabel() == "Delete cookies and site data" }) else { t.check(false, "the panel's button"); return }
            row.action?()
            let done = await t.until(2.5) { content().contains { Support.labels(in: $0).contains("Site data deleted") } }
            t.check(done, "the panel says it is done while the other page is busy")
            let left = await store.httpCookieStore.allCookies().filter { $0.domain == "127.0.0.1" }
            t.equal(left.count, 0, "cookies left")
        },
        RegressionCase("63761a26 status-bubble-sign-in", "The link bubble showed https://bank.com@evil.example as if it led to bank.com") { t in
            let window = t.window()
            window.webContainer.setHoveredLink(URL(string: "https://bank.com@evil.example/login"))
            t.equal(Support.views(StatusBubble.self, in: window.webContainer).flatMap { Support.labels(in: $0) }, ["https://evil.example/login"], "the bubble's text")
        },
        RegressionCase("63761a26 peek-host", "A Peek showed no address, so a link could pass another site's page off as the opener's") { t in
            let port = await t.pages("<p>page</p>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            let peeked = Tab(url: URL(string: "http://localhost:\(port)/one"), isPrivate: false)
            peeked.owner = window.model
            window.showPeek(peeked, opener: tab)
            t.afterwards { window.closePeek(animated: false) }
            @MainActor func shown() -> String { window.peek.flatMap { Support.views(PeekHostPill.self, in: $0).first { !$0.isHidden } }?.label.stringValue ?? "" }
            t.check(await t.until { shown().hasPrefix("localhost") }, "the Peek names its site", shown())
            _ = await t.until { peeked.committedURL != nil && peeked.webView?.isLoading == false }
            peeked.load(URL(string: "http://127.0.0.1:\(port)/two")!)
            t.check(await t.until { shown().hasPrefix("127.0.0.1") }, "and the next one it goes to", shown())
        },
        RegressionCase("b5d84686 reader-embeds", "Reader mode kept an article's frames, forms and scripts") { t in
            guard let (server, port) = await t.server({ path, _ in
                guard path == "/article" else { return Support.page("<p>embedded</p>") }
                let text = (0..<30).map { "<p>Kite reads paragraph \($0) as an article, with enough words, commas, and sentences to pass the check. It goes on, and on.</p>" }.joined()
                // Readability itself keeps frames that look like a known video site's.
                return Support.page("<article><h1>Article</h1>\(text)<iframe src='/embed?of=//www.youtube.com/embed/x' width=400 height=300></iframe>\(text)<p>A <form action='/form'><input name=q></form></p><script>window.ran = 1</script></article>")
            }) else { return }
            guard let tab = await t.tab("http://127.0.0.1:\(port)/article", in: t.window()) else { return }
            guard t.check(await t.until { ReaderMode.isAvailable(tab) }, "it is an article") else { return }
            let before = server.receivedRequests.filter { $0.hasPrefix("GET /embed") }.count
            ReaderMode.enter(tab)
            var shown = false
            for _ in 0..<80 where !shown { shown = await t.js(tab, "!!document.querySelector('.kr-page') && document.body.innerText.includes('paragraph 29')") as? Bool == true; await t.sleep(0.05) }
            guard t.check(shown && ReaderMode.isActive(tab), "the reader page shows") else { return }
            await t.sleep(0.2)
            t.equal(await t.js(tab, "[...document.querySelectorAll('.kr-page iframe, .kr-page form, .kr-page script, .kr-page object')].map(e => e.localName).join()") as? String, "", "what is left of the embeds")
            t.equal(server.receivedRequests.filter { $0.hasPrefix("GET /embed") }.count, before, "requests for the frame")
        },
        RegressionCase("b5d84686 lookalike-hosts", "Addresses with fraction slashes, invisible marks or mixed scripts were shown as if genuine") { t in
            @MainActor func shown(_ label: String) -> (text: String, code: String) {
                let code = "xn--" + (label.punycodeEncoded ?? "")
                return (URLDisplay.displayHost(code + ".com"), code + ".com")
            }
            for (label, what) in [("bank\u{2044}login", "a fraction slash"), ("ban\u{0307}k", "a combining mark"), ("ban\u{200D}k", "an invisible joiner"),
                                  ("bank\u{4E00}", "Latin and Han"), ("ban\u{056F}", "Latin and Armenian"), ("bank\u{FF0E}com", "a full-width dot")] {
                let (text, code) = shown(label)
                t.equal(text, code, what)
            }
            t.equal(shown("m\u{FC}nchen").text, "m\u{FC}nchen.com", "a genuine name stays readable")
        },
        RegressionCase("b5d84686 vertical-pill", "The Vertical layout's address pill showed a sign-in as the site, and no warning for a bad certificate", engine: .webkit) { t in
            Support.useVertical(t)
            let port = await t.pages("<p>page</p>")
            let window = t.window()
            guard await t.tab("http://bank.com@127.0.0.1:\(port)/", in: window) != nil else { return }
            @MainActor func pill() -> ArcAddressPill? { Support.views(ArcAddressPill.self, in: window.window?.contentView).first }
            t.check(await t.until(2) { Support.labels(in: pill()) == ["127.0.0.1:\(port)"] }, "the pill names the site", "\(Support.labels(in: pill()))")
            t.check(pill()?.toolTip?.contains("bank.com") == false, "so does its tooltip", pill()?.toolTip ?? "no pill")
            guard let bad = await Support.acceptedCertificate(t, in: window, "<p>bad certificate</p>") else { return }
            t.check(bad.security == .insecure, "a page with a bad certificate")
            @MainActor func lockShown() -> Bool {
                // Its symbols are the lock and the magnifying glass, which is off while there is a page.
                (pill()?.layer?.sublayers ?? []).compactMap { $0 as? ArcIconLayer }.contains { !$0.isHidden }
            }
            t.check(await t.until(2) { lockShown() }, "the pill shows the open lock")
        },
        RegressionCase("b5d84686 vertical-page-menu", "The Vertical layout's page menu said a page with a bad certificate was secure", engine: .webkit) { t in
            Support.useVertical(t)
            let window = t.window()
            guard await Support.acceptedCertificate(t, in: window, "<p>page</p>") != nil, let chrome = window.chrome as? ArcChrome else { t.check(false, "a Vertical window"); return }
            @MainActor func titles() -> [String] { chrome.siteControlsMenu().items.map(\.title) }
            t.check(titles().contains("Connection is not secure"), "the menu warns", "\(titles())")
            CertificateExceptions.reset()
            t.check(titles().contains("Connection is secure"), "a good one is secure", "\(titles())")
        },
        RegressionCase("b5d84686 command-bar-address", "The command bar showed a page's user name and password, and an address the page had not reached") { t in
            guard let (_, port) = await t.server({ path, _ in
                var page = Support.page("<p>page</p>")
                if path == "/never" { page.delay = nil }
                return page
            }) else { return }
            let window = t.window()
            guard let tab = await t.tab("http://user:hunter2@127.0.0.1:\(port)/shown", in: window) else { return }
            @MainActor func text() -> String {
                window.showCommandBar(.currentTab)
                defer { window.dismissCommandBar(restoreFocus: false, animated: false) }
                return Support.views(CommandField.self, in: window.commandBar).first?.stringValue ?? "no bar"
            }
            t.equal(text(), "http://127.0.0.1:\(port)/shown", "the address without the sign-in")
            tab.webView?.evaluateJavaScript("location.href = '/never'") { _, _ in }
            _ = await t.until(3) { tab.isLoading }
            await t.sleep(0.2)
            t.equal(text(), "http://127.0.0.1:\(port)/shown", "while the page goes elsewhere")
        },
        RegressionCase("b5d84686 vertical-downloads", "The Vertical layout listed private downloads in normal windows, and the reverse") { t in
            Support.useVertical(t)
            let normal = t.window(), secret = t.window(isPrivate: true)
            for (name, isPrivate) in [("public.bin", false), ("secret.bin", true)] {
                let item = DownloadManager.Item(download: nil, isPrivate: isPrivate, agentVisible: !isPrivate)
                (item.filename, item.finished, item.completedAt) = (name, true, Date())
                DownloadManager.shared.insertForTesting(item)
                t.afterwards { DownloadManager.shared.remove(item) }
            }
            for (window, own, other) in [(normal, "public.bin", "secret.bin"), (secret, "secret.bin", "public.bin")] {
                guard let chrome = window.chrome as? ArcChrome else { t.check(false, "a Vertical window"); return }
                let titles = chrome.downloadsMenu().items.map(\.title)
                t.check(titles.contains(own) && !titles.contains(other), "the menu has \(own) only", "\(titles)")
                @MainActor func card() -> [String] { Support.views(ArcDownloadCard.self, in: window.window?.contentView).filter { !$0.isHidden }.flatMap { Support.labels(in: $0) } }
                t.check(await t.until(2) { card().contains(own) } && !card().contains(other), "the card shows \(own)", "\(card())")
            }
        },
        RegressionCase("b5d84686 external-app-default", "Return or Space pressed by accident launched another app from a web page") { t in
            guard Support.holdOpenedApps(t) != nil, let sheet = askForApp(t, t.window(), isPrivate: false) else { return }
            let allow = Support.views(NSButton.self, in: sheet.sheet.contentView).first { $0.title == "Allow" }
            guard t.check(allow != nil, "Allow is there"), let allow else { return }
            t.check(allow.keyEquivalent != "\r" && sheet.sheet.defaultButtonCell !== allow.cell, "Return doesn't press Allow")
            t.check(sheet.sheet.firstResponder !== allow && sheet.sheet.initialFirstResponder !== allow, "nor does Space")
            sheet.window.endSheet(sheet.sheet, returnCode: .alertFirstButtonReturn)
            await t.sleep(0.1)
        },
        RegressionCase("b5d84686 external-app-private", "Allowing a site to open another app in a private window was remembered for normal windows") { t in
            guard let opened = Support.holdOpenedApps(t), let first = askForApp(t, t.window(isPrivate: true), isPrivate: true) else { return }
            first.window.endSheet(first.sheet, returnCode: .alertSecondButtonReturn)
            guard t.check(await t.until { opened.urls.count == 1 }, "allowed in the private window") else { return }
            guard let second = askForApp(t, t.window(), isPrivate: false) else { return }
            t.equal(opened.urls.count, 1, "apps opened without asking")
            second.window.endSheet(second.sheet, returnCode: .alertFirstButtonReturn)
            await t.sleep(0.1)
        },
    ]

    /// The question a link to another app raises in `controller`'s window.
    private static func askForApp(_ t: RegressionTest, _ controller: BrowserWindowController, isPrivate: Bool) -> (window: NSWindow, sheet: NSWindow)? {
        guard let window = controller.window else { return nil }
        ExternalAppPrompt.open(URL(string: "mailto:regression@example.invalid")!, site: "regression.example", in: window, isPrivate: isPrivate)
        guard let sheet = window.attachedSheet else { t.check(false, "Kite asks first"); return nil }
        return (window, sheet)
    }
}
#endif
