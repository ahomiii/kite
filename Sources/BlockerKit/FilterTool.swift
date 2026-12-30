import Foundation
import PublicSuffixList

/// The filter-list converter, a separate program: `kite-filter-tool` (GPL-3.0-only, source in
/// `Tools/kite-filter-tool/`, built from AdGuard's SafariConverterLib). BlockerKit links none of
/// that library; it runs the program and reads its output, which is plain data (WebKit JSON, rule
/// text, NDJSON; the formats are documented at the top of the tool's `main.swift`).
///
/// Used where rule sets are (re)built: the bundled data tool, the hourly update and the first
/// launch's index build, all normally inside BlockerKit's worker process. If the program is
/// missing or fails, the conversion fails and the previously built rules stay in use.
enum FilterTool {
    static let executableName = "kite-filter-tool"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "kite-filter-tool: \(message)" }
    }

    /// Set by `ContentBlocker.Options.filterTool` (tests, tools); otherwise `locate()` decides.
    nonisolated(unsafe) static var override: URL?
    private static let lock = NSLock()

    /// `Contents/Helpers/kite-filter-tool` in an app bundle; beside the running executable for
    /// SwiftPM builds (the data tool, the smoke test). `KITE_FILTER_TOOL` overrides both.
    static var executable: URL? {
        lock.withLock {
            if let override { return override }
            if let path = ProcessInfo.processInfo.environment["KITE_FILTER_TOOL"], !path.isEmpty {
                return URL(fileURLWithPath: path)
            }
            var candidates: [URL] = []
            if let main = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() {
                candidates.append(main.appendingPathComponent("../Helpers/\(executableName)").standardizedFileURL)
                candidates.append(main.appendingPathComponent(executableName))
            }
            let launched = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
            candidates.append(launched.appendingPathComponent(executableName))
            return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
    }

    // MARK: - convert

    struct ConvertJob: Sendable {
        var rules: [String]
        var advanced = false
        var genericCosmetics = false
        /// nil: the library's limit for Safari 26.
        var maxRules: Int? = Int.max
    }

    /// What the converter returns for one job (the fields BlockerKit reads).
    struct Conversion: Sendable {
        var sourceRules: Int
        var safariRules: Int
        var advancedRules: Int
        var errors: Int
        /// The WebKit content rule list (a JSON array).
        var safariJSON: Data
        /// Rules WebKit cannot run, one per line (empty unless `advanced`).
        var advancedText: String
        var genericSelectors: [String]
        /// WebKit JSON of the generic hiding exceptions, nil when there are none.
        var genericExceptionsJSON: String?
    }

    static func convert(_ rules: [String], advanced: Bool = false, genericCosmetics: Bool = false,
                        maxRules: Int? = Int.max) throws -> Conversion {
        try convert([ConvertJob(rules: rules, advanced: advanced, genericCosmetics: genericCosmetics, maxRules: maxRules)])[0]
    }

    /// Several conversions in one run of the program (e.g. one per `$denyallow` group).
    static func convert(_ jobs: [ConvertJob]) throws -> [Conversion] {
        guard !jobs.isEmpty else { return [] }
        var input = Data()
        for job in jobs {
            let text = Data(lineText(job.rules).utf8)
            var options: [String: Any] = ["bytes": text.count, "advanced": job.advanced, "genericCosmetics": job.genericCosmetics]
            options["maxRules"] = job.maxRules.map { $0 as Any } ?? NSNull()
            input.append(try JSONSerialization.data(withJSONObject: options))
            input.append(0x0A)
            input.append(text)
        }
        let output = try run(["convert"], input: input)
        var results: [Conversion] = []
        var position = output.startIndex
        for _ in jobs {
            guard let newline = output[position...].firstIndex(of: 0x0A),
                  let header = try JSONSerialization.jsonObject(with: output[position..<newline]) as? [String: Any],
                  let sections = header["sections"] as? [[Any]] else { throw Failure(message: "unreadable conversion output") }
            position = newline + 1
            var parts: [String: Data] = [:]
            for section in sections {
                guard section.count == 2, let name = section[0] as? String, let bytes = section[1] as? Int,
                      bytes >= 0, position + bytes <= output.endIndex else { throw Failure(message: "truncated conversion output") }
                parts[name] = output[position..<(position + bytes)]
                position += bytes
            }
            let selectors = parts["genericSelectors"].map { String(decoding: $0, as: UTF8.self) } ?? ""
            let exceptions = parts["genericExceptions"].map { String(decoding: $0, as: UTF8.self) } ?? ""
            results.append(Conversion(
                sourceRules: header["sourceRules"] as? Int ?? 0, safariRules: header["safariRules"] as? Int ?? 0,
                advancedRules: header["advancedRules"] as? Int ?? 0, errors: header["errors"] as? Int ?? 0,
                safariJSON: Data(parts["safari"] ?? Data()),
                advancedText: parts["advanced"].map { String(decoding: $0, as: UTF8.self) } ?? "",
                genericSelectors: selectors.isEmpty ? [] : selectors.components(separatedBy: "\n"),
                genericExceptionsJSON: exceptions.isEmpty ? nil : exceptions))
        }
        return results
    }

    // MARK: - export-advanced

    /// The advanced rules of `text` as the tool's NDJSON (header line, then one rule per line).
    static func exportAdvanced(_ text: String) throws -> Data {
        try run(["export-advanced"], input: Data(text.utf8))
    }

    // MARK: - Running the program

    /// Rules one per line. A rule cannot contain a line feed (lists are split at them); one
    /// that does would split into two, so it is left out.
    private static func lineText(_ rules: [String]) -> String {
        if rules.contains(where: { $0.contains("\n") }) {
            blockerLog.error("FilterTool: left out rules containing a line feed")
            return rules.filter { !$0.contains("\n") }.joined(separator: "\n")
        }
        return rules.joined(separator: "\n")
    }

    static func run(_ arguments: [String], input: Data) throws -> Data {
        #if os(macOS)
        guard let executable else { throw Failure(message: "not found next to the app") }
        let process = Process()
        process.executableURL = executable
        var arguments = arguments
        if let psl = PublicSuffixList.resourceDirectory ?? Bundle.main.resourceURL?.appendingPathComponent("Blocker/psl", isDirectory: true),
           FileManager.default.fileExists(atPath: psl.path) {
            arguments += ["--psl", psl.path]
        }
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        // Feed and drain at once: either side can fill a pipe's buffer.
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        final class Collected: @unchecked Sendable { var data = Data() }
        let errors = Collected()
        DispatchQueue.global(qos: .utility).async(group: group) {
            errors.data = stderr.fileHandleForReading.readDataToEndOfFile()
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        let errorText = errors.data
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let message = String(decoding: errorText.suffix(2000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: "\(arguments.first ?? "") failed (status \(process.terminationStatus)): \(message)")
        }
        return output
        #else
        // iOS cannot start processes: rules must arrive converted (see Sources/BlockerKit/README.md).
        throw Failure(message: "unavailable on this platform")
        #endif
    }
}
