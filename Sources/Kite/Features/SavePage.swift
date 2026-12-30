import AppKit
import PDFKit
import WebKit
import UniformTypeIdentifiers

/// "Save Page As…" (⌘S in the Brave interface) and "Export as PDF…".
@MainActor
enum SavePage {
    enum Format: Int, CaseIterable {
        case archive, html, pdf
        var title: String {
            switch self {
            case .archive: "Webpage, Complete (.webarchive)"
            case .html: "Webpage, HTML Only (.html)"
            case .pdf: "PDF Document (.pdf)"
            }
        }
        var type: UTType {
            switch self {
            case .archive: UTType(filenameExtension: "webarchive") ?? .data
            case .html: .html
            case .pdf: .pdf
            }
        }
    }

    private static var lastFormat: Format {
        get { Format(rawValue: UserDefaults.standard.integer(forKey: "savePageFormat")) ?? .archive }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "savePageFormat") }
    }

    static func suggestedName(for webView: WKWebView) -> String {
        let raw = (webView.title?.isEmpty == false ? webView.title! : webView.url?.host) ?? "Untitled"
        let replaced = raw.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        var cleaned = String(String.UnicodeScalarView(replaced.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
                && !CharacterSet.illegalCharacters.contains($0)
                && $0.properties.generalCategory != .format
                && !$0.properties.isBidiControl
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "Untitled" : cleaned).prefix(120))
    }

    // MARK: Save As

    static func saveAs(_ webView: WKWebView) {
        guard webView.url != nil, let window = webView.window, !AgentHeadless.isHiddenWindow(window) else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let format = NSPopUpButton(frame: .zero, pullsDown: false)
        format.addItems(withTitles: Format.allCases.map(\.title))
        format.selectItem(at: lastFormat.rawValue)
        let label = NSTextField(labelWithString: "Format:")
        let row = NSStackView(views: [label, format])
        row.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        row.frame.size = row.fittingSize
        panel.accessoryView = row
        let chooser = FormatChooser(panel: panel)
        format.target = chooser
        format.action = #selector(FormatChooser.changed(_:))
        panel.allowedContentTypes = [lastFormat.type]
        panel.nameFieldStringValue = suggestedName(for: webView)
        panel.beginSheetModal(for: window) { [weak webView] response in
            _ = chooser
            guard response == .OK, let url = panel.url, let webView else { return }
            let chosen = Format(rawValue: format.indexOfSelectedItem) ?? .archive
            lastFormat = chosen
            write(webView, as: chosen, to: url)
        }
    }

    private final class FormatChooser: NSObject {
        weak var panel: NSSavePanel?
        init(panel: NSSavePanel) { self.panel = panel }
        @MainActor @objc func changed(_ sender: NSPopUpButton) {
            guard let format = Format(rawValue: sender.indexOfSelectedItem) else { return }
            panel?.allowedContentTypes = [format.type]
        }
    }

    static func write(_ webView: WKWebView, as format: Format, to url: URL, completion: (@MainActor (Bool) -> Void)? = nil) {
        let finish: @MainActor (Data?) -> Void = { data in
            guard let data else { NSSound.beep(); completion?(false); return }
            let source = webView.url
            let isPrivate = !webView.configuration.websiteDataStore.isPersistent
            // Pages can be tens of MB: write off the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = (try? data.write(to: url, options: .atomic)) != nil
                // Like a download: Gatekeeper checks a saved page (web archives can hold scripts).
                if ok { DownloadManager.quarantine(url, source: source, isPrivate: isPrivate) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if !ok { NSSound.beep() }
                        completion?(ok)
                    }
                }
            }
        }
        switch format {
        case .archive:
            webView.createWebArchiveData { result in
                MainActor.assumeIsolated { finish(try? result.get()) }
            }
        case .pdf:
            webView.createPDF(configuration: WKPDFConfiguration()) { result in
                MainActor.assumeIsolated { finish(try? result.get()) }
            }
        case .html:
            // The original source (like Chrome), else the current DOM.
            guard let page = webView.url else { finish(nil); return }
            // With the page's own data store (a private tab's cookies stay private).
            SourceFetcher.fetch(page, dataStore: webView.configuration.websiteDataStore) { [weak webView] result, _ in
                // The original bytes (re-encoding as UTF-8 would garble a page whose <meta charset>
                // names another encoding), and never a source cut off at the fetch limit.
                if let result, result.status < 400, !result.truncated { finish(result.raw); return }
                webView?.evaluateJavaScript("'<!DOCTYPE html>\\n' + document.documentElement.outerHTML") { value, _ in
                    finish((value as? String).map { Data($0.utf8) })
                }
            }
        }
    }

    // MARK: Export as PDF (paginated, like printing to PDF)

    static func exportPDF(_ webView: WKWebView) {
        guard webView.url != nil, let window = webView.window, !AgentHeadless.isHiddenWindow(window) else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = suggestedName(for: webView)
        panel.beginSheetModal(for: window) { [weak webView] response in
            guard response == .OK, let url = panel.url, let webView else { return }
            // Let the save sheet finish closing before the print run attaches.
            DispatchQueue.main.async { MainActor.assumeIsolated { printToPDF(webView, url: url) } }
        }
    }

    // MARK: Print

    #if DEBUG
    /// Self-tests: gets the print job instead of the panel, and calls back when it is over.
    static var printPanelForTesting: ((NSPrintOperation, @escaping @MainActor () -> Void) -> Void)?
    #endif

    /// The print panel, as a sheet, for the page (⌘P) or for one frame of it (window.print():
    /// WebKit's `_WKFrameHandle`). `completion` comes when printing is over or was cancelled.
    static func printWithPanel(_ webView: WKWebView, frame: AnyObject? = nil, in window: NSWindow,
                               completion: (@MainActor () -> Void)? = nil) {
        if let chromium = webView as? ChromiumWebView {
            // Chromium's page as a PDF (DevTools Page.printToPDF), printed with the same panel: its WebKit view is empty.
            Task { @MainActor in
                guard let data = try? await chromium.pdfData(), let document = PDFDocument(data: data),
                      let operation = document.printOperation(for: .shared, scalingMode: .pageScaleDownToFit, autoRotate: true) else {
                    completion?(); return
                }
                #if DEBUG
                if let printPanelForTesting { printPanelForTesting(operation) { completion?() }; return }
                #endif
                let delegate = PrintDelegate { _ in completion?() }
                operation.runModal(for: window, delegate: delegate,
                                   didRun: #selector(PrintDelegate.printOperationDidRun(_:success:contextInfo:)),
                                   contextInfo: Unmanaged.passRetained(delegate).toOpaque())
            }
            return
        }
        let operation: NSPrintOperation
        if let frame {
            // Public API only prints the main frame. A frame that is gone prints nothing.
            let selector = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
            guard webView.responds(to: selector),
                  let own = webView.perform(selector, with: NSPrintInfo.shared, with: frame)?.takeUnretainedValue() as? NSPrintOperation else {
                completion?(); return
            }
            operation = own
        } else {
            operation = webView.printOperation(with: .shared)
        }
        operation.view?.frame = webView.bounds
        #if DEBUG
        if let printPanelForTesting { printPanelForTesting(operation) { completion?() }; return }
        #endif
        let delegate = PrintDelegate { _ in completion?() }
        operation.runModal(for: window, delegate: delegate,
                           didRun: #selector(PrintDelegate.printOperationDidRun(_:success:contextInfo:)),
                           contextInfo: Unmanaged.passRetained(delegate).toOpaque())
    }

    /// Runs the page's print operation into a PDF file, with no panels.
    static func printToPDF(_ webView: WKWebView, url: URL, completion: (@MainActor (Bool) -> Void)? = nil) {
        if let chromium = webView as? ChromiumWebView {
            Task { @MainActor in
                let data = try? await chromium.pdfData()
                let written = data.map { (try? $0.write(to: url, options: .atomic)) != nil } ?? false
                completion?(written)
            }
            return
        }
        guard let window = webView.window else { completion?(false); return }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = false
        info.horizontalPagination = .fit
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.view?.frame = webView.bounds
        let delegate = PrintDelegate(completion: completion)
        operation.runModal(for: window, delegate: delegate,
                           didRun: #selector(PrintDelegate.printOperationDidRun(_:success:contextInfo:)),
                           contextInfo: Unmanaged.passRetained(delegate).toOpaque())
    }

    private final class PrintDelegate: NSObject {
        let completion: (@MainActor (Bool) -> Void)?
        init(completion: (@MainActor (Bool) -> Void)?) { self.completion = completion }
        @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
            if let contextInfo { Unmanaged<PrintDelegate>.fromOpaque(contextInfo).release() }
            // AppKit calls this on its print thread when no panel is shown.
            let box = UncheckedBox(completion)
            DispatchQueue.main.async { MainActor.assumeIsolated { box.value?(success) } }
        }
    }
}
