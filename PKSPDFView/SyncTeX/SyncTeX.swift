import Foundation
import CoreGraphics

/// A parsed `.synctex(.gz)` file.
///
/// All coordinates are in PDF points (big points), measured from the top-left
/// corner of the page with the y axis pointing down — the SyncTeX convention.
nonisolated struct SyncTeXIndex: Sendable {

    enum Kind: UInt8, Sendable {
        case vbox, hbox, voidVBox, voidHBox, current, kern, glue, math
        var isBox: Bool { self == .vbox || self == .hbox || self == .voidVBox || self == .voidHBox }
    }

    struct Record: Sendable {
        var kind: Kind
        var tag: Int32
        var line: Int32
        var x: Float
        var y: Float      // baseline
        var width: Float
        var height: Float
        var depth: Float
        /// Index (in the same page) of the innermost enclosing hbox, or -1.
        var parent: Int32

        var frame: CGRect {
            CGRect(x: CGFloat(x), y: CGFloat(y - height),
                   width: CGFloat(max(width, 0)), height: CGFloat(height + depth))
        }
    }

    struct SourceLocation: Sendable {
        var file: String
        var line: Int
    }

    struct PDFLocation: Sendable {
        var pageIndex: Int          // 0-based
        var rects: [CGRect]         // top-left origin, points
    }

    /// tag -> absolute input path
    private(set) var inputs: [Int32: String] = [:]
    /// pages[i] holds the records of PDF page i (0-based).
    private(set) var pages: [[Record]] = []

    // MARK: Loading

    /// The SyncTeX file belonging to a PDF, if any.
    static func syncTeXURL(for pdfURL: URL) -> URL? {
        let base = pdfURL.deletingPathExtension()
        let fm = FileManager.default
        for ext in ["synctex.gz", "synctex"] {
            let url = base.appendingPathExtension(ext)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    static func load(from url: URL) throws -> SyncTeXIndex {
        var data = try Data(contentsOf: url, options: .mappedIfSafe)
        if Gzip.isGzip(data) { data = try Gzip.decompress(data) }
        return parse(data, baseDirectory: url.deletingLastPathComponent())
    }

    // MARK: Parsing

    static func parse(_ data: Data, baseDirectory: URL) -> SyncTeXIndex {
        var index = SyncTeXIndex()
        var unit: Double = 1
        var magnification: Double = 1000
        var xOffset: Double = 0
        var yOffset: Double = 0
        var scale: Double { unit * magnification / 1000 / 65781.76 }

        var current: [Record] = []
        var currentPage = 0
        var hboxStack: [Int32] = []
        var inContent = false
        var lastV = 0

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let buf = raw.bindMemory(to: UInt8.self)
            let n = buf.count
            var start = 0

            while start < n {
                var end = start
                while end < n, buf[end] != 0x0A { end += 1 }
                defer { start = end + 1 }
                guard end > start else { continue }
                var lineEnd = end
                if buf[lineEnd - 1] == 0x0D { lineEnd -= 1 }
                let first = buf[start]

                // Cursor-based number reading within [start+1, lineEnd).
                var p = start + 1
                func readInt(previous: Int = 0) -> Int? {
                    guard p < lineEnd else { return nil }
                    if buf[p] == UInt8(ascii: "=") { p += 1; return previous }
                    var neg = false
                    if buf[p] == UInt8(ascii: "-") { neg = true; p += 1 } else if buf[p] == UInt8(ascii: "+") { p += 1 }
                    var value = 0
                    var any = false
                    while p < lineEnd, buf[p] >= 48, buf[p] <= 57 {
                        value = value &* 10 &+ Int(buf[p] - 48)
                        p += 1
                        any = true
                    }
                    return any ? (neg ? -value : value) : nil
                }
                func skip(_ c: Character) -> Bool {
                    guard p < lineEnd, buf[p] == c.asciiValue! else { return false }
                    p += 1
                    return true
                }
                func header(_ prefix: String) -> String? {
                    let bytes = Array(prefix.utf8)
                    guard lineEnd - start >= bytes.count else { return nil }
                    for (k, b) in bytes.enumerated() where buf[start + k] != b { return nil }
                    return String(decoding: UnsafeBufferPointer(rebasing: buf[(start + bytes.count)..<lineEnd]), as: UTF8.self)
                }

                // Header / bookkeeping lines (may also appear inside content).
                if first == UInt8(ascii: "I"), let rest = header("Input:") {
                    if let colon = rest.firstIndex(of: ":"), let tag = Int32(rest[..<colon]) {
                        let path = String(rest[rest.index(after: colon)...])
                        index.inputs[tag] = resolveInput(path, baseDirectory: baseDirectory)
                    }
                    continue
                }
                if !inContent {
                    if let v = header("Unit:"), let d = Double(v) { unit = d }
                    else if let v = header("Magnification:"), let d = Double(v), d > 0 { magnification = d }
                    else if let v = header("X Offset:"), let d = Double(v) { xOffset = d }
                    else if let v = header("Y Offset:"), let d = Double(v) { yOffset = d }
                    else if header("Content:") != nil { inContent = true }
                    continue
                }
                if header("Postamble:") != nil { break }

                func toX(_ v: Int) -> Float { Float((Double(v) + xOffset) * scale) }
                func toY(_ v: Int) -> Float { Float((Double(v) + yOffset) * scale) }
                func toLen(_ v: Int) -> Float { Float(Double(v) * scale) }

                switch first {
                case UInt8(ascii: "{"):
                    currentPage = readInt() ?? (index.pages.count + 1)
                    current = []
                    hboxStack = []

                case UInt8(ascii: "}"):
                    let i = max(currentPage - 1, 0)
                    while index.pages.count <= i { index.pages.append([]) }
                    index.pages[i] = current
                    current = []
                    hboxStack = []

                case UInt8(ascii: ")"):
                    _ = hboxStack.popLast()

                case UInt8(ascii: "["), UInt8(ascii: "("), UInt8(ascii: "v"), UInt8(ascii: "h"),
                     UInt8(ascii: "x"), UInt8(ascii: "k"), UInt8(ascii: "g"), UInt8(ascii: "$"):
                    // link: tag,line[,column]:h,v[:W[,H,D]]
                    guard let tag = readInt(), skip(","), let line = readInt() else { continue }
                    if skip(",") { _ = readInt() } // column, unused
                    guard skip(":"), let h = readInt(), skip(","), let v = readInt(previous: lastV) else { continue }
                    var w = 0, ht = 0, dp = 0
                    if skip(":") {
                        w = readInt() ?? 0
                        if skip(","), let a = readInt() { ht = a }
                        if skip(","), let b = readInt() { dp = b }
                    }
                    let kind: Kind = switch first {
                    case UInt8(ascii: "["): .vbox
                    case UInt8(ascii: "("): .hbox
                    case UInt8(ascii: "v"): .voidVBox
                    case UInt8(ascii: "h"): .voidHBox
                    case UInt8(ascii: "k"): .kern
                    case UInt8(ascii: "g"): .glue
                    case UInt8(ascii: "$"): .math
                    default: .current
                    }
                    let record = Record(kind: kind, tag: Int32(tag), line: Int32(line),
                                        x: toX(h), y: toY(v),
                                        width: toLen(w), height: toLen(ht), depth: toLen(dp),
                                        parent: hboxStack.last ?? -1)
                    lastV = v // raw value for the "=" shorthand
                    current.append(record)
                    if kind == .hbox { hboxStack.append(Int32(current.count - 1)) }

                default:
                    continue // "]", "!", forms, unknown records
                }
            }
        }
        return index
    }

    /// Relative input paths are relative to the directory TeX ran in. That is usually the PDF's
    /// directory, but with `latexmk -outdir=build` it is a parent of it.
    private static func resolveInput(_ path: String, baseDirectory: URL) -> String {
        let direct = URL(fileURLWithPath: path, relativeTo: baseDirectory).standardizedFileURL.path
        guard !path.hasPrefix("/") else { return direct }
        var dir = baseDirectory.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: direct) { return direct }
        for _ in 0..<3 where dir.path != "/" {
            let candidate = URL(fileURLWithPath: path, relativeTo: dir).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: candidate) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        return direct
    }

    // MARK: Inverse search (PDF -> source)

    /// `point` is in points from the top-left of the page.
    func sourceLocation(pageIndex: Int, point: CGPoint) -> SourceLocation? {
        guard pages.indices.contains(pageIndex) else { return nil }
        let records = pages[pageIndex]
        guard !records.isEmpty else { return nil }

        // 1. The innermost hbox (typeset line) containing the point, else the nearest one.
        var box: Int?
        var bestArea = CGFloat.infinity
        for (i, r) in records.enumerated() where r.kind == .hbox {
            let f = r.frame.insetBy(dx: -1, dy: -1)
            if f.contains(point), f.width * f.height < bestArea {
                box = i
                bestArea = f.width * f.height
            }
        }
        if box == nil {
            var nearest = CGFloat.infinity
            for (i, r) in records.enumerated() where r.kind == .hbox && r.width > 0 {
                let d = distance(from: point, to: r.frame)
                if d < nearest { box = i; nearest = d }
            }
        }

        // 2. Within the line, a proximity-weighted vote among its records. (TeX often tags
        //    the first record of a line with the *next* source line, so the single closest
        //    record is not reliable.)
        if let box {
            var scores: [Int64: (tag: Int32, line: Int32, score: Double)] = [:]
            for r in records where r.parent == Int32(box) && !r.kind.isBox {
                let dx = Double(CGFloat(r.x) - point.x) / 30
                let key = Int64(r.tag) << 32 | Int64(r.line)
                scores[key, default: (r.tag, r.line, 0)].score += exp(-dx * dx)
            }
            if let winner = scores.values.max(by: { $0.score < $1.score }) {
                return inputs[winner.tag].map { SourceLocation(file: $0, line: Int(winner.line)) }
            }
            return location(for: records[box])
        }

        // 3. No line boxes at all: the nearest record of any kind.
        var nearest: Int?
        var nearestDistance = CGFloat.infinity
        for (i, r) in records.enumerated() where r.kind != .vbox {
            let d = distance(from: point, to: r.frame)
            if d < nearestDistance { nearest = i; nearestDistance = d }
        }
        return nearest.flatMap { location(for: records[$0]) }
    }

    /// Distance from a point to a rect, weighting vertical offsets more heavily.
    private func distance(from point: CGPoint, to frame: CGRect) -> CGFloat {
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return dx * dx + 4 * dy * dy
    }

    private func location(for record: Record) -> SourceLocation? {
        guard let file = inputs[record.tag] else { return nil }
        return SourceLocation(file: file, line: Int(record.line))
    }

    // MARK: Forward search (source -> PDF)

    func pdfLocation(file: String, line: Int) -> PDFLocation? {
        let tags = tags(matching: file)
        guard !tags.isEmpty else { return nil }

        // Choose the target line: exact match, otherwise the closest following line,
        // otherwise the closest preceding one.
        var exact = false
        var after = Int32.max
        var before = Int32.min
        let wanted = Int32(line)
        for page in pages {
            for r in page where tags.contains(r.tag) && r.kind != .vbox {
                if r.line == wanted { exact = true; break }
                if r.line > wanted { after = min(after, r.line) } else { before = max(before, r.line) }
            }
            if exact { break }
        }
        let target: Int32 = exact ? wanted : (after != .max ? after : before)
        guard target != .min else { return nil }

        for (pageIndex, records) in pages.enumerated() {
            var rects: [CGRect] = []
            var usedParents = Set<Int32>()
            let matches = records.filter { tags.contains($0.tag) && $0.line == target && $0.kind != .vbox }
            // Prefer content (glyphs, kerns, glue, math): a box can carry the line number of
            // something it merely contains, e.g. the middle row of a matrix, whose parent box is
            // the whole display. Fall back to boxes when the line produced only boxes.
            let content = matches.filter { !$0.kind.isBox }
            for r in content.isEmpty ? matches : content {
                if r.parent >= 0 {
                    // Highlight the whole typeset line that contains this record.
                    if usedParents.insert(r.parent).inserted {
                        rects.append(records[Int(r.parent)].frame)
                    }
                } else if r.kind.isBox {
                    rects.append(r.frame)
                } else {
                    rects.append(CGRect(x: CGFloat(r.x) - 2, y: CGFloat(r.y) - 10, width: 4 + CGFloat(r.width), height: 13))
                }
            }
            if !rects.isEmpty {
                return PDFLocation(pageIndex: pageIndex, rects: merge(rects))
            }
        }
        return nil
    }

    private func tags(matching file: String) -> Set<Int32> {
        let wanted = URL(fileURLWithPath: file).standardizedFileURL.resolvingSymlinksInPath().path
        var exact = Set<Int32>()
        for (tag, path) in inputs
        where URL(fileURLWithPath: path).resolvingSymlinksInPath().path == wanted {
            exact.insert(tag)
        }
        if !exact.isEmpty { return exact }
        // Fall back to matching on file name only.
        let name = (wanted as NSString).lastPathComponent
        return Set(inputs.filter { ($0.value as NSString).lastPathComponent == name }.keys)
    }

    /// Unions rectangles that overlap vertically (same typeset line).
    private func merge(_ rects: [CGRect]) -> [CGRect] {
        var result: [CGRect] = []
        for r in rects.sorted(by: { $0.minY < $1.minY }) {
            if let lastRect = result.last, abs(lastRect.midY - r.midY) < 2 {
                result[result.count - 1] = lastRect.union(r)
            } else {
                result.append(r)
            }
        }
        return result
    }
}
