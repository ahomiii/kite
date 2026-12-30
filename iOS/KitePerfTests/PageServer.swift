import Foundation
import Network

/// A tiny HTTP/1.1 server for the perf tests' local pages, on 127.0.0.1 (the simulator
/// shares the Mac's network, so the app reaches it; `localhost` is a second site of it).
/// Every response is delayed (80 ms) to stand in for a network.
///
///   /article  60 paragraphs and 120 styled cards with inline SVG (a news article)
///   /app      a 1,500-row table (a web app's DOM)
///   /heavy    a web app's memory: ~10 MB of live JS objects, ~80 MB of garbage it left
///             behind, four 1024² canvases
///   anything else: a short page
final class PageServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.perf.server")
    let delay: TimeInterval
    private(set) var port: UInt16 = 0

    init(delay: TimeInterval = 0.08) throws {
        self.delay = delay
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
    }

    var base: String { "http://127.0.0.1:\(port)" }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
        if port == 0 { throw NSError(domain: "PageServer", code: 1) }
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let rest = buffer[end.upperBound...]
                let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                self.queue.asyncAfter(deadline: .now() + (path.hasPrefix("/favicon") ? 0 : self.delay)) {
                    self.respond(connection, path: path) { self.receive(connection, buffer: Data(rest)) }
                }
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, path: String, then next: @escaping () -> Void) {
        let route = path.split(separator: "?").first.map(String.init) ?? path
        let (status, type, body): (String, String, String) = switch route {
        case "/article": ("200 OK", "text/html; charset=utf-8", Self.article)
        case "/app": ("200 OK", "text/html; charset=utf-8", Self.app)
        case "/heavy": ("200 OK", "text/html; charset=utf-8", Self.heavy)
        case "/favicon.ico": ("404 Not Found", "text/plain", "")
        default: ("200 OK", "text/html; charset=utf-8", Self.short)
        }
        let bytes = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(bytes.count)\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\n"
        connection.send(content: Data(header.utf8) + bytes, completion: .contentProcessed { _ in next() })
    }

    static let style = """
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
    :root { color-scheme: light dark; font: 17px -apple-system, system-ui; }
    body { margin: 0 16px; } header { background: #434fcf; color: white; padding: 24px 16px; margin: 0 -16px 16px; }
    .card { display: flex; gap: 12px; padding: 12px; margin: 8px 0; border-radius: 12px; background: color-mix(in srgb, CanvasText 6%, Canvas); }
    td { padding: 4px 8px; border-bottom: 1px solid color-mix(in srgb, CanvasText 15%, Canvas); }
    </style>
    """

    static let article: String = {
        var html = "<!doctype html><html><head><title>Article</title>\(style)</head><body><header><h1>Kite article</h1></header>"
        for i in 0..<60 {
            html += "<p>Paragraph \(i). Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris.</p>"
            if i % 2 == 0 {
                for j in 0..<4 {
                    html += "<div class=card><svg width=48 height=48 viewBox='0 0 48 48'><circle cx=24 cy=24 r=\(10 + j * 3) fill='hsl(\((i * 7 + j * 40) % 360) 70% 55%)'/></svg><div><b>Card \(i)-\(j)</b><br>Related story with a short summary line.</div></div>"
                }
            }
        }
        return html + "<p><a id=next href='/app'>Next</a></p></body></html>"
    }()

    static let app: String = {
        var html = "<!doctype html><html><head><title>App</title>\(style)</head><body><header><h1>Kite app</h1></header><table>"
        for i in 0..<1500 { html += "<tr><td>\(i)</td><td>Item \(i)</td><td>\(i * 37 % 1000)</td><td><button>Open</button></td></tr>" }
        return html + "</table></body></html>"
    }()

    static let heavy = """
    <!doctype html><html><head><title>Heavy</title>\(style)</head><body><header><h1>Kite heavy</h1></header>
    <script>
    window.keep = [];
    for (let i = 0; i < 150000; i++) keep.push({ i, s: 'item' + i });
    let junk = [];
    for (let i = 0; i < 40; i++) junk.push(new Array(250000).fill(i));
    junk = null;
    for (let i = 0; i < 4; i++) {
      const c = document.createElement('canvas'); c.width = 1024; c.height = 1024; c.style.width = '80px';
      const x = c.getContext('2d'); x.fillStyle = 'hsl(' + i * 90 + ' 70% 50%)'; x.fillRect(0, 0, 1024, 1024);
      document.body.appendChild(c);
    }
    </script></body></html>
    """

    static let short = "<!doctype html><html><head><title>Page</title>\(style)</head><body><header><h1>Kite</h1></header><p>Hello.</p></body></html>"
}
