import XCTest

/// What a Release build must not have. Unit tests are Debug builds, so this reads the sources.
final class RegressionReleaseTests: XCTestCase {
    /// The tests' launch hooks ("-KiteTestURLs …") worked in Release builds too.
    func testLaunchHooksAreOnlyInTestBuilds() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Kite")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: app.path), "no sources on this machine")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        let hook = #/(?:forKey: "Kite[A-Z]\w*"|processInfo\.arguments|CommandLine\.arguments)/#
        var guarded = 0, open: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            var blocks: [Bool] = []   // the #if blocks around a line: true, a test build's
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                let text = line.trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("#if") {
                    blocks.append(text == "#if DEBUG" || text == "#if DEBUG || KITE_BENCH")
                } else if text.hasPrefix("#else") {
                    blocks[blocks.count - 1] = false
                } else if text.hasPrefix("#endif") {
                    blocks.removeLast()
                } else if !text.hasPrefix("//"), text.contains(hook) {
                    if blocks.contains(true) { guarded += 1 } else { open.append("\(file.lastPathComponent):\(index + 1) \(text)") }
                }
            }
        }
        XCTAssertEqual(open, [], "read in every build")
        XCTAssertGreaterThan(guarded, 5, "the hooks are found")
    }
}
