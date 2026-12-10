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
    fileprivate struct Collection: Encodable {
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

    fileprivate struct Page: Encodable {
        var type = "AnnotationPage"
        var startIndex = 0
        var items: [Annotation]
    }

    fileprivate struct Annotation: Codable {
        var id = "urn:uuid:" + UUID().uuidString.lowercased()
        var type = "Annotation"
        var motivation = "highlighting"
        var created: String?
        var body: [Body]?
        var stylesheet: Stylesheet?
        var target: [Target]
    }

    fileprivate struct Body: Codable {
        var type = "TextualBody"
        var value: String
        var format = "text/plain"
        var purpose = "commenting"
    }

    fileprivate struct Stylesheet: Codable {
        var type = "CssStylesheet"
        var value: String
    }

    fileprivate struct Target: Codable {
        var type = "SpecificResource"
        var source: String
        var styleClass: String?
        var selector: [Selector]
    }

    fileprivate struct Selector: Codable {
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

    // Lenient decoding, for sidecars written or edited by other programs: properties with a
    // default may be left out, and `body`, `target` and `selector` may be a single object
    // instead of an array, as the Web Annotation model allows.

    fileprivate static func decodeOneOrMany<T: Decodable, K: CodingKey>(_ type: T.Type, in c: KeyedDecodingContainer<K>,
                                                                   forKey key: K) throws -> [T]? {
        if let many = try? c.decodeIfPresent([T].self, forKey: key) { return many }
        return try c.decodeIfPresent(T.self, forKey: key).map { [$0] }
    }

    private static let pdfFragmentSpec = "http://tools.ietf.org/rfc/rfc8118"
    private static let textFragmentSpec = "http://tools.ietf.org/rfc/rfc5147"
    private static let styleClass = "marker"

    static func url(for pdfURL: URL) -> URL {
        pdfURL.deletingPathExtension().appendingPathExtension("highlights.json")
    }

    /// What a sidecar holds: the anchors, and the annotations this app cannot map to a
    /// highlight (JSON data of an array), which are kept and written back as they are.
    struct Contents {
        var anchors: [HighlightAnchor] = []
        var unmapped: Data?
    }

    /// The contents of sidecar data, or nil if it is not an annotation collection. Each
    /// annotation is read on its own, so one this app cannot read does not spoil the rest.
    /// `pageBox` gives the media box of a page, to convert PDF fragments.
    static func decode(_ data: Data, for pdfURL: URL, pageBox: (Int) -> CGRect?) -> Contents? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = root["first"] as? [String: Any] else { return nil }
        let rawItems = (first["items"] as? [Any]) ?? first["items"].map { [$0] } ?? []
        let base = pdfURL.deletingLastPathComponent()
        let dates = ISO8601DateFormatter()
        let decoder = JSONDecoder()
        var contents = Contents()
        var unmapped: [Any] = []
        for raw in rawItems {
            if raw is [String: Any], let itemData = try? JSONSerialization.data(withJSONObject: raw),
               let item = try? decoder.decode(Annotation.self, from: itemData),
               let anchor = anchor(from: item, base: base, dates: dates, pageBox: pageBox) {
                contents.anchors.append(anchor)
            } else {
                unmapped.append(raw)
            }
        }
        if !unmapped.isEmpty, JSONSerialization.isValidJSONObject(unmapped) {
            contents.unmapped = try? JSONSerialization.data(withJSONObject: unmapped)
        }
        return contents
    }

    private static func anchor(from item: Annotation, base: URL, dates: ISO8601DateFormatter,
                               pageBox: (Int) -> CGRect?) -> HighlightAnchor? {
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

    /// Writes the anchors and the `unmapped` annotations (see `Contents`), or removes the file
    /// when there are none. Returns the data written (nil if the file was removed or could not
    /// be written).
    static func save(_ anchors: [HighlightAnchor], unmapped: Data?, for pdfURL: URL,
                     pageBox: (Int) -> CGRect?) -> Data? {
        let target = url(for: pdfURL)
        let extra = unmapped.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] } ?? []
        guard !anchors.isEmpty || !extra.isEmpty else {
            try? FileManager.default.removeItem(at: target)
            return nil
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
        guard var data = try? encoder.encode(collection) else { return nil }
        if !extra.isEmpty {
            guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var first = root["first"] as? [String: Any] else { return nil }
            first["items"] = (first["items"] as? [Any] ?? []) + extra
            root["first"] = first
            root["total"] = items.count + extra.count
            guard let merged = try? JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            data = merged
        }
        guard (try? data.write(to: target, options: .atomic)) != nil else { return nil }
        return data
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

    /// The typeset lines of `selection`, each with usable bounds. PDFKit's own drag selections
    /// sometimes come without geometry (lines with null bounds, seen in tables with shaded
    /// cells); such a selection is built again from its character ranges, or, failing that,
    /// selected again by the rectangle it covers. Empty if all fails.
    static func lines(of selection: PDFSelection) -> [PDFSelection] {
        let lines = selection.selectionsByLine()
        if !lines.isEmpty, lines.allSatisfy(hasGeometry) { return lines }
        // The same text built again from its character ranges has geometry.
        let rebuilt = selection.pages.flatMap { page -> [PDFSelection] in
            (0..<selection.numberOfTextRanges(on: page)).compactMap { i in
                let range = selection.range(at: i, on: page)
                return range.length > 0 ? page.selection(for: range) : nil
            }
        }
        let rebuiltLines = rebuilt.flatMap { $0.selectionsByLine() }
        if !rebuiltLines.isEmpty, rebuiltLines.allSatisfy(hasGeometry) { return rebuiltLines }
        // Last resort: select by the rectangle the selection covers.
        return selection.pages.flatMap { page -> [PDFSelection] in
            let b = selection.bounds(for: page)
            guard isUsable(b),
                  let again = page.selection(for: b.insetBy(dx: 0.5, dy: min(b.height * 0.25, 2)))
            else { return [] }
            return again.selectionsByLine().filter(hasGeometry)
        }
    }

    /// The table cell at `point`, as text: a shaded cell (e.g. `\\cellcolor`) by its background,
    /// anywhere inside it; otherwise by the gaps around the word there (`cell(at:on:)`).
    static func cellSelection(at point: CGPoint, on page: PDFPage) -> PDFSelection? {
        if let rect = shadedArea(at: point, on: page),
           let selection = page.selection(for: rect.insetBy(dx: 0.5, dy: 0.5)),
           !(selection.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !lines(of: selection).isEmpty {
            return selection
        }
        return cell(at: point, on: page)
    }

    /// The bounds (page space) of the area of uniform, non-white background colour around
    /// `point`, found by rendering the page near it and filling outward from the point. Glyphs
    /// in the area are holes in the fill and do not matter for its bounds. Nil on white, or if
    /// the area is not a small box (e.g. a large coloured figure).
    static func shadedArea(at point: CGPoint, on page: PDFPage) -> CGRect? {
        let scale: CGFloat = 4
        let region = CGRect(x: point.x - 90, y: point.y - 25, width: 180, height: 50)
            .intersection(page.bounds(for: .mediaBox))
        let width = Int(region.width * scale), height = Int(region.height * scale)
        guard page.rotation == 0, width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data
        else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let media = page.bounds(for: .mediaBox)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: media.minX - region.minX, y: media.minY - region.minY)
        // Only the page's own content: a highlight must not pass for a shaded cell.
        let showsAnnotations = page.displaysAnnotations
        page.displaysAnnotations = false
        page.draw(with: .mediaBox, to: context)
        page.displaysAnnotations = showsAnnotations

        // CGContext memory is top-down; y counts up from the bottom here.
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        func color(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = ((height - 1 - y) * width + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
        }
        let sx = Int((point.x - region.minX) * scale), sy = Int((point.y - region.minY) * scale)
        guard sx >= 0, sx < width, sy >= 0, sy < height else { return nil }
        // Start on background, not on a glyph: the nearest pixel that is not dark.
        func isDark(_ c: (Int, Int, Int)) -> Bool { c.0 + c.1 + c.2 < 3 * 140 }
        var seed: (Int, Int)?
        search: for r in 0..<Int(4 * scale) {
            for dy in -r...r { for dx in -r...r where abs(dx) == r || abs(dy) == r {
                let x = sx + dx, y = sy + dy
                if x >= 0, x < width, y >= 0, y < height, !isDark(color(x, y)) { seed = (x, y); break search }
            } }
        }
        guard let seed else { return nil }
        let target = color(seed.0, seed.1)
        guard target.0 + target.1 + target.2 < 3 * 250 else { return nil }   // white: no shading
        func matches(_ c: (Int, Int, Int)) -> Bool {
            abs(c.0 - target.0) <= 6 && abs(c.1 - target.1) <= 6 && abs(c.2 - target.2) <= 6
        }
        var visited = [Bool](repeating: false, count: width * height)
        var stack = [seed]
        visited[seed.1 * width + seed.0] = true
        var minX = seed.0, maxX = seed.0, minY = seed.1, maxY = seed.1
        while let (x, y) = stack.popLast() {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            for (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
            where nx >= 0 && nx < width && ny >= 0 && ny < height && !visited[ny * width + nx] {
                visited[ny * width + nx] = true
                if matches(color(nx, ny)) { stack.append((nx, ny)) }
            }
        }
        // Touching the rendered region's edge: not a cell-sized box.
        guard minX > 0, minY > 0, maxX < width - 1, maxY < height - 1 else { return nil }
        let rect = CGRect(x: region.minX + CGFloat(minX) / scale, y: region.minY + CGFloat(minY) / scale,
                          width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale)
        return rect.width >= 3 && rect.height >= 3 ? rect : nil
    }

    /// The table cell at `point`: the word there, extended left and right over word spaces up to
    /// the wider gaps between columns. Nil unless the line is a table row: one of its wide gaps
    /// must stay empty in the rows just above and below (in running text, wide gaps are
    /// sentence spaces with text above and below them), so a click in running text picks nothing.
    static func cell(at point: CGPoint, on page: PDFPage) -> PDFSelection? {
        func isBlank(_ s: PDFSelection) -> Bool {
            (s.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        func isBullet(_ s: PDFSelection) -> Bool {
            let text = (s.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty && text.count <= 2 && text.allSatisfy { "•◦‣▪▸∙·*–—-".contains($0) }
        }
        guard let word = page.selectionForWord(at: point), !isBlank(word) else { return nil }
        let base = word.bounds(for: page)
        guard isUsable(base), base.insetBy(dx: -1, dy: -1).contains(point) else { return nil }

        /// The word (or space) just beyond `r` on that side, on the clicked line.
        func neighbor(_ right: Bool, of r: CGRect) -> (PDFSelection, CGRect)? {
            let x = right ? r.maxX + 0.5 : r.minX - 0.5
            guard let next = page.selectionForWord(at: CGPoint(x: x, y: base.midY)) else { return nil }
            let b = next.bounds(for: page)
            guard isUsable(b), min(b.maxY, base.maxY) - max(b.minY, base.minY) > base.height * 0.5,
                  right ? b.maxX > r.maxX + 0.1 : b.minX < r.minX - 0.1 else { return nil }
            return (next, b)
        }
        /// Wider than a word space, relative to the line height (a space's bounds span the line).
        func isWide(_ gap: CGRect) -> Bool { gap.width > gap.height * 0.65 }
        /// Not spanned by a word in the rows just above and below, as a column gap.
        func isAligned(_ gap: CGRect) -> Bool {
            ![1.0, 1.2, 1.45, -1.0, -1.2, -1.45].contains { step in
                let probe = CGPoint(x: gap.midX, y: gap.midY + gap.height * step)
                guard let word = page.selectionForWord(at: probe), !isBlank(word) else { return false }
                return word.bounds(for: page).insetBy(dx: -0.5, dy: -0.5).contains(probe)
            }
        }
        /// The gap after a list bullet at the start of a line is aligned like a column, but is not one.
        func followsBullet(_ gap: CGRect) -> Bool {
            guard let (label, lb) = neighbor(false, of: gap), isBullet(label),
                  let line = page.selectionForLine(at: CGPoint(x: lb.midX, y: lb.midY)) else { return false }
            return lb.minX - line.bounds(for: page).minX < 1
        }

        let merged = (word.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isWhitespace)
        var rect = base
        var edges: [CGRect] = []   // the wide gaps the cell ends at
        if !merged {
            for right in [true, false] {
                for _ in 0..<64 {
                    guard let (next, b) = neighbor(right, of: rect) else { break }
                    if !isBlank(next) {
                        rect = rect.union(b)   // e.g. punctuation right after the word
                        continue
                    }
                    if isWide(b) {
                        if !followsBullet(b) { edges.append(b) }
                        break
                    }
                    guard let (after, ab) = neighbor(right, of: b), !isBlank(after) else { break }
                    rect = rect.union(ab)
                }
            }
            guard !edges.isEmpty else { return nil }
        }

        // Is the line a table row? Check the cell's own edges first, then the rest of the row.
        var isRow = edges.contains(where: isAligned)
        if !isRow {
            scan: for right in [true, false] {
                var r = rect
                for _ in 0..<200 {
                    guard let (next, b) = neighbor(right, of: r) else { break }
                    if isBlank(next), isWide(b), !followsBullet(b), isAligned(b) { isRow = true; break scan }
                    r = b
                }
            }
        }
        guard isRow else { return nil }
        if merged {
            // PDFKit sometimes takes a whole row of numbers for one word.
            return part(of: base, at: point, on: page)
        }
        return page.selection(for: rect.insetBy(dx: 0.5, dy: min(rect.height * 0.25, 2)))
    }

    /// The part of a "word" PDFKit took for one although it spans several table cells: the run of
    /// glyphs at `point`, split where the glyphs are far apart. Glyph positions come from
    /// selecting small rectangles (a rectangle selects the glyphs whose centre it contains), as
    /// the page's character bounds can be wrong.
    private static func part(of word: CGRect, at point: CGPoint, on page: PDFPage) -> PDFSelection? {
        let band = CGRect(x: 0, y: word.midY - word.height * 0.2, width: 0.5, height: word.height * 0.4)
        var centers: [CGFloat] = []
        for x in stride(from: word.minX, through: word.maxX, by: 0.25) {
            let probe = band.offsetBy(dx: x - 0.25, dy: 0)
            let text = page.selection(for: probe)?.string ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let last = centers.last, x - last < 0.6 { continue }   // the same glyph
            centers.append(x)
        }
        let groups = centers.reduce(into: [[CGFloat]]()) { groups, x in
            if let last = groups.last?.last, x - last <= word.height * 0.9 {
                groups[groups.count - 1].append(x)
            } else {
                groups.append([x])
            }
        }
        func distance(_ g: [CGFloat]) -> CGFloat { max(g.first! - point.x, 0, point.x - g.last!) }
        guard let group = groups.min(by: { distance($0) < distance($1) }),
              distance(group) <= word.height * 0.6 else { return nil }
        let rect = CGRect(x: group.first! - 1, y: word.minY + word.height * 0.25,
                          width: group.last! - group.first! + 2, height: word.height * 0.5)
        return page.selection(for: rect)
    }

    /// Whether the selection has a non-empty rectangle on each of its pages.
    static func hasGeometry(_ selection: PDFSelection) -> Bool {
        !selection.pages.isEmpty && selection.pages.allSatisfy { isUsable(selection.bounds(for: $0)) }
    }

    private static func isUsable(_ r: CGRect) -> Bool {
        !r.isNull && !r.isInfinite && r.width > 0.5 && r.height > 0.5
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

nonisolated extension HighlightStore.Annotation {
    private enum CodingKeys: String, CodingKey { case id, motivation, created, body, stylesheet, target }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let id = try c.decodeIfPresent(String.self, forKey: .id) { self.id = id }
        motivation = try c.decodeIfPresent(String.self, forKey: .motivation) ?? motivation
        created = try c.decodeIfPresent(String.self, forKey: .created)
        body = try HighlightStore.decodeOneOrMany(HighlightStore.Body.self, in: c, forKey: .body)
        stylesheet = try c.decodeIfPresent(HighlightStore.Stylesheet.self, forKey: .stylesheet)
        target = try HighlightStore.decodeOneOrMany(HighlightStore.Target.self, in: c, forKey: .target) ?? []
    }
}

nonisolated extension HighlightStore.Body {
    private enum CodingKeys: String, CodingKey { case type, value, format, purpose }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? type
        value = try c.decode(String.self, forKey: .value)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? format
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? purpose
    }
}

nonisolated extension HighlightStore.Stylesheet {
    private enum CodingKeys: String, CodingKey { case value }

    init(from decoder: any Decoder) throws {
        value = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .value)
    }
}

nonisolated extension HighlightStore.Target {
    private enum CodingKeys: String, CodingKey { case source, styleClass, selector }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(String.self, forKey: .source)
        styleClass = try c.decodeIfPresent(String.self, forKey: .styleClass)
        selector = try HighlightStore.decodeOneOrMany(HighlightStore.Selector.self, in: c, forKey: .selector) ?? []
    }
}
