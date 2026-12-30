import AppKit
import WebKit

/// Picture in picture for the page's video, through WebKit's
/// `webkitSetPresentationMode`. `evaluateJavaScript` runs with a user gesture,
/// which WebKit requires for entering picture in picture.
@MainActor
enum PictureInPicture {
    /// Toggles PiP for the video at `point` (CSS px in the viewport), else the
    /// playing video, else the largest one.
    static func toggle(in webView: WKWebView, at point: CGPoint? = nil) {
        if let chromium = webView as? ChromiumWebView {
            // Chromium has no webkitSetPresentationMode: the engine enters (or leaves) picture in picture itself.
            let wasIn = chromium.isInPictureInPicture
            chromium.togglePictureInPicture { opened in if !opened && !wasIn { NSSound.beep() } }
            return
        }
        let at = point.map { "[\($0.x), \($0.y)]" } ?? "null"
        FeatureWorld.run("""
        (function(at){
          var vids = Array.prototype.slice.call(document.querySelectorAll('video'));
          // Same-origin iframes too (embedded players).
          document.querySelectorAll('iframe').forEach(function (f) {
            try { vids = vids.concat(Array.prototype.slice.call(f.contentDocument.querySelectorAll('video'))); } catch (e) {}
          });
          if (!vids.length) return 'none';
          var current = vids.find(function (v) { return v.webkitPresentationMode === 'picture-in-picture'; });
          if (current) { current.webkitSetPresentationMode('inline'); return 'inline'; }
          var v = null;
          if (at) {
            var hit = document.elementsFromPoint(at[0], at[1]);
            v = hit.find(function (e) { return e.tagName === 'VIDEO'; }) || null;
          }
          if (!v) v = vids.find(function (x) { return !x.paused && x.readyState > 1; });
          if (!v) v = vids.slice().sort(function (a, b) { return b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight; })[0];
          if (!v.webkitSupportsPresentationMode || !v.webkitSupportsPresentationMode('picture-in-picture')) return 'unsupported';
          v.webkitSetPresentationMode('picture-in-picture');
          return 'pip';
        })(\(at))
        """, in: webView) { result in
            if let text = result as? String, text == "none" || text == "unsupported" { NSSound.beep() }
        }
    }

    /// Converts a mouse event to the page's CSS-pixel viewport coordinates.
    static func cssPoint(for event: NSEvent, in webView: WKWebView) -> CGPoint {
        var point = webView.convert(event.locationInWindow, from: nil)
        if !webView.isFlipped { point.y = webView.bounds.height - point.y }
        let scale = webView.pageZoom * webView.magnification
        return CGPoint(x: point.x / scale, y: point.y / scale)
    }
}

/// Extra items in the page's own context menu: Picture in Picture over videos,
/// and Save As… / Print… / View Page Source / Add to Reading List on the page
/// menu (Chrome's order). "Inspect Element" comes from WebKit (developer extras).
@MainActor
enum PageContextMenu {
    static func customize(_ menu: NSMenu, webView: WKWebView, event: NSEvent) {
        let identifiers = menu.items.compactMap { $0.identifier?.rawValue }
        let isMedia = identifiers.contains { $0.contains("Media") || $0.contains("Video") || $0.contains("FullScreen") || $0.contains("Fullscreen") }
        let isLink = identifiers.contains { $0.contains("Link") }
        let isImage = identifiers.contains { $0.contains("Image") }
        let isText = identifiers.contains { $0.contains("Copy") || $0.contains("LookUp") || $0.contains("SearchWeb") }
        let reload = menu.items.firstIndex { $0.identifier?.rawValue == "WKMenuItemIdentifierReload" }
        let point = PictureInPicture.cssPoint(for: event, in: webView)

        if isMedia {
            let pip = ClosureMenuItem("Picture in Picture") { [weak webView] in
                if let webView { PictureInPicture.toggle(in: webView, at: point) }
            }
            menu.insertItem(pip, at: 0)
            menu.insertItem(.separator(), at: 1)
        }

        // Page menu (no link/image/text/media): Back, Forward, Reload, then ours.
        guard let reload, !isMedia, !isLink, !isImage, !isText else { return }
        var index = reload + 1
        func add(_ item: NSMenuItem) { menu.insertItem(item, at: index); index += 1 }
        add(.separator())
        add(ClosureMenuItem("Save As…") { [weak webView] in if let webView { SavePage.saveAs(webView) } })
        add(ClosureMenuItem("Print…") { [weak webView] in
            if let webView { Features.controller(for: webView)?.printPage(nil) }
        })
        if let tab = Features.tab(for: webView), ReaderMode.isAvailable(tab) {
            add(ClosureMenuItem(ReaderMode.isActive(tab) ? "Exit Reader Mode" : "Open in Reader Mode") { [weak tab] in
                if let tab { ReaderMode.toggle(tab) }
            })
        }
        add(ClosureMenuItem("Add Page to Reading List") { [weak webView] in
            if let webView, let url = webView.url { ReadingList.shared.add(url: url, title: webView.title ?? "") }
        })
        add(.separator())
        add(ClosureMenuItem("View Page Source") { [weak webView] in
            if let webView { DevTools.viewSource(of: webView) }
        })
    }
}
