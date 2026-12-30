import AppKit

/// Whether a mouse-down is the click that made its window key (the user coming back
/// from another window or app). Address fields treat it like a first click: select
/// the whole URL instead of placing the caret (Chrome, Brave and Safari do).
/// Address fields: their first click selects the whole address.
@MainActor protocol SelectsAllOnFocusClick: NSTextField {}

@MainActor
enum FocusClick {
    private static var becameKey: [ObjectIdentifier: TimeInterval] = [:]
    private static var observer: NSObjectProtocol?

    /// Installed on first use; records when each window becomes key.
    static func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { becameKey[ObjectIdentifier(window)] = ProcessInfo.processInfo.systemUptime }
        }
    }

    /// NSWindow makes a clicked text field first responder *before* its mouseDown
    /// runs, so by then the field already looks like it is being edited. Fields call
    /// `noteFocus` in becomeFirstResponder; a mouseDown in the same run-loop turn is
    /// the click that focused them (`isFocusing`).
    private static var focusedThisTurn = false

    static func noteFocus() {
        focusedThisTurn = true
        DispatchQueue.main.async { focusedThisTurn = false }
    }

    /// Whether the field became first responder while this event was being handled (consumed).
    static func isFocusing(_ event: NSEvent) -> Bool {
        defer { focusedThisTurn = false }
        return focusedThisTurn && event.type == .leftMouseDown
    }

    /// The click that brings the window back lands on an address field that is still
    /// being edited (its field editor survived the trip to another app): the field
    /// editor would take it and place the caret, so the window hands it here first.
    /// Selects the whole address; true when the click was used.
    static func selectAllIfActivating(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard isActivating(event, in: window),
              let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField, field is SelectsAllOnFocusClick,
              let content = window.contentView,
              let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)),
              hit === field || hit.isDescendant(of: field) else { return false }
        editor.selectAll(nil)
        return true
    }

    static func isActivating(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard let window, let time = becameKey[ObjectIdentifier(window)] else { return false }
        guard abs(event.timestamp - time) < 0.3 else { return false }
        becameKey[ObjectIdentifier(window)] = nil   // only the first click after it counts
        return true
    }
}
