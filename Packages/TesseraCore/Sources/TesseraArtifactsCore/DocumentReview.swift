import Foundation

public enum DocumentReviewLimits {
    public static let sourceBytes = 262_144
    public static let quoteBytes = 16_384
    public static let comments = 128
    public static let blocks = 1024
    public static let jsonBytes = 65_536
    public static let draftBytes = 524_288
}
public enum ReviewDocumentKind: String, Codable, Sendable { case markdown, html, text }

/// Exactly one of path/address. Forwarded addresses are host-facing, never the
/// ephemeral localhost forwarding URL. Revision fingerprints the raw read bytes.
public struct ReviewDocumentIdentity: Codable, Equatable, Sendable {
    public var path: ReviewBytes?
    public var address: String?
    public var kind: ReviewDocumentKind
    public var revision: String
    public init(path: ReviewBytes? = nil, address: String? = nil, kind: ReviewDocumentKind, revision: String) {
        self.path = path; self.address = address; self.kind = kind; self.revision = revision
    }
}
public struct ReviewSourceRange: Codable, Equatable, Sendable {
    public var startLine: Int
    public var endLine: Int
    public init(startLine: Int, endLine: Int) { self.startLine = startLine; self.endLine = endLine }
}
/// One paragraph, heading, list-item paragraph, code block or table cell in
/// reading order. Text is rendered plain UTF-8, not Markdown source. Ranges are
/// inclusive original source lines; nested leaves must not duplicate text.
public struct ReviewRenderedBlock: Codable, Equatable, Sendable {
    public var id: String
    public var text: ReviewBytes
    public var source: ReviewSourceRange?
    public var headingPath: [String]
    public init(id: String, text: ReviewBytes, source: ReviewSourceRange? = nil, headingPath: [String] = []) {
        self.id = id; self.text = text; self.source = source; self.headingPath = headingPath
    }
    private enum CodingKeys: String, CodingKey { case id, text, source, headingPath }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); text = try c.decode(ReviewBytes.self, forKey: .text)
        source = try c.decodeIfPresent(ReviewSourceRange.self, forKey: .source)
        headingPath = try c.decodeIfPresent([String].self, forKey: .headingPath) ?? []
    }
}
public struct ReviewSelectionPoint: Codable, Equatable, Sendable {
    public var blockID: String
    /// UTF-8 byte offset in the original block text, on a Unicode scalar boundary.
    public var offset: Int
    public init(blockID: String, offset: Int) { self.blockID = blockID; self.offset = offset }
}
public struct ReviewTextSelection: Codable, Equatable, Sendable {
    public var start: ReviewSelectionPoint
    public var end: ReviewSelectionPoint
    public init(start: ReviewSelectionPoint, end: ReviewSelectionPoint) { self.start = start; self.end = end }
}
public struct ReviewCSSBox: Codable, Equatable, Sendable {
    public var x: Double; public var y: Double; public var width: Double; public var height: Double
    public var unit: String = "css_px"
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
}
public struct ReviewMarkedElement: Codable, Equatable, Sendable {
    public var locator: String
    public var tag: String
    public var alt: String?
    public var src: String?
    public var excerpt: String?
    /// Transient page observation only. Anchors always discard geometry.
    public var box: ReviewCSSBox?
    /// Native Markdown metadata. Untrusted page messages cannot supply it.
    public var source: ReviewSourceRange?
    public var headingPath: [String]?
    public init(locator: String, tag: String, alt: String? = nil, src: String? = nil, excerpt: String? = nil,
                box: ReviewCSSBox? = nil, source: ReviewSourceRange? = nil, headingPath: [String]? = nil) {
        self.source = source; self.headingPath = headingPath
        self.locator = locator; self.tag = tag; self.alt = alt; self.src = src; self.excerpt = excerpt; self.box = box
    }
}
public struct DocumentAnchorDetails: Codable, Equatable, Sendable {
    /// selection, lines, element
    public var kind: String
    public var quote: ReviewBytes
    /// Offset in normalized rendered UTF-8 stream, or exact raw bytes for lines.
    public var position: Int
    /// Every touched block, including its own heading path and source range.
    public var blocks: [ReviewRenderedBlock]
    public var element: ReviewMarkedElement?
    public init(kind: String, quote: ReviewBytes, position: Int = 0, blocks: [ReviewRenderedBlock] = [], element: ReviewMarkedElement? = nil) {
        self.kind = kind; self.quote = quote; self.position = position; self.blocks = blocks; self.element = element
    }
}

public enum DocumentReviewAnchoring {
    /// ASCII layout whitespace only. No case folding, Unicode normalization or
    /// replacement decoding. Invalid UTF-8 is accepted only by line anchors.
    public static func normalize(_ bytes: Data) -> Data {
        var out = Data(), space = false
        for b in bytes {
            if b == 9 || b == 10 || b == 13 || b == 32 { space = !out.isEmpty }
            else { if space { out.append(32) }; out.append(b); space = false }
        }
        return out
    }
    static func resource(_ document: ReviewDocumentIdentity) -> ReviewBytes {
        document.path ?? ReviewBytes(Data((document.address ?? "").utf8))
    }
    static func validateRange(_ range: ReviewSourceRange) throws {
        guard range.startLine > 0, range.endLine >= range.startLine, range.endLine <= DocumentReviewLimits.sourceBytes + 1 else { throw ChangesetError.invalidArgument }
    }
    static func validateBlocks(_ blocks: [ReviewRenderedBlock], markdown: Bool) throws {
        guard blocks.count <= DocumentReviewLimits.blocks, Set(blocks.map(\.id)).count == blocks.count else { throw ChangesetError.invalidArgument }
        var bytes = 0, metadata = 0
        for b in blocks {
            bytes += b.text.bytes.count; metadata += b.id.utf8.count + b.headingPath.reduce(0) { $0 + $1.utf8.count }
            guard !b.id.isEmpty, b.id.utf8.count <= 128, String(data: b.text.bytes, encoding: .utf8) != nil,
                  b.headingPath.count <= 16, b.headingPath.allSatisfy({ $0.utf8.count <= 1024 }),
                  bytes <= DocumentReviewLimits.sourceBytes, metadata <= 65_536 else { throw ChangesetError.invalidArgument }
            if let source = b.source { try validateRange(source) }
            else if markdown { throw ChangesetError.invalidArgument }
        }
    }
    /// A literal non-overlapping/overlapping byte search; lowest byte position
    /// wins a tie at equal distance. The whole input is bounded before search.
    static func matches(_ quote: Data, in bytes: Data) -> [Int] {
        guard !quote.isEmpty, quote.count <= bytes.count else { return [] }
        return matchOffsets(Array(quote), in: Array(bytes))
    }
    // Overlapping KMP matches, for both rendered bytes and heading paths.
    private static func matchOffsets<T: Equatable>(_ p: [T], in s: [T]) -> [Int] {
        guard !p.isEmpty, p.count <= s.count else { return [] }
        var prefix = Array(repeating: 0, count: p.count), n = 0
        if p.count > 1 { for i in 1..<p.count {
            while n > 0 && p[i] != p[n] { n = prefix[n - 1] }
            if p[i] == p[n] { n += 1 }; prefix[i] = n
        } }
        n = 0; var found: [Int] = []
        for i in s.indices {
            while n > 0 && s[i] != p[n] { n = prefix[n - 1] }
            if s[i] == p[n] { n += 1 }
            if n == p.count { found.append(i + 1 - n); n = prefix[n - 1] }
        }
        return found
    }
    private static func nearest(_ positions: [Int], to old: Int) -> Int? {
        positions.min { a, b in abs(a - old) == abs(b - old) ? a < b : abs(a - old) < abs(b - old) }
    }
    private static func stream(_ blocks: [ReviewRenderedBlock]) -> (Data, [Range<Int>]) {
        var bytes = Data(), ranges: [Range<Int>] = []
        for b in blocks {
            let value = normalize(b.text.bytes)
            if !value.isEmpty && !bytes.isEmpty { bytes.append(32) }
            let start = bytes.count; bytes.append(value); ranges.append(start..<bytes.count)
        }
        return (bytes, ranges)
    }
    private static func located(_ anchor: ReviewAnchor, blocks: [ReviewRenderedBlock], ranges: [Range<Int>], position: Int, length: Int) -> ReviewAnchor {
        var result = anchor
        let span = position..<(position + length)
        let first = lineIndex(position, rows: ranges)
        let touched = ranges.indices.dropFirst(first).prefix { ranges[$0].lowerBound < span.upperBound }
            .filter { ranges[$0].overlaps(span) }.map { blocks[$0] }
        result.document?.blocks = touched.map { block in
            var metadata = block; metadata.text = ReviewBytes(Data()); return metadata
        }
        result.document?.position = position
        let source = touched.compactMap(\.source)
        result.startLine = source.map(\.startLine).min() ?? 0
        result.endLine = source.map(\.endLine).max() ?? 0
        return result
    }
    public static func selection(document: ReviewDocumentIdentity, blocks: [ReviewRenderedBlock], selection: ReviewTextSelection, contents: Data? = nil) throws -> ReviewAnchor {
        try DocumentReviewCodec.validateIdentity(document)
        guard document.kind != .text else { throw ChangesetError.invalidArgument }
        if let contents { try DocumentReviewCodec.verifyContents(contents, document: document) }
        try validateBlocks(blocks, markdown: document.kind == .markdown)
        guard let a = blocks.firstIndex(where: { $0.id == selection.start.blockID }),
              let b = blocks.firstIndex(where: { $0.id == selection.end.blockID }), a <= b else { throw ChangesetError.invalidArgument }
        let first = blocks[a].text.bytes, last = blocks[b].text.bytes
        let lo = selection.start.offset, hi = selection.end.offset
        guard lo >= 0, lo <= first.count, hi >= 0, hi <= last.count, a != b || lo < hi,
              String(data: first.prefix(lo), encoding: .utf8) != nil,
              String(data: last.prefix(hi), encoding: .utf8) != nil else { throw ChangesetError.invalidArgument }
        var selected = Data()
        for i in a...b {
            if i > a { selected.append(32) }
            selected.append(blocks[i].text.bytes.subdata(in: (i == a ? lo : 0)..<(i == b ? hi : blocks[i].text.bytes.count)))
        }
        let quote = normalize(selected)
        guard !quote.isEmpty, quote.count <= DocumentReviewLimits.quoteBytes else { throw ChangesetError.invalidArgument }
        let (bytes, ranges) = stream(blocks)
        // Map the first selected non-whitespace byte to the rendered stream
        // exactly. Searching here would misplace a deliberately selected repeat.
        var position: Int?
        for i in a...b {
            let raw = blocks[i].text.bytes
            let lower = i == a ? lo : 0, upper = i == b ? hi : raw.count
            if let local = (lower..<upper).first(where: { ![9, 10, 13, 32].contains(raw[$0]) }) {
                let prefix = normalize(raw.prefix(local))
                let pendingSpace = !prefix.isEmpty && local > 0 && [9, 10, 13, 32].contains(raw[local - 1])
                position = ranges[i].lowerBound + prefix.count + (pendingSpace ? 1 : 0); break
            }
        }
        guard let position, position + quote.count <= bytes.count,
              bytes.subdata(in: position..<(position + quote.count)) == quote else { throw ChangesetError.invalidArgument }
        let details = DocumentAnchorDetails(kind: "selection", quote: ReviewBytes(quote), position: position)
        var anchor = ReviewAnchor(resourceKind: document.kind.rawValue, path: resource(document), startLine: 0, endLine: 0, quotedLines: [], document: details)
        anchor = located(anchor, blocks: blocks, ranges: ranges, position: position, length: quote.count)
        if document.kind == .html { anchor = try htmlLines(anchor, contents: document.path == nil ? nil : contents) }
        return anchor
    }
    /// Line anchors preserve CRLF and non-UTF-8 exactly. Markdown source view
    /// uses the same anchor collection; rendered matching uses its block map.
    public static func lines(document: ReviewDocumentIdentity, contents: Data, range: ReviewSourceRange) throws -> ReviewAnchor {
        try DocumentReviewCodec.validateIdentity(document); try validateRange(range)
        guard document.path != nil, document.kind != .html, contents.count <= DocumentReviewLimits.sourceBytes else { throw ChangesetError.invalidArgument }
        try DocumentReviewCodec.verifyContents(contents, document: document)
        let records = rawLines(contents)
        guard range.endLine <= records.count else { throw ChangesetError.invalidArgument }
        let start = records[range.startLine - 1].lowerBound, end = records[range.endLine - 1].upperBound
        let quote = contents.subdata(in: start..<end)
        guard quote.count <= DocumentReviewLimits.quoteBytes else { throw ChangesetError.invalidArgument }
        let quoted = (range.startLine...range.endLine).map { i -> ReviewBytes in
            var line = contents.subdata(in: records[i - 1]); if line.last == 10 { line.removeLast() }; return ReviewBytes(line)
        }
        return ReviewAnchor(resourceKind: document.kind.rawValue, path: resource(document), startLine: range.startLine,
                            endLine: range.endLine, quotedLines: quoted, document: .init(kind: "lines", quote: ReviewBytes(quote), position: start))
    }
    public static func element(document: ReviewDocumentIdentity, element: ReviewMarkedElement) throws -> ReviewAnchor {
        try DocumentReviewCodec.validateIdentity(document)
        guard document.kind != .text else { throw ChangesetError.invalidArgument }
        var e = try DocumentReviewPageContract.element(element); e.box = nil
        guard document.kind == .markdown || (e.source == nil && e.headingPath == nil) else { throw ChangesetError.invalidArgument }
        return ReviewAnchor(resourceKind: document.kind.rawValue, path: resource(document), startLine: e.source?.startLine ?? 0, endLine: e.source?.endLine ?? 0, quotedLines: [],
            document: .init(kind: "element", quote: ReviewBytes(Data((e.alt ?? e.excerpt ?? e.src ?? e.tag).utf8)), element: e))
    }
    /// First range whose end follows position, skipping empty blocks.
    private static func lineIndex(_ position: Int, rows: [Range<Int>]) -> Int {
        var lo = 0, hi = rows.count
        while lo < hi { let mid = lo + (hi - lo) / 2; if rows[mid].upperBound <= position { lo = mid + 1 } else { hi = mid } }
        return lo
    }
    static func rawLines(_ bytes: Data) -> [Range<Int>] {
        var result: [Range<Int>] = [], start = 0
        for (i, b) in bytes.enumerated() where b == 10 { result.append(start..<(i + 1)); start = i + 1 }
        if start < bytes.count { result.append(start..<bytes.count) }
        return result
    }
    private static func htmlLines(_ anchor: ReviewAnchor, contents: Data?) throws -> ReviewAnchor {
        var result = anchor; result.startLine = 0; result.endLine = 0; result.document?.blocks = []
        guard let contents else { return result }
        guard contents.count <= DocumentReviewLimits.sourceBytes else { throw ChangesetError.invalidArgument }
        let quote = anchor.document!.quote.bytes, found = matches(quote, in: contents)
        // Only byte-exact unique source occurrences warrant source lines. No
        // invented entity decoding, tag stripping or replacement UTF-8 mapping.
        if found.count == 1 {
            let p = found[0]
            result.startLine = 1 + contents.prefix(p).filter { $0 == 10 }.count
            result.endLine = result.startLine + contents.subdata(in: p..<(p + quote.count)).filter { $0 == 10 }.count
        }
        return result
    }
    private final class ReanchorSource {
        let document: ReviewDocumentIdentity
        let contents: Data?
        let blocks: [ReviewRenderedBlock]
        let bytes: Data
        let ranges: [Range<Int>]
        let rows: [Range<Int>]
        let candidates: [ReviewMarkedElement]
        lazy var elementsByLocator = Dictionary(grouping: candidates) { Data($0.locator.utf8) }
        lazy var headingSections: (paths: [[String]], starts: [Int]) = {
            var paths: [[String]] = [], starts: [Int] = []
            for (block, range) in zip(blocks, ranges) where !range.isEmpty && paths.last != block.headingPath {
                paths.append(block.headingPath); starts.append(range.lowerBound)
            }
            starts.append(bytes.count)
            return (paths, starts)
        }()

        init(document: ReviewDocumentIdentity, contents: Data?, blocks: [ReviewRenderedBlock],
             elements: [ReviewMarkedElement], kinds: Set<String>) throws {
            try DocumentReviewCodec.validateIdentity(document)
            if let contents {
                guard contents.count <= DocumentReviewLimits.sourceBytes else { throw ChangesetError.invalidArgument }
                try DocumentReviewCodec.verifyContents(contents, document: document)
            }
            self.document = document; self.contents = contents; self.blocks = blocks
            if kinds.contains("selection") {
                try validateBlocks(blocks, markdown: document.kind == .markdown)
                (bytes, ranges) = stream(blocks)
            } else { bytes = Data(); ranges = [] }
            rows = kinds.contains("lines") ? contents.map(rawLines) ?? [] : []
            if kinds.contains("element") {
                guard elements.count <= DocumentReviewLimits.blocks else { throw ChangesetError.invalidArgument }
                candidates = try elements.map { value in
                    let e = try DocumentReviewPageContract.element(value)
                    guard document.kind == .markdown || (e.source == nil && e.headingPath == nil) else { throw ChangesetError.invalidArgument }
                    return e
                }
            } else { candidates = [] }
        }
    }

    public static func reanchor(_ anchor: ReviewAnchor, document: ReviewDocumentIdentity, contents: Data? = nil,
                                blocks: [ReviewRenderedBlock] = [], elements: [ReviewMarkedElement] = []) throws -> ReviewAnchorResult {
        try DocumentReviewCodec.validateAnchor(anchor)
        let source = try ReanchorSource(document: document, contents: contents, blocks: blocks, elements: elements,
                                       kinds: [anchor.document!.kind])
        return try reanchor(anchor, source: source)
    }
    private static func matchingHeadings(_ positions: [Int], details: DocumentAnchorDetails, source: ReanchorSource) -> [Int] {
        // A paragraph can split or join without changing the headings the quote spans.
        var saved: [[String]] = []
        for block in details.blocks where saved.last != block.headingPath { saved.append(block.headingPath) }
        let (paths, starts) = source.headingSections
        var remaining = positions[...], found: [Int] = []
        let lastByte = details.quote.bytes.count - 1
        for first in matchOffsets(saved, in: paths) {
            let last = first + saved.count - 1
            // Both endpoints must fall in their respective heading sections.
            let lower = max(starts[first], starts[last] - lastByte)
            let upper = min(starts[first + 1], starts[last + 1] - lastByte)
            remaining = remaining.drop { $0 < lower }
            let inSection = remaining.prefix { $0 < upper }
            found.append(contentsOf: inSection); remaining = remaining.dropFirst(inSection.count)
        }
        return found
    }
    private static func reanchor(_ anchor: ReviewAnchor, source: ReanchorSource) throws -> ReviewAnchorResult {
        let document = source.document, contents = source.contents, blocks = source.blocks
        guard anchor.resourceKind == document.kind.rawValue, anchor.path == resource(document) else { throw ChangesetError.invalidArgument }
        let details = anchor.document!
        var result = anchor
        if details.kind == "element" {
            let candidates = source.candidates
            let old = try DocumentReviewPageContract.element(details.element!)
            // A sibling insertion can give another element the same ordinal.
            let positional = document.kind == .html && old.locator.contains(":nth-of-type(")
            var found = positional ? [] : (source.elementsByLocator[Data(old.locator.utf8)] ?? []).filter { $0.tag == old.tag }
            if found.isEmpty {
                if document.kind == .html {
                    let fields = [\ReviewMarkedElement.excerpt, \.alt, \.src].filter { old[keyPath: $0]?.isEmpty == false }
                    if !fields.isEmpty {
                        found = candidates.filter { e in e.tag == old.tag && fields.allSatisfy {
                            (e[keyPath: $0] ?? "").utf8.elementsEqual(old[keyPath: $0]!.utf8)
                        } }
                    }
                } else if let label = old.excerpt ?? old.alt, !label.isEmpty {
                    found = candidates.filter { $0.tag == old.tag && ($0.excerpt ?? $0.alt ?? "").utf8.elementsEqual(label.utf8) }
                }
            }
            // Duplicate locators/fallback matches have no reliable DOM order.
            guard found.count == 1,
                  document.kind != .html || source.elementsByLocator[Data(found[0].locator.utf8)]?.count == 1
            else { return .init(state: "missing", anchor: anchor) }
            var e = found[0]; e.box = nil
            result.document?.element = e
            if document.kind == .markdown { result.startLine = e.source?.startLine ?? 0; result.endLine = e.source?.endLine ?? 0 }
        } else if details.kind == "lines" {
            guard let contents, !details.quote.bytes.isEmpty else { return .init(state: "missing", anchor: anchor) }
            let rows = source.rows
            let candidates = matches(details.quote.bytes, in: contents).filter { p in
                // Match complete lines only, including the original final-LF state.
                (p == 0 || contents[p - 1] == 10) && (details.quote.bytes.last == 10 || p + details.quote.bytes.count == contents.count)
            }
            func line(_ position: Int) -> Int { lineIndex(position, rows: rows) + 1 }
            guard let p = candidates.min(by: { a, b in
                let da = abs(line(a) - anchor.startLine), db = abs(line(b) - anchor.startLine)
                return da == db ? a < b : da < db
            }) else { return .init(state: "missing", anchor: anchor) }
            result.document?.position = p
            result.startLine = line(p)
            result.endLine = result.startLine + anchor.quotedLines.count - 1
            guard result.endLine <= rows.count else { return .init(state: "missing", anchor: anchor) }
        } else {
            let ranges = source.ranges
            var candidates = matches(details.quote.bytes, in: source.bytes)
            if document.kind == .markdown && candidates.count > 1 && !details.blocks.isEmpty {
                candidates = matchingHeadings(candidates, details: details, source: source)
            }
            func line(_ p: Int) -> Int {
                let i = lineIndex(p, rows: ranges)
                return i < blocks.count ? (blocks[i].source?.startLine ?? 0) : 0
            }
            // Score once per candidate with binary-search source lookup. Never
            // rebuild the rendered stream inside a sort comparator.
            let useLines = document.kind == .markdown && anchor.startLine > 0
            guard let p = candidates.min(by: { a, b in
                if useLines {
                    let da = abs(line(a) - anchor.startLine), db = abs(line(b) - anchor.startLine)
                    if da != db { return da < db }
                }
                let da = abs(a - details.position), db = abs(b - details.position)
                return da == db ? a < b : da < db
            }) else { return .init(state: "missing", anchor: anchor) }
            result = located(anchor, blocks: blocks, ranges: ranges, position: p, length: details.quote.bytes.count)
            if document.kind == .html { result = try htmlLines(result, contents: document.path == nil ? nil : contents) }
        }
        return .init(state: result == anchor ? "anchored" : "moved", anchor: result)
    }
    /// Native Markdown renderers use this for source-view line comments.
    /// Both views retain the same ReviewComment, ID, quote and sent time.
    public static func renderedBlockIDs(_ anchor: ReviewAnchor, blocks: [ReviewRenderedBlock]) throws -> [String] {
        try DocumentReviewCodec.validateAnchor(anchor)
        guard anchor.resourceKind == "markdown" else { throw ChangesetError.invalidArgument }
        try validateBlocks(blocks, markdown: true)
        guard anchor.startLine > 0 else { return [] }
        return blocks.filter { b in
            guard let r = b.source else { return false }
            return r.startLine <= anchor.endLine && r.endLine >= anchor.startLine
        }.map(\.id)
    }
    public static func reanchorComments(_ comments: [ReviewComment], document: ReviewDocumentIdentity, contents: Data? = nil,
                                        blocks: [ReviewRenderedBlock] = [], elements: [ReviewMarkedElement] = []) throws -> [ReviewComment] {
        try DocumentReviewCodec.validateComments(comments, document: document, allowEmpty: false)
        guard !comments.isEmpty else { return comments }
        let source = try ReanchorSource(document: document, contents: contents, blocks: blocks, elements: elements,
                                       kinds: Set(comments.compactMap { $0.anchor.document?.kind }))
        return try comments.map { comment in
            let r = try reanchor(comment.anchor, source: source)
            var updated = comment; updated.anchor = r.anchor; updated.placement = r.state == "missing" ? "noLongerOnPage" : "onPage"
            return updated
        }
    }
}
