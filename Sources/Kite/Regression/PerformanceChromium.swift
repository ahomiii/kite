#if DEBUG
import AppKit
import WebKit

// Chromium tabs: no work on the main thread that can be done elsewhere, no engine window taken off and put back.
extension PerformanceRegression {
    static let chromium: [RegressionCase] = [
        RegressionCase("657dac24 engine-window-stays", "Switching between Chromium tabs took 24 to 28 ms instead of 6", engine: .chromium, timeout: 40) { t in
            let port = await t.pages("<title>page</title><p>page</p>"), window = t.window()
            var tabs: [Tab] = []
            for index in 0..<3 { if let tab = await t.tab("http://127.0.0.1:\(port)/\(index)", in: window) { tabs.append(tab) } }
            guard tabs.count == 3 else { return }
            let engineWindows = { ChromiumRuntime.shared.engineNSWindows.filter { $0.parent === window.window } }
            guard t.check(await t.until(5) { !engineWindows().isEmpty }, "the engine's window follows the page") else { return }
            let taken = PerfCount()
            t.replace(NSWindow.self, "removeChildWindow:") { old in
                typealias Remove = @convention(c) (AnyObject, Selector, AnyObject) -> Void
                let call = unsafeBitCast(old, to: Remove.self)
                return { owner, child in taken.add(); call(owner, NSSelectorFromString("removeChildWindow:"), child) } as @convention(block) (AnyObject, AnyObject) -> Void
            }
            for index in 0..<6 { window.model.select(tabs[index % 3]); await t.sleep(0.1) }
            t.check(window.model.selectedTab === tabs[2] && !engineWindows().isEmpty, "six switches, the window still there")
            t.equal(taken.value, 0, "times it was taken off")
        },

        RegressionCase("43b276d2 jars-compared-elsewhere", "Comparing the two engines' cookies blocked the main thread after every cookie change", engine: .chromium, timeout: 60) { t in
            let logins = EngineLoginMigration.shared, store = Profiles.dataStore.httpCookieStore
            let cookies = (0..<100).compactMap { HTTPCookie(properties: [.name: "k", .value: "v\($0)", .domain: "k\($0).kite-regression.example", .path: "/", .secure: "TRUE", .expires: Date().addingTimeInterval(86400)]) }
            guard t.check(await t.until(20) { logins.movedOver }, "the first copy is made") else { return }
            let stored = PerfCount()
            for cookie in cookies { store.setCookie(cookie) { stored.add() } }
            guard t.check(await t.until(15) { stored.value == cookies.count }, "cookies in WebKit", "\(stored.value)") else { return }
            await logins.pushToEngine()
            let (main, other) = t.countCookieReads()
            await logins.pushToEngine()   // nothing changed: it only compares
            t.check(other.value >= cookies.count, "every cookie is compared", "\(other.value)")
            t.equal(main.value, 0, "cookies compared on the main thread")
            for cookie in cookies { store.delete(cookie) }
        },

        RegressionCase("caca31d9 pictures-scaled-elsewhere", "Reading a Chromium page's edge colors held up the main thread", engine: .chromium, timeout: 40) { t in
            let port = await t.pages("<body style='background:#268'>page</body>"), window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return }
            let main = PerfCount(), other = PerfCount()
            t.replace(NSImage.self, "initWithCGImage:size:") { old in
                // Plain pointers: an initializer takes over its object, which a Swift closure would release again.
                typealias Make = @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer, CGSize) -> UnsafeRawPointer?
                let call = unsafeBitCast(old, to: Make.self)
                return { object, image, size in
                    (Thread.isMainThread ? main : other).add()
                    return call(object, NSSelectorFromString("initWithCGImage:size:"), image, size)
                } as @convention(block) (UnsafeRawPointer, UnsafeRawPointer, CGSize) -> UnsafeRawPointer?
            }
            let edge = WKSnapshotConfiguration()
            edge.rect = CGRect(x: 0, y: 0, width: view.bounds.width, height: 8)
            edge.snapshotWidth = 32
            let picture = await withCheckedContinuation { (done: CheckedContinuation<NSImage?, Never>) in view.takeSnapshot(with: edge) { image, _ in done.resume(returning: image) } }
            t.check(picture?.size.width == 32, "a small picture of the page's edge", "\(String(describing: picture?.size))")
            t.check(other.value >= 1 && main.value == 0, "cut out and scaled on another thread", "\(main.value) on the main thread, \(other.value) elsewhere")
        },
    ]
}
#endif
