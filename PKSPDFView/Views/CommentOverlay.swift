import AppKit
import PDFKit

/// Draws highlight comments (`PDFAnnotation.comment`) as notes in the page margin, on the side
/// nearer to the highlight, and the kept change highlights of the last reload (each fades out
/// when clicked). One overlay view per visible page, which PDFKit keeps aligned with the page
/// while scrolling and zooming.
final class CommentOverlayProvider: NSObject, PDFPageOverlayViewProvider {
    var onEdit: ((PDFAnnotation) -> Void)?
    var onRemove: ((PDFAnnotation) -> Void)?

    private var views: [ObjectIdentifier: CommentOverlayView] = [:]
    /// Kept change highlights, in page space, by page.
    private(set) var changes: [ObjectIdentifier: [CGRect]] = [:]

    func setChanges(_ changes: [(page: PDFPage, rect: CGRect)]) {
        self.changes = Dictionary(grouping: changes, by: { ObjectIdentifier($0.page) }).mapValues { $0.map(\.rect) }
        for view in views.values { view.updateChangeViews() }
    }

    fileprivate func dismissChange(_ rect: CGRect, on page: PDFPage) {
        changes[ObjectIdentifier(page)]?.removeAll { $0 == rect }
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        let overlay = CommentOverlayView(page: page, provider: self)
        views[ObjectIdentifier(page)] = overlay
        return overlay
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: NSView, for page: PDFPage) {
        views[ObjectIdentifier(page)] = nil
    }

    /// Lays out and redraws the notes, e.g. after a comment, highlight or color changed.
    func refresh() {
        for view in views.values { view.updateNotes() }
    }
}

final class CommentOverlayView: NSView {
    private let page: PDFPage
    private weak var provider: CommentOverlayProvider?
    /// The notes in page space, for drawing and hit-testing. They depend only on the page's
    /// annotations, not on the zoom, so they are laid out again only by `updateNotes()`.
    private var notes: [Note] = []
    /// The page's text column, which never changes for a page (extracting the text is slow).
    private lazy var column = Self.textColumn(of: page, in: box)
    /// Kept change highlights on this page (page-space rect and its view).
    private var changeViews: [(rect: CGRect, view: SyncFlashView)] = []

    struct Note {
        var annotation: PDFAnnotation
        var rect: CGRect
    }

    init(page: PDFPage, provider: CommentOverlayProvider) {
        self.page = page
        self.provider = provider
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        updateChangeViews()
        updateNotes()
    }

    func updateNotes() {
        notes = layoutNotes()
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func updateChangeViews() {
        changeViews.forEach { $0.view.removeFromSuperview() }
        changeViews = (provider?.changes[ObjectIdentifier(page)] ?? []).map { rect in
            let view = SyncFlashView(frame: .zero, style: .change)
            addSubview(view)
            return (rect, view)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let t = pageTransform
        for (rect, view) in changeViews {
            view.frame = rect.applying(t).insetBy(dx: -3, dy: -2)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
        needsLayout = true
    }

    // MARK: Geometry

    private var box: CGRect { page.bounds(for: .cropBox) }

    /// Page space → view space (the view covers the page's crop box).
    private var pageTransform: CGAffineTransform {
        let box = box
        return CGAffineTransform(scaleX: bounds.width / max(box.width, 1), y: bounds.height / max(box.height, 1))
            .translatedBy(x: -box.minX, y: -box.minY)
    }

    // MARK: Drawing

    static let fontSize: CGFloat = 7
    private static let gap: CGFloat = 6      // between text column / page edge and note
    private static let padding: CGFloat = 2.5

    override func draw(_ dirtyRect: NSRect) {
        guard !notes.isEmpty, let context = NSGraphicsContext.current else { return }
        context.saveGraphicsState()
        context.cgContext.concatenate(pageTransform)
        for note in notes { draw(note) }
        context.restoreGraphicsState()
    }

    private func draw(_ note: Note) {
        let color = MarkerColor.highlightColor(from: note.annotation.color)
        let quads = note.annotation.quadRects.isEmpty ? [note.annotation.bounds] : note.annotation.quadRects
        let first = quads.max { $0.maxY < $1.maxY } ?? note.annotation.bounds
        let isLeft = note.rect.maxX <= first.minX

        // Leader line from the note to the highlight's first line.
        let lineY = note.rect.maxY - Self.padding - Self.fontSize * 0.6   // the note's first line
        let path = NSBezierPath()
        path.move(to: CGPoint(x: isLeft ? note.rect.maxX : note.rect.minX, y: lineY))
        path.line(to: CGPoint(x: isLeft ? first.minX : first.maxX, y: first.midY))
        path.lineWidth = 0.5
        color.withAlphaComponent(0.9).setStroke()
        path.stroke()

        let background = NSBezierPath(roundedRect: note.rect, xRadius: 2, yRadius: 2)
        color.withAlphaComponent(0.28).setFill()
        background.fill()
        color.withAlphaComponent(0.9).setStroke()
        background.lineWidth = 0.5
        background.stroke()

        Self.attributedText(note.annotation.comment ?? "")
            .draw(with: note.rect.insetBy(dx: Self.padding, dy: Self.padding),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private static func attributedText(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor(white: 0.12, alpha: 1),
            .paragraphStyle: style,
        ])
    }

    /// Places each commented highlight's note in the nearer margin, top-aligned with the
    /// highlight, pushed down where it would overlap the previous note on that side.
    private func layoutNotes() -> [Note] {
        let commented = page.annotations.filter {
            HighlightAnchoring.isHighlight($0) && !($0.comment ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !commented.isEmpty else { return [] }
        let box = box
        let column = column
        let left = (minX: box.minX + Self.gap, maxX: column.minX - Self.gap)
        let right = (minX: column.maxX + Self.gap, maxX: box.maxX - Self.gap)

        var bottoms: [Bool: CGFloat] = [true: .infinity, false: .infinity]   // isLeft → lowest note bottom so far
        var result: [Note] = []
        let ordered = commented.map { annotation -> (PDFAnnotation, CGRect) in
            let quads = annotation.quadRects.isEmpty ? [annotation.bounds] : annotation.quadRects
            return (annotation, quads.max { $0.maxY < $1.maxY } ?? annotation.bounds)
        }
        .sorted { $0.1.maxY > $1.1.maxY }

        for (annotation, first) in ordered {
            // The nearer margin; the wider one if the nearer is too narrow for text.
            var isLeft = first.midX - column.minX < column.maxX - first.midX
            let width = { (isLeft: Bool) in isLeft ? left.maxX - left.minX : right.maxX - right.minX }
            if width(isLeft) < 28, width(!isLeft) > width(isLeft) { isLeft.toggle() }
            let w = max(width(isLeft), 20)
            let text = Self.attributedText(annotation.comment ?? "")
            let size = text.boundingRect(with: CGSize(width: w - 2 * Self.padding, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin]).size
            let height = ceil(size.height) + 2 * Self.padding
            let top = min(first.maxY + 1, (bottoms[isLeft] ?? .infinity) - 3)
            let rect = CGRect(x: isLeft ? left.minX : right.minX, y: max(top - height, box.minY + Self.gap),
                              width: w, height: height)
            bottoms[isLeft] = rect.minY
            result.append(Note(annotation: annotation, rect: rect))
        }
        return result
    }

    /// The horizontal extent of the page's body text: the union of its longer text lines
    /// (short lines such as page numbers or line numbers do not count).
    private static func textColumn(of page: PDFPage, in box: CGRect) -> (minX: CGFloat, maxX: CGFloat) {
        let lines = page.selection(for: box)?.selectionsByLine().map { $0.bounds(for: page) } ?? []
        let long = lines.filter { $0.width > box.width * 0.3 }
        guard let minX = long.map(\.minX).min(), let maxX = long.map(\.maxX).max() else {
            return (box.minX + box.width * 0.15, box.maxX - box.width * 0.15)
        }
        return (minX, maxX)
    }

    // MARK: Mouse

    /// Only the notes and kept change highlights take clicks; everything else goes through to
    /// the PDF.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return note(at: local) != nil || change(at: local) != nil ? self : nil
    }

    private func change(at viewPoint: CGPoint) -> Int? {
        changeViews.lastIndex { $0.view.frame.contains(viewPoint) }
    }

    /// Fades out the clicked change highlight only.
    private func dismissChange(at index: Int) {
        let (rect, view) = changeViews.remove(at: index)
        provider?.dismissChange(rect, on: page)
        Task {
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                view.animator().alphaValue = 0
            }
            view.removeFromSuperview()
        }
    }

    private func note(at viewPoint: CGPoint) -> Note? {
        let p = viewPoint.applying(pageTransform.inverted())
        return notes.last { $0.rect.contains(p) }
    }

    /// A click on a note or change highlight acts at once, even in an inactive window (e.g.
    /// with the editor in front).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let index = change(at: point) {
            dismissChange(at: index)
        } else if event.clickCount == 2, let note = note(at: point) {
            provider?.onEdit?(note.annotation)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let note = note(at: convert(event.locationInWindow, from: nil)) else { return nil }
        let menu = NSMenu()
        let edit = NSMenuItem(title: "Edit Comment…", action: #selector(editAction(_:)), keyEquivalent: "")
        edit.target = self
        edit.representedObject = note.annotation
        menu.addItem(edit)
        let remove = NSMenuItem(title: "Remove Comment", action: #selector(removeAction(_:)), keyEquivalent: "")
        remove.target = self
        remove.representedObject = note.annotation
        menu.addItem(remove)
        return menu
    }

    @objc private func editAction(_ sender: NSMenuItem) {
        guard let annotation = sender.representedObject as? PDFAnnotation else { return }
        provider?.onEdit?(annotation)
    }

    @objc private func removeAction(_ sender: NSMenuItem) {
        guard let annotation = sender.representedObject as? PDFAnnotation else { return }
        provider?.onRemove?(annotation)
    }

    override func resetCursorRects() {
        for note in notes {
            addCursorRect(note.rect.applying(pageTransform), cursor: .pointingHand)
        }
    }
}
