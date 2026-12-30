#if DEBUG
import AppKit
import WebKit

/// Reported on 28 December: a crash as a full-screen page opened a tab, screenshots that couldn't be dropped on a
/// page, and space colors that did nothing.
extension WindowRegression {
    static let december28: [RegressionCase] = [
        RegressionCase("dec28 full-screen-opens-tab", "Kite quit when a full-screen Chromium page opened, closed or left for another tab",
                       engine: .chromium, timeout: 90) { t in
            let port = await t.pages("""
                <!doctype html><title>p</title><div id=e style='width:100%;height:60vh;background:teal'></div>
                <script>function full() { return document.getElementById('e').requestFullscreen().then(() => 'ok', e => String(e)) }</script>
                """)
            let window = t.window()
            guard await t.tab("http://127.0.0.1:\(port)/other", in: window, timeout: 40) != nil else { return }
            for layout in [Interface.arc, .brave] { t.use(layout); for way in ["opens a tab", "opens an unrelated tab", "opens a link", "opens a popup", "another tab is chosen", "closes itself", "leaves"] {
                guard let tab = await t.tab("http://127.0.0.1:\(port)/\(way.count)", in: window, timeout: 20), let view = tab.webView else { return }
                AgentHeadless.place(window)   // Chromium grants full screen in a key window only: one off screen that says it is
                await t.sleep(0.3)
                print("  note \(layout) \(way)"); fflush(stdout)
                let entered = await t.run(view, "return await full()")
                guard t.check(await t.until(5) { PageFullscreen.shared.isActive(in: view) }, "the page is full screen (\(way))", entered) else { return }
                let count = window.model.allTabs.count
                switch way {
                case "opens a tab": await t.run(view, "window.open('/new', '_blank'); return 1")
                case "opens an unrelated tab": await t.run(view, "window.open('/apart', '_blank', 'noopener'); return 1")
                case "opens a link": await t.run(view, "const a = document.createElement('a'); a.href = '/link'; a.target = '_blank'; document.getElementById('e').append(a); a.click(); return 1")
                case "opens a popup": await t.run(view, "window.open('/popup', 'x', 'width=300,height=300'); return 1")
                case "another tab is chosen": if let other = window.model.allTabs.first(where: { $0 !== tab }) { window.model.select(other) }
                case "closes itself": window.model.close(tab)
                default: await t.run(view, "await document.exitFullscreen(); return 1")
                }
                t.check(await t.until(5) { !PageFullscreen.shared.isActive(in: view) }, "full screen ends when it \(way)",
                        "\(layout), front \(window.model.selectedTab === tab ? "same" : "other") \(window.model.selectedTab?.url?.path ?? "none"), page window \(String(describing: view.window.map { type(of: $0) }))")
                if way.hasPrefix("opens") {
                    t.check(await t.until(5) { window.model.allTabs.count == count + 1 }, "the tab is there")
                    t.check(await t.until(8) { window.model.selectedTab !== tab && window.model.selectedTab?.webView?.window != nil }, "and in front")
                }
                await t.sleep(0.3)
                if let front = window.model.selectedTab?.webView {
                    t.check(await t.run(front, "return document.visibilityState") == "visible", "the page in front is shown (\(way))")
                }
            } }
        },

        RegressionCase("dec28 screenshot-drop", "A screenshot dragged from its thumbnail could not be dropped on a page", timeout: 60) { t in
            let port = await t.pages("""
                <!doctype html><title>p</title><body style='margin:0'><div id=e style='width:100vw;height:100vh'></div>
                <script>window.got = null; window.kinds = '';
                for (const n of ['dragenter', 'dragover']) addEventListener(n, v => { v.preventDefault(); window.kinds = [...v.dataTransfer.types].join() + ' ' + [...v.dataTransfer.items].map(i => i.kind + ':' + i.type).join(); });
                addEventListener('drop', v => { v.preventDefault(); window.got = [...v.dataTransfer.files]; });</script>
                """)
            let controller = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: controller, timeout: 40), let page = tab.webView, let window = controller.window else { return }
            await t.sleep(0.5)
            let folder = t.folder(), bytes = Data((0..<5000).map { UInt8($0 % 251) })
            for source in ["Finder", "screenshot"] {
                let file = folder.appendingPathComponent("shot.png")
                try? bytes.write(to: file)
                let pasteboard = NSPasteboard.withUniqueName()
                let promise = ScreenshotPromise(file)
                pasteboard.writeObjects([source == "Finder" ? file as NSURL : promise])
                let point = page.convert(NSPoint(x: page.bounds.midX, y: page.bounds.midY), to: nil)
                let drag = PrivacySupport.Drag(pasteboard, in: window, at: point)
                guard let target = dropTarget(page) else { t.check(false, "the page takes drags"); return }
                var operation = target.draggingEntered(drag)
                for _ in 0..<8 { await t.sleep(0.05); operation = target.draggingUpdated(drag) }
                let kinds = await t.js(tab, "window.kinds") as? String ?? ""
                t.check(!operation.isEmpty && kinds.contains("Files") && kinds.contains("file:"), "\(source): the page is offered a file", "\(operation.rawValue) \(kinds)")
                let took = target.prepareForDragOperation(drag) && target.performDragOperation(drag)
                target.concludeDragOperation(drag)
                await t.sleep(0.2)
                if source != "Finder" { try? FileManager.default.removeItem(at: file) }
                await t.sleep(0.6)
                let got = await t.run(page, """
                    const f = window.got; window.got = null; if (!f) return 'no drop'; if (!f.length) return 'no files';
                    return f.length + ' ' + f[0].name + ' ' + (await f[0].arrayBuffer().then(b => b.byteLength, e => String(e)));
                    """)
                t.check(took && got == "1 shot.png 5000", "\(source): the page gets the picture", "\(took) \(got)")
                pasteboard.releaseGlobally()
            }
        },

        RegressionCase("dec28 space-colors", "Choosing a space's color changed nothing unless Sidebar color was Space colors") { t in
            t.setDefault(ArcSidebarColor.key, ArcSidebarColor.page.rawValue)
            guard let (window, chrome) = t.vertical() else { return }
            t.afterwards { window.window?.close() }
            let space = window.model.currentSpace
            t.check(chrome.sidebar.bottomBar.testSpaceTints.count == 1, "the only space has its icon in the sidebar")
            @MainActor func shows(_ color: SpaceColor) -> Bool {
                let a = chrome.palette.background.usingColorSpace(.sRGB), b = color.ground(dark: chrome.palette.isDark).usingColorSpace(.sRGB)
                guard let a, let b else { return false }
                return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) < 0.02
            }
            let editor = ArcSpaceEditor(chrome: chrome, space: space)
            _ = editor.view
            editor.choose(.green)
            t.check(shows(.green), "the window shows a color as it is picked")
            editor.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
            t.check(!shows(.green) && Preferences.shared.arcSidebarColor == .page, "Cancel changes nothing")
            editor.choose(.orange)
            editor.testDone()
            editor.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
            t.check(shows(.orange) && space.color == .orange && Preferences.shared.arcSidebarColor == .space, "Done keeps it")
            Preferences.shared.arcSidebarColor = .page
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            let named = ArcSpaceEditor(chrome: chrome, space: space)
            _ = named.view
            named.testDone()
            t.check(Preferences.shared.arcSidebarColor == .page, "an edit without a new color keeps the sidebar as it was")
            let colors = chrome.spaceMenu(for: space).items.first { $0.title == "Color" }?.submenu
            if let index = colors?.items.firstIndex(where: { $0.title == "Blue" }) { colors?.performActionForItem(at: index) }
            t.check(shows(.blue) && space.color == .blue, "a color from the menu shows too")
        },
    ]

    /// Where AppKit delivers a drag over the page: WebKit's page itself, Chromium's own view inside it.
    private static func dropTarget(_ page: WKWebView) -> NSView? {
        guard page.isChromium else { return page }
        func find(_ view: NSView) -> NSView? {
            for sub in view.subviews.reversed() where !sub.isHidden { if let hit = find(sub) { return hit } }
            return view.registeredDraggedTypes.isEmpty ? nil : view
        }
        return (page as? ChromiumWebView)?.page.view.flatMap(find)
    }
}

/// A drag as macOS's screenshot thumbnail makes it: a promise that is never delivered, and the saved file.
private final class ScreenshotPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private var file: URL?
    convenience init(_ file: URL) {
        self.init()
        self.file = file
        fileType = "public.png"
        delegate = self
    }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { "shot.png" }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        completionHandler(CocoaError(.fileWriteUnknown))
    }
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] { super.writableTypes(for: pasteboard) + [.fileURL] }
    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions { [] }
    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == .fileURL ? file?.absoluteString : super.pasteboardPropertyList(forType: type)
    }
}
#endif
