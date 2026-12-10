import AppKit
import PDFKit

/// PDFView with text-marker mode, ⌘-click inverse search and highlight context menus.
/// `markerEnabled` is also on for the comment tool; the model decides what a selection becomes.
final class MarkerPDFView: PDFView {
    /// When true, every text selection made with the mouse is turned into a highlight.
    var markerEnabled = false

    var onMarkSelection: ((PDFSelection) -> Void)?
    var onInverseSearch: ((PDFPage, CGPoint) -> Void)?
    var onRemoveHighlight: ((PDFAnnotation) -> Void)?
    var onRecolorHighlight: ((PDFAnnotation, MarkerColor) -> Void)?
    var onCommentSelection: ((PDFSelection) -> Void)?
    var onEditComment: ((PDFAnnotation) -> Void)?
    var onRemoveComment: ((PDFAnnotation) -> Void)?
    /// A copy of `document` that is never displayed, for text geometry. A while after a page is
    /// shown, PDFKit can re-extract its text, after which the lines of some tables (seen with
    /// shaded cells) have no bounds; a page that is never shown keeps them.
    var layoutDocument: PDFDocument?

    // MARK: Mouse

    private var mouseUpMonitor: Any?
    private var mouseDownMonitor: Any?
    /// Whether the current mouse press started on the document (not on an overlay such as the find bar).
    private var pressInDocument = false
    /// Where the current left-button press started, for the area fallback in `finishMarking`.
    private var dragStart: (page: PDFPage, point: CGPoint)?

    func tearDown() {
        for monitor in [mouseUpMonitor, mouseDownMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
        mouseUpMonitor = nil
        mouseDownMonitor = nil
    }

    /// True if the event hits this view or one of PDFKit's internal subviews.
    private func eventHitsDocument(_ event: NSEvent) -> Bool {
        guard event.window === window, let contentView = window?.contentView,
              let hit = contentView.hitTest(contentView.convert(event.locationInWindow, from: nil))
        else { return false }
        return hit.isDescendant(of: self)
    }

    /// True if the event hits the pages themselves: not a scroller, and not something an overlay
    /// view takes the click for (a margin note, a kept change highlight).
    private func eventHitsPageContent(_ event: NSEvent) -> Bool {
        guard event.window === window, let contentView = window?.contentView,
              let hit = contentView.hitTest(contentView.convert(event.locationInWindow, from: nil)),
              hit.isDescendant(of: self) else { return false }
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is NSScroller || current is CommentOverlayView { return false }
            view = current.superview
        }
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tearDown()
        guard window != nil else { return }
        // Any click into the document, including the one that activates the window.
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, event.window === self.window {
                self.pressInDocument = self.eventHitsDocument(event)
                // Only a plain press on page content can mark: not ⌘-click (inverse search), and
                // not a press on a scroller or on a margin note or change highlight.
                let marks = event.type == .leftMouseDown && !event.modifierFlags.contains(.command)
                    && self.eventHitsPageContent(event)
                self.dragStart = marks ? self.pageAndPoint(for: event) : nil
            }
            return event
        }
        // PDFKit tracks text selection in internal subviews; a window-level mouse-up monitor
        // reliably tells us when a drag selection has finished.
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            if let self, event.window === self.window, self.markerEnabled, self.pressInDocument {
                self.pressInDocument = false
                let end = self.pageAndPoint(for: event)
                Task { @MainActor in self.finishMarking(end: end) }
            }
            return event
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.clickCount == 1,
           let (page, point) = pageAndPoint(for: event) {
            onInverseSearch?(page, point)
            return
        }
        super.mouseDown(with: event)
        // PDFView may track the drag inside mouseDown; handle the finished selection here too.
        if let up = NSApp.currentEvent, up.type == .leftMouseUp { finishMarking(end: pageAndPoint(for: up)) }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        finishMarking(end: pageAndPoint(for: event))
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    /// In continuous mode PDFView scrolls with the arrow keys by itself. In single-page mode
    /// ↓/↑ scroll within the page and turn the page at its bottom/top edge; ←/→ turn pages
    /// when the page fits horizontally.
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty, displayMode == .singlePage,
              let key = event.specialKey,
              let docView = documentView,
              let clip = docView.enclosingScrollView?.contentView
        else {
            super.keyDown(with: event)
            return
        }

        let visible = clip.bounds
        let content = docView.bounds
        let atTop = docView.isFlipped ? visible.minY <= content.minY + 1 : visible.maxY >= content.maxY - 1
        let atBottom = docView.isFlipped ? visible.maxY >= content.maxY - 1 : visible.minY <= content.minY + 1
        let fitsHorizontally = content.width <= visible.width + 1

        switch key {
        case .downArrow where atBottom && canGoToNextPage:
            goToNextPage(nil)
            scrollToEdge(top: true)
        case .upArrow where atTop && canGoToPreviousPage:
            goToPreviousPage(nil)
            scrollToEdge(top: false)
        case .rightArrow where fitsHorizontally && canGoToNextPage:
            goToNextPage(nil)
            scrollToEdge(top: true)
        case .leftArrow where fitsHorizontally && canGoToPreviousPage:
            goToPreviousPage(nil)
            scrollToEdge(top: true)
        default:
            super.keyDown(with: event)
        }
    }

    private func scrollToEdge(top: Bool) {
        layoutDocumentView()
        guard let docView = documentView, let clip = docView.enclosingScrollView?.contentView else { return }
        let content = docView.bounds
        let height = clip.bounds.height
        let wantMinY = docView.isFlipped == top
        let y = wantMinY ? content.minY : max(content.minY, content.maxY - height)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        clip.enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// Turns the finished mouse selection into a highlight. On some pages (seen in tables) the
    /// selection PDFView builds during a drag has the right text but lines without geometry, so
    /// no highlight could be made from it. In that order, the first usable of:
    /// 1. PDFView's selection, if its lines have geometry;
    /// 2. for a drag, the selection from its start to its end point, as `PDFPage` makes it;
    /// 3. PDFView's selection, rebuilt from its character ranges;
    /// 4. for a drag, the text inside the dragged rectangle;
    /// 5. for a click, the table cell under the pointer.
    /// 2, 4 and 5 measure the text on `layoutDocument`, so the selection may belong to it.
    /// Text that is already highlighted is left alone (e.g. the word a double-click selects in a
    /// cell that the first click highlighted). `end` is where the button was released.
    private func finishMarking(end: (page: PDFPage, point: CGPoint)? = nil) {
        // Several paths report the same release (mouseDown's tracking, mouseUp, the monitor);
        // handle each press once, so a later call can't mark a stale selection.
        guard let start = dragStart else { return }
        dragStart = nil
        guard markerEnabled else { return }
        func usable(_ s: PDFSelection?) -> PDFSelection? {
            guard let s, Self.hasText(s) else { return nil }
            let lines = s.selectionsByLine()
            return !lines.isEmpty && lines.allSatisfy(HighlightAnchoring.hasGeometry) ? s : nil
        }
        let pdfKitSelection = currentSelection.flatMap { Self.hasText($0) ? $0 : nil }
        var drag: (page: PDFPage, from: CGPoint, to: CGPoint)?
        var click: (page: PDFPage, at: CGPoint)?
        if let end, start.page === end.page {
            if hypot(end.point.x - start.point.x, end.point.y - start.point.y) > 3 {
                drag = (start.page, start.point, end.point)
            } else {
                click = (start.page, end.point)
            }
        }
        // A click uses PDFView's selection only if it is on it (a double-click selects the word
        // there); a selection left from earlier elsewhere is ignored.
        let clickedOff = click.map { c in
            pdfKitSelection.map { !$0.bounds(for: c.page).insetBy(dx: -2, dy: -2).contains(c.at) } ?? true
        } ?? false
        var selection = clickedOff ? nil : usable(pdfKitSelection)
        if selection == nil, let drag {
            selection = usable(layoutPage(drag.page).selection(from: drag.from, to: drag.to))
        }
        if selection == nil, !clickedOff, let pdfKitSelection, !HighlightAnchoring.lines(of: pdfKitSelection).isEmpty {
            selection = pdfKitSelection
        }
        if selection == nil, let drag {
            selection = Self.selection(in: drag.from, drag.to, on: layoutPage(drag.page))
        }
        if selection == nil, let click, highlight(at: click.at, on: click.page) == nil {
            selection = HighlightAnchoring.cellSelection(at: click.at, on: layoutPage(click.page))
        }
        guard let selection else { return }
        if !isHighlighted(selection) { onMarkSelection?(selection) }
        clearSelection()
    }

    /// Whether every line of the selection lies in existing highlights, from end to end (a
    /// highlighted word in the middle of a line does not make the line highlighted).
    private func isHighlighted(_ selection: PDFSelection) -> Bool {
        let lines = HighlightAnchoring.lines(of: selection)
        return !lines.isEmpty && lines.allSatisfy { line in
            line.pages.allSatisfy { page in
                let b = line.bounds(for: page)
                let inset = min(1, b.width / 4)
                return [b.minX + inset, b.midX, b.maxX - inset].allSatisfy { x in
                    highlight(at: CGPoint(x: x, y: b.midY), on: shownPage(page)) != nil
                }
            }
        }
    }

    /// The page of `layoutDocument` for a shown page (same index, same coordinates).
    func layoutPage(_ page: PDFPage) -> PDFPage {
        guard let layoutDocument, let document, page.document === document,
              let layout = layoutDocument.page(at: document.index(for: page)) else { return page }
        return layout
    }

    /// The shown page for a page of `layoutDocument`.
    func shownPage(_ page: PDFPage) -> PDFPage {
        guard let layoutDocument, let document, page.document === layoutDocument,
              let shown = document.page(at: layoutDocument.index(for: page)) else { return page }
        return shown
    }

    private static func hasText(_ selection: PDFSelection) -> Bool {
        !(selection.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The text inside the rectangle spanned by `a` and `b` (page space), stretched to the full
    /// height of the words along the drag: a rectangle selects only the glyphs whose centre it
    /// contains, and a drag along a line rarely runs through their middle.
    static func selection(in a: CGPoint, _ b: CGPoint, on page: PDFPage) -> PDFSelection? {
        var rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        let samples = [0, 0.25, 0.5, 0.75, 1].map { t in CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
        let ends = samples.compactMap { point -> CGRect? in
            guard let word = page.selectionForWord(at: point),
                  !(word.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let r = word.bounds(for: page)
            return r.isNull || r.isInfinite || r.isEmpty || !r.insetBy(dx: -2, dy: -2).contains(point) ? nil : r
        }
        if ends.isEmpty {
            rect = rect.insetBy(dx: 0, dy: -3)
        } else {
            for r in ends {
                rect = CGRect(x: rect.minX, y: min(rect.minY, r.minY), width: rect.width,
                              height: max(rect.maxY, r.maxY) - min(rect.minY, r.minY))
            }
        }
        guard let selection = page.selection(for: rect), hasText(selection),
              !HighlightAnchoring.lines(of: selection).isEmpty else { return nil }
        return selection
    }

    private func pageAndPoint(for event: NSEvent) -> (PDFPage, CGPoint)? {
        let location = convert(event.locationInWindow, from: nil)
        guard let page = page(for: location, nearest: true) else { return nil }
        return (page, convert(location, to: page))
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        var items: [NSMenuItem] = []

        if let (page, point) = pageAndPoint(for: event) {
            if let annotation = highlight(at: point, on: page) {
                let hasComment = !(annotation.comment ?? "").isEmpty
                let comment = NSMenuItem(title: hasComment ? "Edit Comment…" : "Add Comment…",
                                         action: #selector(editCommentAction(_:)), keyEquivalent: "")
                comment.target = self
                comment.representedObject = annotation
                items.append(comment)
                if hasComment {
                    let removeComment = NSMenuItem(title: "Remove Comment", action: #selector(removeCommentAction(_:)), keyEquivalent: "")
                    removeComment.target = self
                    removeComment.representedObject = annotation
                    items.append(removeComment)
                }

                let remove = NSMenuItem(title: "Remove Highlight", action: #selector(removeHighlightAction(_:)), keyEquivalent: "")
                remove.target = self
                remove.representedObject = annotation
                items.append(remove)

                let colorItem = NSMenuItem(title: "Highlight Color", action: nil, keyEquivalent: "")
                let colorMenu = NSMenu()
                for color in MarkerColor.allCases {
                    let item = NSMenuItem(title: color.title, action: #selector(recolorAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = (annotation, color) as (PDFAnnotation, MarkerColor)
                    item.image = color.swatch
                    colorMenu.addItem(item)
                }
                colorItem.submenu = colorMenu
                items.append(colorItem)
            }

            if let selection = currentSelection, !(selection.string ?? "").isEmpty {
                let mark = NSMenuItem(title: "Highlight Selection", action: #selector(markSelectionAction(_:)), keyEquivalent: "")
                mark.target = self
                items.append(mark)
                let comment = NSMenuItem(title: "Highlight with Comment…", action: #selector(commentSelectionAction(_:)), keyEquivalent: "")
                comment.target = self
                items.append(comment)
            }

            let sync = NSMenuItem(title: "Show in Source", action: #selector(inverseSearchAction(_:)), keyEquivalent: "")
            sync.target = self
            sync.representedObject = (page, point) as (PDFPage, CGPoint)
            items.append(sync)
        }

        if !items.isEmpty {
            if menu.numberOfItems > 0 { menu.insertItem(.separator(), at: 0) }
            for item in items.reversed() { menu.insertItem(item, at: 0) }
        }
        return menu
    }

    private func highlight(at point: CGPoint, on page: PDFPage) -> PDFAnnotation? {
        page.annotations.last { annotation in
            guard annotation.type == "Highlight",
                  annotation.bounds.contains(point) else { return false }
            return annotation.quadRects.isEmpty || annotation.quadRects.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
        }
    }

    @objc private func removeHighlightAction(_ sender: NSMenuItem) {
        guard let annotation = sender.representedObject as? PDFAnnotation else { return }
        onRemoveHighlight?(annotation)
    }

    @objc private func recolorAction(_ sender: NSMenuItem) {
        guard let (annotation, color) = sender.representedObject as? (PDFAnnotation, MarkerColor) else { return }
        onRecolorHighlight?(annotation, color)
    }

    @objc private func markSelectionAction(_ sender: Any?) {
        guard let selection = currentSelection else { return }
        onMarkSelection?(selection)
        clearSelection()
    }

    @objc private func commentSelectionAction(_ sender: Any?) {
        guard let selection = currentSelection else { return }
        onCommentSelection?(selection)
        clearSelection()
    }

    @objc private func editCommentAction(_ sender: NSMenuItem) {
        guard let annotation = sender.representedObject as? PDFAnnotation else { return }
        onEditComment?(annotation)
    }

    @objc private func removeCommentAction(_ sender: NSMenuItem) {
        guard let annotation = sender.representedObject as? PDFAnnotation else { return }
        onRemoveComment?(annotation)
    }

    @objc private func inverseSearchAction(_ sender: NSMenuItem) {
        guard let (page, point) = sender.representedObject as? (PDFPage, CGPoint) else { return }
        onInverseSearch?(page, point)
    }
}

extension PDFAnnotation {
    private static let commentKey = PDFAnnotationKey(rawValue: "/PKSComment")

    /// A highlight's comment. While a PDF is open it is kept under a private key, not in
    /// `/Contents`: PDFView puts a note badge on every markup annotation with contents, and the
    /// comment is shown as a margin note instead. Saving writes it to `/Contents`, the standard
    /// place other viewers read it from (see `withCommentsInContents`).
    var comment: String? {
        get {
            let value = value(forAnnotationKey: Self.commentKey) as? String
            return value?.isEmpty == false ? value : nil
        }
        set {
            if let newValue, !newValue.isEmpty {
                setValue(newValue as NSString, forAnnotationKey: Self.commentKey)
            } else {
                removeValue(forAnnotationKey: Self.commentKey)
            }
        }
    }

    /// Moves the `/Contents` of highlights into `comment`, e.g. after a PDF was opened.
    static func moveHighlightContentsToComments(in pdf: PDFDocument) {
        for i in 0..<pdf.pageCount {
            for annotation in pdf.page(at: i)?.annotations ?? [] where annotation.type == "Highlight" {
                guard let contents = annotation.contents, !contents.isEmpty else { continue }
                annotation.comment = contents
                annotation.contents = nil
            }
        }
    }

    /// Runs `body` with the comments of `pdf`'s highlights in `/Contents` (and the private key
    /// removed), e.g. to write the file.
    static func withCommentsInContents<T>(of pdf: PDFDocument, _ body: () throws -> T) rethrows -> T {
        var moved: [(PDFAnnotation, String)] = []
        for i in 0..<pdf.pageCount {
            for annotation in pdf.page(at: i)?.annotations ?? [] where annotation.type == "Highlight" {
                guard let comment = annotation.comment else { continue }
                moved.append((annotation, comment))
                annotation.comment = nil
                annotation.contents = comment
            }
        }
        defer {
            for (annotation, comment) in moved {
                annotation.contents = nil
                annotation.comment = comment
            }
        }
        return try body()
    }

    /// Quadrilaterals as rectangles in page space.
    var quadRects: [CGRect] {
        guard let values = quadrilateralPoints, values.count >= 4 else { return [] }
        let points = values.map { $0.pointValue }
        return stride(from: 0, to: points.count - 3, by: 4).map { i in
            let quad = points[i..<(i + 4)]
            let xs = quad.map(\.x), ys = quad.map(\.y)
            return CGRect(x: xs.min()! + bounds.minX, y: ys.min()! + bounds.minY,
                          width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
    }
}
