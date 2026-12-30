#if DEBUG
import AppKit
import WebKit

/// BlockerPreloadRegression's cases for pages loaded ahead of time (Preloader, Preconnect), what the predictors
/// learn and keep, and the blocked-page screen.
@MainActor
enum BlockerPreloadLoads {
    private static var preloader: Preloader { Preloader.shared }

    /// Performance mode, nothing loaded ahead, no limits; everything as before when the case ends.
    private static func performance(_ t: RegressionTest) {
        let mode = Preferences.shared.performanceMode, timings = preloader.timings
        t.afterwards {
            preloader.dropAll()
            preloader.timings = timings
            Preferences.shared.performanceMode = mode
        }
        Preferences.shared.performanceMode = .performance
        preloader.timings.rateLimit = 10_000
        preloader.timings.siteLimit = 10_000
        preloader.dropAll()
        preloader.resetLinkStateForTesting()
        t.check(Predict.allowed, "preloading is on here")
    }

    /// An http host loads ahead only when it is in history: `host` is.
    private static func visit(_ t: RegressionTest, _ host: String, _ port: UInt16, in model: BrowserModel) async {
        let known = URL(string: "http://\(host):\(port)/seed")!
        HistoryStore.shared.recordVisit(url: known, title: "seed")
        for _ in 0..<50 where !Preloader.isSafeToPreload(known) {
            preloader.preloadPages([known], in: model, loadFirst: true, isSearch: false)
            await t.sleep(0.05)
        }
        t.check(Preloader.isSafeToPreload(known), "\(host) is in history")
        preloader.dropAll()
    }

    private struct Site {
        let server: SelfTestHTTPServer, port: UInt16, window: BrowserWindowController, tab: Tab, view: WKWebView
        var model: BrowserModel { window.model }
        func url(_ path: String, host: String = "127.0.0.1") -> URL { URL(string: "http://\(host):\(port)\(path)")! }
    }

    /// A loopback site in Performance mode with `/` in the front tab.
    private static func site(_ t: RegressionTest, _ route: @escaping @Sendable (_ path: String, _ port: String) -> SelfTestHTTPServer.Response) async -> Site? {
        performance(t)
        guard let (server, port) = await t.server({ path, headers in route(path, headers["host"]?.split(separator: ":").last.map(String.init) ?? "") }) else { return nil }
        let window = t.window()
        guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = tab.webView else { return nil }
        await visit(t, "127.0.0.1", port, in: window.model)
        await t.sleep(0.3)   // laid out in its window: until then a link counts as off screen
        return Site(server: server, port: port, window: window, tab: tab, view: view)
    }

    @Sendable private nonisolated static func plain(_ path: String, _ port: String) -> SelfTestHTTPServer.Response {
        // The links a case hovers are on screen (a page tells when one isn't, and what it loaded goes).
        let links = path == "/" ? ["first", "second", "hop", "article", "crossed", "rested"].map { "<a href=/\($0)>\($0)</a> " }.joined() : ""
        return BlockerPreloadRules.html("<!doctype html><title>\(path)</title><p>\(path) \(links)")
    }

    private static func hiddenLoaded(_ t: RegressionTest, _ url: URL) async -> Bool {
        await t.until(5) { preloader.pages.contains { $0.url == url && $0.host.webView?.isLoading == false && $0.host.committedURL != nil } }
    }

    /// What the Preloader holds and why it let go, for a failure's text.
    private static func state() -> String {
        "\(preloader.pages.map { "\($0.url.path) \($0.kind)" }), last drop \(preloader.lastDrop?.rawValue ?? "none"), \(PreloadMetrics.counts)"
    }

    private static func pointerFile(_ predictor: PointerPredictor) -> PointerPriors? {
        predictor.learning.queue.sync {}
        return (try? Data(contentsOf: predictor.priorsURL)).flatMap(PointerPriors.decode)
    }

    /// The pointer predictor with what it stored read, and nothing learned yet.
    private static func pointer(_ t: RegressionTest) async -> PointerPredictor {
        performance(t)
        Predict.forget()
        t.afterwards { Predict.forget() }
        let predictor = PointerPredictor.shared
        predictor.learning.queue.sync {}
        await t.sleep(0.05)
        return predictor
    }

    static let cases: [RegressionCase] = [
        RegressionCase("15dd125e session-changing-links", "Pressing a profile-switch link preloaded it and changed the session") { t in
            for link in ["/SwitchProfile?tkn=A", "/switch?to=2", "/profile", "/oauth/authorize", "/sso", "/login/callback?code=1", "/session?csrf=1",
                         "/page?token=1", "/page?nonce=1", "/account/verify", "/device/activate", "/password/reset", "/keys/revoke"] {
                t.check(!Preloader.isSafeToPreload(URL(string: "https://example.com\(link)")!), "\(link) is never loaded ahead")
            }
            t.check(Preloader.isSafeToPreload(URL(string: "https://example.com/articles/switchboard-history")!), "an article is")
        },
        RegressionCase("63761a26 turned-off-while-starting", "A link still loaded ahead of time after preloading had been turned off", engine: .webkit) { t in
            guard let site = await site(t, plain) else { return }
            preloader.hoverLink(site.url("/first"), in: site.view, of: site.tab)
            t.check(await hiddenLoaded(t, site.url("/first")), "a hovered link loads", state())
            preloader.hoverLink(nil, in: site.view, of: site.tab)
            preloader.dropAll()
            t.afterwards { Predict.setNetworkRestrictedForTesting(false); Predict.ignoresNetwork = true }
            preloader.hoverLink(site.url("/second"), in: site.view, of: site.tab)
            preloader.pressLink(site.url("/article"), in: site.view, of: site.tab)
            Predict.ignoresNetwork = false
            Predict.setNetworkRestrictedForTesting(true)
            t.check(!Predict.allowed, "a metered network turns preloading off")
            await t.sleep(0.4)
            t.equal(site.server.hits("/second"), 0, "requests of the hovered link after that")
            t.equal(site.server.hits("/article"), 0, "requests of the pressed link after that")
        },
        RegressionCase("bc8e8bc9 hidden-form-post", "A page loaded ahead of time could submit a form by itself, unseen", engine: .webkit) { t in
            guard let site = await site(t, { path, port in
                path == "/form" ? BlockerPreloadRules.html("<form method=post action=/posted><input name=a value=1></form><script>document.forms[0].submit()</script>") : plain(path, port)
            }) else { return }
            preloader.preloadPages([site.url("/form")], in: site.model, loadFirst: true, isSearch: false)
            t.check(await t.until { site.server.hits("/form") == 1 }, "the page loads ahead")
            t.check(await t.until(3) { preloader.pages.isEmpty }, "it is dropped")
            t.equal(preloader.lastDrop, .unsafe, "the reason")
            await t.sleep(0.2)
            t.equal(site.server.hits("/posted"), 0, "forms sent")
        },
        RegressionCase("bc8e8bc9 hidden-cross-site-redirect", "A page loaded ahead of time for a link followed redirects to other sites, unseen", engine: .webkit) { t in
            guard let site = await site(t, { path, port in
                guard path == "/hop" else { return plain(path, port) }
                var response = SelfTestHTTPServer.Response()
                response.status = "302 Found"
                response.headers["Location"] = "http://localhost:\(port)/elsewhere"
                return response
            }) else { return }
            await visit(t, "localhost", site.port, in: site.model)   // otherwise plain http to an unknown host stops it
            preloader.hoverLink(site.url("/hop"), in: site.view, of: site.tab)
            t.check(await t.until { site.server.hits("/hop") == 1 }, "the link loads ahead", state())
            t.check(await t.until(3) { preloader.pages.isEmpty }, "it is dropped")
            await t.sleep(0.2)
            t.equal(site.server.hits("/elsewhere"), 0, "requests to the other site")
        },
        RegressionCase("bceefcad inspector-closed", "Opening a preloaded page in a tab closed its open Web Inspector", engine: .webkit) { t in
            guard let site = await site(t, plain) else { return }
            preloader.preloadPages([site.url("/next-page")], in: site.model, loadFirst: true, isSearch: false)
            t.check(await hiddenLoaded(t, site.url("/next-page")), "the page is loaded ahead")
            // The inspector says it is open (a real one would be a window on screen).
            let selector = NSSelectorFromString("isVisible")
            guard let inspector = site.view.perform(NSSelectorFromString("_inspector"))?.takeUnretainedValue(),
                  let method = class_getInstanceMethod(type(of: inspector), selector) else { t.check(false, "the inspector"); return }
            let original = method_getImplementation(method)
            let open: @convention(block) (AnyObject) -> Bool = { _ in true }
            method_setImplementation(method, imp_implementationWithBlock(open))
            t.afterwards { method_setImplementation(method, original) }
            site.tab.load(site.url("/next-page"))
            t.check(site.tab.webView === site.view, "the tab keeps the inspected web view")
            t.check(await t.until { site.view.url?.path == "/next-page" }, "which loads the page itself")
        },
        RegressionCase("bceefcad own-redirect", "A hidden page was dropped when a site only redirected to its own safe address") { t in
            performance(t)
            let window = t.window()
            window.model.newTab(url: nil)
            preloader.preloadPages([URL(string: "https://unvisited.localhost:9/")!], in: window.model, loadFirst: true, isSearch: false)
            guard let host = preloader.page?.host else { t.check(false, "the page starts loading ahead"); return }
            @MainActor func safe(_ address: String) -> Bool { Preloader.isSafeNavigation(URL(string: address)!, ofHidden: host) }
            t.equal(safe("http://unvisited.localhost:9/home"), true, "its own http address")
            t.equal(safe("http://www.unvisited.localhost:9/home"), true, "its own www address")
            t.equal(safe("http://elsewhere.localhost:9/home"), false, "http on a host never visited")
            t.equal(safe("http://unvisited.localhost:9/logout"), false, "its own address that changes something")
        },
        RegressionCase("c2446b9a typed-in-efficiency", "After switching to Performance a preloaded page could replace a page the user had typed into", engine: .webkit) { t in
            guard let site = await site(t, { path, port in
                path == "/" ? BlockerPreloadRules.html("<!doctype html><input id=i><a href=/article>a</a>") : plain(path, port)
            }) else { return }
            preloader.hoverLink(site.url("/article"), in: site.view, of: site.tab)
            t.check(await t.until(2) { !preloader.pages.isEmpty }, "before typing, a hovered link loads")
            preloader.hoverLink(nil, in: site.view, of: site.tab)
            Preferences.shared.performanceMode = .efficiency
            _ = await t.js(site.tab, "document.getElementById('i').focus()")
            AgentInput.type(site.view, "x")
            var typed = false
            for _ in 0..<50 where !typed { typed = await t.js(site.tab, "document.getElementById('i').value") as? String == "x"; await t.sleep(0.02) }
            t.check(typed, "the user types")
            await t.sleep(0.1)
            Preferences.shared.performanceMode = .performance
            preloader.hoverLink(site.url("/article"), in: site.view, of: site.tab)
            await t.sleep(0.3)
            t.check(preloader.pages.isEmpty, "nothing is loaded that could replace the page")
        },
        RegressionCase("e471b214 link-page-after-switching", "A page loaded ahead for a link stayed loaded after switching to another tab", engine: .webkit) { t in
            guard let site = await site(t, plain), let other = await t.tab(site.url("/other").absoluteString, in: site.window) else { return }
            site.model.select(site.tab)
            t.check(await t.until { site.view.window != nil }, "the first tab is in front")
            preloader.hoverLink(site.url("/article"), in: site.view, of: site.tab)
            t.check(await hiddenLoaded(t, site.url("/article")), "the hovered link is loaded", state())
            site.model.select(other)
            t.check(await t.until(1) { preloader.pages.isEmpty }, "it goes with its tab")
        },
        RegressionCase("d41d3cc4 crossed-not-meant", "Every link or tab the pointer only crossed was loaded", engine: .webkit) { t in
            guard let site = await site(t, plain) else { return }
            let sleeping = site.model.newTab(url: site.url("/sleeping"), select: false)
            t.afterwards { Preconnect.hoverTab(nil, in: nil); Preconnect.hover(nil, in: site.view, of: site.tab) }
            t.check(!sleeping.isLive, "a tab that sleeps")
            /// `enter`, a moment, `leave`; again when this busy Mac made the moment a rest.
            @MainActor func cross(_ enter: () -> Void, _ leave: () -> Void, for moment: Double = 0.008) async {
                for _ in 0..<20 {
                    let start = ProcessInfo.processInfo.systemUptime
                    enter()
                    await t.sleep(moment)
                    leave()
                    if ProcessInfo.processInfo.systemUptime - start < 0.045 { return }
                    preloader.dropAll()
                }
            }
            await cross({ Preconnect.hoverTab(sleeping, in: site.model) }, { Preconnect.hoverTab(nil, in: nil) })
            t.check(!sleeping.isLive, "a crossed tab sleeps on")
            await t.sleep(0.15)
            t.check(!sleeping.isLive, "also a moment later")
            Preconnect.hoverTab(sleeping, in: site.model)
            t.check(await t.until(3) { sleeping.isLive }, "a tab the pointer rests on wakes")
            Preconnect.hoverTab(nil, in: nil)
            preloader.dropAll()
            var before = 0
            func started() -> Int { UserDefaults.standard.integer(forKey: "predict.loaded.hover") }
            await cross({ before = started(); Preconnect.hover(site.url("/crossed"), in: site.view, of: site.tab) }, { Preconnect.hover(nil, in: site.view, of: site.tab) }, for: 0.03)
            await t.sleep(0.2)
            t.equal(started(), before, "loads started, a crossed link's not among them")
            Preconnect.hover(site.url("/rested"), in: site.view, of: site.tab)
            t.check(await t.until(3) { site.server.hits("/rested") == 1 }, "a link the pointer rests on loads", state())
        },
        RegressionCase("b7248ba4 emptied-bar-keeps-loading", "Deleting the typed text in the command bar left the pending preload running") { t in
            performance(t)
            let predictor = SearchPredictor.shared
            let environment = predictor.environment, timings = predictor.timings
            t.afterwards { predictor.environment = environment; predictor.timings = timings }
            var waiting: [Int: Bool] = [:]
            predictor.timings.pagePause = [.performance: 30]
            predictor.timings.searchPause = [.performance: 30]
            predictor.environment.preloadPages = { _, _, _, _ in }
            predictor.environment.schedule = { _, _ in
                let number = waiting.count
                waiting[number] = true
                return { waiting[number] = false }
            }
            let window = t.window()
            window.model.newTab(url: nil)
            window.showCommandBar(.newTab)
            t.afterwards { window.dismissCommandBar(restoreFocus: false, animated: false) }
            guard let bar = window.commandBarView else { t.check(false, "the command bar opens"); return }
            bar.testType("git")
            t.check(waiting.values.contains(true), "typing leaves a load waiting")
            bar.testType("")
            t.check(!waiting.values.contains(true), "emptying the bar cancels it")
        },
        RegressionCase("c599258e opened-as", "Typed addresses and bookmarks opened in a new tab were learned as \"other\"", engine: .webkit) { t in
            performance(t)
            let port = await t.pages("<!doctype html><p>x")
            let window = t.window()
            guard await t.tab("http://127.0.0.1:\(port)/start", in: window) != nil else { return }
            NavJournal.shared.prepare()
            guard await t.until(5, { NavJournal.shared.salt != nil }), let salt = NavJournal.shared.salt else { t.check(false, "the journal is ready"); return }
            @MainActor func how(_ path: String) async -> NavHow? {
                let key = PredictHash.urlKey(URL(string: "http://127.0.0.1:\(port)\(path)")!, salt: salt)
                for _ in 0..<50 {
                    let records = await withCheckedContinuation { done in NavJournal.shared.readAll { done.resume(returning: $0) } }
                    if let record = records.last(where: { $0.url == key }) { return record.how }
                    await t.sleep(0.05)
                }
                return nil
            }
            window.openBookmark(URL(string: "http://127.0.0.1:\(port)/here")!)
            t.equal(await how("/here"), .bookmark, "a bookmark in the same tab")
            let tabs = window.model.allTabs.count
            window.openBookmark(URL(string: "http://127.0.0.1:\(port)/bookmark")!, newTab: true)
            t.equal(await how("/bookmark"), .bookmark, "a bookmark")
            window.showCommandBar(.newTab)
            guard let bar = window.commandBarView else { t.check(false, "the command bar opens"); return }
            bar.testType("http://127.0.0.1:\(port)/typed")
            bar.testCommit()
            t.equal(await how("/typed"), .typed, "a typed address")
            t.equal(window.model.allTabs.count, tabs + 2, "tabs opened")
        },
        RegressionCase("81f1fbac trained-before-loaded", "Search training that began before the stored net was read replaced the learned net") { t in
            performance(t)
            let predictor = SearchPredictor.shared
            let automatic = predictor.learning.automatic
            t.afterwards { predictor.learning.automatic = automatic; Predict.forget() }
            predictor.learning.automatic = false
            _ = await t.until(20) { predictor.trainingDecision() != .running }
            Predict.forget()
            let files = predictor.filesForTesting
            await Task.detached { files.flushSync() }.value   // a training an earlier case left running
            predictor.reloadNetForTesting()
            t.equal(predictor.trainingDecision(), .notDue, "while the stored net is being read")
            t.check(await t.until { predictor.trainingDecision() == .start }, "it trains once that is done",
                    "\(predictor.trainingDecision()), net \(predictor.net != nil), rows \(predictor.rowsTotal ?? -1)")
        },
        RegressionCase("b5d84686 learned-before-quitting", "What the predictors learned in the last seconds before quitting was lost, or overwrote earlier learning") { t in
            let predictor = await pointer(t)
            let now = Date().timeIntervalSinceReferenceDate, earlier = UUID(), latest = UUID()
            var stored = PointerPriors()
            stored.record(earlier, at: now - 600)
            try? stored.encoded(now: now).write(to: predictor.priorsURL)
            predictor.priors = PointerPriors()
            predictor.priorsLoaded = false   // a quit right after the launch: the file has not been read
            predictor.priors.record(latest, at: now - 1)
            Predict.flush()
            let kept = pointerFile(predictor)
            t.equal(kept?.times(for: latest)?.count, 1, "the last selection")
            t.equal(kept?.times(for: earlier)?.count, 1, "the earlier launch's")
        },
        RegressionCase("b7248ba4 forgotten-tabs-come-back", "Raw tab identifiers were stored in the pointer data and could come back after clearing history") { t in
            let predictor = await pointer(t)
            let id = UUID(), now = Date().timeIntervalSinceReferenceDate
            predictor.priors.record(id, at: now)
            predictor.savePriors()
            predictor.learning.queue.sync {}
            let data = (try? Data(contentsOf: predictor.priorsURL)) ?? Data()
            t.check(!data.isEmpty, "the selection is stored")
            t.check(data.range(of: withUnsafeBytes(of: id.uuid) { Data($0) }) == nil, "without the tab's own id")
            predictor.priors.record(id, at: now)
            predictor.learning.queue.async { usleep(150_000) }   // the disk is busy
            predictor.savePriors()
            Predict.forget()
            predictor.learning.queue.sync {}
            t.check(!FileManager.default.fileExists(atPath: predictor.priorsURL.path), "nothing is written back after clearing")
        },
        RegressionCase("c599258e nets-without-minimums", "Trained nets stayed unused although they were better than the fixed rule") { t in
            var site = NextSiteModel.Score()
            site.n = 1; site.net1 = 1; site.net3 = 1
            t.check(site.netEarned, "next site: one navigation only the net guessed")
            site.freq1 = 1; site.freq3 = 1
            t.check(!site.netEarned, "next site: a tie")

            // A page with two links: the net's favourite is clicked, the rule named the other one (or the same one).
            var link: [Bool: Bool] = [:]   // the rule was right too → the net takes over
            for seed in UInt64(1)...60 where link.count < 2 {
                let net = TinyNet(sizes: LinkNetModel.sizes, seed: seed)
                var values = [Float](repeating: 0, count: 2 * LinkNetModel.width)
                for row in 0..<2 {
                    values[row * LinkNetModel.width] = row == 0 ? 0.2 : 0.9
                    values[row * LinkNetModel.width + LinkNetModel.inputWidth + LinkNetModel.Target.group] = 1
                    values[row * LinkNetModel.width + LinkNetModel.inputWidth + LinkNetModel.Target.weight] = 1
                }
                values[LinkNetModel.baselineColumn] = 1
                func samples() -> Trainer.Samples { .init(values: values, rows: 2, inputWidth: LinkNetModel.inputWidth, targetWidth: LinkNetModel.targetWidth) }
                let outputs = Trainer.outputs(of: net, on: samples(), rows: 0..<2)
                let top = outputs[1] > outputs[0] ? 1 : 0
                values[top * LinkNetModel.width + LinkNetModel.inputWidth + LinkNetModel.Target.clicked] = 1
                link[top == 0] = LinkNetModel.evaluate(net, on: samples(), rows: 0..<2).takeover
            }
            t.equal(link[false], true, "links: one click only the net guessed")
            t.equal(link[true], false, "links: a tie")

            let net = TinyNet(sizes: PointerMath.sizes, seed: 7)
            // Positions are distances from the rule's guess, and the net's μ corrects that guess.
            func pointerTakesOver(_ net: TinyNet) -> Bool {
                var values = [Float](repeating: 0.1, count: PointerLearning.width)
                let inputs = Trainer.Samples(values: values, rows: 1, inputWidth: PointerLearning.inputWidth, targetWidth: PointerLearning.targetWidth)
                let landing = Float(Trainer.outputs(of: net, on: inputs, rows: 0..<1).withUnsafeBufferPointer {
                    PointerLearning.pointEstimate($0.baseAddress!, count: net.outputCount).mu
                })
                let target = PointerLearning.inputWidth
                values[target + PointerLearning.Target.ended] = 1
                values[target + PointerLearning.Target.firstOfMovement] = 1
                values[target + PointerLearning.Target.position] = landing
                let samples = Trainer.Samples(values: values, rows: 1, inputWidth: PointerLearning.inputWidth, targetWidth: PointerLearning.targetWidth)
                return PointerLearning.evaluate(net, on: samples, rows: 0..<1).takeover
            }
            t.check(pointerTakesOver(net), "pointer: one movement the net placed better")
            t.check(!pointerTakesOver(PointerLearning.freshNet(sizes: PointerMath.sizes, seed: 7)), "pointer: a tie")
        },
        RegressionCase("dec30 only-new-samples-sent", "Every day the whole sample files were sent again, and a full pointer file was too big to be sent at all") { t in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kite-samples-\(UUID().uuidString)")
            t.afterwards { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("pointer.samples")
            let store = SampleStore(url: url, width: PointerLearning.width, capacity: PointerLearning.capacity)
            func add(_ count: Int) {
                var random = TinyNet.Random(seed: UInt64(count))
                store.append(rows: (0..<(count * PointerLearning.width)).map { _ in random.nextFloat() })
            }
            func batches(_ sent: Int?, whole: Bool = false) -> (batches: [ImproveKite.SampleBatch], total: Int)? {
                (try? Data(contentsOf: url)).flatMap { ImproveKite.sampleBatches($0, sent: sent, sentWhole: whole) }
            }
            func floats(_ batch: ImproveKite.SampleBatch) -> [Float] {
                let raw = batch.encoding == "zlib" ? (try? (batch.body as NSData).decompressed(using: .zlib) as Data) ?? Data() : batch.body
                return raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            add(PointerLearning.capacity + 500)   // full, and round the ring once
            guard let first = batches(nil) else { t.check(false, "a sample file is read"); return }
            t.equal(first.batches.count, 3, "uploads of a full file")
            t.check(first.batches.allSatisfy { $0.body.count <= ImproveKite.maxSampleUploadBytes }, "each fits the server's limit",
                    "\(first.batches.map(\.body.count))")
            t.equal(first.batches.last?.upTo, PointerLearning.capacity + 500, "rows sent after the last one")
            t.check(first.batches.flatMap(floats) == store.readAll().values, "together they are the stored rows, in order")
            t.equal(batches(first.total)?.batches.count, 0, "uploads with nothing new")
            t.equal(batches(nil, whole: true)?.batches.count, 0, "uploads when an earlier version sent the whole file")
            add(40)
            let next = batches(first.total)?.batches ?? []
            t.check(next.count == 1 && next.first.map(floats) == Array(store.readAll().values.suffix(40 * PointerLearning.width)), "then only the 40 new rows")
            t.equal(batches(first.batches[0].upTo)?.batches.count, 3, "uploads after only the first one arrived")
            store.removeAll()
            add(10)
            t.equal(batches(first.total)?.batches.first.map(floats)?.count, 10 * PointerLearning.width, "values after the file was started again")
        },
        RegressionCase("dec30 pointer-net-learns", "The pointer net was worse than the rule it is given, and movements that end elsewhere pushed out the useful ones") { t in
            typealias Target = PointerLearning.Target
            let width = PointerLearning.width, inputs = PointerLearning.inputWidth
            var values: [Float] = []
            var random = TinyNet.Random(seed: 3)
            // One movement in ten ends on a tab, 0.1 further along than the rule guesses; feature 33 tells which.
            for movement in 0..<800 {
                let ended = movement % 10 == 0
                for row in 0..<4 {
                    var line = (0..<width).map { _ in random.nextFloat() }
                    let rule = 0.2 + 0.5 * random.nextFloat()
                    line[33] = ended ? 1 : 0
                    line[inputs + Target.ended] = ended ? 1 : 0
                    line[inputs + Target.position] = ended ? rule + 0.1 : 0
                    line[inputs + Target.baselineMu] = rule
                    line[inputs + Target.firstOfMovement] = row == 0 ? 1 : 0
                    values += line
                }
            }
            let (samples, newRows) = PointerLearning.samples(values: values, rows: 3200, newest: 40)
            t.equal(samples.rows, 80 * 4 + 90 * 4, "rows learned from: every movement to a tab, one in eight of the others")
            t.check(newRows >= 4 && newRows <= 12, "the newest rows are counted after thinning", "\(newRows)")
            let fresh = PointerLearning.evaluate(PointerLearning.freshNet(sizes: PointerMath.sizes, seed: 1), on: samples, rows: samples.holdout)
            t.check(abs(fresh.netError - fresh.baselineError) < 1e-6, "a net that has learned nothing guesses what the rule does", "\(fresh.netError) / \(fresh.baselineError)")
            let learned = await Task.detached { PointerLearning.train(samples, current: nil) }.value
            guard let learned else { t.check(false, "it trains"); return }
            t.check(learned.verdict.takeover && learned.verdict.netError < 0.05, "it learns the rule's error of 0.1", "\(learned.verdict.netError)")
            t.check(learned.verdict.gateAt <= learned.verdict.gateOnTab && learned.verdict.gateAt > learned.verdict.gateElsewhere,
                    "it acts on movements to a tab, not on the others", "\(learned.verdict)")
        },
        RegressionCase("63761a26 damaged-models", "Damaged or crafted learned-model files crashed Kite at launch or while typing") { t in
            performance(t)
            let folder = t.folder()
            // A net's file with counts no Int holds. (What would trap without the bounds runs only once they are seen to work.)
            let file = folder.appendingPathComponent("test.net")
            func verdict(_ count: Float) -> PointerLearning.Verdict? {
                try? TinyNet(sizes: PointerMath.sizes, seed: 1).write(to: file, schemaVersion: 1, sampleCount: 1, extras: ["movementsOnTab": count])
                return TinyNet.load(contentsOf: file, schemaVersion: 1, sizes: PointerMath.sizes).map { PointerLearning.Verdict(extras: $0.extras) }
            }
            if t.check(verdict(1e12)?.movementsOnTab == 2_147_483_648, "a huge count in a net's file is bounded") {
                t.equal(verdict(1e30)?.movementsOnTab, 2_147_483_648, "also one no Int holds")
                t.equal(verdict(-5)?.movementsOnTab, 0, "a negative one")
            }
            // The navigation journal with a row nothing writes.
            func journal(_ column: Int) -> Int {
                let store = SampleStore(url: folder.appendingPathComponent("journal-\(column)"), width: NavJournal.width, capacity: 8)
                var row = NavJournal.encode(NavRecord(time: 1, utcOffset: 0, host: 1, url: 2, previousHost: 0, opener: 0, how: .typed))
                store.append(rows: row)
                row[column] = -5
                store.append(rows: row)
                return NavJournal.decodeAll(store.readAll()).count
            }
            if t.check(journal(16) == 1, "a journal row with a negative value is left out") { t.equal(journal(0), 1, "also in its time") }
            // A sample file whose header counts more rows than were ever written.
            var header = Data()
            func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
            put(SampleStore.magic); put(SampleStore.version); put(UInt32(3)); put(UInt32(8)); put(UInt64(0)); put(UInt64(1) << 40)
            put(header.withUnsafeBytes { TinyNet.checksum($0) })
            header.append(Data(count: SampleStore.headerBytes - header.count))
            let samples = folder.appendingPathComponent("samples")
            try? header.write(to: samples)
            t.equal(SampleStore(url: samples, width: 3, capacity: 8).totalAppended, 0, "rows of a sample file with a crafted header")
            // The typing statistics with a count far beyond any use.
            var stats = SearchPredictorStats(salt: 1)
            t.check(SearchPredictorStats.decode(stats.encoded(), salt: 1) != nil, "whole statistics load")
            stats.prequential.values[6] = 1e12
            t.check(SearchPredictorStats.decode(stats.encoded(), salt: 1) == nil, "damaged ones start anew")
            // A net whose weights overflow.
            var logits: [Float] = [.infinity, 1, .nan]
            logits.withUnsafeMutableBufferPointer { SearchNet.listwise($0.baseAddress!, count: 3) }
            t.check(logits.allSatisfy(\.isFinite), "overflowing scores stay numbers", "\(logits)")
            // The slot statistics of a build with one kind of preload less.
            Predict.forget()
            t.afterwards { Predict.forget() }
            let slots = SlotAllocator.shared
            var older = SlotStats()
            older.kinds.removeLast()
            let encoder = PropertyListEncoder()
            try? encoder.encode(older).write(to: slots.fileURLForTesting)
            _ = slots.admit(SlotRequest(id: 1, kind: .bar, hostKey: 1, started: Date()), held: [])
            await t.sleep(0.1)
            slots.flushForTesting()
            await t.sleep(0.1)
            t.equal(slots.policy.stats.kinds.count, SlotKind.allCases.count, "kinds the allocator counts")
        },
        RegressionCase("c599258e blocked-page", "Opening a blocked address did nothing or closed the tab", engine: .webkit, timeout: 30) { t in
            let mode = Preferences.shared.performanceMode
            t.afterwards { Preferences.shared.performanceMode = mode }
            Preferences.shared.performanceMode = .efficiency
            guard let (server, port) = await t.server({ path, _ in
                BlockerPreloadRules.html(path == "/" ? """
                    <!doctype html><body style="margin:0"><a href=/blocked target=_blank style="position:absolute;left:0;top:0;width:200px;height:100px;background:#eee">link</a>
                    <button onclick="open('/blocked', 'w', '')" style="position:absolute;left:0;top:200px;width:200px;height:100px">popup</button>
                    """ : "<p>the page itself")
            }) else { return }
            guard let list = await BlockerPreloadRules.compiled(t, #"[{"trigger":{"url-filter":"/blocked","resource-type":["document"]},"action":{"type":"block"}}]"#, "blockerkit.regression") else { return }
            let window = t.window(), model = window.model
            // Every tab of the window gets the list before its first address loads.
            var listed = Set<ObjectIdentifier>()
            @MainActor func addList() {
                for tab in model.allTabs {
                    guard let controller = tab.webView?.configuration.userContentController, listed.insert(ObjectIdentifier(tab)).inserted else { continue }
                    controller.add(list)
                }
            }
            let token = model.observe { _ in DispatchQueue.main.async { MainActor.assumeIsolated { addList() } } }
            t.afterwards { model.removeObserver(token); allowAgain() }
            guard let page = await t.tab("http://127.0.0.1:\(port)/", in: window), let view = page.webView else { return }
            addList()
            @MainActor func text(_ tab: Tab) async -> String { await t.js(tab, "document.body ? document.body.innerText : ''") as? String ?? "" }
            @MainActor func showsBlocked(_ tab: Tab) async -> Bool {
                for _ in 0..<100 { if await text(tab).contains("Kite blocked this page") { return true }; await t.sleep(0.03) }
                return false
            }
            let width = await t.js(page, "innerWidth") as? Double ?? 800
            AgentInput.click(view, at: AgentInput.windowPoint(view, css: CGPoint(x: 50, y: 50), viewportWidth: width))
            t.check(await t.until { model.allTabs.count == 2 }, "the link opens a tab")
            guard let opened = model.allTabs.first(where: { $0 !== page }) else { return }
            t.check(await showsBlocked(opened), "which says that Kite blocked the page")
            t.equal(model.allTabs.count, 2, "tabs then")
            model.select(page)
            t.check(await t.until { view.window != nil }, "back at the first page")
            await t.sleep(0.1)
            var most = 0
            let counter = model.observe { _ in most = max(most, model.allTabs.count) }
            AgentInput.click(view, at: AgentInput.windowPoint(view, css: CGPoint(x: 50, y: 250), viewportWidth: width))
            t.check(await t.until(5) { most == 3 && model.allTabs.count == 2 }, "a script's popup to it closes by itself", "\(most) tabs at most, now \(model.allTabs.count)")
            model.removeObserver(counter)
            t.equal(server.hits("/blocked"), 0, "requests of the blocked page")
            opened.webView?.configuration.userContentController.remove(list)
            _ = await t.js(opened, "document.querySelector('a[href^=\"kite-unblock\"]').click()")
            t.check(await t.until { server.hits("/blocked") == 1 }, "Visit anyway loads it")
            t.check(!WebEngine.shared.blocker.isEnabled(for: "127.0.0.1"), "with blocking off for the site")
        },
        RegressionCase("609f5dd8 off-from-the-first-page", "In Chromium, ad blocking turned off could still act on the first page after Kite had stopped at the wrong moment",
                       engine: .chromium, timeout: 90) { t in
            // Two launches on one profile of their own: one blocks and is killed, the next starts with everything off.
            if let role = LaunchArguments.string("KiteRegressionBlockerRole") { await launched(t, role); return }
            let files = FileManager.default, data = t.folder(), engine = data.appendingPathComponent("Support/Engine")
            try? files.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? files.copyItem(at: AppPaths.support.appendingPathComponent("Engine"), to: engine)) != nil, let program = Bundle.main.executableURL else {
                t.check(false, "a copy of the engine"); return
            }
            @MainActor func launch(_ arguments: [String]) async -> String {
                // Into a file: Chromium's helpers outlive the killed Kite for a moment and would hold a pipe open.
                let process = Process(), log = t.folder().appendingPathComponent("log")
                files.createFile(atPath: log.path, contents: nil)
                process.executableURL = program
                process.arguments = ["-KiteBackground", "YES", "-KiteDataDir", data.path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                                     "-KitePasswordStore", "memory", "-KiteMuteAll", "YES", "-KiteEngineMode", "chromium",
                                     "-KiteRegressionSelfTest", "blocker", "-KiteRegressionCase", "609f5dd8"] + arguments
                process.standardOutput = try? FileHandle(forWritingTo: log)
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return "did not start" }
                if !(await t.until(40) { !process.isRunning }) { kill(process.processIdentifier, SIGKILL) }
                return (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            }
            let first = await launch(["-KiteRegressionBlockerRole", "on"])
            guard t.check(first.contains("removed from 1 of 1;"), "the first launch removes link tracking", String(first.suffix(300))) else { return }
            let second = await launch(["-KiteRegressionBlockerRole", "off", "-adBlocking", "NO", "-stripTrackingParameters", "NO"])
            t.check(second.contains("removed from 0 of 25;"), "the second, with it off, leaves its first pages alone", String(second.suffix(300)))
        },
    ]

    /// What the two launches of "off-from-the-first-page" do: load pages from the engine's first moment on, and print
    /// from how many of them link tracking was removed. ("on" waits until uBlock Origin has the settings.)
    private static func launched(_ t: RegressionTest, _ role: String) async {
        if role == "on" { t.check(await t.until(35) { ChromiumBlocker.shared.isConfigured }, "uBlock Origin has the settings") }
        let port = await t.pages("<!doctype html><p>x")
        let base = "http://127.0.0.1:\(port)/"
        t.check(await t.until(20) { ChromiumRuntime.shared.isStarted }, "the engine starts")
        var tabs: [ACTab] = []
        for number in 0..<(role == "on" ? 1 : 25) {
            if let tab = ChromiumRuntime.shared.openHiddenTab(base + "?fbclid=kite&id=\(number)") { tabs.append(tab) }
            await t.sleep(0.05)
        }
        t.check(await t.until(20) { tabs.allSatisfy { $0.loading == false && $0.url?.hasPrefix(base) == true } }, "the pages load")
        print("removed from \(tabs.filter { $0.url?.contains("fbclid") == false }.count) of \(tabs.count);")
        fflush(stdout)
        kill(getpid(), SIGKILL)   // stopped with uBlock Origin as it is
    }

    private static func allowAgain() { WebEngine.shared.blocker.clearSessionOverrides() }
}
#endif
