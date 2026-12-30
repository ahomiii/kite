#if DEBUG
import AppKit
import WebKit

/// Debug-only walk through the welcome with the import fixtures (Tests/Fixtures/Import)
/// and a stubbed default-browser call: nothing real is read, no Keychain or Full Disk
/// Access prompt, the system's default browser is never touched.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -KitePasswordStore memory -restoreSession NO \
///        -agentAPIEnabled NO -KiteOnboarding YES -KiteOnboardingSelfTest YES \
///        [-KiteImportFixtures <Tests/Fixtures/Import>] [-KiteOnboardingScreenshots <dir>] [-KiteAppearance light|dark]
///
/// First run: the welcome opens by itself over the first browser window (fresh data folder +
/// -KiteOnboarding YES), every page is driven (layout and space color on the real chrome,
/// import, performance, agents, analytics and the reveal), then it is re-opened from
/// Settings ▸ Run setup again… (with a design tour of every page when screenshots are on) and
/// the import flow from File ▸ Import From. Run again on the same folder with
/// `-KiteOnboardingSecondLaunch YES`: it must not open by itself.
/// Prints "ONBOARDING SELFTEST: n passed, m failed". scripts/onboarding-test.sh runs both.
@MainActor
enum OnboardingSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteOnboardingSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app: app)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("ONBOARDING SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var log: [String] = []
        var passed = 0, failed = 0
        let shots = LaunchArguments.string("KiteOnboardingScreenshots").map { URL(fileURLWithPath: $0) }
        let appearance = LaunchArguments.string("KiteAppearance") ?? "light"
        var temp: URL?

        init(app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        /// Polls until `condition` holds (or the time runs out); returns whether it did.
        @discardableResult
        func wait(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if await condition() { return true }
                await sleep(0.05)
            }
            return await condition()
        }

        var controller: OnboardingHost? { Onboarding.current }

        func page() async -> [String: Any] { await controller?.pageState() ?? [:] }

        /// A script's result as text ("" when there is none).
        func eval(_ script: String) async -> String {
            guard let controller else { return "" }
            return await withCheckedContinuation { continuation in
                controller.webView.evaluateJavaScript(script) { value, _ in continuation.resume(returning: value.map { "\($0)" } ?? "") }
            }
        }

        func waitFor(_ seconds: Double = 10, _ test: @escaping ([String: Any]) -> Bool) async -> [String: Any] {
            var state: [String: Any] = [:]
            await wait(seconds) { state = await self.page(); return test(state) }
            return state
        }

        /// A key press as the page sees it (the window is off-screen and never key in tests).
        func key(_ key: String) async {
            await controller?.run("(document.activeElement || document.body).dispatchEvent(new KeyboardEvent('keydown', { key: '\(key)', bubbles: true, cancelable: true }))")
        }

        private var buttonPlaces: [String: String] = [:]

        /// The whole window as it shows, at real size.
        func shot(_ name: String) async {
            guard let shots, let controller else { return }
            await sleep(0.5)
            let url = shots.appendingPathComponent("\(name)-\(appearance).png")
            var saved = controller.window.map { Self.capture($0, to: url) } ?? false
            if !saved { saved = await controller.snapshot(to: url) }
            check(saved, "Rendered " + name)
            let fits = await eval("document.documentElement.scrollWidth <= innerWidth && document.querySelector('#content').scrollWidth <= document.querySelector('#content').clientWidth + 2")
            check(fits == "1" || fits == "true", "No horizontal overflow in " + name)
            if controller.mode == .full {
                let clear = await eval("""
                    (() => {
                      const title = document.querySelector('section:not([hidden]) h1').getBoundingClientRect();
                      const choices = document.querySelector('#content').getBoundingClientRect();
                      const next = document.querySelector('#primary').getBoundingClientRect();
                      const preview = document.querySelector('#demo').getBoundingClientRect();
                      const settings = document.querySelector('section:not([hidden])').getBoundingClientRect();
                      const first = document.querySelector('section:not([hidden]) .choice');
                      const prompt = document.querySelector('#copyPrompt').getBoundingClientRect();
                      return Math.abs(title.x + title.width / 2 - innerWidth / 2) <= 1 &&
                        Math.abs(title.y + title.height / 2 - innerHeight * 0.29) <= 1 &&
                        title.bottom < choices.top && choices.bottom < next.top && next.top > innerHeight * 0.7 &&
                        (!prompt.width || (prompt.bottom <= choices.bottom && getComputedStyle(document.querySelector('#copyPrompt')).opacity === '1')) &&
                        (!preview.width || (settings.right < preview.left && Math.abs(first.getBoundingClientRect().top - preview.top) < 1 &&
                          Math.abs(settings.bottom - preview.bottom) < 1 && preview.bottom <= choices.bottom + 1));
                    })()
                    """)
                check(clear == "1", "Title, options, aligned demo and footer stay clear in " + name)
                // Continue, Back and Skip keep one place and width on every page.
                let places = await eval("""
                    ['primary', 'back', 'secondary'].map(id => { const e = document.getElementById(id), r = e.getBoundingClientRect();
                      return r.width ? [r.x, r.y, r.width, r.height].map(v => Math.round(v * 2) / 2).join() : ''; }).join(';') + ';' + innerWidth + 'x' + innerHeight
                    """).components(separatedBy: ";")
                if places.count == 4 {
                    for (button, place) in zip(["Continue", "Back", "Skip"], places) where !place.isEmpty {
                        let key = button + " at " + places[3]
                        check(buttonPlaces[key, default: place] == place, "\(button) stays where it was in \(name) (\(place), first \(buttonPlaces[key] ?? place))")
                        buttonPlaces[key] = buttonPlaces[key] ?? place
                    }
                } else { check(false, "The setup's buttons are found in " + name) }
            }
            // Nothing in the band of the window's own buttons.
            let band = await eval("""
                (() => { const top = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--controls-bottom')) || 0;
                  return [...document.querySelectorAll('#deck button, #deck h1, #steps')].filter(e => e.getClientRects().length)
                    .every(e => e.getBoundingClientRect().top >= Math.min(top, 40)); })()
                """)
            check(band == "1" || band == "true", "Nothing under the window buttons in " + name)
        }

        private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        nonisolated(unsafe) private static let captureWindow: Capture? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")
            .map { unsafeBitCast($0, to: Capture.self) }

        /// Kite's own window from the window server, off-screen too (no screen recording permission).
        static func capture(_ window: NSWindow, to url: URL) -> Bool {
            // kCGWindowListOptionIncludingWindow; bounds ignore framing | best resolution.
            guard let image = captureWindow?(.null, 8, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue(),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? png.write(to: url)) != nil
        }

        func run() async {
            launchDecision()
            installFixtures()
            defer {
                AgentSetup.testPasteboard?.releaseGlobally()
                AgentSetup.testPasteboard = nil
                DefaultBrowser.testIsDefault = nil
                DefaultBrowser.testSetter = nil
                OnboardingSession.testDefaultBrowserKey = nil
                OnboardingSession.testFolderChoice = nil
                OnboardingSession.testOptions = nil
                BrowserImport.testRoot = nil
                BrowserImport.testSafeStorage = nil
                if let temp { try? FileManager.default.removeItem(at: temp) }
            }
            if LaunchArguments.bool("KiteOnboardingSecondLaunch") {
                await secondLaunch()
                return
            }
            // Shown by itself: fresh data folder and -KiteOnboarding YES.
            await wait(8) { self.controller != nil }
            check(controller?.mode == .full && controller?.firstLaunch == true, "welcome opens by itself on the first launch")
            await walk()
            await rerunFromSettings()
            await importOnly()
            await lockedBrowser()
            await importEntryPoints()
            await bridgeIsWindowOnly()
            check(BrowserImport.keychainReads == 0, "the Keychain was never read")
            check(DefaultBrowser.isTestRun, "test runs can’t reach the real default-browser call")
        }

        // MARK: Launch rule

        func launchDecision() {
            typealias C = Onboarding.LaunchContext
            let fresh = C(background: false, headless: false, benchmark: false, ownDataFolder: false, requested: false, completedVersion: 0)
            var c = fresh
            check(Onboarding.shouldShowAtLaunch(fresh), "launch rule: first normal launch shows the welcome")
            c = fresh; c.background = true
            check(!Onboarding.shouldShowAtLaunch(c), "launch rule: never in background test runs")
            c = fresh; c.ownDataFolder = true
            check(!Onboarding.shouldShowAtLaunch(c), "launch rule: never in -KiteDataDir runs")
            c = fresh; c.headless = true; c.requested = true
            check(!Onboarding.shouldShowAtLaunch(c), "launch rule: never headless (agents), even when asked")
            c = fresh; c.benchmark = true
            check(!Onboarding.shouldShowAtLaunch(c), "launch rule: never in benchmarks")
            c = fresh; c.background = true; c.ownDataFolder = true; c.requested = true
            check(Onboarding.shouldShowAtLaunch(c), "launch rule: a test run that asks (-KiteOnboarding YES) gets it")
            c = fresh; c.completedVersion = Onboarding.version; c.requested = true
            check(!Onboarding.shouldShowAtLaunch(c), "launch rule: not again once completed")
            c = fresh; c.completedVersion = Onboarding.version - 1
            check(Onboarding.shouldShowAtLaunch(c), "launch rule: a newer welcome version shows once more")
        }

        func installFixtures() {
            let candidates = [LaunchArguments.string("KiteImportFixtures").map { URL(fileURLWithPath: $0) },
                              Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                                  .appendingPathComponent("Tests/Fixtures/Import"),
                              URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/Import")]
            guard let fixtures = candidates.compactMap({ $0 }).first(where: {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent("home/Library").path)
            }) else { check(false, "fixtures found (pass -KiteImportFixtures <dir>)"); return }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("KiteOnboardingSelfTest-\(UUID().uuidString)")
            self.temp = temp
            do {
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: fixtures.appendingPathComponent("home"), to: temp.appendingPathComponent("home"))
            } catch { check(false, "copy fixtures: \(error)"); return }
            BrowserImport.testRoot = temp.appendingPathComponent("home")
            BrowserImport.testSafeStorage = ["Chrome Safe Storage": "kite-test-chrome-safe-storage",
                                             "Brave Safe Storage": "kite-test-brave-safe-storage"]
            OnboardingSession.testOptions = { options in
                options.dataStore = .nonPersistent()   // cookies never reach the profile
                options.applySettings = false
            }
            DefaultBrowser.testIsDefault = false
            // The browser that opens links today: the import step offers it first, already chosen.
            OnboardingSession.testDefaultBrowserKey = "chrome"
            ImportPrompt.reset()
            // AI agents: copies go to a private pasteboard.
            AgentSetup.testPasteboard = NSPasteboard(name: NSPasteboard.Name("org.kite.onboarding-selftest.\(UUID().uuidString)"))
        }

        /// Clicks like a person who waits for the page: a button the page disabled while its last
        /// call is still out (`busy`, e.g. the system's default-browser request) ignores a click.
        func click(_ selector: String) async {
            await settle(selector)
            await controller?.run("document.querySelector('\(selector)').click()")
        }

        /// Waits (up to 5 s) until `selector` is there and enabled and the page has no call out.
        func settle(_ selector: String = "#primary") async {
            await wait(5) {
                await self.eval("""
                    (() => { const e = document.querySelector('\(selector)');
                      return !!e && !e.disabled && !e.closest('[inert]') && !document.querySelector('#secondary')?.disabled; })()
                    """) == "1"
            }
        }

        var overlay: OnboardingOverlay? { controller as? OnboardingOverlay }
        var browser: BrowserWindowController? { overlay?.browser ?? app.windows.first }

        var chromeAlpha: CGFloat { browser?.chrome.view.alphaValue ?? -1 }

        /// The setup's view covers the window and is in front of everything else in it.
        func overlayOnTop() -> Bool {
            guard let overlay, let content = overlay.window?.contentView else { return false }
            let subviews = content.subviews.filter { !$0.isHidden }
            let ok = subviews.last === overlay.container && overlay.container.frame == content.bounds
            if !ok { log.append("       window views: \(subviews.map { String(describing: type(of: $0)) })") }
            return ok
        }

        func walk() async {
            _ = await waitFor { $0["ready"] as? Bool == true }
            check(overlayOnTop(), "The welcome fills the browser window, above its chrome")
            check(chromeAlpha == 0, "The browser's chrome waits behind the welcome")
            let size = browser?.window?.frame.size ?? .zero
            check(size.width <= 1200 && size.height <= 720 && abs(size.width - size.height * 5 / 3) < 2,
                  "First launch uses a compact 5:3 window (\(size))")
            let sequence = (await page())["steps"] as? [String]
            check(sequence == ["welcome", "layout", "color", "import", "performance", "agents", "analytics"], "Setup order")
            if await eval("document.body.classList.contains('dawn')") == "1" {
                check(await eval("getComputedStyle(document.querySelector('#deck')).opacity") == "0", "Sunrise precedes the title")
                await shot("00-sunrise")
                await shot("00-midrise")
            }
            await wait(6) { await self.eval("getComputedStyle(document.querySelector('#deck')).opacity") == "1" }
            let centered = await eval("""
                (() => { const r = document.querySelector('section[data-step=welcome] h1').getBoundingClientRect();
                  return Math.abs(r.x + r.width / 2 - innerWidth / 2) < 1 && r.bottom < innerHeight * 0.39 &&
                    document.querySelector('.valley img').naturalWidth > 0; })()
                """)
            check(centered == "1", "Welcome is centered in the sky above the peaks")
            await shot("01-welcome")
            if await eval("!matchMedia('(prefers-reduced-motion: reduce)').matches") == "1" {
                let river = "document.querySelector('.valley .river').toDataURL()"
                let first = await eval(river)
                await sleep(0.25)
                let second = await eval(river)
                check(!first.isEmpty && first != second, "The river keeps flowing after the title appears")
            }
            // Simulate WebKit suspending frame callbacks while a window is occluded.
            if let web = controller?.webView {
                let script = WKUserScript(source: "window.requestAnimationFrame = () => 0; window.suspendedFrames = true;",
                                          injectionTime: .atDocumentStart, forMainFrameOnly: true)
                web.configuration.userContentController.addUserScript(script)
                web.reload()
                let usable = await wait(6) {
                    await self.eval("Boolean(window.suspendedFrames && window.KiteWelcome?.state().ready && !document.querySelector('#primary').disabled && getComputedStyle(document.querySelector('#deck')).opacity === '1')") == "1"
                }
                check(usable, "Welcome stays visible and usable with frame callbacks suspended")
                web.configuration.userContentController.removeAllUserScripts()
            }
            check(!Onboarding.hasAcceptedTerms, "Opening setup does not accept terms")
            await click("#termsLink")
            _ = await waitFor { $0["termsOpen"] as? Bool == true }
            let legal = await eval("document.querySelector('#legalBody').textContent")
            check(legal.contains("copyright") && legal.contains("mandatory consumer") && legal.contains("Privacy Notice"), "Terms and privacy available before accepting")
            await click("#closeLegal")
            await click("#privacyLink")
            _ = await waitFor { $0["termsOpen"] as? Bool == true }
            check(!Onboarding.hasAcceptedTerms, "Reading the privacy notice does not accept terms")
            await click("#closeLegal")
            // ⌘W closes the setup, not the tab or the window behind it.
            let browserWindow = browser?.window
            if let window = browserWindow as? BrowserWindow,
               let commandW = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                               context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13) {
                _ = window.performKeyEquivalent(with: commandW)
            }
            await wait { self.controller == nil }
            check(controller == nil && browserWindow != nil && app.windows.contains { $0.window === browserWindow }, "⌘W closes the setup and keeps the browser window open")
            check(chromeAlpha == 1, "…and the browser is back as it was")
            check(!Onboarding.hasAcceptedTerms && !Onboarding.isCompleted, "Dismissal does not record agreement")
            check(!Onboarding.shouldShowAtLaunch(.current), "Dismissed setup stays dismissed on the next launch")
            Onboarding.show()
            _ = await waitFor { $0["ready"] as? Bool == true }
            check(overlay?.browser?.window === browserWindow, "Setup opens again in the same browser window")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "layout" }
            let entrance = await eval("document.querySelector('section[data-step=layout] h1').getAnimations()[0]?.effect.getKeyframes()[0].transform")
            check(entrance.contains("translateX(") && !entrance.contains("translateX(-") || Motion.reduceMotion,
                  "Continue brings the layout heading in from the right (\(entrance))")
            check(await eval("getComputedStyle(document.querySelector('.valley .river')).display") == "none", "The river stops on Continue")
            if let shots, let host = controller {
                await sleep(0.17)
                _ = await host.snapshot(to: shots.appendingPathComponent("01-slide-\(appearance).png"))
            }
            check(Onboarding.hasAcceptedTerms && UserDefaults.standard.object(forKey: "acceptedTermsDate") is Date, "Continue records the dated terms revision")
            let layouts = await eval("[...document.querySelectorAll('#layouts .choice')].map(e => e.dataset.id + ':' + e.getAttribute('aria-checked')).join()")
            check(Preferences.shared.interface == .arc && layouts == "arc:true,brave:false", "A new install starts in the Vertical layout (\(layouts))")
            let demo = await eval("document.querySelector('#demo').dataset.layout")
            check(demo == "left" && chromeAlpha == 0, "Sample tabs replace the real browser in the preview")
            // Measure the side picker relative to the layout cards.
            let rowRect = """
                (() => { const r = document.querySelector('#sideRow').getBoundingClientRect(), s = document.querySelector('#layouts').getBoundingClientRect();
                  return [r.x - s.x, r.y - s.bottom, r.width, r.height, s.height].map(Math.round).join(); })()
                """
            let sideRow = await eval(rowRect)
            let sides = await eval("[...document.querySelectorAll('#sidebarSide button')].map(e => e.dataset.id + ':' + e.getAttribute('aria-checked')).join()")
            let sideShown = await eval("getComputedStyle(document.querySelector('#sideRow')).visibility")
            check(sides == "left:true,right:false" && sideShown == "visible",
                  "Vertical offers the sidebar on the left or the right, left first (\(sides))")
            await click(".choice[data-id=brave]")
            await wait { Preferences.shared.interface == .brave }
            await wait(3) { self.browser?.chrome is BraveChrome && self.chromeAlpha == 0 }
            check(Preferences.shared.interface == .brave && browser?.chrome is BraveChrome, "Horizontal layout applied to the browser behind")
            let horizontal = await eval("document.querySelector('#demo').dataset.layout")
            check(horizontal == "top" && chromeAlpha == 0 && overlayOnTop(), "The demo moves its tabs to the top")
            let sideHidden = await eval("getComputedStyle(document.querySelector('#sideRow')).visibility")
            let sideRowNow = await eval(rowRect)
            check(sideHidden == "hidden" && sideRowNow == sideRow,
                  "Horizontal hides the sidebar side and keeps its room (nothing moves) (\(sideHidden), \(sideRowNow) was \(sideRow))")
            await shot("02-layout-horizontal")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "color" }
            let forward = await eval("document.querySelector('section[data-step=color] h1').getAnimations()[0]?.effect.getKeyframes()[0].transform")
            check(forward.contains("translateX(") && !forward.contains("translateX(-") || Motion.reduceMotion, "Forward transition enters from the right (\(forward))")
            await click("#colors [data-id=space]")
            await click(".swatch[data-id=teal]")
            await wait { (self.browser?.chrome as? BraveChrome)?.palette.tint == .teal }
            check((browser?.chrome as? BraveChrome)?.palette.tint == .teal, "Horizontal fixed tint")
            await shot("03-horizontal-fixed")
            await click("#colors [data-id=page]")
            await wait { Preferences.shared.arcColorfulSidebar }
            check(Preferences.shared.arcColorfulSidebar, "Horizontal adaptive color")
            await click("#colors [data-id=neutral]")
            await wait { !Preferences.shared.arcColorfulSidebar && Preferences.shared.horizontalTint == .gray }
            check(!Preferences.shared.arcColorfulSidebar && Preferences.shared.horizontalTint == .gray, "Horizontal neutral")
            await click("#back")
            let reverse = await eval("document.querySelector('section[data-step=layout] h1').getAnimations()[0]?.effect.getKeyframes()[0].transform")
            check(reverse.contains("translateX(-") || Motion.reduceMotion, "Back transition enters from the left (\(reverse))")
            await click(".choice[data-id=arc]")
            await wait { Preferences.shared.interface == .arc }
            await wait(3) { self.browser?.chrome is ArcChrome && self.chromeAlpha == 0 }
            check(Preferences.shared.interface == .arc && browser?.chrome is ArcChrome, "Vertical layout applied")
            await click("#sidebarSide [data-id=right]")
            await wait(3) { (self.browser?.chrome as? ArcChrome)?.sidebarOnRight == true }
            let mirroredPreview = await eval("!!document.querySelector('#layouts .mini.vertical.right') && document.querySelector('#demo').dataset.layout === 'right'")
            check(Preferences.shared.arcSidebarOnRight && (browser?.chrome as? ArcChrome)?.sidebarOnRight == true && chromeAlpha == 0
                  && mirroredPreview == "1",
                  "The demo and browser both put the sidebar on the right")
            await shot("02-layout-right")
            await click("#sidebarSide [data-id=left]")
            await wait(3) { (self.browser?.chrome as? ArcChrome)?.sidebarOnRight == false }
            check(!Preferences.shared.arcSidebarOnRight && (browser?.chrome as? ArcChrome)?.sidebarOnRight == false, "…and back on the left")
            await shot("02-layout")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "color" }
            await click("#colors [data-id=page]")
            await wait { Preferences.shared.arcSidebarColor == .page }
            check(Preferences.shared.arcSidebarColor == .page, "Vertical adaptive color")
            await shot("03-adaptive")
            if await eval("!matchMedia('(prefers-reduced-motion: reduce)').matches") == "1" {
                let first = await eval("document.querySelector('#demo').dataset.tab")
                let changes = await wait(5) { await self.eval("document.querySelector('#demo').dataset.tab") != first }
                check(changes, "The animated demo switches sample tabs")
                await shot("03-next-tab")
                let weather = await wait(5) { await self.eval("document.querySelector('#demo').dataset.tab") == "weather" }
                check(weather, "The demo reaches the weather tab")
                await shot("03-weather")
            }
            await click("#colors [data-id=space]")
            let swatches = await eval("document.querySelectorAll('#swatches .swatch').length")
            check(Int(swatches) == SpaceColor.allCases.count - 1, "The space color page offers the fixed palette (\(swatches))")
            await click(".swatch[data-id=blue]")
            await wait { self.browser?.model.currentSpace.color == .blue }
            check(browser?.model.currentSpace.color == .blue && (browser?.chrome as? ArcChrome)?.spaceColor == .blue && chromeAlpha == 0,
                  "Space color applied to the hidden sidebar")
            let fixed = await eval("document.querySelector('#demo').dataset.color === 'space' && document.querySelector('#demo').style.getPropertyValue('--fixed') === document.querySelector('.swatch[data-id=blue]').style.getPropertyValue('--c')")
            check(fixed == "1", "The demo uses the chosen fixed color")
            await shot("03-color")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "import" }
            await wait(2) { self.chromeAlpha == 0 }
            check(chromeAlpha == 0, "The browser stays hidden during import")
            await wait { (await self.eval("!!document.querySelector('[data-id=chrome]')")) == "1" }
            check(controller?.session.scans == 0, "Chooser does not read profile databases")
            let only = await eval("[...document.querySelectorAll('#importBody .choice')].map(e => e.dataset.id + ':' + e.getAttribute('aria-checked')).join()")
            check(only.hasPrefix("chrome:true,") && only.contains(":false"), "Current browser selected alongside alternatives (\(only))")
            await shot("04-browsers")
            await click("#importBody [data-id=brave]")
            check((await page())["browser"] as? String == "brave" && controller?.session.scans == 0, "Switching sources changes the choice without reading profiles")
            await click("#importBody [data-id=chrome]")
            await click("#primary")
            _ = await waitFor { $0["importState"] as? String == "access" }
            await shot("05-access")
            var calls = 0
            OnboardingSession.testFolderChoice = { [weak self] panel, folder in
                calls += 1
                self?.check(panel.directoryURL?.standardizedFileURL.path == folder.standardizedFileURL.path && panel.canChooseDirectories && !panel.canChooseFiles && !panel.allowsMultipleSelection && panel.prompt == "Allow Access", "Native panel points at the selected browser only")
                return calls == 1 ? nil : calls == 2 ? folder.deletingLastPathComponent() : folder
            }
            await click("#primary")
            await wait { calls == 1 }
            check(controller?.session.scans == 0, "Cancel leaves source data untouched")
            await click("#primary")
            await wait { calls == 2 }
            check(controller?.session.scans == 0, "A different folder is rejected")
            await click("#primary")
            let review = await waitFor { $0["importState"] as? String == "review" }
            check((review["selected"] as? [String])?.count == 2, "Both authorized Chrome profiles offered")
            let cards = await eval("[...document.querySelectorAll('#importBody .choice[role=checkbox]')].map(e => e.getAttribute('aria-checked')).join()")
            check(cards == "true,true", "Each profile is a card the user can pick (\(cards))")
            await shot("06-profiles")
            // Observe the fixture import even when it finishes between two polls.
            await controller?.run("""
                window.sawProgress = false;
                const observer = new MutationObserver(() => {
                  if (document.querySelector('#transfer[aria-valuenow]') && document.querySelector('#importLead[role=status]').textContent &&
                      document.querySelector('.result.reading')) {
                    window.sawProgress = true;
                    observer.disconnect();
                  }
                });
                observer.observe(document.querySelector('#importBody'), {subtree: true, childList: true, attributes: true});
                """)
            await click("#primary")
            _ = await waitFor(30) { $0["importState"] as? String == "done" }
            check(await eval("window.sawProgress") == "1", "Import shows the current category, status and progress")
            let results = controller?.session.lastReport?.results ?? []
            check(results.count == 2 && results.contains { $0.imported.contains { $0.1 > 0 } }, "Fixture data imported from selected profiles")
            check(browser?.model.favorites.isEmpty == true, "Setup's import adds no favorites")
            await shot("07-results")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "performance" }
            await wait { (await self.page())["pending"] as? Bool == false }
            check(Preferences.shared.performanceMode == .performance, "A new install starts in Performance")
            let modes = await eval("[...document.querySelectorAll('#modes button')].map(e => e.dataset.id + ':' + e.getAttribute('aria-checked')).join()")
            check(modes == "efficiency:false,balanced:false,performance:true", "Three performance modes on one control (\(modes))")
            check(await eval("document.querySelectorAll('#modes .symbol').length === 3 && document.querySelector('#modes [data-id=performance] .badge').textContent === 'Recommended'") == "1",
                  "Only Performance is recommended and each mode has an icon")
            // Quick clicks: the last one wins, every time.
            await click("#modes [data-id=efficiency]")
            await click("#modes [data-id=balanced]")
            await wait { (await self.page())["pending"] as? Bool == false && Preferences.shared.performanceMode == .balanced }
            let chosenMode = await eval("document.querySelector('#modes [aria-checked=true]').dataset.id")
            check(Preferences.shared.performanceMode == .balanced && chosenMode == "balanced",
                  "Balanced mode applied (selected \(chosenMode), saved \(Preferences.shared.performanceMode.rawValue))")
            await click("#modes [data-id=efficiency]")
            await click("#modes [data-id=performance]")
            await wait { (await self.page())["pending"] as? Bool == false && Preferences.shared.performanceMode == .performance }
            check(Preferences.shared.performanceMode == .performance, "Performance mode applied")
            await shot("08-performance")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "agents" }
            await shot("09-agents-off")
            if await eval("document.querySelector('#agentEnabled').checked") != "1" { await click("#agentEnabled") }
            await wait { (await self.eval("document.querySelector('#copyPrompt').disabled")) == "0" }
            await shot("09-agents-enabled")
            await click("#copyPrompt")
            await wait { AgentSetup.testPasteboard?.string(forType: .string) == AgentGuide.setupPrompt }
            check(AgentSetup.testPasteboard?.string(forType: .string) == AgentGuide.setupPrompt, "Agent setup prompt copied to the private test pasteboard")
            let guide = (try? String(contentsOf: AgentGuide.fileURL, encoding: .utf8)) ?? ""
            // Measured as a real install says it: the test's data folder (a long temporary path
            // when TMPDIR is long) would otherwise decide the length.
            let testFolder = (AgentGuide.fileURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            let shipped = AgentGuide.setupPrompt.replacingOccurrences(of: testFolder, with: "~/Library/Application Support/Kite")
            check(shipped.contains("AGENTS.md") && shipped.count < 200, "The copied prompt is one short pointer to AGENTS.md")
            check(["Ad blocking", "Video download", "Preloading", "Lightweight", "list_windows"].allSatisfy(guide.contains),
                  "AGENTS.md tells the agent to connect, then walk the user through Kite's features")
            await shot("09-agents")
            await click("#primary")
            _ = await waitFor { $0["step"] as? String == "analytics" }
            await shot("10-analytics")
            let telShown = await eval("document.querySelector('#shareTelemetry').checked")
            check(telShown == "1" && !ImproveKite.shared.isEnabled, "Sharing is preselected, and nothing is shared before setup is finished")
            // One run leaves it on, the other switches it off.
            let keeps = LaunchArguments.string("KiteAppearance") != "dark"
            if !keeps {
                await click("#shareTelemetry")
                await wait { UserDefaults.standard.object(forKey: ImproveKite.telemetryKey) != nil }
                check((await eval("document.querySelector('#shareTelemetry').checked")) == "0", "Switched off, it stays off on the page")
            }
            let lastButton = await eval("document.querySelector('#primary').textContent")
            check(lastButton == "Start browsing", "The last page starts browsing (\(lastButton))")
            let reveal = overlay
            let model = browser?.model
            let started = Date()
            await click("#primary")
            await wait { reveal?.isRevealing == true }
            check(reveal?.isRevealing == true, "Start browsing begins the reveal")
            if let window = browser?.window, let shots {
                await sleep(0.25)
                _ = Self.capture(window, to: shots.appendingPathComponent("11-reveal-\(appearance).png"))
            }
            await wait(5) { self.controller == nil }
            let took = Date().timeIntervalSince(started)
            check(controller == nil && took < 3, "The reveal completes and the welcome is gone (\(String(format: "%.2f", took)) s)")
            check(model?.favorites.isEmpty == true, "Finishing does not create favorites")
            check(chromeAlpha == 1 && browser?.chrome.view.layer?.animationKeys()?.isEmpty != false,
                  "The browser is in place, nothing left mid-animation")
            check(browser?.model.currentSpace.color == .blue, "The space keeps the color picked in setup")
            check(Onboarding.isCompleted, "Full setup completed")
            check(ImproveKite.shared.isEnabled == keeps, keeps ? "Start browsing with the switch on: sharing is on" : "…and off after setup")
            if let window = browser?.window, let shots {
                await sleep(0.4)
                _ = Self.capture(window, to: shots.appendingPathComponent("12-after-\(appearance).png"))
            }
        }

        /// Settings ▸ Run setup again… (from the settings page itself) brings the welcome back
        /// over the window; Esc on its first page closes it.
        func rerunFromSettings() async {
            guard let controller = browser else { return }
            let tab = controller.model.newTab(url: URL(string: "kite://settings"))
            await wait(10) { tab.webView?.isLoading == false && tab.webView?.url?.host == "settings" }
            guard let web = tab.webView else { check(false, "settings tab loaded"); return }
            _ = try? await web.callAsyncJavaScript("await kite.call('welcome.show'); return true", arguments: [:], in: nil, contentWorld: .page)
            let state = await waitFor { $0["ready"] as? Bool == true }
            check(overlay?.browser === controller && state["step"] as? String == "welcome", "Settings ▸ Run setup again… opens the welcome over the window")
            await tour()
            await key("Escape")
            await wait(3) { self.controller == nil }
            check(self.controller == nil && Onboarding.isCompleted && chromeAlpha == 1, "Esc on the first page closes it again")
            controller.model.close(tab)
        }

        /// Every page at real size in both layouts, a wide and a narrow window (design review).
        func tour() async {
            guard shots != nil, let window = browser?.window else { return }
            let original = window.frame.size
            let interface = Preferences.shared.interface
            await click("#primary")   // terms already accepted: on to the layout page
            _ = await waitFor { $0["step"] as? String == "layout" }
            for (label, size) in [("wide", NSSize(width: 1600, height: 1000)), ("narrow", NSSize(width: 760, height: 560))] {
                window.setContentSize(size)
                for layout in [Interface.arc, .brave] {
                    Preferences.shared.interface = layout
                    for page in ["welcome", "layout", "color", "import", "performance", "agents", "analytics"] {
                        await controller?.run("KiteWelcome.go('\(page)')")
                        _ = await waitFor { $0["step"] as? String == page }
                        await shot("tour-\(label)-\(layout == .arc ? "vertical" : "horizontal")-\(page)")
                        if page == "import", layout == .arc {
                            // Many browsers on one Mac: the list gets a search field and scrolls.
                            await controller?.run("""
                                picked = null; phase = 'pick';
                                browsers = browsers.concat(['Vivaldi', 'Opera', 'Opera GX', 'Helium', 'Comet', 'Orion', 'DuckDuckGo', 'Floorp', 'LibreWolf']
                                  .map(name => ({ key: name.toLowerCase().replace(/ /g, '-'), name })));
                                renderImport();
                                """)
                            let field = await eval("!!document.querySelector('#importBody .filter')")
                            check(field == "1" || field == "true", "A long list of browsers gets a search field (\(label))")
                            await shot("tour-\(label)-vertical-import-long")
                            await controller?.run("browsers = browsers.slice(0, browsers.length - 9); renderImport()")
                        }
                    }
                }
            }
            window.setContentSize(NSSize(width: 700, height: 520))
            for page in ["layout", "color", "agents"] {
                await controller?.run("KiteWelcome.go('\(page)')")
                await shot("compact-\(page)")
            }
            window.setContentSize(NSSize(width: 500, height: 360))
            for page in ["welcome", "layout", "color", "import", "performance", "agents"] {
                await controller?.run("KiteWelcome.go('\(page)')")
                await shot("minimum-\(page)")
            }
            Preferences.shared.interface = interface
            window.setContentSize(original)
            await controller?.run("KiteWelcome.go('layout')")
            _ = await waitFor { $0["step"] as? String == "layout" }
            await controller?.run("KiteWelcome.go('welcome')")
            _ = await waitFor { $0["step"] as? String == "welcome" }
        }

        func menuItem(_ title: String, in menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.title == title { return item }
                if let found = menuItem(title, in: item.submenu) { return found }
            }
            return nil
        }

        func importOnly() async {
            guard let menu = menuItem("Import From", in: NSApp.mainMenu)?.submenu else { check(false,"File import menu exists"); return }
            menu.delegate?.menuNeedsUpdate?(menu)
            guard let brave = menu.items.first(where: { $0.title == "Brave…" }), let action = brave.action else { check(false,"Brave import menu entry exists"); return }
            NSApp.sendAction(action, to: brave.target, from: brave)
            let state = await waitFor { $0["ready"] as? Bool == true && $0["browser"] as? String == "brave" }
            check(state["steps"] as? [String] == ["import"], "Standalone import honors the menu's preselection")
            OnboardingSession.testFolderChoice = { _, folder in folder }
            await click("#primary")
            _ = await waitFor { $0["importState"] as? String == "access" }
            await click("#primary")
            let finished = await waitFor(20) { $0["importState"] as? String == "done" }
            check(finished["importState"] as? String == "done", "Single-profile import completes after one folder approval")
            await click("#primary")
            await wait { self.controller == nil }
        }

        /// macOS 27 lets only Chrome itself and apps with Full Disk Access open Chrome's data
        /// folder (here: a folder nobody may open). Setup explains it, offers the Full Disk
        /// Access settings and the HTML file, and "Try again" scans without another panel.
        func lockedBrowser() async {
            guard let temp else { return }
            let folder = temp.appendingPathComponent("home/Library/Application Support/Google/Chrome")
            let fm = FileManager.default
            try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
            Onboarding.showImport(browser: "chrome")
            _ = await waitFor { $0["ready"] as? Bool == true && $0["browser"] as? String == "chrome" }
            var panels = 0
            OnboardingSession.testFolderChoice = { _, folder in panels += 1; return folder }
            await click("#primary")
            _ = await waitFor { $0["importState"] as? String == "access" }
            await click("#primary")
            _ = await waitFor { $0["importState"] as? String == "blocked" }
            let title = await eval("document.querySelector('#importTitle').textContent")
            check(title.contains("macOS is protecting Google Chrome"), "Locked Chrome folder: macOS protection explained (\(title))")
            await shot("11-locked-chrome")
            let requests = controller?.session.fullDiskAccessRequests ?? 0
            await controller?.run("[...document.querySelectorAll('#importBody button')].find(b => b.textContent.includes('Full Disk Access')).click()")
            await wait { (self.controller?.session.fullDiskAccessRequests ?? 0) > requests }
            check((controller?.session.fullDiskAccessRequests ?? 0) == requests + 1, "…with a button to the Full Disk Access settings")
            let html = await eval("[...document.querySelectorAll('#importBody button')].some(b => b.textContent.includes('Bookmarks HTML'))")
            check(html == "1" || html == "true", "…and the bookmarks HTML file")
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)   // access granted
            await click("#primary")
            let after = await waitFor(20) { ["review", "done"].contains($0["importState"] as? String ?? "") }
            check(["review", "done"].contains(after["importState"] as? String ?? "") && panels == 1,
                  "Try again reads Chrome without another folder panel")
            controller?.closeNow()
            await wait { self.controller == nil }
        }

        func importEntryPoints() async {
            ImportPrompt.reset()
            check(ImportPrompt.wantsCard && ImportPrompt.suggestedBrowser() != nil, "new-tab card offered while nothing was imported")
            check(ImportPrompt.card(private: true) == nil, "no card in private windows")
            if let controller = app.windows.first {
                let page = BraveNewTabPage(controller: controller)
                ImportPrompt.attach(to: page, isPrivate: false)
                check(page.subviews.contains { $0 is ImportPromptCard }, "Brave’s new-tab page shows the import card")
                // The card keeps 24 pt from either edge and stays readable in a 500 pt window.
                for width in [500.0, 1100.0] {
                    page.frame = NSRect(x: 0, y: 0, width: width, height: 600)
                    page.layoutSubtreeIfNeeded()
                    let card = page.subviews.first { $0 is ImportPromptCard }?.frame ?? .zero
                    let expected = min(400, width - 48)
                    check(abs(card.width - expected) < 1 && card.minX >= 23.5 && abs(card.maxX - (width - 24)) < 1,
                          "new-tab import card at \(Int(width)) pt: \(Int(card.width)) pt wide, 24 pt from the edges")
                }
                await render(page, "8-ntp-card-brave")
                let commands = controller.commandSuggestions(matching: "import").map(\.title)
                check(commands.contains("Import Browser Data…") && commands.contains("Import from Brave…"),
                      "command bar: Import Browser Data… and Import from <browser>… (\(commands))")
                ImportPrompt.dismiss()
                check(!page.subviews.contains { $0 is ImportPromptCard } && !ImportPrompt.wantsCard, "dismissing the card removes it for good")
            }
            ImportPrompt.reset()
            ImportPrompt.markImported()
            check(!ImportPrompt.wantsCard, "an import hides the card too")
        }

        /// `onboarding.*` works only from the welcome window, never from a tab.
        func bridgeIsWindowOnly() async {
            guard let controller = app.windows.first else { return }
            let tab = controller.model.newTab(url: URL(string: "kite://settings"))
            await wait(10) { tab.webView?.isLoading == false && tab.webView?.url?.host == "settings" }
            guard let webView = tab.webView else { check(false, "settings tab loaded"); return }
            let result: String = await withCheckedContinuation { continuation in
                webView.callAsyncJavaScript("try { await kite.call('onboarding.finish'); return 'allowed' } catch (e) { return String(e.message || e) }",
                                            arguments: [:], in: nil, in: .page) { result in
                    continuation.resume(returning: (try? result.get()) as? String ?? "error")
                }
            }
            check(result.contains("forbidden"), "a tab can’t use the welcome’s commands (\(result))")
            let legal = controller.model.newTab(url: URL(string: "kite://terms"))
            let legalLoaded = await wait(5) {
                guard let web = legal.webView else { return false }
                let valid = try? await web.evaluateJavaScript("document.querySelector('#privacy') !== null && document.querySelectorAll('.publisher dd').length === 3 && document.querySelectorAll('.publisher dd:empty').length === 0")
                return valid as? Bool == true
            }
            check(legalLoaded, "Legal page opens outside setup with all three publisher fields filled")
            let other = controller.model.newTab(url: URL(string: "kite://welcome"))
            await sleep(1.5)
            let title: String = await withCheckedContinuation { continuation in
                guard let view = other.webView else { continuation.resume(returning: ""); return }
                view.evaluateJavaScript("document.title") { value, _ in continuation.resume(returning: value as? String ?? "") }
            }
            let welcome = title.contains("Welcome") ? "loaded" : "refused"
            check(welcome == "refused", "kite://welcome isn’t served to tabs (\(welcome))")
        }

        /// A native view as it looks in a 1100 × 700 window (design review of the new-tab cards).
        func render(_ view: NSView, _ name: String) async {
            guard let shots else { return }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
            view.frame = window.contentLayoutRect
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            await sleep(0.6)   // wallpaper, favicons
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            let file = shots.appendingPathComponent("\(name)-\(appearance).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: file)
            log.append("       screenshot \(file.path)")
            window.contentView = nil
            window.close()
        }

        // MARK: Second launch

        func secondLaunch() async {
            await sleep(2.5)   // past the deferred launch services
            check(controller == nil, "second launch: the welcome does not open again")
            check(Onboarding.isCompleted, "second launch: completed flag still set")
            guard let item = menuItem("Welcome to Kite…", in: NSApp.mainMenu), let action = item.action else {
                check(false, "App menu has Welcome to Kite…"); return
            }
            NSApp.sendAction(action, to: item.target, from: item)
            let state = await waitFor { $0["ready"] as? Bool == true }
            check(state["step"] as? String == "welcome" && overlay?.browser?.window === app.windows.first?.window,
                  "second launch: re-open from the App menu works, over the browser window")
            if let web = controller?.webView {
                let script = WKUserScript(source: """
                    const originalMatch = window.matchMedia.bind(window);
                    window.matchMedia = query => originalMatch(query.includes('prefers-reduced-motion') ? 'all' : query);
                    window.testReduced = true;
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true)
                web.configuration.userContentController.addUserScript(script)
                web.reload()
                let skips = await wait(5) {
                    await self.eval("Boolean(window.testReduced && window.KiteWelcome?.state().interactive && !document.body.classList.contains('dawn'))") == "1"
                }
                check(skips, "Reduce Motion skips the sunrise")
            }
            await key("Escape")
            await wait(3) { self.controller == nil }
            check(controller == nil, "Esc on the first step closes it")
        }
    }
}
#endif

#if DEBUG
/// Normal-launch check (not a background test run: Dock icon, real menu bar):
///   open -g -n --env KITE_ONBOARDING_PROBE=1 --stdout <file> build/Kite.app --args -KiteDataDir <dir> -KiteOnboarding YES
/// Prints "ONBOARDING PROBE: …" lines: the window as shown, Return sent as a real key
/// event to the window, the next page, then ⌘W. Never
/// activates the app; only Kite's own window gets the events.
@MainActor
enum OnboardingProbe {
    private static var started = false

    static func startIfRequested(_ controller: OnboardingHost) {
        guard !started, !AppDelegate.isBackground, ProcessInfo.processInfo.environment["KITE_ONBOARDING_PROBE"] != nil else { return }
        started = true
        Task { @MainActor in await run(controller) }
    }

    private static func say(_ text: String) { print("ONBOARDING PROBE: " + text); fflush(stdout) }

    private static func wait(_ seconds: Double, _ condition: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await condition()
    }

    private static func key(_ window: NSWindow, _ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    private static func run(_ controller: OnboardingHost) async {
        guard let window = controller.window else { say("FAIL no window"); return }
        _ = await wait(10) { (await controller.pageState())["interactive"] as? Bool == true }
        let state = await controller.pageState()
        let appMenu = NSApp.mainMenu?.items.first?.submenu
        say("shown visible=\(window.isVisible) onScreen=\(window.screen != nil) frame=\(NSStringFromRect(window.frame)) title=\(window.title) "
            + "closeButton=\(window.standardWindowButton(.closeButton)?.isHidden == false) appActive=\(NSApp.isActive) "
            + "step=\(state["step"] as? String ?? "?") steps=\(state["steps"] as? [String] ?? [])")
        say("menu items=\(NSApp.mainMenu?.items.map(\.title) ?? []) welcomeItem=\(appMenu?.items.contains { $0.title == "Welcome to Kite…" } ?? false)")
        // Return, as a real key event into the welcome window.
        if let down = key(window, "\r", code: 36) { window.sendEvent(down) }
        let moved = await wait(4) { (await controller.pageState())["step"] as? String == "layout" }
        say("\(moved ? "ok" : "FAIL") Return continues (step=\((await controller.pageState())["step"] as? String ?? "?"))")
        await controller.run("document.querySelector('#primary').click()")
        let progressed = await wait(4) { (await controller.pageState())["step"] as? String != "layout" }
        say("\(progressed ? "ok" : "FAIL") advanced past the layout page")
        // ⌘W closes the welcome (the window's own key equivalent, as AppKit routes it to the key window).
        if let close = key(window, "w", code: 13, flags: .command) { _ = window.performKeyEquivalent(with: close) }
        let closed = await wait(3) { Onboarding.current == nil }
        say("\(closed ? "ok" : "FAIL") ⌘W closes it; completed=\(Onboarding.isCompleted)")
        say("done")
    }
}
#endif
