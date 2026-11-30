// Tessera/AgentCenterV2/Views/AgentTranscriptProse.swift
//
// A reply's consecutive paragraphs, headings and lists, drawn as one
// read-only native text view so one selection can run across all of them.
//
// Device report 2026-11-29: a drag couldn't select from one list item into
// the next. SwiftUI confines a selection to the `Text` it starts in, whether
// selection is enabled on each text or once on the whole reply (iPadOS 27.2
// simulator, `VisualCaptureProbe.testProbeTranscriptSelectionSpan`), and the
// iOS 27 SDK has no API for a selection across texts. Android's
// `SelectionContainer` already spans the whole reply.
//
// Code blocks, tables, rules and quotes stay SwiftUI blocks between runs; a
// quote's own prose is a run of its own beside its bar.

import SwiftUI
import TesseraCore
import UIKit

enum AgentTranscriptProse {
    enum Segment {
        case prose([AgentMarkdownNode])
        case block(AgentMarkdownNode)
    }

    #if DEBUG
    /// The selection probe compares against the per-text SwiftUI layout with
    /// `TESSERA_TRANSCRIPT_PROSE=swiftui`.
    static let enabled = ProcessInfo.processInfo.environment["TESSERA_TRANSCRIPT_PROSE"] != "swiftui"
    #else
    static let enabled = true
    #endif

    /// Consecutive prose blocks become one run; anything else stands alone.
    static func segments(_ nodes: [AgentMarkdownNode]) -> [Segment] {
        guard enabled else { return nodes.map { .block($0) } }
        var result: [Segment] = []
        var run: [AgentMarkdownNode] = []
        for node in nodes {
            if isProse(node) { run.append(node); continue }
            if !run.isEmpty { result.append(.prose(run)); run = [] }
            result.append(.block(node))
        }
        if !run.isEmpty { result.append(.prose(run)) }
        return result
    }

    /// Paragraphs, headings, and lists whose items hold only those.
    static func isProse(_ node: AgentMarkdownNode) -> Bool {
        switch node.kind {
        case .paragraph, .heading:
            return true
        case .unorderedList, .orderedList:
            return node.children.allSatisfy { $0.kind == .listItem && $0.children.allSatisfy(isProse) }
        default:
            return false
        }
    }

    // MARK: - Layout constants (the SwiftUI blocks' spacing)

    static let blockSpacing: CGFloat = 9
    static let itemSpacing: CGFloat = 6
    /// A marker column's least width; a wider marker ("100.", a large
    /// Dynamic Type size) widens its list's column, as the SwiftUI marker's
    /// minimum-width frame did.
    static let markerWidth: CGFloat = 18
    static let markerGap: CGFloat = 7

    /// Marks a list marker run ("\t•\t"); the value is what a copy puts there.
    static let markerKey = NSAttributedString.Key("TesseraTranscriptListMarker")
    /// Inline line breaks stay inside their paragraph (no paragraph spacing).
    static let lineBreak = "\u{2028}"

    struct Style: Equatable {
        var isPhone: Bool
        var foreground: UIColor
        var marker: UIColor
        var checked: UIColor
        var lineSpacing: CGFloat
        var contentSize: UIContentSizeCategory
    }

    /// `spacing` separates the run's top-level blocks: 9 in a reply, 7 in a
    /// quote, 6 in a list item (the SwiftUI stacks' spacing).
    static func attributedText(_ nodes: [AgentMarkdownNode], style: Style, spacing: CGFloat = blockSpacing) -> NSAttributedString {
        let builder = Builder(style: style)
        for (index, node) in nodes.enumerated() {
            builder.block(node, contentIndent: 0, before: index == 0 ? 0 : spacing, marker: nil)
        }
        return builder.result
    }

    /// Plain text for a range: a whole list marker as "• " (indented two
    /// spaces per nesting level), part of one as its characters, and inline
    /// line breaks as newlines.
    static func plainText(_ text: NSAttributedString, in range: NSRange) -> String {
        guard range.length > 0, NSMaxRange(range) <= text.length else { return "" }
        var output = ""
        text.enumerateAttribute(markerKey, in: range) { value, run, _ in
            let slice = text.attributedSubstring(from: run).string
            guard let marker = value as? String else { output += slice; return }
            var whole = NSRange()
            _ = text.attribute(markerKey, at: run.location, longestEffectiveRange: &whole,
                               in: NSRange(location: 0, length: text.length))
            output += whole == run ? marker : slice.replacingOccurrences(of: "\t", with: "")
        }
        return output.replacingOccurrences(of: lineBreak, with: "\n")
    }

    /// Several selected ranges (a selection across mixed-direction text) in
    /// text order, without the unselected text between them.
    static func plainText(_ text: NSAttributedString, ranges: [NSRange]) -> String {
        ranges.filter { $0.length > 0 }.sorted { $0.location < $1.location }
            .map { plainText(text, in: $0) }.joined()
    }

    private struct Marker {
        let text: String
        let color: UIColor
        /// Where the marker column starts and how wide it is.
        let column: CGFloat
        let width: CGFloat
        let depth: Int
    }

    private final class Builder {
        let style: Style
        let traits: UITraitCollection
        let result = NSMutableAttributedString()
        private var separator: [NSAttributedString.Key: Any] = [:]
        private var listDepth = 0

        init(style: Style) {
            self.style = style
            traits = UITraitCollection(preferredContentSizeCategory: style.contentSize)
        }

        private func scaled(_ size: CGFloat, _ textStyle: UIFont.TextStyle) -> CGFloat {
            UIFontMetrics(forTextStyle: textStyle).scaledValue(for: size, compatibleWith: traits)
        }

        private var markerFont: UIFont { UIFont.systemFont(ofSize: scaled(style.isPhone ? 13 : 11.5, .body)) }

        /// `contentIndent` is where text starts; a marker sits in its list's
        /// marker column before it.
        func block(_ node: AgentMarkdownNode, contentIndent: CGFloat, before: CGFloat, marker: Marker?) {
            switch node.kind {
            case .paragraph:
                let size = AgentTranscriptTypography.proseSize(isPhone: style.isPhone)
                paragraph(node.children, size: size, textStyle: .body, semibold: false,
                          contentIndent: contentIndent, before: before, marker: marker)
            case .heading:
                paragraph(node.children, size: AgentTranscriptHeading.size(node.level, isPhone: style.isPhone),
                          textStyle: AgentTranscriptHeading.textStyle(node.level), semibold: true,
                          contentIndent: contentIndent, before: before, marker: marker)
            case .unorderedList, .orderedList:
                if let marker {
                    // An item that opens with a list: its marker gets a line.
                    paragraph([], size: AgentTranscriptTypography.proseSize(isPhone: style.isPhone), textStyle: .body,
                              semibold: false, contentIndent: contentIndent, before: before, marker: marker)
                }
                let ordered = node.kind == .orderedList
                let texts = node.children.enumerated().map { index, item in
                    item.checked.map { $0 ? "☑" : "☐" } ?? (ordered ? "\((node.start ?? 1) + index)." : "•")
                }
                let font = markerFont
                let widest = texts.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
                let width = max(AgentTranscriptProse.markerWidth, ceil(widest))
                let itemIndent = contentIndent + width + AgentTranscriptProse.markerGap
                for (index, item) in node.children.enumerated() {
                    let color = item.checked == true ? style.checked : style.marker
                    let itemBefore = index == 0 && marker == nil ? before : AgentTranscriptProse.itemSpacing
                    listItem(item, contentIndent: itemIndent, before: itemBefore,
                             marker: Marker(text: texts[index], color: color, column: contentIndent, width: width, depth: listDepth))
                }
            default:
                break
            }
        }

        private func listItem(_ item: AgentMarkdownNode, contentIndent: CGFloat, before: CGFloat, marker: Marker) {
            listDepth += 1
            defer { listDepth -= 1 }
            guard !item.children.isEmpty else {
                paragraph([], size: AgentTranscriptTypography.proseSize(isPhone: style.isPhone), textStyle: .body,
                          semibold: false, contentIndent: contentIndent, before: before, marker: marker)
                return
            }
            for (index, child) in item.children.enumerated() {
                block(child, contentIndent: contentIndent, before: index == 0 ? before : AgentTranscriptProse.itemSpacing,
                      marker: index == 0 ? marker : nil)
            }
        }

        private func paragraph(_ inline: [AgentMarkdownNode], size: CGFloat, textStyle: UIFont.TextStyle, semibold: Bool,
                               contentIndent: CGFloat, before: CGFloat, marker: Marker?) {
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = style.lineSpacing
            // SwiftUI's VStack spacing sits between the texts' frames; the
            // line spacing after a paragraph's last line already adds to it.
            paragraphStyle.paragraphSpacingBefore = result.length == 0 ? 0 : max(0, before - style.lineSpacing)
            paragraphStyle.headIndent = contentIndent
            paragraphStyle.firstLineHeadIndent = contentIndent
            paragraphStyle.tabStops = []
            // SwiftUI text's line breaking: no lone word on a last line.
            paragraphStyle.lineBreakStrategy = .standard
            let font = UIFont.systemFont(ofSize: scaled(size, textStyle), weight: semibold ? .semibold : .regular)
            if result.length > 0 {
                result.append(NSAttributedString(string: "\n", attributes: separator))
            }
            if listDepth > 0 {
                // The marker column stays on the left, as the SwiftUI row's
                // marker did, whatever the item's script direction.
                paragraphStyle.baseWritingDirection = .leftToRight
            }
            if let marker {
                paragraphStyle.firstLineHeadIndent = marker.column
                paragraphStyle.tabStops = [
                    NSTextTab(textAlignment: .right, location: marker.column + marker.width),
                    NSTextTab(textAlignment: .left, location: contentIndent),
                ]
                let copy = String(repeating: "  ", count: marker.depth) + marker.text + " "
                result.append(NSAttributedString(string: "\t" + marker.text + "\t", attributes: [
                    .font: markerFont, .foregroundColor: marker.color, .paragraphStyle: paragraphStyle,
                    AgentTranscriptProse.markerKey: copy,
                ]))
            }
            let content = AgentTranscriptInline.attributed(inline, isPhone: style.isPhone)
            result.append(AgentTranscriptInline.native(content, font: font, isPhone: style.isPhone, textStyle: textStyle,
                                                       foreground: style.foreground, paragraph: paragraphStyle, traits: traits))
            separator = [.font: font, .paragraphStyle: paragraphStyle, .foregroundColor: style.foreground]
        }
    }
}

/// Heading sizes shared by the SwiftUI blocks and the native runs.
enum AgentTranscriptHeading {
    static func size(_ level: Int?, isPhone: Bool) -> CGFloat {
        switch level ?? 1 {
        case 1: isPhone ? 22 : 20
        case 2: isPhone ? 19 : 17.5
        case 3: isPhone ? 17 : 15.5
        default: isPhone ? 16 : 14.5
        }
    }

    static func textStyle(_ level: Int?) -> UIFont.TextStyle {
        switch level ?? 1 {
        case 1: .title3
        case 2: .headline
        default: .body
        }
    }
}

/// Inline Markdown as attributed text, shared by the SwiftUI texts, the link
/// paragraphs and the native runs.
enum AgentTranscriptInline {
    static func attributed(_ nodes: [AgentMarkdownNode], isPhone: Bool) -> AttributedString {
        nodes.reduce(into: AttributedString()) { result, node in
            result += attributed(node, isPhone: isPhone)
        }
    }

    private static func attributed(_ node: AgentMarkdownNode, isPhone: Bool) -> AttributedString {
        switch node.kind {
        case .text:
            return AttributedString(node.text ?? "")
        case .softBreak:
            return AttributedString(" ")
        case .lineBreak:
            return AttributedString("\n")
        case .image:
            guard !node.children.isEmpty else { return AttributedString("[image: image]") }
            return AttributedString("[image: ") + attributed(node.children, isPhone: isPhone) + AttributedString("]")
        case .strong, .emphasis, .strikethrough, .inlineCode, .link:
            var content = node.kind == .inlineCode
                ? AttributedString(node.text ?? "")
                : attributed(node.children, isPhone: isPhone)
            switch node.kind {
            case .strong, .emphasis, .strikethrough:
                let intent: InlinePresentationIntent = node.kind == .strong ? .stronglyEmphasized : node.kind == .emphasis ? .emphasized : .strikethrough
                for run in Array(content.runs) {
                    content[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? []).union(intent)
                }
            case .inlineCode:
                content.inlinePresentationIntent = .code
                content.font = .system(size: isPhone ? 14 : 12.5, design: .monospaced)
            case .link:
                if let url = AgentTranscriptLinkDestination.url(node.destination) { content.link = url }
            default: break
            }
            return content
        case .paragraph, .heading, .quote, .unorderedList, .orderedList,
             .listItem, .codeBlock, .thematicBreak, .table, .tableRow, .tableCell:
            return attributed(node.children, isPhone: isPhone)
        }
    }

    /// UIKit attributes for inline runs: bold, italic, code, strikethrough
    /// and links over `font`. Line breaks become line separators, so they
    /// stay inside the paragraph.
    static func native(_ content: AttributedString, font base: UIFont, isPhone: Bool, textStyle: UIFont.TextStyle,
                       foreground: UIColor, paragraph: NSParagraphStyle, traits: UITraitCollection) -> NSAttributedString {
        let rendered = NSMutableAttributedString(string: "")
        for run in content.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = base
            if intent.contains(.stronglyEmphasized) {
                font = UIFont.systemFont(ofSize: base.pointSize, weight: .bold)
            }
            if intent.contains(.code) {
                let codeSize = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: isPhone ? 14 : 12.5, compatibleWith: traits)
                font = .monospacedSystemFont(ofSize: codeSize, weight: .regular)
            }
            if intent.contains(.emphasized), let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                font = UIFont(descriptor: descriptor, size: font.pointSize)
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: foreground, .paragraphStyle: paragraph]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            let text = String(content[run.range].characters).replacingOccurrences(of: "\n", with: AgentTranscriptProse.lineBreak)
            rendered.append(NSAttributedString(string: text, attributes: attributes))
        }
        return rendered
    }
}

/// One native run of a reply's prose. Links open on a tap and offer the
/// transcript's link menu on a press, as in `AgentTranscriptFileLinkText`.
struct AgentTranscriptProseText: UIViewRepresentable {
    let nodes: [AgentMarkdownNode]
    let isPhone: Bool
    let foreground: Color
    let marker: Color
    let checked: Color
    let accent: Color
    var spacing: CGFloat = AgentTranscriptProse.blockSpacing
    /// Read here, beside the run: a quote sets it on its own stack.
    @Environment(\.agentTranscriptMarkdownForeground) private var toneForeground
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.lineSpacing) private var lineSpacing

    final class Coordinator: AgentTranscriptFileLinkText.Coordinator {
        var nodes: [AgentMarkdownNode] = []
        var style: AgentTranscriptProse.Style?
        var spacing: CGFloat = 0
        /// Measured sizes by proposed width, for the current text.
        var sizes: [CGFloat: CGSize] = [:]
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = AgentTranscriptLinkTextView()
        view.openLink = { [weak coordinator = context.coordinator] url in coordinator?.openURL(url) }
        view.linkMenu = { [weak coordinator = context.coordinator, weak view] url in
            guard let view else { return nil }
            return coordinator?.linkMenu(for: url, in: view)
        }
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.openURL = { openURL($0) }
        let style = AgentTranscriptProse.Style(
            isPhone: isPhone, foreground: UIColor(toneForeground ?? foreground), marker: UIColor(marker), checked: UIColor(checked),
            lineSpacing: lineSpacing, contentSize: UIContentSizeCategory(dynamicTypeSize))
        if coordinator.nodes != nodes || coordinator.style != style || coordinator.spacing != spacing {
            let started = Date()
            view.attributedText = AgentTranscriptProse.attributedText(nodes, style: style, spacing: spacing)
            AgentCenterV2PerformanceDiagnostics.shared.record("nativeTextSync", since: started)
            coordinator.nodes = nodes
            coordinator.style = style
            coordinator.spacing = spacing
            coordinator.sizes.removeAll()
        }
        view.linkTextAttributes = [.foregroundColor: UIColor(accent)]
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        // The run fills the width it's offered (its frame does anyway), so its
        // lines break exactly where its height was measured. Only an ideal
        // size (no proposal) measures the text's own width first.
        var width = min(proposal.width ?? .infinity, 10_000)
        if !width.isFinite || proposal.width == nil {
            width = ceil(uiView.attributedText.boundingRect(
                with: CGSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width) + 1
        }
        guard width > 0 else { return nil }
        if let size = context.coordinator.sizes[width] { return size }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let size = CGSize(width: width, height: ceil(height))
        context.coordinator.sizes[width] = size
        return size
    }
}
