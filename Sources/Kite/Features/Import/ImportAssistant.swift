import AppKit
import UniformTypeIdentifiers
import WebKit

/// One-click import of everything (passwords, signed-in accounts, bookmarks,
/// history, settings, reading list, Arc spaces) from every browser on this Mac.
/// The flow itself is the welcome window's import step (Features/Onboarding:
/// kite://welcome?mode=import); this is the entry point shared by File ▸ Import
/// From, Settings, the command bar and the new-tab card, plus the file imports.
@MainActor
enum ImportAssistant {
    private static let handledKey = "importAssistantHandled"

    /// Opens the import window (or brings it to the front).
    static func show() { Onboarding.showImport() }

    /// The user imported or dismissed the import: no first-run offer any more.
    static func markHandled() { UserDefaults.standard.set(true, forKey: handledKey) }

    // MARK: Files exported from other browsers

    /// Safari (or any browser) passwords exported as CSV.
    static func importPasswordsFile(for window: NSWindow?, completion: (@MainActor (String) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.message = "Choose the passwords file you exported from Safari (File ▸ Export ▸ Passwords…) or another browser."
        panel.prompt = "Import"
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { completion?(""); return }   // "": cancelled
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                completion?("That file couldn’t be read.")
                return
            }
            PasswordsPage.importCSV(text) { result, error in
                let summary: String
                if let error {
                    summary = error
                } else if let result = result as? [String: Any] {
                    let added = result["added"] as? Int ?? 0
                    var parts = [added == 1 ? "1 password imported" : "\(added) passwords imported"]
                    if let same = result["skipped"] as? Int, same > 0 { parts.append("\(same) already saved") }
                    if let conflicts = result["conflicts"] as? Int, conflicts > 0 {
                        parts.append("\(conflicts) kept as saved in Kite (different password)")
                    }
                    summary = parts.joined(separator: ", ") + "."
                    markHandled()
                } else {
                    summary = "Nothing was imported."
                }
                completion?(summary)
                offerToTrash(url, summary: summary, window: window)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// The exported CSV holds every password in plain text: offer to delete it.
    private static func offerToTrash(_ url: URL, summary: String, window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = summary
        alert.informativeText = "The exported file contains your passwords in plain text. Move it to the Trash now?"
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Keep File")
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { NSWorkspace.shared.recycle([url]) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    /// A bookmarks HTML file (Netscape format, every browser can export it).
    static func importBookmarksFile(for window: NSWindow?, completion: (@MainActor (String) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        panel.message = "Choose a bookmarks HTML file exported from another browser."
        panel.prompt = "Import"
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { completion?(""); return }   // "": cancelled
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { completion?("That file couldn’t be read."); return }
            let count = BookmarkStore.shared.importHTML(text)
            if count > 0 { markHandled() }
            completion?(count == 1 ? "1 bookmark imported." : "\(count) bookmarks imported.")
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// System Settings ▸ Full Disk Access, with Kite's drag card under the list.
    static func openFullDiskAccessSettings() { PermissionDrag.open(.fullDiskAccess) }
}
