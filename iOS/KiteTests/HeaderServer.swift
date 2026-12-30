import Network
import XCTest

/// A tiny HTTP/1.1 server on 127.0.0.1 that keeps every request's header lines, for tests
/// that check what a page sent (Global Privacy Control) or serve files (downloads).
final class HeaderServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.tests.headers")
    private let lock = NSLock()
    private var _requests: [(path: String, headers: [String: String])] = []
    private(set) var port: UInt16 = 0
    /// Path → (content type, body). Unknown paths: 404.
    var pages: [String: (type: String, body: Data)] = [:]
    /// Paths answered with ten times their body's length announced and only the body sent:
    /// the connection stays open, the load never finishes (a download in progress).
    var stalled: Set<String> = []
    private var held: [NWConnection] = []
    private var _tlsAttempts = 0
    /// Connections that opened with a TLS ClientHello (HTTPS-First trying https on this port).
    var tlsAttempts: Int { lock.withLock { _tlsAttempts } }
    /// A TLS ClientHello gets no answer (the port swallows the handshake) instead of a closed connection.
    var holdsTLS: Bool {
        get { lock.withLock { _holdsTLS } }
        set { lock.withLock { _holdsTLS = newValue } }
    }
    private var _holdsTLS = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !resumed else { return }
                if case .ready = state { resumed = true; self.port = self.listener.port?.rawValue ?? 0; continuation.resume() }
                if case .failed(let error) = state { resumed = true; continuation.resume(throwing: error) }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.withLock { held }.forEach { $0.cancel() }
    }

    var base: String { "http://127.0.0.1:\(port)" }

    func html(_ path: String, _ body: String) { lock.withLock { pages[path] = ("text/html; charset=utf-8", Data(body.utf8)) } }
    func file(_ path: String, _ body: Data, stall: Bool = false) {
        lock.withLock {
            pages[path] = ("application/octet-stream", body)
            if stall { stalled.insert(path) }
        }
    }

    /// The header lines (lowercased names) of the last request for `path`.
    func headers(_ path: String) -> [String: String]? { lock.withLock { _requests.last { $0.path == path }?.headers } }
    func requestCount(_ path: String) -> Int { lock.withLock { _requests.filter { $0.path == path }.count } }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.first == 0x16 {   // a TLS handshake record: no TLS here
                let hold = self.lock.withLock { () -> Bool in
                    self._tlsAttempts += 1
                    if self._holdsTLS { self.held.append(connection) }
                    return self._holdsTLS
                }
                if !hold { connection.cancel() }
                return
            }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let path = String((parts.count > 1 ? String(parts[1]) : "/").split(separator: "?").first ?? "/")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let (page, stall) = lock.withLock { () -> ((type: String, body: Data)?, Bool) in
            _requests.append((path, headers))
            return (pages[path], stalled.contains(path))
        }
        let body = page?.body ?? Data("not found".utf8)
        var response = "HTTP/1.1 \(page == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: \(page?.type ?? "text/plain")\r\n"
        response += "Content-Length: \(stall ? body.count * 10 : body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if stall { response += "Accept-Ranges: bytes\r\nETag: \"kite-test\"\r\n" }
        response += "\r\n"
        var data = Data(response.utf8)
        data.append(body)
        if stall {
            lock.withLock { held.append(connection) }
            connection.send(content: data, completion: .contentProcessed { _ in })
        } else {
            connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
