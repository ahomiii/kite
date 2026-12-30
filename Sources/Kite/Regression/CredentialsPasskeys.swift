#if DEBUG
import AppKit
import Security
import WebKit

/// Regression tests: passkeys through the helper Chrome (docs/passkey-relay.md). No Chrome starts: a small script
/// stands in for it, speaks its protocol and never shows anything. Pages are https documents made from strings.
@MainActor
enum CredentialsPasskeys {
    /// The stand-in for Google Chrome. With a file named "hang" beside it, it never opens its window, so a request
    /// stays under way before anything would show.
    static let folder = AppPaths.support.appendingPathComponent("RegressionChrome", isDirectory: true)
    static let app = folder.appendingPathComponent("Google Chrome.app")
    static var program: String { app.appendingPathComponent("Contents/MacOS/Chrome").path }
    static var starts: Int { ((try? String(contentsOf: folder.appendingPathComponent("starts"), encoding: .utf8)) ?? "").split(separator: "\n").count }

    private static func bundle(_ url: URL, id: String) {
        try? FileManager.default.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try? Data("""
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>\(id)</string>
            <key>CFBundleExecutable</key><string>Chrome</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>
            """.utf8).write(to: url.appendingPathComponent("Contents/Info.plist"))
    }

    /// Puts the stand-in in place, and says which browser is the default one. False: nothing may be started.
    static func prepare(_ t: RegressionTest, hang: Bool, defaultBrowser: String = "com.apple.Safari") -> Bool {
        guard AppPaths.isOverridden else { return t.check(false, "a data folder of the test's own") }
        // Writing to a helper that has just quit ends Kite with SIGPIPE (a bug of its own, not one of these).
        signal(SIGPIPE, SIG_IGN)
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        bundle(app, id: PasskeyHelper.chromeID)
        let other = folder.appendingPathComponent("\(defaultBrowser).app")   // a name of its own: bundles are cached by path
        bundle(other, id: defaultBrowser)
        try? Data(#"""
            #!/usr/bin/perl
            use strict;
            my $dir = "\#(folder.path)";
            open(my $log, '>>', "$dir/starts"); print $log "$$\n"; close($log);
            open(my $in, '<&=', 3) or exit 1; open(my $out, '>&=', 4) or exit 1;
            binmode($in); binmode($out); my $old = select($out); $| = 1; select($old);
            $/ = "\0"; my $n = 0;
            while (my $m = <$in>) {
              my ($id) = $m =~ /"id":(\d+)/; my ($method) = $m =~ /"method":"([^"]+)"/;
              next if $method eq 'Target.createTarget' && -e "$dir/hang";
              my $r = '{}'; $n++;
              $r = "{\"targetId\":\"t$n\"}" if $method eq 'Target.createTarget';
              $r = "{\"sessionId\":\"s$n\"}" if $method eq 'Target.attachToTarget';
              $r = '{"windowId":1}' if $method eq 'Browser.getWindowForTarget';
              print $out "{\"id\":$id,\"result\":$r}\0";
            }
            """#.utf8).write(to: URL(fileURLWithPath: program))
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
        if hang { fm.createFile(atPath: folder.appendingPathComponent("hang").path, contents: nil) }

        // Kite asks macOS where Chrome is, which browser is the default one and what runs.
        let chrome = app as NSURL, usual = other as NSURL
        let find: @convention(block) (NSWorkspace, NSString) -> NSURL? = { _, _ in chrome }
        let opens: @convention(block) (NSWorkspace, NSURL) -> NSURL? = { _, _ in usual }
        let running: @convention(block) (NSWorkspace) -> NSArray = { _ in [] }
        t.replace(NSWorkspace.self, #selector(NSWorkspace.urlForApplication(withBundleIdentifier:)), with: find)
        t.replace(NSWorkspace.self, #selector(NSWorkspace.urlForApplication(toOpen:) as (NSWorkspace) -> (URL) -> URL?), with: opens)
        t.replace(NSWorkspace.self, #selector(getter: NSWorkspace.runningApplications), with: running)
        // Google's signature on it is checked elsewhere (PasskeySelfTest).
        let valid: @convention(c) (SecStaticCode, UInt32, SecRequirement?) -> OSStatus = { _, _, _ in errSecSuccess }
        let function = unsafeBitCast(valid, to: UnsafeRawPointer.self)
        guard ImportedFunction.replace("SecStaticCodeCheckValidity", with: function) else { return t.check(false, "the signature check is replaced") }
        t.afterwards { ImportedFunction.restore("SecStaticCodeCheckValidity", from: function) }
        // Kept from its first use on.
        return t.check(PasskeyHelper.executable?.hasSuffix("/RegressionChrome/Google Chrome.app/Contents/MacOS/Chrome") == true, "Kite would start the stand-in, not Chrome", PasskeyHelper.executable ?? "nothing")
    }

    /// The setting on, `windows` as the user's front windows, and nothing that would really come to the front.
    static func use(_ t: RegressionTest) -> BrowserWindowController {
        Preferences.shared.passkeyRelay = true
        t.afterwards {
            Preferences.shared.passkeyRelay = false
            PasskeyRelay.shared.settingChanged(tabs: [])
        }
        try? FileManager.default.removeItem(at: PasskeyLog.file)
        let controller = t.window()
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        t.replace(type(of: NSApp), #selector(getter: NSApplication.isActive), with: yes)
        t.replace(BrowserWindow.self, #selector(getter: NSWindow.isMainWindow), with: yes)
        let nothing: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in }
        t.replace(BrowserWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), with: nothing)
        let stay: @convention(block) (AnyObject, Bool) -> Void = { _, _ in }
        t.replace(type(of: NSApp), #selector(NSApplication.activate(ignoringOtherApps:)), with: stay)
        return controller
    }

    static func page(_ t: RegressionTest, _ address: String, in controller: BrowserWindowController, tab existing: Tab? = nil,
                     _ html: String = "<!doctype html><title>sign in</title><p>sign in</p>") async -> Tab? {
        let tab = existing ?? controller.model.newTab(url: nil)
        if existing == nil { tab.makeWebView(); controller.showSelectedTab() }
        guard let view = tab.webView, let url = URL(string: address) else { t.check(false, "a tab"); return nil }
        view.loadHTMLString(html, baseURL: url)
        guard t.check(await t.until(6) { view.url == url && !view.isLoading }, "\(address) loads"), let window = controller.window, let content = window.contentView else { return nil }
        // The new tab page has left the middle of the window: a click there is the page's.
        let middle = NSPoint(x: window.frame.width / 2, y: window.frame.height / 2)
        let clear = await t.until(3) { content.hitTest(content.superview?.convert(middle, from: nil) ?? middle)?.isDescendant(of: view) == true }
        return t.check(clear, "\(address) is in front") ? tab : nil
    }

    /// The user's click in the middle of a window, `age` seconds ago.
    static func click(_ t: RegressionTest, _ window: NSWindow?, age: TimeInterval = 0) async {
        guard let window, let event = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: window.frame.width / 2, y: window.frame.height / 2), modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime - age, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { t.check(false, "a click"); return }
        NSApp.postEvent(event, atStart: false)
        // Until Kite has seen it (its own record of the last click in a page).
        let seen = await t.until(3) {
            abs((StoredProperty.pointer(PasskeyRelay.shared, "gestureAt", as: TimeInterval.self)?.pointee ?? 0) - event.timestamp) < 0.005
        }
        t.check(seen, "Kite sees the click")
    }

    /// The page asks for a passkey; `answer` has the error's name once it is over.
    static func ask(_ t: RegressionTest, _ tab: Tab, _ name: String = "answer") async {
        _ = await t.run(tab, """
            window.stop = new AbortController(); window.\(name) = '';
            navigator.credentials.get({ publicKey: { challenge: new Uint8Array(32) }, signal: window.stop.signal })
              .then(() => { window.\(name) = 'credential' }, (e) => { window.\(name) = e.name });
            return 1
            """)
        await t.sleep(0.15)
    }
    static func answer(_ t: RegressionTest, _ tab: Tab, _ name: String = "answer") async -> String { await t.run(tab, "return window.\(name)") }
    static func log() -> String { PasskeyLog.flush(); return (try? String(contentsOf: PasskeyLog.file, encoding: .utf8)) ?? "" }
    static func started(_ host: String) -> Bool { log().contains("get \(host): start") }

    static let cases: [RegressionCase] = [
        RegressionCase("e04e7a9e click-in-a-suggestion-counts", "A passkey sign-in was refused after the user picked a password or address suggestion", engine: .webkit) { t in
            guard prepare(t, hang: true) else { return }
            let window = use(t)
            guard let tab = await page(t, "https://panel.test/", in: window), let parent = window.window else { return }
            await ask(t, tab)
            let without = await answer(t, tab)
            t.equal(without, "NotAllowedError", "without a click it is refused")
            // The list of suggestions is a panel on the browser window.
            let panel = NSPanel(contentRect: NSRect(x: parent.frame.midX, y: parent.frame.midY, width: 80, height: 40), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            parent.addChildWindow(panel, ordered: .above)
            t.afterwards { parent.removeChildWindow(panel); panel.close() }
            await click(t, panel)
            await ask(t, tab)
            t.check(started("panel.test"), "a click in the suggestion's panel counts for the page", log())
        },
        RegressionCase("e04e7a9e click-counts-for-15-seconds", "A passkey request more than 5 seconds after the click, after a redirect or two, was refused", engine: .webkit) { t in
            guard prepare(t, hang: true) else { return }
            let window = use(t)
            guard let tab = await page(t, "https://old-click.test/", in: window) else { return }
            await click(t, window.window, age: 16)
            await ask(t, tab)
            let late = await answer(t, tab)
            t.check(late == "NotAllowedError" && !started("old-click.test"), "16 seconds after the click is too late", late)
            await click(t, window.window, age: 10)
            await ask(t, tab)
            t.check(started("old-click.test"), "10 seconds after it is fine", log())
        },
        RegressionCase("e04e7a9e hung-passkey-request", "After a passkey request hung, or its page had left, every new one was refused", engine: .webkit) { t in
            guard prepare(t, hang: true) else { return }
            let window = use(t)
            guard let first = await page(t, "https://hung.test/", in: window) else { return }
            await click(t, window.window)
            await ask(t, first, "one")
            t.check(started("hung.test"), "a request is under way", log())
            // The user tries again on the same page.
            await click(t, window.window)
            await ask(t, first, "two")
            let one = await answer(t, first, "one"), two = await answer(t, first, "two")
            t.equal([one, two], ["AbortError", ""], "a new click's request replaces the one that hangs (first, second)")
            // Its page goes; another tab asks.
            guard await page(t, "https://gone.test/", in: window, tab: first) != nil, let other = await page(t, "https://next.test/", in: window) else { return }
            await click(t, window.window)
            await ask(t, other)
            t.check(started("next.test"), "another page's request isn't refused for a page that has left", log())
        },
        RegressionCase("e04e7a9e buffers-of-a-frame", "Passkey options with a buffer made in a frame reached Chrome empty", engine: .webkit) { t in
            guard prepare(t, hang: true) else { return }
            let window = use(t)
            guard let tab = await page(t, "https://frame-buffer.test/", in: window) else { return }
            var options: [String] = []
            typealias Receive = @convention(c) (AnyObject, Selector, WKUserContentController, WKScriptMessage, AnyObject) -> Void
            let selector = NSSelectorFromString("userContentController:didReceiveScriptMessage:replyHandler:")
            guard let method = class_getInstanceMethod(PasskeyRelay.self, selector) else { t.check(false, "the relay's handler"); return }
            let original = unsafeBitCast(method_getImplementation(method), to: Receive.self)
            let block: @convention(block) (AnyObject, WKUserContentController, WKScriptMessage, AnyObject) -> Void = { relay, controller, message, reply in
                if let text = (message.body as? [String: Any])?["options"] as? String { options.append(text) }
                original(relay, selector, controller, message, reply)
            }
            t.replace(PasskeyRelay.self, selector, with: block)
            _ = await t.run(tab, """
                const f = document.body.appendChild(document.createElement('iframe'));
                const buffer = f.contentWindow.eval('new Uint8Array([1, 2, 3, 4]).buffer');
                navigator.credentials.get({ publicKey: { challenge: buffer, allowCredentials: [{ type: 'public-key', id: f.contentWindow.eval('new Uint8Array([5, 6]).buffer') }] } }).catch(() => {});
                return 1
                """)
            t.check(await t.until(2) { !options.isEmpty }, "the request reaches Kite")
            let sent = options.first.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            t.equal(sent?["challenge"] as? String, "AQIDBA", "its challenge")
            t.equal((sent?["allowCredentials"] as? [[String: Any]])?.first?["id"] as? String, "BQY", "its credential")
        },
        RegressionCase("e04e7a9e chrome-goes-after-the-request", "The helper Chrome stayed in the Dock for minutes after a passkey sign-in", engine: .webkit) { t in
            guard prepare(t, hang: true) else { return }
            let window = use(t)
            guard let tab = await page(t, "https://done.test/", in: window) else { return }
            await click(t, window.window)
            await ask(t, tab)
            t.check(await t.until(2) { PasskeyRelay.shared.helperRunning && starts == 1 }, "the helper runs for the request", log())
            _ = await t.run(tab, "window.stop.abort(); return 1")
            t.check(await t.until(2) { !PasskeyRelay.shared.helperRunning }, "it quits as soon as the request is over", log())
            let over = await answer(t, tab)
            t.equal(over, "AbortError", "the page's request has ended")
        },
        RegressionCase("dc721dad helper-stays-warm", "Chrome started from cold for every passkey, or half of the time not at all", engine: .webkit) { t in
            guard prepare(t, hang: false) else { return }
            let helper = PasskeyHelper()
            t.afterwards { helper.kill() }
            helper.yieldsToUsersChrome = true
            let frame = CGRect(x: 0, y: 0, width: 500, height: 400)
            var pids: [pid_t] = []
            for _ in 0..<2 {
                helper.hold()
                do { try await helper.ensureRunning(program, frame: frame) } catch { t.check(false, "the helper starts", "\(error)") }
                pids.append(helper.pid)
                helper.release()
                await t.sleep(0.1)
                t.check(helper.available, "with Chrome not the default browser it stays, though the user's Chrome isn't open")
            }
            t.check(pids[0] > 0 && pids[0] == pids[1], "the second request uses the same Chrome", "\(pids)")
            t.equal(starts, 1, "starts")
        },
        RegressionCase("dc721dad helper-yields-to-the-default-browser", "Links opened in the helper Chrome when Chrome is the default browser", engine: .webkit) { t in
            guard prepare(t, hang: false, defaultBrowser: PasskeyHelper.chromeID) else { return }
            let helper = PasskeyHelper()
            t.afterwards { helper.kill() }
            helper.yieldsToUsersChrome = true
            t.check(!PasskeyHelper.mayRunAlone, "Chrome is the default browser")
            helper.hold()
            do { try await helper.ensureRunning(program, frame: CGRect(x: 0, y: 0, width: 500, height: 400)) } catch { t.check(false, "the helper starts", "\(error)") }
            t.check(helper.available, "it runs for a request")
            helper.release()
            t.check(await t.until(2) { !helper.running }, "and quits after it, so no link lands in it")
        },
    ]
}
#endif
