import UIKit
import WebKit

/// The UI delegate of a hidden page (Preloader, rule 5), the Mac app's
/// (Sources/Kite/Predict/PreloaderGuard.swift) without the Mac-only file chooser. Everything
/// a WKUIDelegate is asked is something the user would see or answer, so every call drops the
/// preload and answers "no" at once: JavaScript dialogs (alert, confirm, prompt,
/// beforeunload), camera, microphone, screen, location and notification permissions, storage
/// access, passkeys (WebAuthn), window.open and window.close, print, fullscreen and picture in
/// picture. The navigation delegate stays the hidden tab's own TabWebDelegate (one policy
/// path for every load); its hooks drop the page for HTTP sign-in, downloads, external-app
/// URLs and failed loads. At adoption the tab sets its TabWebDelegate as UI delegate.
@MainActor
final class PreloaderGuard: NSObject, WKUIDelegate {
    private let drop: @MainActor (Preloader.DropReason) -> Void

    init(drop: @escaping @MainActor (Preloader.DropReason) -> Void) { self.drop = drop }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        drop(.window)
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) { drop(.closed) }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        drop(.dialog)
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        drop(.dialog)
        completionHandler(false)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        drop(.dialog)
        completionHandler(nil)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        drop(.permission)
        decisionHandler(.deny)
    }

    // Private WKUIDelegate callbacks (WebKit asks only when the delegate implements them;
    // without them it denies or does nothing, but the page asked: drop it all the same).

    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func _webView(_ webView: WKWebView, runBeforeUnloadConfirmPanelWithMessage message: String,
                  initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        drop(.dialog)
        completionHandler(true)
    }

    /// Public from iOS 27 (before: the private one below).
    @available(iOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        drop(.permission)
        decisionHandler(.deny)
    }

    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func _geolocationRequested(_ webView: WKWebView, origin: WKSecurityOrigin,
                               frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        drop(.permission)
        decisionHandler(.deny)
    }

    @objc(_webView:requestGeolocationPermissionForFrame:decisionHandler:)
    func _webView(_ webView: WKWebView, requestGeolocationPermissionFor frame: WKFrameInfo,
                  decisionHandler: @escaping (Bool) -> Void) {
        drop(.permission)
        decisionHandler(false)
    }

    @objc(_webView:requestNotificationPermissionForSecurityOrigin:decisionHandler:)
    func _webView(_ webView: WKWebView, requestNotificationPermissionFor origin: WKSecurityOrigin,
                  decisionHandler: @escaping (Bool) -> Void) {
        drop(.permission)
        decisionHandler(false)
    }

    /// getDisplayMedia; the decision is `WKDisplayCapturePermissionDecision` (0 = deny).
    @objc(_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:)
    func _webView(_ webView: WKWebView, requestDisplayCapturePermissionFor origin: WKSecurityOrigin,
                  initiatedBy frame: WKFrameInfo, withSystemAudio: Bool, decisionHandler: @escaping (Int) -> Void) {
        drop(.permission)
        decisionHandler(0)
    }

    @objc(_webView:requestStorageAccessPanelForDomain:underCurrentDomain:completionHandler:)
    func _webView(_ webView: WKWebView, requestStorageAccessPanelForDomain domain: String,
                  underCurrentDomain current: String, completionHandler: @escaping (Bool) -> Void) {
        drop(.permission)
        completionHandler(false)
    }

    /// Passkeys; the result is `_WKWebAuthenticationPanelResult` (0 = unavailable).
    @objc(_webView:runWebAuthenticationPanel:initiatedByFrame:completionHandler:)
    func _webView(_ webView: WKWebView, runWebAuthenticationPanel panel: AnyObject,
                  initiatedBy frame: WKFrameInfo, completionHandler: @escaping (Int) -> Void) {
        drop(.passkey)
        completionHandler(0)
    }

    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func _webView(_ webView: WKWebView, printFrame frame: WKFrameInfo, pdfFirstPageSize size: CGSize,
                  completionHandler: @escaping () -> Void) {
        drop(.print)
        completionHandler()
    }

    @objc(_webView:printFrame:)
    func _webView(_ webView: WKWebView, printFrame frame: AnyObject) { drop(.print) }

    @objc(_webViewWillEnterFullscreen:)
    func _webViewWillEnterFullscreen(_ webView: WKWebView) { drop(.fullscreen) }

    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    func _webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange inPictureInPicture: Bool) {
        if inPictureInPicture { drop(.pictureInPicture) }
    }
}

extension WebKitPrivate {
    /// Gives `target` (a web view that has loaded nothing yet) `source`'s back/forward list,
    /// with its current item, without loading anything (`-[WKWebView _sessionState]`,
    /// `-[WKWebView _restoreSessionState:andNavigate:]` with NO). The next load of `target`
    /// becomes the entry after that current item, as if `source` had loaded it. True only
    /// when `target`'s list then ends at the same page as `source`'s.
    static func carryBackForwardList(from source: WKWebView, to target: WKWebView) -> Bool {
        let get = NSSelectorFromString("_sessionState")
        let restore = NSSelectorFromString("_restoreSessionState:andNavigate:")
        guard let getter = class_getInstanceMethod(WKWebView.self, get),
              let restorer = class_getInstanceMethod(WKWebView.self, restore) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        typealias Restorer = @convention(c) (AnyObject, Selector, AnyObject, Bool) -> Unmanaged<AnyObject>?
        guard let state = unsafeBitCast(method_getImplementation(getter), to: Getter.self)(source, get)?.takeUnretainedValue()
        else { return false }
        _ = unsafeBitCast(method_getImplementation(restorer), to: Restorer.self)(target, restore, state, false)
        let list = target.backForwardList
        guard let current = list.currentItem, current.url == source.backForwardList.currentItem?.url,
              list.backList.count == source.backForwardList.backList.count else { return false }
        return true
    }
}
