import WebKit
import XCTest
@testable import Kite

/// Hosts a browser of its own (its own tab store) in a window of any size on the real scene,
/// and finds views, private stored properties and menu items in it.
@MainActor
class RegressionWindowTestCase: XCTestCase {
    nonisolated static let phoneSize = CGSize(width: 402, height: 874)
    nonisolated static let wideSize = CGSize(width: 951, height: 669)

    private(set) var windows: [UIWindow] = []
    private var stores: [TabStore] = []
    private var previousKey: UIWindow?
    private var savedAtBottom = true

    override func setUp() async throws {
        savedAtBottom = Preferences.shared.addressBarAtBottom
        Preferences.shared.addressBarAtBottom = true
        previousKey = Self.scene?.keyWindow
    }

    override func tearDown() async throws {
        // The tab bar's animations end by asking their browser: not after it is gone.
        for bar in windows.flatMap({ Look.views(PadTabBar.self, in: $0) }) {
            await TestBrowser.wait(timeout: 1.5) { Look.all(in: bar).allSatisfy { ($0.layer.animationKeys() ?? []).isEmpty } }
        }
        for window in windows {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        for store in stores { store.closeEverything() }
        stores = []
        Preferences.shared.addressBarAtBottom = savedAtBottom
        previousKey?.makeKey()
    }

    static var scene: UIWindowScene? { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first }

    @discardableResult
    func host(_ controller: UIViewController, size: CGSize) throws -> UIWindow {
        let window = UIWindow(windowScene: try XCTUnwrap(Self.scene))
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        windows.append(window)
        return window
    }

    func makeBrowser(_ size: CGSize = phoneSize) throws -> BrowserViewController {
        let store = TabStore(sceneIdentifier: "regression-\(UUID().uuidString)")
        stores.append(store)
        let browser = BrowserViewController(store: store)
        try host(browser, size: size)
        return browser
    }

    func resize(_ browser: BrowserViewController, to size: CGSize) {
        browser.view.window?.frame = CGRect(origin: .zero, size: size)
        browser.view.window?.layoutIfNeeded()
        browser.view.layoutIfNeeded()
    }

    /// A tab on screen showing `html` as if it came from `url` (no network).
    @discardableResult
    func show(_ html: String, as url: String = "https://page.example/", in browser: BrowserViewController, select: Bool = true) async -> Tab {
        let tab = browser.store.open(nil, select: select)
        tab.ensureWebView()
        var loaded = false
        for _ in 0..<3 where !loaded { loaded = await TestBrowser.load(tab, html: html, as: url, settle: 0.1) }   // a busy Mac
        XCTAssertTrue(loaded, "the page loads")
        return tab
    }

    func spin(_ seconds: TimeInterval) async { try? await Task.sleep(for: .seconds(seconds)) }
}

@MainActor
enum Look {
    static func all(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { all(in: $0) } }

    static func find(_ id: String, in view: UIView) -> UIView? { all(in: view).first { $0.accessibilityIdentifier == id } }

    static func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] { all(in: view).compactMap { $0 as? T } }

    static func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: nil) }

    /// A stored property of `object`, private ones too (nil also for an empty optional).
    static func stored<T>(_ name: String, of object: Any, as type: T.Type = T.self) -> T? {
        var mirror: Mirror? = Mirror(reflecting: object)
        while let current = mirror {
            for child in current.children where child.label == name || child.label == "$__lazy_storage_$_\(name)" {
                if let value = child.value as? T { return value }
                return Mirror(reflecting: child.value).children.first?.value as? T
            }
            mirror = current.superclassMirror
        }
        return nil
    }

    /// Gives a stored property of `object` (a `private(set)` or `let` one too) another value,
    /// through the runtime's instance variables.
    static func store<T>(_ value: T, in name: String, of object: AnyObject) throws {
        let ivar = try XCTUnwrap(class_getInstanceVariable(type(of: object), name), "\(type(of: object)).\(name)")
        Unmanaged.passUnretained(object).toOpaque().advanced(by: ivar_getOffset(ivar)).assumingMemoryBound(to: T.self).pointee = value
    }

    /// Every action title in `menu`, submenus included; deferred parts are asked for theirs as
    /// UIKit does when the menu opens.
    static func titles(_ menu: UIMenu?) -> [String] { elements(menu).map(\.title) }

    static func elements(_ menu: UIMenu?) -> [UIMenuElement] {
        (menu?.children ?? []).flatMap { element -> [UIMenuElement] in
            if let submenu = element as? UIMenu { return elements(submenu) }
            if let deferred = element as? UIDeferredMenuElement { return elements(UIMenu(children: resolve(deferred))) }
            return [element]
        }
    }

    private static func resolve(_ element: UIDeferredMenuElement) -> [UIMenuElement] {
        guard let block = element.value(forKeyPath: "elementProvider._providerBlock") as AnyObject? else { return [] }
        typealias Completion = @convention(block) (NSArray) -> Void
        typealias Provider = @convention(block) (@escaping Completion) -> Void
        var result: [UIMenuElement] = []
        unsafeBitCast(block, to: Provider.self)({ result = $0 as? [UIMenuElement] ?? [] })
        return result
    }

    /// `color`'s red, green, blue and alpha in a light window, 0...1.
    static func rgba(_ color: UIColor?) -> [CGFloat] {
        guard let color = color?.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)) else { return [] }
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a]
    }
}

/// Objective-C methods replaced while a test runs (`restore` puts every one back).
@MainActor
final class MethodStubs {
    private var saved: [(Method, IMP)] = []

    /// `block`: an `@convention(block)` closure taking the receiver, then the method's arguments.
    /// Returns the implementation it replaces.
    @discardableResult
    func replace(_ type: AnyClass, _ selector: String, isClassMethod: Bool = false, with block: Any) throws -> IMP {
        let name = NSSelectorFromString(selector)
        let method = try XCTUnwrap(isClassMethod ? class_getClassMethod(type, name) : class_getInstanceMethod(type, name), selector)
        let old = method_setImplementation(method, imp_implementationWithBlock(block))
        saved.append((method, old))
        return old
    }

    func restore() {
        for (method, old) in saved.reversed() { method_setImplementation(method, old) }
        saved = []
    }
}
