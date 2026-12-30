import AppKit
import WebKit
import Darwin

/// Brave/Chrome's task manager (⇧Esc): the browser process and each tab's web
/// content process with memory footprint (`proc_pid_rusage`) and CPU. Process
/// ids come from WebKit SPI (`_webProcessIdentifier`), checked at runtime.
/// Samples every 2 s only while the window is open and visible.
@MainActor
final class TaskManager: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let shared = TaskManager()

    struct Row {
        var title: String
        var pid: pid_t
        var memory: UInt64
        var cpu: Double
        /// Weak: a closed tab must not live on in the table between samples.
        private var references: [WeakTab]
        let isBrowser: Bool
        var tabs: [Tab] { references.compactMap(\.tab) }

        init(title: String, pid: pid_t, memory: UInt64, cpu: Double, tabs: [Tab]) {
            self.title = title
            self.pid = pid
            self.memory = memory
            self.cpu = cpu
            references = tabs.map(WeakTab.init)
            isBrowser = tabs.isEmpty
        }
    }

    struct WeakTab {
        weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }
    }

    private var window: NSPanel?
    private let table = NSTableView()
    private let endButton = NSButton(title: "End process", target: nil, action: nil)
    private let summary = NSTextField(labelWithString: "")
    private var rows: [Row] = []
    private var timer: Timer?
    private var chromiumPIDs: [Int32: [pid_t]] = [:]
    private var lastCPU: [pid_t: (time: UInt64, at: UInt64)] = [:]

    func show() {
        if window == nil { build() }
        sample()
        if AppDelegate.isBackground { window?.orderFront(nil) } else { window?.makeKeyAndOrderFront(nil) }
        startTimer()
    }

    var isVisible: Bool { window?.isVisible ?? false }

    private func build() {
        let panel = TaskManagerPanel(contentRect: NSRect(x: 0, y: 0, width: 660, height: 400),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        panel.title = "Task Manager"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 420, height: 220)
        panel.delegate = self
        panel.center()
        if AppDelegate.isBackground {
            panel.setFrameOrigin(AgentHeadless.offscreenOrigin)   // fully off-screen
        }

        for (id, title, width) in [("task", "Task", 320.0), ("memory", "Memory footprint", 120.0),
                                   ("cpu", "CPU", 56.0), ("pid", "Process ID", 84.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = 50
            if id != "task" { column.headerCell.alignment = .right }
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "task")
            table.addTableColumn(column)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.style = .fullWidth
        table.rowHeight = 22
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(focusTab)
        table.sortDescriptors = [NSSortDescriptor(key: "memory", ascending: false)]
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        endButton.target = self
        endButton.action = #selector(endProcess)
        endButton.bezelStyle = .rounded
        endButton.isEnabled = false
        summary.textColor = .secondaryLabelColor
        summary.font = .systemFont(ofSize: 11)

        let content = NSView()
        for view in [scroll, endButton, summary] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            endButton.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            endButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            endButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            summary.centerYAnchor.constraint(equalTo: endButton.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
        ])
        panel.contentView = content
        window = panel
    }

    // MARK: Sampling

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { TaskManager.shared.tick() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        lastCPU.removeAll()
    }

    private func tick() {
        guard let window, window.isVisible, !window.isMiniaturized,
              window.occlusionState.contains(.visible) || AppDelegate.isBackground else { return }
        sample()
    }

    func windowWillClose(_ notification: Notification) {
        stopTimer()
        rows = []
        table.reloadData()
    }
    func windowDidMiniaturize(_ notification: Notification) { stopTimer() }
    func windowDidDeminiaturize(_ notification: Notification) { startTimer(); sample() }

    static func webProcessID(_ webView: WKWebView) -> pid_t? {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        guard webView.responds(to: selector), let pid = webView.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 else {
            return nil
        }
        return pid
    }

    /// Physical footprint (what Activity Monitor calls "Memory") and total CPU time (ns).
    nonisolated static func usage(of pid: pid_t) -> (footprint: UInt64, cpu: UInt64)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = info.ri_user_time + info.ri_system_time
        let ns = timebase.denom == 0 ? ticks : ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
        return (info.ri_phys_footprint, ns)
    }

    /// The process showing `webView` in either engine (Chromium's as of the last sample).
    private func pageProcessID(_ webView: WKWebView) -> pid_t? {
        guard let chromium = webView as? ChromiumWebView else { return Self.webProcessID(webView) }
        return chromium.page.tabId.flatMap { chromiumPIDs[$0]?.first }
    }

    /// Reads the processes again; Chromium's come from the engine first.
    func sample() {
        guard ChromiumRuntime.shared.isStarted else { return fill() }
        Task { @MainActor [weak self] in
            let pids = await ChromiumProcesses.current()
            guard let self else { return }
            self.chromiumPIDs = pids
            self.fill()
        }
    }

    private func fill() {
        let selectedPIDs = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].pid : nil })
        var byPID: [pid_t: [Tab]] = [:]
        var order: [pid_t] = []
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            for tab in controller.model.allTabs {
                guard let webView = tab.webView, let pid = pageProcessID(webView) else { continue }
                if byPID[pid] == nil { order.append(pid) }
                byPID[pid, default: []].append(tab)
            }
        }
        let now = mach_absolute_time()
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        func cpu(_ pid: pid_t, _ total: UInt64) -> Double {
            defer { lastCPU[pid] = (total, now) }
            guard let last = lastCPU[pid], total >= last.time, now > last.at else { return 0 }
            let elapsed = Double(now - last.at) * Double(timebase.numer) / Double(max(1, timebase.denom))
            return elapsed > 0 ? Double(total - last.time) / elapsed * 100 : 0
        }
        var result: [Row] = []
        let own = getpid()
        if let usage = Self.usage(of: own) {
            result.append(Row(title: "Browser", pid: own, memory: usage.footprint, cpu: cpu(own, usage.cpu), tabs: []))
        }
        for pid in order {
            let tabs = byPID[pid] ?? []
            let titles = tabs.map { ($0.isPrivate ? "Private Tab: " : "Tab: ") + $0.displayTitle }
            let usage = Self.usage(of: pid)
            result.append(Row(title: titles.joined(separator: "\n"), pid: pid, memory: usage?.footprint ?? 0,
                              cpu: usage.map { cpu(pid, $0.cpu) } ?? 0, tabs: tabs))
        }
        rows = sorted(result)
        table.reloadData()
        let indexes = IndexSet(rows.indices.filter { selectedPIDs.contains(rows[$0].pid) })
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        let total = rows.reduce(UInt64(0)) { $0 + $1.memory }
        summary.stringValue = "\(rows.count) processes · \(Self.format(total)) total"
        updateButton()
    }

    private func sorted(_ rows: [Row]) -> [Row] {
        guard let descriptor = table.sortDescriptors.first, let key = descriptor.key else { return rows }
        let ascending = descriptor.ascending
        return rows.sorted { a, b in
            if a.isBrowser != b.isBrowser { return a.isBrowser }
            switch key {
            case "memory": return ascending ? a.memory < b.memory : a.memory > b.memory
            case "cpu": return ascending ? a.cpu < b.cpu : a.cpu > b.cpu
            case "pid": return ascending ? a.pid < b.pid : a.pid > b.pid
            default:
                let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            }
        }
    }

    static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, rows.indices.contains(row) else { return nil }
        let item = rows[row]
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.font = .systemFont(ofSize: 12)
        switch column.identifier.rawValue {
        case "task":
            label.stringValue = item.title.replacingOccurrences(of: "\n", with: ", ")
            label.toolTip = item.title
        case "memory": label.stringValue = Self.format(item.memory); label.alignment = .right
        case "cpu": label.stringValue = String(format: "%.1f", item.cpu); label.alignment = .right
        default: label.stringValue = String(item.pid); label.alignment = .right
        }
        if column.identifier.rawValue == "task" {
            let cell = NSTableCellView()
            let icon = NSImageView()
            icon.image = item.isBrowser ? NSApp.applicationIconImage
                : (item.tabs.first?.favicon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil))
            icon.imageScaling = .scaleProportionallyDown
            for view in [icon, label] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
        return label
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        rows = sorted(rows)
        tableView.reloadData()
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButton() }

    private func updateButton() {
        endButton.isEnabled = table.selectedRowIndexes.contains { rows.indices.contains($0) && !rows[$0].isBrowser }
    }

    @objc private func focusTab() {
        let row = table.clickedRow
        guard rows.indices.contains(row), let tab = rows[row].tabs.first, let model = tab.owner else { return }
        model.select(tab)
        if let controller = (NSApp.delegate as? AppDelegate)?.windows.first(where: { $0.model === model }), !AppDelegate.isBackground {
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    /// Ends the selected tabs' processes: background tabs are discarded (they
    /// reload when selected); a process still hosting a visible or playing tab
    /// is terminated, and WebKit's crash handling reloads it.
    @objc func endProcess() {
        for index in table.selectedRowIndexes where rows.indices.contains(index) {
            let row = rows[index]
            guard !row.isBrowser else { continue }
            // Tabs on screen (selected, Arc split panes) stay: their process is
            // killed below and they reload through WebKit's crash handling.
            for tab in row.tabs where tab.owner?.selectedTab !== tab && !tab.keepAlive { tab.discard() }
            let stillLive = row.tabs.contains { $0.webView.flatMap(pageProcessID) == row.pid }
            if stillLive { kill(row.pid, SIGKILL) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.sample() }
    }
}

/// Background test mode keeps the panel off-screen, like browser windows.
private final class TaskManagerPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        AppDelegate.isBackground ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}
