import XCTest
import Network

/// Screenshots of the web features (Reader, Find, error pages, downloads, permission and
/// auth prompts, other-app prompt, toast, link menu) for design review, and the check
/// that Kite sends exactly Safari's user agent on this simulator. The app runs a
/// `-KiteScenario` (Features/WebFeatures.swift, DEBUG builds) so no network is needed.
final class WebFeatureUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("web-\(name).png"))
    }

    @discardableResult
    func launch(_ scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteScenario", scenario] + extra
        app.launch()
        return app
    }

    // MARK: Reader

    func testReader() {
        let app = launch("reader")
        XCTAssertTrue(app.webViews.staticTexts["View Original Page"].waitForExistence(timeout: 15), "reader page")
        sleep(1)
        shot("reader")
        app.swipeUp()
        sleep(1)
        shot("reader-scrolled")
    }

    func testReaderSepiaSerif() {
        let app = launch("reader-sepia")
        XCTAssertTrue(app.webViews.staticTexts["View Original Page"].waitForExistence(timeout: 15))
        sleep(1)
        shot("reader-sepia")
    }

    func testReaderDark() {
        let app = launch("reader", extra: ["-KiteScenarioDark", "YES"])
        XCTAssertTrue(app.webViews.staticTexts["View Original Page"].waitForExistence(timeout: 15))
        sleep(1)
        shot("reader-dark")
    }

    // MARK: Find

    func testFindOnPage() {
        let app = launch("find")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15), "find navigator")
        sleep(1)
        shot("find")
    }

    // MARK: Error pages

    func testOfflineErrorPage() {
        let app = launch("error-offline")
        XCTAssertTrue(app.webViews.staticTexts["You’re Offline"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.webViews.buttons["Try Again"].exists)
        shot("error-offline")
    }

    func testOfflineErrorPageDark() {
        let app = launch("error-offline", extra: ["-KiteScenarioDark", "YES"])
        XCTAssertTrue(app.webViews.staticTexts["You’re Offline"].waitForExistence(timeout: 15))
        shot("error-offline-dark")
    }

    func testConnectionErrorPage() {
        let app = launch("error-host")
        XCTAssertTrue(app.webViews.staticTexts["Can’t Connect"].waitForExistence(timeout: 20))
        shot("error-connect")
        // Try Again reloads (and fails again: the error page comes back).
        app.webViews.buttons["Try Again"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Can’t Connect"].waitForExistence(timeout: 20))
    }

    func testCertificateErrorPage() {
        let app = launch("error-cert")
        XCTAssertTrue(app.webViews.staticTexts["This Connection Is Not Private"].waitForExistence(timeout: 15))
        shot("error-cert")
        app.webViews.buttons["Show Details"].tap()
        let visit = app.webViews.buttons["Visit This Website"]
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        shot("error-cert-details")
        app.webViews.firstMatch.swipeUp()
        sleep(1)
        visit.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "the last warning before visiting")
        XCTAssertTrue(alert.buttons["Go Back"].exists)
        shot("error-cert-confirm")
        alert.buttons["Go Back"].tap()
    }

    // MARK: Downloads, prompts, toast

    func testPermissionPromptDark() {
        let app = launch("permission", extra: ["-KiteScenarioDark", "YES"])
        let shown = app.buttons["permission.allow"].waitForExistence(timeout: 15)
        sleep(1)
        shot("permission-dark")
        XCTAssertTrue(shown)
    }

    func testDownloadsList() {
        let app = launch("downloads")
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Kite Field Guide.pdf"].exists)
        sleep(1)
        shot("downloads")
    }

    func testPermissionPrompt() {
        let app = launch("permission")
        let allow = app.buttons["permission.allow"]
        let shown = allow.waitForExistence(timeout: 15)
        sleep(1)
        shot("permission")
        XCTAssertTrue(shown)
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 5))
    }

    func testAuthPrompt() {
        let app = launch("auth")
        let alert = app.alerts["Log In"]
        XCTAssertTrue(alert.waitForExistence(timeout: 15))
        XCTAssertTrue(alert.textFields["auth.user"].exists)
        shot("auth")
        alert.buttons["Cancel"].tap()
    }

    func testExternalAppPrompt() {
        let app = launch("external")
        let alert = app.alerts["Open in “App Store”?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 15))
        shot("external-app")
        alert.buttons["Cancel"].tap()
    }

    func testToast() {
        let app = launch("toast")
        XCTAssertTrue(app.buttons["Show"].waitForExistence(timeout: 15))
        sleep(1)
        shot("toast")
    }

    // MARK: Link menu

    func testLinkContextMenu() {
        let app = launch("article")
        let link = app.webViews.links["News"]
        XCTAssertTrue(link.waitForExistence(timeout: 15))
        sleep(1)
        link.press(forDuration: 1.2)
        let newTab = app.buttons["Open in New Tab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 8), "Kite's link menu")
        for title in ["Open in Background", "Open in New Private Tab", "Download Linked File", "Copy Link"] {
            XCTAssertTrue(app.buttons[title].exists, title)
        }
        sleep(2)
        shot("link-menu")
        newTab.tap()
    }

    // MARK: Safari identity

    /// Kite and Safari on this simulator load the same local page; the user agents the
    /// server receives must be identical.
    func testUserAgentMatchesSafari() throws {
        let server = try AgentServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.waitForPort())

        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        XCUIDevice.shared.system.open(URL(string: "http://127.0.0.1:\(port)/safari")!)
        let safariAgent = server.waitForAgent(path: "/safari", timeout: 40)
        safari.terminate()
        guard let safariAgent else { throw XCTSkip("Safari didn't load the page on this simulator (first-run sheets?)") }

        launch("open", extra: ["-KiteScenarioURL", "http://127.0.0.1:\(port)/kite"])
        let kiteAgent = try XCTUnwrap(server.waitForAgent(path: "/kite", timeout: 30), "Kite didn't load the page")
        XCTAssertEqual(kiteAgent, safariAgent)
        let note = "Safari: \(safariAgent)\nKite:   \(kiteAgent)\n"
        try? note.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("web-user-agents.txt"), atomically: true, encoding: .utf8)
    }
}

/// A tiny HTTP server on 127.0.0.1 that records the User-Agent of each request.
final class AgentServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "agent-server")
    private var agents: [String: String] = [:]
    private let lock = NSLock()

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        listener.start(queue: queue)
    }

    func waitForPort() -> UInt16? {
        for _ in 0..<100 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    func stop() { listener.cancel() }

    func waitForAgent(path: String, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let agent = agents[path]
            lock.unlock()
            if let agent { return agent }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return nil
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { connection.cancel(); return }
            let lines = request.components(separatedBy: "\r\n")
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            if let agent = lines.first(where: { $0.lowercased().hasPrefix("user-agent:") }) {
                let value = agent.dropFirst("user-agent:".count).trimmingCharacters(in: .whitespaces)
                lock.lock()
                if agents[path] == nil { agents[path] = value }
                lock.unlock()
            }
            let body = "<!doctype html><title>UA</title><p>ok"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
