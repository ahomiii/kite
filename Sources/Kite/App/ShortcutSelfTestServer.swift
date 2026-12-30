#if DEBUG
import AppKit
import Network
import Security

/// A tiny HTTP server on 127.0.0.1 for the shortcut self-test: real http pages
/// (back/forward, reload, PDF, slow loads) without the network.
final class SelfTestHTTPServer: @unchecked Sendable {
    struct Response {
        var status = "200 OK"
        var type = "text/html; charset=utf-8"
        var body = Data()
        /// Extra header lines (Location, Content-Disposition…).
        var headers: [String: String] = [:]
        /// Seconds before answering; nil = never (the connection stays open).
        var delay: Double? = 0
        var chunkDelay: Double?
        /// The Cache-Control header (nil: none).
        var cacheControl: String? = "no-store"
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.selftest.http")
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var requests: [String] = []
    private let route: @Sendable (String, [String: String]) -> Response
    private(set) var port: UInt16 = 0

    init(route: @escaping @Sendable (String) -> Response) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.route = { path, _ in route(path) }
    }

    /// A route that also sees the request's headers (lowercased names), e.g. Cookie.
    init(routeWithHeaders: @escaping @Sendable (String, [String: String]) -> Response) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        route = routeWithHeaders
    }

    /// The same over TLS (https://127.0.0.1 or https://localhost), with `identity` as the server's certificate.
    init(tls identity: SecIdentity, routeWithHeaders: @escaping @Sendable (String, [String: String]) -> Response) throws {
        let tls = NWProtocolTLS.Options()
        if let secIdentity = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
        }
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        route = routeWithHeaders
    }

    /// A throwaway self-signed certificate for 127.0.0.1 and localhost (made with /usr/bin/openssl in a
    /// temporary folder, imported in memory only: nothing reaches a keychain). Nil if that fails.
    static func selfSignedIdentity() -> SecIdentity? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kite-selftest-tls-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func run(_ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = dir
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let config = "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n"
        try? config.write(to: dir.appendingPathComponent("cert.cnf"), atomically: true, encoding: .utf8)
        guard run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config", "cert.cnf", "-keyout", "key.pem", "-out", "cert.pem"]),
              run(["pkcs12", "-export", "-inkey", "key.pem", "-in", "cert.pem", "-out", "id.p12", "-passout", "pass:kite"]),
              let data = try? Data(contentsOf: dir.appendingPathComponent("id.p12")) else { return nil }
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: "kite"]
        if #available(macOS 15, *) { options[kSecImportToMemoryOnly as String] = true } else { return nil }
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let first = (items as? [[String: Any]])?.first, let identity = first[kSecImportItemIdentity as String] else { return nil }
        return (identity as! SecIdentity)
    }

    /// Requests served for `path` so far.
    func hits(_ path: String) -> Int { lock.withLock { counts[path] ?? 0 } }

    /// Every request so far (request line and headers, as received), oldest first.
    var receivedRequests: [String] { lock.withLock { requests } }

    /// TLS handshakes started on this plain-http port (HTTPS-First's upgraded loads).
    var tlsAttempts: Int { lock.withLock { tls } }
    private var tls = 0
    private var heldTLS: [NWConnection] = []
    /// true: a TLS ClientHello gets no answer and the connection stays open (a host whose
    /// port 443 drops packets); false: it is closed at once (a host with no TLS).
    var holdsTLS: Bool {
        get { lock.withLock { holds } }
        set { lock.withLock { holds = newValue } }
    }
    private var holds = false

    func start() async -> UInt16 {
        final class Once: @unchecked Sendable { var done = false }   // state updates arrive on `queue`, one at a time
        return await withCheckedContinuation { (done: CheckedContinuation<UInt16, Never>) in
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    let port = self?.listener.port?.rawValue ?? 0
                    self?.port = port
                    done.resume(returning: port)
                case .failed:
                    once.done = true
                    done.resume(returning: 0)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.withLock { heldTLS.forEach { $0.cancel() }; heldTLS = [] }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            if let self, data?.first == 0x16 {   // a TLS ClientHello
                let hold = self.lock.withLock { self.tls += 1; if self.holds { self.heldTLS.append(connection) }; return self.holds }
                if !hold { connection.cancel() }
                return
            }
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                  let line = request.split(separator: "\r\n").first else { connection.cancel(); return }
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "/"
            self.lock.withLock { self.counts[path, default: 0] += 1; self.requests.append(request) }
            var headers: [String: String] = [:]
            for header in request.split(separator: "\r\n").dropFirst() {
                guard let colon = header.firstIndex(of: ":") else { continue }
                headers[header[..<colon].lowercased()] = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let response = self.route(path, headers)
            guard let delay = response.delay else { return }   // hang: never answer
            self.queue.asyncAfter(deadline: .now() + delay) {
                var head = "HTTP/1.1 \(response.status)\r\nContent-Type: \(response.type)\r\n"
                for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
                head += "Content-Length: \(response.body.count)\r\n" + (response.cacheControl.map { "Cache-Control: \($0)\r\n" } ?? "") + "Connection: close\r\n\r\n"
                guard let interval = response.chunkDelay, !response.body.isEmpty else {
                    connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                @Sendable func sendChunk(at start: Int) {
                    let end = min(start + 32 * 1024, response.body.count)
                    connection.send(content: response.body.subdata(in: start..<end), completion: .contentProcessed { error in
                        guard error == nil, end < response.body.count else { connection.cancel(); return }
                        self.queue.asyncAfter(deadline: .now() + interval) { sendChunk(at: end) }
                    })
                }
                connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in sendChunk(at: 0) })
            }
        }
    }
}
#endif
