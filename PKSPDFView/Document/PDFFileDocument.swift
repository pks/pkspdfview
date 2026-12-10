import AppKit
import PDFKit
import SwiftUI

/// One open PDF. Highlights are written back into the PDF file itself; for LaTeX output they are
/// also anchored in a `<name>.highlights.json` sidecar so they survive recompiles.
final class PDFFileDocument: NSDocument {
    let model = ViewerModel()
    private var watcher: FileWatcher?
    private var reloadTask: Task<Void, Never>?
    /// Watches the `.highlights.json` sidecar for changes made by other programs.
    private var sidecarWatcher: FileWatcher?
    private var sidecarTask: Task<Void, Never>?

    override init() {
        super.init()
        model.document = self
    }

    nonisolated override class var autosavesInPlace: Bool { true }

    // MARK: Windows

    override func makeWindowControllers() {
        let host = NSHostingController(rootView: DocumentView(model: model))
        host.sceneBridgingOptions = [.toolbars]

        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 1000)
        window.setContentSize(NSSize(width: min(900, visible.width - 80), height: min(1100, visible.height - 40)))

        let controller = DocumentWindowController(window: window)
        window.delegate = controller
        controller.shouldCascadeWindows = true
        addWindowController(controller)
        window.initialFirstResponder = model.pdfView
    }

    override func showWindows() {
        super.showWindows()
        // Keep keyboard focus on the PDF (arrow keys, page keys), not the toolbar page field.
        for controller in windowControllers {
            controller.window?.makeFirstResponder(model.pdfView)
        }
        model.updateWindowSubtitle()
        // Back to where the file was being read last time, once the window has its layout.
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            model.restoreViewport()
        }
    }

    // MARK: Reading & writing

    nonisolated override func read(from url: URL, ofType typeName: String) throws {
        let (pdf, layout) = try Self.loadPDF(at: url)
        nonisolated(unsafe) let loaded = pdf
        nonisolated(unsafe) let loadedLayout = layout
        MainActor.assumeIsolated {
            model.show(loaded, url: url, layout: loadedLayout)
            startWatching(url)
        }
    }

    /// - Parameter requireComplete: reject files without a trailing `%%EOF`. pdflatex writes the
    ///   PDF while it runs, and PDFKit happily "repairs" such a partial file into a shorter document.
    /// - Returns: the document, and a second copy of it that is never displayed, to measure text
    ///   on (see `MarkerPDFView.layoutDocument`).
    nonisolated private static func loadPDF(at url: URL, requireComplete: Bool = false) throws
        -> (PDFDocument, PDFDocument?) {
        // Read into memory so a LaTeX run rewriting the file can't pull data out from under PDFKit.
        let data = try Data(contentsOf: url)
        if requireComplete, !Self.endsWithEOFMarker(data) {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        guard let pdf = PDFDocument(data: data), pdf.pageCount > 0 else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        return (pdf, PDFDocument(data: data))
    }

    nonisolated private static func endsWithEOFMarker(_ data: Data) -> Bool {
        let tail = data.suffix(1024)
        return tail.range(of: Data("%%EOF".utf8)) != nil
    }

    override func data(ofType typeName: String) throws -> Data {
        guard let pdf = model.pdf,
              let data = PDFAnnotation.withCommentsInContents(of: pdf, { pdf.dataRepresentation() }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }

    override func close() {
        watcher?.stop()
        watcher = nil
        reloadTask?.cancel()
        sidecarWatcher?.stop()
        sidecarWatcher = nil
        sidecarTask?.cancel()
        model.tearDown()
        super.close()
    }

    // MARK: External changes (e.g. LaTeX recompiles)

    nonisolated override func presentedItemDidChange() {
        // Replaces NSDocument's automatic revert, which could read a half-written PDF.
        Task { @MainActor in self.scheduleReload() }
    }

    nonisolated override func presentedItemDidMove(to newURL: URL) {
        super.presentedItemDidMove(to: newURL)
        Task { @MainActor in
            // The file was moved or renamed: follow it.
            self.model.fileDidMove(to: newURL)
            self.startWatching(newURL)
        }
    }

    private func startWatching(_ url: URL) {
        if watcher?.url == url { return }
        watcher?.stop()
        watcher = FileWatcher(url: url) { [weak self] in self?.scheduleReload() }
        sidecarWatcher?.stop()
        sidecarWatcher = FileWatcher(url: HighlightStore.url(for: url)) { [weak self] in self?.scheduleSidecarReload() }
    }

    private func scheduleSidecarReload() {
        sidecarTask?.cancel()
        sidecarTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            model.sidecarDidChange()
        }
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            for _ in 0..<8 {
                guard !Task.isCancelled else { return }
                if reloadIfChanged() != .failed { return }
                // Probably still being written; try again shortly.
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    enum ReloadResult { case unchanged, reloaded, failed }

    /// Reloads from disk if the file is newer than what is shown.
    @discardableResult
    func reloadIfChanged() -> ReloadResult {
        guard let url = fileURL else { return .unchanged }
        let diskDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let diskDate, diskDate != fileModificationDate else { return .unchanged }
        guard let (pdf, layout) = try? Self.loadPDF(at: url, requireComplete: true) else { return .failed }

        let hadUnsavedChanges = isDocumentEdited
        model.show(pdf, url: url, layout: layout)
        fileModificationDate = diskDate
        updateChangeCount(.changeCleared)
        // With SyncTeX the highlights are carried over, and the model reports any it could not
        // keep (see ViewerModel.show and restoreHighlights).
        if hadUnsavedChanges, !model.hasSyncTeX {
            model.showToast("Reloaded from disk — unsaved highlights were discarded")
        }
        return .reloaded
    }
}

/// Hides the toolbar/title bar in full screen; they slide in when the pointer reaches the top edge.
final class DocumentWindowController: NSWindowController, NSWindowDelegate {
    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        [.fullScreen, .autoHideToolbar, .autoHideMenuBar, .autoHideDock]
    }
}

/// Watches a file path with a vnode dispatch source, surviving atomic replaces.
final class FileWatcher {
    let url: URL
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var stopped = false
    private var retryDelay: Duration = .milliseconds(300)
    /// The file was missing at the last try to open it.
    private var wasMissing = false

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        start()
    }

    private func start() {
        guard !stopped else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            // File missing: usually being replaced, but it may also have been deleted. Back off.
            wasMissing = true
            let delay = retryDelay
            retryDelay = min(retryDelay * 2, .seconds(5))
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                self?.start()
            }
            return
        }
        retryDelay = .milliseconds(300)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        source.setEventHandler { [weak self, unowned source] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let events = source.data
                self.onChange()
                if events.contains(.delete) || events.contains(.rename) {
                    self.source?.cancel()
                    self.source = nil
                    self.start()
                }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        // The file appeared (e.g. a sidecar another program made): that is a change too.
        if wasMissing {
            wasMissing = false
            onChange()
        }
    }

    func stop() {
        stopped = true
        source?.cancel()
        source = nil
    }
}
