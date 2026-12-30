#if DEBUG
import AppKit
@preconcurrency import LocalAuthentication
import MachO
import WebKit

/// What the credentials cases use to reach code that has no test entrance, without changing it: stored properties by
/// name (Swift registers them with the Objective-C runtime), Objective-C methods replaced for a moment, and this
/// program's imported C functions (a keychain of the test's own, never the user's).
enum StoredProperty {
    /// `type` must be the property's exact type.
    static func pointer<T>(_ object: AnyObject, _ name: String, as type: T.Type) -> UnsafeMutablePointer<T>? {
        guard let variable = class_getInstanceVariable(Swift.type(of: object), name) else { return nil }
        return Unmanaged.passUnretained(object).toOpaque().advanced(by: ivar_getOffset(variable)).assumingMemoryBound(to: T.self)
    }
}

extension RegressionTest {
    /// Sets a stored property of `object` until the case ends.
    @discardableResult
    func setStored<T>(_ object: AnyObject, _ name: String, _ value: T) -> Bool {
        guard let place = StoredProperty.pointer(object, name, as: T.self) else {
            return check(false, "\(type(of: object)) has a stored property \(name)")
        }
        let old = place.pointee
        place.pointee = value
        afterwards { StoredProperty.pointer(object, name, as: T.self)?.pointee = old }
        return true
    }

    /// Replaces an Objective-C method until the case ends. `body` is a block taking the object, then the arguments.
    /// Returns the original.
    @discardableResult
    func replace(_ type: AnyClass, _ selector: Selector, with body: Any) -> IMP? {
        guard let method = class_getInstanceMethod(type, selector) else {
            check(false, "\(type) has \(selector)")
            return nil
        }
        let old = method_setImplementation(method, imp_implementationWithBlock(body))
        afterwards { method_setImplementation(method, old) }
        return old
    }

    func poll(_ timeout: Double = 4, _ condition: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if await condition() { return true }; await sleep(0.03) }
        return await condition()
    }

    /// Runs an async function body in the page and gives its result as text.
    func run(_ tab: Tab, _ script: String, world: WKContentWorld = .page) async -> String {
        guard let view = tab.webView else { return "no page" }
        do {
            let value = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world)
            return value.map { "\($0)" } ?? ""
        } catch { return "error \(error.localizedDescription)" }
    }

    // MARK: Logins

    /// Puts a login into the memory store; gone when the case ends.
    func saveLogin(_ address: String, _ username: String, _ password: String) async -> Login? {
        guard PasswordStore.shared.isMemory, let origin = SiteOrigin(string: address) else { check(false, "the memory store"); return nil }
        let login = Login(origin: origin, username: username)
        let ok = await withCheckedContinuation { done in PasswordStore.shared.save([(login, password)]) { done.resume(returning: $0) } }
        afterwards { PasswordStore.shared.delete(login) }
        return check(ok, "a login is saved for the test") ? login : nil
    }

    func password(_ login: Login) async -> String? {
        let store = PasswordStore.shared
        return await withCheckedContinuation { done in store.password(for: login) { done.resume(returning: $0) } }
    }

    // MARK: Fields

    func value(_ tab: Tab, _ name: String) async -> String { await run(tab, "return document.querySelector('[name=\(name)]').value") }

    /// The user's click on a field (trusted, as AppKit or the engine delivers it), and whether Kite's list opens.
    func click(_ tab: Tab, _ name: String) async {
        guard let view = tab.webView else { return }
        view.window?.makeFirstResponder(view)
        let place = await run(tab, "const r = document.querySelector('[name=\(name)]').getBoundingClientRect(); return (r.left + 20) + ' ' + (r.top + r.height / 2)")
            .split(separator: " ").compactMap { Double($0) }
        guard place.count == 2 else { check(false, "field \(name)"); return }
        if let chromium = view as? ChromiumWebView {
            for type in ["mousePressed", "mouseReleased"] {
                _ = try? await chromium.devTools("Input.dispatchMouseEvent", ["type": type, "x": place[0], "y": place[1], "button": "left", "clickCount": 1])
            }
        } else {
            AgentInput.click(view, at: view.convert(NSPoint(x: place[0], y: view.isFlipped ? place[1] : view.bounds.height - place[1]), to: nil))
        }
    }

    /// Clicks into a field and picks the first row of Kite's list under it.
    func pickFirst(_ tab: Tab, _ name: String) async -> Bool {
        PasswordUI.hideDropdown()
        await click(tab, name)
        guard await until(2, { PasswordUI.isDropdownShown }) else { return false }
        await sleep(PasswordUI.earlyInput + 0.05)
        _ = PasswordUI.dropdownKey("ArrowDown")
        _ = PasswordUI.dropdownKey("Enter")
        return true
    }
}

/// Points this program's imports of C functions elsewhere (its own calls only: frameworks keep the system's).
enum ImportedFunction {
    /// False when the import wasn't found, and then nothing changed.
    static func replace(_ name: String, with function: UnsafeRawPointer) -> Bool {
        guard let system = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return false }
        return swap(from: UnsafeRawPointer(system), to: function)
    }

    static func restore(_ name: String, from function: UnsafeRawPointer) {
        guard let system = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return }
        _ = swap(from: function, to: UnsafeRawPointer(system))
    }

    private static func swap(from old: UnsafeRawPointer, to new: UnsafeRawPointer) -> Bool {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let base = info.dli_fbase else { return false }
        let header = UnsafeRawPointer(base).assumingMemoryBound(to: mach_header_64.self)
        var found = false
        for segment in ["__DATA_CONST", "__DATA"] {
            for section in ["__got", "__la_symbol_ptr"] {
                var size: UInt = 0
                guard let start = getsectiondata(header, segment, section, &size) else { continue }
                start.withMemoryRebound(to: UnsafeRawPointer?.self, capacity: Int(size) / 8) { slots in
                    for index in 0..<Int(size) / 8 where slots[index] == old {
                        let address = vm_address_t(UInt(bitPattern: slots + index))
                        guard vm_protect(mach_task_self_, address, 8, 0, VM_PROT_READ | VM_PROT_WRITE | 0x10) == KERN_SUCCESS else { continue }   // 0x10: VM_PROT_COPY
                        slots[index] = new
                        found = true
                    }
                }
            }
        }
        return found
    }
}

/// A keychain in memory that answers KeychainBackend's calls, and refuses what the case tells it to.
final class FakeKeychain: @unchecked Sendable {
    typealias Refusal = (_ call: String, _ query: [String: Any]) -> OSStatus?
    struct Call { let name: String; let query: [String: Any]; let mayAsk: Bool }

    private let lock = NSRecursiveLock()
    private var items: [String: [String: Any]] = [:]
    private var log: [Call] = []
    private var refusal: Refusal = { _, _ in nil }

    nonisolated(unsafe) private static var current: FakeKeychain?

    var calls: [Call] { lock.withLock { log } }
    var refuse: Refusal {
        get { lock.withLock { refusal } }
        set { lock.withLock { refusal = newValue } }
    }

    /// Every keychain call of this program goes to this one from now on. False: the user's would still answer, and
    /// the case must stop.
    func install() -> Bool {
        Self.current = self
        return Self.functions.allSatisfy { ImportedFunction.replace($0.0, with: $0.1) }
    }

    @MainActor static func remove() {
        PasswordStore.shared.queue.sync {}   // nothing of the case is still on its way
        for (name, function) in functions { ImportedFunction.restore(name, from: function) }
        current = nil
    }

    /// What is stored for an account (the name of Kite's own item, not a pending one).
    func secret(_ account: String) -> String? {
        lock.withLock {
            items.values.first { $0[kSecAttrAccount as String] as? String == account }
                .flatMap { $0[kSecValueData as String] as? Data }.map { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// An item another build of Kite saved.
    func put(_ login: Login, _ password: String) {
        let item: [String: Any] = [kSecAttrServer as String: login.origin.host, kSecAttrAccount as String: login.username,
                                   kSecAttrProtocol as String: login.origin.scheme == "https" ? kSecAttrProtocolHTTPS : kSecAttrProtocolHTTP,
                                   kSecAttrPort as String: login.origin.port, kSecAttrCreator as String: FourCharCode(0x4B69_7465),
                                   kSecValueData as String: Data(password.utf8)]
        lock.withLock { items[Self.key(item)] = item }
    }

    private static func key(_ item: [String: Any]) -> String {
        [kSecAttrServer, kSecAttrAccount, kSecAttrProtocol, kSecAttrPort, kSecAttrCreator].map { "\(item[$0 as String] ?? "")" }.joined(separator: "|")
    }

    private func answer(_ name: String, _ query: CFDictionary, change: CFDictionary? = nil) -> (OSStatus, CFTypeRef?) {
        lock.withLock {
            let query = (query as NSDictionary) as? [String: Any] ?? [:]
            var asks: DarwinBoolean = true
            SecKeychainGetUserInteractionAllowed(&asks)
            if query[kSecUseDataProtectionKeychain as String] as? Bool == true {
                asks = DarwinBoolean((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed != true)
            }
            log.append(Call(name: name, query: query, mayAsk: asks.boolValue))
            if let status = refusal(name, query) { return (status, nil) }
            let key = Self.key(query)
            switch name {
            case "copy":
                if query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
                    let creator = query[kSecAttrCreator as String] as? NSNumber
                    let list = items.values.filter { $0[kSecAttrCreator as String] as? NSNumber == creator }
                        .map { item -> [String: Any] in var item = item; item[kSecValueData as String] = nil; return item }
                    return list.isEmpty ? (errSecItemNotFound, nil) : (errSecSuccess, list as CFArray)
                }
                guard let item = items[key] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, item[kSecValueData as String] as? NSData)
            case "add":
                guard items[key] == nil else { return (errSecDuplicateItem, nil) }
                items[key] = query
                return (errSecSuccess, nil)
            case "update":
                guard var item = items.removeValue(forKey: key) else { return (errSecItemNotFound, nil) }
                for (name, value) in (change.map { $0 as NSDictionary } as? [String: Any]) ?? [:] { item[name] = value }
                items[Self.key(item)] = item
                return (errSecSuccess, nil)
            default:
                return (items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess, nil)
            }
        }
    }

    private static let copy: @convention(c) (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { query, result in
        guard let keychain = FakeKeychain.current else { return errSecNotAvailable }
        let (status, value) = keychain.answer("copy", query)
        result?.pointee = value
        return status
    }
    private static let add: @convention(c) (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = { item, _ in
        FakeKeychain.current?.answer("add", item).0 ?? errSecNotAvailable
    }
    private static let update: @convention(c) (CFDictionary, CFDictionary) -> OSStatus = { query, change in
        FakeKeychain.current?.answer("update", query, change: change).0 ?? errSecNotAvailable
    }
    private static let delete: @convention(c) (CFDictionary) -> OSStatus = { query in
        FakeKeychain.current?.answer("delete", query).0 ?? errSecNotAvailable
    }
    private static let functions: [(String, UnsafeRawPointer)] = [
        ("SecItemCopyMatching", unsafeBitCast(copy, to: UnsafeRawPointer.self)), ("SecItemAdd", unsafeBitCast(add, to: UnsafeRawPointer.self)),
        ("SecItemUpdate", unsafeBitCast(update, to: UnsafeRawPointer.self)), ("SecItemDelete", unsafeBitCast(delete, to: UnsafeRawPointer.self)),
    ]
}
#endif
