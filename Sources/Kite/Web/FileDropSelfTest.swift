#if DEBUG
import AppKit
import WebKit

/// Debug-only: a screenshot dragged onto a page (a promise and its file on one drag, as `screencaptureui` makes it)
/// reaches the page's drop handler, its text boxes' too, with the picture's bytes, also after the source deleted its file.
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KiteFileDropSelfTest YES
@MainActor
enum FileDropSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteFileDropSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { await run(app) }
    }

    private final class Promise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
        var file: URL?
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { "shot.png" }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            completionHandler(CocoaError(.fileWriteUnknown))   // never delivered, as with a screenshot
        }
        override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            super.writableTypes(for: pasteboard) + (file == nil ? [] : [.fileURL])
        }
        override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions { [] }
        override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            type == .fileURL ? file?.absoluteString : super.pasteboardPropertyList(forType: type)
        }
    }

    @MainActor private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        weak var draggingDestinationWindow: NSWindow?
        init(_ pasteboard: NSPasteboard, _ window: NSWindow, _ point: NSPoint) {
            draggingPasteboard = pasteboard
            draggingDestinationWindow = window
            draggingLocation = point
        }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .move] }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 7 }
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    private static func run(_ app: AppDelegate) async {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ name: String, _ detail: String = "") {
            if ok { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail)") }
        }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        await sleep(0.5)
        guard let controller = app.windows.first, let window = controller.window else { print("FILEDROP SELFTEST: 0 passed, 1 failed"); exit(1) }
        func handsOver(_ drag: Drag) -> Bool {
            guard let drop = FileDrop(drag) else { return false }
            drop.end(dropped: false)
            return true
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kite-filedrop-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data((0..<5000).map { UInt8($0 % 251) })
        let tab = controller.model.newTab(url: URL(string: "about:blank")!, select: true)
        await sleep(0.5)
        for box in ["textarea", "contenteditable", "div"] {
            guard let view = tab.webView else { check(false, "\(box): page"); continue }
            let element = box == "textarea" ? "<textarea id=e style='width:100%;height:90vh'></textarea>"
                : "<div id=e \(box == "div" ? "" : "contenteditable") style='width:100%;height:90vh'>x</div>"
            view.loadHTMLString("""
                <body>\(element)<script>
                window.got = null; const e = document.getElementById('e');
                e.ondragover = v => v.preventDefault();
                e.ondrop = v => { v.preventDefault(); window.got = [...v.dataTransfer.files]; };
                </script>
                """, baseURL: URL(string: "https://example.com"))
            await sleep(0.8)
            let repeats = LaunchArguments.string("KiteFileDropRepeat").flatMap { Int($0) } ?? 0
            for finder in [false, true] + Array(repeating: false, count: max(0, repeats)) {
                let name = "\(box), \(finder ? "file from the Finder" : "screenshot")"
                let file = folder.appendingPathComponent("shot.png")
                try? bytes.write(to: file)
                let pasteboard = NSPasteboard.withUniqueName()
                let promise = Promise()
                promise.fileType = "public.png"
                promise.delegate = promise
                promise.file = file
                pasteboard.writeObjects([finder ? file as NSURL : promise])
                let drag = Drag(pasteboard, window, view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil))
                check(handsOver(drag) == !finder, "\(name): only a promised file is handed over")
                var operation = view.draggingEntered(drag)
                for _ in 0..<6 { await sleep(0.05); operation = view.draggingUpdated(drag) }
                check(!operation.isEmpty, "\(name): the page accepts the drag", "\(operation.rawValue)")
                check(view.prepareForDragOperation(drag) && view.performDragOperation(drag), "\(name): the drop is taken")
                if !finder { try? FileManager.default.removeItem(at: file) }
                await sleep(0.5)
                let got = try? await view.callAsyncJavaScript("""
                    const f = window.got; window.got = null; if (!f) return 'no drop';
                    return f.length + ' ' + f[0].name + ' ' + (await f[0].arrayBuffer().then(b => b.byteLength, e => String(e)));
                    """, contentWorld: .page) as? String
                check(got == "1 shot.png 5000", "\(name): the page gets the picture", got ?? "no reply")
                pasteboard.releaseGlobally()
            }
        }
        // A promise without a file (Photos): WebKit's own way.
        if let view = tab.webView {
            let pasteboard = NSPasteboard.withUniqueName(), promise = Promise()
            promise.fileType = "public.png"
            promise.delegate = promise
            pasteboard.writeObjects([promise])
            check(!handsOver(Drag(pasteboard, window, view.frame.origin)), "a promise without its file stays WebKit's")
            pasteboard.releaseGlobally()
        }
        try? FileManager.default.removeItem(at: folder)
        FileDrop.removeCopies()
        print("FILEDROP SELFTEST: \(passed) passed, \(failed) failed")
        fflush(stdout)
        exit(failed == 0 ? 0 : 1)
    }
}
#endif
