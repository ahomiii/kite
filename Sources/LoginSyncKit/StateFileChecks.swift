#if DEBUG
import Foundation

/// Tests of how sync states reach the disk (`StateFile`), run by LoginSyncSmoke: what a crash at any
/// point leaves, that nothing is written for nothing, and what a change costs. Made-up data only.
public enum StateFileChecks {
    public static func run(in folder: URL, check: (Bool, String) -> Void) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        logins(folder.appendingPathComponent("Big.state"), check)
        records(folder.appendingPathComponent("Big.cloudkit"), check)
        order(folder, check)
    }

    private static func digest(_ i: Int) -> String { SyncDigest.salted(Data("\(i)".utf8), salt: Data(repeating: 7, count: 32)) }
    private static func size(_ url: URL) -> Int { (try? Data(contentsOf: url).count) ?? -1 }
    private static func log(_ url: URL) -> URL { URL(fileURLWithPath: url.path + ".log") }
    private static func copy(_ url: URL, to name: String) -> URL {
        let new = url.deletingLastPathComponent().appendingPathComponent(name)
        for (a, b) in [(url, new), (log(url), log(new))] {
            try? FileManager.default.removeItem(at: b)
            try? FileManager.default.copyItem(at: a, to: b)
        }
        return new
    }

    /// 130 sites, about 300 KB.
    static func bigLoginState() -> SyncStateFile {
        var state = SyncStateFile.fresh()
        for site in 0..<130 {
            var entries: [String: BaselineEntry] = [:]
            for i in 0..<18 {
                entries["c\u{1F}name\(i)\u{1F}.site\(site).example\u{1F}/"] =
                    BaselineEntry(digest: digest(site * 100 + i), modified: Date(timeIntervalSince1970: 1_790_000_000 + Double(i)), expires: 1_900_000_000)
            }
            state.sites["site\(site).example"] = entries
        }
        state.joined = true
        return state
    }

    private static func logins(_ url: URL, _ check: (Bool, String) -> Void) {
        let file = StateFile<SyncStateFile>(url: url)
        var state = bigLoginState()
        file.save(state)
        file.flush()
        let whole = size(url)
        check(whole > 200_000 && !FileManager.default.fileExists(atPath: log(url).path), "state file: a first save is one snapshot (\(whole / 1024) KB)")

        var before = file.bytesWritten
        state.sites["site3.example"] = state.sites["site3.example"]!.mapValues { $0 }   // the same, newly built
        state.lastSync = Date()
        for _ in 0..<20 { file.save(state) }
        check(file.bytesWritten == before, "state file: nothing is written when nothing changed")

        let key = state.sites["site5.example"]!.keys.sorted()[0]
        state.sites["site5.example"]![key] = BaselineEntry(digest: digest(-1), modified: Date(timeIntervalSince1970: 1_800_000_000))
        state.dirty = ["site5.example"]
        file.save(state)
        var cost = file.bytesWritten - before
        check(cost > 0 && cost < 2048 && size(url) == whole, "state file: one changed cookie costs \(cost) bytes, not \(whole / 1024) KB")

        // A crash now: what is on the disk has everything, with a sign-out and a forgotten site.
        state.sites["site6.example"]![state.sites["site6.example"]!.keys.sorted()[0]] = BaselineEntry(digest: nil, modified: Date(timeIntervalSince1970: 1_800_000_001))
        state.sites["site7.example"] = nil
        state.sites["new.example"] = ["c\u{1F}a\u{1F}.new.example\u{1F}/": BaselineEntry(digest: digest(1), modified: Date(timeIntervalSince1970: 1), flags: .fresh)]
        state.rejected["site8.example"] = Date(timeIntervalSince1970: 1_800_000_002)
        file.save(state)
        before = file.bytesWritten   // waits for it
        let crashed = copy(url, to: "Crashed.state")
        check(StateFile<SyncStateFile>(url: crashed).load() == state, "state file: after a crash the snapshot and its log give the last state")

        // A record cut short by the crash: everything before it counts, and the next save repairs the file.
        var older = state
        state.sites["site9.example"] = nil
        file.save(state)
        _ = file.bytesWritten
        let torn = copy(url, to: "Torn.state")
        if let whole = try? Data(contentsOf: log(torn)) { try? whole.dropLast(5).write(to: log(torn)) }
        let reader = StateFile<SyncStateFile>(url: torn)
        older.lastSync = state.lastSync
        check(reader.load() == older, "state file: a torn last record is ignored, those before it count")
        older.dirty = ["site1.example"]
        reader.save(older)
        _ = reader.bytesWritten
        check(StateFile<SyncStateFile>(url: copy(torn, to: "Again.state")).load() == older, "state file: and the next save is readable again")

        // An older Kite rewrote the snapshot: the log isn't its own.
        let replaced = copy(url, to: "Replaced.state")
        let other = SyncStateFile.fresh()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try? encoder.encode(other).write(to: replaced, options: .atomic)
        check(StateFile<SyncStateFile>(url: replaced).load() == other, "state file: a log of another snapshot is ignored")

        file.flush()
        check(!FileManager.default.fileExists(atPath: log(url).path) && (try? PropertyListDecoder().decode(SyncStateFile.self, from: Data(contentsOf: url))) == state,
              "state file: a quit leaves one snapshot, as older versions read it")
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        check(mode == 0o600, "state file: readable by its owner only")

        // Many changes: the log stays bounded, and the files still give the last state.
        before = file.bytesWritten
        for i in 0..<2000 {
            state.sites["site\(i % 130).example"]?["c\u{1F}name1\u{1F}.site\(i % 130).example\u{1F}/"] = BaselineEntry(digest: digest(i), modified: Date(timeIntervalSince1970: Double(i)))
            state.dirty = ["site\(i % 130).example"]
            file.save(state)
        }
        cost = (file.bytesWritten - before) / 2000
        check(size(log(url)) <= size(url) + 4096 && cost < 2048 && StateFile<SyncStateFile>(url: copy(url, to: "Many.state")).load() == state,
              "state file: 2000 changes cost \(cost) bytes each, the log stays under the snapshot's size")

        file.remove()
        check(StateFile<SyncStateFile>(url: url).load() == nil && !FileManager.default.fileExists(atPath: log(url).path), "state file: forgetting it removes both files")
    }

    /// 1000 records, about 1.25 MB, as `CloudKitTransport` keeps them.
    static func bigRecordState() -> CloudKitState {
        var state = CloudKitState()
        for i in 0..<1000 {
            let name = UUID().uuidString
            state.recordNames["site\(i).example"] = name
            state.systemFields[name] = Data((0..<1200).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ i) })
        }
        state.token = Data(repeating: 1, count: 200)
        (state.zoneMade, state.subscribed) = (true, true)
        return state
    }

    private static func records(_ url: URL, _ check: (Bool, String) -> Void) {
        let file = StateFile<CloudKitState>(url: url)
        var state = bigRecordState()
        file.save(state)
        file.flush()
        let whole = size(url)
        var before = file.bytesWritten
        for _ in 0..<20 { file.save(state) }
        check(file.bytesWritten == before, "record state: a fetch that found nothing writes nothing")
        state.token = Data(repeating: 2, count: 200)
        state.systemFields[state.recordNames["site4.example"]!] = Data(repeating: 9, count: 1200)
        state.deletions = [state.recordNames["site5.example"]!]
        state.recordNames["site5.example"] = nil
        before = file.bytesWritten
        file.save(state)
        let cost = file.bytesWritten - before
        check(cost > 0 && cost < 4096, "record state: one sent record costs \(cost) bytes, not \(whole / 1024) KB")
        check(StateFile<CloudKitState>(url: copy(url, to: "Crashed.cloudkit")).load() == state, "record state: after a crash the token and the records belong together")
        file.remove()
    }

    /// The transport's token never gets ahead of the engine's state.
    private static func order(_ folder: URL, _ check: (Bool, String) -> Void) {
        let blocked = folder.appendingPathComponent("blocked")
        try? Data().write(to: blocked)   // a file where the engine's folder should be: its writes fail
        let engine = StateFile<SyncStateFile>(url: blocked.appendingPathComponent("Logins.state"))
        let transport = StateFile<CloudKitState>(url: folder.appendingPathComponent("Order.cloudkit"))
        var state = CloudKitState()
        state.token = Data([1])
        let saved = engine.save(.fresh())
        transport.save(state, if: saved)
        check(transport.bytesWritten == 0, "record state: no change token is stored when the engine's state couldn't be")
        try? FileManager.default.removeItem(at: blocked)
        transport.save(state, if: engine.save(.fresh()))
        check(transport.bytesWritten > 0 && engine.bytesWritten > 0, "record state: it is once that worked")
    }
}
#endif
