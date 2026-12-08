import AppKit
import PDFKit

/// Where a marker highlight belongs, independent of one particular build of the PDF.
///
/// A LaTeX recompile replaces the PDF and with it every annotation. To bring highlights back,
/// each one is anchored to the source line its text came from (via SyncTeX) and to the text
/// itself. After a rebuild the source line is found again (by its content, in case lines were
/// added above it), forward search gives its place in the new PDF, and the highlight is put on
/// the nearest occurrence of the same text there.
nonisolated struct HighlightAnchor: Sendable, Equatable {
    var id = "urn:uuid:" + UUID().uuidString.lowercased()
    var created = Date()
    /// The highlighted text on one page, as it appears in the page text.
    var text: String
    /// Up to `HighlightAnchoring.contextLength` characters of page text just before and after
    /// it, to tell apart repeated text (such as a common word in a long paragraph that comes
    /// from a single source line).
    var before: String?
    var after: String?
    /// Source file and 1-based line of the start of the highlight. Absolute in memory.
    var file: String?
    var line: Int?
    /// The content of that source line when the anchor was made, to find the line again.
    var sourceText: String?
    /// Fallbacks when SyncTeX cannot place the anchor: 0-based page index and page-space bounds.
    var page: Int
    var bounds: CGRect
    /// sRGB red, green, blue, alpha.
    var color: [Double]
    /// The user's comment on the highlight, if any.
    var comment: String?

    var nsColor: NSColor {
        let c = color.count == 4 ? color : [1, 0.9, 0.2, 0.5]
        return NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c[3])
    }

    static func components(of color: NSColor?) -> [Double] {
        guard let c = MarkerColor.highlightColor(from: color).usingColorSpace(.sRGB) else { return [1, 0.9, 0.2, 0.5] }
        return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map(Double.init)
    }
}

/// The sidecar file `<name>.highlights.json` next to the PDF: a W3C Web Annotation
/// (https://www.w3.org/TR/annotation-model/) `AnnotationCollection`, one `highlighting`
/// annotation per highlight and page. Each has two targets:
/// - the PDF, with a `TextQuoteSelector` (the text and its surroundings) and a
///   `FragmentSelector` with a PDF fragment, `page=N&viewrect=left,top,width,height` (RFC 8118);
/// - the TeX source, with a `FragmentSelector` for the line, `line=N-1,N` (RFC 5147), and a
///   `TextQuoteSelector` with that line's content.
/// The color is a `CssStylesheet` rule applied to the PDF target through `styleClass`. A comment
/// is a plain-text `TextualBody` with purpose `commenting`; such annotations have the motivation
/// `commenting` instead of `highlighting`.
/// Paths are IRIs relative to the sidecar, so the project folder can be moved.
nonisolated enum HighlightStore {
    private struct Collection: Codable {
        var context = "http://www.w3.org/ns/anno.jsonld"
        var id: String
        var type = "AnnotationCollection"
        var label: String
        var total: Int
        var first: Page

        enum CodingKeys: String, CodingKey {
            case context = "@context", id, type, label, total, first
        }
    }

    private struct Page: Codable {
        var type = "AnnotationPage"
        var startIndex = 0
        var items: [Annotation]
    }

    private struct Annotation: Codable {
        var id: String
        var type = "Annotation"
        var motivation = "highlighting"
        var created: String?
        var body: [Body]?
        var stylesheet: Stylesheet?
        var target: [Target]
    }

    private struct Body: Codable {
        var type = "TextualBody"
        var value: String
        var format = "text/plain"
        var purpose = "commenting"
    }

    private struct Stylesheet: Codable {
        var type = "CssStylesheet"
        var value: String
    }

    private struct Target: Codable {
        var type = "SpecificResource"
        var source: String
        var styleClass: String?
        var selector: [Selector]
    }

    private struct Selector: Codable {
        var type: String
        var conformsTo: String?
        var value: String?
        var exact: String?
        var prefix: String?
        var suffix: String?

        static func quote(_ exact: String, prefix: String? = nil, suffix: String? = nil) -> Selector {
            Selector(type: "TextQuoteSelector", exact: exact, prefix: prefix, suffix: suffix)
        }

        static func fragment(_ value: String, conformsTo: String) -> Selector {
            Selector(type: "FragmentSelector", conformsTo: conformsTo, value: value)
        }
    }

    private static let pdfFragmentSpec = "http://tools.ietf.org/rfc/rfc8118"
    private static let textFragmentSpec = "http://tools.ietf.org/rfc/rfc5147"
    private static let styleClass = "marker"

    static func url(for pdfURL: URL) -> URL {
        pdfURL.deletingPathExtension().appendingPathExtension("highlights.json")
    }

    /// Reads the sidecar. `pageBox` gives the media box of a page, to convert PDF fragments.
    static func load(for pdfURL: URL, pageBox: (Int) -> CGRect?) -> [HighlightAnchor] {
        guard let data = try? Data(contentsOf: url(for: pdfURL)),
              let collection = try? JSONDecoder().decode(Collection.self, from: data) else { return [] }
        let base = pdfURL.deletingLastPathComponent()
        let dates = ISO8601DateFormatter()
        return collection.first.items.compactMap { item -> HighlightAnchor? in
            guard let pdfTarget = item.target.first(where: { $0.source.lowercased().hasSuffix(".pdf") }),
                  let quote = pdfTarget.selector.first(where: { $0.type == "TextQuoteSelector" }),
                  let text = quote.exact
            else { return nil }
            var anchor = HighlightAnchor(text: text, before: quote.prefix, after: quote.suffix,
                                         page: 0, bounds: .null, color: color(in: item.stylesheet?.value))
            anchor.id = item.id
            anchor.comment = item.body?.first(where: { $0.type == "TextualBody" })?.value
            if let created = item.created.flatMap(dates.date(from:)) { anchor.created = created }
            if let fragment = pdfTarget.selector.first(where: { $0.conformsTo == pdfFragmentSpec })?.value {
                let (page, viewrect) = parsePDFFragment(fragment)
                anchor.page = page
                if let viewrect, let box = pageBox(page) {
                    anchor.bounds = CGRect(x: box.minX + viewrect.minX, y: box.maxY - viewrect.minY - viewrect.height,
                                           width: viewrect.width, height: viewrect.height)
                }
            }
            if let source = item.target.first(where: { $0.source != pdfTarget.source }) {
                anchor.file = resolve(source.source, against: base)
                anchor.line = source.selector.first(where: { $0.conformsTo == textFragmentSpec })?.value
                    .flatMap(parseLineFragment)
                anchor.sourceText = source.selector.first(where: { $0.type == "TextQuoteSelector" })?.exact
            }
            return anchor
        }
    }

    /// Writes the anchors, or removes the file when there are none.
    static func save(_ anchors: [HighlightAnchor], for pdfURL: URL, pageBox: (Int) -> CGRect?) {
        let target = url(for: pdfURL)
        guard !anchors.isEmpty else {
            try? FileManager.default.removeItem(at: target)
            return
        }
        let base = pdfURL.deletingLastPathComponent()
        let pdfIRI = relativeIRI(for: pdfURL.path, base: base)
        let dates = ISO8601DateFormatter()
        let items = anchors.map { anchor -> Annotation in
            var pdfSelectors = [Selector.quote(anchor.text, prefix: anchor.before, suffix: anchor.after)]
            var fragment = "page=\(anchor.page + 1)"
            if !anchor.bounds.isNull, let box = pageBox(anchor.page) {
                let r = anchor.bounds
                let values = [r.minX - box.minX, box.maxY - r.maxY, r.width, r.height]
                fragment += "&viewrect=" + values.map { String(format: "%.2f", $0) }.joined(separator: ",")
            }
            pdfSelectors.append(.fragment(fragment, conformsTo: pdfFragmentSpec))
            var targets = [Target(source: pdfIRI, styleClass: styleClass, selector: pdfSelectors)]
            if let file = anchor.file, let line = anchor.line {
                var selectors = [Selector.fragment("line=\(line - 1),\(line)", conformsTo: textFragmentSpec)]
                if let sourceText = anchor.sourceText { selectors.append(.quote(sourceText)) }
                targets.append(Target(source: relativeIRI(for: file, base: base), selector: selectors))
            }
            let comment = anchor.comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Annotation(id: anchor.id, motivation: comment.isEmpty ? "highlighting" : "commenting",
                              created: dates.string(from: anchor.created),
                              body: comment.isEmpty ? nil : [Body(value: comment)],
                              stylesheet: Stylesheet(value: css(for: anchor.color)), target: targets)
        }
        let collection = Collection(
            id: relativeIRI(for: target.path, base: base),
            label: "Highlights in \(pdfURL.lastPathComponent)",
            total: items.count, first: Page(items: items))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(collection) else { return }
        try? data.write(to: target, options: .atomic)
    }

    // MARK: Encoding helpers

    /// A relative IRI (percent-encoded path) for files under `base`, otherwise a file URL.
    private static func relativeIRI(for path: String, base: URL) -> String {
        let prefix = base.standardizedFileURL.path + "/"
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        guard standardized.path.hasPrefix(prefix) else { return standardized.absoluteString }
        let relative = String(standardized.path.dropFirst(prefix.count))
        return relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relative
    }

    private static func resolve(_ iri: String, against base: URL) -> String {
        if let url = URL(string: iri), url.isFileURL { return url.standardizedFileURL.path }
        let path = iri.removingPercentEncoding ?? iri
        if path.hasPrefix("/") { return path }
        return URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL.path
    }

    private static func css(for color: [Double]) -> String {
        let c = color.count == 4 ? color : [1, 0.9, 0.2, 0.5]
        let rgb = c.prefix(3).map { String(Int(($0 * 255).rounded())) }.joined(separator: ", ")
        return ".\(styleClass) { background-color: rgba(\(rgb), \(String(format: "%.2f", c[3]))) }"
    }

    private static func color(in css: String?) -> [Double] {
        guard let css, let open = css.range(of: "rgba("),
              let close = css[open.upperBound...].firstIndex(of: ")") else { return [1, 0.9, 0.2, 0.5] }
        let parts = css[open.upperBound..<close].split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return [1, 0.9, 0.2, 0.5] }
        return [parts[0] / 255, parts[1] / 255, parts[2] / 255, parts[3]]
    }

    /// `page=N[&viewrect=left,top,width,height]` → 0-based page index and top-left-origin rect.
    private static func parsePDFFragment(_ value: String) -> (Int, CGRect?) {
        var page = 0
        var rect: CGRect?
        for part in value.split(separator: "&") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            if pair[0] == "page", let n = Int(pair[1]) { page = max(n - 1, 0) }
            if pair[0] == "viewrect" {
                let v = pair[1].split(separator: ",").compactMap { Double($0) }
                if v.count == 4 { rect = CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
            }
        }
        return (page, rect)
    }

    /// RFC 5147 `line=A,B` (positions between lines, from 0) → the 1-based number of line A+1.
    private static func parseLineFragment(_ value: String) -> Int? {
        guard value.hasPrefix("line=") else { return nil }
        let positions = value.dropFirst(5).split(separator: ";").first?.split(separator: ",")
        return positions?.first.flatMap { Int($0) }.map { $0 + 1 }
    }
}

/// Making anchors from highlights and placing anchors in a PDF.
enum HighlightAnchoring {
    static func isHighlight(_ annotation: PDFAnnotation) -> Bool {
        annotation.type == "Highlight"
    }

    /// Source files read during one operation, split into lines.
    final class SourceCache {
        private var lines: [String: [Substring]?] = [:]

        func lines(of path: String) -> [Substring]? {
            if let cached = lines[path] { return cached }
            let read = (try? String(contentsOfFile: path, encoding: .utf8))
                ?? (try? String(contentsOfFile: path, encoding: .isoLatin1))
            let split = read?.split(separator: "\n", omittingEmptySubsequences: false)
            lines[path] = split
            return split
        }

        func line(_ number: Int, of path: String) -> String? {
            guard let lines = lines(of: path), lines.indices.contains(number - 1) else { return nil }
            return String(lines[number - 1])
        }
    }

    // MARK: Anchoring

    /// An anchor for highlighted text on `page`. `lineRects` are the page-space rects of its
    /// typeset lines, in reading order.
    static func anchor(text: String, range: NSRange?, lineRects: [CGRect], on page: PDFPage, pageIndex: Int,
                       color: NSColor?, index: SyncTeXIndex?, sources: SourceCache) -> HighlightAnchor? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let first = lineRects.first else { return nil }
        let bounds = lineRects.reduce(CGRect.null) { $0.union($1) }
        var anchor = HighlightAnchor(text: text, page: pageIndex, bounds: bounds,
                                     color: HighlightAnchor.components(of: color))
        if let range, let pageText = page.string as NSString?, NSMaxRange(range) <= pageText.length {
            anchor.text = pageText.substring(with: range)
            (anchor.before, anchor.after) = context(of: range, in: pageText)
        }
        // Inverse search in the middle of the highlight's first line. (At the very start of a
        // line, e.g. of a paragraph, TeX's records can belong to other source lines.)
        let media = page.bounds(for: .mediaBox)
        let point = CGPoint(x: first.midX - media.minX, y: media.maxY - first.midY)
        if let index, let location = index.sourceLocation(pageIndex: pageIndex, point: point) {
            anchor.file = location.file
            anchor.line = location.line
            anchor.sourceText = sources.line(location.line, of: location.file)
        }
        return anchor
    }

    /// The text under a highlight, one selection per quad. Selects through the middle of each
    /// quad only, so neighbouring lines stay out.
    static func selections(under annotation: PDFAnnotation, on page: PDFPage) -> [PDFSelection] {
        quadRects(of: annotation).compactMap { r in
            page.selection(for: CGRect(x: r.minX + 0.5, y: r.midY - r.height * 0.15,
                                       width: max(r.width - 1, 1), height: r.height * 0.3))
        }
    }

    static func text(of annotation: PDFAnnotation) -> String {
        guard let page = annotation.page else { return "" }
        return selections(under: annotation, on: page).compactMap(\.string).joined(separator: " ")
    }

    /// An anchor for an existing highlight annotation (e.g. one saved in the PDF).
    static func anchor(for annotation: PDFAnnotation, on page: PDFPage, pageIndex: Int,
                       index: SyncTeXIndex?, sources: SourceCache) -> HighlightAnchor? {
        let rects = quadRects(of: annotation)
        let selections = selections(under: annotation, on: page)
        return anchor(text: selections.compactMap(\.string).joined(separator: " "),
                      range: textRange(of: selections, on: page), lineRects: rects, on: page,
                      pageIndex: pageIndex, color: annotation.color, index: index, sources: sources)
    }

    /// The range in the page text from the first to the last of `selections`.
    static func textRange(of selections: [PDFSelection], on page: PDFPage) -> NSRange? {
        let ranges = selections.compactMap { s -> NSRange? in
            guard s.numberOfTextRanges(on: page) > 0 else { return nil }
            let r = s.range(at: 0, on: page)
            return r.location == NSNotFound ? nil : r
        }
        guard let first = ranges.map(\.location).min(), let end = ranges.map({ NSMaxRange($0) }).max()
        else { return nil }
        return NSRange(location: first, length: end - first)
    }

    static let contextLength = 40

    private static func normalized(_ s: String) -> String {
        s.filter { !$0.isWhitespace && $0 != "-" && $0 != "\u{2010}" }
    }

    /// Up to `contextLength` characters of page text before and after `range`, as they are
    /// (W3C `prefix` and `suffix`).
    private static func context(of range: NSRange, in text: NSString) -> (String, String) {
        let beforeStart = max(0, range.location - contextLength)
        let afterEnd = min(text.length, NSMaxRange(range) + contextLength)
        return (text.substring(with: NSRange(location: beforeStart, length: range.location - beforeStart)),
                text.substring(with: NSRange(location: NSMaxRange(range), length: afterEnd - NSMaxRange(range))))
    }

    /// How many characters of context agree, reading outwards from the highlight. Whitespace
    /// and hyphens are ignored, so a re-flowed paragraph still matches.
    private static func contextScore(_ anchor: HighlightAnchor, range: NSRange, in text: NSString) -> Int {
        guard anchor.before != nil || anchor.after != nil else { return 0 }
        let (before, after) = context(of: range, in: text)
        let b = zip(normalized(anchor.before ?? "").reversed(), normalized(before).reversed()).prefix { $0 == $1 }.count
        let a = zip(normalized(anchor.after ?? ""), normalized(after)).prefix { $0 == $1 }.count
        return a + b
    }

    /// The page-space rects of a highlight's quadrilaterals, top to bottom.
    static func quadRects(of annotation: PDFAnnotation) -> [CGRect] {
        let points = (annotation.quadrilateralPoints ?? []).map { $0.pointValue }
        guard points.count >= 4 else { return [annotation.bounds] }
        let origin = annotation.bounds.origin
        return stride(from: 0, to: points.count - 3, by: 4).map { i in
            let quad = points[i..<(i + 4)]
            let xs = quad.map(\.x), ys = quad.map(\.y)
            return CGRect(x: xs.min()! + origin.x, y: ys.min()! + origin.y,
                          width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
        .sorted { $0.maxY > $1.maxY }
    }

    // MARK: Placing

    struct Placement {
        var pageIndex: Int
        var selection: PDFSelection
        /// The anchor, updated to where it was placed.
        var anchor: HighlightAnchor
    }

    /// Finds where `anchor` belongs in `pdf`, or nil when its text is gone.
    static func place(_ anchor: HighlightAnchor, in pdf: PDFDocument, index: SyncTeXIndex?,
                      sources: SourceCache, pageText: (Int) -> NSString) -> Placement? {
        var updated = anchor
        var targetPage = min(max(anchor.page, 0), pdf.pageCount - 1)
        var region = anchor.bounds

        if let index, let file = anchor.file, let oldLine = anchor.line {
            let line = relocate(line: oldLine, sourceText: anchor.sourceText, in: file, sources: sources)
            if let location = index.pdfLocation(file: file, line: line),
               let page = pdf.page(at: location.pageIndex) {
                let media = page.bounds(for: .mediaBox)
                targetPage = location.pageIndex
                region = location.rects
                    .map { CGRect(x: media.minX + $0.minX, y: media.maxY - $0.maxY, width: $0.width, height: $0.height) }
                    .reduce(CGRect.null) { $0.union($1) }
                updated.line = line
                updated.sourceText = sources.line(line, of: file) ?? anchor.sourceText
            }
        }

        guard let regex = textPattern(for: anchor.text) else { return nil }
        // Candidates on the target page and its neighbours (the text may have crossed a page
        // break). The best surrounding-text match wins; then the target page; then the one
        // nearest to where SyncTeX puts the source line.
        typealias Candidate = (pageIndex: Int, range: NSRange, score: Int, onTarget: Bool, distance: CGFloat)
        var best: Candidate?
        func better(_ a: Candidate, than b: Candidate) -> Bool {
            if a.score != b.score { return a.score > b.score }
            if a.onTarget != b.onTarget { return a.onTarget }
            return a.distance < b.distance
        }
        for pageIndex in [targetPage, targetPage + 1, targetPage - 1] where (0..<pdf.pageCount).contains(pageIndex) {
            guard let page = pdf.page(at: pageIndex) else { continue }
            let text = pageText(pageIndex)
            for match in regex.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
                let onTarget = pageIndex == targetPage
                var d: CGFloat = 0
                if onTarget, !region.isNull, let selection = page.selection(for: match.range) {
                    let first = selection.selectionsByLine().first?.bounds(for: page) ?? selection.bounds(for: page)
                    d = distance(first, region)
                }
                let candidate = (pageIndex, match.range, contextScore(anchor, range: match.range, in: text), onTarget, d)
                if best.map({ better(candidate, than: $0) }) ?? true { best = candidate }
            }
        }
        guard let best, let page = pdf.page(at: best.pageIndex),
              let selection = page.selection(for: best.range) else { return nil }
        updated.page = best.pageIndex
        updated.bounds = selection.bounds(for: page)
        updated.text = pageText(best.pageIndex).substring(with: best.range)
        (updated.before, updated.after) = context(of: best.range, in: pageText(best.pageIndex))
        return Placement(pageIndex: best.pageIndex, selection: selection, anchor: updated)
    }

    /// The current number of a source line that was `line` with content `sourceText`: the line
    /// itself if unchanged, otherwise the nearest line with the same content.
    static func relocate(line: Int, sourceText: String?, in file: String, sources: SourceCache) -> Int {
        guard let sourceText, let lines = sources.lines(of: file) else { return line }
        let wanted = sourceText.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return line }
        func matches(_ n: Int) -> Bool {
            lines.indices.contains(n - 1) && lines[n - 1].trimmingCharacters(in: .whitespaces) == wanted
        }
        if matches(line) { return line }
        for offset in 1...max(lines.count, 1) {
            if matches(line - offset) { return line - offset }
            if matches(line + offset) { return line + offset }
        }
        return line
    }

    /// Matches the text again after a re-layout: whitespace, line breaks and hyphens between
    /// any two characters are ignored.
    private static func textPattern(for text: String) -> NSRegularExpression? {
        let chars = text.filter { !$0.isWhitespace && $0 != "-" && $0 != "\u{2010}" }
        guard !chars.isEmpty else { return nil }
        let pattern = chars.map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: "[\\s\\-\u{2010}]*")
        return try? NSRegularExpression(pattern: pattern)
    }

    /// Distance between rects, with vertical offsets weighted more (lines matter more than columns).
    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let dx = max(b.minX - a.maxX, 0, a.minX - b.maxX)
        let dy = max(b.minY - a.maxY, 0, a.minY - b.maxY)
        return dx + 4 * dy
    }

    /// A highlight annotation covering `lines` (one selection per typeset line) on `page`.
    static func makeAnnotation(lines: [PDFSelection], on page: PDFPage, color: NSColor) -> PDFAnnotation? {
        let rects = lines
            .filter { $0.pages.contains(page) }
            .map { $0.bounds(for: page) }
            .filter { $0.width > 0.5 && $0.height > 0.5 }
            .map(markerRect(for:))
        guard !rects.isEmpty else { return nil }
        let bounds = rects.reduce(CGRect.null) { $0.union($1) }
        let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
        annotation.color = color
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
        return annotation
    }

    /// Selection bounds hug the glyphs; extend them a bit, mostly upwards (PDF y points up).
    private static func markerRect(for r: CGRect) -> CGRect {
        let h: CGFloat = r.height
        return CGRect(x: r.minX, y: r.minY - 0.10 * h, width: r.width, height: 1.32 * h)
    }
}
