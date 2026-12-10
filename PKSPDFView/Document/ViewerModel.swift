import AppKit
import Observation
import PDFKit

/// State and behaviour for one PDF window.
@Observable
final class ViewerModel {
    // MARK: Observable state

    var viewMode: ViewMode = ViewerModel.defaultViewMode {
        didSet {
            applyViewMode()
            UserDefaults.standard.set(viewMode.rawValue, forKey: "viewMode")
        }
    }

    var markerEnabled = false {
        didSet {
            if markerEnabled { commentToolEnabled = false }
            pdfView.markerEnabled = markerEnabled || commentToolEnabled
        }
    }

    /// The comment tool: every text selection becomes a highlight and asks for a comment.
    var commentToolEnabled = false {
        didSet {
            if commentToolEnabled { markerEnabled = false }
            pdfView.markerEnabled = markerEnabled || commentToolEnabled
        }
    }

    /// Shown as a sheet while a comment is being written or edited.
    var commentRequest: CommentRequest?

    struct CommentRequest: Identifiable {
        let id = UUID()
        /// The highlighted text the comment is about.
        let quote: String
        let text: String
        let isNew: Bool
    }

    var markerColor: MarkerColor = MarkerColor(rawValue: UserDefaults.standard.string(forKey: "markerColor") ?? "") ?? .yellow {
        didSet { UserDefaults.standard.set(markerColor.rawValue, forKey: "markerColor") }
    }

    private(set) var pageIndex = 0
    private(set) var pageCount = 0
    private(set) var scale: CGFloat = 1
    private(set) var hasSyncTeX = false {
        didSet { if hasSyncTeX != oldValue { updateWindowSubtitle() } }
    }
    private(set) var toast: String?

    // Find
    var findVisible = false
    var findQuery = "" {
        didSet { if findQuery != oldValue { scheduleFind() } }
    }
    var findMatchCase = false {
        didSet { if findMatchCase != oldValue { scheduleFind(immediately: true) } }
    }
    private(set) var findMatchCount = 0
    /// Index of the current match in document order.
    private(set) var findCurrentIndex: Int?
    private(set) var findSearching = false
    /// The search stopped at `maxFindMatches`.
    private(set) var findCapped = false
    /// Incremented to ask the find field to take keyboard focus.
    private(set) var findFocusRequest = 0

    // MARK: Non-observable

    @ObservationIgnored let pdfView = MarkerPDFView()
    @ObservationIgnored private let commentOverlay = CommentOverlayProvider()
    /// What the open comment sheet edits: new highlights (not yet in the undo history) or an
    /// existing highlight.
    @ObservationIgnored private var commentTarget: CommentTarget?

    private enum CommentTarget {
        /// The documents are kept because `PDFPage.document` is weak: after a reload they are the
        /// only references to the old document (and the copy its lines may be measured on),
        /// needed to place the highlights in the new one.
        case new([(item: Placed, lines: [PDFSelection])], in: PDFDocument, layout: PDFDocument?)
        /// The anchor id finds the highlight again if the PDF is reloaded meanwhile.
        case existing(PDFAnnotation, anchorID: String?)
    }
    @ObservationIgnored weak var document: PDFFileDocument?
    @ObservationIgnored private(set) var pdf: PDFDocument?
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var syncTeXCache: (url: URL, date: Date, index: SyncTeXIndex)?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var syncFlashViews: [NSView] = []
    @ObservationIgnored private var changeFlashViews: [NSView] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Text lines of the shown document, kept for change detection on the next reload.
    @ObservationIgnored private var currentLines: [TextLine]?
    @ObservationIgnored private var findMatches: [PDFSelection] = []
    @ObservationIgnored private var findTask: Task<Void, Never>?
    /// Page texts of the shown document, extracted lazily for find.
    @ObservationIgnored private var pageTexts: [NSString?] = []
    /// A copy of `pdf` that is never displayed, for text geometry (see `MarkerPDFView.layoutDocument`).
    @ObservationIgnored private var layoutPDF: PDFDocument?
    @ObservationIgnored private var layoutTexts: [NSString?] = []
    /// SyncTeX anchors of the highlights, so they can be restored after a recompile.
    /// Keyed by annotation; the annotation is kept so the identifier stays unique.
    @ObservationIgnored private var anchors: [ObjectIdentifier: (annotation: PDFAnnotation, anchor: HighlightAnchor)] = [:]
    /// Anchors still being placed in the shown document (carried over if it is replaced again).
    @ObservationIgnored private var pendingAnchors: [HighlightAnchor]?
    /// Anchors that could not be placed in the shown document (e.g. their text is commented out
    /// for now). They stay in the sidecar and are tried again on every reload.
    @ObservationIgnored private var orphanAnchors: [HighlightAnchor] = []
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    /// What the sidecar holds as far as this window knows: the data it last read or wrote. A
    /// change to anything else was made outside (see `sidecarDidChange`).
    @ObservationIgnored private var sidecarData: Data?
    /// Annotations in the sidecar that are not highlights of this app; written back as they are.
    @ObservationIgnored private var sidecarUnmapped: Data?
    /// The sidecar on disk does not parse. It is left alone until there is something to save,
    /// and copied aside before it is overwritten.
    @ObservationIgnored private var sidecarUnparsed = false
    /// A reload's restore has not yet seen the new SyncTeX file (see `waitForFreshSyncTeX`).
    @ObservationIgnored private var restoreAwaitsSyncTeX = false

    private static var defaultViewMode: ViewMode {
        ViewMode(rawValue: UserDefaults.standard.string(forKey: "viewMode") ?? "") ?? .continuous
    }

    init() {
        configurePDFView()
    }

    private func configurePDFView() {
        pdfView.autoScales = true
        pdfView.displaysPageBreaks = true
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        applyViewMode()

        pdfView.onMarkSelection = { [weak self] in self?.mark($0) }
        pdfView.onInverseSearch = { [weak self] page, point in self?.inverseSearch(page: page, point: point) }
        pdfView.onRemoveHighlight = { [weak self] in self?.removeHighlight($0) }
        pdfView.onRecolorHighlight = { [weak self] in self?.recolor($0, to: $1) }
        pdfView.onCommentSelection = { [weak self] in self?.beginComment(on: $0) }
        pdfView.onEditComment = { [weak self] in self?.editComment($0) }
        pdfView.onRemoveComment = { [weak self] in self?.removeComment($0) }
        commentOverlay.onEdit = { [weak self] in self?.editComment($0) }
        commentOverlay.onRemove = { [weak self] in self?.removeComment($0) }
        commentOverlay.onRemoveHighlight = { [weak self] in self?.removeHighlight($0) }
        commentOverlay.layoutPage = { [weak self] in self?.pdfView.layoutPage($0) ?? $0 }
        pdfView.pageOverlayViewProvider = commentOverlay

        let center = NotificationCenter.default
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewDocumentChanged] {
            observers.append(center.addObserver(forName: name, object: pdfView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateViewState() }
            })
        }
    }

    /// Releases monitors and observers when the window's document closes.
    func tearDown() {
        saveViewport()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        pdfView.tearDown()
        toastTask?.cancel()
        findTask?.cancel()
        restoreTask?.cancel()
    }

    func fileDidMove(to url: URL) {
        let oldURL = fileURL
        fileURL = url
        syncTeXCache = nil
        hasSyncTeX = SyncTeXIndex.syncTeXURL(for: url) != nil
        guard let oldURL, oldURL != url else { return }
        // Move the sidecar along, rewritten so its relative IRIs fit the new place.
        let oldSidecar = HighlightStore.url(for: oldURL)
        let kept = sidecarAnchors()
        if !sidecarUnparsed, !kept.isEmpty || sidecarUnmapped != nil {
            if let data = HighlightStore.save(kept, unmapped: sidecarUnmapped, for: url, pageBox: {
                self.pdf?.page(at: $0)?.bounds(for: .mediaBox)
            }) {
                sidecarData = data
                try? FileManager.default.removeItem(at: oldSidecar)
            }
        } else if FileManager.default.fileExists(atPath: oldSidecar.path) {
            try? FileManager.default.moveItem(at: oldSidecar, to: HighlightStore.url(for: url))
        }
    }

    // MARK: Viewport memory

    /// Where a file was being read: the page point at the center of the view, and the zoom.
    struct SavedViewport: Codable {
        var page: Int
        var x: Double
        var y: Double
        var scale: Double
        var autoScales: Bool
        var date = Date()
    }

    private static let viewportsKey = "viewports"
    /// The saved viewport is applied once, when the window first appears, and not after the
    /// user (or a forward search) has already moved.
    @ObservationIgnored private var viewportRestorePending = true
    private static let maxSavedViewports = 200

    private func currentViewport() -> SavedViewport? {
        guard let pdf else { return nil }
        let center = CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
        guard let page = pdfView.page(for: center, nearest: true) else { return nil }
        let point = pdfView.convert(center, to: page)
        return SavedViewport(page: pdf.index(for: page), x: point.x, y: point.y,
                             scale: pdfView.scaleFactor, autoScales: pdfView.autoScales)
    }

    /// Remembers the viewport of this file (e.g. when its window closes).
    func saveViewport() {
        guard let fileURL, let viewport = currentViewport(),
              let data = try? JSONEncoder().encode(viewport) else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.viewportsKey) as? [String: Data] ?? [:]
        all[fileURL.path] = data
        if all.count > Self.maxSavedViewports {
            // Forget the least recently saved ones.
            let dated = all.compactMap { key, value in
                (try? JSONDecoder().decode(SavedViewport.self, from: value)).map { (key, $0.date) }
            }
            for (key, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(all.count - Self.maxSavedViewports) {
                all[key] = nil
            }
        }
        UserDefaults.standard.set(all, forKey: Self.viewportsKey)
    }

    /// Goes back to where this file was being read when it was last closed.
    func restoreViewport() {
        guard viewportRestorePending else { return }
        viewportRestorePending = false
        guard let fileURL, let pdf,
              let data = (UserDefaults.standard.dictionary(forKey: Self.viewportsKey) as? [String: Data])?[fileURL.path],
              let viewport = try? JSONDecoder().decode(SavedViewport.self, from: data),
              let page = pdf.page(at: min(max(viewport.page, 0), pdf.pageCount - 1))
        else { return }
        if viewport.autoScales {
            pdfView.autoScales = true
        } else {
            pdfView.autoScales = false
            pdfView.scaleFactor = viewport.scale
        }
        pdfView.go(to: page)
        pdfView.layoutDocumentView()
        // Scroll so the saved page point is at the center of the view again.
        guard let docView = pdfView.documentView, let clip = docView.enclosingScrollView?.contentView else { return }
        let center = CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
        let target = docView.convert(pdfView.convert(CGPoint(x: viewport.x, y: viewport.y), from: page), from: pdfView)
        let current = docView.convert(center, from: pdfView)
        let origin = CGPoint(x: clip.bounds.minX + target.x - current.x, y: clip.bounds.minY + target.y - current.y)
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        clip.enclosingScrollView?.reflectScrolledClipView(clip)
        updateViewState()
    }

    private func applyViewMode() {
        let page = pdfView.currentPage
        pdfView.displayMode = viewMode == .singlePage ? .singlePage : .singlePageContinuous
        if let page { pdfView.go(to: page) }
    }

    private func updateViewState() {
        if let pdf, let page = pdfView.currentPage {
            pageIndex = pdf.index(for: page)
        }
        pageCount = pdf?.pageCount ?? 0
        scale = pdfView.scaleFactor
    }

    // MARK: Loading

    /// Shows a (re)loaded document, keeping page, zoom and scroll position on reload. `layout`
    /// is a second copy of the same file that is never displayed; text is measured on it.
    func show(_ newPDF: PDFDocument, url: URL?, layout: PDFDocument? = nil) {
        fileURL = url
        let isReload = pdf != nil

        let savedPageIndex = pdf.flatMap { doc in pdfView.currentPage.map { doc.index(for: $0) } } ?? 0
        let savedAutoScales = pdfView.autoScales
        let savedScale = pdfView.scaleFactor
        let clipView = pdfView.documentView?.enclosingScrollView?.contentView
        let savedOrigin = clipView?.bounds.origin

        let oldLines = isReload ? (currentLines ?? pdf.map(Self.textLines(of:))) : nil
        let findAnchor = currentFindAnchor()
        currentLines = nil
        // Highlights to bring back: those of the replaced document, or, on first load, the sidecar's.
        var carriedAnchors: [HighlightAnchor]
        if isReload {
            let unanchored = anchorUnanchoredHighlights()
            carriedAnchors = sidecarAnchors()
            if unanchored > 0, hasSyncTeX {
                showToast(unanchored == 1 ? "Reloaded from disk — 1 highlight could not be kept"
                                          : "Reloaded from disk — \(unanchored) highlights could not be kept")
            }
        } else {
            carriedAnchors = []
            sidecarData = url.flatMap { try? Data(contentsOf: HighlightStore.url(for: $0)) }
            sidecarUnmapped = nil
            sidecarUnparsed = false
            if let url, let data = sidecarData {
                if let contents = HighlightStore.decode(data, for: url, pageBox: { newPDF.page(at: $0)?.bounds(for: .mediaBox) }) {
                    carriedAnchors = contents.anchors
                    sidecarUnmapped = contents.unmapped
                } else {
                    sidecarUnparsed = true
                    showToast("\(HighlightStore.url(for: url).lastPathComponent) is not valid; ignored")
                }
            }
        }
        let knownOrphans = Set(orphanAnchors.map(\.id))
        anchors = [:]
        orphanAnchors = []
        restoreTask?.cancel()

        PDFAnnotation.moveHighlightContentsToComments(in: newPDF)
        pdf = newPDF
        layoutPDF = layout.flatMap { $0.pageCount == newPDF.pageCount ? $0 : nil }
        layoutTexts = Array(repeating: nil, count: layoutPDF?.pageCount ?? 0)
        pdfView.layoutDocument = layoutPDF
        pdfView.document = newPDF

        if isReload {
            if savedAutoScales { pdfView.autoScales = true } else { pdfView.scaleFactor = savedScale }
            if let page = newPDF.page(at: min(savedPageIndex, newPDF.pageCount - 1)) {
                pdfView.go(to: page)
            }
            pdfView.layoutDocumentView()
            if let savedOrigin, let clip = pdfView.documentView?.enclosingScrollView?.contentView {
                clip.scroll(to: savedOrigin)
                clip.enclosingScrollView?.reflectScrolledClipView(clip)
            }
            document?.undoManager?.removeAllActions()
        }
        updateViewState()
        if let oldLines { flashChanges(from: oldLines, to: newPDF) }

        hasSyncTeX = url.flatMap(SyncTeXIndex.syncTeXURL(for:)) != nil
        Task { _ = await syncTeXIndex() } // warm the cache

        pageTexts = Array(repeating: nil, count: newPDF.pageCount)
        pendingAnchors = carriedAnchors
        restoreAwaitsSyncTeX = isReload
        restoreTask = Task {
            await restoreHighlights(carriedAnchors, into: newPDF, afterReload: isReload, knownOrphans: knownOrphans)
        }
        if findVisible, !findQuery.isEmpty {
            // Re-run the search on the new document, staying near the current match.
            runFind(from: findAnchor)
        } else {
            clearFindResults()
        }
    }

    func updateWindowSubtitle() {
        pdfView.window?.subtitle = hasSyncTeX ? "SyncTeX" : ""
    }

    // MARK: Change highlighting

    private struct TextLine: Hashable {
        let text: String
        var pageIndex = 0
        var range = NSRange()
        static func == (a: TextLine, b: TextLine) -> Bool { a.text == b.text }
        func hash(into hasher: inout Hasher) { hasher.combine(text) }
    }

    /// All non-blank text lines of the document, with their location.
    private static func textLines(of document: PDFDocument) -> [TextLine] {
        var lines: [TextLine] = []
        for pageIndex in 0..<document.pageCount {
            guard let string = document.page(at: pageIndex)?.string as NSString? else { continue }
            string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byLines) { sub, range, _, _ in
                guard let sub, !sub.allSatisfy(\.isWhitespace) else { return }
                lines.append(TextLine(text: sub, pageIndex: pageIndex, range: range))
            }
        }
        return lines
    }

    /// Briefly highlights the lines that are new or changed after a reload.
    private func flashChanges(from oldLines: [TextLine], to newPDF: PDFDocument) {
        let newLines = Self.textLines(of: newPDF)
        currentLines = newLines
        guard let inserted = Self.changedLines(old: oldLines, new: newLines) else { return }

        // Page-space rects of the changed lines.
        var changes: [(page: PDFPage, rect: CGRect)] = []
        for line in inserted {
            guard let page = newPDF.page(at: line.pageIndex),
                  let bounds = page.selection(for: line.range)?.bounds(for: page),
                  !bounds.isEmpty
            else { continue }
            changes.append((page, bounds))
        }
        dismissChangeHighlights(animated: false)

        // Kept highlights live in the page overlays, which follow scrolling and zooming; each
        // goes away when it is clicked.
        if UserDefaults.standard.bool(forKey: Self.keepChangeHighlightsKey) {
            commentOverlay.setChanges(changes)
            return
        }

        // PDFKit replaces its document view after a document swap; draw once that has happened.
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard pdf === newPDF else { return }
            pdfView.layoutDocumentView()
            guard let docView = pdfView.documentView else { return }
            let rects: [CGRect] = changes.compactMap { page, bounds in
                guard pdfView.displayMode != .singlePage || pdfView.currentPage == page else { return nil }
                return docView.convert(pdfView.convert(bounds, from: page), from: pdfView)
            }
            changeFlashViews = flash(rects, in: docView, style: .change, replacing: [])
        }
    }

    static let keepChangeHighlightsKey = "keepChangeHighlights"

    /// Lines of `new` that are not in `old`, or nil when there is nothing (sensible) to show.
    /// Only the region between the common prefix and suffix is diffed, and only if it is small:
    /// a full diff after a global change (e.g. a new font size) would stall the main thread.
    private static func changedLines(old: [TextLine], new: [TextLine]) -> [TextLine]? {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let oldMiddle = old[prefix..<(old.count - suffix)]
        let newMiddle = new[prefix..<(new.count - suffix)]
        guard !newMiddle.isEmpty, oldMiddle.count <= 1500, newMiddle.count <= 1500 else { return nil }

        let inserted = newMiddle.difference(from: oldMiddle).insertions.compactMap { change -> TextLine? in
            if case let .insert(_, element, _) = change { return element }
            return nil
        }
        // Nothing changed, or the document changed wholesale: don't highlight.
        return inserted.isEmpty || inserted.count > 300 ? nil : inserted
    }

    /// Removes the change highlights of the previous reload (kept ones and fading ones).
    func dismissChangeHighlights(animated: Bool = true) {
        commentOverlay.setChanges([])
        let views = changeFlashViews
        changeFlashViews = []
        guard !views.isEmpty else { return }
        guard animated else {
            views.forEach { $0.removeFromSuperview() }
            return
        }
        Task {
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                views.forEach { $0.animator().alphaValue = 0 }
            }
            views.forEach { $0.removeFromSuperview() }
        }
    }

    // MARK: Navigation & zoom

    func goToPage(_ index: Int) {
        guard let page = pdf?.page(at: max(0, min(index, (pdf?.pageCount ?? 1) - 1))) else { return }
        pdfView.go(to: page)
    }

    func nextPage() { pdfView.goToNextPage(nil) }
    func previousPage() { pdfView.goToPreviousPage(nil) }
    func firstPage() { pdfView.goToFirstPage(nil) }
    func lastPage() { pdfView.goToLastPage(nil) }

    func zoomIn() { pdfView.zoomIn(nil) }
    func zoomOut() { pdfView.zoomOut(nil) }
    func actualSize() { pdfView.autoScales = false; pdfView.scaleFactor = 1 }
    func zoomToFit() { pdfView.autoScales = true }

    func printDocument() {
        guard let window = pdfView.window else { return }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        guard let operation = pdfView.document?.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true)
        else { return }
        operation.jobTitle = document?.displayName ?? "PDF"
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // MARK: Find

    func showFind() {
        if !findVisible { findVisible = true }
        findFocusRequest += 1
        if !findQuery.isEmpty, findMatches.isEmpty { scheduleFind(immediately: true) }
    }

    func hideFind() {
        findVisible = false
        findTask?.cancel()
        clearFindResults()
        pdfView.window?.makeFirstResponder(pdfView)
    }

    /// Searches for the selected text (⌘E).
    func useSelectionForFind() {
        guard let text = pdfView.currentSelection?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        findVisible = true
        findQuery = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        scheduleFind(immediately: true)
    }

    func findNext() { stepFind(by: 1) }
    func findPrevious() { stepFind(by: -1) }

    private func stepFind(by delta: Int) {
        if !findVisible || findQuery.isEmpty { showFind(); return }
        guard !findMatches.isEmpty else {
            if !findSearching { NSSound.beep() }
            return
        }
        let count = findMatches.count
        let current = findCurrentIndex ?? (delta > 0 ? -1 : 0)
        selectFindMatch(((current + delta) % count + count) % count)
    }

    private func scheduleFind(immediately: Bool = false) {
        findTask?.cancel()
        guard !findQuery.isEmpty else {
            clearFindResults()
            return
        }
        if immediately {
            runFind()
            return
        }
        findTask = Task {
            // Wait for a pause in typing.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            runFind()
        }
    }

    private func clearFindResults() {
        if findCurrentIndex != nil { pdfView.clearSelection() }
        findMatches = []
        findMatchCount = 0
        findCapped = false
        findCurrentIndex = nil
        findSearching = false
        pdfView.highlightedSelections = nil
    }

    /// Stop collecting after this many matches (e.g. a one-letter query in a long document).
    static let maxFindMatches = 1000

    private struct FindMatch {
        let pageIndex: Int
        let location: Int
        let selection: PDFSelection
    }

    /// Page index and character offset of the current match, if any.
    private func currentFindAnchor() -> (page: Int, location: Int)? {
        guard let pdf, let i = findCurrentIndex, findMatches.indices.contains(i),
              let page = findMatches[i].pages.first else { return nil }
        let index = pdf.index(for: page)
        guard index != NSNotFound else { return nil }
        return (index, findMatches[i].range(at: 0, on: page).location)
    }

    /// Searches page by page, starting at `anchor` (default: the visible page) and wrapping
    /// around, yielding between pages so typing stays responsive. Whitespace in the query matches
    /// any whitespace, including line breaks. The first match at or after the anchor becomes current.
    private func runFind(from anchor: (page: Int, location: Int)? = nil) {
        findTask?.cancel()
        let words = findQuery.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard let pdf, pdf.pageCount > 0, !words.isEmpty,
              let regex = try? NSRegularExpression(pattern: words.joined(separator: #"\s+"#),
                                                   options: findMatchCase ? [] : [.caseInsensitive])
        else { return clearFindResults() }

        let start = anchor ?? (pdfView.currentPage.map { pdf.index(for: $0) } ?? 0, 0)
        let pageOrder = Array(start.page..<pdf.pageCount) + Array(0..<start.page)

        clearFindResults()
        findSearching = true
        findTask = Task {
            var found: [FindMatch] = []
            var current: PDFSelection?
            var lastPublish = ContinuousClock.now
            var capped = false
            for pageIndex in pageOrder {
                guard !Task.isCancelled, self.pdf === pdf else { return }
                guard let page = pdf.page(at: pageIndex) else { continue }
                let text = pageText(pageIndex, of: pdf)
                for result in regex.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
                    guard let selection = page.selection(for: result.range) else { continue }
                    selection.color = .findHighlightColor
                    found.append(FindMatch(pageIndex: pageIndex, location: result.range.location, selection: selection))
                    if current == nil, pageIndex != start.page || result.range.location >= start.location {
                        current = selection
                    }
                }
                if found.count >= Self.maxFindMatches { capped = true; break }
                // Show progress (and jump to the first hit) without redrawing for every page.
                if current != nil, findCurrentIndex == nil || ContinuousClock.now - lastPublish > .milliseconds(300) {
                    publishFindMatches(found, current: current)
                    lastPublish = .now
                }
                await Task.yield()
            }
            guard !Task.isCancelled, self.pdf === pdf else { return }
            findSearching = false
            findCapped = capped
            publishFindMatches(found, current: current ?? found.first?.selection)
        }
    }

    private func publishFindMatches(_ found: [FindMatch], current: PDFSelection?) {
        let previous = findMatches
        let sorted = found.sorted { ($0.pageIndex, $0.location) < ($1.pageIndex, $1.location) }
        findMatches = sorted.map(\.selection)
        findMatchCount = findMatches.count
        // Sorting moves the current match's index; only scroll when the match itself changes.
        let index = current.flatMap { current in findMatches.firstIndex { $0 === current } }
        let changed = index.map { findMatches[$0] } !== findCurrentIndex.map { previous[$0] }
        findCurrentIndex = index
        if changed, let index { selectFindMatch(index) } else { updateFindHighlights() }
    }

    /// All matches in the find colour, the current one in a stronger orange on top.
    private func updateFindHighlights() {
        guard !findMatches.isEmpty else {
            pdfView.highlightedSelections = nil
            return
        }
        var selections = findMatches
        if let i = findCurrentIndex, findMatches.indices.contains(i),
           let current = findMatches[i].copy() as? PDFSelection {
            current.color = NSColor.systemOrange.withAlphaComponent(0.75)
            selections.remove(at: i)
            selections.append(current)
        }
        pdfView.highlightedSelections = selections
    }

    private func selectFindMatch(_ index: Int) {
        guard findMatches.indices.contains(index) else { return }
        findCurrentIndex = index
        let selection = findMatches[index]
        updateFindHighlights()
        // Also select it, so ⇧⌘H highlights it and ⌘C copies it.
        pdfView.setCurrentSelection(selection, animate: false)
        if let page = selection.pages.first {
            scrollToReveal(selection.bounds(for: page), on: page)
        }
    }

    /// Scrolls `rect` (page space) into view, centring it if it isn't visible. Returns the
    /// document view the rect was revealed in.
    @discardableResult
    private func scrollToReveal(_ rect: CGRect, on page: PDFPage) -> NSView? {
        if pdfView.currentPage != page, pdfView.displayMode == .singlePage {
            pdfView.go(to: page)
        }
        pdfView.layoutDocumentView()
        guard let docView = pdfView.documentView else { return nil }
        let target = docView.convert(pdfView.convert(rect, from: page), from: pdfView)
        if !docView.visibleRect.insetBy(dx: 0, dy: 20).contains(target) {
            let slackY = max(0, (docView.visibleRect.height - target.height) / 2)
            let slackX = max(0, (docView.visibleRect.width - target.width) / 2)
            docView.scrollToVisible(target.insetBy(dx: -slackX, dy: -slackY))
        }
        updateViewState()
        return docView
    }

    private func pageText(_ index: Int, of pdf: PDFDocument) -> NSString {
        let isLayout = pdf === layoutPDF
        let cache = isLayout ? layoutTexts : pageTexts
        if index < cache.count, let text = cache[index] { return text }
        let text = (pdf.page(at: index)?.string ?? "") as NSString
        if isLayout {
            if index < layoutTexts.count { layoutTexts[index] = text }
        } else if index < pageTexts.count {
            pageTexts[index] = text
        }
        return text
    }

    /// The copy of `doc` to measure text on: its never displayed twin, if it is the shown document.
    private func layoutDocument(for doc: PDFDocument) -> PDFDocument {
        doc === pdf ? (layoutPDF ?? doc) : doc
    }

    /// The page the lines of a highlight were measured on (perhaps of `layoutPDF`).
    private static func linePage(of lines: [PDFSelection], else page: PDFPage) -> PDFPage {
        lines.first?.pages.first ?? page
    }

    // MARK: Text marker

    func markCurrentSelection() {
        guard let selection = pdfView.currentSelection, !(selection.string ?? "").isEmpty else {
            showToast("Select some text to highlight")
            return
        }
        highlight(selection)   // a plain highlight, even with the comment tool on
        pdfView.clearSelection()
    }

    private struct Placed {
        let page: PDFPage
        let annotation: PDFAnnotation
    }

    func mark(_ selection: PDFSelection) {
        if commentToolEnabled {
            beginComment(on: selection)
        } else {
            highlight(selection)
        }
    }

    private func highlight(_ selection: PDFSelection) {
        let placed = highlights(for: selection)
        guard !placed.isEmpty else { return }
        add(placed.map(\.item), actionName: "Highlight")
        anchorNewHighlights(placed)
    }

    /// New highlight annotations (one per page) for `selection`, not yet added to the pages.
    private func highlights(for selection: PDFSelection) -> [(item: Placed, lines: [PDFSelection])] {
        let lines = HighlightAnchoring.lines(of: selection)
        let color = markerColor.highlightColor
        var placed: [(item: Placed, lines: [PDFSelection])] = []
        for page in selection.pages {
            let pageLines = lines.filter { $0.pages.contains(page) }
            guard let annotation = HighlightAnchoring.makeAnnotation(lines: pageLines, on: page, color: color)
            else { continue }
            // The selection may be measured on `layoutPDF`; the highlight goes on the shown page.
            placed.append((Placed(page: pdfView.shownPage(page), annotation: annotation), pageLines))
        }
        return placed
    }

    // MARK: Comments

    func commentOnCurrentSelection() {
        guard let selection = pdfView.currentSelection,
              !(selection.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast("Select some text to comment on")
            return
        }
        beginComment(on: selection)
        pdfView.clearSelection()
    }

    /// Highlights `selection` and asks for a comment. The highlight is shown meanwhile, but
    /// enters the document (and the undo history) only when the comment is saved.
    func beginComment(on selection: PDFSelection) {
        guard commentRequest == nil, let pdf else { return }
        let placed = highlights(for: selection)
        guard !placed.isEmpty else { return }
        for (item, _) in placed { item.page.addAnnotation(item.annotation) }
        commentTarget = .new(placed, in: pdf, layout: layoutPDF)
        commentRequest = CommentRequest(quote: selection.string ?? "", text: "", isNew: true)
    }

    func editComment(_ annotation: PDFAnnotation) {
        guard commentRequest == nil else { return }
        commentTarget = .existing(annotation, anchorID: anchors[ObjectIdentifier(annotation)]?.anchor.id)
        commentRequest = CommentRequest(quote: HighlightAnchoring.text(of: annotation),
                                        text: annotation.comment ?? "", isNew: false)
    }

    /// Saves the comment from the sheet. An empty comment leaves a plain highlight.
    func finishComment(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = commentTarget
        commentTarget = nil
        commentRequest = nil
        switch target {
        case .new(var placed, let old, _):
            for (item, _) in placed { item.page.removeAnnotation(item.annotation) }
            guard let pdf else { return }
            if old !== pdf {
                placed = carryOver(placed, from: old, into: pdf)
            }
            guard !placed.isEmpty else {
                showToast("The document was reloaded and the text is gone")
                return
            }
            placed[0].item.annotation.comment = text.isEmpty ? nil : text
            add(placed.map(\.item), actionName: text.isEmpty ? "Highlight" : "Highlight with Comment")
            anchorNewHighlights(placed)
        case .existing(var annotation, let anchorID):
            if annotation.page?.document !== pdf {
                // Reloaded meanwhile: the restored copy of the highlight has the same anchor id.
                guard let anchorID, let current = anchors.values.first(where: { $0.anchor.id == anchorID })?.annotation
                else { return }
                annotation = current
            }
            if (annotation.comment ?? "") != text { setComment(of: annotation, to: text.isEmpty ? nil : text) }
        case nil:
            break
        }
    }

    /// New highlights made on a document that has since been reloaded, placed again in `pdf`
    /// by their text (near the same page).
    private func carryOver(_ placed: [(item: Placed, lines: [PDFSelection])], from old: PDFDocument,
                           into pdf: PDFDocument) -> [(item: Placed, lines: [PDFSelection])] {
        let sources = HighlightAnchoring.SourceCache()
        let layout = layoutDocument(for: pdf)
        return placed.compactMap { item, lines in
            let linePage = Self.linePage(of: lines, else: item.page)
            guard let anchor = HighlightAnchoring.anchor(
                    text: lines.compactMap(\.string).joined(separator: " "),
                    range: HighlightAnchoring.textRange(of: lines, on: linePage),
                    lineRects: lines.map { $0.bounds(for: linePage) }, on: linePage,
                    pageIndex: old.index(for: item.page), color: item.annotation.color, index: nil, sources: sources),
                  let placement = HighlightAnchoring.place(anchor, in: layout, index: nil, sources: sources,
                                                           pageText: { self.pageText($0, of: layout) }),
                  let layoutPage = layout.page(at: placement.pageIndex),
                  let page = pdf.page(at: placement.pageIndex)
            else { return nil }
            let newLines = HighlightAnchoring.lines(of: placement.selection)
            guard let annotation = HighlightAnchoring.makeAnnotation(lines: newLines, on: layoutPage, color: anchor.nsColor)
            else { return nil }
            return (Placed(page: page, annotation: annotation), newLines)
        }
    }

    /// Closes the sheet without saving; a highlight made for the comment is taken away again.
    func cancelComment() {
        if case .new(let placed, _, _) = commentTarget {
            for (item, _) in placed { item.page.removeAnnotation(item.annotation) }
        }
        commentTarget = nil
        commentRequest = nil
    }

    func removeComment(_ annotation: PDFAnnotation) {
        setComment(of: annotation, to: nil)
    }

    private func setComment(of annotation: PDFAnnotation, to text: String?) {
        let previous = annotation.comment
        annotation.comment = text
        annotation.modificationDate = Date()
        undoManager?.registerUndo(withTarget: self) { model in
            model.setComment(of: annotation, to: previous)
        }
        undoManager?.setActionName(text == nil ? "Remove Comment" : "Edit Comment")
        highlightsChanged()
    }

    func removeHighlight(_ annotation: PDFAnnotation) {
        guard let page = annotation.page else { return }
        remove([Placed(page: page, annotation: annotation)], actionName: "Remove Highlight")
    }

    func recolor(_ annotation: PDFAnnotation, to color: MarkerColor) {
        setColor(of: annotation, to: color.highlightColor)
    }

    private func setColor(of annotation: PDFAnnotation, to color: NSColor) {
        let previous = MarkerColor.highlightColor(from: annotation.color)
        annotation.color = color
        highlightsChanged()
        undoManager?.registerUndo(withTarget: self) { model in
            model.setColor(of: annotation, to: previous)
        }
        undoManager?.setActionName("Change Highlight Color")
    }

    private func add(_ items: [Placed], actionName: String) {
        for item in items { item.page.addAnnotation(item.annotation) }
        highlightsChanged()
        undoManager?.registerUndo(withTarget: self) { model in
            model.remove(items, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    private func remove(_ items: [Placed], actionName: String) {
        for item in items { item.page.removeAnnotation(item.annotation) }
        highlightsChanged()
        undoManager?.registerUndo(withTarget: self) { model in
            model.add(items, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    private var undoManager: UndoManager? { document?.undoManager }

    // MARK: Highlights across recompiles

    /// Anchors of the highlights currently in the document, with their current colors.
    private func liveAnchors() -> [HighlightAnchor] {
        guard let pdf else { return [] }
        var result: [HighlightAnchor] = []
        for i in 0..<pdf.pageCount {
            for annotation in pdf.page(at: i)?.annotations ?? [] {
                guard var anchor = anchors[ObjectIdentifier(annotation)]?.anchor else { continue }
                anchor.color = HighlightAnchor.components(of: annotation.color)
                anchor.comment = annotation.comment
                result.append(anchor)
            }
        }
        return result
    }

    /// Everything the sidecar holds: the placed highlights, those still being placed and those
    /// that could not be placed.
    private func sidecarAnchors() -> [HighlightAnchor] {
        (pendingAnchors ?? []) + liveAnchors() + orphanAnchors
    }

    /// Anchors the highlights of the shown document that have none yet (made just before a
    /// reload, while their anchoring was still running), using the SyncTeX data at hand.
    /// Returns how many could not be anchored.
    private func anchorUnanchoredHighlights() -> Int {
        guard hasSyncTeX, let pdf else { return 0 }
        let layout = layoutDocument(for: pdf)
        let sources = HighlightAnchoring.SourceCache()
        let draft = commentDraftAnnotations
        var failed = 0
        for i in 0..<pdf.pageCount {
            guard let page = pdf.page(at: i) else { continue }
            for annotation in page.annotations where HighlightAnchoring.isHighlight(annotation)
                && anchors[ObjectIdentifier(annotation)] == nil && !draft.contains(ObjectIdentifier(annotation)) {
                if let anchor = HighlightAnchoring.anchor(for: annotation, on: layout.page(at: i) ?? page, pageIndex: i,
                                                          index: syncTeXCache?.index, sources: sources) {
                    anchors[ObjectIdentifier(annotation)] = (annotation, anchor)
                } else {
                    failed += 1
                }
            }
        }
        return failed
    }

    /// The temporary highlights shown under an open comment sheet for a new comment.
    private var commentDraftAnnotations: Set<ObjectIdentifier> {
        guard case .new(let placed, _, _) = commentTarget else { return [] }
        return Set(placed.map { ObjectIdentifier($0.item.annotation) })
    }

    private func highlightsChanged() {
        saveHighlights()
        commentOverlay.refresh()
    }

    /// Writes the sidecar file. Only for LaTeX output (with SyncTeX data): highlights in other
    /// PDFs live in the PDF itself, which nothing else rewrites.
    private func saveHighlights() {
        guard let fileURL, hasSyncTeX, let pdf else { return }
        let anchors = sidecarAnchors()
        let sidecar = HighlightStore.url(for: fileURL)
        let exists = { FileManager.default.fileExists(atPath: sidecar.path) }
        if sidecarUnparsed {
            // Nothing of ours to write: leave the file to whoever repairs it.
            if anchors.isEmpty { return }
            let copy = sidecar.appendingPathExtension("invalid")
            try? FileManager.default.removeItem(at: copy)
            guard (try? FileManager.default.copyItem(at: sidecar, to: copy)) != nil || !exists() else { return }
            sidecarUnparsed = false
            showToast("Kept the invalid sidecar as \(copy.lastPathComponent)")
        }
        let data = HighlightStore.save(anchors, unmapped: sidecarUnmapped, for: fileURL) {
            pdf.page(at: $0)?.bounds(for: .mediaBox)
        }
        // A failed write leaves the old file: keep what is known about it, or its next change
        // event would pass for another program's edit.
        if data != nil || !exists() { sidecarData = data }
    }

    /// The sidecar changed on disk. If another program changed it (e.g. an editor or an LLM),
    /// its highlights replace the shown ones. A missing file or one that does not parse (still
    /// being written, or broken) is ignored, so no highlight is lost by accident.
    func sidecarDidChange() {
        guard let fileURL, hasSyncTeX, let pdf,
              let data = try? Data(contentsOf: HighlightStore.url(for: fileURL)), data != sidecarData
        else { return }
        sidecarData = data
        guard let contents = HighlightStore.decode(data, for: fileURL, pageBox: { pdf.page(at: $0)?.bounds(for: .mediaBox) })
        else {
            sidecarUnparsed = true
            showToast("\(HighlightStore.url(for: fileURL).lastPathComponent) is not valid; ignored")
            return
        }
        sidecarUnparsed = false
        sidecarUnmapped = contents.unmapped
        let loaded = contents.anchors
        // Take away the highlights the sidecar held; highlights still being anchored stay.
        for (annotation, _) in anchors.values { annotation.page?.removeAnnotation(annotation) }
        let knownOrphans = Set(orphanAnchors.map(\.id))
        anchors = [:]
        orphanAnchors = []
        restoreTask?.cancel()
        document?.undoManager?.removeAllActions()
        // The PDF may hold the old highlights too (autosave); write it again.
        document?.updateChangeCount(.changeDone)
        pendingAnchors = loaded
        commentOverlay.refresh()
        restoreTask = Task {
            // If this replaces a reload's restore, the new SyncTeX file may still be on its way.
            await restoreHighlights(loaded, into: pdf, afterReload: restoreAwaitsSyncTeX, knownOrphans: knownOrphans)
        }
    }

    private func anchorNewHighlights(_ placed: [(item: Placed, lines: [PDFSelection])]) {
        guard hasSyncTeX, let pdf else { return }
        Task {
            let index = await syncTeXIndex()
            guard self.pdf === pdf else { return }
            let sources = HighlightAnchoring.SourceCache()
            for (item, lines) in placed {
                let linePage = Self.linePage(of: lines, else: item.page)
                let rects = lines.map { $0.bounds(for: linePage) }
                guard let anchor = HighlightAnchoring.anchor(
                    text: lines.compactMap(\.string).joined(separator: " "),
                    range: HighlightAnchoring.textRange(of: lines, on: linePage), lineRects: rects,
                    on: linePage, pageIndex: pdf.index(for: item.page), color: item.annotation.color,
                    index: index, sources: sources)
                else { continue }
                anchors[ObjectIdentifier(item.annotation)] = (item.annotation, anchor)
            }
            saveHighlights()
        }
    }

    /// Puts `carried` highlights into `newPDF` (adopting highlights it already has at the same
    /// place) and anchors the highlights of `newPDF` that have no anchor yet.
    /// `knownOrphans` are the ids of anchors that could not be placed in the previous document
    /// either; losing them again is not reported.
    private func restoreHighlights(_ carried: [HighlightAnchor], into newPDF: PDFDocument, afterReload: Bool,
                                   knownOrphans: Set<String>) async {
        defer {
            // Not LaTeX output: keep the anchors for the sidecar. A cancelled restore was replaced
            // by a newer one (a reload or a changed sidecar), which owns `pendingAnchors` now.
            if !Task.isCancelled, pdf === newPDF, let pending = pendingAnchors {
                orphanAnchors += pending
                pendingAnchors = nil
            }
        }
        guard hasSyncTeX else { return }
        // LaTeX writes the .synctex file after the PDF; wait for it, or forward search would use
        // the previous build's positions.
        if afterReload { await waitForFreshSyncTeX() }
        let index = await syncTeXIndex()
        guard !Task.isCancelled, pdf === newPDF else { return }
        restoreAwaitsSyncTeX = false

        // Text is found and measured on the never displayed copy; highlights go on `newPDF`.
        let layout = layoutDocument(for: newPDF)
        let sources = HighlightAnchoring.SourceCache()
        let draft = commentDraftAnnotations
        var unplaced: [HighlightAnchor] = []
        for anchor in carried {
            guard let placement = HighlightAnchoring.place(anchor, in: layout, index: index, sources: sources,
                                                           pageText: { self.pageText($0, of: layout) }),
                  let layoutPage = layout.page(at: placement.pageIndex),
                  let page = newPDF.page(at: placement.pageIndex)
            else { unplaced.append(anchor); continue }
            let target = placement.selection.bounds(for: layoutPage)
            if let existing = page.annotations.first(where: { candidate in
                HighlightAnchoring.isHighlight(candidate) && anchors[ObjectIdentifier(candidate)] == nil
                    && !draft.contains(ObjectIdentifier(candidate))
                    && candidate.bounds.intersection(target).height > target.height * 0.5
            }) {
                if (existing.comment ?? "").isEmpty { existing.comment = anchor.comment }
                anchors[ObjectIdentifier(existing)] = (existing, placement.anchor)
                continue
            }
            guard let annotation = HighlightAnchoring.makeAnnotation(
                lines: HighlightAnchoring.lines(of: placement.selection), on: layoutPage, color: anchor.nsColor)
            else { unplaced.append(anchor); continue }
            annotation.comment = anchor.comment
            page.addAnnotation(annotation)
            anchors[ObjectIdentifier(annotation)] = (annotation, placement.anchor)
        }

        // Highlights saved in the PDF itself, or made with another app.
        for i in 0..<newPDF.pageCount {
            guard let page = newPDF.page(at: i) else { continue }
            for annotation in page.annotations where HighlightAnchoring.isHighlight(annotation)
                && anchors[ObjectIdentifier(annotation)] == nil && !draft.contains(ObjectIdentifier(annotation)) {
                if let anchor = HighlightAnchoring.anchor(for: annotation, on: layout.page(at: i) ?? page, pageIndex: i,
                                                          index: index, sources: sources) {
                    anchors[ObjectIdentifier(annotation)] = (annotation, anchor)
                }
            }
        }
        pendingAnchors = nil
        orphanAnchors = unplaced
        highlightsChanged()
        let lost = unplaced.filter { !knownOrphans.contains($0.id) }.count
        if lost > 0 {
            showToast(lost == 1 ? "1 highlight could not be placed; it comes back when its text does"
                                : "\(lost) highlights could not be placed; they come back when their text does")
        }
    }

    /// Waits (up to 3 s) until the .synctex file is at least as new as the PDF.
    private func waitForFreshSyncTeX() async {
        guard let fileURL else { return }
        func date(_ url: URL?) -> Date? {
            url.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        }
        for _ in 0..<15 {
            if let pdfDate = date(fileURL), let syncDate = date(SyncTeXIndex.syncTeXURL(for: fileURL)),
               syncDate >= pdfDate.addingTimeInterval(-0.5) { return }
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
        }
    }

    // MARK: SyncTeX

    /// Loads (and caches) the SyncTeX index, re-parsing when the file changed on disk.
    func syncTeXIndex() async -> SyncTeXIndex? {
        guard let fileURL, let url = SyncTeXIndex.syncTeXURL(for: fileURL) else {
            hasSyncTeX = false
            return nil
        }
        hasSyncTeX = true
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let cache = syncTeXCache, cache.url == url, cache.date == date {
            return cache.index
        }
        do {
            let index = try await Self.parseSyncTeX(at: url)
            syncTeXCache = (url, date, index)
            return index
        } catch {
            showToast("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    @concurrent
    private static func parseSyncTeX(at url: URL) async throws -> SyncTeXIndex {
        try SyncTeXIndex.load(from: url)
    }

    /// Source → PDF: scrolls to and flashes the typeset location of `file:line`.
    func forwardSearch(file: String, line: Int) async {
        viewportRestorePending = false
        guard let index = await syncTeXIndex() else {
            showToast("No SyncTeX data found next to this PDF")
            return
        }
        guard let location = index.pdfLocation(file: file, line: line),
              let page = pdf?.page(at: location.pageIndex) else {
            showToast("No match for \((file as NSString).lastPathComponent):\(line)")
            return
        }
        let media = page.bounds(for: .mediaBox)
        let rects = location.rects.map { r in
            CGRect(x: media.minX + r.minX, y: media.maxY - r.maxY, width: r.width, height: r.height)
        }
        reveal(rects, on: page)
    }

    /// PDF → source: opens the editor at the source line under `point` (page space).
    func inverseSearch(page: PDFPage, point: CGPoint) {
        guard let pdf else { return }
        let pageIndex = pdf.index(for: page)
        let media = page.bounds(for: .mediaBox)
        let syncPoint = CGPoint(x: point.x - media.minX, y: media.maxY - point.y)
        Task {
            guard let index = await syncTeXIndex() else {
                showToast("No SyncTeX data found next to this PDF")
                return
            }
            guard let location = index.sourceLocation(pageIndex: pageIndex, point: syncPoint) else {
                showToast("No source location here")
                return
            }
            guard FileManager.default.fileExists(atPath: location.file) else {
                showToast("Source file not found: \(location.file)")
                return
            }
            do {
                try await EditorLauncher.open(file: location.file, line: location.line)
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private func reveal(_ rects: [CGRect], on page: PDFPage) {
        guard let first = rects.first, let docView = scrollToReveal(first, on: page) else { return }
        let viewRects = rects.map { docView.convert(pdfView.convert($0, from: page), from: pdfView) }
        syncFlashViews = flash(viewRects, in: docView, style: .sync, replacing: syncFlashViews)
    }

    private func flash(_ rects: [CGRect], in container: NSView,
                       style: SyncFlashView.Style, replacing previous: [NSView]) -> [NSView] {
        previous.forEach { $0.removeFromSuperview() }
        let views = rects.map { rect in
            let view = SyncFlashView(frame: rect.insetBy(dx: -3, dy: -2), style: style)
            container.addSubview(view)
            return view
        }
        Task {
            try? await Task.sleep(for: .seconds(0.45))
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.55
                views.forEach { $0.animator().alphaValue = 0 }
            }
            views.forEach { $0.removeFromSuperview() }
        }
        return views
    }

    // MARK: Toast

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }
}

/// Translucent marker shown at a forward-search target (red) or at changed text (subtle pink, dashed).
final class SyncFlashView: NSView {
    enum Style { case sync, change }

    private let style: Style
    private let shape = CAShapeLayer()

    init(frame: NSRect, style: Style) {
        self.style = style
        super.init(frame: frame)
        wantsLayer = true
        switch style {
        case .sync:
            layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
            layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor
            layer?.borderWidth = 1.5
            layer?.cornerRadius = 3
        case .change:
            let pink = NSColor(srgbRed: 1.0, green: 0.42, blue: 0.62, alpha: 1)
            shape.fillColor = pink.withAlphaComponent(0.10).cgColor
            shape.strokeColor = pink.withAlphaComponent(0.65).cgColor
            shape.lineWidth = 1
            shape.lineDashPattern = [4, 3]
            layer?.addSublayer(shape)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        guard style == .change else { return }
        shape.frame = bounds
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = min(5, rect.height / 2)
        shape.path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
