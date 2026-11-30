import Foundation
import Markdown
import SwiftUI
import TesseraArtifactsCore
import UIKit

/// Gutter markers share a row even when their selected ranges start at different columns.
enum DocumentReviewMarkers {
    struct Group { var y: CGFloat; var numbers: [Int] }
    static func groups(_ positions: [(number: Int, y: CGFloat)]) -> [Group] {
        var result: [Group] = []
        for position in positions {
            if let index = result.firstIndex(where: { abs($0.y - position.y) < 1 }) {
                result[index].numbers.append(position.number)
            } else { result.append(.init(y: position.y, numbers: [position.number])) }
        }
        return result
    }
    static func title(_ numbers: [Int]) -> String {
        guard let first = numbers.first else { return "" }
        return numbers.count == 1 ? String(first) : "\(first) +\(numbers.count - 1)"
    }
    static func label(_ numbers: [Int]) -> String {
        let list = ListFormatter.localizedString(byJoining: numbers.map(String.init))
        return String(localized: "Comments \(list)")
    }
    static func width(_ numbers: [Int], font: UIFont = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)) -> CGFloat {
        max(44, (title(numbers) as NSString).size(withAttributes: [.font: font]).width + 12)
    }
    static func configure(_ button: UIButton, numbers: [Int], color: UIColor, font: UIFont = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)) {
        guard numbers.count > 1 else { return }
        // A per-state title (setTitle(_:for:)) overrides the configuration's title, which
        // left merged markers reading "1" instead of "1 +2". Clear it first.
        button.setTitle(nil, for: .normal)
        var config = UIButton.Configuration.plain()
        config.title = title(numbers); config.baseForegroundColor = color
        config.titleLineBreakMode = .byClipping
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { original in
            var attributes = original; attributes.font = font; return attributes
        }
        config.contentInsets = .zero
        config.background.backgroundColor = color.withAlphaComponent(0.12)
        config.background.cornerRadius = 10
        config.background.backgroundInsets = .init(top: 12, leading: 0, bottom: 12, trailing: 0)
        button.configuration = config
        button.accessibilityLabel = label(numbers)
    }
}

/// Source ranges come directly from swift-markdown, before any lowering or
/// image placeholders. Neither rendered searches nor layout ordinals infer lines.
struct DocumentReviewTextProjection: Sendable {
    struct Span: Sendable {
        var block: ReviewRenderedBlock
        var range: NSRange
        var headingLevel: Int = 0
        var code = false
    }
    struct Mark: Sendable { var range: NSRange; var element: ReviewMarkedElement }
    struct TableLayout: Sendable { var range: NSRange; var columns: Int; var rows: [NSRange] }
    var tables: [TableLayout] = []
    struct Run: Sendable { var range: NSRange; var bold = false; var italic = false; var code = false; var strike = false; var link: String? }
    var text: String
    var spans: [Span]
    var marks: [Mark]
    var raw: Bool
    var runs: [Run] = []
    var normalizedBytes = Data()
    var byteStarts: [Int] = []
    var byteEnds: [Int] = []
    mutating func buildQuoteMap() {
        for span in spans {
            var bytes = Data(), starts: [Int] = [], ends: [Int] = []
            var offset = span.range.location, pending: (Int, Int)?
            for scalar in span.block.text.text.unicodeScalars {
                let length = scalar.value > 0xffff ? 2 : 1
                if [9, 10, 13, 32].contains(scalar.value) {
                    if !bytes.isEmpty { pending = (pending?.0 ?? offset, offset + length) }
                } else {
                    if let whitespace = pending { bytes.append(32); starts.append(whitespace.0); ends.append(whitespace.1); pending = nil }
                    let encoded = Data(String(scalar).utf8); bytes.append(encoded)
                    starts += Array(repeating: offset, count: encoded.count); ends += Array(repeating: offset + length, count: encoded.count)
                }
                offset += length
            }
            guard !bytes.isEmpty else { continue }
            if !normalizedBytes.isEmpty { normalizedBytes.append(32); byteStarts.append(byteEnds.last ?? span.range.location); byteEnds.append(span.range.location) }
            normalizedBytes.append(bytes); byteStarts += starts; byteEnds += ends
        }
    }
    func quotedRange(_ anchor: ReviewAnchor) -> NSRange? {
        guard let detail = anchor.document, detail.kind == "selection" else { return nil }
        let start = detail.position, end = start + detail.quote.bytes.count
        guard start >= 0, end > start, end <= byteStarts.count,
              normalizedBytes.subdata(in: start..<end) == detail.quote.bytes else { return nil }
        return NSRange(location: byteStarts[start], length: byteEnds[end - 1] - byteStarts[start])
    }
    static func make(contents: Data, markdown: Bool) throws -> Self {
        guard contents.count <= DocumentReviewLimits.sourceBytes else { throw DocumentReviewError.limit }
        let source = String(decoding: contents, as: UTF8.self)
        if !markdown { return .init(text: source, spans: [], marks: [], raw: true) }
        guard String(data: contents, encoding: .utf8) != nil else { throw DocumentReviewError.unavailable }
        var result = Self(text: "", spans: [], marks: [], raw: false)
        var headings: [(Int, String)] = []
        func sourceRange(_ node: any Markup) -> ReviewSourceRange? {
            guard let range = node.range else { return nil }
            return .init(startLine: range.lowerBound.line, endLine: max(range.lowerBound.line, range.upperBound.line - (range.upperBound.column == 1 ? 1 : 0)))
        }
        func plain(_ node: any Markup) -> String {
            if let t = node as? Markdown.Text { return t.string }
            if let t = node as? InlineCode { return t.code }
            // CommonMark: a soft break is a space; only a hard break starts a line.
            if node is SoftBreak { return " " }
            if node is LineBreak { return "\n" }
            if node is Markdown.Image { return "" }
            return node.children.map(plain).joined()
        }
        func mark(_ node: any Markup, tag: String, range: NSRange, excerpt: String?, src: String? = nil, alt: String? = nil) {
            let source = sourceRange(node)
            result.marks.append(.init(range: range, element: .init(locator: "markdown-\(tag)-\(source?.startLine ?? 0)-\(node.range?.lowerBound.column ?? 0)",
                tag: tag, alt: alt, src: src, excerpt: excerpt.flatMap { $0.utf8.count <= 2048 ? $0 : nil },
                box: .init(x: 0, y: 0, width: 1, height: 1), source: source, headingPath: headings.map(\.1))))
        }
        func inline(_ node: any Markup, style: Run) {
            if let image = node as? Markdown.Image {
                let range = NSRange(location: result.text.utf16.count, length: 1); result.text += "\u{fffc}"
                mark(image, tag: "img", range: range, excerpt: nil, src: image.source, alt: image.children.map(plain).joined()); return
            }
            var style = style
            if node is Strong { style.bold = true }
            if node is Emphasis { style.italic = true }
            if node is Strikethrough { style.strike = true }
            if let link = node as? Markdown.Link { style.link = link.destination }
            let value: String?
            if let text = node as? Markdown.Text { value = text.string }
            else if let code = node as? InlineCode { value = code.code; style.code = true }
            else if node is SoftBreak { value = " " }
            else if node is LineBreak { value = "\n" }
            else { value = nil }
            if let value {
                style.range = NSRange(location: result.text.utf16.count, length: value.utf16.count)
                result.text += value; result.runs.append(style)
            } else {
                let start = result.text.utf16.count
                for child in node.children { inline(child, style: style) }
                if node is Markdown.Link { mark(node, tag: "a", range: NSRange(location: start, length: result.text.utf16.count - start), excerpt: plain(node), src: nil) }
            }
        }
        func append(_ node: any Markup, heading: Int = 0, code: String? = nil, separator: String = "\n\n", prefix: String = "", bold: Bool = false) {
            if !result.text.isEmpty { result.text += separator }; result.text += prefix
            let start = result.text.utf16.count
            if let code { result.text += code }
            else { inline(node, style: .init(range: .init(), bold: bold)) }
            let end = result.text.utf16.count
            // Images are separate mark targets at their actual inline position.
            // Selectable text on either side never duplicates the image label.
            var segment = start
            let rendered = result.text as NSString
            for index in start..<end where rendered.character(at: index) == 0xfffc {
                if index > segment { addSpan(segment, index) }; segment = index + 1
            }
            if segment < end { addSpan(segment, end) }
            func addSpan(_ lo: Int, _ hi: Int) {
                let range = NSRange(location: lo, length: hi - lo)
                result.spans.append(.init(block: .init(id: "b\(result.spans.count)", text: ReviewBytes((result.text as NSString).substring(with: range)),
                    source: sourceRange(node), headingPath: headings.map(\.1)), range: range, headingLevel: heading, code: code != nil))
            }
        }
        func walk(_ node: any Markup, depth: Int = 0, prefix: String = "") {
            if let h = node as? Heading {
                let text = plain(h); headings.removeAll { $0.0 >= h.level }; headings.append((h.level, text))
                append(h, heading: h.level); return
            }
            if let code = node as? CodeBlock {
                append(code, code: code.code)
                if let span = result.spans.last { mark(code, tag: "pre", range: span.range, excerpt: code.code) }; return
            }
            if node is Paragraph { append(node, prefix: prefix); return }
            if let table = node as? Markdown.Table {
                if !result.text.isEmpty { result.text += "\n\n" }
                let start = result.text.utf16.count
                let rows: [any Markup] = [table.head] + Array(table.body.rows).map { $0 as any Markup }
                var rowRanges: [NSRange] = []
                for (rowIndex, row) in rows.enumerated() {
                    let rowStart = result.text.utf16.count + (rowIndex > 0 ? 1 : 0)
                    for (cellIndex, cell) in row.children.enumerated() {
                        append(cell, separator: rowIndex == 0 && cellIndex == 0 ? "" : cellIndex == 0 ? "\n" : "\t", bold: rowIndex == 0)
                    }
                    rowRanges.append(NSRange(location: rowStart, length: result.text.utf16.count - rowStart))
                }
                let range = NSRange(location: start, length: result.text.utf16.count - start)
                result.tables.append(.init(range: range, columns: table.columnAlignments.count, rows: rowRanges))
                mark(table, tag: "table", range: range, excerpt: (result.text as NSString).substring(with: range)); return
            }
            if node is OrderedList || node is UnorderedList {
                let first = (node as? OrderedList).map { Int($0.startIndex) } ?? 1
                for (index, item) in node.children.enumerated() {
                    for (childIndex, child) in item.children.enumerated() {
                        walk(child, depth: depth + 1, prefix: childIndex == 0 ? String(repeating: "  ", count: depth) + (node is OrderedList ? "\(first + index). " : "• ") : "")
                    }
                }; return
            }
            if node is ThematicBreak { result.text += "\n────────\n"; return }
            for child in node.children { walk(child, depth: depth, prefix: prefix) }
        }
        walk(Markdown.Document(parsing: source, options: [.disableSmartOpts]))
        guard result.spans.count <= DocumentReviewLimits.blocks else { throw DocumentReviewError.limit }
        result.buildQuoteMap()
        return result
    }
    /// UIKit indexes UTF-16. Core indexes UTF-8. Conversion includes styled runs
    /// and excludes artificial paragraph separators and image labels.
    func selection(_ range: NSRange) throws -> ReviewTextSelection {
        guard !raw, range.length > 0, range.location >= 0, NSMaxRange(range) <= text.utf16.count,
              let first = spans.first(where: { NSIntersectionRange($0.range, range).length > 0 }),
              let last = spans.last(where: { NSIntersectionRange($0.range, range).length > 0 }) else { throw DocumentReviewError.unavailable }
        func point(_ span: Span, _ index: Int) throws -> ReviewSelectionPoint {
            let offset = min(span.range.length, max(0, index - span.range.location))
            let string = span.block.text.text
            guard let boundary = String.Index(utf16Offset: offset, in: string).samePosition(in: string.utf8) else { throw DocumentReviewError.unavailable }
            return .init(blockID: span.block.id, offset: string.utf8.distance(from: string.utf8.startIndex, to: boundary))
        }
        return try .init(start: point(first, range.location), end: point(last, NSMaxRange(range)))
    }
    func lines(_ range: NSRange) -> ReviewSourceRange {
        let s = text as NSString
        let start = min(max(0, range.location), s.length)
        let end = min(max(start, NSMaxRange(range) - (range.length > 0 ? 1 : 0)), s.length)
        // After a final newline there is no line: a tap below the text is on the last one.
        let last = max(1, text.utf8.filter { $0 == 10 }.count + (text.utf8.last == 10 ? 0 : 1))
        return .init(startLine: min(s.substring(to: start).utf8.filter { $0 == 10 }.count + 1, last),
                     endLine: min(s.substring(to: end).utf8.filter { $0 == 10 }.count + 1, last))
    }
}

@MainActor
struct DocumentReviewFileView: View {
    let url: URL
    var title: String = ""
    let reloadToken: Int
    let prepareImages: ArtifactImagePreparation?
    @Bindable var model: DocumentReviewModel
    @State private var projection: DocumentReviewTextProjection?
    @State private var loadID = UUID()
    @State private var images: [String: URL] = [:]
    @State private var attempt = 0
    @State private var loadFailure: String?
    @Environment(\.designTokens) private var T
    var body: some View {
        ZStack {
            if model.unavailable != nil {
                // Over a review limit: read it exactly as without Agent Center.
                ArtifactDocumentView(localURL: url, title: title.isEmpty ? url.lastPathComponent : title,
                    prepareImages: prepareImages, reloadToken: reloadToken)
            } else if let projection {
                DocumentReviewNativeText(projection: projection, images: images, model: model)
            } else if let loadFailure {
                VStack(spacing: 12) {
                    Text(verbatim: loadFailure).font(Typography.ui(size: 12)).foregroundStyle(T.fgMuted)
                        .multilineTextAlignment(.center)
                    Button("Retry") { self.loadFailure = nil; attempt += 1 }
                        .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("document-review-open-retry")
                }.padding(24).accessibilityElement(children: .contain).accessibilityIdentifier("document-review-open-failure")
            } else { ProgressView() }
        }
        .task(id: "\(url.absoluteString):\(reloadToken):\(model.sourceMode):\(attempt)") {
            let token = UUID(); loadID = token
            do {
                await model.restore()
                let resource = model.resource, sourceMode = model.sourceMode
                let loaded = try await Task.detached(priority: .userInitiated) {
                    let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
                    let bytes = try file.read(upToCount: DocumentReviewLimits.sourceBytes + 1) ?? Data()
                    guard bytes.count <= DocumentReviewLimits.sourceBytes else { throw DocumentReviewUnavailable.fileTooLarge }
                    let identity = try DocumentReviewCodec.identity(path: resource.path, address: resource.address, kind: resource.kind, contents: bytes)
                    let rendered = (resource.kind == .markdown && String(data: bytes, encoding: .utf8) == nil)
                        ? try DocumentReviewTextProjection.make(contents: bytes, markdown: false)
                        : try DocumentReviewTextProjection.make(contents: bytes, markdown: resource.kind == .markdown)
                    let shown = sourceMode ? try DocumentReviewTextProjection.make(contents: bytes, markdown: false) : rendered
                    return (DocumentReviewSnapshot(identity: identity, contents: bytes, blocks: rendered.spans.map(\.block), elements: rendered.marks.map(\.element)), shown)
                }.value
                guard loadID == token, !Task.isCancelled else { return }
                try await model.reload(loaded.0)
                guard loadID == token, !Task.isCancelled else { return }
                projection = loaded.1; loadFailure = nil
                if let prepareImages { try await prepareImages() }
                let loadedImages = await Task.detached { MarkdownImageStaging.images(for: url) }.value
                guard loadID == token, !Task.isCancelled else { return }; images = loadedImages
            } catch is CancellationError { } catch {
                guard loadID == token, !Task.isCancelled else { return }
                switch DocumentReviewFileView.outcome(for: error, attached: projection != nil) {
                case let .plainViewer(reason): projection = nil; loadFailure = nil; model.unavailable = reason
                case let .failed(message): loadFailure = message
                case let .attachedFailure(message): model.failure = message
                }
            }
        }.stackBoundary()
    }
    enum LoadOutcome: Equatable {
        /// Show the plain viewer and the quiet line; never spin.
        case plainViewer(DocumentReviewUnavailable)
        /// Nothing is on screen yet: an error with Retry in place of the document.
        case failed(String)
        /// A later reload failed while the document is already showing.
        case attachedFailure(String)
    }
    /// The fallback decision for a failed review attach.
    nonisolated static func outcome(for error: Error, attached: Bool) -> LoadOutcome {
        if let reason = DocumentReviewUnavailable.reason(for: error) { return .plainViewer(reason) }
        let message = DocumentReviewError.loadMessage(for: error)
        return attached ? .attachedFailure(message) : .failed(message)
    }
}

@MainActor
struct DocumentReviewNativeText: UIViewRepresentable {
    let projection: DocumentReviewTextProjection
    let images: [String: URL]
    @Bindable var model: DocumentReviewModel
    @Environment(\.artifactBrowserChromeTopInset) private var browserChromeInset
    @Environment(\.designTokens) private var T
    @Environment(\.openURL) private var openURL
    @Environment(\.artifactReadingPlace) private var readingPlace
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.colorScheme) private var colorScheme
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> DocumentReviewUITextView {
        // Decorations and text must share TextKit 1 from construction. Asking
        // a default TextKit 2 view for layoutManager during draw switches engines
        // after layout and yields stale glyph geometry for attachments/tables.
        let view = DocumentReviewUITextView.textKit1()
        view.isEditable = false; view.isSelectable = true; view.backgroundColor = .clear
        view.textContainerInset = .init(top: 20, left: 34, bottom: 24, right: 28)
        view.alwaysBounceVertical = true; view.keyboardDismissMode = .interactive
        HiddenStatusBarScrollToTopPolicy.apply(to: view)
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "document-review-text"
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        tap.delegate = context.coordinator; view.addGestureRecognizer(tap)
        context.coordinator.tap = tap
        let lineTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.lineTap(_:)))
        lineTap.cancelsTouchesInView = false; lineTap.delegate = context.coordinator
        view.addGestureRecognizer(lineTap); context.coordinator.lineTap = lineTap
        view.addGestureRecognizer(UIHoverGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hover(_:))))
        return view
    }
    func updateUIView(_ view: DocumentReviewUITextView, context: Context) {
        update(view, coordinator: context.coordinator, tokens: T, colorScheme: colorScheme)
    }
    func update(_ view: DocumentReviewUITextView, coordinator c: Coordinator, tokens: DesignTokens, colorScheme: ColorScheme) {
        c.owner = self; c.view = view
        if view.textContainerInset.top != 20 + browserChromeInset {
            c.annotationKey = ""
            view.textContainerInset.top = 20 + browserChromeInset
        }
        c.tap?.isEnabled = model.enabled && model.marking && !projection.raw
        c.lineTap?.isEnabled = model.enabled && projection.raw
        view.comment = model.enabled ? { [weak c] in c?.comment() } : nil
        if c.text != projection.text || c.source != projection.raw || c.imageURLs != images || c.sizeCategory != sizeCategory || c.tokens != tokens || c.colorScheme != colorScheme {
            c.tokens = tokens; c.colorScheme = colorScheme
            c.sizeCategory = sizeCategory
            view.tintColor = UIColor(tokens.accent)
            view.linkTextAttributes = [.foregroundColor: UIColor(tokens.accent)]
            view.lineNumberColor = UIColor(tokens.fgDim)
            view.tableBorderColor = UIColor(tokens.border)
            // Resolved for the theme's own mode, like the rest of the tokens.
            view.codeBlockFillColor = UIColor.tertiarySystemFill.resolvedColor(
                with: UITraitCollection(userInterfaceStyle: tokens.isLight ? .light : .dark))
            c.text = projection.text; c.source = projection.raw; c.imageURLs = images
            let codeSource = projection.raw && (model.sourceMode || ArtifactsBrowserPresentation.documentUsesCode(title: model.resource.path?.text ?? ""))
            let baseFont = codeSource ? UIFont.monospacedSystemFont(ofSize: 12, weight: .regular) : UIFont.systemFont(ofSize: projection.raw ? 12 : 15)
            let text = NSMutableAttributedString(string: projection.text, attributes: [.foregroundColor: UIColor(tokens.fgMuted), .font: UIFontMetrics.default.scaledFont(for: baseFont)])
            for span in projection.spans where span.headingLevel > 0 {
                text.addAttributes([.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: UIFont.systemFont(ofSize: span.headingLevel == 1 ? 25 : 19, weight: .semibold)), .foregroundColor: UIColor(tokens.fg)], range: span.range)
            }
            // Code sits inset inside its rounded surface (drawn by the view).
            let codeStyle = NSMutableParagraphStyle()
            codeStyle.firstLineHeadIndent = DocumentReviewUITextView.codeBlockPadding
            codeStyle.headIndent = DocumentReviewUITextView.codeBlockPadding
            codeStyle.tailIndent = -DocumentReviewUITextView.codeBlockPadding
            for span in projection.spans where span.code {
                text.addAttribute(.font, value: UIFontMetrics.default.scaledFont(for: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)), range: span.range)
                text.addAttribute(.paragraphStyle, value: codeStyle, range: span.range)
            }
            for run in projection.runs {
                guard run.range.length > 0 else { continue }
                let existing = text.attribute(.font, at: run.range.location, effectiveRange: nil) as? UIFont
                var font = run.code ? UIFontMetrics.default.scaledFont(for: UIFont.monospacedSystemFont(ofSize: 13, weight: run.bold ? .bold : .regular)) : UIFont.systemFont(ofSize: existing?.pointSize ?? 15, weight: run.bold || (existing?.pointSize ?? 15) > 15 ? .semibold : .regular)
                if run.italic, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) { font = UIFont(descriptor: descriptor, size: font.pointSize) }
                text.addAttribute(.font, value: font, range: run.range)
                if run.strike { text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: run.range) }
                if let link = run.link, let url = URL(string: link) { text.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue], range: run.range) }
            }
            for mark in projection.marks where mark.element.tag == "img" {
                let attachment: NSTextAttachment
                if let src = mark.element.src, let imageURL = images[src], let image = UIImage(contentsOfFile: imageURL.path) {
                    attachment = DocumentReviewImageAttachment.make(image, width: DocumentReviewImageAttachment.width(in: view.bounds.width),
                                                                   border: UIColor(tokens.border))
                } else {
                    attachment = NSTextAttachment()
                    attachment.image = UIImage(systemName: "photo"); attachment.bounds = CGRect(x: 0, y: 0, width: 160, height: 72)
                }
                text.addAttribute(.attachment, value: attachment, range: mark.range)
            }
            // renderAnnotations installs the new base while preserving the current
            // selection and viewport, including while a composer owns focus.
            view.tableLayouts = projection.tables
            view.codeBlockRanges = projection.spans.filter(\.code).map(\.range)
            view.rawLineStarts = projection.raw ? DocumentReviewUITextView.lineStarts(projection.text) : []
            c.base = text; c.layoutWidth = 0
            c.annotationKey = ""
        }
        c.renderAnnotations()
        model.scrollToAnchor = { [weak c] anchor in c?.scroll(anchor) }
        view.onLayout = { [weak c] in c?.laidOut() }
        c.laidOut()
    }
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var owner: DocumentReviewNativeText?
        weak var view: DocumentReviewUITextView?
        var tap: UITapGestureRecognizer?
        var lineTap: UITapGestureRecognizer?
        var restoredOffset = false
        var outline: UIView?
        var layoutWidth: CGFloat = 0
        var layoutHeight: CGFloat = 0
        var visibleComposerID: String?
        var harnessMarkScrolled = false
        var markedLocator: String?
        var tokens: DesignTokens?
        var colorScheme: ColorScheme?
        var sizeCategory: ContentSizeCategory?
        var text: String?; var source = false; var imageURLs: [String: URL] = [:]
        var base: NSAttributedString?
        var annotationKey = ""
        var buttons: [UIButton] = []
        func comment() {
            guard let owner, let view, owner.model.enabled, view.selectedRange.length > 0 else { return }
            let range = view.selectedRange, generation = owner.model.generation
            updateComposerRect(range)
            Task {
                guard generation == owner.model.generation else { return }
                if owner.projection.raw { await owner.model.selectLines(owner.projection.lines(range)) }
                // A selection the projection can't place (only a picture, or a gap between
                // blocks) can't take a comment; the page itself still reads.
                else { do { await owner.model.select(try owner.projection.selection(range)) }
                       catch { owner.model.refuseComment(step: "projection", "range=\(range.location)+\(range.length)", error: error) } }
            }
        }
        func textView(_ textView: UITextView, willPresentEditMenuWith animator: any UIEditMenuInteractionAnimating) { owner?.model.menuPresence(true) }
        func textView(_ textView: UITextView, willDismissEditMenuWith animator: any UIEditMenuInteractionAnimating) {
            animator.addCompletion { [weak self] in self?.owner?.model.menuPresence(false) }
        }
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard owner?.model.enabled == true, range.length > 0 else { return UIMenu(children: suggestedActions) }
            return DocumentReviewEditMenu.addingComment(suggestedActions) { [weak self] in self?.comment() }
        }
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if restoredOffset { owner?.readingPlace?.offset = scrollView.contentOffset }
            view?.setNeedsDisplay()
            if let anchor = owner?.model.composer?.anchor, let range = range(anchor) { updateComposerRect(range) }
        }
        func laidOut() {
            guard let view, let owner, let base, view.bounds.width > 0 else { return }
            // Inset changes invalidate annotation geometry even at the same viewport width.
            if layoutWidth != view.bounds.width || annotationKey.isEmpty {
                layoutWidth = view.bounds.width
                let adjusted = NSMutableAttributedString(attributedString: base)
                let width = DocumentReviewImageAttachment.width(in: view.bounds.width)
                let border = UIColor(tokens?.border ?? owner.T.border)
                adjusted.enumerateAttribute(.attachment, in: NSRange(location: 0, length: adjusted.length)) { value, range, _ in
                    // A picture is redrawn from its source, never from the rounded copy.
                    if let picture = value as? DocumentReviewImageAttachment {
                        guard picture.bounds.width != width, let source = picture.source else { return }
                        adjusted.addAttribute(.attachment, value: DocumentReviewImageAttachment.make(source, width: width, border: border), range: range)
                        return
                    }
                    guard let attachment = value as? NSTextAttachment, let image = attachment.image else { return }
                    let copy = NSTextAttachment(); copy.image = image
                    copy.bounds = CGRect(x: 0, y: 0, width: width, height: min(320, width * image.size.height / max(1, image.size.width)))
                    adjusted.addAttribute(.attachment, value: copy, range: range)
                }
                for table in owner.projection.tables {
                    let style = NSMutableParagraphStyle()
                    let interval = max(40, (view.bounds.width - view.textContainerInset.left - view.textContainerInset.right) / CGFloat(max(1, table.columns)))
                    style.tabStops = (1..<max(2, table.columns)).map { NSTextTab(textAlignment: .left, location: CGFloat($0) * interval, options: [:]) }
                    style.defaultTabInterval = interval; style.lineSpacing = 4; style.paragraphSpacing = 8
                    adjusted.addAttribute(.paragraphStyle, value: style, range: table.range)
                }
                self.base = adjusted; annotationKey = ""; renderAnnotations()
            }
            if !restoredOffset {
                view.layoutManager.ensureLayout(for: view.textContainer)
                if let place = owner.readingPlace { view.setContentOffset(place.offset, animated: false) }
                restoredOffset = true
            }
            // A keyboard/safe-area change changes only the viewport, never the
            // document generation. Keep the quote visible in that smaller viewport.
            if let composer = owner.model.composer,
               layoutHeight != view.bounds.height || visibleComposerID != composer.id {
                layoutHeight = view.bounds.height; visibleComposerID = composer.id
                if let range = range(composer.anchor) { view.scrollRangeToVisible(range) }
            } else if owner.model.composer == nil { visibleComposerID = nil; layoutHeight = view.bounds.height }
            if let anchor = owner.model.composer?.anchor, let range = range(anchor) { updateComposerRect(range) }
            #if DEBUG
            if owner.model.harnessScene == "mark", !harnessMarkScrolled,
               let mark = owner.projection.marks.first {
                harnessMarkScrolled = true; view.scrollRangeToVisible(mark.range); showOutline(mark.range)
            }
            #endif
        }
        @objc func lineTap(_ gesture: UITapGestureRecognizer) {
            guard let view else { return }
            lineTap(at: gesture.location(in: view))
        }
        /// A line tap at `point` in the text view's coordinates: it comments on that line.
        func lineTap(at point: CGPoint) {
            guard let owner, let view, owner.model.enabled else { return }
            // The empty line after a final newline is the last line.
            guard point.y <= view.caretRect(for: view.endOfDocument).maxY, let position = view.closestPosition(to: point) else { return }
            let offset = view.offset(from: view.beginningOfDocument, to: position), generation = owner.model.generation
            let selection = NSRange(location: offset, length: min(1, max(0, view.textStorage.length - offset)))
            let lines = owner.projection.lines(selection)
            updateComposerRect(selection)
            Task { guard generation == owner.model.generation else { return }; await owner.model.selectLines(lines, extend: true) }
        }
        @objc func hover(_ gesture: UIHoverGestureRecognizer) {
            guard let owner, let view, owner.model.enabled, owner.model.marking else { return }
            let point = gesture.location(in: view)
            let mark = target(at: point)
            showOutline(mark?.range)
        }
        func showOutline(_ range: NSRange?) {
            outline?.removeFromSuperview(); outline = nil
            guard let range, let view else { return }
            let border = UIView(frame: box(range).insetBy(dx: -2, dy: -2))
            border.isUserInteractionEnabled = false; border.layer.borderColor = UIColor(tokens?.fgDim ?? .secondary).cgColor; border.layer.borderWidth = 1.5
            // Follow a picture's rounded corners; text targets get a soft corner.
            let picture = owner?.projection.marks.first(where: { $0.range == range })?.element.tag == "img"
            border.layer.cornerRadius = picture ? DocumentReviewImageAttachment.cornerRadius + 2 : 6
            border.layer.cornerCurve = .continuous
            border.isAccessibilityElement = true; border.accessibilityLabel = String(localized: "Mark: on"); border.accessibilityIdentifier = "document-review-outline"
            view.addSubview(border); outline = border
        }
        func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
            guard owner?.model.marking != true else { return false }; owner?.openURL(URL); return false
        }
        func scroll(_ anchor: ReviewAnchor) {
            guard let view, let range = range(anchor) else { return }
            view.scrollRangeToVisible(range)
        }
        func range(_ anchor: ReviewAnchor) -> NSRange? {
            guard let owner else { return nil }
            if owner.projection.raw {
                guard let base else { return nil }
                return view?.rawLineRange(startLine: anchor.startLine, endLine: anchor.endLine, textLength: base.length)
            }
            if let locator = anchor.document?.element?.locator { return owner.projection.marks.first { $0.element.locator == locator }?.range }
            if anchor.document?.kind == "selection" { return owner.projection.quotedRange(anchor) }
            let ids = (try? DocumentReviewAnchoring.renderedBlockIDs(anchor, blocks: owner.projection.spans.map(\.block))) ?? []
            let spans = owner.projection.spans.filter { ids.contains($0.block.id) }
            var ranges = spans.map(\.range)
            if anchor.document?.kind == "lines" {
                ranges += owner.projection.marks.filter { mark in
                    guard let source = mark.element.source else { return false }
                    return source.startLine <= anchor.endLine && source.endLine >= anchor.startLine
                }.map(\.range)
            }
            guard let start = ranges.map(\.location).min(), let end = ranges.map({ NSMaxRange($0) }).max() else { return nil }
            return NSRange(location: start, length: end - start)
        }
        func renderAnnotations() {
            guard let view, let owner, let base else { return }
            let comments = owner.model.enabled ? owner.model.orderedComments : []
            let key = "\(owner.model.generation):\(owner.model.enabled):\(owner.model.marking):\(comments):\(owner.model.composer?.anchor.document?.quote.text ?? ""):\(view.bounds.width)"
            guard annotationKey != key else { return }; annotationKey = key
            if !owner.model.enabled || !owner.model.marking { showOutline(nil) }
            buttons.forEach { $0.removeFromSuperview() }; buttons = []
            let text = NSMutableAttributedString(attributedString: base)
            for comment in comments where comment.placement != "noLongerOnPage" {
                guard let range = range(comment.anchor), NSMaxRange(range) <= text.length else { continue }
                text.addAttribute(.backgroundColor, value: UIColor(tokens?.accent ?? owner.T.accent).withAlphaComponent(0.16), range: range)
            }
            if owner.model.enabled, let composer = owner.model.composer, let range = range(composer.anchor), NSMaxRange(range) <= text.length {
                text.addAttribute(.backgroundColor, value: UIColor(tokens?.accent ?? owner.T.accent).withAlphaComponent(0.25), range: range)
            }
            let selection = view.selectedRange, offset = view.contentOffset
            view.attributedText = text; view.setNeedsDisplay(); view.selectedRange = selection; view.setContentOffset(offset, animated: false)
            view.layoutManager.ensureLayout(for: view.textContainer)
            if owner.model.marking, let locator = markedLocator,
               let mark = owner.projection.marks.first(where: { $0.element.locator == locator }) { showOutline(mark.range) }
            #if DEBUG
            if owner.model.marking, let locator = owner.model.outlinedElement,
               let mark = owner.projection.marks.first(where: { $0.element.locator == locator }) { showOutline(mark.range) }
            #endif
            if comments.count < 2, view.textContainerInset.left > 34 {
                view.textContainerInset.left = 34; annotationKey = ""; view.setNeedsLayout(); return
            }
            let groups = DocumentReviewMarkers.groups(comments.compactMap { comment in
                guard comment.placement != "noLongerOnPage", let range = range(comment.anchor) else { return nil }
                return (number: owner.model.number(comment), y: box(range).minY)
            })
            let gutter = groups.filter { $0.numbers.count > 1 }.map { DocumentReviewMarkers.width($0.numbers) + (owner.projection.raw ? 32 : 4) }.max() ?? 34
            if view.textContainerInset.left < gutter {
                view.textContainerInset.left = gutter; annotationKey = ""
                view.setNeedsLayout(); return
            }
            for group in groups {
                guard let number = group.numbers.first, let comment = comments.first(where: { owner.model.number($0) == number }) else { continue }
                let button = UIButton(type: .system)
                button.setTitle(String(number), for: .normal)
                button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
                button.tintColor = UIColor(tokens?.fgMuted ?? owner.T.fgMuted)
                DocumentReviewMarkers.configure(button, numbers: group.numbers, color: UIColor(tokens?.fgMuted ?? owner.T.fgMuted))
                button.frame = CGRect(x: owner.projection.raw && group.numbers.count > 1 ? 28 : 0, y: group.y - 12, width: DocumentReviewMarkers.width(group.numbers), height: 44)
                button.accessibilityIdentifier = "document-review-pin-\(number)"
                button.addAction(UIAction { [weak self] _ in
                    guard let self, let owner = self.owner else { return }
                    owner.model.focus(comment, compact: UIDevice.current.userInterfaceIdiom == .phone || (self.view?.bounds.width ?? 0) < 500)
                }, for: .touchUpInside)
                view.addSubview(button); buttons.append(button)
            }
        }
        private func updateComposerRect(_ range: NSRange) {
            guard let view else { return }
            let rect = view.convert(box(range), to: view.window)
            guard rect != owner?.model.composerSelectionRect else { return }
            // UITextView layout may be running inside a SwiftUI update.
            guard let model = owner?.model else { return }
            let generation = model.generation, composerID = model.composer?.id
            DispatchQueue.main.async { [weak model] in
                guard let model, model.generation == generation, model.composer?.id == composerID else { return }
                if model.composerSelectionRect != rect { model.composerSelectionRect = rect }
            }
        }
        func box(_ range: NSRange) -> CGRect {
            guard let view else { return .zero }
            let glyphs = view.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer).offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
            if owner?.projection.tables.contains(where: { $0.range == range }) == true {
                rect.origin.x = view.textContainerInset.left
                rect.size.width = max(1, view.bounds.width - view.textContainerInset.left - view.textContainerInset.right)
                rect.size.height += 6
            }
            return rect
        }
        private func target(at point: CGPoint) -> DocumentReviewTextProjection.Mark? {
            guard let owner else { return nil }
            let hits = owner.projection.marks.filter { box($0.range).insetBy(dx: -4, dy: -4).contains(point) }
            for tag in ["a", "table", "pre", "img"] { if let hit = hits.first(where: { $0.element.tag == tag }) { return hit } }
            return nil
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !(touch.view is UIButton) }
        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard let owner, let view, owner.model.enabled, owner.model.marking else { return }
            let point = gesture.location(in: view)
            guard let mark = target(at: point) else { return }
            markedLocator = mark.element.locator; showOutline(mark.range)
            guard let identity = owner.model.snapshot?.identity else { return }
            do {
                updateComposerRect(mark.range)
                owner.model.begin(try DocumentReviewAnchoring.element(document: identity, element: mark.element))
            }
            catch { owner.model.refuseComment(step: "element", "tag=\(mark.element.tag)", error: error) }
        }
    }
}

/// A Markdown picture shown with continuous rounded corners and a hairline.
/// Keeps the decoded source so a new width redraws from it, not from the
/// already rounded copy.
final class DocumentReviewImageAttachment: NSTextAttachment {
    static let cornerRadius: CGFloat = 12
    private(set) var source: UIImage?

    static func width(in viewWidth: CGFloat) -> CGFloat { min(480, max(100, viewWidth - 80)) }

    static func make(_ source: UIImage, width: CGFloat, border: UIColor) -> DocumentReviewImageAttachment {
        let size = CGSize(width: width, height: min(320, width * source.size.height / max(1, source.size.width)))
        let attachment = DocumentReviewImageAttachment(data: nil, ofType: nil)
        attachment.source = source
        attachment.image = rounded(source, size: size, border: border)
        attachment.bounds = CGRect(origin: .zero, size: size)
        return attachment
    }

    private static func rounded(_ image: UIImage, size: CGSize, border: UIColor) -> UIImage {
        guard size.width > 0, size.height > 0 else { return image }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let rect = CGRect(origin: .zero, size: size)
            let radius = min(cornerRadius, size.width / 2, size.height / 2)
            // UIBezierPath's rounded rect uses the continuous (squircle) corner.
            UIBezierPath(roundedRect: rect, cornerRadius: radius).addClip()
            image.draw(in: rect)
            let outline = UIBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: max(0, radius - 0.25))
            outline.lineWidth = 0.5
            border.setStroke(); outline.stroke()
        }
    }
}

final class DocumentReviewUITextView: UITextView {
    /// Inset of code from the edge of its rounded surface.
    static let codeBlockPadding: CGFloat = 12
    /// A TextKit 1 view. `init(usingTextLayoutManager:)` reaches UIKit's own
    /// initializer, which skips this class's stored-property defaults and
    /// leaves them zeroed until assigned, so they are assigned here.
    static func textKit1() -> DocumentReviewUITextView {
        let view = DocumentReviewUITextView(usingTextLayoutManager: false)
        view.lineNumberColor = .secondaryLabel; view.tableBorderColor = .separator
        view.codeBlockFillColor = .tertiarySystemFill; view.comment = nil
        view.rawLineStarts = []; view.tableLayouts = []; view.codeBlockRanges = []; view.onLayout = nil
        return view
    }
    var lineNumberColor: UIColor = .secondaryLabel
    var tableBorderColor: UIColor = .separator
    var codeBlockFillColor: UIColor = .tertiarySystemFill
    var comment: (() -> Void)?
    var rawLineStarts: [Int] = []
    /// UTF-16 offsets where each line of raw text starts.
    static func lineStarts(_ text: String) -> [Int] {
        [0] + text.utf16.enumerated().compactMap { $0.element == 10 ? $0.offset + 1 : nil }
    }
    func rawLineRange(startLine: Int, endLine: Int, textLength: Int) -> NSRange? {
        guard startLine > 0, startLine <= rawLineStarts.count, endLine >= startLine else { return nil }
        let start = rawLineStarts[startLine - 1]
        let end = endLine < rawLineStarts.count ? rawLineStarts[endLine] - 1 : textLength
        return NSRange(location: start, length: end - start)
    }
    var tableLayouts: [DocumentReviewTextProjection.TableLayout] = []
    var codeBlockRanges: [NSRange] = []
    var onLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let onLayout else { return }
        DispatchQueue.main.async(execute: onLayout)
    }
    func tableRect(_ table: DocumentReviewTextProjection.TableLayout) -> CGRect {
        layoutManager.ensureLayout(for: textContainer)
        let glyphs = layoutManager.glyphRange(forCharacterRange: table.range, actualCharacterRange: nil)
        let box = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        return CGRect(x: textContainerInset.left, y: box.minY + textContainerInset.top - 2,
            width: max(1, bounds.width - textContainerInset.left - textContainerInset.right), height: box.height + 6)
    }
    /// A code block's surface: the text column's full width, the block's lines
    /// plus a little air, which the blank separator lines around it leave free.
    func codeBlockRect(_ range: NSRange) -> CGRect? {
        let string = textStorage.string as NSString
        guard range.length > 0, NSMaxRange(range) <= string.length else { return nil }
        var length = range.length
        while length > 0, [10, 13].contains(string.character(at: range.location + length - 1)) { length -= 1 }
        guard length > 0 else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: range.location, length: length), actualCharacterRange: nil)
        let box = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        return CGRect(x: textContainerInset.left, y: box.minY + textContainerInset.top - 8,
            width: max(1, bounds.width - textContainerInset.left - textContainerInset.right), height: box.height + 16)
    }
    override func draw(_ rect: CGRect) {
        super.draw(rect)
        layoutManager.ensureLayout(for: textContainer)
        // Under the text (drawn by the text container's own view): a subtle
        // fill, a hairline and continuous corners, like the app's other code.
        let visible = CGRect(origin: contentOffset, size: bounds.size)
        for range in codeBlockRanges {
            guard let box = codeBlockRect(range), box.intersects(visible) else { continue }
            codeBlockFillColor.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: DocumentReviewImageAttachment.cornerRadius).fill()
            let outline = UIBezierPath(roundedRect: box.insetBy(dx: 0.25, dy: 0.25), cornerRadius: DocumentReviewImageAttachment.cornerRadius - 0.25)
            outline.lineWidth = 0.5
            tableBorderColor.setStroke(); outline.stroke()
        }
        if let context = UIGraphicsGetCurrentContext() {
            context.setStrokeColor(tableBorderColor.cgColor); context.setLineWidth(0.5)
            let left = textContainerInset.left, width = max(1, bounds.width - left - textContainerInset.right)
            for table in tableLayouts {
                let box = tableRect(table)
                guard box.intersects(CGRect(origin: contentOffset, size: bounds.size)) else { continue }
                context.stroke(box)
                for column in 1..<max(1, table.columns) {
                    let x = left + CGFloat(column) * width / CGFloat(table.columns)
                    context.move(to: CGPoint(x: x, y: box.minY)); context.addLine(to: CGPoint(x: x, y: box.maxY))
                }
                for row in table.rows.dropLast() {
                    let glyphs = layoutManager.glyphRange(forCharacterRange: row, actualCharacterRange: nil)
                    let rowBox = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                    let y = rowBox.maxY + textContainerInset.top + 4
                    context.move(to: CGPoint(x: left, y: y)); context.addLine(to: CGPoint(x: left + width, y: y))
                }
                context.strokePath()
            }
        }
        for line in lineNumberPositions() {
            (String(line.number) as NSString).draw(at: line.origin, withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 10, weight: .regular), .foregroundColor: lineNumberColor])
        }
    }
    func lineNumberPositions() -> [(number: Int, origin: CGPoint)] {
        guard !rawLineStarts.isEmpty else { return [] }
        let visible = CGRect(origin: contentOffset, size: bounds.size)
        layoutManager.ensureLayout(for: textContainer)
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible.offsetBy(dx: -textContainerInset.left, dy: -textContainerInset.top), in: textContainer)
        var result: [(number: Int, origin: CGPoint)] = []
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { [self] fragment, _, _, glyphRange, _ in
            let offset = layoutManager.characterIndexForGlyph(at: glyphRange.location)
            var lo = 0, hi = rawLineStarts.count
            while lo < hi { let mid = (lo + hi) / 2; if rawLineStarts[mid] <= offset { lo = mid + 1 } else { hi = mid } }
            guard lo > 0, rawLineStarts[lo - 1] == offset else { return }
            result.append((lo, CGPoint(x: 4, y: fragment.minY + textContainerInset.top)))
        }
        return result
    }
}

/// Preserve the system menu hierarchy and put Comment in Copy's edit group.
enum DocumentReviewEditMenu {
    static func addingComment(_ suggested: [UIMenuElement], action: @escaping () -> Void) -> UIMenu {
        let comment = UIAction(title: String(localized: "Comment")) { _ in action() }
        // Copy is normally nested in the system's inline edit group. Insert
        // alongside that action, preserving every system item and submenu.
        func insert(_ elements: [UIMenuElement]) -> ([UIMenuElement], Bool) {
            var result: [UIMenuElement] = []; var inserted = false
            for element in elements {
                if let menu = element as? UIMenu {
                    let (children, found) = insert(menu.children)
                    result.append(menu.replacingChildren(children)); inserted = inserted || found
                } else {
                    result.append(element)
                    if let command = element as? UICommand, command.action == #selector(UIResponderStandardEditActions.copy(_:)) {
                        result.append(comment); inserted = true
                    } else if let command = element as? UIAction, command.identifier.rawValue == "com.apple.menu.standardedit.copy" {
                        result.append(comment); inserted = true
                    }
                }
            }
            return (result, inserted)
        }
        let (items, inserted) = insert(suggested)
        return UIMenu(children: inserted ? items : [UIMenu(options: .displayInline, children: [comment])] + items)
    }
}
