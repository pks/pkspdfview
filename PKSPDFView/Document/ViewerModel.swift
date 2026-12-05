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
        didSet { pdfView.markerEnabled = markerEnabled }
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
    @ObservationIgnored weak var document: PDFFileDocument?
    @ObservationIgnored private(set) var pdf: PDFDocument?
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var syncTeXCache: (url: URL, date: Date, index: SyncTeXIndex)?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var syncFlashViews: [NSView] = []
    @ObservationIgnored private var changeFlashViews: [NSView] = []
    /// Page index and zoom the persistent change highlights were drawn for.
    @ObservationIgnored private var changeHighlightContext: (pageIndex: Int, scale: CGFloat, mode: PDFDisplayMode)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Text lines of the shown document, kept for change detection on the next reload.
    @ObservationIgnored private var currentLines: [TextLine]?
    @ObservationIgnored private var findMatches: [PDFSelection] = []
    @ObservationIgnored private var findTask: Task<Void, Never>?
    /// Page texts of the shown document, extracted lazily for find.
    @ObservationIgnored private var pageTexts: [NSString?] = []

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
        pdfView.onMouseDown = { [weak self] in self?.dismissChangeHighlights() }
        pdfView.onInverseSearch = { [weak self] page, point in self?.inverseSearch(page: page, point: point) }
        pdfView.onRemoveHighlight = { [weak self] in self?.removeHighlight($0) }
        pdfView.onRecolorHighlight = { [weak self] in self?.recolor($0, to: $1) }

        let center = NotificationCenter.default
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewDocumentChanged] {
            observers.append(center.addObserver(forName: name, object: pdfView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateViewState() }
            })
        }
    }

    /// Releases monitors and observers when the window's document closes.
    func tearDown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        pdfView.tearDown()
        toastTask?.cancel()
        findTask?.cancel()
    }

    func fileDidMove(to url: URL) {
        fileURL = url
        syncTeXCache = nil
        hasSyncTeX = SyncTeXIndex.syncTeXURL(for: url) != nil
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

        // Persistent change highlights are positioned for one layout; clear them when it changes.
        if let context = changeHighlightContext,
           abs(context.scale - pdfView.scaleFactor) > 0.001
            || context.mode != pdfView.displayMode
            || (pdfView.displayMode == .singlePage && context.pageIndex != pageIndex) {
            dismissChangeHighlights()
        }
    }

    // MARK: Loading

    /// Shows a (re)loaded document, keeping page, zoom and scroll position on reload.
    func show(_ newPDF: PDFDocument, url: URL?) {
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

        pdf = newPDF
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

        // PDFKit replaces its document view after a document swap; draw once that has happened.
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard pdf === newPDF else { return }
            pdfView.layoutDocumentView()
            guard let docView = pdfView.documentView else { return }
            let rects: [CGRect] = inserted.compactMap { line in
                guard let page = newPDF.page(at: line.pageIndex),
                      pdfView.displayMode != .singlePage || pdfView.currentPage == page,
                      let bounds = page.selection(for: line.range)?.bounds(for: page),
                      !bounds.isEmpty
                else { return nil }
                return docView.convert(pdfView.convert(bounds, from: page), from: pdfView)
            }
            let persistent = UserDefaults.standard.bool(forKey: Self.keepChangeHighlightsKey)
            dismissChangeHighlights(animated: false)
            changeFlashViews = flash(rects, in: docView, style: .change, replacing: [], persistent: persistent)
            if persistent, !rects.isEmpty {
                changeHighlightContext = (pageIndex, pdfView.scaleFactor, pdfView.displayMode)
            }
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

    /// Fades out the change highlights (used when they are persistent).
    func dismissChangeHighlights(animated: Bool = true) {
        changeHighlightContext = nil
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
        if index < pageTexts.count, let text = pageTexts[index] { return text }
        let text = (pdf.page(at: index)?.string ?? "") as NSString
        if index < pageTexts.count { pageTexts[index] = text }
        return text
    }

    // MARK: Text marker

    func markCurrentSelection() {
        guard let selection = pdfView.currentSelection, !(selection.string ?? "").isEmpty else {
            showToast("Select some text to highlight")
            return
        }
        mark(selection)
        pdfView.clearSelection()
    }

    private struct Placed {
        let page: PDFPage
        let annotation: PDFAnnotation
    }

    func mark(_ selection: PDFSelection) {
        let lines = selection.selectionsByLine()
        var placed: [Placed] = []
        for page in selection.pages {
            let rects = lines
                .filter { $0.pages.contains(page) }
                .map { $0.bounds(for: page) }
                .filter { $0.width > 0.5 && $0.height > 0.5 }
                .map(Self.markerRect(for:))
            guard !rects.isEmpty else { continue }
            let bounds = rects.reduce(CGRect.null) { $0.union($1) }
            let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
            annotation.color = markerColor.nsColor.withAlphaComponent(0.5)
            annotation.quadrilateralPoints = rects.flatMap { r -> [NSValue] in
                let r = r.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                return [
                    NSValue(point: CGPoint(x: r.minX, y: r.maxY)),
                    NSValue(point: CGPoint(x: r.maxX, y: r.maxY)),
                    NSValue(point: CGPoint(x: r.minX, y: r.minY)),
                    NSValue(point: CGPoint(x: r.maxX, y: r.minY)),
                ]
            }
            annotation.userName = NSFullUserName()
            annotation.modificationDate = Date()
            placed.append(Placed(page: page, annotation: annotation))
        }
        guard !placed.isEmpty else { return }
        add(placed, actionName: "Highlight")
    }

    /// Selection bounds hug the glyphs; extend them a bit, mostly upwards (PDF y points up).
    private static func markerRect(for r: CGRect) -> CGRect {
        let h: CGFloat = r.height
        return CGRect(x: r.minX, y: r.minY - 0.10 * h, width: r.width, height: 1.32 * h)
    }

    func removeHighlight(_ annotation: PDFAnnotation) {
        guard let page = annotation.page else { return }
        remove([Placed(page: page, annotation: annotation)], actionName: "Remove Highlight")
    }

    func recolor(_ annotation: PDFAnnotation, to color: MarkerColor) {
        setColor(of: annotation, to: color.nsColor.withAlphaComponent(0.5))
    }

    private func setColor(of annotation: PDFAnnotation, to color: NSColor) {
        let previous = annotation.color
        annotation.color = color
        undoManager?.registerUndo(withTarget: self) { model in
            model.setColor(of: annotation, to: previous)
        }
        undoManager?.setActionName("Change Highlight Color")
    }

    private func add(_ items: [Placed], actionName: String) {
        for item in items { item.page.addAnnotation(item.annotation) }
        undoManager?.registerUndo(withTarget: self) { model in
            model.remove(items, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    private func remove(_ items: [Placed], actionName: String) {
        for item in items { item.page.removeAnnotation(item.annotation) }
        undoManager?.registerUndo(withTarget: self) { model in
            model.add(items, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    private var undoManager: UndoManager? { document?.undoManager }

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
                       style: SyncFlashView.Style, replacing previous: [NSView],
                       persistent: Bool = false) -> [NSView] {
        previous.forEach { $0.removeFromSuperview() }
        let views = rects.map { rect in
            let view = SyncFlashView(frame: rect.insetBy(dx: -3, dy: -2), style: style)
            container.addSubview(view)
            return view
        }
        if persistent { return views }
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
