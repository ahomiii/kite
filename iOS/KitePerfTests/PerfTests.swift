import XCTest

/// Kite's performance tests: launch, page loads, memory and idle CPU, measured in the real
/// app (Bench configuration: Release optimizations plus the bench hooks, `App/Bench*.swift`).
/// Pages come from `PageServer` (127.0.0.1 and localhost: two sites).
/// Run through `scripts/ios-bench-launch.sh` / `ios-bench-memory.sh`, or
/// `xcodebuild test -scheme KitePerf -only-testing:KitePerfTests/PerfTests/testLaunchStartPage`.
///
/// Each test prints `KITE_PERF <metric> median <ms> p25 <ms> p75 <ms> n <count>` lines (and
/// appends them to $KITE_PERF_OUT, default /tmp/kite-perf/summary.txt). The app writes its marks
/// and results to a log file under /tmp/kite-perf (the simulator shares the Mac's file system).
final class PerfTests: XCTestCase {
    static let directory: URL = {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KITE_PERF_DIR"] ?? "/tmp/kite-perf", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    static var summaryURL: URL {
        ProcessInfo.processInfo.environment["KITE_PERF_OUT"].map { URL(fileURLWithPath: $0) }
            ?? directory.appendingPathComponent("summary.txt")
    }
    var runs: Int { Int(ProcessInfo.processInfo.environment["KITE_PERF_RUNS"] ?? "") ?? 7 }
    var label: String { ProcessInfo.processInfo.environment["KITE_PERF_LABEL"] ?? "kite" }

    var server: PageServer!

    override func setUpWithError() throws {
        continueAfterFailure = true
        server = try PageServer()
        try server.start()
    }

    override func tearDown() {
        server?.stop()
    }

    // MARK: Running the app

    struct Run {
        var marks: [String: Double] = [:]
        /// `info\t<name>\t<ms>` lines: durations (each part's install, etc.).
        var costs: [String: Double] = [:]
        var results: [[String: Any]] = []
        var lines: [String] = []
    }

    func parse(_ url: URL) -> Run {
        var run = Run()
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
            run.lines.append(String(line))
            if parts.first == "mark", parts.count == 3, let ms = Double(parts[2]) { run.marks[parts[1]] = ms }
            if parts.first == "info", parts.count == 3, let ms = Double(parts[2]) { run.costs[parts[1]] = ms }
            if parts.first == "result", parts.count == 2,
               let object = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any] { run.results.append(object) }
        }
        return run
    }

    /// Launches the app with the bench environment and waits until its log has `until` (a
    /// mark name or `done`). Returns the parsed log; the app is terminated afterwards.
    @discardableResult
    func launch(_ environment: [String: String] = [:], arguments: [String] = [], until: String, timeout: TimeInterval = 60,
                linger: TimeInterval = 0) -> Run {
        let log = Self.directory.appendingPathComponent("run-\(UUID().uuidString).log")
        let app = XCUIApplication()
        app.launchArguments = arguments
        var env = environment
        // KITE_PERF_APP_ENV="KEY=VALUE,…": bench switches for this build label (A/B of one change).
        for pair in (ProcessInfo.processInfo.environment["KITE_PERF_APP_ENV"] ?? "").split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { env[parts[0]] = parts[1] }
        }
        env["KITE_BENCH"] = "1"
        env["KITE_BENCH_LOG"] = log.path
        env["KITE_BENCH_BASE"] = server.base
        app.launchEnvironment = env
        app.launch()
        let deadline = Date().addingTimeInterval(timeout)
        var run = Run()
        while Date() < deadline {
            run = parse(log)
            if run.marks[until] != nil || (until == "done" && run.lines.contains("done")) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if linger > 0 { Thread.sleep(forTimeInterval: linger); run = parse(log) }
        if run.marks[until] == nil && !run.lines.contains("done") { XCTFail("timed out waiting for \(until): \(run.lines.suffix(5))") }
        app.terminate()
        try? FileManager.default.removeItem(at: log)
        return run
    }

    // MARK: Reporting

    static func quantile(_ values: [Double], _ q: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        let position = q * Double(sorted.count - 1)
        let low = Int(position.rounded(.down)), high = Int(position.rounded(.up))
        return sorted[low] + (sorted[high] - sorted[low]) * (position - Double(low))
    }

    func report(_ metric: String, _ values: [Double]) {
        guard !values.isEmpty else { return }
        let line = String(format: "KITE_PERF %@ %@ median %.1f p25 %.1f p75 %.1f min %.1f max %.1f n %d", label, metric,
                          Self.quantile(values, 0.5), Self.quantile(values, 0.25), Self.quantile(values, 0.75),
                          values.min()!, values.max()!, values.count)
        print(line)
        // Raw values too, so scripts/ios-bench-common.py can pool interleaved rounds.
        let raw = values.map { String(format: "KITE_PERF_RAW %@ %@ %.3f", label, metric, $0) }.joined(separator: "\n")
        let data = Data((line + "\n" + raw + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: Self.summaryURL) {
            handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        } else {
            try? data.write(to: Self.summaryURL)
        }
    }

    /// Each mark in ms since the process was created (includes the time XCUITest holds a
    /// launched process before `main`, ~3 s on the simulator), and since
    /// `willFinishLaunching` (`.rel`: the app's own launch path).
    func reportMarks(_ prefix: String, _ runs: [Run]) {
        let names = Set(runs.flatMap { $0.marks.keys })
        for name in names.sorted() {
            report("\(prefix).\(name)", runs.compactMap { $0.marks[name] })
            report("\(prefix).rel.\(name)", runs.compactMap { run in
                guard let mark = run.marks[name], let start = run.marks["willFinishLaunching"] else { return nil }
                return mark - start
            })
        }
        for name in Set(runs.flatMap { $0.costs.keys }).sorted() {
            report("\(prefix).cost.\(name)", runs.compactMap { $0.costs[name] })
        }
    }

    /// The first launch on a fresh simulator compiles the ad-block lists (seconds); every
    /// measured launch comes after one that waited for them.
    func warmUp(_ environment: [String: String] = [:], arguments: [String] = []) {
        launch(environment, arguments: arguments, until: "blockerReady", timeout: 180, linger: 1)
    }

    // MARK: Launch

    /// Launch to the start page (no tabs restored): window, first frame.
    func testLaunchStartPage() {
        let arguments = ["-restoreTabs", "NO"]
        warmUp(arguments: arguments)
        var results: [Run] = []
        for _ in 0..<runs { results.append(launch(arguments: arguments, until: "firstFrame", linger: 0.5)) }
        reportMarks("launch.start", results)
    }

    /// Launch into a restored window of 10 tabs (records), the selected one a local page:
    /// window, first frame, the page's commit, first paint and load.
    func testLaunchRestored() {
        let urls = (0..<10).map { "http://\($0 % 2 == 0 ? "127.0.0.1" : "localhost"):\(server.port)/article?\($0)" }.joined(separator: " ")
        let environment = ["KITE_BENCH_SESSION": urls]
        warmUp(environment)
        var results: [Run] = []
        for _ in 0..<runs { results.append(launch(environment, until: "firstFinish", linger: 0.3)) }
        reportMarks("launch.restored", results)
    }

    /// Launch into a restored window of 5 tab groups of 20 tabs each (100 records, the first
    /// group's 20 on screen). The 80 off screen must cost nothing: compare with the same 20
    /// tabs ungrouped (`KITE_PERF_BUILDS="flat=…@KITE_BENCH_GROUPS=0"`).
    func testLaunchRestoredGroups() {
        let urls = (0..<20).map { "http://\($0 % 2 == 0 ? "127.0.0.1" : "localhost"):\(server.port)/article?\($0)" }.joined(separator: " ")
        let environment = ["KITE_BENCH_SESSION": urls, "KITE_BENCH_GROUPS": "5"]
        warmUp(environment)
        var results: [Run] = []
        for _ in 0..<runs { results.append(launch(environment, until: "firstFinish", linger: 0.3)) }
        reportMarks("launch.groups100", results)
    }

    /// Launch into a restored window of one tab (the baseline for the grouped session).
    func testLaunchRestoredOne() {
        let environment = ["KITE_BENCH_SESSION": "http://127.0.0.1:\(server.port)/article?0"]
        warmUp(environment)
        var results: [Run] = []
        for _ in 0..<runs { results.append(launch(environment, until: "firstFinish", linger: 0.3)) }
        reportMarks("launch.one", results)
    }

    /// XCTest's own launch metric (process start → first frame, as Xcode's Organizer reports).
    func testLaunchMetric() {
        let app = XCUIApplication()
        app.launchArguments = ["-restoreTabs", "NO"]
        let options = XCTMeasureOptions()
        options.iterationCount = max(3, min(runs, 10))
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: options) {
            app.launch()
        }
        app.terminate()
    }

    /// Memory and CPU of the app process (XCTest's metrics) for a launch into a local page.
    func testLaunchMemoryMetric() {
        let app = XCUIApplication()
        app.launchArguments = ["-restoreTabs", "NO"]
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTMemoryMetric(application: app), XCTCPUMetric(application: app)], options: options) {
            app.launch()
            let field = app.textFields["addressField"]
            _ = field.waitForExistence(timeout: 10)
            Thread.sleep(forTimeInterval: 2)
        }
        app.terminate()
    }

    // MARK: Page loads, memory, idle

    func scenario(_ name: String, _ extra: [String: String] = [:], timeout: TimeInterval = 300) -> [[String: Any]] {
        warmUp(["KITE_BENCH_SCENARIO": ""], arguments: ["-restoreTabs", "NO"])
        var environment = extra
        environment["KITE_BENCH_SCENARIO"] = name
        return launch(environment, arguments: ["-restoreTabs", "NO"], until: "done", timeout: timeout).results
    }

    func testPageLoads() {
        let results = scenario("loads", ["KITE_BENCH_ROUNDS": "\(max(3, runs))"])
        let actions = Array(Set(results.compactMap { $0["action"] as? String })).sorted()
        for action in actions {
            let rows = results.filter { $0["action"] as? String == action }
            report("loads.\(action).paint", rows.compactMap { $0["paint"] as? Double })
            report("loads.\(action).finish", rows.compactMap { $0["finish"] as? Double })
        }
    }

    func testMemory() {
        let tabs = ProcessInfo.processInfo.environment["KITE_PERF_TABS"] ?? "5"
        for _ in 0..<max(1, runs / 3) {
            let results = scenario("memory", ["KITE_BENCH_TABS": tabs], timeout: 300)
            for row in results {
                guard let phase = row["phase"] as? String else { continue }
                for key in ["app", "web", "gpu", "network", "webProcesses", "liveTabs"] {
                    if let value = row[key] as? Double { report("memory\(tabs).\(phase).\(key)", [value]) }
                    else if let value = row[key] as? Int { report("memory\(tabs).\(phase).\(key)", [Double(value)]) }
                }
            }
        }
    }

    func testIdle() {
        let results = scenario("idle", [:], timeout: 180)
        for row in results {
            guard let phase = row["phase"] as? String else { continue }
            for (key, value) in row where key != "phase" && key != "scenario" {
                if let number = value as? Double { report("idle.\(phase).\(key)", [number]) }
                else if let flag = value as? Bool { report("idle.\(phase).\(key)", [flag ? 1 : 0]) }
            }
        }
    }

    /// Frames while things move (the simulator can't run Instruments' Animation Hitches): a
    /// long page scrolled down and up, the tab overview of 30 restored tabs opened, scrolled
    /// and closed (`BenchScenario.scroll`). Hitch = a frame more than half a frame late.
    func testScroll() {
        let urls = (0..<30).map { "http://\($0 % 2 == 0 ? "127.0.0.1" : "localhost"):\(server.port)/article?\($0)" }.joined(separator: " ")
        var environment = ["KITE_BENCH_SESSION": urls]
        warmUp(environment)
        environment["KITE_BENCH_SCENARIO"] = "scroll"
        for _ in 0..<max(1, runs / 3) {
            let results = launch(environment, until: "done", timeout: 180).results
            for row in results {
                guard var phase = row["phase"] as? String else { continue }
                if phase.hasPrefix("overviewOpen") { phase = "overviewOpen" }
                if phase.hasPrefix("overviewClose") { phase = "overviewClose" }
                for key in ["frames", "hitches", "hitchMsPerS", "longestMs"] {
                    if let value = row[key] as? Double { report("scroll.\(phase).\(key)", [value]) }
                    else if let value = row[key] as? Int { report("scroll.\(phase).\(key)", [Double(value)]) }
                }
            }
        }
    }
}
