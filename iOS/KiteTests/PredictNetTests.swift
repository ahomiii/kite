import CryptoKit
import XCTest
@testable import Kite

/// Typing on iOS through the Mac's own predictor files (docs/ios-preload.md, "Typing"): the
/// rules first, Net A's features, samples, training, the gate, the files and their format.
@MainActor
final class PredictNetTests: PredictTestCase {
    private var calls: [(urls: [URL], load: [Bool], searches: [Bool])] = []
    private var savedSites = SearchPredictor.historySites

    override func setUp() async throws {
        try await super.setUp()
        Predict.forget()
        let predictor = SearchPredictor.shared
        predictor.environment.preloadPages = { [weak self] urls, _, load, searches in self?.calls.append((urls, load, searches)) }
        predictor.environment.typingEnded = { _ in }
        predictor.environment.committed = { _ in }
        predictor.learning.automatic = false
        savedSites = SearchPredictor.historySites
        SearchPredictor.historySites = { done in
            done(["example.com", "news.example", "shop.example", "docs.example"].enumerated().map { i, host in
                SearchPretrain.Site(host: host, visits: 40 - i * 5, lastVisit: Date().addingTimeInterval(-Double(i) * 3_600))
            })
        }
    }

    override func tearDown() async throws {
        let predictor = SearchPredictor.shared
        predictor.environment = .live
        predictor.learning = .init()
        predictor.onLoggedForTesting = nil
        predictor.onTrained = nil
        predictor.gateForTesting = nil
        SearchPredictor.historySites = savedSites
        Predict.forget()
        try await super.tearDown()
    }

    private let example = URL(string: "https://example.com/")!

    /// What the iOS suggestion list gives for "exa": the Top Hit (5 visits) and a remote suggestion.
    private func suggestions() -> [Suggestion] {
        [Suggestion(kind: .topHit, title: "Example", url: example, visits: 5, lastVisit: Date()),
         Suggestion(kind: .search, title: "example domain", query: "example domain")]
    }

    func testSharedNetShape() {
        XCTAssertEqual(SearchFeatures.count, 29)
        XCTAssertEqual(SearchNet.sizes, [29, 32, 16, 1])
        XCTAssertEqual(SearchNet.schemaVersion, 2)
        XCTAssertEqual(SearchNet.width, 34)
    }

    func testSuggestionsBecomeTheMacsRows() {
        let rows = AddressBarPrediction.rows(for: suggestions() + [Suggestion(kind: .openTab, title: "Tab", url: example, tabID: UUID())],
                                             typed: "exa", engine: .duckDuckGo)
        XCTAssertEqual(rows.map(\.kind), [.search, .openTab, .history, .search])
        XCTAssertEqual(rows[0].url, SearchEngine.duckDuckGo.searchURL(for: "exa"))
        XCTAssertEqual(rows[2].visits, 5)
        XCTAssertEqual(rows[3].url, SearchEngine.duckDuckGo.searchURL(for: "example domain"))
        let typedURL = AddressBarPrediction.rows(for: [], typed: "example.com/a", engine: .duckDuckGo)
        XCTAssertEqual(typedURL.first?.kind, .url)
        XCTAssertEqual(typedURL.first?.url?.host, "example.com")
    }

    /// Rule 1 of the scorer: a history hit the text prefixes, ≥ 2 characters typed, ≥ 3 visits.
    func testRulesLoadAVisitedSite() async throws {
        let rows = AddressBarPrediction.rows(for: suggestions(), typed: "exa")
        SearchPredictor.barChanged(rows, typed: "exa", in: store)
        let asked = await TestBrowser.wait(timeout: 2) { !self.calls.isEmpty }
        XCTAssertTrue(asked)
        XCTAssertEqual(calls.last?.urls.first, example)
        XCTAssertEqual(calls.last?.load.first, true)
        SearchPredictor.barClosed(in: store)
    }

    /// Rule 2: text that is no address, ≥ 3 characters: the search results page.
    func testRulesLoadTheSearchResultsPage() async throws {
        let rows = AddressBarPrediction.rows(for: [], typed: "kite browser", engine: .duckDuckGo)
        SearchPredictor.barChanged(rows, typed: "kite browser", in: store)
        let asked = await TestBrowser.wait(timeout: 2) { !self.calls.isEmpty }
        XCTAssertTrue(asked)
        XCTAssertEqual(calls.last?.urls.first, SearchEngine.duckDuckGo.searchURL(for: "kite browser"))
        XCTAssertEqual(calls.last?.load.first, true)
        XCTAssertEqual(calls.last?.searches.first, true)
        SearchPredictor.barClosed(in: store)
    }

    func testNothingForPrivateWindows() async throws {
        _ = newTab(isPrivate: true)
        SearchPredictor.barChanged(AddressBarPrediction.rows(for: suggestions(), typed: "exa"), typed: "exa", in: store)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(calls.isEmpty)
    }

    /// Commits become sample rows in the Mac's file, a training writes `search.net`, the gate
    /// lets the net rank.
    func testSamplesTrainingGateAndFiles() async throws {
        let predictor = SearchPredictor.shared
        var logged: [([[String]], String?)] = []
        predictor.onLoggedForTesting = { keys, opened in logged.append((keys, opened)) }
        for session in 0..<6 {
            for typed in ["e", "ex", "exa"] {
                SearchPredictor.barChanged(AddressBarPrediction.rows(for: suggestions(), typed: typed), typed: typed, in: store)
            }
            let rows = AddressBarPrediction.rows(for: suggestions(), typed: "exa")
            SearchPredictor.barCommitted(session == 5 ? rows[0] : rows[1], in: store)
        }
        XCTAssertEqual(logged.count, 6)
        XCTAssertEqual(logged.first?.0.count, 3, "a snapshot per distinct text")
        XCTAssertEqual(logged.first?.1, SearchFeatures.key(for: AddressBarPrediction.rows(for: suggestions(), typed: "exa")[1]))
        predictor.filesForTesting.drainForTesting()
        let samples = predictor.filesForTesting.samplesForTesting()
        XCTAssertEqual(samples.inputWidth + samples.targetWidth, SearchNet.width)
        XCTAssertGreaterThan(samples.rows, 0)

        var outcome: SearchNet.Outcome?
        var trained = false
        predictor.onTrained = { result in outcome = result; trained = true }
        let didTrain = await TestBrowser.wait(timeout: 20) {
            if !trained { predictor.trainNowForTesting() }
            return trained
        }
        XCTAssertTrue(didTrain, "trained (\(predictor.trainingStateForTesting))")
        XCTAssertNotNil(outcome)
        XCTAssertNotNil(predictor.net)
        XCTAssertFalse(predictor.netRanks, "the gate stays shut before 30 scored commits")
        predictor.gateForTesting = true
        XCTAssertTrue(predictor.netRanks)
        predictor.flushStatsForTesting()
        predictor.filesForTesting.drainForTesting()

        let directory = Predict.directory
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        XCTAssertTrue(names.isSuperset(of: ["salt", "search-v2.samples", "search.net", "search.stats"]), "\(names)")
        let saved = TinyNet.load(contentsOf: directory.appendingPathComponent("search.net"), schemaVersion: SearchNet.schemaVersion,
                                 sizes: SearchNet.sizes)
        XCTAssertEqual(saved?.net, predictor.net, "the file holds the net in use")

        Predict.forget()
        let left = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        XCTAssertTrue(left.isEmpty, "forget empties the folder: \(left)")
        XCTAssertNil(SearchPredictor.shared.net)
    }

    /// Nets are interchangeable with the Mac's: the same source writes the same bytes (an
    /// untrained net: the format and the seeded initialisation), and a net the Mac app's build
    /// trained and wrote (`macTrainedNet`, from `swiftc` on macOS: docs/ios-preload.md) loads here
    /// and predicts what it predicts there. (Training itself is not bit-identical between macOS
    /// and the iOS Simulator: their vector libraries round differently; the iOS-trained file
    /// round-trips here and loads on the Mac the same way.)
    func testNetFilesAreInterchangeableWithTheMac() throws {
        let fresh = try TinyNet(sizes: [29, 32, 16, 1], seed: 7).encoded(schemaVersion: 2, sampleCount: 0, extras: ["theta": 0.5])
        XCTAssertEqual(fresh.count, 6083)
        XCTAssertEqual(SHA256.hash(data: fresh).map { String(format: "%02x", $0) }.joined(),
                       "126998f1514f84b27b3916e5187083cc5a5bc5f1be3853b3cfbf3abc80424150", "byte for byte the Mac's file")

        let macFile = try XCTUnwrap(Data(base64Encoded: Self.macTrainedNet.replacingOccurrences(of: "\n", with: "")))
        let mac = try XCTUnwrap(TinyNet.decode(macFile, schemaVersion: 2, sizes: [29, 32, 16, 1]))
        XCTAssertEqual(mac.extras["theta"], 0.6)
        XCTAssertEqual(mac.sampleCount, 240)
        let inputs: [[Float]] = [(0..<29).map { Float($0) / 29 }, (0..<29).map { Float(29 - $0) / 29 }, (0..<29).map { $0 % 3 == 0 ? 1 : 0 }]
        for (input, expected) in zip(inputs, [Float(-0.4410429), -0.57576376, -0.8239486]) {
            XCTAssertEqual(mac.net.predict(input)[0], expected, accuracy: 1e-5, "the Mac's net predicts the same here")
        }
        XCTAssertEqual(try mac.net.encoded(schemaVersion: 2, sampleCount: 240, extras: mac.extras), macFile, "written back unchanged")

        let ours = try referenceNetFile()
        let saved = try XCTUnwrap(TinyNet.decode(ours, schemaVersion: 2, sizes: [29, 32, 16, 1]))
        XCTAssertEqual(try saved.net.encoded(schemaVersion: 2, sampleCount: 240, extras: saved.extras), ours, "round trip")
        XCTAssertNil(TinyNet.decode(ours, schemaVersion: 1, sizes: [29, 32, 16, 1]), "another schema is refused")
        for (input, expected) in zip(inputs, [Float(-0.4410429), -0.57576376, -0.8239486]) {
            XCTAssertEqual(saved.net.predict(input)[0], expected, accuracy: 0.05, "trained here: close to the Mac's training")
        }
    }

    private static let macTrainedNet = """
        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
        vqBemD6aK9y+h559vQCHVLzGzpU95v9/vRyItL636JC9XJwuPkssqL6Tlk2+F+HEvAh8yb7BCqU+B63ZPQ4xvb03J7k+FM4tvs+f
        d77lKpS+KymhPbXM0L4y6kg9IkP2Pa+vRD6lqlw+FkPMPhQCUz6SIGK9cjCPPgQC4j5BAoO9AOOdvvJ+2r6hwo29khpVvvKhJ73M
        sLS+UYZuPlvewr5Yfcc+5aubPephwr7mC7W+rqrOvSlp/b1EqWs+Vtn2PXTzLb5lKoI+ClWnPmR6Q75A13O+MI6SvfK3zb53aIA+
        my1UPhF1nb70XD8+dSecvoJ3qT0PBjE+cNEaPv06jL7qlVq+9aKqvjwPzD6q4s4+1GZcPtDNrL6FmV6+C3/jPsXlL703eto+HQKe
        PoR/tzt92nK+VQWmviM45L1ChxY9YMDaPsNWrD46jjq+T1bovgolsr7XZN6+76HavM2zJz6IqcE9B3SqPnfc1D7fVNs+PIrdPtdy
        TzzS0LW9hlrsvtTyFj7Tz+g9ovSsvk+5ET7s5nS8QjTOPowVyL33i3A+9ov8ukB9CT53Xu2+6O6Nvlu70L6UnGq+eawOPnQAlj3h
        9Oa+bbRIPqin1T4JFb++V3srPjMvj74N3ae9dTRDPTlGD77+bN+9EMigvmv2Dz0v2FA+s8zUPhVIb7sKKmi+xvnNvu+n4b4TKt2+
        ysNpvoX8F70G1M0+QzmdPgiT171gU9M+m8aTPiRtdb5PRpi+i2UBvt/h6r72xYo+hYGSvn1/zr5nX9Q+EYa6vhaSAr3m2B+9DyfL
        PGI/xT56F10+A3elvmqNyj4PldE+TsY9PsnY/b0WzEa+tD7IPq3Skj4SQYo+3jJpvoig/rst5xC9rN+vvpJtlr7omUu9/o6dPpvM
        bL7A2zm+nhAsveXonL1WcI6+/04JPqj8uT5Z/Zu+LF8VPhbFfT75TRq9DuLbvVRAHb7BPkw+opWcvRFxvr5qA6q+g4C8vi0+0r0f
        Zsc9ZhELvvtpwj6n/L4+FYfDvvbvsT4Oh04+9sVcPff6kr6kiQE8HNW7vp7zRT6loZO91uQAviiFqb4POBy+3d2HPllxpTyCkU0+
        86z4PRgKcrxsyqS9+l9XvusZb76f6tI+Er8Vvshupz5V6Ka9Ed5MvdgVvb2J81K+DWeOvl2Ver0ttY0+M2h6Pl0LJr7HW2g+HA5t
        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
        mL7YaKm67aTlvkhtlL6/hzQ8ksf1WQ==
        """
}

/// A net trained from fixed samples and written in the Net A file format: the same code builds
/// `macTrainedNet` with the Mac app's sources (docs/ios-preload.md).
func referenceNetFile() throws -> Data {
    var state: UInt64 = 0x5EED
    func next() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(state >> 40) / 16_777_216
    }
    let inputs = 29, targets = 1, rows = 240
    var values: [Float] = []
    for _ in 0..<rows {
        var row = (0..<inputs).map { _ in next() }
        row.append(row[0] + row[3] > row[7] + 0.5 ? 1 : 0)
        values += row
    }
    let samples = Trainer.Samples(values: values, rows: rows, inputWidth: inputs, targetWidth: targets)
    let loss: Trainer.Loss = { output, target, gradient in
        let p = 1 / (1 + exp(-output[0]))
        gradient[0] = p - target[0]
        return -(target[0] * log(max(p, 1e-7)) + (1 - target[0]) * log(max(1 - p, 1e-7)))
    }
    var options = Trainer.Options()
    options.maxEpochs = 3
    guard let result = Trainer.train(TinyNet(sizes: [29, 32, 16, 1], seed: 7), on: samples, loss: loss, options: options) else {
        throw CocoaError(.featureUnsupported)
    }
    return try result.net.encoded(schemaVersion: 2, sampleCount: UInt64(rows), extras: ["theta": 0.6, "a": 1.25, "b": -0.5])
}
