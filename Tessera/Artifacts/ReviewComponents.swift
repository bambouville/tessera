import Observation
import SwiftUI
import TesseraArtifactsCore
import UIKit.UIGestureRecognizerSubclass

/// Used by change-set and document review. Callers own anchors and delivery;
/// this surface owns only the shared keyboard/composer and preview layout.
struct ReviewCommentComposer: View {
    var location: String
    var quote: String
    @Binding var text: String
    var outdated = false
    var lineHint = false
    var codeLocation = false
    var codeQuote = false
    var preventOutdatedAdd = false
    var error: String? = nil
    /// Why Add can't take the text as it is (over the size limit): shown in
    /// place of the error, and Add is disabled, rather than a silent no-op.
    var addBlocked: String? = nil
    var availableHeight: CGFloat? = nil
    var identifier: String
    /// Whether the presenter wants the field focused, and whether it is. The
    /// The composer owns the field's `FocusState`, including in the phone sheet.
    var focus: Binding<Bool>
    var cancel: () -> Void
    var add: () -> Void
    var dismissCard: (() -> Void)? = nil
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.duoRailMode) private var railMode
    @Environment(\.reviewComposerPreservesRailLayout) private var preservesRailLayout
    @FocusState private var fieldFocused: Bool
    /// Until the presentation settles, a dropped focus request is retried, not
    /// reported to the presenter as the user leaving the field.
    @State private var focusSettled = false
    @State private var actionsHeight: CGFloat = 44
    @State private var fieldHeight: CGFloat = 0
    @State private var contextContentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var quoteLineHeight: CGFloat = 0
    @State private var fieldLineHeight: CGFloat = 0
    @ScaledMetric(relativeTo: .caption) private var minimumLineHeight = UIFont.systemFont(ofSize: 12).lineHeight
    /// A phone on its side shows the sheet full height with the keyboard
    /// covering its lower half: Cancel and Add sit in a top row, like a sheet's
    /// navigation bar, above the quote. The editor keeps one structural slot
    /// either way, so rotating preserves the field's first responder.
    private var actionsOnTop: Bool {
        verticalSizeClass == .compact && UIDevice.current.userInterfaceIdiom == .phone && !(railMode || preservesRailLayout)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if actionsOnTop { measuredActions(top: true) }
            if let availableHeight {
                let fieldLine = max(minimumLineHeight, fieldLineHeight)
                let quoteLine = quoteLineHeight > 0 ? quoteLineHeight : minimumLineHeight
                let minimumContext = ReviewComposerLayout.minimumContextHeight(header: headerHeight, quoteLine: quoteLine)
                let maximumHeight = ReviewComposerLayout.maximumHeight(availableHeight: availableHeight,
                    actionsHeight: actionsHeight, fieldLine: fieldLine, minimumContext: minimumContext)
                let editorBudget = ReviewComposerLayout.editorHeight(maximumHeight: maximumHeight,
                    actionsHeight: actionsHeight, lineHeight: fieldLine)
                // Only sacrifice the header when the entire available window cannot
                // hold it with the quote, one field line and the measured actions.
                let quoteFirst = ReviewComposerLayout.quoteFirst(editorHeight: editorBudget,
                    fieldLine: fieldLine, minimumContext: minimumContext)
                let reservedContext = quoteFirst ? quoteLine : minimumContext
                let scrollsEditor = ReviewComposerLayout.scrollsEditor(
                    compactHeight: verticalSizeClass == .compact && UIDevice.current.userInterfaceIdiom == .phone,
                    usesRail: railMode || preservesRailLayout, maximumHeight: maximumHeight,
                    actionsHeight: actionsHeight, fieldLine: fieldLine, minimumContext: minimumContext)
                let contextViewport = ReviewComposerLayout.contextViewport(content: contextContentHeight,
                    cap: ReviewComposerLayout.contextHeight(editorHeight: editorBudget,
                        field: fieldHeight, lineHeight: fieldLine))
                // Keep the field at one structural position when rotating or when
                // measurements change the budget, preserving first responder.
                // Normally this outer viewport fits its contents exactly. Only
                // the compact-height fallback scrolls the whole editor.
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ScrollView {
                            context(quoteFirst: scrollsEditor || quoteFirst)
                                .background { GeometryReader { geometry in
                                    Color.clear.preference(key: ReviewComposerContextHeight.self, value: geometry.size.height)
                                } }
                        }
                        .defaultScrollAnchor(.top)
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollDismissesKeyboard(.never)
                        .scrollDisabled(scrollsEditor)
                        .frame(height: scrollsEditor ? contextContentHeight : contextViewport)
                        // In the fallback, the outer viewport owns all scrolling;
                        // the context expands to its full measured content height.
                        .id(scrollsEditor || quoteFirst)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier(identifier + "-context")
                        field(lines: scrollsEditor ? 1 : ReviewComposerLayout.fieldLineLimit(
                            editorHeight: editorBudget - reservedContext - 6, lineHeight: fieldLine))
                            .fixedSize(horizontal: false, vertical: true)
                            .background { GeometryReader { geometry in
                                Color.clear.preference(key: ReviewComposerFieldHeight.self, value: geometry.size.height)
                            } }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.top)
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.never)
                .frame(height: scrollsEditor
                    ? ReviewComposerLayout.scrollingEditorHeight(maximumHeight: maximumHeight, actionsHeight: actionsHeight)
                    : contextViewport + 6 + max(fieldHeight, fieldLine))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(identifier + "-editor")
            } else {
                context(quoteFirst: false)
                field(lines: 5)
            }
            if !actionsOnTop { measuredActions(top: false) }
        }.background(alignment: .topLeading) {
            // Intrinsic, single-line probes use the same text styles and width as
            // the real controls, including Dynamic Type and TextField leading.
            VStack(spacing: 0) {
                quoteText.lineLimit(1).fixedSize(horizontal: false, vertical: true)
                    .background { GeometryReader { geometry in
                        Color.clear.preference(key: ReviewComposerQuoteLineHeight.self, value: geometry.size.height)
                    } }
                fieldControl(text: .constant("M"), lines: 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .background { GeometryReader { geometry in
                        Color.clear.preference(key: ReviewComposerFieldLineHeight.self, value: geometry.size.height)
                    } }
            }.hidden().accessibilityHidden(true).allowsHitTesting(false)
        }.padding(12)
            .modifier(ReviewComposerBackground(isCard: dismissCard != nil,
                material: appearance?.chromeMaterial ?? .highestSupported, solidFill: T.opaquePanelBg))
            .onPreferenceChange(ReviewComposerActionsHeight.self) { actionsHeight = $0 }
            .onPreferenceChange(ReviewComposerFieldHeight.self) { fieldHeight = $0 }
            .onPreferenceChange(ReviewComposerContextHeight.self) { contextContentHeight = $0 }
            .onPreferenceChange(ReviewComposerHeaderHeight.self) { headerHeight = $0 }
            .onPreferenceChange(ReviewComposerQuoteLineHeight.self) { quoteLineHeight = $0 }
            .onPreferenceChange(ReviewComposerFieldLineHeight.self) { fieldLineHeight = $0 }
            .preference(key: ReviewComposerFocusPreference.self, value: fieldFocused)
            .onChange(of: fieldFocused) { _, focused in
                ReviewComposerTrace.log("\(identifier) field focused=\(focused) settled=\(focusSettled) wanted=\(focus.wrappedValue)")
                guard focusSettled || focused, focus.wrappedValue != focused else { return }
                focus.wrappedValue = focused
            }
            .onChange(of: focus.wrappedValue) { _, wanted in
                ReviewComposerTrace.log("\(identifier) presenter wants=\(wanted) field=\(fieldFocused)")
                if fieldFocused != wanted { fieldFocused = wanted }
            }
            .task {
                // A request made while the sheet or card appears can be
                // dropped. Ask again until the field has held focus for two
                // ticks. The presenter's own request can land just after this
                // starts (its onAppear runs outside this view), so wait for it
                // rather than giving up; a withdrawn request stops the retries.
                var held = 0, asked = false
                ReviewComposerTrace.log("\(identifier) task start wanted=\(focus.wrappedValue) field=\(fieldFocused)")
                for _ in 0..<12 {
                    guard !Task.isCancelled else { break }
                    if focus.wrappedValue {
                        asked = true
                        if fieldFocused { held += 1; if held >= 2 { break } } else { held = 0; fieldFocused = true }
                    } else if asked { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled else { return }
                focusSettled = true
                ReviewComposerTrace.log("\(identifier) task settled wanted=\(focus.wrappedValue) field=\(fieldFocused) asked=\(asked)")
                // Report a field that never took the focus asked for, so keys
                // aren't treated as typing; never cancel a request that wasn't
                // tried (one that arrives later goes through onChange above).
                if asked, focus.wrappedValue != fieldFocused { focus.wrappedValue = fieldFocused }
            }
            // A dismissed sheet or a card scrolled out of a lazy stack can
            // disappear before its focus request settles.
            .onDisappear { if focus.wrappedValue { focus.wrappedValue = false } }
            .stackBoundary()
    }
    private var shownError: String? { addBlocked ?? error }
    private var hasHeader: Bool { outdated || shownError != nil || !location.isEmpty }
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if outdated { Text("Lines Changed Since").foregroundStyle(T.red) }
            if let error = shownError { Text(verbatim: error).foregroundStyle(T.red).accessibilityIdentifier(identifier + "-error") }
            if !location.isEmpty {
                Text(verbatim: location).font(codeLocation ? Typography.code(size: 10) : Typography.ui(size: 10)).foregroundStyle(T.fgDim).lineLimit(1)
                    .accessibilityIdentifier(identifier + "-location")
            }
        }.fixedSize(horizontal: false, vertical: true)
            .background { GeometryReader { geometry in
                Color.clear.preference(key: ReviewComposerHeaderHeight.self, value: geometry.size.height)
            } }
    }
    private var quoteText: Text {
        Text(verbatim: quote).font(codeQuote ? Typography.code(size: 10) : Typography.ui(size: 10)).foregroundColor(T.fgMuted)
    }
    private func context(quoteFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if hasHeader && !quoteFirst { header }
            // A file comment quotes nothing: no empty bar.
            if !quote.isEmpty {
                quoteText.lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier + "-quote")
                    .reviewQuoteBar()
            }
            if hasHeader && quoteFirst { header }
            if lineHint { Text("Tap another line to extend the range").font(Typography.ui(size: 9)).foregroundStyle(T.fgDim) }
        }
    }
    private func fieldControl(text: Binding<String>, lines: Int) -> some View {
        let field = TextField("Comment for the agent", text: text, axis: .vertical)
            .lineLimit(1...lines).font(Typography.ui(size: 12))
            .frame(minHeight: minimumLineHeight)
        return field
            .modifier(ReviewComposerFieldSurface(isCard: dismissCard != nil))
    }
    private func field(lines: Int) -> some View {
        fieldControl(text: $text, lines: lines).focused($fieldFocused)
            .accessibilityIdentifier(identifier)
    }
    private var cancelButton: some View {
        Button("Cancel", action: cancel)
            .buttonStyle(ReviewComposerButtonStyle())
            .keyboardShortcut(dismissCard == nil ? .cancelAction : nil)
            .accessibilityIdentifier(identifier + "-cancel")
    }
    private var addButton: some View {
        let enabled = addBlocked == nil && !((preventOutdatedAdd && outdated) || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        return Button("Add Comment", action: add)
            .buttonStyle(ReviewComposerButtonStyle(prominent: true))
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier(identifier + "-add")
            .disabled(!enabled)
    }
    private func measuredActions(top: Bool) -> some View {
        actions(top: top)
            .background { GeometryReader { geometry in
                Color.clear.preference(key: ReviewComposerActionsHeight.self, value: geometry.size.height)
            } }
            .layoutPriority(1)
    }
    private func actions(top: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !top { divider }
            // The AX3 cap leaves room for quote and input above the keyboard.
            // A phone on its side uses the standard-size cap for its top row.
            HStack(alignment: .top, spacing: 8) {
                if let dismissCard {
                    ArtifactChromeButton(symbol: "xmark", label: "Close", action: dismissCard)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier(identifier + "-close")
                }
                ReviewComposerActionsLayout {
                    cancelButton
                    addButton
                }
            }.frame(maxWidth: .infinity)
                .dynamicTypeSize(...(top ? DynamicTypeSize.xxxLarge : DynamicTypeSize.accessibility3))
            if top { divider }
        }.fixedSize(horizontal: false, vertical: true)
    }
    private var divider: some View {
        Rectangle().fill(T.border).frame(height: 0.5).accessibilityHidden(true)
    }
}

private struct ReviewComposerButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.designTokens) private var T
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typography.ui(size: 12, weight: prominent ? .semibold : .regular))
            .foregroundStyle(enabled ? T.fg : T.fgFaint)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .frame(minHeight: 30)
            .background(prominent && enabled ? T.accentSoft : T.inputBg, in: Capsule())
            .overlay { Capsule().strokeBorder(T.border, lineWidth: 0.5).allowsHitTesting(false) }
            .opacity(configuration.isPressed ? 0.65 : 1)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

private struct ReviewComposerBackground: ViewModifier {
    let isCard: Bool
    let material: ChromeMaterial
    let solidFill: Color

    func body(content: Content) -> some View {
        if isCard { content }
        else { content.chromePresentationBackground(material, solidFill: solidFill) }
    }
}

private struct ReviewComposerFieldSurface: ViewModifier {
    let isCard: Bool
    @Environment(\.designTokens) private var T

    func body(content: Content) -> some View {
        if isCard {
            let shape = RoundedRectangle(cornerRadius: 6)
            content.padding(.horizontal, 8).frame(minHeight: 28)
                .background(T.inputBg, in: shape)
                .overlay(shape.strokeBorder(T.border, lineWidth: 0.5).allowsHitTesting(false))
        } else { content }
    }
}

/// The quoted words beside a 3 pt accent bar, as a reply quotes in Mail.
private struct ReviewQuoteBar: ViewModifier {
    @Environment(\.designTokens) private var T
    func body(content: Content) -> some View {
        content
            .padding(.leading, 11)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(T.accent)
                    .frame(width: 3).accessibilityHidden(true)
            }
    }
}

extension View {
    /// Shared by the comment composer and the review comment cards.
    func reviewQuoteBar() -> some View { modifier(ReviewQuoteBar()) }
}

/// Keep the actions together at the trailing edge, wrapping once when needed.
/// Each shortcut has a single mounted button.
private struct ReviewComposerActionsLayout: Layout {
    private let spacing: CGFloat = 8
    private func sizes(_ subviews: Subviews, width: CGFloat?) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.init(width: width, height: nil)) }
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = sizes(subviews, width: proposal.width)
        let total = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        let width = proposal.width ?? total
        let height = total <= width ? sizes.map(\.height).max() ?? 0
            : sizes.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, sizes.count - 1))
        return .init(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = sizes(subviews, width: bounds.width)
        let total = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        let horizontal = total <= bounds.width
        var x = bounds.maxX - total
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            subview.place(at: .init(x: horizontal ? x : bounds.maxX - size.width, y: y),
                          proposal: .init(width: size.width, height: size.height))
            if horizontal { x += size.width + spacing } else { y += size.height + spacing }
        }
    }
}

/// The browser can surrender its title pill while a review field owns focus.
/// Preference scope follows the visible tab; cancelling/disposal restores chrome.
struct ReviewComposerFocusPreference: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct ReviewBrowserChromeCollapsedKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ReviewComposerPreservesRailLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var reviewComposerPreservesRailLayout: Bool {
        get { self[ReviewComposerPreservesRailLayoutKey.self] }
        set { self[ReviewComposerPreservesRailLayoutKey.self] = newValue }
    }

    var reviewBrowserChromeCollapsed: Bool {
        get { self[ReviewBrowserChromeCollapsedKey.self] }
        set { self[ReviewBrowserChromeCollapsedKey.self] = newValue }
    }
}

// SwiftUI also reduces siblings that set no value, passing the default, so each
// key keeps the largest value (one real source each); assignment would let a
// later sibling's default erase the measurement.
private struct ReviewComposerActionsHeight: PreferenceKey {
    static var defaultValue: CGFloat = 44
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ReviewComposerFieldHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ReviewComposerContextHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ReviewComposerHeaderHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ReviewComposerQuoteLineHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ReviewComposerFieldLineHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

enum ReviewComposerLayout {
    static func cardWidth(in width: CGFloat) -> CGFloat { min(420, max(0, width - 16)) }

    static func documentCardOrigin(selection: CGRect, page: CGRect, width: CGFloat, height: CGFloat) -> CGPoint {
        let margin: CGFloat = 8
        let x = max(page.minX, min(selection.midX - width / 2, page.maxX - width))
        let below = min(page.maxY, max(page.minY, selection.maxY + margin))
        let above = min(page.maxY, max(page.minY, selection.minY - margin))
        if page.maxY - below >= height { return CGPoint(x: x, y: below) }
        if above - page.minY >= height { return CGPoint(x: x, y: above - height) }
        let y = page.maxY - below >= above - page.minY ? max(page.minY, page.maxY - height) : page.minY
        return CGPoint(x: x, y: y)
    }

    /// The card's height budget: the larger gap beside the selection, so the
    /// composer trims its field to fit there rather than covering the text it
    /// quotes (an iPad's keyboard leaves ~350 pt of page). Below `minimum`
    /// (~140 pt at the default text size; it scales with Dynamic Type) no
    /// composer fits, and the whole page is the budget. A selection scrolled
    /// off the page measures its gap past the page's edge, so the visible page
    /// caps the budget too: the card's actions must stay above the keyboard.
    static func documentCardBudget(selection: CGRect, page: CGRect, minimum: CGFloat = 140) -> CGFloat {
        let margin: CGFloat = 8
        let gap = max(page.maxY - (selection.maxY + margin), (selection.minY - margin) - page.minY)
        return min(560, page.height, gap >= minimum ? gap : page.height)
    }

    static func collapsesBrowserChrome(isPhone: Bool, compactHeight: Bool, composerFocused: Bool, usesRail: Bool) -> Bool {
        isPhone && compactHeight && composerFocused && !usesRail
    }

    static func scrollsEditor(compactHeight: Bool, usesRail: Bool = false, maximumHeight: CGFloat, actionsHeight: CGFloat,
                             fieldLine: CGFloat, minimumContext: CGFloat) -> Bool {
        compactHeight && !usesRail && scrollingEditorHeight(maximumHeight: maximumHeight, actionsHeight: actionsHeight) + 0.5 < fieldLine + minimumContext + 6
    }

    static func scrollingEditorHeight(maximumHeight: CGFloat, actionsHeight: CGFloat) -> CGFloat {
        max(0, maximumHeight - actionsHeight - 24 - 6)
    }

    static func minimumContextHeight(header: CGFloat, quoteLine: CGFloat) -> CGFloat {
        max(0, quoteLine) + (header > 0 ? header + 6 : 0)
    }

    static func maximumHeight(availableHeight: CGFloat, actionsHeight: CGFloat,
                              fieldLine: CGFloat, minimumContext: CGFloat) -> CGFloat {
        let available = max(0, availableHeight)
        // Borrow from the document before clipping the header or first quote line.
        return min(available, max(available * 0.65, actionsHeight + fieldLine + minimumContext + 6 + 24 + 6))
    }

    static func quoteFirst(editorHeight: CGFloat, fieldLine: CGFloat, minimumContext: CGFloat) -> Bool {
        // Measured font heights are fractional; cancellation at an exact fit
        // must not reorder the header because of subpixel rounding.
        contextHeight(editorHeight: editorHeight, field: fieldLine, lineHeight: fieldLine) + 0.5 < minimumContext
    }

    static func editorHeight(maximumHeight: CGFloat, actionsHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        // Keep a complete scaled line even in a window too short for the minimum.
        // Context scrolls away first; actions and the field remain usable.
        max(lineHeight, maximumHeight - actionsHeight - 24 - 6)
    }

    /// Lines the growing field may take after reserving context (1–5), with
    /// room for the text field's own leading so it never covers the quote.
    static func fieldLineLimit(editorHeight: CGFloat, lineHeight: CGFloat) -> Int {
        guard lineHeight > 0 else { return 1 }
        return min(5, max(1, Int((editorHeight / (lineHeight * 1.25)).rounded(.down))))
    }

    /// The quote's viewport cap: what the measured field (at least one line)
    /// and the spacing leave of the editor budget.
    static func contextHeight(editorHeight: CGFloat, field: CGFloat, lineHeight: CGFloat) -> CGFloat {
        max(0, editorHeight - max(field, lineHeight) - 6)
    }

    /// The quote's viewport: its measured content height, capped; it scrolls
    /// only when the content is taller than the cap.
    static func contextViewport(content: CGFloat, cap: CGFloat) -> CGFloat {
        max(0, min(content, cap))
    }
}

/// SwiftUI normally removes this overlap itself. A desk/embedded container may
/// ignore keyboard safe areas, so measure only the overlap that remains in this
/// surface. UIKit converts the keyboard into the actual window's coordinates.
struct ReviewKeyboardBoundary: UIViewRepresentable {
    var changed: (CGFloat) -> Void

    func makeUIView(context: Context) -> BoundaryView { BoundaryView(changed: changed) }
    func updateUIView(_ view: BoundaryView, context: Context) { view.changed = changed }

    final class BoundaryView: UIView {
        var changed: (CGFloat) -> Void
        init(changed: @escaping (CGFloat) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            let marker = UIView()
            marker.translatesAutoresizingMaskIntoConstraints = false
            addSubview(marker)
            NSLayoutConstraint.activate([
                marker.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
                marker.leadingAnchor.constraint(equalTo: leadingAnchor),
                marker.widthAnchor.constraint(equalToConstant: 0),
                marker.heightAnchor.constraint(equalToConstant: 0)
            ])
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layoutSubviews() {
            super.layoutSubviews()
            let overlap = ReviewKeyboardLayout.overlap(bottom: bounds.maxY,
                keyboardTop: keyboardLayoutGuide.layoutFrame.minY, safeBottom: safeAreaInsets.bottom)
            DispatchQueue.main.async { [weak self] in self?.changed(overlap) }
        }
    }
}

enum ReviewKeyboardLayout {
    static func overlap(bottom: CGFloat, keyboardTop: CGFloat, safeBottom: CGFloat) -> CGFloat {
        max(0, bottom - keyboardTop - safeBottom)
    }
}


/// The send sheet's "To" row, drawn as a form's menu picker: "To" leading,
/// "lead · Claude Code" and the up-down chevron trailing. The menu checks
/// the chosen agent and groups the rest (this working tree, the repository,
/// the host). A Menu around an inline Picker rather than a bare Picker, so
/// the row's accessible label still names the agent.
struct SharedReviewAgentPicker: View {
    var agents: [ChangesetAgentChoice]
    var groups: ReviewAgentGroups
    var recipient: ChangesetAgentChoice?
    var select: (String) -> Void
    var identifier: String
    var body: some View {
        if agents.isEmpty {
            LabeledContent("To") { Text("No agent to send to") }
                .frame(minHeight: 44).accessibilityIdentifier(identifier)
        } else {
            Menu {
                Picker(selection: Binding(get: { recipient?.id ?? "" }, set: { select($0) })) {
                    section("In This Working Tree", group: groups.workingTree)
                    section("Elsewhere in This Repository", group: groups.repository)
                    section("Other Agents on This Host", group: groups.host)
                } label: { Text("To") }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                HStack(spacing: 6) {
                    Text("To").foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(verbatim: recipient.map { ChangesetReviewRules.agentLabel(title: $0.title, detail: $0.detail) }
                         ?? String(localized: "No agent to send to"))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier(identifier)
        }
    }
    @ViewBuilder
    private func section(_ title: LocalizedStringKey, group: [ReviewAgent]) -> some View {
        let choices = group.compactMap { agent in agents.first { $0.id == agent.id } }
        if !choices.isEmpty {
            Section {
                ForEach(choices, id: \.id) { choice in
                    Text(verbatim: ChangesetReviewRules.agentLabel(title: choice.title, detail: choice.detail)).tag(choice.id)
                }
            } header: { Text(title) }
        }
    }
}

struct ReviewSendBar<Count: View>: View {
    @ViewBuilder var count: () -> Count
    var recipient: ChangesetAgentChoice?
    var disabled: Bool
    /// A press is waiting for a read to finish: the label keeps its width
    /// under a spinner.
    var waiting = false
    var identifier: String
    var prepare: () -> Void
    @Environment(\.designTokens) private var T
    /// One footer row, as the document review's inspector draws it: the
    /// count (quiet secondary text) beside one prominent 44 pt Send. The
    /// agent is chosen in the send sheet. Send moves under the count only
    /// when the row can't hold both (a long agent name or large text).
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                countLabel.fixedSize()
                Spacer(minLength: 0)
                sendButton.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                countLabel
                sendButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        // Only the count is muted: a muted style on the bar tinted the
        // prominent Send's label, which then read as disabled.
        .lineLimit(1)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityIdentifier(identifier).stackBoundary()
    }
    private var countLabel: some View {
        count().font(Typography.ui(size: 15).monospacedDigit()).foregroundStyle(T.fgMuted)
    }
    private var sendButton: some View {
        Button(action: prepare) {
            Group {
                // The send sheet names and picks the recipient.
                if recipient != nil { Text("Send") } else { Text("Copy Review") }
            }
            .opacity(waiting ? 0 : 1)
            .overlay { if waiting { ProgressView().controlSize(.small) } }
        }
        .modifier(NativeButtonStyle(prominent: true)).buttonBorderShape(.capsule)
        // The hidden label still names the button while it waits.
        .accessibilityLabel(recipient.map { Text("Send to \($0.title)") } ?? Text("Copy Review"))
        .controlSize(.large)
        .frame(minHeight: 44).disabled(disabled).accessibilityIdentifier(identifier + "-send")
    }
}

struct ReviewSendSheet: View {
    var recipient: String
    var recipientPicker: AnyView? = nil
    @Binding var note: String
    var json: String
    /// The comments in the review, shown on the Preview row ("1 comment").
    /// Nil shows the row without a value.
    var commentCount: Int? = nil
    var previewLoading = false
    var pointer: String? = nil
    var error: String?
    var previewError: String? = nil
    /// Why Send and Copy are off although the review could be sent: nothing new in it.
    var emptyReason: String? = nil
    var outdated = false
    var sending: Bool
    var sendDisabled = false
    var copyDisabled = false
    var copyDisabledWhileSending = false
    var preventDismissal = false
    var readablePreview = false
    var canSend: Bool
    var identifier: String
    var cancel: () -> Void
    var copy: () -> Void
    var send: () -> Void
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let error {
                        // One element: apart, the identifier also named the
                        // symbol, which reads only "Warning".
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityElement(children: .combine).accessibilityIdentifier(identifier + "-error")
                    }
                    // One "To" row (a menu picker when there are agents to choose).
                    if let recipientPicker { recipientPicker.disabled(sending) }
                    else { LabeledContent("To") { Text(verbatim: recipient) }.frame(minHeight: 44) }
                } footer: {
                    Text("If the agent is working, this sends when its turn ends")
                }
                Section("Overall Note") {
                    TextField("Overall note (optional)", text: $note, axis: .vertical)
                        .lineLimit(3...6).disabled(sending)
                        .accessibilityIdentifier(identifier + "-note")
                }
                if let pointer {
                    Section {
                        Text(verbatim: pointer).font(Typography.code(size: 12))
                            .textSelection(.enabled).accessibilityIdentifier(identifier + "-pointer")
                    } header: { Text("Message") } footer: {
                        Text("The host path is confirmed after saving")
                    }
                }
                Section {
                    if let previewError {
                        Label(previewError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red).accessibilityIdentifier(identifier + (error == nil ? "-error" : "-preview-error"))
                    }
                    NavigationLink {
                        previewPage
                    } label: {
                        // What the review holds, not its size in bytes.
                        LabeledContent("Preview") {
                            if let commentCount { Text("\(commentCount) comments") }
                        }
                    }.accessibilityIdentifier(identifier + "-preview")
                    Button(action: copy) { Label("Copy Review", systemImage: "doc.on.doc") }
                        .disabled(copyDisabled || sending && copyDisabledWhileSending)
                        .accessibilityIdentifier(identifier + "-copy")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let emptyReason { Text(verbatim: emptyReason).accessibilityIdentifier(identifier + "-empty") }
                        Text("The agent receives a one-line pointer to this file")
                        if outdated { Text("Outdated comments keep their original quotes").foregroundStyle(.red) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Send Review").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton(action: cancel).disabled(sending && preventDismissal)
                }
                if canSend {
                    ToolbarItem(placement: .confirmationAction) {
                        // The prominent capsule's label is set white: in the
                        // sheet's toolbar it otherwise drew black on the tint.
                        // Disabled, it goes secondary with the grey capsule.
                        let enabled = !(sending || sendDisabled)
                        Button(action: send) {
                            // Disabled while sending: secondary, as the label, on the grey capsule.
                            if sending { ProgressView().tint(.secondary).accessibilityLabel("Send") }
                            else { Text("Send").foregroundStyle(enabled ? AnyShapeStyle(Color.white) : AnyShapeStyle(HierarchicalShapeStyle.secondary)) }
                        }
                        .modifier(NativeButtonStyle(prominent: true))
                        .buttonBorderShape(.capsule)
                        .keyboardShortcut(.defaultAction)
                        .disabled(sending || sendDisabled)
                        .accessibilityIdentifier(identifier + "-confirm")
                    }
                }
            }.stackBoundary()
        }.interactiveDismissDisabled(sending && preventDismissal).presentationDetents([.large]).stackBoundary()
    }

    private var previewPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if previewLoading { ProgressView().accessibilityIdentifier(identifier + "-preview-loading") }
                Text(verbatim: json)
                    .font(readablePreview ? Typography.ui(size: 15) : Typography.code(size: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier(identifier + "-json")
            }.padding()
        }
        .navigationTitle("Preview").navigationBarTitleDisplayMode(.inline)
        .stackBoundary()
    }
}


/// DEBUG trace for the composer's focus hand-off (simulator `log show`).
enum ReviewComposerTrace {
    static func log(_ message: @autoclosure () -> String) {
        #if DEBUG
        NSLog("[ReviewComposer] %@", message())
        #endif
    }
    #if DEBUG
    /// The deep traces run only under the review harnesses the probes use.
    static let deep = ProcessInfo.processInfo.environment["TESSERA_CHANGESET_HARNESS"] == "1"
        || ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_HARNESS"] == "1"
    /// Every touch in a window: how it ended, and the state of each
    /// recognizer that saw it (0 possible, 3 recognized, 4 cancelled, 5 failed).
    final class TouchWitness: UIGestureRecognizer, UIGestureRecognizerDelegate {
        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
            delegate = self
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        private var watches: [NSKeyValueObservation] = []
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            note("began", touches)
            for touch in touches {
                if let scroll = sequence(first: touch.view, next: { $0?.superview }).lazy.compactMap({ $0 as? UIScrollView }).first {
                    ReviewComposerTrace.log("touch scroll tracking=\(scroll.isTracking) dragging=\(scroll.isDragging) decelerating=\(scroll.isDecelerating) offset=\(Int(scroll.contentOffset.y)) animations=\(scroll.layer.animationKeys() ?? [])")
                }
                for (index, recognizer) in (touch.gestureRecognizers ?? []).enumerated() where String(describing: type(of: recognizer)).contains("Responder") {
                    ReviewComposerTrace.log("touch recognizer #\(index) view=\(recognizer.view.map { String(describing: type(of: $0)) } ?? "nil") \(String(describing: recognizer).prefix(600))")
                    watches.append(recognizer.observe(\.state, options: [.new]) { recognizer, _ in
                        ReviewComposerTrace.log("touch recognizer #\(index) state=\(recognizer.state.rawValue)")
                    })
                }
            }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            note("ended", touches)
            // After this turn: the others settle on the same touch-up.
            DispatchQueue.main.async { [weak self, touches] in
                Self.settled(touches)
                self?.watches.forEach { $0.invalidate() }; self?.watches = []
            }
            state = .failed
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            note("cancelled", touches)
            DispatchQueue.main.async { [weak self] in self?.watches.forEach { $0.invalidate() }; self?.watches = [] }
            state = .failed
        }
        private func note(_ phase: String, _ touches: Set<UITouch>) {
            for touch in touches {
                let point = touch.location(in: view)
                ReviewComposerTrace.log("touch \(phase) at=\(Int(point.x)),\(Int(point.y)) view=\(touch.view.map { String(describing: type(of: $0)) } ?? "nil") \(Self.states(touch, except: self))")
            }
        }
        private static func settled(_ touches: Set<UITouch>) {
            for touch in touches { ReviewComposerTrace.log("touch settled \(states(touch, except: nil))") }
        }
        private static func states(_ touch: UITouch, except witness: UIGestureRecognizer?) -> String {
            (touch.gestureRecognizers ?? []).filter { $0 !== witness && !($0 is TouchWitness) }
                .map { "\(type(of: $0)):\($0.state.rawValue)" }.joined(separator: " ")
        }
    }
    @MainActor static func witnessTouches(in window: UIWindow) {
        guard deep, !(window.gestureRecognizers ?? []).contains(where: { $0 is TouchWitness }) else { return }
        window.addGestureRecognizer(TouchWitness())
    }
    #endif
}

/// Presentation state is separate from the saved draft. Closing the card
/// leaves the anchor and the text available to Continue Comment. Like
/// GitHub's inline form, the card stays until Cancel, Comment or Close: a tap
/// elsewhere on the page selects or scrolls, it doesn't put the card away.
@MainActor @Observable
final class ReviewCommentCardState {
    private(set) var isPresented = false
    func show() { if !isPresented { isPresented = true } }
    func hide() { isPresented = false }
}

struct ReviewCommentCard<Composer: View>: View {
    let identifier: String
    @ViewBuilder var composer: () -> Composer
    @Environment(\.designTokens) private var T

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        composer()
            .frame(maxWidth: .infinity)
            .background(T.opaquePanelBg, in: shape)
            .overlay(shape.strokeBorder(T.border, lineWidth: 0.5).allowsHitTesting(false))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier + "-card")
            .stackBoundary()
    }
}

/// Wide cards live in the page hierarchy. The compact sheet keeps its
/// detents, its keyboard treatment, and its background interaction.
struct ReviewComposerPresentation<Composer: View>: ViewModifier {
    var compact: Bool
    var enabled: Bool
    var composerID: String?
    var identifier: String
    var resumeTopInset: CGFloat = 0
    var moves: Int = 0
    var card: ReviewCommentCardState
    @ViewBuilder var composer: (CGFloat) -> Composer
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.designTokens) private var T
    @State private var phonePresented = false
    @State private var presentationCompact = false

    private var active: Bool { enabled && composerID != nil }
    private var sheet: Binding<Bool> {
        Binding(get: { compact && active && phonePresented }, set: { if presentationCompact { phonePresented = $0 } })
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if active && !(compact ? phonePresented : card.isPresented) {
                    Button("Continue Comment", action: show)
                        .frame(minWidth: 44, minHeight: 44).padding(.horizontal, 12)
                        .artifactFloatingCapsule().padding(8)
                        .padding(.top, resumeTopInset)
                        .accessibilityIdentifier(identifier + "-resume")
                }
            }
            .sheet(isPresented: sheet) {
                GeometryReader { geometry in
                    composer(geometry.size.height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .chromePresentationBackground(appearance.chromeMaterial.resolved, solidFill: T.opaquePanelBg)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(identifier + "-sheet")
            }
            .onChange(of: compact, initial: true) { _, value in
                presentationCompact = value
                if compact { card.hide() }
                if active { show() }
            }
            .onChange(of: composerID, initial: true) { _, id in
                if id != nil { show() }
                else { phonePresented = false; card.hide() }
            }
            .onChange(of: moves) { _, _ in if active { show() } }
            .onChange(of: enabled) { _, enabled in if enabled && composerID != nil { show() } }
            .stackBoundary()
    }

    private func show() {
        if compact { phonePresented = true }
        else { card.show() }
    }
}

/// A document renderer cannot reflow around its card. Use the available
/// page above the keyboard and prefer the space below the selected text.
struct ReviewDocumentCommentCard<Composer: View>: View {
    let selectionRect: CGRect?
    let topInset: CGFloat
    let identifier: String
    @ViewBuilder var composer: (CGFloat) -> Composer
    @State private var keyboardOverlap: CGFloat = 0
    @State private var cardHeight: CGFloat = 0
    /// The quote's first line, the field and the actions at this text size.
    @ScaledMetric(relativeTo: .body) private var minimumBudget: CGFloat = 140

    var body: some View {
        GeometryReader { geometry in
            let placement = placement(in: geometry)
            ReviewCommentCard(identifier: identifier) { composer(placement.availableHeight) }
                .frame(width: placement.width)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                .offset(x: placement.origin.x, y: placement.origin.y)
        }
        .background {
            ReviewKeyboardBoundary { if keyboardOverlap != $0 { keyboardOverlap = $0 } }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .stackBoundary()
    }

    private func placement(in geometry: GeometryProxy) -> (origin: CGPoint, width: CGFloat, availableHeight: CGFloat) {
        let margin: CGFloat = 8
        let global = geometry.frame(in: .global)
        let width = ReviewComposerLayout.cardWidth(in: global.width)
        let top = margin + topInset
        let bottom = max(top, global.height - keyboardOverlap - margin)
        let page = CGRect(x: margin, y: top, width: max(0, global.width - 2 * margin), height: bottom - top)
        let selection = selectionRect?.offsetBy(dx: -global.minX, dy: -global.minY)
            ?? CGRect(x: global.width / 2, y: top + (bottom - top) / 3, width: 0, height: 0)
        let origin = ReviewComposerLayout.documentCardOrigin(selection: selection, page: page,
                                                             width: width, height: cardHeight > 0 ? cardHeight : 160)
        return (origin, width, ReviewComposerLayout.documentCardBudget(selection: selection, page: page, minimum: minimumBudget))
    }
}

/// `.inspector` outside the phone layout only. On iPhone (and compact-width
/// iPad) a review is a destination in the Artifacts NavigationStack, and an
/// inspector attached there keeps the stack on its root: opening a review tab
/// left the overview showing. Phones present comments as a sheet instead.
struct RegularLayoutInspector<Panel: View>: ViewModifier {
    let isPhone: Bool
    let isPresented: Binding<Bool>
    let panel: () -> Panel

    func body(content: Content) -> some View {
        if isPhone {
            content
        } else {
            content.inspector(isPresented: isPresented, content: panel)
        }
    }
}

extension View {
    func regularLayoutInspector<Panel: View>(isPhone: Bool, isPresented: Binding<Bool>,
                                             @ViewBuilder content: @escaping () -> Panel) -> some View {
        modifier(RegularLayoutInspector(isPhone: isPhone, isPresented: isPresented, panel: content))
    }
}
