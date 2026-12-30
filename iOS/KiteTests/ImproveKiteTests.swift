import XCTest
@testable import Kite

/// "Help improve Kite" on iOS: the report, which nets go up and when, and erasing. A stub
/// transport records the requests; nothing reaches the real server.
@MainActor
final class ImproveKiteTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    private var transport: StubTransport!
    private var clock = Date(timeIntervalSince1970: 2_000_000_000)

    /// Answers every request with `ok` and keeps it.
    final class StubTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []
        var ok = true
        var requests: [URLRequest] { lock.withLock { stored } }
        func send(_ request: URLRequest) -> Bool { lock.withLock { stored.append(request); return ok } }
        func reset() { lock.withLock { stored = [] } }
    }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("improve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = "ImproveKiteTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        transport = StubTransport()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }

    private var health: HealthMonitor!

    /// The client under test. `afterSend` runs on the main actor after each request (a switch
    /// turned off while uploading).
    private func make(afterSend: (@MainActor (ImproveKite) -> Void)? = nil) -> ImproveKite {
        let transport = transport!
        health = HealthMonitor(file: folder.appendingPathComponent("health.json"))
        final class Box: @unchecked Sendable { weak var improve: ImproveKite? }
        let box = Box()
        let improve = ImproveKite(defaults: defaults, folder: folder, endpoint: URL(string: "https://telemetry.invalid")!, health: health) { request in
            let ok = transport.send(request)
            if let afterSend { await MainActor.run { if let improve = box.improve { afterSend(improve) } } }
            return ok
        }
        box.improve = improve
        improve.now = { [unowned self] in self.clock }
        return improve
    }

    /// A TinyNet file as the Mac writes it: magic, format, schema, layer sizes, samples, extras, weights.
    private func net(schema: UInt32 = 3, sizes: [UInt32] = [8, 4, 1], samples: UInt64 = 120,
                     extras: [String: Float] = ["holdoutAUC": 0.81], weights: Int = 64, seed: UInt8 = 1) -> Data {
        var data = Data()
        func put32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put32(0x4E4E_544B)
        put32(1)
        put32(schema)
        put32(UInt32(sizes.count))
        sizes.forEach(put32)
        withUnsafeBytes(of: samples.littleEndian) { data.append(contentsOf: $0) }
        put32(UInt32(extras.count))
        for (key, value) in extras {
            let bytes = Array(key.utf8)
            data.append(UInt8(bytes.count & 0xff))
            data.append(UInt8(bytes.count >> 8))
            data.append(contentsOf: bytes)
            put32(value.bitPattern)
        }
        data.append(contentsOf: [UInt8](repeating: seed, count: weights))
        return data
    }

    private func write(_ data: Data, _ name: String) throws {
        try data.write(to: folder.appendingPathComponent(name))
    }

    private func paths() -> [String] { transport.requests.compactMap { $0.url?.path } }

    // MARK: Files

    func testOnlyNetsAreRead() throws {
        try write(net(), "search.net")
        try write(net(seed: 2), "pointer.net")
        try write(net(), "search-selftest.net")
        try write(Data("not a net".utf8), "broken.net")
        try write(Data(repeating: 7, count: 32), "salt")
        try write(Data(repeating: 7, count: 32), "search.samples")
        try write(Data(repeating: 7, count: 32), "nextsite.priors")
        try write(Data("{}".utf8), "nav.journal")
        XCTAssertEqual(ImproveKite.readNets(in: folder).map(\.name), ["pointer", "search"])
    }

    func testHeader() throws {
        let header = try XCTUnwrap(ImproveKite.NetHeader(net(schema: 7, sizes: [16, 8, 2], samples: 5000, extras: ["k": 2.5])))
        XCTAssertEqual(header.schema, 7)
        XCTAssertEqual(header.sizes, [16, 8, 2])
        XCTAssertEqual(header.samples, 5000)
        XCTAssertEqual(header.extras, ["k": 2.5])
        XCTAssertNil(ImproveKite.NetHeader(Data([0x4B, 0x54, 0x4E, 0x4E])), "a cut-off header is no net")
        var wrongFormat = net()
        wrongFormat[4] = 9
        XCTAssertNil(ImproveKite.NetHeader(wrongFormat))
    }

    // MARK: Consent and schedule

    func testNothingIsSentWithoutConsent() async throws {
        try write(net(), "search.net")
        let improve = make()
        await improve.run()
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertFalse(improve.hasSharedData, "no install id is made before something is shared")
    }

    func testEarlierSwitchesDontTurnSharingOn() async throws {
        defaults.set(true, forKey: "shareUsageStats")
        defaults.set(true, forKey: "shareModels")
        try write(net(), "search.net")
        let improve = make()
        XCTAssertFalse(improve.isEnabled, "the one switch covers more than they did: the user turns it on")
        XCTAssertNil(defaults.object(forKey: "shareUsageStats"))
        XCTAssertNil(defaults.object(forKey: "shareModels"))
        await improve.run()
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testConsentBelongsToTheNotice() {
        let improve = make()
        improve.isEnabled = true
        XCTAssertTrue(improve.isEnabled)
        XCTAssertEqual(defaults.bool(forKey: ImproveKite.telemetryKey), true)
        defaults.set("2020-01-01", forKey: "improve.noticeVersion")
        XCTAssertFalse(improve.isEnabled, "a newer notice: off until turned on again")
        improve.isEnabled = true
        improve.isEnabled = false
        XCTAssertFalse(defaults.bool(forKey: ImproveKite.telemetryKey))
    }

    func testNoticeIsTheMacs() throws {
        let source = try String(contentsOf: Self.repo.appendingPathComponent("Sources/Kite/Features/Onboarding/Onboarding.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("static let termsVersion = \"\(ImproveKite.noticeVersion)\""),
                      "a new Privacy Notice on the Mac needs ImproveKite.noticeVersion (and the iOS wording) checked")
    }

    /// The repository (tests run in the simulator, which reads the Mac's files).
    private static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testUsageReportOnceADay() async throws {
        let improve = make()
        improve.isEnabled = true
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage"])
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let id = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Kite-Install"))
        XCTAssertNotNil(id.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", options: .regularExpression),
                        "the server's install id pattern")
        let version = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Kite-Version"))
        XCTAssertTrue(version.hasSuffix("+ios"))
        XCTAssertNotNil(version.range(of: "^[0-9A-Za-z.+-]{1,32}$", options: .regularExpression), "the server's version pattern")
        XCTAssertTrue(["stable", "beta"].contains(request.value(forHTTPHeaderField: "X-Kite-Channel") ?? ""))
        XCTAssertTrue(["iOS", "iPadOS"].contains(request.value(forHTTPHeaderField: "X-Kite-Platform") ?? ""), "the server's platforms")

        transport.reset()
        clock += 3600
        await improve.run()
        XCTAssertTrue(transport.requests.isEmpty, "one report a day")
        clock += 23 * 3600
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage"])
    }

    func testUsageReportIsTheMacsFormat() async throws {
        try write(net(), "search.net")
        let improve = make()
        improve.isEnabled = true
        await improve.run()
        let body = try XCTUnwrap(transport.requests.first?.httpBody)
        XCTAssertLessThan(body.count, 16 * 1024)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(report["v"] as? Int, 1)
        XCTAssertEqual(Set(report.keys), ["v", "build", "platform", "iOS", "arch", "ramGB", "interface", "performanceMode",
                                          "adBlocking", "windows", "tabs", "liveTabs", "compactedTabs", "predict", "nets", "health"])
        // Every key of the Mac's report but its OS version (`macOS`; here `platform` and `iOS`).
        let mac = try Self.macReportKeys()
        XCTAssertFalse(mac.isEmpty)
        XCTAssertEqual(mac.subtracting(["macOS"]), Set(report.keys).subtracting(["platform", "iOS"]))
        XCTAssertEqual(report["platform"] as? String, ImproveKite.platform)
        let nets = try XCTUnwrap(report["nets"] as? [String: [String: Any]])
        XCTAssertEqual(nets["search"]?["schema"] as? Int, 3)
        XCTAssertEqual(nets["search"]?["sizes"] as? [Int], [8, 4, 1])
        let health = try XCTUnwrap(report["health"] as? [String: Int])
        XCTAssertTrue(Set(health.keys).isSubset(of: try Self.macHealthKeys()), "the Mac's health keys, those iOS measures")
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("http"), "no addresses")
    }

    /// The keys of the Mac's `usageReport()` (Sources/Kite/Features/ImproveKite/ImproveKite.swift).
    private static func macReportKeys() throws -> Set<String> {
        let source = try String(contentsOf: repo.appendingPathComponent("Sources/Kite/Features/ImproveKite/ImproveKite.swift"), encoding: .utf8)
        guard let start = source.range(of: "func usageReport()"), let end = source.range(of: "func modelFiles", range: start.upperBound..<source.endIndex) else { return [] }
        return keys(in: String(source[start.upperBound..<end.lowerBound]))
    }

    private static func macHealthKeys() throws -> Set<String> {
        let source = try String(contentsOf: repo.appendingPathComponent("Sources/Kite/Features/ImproveKite/HealthMonitor.swift"), encoding: .utf8)
        guard let start = source.range(of: "func summaryDictionary()"), let end = source.range(of: "func exportCompressedLogs", range: start.upperBound..<source.endIndex) else { return [] }
        return keys(in: String(source[start.upperBound..<end.lowerBound]))
    }

    private static func keys(in text: String) -> Set<String> {
        let regex = try! NSRegularExpression(pattern: #""([A-Za-z0-9]+)":"#)
        return Set(regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } })
    }

    func testLogsGoWithTheReport() async throws {
        let improve = make()
        health.start()
        defer { health.stop() }
        health.recordMemoryPressure(critical: false)
        health.recordDownloadFailure(errorCode: -1009)
        improve.isEnabled = true
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage", "/v1/samples/logs"])
        let logs = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(logs.value(forHTTPHeaderField: "X-Kite-Encoding"), "zlib")
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((logs.value(forHTTPHeaderField: "X-Kite-Meta") ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(meta["events"] as? Int, 2)
        let raw = try (XCTUnwrap(logs.httpBody) as NSData).decompressed(using: .zlib) as Data
        let events = try JSONDecoder().decode([HealthMonitor.DiagnosticEvent].self, from: raw)
        XCTAssertEqual(events.map(\.cat), ["memoryPressure", "downloadErr"])
        XCTAssertEqual(events.last?.code, "os_-1009")
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transport.requests.first?.httpBody)) as? [String: Any])
        XCTAssertEqual((report["health"] as? [String: Int])?["memoryWarnings"], 1)
        XCTAssertTrue(health.events.isEmpty, "sent: counting starts again")
        XCTAssertEqual(health.counters, HealthMonitor.Counters())
    }

    func testHealthCountsOnlyWhileSharing() {
        let monitor = HealthMonitor(file: folder.appendingPathComponent("h.json"))
        monitor.recordMemoryPressure(critical: true)
        XCTAssertTrue(monitor.events.isEmpty, "not running: nothing is counted")
        monitor.start()
        monitor.recordFreeze(durationMs: 1200, phase: "hang")
        monitor.recordFreeze(durationMs: 50)
        XCTAssertEqual(monitor.counters.freezes1000ms, 1)
        XCTAssertEqual(monitor.counters.maxFreezeMs, 1200)
        XCTAssertEqual(monitor.events.count, 1, "under 100 ms is no freeze (the Mac's threshold)")
        monitor.stop()
        XCTAssertEqual(monitor.counters, HealthMonitor.Counters(), "turned off: forgotten")
        XCTAssertTrue(monitor.events.isEmpty)
    }

    func testFailedReportIsRetried() async throws {
        transport.ok = false
        let improve = make()
        improve.isEnabled = true
        await improve.run()
        transport.ok = true
        clock += 60
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage", "/v1/usage"])
    }

    // MARK: Models

    func testModelsGoUpOnceADayAndOnlyWhenChanged() async throws {
        try write(net(), "search.net")
        try write(net(seed: 3), "pointer.net")
        let improve = make()
        improve.isEnabled = true
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage", "/v1/models/pointer", "/v1/models/search"])
        let upload = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(upload.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(upload.value(forHTTPHeaderField: "X-Kite-Schema"), "3")
        XCTAssertEqual(upload.value(forHTTPHeaderField: "X-Kite-Platform"), ImproveKite.platform)
        let meta = try XCTUnwrap(upload.value(forHTTPHeaderField: "X-Kite-Meta"))
        XCTAssertLessThanOrEqual(meta.utf8.count, 2048)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(meta.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["platform"] as? String, ImproveKite.platform)
        XCTAssertEqual(upload.httpBody, try Data(contentsOf: folder.appendingPathComponent("search.net")), "the file as Kite stores it")

        transport.reset()
        try write(net(seed: 9), "search.net")
        clock += 3600
        await improve.run()
        XCTAssertTrue(transport.requests.isEmpty, "at most once a day each, changed or not")

        clock += 24 * 3600
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage", "/v1/models/search"], "after a day only the net that changed")

        transport.reset()
        clock += 24 * 3600
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage"], "unchanged nets aren't sent again")
    }

    func testModelsDueSkipsLargeFiles() throws {
        let big = ImproveKite.Net(name: "big", data: net(weights: ImproveKite.maxModelUploadBytes), header: try XCTUnwrap(ImproveKite.NetHeader(net())))
        let small = ImproveKite.Net(name: "small", data: net(), header: try XCTUnwrap(ImproveKite.NetHeader(net())))
        XCTAssertEqual(ImproveKite.modelsDue([big, small], sent: [:], times: [:], now: 1e9).map(\.0.name), ["small"])
    }

    func testConsentIsReadBeforeEveryRequest() async throws {
        try write(net(), "search.net")
        let improve = make { $0.isEnabled = false }
        improve.isEnabled = true
        health.start()
        defer { health.stop() }
        health.recordMemoryPressure(critical: false)
        await improve.run()
        XCTAssertEqual(paths(), ["/v1/usage"], "turned off during the first request: nothing after it")
    }

    // MARK: Erasing

    func testDeleteSharedData() async throws {
        let improve = make()
        improve.isEnabled = true
        await improve.run()
        let id = try XCTUnwrap(transport.requests.first?.value(forHTTPHeaderField: "X-Kite-Install"))
        XCTAssertTrue(improve.hasSharedData)

        let done = expectation(description: "deleted")
        improve.deleteSharedData { error in
            XCTAssertNil(error)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        let request = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.path, "/v1/installs/" + id)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Kite-Install"), id)
        XCTAssertFalse(improve.hasSharedData)

        transport.reset()
        await improve.run()
        let newID = try XCTUnwrap(transport.requests.first?.value(forHTTPHeaderField: "X-Kite-Install"))
        XCTAssertNotEqual(newID, id, "later reports aren't linked to what was erased")
    }

    func testFailedDeleteKeepsTheID() async throws {
        let improve = make()
        improve.isEnabled = true
        await improve.run()
        transport.ok = false
        let done = expectation(description: "answered")
        improve.deleteSharedData { error in
            XCTAssertNotNil(error)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertTrue(improve.hasSharedData, "still deletable later")
    }

    func testSharedClientNeverStartsInTests() {
        XCTAssertTrue(BrowserData.isUnitTestRun)
        XCTAssertFalse(ImproveKite.shared.sending)
        XCTAssertFalse(HealthMonitor.shared.isRunning)
    }
}
