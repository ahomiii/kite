import CryptoKit
import Foundation
import os

/// A sync state kept in a `StateFile`: what changed since the last write goes to the disk, not all of it.
protocol StoredState: Codable, Equatable, Sendable {
    associatedtype Change: Codable, Sendable
    /// What to write for `self` when the disk holds `old`.
    func change(since old: Self) -> StateChange<Change>
    mutating func apply(_ change: Change)
}

enum StateChange<Change: Sendable>: Sendable {
    case none
    case part(Change)
    /// Written as a new snapshot.
    case all
}

/// The entries of a dictionary that were set or removed.
struct DictionaryChange<Value: Codable & Equatable & Sendable>: Codable, Sendable {
    var changed: [String: Value] = [:]
    var removed: [String] = []
    var isEmpty: Bool { changed.isEmpty && removed.isEmpty }

    /// Quick when little changed: untouched inner dictionaries share their storage with the old ones.
    init(from old: [String: Value], to new: [String: Value]) {
        guard old != new else { return }
        for (key, value) in new where old[key] != value { changed[key] = value }
        removed = old.keys.filter { new[$0] == nil }
    }

    func apply(to values: inout [String: Value]) {
        for key in removed { values[key] = nil }
        values.merge(changed) { $1 }
    }
}

/// All state files are written on this one queue, in the order they were handed over: an engine's
/// state is on the disk before the transport's change token that says "fetched up to here".
private let stateFileQueue = DispatchQueue(label: "kite.sync.files", qos: .utility)

/// The state files of a launch, read and decoded (tens of milliseconds) while the app starts, so the
/// engines made on the main thread right after the first window don't wait for it. Only the process that
/// will make those engines may ask, and only while nothing else can write the files.
public enum SyncStatePreload {
    private static let files = OSAllocatedUnfairLock(uncheckedState: [String: AnyObject]())

    /// `logins` / `passwords`: the files' URL without its extension (`.state` is the engine's, `.cloudkit` the transport's).
    public static func start(logins: URL?, passwords: URL?) {
        if let logins { read(SyncStateFile.self, logins.appendingPathExtension("state")); read(CloudKitState.self, logins.appendingPathExtension("cloudkit")) }
        if let passwords {
            read(PasswordSyncStateFile.self, passwords.appendingPathExtension("state"), excludedFromBackup: true)
            read(CloudKitState.self, passwords.appendingPathExtension("cloudkit"))
        }
    }

    /// The engines are there: what none of them took goes.
    public static func end() { files.withLockUnchecked { $0 = [:] } }

    private static func read<State: StoredState>(_: State.Type, _ url: URL, excludedFromBackup: Bool = false) {
        let file = StateFile<State>(url: url, excludedFromBackup: excludedFromBackup)
        file.preload()
        files.withLockUnchecked { $0[url.path] = file }
    }

    /// The file being read ahead for `url`, or a new one.
    static func file<State: StoredState>(_ url: URL?, excludedFromBackup: Bool = false) -> StateFile<State> {
        if let url, let file = files.withLockUnchecked({ $0.removeValue(forKey: url.path) }) as? StateFile<State> { return file }
        return StateFile(url: url, excludedFromBackup: excludedFromBackup)
    }
}

/// One state on the disk: a snapshot (`url`, a binary plist, replaced atomically) and, next to it,
/// `url` + ".log" with the changes made since. A change of one site then costs the size of that
/// site's entries instead of the whole file (hundreds of KB to over 1 MB, many times a minute), so
/// every change can still be written at once. Encoding and writing happen off the main thread.
///
/// The log starts with "KSL1" and the snapshot's SHA-256 and holds records of [length, checksum,
/// binary plist]. A log that belongs to another snapshot is ignored (a crash between a new snapshot
/// and the log's removal; an older Kite wrote the snapshot), and reading stops at a record that
/// isn't whole. Once it is as long as the snapshot, and at `flush` (sync stops, Kite quits), the
/// two become one new snapshot.
final class StateFile<State: StoredState>: @unchecked Sendable {
    let url: URL?
    private let excludedFromBackup: Bool
    private var logURL: URL? { url.map { URL(fileURLWithPath: $0.path + ".log") } }

    // On the queue only.
    private var written: State?
    private var latest: State?
    private var failed = false
    private var snapshotID = Data()
    private var snapshotBytes = 0
    private var logBytes = 0
    /// The log's end can't be trusted: the next write is a snapshot.
    private var logBroken = false
    private var bytes = 0

    init(url: URL?, excludedFromBackup: Bool = false) {
        self.url = url
        self.excludedFromBackup = excludedFromBackup
    }

    private static var magic: Data { Data("KSL1".utf8) }
    private static var smallestLog: Int { 64 * 1024 }

    /// What `preload` read, until `load` takes it. On the queue only.
    private var preloaded: State??

    /// nil: no state file (or one that can't be read).
    func load() -> State? {
        stateFileQueue.sync {
            if let state = preloaded {
                preloaded = nil
                return state
            }
            return read()
        }
    }

    fileprivate func preload() {
        stateFileQueue.async(qos: .userInitiated, flags: .enforceQoS) { self.preloaded = .some(self.read()) }
    }

    private func read() -> State? {
        guard let url, let data = try? Data(contentsOf: url),
              var state = try? PropertyListDecoder().decode(State.self, from: data) else { return nil }
        snapshotID = Data(SHA256.hash(data: data))
        snapshotBytes = data.count
        logBytes = 0
        logBroken = false
        if let logURL, let log = try? Data(contentsOf: logURL), log.starts(with: Self.magic + snapshotID) {
            logBytes = log.count
            var position = Self.magic.count + snapshotID.count
            while let record = Self.record(in: log, at: &position),
                  let change = try? PropertyListDecoder().decode(State.Change.self, from: record) {
                state.apply(change)
            }
            logBroken = position != log.count
        }
        written = state
        return state
    }

    /// Writes what changed since the last save, in the background, unless `condition` (checked when
    /// its turn comes) says no. The result tells, on the queue, whether the disk holds this state.
    @discardableResult
    func save(_ state: State, if condition: (@Sendable () -> Bool)? = nil) -> @Sendable () -> Bool {
        guard url != nil else { return { true } }
        stateFileQueue.async { [self] in
            latest = state
            failed = condition?() == false || !write(state)
        }
        return { [self] in !failed }
    }

    /// Returns once everything handed over is on the disk, as one snapshot.
    func flush() {
        guard url != nil else { return }
        stateFileQueue.sync {
            guard let state = latest ?? written, failed || logBroken || logBytes > 0 || state != written else { return }
            failed = !snapshot(state)
        }
    }

    func remove() {
        guard let url, let logURL else { return }
        stateFileQueue.sync {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: logURL)
            written = nil
            latest = nil
            failed = false
            snapshotBytes = 0
            logBytes = 0
            logBroken = false
        }
    }

    /// Bytes written so far (tests).
    var bytesWritten: Int { stateFileQueue.sync { bytes } }

    // MARK: On the queue

    /// Whether the disk holds `state` now.
    private func write(_ state: State) -> Bool {
        guard let written, !logBroken else { return snapshot(state) }
        switch state.change(since: written) {
        case .none: return true
        case .part(let change):
            guard logBytes < max(snapshotBytes, Self.smallestLog), append(change) else { return snapshot(state) }
            self.written = state
            return true
        case .all: return snapshot(state)
        }
    }

    private static func encoded<Value: Encodable>(_ value: Value) -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(value)
    }

    private func snapshot(_ state: State) -> Bool {
        guard var url, let logURL, let data = Self.encoded(state) else { return false }
        let files = FileManager.default
        try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        if excludedFromBackup {
            // An atomic write makes a new file: it is excluded again each time.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
        try? files.removeItem(at: logURL)
        written = state
        bytes += data.count
        snapshotID = Data(SHA256.hash(data: data))
        snapshotBytes = data.count
        logBytes = 0
        logBroken = false
        return true
    }

    private func append(_ change: State.Change) -> Bool {
        guard let logURL, let payload = Self.encoded(change) else { return false }
        var data = logBytes == 0 ? Self.magic + snapshotID : Data()
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(Self.checksum(payload))
        data.append(payload)
        let file = open(logURL.path, O_WRONLY | O_CREAT | O_CLOEXEC | (logBytes == 0 ? O_TRUNC : O_APPEND), 0o600)
        guard file >= 0 else { return false }
        defer { close(file) }
        guard data.withUnsafeBytes({ Darwin.write(file, $0.baseAddress, $0.count) }) == data.count else {
            logBroken = true
            return false
        }
        bytes += data.count
        logBytes += data.count
        return true
    }

    private static func checksum(_ payload: Data) -> Data { Data(SHA256.hash(data: payload).prefix(8)) }

    private static func record(in log: Data, at position: inout Int) -> Data? {
        guard log.count - position >= 12 else { return nil }
        let count = log[position..<position + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
        guard log.count - position - 12 >= count else { return nil }
        let payload = log[(position + 12)..<(position + 12 + count)]
        guard log[(position + 4)..<(position + 12)] == checksum(payload) else { return nil }
        position += 12 + count
        return payload
    }
}
