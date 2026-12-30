import AppKit

/// "Restore your N tabs from last time" across the top of the page area, when a
/// launch didn't bring the last session back. One click reopens it
/// (AppDelegate.reopenLastSession); × dismisses it.
@MainActor
final class SessionRestoreBar: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let restore = NSButton(title: "Restore", target: nil, action: nil)
    private let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close") ?? NSImage(),
                                 target: nil, action: nil)

    static func show(in controller: BrowserWindowController, tabs: Int) {
        let bar = controller.webContainer.infobar as? SessionRestoreBar ?? SessionRestoreBar()
        bar.label.stringValue = tabs == 1 ? "Your tab from last time wasn’t reopened" : "Your \(tabs) tabs from last time weren’t reopened"
        bar.setAccessibilityLabel(bar.label.stringValue)
        bar.needsLayout = true
        if controller.webContainer.infobar !== bar { controller.webContainer.infobar = bar }
    }

    static func hideAll() {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where controller.webContainer.infobar is SessionRestoreBar {
            controller.webContainer.infobar = nil
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        restore.bezelStyle = .push
        restore.controlSize = .small
        restore.keyEquivalent = ""
        restore.target = self
        restore.action = #selector(restoreTabs)
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(dismiss)
        for view in [icon, label, restore, close] as [NSView] { addSubview(view) }
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: 400, height: 34) }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(red: 0.945, green: 0.953, blue: 0.957, alpha: 1)).cgColor
        layer?.sublayers?.first { $0.name == "separator" }?.backgroundColor = NSColor.separatorColor.cgColor
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 12, y: (h - 16) / 2, width: 16, height: 16)
        close.frame = NSRect(x: bounds.width - 30, y: (h - 20) / 2, width: 20, height: 20)
        let size = restore.fittingSize
        restore.frame = NSRect(x: close.frame.minX - 8 - size.width, y: (h - size.height) / 2, width: size.width, height: size.height)
        let labelHeight = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 36, y: (h - labelHeight) / 2, width: max(0, restore.frame.minX - 44), height: labelHeight)
        if layer?.sublayers?.contains(where: { $0.name == "separator" }) != true {
            let line = CALayer()
            line.name = "separator"
            line.backgroundColor = NSColor.separatorColor.cgColor
            layer?.addSublayer(line)
        }
        layer?.sublayers?.first { $0.name == "separator" }?.frame = CGRect(x: 0, y: h - 1, width: bounds.width, height: 1)
    }

    @objc private func restoreTabs() { (NSApp.delegate as? AppDelegate)?.reopenLastSession(nil) }
    @objc private func dismiss() { Self.hideAll() }
}
