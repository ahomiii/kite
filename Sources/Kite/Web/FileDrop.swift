import AppKit
import WebKit

/// Files dragged onto a WebKit page that come with a promise as well as a real file.
///
/// macOS's screenshot thumbnail puts both on the drag: the picture, already saved in a temporary folder, and a promise
/// to write it later. WebKit only takes the promise then, `screencaptureui` never delivers it, and the drop came to
/// nothing (Chromium and other apps take the file). The page gets such a drag as one from the Finder: only the files.
@MainActor
final class FileDrop: NSObject, NSDraggingInfo {
    private let drag: NSDraggingInfo
    private let copies: URL
    let draggingPasteboard: NSPasteboard

    /// Nil when the drag has no promise, or a promise without its file (Photos, Mail): WebKit handles those itself.
    init?(_ drag: NSDraggingInfo) {
        let source = drag.draggingPasteboard
        let promised = Set(NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        guard source.types?.contains(where: promised.contains) == true,
              let items = source.pasteboardItems, !items.isEmpty,
              let urls = source.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == items.count, urls.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) else { return nil }
        self.drag = drag
        copies = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        draggingPasteboard = NSPasteboard.withUniqueName()
        super.init()
        draggingPasteboard.writeObjects(urls.enumerated().map { copy($1, $0) as NSURL })
    }

    /// The source may delete a temporary file once the drag is over, and a page can read it much later (an upload after
    /// "Send"): the page gets a copy (a clone, no bytes are written) that stays until Kite quits. Made as the drag comes
    /// in, so the page sees one address from start to end.
    private func copy(_ file: URL, _ index: Int) -> URL {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
        guard file.resolvingSymlinksInPath().path.hasPrefix(temporary) else { return file }
        let folder = copies.appendingPathComponent(String(index), isDirectory: true)
        let copy = folder.appendingPathComponent(file.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: file, to: copy)
            return copy
        } catch { return file }
    }

    /// `dropped`: the page has the files now, their copies stay.
    func end(dropped: Bool) {
        draggingPasteboard.releaseGlobally()
        if !dropped { try? FileManager.default.removeItem(at: copies) }
    }

    private static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("KiteDrop-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    static func removeCopies() { try? FileManager.default.removeItem(at: folder) }

    // MARK: The drag itself

    var draggingDestinationWindow: NSWindow? { drag.draggingDestinationWindow }
    var draggingSourceOperationMask: NSDragOperation { drag.draggingSourceOperationMask }
    var draggingLocation: NSPoint { drag.draggingLocation }
    var draggedImageLocation: NSPoint { drag.draggedImageLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { drag.draggingSource }
    var draggingSequenceNumber: Int { drag.draggingSequenceNumber }
    var springLoadingHighlight: NSSpringLoadingHighlight { drag.springLoadingHighlight }
    var draggingFormation: NSDraggingFormation {
        get { drag.draggingFormation }
        set { drag.draggingFormation = newValue }
    }
    var animatesToDestination: Bool {
        get { drag.animatesToDestination }
        set { drag.animatesToDestination = newValue }
    }
    var numberOfValidItemsForDrop: Int {
        get { drag.numberOfValidItemsForDrop }
        set { drag.numberOfValidItemsForDrop = newValue }
    }
    func slideDraggedImage(to screenPoint: NSPoint) { drag.slideDraggedImage(to: screenPoint) }
    func resetSpringLoading() { drag.resetSpringLoading() }
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }

    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        // WebKit counts the promises here: this drag has none.
        guard !classes.contains(where: { $0 == NSFilePromiseReceiver.self }) else { return }
        drag.enumerateDraggingItems(options: options, for: view, classes: classes, searchOptions: searchOptions, using: block)
    }
}
