import AppKit
import ChromiumShims

/// Screenshots dropped on Chromium pages (`FileDrop`). Chromium's own view takes the drag, not Kite's: the page got the
/// picture's name, and by the time it read the file macOS had deleted it. The drag's calls get the copy instead.
@MainActor
enum ChromiumFileDrop {
    private static var classes: Set<ObjectIdentifier> = []
    private static let drops = NSMapTable<NSView, FileDrop>.weakToStrongObjects()

    /// Looks after the engine's views that take drags at or below `root` (once per class).
    static func install(on root: NSView) {
        if !root.registeredDraggedTypes.isEmpty, let type = object_getClass(root), classes.insert(ObjectIdentifier(type)).inserted { wrap(type) }
        for view in root.subviews { install(on: view) }
    }

    private static func end(_ view: NSView) {
        drops.object(forKey: view)?.end(dropped: false)
        drops.removeObject(forKey: view)
    }

    private static func wrap(_ type: AnyClass) {
        typealias Operation = @convention(c) (NSView, Selector, NSDraggingInfo) -> NSDragOperation
        typealias Answer = @convention(c) (NSView, Selector, NSDraggingInfo) -> Bool
        typealias Exit = @convention(c) (NSView, Selector, NSDraggingInfo?) -> Void

        func operation(_ selector: Selector, _ before: @escaping @MainActor (NSView, NSDraggingInfo) -> Void) {
            guard class_getInstanceMethod(type, selector) != nil else { return }
            var original: IMP?
            original = KiteSwizzle(type, selector, { (view: NSView, drag: NSDraggingInfo) in
                MainActor.assumeIsolated {
                    before(view, drag)
                    guard let original else { return [] }
                    return unsafeBitCast(original, to: Operation.self)(view, selector, drops.object(forKey: view) ?? drag)
                }
            } as @convention(block) (NSView, NSDraggingInfo) -> NSDragOperation)
        }
        operation(#selector(NSDraggingDestination.draggingEntered(_:))) { view, drag in
            end(view)
            if let drop = FileDrop(drag) { drops.setObject(drop, forKey: view) }
        }
        operation(#selector(NSDraggingDestination.draggingUpdated(_:))) { _, _ in }

        let exited = #selector(NSDraggingDestination.draggingExited(_:))
        if class_getInstanceMethod(type, exited) != nil {
            var original: IMP?
            original = KiteSwizzle(type, exited, { (view: NSView, drag: NSDraggingInfo?) in
                MainActor.assumeIsolated {
                    if let original { unsafeBitCast(original, to: Exit.self)(view, exited, drops.object(forKey: view) ?? drag) }
                    end(view)
                }
            } as @convention(block) (NSView, NSDraggingInfo?) -> Void)
        }

        let prepare = #selector(NSDraggingDestination.prepareForDragOperation(_:))
        if class_getInstanceMethod(type, prepare) != nil {
            var original: IMP?
            original = KiteSwizzle(type, prepare, { (view: NSView, drag: NSDraggingInfo) in
                MainActor.assumeIsolated {
                    original.map { unsafeBitCast($0, to: Answer.self)(view, prepare, drops.object(forKey: view) ?? drag) } ?? true
                }
            } as @convention(block) (NSView, NSDraggingInfo) -> Bool)
        }

        let perform = #selector(NSDraggingDestination.performDragOperation(_:))
        if class_getInstanceMethod(type, perform) != nil {
            var original: IMP?
            original = KiteSwizzle(type, perform, { (view: NSView, drag: NSDraggingInfo) in
                MainActor.assumeIsolated {
                    guard let original else { return false }
                    let drop = drops.object(forKey: view)
                    drops.removeObject(forKey: view)
                    if let drop { DispatchQueue.main.asyncAfter(deadline: .now() + 30) { MainActor.assumeIsolated { drop.end(dropped: true) } } }
                    return unsafeBitCast(original, to: Answer.self)(view, perform, drop ?? drag)
                }
            } as @convention(block) (NSView, NSDraggingInfo) -> Bool)
        }
    }
}
