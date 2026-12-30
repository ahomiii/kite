#if DEBUG
import AppKit
import WebKit

/// Regression tests: what Kite left out for Chromium tabs (permissions, deleting data, Global Privacy Control, sleep), found by
/// comparing Kite with other open-source browsers on 30 December 2026. Part of the privacy group.
@MainActor
enum EngineDefectCases {
    private static var profile: String { ChromiumRuntime.shared.defaultProfile?.path ?? "" }

    /// Runs `script` (an async function's body) in the page and waits for what it returns.
    private static func ask(_ t: RegressionTest, _ tab: Tab, _ script: String, _ timeout: Double = 8) async -> String? {
        _ = await t.js(tab, "window.__answer = undefined; (async () => { \(script) })().then(v => window.__answer = String(v), e => window.__answer = 'error ' + e.name); 1")
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let answer = await t.js(tab, "window.__answer === undefined ? '' : window.__answer") as? String, !answer.isEmpty { return answer }
            await t.sleep(0.05)
        }
        return nil
    }

    // MIDI devices: Chromium asks the user, macOS doesn't.
    private static let wantsMIDI = "window.__midi = undefined; navigator.requestMIDIAccess({ sysex: true }).then(() => window.__midi = 'granted', () => window.__midi = 'denied'); 1"
    private static let midiState = "return (await navigator.permissions.query({ name: 'midi', sysex: true })).state"

    /// The page asks for MIDI devices, the user chooses; what the page hears.
    private static func requestMIDI(_ t: RegressionTest, _ tab: Tab, _ choice: PermissionPrompt.Choice?) async -> String? {
        _ = await t.js(tab, wantsMIDI)
        if let choice {
            guard t.check(await t.until(8) { PermissionPrompt.kindsShown == [.midi] }, "Kite's prompt shows", "\(String(describing: PermissionPrompt.kindsShown))") else { return nil }
            PermissionPrompt.chooseForTesting(choice)
        }
        return await ask(t, tab, "while (!window.__midi) await new Promise(r => setTimeout(r, 30)); return window.__midi")
    }

    private static func historyAddresses() async -> [String] {
        guard let answer = try? await ArdiaServices.call("ac_history_query", profile: profile),
              let data = try? JSONSerialization.data(withJSONObject: answer), let text = String(data: data, encoding: .utf8) else { return ["no answer"] }
        return [text.replacingOccurrences(of: "\\/", with: "/")]
    }

    static let cases: [RegressionCase] = [
        RegressionCase("dec30 chromium-allow", "Allow in a Chromium tab's permission prompt never allowed anything", engine: .chromium, timeout: 90) { t in
            let port = await t.pages("<p>midi</p>"), window = t.window(), site = "http://127.0.0.1:\(port)"
            t.afterwards { SitePermissions.shared.clear(site) }
            guard let tab = await t.tab(site + "/", in: window) else { return }
            // First "Allow this time": only the answer itself reaches the engine then, no setting of Kite's.
            t.equal(await requestMIDI(t, tab, .allowOnce), "granted", "what the page hears after Allow this time")
            await ChromiumPermissions.synchronize()
            t.equal(await requestMIDI(t, tab, .allowAlways), "granted", "after Allow while visiting the site")
            t.equal(SitePermissions.shared.decision(.midi, for: site), .allow, "Kite's list")
            t.equal(await requestMIDI(t, tab, nil), "granted", "the next request, without asking")
        },
        RegressionCase("dec30 chromium-permissions-listed", "What a Chromium tab was allowed or refused could not be seen or taken back", engine: .chromium, timeout: 120) { t in
            let port = await t.pages("<p>midi</p>"), window = t.window(), site = "http://127.0.0.1:\(port)", store = SitePermissions.shared
            t.afterwards { store.clear(site); store.clear("https://earlier.example") }
            guard let tab = await t.tab(site + "/", in: window) else { return }
            t.equal(await requestMIDI(t, tab, .never), "denied", "after Never allow")
            let row = store.settingsJSON().first { $0["origin"] as? String == site }
            t.equal((row?["others"] as? [[String: String]])?.first?["value"], "block", "Settings lists it")
            t.equal(await ask(t, tab, midiState), "denied", "the engine knows")
            store.set(nil, .midi, for: site)
            await t.sleep(0.4)
            t.equal(await ask(t, tab, midiState), "prompt", "taken back in Settings, the engine asks again")
            t.equal(await requestMIDI(t, tab, .allowOnce), "granted", "after Allow this time")
            t.check(store.decision(.midi, for: site) == nil, "which isn't remembered")
            await ChromiumPermissions.synchronize()   // the next start
            t.equal(await ask(t, tab, midiState), "prompt", "nor by the engine at the next start")
            store.set(.block, .midi, for: site)
            await t.sleep(0.4)
            t.equal(await ask(t, tab, midiState), "denied", "blocked in Settings")

            // An answer the engine kept before Kite listed them.
            let old = "https://earlier.example"
            _ = try? await ArdiaServices.call("ac_site_settings_set", profile: profile, ["origin": old, "type": "notifications", "value": "block"])
            try? FileManager.default.removeItem(at: EngineStore.userDataDirectory.appendingPathComponent("Kite Permissions"))
            await ChromiumPermissions.synchronize()
            t.equal(store.decision(.notifications, for: old), .block, "earlier answers move into Kite's list")
        },
        RegressionCase("dec30 permission-prompt-withdrawn", "A Chromium page's permission prompt stayed after the page had left", engine: .chromium, timeout: 60) { t in
            let port = await t.pages("<p>midi</p>"), window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            _ = await t.js(tab, wantsMIDI)
            guard t.check(await t.until(8) { PermissionPrompt.kindsShown == [.midi] }, "the prompt shows") else { return }
            tab.load(URL(string: "http://127.0.0.1:\(port)/next")!)
            t.check(await t.until(8) { PermissionPrompt.kindsShown == nil }, "it goes with the page")
        },
        RegressionCase("dec30 unknown-engine-call", "A newer Chromium engine calling something Kite didn't have would have quit Kite") { t in
            let delegate = ChromiumEngineDelegate(mode: .webkit) { NSApp.delegate! }
            t.check(delegate.responds(to: NSSelectorFromString("engineWindowForNewBrowserOfProfile:type:")), "a new window, engine 0.2.53")
            t.check(delegate.responds(to: NSSelectorFromString("engineWindowForNewBrowserOfProfile:type:frame:")), "a new window, the engines after it")
            let unknown = NSSelectorFromString("engine:somethingNew:")
            t.check(!delegate.responds(to: unknown), "Kite doesn't claim to have what it lacks")
            t.check(delegate.perform(unknown, with: delegate, with: "x") == nil, "a call to it does nothing")
        },
        RegressionCase("dec30 chromium-data-deleted", "Delete browsing data left the history, cookies, storage and cache of Chromium tabs", engine: .chromium, timeout: 120) { t in
            let port = await t.pages("<title>kept</title><p>data</p>"), window = t.window(), address = "http://127.0.0.1:\(port)/kept-page"
            guard let tab = await t.tab(address, in: window) else { return }
            _ = await t.js(tab, "localStorage.setItem('kept', '1'); document.cookie = 'kept=1; max-age=9999'; 1")
            let stored = "localStorage.getItem('kept') + ' ' + document.cookie"   // other cases' pages may leave cookies here too
            let before = await t.js(tab, stored) as? String ?? ""
            t.check(before.hasPrefix("1 ") && before.contains("kept=1"), "the page stores something", before)
            var listed = false
            for _ in 0..<50 where !listed { listed = await historyAddresses().joined().contains(address); await t.sleep(0.1) }
            guard t.check(listed, "Chromium's own history has the page") else { return }
            guard let settings = await t.tab("kite://settings", in: window) else { return }
            t.equal(await PrivacySupport.command(settings, "browsingData.clear", "{ hours: 0, history: true, cookies: true, cache: true }"), "ok", "Delete browsing data")
            t.check(!(await historyAddresses().joined().contains(address)), "the history is gone")
            guard let again = await t.tab("http://127.0.0.1:\(port)/after", in: window) else { return }
            t.equal(await t.js(again, stored) as? String, "null ", "cookies and storage are gone")
        },
        RegressionCase("dec30 chromium-data-deleted-later", "Deleting data while Kite ran on WebKit left what Chromium tabs had stored earlier", engine: .webkit) { t in
            let root = EngineStore.userDataDirectory, profile = root.appendingPathComponent("Default"), files = FileManager.default
            t.afterwards { try? files.removeItem(at: root) }
            let gone = ["History", "History-journal", "Cookies", "Network/Cookies", "IndexedDB/https_example.com_0.indexeddb.leveldb/x", "Code Cache/x"]
            let kept = ["Preferences", "IndexedDB/chrome-extension_abc_0.indexeddb.leveldb/x"]
            for name in gone + kept {
                let url = profile.appendingPathComponent(name)
                try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data("x".utf8).write(to: url)
            }
            let window = t.window()
            guard let settings = await t.tab("kite://settings", in: window) else { return }
            t.equal(await PrivacySupport.command(settings, "browsingData.clear", "{ hours: 0, history: true, cookies: true, cache: true }"), "ok", "Delete browsing data")
            t.equal(gone.filter { files.fileExists(atPath: profile.appendingPathComponent($0).path) }, [], "files left")
            t.equal(kept.filter { !files.fileExists(atPath: profile.appendingPathComponent($0).path) }, [], "files that are no browsing data and went too")
            let waiting = (try? Data(contentsOf: ChromiumData.pendingFile)).flatMap { try? JSONDecoder().decode([ChromiumData.Request].self, from: $0) } ?? []
            t.equal(Set(waiting.flatMap(\.kinds)), [.history, .siteData, .cache], "the rest waits for Chromium's next start")
        },
        RegressionCase("dec30 chromium-gpc", "Chromium tabs didn't ask sites not to sell or share data although the setting was on", engine: .chromium, timeout: 60) { t in
            guard let (_, port) = await t.server({ _, headers in .init(body: Data("<p id=h>\(headers["sec-gpc"] ?? "none")</p>".utf8)) }),
                  let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()) else { return }
            t.equal(await t.js(tab, "document.getElementById('h').textContent") as? String, "1", "the Sec-GPC header")
            t.equal(await t.js(tab, "String(navigator.globalPrivacyControl)") as? String, "true", "navigator.globalPrivacyControl")
        },
        RegressionCase("dec30 chromium-call-stays-awake", "A Chromium tab with a silent call or a live connection was put to sleep", engine: .chromium, timeout: 90) { t in
            t.setDefault("sleepTabsAfterMinutes", 180)
            let port = await t.pages("<title>p</title><p>page</p>"), window = t.window(), base = "http://127.0.0.1:\(port)"
            guard let call = await t.tab(base + "/call", in: window) else { return }
            // Two ends of a call being set up. (They never reach each other in an invisible run.)
            let state = await ask(t, call, """
                const a = window.__a = new RTCPeerConnection(), b = window.__b = new RTCPeerConnection();
                const gathered = async (c, d) => { const done = new Promise(r => c.onicecandidate = e => e.candidate || r()); await c.setLocalDescription(d); await done; };
                a.createDataChannel('x');
                await gathered(a, await a.createOffer()); await b.setRemoteDescription(a.localDescription);
                await gathered(b, await b.createAnswer()); await a.setRemoteDescription(b.localDescription);
                return a.signalingState;
                """)
            t.equal(state, "stable", "a call is being connected")
            guard let camera = await t.tab(base + "/camera", in: window), let plain = await t.tab(base + "/plain", in: window),
                  await t.tab(base + "/front", in: window) != nil, let view = camera.webView as? ChromiumWebView else { return }
            // The engine says the page uses the camera (a real one would ask macOS).
            let heard = NSSelectorFromString("tab:didChangeMediaAccess:")
            guard let receiver = view.page.delegate as? NSObject, t.check(receiver.responds(to: heard), "Kite hears of camera use") else { return }
            _ = receiver.perform(heard, with: view.page, with: ["camera": true, "microphone": false, "screen": false] as NSDictionary)
            await t.sleep(1)
            for tab in [call, camera, plain] { tab.lastActive = Date().addingTimeInterval(-10 * 3600) }
            TabLifecycle.shared.sweep(olderThan: 3600)
            t.check(call.isLive, "the call goes on")
            t.check(camera.isLive, "so does the page using the camera")
            t.check(!plain.isLive, "a page doing nothing sleeps", "the engine kept it: \(ChromiumSleep.lastKept)")
            t.equal(await t.js(call, "window.__a ? window.__a.signalingState : 'gone'") as? String, "stable", "with its connection")
            call.discard()
            t.check(!call.isLive, "the user's own Sleep Tab still puts it to sleep")
        },
        RegressionCase("dec30 closed-tab-scripts-freed", "Every closed or sleeping tab left its scripts and last address in memory, private windows too", timeout: 60) { t in
            final class Weak { weak var value: WKUserContentController?; init(_ value: WKUserContentController?) { self.value = value } }
            let port = await t.pages("<p>page</p>")
            var left: [String: [Weak]] = [:]
            for (name, isPrivate) in [("normal", false), ("private", true)] {
                let window = t.window(isPrivate: isPrivate)
                for index in 0..<3 {
                    guard let tab = await t.tab("http://127.0.0.1:\(port)/\(index)", in: window) else { return }
                    left[name, default: []].append(Weak(tab.webView?.configuration.userContentController))
                    window.model.newTab(url: URL(string: "about:blank"))
                    window.model.close(tab)
                }
            }
            t.check(left.values.joined().count == 6, "six tabs opened and closed")
            _ = await t.until(12) { left.values.joined().allSatisfy { $0.value == nil } }
            for (name, controllers) in left { t.equal(controllers.filter { $0.value != nil }.count, 0, "script controllers of closed \(name) tabs left") }
        },
    ]
}
#endif
