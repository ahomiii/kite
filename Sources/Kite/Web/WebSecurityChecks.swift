#if DEBUG
import AppKit
import WebKit

/// Web attack-surface checks run by `-KiteSecuritySelfTest` (App/SecuritySelfTest.swift):
/// what a hostile page, frame or download can do to the address bar, Kite's own
/// pages, saved passwords, dialogs and the downloads folder. Pages come from two
/// local servers (two origins); nothing leaves the machine, nothing is shown.
@MainActor
enum WebSecurityChecks {
    private final class Flags: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Bool] = [:]
        subscript(key: String) -> Bool {
            get { lock.withLock { values[key] ?? false } }
            set { lock.withLock { values[key] = newValue } }
        }
    }

    static func run(_ app: AppDelegate, _ check: (Bool, String) -> Void) async {
        staticChecks(check)

        let flags = Flags()
        let page = { (body: String) in SelfTestHTTPServer.Response(body: Data("<!doctype html><title>fixture</title>\(body)".utf8)) }
        let route: @Sendable (String) -> SelfTestHTTPServer.Response = { path in
            switch path.split(separator: "?").first.map(String.init) ?? path {
            case "/page": return page("<p>page</p>")
            case "/other": return page("<p>other</p>")
            case "/hang": return SelfTestHTTPServer.Response(delay: nil)
            case "/to-kite": return SelfTestHTTPServer.Response(status: "302 Found", headers: ["Location": "kite://settings"])
            case "/flip":   // a normal page until the test flips it into a redirect to kite://
                return flags["flip"] ? SelfTestHTTPServer.Response(status: "302 Found", headers: ["Location": "kite://passwords"])
                                     : page("<p>flip</p>")
            case "/download":
                return SelfTestHTTPServer.Response(type: "application/octet-stream", body: Data("#!/bin/sh\necho kite\n".utf8),
                                                   headers: ["Content-Disposition": "attachment; filename=\"../../.kite-selftest-evil.command\""])
            case "/download-blank":
                return page("<a id=d href='/download' target='_blank'>Download</a>")
            case "/frame-bookmarks":
                return page("<iframe id=f src='kite://bookmarks'></iframe>")
            case "/login":
                return page("<form><input name=user autocomplete=username><input type=password name=pass autocomplete=current-password><button>Sign in</button></form>")
            case "/popup-auto":   // opens a window with no user gesture
                return page("<script>window.open('/other'); setTimeout(() => window.open('/other'), 50)</script>")
            case "/hostile-source":   // markup that must stay text in kite://source
                return SelfTestHTTPServer.Response(body: Data(("<!doctype html><title>x</title>"
                    + "<img src=x onerror=\"document.title='pwned-source'\"><script>document.title='pwned-source'</script>"
                    + "<a href=\"file:///etc/passwd\">local</a><a href='/other'>web</a>"
                    + "<p title='\"><svg onload=document.title=`pwned-source`>'>&lt;script&gt;</p><div <script>document.title='pwned-source'</script>").utf8))
            case "/latin1":   // a page in another charset: Save As "HTML Only" keeps its bytes
                return SelfTestHTTPServer.Response(type: "text/html; charset=iso-8859-1", body: Self.latin1Page)
            case "/big-icon-page": return page("<link rel=icon href='/big-icon.png'><p>big icon</p>")
            case "/big-icon.png":   // a real PNG followed by more than FaviconStore.maxIconBytes
                return SelfTestHTTPServer.Response(type: "image/png", body: Self.iconPNG + Data(count: 1 << 20))   // FaviconStore.maxIconBytes
            case "/icon-page": return page("<link rel=icon href='/icon.png'><p>icon</p>")
            case "/icon.png": return SelfTestHTTPServer.Response(type: "image/png", body: Self.iconPNG)
            case "/mail": return page("<a id=m href='mailto:someone@example.com'>mail</a>")
            case "/mail-auto":   // clicks its own link and navigates, with no user gesture
                return page("<a id=m href='mailto:someone@example.com'>mail</a><script>document.getElementById('m').click(); setTimeout(() => { location.href = 'mailto:x@example.com' }, 50)</script>")
            default: return SelfTestHTTPServer.Response(status: "404 Not Found")
            }
        }
        guard let a = try? SelfTestHTTPServer(route: route), let b = try? SelfTestHTTPServer(route: route) else {
            check(false, "web checks: local servers start"); return
        }
        let portA = await a.start(), portB = await b.start()
        defer { a.stop(); b.stop() }
        guard portA != 0, portB != 0 else { check(false, "web checks: local servers start"); return }
        let A = "http://127.0.0.1:\(portA)", B = "http://127.0.0.1:\(portB)"

        let controller = app.openWindow(model: BrowserModel(isPrivate: false))
        defer { controller.close() }
        let model = controller.model

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func loaded(_ tab: Tab, _ timeout: Double = 8) async {
            let end = Date().addingTimeInterval(timeout)
            await sleep(0.2)
            while Date() < end, tab.webView?.isLoading ?? true { await sleep(0.05) }
        }
        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            do { return "\(try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
            catch { return "error: \(error.localizedDescription)" }
        }
        func open(_ url: String) async -> Tab {
            let tab = model.newTab(url: URL(string: url))
            controller.showSelectedTab()
            await loaded(tab)
            return tab
        }

        // 1. A web server can't send the tab to kite:// with a redirect, not even when
        //    the redirect answers a reload or a Back (those keep their navigation type).
        do {
            let tab = await open(A + "/to-kite")
            check(tab.webView?.url?.scheme != "kite" && tab.committedURL?.scheme != "kite",
                  "a redirect to kite:// isn't followed (\(tab.webView?.url?.absoluteString ?? "nil"))")
            tab.load(URL(string: A + "/flip")!)
            await loaded(tab)
            flags["flip"] = true
            tab.reload()
            await loaded(tab)
            await sleep(0.3)
            check(tab.webView?.url?.scheme != "kite" && tab.committedURL?.scheme != "kite",
                  "reloading a page that now redirects to kite:// doesn't open it (\(tab.webView?.url?.absoluteString ?? "nil"))")
            flags["flip"] = false
            tab.load(URL(string: A + "/flip")!)
            await loaded(tab)
            tab.load(URL(string: A + "/other")!)
            await loaded(tab)
            flags["flip"] = true
            tab.goBack()
            await loaded(tab)
            await sleep(0.3)
            check(tab.webView?.url?.scheme != "kite" && tab.committedURL?.scheme != "kite",
                  "going back to a page that now redirects to kite:// doesn't open it (\(tab.webView?.url?.absoluteString ?? "nil"))")
            flags["flip"] = false
            // The real thing still works: Back to a kite:// page the tab did show.
            tab.load(URL(string: "kite://bookmarks")!)
            await loaded(tab)
            tab.load(URL(string: A + "/page")!)
            await loaded(tab)
            tab.goBack()
            await loaded(tab)
            check(tab.committedURL?.absoluteString == "kite://bookmarks", "Back to a kite:// page the tab showed still works (\(tab.committedURL?.absoluteString ?? "nil"))")
            tab.reload()
            await loaded(tab)
            check(tab.committedURL?.absoluteString == "kite://bookmarks", "reloading a kite:// page still works")
            // javascript: loaded straight into a tab showing a kite:// page (what a URL dropped on it does).
            _ = tab.webView?.load(URLRequest(url: URL(string: "javascript:document.title='pwned-drop'")!))
            await sleep(0.4)
            check(tab.webView?.title != "pwned-drop" && tab.committedURL?.scheme == "kite", "javascript: can't be loaded into a kite:// page")
            model.close(tab)
        }

        // 2. Whole-page data: URLs: the user's own, never a web page's.
        do {
            let tab = await open(A + "/page")
            _ = await js(tab.webView, "location.href = 'data:text/html,<title>spoof</title>https://accounts.example.com'; return 1")
            await sleep(0.6)
            check(tab.committedURL?.absoluteString == A + "/page", "a web page can't navigate the tab to a data: URL (\(tab.committedURL?.scheme ?? "nil"))")
            let before = model.allTabs.count
            _ = await js(tab.webView, "window.open('data:text/html,<p>popup</p>'); return 1")
            await sleep(0.5)
            check(model.allTabs.count == before, "a web page can't open a data: URL in a new tab")
            let framed = await js(tab.webView, """
                const f = document.createElement('iframe'); f.src = 'data:text/html,<p id=x>framed</p>';
                const done = new Promise(r => { f.onload = () => r('loaded'); setTimeout(() => r('timeout'), 3000); });
                document.body.append(f); return await done
                """)
            check(framed == "loaded", "data: frames still load (\(framed))")
            tab.load(URL(string: "data:text/html,<title>mine</title><p>typed</p>")!)
            await loaded(tab)
            check(tab.committedURL?.scheme == "data", "a data: URL the user opens still loads (\(tab.committedURL?.scheme ?? "nil"))")
            model.close(tab)
        }

        // 2b. kite://source shows a hostile page's markup as text (it runs in Kite's own
        //     origin, with the bridge), and offers no link to local files from a web page.
        do {
            let tab = await open("kite://source?url=" + (A + "/hostile-source").addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
            await sleep(1.0)
            let result = await js(tab.webView, """
                const code = document.querySelector('.code');
                return [document.title.includes('pwned'), !!code && code.textContent.includes('onerror'),
                        code ? code.querySelectorAll('script,img,svg,iframe,[onerror],[onload]').length : -1,
                        code ? [...code.querySelectorAll('a')].filter(a => !a.getAttribute('href').startsWith('kite://source?url=http')).length : -1,
                        code ? [...code.querySelectorAll('a')].length : -1].join(',')
                """)
            // Two links: the <a href> and the <img src>, both as kite://source?url=http….
            check(result == "false,true,0,0,2", "kite://source renders hostile markup as text, with links to web sources only (\(result))")
            model.close(tab)
            // No popups without a user gesture.
            let before = model.allTabs.count
            let opener = await open(A + "/popup-auto")
            await sleep(0.5)
            check(model.allTabs.count == before + 1, "a page can't open windows without a user gesture (\(model.allTabs.count - before - 1) opened)")
            model.close(opener)
        }

        // 3. Address bar: a page that navigates right after the user starts a load (typed
        //    URL, Reload, Back) replaces that load; the bar must not show the page's
        //    target over the document still on screen.
        do {
            let tab = await open(A + "/page")
            let hang = B + "/hang"
            _ = await js(tab.webView, "setInterval(() => { location.href = '\(hang)?' + Math.random() }, 1); return 1")
            await sleep(0.3)
            check(tab.displayURL?.absoluteString == A + "/page", "a page's own pending navigation never shows in the address bar")
            var worst = ""
            for round in 0..<12 {
                tab.load(URL(string: A + "/hang?user\(round)")!)
                await sleep(0.25)
                let shown = tab.displayURL?.absoluteString ?? "nil"
                if shown.hasPrefix(hang) { worst = shown; break }
            }
            check(worst.isEmpty, "a page navigation that replaces the user's load isn't shown as the address (\(worst.isEmpty ? "ok" : worst))")
            check(tab.committedURL?.absoluteString == A + "/page", "the page on screen is still the committed one")
            model.close(tab)
            // The same, without the race: a navigation the tab didn't start replaces the
            // user's load before that load began (WebKit reports nothing for the dropped one).
            let raced = await open(A + "/page")
            raced.load(URL(string: A + "/hang?user")!)
            _ = raced.webView?.load(URLRequest(url: URL(string: hang + "?page")!))
            await sleep(0.6)
            check(raced.displayURL?.absoluteString == A + "/page" && raced.webView?.url?.absoluteString == hang + "?page",
                  "a load replaced before it began no longer lends its “pending” state to the navigation that replaced it (\(raced.displayURL?.absoluteString ?? "nil"))")
            model.close(raced)
            // The normal case is unchanged: the user's own load shows at once.
            let plain = await open(A + "/page")
            plain.load(URL(string: A + "/hang?typed")!)
            await sleep(0.3)
            check(plain.displayURL?.absoluteString == A + "/hang?typed" && plain.committedURL?.absoluteString == A + "/page",
                  "a load the user started shows its URL while pending (\(plain.displayURL?.absoluteString ?? "nil"))")
            model.close(plain)
        }

        // 4. Passwords: a framed login form of another site isn't "same origin" just
        //    because the top page is on its way to that site.
        do {
            let tab = await open(A + "/page")
            guard let webView = tab.webView, let originA = SiteOrigin(string: A), let originB = SiteOrigin(string: B) else {
                check(false, "password frame check: setup"); return
            }
            check(PasswordManager.isFillable(subframe: originA, in: webView) && !PasswordManager.isFillable(subframe: originB, in: webView),
                  "only frames of the page's own origin are fillable")
            _ = await js(webView, "location.href = '\(B)/hang'; return 1")
            await sleep(0.5)
            let pendingIsB = webView.url?.port == Int(portB)
            check(pendingIsB && !PasswordManager.isFillable(subframe: originB, in: webView) && PasswordManager.isFillable(subframe: originA, in: webView),
                  "a pending navigation to another site doesn't make that site's frames fillable (pending: \(webView.url?.absoluteString ?? "nil"))")
            model.close(tab)
        }

        // 5. Other apps: a script's own click on a mailto: link asks nothing and opens nothing.
        do {
            var asked: [URL] = []
            ExternalAppPrompt.testHook = { url, _ in asked.append(url) }
            let tab = await open(A + "/mail-auto")
            await sleep(0.5)
            check(asked.isEmpty && tab.committedURL?.absoluteString == A + "/mail-auto",
                  "a page clicking its own mailto: link (or navigating to it) doesn't reach the open-app prompt (\(asked.count))")
            // With a user gesture (WebKit counts the app's own script call as one) it does.
            tab.load(URL(string: A + "/mail")!)
            await loaded(tab)
            _ = await js(tab.webView, "document.getElementById('m').click(); return 1")
            await sleep(0.5)
            check(asked.map(\.scheme) == ["mailto"], "a mailto: link the user clicks reaches the open-app prompt (\(asked.count))")
            ExternalAppPrompt.testHook = nil
            model.close(tab)
        }

        // 6. Downloads: the server's file name can't leave the folder or hide the file,
        //    and the file is marked as downloaded from the web.
        do {
            let tab = await open(A + "/page")
            let before = DownloadManager.shared.items.count
            tab.load(URL(string: A + "/download")!)
            let end = Date().addingTimeInterval(8)
            while Date() < end, !(DownloadManager.shared.items.count > before && DownloadManager.shared.items.first?.finished == true) { await sleep(0.1) }
            let item = DownloadManager.shared.items.count > before ? DownloadManager.shared.items.first : nil
            let file = item?.destination
            let folder = AppPaths.downloads.standardizedFileURL.path
            check(item?.finished == true && file?.deletingLastPathComponent().standardizedFileURL.path == folder
                  && file?.lastPathComponent.hasPrefix(".") == false && file?.pathExtension == "command",
                  "a download named ../../.x lands in the downloads folder as a visible file (\(file?.lastPathComponent ?? "nil"))")
            await sleep(0.3)
            let quarantine = file.flatMap { try? $0.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties }
            // The raw attribute: "<flags>;<time>;<app>;<event>"; flag bit 1 = downloaded.
            let raw: String = file.map { file in
                var buffer = [UInt8](repeating: 0, count: 512)
                let length = getxattr(file.path, "com.apple.quarantine", &buffer, buffer.count, 0, 0)
                return length > 0 ? String(decoding: buffer[..<length], as: UTF8.self) : ""
            } ?? ""
            let flags = raw.split(separator: ";").first.flatMap { UInt32($0, radix: 16) } ?? 0
            check(quarantine?[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeWebDownload as String
                  && quarantine?[kLSQuarantineAgentNameKey as String] as? String == AppInfo.name && flags & 1 == 1,
                  "a finished download carries the web-download quarantine mark (\(raw))")
            check(tab.committedURL?.absoluteString == A + "/page" && tab.displayURL?.absoluteString == A + "/page",
                  "a download leaves the address bar on the page")
            // Settings ▸ Downloads acts on the item it listed, also after a newer
            // download was put in front of it (ids are the items' own, not list positions).
            if let item {
                let page = await open("kite://settings#downloads")
                let listed = await js(page.webView, "const l = await kite.call('downloads.list'); return String(l.length ? l[0].id : -1)")
                let newer = DownloadManager.Item(download: nil, isPrivate: false, agentVisible: false)
                newer.failed = true
                DownloadManager.shared.insertForTesting(newer)
                let removed = await js(page.webView, "await kite.call('downloads.remove', { id: \(listed) }); return String((await kite.call('downloads.list')).map(d => d.id))")
                check(listed == String(item.serial) && !DownloadManager.shared.items.contains { $0 === item }
                      && DownloadManager.shared.items.contains { $0 === newer },
                      "Settings ▸ Downloads removes the download it listed, not the one now at its position (\(listed) → \(removed))")
                // No other kite:// page lists or touches downloads (only Settings shows them).
                let other = await open("kite://about")
                let refused = await js(other.webView, "const out = []; for (const [cmd, args] of [['downloads.list', {}], ['downloads.remove', { id: \(newer.serial) }], ['downloads.cancel', { id: \(newer.serial) }]]) { try { await kite.call(cmd, args); out.push(cmd) } catch { } } return out.join(',') || 'none'")
                check(refused == "none" && DownloadManager.shared.items.contains { $0 === newer },
                      "a kite:// page other than Settings can't list, remove or cancel downloads (\(refused))")
                model.close(other)
                DownloadManager.shared.remove(newer)
                model.close(page)
            }
            if let file { try? FileManager.default.removeItem(at: file) }
            if let item { DownloadManager.shared.remove(item) }
            model.close(tab)
        }

        // 6a. A target=_blank download (e.g. Google Drive) closes the blank popup tab
        //     without cancelling the download, and a web page still can't frame kite://bookmarks.
        do {
            let tab = await open(A + "/download-blank")
            let tabsBefore = model.allTabs.count
            let before = DownloadManager.shared.items.count
            _ = await js(tab.webView, "document.getElementById('d').click(); return 1")
            let end = Date().addingTimeInterval(8)
            while Date() < end {
                let item = DownloadManager.shared.items.count > before ? DownloadManager.shared.items.first : nil
                if let item, (item.finished || item.failed), model.allTabs.count == tabsBefore { break }
                await sleep(0.1)
            }
            let item = DownloadManager.shared.items.count > before ? DownloadManager.shared.items.first : nil
            let file = item?.destination
            let exists = file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            check(item?.finished == true && item?.failed == false && exists,
                  "a target=_blank download completes to disk (finished: \(item?.finished ?? false), failed: \(item?.failed ?? false), exists: \(exists))")
            check(model.allTabs.count == tabsBefore && model.selectedTab === tab,
                  "a target=_blank download closes its blank popup tab (tabs: \(model.allTabs.count) vs \(tabsBefore))")
            if let file { try? FileManager.default.removeItem(at: file) }
            if let item { DownloadManager.shared.remove(item) }
            model.close(tab)

            let framer = await open(A + "/frame-bookmarks")
            await sleep(0.4)
            let framed = await js(framer.webView, "try { return document.getElementById('f').contentWindow.location.href } catch { return 'blocked' }")
            check(framed == "about:blank" || framed == "blocked",
                  "a web page still can't frame kite://bookmarks (\(framed))")
            model.close(framer)
        }

        // 6b. Save Page As "HTML Only" writes the page's own bytes (a Latin-1 page stays Latin-1).
        do {
            let tab = await open(A + "/latin1")
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("kite-selftest-\(UUID().uuidString).html")
            var ok = false
            if let webView = tab.webView {
                ok = await withCheckedContinuation { done in SavePage.write(webView, as: .html, to: target) { done.resume(returning: $0) } }
            }
            let saved = (try? Data(contentsOf: target)) ?? Data()
            check(ok && saved == Self.latin1Page, "Save Page As HTML keeps a Latin-1 page's bytes (\(saved.count) of \(Self.latin1Page.count) bytes, same: \(saved == Self.latin1Page))")
            try? FileManager.default.removeItem(at: target)
            model.close(tab)
        }

        // 6c. Favicons: an icon larger than FaviconStore.maxIconBytes is refused (and never
        //     read past that size); an ordinary one is fetched, stored and shown.
        do {
            FaviconStore.shared.trimMemory()
            let origin = URL(string: "https://example.com")!
            check(FaviconStore.permits(origin.appendingPathComponent("favicon.ico"), from: origin)
                  && !FaviconStore.permits(URL(string: "http://example.com/icon.png")!, from: origin)
                  && !FaviconStore.permits(URL(string: "https://unrelated.invalid/icon.png")!, from: origin),
                  "icon requests stay on site without an HTTPS downgrade")
            let big = await open(A + "/big-icon-page")
            await sleep(1.5)
            check(big.favicon == nil, "an oversized favicon is refused")
            model.close(big)
            FaviconStore.shared.trimMemory()
            let small = await open(A + "/icon-page")
            let end = Date().addingTimeInterval(4)
            while Date() < end, small.favicon == nil { await sleep(0.1) }
            check(small.favicon != nil, "a page's favicon is fetched and shown")
            model.close(small)
            FaviconStore.shared.clear()
        }

        // 7. Dialogs: once turned off for a page, its alerts are answered without a sheet.
        do {
            let tab = await open(A + "/page")
            guard let webView = tab.webView else { check(false, "dialog check: setup"); return }
            check(!Dialogs.noteShown("127.0.0.1", in: webView) && Dialogs.noteShown("127.0.0.1", in: webView),
                  "the second dialog of a page offers to stop them")
            Dialogs.suppress("127.0.0.1", in: webView)
            let started = Date()
            let result = await js(webView, "alert('one'); const c = confirm('two'); const p = prompt('three'); return String(c) + '/' + String(p)")
            check(result == "false/null" && Date().timeIntervalSince(started) < 2 && webView.window?.attachedSheet == nil,
                  "dialogs the user turned off are dismissed without a sheet (\(result))")
            check(!Dialogs.isSuppressed("example.com", in: webView), "turning dialogs off applies to that site only")
            model.close(tab)
        }

        // An invalid certificate: an error page with "Visit this website anyway", which
        // only the page's own link (one-time token) and the user's OK can use. Needs the
        // network (badssl.com's self-signed test site); skipped offline.
        do {
            var asked: [String] = []
            var answer = false
            ErrorPage.confirmHook = { host in asked.append(host); return answer }
            defer { ErrorPage.confirmHook = nil; CertificateExceptions.reset() }
            let site = "https://self-signed.badssl.com/"
            let tab = await open(site)
            await sleep(0.5)
            let link = await js(tab.webView, "const a = [...document.querySelectorAll('a')].find(a => a.textContent.includes('Visit this website anyway')); return a ? a.getAttribute('href') : 'none'")
            if link == "none" || link.hasPrefix("error") || link == "no web view" {
                print("  skip certificate bypass checks: \(site) didn't show the certificate error (offline?) [\(link)]")
            } else {
                check(link.hasPrefix(ErrorPage.proceedScheme + ":") && link.count > ErrorPage.proceedScheme.count + 30,
                      "a certificate error page offers to visit anyway, with a one-time token (\(link))")
                check(tab.security != .secure, "the certificate error page isn't shown as secure")
                // A forged token, and the real one without a click, do nothing.
                _ = await js(tab.webView, "location.href = '\(ErrorPage.proceedScheme):forged'; return 1")
                await sleep(0.4)
                _ = await js(tab.webView, "location.href = document.querySelector('a[href^=\"\(ErrorPage.proceedScheme):\"]').href; return 1")
                await sleep(0.4)
                check(asked.isEmpty, "a forged token or a script navigation never reaches the warning (\(asked))")
                // The user clicks the link and picks Go Back: nothing is allowed.
                answer = false
                _ = await js(tab.webView, "document.querySelector('a[href^=\"\(ErrorPage.proceedScheme):\"]').click(); return 1")
                await sleep(0.5)
                check(asked == ["self-signed.badssl.com"], "clicking Visit anyway shows the warning (\(asked))")
                check(!CertificateExceptions.isBypassed(host: "self-signed.badssl.com", isPrivate: false), "Go Back allows nothing")
                // Visit Website: the real page loads, marked not secure, no password autofill.
                answer = true
                _ = await js(tab.webView, "document.querySelector('a[href^=\"\(ErrorPage.proceedScheme):\"]').click(); return 1")
                await sleep(0.5)
                await loaded(tab, 12)
                let title = await js(tab.webView, "return document.title")
                check(title.lowercased().contains("self-signed"), "after Visit Website the real page loads (\(title))")
                check(tab.security == .insecure, "the page is shown as not secure (\(tab.security))")
                check(CertificateExceptions.isBypassed(host: "self-signed.badssl.com", isPrivate: false)
                      && !CertificateExceptions.isBypassed(host: "self-signed.badssl.com", isPrivate: true),
                      "the exception is for this host, and not in private windows")
                // A private window still gets the error.
                let privateController = app.openWindow(model: BrowserModel(isPrivate: true))
                let privateTab = privateController.model.newTab(url: URL(string: site))
                privateController.showSelectedTab()
                await loaded(privateTab)
                await sleep(0.5)
                let privateLink = await js(privateTab.webView, "return document.querySelector('a[href^=\"\(ErrorPage.proceedScheme):\"]') ? 'yes' : 'no'")
                check(privateLink == "yes", "a private window doesn't share the exception (\(privateLink))")
                privateController.close()
            }
            model.close(tab)
        }
    }

    /// A 16×16 red PNG.
    nonisolated private static let iconPNG: Data = {
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let image = context.makeImage() else { return Data() }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) ?? Data()
    }()

    nonisolated private static let latin1Page = "<!doctype html><meta charset=\"iso-8859-1\"><title>caf\u{e9}</title><p>na\u{ef}ve \u{e5}r</p>"
        .data(using: .isoLatin1) ?? Data()

    /// Pure rules (no page needed).
    private static func staticChecks(_ check: (Bool, String) -> Void) {
        // Download file names.
        check(DownloadManager.safeFilename("../../etc/passwd") == "passwd" && DownloadManager.safeFilename("..\\..\\boot.ini") == "boot.ini"
              && DownloadManager.safeFilename("a:b.txt") == "b.txt", "download names lose their path")
        check(DownloadManager.safeFilename(".zshrc") == "zshrc" && DownloadManager.safeFilename("...") == "download"
              && DownloadManager.safeFilename("") == "download" && DownloadManager.safeFilename("  ") == "download", "download names are never hidden or empty")
        check(DownloadManager.safeFilename("photo\u{202E}gnp.exe") == "photognp.exe" && DownloadManager.safeFilename("a\u{0}b\n.txt") == "ab.txt",
              "download names lose control and direction-override characters")
        let long = DownloadManager.safeFilename(String(repeating: "x", count: 600) + ".pdf")
        check(long.utf8.count <= 200 && long.hasSuffix(".pdf"), "long download names are cut, keeping the extension")
        let folder = AppPaths.downloads
        let requested = folder.appendingPathComponent("existing.txt")
        let partial = folder.appendingPathComponent(".test.download")
        do {
            try Data("existing".utf8).write(to: requested)
            try Data("incoming".utf8).write(to: partial)
            let saved = try DownloadManager.finishFile(partial, to: requested, replacing: nil, source: nil, isPrivate: true, avoiding: [])
            let original = try Data(contentsOf: requested), received = try Data(contentsOf: saved)
            check(saved != requested && original == Data("existing".utf8) && received == Data("incoming".utf8),
                  "a late destination collision never overwrites another file")
        } catch { check(false, "finalize isolated download: \(error)") }
        check(DownloadManager.safeFilename("Report 2026 (final).pdf") == "Report 2026 (final).pdf", "ordinary download names are kept")

        // Drags that start in a web page.
        let web = URL(string: "https://evil.example/")!, kitePage = URL(string: "kite://bookmarks")!
        let source = URL(string: "kite://source?url=file:///etc/passwd")!, file = URL(fileURLWithPath: "/etc/hosts")
        check(URLDrop.allows(URL(string: "https://example.com/")!, from: .page(web)) && !URLDrop.allows(source, from: .page(web))
              && !URLDrop.allows(file, from: .page(web)) && !URLDrop.allows(URL(string: "javascript:alert(1)")!, from: .page(web))
              && !URLDrop.allows(URL(string: "data:text/html,x")!, from: .page(web)) && !URLDrop.allows(kitePage, from: .page(nil)),
              "a drag from a web page only opens web pages (no kite://, file://, javascript:, data:)")
        check(URLDrop.allows(kitePage, from: .page(kitePage)) && !URLDrop.allows(file, from: .page(kitePage)),
              "a drag from a kite:// page may open kite:// pages")
        check(URLDrop.allows(file, from: .external) && URLDrop.allows(web, from: .external) && !URLDrop.allows(source, from: .external)
              && URLDrop.allows(kitePage, from: .app) && !URLDrop.allows(URL(string: "javascript:alert(1)")!, from: .app),
              "a drag from another app may open files and web pages, not kite://; Kite's own views may")

        // HTTP sign-in sheet.
        let foreign = URLProtectionSpace(host: "cdn.evil.example", port: 443, protocol: "https", realm: "Your bank.example session expired\nSign in again", authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        let text = Dialogs.credentialsText(for: foreign, pageHosts: ["bank.example"])
        check(text.title == "Sign in to cdn.evil.example" && text.detail.contains("not from the site in the address bar")
              && text.detail.contains("The server says: “Your bank.example session expired Sign in again”"),
              "the sign-in sheet names the asking server and calls out another site's request")
        let own = Dialogs.credentialsText(for: URLProtectionSpace(host: "intranet.example", port: 8080, protocol: "http", realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic),
                                          pageHosts: ["intranet.example"])
        check(own.title == "Sign in to intranet.example:8080" && !own.detail.contains("address bar") && own.detail.contains("without encryption"),
              "the sign-in sheet shows the port and warns about plain http (\(own.detail))")

        // Favicon requests.
        let configuration = FaviconStore.sessionConfiguration
        check(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies && configuration.urlCredentialStorage == nil,
              "favicon requests carry and store no cookies or credentials")

        // Private windows leave no host names in the settings.
        let host = "private-zoom.example"
        SiteSettings.shared.setZoom(1.5, for: host, isPrivate: true)
        let stored = (UserDefaults.standard.dictionary(forKey: "siteZoom") as? [String: Double])?[host]
        check(stored == nil && SiteSettings.shared.zoom(for: host, isPrivate: true) == 1.5 && SiteSettings.shared.zoom(for: host) == 1,
              "a private window's page zoom is kept in memory only")
        SiteSettings.shared.forgetPrivate()
        check(SiteSettings.shared.zoom(for: host, isPrivate: true) == 1, "private zoom levels are forgotten with the private windows")

        // WebKit configuration.
        let web1 = WebEngine.shared.makeConfiguration(isPrivate: false), priv = WebEngine.shared.makeConfiguration(isPrivate: true)
        check(web1.preferences.isFraudulentWebsiteWarningEnabled && !web1.preferences.javaScriptCanOpenWindowsAutomatically
              && web1.upgradeKnownHostsToHTTPS && !priv.websiteDataStore.isPersistent && priv.preferences.isFraudulentWebsiteWarningEnabled,
              "web views: fraud warning on, no script popups, HTTPS upgrade, private store ephemeral")
        check(web1.limitsNavigationsToAppBoundDomains == false && web1.preferences.value(forKey: "allowFileAccessFromFileURLs") as? Bool != true
              && web1.value(forKey: "allowUniversalAccessFromFileURLs") as? Bool != true,
              "local files get no access to other files or sites")
    }
}
#endif
