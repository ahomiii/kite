#if DEBUG
import AppKit
import WebKit

/// Presses F on a real site's player in every state a person gets it into, in WebKit or Chromium:
/// untouched, after a click on the picture, after the site's own fullscreen button, after a click or a
/// rest in fullscreen, twice in a row. Signed out, muted, in its own off-screen window.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KiteMuteVerificationPages YES
///        -KiteEngineMode webkit -KiteFullscreenSelfTest YES -KiteFullscreenKeyProbe <https url>
/// Prints one line per step and "FULLSCREEN KEYS: n passed, m failed".
@MainActor
enum PageFullscreenKeyProbe {
    static func run(_ app: AppDelegate, url: URL) async {
        guard AppDelegate.isTestBackground, AppPaths.isOverridden, WebKitPrivate.muteVerificationPages else { exit(2) }
        let chromium = EngineMode.running == .chromium
        let controller = chromium ? app.windows.first ?? app.openWindow(model: BrowserModel(isPrivate: false)) : app.openWindow(model: BrowserModel(isPrivate: true))
        if chromium { AgentHeadless.place(controller) }
        let tab = controller.model.newTab(url: url, select: true)
        let page = tab.makeWebView()
        WebKitPrivate.setPageMuted(page, true)
        controller.showSelectedTab()
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ what: String) {
            if ok { passed += 1 } else { failed += 1 }
            print("  \(ok ? "ok  " : "FAIL") \(what)")
        }
        func js(_ body: String) async -> String {
            guard let value = (try? await page.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)) ?? nil else { return "" }
            return String(describing: value)
        }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func until(_ seconds: Double, _ test: () async -> Bool) async -> Bool {
            let end = CACurrentMediaTime() + seconds
            while CACurrentMediaTime() < end { if await test() { return true }; await sleep(0.03) }
            return false
        }
        func press(_ chars: String = "f", _ code: UInt16 = 3) {
            guard chromium else { PageFullscreenSelfTest.press(chars, code, in: page); return }
            guard let window = page.window else { return }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: chars,
                                                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) { window.sendEvent(event) }
            }
        }
        func click(_ point: CGPoint, press: Bool = true) {
            guard let window = page.window else { return }
            let inView = NSPoint(x: point.x, y: page.isFlipped ? point.y : page.bounds.height - point.y)
            let location = page.convert(inView, to: nil)
            let target: NSView = (page as? ChromiumWebView)?.page.view.flatMap { view in
                view.hitTest(view.superview?.convert(location, from: nil) ?? location)
            } ?? page
            for type in press ? [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] : [.mouseMoved] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                                     pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                switch type {
                case .mouseMoved: target.mouseMoved(with: event)
                case .leftMouseDown: target.mouseDown(with: event)
                default: target.mouseUp(with: event)
                }
            }
        }
        /// The picture people see: the largest video on screen.
        let video = "[...document.querySelectorAll('video')].map(v=>[v,v.getBoundingClientRect()]).filter(([v,r])=>r.width>80&&r.bottom>0&&r.top<innerHeight).sort((a,b)=>b[1].width*b[1].height-a[1].width*a[1].height)[0]"
        if LaunchArguments.bool("KiteSpaceKeyProbe") {
            // A new profile gets YouTube's cookie question first, which takes every key: answered "Reject all" beforehand.
            _ = await until(15) { await js("return location.hostname + document.readyState") == (url.host ?? "") + "complete" }
            _ = await js("document.cookie='SOCS=CAI; domain=.youtube.com; path=/; secure; max-age=3600'; return 1")
            page.load(URLRequest(url: url))
            await sleep(3)
        }
        guard await until(25, { await js("const v=\(video); return v ? 'y' : ''") == "y" }) else {
            print("KEYS no player at \(url.host ?? ""): \(await js("return document.title + ' | ' + document.body.innerText.slice(0,200)"))")
            fflush(stdout); exit(2)
        }
        await sleep(3)
        _ = await js("""
            window.__log = [];
            for (const type of ['keydown','keypress','keyup','fullscreenchange','fullscreenerror'])
                document.addEventListener(type, e => __log.push(type[0]+type[3]+':'+(e.key||(document.fullscreenElement?'in':'out'))+(e.defaultPrevented?'!':'')), true);
            const prevent = Event.prototype.preventDefault, stop = Event.prototype.stopImmediatePropagation;
            Event.prototype.preventDefault = function() {
                if (this.type[0] === 'k') __log.push('PREVENTED ' + this.type + ' by ' + (new Error().stack||'').split('\\n').slice(1,4).map(l => l.trim().slice(-90)).join(' < '));
                return prevent.call(this);
            };
            return 1
            """)
        func middle() async -> CGPoint? {
            let p = await js("const v=\(video); return v ? [v[1].x+v[1].width/2, v[1].y+v[1].height/2].join(',') : ''").split(separator: ",").compactMap { Double($0) }
            return p.count == 2 ? CGPoint(x: p[0], y: p[1]) : nil
        }
        func state() async -> String {
            await js("""
                const d = e => e ? e.localName + (e.id ? '#'+e.id : '') + (e.dataset?.testid ? '['+e.dataset.testid+']' : '') + (e.isContentEditable ? ' editable' : '') + (e.getAttribute('role') ? ' role='+e.getAttribute('role') : '') : '-';
                const v=\(video); const out = 'full '+d(document.fullscreenElement)+', focus '+d(document.activeElement)+', '+(v?.[0].paused?'paused':'playing')+', path '+location.pathname+', log '+__log.join(' ');
                __log.length = 0; return out
                """)
        }
        func settled(_ full: Bool) async -> Bool {
            let reached = await until(2.5) {
                let inPage = await js("return document.fullscreenElement ? 'y' : 'n'") == "y"
                return PageFullscreen.shared.isFullscreen(page) == full && inPage == full && (page.window is FullscreenWindow) == full
            }
            // Nor may it change its mind.
            await sleep(0.7)
            return reached && PageFullscreen.shared.isFullscreen(page) == full && (page.window is FullscreenWindow) == full
        }
        func toggle(_ name: String, between: () async -> Void = {}) async {
            press()
            let entered = await settled(true)
            check(entered, "\(name): F enters (\(await state()))")
            guard entered else { return }
            await between()
            print("       before leaving: \(await state())")
            press()
            let left = await settled(false)
            check(left, "\(name): F leaves (\(await state()))")
            if !left { PageFullscreen.shared.exit(in: page.window); await sleep(1) }
        }
        /// `-KiteSpaceKeyProbe YES`: Space plays and pauses in every state a person watches in. Keys take the whole way
        /// through the app (KiteApplication.handle), as typed ones do.
        func spaceKeys() async {
            func paused() async -> String { await js("const v=\(video); return v ? String(v[0].paused) : 'none'") }
            func space() {
                guard let window = page.window else { return }
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: " ",
                                                    charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
                        KiteApplication.handle(event, in: NSApp) { window.sendEvent($0) }
                    }
                }
            }
            func presses(_ name: String) async {
                for round in 1...2 {
                    let before = await paused()
                    space()
                    let changed = await until(1.5) { let now = await paused(); return now != before && now != "none" }
                    await sleep(0.4)
                    let after = await paused()
                    let holder = page.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                    check(changed && after != before, "\(name), press \(round): \(before) → \(after) [\(holder)] (\(await state().components(separatedBy: ", path")[0]))")
                }
            }
            await presses("untouched")
            if let point = await middle() { click(point); await sleep(0.8) }
            await presses("after a click on the picture")
            _ = await js("document.querySelector('.ytp-mute-button')?.focus(); document.querySelector('.ytp-mute-button')?.click(); return 1")
            await presses("after the site's mute button")
            press(); _ = await settled(true)
            await presses("in fullscreen")
            await sleep(4)
            await presses("in fullscreen, after a rest")
            page.window?.makeFirstResponder(nil)
            await presses("in fullscreen, focus lost")
            press(); _ = await settled(false)
            await presses("after fullscreen")
            page.window?.makeFirstResponder(nil)
            await presses("focus lost")
            let other = controller.model.newTab(url: URL(string: "about:blank"), select: true)
            await sleep(0.5)
            controller.model.select(tab)
            controller.showSelectedTab()
            await sleep(0.8)
            await presses("back from another tab")
            controller.model.close(other)
            let next = await js("const a=[...document.querySelectorAll('a[href*=\"/watch?v=\"]')].find(a=>a.getBoundingClientRect().width>80 && !a.href.includes(new URLSearchParams(location.search).get('v'))); a?.click(); return a ? a.href : ''")
            if !next.isEmpty { await sleep(4); await presses("after going to the next video") } else { print("       no next video here") }
        }
        controller.window?.makeFirstResponder(page)
        if LaunchArguments.bool("KiteSpaceKeyProbe") {
            await spaceKeys()
            print("SPACE KEYS: \(passed) passed, \(failed) failed (\(EngineMode.running), \(url.host ?? ""))")
            print("FULLSCREEN SELFTEST: \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
        await toggle("untouched")
        if let point = await middle() { click(point); await sleep(1) }
        await toggle("after a click on the picture")
        await toggle("after a rest in fullscreen") { await sleep(4) }
        await toggle("after a click in fullscreen") { if let point = await middle() { click(point); await sleep(0.8) } }
        await toggle("with the pointer over the controls") { click(CGPoint(x: page.bounds.midX, y: page.bounds.height - 30), press: false); await sleep(0.5) }
        // The site's own button, then F.
        if let point = await middle() { click(point, press: false); await sleep(0.4) }
        // (Pressed by script within the click's activation: the button may be under an overlay when signed out.)
        let button = await js("""
            const names=/^(enter )?full ?screen/i, all=[...document.querySelectorAll('button,[role=button]')];
            const b=all.find(b => names.test((b.getAttribute('aria-label')||b.title||b.textContent||'').trim()));
            if (!b) return 'none of: '+all.map(b=>b.getAttribute('aria-label')).filter(Boolean).slice(0,40).join(', ');
            b.click(); return 'pressed'
            """)
        if button == "pressed" {
            if await settled(true) {
                print("       site's button: \(await state())")
                press()
                let left = await settled(false)
                check(left, "after the site's own button: F leaves (\(await state()))")
                if !left { PageFullscreen.shared.exit(in: page.window); await sleep(1) }
            } else { check(false, "the site's own button enters (\(await state()))") }
        } else { print("       no fullscreen button, \(button)") }
        press()
        await sleep(0.06)
        press()
        check(await settled(false), "F twice at once ends outside fullscreen (\(await state()))")
        await toggle("once more")
        print("FULLSCREEN KEYS: \(passed) passed, \(failed) failed (\(EngineMode.running), \(url.host ?? ""))")
        print("FULLSCREEN SELFTEST: \(passed) passed, \(failed) failed")
        fflush(stdout)
        exit(failed == 0 ? 0 : 1)
    }
}
#endif
