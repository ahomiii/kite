import AppKit

// The Chromium engine's Objective-C API (Ardia's ArdiaCore, `ArdiaCore.h`, Apache-2.0), seen from Swift.
//
// Kite never links the engine: the framework is downloaded on demand (EngineInstaller) and loaded with
// dlopen at launch (ChromiumRuntime). So every class is looked up by name and every object is reached
// through one of the @objc protocols below, which only describe selectors: a call is a plain
// objc_msgSend. Nearly every member is `optional`, so a newer engine that renamed or dropped a method
// makes that one call a no-op (`?`) instead of crashing Kite; `ChromiumRuntime.missingRequirements`
// refuses an engine that lacks one of the few methods Kite can't run without.
//
// Names follow the header; see docs/chromium-engine.md for what each is used for.

// MARK: Engine

@objc protocol ACEngineClass: NSObjectProtocol {
    @objc(runWithArgc:argv:delegate:)
    func run(argc: Int32, argv: UnsafeMutablePointer<UnsafePointer<CChar>?>, delegate: AnyObject) -> Int32
    @objc optional var sharedEngine: ACEngine? { get }
}

@objc protocol ACEngine: NSObjectProtocol {
    @objc optional var defaultProfile: ACProfile { get }
    @objc(loadProfile:completion:) optional func loadProfile(_ directoryName: String, completion: @escaping (ACProfile?) -> Void)
    @objc optional func quit()
    @objc optional var pageScript: String? { get set }
    @objc(offTheRecordProfileFor:completion:)
    optional func offTheRecordProfile(for profile: ACProfile, completion: @escaping (ACProfile?, String?) -> Void)
    @objc(deleteProfile:completion:) optional func deleteProfile(_ profile: ACProfile, completion: ((Bool) -> Void)?)
    @objc optional var chromiumVersion: String { get }
    @objc(sleepIdleProfile:hostedTabs:) optional func sleepIdleProfile(_ profile: ACProfile, hostedTabs: [AnyObject]) -> String?
}

/// Class methods of ArdiaCoreEngine reached through the class object.
@objc protocol ACEngineStatics: NSObjectProtocol {
    @objc(resolvePermission:result:remember:) optional func resolvePermission(_ requestId: String, result: String, remember: Bool)
    @objc(resolveExternalApp:open:remember:) optional func resolveExternalApp(_ requestId: String, open: Bool, remember: Bool)
    @objc(setAutoPictureInPicture:) optional func setAutoPictureInPicture(_ enabled: Bool)
    @objc(setPictureInPictureClosePausesVideo:) optional func setPictureInPictureClosePausesVideo(_ pauses: Bool)
    @objc(resolveExtensionInstallPrompt:accepted:) optional func resolveExtensionInstallPrompt(_ requestId: String, accepted: Bool)
}

// MARK: Profile

@objc protocol ACProfile: NSObjectProtocol {
    @objc optional var name: String { get }
    @objc optional var path: String { get }
    @objc optional var offTheRecord: Bool { get }
    @objc optional var destroyed: Bool { get }
    @objc(loadComponentExtension:) optional func loadComponentExtension(_ path: String) -> String?
    @objc optional func warmSpareRenderer()
    @objc(holdNavigationsUntilRulesetsOf:) optional func holdNavigationsUntilRulesets(of extensionId: String)
    @objc(releaseNavigationHold:) optional func releaseNavigationHold(_ reason: String)
    @objc optional func releaseNavigationHoldReady()
    @objc optional var passwordsOffered: Bool { get set }
    @objc optional var addressesAutofilled: Bool { get set }
    @objc optional var cardsAutofilled: Bool { get set }
    @objc optional var preloadPages: Bool { get set }
    @objc(clearBrowsingData:since:completion:)
    optional func clearBrowsingData(_ types: [String], since: Date?, completion: (() -> Void)?)
    @objc(fetchIcon:maxBytes:completion:)
    optional func fetchIcon(_ url: String, maxBytes: UInt, completion: @escaping (Data?) -> Void)
}

// MARK: Window

/// ArdiaCoreAdoption
enum ACAdoption: Int { case refused = 0, adopted = 1, busy = 2 }

@objc protocol ACWindowClass: NSObjectProtocol {
    @objc(initWithContentRect:) func initWithContentRect(_ rect: NSRect) -> ACWindow
    @objc(isChromeFramelessWindow:) optional func isChromeFramelessWindow(_ window: NSWindow) -> Bool
}

@objc protocol ACWindow: NSObjectProtocol {
    @objc optional var window: NSWindow { get }
    @objc optional var hostView: NSView { get }
    @objc optional var delegate: AnyObject? { get set }
    @objc(openTab:profile:foreground:) optional func openTab(_ url: String, profile: ACProfile, foreground: Bool) -> ACTab?
    @objc optional var activeProfile: ACProfile? { get set }
    @objc(activateTab:) optional func activateTab(_ tab: ACTab)
    @objc(tabsForProfile:) optional func tabs(for profile: ACProfile) -> [AnyObject]
    @objc(executeChromeCommand:profile:) optional func executeChromeCommand(_ commandId: Int32, profile: ACProfile) -> Bool
    @objc optional func showInactive()
    @objc optional func close()
    @objc(prepareProfile:) optional func prepareProfile(_ profile: ACProfile)
    @objc(adoptTab:) optional func adoptTab(_ tab: ACTab) -> Int
    @objc(canAdoptTab:) optional func canAdoptTab(_ tab: ACTab) -> Int
    @objc(restoreTab:profile:foreground:) optional func restoreTab(_ state: String?, profile: ACProfile, foreground: Bool) -> ACTab?
    @objc(duplicateTab:profile:foreground:) optional func duplicateTab(_ source: ACTab, profile: ACProfile, foreground: Bool) -> ACTab?
    @objc(placeTab:index:pinned:) optional func placeTab(_ tab: ACTab, index: Int32, pinned: Bool)
    @objc optional var `internal`: Bool { get set }
    @objc optional var automation: Bool { get set }
}

// MARK: Tab

@objc protocol ACTab: NSObjectProtocol {
    @objc optional var view: NSView { get }
    @objc optional var profile: ACProfile? { get }
    @objc optional var tabId: Int32 { get }
    @objc optional var url: String { get }
    @objc optional var title: String { get }
    @objc optional var loading: Bool { get }
    @objc optional var progress: Double { get }
    @objc optional var favicon: NSImage? { get }
    @objc optional var faviconURL: String? { get }
    @objc optional var themeColor: String? { get }
    @objc optional var canGoBack: Bool { get }
    @objc optional var canGoForward: Bool { get }
    @objc optional var closed: Bool { get }
    @objc optional var delegate: AnyObject? { get set }
    @objc optional func focus()
    @objc(find:forward:) optional func find(_ text: String, forward: Bool)
    @objc optional func stopFinding()
    @objc optional func close()
    @objc optional func closeNow()
    @objc optional var passwordPrompt: [String: Any]? { get }
    @objc(resolvePasswordPrompt:username:password:)
    optional func resolvePasswordPrompt(_ action: String, username: String?, password: String?)
    @objc optional var autofillPrompt: [String: Any]? { get }
    @objc(resolveAutofillPrompt:action:) optional func resolveAutofillPrompt(_ promptId: Int, action: String)
    @objc optional var audible: Bool { get }
    @objc optional var muted: Bool { get set }
    @objc optional var committedOrigin: String? { get }
    @objc optional var documentOrigin: String? { get }
    @objc optional var asksBeforeLeaving: Bool { get }
    @objc(askBeforeLeaving:) optional func askBeforeLeaving(_ answer: @escaping (Bool) -> Void)
    @objc optional var temporary: Bool { get set }
    @objc(setTemporarySource:) optional func setTemporarySource(_ source: ACTab?)
    @objc optional func deliverHeldPageMessages()
    @objc optional var securityInfo: [String: Any] { get }
    @objc optional func discard() -> Bool
    /// Sleeps the page only when nothing in it would be lost. What kept it awake otherwise, as the engine's numbers;
    /// empty (or 200) when it sleeps now.
    @objc(sleepIfUnusedFor:) optional func sleepIfUnused(for seconds: TimeInterval) -> [NSNumber]
    @objc optional var discarded: Bool { get }
    @objc optional func unloadKeepingHistory() -> Bool
    @objc optional var frozen: Bool { get set }
    @objc(resolveUnresponsive:) optional func resolveUnresponsive(_ terminate: Bool)
    @objc optional var popupFeatures: [String: NSNumber]? { get }
    // Navigation
    @objc optional func goBack()
    @objc optional func goForward()
    @objc optional func reload()
    @objc optional func stop()
    @objc(loadURL:userInitiated:) optional func loadURL(_ url: String, userInitiated: Bool)
    @objc(goToOffset:) optional func goToOffset(_ offset: Int32)
    @objc optional func reloadIgnoringCache()
    @objc optional func loadIfNeeded()
    @objc optional var navigationEntries: [[String: Any]] { get }
    @objc optional var committedHTTPStatus: Int32 { get }
    // Page
    @objc(executeJavaScript:frame:) optional func executeJavaScript(_ code: String, frame: String?)
    @objc(evaluate:completion:) optional func evaluate(_ code: String, completion: @escaping (String?) -> Void)
    @objc(hasLiveFrame:) optional func hasLiveFrame(_ frameId: String) -> Bool
    @objc(callPage:json:) optional func callPage(_ kind: String, json: String)
    @objc(callFrame:kind:json:) optional func callFrame(_ frameId: String, kind: String, json: String)
    @objc(grantUserActivationToFrame:) optional func grantUserActivation(toFrame frameId: String)
    @objc optional var pageColor: String? { get set }
    @objc optional var contentsBackgroundColor: NSColor? { get set }
    @objc optional var zoomFactor: Double { get set }
    @objc(zoomStep:) optional func zoomStep(_ direction: Int32)
    // Commands
    @objc(executeChromeCommand:) optional func executeChromeCommand(_ command: Int32) -> Bool
    @objc(openBlockedPopup:always:) optional func openBlockedPopup(_ popupId: String, always: Bool)
    @objc optional func showDevTools()
    @objc(showDevToolsPanel:) optional func showDevToolsPanel(_ panel: String)
    @objc optional func closeDevTools()
    @objc optional var devToolsView: NSView? { get }
    @objc(devToolsCall:params:timeout:completion:)
    optional func devToolsCall(_ method: String, params: [String: Any]?, timeout: TimeInterval,
                               completion: @escaping ([String: Any]?, String?) -> Void)
    // Media
    @objc(copyPicture:completion:) optional func copyPicture(_ timeout: TimeInterval, completion: @escaping (CGImage?) -> Void)
    @objc(noteShownByHost:) optional func noteShownByHost(_ shown: Bool)
    @objc optional func noteInShownSlot()
    @objc optional func exitFullscreen()
    @objc optional func exitPictureInPicture()
    @objc(enterPictureInPictureForClickAt:completion:)
    optional func enterPictureInPicture(forClickAt clickTime: TimeInterval, completion: @escaping (String, Bool) -> Void)
    // Extensions
    @objc(executeExtensionAction:) optional func executeExtensionAction(_ extensionId: String) -> String
}

@objc protocol ACPageViewStatics: NSObjectProtocol {
    @objc(isPageView:) optional func isPageView(_ view: NSView) -> Bool
    @objc(isEditingText:) optional func isEditingText(_ view: NSView) -> Bool
    @objc(takeSwipes:) optional func takeSwipes(_ view: NSView) -> Bool
}

// MARK: Lookup

enum ArdiaCore {
    static var engineClass: ACEngineClass? { lookup("ArdiaCoreEngine") }
    static var engineStatics: ACEngineStatics? { lookup("ArdiaCoreEngine") }
    static var windowClass: ACWindowClass? { lookup("ArdiaCoreWindow") }
    static var pageViewStatics: ACPageViewStatics? { lookup("ArdiaCorePageView") }

    static var engine: ACEngine? { engineClass?.sharedEngine ?? nil }

    /// The class object, seen through `P` (class methods are instance methods of the metaclass).
    private static func lookup<P>(_ name: String) -> P? {
        guard let cls = NSClassFromString(name) else { return nil }
        return unsafeBitCast(cls as AnyObject, to: P.self)
    }

    /// An object the engine handed out (an `id` in the header), seen through `P`.
    static func cast<P>(_ object: AnyObject?, to: P.Type = P.self) -> P? {
        guard let object else { return nil }
        return unsafeBitCast(object, to: P.self)
    }

    /// Sets a property of an engine object when it has it (optional settable members can't be assigned through
    /// a protocol existential). `value` nil sets nil.
    static func set(_ object: AnyObject?, _ key: String, _ value: Any?) {
        guard let object = object as? NSObject, !key.isEmpty else { return }
        let setter = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
        guard object.responds(to: NSSelectorFromString(setter)) else { return }
        object.setValue(value, forKey: key)
    }

    /// Methods Kite cannot run Chromium tabs without; an engine missing one is refused at install.
    static let requiredSelectors: [(className: String, selector: String, isClass: Bool)] = [
        ("ArdiaCoreEngine", "runWithArgc:argv:delegate:", true),
        ("ArdiaCoreEngine", "sharedEngine", true),
        ("ArdiaCoreEngine", "defaultProfile", false),
        ("ArdiaCoreEngine", "setPageScript:", false),
        ("ArdiaCoreWindow", "initWithContentRect:", false),
        ("ArdiaCoreWindow", "openTab:profile:foreground:", false),
        ("ArdiaCoreTab", "view", false),
        ("ArdiaCoreTab", "loadURL:userInitiated:", false),
        ("ArdiaCoreTab", "evaluate:completion:", false),
        ("ArdiaCoreTab", "callFrame:kind:json:", false),
        ("ArdiaCoreTab", "devToolsCall:params:timeout:completion:", false),
        ("ArdiaCoreTab", "navigationEntries", false),
        ("ArdiaCoreProfile", "loadComponentExtension:", false),
    ]

    /// The required methods the loaded engine lacks (empty: usable).
    static func missingRequirements() -> [String] {
        requiredSelectors.compactMap { entry in
            guard let cls = NSClassFromString(entry.className) else { return entry.className }
            let sel = NSSelectorFromString(entry.selector)
            let responds = entry.isClass ? (cls as AnyObject).responds(to: sel) : cls.instancesRespond(to: sel)
            return responds ? nil : "\(entry.isClass ? "+" : "-")[\(entry.className) \(entry.selector)]"
        }
    }
}
