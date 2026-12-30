import Foundation

/// A Chromium tab's saved history, in Kite's session file (`TabState.data`, where a WebKit tab keeps WebKit's
/// `interactionState`): "KCS1" + JSON of the entries' addresses and titles and which one is current.
///
/// Restoring builds the engine's own format, a base64 `base::Pickle` of `SerializedNavigationEntry`s
/// (`-[ArdiaCoreWindow restoreTab:profile:foreground:]`), so Back and Forward work after a relaunch. Scroll
/// positions and form contents aren't kept (Chromium's page state isn't exposed).
enum ChromiumTabState {
    struct State: Codable, Equatable {
        struct Entry: Codable, Equatable { var u: String; var t: String }
        var entries: [Entry]
        var current: Int
    }

    static let magic = Data("KCS1".utf8)

    static func isChromium(_ data: Data) -> Bool { data.starts(with: magic) }

    static func encode(entries: [(url: URL, title: String, current: Bool)]) -> Data? {
        let kept = entries.filter { $0.url.scheme == "http" || $0.url.scheme == "https" || $0.url.scheme == "data" }
        guard !kept.isEmpty else { return nil }
        let current = kept.firstIndex(where: \.current) ?? kept.count - 1
        let state = State(entries: kept.suffix(50).map { State.Entry(u: $0.url.absoluteString, t: $0.title) },
                          current: min(current, 49))
        guard let json = try? JSONEncoder().encode(state) else { return nil }
        return magic + json
    }

    static func decode(_ data: Data) -> State? {
        guard isChromium(data) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data.dropFirst(magic.count))
    }

    /// The current entry's address.
    static func currentURL(_ data: Data) -> URL? {
        guard let state = decode(data), state.entries.indices.contains(state.current) else { return nil }
        return URL(string: state.entries[state.current].u)
    }

    /// A tab that already exists can't take a history: it loads the current entry.
    @MainActor
    static func restore(_ state: State, into view: ChromiumWebView) {
        guard state.entries.indices.contains(state.current), let url = URL(string: state.entries[state.current].u) else { return }
        _ = view.load(URLRequest(url: url))
    }

    /// The engine's restore format (see the type's comment).
    static func enginePickle(_ state: State) -> String {
        var pickle = Pickle()
        pickle.int(1)                       // version
        pickle.int(Int32(state.current))    // selected
        pickle.int(Int32(state.entries.count))
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000) + 11_644_473_600 * 1_000_000   // base::Time internal value
        for (index, entry) in state.entries.enumerated() {
            pickle.int(Int32(index))
            pickle.string(entry.u)
            pickle.string16(entry.t)
            pickle.string("")       // encoded page state
            pickle.int(0)           // transition: link
            pickle.int(0)           // type mask (no post data)
            pickle.string("")       // referrer
            pickle.int(0)           // referrer policy (mapped)
            pickle.string("")       // original request URL
            pickle.bool(false)      // overriding the user agent
            pickle.int64(now)       // timestamp
            pickle.string16("")     // search terms (unused)
            pickle.int(200)         // HTTP status
            pickle.int(0)           // referrer policy
            pickle.int(0)           // extended info: none
            pickle.int64(0)         // task id
            pickle.int64(0)         // parent task id
            pickle.int64(0)         // root task id
            pickle.int(0)           // children task ids (unused)
        }
        return pickle.data.base64EncodedString()
    }

    /// `base::Pickle`: a 4-byte payload size, then fields each padded to 4 bytes, little-endian.
    struct Pickle {
        private var payload = Data()

        var data: Data {
            var size = UInt32(payload.count).littleEndian
            return Data(bytes: &size, count: 4) + payload
        }

        mutating func int(_ value: Int32) { append(value.littleEndian) }
        mutating func int64(_ value: Int64) { append(value.littleEndian) }
        mutating func bool(_ value: Bool) { int(value ? 1 : 0) }

        mutating func string(_ value: String) {
            let bytes = Data(value.utf8)
            int(Int32(bytes.count))
            payload.append(bytes)
            pad()
        }

        mutating func string16(_ value: String) {
            let units = Array(value.utf16)
            int(Int32(units.count))
            for unit in units { var le = unit.littleEndian; payload.append(Data(bytes: &le, count: 2)) }
            pad()
        }

        private mutating func append<T: FixedWidthInteger>(_ value: T) {
            var copy = value
            payload.append(Data(bytes: &copy, count: MemoryLayout<T>.size))
        }

        private mutating func pad() {
            while payload.count % 4 != 0 { payload.append(0) }
        }
    }
}
