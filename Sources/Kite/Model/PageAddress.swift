import Foundation

/// A sign-in written into a page's address (`https://user:password@host/`). The tab keeps the
/// address it was given (WebKit signs in with it, and remembers the sign-in for this run), but
/// nothing Kite saves or suggests does: history, the session file, the reading list, bookmarks
/// made from a page. After a restart the site asks again, as in Chrome and Safari.
extension URL {
    var hasSignIn: Bool { (user != nil || password != nil) && ["https", "http"].contains(scheme?.lowercased()) }

    var withoutSignIn: URL {
        guard hasSignIn, var components = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return self }
        components.user = nil
        components.password = nil
        return components.url ?? self
    }
}

/// Finds and removes sign-ins inside WebKit's saved back/forward list (`WKWebView.interactionState`:
/// four bytes, then a property list whose entries carry the pages' addresses).
enum SavedStateCleaner {
    /// `data` itself when there is nothing to remove; nil when a sign-in can't be taken out.
    static func clean(_ data: Data) -> Data? {
        guard mentionsSignIn(data) else { return data }
        guard data.count > 4,
              let plist = try? PropertyListSerialization.propertyList(from: data.dropFirst(4), options: .mutableContainers, format: nil) else {
            return hasPassword(data) ? nil : data
        }
        var removed = Set<String>()
        func strip(_ value: Any) -> Any {
            if let text = value as? String {
                guard text.hasPrefix("http"), let url = URL(string: text), url.hasSignIn,
                      let end = text.firstIndex(of: "@"), let start = text.range(of: "://")?.upperBound, start < end else { return value }
                removed.insert(String(text[start..<end]))
                return url.withoutSignIn.absoluteString
            }
            if let list = value as? [Any] { return list.map(strip) }
            if let dictionary = value as? [String: Any] { return dictionary.mapValues(strip) }
            return value
        }
        let stripped = strip(plist)
        guard !removed.isEmpty else { return hasPassword(data) ? nil : data }
        guard let body = try? PropertyListSerialization.data(fromPropertyList: stripped, format: .binary, options: 0) else { return nil }
        let result = data.prefix(4) + body
        // A frame's address inside an entry's opaque part (there as UTF-16) inherits its page's sign-in.
        for signIn in removed {
            let text = "://\(signIn)@"
            if result.range(of: Data(text.utf8)) != nil || text.data(using: .utf16LittleEndian).map({ result.range(of: $0) != nil }) == true { return nil }
        }
        return result
    }

    private static func mentionsSignIn(_ data: Data) -> Bool { scan(data) { _ in true } }
    private static func hasPassword(_ data: Data) -> Bool { scan(data) { $0.contains(UInt8(ascii: ":")) } }

    /// Whether the bytes hold "://", something that can be a sign-in and passes `test`, then "@".
    private static func scan(_ data: Data, _ test: (UnsafeRawBufferPointer.SubSequence) -> Bool) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            var i = 0
            while i + 3 < bytes.count, let found = memchr(base + i, 0x3A, bytes.count - i - 3) {
                let colon = base.distance(to: found)
                i = colon + 1
                guard bytes[colon + 1] == 0x2F, bytes[colon + 2] == 0x2F else { continue }
                let start = colon + 3
                var end = start
                // Up to the end of the address's host part.
                while end < bytes.count, bytes[end] > 0x20, bytes[end] < 0x7F, bytes[end] != 0x2F, bytes[end] != 0x3F, bytes[end] != 0x23,
                      bytes[end] != 0x22, bytes[end] != 0x3C, bytes[end] != 0x3E, bytes[end] != 0x40 { end += 1 }
                if end > start, end < bytes.count, bytes[end] == 0x40, test(bytes[start..<end]) { return true }
            }
            return false
        }
    }
}
