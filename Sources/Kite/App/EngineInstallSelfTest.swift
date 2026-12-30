#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of the Chromium engine's installer, store, probe, bundle clone, updater and settings
/// page (docs/chromium-engine.md, "Testing the installer"). No network: it installs from local zips made
/// by scripts/engine-fixture.sh from a copy of an installed Ardia.app.
///
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -agentAPIEnabled NO -KiteMuteAll YES
///        -KiteEngineInstallSelfTest YES -KiteEngineFixture <ardia-fixture.zip> -KiteEngineTamperedFixture <ardia-tampered.zip>
///        [-KiteEngineShotDir <dir>]   also saves screenshots of Settings ▸ Browser engine
/// Prints "ENGINE INSTALL SELFTEST: n passed, m failed" and quits.
@MainActor
enum EngineInstallSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteEngineInstallSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print("ENGINE INSTALL SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        let fm = FileManager.default
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  note \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.05) }
            return condition()
        }

        var installer: EngineInstaller { EngineInstaller.shared }

        func run() async {
            guard let fixturePath = LaunchArguments.string("KiteEngineFixture") else {
                check(false, "-KiteEngineFixture <zip> given (scripts/engine-fixture.sh)")
                return
            }
            let fixture = URL(fileURLWithPath: fixturePath)
            let tampered = LaunchArguments.string("KiteEngineTamperedFixture").map { URL(fileURLWithPath: $0) }
            // Never the user's profile: the engine store must be inside this run's data folder.
            func real(_ path: String) -> String {
                guard let resolved = realpath(path, nil) else { return path }
                defer { free(resolved) }
                return String(cString: resolved)
            }
            try? fm.createDirectory(at: EngineStore.root, withIntermediateDirectories: true)
            let dataDir = LaunchArguments.string("KiteDataDir").map(real) ?? "/nonexistent"
            let root = real(EngineStore.root.path)
            guard root.hasPrefix(dataDir + "/") else {
                check(false, "engine store inside the test's data folder", "\(root) not in \(dataDir)")
                return
            }
            check(true, "engine store inside the test's data folder")
            check(EngineMode.chosen == .webkit && !EngineStore.isInstalled, "fresh profile: WebKit, no engine")

            releaseParsing()
            await install(fixture)
            await probe()
            bundleClone()
            if let tampered { await refusesTampered(tampered) } else { check(false, "-KiteEngineTamperedFixture given") }
            await wrongChecksum(fixture)
            await cancel(fixture)
            await rollback(fixture)
            await updater(fixture)
            await page()
            pageCommands()
            uninstall()
        }

        // MARK: Releases

        func release(tag: String, prerelease: Bool = false, draft: Bool = false, assets: [[String: Any]]) -> Data {
            try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "prerelease": prerelease, "draft": draft, "assets": assets])
        }

        func asset(_ version: String, url: String? = nil, digest: String? = nil) -> [String: Any] {
            var out: [String: Any] = ["name": EngineRelease.assetName(for: version), "size": 197_128_729,
                                      "browser_download_url": url ?? "https://github.com/ardia-browser/ardia/releases/download/v\(version)/\(EngineRelease.assetName(for: version))"]
            if let digest { out["digest"] = digest }
            return out
        }

        func releaseParsing() {
            let sha = String(repeating: "ab", count: 32)
            let stable = try? EngineRelease.parse(release(tag: "v0.2.52", assets: [asset("0.2.52", digest: "sha256:" + sha),
                                                                                   ["name": "Ardia-0.2.52.dmg", "browser_download_url": "https://github.com/x"]]))
            check(stable?.version == "0.2.52" && stable?.sha256 == sha && stable?.size == 197_128_729
                  && stable?.zipURL.lastPathComponent == EngineRelease.assetName(for: "0.2.52"), "stable release: version, zip, size, digest")
            #if arch(arm64)
            check(EngineRelease.assetName(for: "0.2.52") == "Ardia-0.2.52.zip", "Apple Silicon zip name")
            #else
            check(EngineRelease.assetName(for: "0.2.52") == "Ardia-0.2.52-x86_64.zip", "Intel zip name")
            #endif
            let refused: [(String, Data)] = [
                ("prerelease", release(tag: "v0.2.53", prerelease: true, assets: [asset("0.2.53")])),
                ("draft", release(tag: "v0.2.53", draft: true, assets: [asset("0.2.53")])),
                ("nightly tag", release(tag: "v0.2.53-nightly.4", assets: [asset("0.2.53-nightly.4")])),
                ("engine-* tag", release(tag: "engine-159.0.1", assets: [asset("159.0.1")])),
                ("no Mac zip", release(tag: "v0.2.53", assets: [])),
                ("zip off GitHub", release(tag: "v0.2.53", assets: [asset("0.2.53", url: "https://evil.example/Ardia.zip")])),
                ("zip of another repo", release(tag: "v0.2.53", assets: [asset("0.2.53", url: "https://github.com/someone/ardia/releases/download/v0.2.53/x.zip")])),
                ("file: zip outside tests", release(tag: "v0.2.53", assets: [asset("0.2.53", url: "file:///tmp/x.zip")])),
                ("bad version", release(tag: "v../../x", assets: [asset("../../x")])),
            ]
            for (name, data) in refused { check((try? EngineRelease.parse(data)) == nil, "refused: \(name)") }
            check(EngineUpdater.isNewer("0.2.53", than: "0.2.52") && EngineUpdater.isNewer("0.10.0", than: "0.9.9")
                  && !EngineUpdater.isNewer("0.2.52", than: "0.2.52") && !EngineUpdater.isNewer("0.2.51", than: "0.2.52"), "version order")
        }

        // MARK: Install

        func sha(_ url: URL) -> String { (try? EngineVerifier.sha256(of: url)) ?? "" }

        func install(_ fixture: URL) async {
            let digest = sha(fixture)
            check(digest.count == 64, "fixture readable")
            let start = Date()
            let ok = await installer.install(EngineRelease(version: "0.2.52", zipURL: fixture, size: 0, sha256: digest))
            note(String(format: "install took %.1f s", Date().timeIntervalSince(start)))
            check(ok && installer.state.phase == .installed, "installs the fixture", installer.state.error ?? installer.state.phase.rawValue)
            check(EngineStore.active?.version == "0.2.52" && EngineStore.isInstalled, "active.json names it")
            let dir = EngineStore.directory(for: "0.2.52")
            let framework = dir.appendingPathComponent(EngineStore.frameworkName)
            check(fm.fileExists(atPath: framework.appendingPathComponent("Versions/Current/Helpers").path), "framework with its helpers extracted")
            check(EngineStore.uBlockDirectory != nil, "uBlock Origin extracted")
            let entries = (try? fm.contentsOfDirectory(atPath: dir.path).sorted()) ?? []
            check(entries == ["Chromium Framework.framework", "Extensions", "engine.json"], "only the framework and the extension", "\(entries)")
            let info = EngineStore.info(for: "0.2.52")
            check(info?.sha256 == digest && info?.chromiumVersion == EngineVerifier.chromiumVersion(of: framework)
                  && !(info?.chromiumVersion ?? "").isEmpty && info?.source == fixture.absoluteString, "engine.json: sha256, Chromium version, source",
                  "\(String(describing: info))")
            check(!fm.fileExists(atPath: EngineStore.stagingRoot.appendingPathComponent("0.2.52").path), "staging cleaned up")
            check((try? EngineVerifier.verifyFramework(at: framework)) != nil, "installed framework passes the full signature check")
        }

        func probe() async {
            let framework = EngineStore.directory(for: "0.2.52").appendingPathComponent(EngineStore.frameworkName)
            let good = await EngineProbe.probe(framework: framework)
            check(good.usable, "probe: the engine has every required method", "\(good.status) \(good.output)")
            let empty = fm.temporaryDirectory.appendingPathComponent("kite-engine-probe-\(UUID().uuidString).framework")
            try? fm.createDirectory(at: empty, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: empty) }
            let bad = await EngineProbe.probe(framework: empty)
            check(bad.status == EngineProbe.loadFailed, "probe: a folder without an engine fails (exit 2)", "\(bad.status) \(bad.output)")
        }

        func bundleClone() {
            let bundle = EngineStore.root.deletingLastPathComponent().appendingPathComponent("EngineTest.app", isDirectory: true)
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks", isDirectory: true)
            try? fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: bundle) }
            let source = EngineStore.directory(for: "0.2.52").appendingPathComponent(EngineStore.frameworkName)
            var start = Date()
            let first = EngineBundle.prepare(frameworks: frameworks, version: "0.2.52", source: source)
            let firstTime = Date().timeIntervalSince(start)
            let target = frameworks.appendingPathComponent(EngineStore.frameworkName)
            if case .failure(let reason) = first { check(false, "clones the engine into the bundle", reason.text) }
            else { check(fm.fileExists(atPath: target.appendingPathComponent("Versions/Current/Chromium Framework").path), "clones the engine into the bundle") }
            note(String(format: "clone + signature check took %.2f s", firstTime))
            check(firstTime < 3, "clone is fast (APFS)", "\(firstTime) s")
            let stamp = (try? String(contentsOf: frameworks.appendingPathComponent(EngineBundle.stampName), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            check(stamp == "0.2.52", "stamp names the version")
            check(!isSymlink(target), "a real folder, not a symlink")
            start = Date()
            let again = EngineBundle.prepare(frameworks: frameworks, version: "0.2.52", source: source)
            let againTime = Date().timeIntervalSince(start)
            if case .success = again { check(againTime < 0.5, "same version: no new clone, only the signature check", "\(againTime) s") }
            else { check(false, "same version: still prepared") }
            note(String(format: "second launch check took %.3f s", againTime))
            // A different stamp replaces the copy.
            try? "0.0.1\n".write(to: frameworks.appendingPathComponent(EngineBundle.stampName), atomically: true, encoding: .utf8)
            if case .success = EngineBundle.prepare(frameworks: frameworks, version: "0.2.52", source: source) {
                let leftovers = ((try? fm.contentsOfDirectory(atPath: frameworks.path)) ?? []).filter { $0.hasPrefix(".kite-engine-") && $0 != EngineBundle.stampName }
                check(leftovers.isEmpty, "another version is replaced, nothing left behind", "\(leftovers)")
            } else { check(false, "another version is replaced") }
            EngineBundle.remove(frameworks: frameworks)
            check(!fm.fileExists(atPath: target.path) && !fm.fileExists(atPath: frameworks.appendingPathComponent(EngineBundle.stampName).path),
                  "removeFromBundle takes it out")
            // A framework that isn't Ardia's is never put in place for loading.
            let readOnly = bundle.appendingPathComponent("Contents/ReadOnly", isDirectory: true)
            try? fm.createDirectory(at: readOnly, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
            if case .failure(let reason) = EngineBundle.prepare(frameworks: readOnly, version: "0.2.52", source: source) {
                check(reason.text.contains("writable"), "a bundle that isn't writable: nil with the reason", reason.text)
            } else { check(false, "a bundle that isn't writable: nil with the reason") }
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path)
        }

        func isSymlink(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true }

        func refusesTampered(_ tampered: URL) async {
            let ok = await installer.install(EngineRelease(version: "0.2.99", zipURL: tampered, size: 0, sha256: nil))
            check(!ok && installer.state.phase == .failed, "refuses an ad hoc re-signed framework", installer.state.phase.rawValue)
            check(installer.state.error?.contains("isn’t signed by Ardia") == true, "says it isn't Ardia's signature", installer.state.error ?? "")
            check(EngineStore.active?.version == "0.2.52" && !fm.fileExists(atPath: EngineStore.directory(for: "0.2.99").path),
                  "the installed engine stays active, nothing of the refused one is kept")
            // The launch-time check refuses it too (a tampered copy put straight into the store).
            let scratch = EngineStore.root.deletingLastPathComponent().appendingPathComponent("tampered-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: scratch) }
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", tampered.path, scratch.path]
            try? unzip.run()
            unzip.waitUntilExit()
            let framework = scratch.appendingPathComponent("Ardia.app/Contents/Frameworks/\(EngineStore.frameworkName)")
            let frameworks = scratch.appendingPathComponent("Bundle.app/Contents/Frameworks", isDirectory: true)
            if case .failure(let reason) = EngineBundle.prepare(frameworks: frameworks, version: "0.2.99", source: framework) {
                check(reason.text.contains("refused"), "launch check refuses a tampered framework", reason.text)
            } else { check(false, "launch check refuses a tampered framework") }
            check(!fm.fileExists(atPath: frameworks.appendingPathComponent(EngineStore.frameworkName).path), "the refused copy is taken out of the bundle")
        }

        func wrongChecksum(_ fixture: URL) async {
            let ok = await installer.install(EngineRelease(version: "0.2.98", zipURL: fixture, size: 0, sha256: String(repeating: "0", count: 64)))
            check(!ok && installer.state.error?.contains("checksum") == true, "refuses a download whose checksum differs", installer.state.error ?? "")
            check(EngineStore.active?.version == "0.2.52", "active engine unchanged")
            let empty = fm.temporaryDirectory.appendingPathComponent("kite-not-a-zip-\(UUID().uuidString).zip")
            try? Data("not a zip".utf8).write(to: empty)
            defer { try? fm.removeItem(at: empty) }
            let bad = await installer.install(zip: empty, version: "0.2.97")
            check(!bad && installer.state.phase == .failed, "refuses something that isn't a zip", installer.state.error ?? "")
        }

        func cancel(_ fixture: URL) async {
            let work = Task { await installer.install(zip: fixture, version: "0.2.96") }
            _ = await until(10) { installer.state.phase == .extracting || installer.state.phase == .verifying }
            installer.cancel()
            let ok = await work.value
            check(!ok && installer.state.phase == .cancelled, "cancel stops an install", installer.state.phase.rawValue)
            check(EngineStore.active?.version == "0.2.52" && !fm.fileExists(atPath: EngineStore.directory(for: "0.2.96").path),
                  "a cancelled install changes nothing")
            check(!fm.fileExists(atPath: EngineStore.stagingRoot.appendingPathComponent("0.2.96/unpacked").path), "cancel removes what was unpacked")
        }

        func rollback(_ fixture: URL) async {
            let ok = await installer.install(zip: fixture, version: "0.2.53")
            check(ok && EngineStore.active?.version == "0.2.53", "a second version becomes active", installer.state.error ?? "")
            check(Set(EngineStore.installedVersions) == ["0.2.52", "0.2.53"], "the previous version is kept until the new one started",
                  "\(EngineStore.installedVersions)")
            check(EngineStore.rollBack() == "0.2.52" && EngineStore.active?.version == "0.2.52", "rollBack goes back to the previous version")
            check(EngineStore.installedVersions == ["0.2.52"], "and deletes the failing one", "\(EngineStore.installedVersions)")
            check(EngineStore.rollBack() == nil && EngineStore.active?.version == "0.2.52", "nothing to roll back to: active stays")
            _ = await installer.install(zip: fixture, version: "0.2.53")
            EngineStore.confirmLaunched("0.2.52")   // the running (older) engine started while 0.2.53 is active
            check(Set(EngineStore.installedVersions) == ["0.2.52", "0.2.53"], "confirmLaunched keeps the active and the running version")
            EngineStore.confirmLaunched("0.2.53")
            check(EngineStore.installedVersions == ["0.2.53"], "confirmLaunched of the active version deletes the older ones",
                  "\(EngineStore.installedVersions)")
        }

        func updater(_ fixture: URL) async {
            let feed = EngineStore.root.appendingPathComponent("test-feed.json")
            defer { EngineRelease.testFeed = nil; try? fm.removeItem(at: feed) }
            EngineRelease.testFeed = feed
            let digest = sha(fixture)
            func write(_ tag: String, prerelease: Bool = false) {
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                try? release(tag: tag, prerelease: prerelease, assets: [asset(version, url: fixture.absoluteString, digest: "sha256:" + digest)]).write(to: feed)
            }
            write("v0.2.53")
            check(await EngineUpdater.shared.check(manual: false) == .upToDate("0.2.53"), "updater: same version is up to date")
            write("v0.2.50")
            check(await EngineUpdater.shared.check(manual: false) == .upToDate("0.2.53"), "updater: never goes back to an older release")
            write("v0.2.54-nightly.1")
            if case .failed = await EngineUpdater.shared.check(manual: false) { check(true, "updater: a nightly is refused") }
            else { check(false, "updater: a nightly is refused") }
            write("v0.2.54")
            let outcome = await EngineUpdater.shared.check(manual: false)
            check(outcome == .installed("0.2.54") && EngineStore.active?.version == "0.2.54", "updater: installs a newer stable release", "\(outcome)")
            check(Set(EngineStore.installedVersions) == ["0.2.53", "0.2.54"], "updater: keeps the previous version", "\(EngineStore.installedVersions)")
            check(installer.state.background, "updater installs are marked background")
            EngineStore.confirmLaunched("0.2.54")
        }

        // MARK: Settings page

        func page() async {
            guard let browser = app.frontController ?? app.windows.first ?? Optional(app.openWindow(model: BrowserModel(isPrivate: false))) else {
                check(false, "a background window for Settings ▸ Browser engine"); return
            }
            EngineMode.siteRules = ["maps.example.com": .webkit, "docs.example.org": .chromium]
            let tab = browser.model.newTab(url: URL(string: "kite://settings#engine"))
            browser.showSelectedTab()
            let webView = tab.makeWebView()
            defer { browser.model.close(tab) }
            func js(_ body: String) async -> Any? {
                try? await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
            }
            _ = await until(10) { !webView.isLoading && webView.url?.host == "settings" }
            var ready = false
            let end = Date().addingTimeInterval(8)
            while !ready, Date() < end {
                ready = (await js("return document.querySelector('#engineTitle').textContent.startsWith('Chromium')") as? Bool) == true
                if !ready { await sleep(0.1) }
            }
            check(ready, "page shows the installed Chromium version")
            check((await js("return document.querySelector('input[name=engineMode][value=webkit]').checked") as? Bool) == true, "page: WebKit chosen")
            check((await js("return document.querySelectorAll('#engineSites .engine-site:not(form)').length") as? Int) == 2, "page: the per-site list")
            check((await js("return document.querySelectorAll('#engineStreaming .chip').length") as? Int) == EngineMode.streamingSites.count, "page: the streaming list")
            check((await js("return !document.querySelector('#engineRemoveRow').hidden && !document.querySelector('#engineCheckRow').hidden") as? Bool) == true,
                  "page: check for updates and remove")
            // Picking Chromium (engine installed): the mode changes, the relaunch row says so.
            _ = await js("document.querySelector('input[name=engineMode][value=chromium]').click()")
            _ = await until(3) { EngineMode.chosen == .chromium }
            check(EngineMode.chosen == .chromium, "page: choosing Chromium sets the mode")
            await sleep(0.3)
            check((await js("return document.querySelector('#engineRunning').textContent") as? String)?.contains("until you relaunch") == true,
                  "page: relaunch to apply")
            _ = await js("document.querySelector('#engineSiteInput').value = 'https://News.Example.net/a'; document.querySelector('#engineAddSite').requestSubmit()")
            _ = await until(3) { EngineMode.siteRules["news.example.net"] != nil }
            check(EngineMode.siteRules["news.example.net"] == .webkit, "page: adds a site")
            await sleep(0.3)
            if let dir = LaunchArguments.string("KiteEngineShotDir") {
                _ = await js("document.activeElement && document.activeElement.blur()")
                for (name, dark, top) in [("engine-light-top", false, true), ("engine-light", false, false), ("engine-dark-top", true, true), ("engine-dark", true, false)] {
                    webView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    _ = await js(top ? "document.querySelector('#panel').scrollTop = 0" : "document.querySelector('#panel').scrollTop = 1e6")
                    await sleep(0.4)
                    let config = WKSnapshotConfiguration()
                    if let image = try? await webView.takeSnapshot(configuration: config),
                       let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
                        note("saved \(name).png")
                    }
                }
            }
            EngineMode.chosen = .webkit
            EngineMode.siteRules = [:]
        }

        func pageCommands() {
            var result: Any?
            var failure: String?
            let reply: EnginePage.Reply = { value, error in result = value; failure = error }
            _ = EnginePage.handle("engine.status", [:], webView: nil, reply: reply)
            let installed = (result as? [String: Any])?["installed"] as? [String: Any]
            check(installed?["version"] as? String == "0.2.54" && failure == nil, "engine.status: installed version")
            _ = EnginePage.handle("engine.siteRule.set", ["site": "not a site", "engine": "webkit"], webView: nil, reply: reply)
            check(failure != nil && EngineMode.siteRules.isEmpty, "engine.siteRule.set refuses what isn't a host name")
            _ = EnginePage.handle("engine.siteRule.set", ["site": "Example.COM.", "engine": "chromium"], webView: nil, reply: reply)
            check(EngineMode.siteRules == ["example.com": .chromium], "engine.siteRule.set normalizes the site")
            _ = EnginePage.handle("engine.siteRule.remove", ["site": "example.com"], webView: nil, reply: reply)
            check(EngineMode.siteRules.isEmpty, "engine.siteRule.remove")
            _ = EnginePage.handle("engine.relaunch", [:], webView: nil, reply: reply)
            check(failure != nil, "engine.relaunch never relaunches a test run")
            check(InternalPages.isSensitive("engine.install", [:]) && InternalPages.isSensitive("engine.status", [:]),
                  "engine commands are refused in agent-driven tabs")
            check(!InternalPages.pages.contains("engine") && InternalPages.resolve("kite://engine")?.absoluteString == "kite://settings#engine",
                  "a typed kite://engine opens Settings ▸ Browser engine")
        }

        func uninstall() {
            EngineMode.chosen = .automatic
            installer.uninstall()
            check(EngineStore.active == nil && !EngineStore.isInstalled, "uninstall: no active engine")
            check(!fm.fileExists(atPath: EngineStore.versionsRoot.path) && !fm.fileExists(atPath: EngineStore.stagingRoot.path), "uninstall: versions removed")
            check(EngineMode.chosen == .webkit, "uninstall: back to WebKit")
            // Picking Chromium without an engine starts the install and waits for it to switch.
            var result: Any?
            // A feed that doesn't exist: the install this starts fails at once, never reaching GitHub.
            EngineRelease.testFeed = URL(fileURLWithPath: "/nonexistent/feed.json")
            _ = EnginePage.handle("engine.setMode", ["mode": "chromium"], webView: nil) { value, _ in result = value }
            check(EngineMode.chosen == .webkit && (result as? [String: Any])?["pendingMode"] as? String == "chromium",
                  "choosing Chromium without the engine waits for the install")
        }
    }
}
#endif
