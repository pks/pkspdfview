import AppKit
import PDFKit

/// PDFView with text-marker mode, ⌘-click inverse search and highlight context menus.
final class MarkerPDFView: PDFView {
    /// When true, every text selection made with the mouse is turned into a highlight.
    var markerEnabled = false

    var onMarkSelection: ((PDFSelection) -> Void)?
    var onMouseDown: (() -> Void)?
    var onInverseSearch: ((PDFPage, CGPoint) -> Void)?
    var onRemoveHighlight: ((PDFAnnotation) -> Void)?
    var onRecolorHighlight: ((PDFAnnotation, MarkerColor) -> Void)?

    // MARK: Mouse

    private var mouseUpMonitor: Any?
    private var mouseDownMonitor: Any?
    /// Whether the current mouse press started on the document (not on an overlay such as the find bar).
    private var pressInDocument = false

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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tearDown()
        guard window != nil else { return }
        // Any click into the document, including the one that activates the window.
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, event.window === self.window {
                self.pressInDocument = self.eventHitsDocument(event)
                if self.pressInDocument { self.onMouseDown?() }
            }
            return event
        }
        // PDFKit tracks text selection in internal subviews; a window-level mouse-up monitor
        // reliably tells us when a drag selection has finished.
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            if let self, event.window === self.window, self.markerEnabled, self.pressInDocument {
                self.pressInDocument = false
                Task { @MainActor in self.finishMarking() }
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
        if NSApp.currentEvent?.type == .leftMouseUp { finishMarking() }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        finishMarking()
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

    private func finishMarking() {
        guard markerEnabled,
              let selection = currentSelection,
              let text = selection.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        onMarkSelection?(selection)
        clearSelection()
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

    @objc private func inverseSearchAction(_ sender: NSMenuItem) {
        guard let (page, point) = sender.representedObject as? (PDFPage, CGPoint) else { return }
        onInverseSearch?(page, point)
    }
}

extension PDFAnnotation {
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
