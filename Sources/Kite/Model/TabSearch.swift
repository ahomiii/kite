import Accelerate
import BGE
import WebKit

/// BGE small English v1.5, uncased WordPiece, normalized first-token output. The model is one
/// read-only mapped file (BGE.c), so it takes no memory of Kite's own; it is unmapped when nobody
/// has encoded anything for a while.
private final class TabEncoder: @unchecked Sendable {
    fileprivate actor Holder {
        private var encoder: TabEncoder?
        private var release: Task<Void, Never>?
        #if DEBUG
        var idle = Duration.seconds(30)
        var isMapped: Bool { encoder != nil }
        func setIdle(_ duration: Duration) { idle = duration }
        #else
        private let idle = Duration.seconds(30)
        #endif

        func current() -> TabEncoder? {
            release?.cancel()
            release = Task {
                try? await Task.sleep(for: idle)
                if !Task.isCancelled { encoder = nil }
            }
            if encoder == nil { encoder = TabEncoder() }
            return encoder
        }
    }
    fileprivate static let holder = Holder()
    private let model: OpaquePointer

    private init?() {
        guard let file = Bundle.main.url(forResource: "bge", withExtension: "bin", subdirectory: "TabSearch"),
              let model = bge_open(file.path) else { return nil }
        self.model = model
        bge_prefetch(model)
    }

    deinit { bge_close(model) }

    static func encode(_ text: String) async -> [Float]? {
        guard let encoder = await holder.current(), !Task.isCancelled else { return nil }
        return encoder.vector(for: text)
    }

    /// All texts, spread over the processor's cores less two: those stay free for the query and
    /// the main thread.
    static func encode(_ texts: [String]) async -> [[Float]?] {
        guard let encoder = await holder.current() else { return texts.map { _ in nil } }
        let workers = min(texts.count, max(1, ProcessInfo.processInfo.activeProcessorCount - 2))
        return await withTaskGroup(of: [(Int, [Float]?)].self) { group in
            for worker in 0..<workers {
                group.addTask {
                    let scratch = bge_scratch_new()
                    defer { bge_scratch_free(scratch) }
                    return stride(from: worker, to: texts.count, by: workers).map { ($0, encoder.vector(for: texts[$0], scratch: scratch)) }
                }
            }
            var vectors = [[Float]?](repeating: nil, count: texts.count)
            for await part in group { for (index, vector) in part { vectors[index] = vector } }
            return vectors
        }
    }

    private func id(_ piece: String) -> UInt16? {
        // The file's words are NFC, which ASCII always is.
        var piece = piece.utf8.allSatisfy { $0 < 0x80 } ? piece : piece.precomposedStringWithCanonicalMapping
        let id = piece.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { bge_token(model, $0.baseAddress, $0.count) }
        }
        return id < 0 ? nil : UInt16(id)
    }

    private func pieces(_ word: String) -> [UInt16] {
        if let id = id(word) { return [id] }
        guard word.count <= 100 else { return [100] }
        var start = word.startIndex
        var ids = [UInt16]()
        while start < word.endIndex {
            var end = word.endIndex
            while end > start {
                let piece = (ids.isEmpty ? "" : "##") + word[start..<end]
                if let id = id(piece) {
                    ids.append(id)
                    break
                }
                end = word.index(before: end)
            }
            guard start != end else { return [100] }
            start = end
        }
        return ids
    }

    private func vector(for text: String, scratch: OpaquePointer? = nil) -> [Float]? {
        var ids: [UInt16] = [101]
        var word = ""
        for c in text.prefix(1024).lowercased().folding(options: .diacriticInsensitive, locale: nil) + " " {
            if c.isLetter || c.isNumber { word.append(c); continue }
            if !word.isEmpty { ids += pieces(word); word = "" }
            if !c.isWhitespace { ids.append(id(String(c)) ?? 100) }
            if ids.count >= 127 { break }
        }
        ids = Array(ids.prefix(127)) + [102]
        var vector = [Float](repeating: 0, count: 384)
        let ok = scratch.map { bge_encode_with_scratch(model, $0, ids, Int32(ids.count), &vector) }
            ?? bge_encode(model, ids, Int32(ids.count), &vector)
        guard ok else { return nil }
        let length = sqrt(vDSP.sumOfSquares(vector))
        return length > 0 ? vDSP.divide(vector, length) : nil
    }
}

@MainActor
enum TabSearch {
    struct Result {
        let tab: Tab
        let score: Float
        let direct: Bool
    }

    /// Tabs whose vectors may be missing while nobody searches. Opening tab search makes these in
    /// tens of milliseconds, before a query can be typed.
    private static let maxPending = 48

    /// A page finished: keeps only its heading and description. The vector is made when tab search
    /// opens, or with the others once more than `maxPending` tabs lack one.
    static func index(_ tab: Tab, in view: WKWebView) {
        guard let url = tab.url, ["http", "https"].contains(url.scheme),
              tab.agentClient == nil, !Preloader.isWoken(tab) else { return }
        let script = """
        [document.querySelector('h1')?.textContent?.slice(0,120),
         document.querySelector('meta[name="description"]')?.content?.slice(0,240)].filter(Boolean).join('. ')
        """
        view.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak tab, weak view] result in
            guard let tab, let view, tab.webView === view, tab.url == url, view.url == url,
                  case .success(let value) = result, let description = value as? String else { return }
            if tab.searchDescription ?? "" != description {
                tab.searchDescription = description
                tab.searchVector = nil
            }
            guard tab.searchVector == nil, embedding == nil, let tabs = tab.owner?.allTabs else { return }
            let pending = tabs.filter { $0.searchVector == nil && $0.searchDescription != nil }
            if pending.count > maxPending { Task(priority: .utility) { await embed(pending) } }
        }
    }

    private static func text(_ tab: Tab) -> String {
        [tab.displayTitle, tab.url?.host ?? "", tab.searchDescription ?? ""].filter { !$0.isEmpty }.joined(separator: ". ")
    }

    private static var embedding: Task<Void, Never>?

    /// Makes the missing vectors, without waking sleeping or restored tabs. One batch at a time:
    /// it goes on when the query that asked for it changes, since the next one needs it too.
    private static func embed(_ tabs: [Tab]) async {
        while let embedding { await embedding.value }
        let missing = tabs.filter { $0.searchVector == nil }
        guard !missing.isEmpty, !Task.isCancelled else { return }
        let texts = missing.map(text)
        let batch = Task {
            let vectors = await TabEncoder.encode(texts)
            // Not for a tab that shows something else by now.
            for (index, tab) in missing.enumerated() where text(tab) == texts[index] { tab.searchVector = vectors[index] }
            embedding = nil
        }
        embedding = batch
        await batch.value
    }

    /// Tab search is about to open: maps the model and makes the missing vectors.
    static func prepare(tabs: [Tab]) {
        let tabs = tabs.filter { !$0.isNewTabPage }
        Task(priority: .userInitiated) { await embed(tabs) }
    }

    private struct Lexical {
        let direct: Bool
        let fuzzy: Bool
        let coverage: Float
        let exactTitle: Bool
    }

    /// The typed text, taken apart once per search.
    private struct Query {
        let text: String
        let terms: Set<String>
        let characters: [Character]
        let units: [UInt16]
        let termUnits: [[UInt16]]
        let canBeFuzzy: Bool

        init(_ query: String) {
            text = query
            terms = Set(query.split { !$0.isLetter && !$0.isNumber }.map(String.init))
            characters = Array(query)
            units = PlainText.typed(query)
            termUnits = terms.map(PlainText.typed)
            canBeFuzzy = terms.count == 1 && characters.count >= 5 && characters.count <= 32
        }
    }

    /// At most one character removed and one inserted between `a` and `b`, whose lengths differ
    /// by at most one: what `a.difference(from: b).count <= 2` says, without making the difference.
    private static func isNear<T: Equatable>(_ a: UnsafeBufferPointer<T>, _ b: UnsafeBufferPointer<T>) -> Bool {
        var start = 0, aEnd = a.count, bEnd = b.count
        while start < aEnd, start < bEnd, a[start] == b[start] { start += 1 }
        while aEnd > start, bEnd > start, a[aEnd - 1] == b[bEnd - 1] { aEnd -= 1; bEnd -= 1 }
        if aEnd - start <= 1, bEnd - start <= 1 { return true }
        guard aEnd - start == bEnd - start else { return false }
        // Both ends differ: the only way left is one character moved from one end to the other.
        let length = aEnd - start - 1
        return (0..<length).allSatisfy { a[start + 1 + $0] == b[start + $0] }
            || (0..<length).allSatisfy { a[start + $0] == b[start + 1 + $0] }
    }

    private static func lexical(_ query: Query, tab: Tab) -> Lexical {
        let title = tab.displayTitle, url = tab.url, host = url?.host ?? ""
        return plainLexical(query, title: title, host: host, address: url?.absoluteString)
            ?? stringLexical(query, title: title.lowercased(), host: host.lowercased(), address: url?.absoluteString)
    }

    /// `stringLexical` on `PlainText` units; nil when the tab's texts aren't plain.
    private static func plainLexical(_ query: Query, title: String, host: String, address: String?) -> Lexical? {
        let capacity = title.utf8.count + 1 + max(host.utf8.count, address?.utf8.count ?? 0)
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity) { buffer -> Lexical? in
            guard let titleCount = PlainText.write(title, to: buffer) else { return nil }
            if PlainText.contains(UnsafeBufferPointer(rebasing: buffer[..<titleCount]), query.units) {
                return Lexical(direct: true, fuzzy: false, coverage: 1, exactTitle: titleCount == query.units.count)
            }
            let rest = UnsafeMutableBufferPointer(rebasing: buffer[(titleCount + 1)...])
            if let address {
                guard let count = PlainText.write(address, to: rest) else { return nil }
                if PlainText.contains(UnsafeBufferPointer(rebasing: rest[..<count]), query.units) {
                    return Lexical(direct: true, fuzzy: false, coverage: 1, exactTitle: false)
                }
            }
            // The title, a space, the host.
            buffer[titleCount] = 0x20
            guard let hostCount = PlainText.write(host, to: rest) else { return nil }
            let page = UnsafeBufferPointer(rebasing: buffer[..<(titleCount + 1 + hostCount)])
            let matched = query.termUnits.reduce(0) { $0 + (PlainText.hasWord(page, startingWith: $1) ? 1 : 0) }
            let coverage = Float(matched) / Float(max(1, query.terms.count))
            var direct = coverage == 1, fuzzy = false
            if !direct, query.terms.count == 1 {
                let typed = query.units
                var previous = 0..<0, i = 0
                while i < page.count {
                    guard page[i] & PlainText.wordBit != 0 else { i += 1; continue }
                    let start = i
                    while i < page.count, page[i] & PlainText.wordBit != 0 { i += 1 }
                    let word = UnsafeBufferPointer(rebasing: page[start..<i])
                    if !previous.isEmpty, previous.count + word.count == typed.count,
                       page[previous].elementsEqual(typed.prefix(previous.count)), word.elementsEqual(typed.dropFirst(previous.count)) {
                        direct = true
                        break
                    }
                    if !fuzzy, query.canBeFuzzy, abs(word.count - typed.count) <= 1 {
                        fuzzy = typed.withUnsafeBufferPointer { isNear(word, $0) }
                    }
                    previous = start..<i
                }
            }
            return Lexical(direct: direct, fuzzy: fuzzy && !direct, coverage: coverage, exactTitle: titleCount == 0 && query.units.isEmpty)
        }
    }

    private static func stringLexical(_ query: Query, title: String, host: String, address: String?) -> Lexical {
        func isInAddress(_ address: String) -> Bool {
            withUnsafeTemporaryAllocation(of: UInt16.self, capacity: address.utf8.count) { buffer in
                PlainText.write(address, to: buffer).map { PlainText.contains(UnsafeBufferPointer(rebasing: buffer[..<$0]), query.units) }
            } ?? address.lowercased().contains(query.text)
        }
        if title.contains(query.text) || address.map(isInAddress) == true {
            return Lexical(direct: true, fuzzy: false, coverage: 1, exactTitle: title == query.text)
        }
        let terms = query.terms
        let words = (title + " " + host).split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let matched = terms.filter { term in words.contains { $0.hasPrefix(term) } }.count
        let coverage = Float(matched) / Float(max(1, terms.count))
        // Product names often split compounds, e.g. "bedframe" vs "bed frame".
        let compound = terms.count == 1 && zip(words, words.dropFirst()).contains { $0 + $1 == query.text }
        let direct = coverage == 1 || compound
        let fuzzy = !direct && query.canBeFuzzy && words.contains { word in
            guard abs(word.count - query.characters.count) <= 1 else { return false }
            return Array(word).withUnsafeBufferPointer { word in
                query.characters.withUnsafeBufferPointer { isNear(word, $0) }
            }
        }
        return Lexical(direct: direct, fuzzy: fuzzy, coverage: coverage, exactTitle: title == query.text)
    }

    /// Synchronous 0 ms ranking for immediate UI feedback and preloading while BGE computes.
    static func quickRank(_ query: String, tabs: [Tab]) -> [Result] {
        let typed = Query(query)
        var results = [Result]()
        for tab in tabs {
            let match = lexical(typed, tab: tab)
            guard match.direct || match.fuzzy else { continue }
            let boost: Float = match.direct ? 0.32 : 0.18
            let usage = Float(min(tab.visits, 5)) * 0.004
            let score = 0.5 + boost + usage + (match.exactTitle ? 1 : 0)
            results.append(Result(tab: tab, score: score, direct: true))
        }
        results.sort { $0.score > $1.score }
        return results
    }

    static func rank(_ query: String, tabs: [Tab]) async -> [Result] {
        async let encoded = TabEncoder.encode(query)
        await embed(tabs)
        let vector = await encoded
        if Task.isCancelled { return [] }
        let typed = Query(query)
        var results = [Result]()
        results.reserveCapacity(min(tabs.count, 16))
        for tab in tabs {
            let match = lexical(typed, tab: tab)
            var similarity: Float = 0
            if let vector, let page = tab.searchVector { similarity = vDSP.dot(vector, page) }
            guard match.direct || match.fuzzy || similarity >= 0.56 else { continue }
            let boost: Float = match.direct ? 0.32 : match.fuzzy ? 0.18 : match.coverage * 0.15
            let usage = Float(min(tab.visits, 5)) * 0.004
            let score = similarity + boost + usage + (match.exactTitle ? 1 : 0)
            results.append(Result(tab: tab, score: score, direct: match.direct || match.fuzzy))
        }
        results.sort { $0.score > $1.score }
        return results.enumerated().compactMap { $0.offset < 5 || $0.element.direct ? $0.element : nil }
    }

    #if DEBUG
    static var testIsMapped: Bool { get async { await TabEncoder.holder.isMapped } }
    static func testSetIdle(_ duration: Duration) async { await TabEncoder.holder.setIdle(duration) }
    static func testSimilarity(_ a: String, _ b: String) async -> Float? {
        guard let a = await TabEncoder.encode(a), let b = await TabEncoder.encode(b) else { return nil }
        return vDSP.dot(a, b)
    }
    #endif
}
