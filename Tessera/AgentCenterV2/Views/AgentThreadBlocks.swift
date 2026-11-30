import Foundation
import SwiftUI
import TesseraCore
import UIKit

enum AgentTranscriptTypography {
    static func proseSize(isPhone: Bool) -> CGFloat { isPhone ? 15.5 : 14 }
    /// Tool, result, edit and subagent rows: quiet single lines at the
    /// transcript's pre-redesign size. SF at this exact size, scaled with
    /// Dynamic Type (`tesseraSansScaled`): `Typography.ui` rounds small sizes
    /// up to a text style (10.5 pt reads as 11 pt caption 2, 9 pt as 11 pt).
    static let quietRowSize: CGFloat = 10.5
    /// A quiet row's vertical padding, inside its tappable label, so a row
    /// stays compact without a 44 pt visual minimum. Touch-only phones get
    /// a little more height to aim at.
    static func quietRowPadding(isPhone: Bool) -> CGFloat { isPhone ? 10 : 7 }
    /// One line normally; accessibility sizes wrap, so a long label can't
    /// push the call's name or status out of view.
    static func quietRowLines(_ size: DynamicTypeSize) -> Int? { size.isAccessibilitySize ? nil : 1 }
}

struct AgentReviewPointerChip: View {
    let kind: AgentReviewPointer.Kind

    static var title: String {
        String(localized: "Review comments", comment: "Label in Agent Center for a sent code or document review")
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: kind == .changeset ? "plus.forwardslash.minus" : "doc.text")
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(verbatim: Self.title)
        }
    }
}

struct AgentMessageView: View, @MainActor Equatable {
    let message: AgentMessage
    @Bindable var model: AgentCenterV2PresentationModel
    let promptActionsAvailable: Bool
    let isCompact: Bool
    let artifactHostID: UUID
    let artifactSessionID: UUID?
    /// The message index of `message.blocks[0]`, for a part of a message.
    var firstBlockIndex = 0
    var copyText: String? = nil

    /// Unchanged rows skip body evaluation when the transcript re-renders
    /// for scroll position, paging or a newer row elsewhere.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.model === rhs.model &&
            lhs.promptActionsAvailable == rhs.promptActionsAvailable && lhs.isCompact == rhs.isCompact &&
            lhs.artifactHostID == rhs.artifactHostID && lhs.artifactSessionID == rhs.artifactSessionID &&
            lhs.firstBlockIndex == rhs.firstBlockIndex && lhs.copyText == rhs.copyText
    }
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.agentBlockDisclosures) private var disclosures
    @Environment(\.agentPromptAnswerDrafts) private var answerDrafts
    @Environment(\.displayScale) private var displayScale
    @State private var promptDetailExpanded = false
    /// A standalone message's typed answer; inside Agent Center the root's
    /// `answerDrafts` keeps it instead.
    @State private var localTypedAnswer = AgentPromptAnswerDrafts.Draft()
    @FocusState private var promptTextFocused: Bool

    private var isPhone: Bool { CompactLayout.isPhone(horizontalSizeClass) }

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 7) {
            ForEach(Array(message.blocks.enumerated()), id: \.offset) { pair in
                blockView(pair.element, disclosure: disclosure(pair.offset))
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    @ViewBuilder
    private var footer: some View {
        if let copyText {
            let isUser = message.role == .user
            let glyphAlignment: Alignment = message.displayTime != nil ? .center : (isUser ? .trailing : .leading)
            AgentMessageCopyFooterLayout(isUser: isUser) {
                if let time = message.displayTime { footerTime(time) }
                AgentMessageCopyButton(text: copyText, recordID: message.recordID, glyphAlignment: glyphAlignment)
            }
        } else if let time = message.displayTime {
            footerTime(time)
        }
    }

    private func footerTime(_ time: Date) -> some View {
        Text(time, style: .time)
            .tesseraSansScaled(size: 9)
            .monospacedDigit()
            .foregroundStyle(T.fgFaint)
    }

    /// Kept by the detail across container swaps; a standalone message keeps
    /// each disclosure's own state.
    private func disclosure(_ offset: Int) -> Binding<Bool>? {
        disclosures?.binding(AgentBlockDisclosures.key(recordID: message.recordID, blockIndex: firstBlockIndex + offset))
    }

    @ViewBuilder
    private func blockView(_ block: AgentBlock, disclosure: Binding<Bool>?) -> some View {
        switch block {
        case .text(let text):
            proseBlock(text)
        case .shellCommand(let command, let output, let exitCode, let truncated):
            AgentShellCommandView(command: command, output: output, exitCode: exitCode, outputTruncated: truncated, disclosure: disclosure)
                .padding(11)
                .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 9))
        case .thinking(let text):
            AgentBlockDisclosureGroup(isExpanded: disclosure) {
                AgentMarkdownText(source: text, isPhone: isPhone)
                    .foregroundStyle(T.fgDim)
                    .environment(\.agentTranscriptMarkdownForeground, T.fgDim)
                    .padding(.top, 5)
            } label: {
                Label("Thought", systemImage: "ellipsis.bubble")
                    .tesseraSansScaled(size: isPhone ? 13 : 11.5)
                    .foregroundStyle(T.fgFaint)
                    .padding(.vertical, AgentTranscriptTypography.quietRowPadding(isPhone: isPhone))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .tint(T.fgMuted)
            .padding(.horizontal, 10)
        case .toolCall(let name, let preview, _):
            AgentToolCard(icon: AgentActivitySummary.symbol(name), title: AgentActivitySummary.tool(name, preview: preview), preview: preview, disclosure: disclosure, toolName: name)
        case .toolResult(let preview, let truncated, _):
            AgentToolCard(icon: "terminal", title: truncated ? String(localized: "Result · truncated") : String(localized: "Result"), preview: preview,
                          disclosure: disclosure)
        case .edit(let path, let diff):
            AgentEditCard(path: path, diff: diff, hostID: artifactHostID, sessionID: artifactSessionID,
                          disclosure: disclosure)
        case .permission(let title), .question(let title):
            passivePrompt(title)
        case .answeredQuestions(let answers):
            answeredQuestions(answers)
        case .queuedMessage(let text):
            Text(text)
                .tesseraSansScaled(size: 11)
                .foregroundStyle(T.fgMuted)
                .padding(10)
                .background(T.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(T.amber.opacity(0.32), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
        case .workflow(let title):
            labeledCard(icon: "checklist", title: "Workflow", detail: title)
        case .subagent(let id, let type):
            AgentToolCard(icon: "point.3.connected.trianglepath.dotted", title: type ?? String(localized: "Subagent"), preview: id, disclosure: disclosure)
        case .compactSummary(let text):
            AgentBlockDisclosureGroup(isExpanded: disclosure) {
                AgentMarkdownText(source: text, isPhone: isPhone)
                    .foregroundStyle(T.fgDim)
                    .environment(\.agentTranscriptMarkdownForeground, T.fgDim)
                    .padding(.top, 5)
            } label: {
                Text("Context compacted · tap to expand")
                    .tesseraSansScaled(size: isPhone ? 13 : 11.5)
                    .foregroundStyle(T.fgFaint)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(T.border, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
        case .systemEvent(let detail):
            Text(detail)
                .tesseraSansScaled(size: 10)
                .foregroundStyle(T.fgFaint)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(T.border).frame(width: 2) }
        case .completion(let detail):
            HStack(spacing: 9) {
                Image(systemName: "checkmark").foregroundStyle(T.green)
                Text(detail ?? "Finished").foregroundStyle(T.fgMuted)
            }
            .tesseraSansScaled(size: 11)
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(T.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(T.green.opacity(0.28), lineWidth: 1))
        case .attachment(let name, let mediaType):
            labeledCard(icon: "paperclip", title: mediaType ?? "attachment", detail: name)
        case .actionPrompt(let prompt):
            actionPrompt(prompt)
        case .workflowTasks(let tasks):
            AgentWorkflowTasksView(tasks: tasks)
        case .subagentGroup(let subagents):
            AgentSubagentGroupView(subagents: subagents, onOpen: { model.select($0) })
        case .unknown(let type):
            labeledCard(icon: "questionmark.circle", title: "Unsupported Event", detail: type)
        }
    }

    @ViewBuilder
    private func proseBlock(_ text: String) -> some View {
        let prose = AgentMarkdownText(source: text, isPhone: isPhone)
            .foregroundStyle(T.fg)
            .lineSpacing(3)

        if message.role == .user {
            let review = firstBlockIndex == 0 && message.blocks.count == 1 && copyText == text
                ? AgentReviewPointer.kind(of: text) : nil
            if let review {
                userBubble(
                    AgentReviewPointerChip(kind: review)
                        .tesseraSansScaled(size: AgentTranscriptTypography.proseSize(isPhone: isPhone), relativeTo: .body)
                        .foregroundStyle(T.fg)
                )
                // The copy button beside the time still copies the whole pointer (copyText == text).
            } else {
                userBubble(prose)
            }
        } else {
            prose.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func userBubble(_ content: some View) -> some View {
        content
            .padding(11)
            .background(T.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(T.accent.opacity(0.35), lineWidth: 1)
            }
            // Five relative columns preserve the mockup's 80% bubble cap
            // on phone widths without measuring geometry. iPad bubbles
            // retain the established 520pt conversational maximum.
            .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in
                min(width * 0.8, 520)
            }
    }

    private func passivePrompt(_ title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised").foregroundStyle(T.amber)
            Text(title).foregroundStyle(T.fgMuted)
        }
        .tesseraSansScaled(size: 11)
        .padding(11)
        .background(T.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(T.amber.opacity(0.3), lineWidth: 1))
    }

    /// The person's answers in the agent's own question dialog (Codex request_user_input,
    /// Claude's AskUserQuestion), which the transcript records as JSON or a sentence. Shown
    /// on the person's side like their messages: each question, then the answer chosen.
    /// Sized on the transcript's own scale: the answer reads like the person's
    /// message text beside it, the question and labels a step below.
    @ViewBuilder
    private func answeredQuestions(_ answers: [AgentAnsweredQuestion]) -> some View {
        let prose = AgentTranscriptTypography.proseSize(isPhone: isPhone)
        let card = VStack(alignment: .leading, spacing: 0) {
            Label("Answered", systemImage: "checkmark.bubble")
                .tesseraSansScaled(size: isPhone ? 13 : 11.5, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(T.fgMuted)
                .padding(.bottom, 8)
            ForEach(Array(answers.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Rectangle().fill(T.border).frame(height: 1 / displayScale).padding(.vertical, 10)
                }
                // Each line keeps its whole wrapped height. A card that arrives
                // while its thread is on screen was otherwise laid out with a
                // note cut to one line on iPad (peer v35).
                VStack(alignment: .leading, spacing: 3) {
                    if let header = item.header {
                        Text(header).tesseraSansScaled(size: isPhone ? 12 : 10.5, weight: .medium, relativeTo: .caption1).foregroundStyle(T.fgDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(item.question).tesseraSansScaled(size: prose - 1.5, relativeTo: .subheadline).foregroundStyle(T.fgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let answer = item.answer {
                        Text(answer).tesseraSansScaled(size: prose, weight: .semibold, relativeTo: .body).foregroundStyle(T.fg)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // A note without a choice is the whole answer.
                    if let note = item.note {
                        Text(note).tesseraSansScaled(size: item.answer == nil ? prose : prose - 1.5, relativeTo: .body)
                            .foregroundStyle(item.answer == nil ? T.fg : T.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, item.answer == nil ? 0 : 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .textSelection(.enabled)
        .padding(12)
        .background(T.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(T.accent.opacity(0.35), lineWidth: 1))
        // One container for the card, so VoiceOver groups its answers and the
        // identifier names the card rather than its first child (the label).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-answered-questions")
        if message.role == .user {
            card.containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in min(width * 0.8, 520) }
        } else {
            card.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func actionPrompt(_ prompt: AgentActionPrompt) -> some View {
        let vertical = prompt.kind.map { [AgentPromptKind.question, .multiSelect, .review].contains($0) } == true
            || prompt.options.contains { $0.detail != nil }
        let available = promptActionsAvailable && !(model.selectedThreadID.map { model.answeringPromptThreads.contains($0) } ?? false)
        return VStack(alignment: .leading, spacing: 10) {
            if prompt.kind == .deferred {
                // Collapsed async questions: the count is the whole message.
                Group {
                    if prompt.pendingCount == 1 { Text("1 question waiting") }
                    else { Text("\(prompt.pendingCount ?? 0) questions waiting") }
                }
                .font(Typography.ui(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(T.fg)
                Text("Codex keeps working while they wait")
                    .font(Typography.ui(size: 10)).foregroundStyle(T.fgDim)
            } else {
                // Each text keeps its whole wrapped height: a card that follows
                // an answered one was otherwise laid out with its body cut to
                // one line on iPad (peer r10d).
                promptTitle(prompt)
                    .font(.headline)
                    .foregroundStyle(T.fg)
                    .fixedSize(horizontal: false, vertical: true)
                if let progress = prompt.progress {
                    Text(progress).font(Typography.ui(size: 10).monospacedDigit()).foregroundStyle(T.fgDim)
                }
                if let question = prompt.question, !AgentActivitySummary.isPermission(prompt) {
                    Text(question).font(Typography.ui(size: 11, weight: .medium)).foregroundStyle(T.fg)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if prompt.isBlocking == false && prompt.kind != nil && ![.permission, .deferred].contains(prompt.kind) {
                Text("The agent keeps working while this waits")
                    .font(Typography.ui(size: 10)).foregroundStyle(T.fgDim)
            }
            if AgentActivitySummary.isPermission(prompt),
               let threadID = model.selectedThreadID,
               let directory = model.threadFilesDirectories[threadID],
               directory.binding == model.selectedThreadForDetail?.binding {
                Text(verbatim: directory.path).font(Typography.code(size: 12)).foregroundStyle(T.fgMuted)
            }
            if let detail = prompt.detail {
                let permission = AgentActivitySummary.isPermission(prompt)
                VStack(alignment: .leading, spacing: 4) {
                    Text(detail)
                        .font(permission ? Typography.code(size: 12) : Typography.ui(size: 10.5))
                        .foregroundStyle(T.fgMuted)
                        .lineLimit(promptDetailExpanded ? nil : 8)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if AgentActivitySummary.offersDetailDisclosure(detail, permission: permission) {
                        Button(promptDetailExpanded ? "Less" : "More") { promptDetailExpanded.toggle() }
                            .font(Typography.ui(size: 10))
                            .frame(minHeight: isCompact ? 44 : 38)
                    }
                }
                .padding(9)
                .background(T.bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            if let entry = prompt.entry, !entry.text.isEmpty {
                Text("In the terminal: \(Text(entry.text).font(Typography.code(size: 10)))")
                    .font(Typography.ui(size: 10)).foregroundStyle(T.fgDim).lineLimit(1)
            }
            if !promptActionsAvailable {
                Text("Open terminal to answer after the live agent binding is verified.")
                    .font(Typography.ui(size: 10))
                    .foregroundStyle(T.fgDim)
            }
            if vertical {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(AgentActivitySummary.orderedOptions(prompt)) { option in promptOption(option, prompt: prompt, available: available, vertical: true) }
                }
            } else {
                AgentCenterV2FlowLayout(spacing: 7) {
                    ForEach(AgentActivitySummary.orderedOptions(prompt)) { option in promptOption(option, prompt: prompt, available: available, vertical: false) }
                }
            }
            if typedAnswer(prompt).isOpen || prompt.kind == .textEntry && prompt.options.isEmpty {
                HStack(spacing: 7) {
                    TextField("Your answer", text: Binding(
                        get: { typedAnswer(prompt).text },
                        set: { text in
                            var draft = typedAnswer(prompt)
                            draft.text = text
                            setTypedAnswer(draft, for: prompt)
                        }
                    ))
                        .focused($promptTextFocused)
                        .textFieldStyle(.plain)
                        .font(Typography.ui(size: 11))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(T.border, lineWidth: 1))
                        .accessibilityIdentifier("agent-center-v2-answer-text")
                        .disabled(!available)
                        .onSubmit { sendPromptText(prompt, available: available) }
                    Button("Send") { sendPromptText(prompt, available: available) }
                        .font(Typography.ui(size: 10.5, weight: .medium))
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(!available || AgentPromptAnswerPlanner.sanitizedText(typedAnswer(prompt).text).isEmpty)
                        .accessibilityIdentifier("agent-center-v2-answer-send")
                }
                .onChange(of: promptTextFocused) { _, focused in
                    if focused { model.keyboardFocus = .promptAnswer }
                    else if model.keyboardFocus == .promptAnswer {
                        model.keyboardFocus = .none
                        model.updatePromptKeyboardFocus()
                    }
                }
            }
            if let controls = prompt.controls {
                HStack(spacing: 7) {
                    ForEach(controls, id: \.kind) { control in
                        Button {
                            answer(prompt, goal: .control(control.kind))
                        } label: {
                            Text(Self.controlLabel(control.kind))
                                .font(Typography.ui(size: 10.5, weight: control.kind == .open ? .medium : .regular))
                                .foregroundStyle(control.kind == .cancel ? T.fgDim : T.fg)
                                .frame(minWidth: 44, minHeight: isCompact ? 44 : 38)
                                .padding(.horizontal, 8)
                                .background(control.kind == .open ? T.accentSoft : T.inputBgSoft, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(T.border, lineWidth: 1))
                        }
                        .disabled(!available)
                        .accessibilityIdentifier("agent-center-v2-answer-control-\(control.kind.rawValue)")
                    }
                }
            }
        }
        .padding(12)
        .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(T.border, lineWidth: 1))
        .background(GeometryReader { geometry in
            Color.clear.preference(key: AgentPromptCardPreference.self, value: AgentPromptCardFrame(
                token: prompt.token, frame: geometry.frame(in: .named("agent-rows"))))
        })
        .onChange(of: prompt.token.rawValue) { previous, _ in
            localTypedAnswer = .init()
            if let answerDrafts, let thread = model.selectedThreadID {
                answerDrafts[.init(thread: thread, token: previous)] = .init()
            }
            promptTextFocused = false
            promptDetailExpanded = false
        }
    }

    private func promptTitle(_ prompt: AgentActionPrompt) -> Text {
        let thread = model.selectedThreadForDetail
        let agent = thread.map { AgentActivitySummary.agentName($0.summary.id.providerID, fallback: $0.summary.providerName) }
            ?? String(localized: "Agent")
        return Text(verbatim: AgentActivitySummary.promptHeadline(prompt, agent: agent))
    }

    private func promptOption(_ option: TesseraCore.AgentPromptOption, prompt: AgentActionPrompt,
                              available: Bool, vertical: Bool) -> some View {
        Button {
            if option.acceptsText == true {
                setTypedAnswer(.init(isOpen: true), for: prompt)
                promptTextFocused = true
            } else {
                answer(prompt, goal: .option(option.id))
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                if prompt.kind == .multiSelect {
                    Image(systemName: option.isChecked == true ? "checkmark.square" : "square")
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.role == .chat ? String(localized: "Chat About This") : AgentActivitySummary.optionLabel(option, prompt: prompt))
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = option.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if vertical { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: vertical ? .infinity : nil, minHeight: 44, alignment: .leading)
        }
        .modifier(NativeButtonStyle(prominent: AgentActivitySummary.isPermission(prompt) ? AgentActivitySummary.prominentOptionID(prompt) == option.id : option.isDefault))
        .accessibilityIdentifier("agent-center-v2-answer-\(option.id)")
        .accessibilityLabel("Answer \(option.label)")
        .disabled(!available)
    }

    private static func controlLabel(_ kind: AgentPromptControlKind) -> LocalizedStringKey {
        switch kind {
        case .open: "Answer"
        case .next: "Next"
        case .skip: "Skip"
        case .cancel: "Cancel"
        }
    }

    /// The answer typed into this card. Prompt cards answer the selected
    /// thread (see `answer`), so its drafts are kept under that thread.
    private func typedAnswer(_ prompt: AgentActionPrompt) -> AgentPromptAnswerDrafts.Draft {
        guard let answerDrafts, let thread = model.selectedThreadID else { return localTypedAnswer }
        return answerDrafts[.init(thread: thread, token: prompt.token.rawValue)]
    }

    private func setTypedAnswer(_ draft: AgentPromptAnswerDrafts.Draft, for prompt: AgentActionPrompt) {
        guard let answerDrafts, let thread = model.selectedThreadID else {
            localTypedAnswer = draft
            return
        }
        answerDrafts[.init(thread: thread, token: prompt.token.rawValue)] = draft
    }

    private func answer(_ prompt: AgentActionPrompt, goal: AgentPromptAnswerGoal) {
        model.keyboardFocus = .action
        guard let threadID = model.selectedThreadID else { return }
        model.onAction?(.answer(threadID: threadID, token: prompt.token, goal: goal))
    }

    private func sendPromptText(_ prompt: AgentActionPrompt, available: Bool) {
        let text = typedAnswer(prompt).text
        guard available, !AgentPromptAnswerPlanner.sanitizedText(text).isEmpty else { return }
        answer(prompt, goal: .text(text))
        promptTextFocused = false
    }

    private func labeledCard(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: icon).foregroundStyle(T.fgDim)
            Text(title).foregroundStyle(T.fgMuted)
            Text(detail).foregroundStyle(T.fgDim).lineLimit(1)
        }
        .tesseraSansScaled(size: 10.5)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(T.border, lineWidth: 1))
    }
}

/// Give the whole button a measured footer. SwiftUI can report an overlay's
/// overhang in its accessibility frame while dropping taps there (iOS 27).
private struct AgentMessageCopyFooterLayout: Layout {
    let isUser: Bool

    static let glyphSize: CGFloat = 12
    static let hitWidth: CGFloat = 44
    static let spaceBelowGlyphRow = AgentTranscriptStackLayout.rowGap
    private static let timestampGap: CGFloat = 3

    private func timestampSize(_ subviews: Subviews) -> CGSize? {
        subviews.count == 2 ? subviews[0].sizeThatFits(.unspecified) : nil
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let time = timestampSize(subviews)
        let minimumWidth = time.map { $0.width + Self.timestampGap + Self.glyphSize / 2 + Self.hitWidth / 2 }
            ?? Self.hitWidth
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimumWidth
        return CGSize(width: max(width, minimumWidth),
                      height: (time?.height ?? Self.glyphSize) + Self.spaceBelowGlyphRow)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let button = subviews.last else { return }
        let edge = isUser ? bounds.maxX : bounds.minX
        let direction: CGFloat = isUser ? -1 : 1
        let centerInset: CGFloat
        let hitWidth: CGFloat
        if let time = timestampSize(subviews) {
            subviews[0].place(at: CGPoint(x: edge, y: bounds.minY), anchor: isUser ? .topTrailing : .topLeading,
                              proposal: ProposedViewSize(time))
            centerInset = time.width + Self.timestampGap + Self.glyphSize / 2
            hitWidth = min(Self.hitWidth, 2 * centerInset)
        } else {
            // A lone glyph is at the row edge. Put its extra width inside the row.
            centerInset = Self.hitWidth / 2
            hitWidth = Self.hitWidth
        }
        button.place(at: CGPoint(x: edge + direction * centerInset, y: bounds.minY), anchor: .top,
                     proposal: ProposedViewSize(width: hitWidth, height: bounds.height))
    }
}

private struct AgentMessageCopyButton: View {
    let text: String
    let recordID: String
    let glyphAlignment: Alignment
    @Environment(\.designTokens) private var T
    @Environment(\.isEnabled) private var isEnabled
    @State private var feedbackID: UUID?

    /// How long the checkmark stays. A DEBUG UI test stretches it with
    /// `TESSERA_COPY_FEEDBACK_MS`: on a loaded simulator XCUITest's tap and
    /// first query alone outlast 1.5 s.
    private static let feedbackHold: Duration = {
        #if DEBUG
        if let ms = ProcessInfo.processInfo.environment["TESSERA_COPY_FEEDBACK_MS"].flatMap(Int.init), ms > 0 {
            return .milliseconds(ms)
        }
        #endif
        return .milliseconds(1_500)
    }()

    private static var copied: String {
        String(localized: "Copied", comment: "VoiceOver announcement and value after copying a transcript message")
    }

    var body: some View {
        let glyphSize = AgentMessageCopyFooterLayout.glyphSize
        Image(systemName: feedbackID == nil ? "doc.on.doc" : "checkmark")
            .font(.system(size: 10))
            .imageScale(.small)
            .foregroundStyle(T.fgFaint)
            .frame(width: glyphSize, height: glyphSize)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: glyphAlignment)
            .padding(.bottom, AgentMessageCopyFooterLayout.spaceBelowGlyphRow)
            .background {
                AgentMessageCopyTapRegion(copy: isEnabled ? copy : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityRepresentation {
                Button(action: copy) {
                    Text("Copy Message", comment: "Accessibility label for copying a transcript message")
                }
                .accessibilityValue(feedbackID == nil ? "" : Self.copied)
                .accessibilityIdentifier("agent-message-copy-\(recordID)")
            }
            .task(id: feedbackID) { [feedbackID] in
                guard let feedbackID else { return }
                try? await Task.sleep(for: Self.feedbackHold)
                guard !Task.isCancelled, self.feedbackID == feedbackID else { return }
                self.feedbackID = nil
            }
            .onDisappear { feedbackID = nil }
            .stackBoundary()
    }

    private func copy() {
        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
        feedbackID = UUID()
        UIAccessibility.post(notification: .announcement, argument: Self.copied)
    }
}

/// SwiftUI can hit a button with the touch's contact area even when the
/// point is in the next row. Selectable text can also win hits above its
/// frame. Observe taps at their common scroll view and use the footer's
/// measured rectangle, independent of which child UIKit hit.
private struct AgentMessageCopyTapRegion: UIViewRepresentable {
    let copy: (() -> Void)?

    func makeUIView(context: Context) -> Region { Region() }

    func updateUIView(_ view: Region, context: Context) {
        view.copy = copy
        view.attach()
    }

    static func dismantleUIView(_ view: Region, coordinator: ()) {
        view.copy = nil
        view.detach()
    }

    final class Region: UIView {
        var copy: (() -> Void)?
        private weak var observer: TapObserver?

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            attach()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        func attach() {
            var ancestor = window == nil ? nil : superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            let scroll = ancestor as? UIScrollView
            if let observer, observer.view === scroll { return }
            detach()
            guard let scroll else { return }
            let existing = scroll.gestureRecognizers?.first { $0 is TapObserver } as? TapObserver
            let observer = existing ?? TapObserver()
            if existing == nil { scroll.addGestureRecognizer(observer) }
            observer.regions.add(self)
            self.observer = observer
        }

        func detach() {
            guard let observer else { return }
            observer.regions.remove(self)
            if observer.regions.count == 0 { observer.view?.removeGestureRecognizer(observer) }
            self.observer = nil
        }
    }

    final class TapObserver: UITapGestureRecognizer, UIGestureRecognizerDelegate {
        let regions = NSHashTable<Region>.weakObjects()
        private weak var target: Region?
        private weak var trackedTouch: UITouch?
        private var downTime: TimeInterval = 0
        private var endedInside = false

        init() {
            super.init(target: nil, action: nil)
            addTarget(self, action: #selector(copyAtTap))
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Decline other rows at touch-down so this recognizer never
            // participates in their selection, link or tool gestures.
            guard trackedTouch == nil, let scroll = view as? UIScrollView, !scroll.isDragging, !scroll.isDecelerating,
                  scroll.bounds.contains(touch.location(in: scroll)),
                  let region = regions.allObjects.first(where: {
                      $0.copy != nil && $0.bounds.contains(touch.location(in: $0))
                  }) else { return false }
            target = region
            trackedTouch = touch
            downTime = touch.timestamp
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            if let touch = trackedTouch, touches.contains(touch), let target, let view {
                endedInside = touch.timestamp - downTime <= 0.5
                    && view.bounds.contains(touch.location(in: view))
                    && target.bounds.contains(touch.location(in: target))
            }
            super.touchesEnded(touches, with: event)
        }

        override func reset() {
            super.reset()
            target = nil
            trackedTouch = nil
            endedInside = false
        }

        @objc private func copyAtTap() {
            guard endedInside, let target, regions.contains(target),
                  let scroll = view as? UIScrollView, !scroll.isDragging, !scroll.isDecelerating else { return }
            target.copy?()
        }
    }
}

/// Core retains the bounded parser and a transcript-sized cache, which keeps
/// file links for the native link text and is purged with transcript content
/// on memory warnings. Each rendered row also keeps its last tree, so its
/// own re-renders skip even the cache lookup.
enum AgentTranscriptMarkdown {
    static func parse(_ source: String) -> AgentMarkdownDocument {
        AgentMarkdownDocument.parseTranscript(source)
    }

    @MainActor
    final class Cache {
        private var source: String?
        private var document: AgentMarkdownDocument?

        func value(for source: String) -> AgentMarkdownDocument {
            if self.source == source, let document { return document }
            let started = Date()
            let document = AgentTranscriptMarkdown.parse(source)
            AgentCenterV2PerformanceDiagnostics.shared.record("markdownParseSync", since: started)
            self.source = source
            self.document = document
            return document
        }
    }
}

private struct AgentTranscriptMarkdownForegroundKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    /// Transcript prose's text color where it isn't the default (quotes,
    /// thoughts, summaries); native runs can't read `foregroundStyle`.
    var agentTranscriptMarkdownForeground: Color? {
        get { self[AgentTranscriptMarkdownForegroundKey.self] }
        set { self[AgentTranscriptMarkdownForegroundKey.self] = newValue }
    }
}

/// Paragraphs with links use a read-only native text view: it opens a link on
/// one tap, gives each link the terminal's menu on a press (path actions for
/// file links; open and copy for web links), and selects text like the
/// selectable SwiftUI leaves around it. A link inside a selectable SwiftUI
/// `Text` never opened on a tap (iOS 27), SwiftUI `Text` has no link-specific
/// menu API, and UIKit's text item API keeps the rest of the paragraph inert.
struct AgentTranscriptFileLinkText: UIViewRepresentable {
    let content: AttributedString
    let size: CGFloat
    let textStyle: UIFont.TextStyle
    let semibold: Bool
    let isPhone: Bool
    let foreground: Color
    let accent: Color
    var alignment: NSTextAlignment = .left
    @Environment(\.agentTranscriptMarkdownForeground) private var quoteForeground
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
        context.coordinator.openURL = { openURL($0) }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let rendered = Self.attributedText(content, size: size, textStyle: textStyle, semibold: semibold,
                                           isPhone: isPhone, foreground: UIColor(quoteForeground ?? foreground),
                                           alignment: alignment, traits: traits)
        if view.attributedText != rendered { view.attributedText = rendered }
        view.linkTextAttributes = [.foregroundColor: UIColor(accent)]
    }

    static func attributedText(_ content: AttributedString, size: CGFloat, textStyle: UIFont.TextStyle,
                               semibold: Bool, isPhone: Bool, foreground: UIColor,
                               alignment: NSTextAlignment, traits: UITraitCollection) -> NSAttributedString {
        let scaledSize = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: size, compatibleWith: traits)
        let rendered = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        for run in content.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = UIFont.systemFont(ofSize: scaledSize, weight: intent.contains(.stronglyEmphasized) ? .bold : semibold ? .semibold : .regular)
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
            rendered.append(NSAttributedString(string: String(content[run.range].characters), attributes: attributes))
        }
        return rendered
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: measured.height)
    }

    class Coordinator: NSObject, UITextViewDelegate {
        var openURL: (URL) -> Void = { _ in }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard let url = Self.link(of: textItem) else { return defaultAction }
            return linkAction(for: url)
        }

        private static func link(of item: UITextItem) -> URL? {
            if case .link(let url) = item.content { return url }
            return nil
        }

        func linkAction(for url: URL) -> UIAction {
            UIAction { [weak self] _ in self?.openURL(url) }
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard let url = Self.link(of: textItem) else { return UITextItem.MenuConfiguration(menu: defaultMenu) }
            if AgentTranscriptLinkDestination.filePath(url) != nil {
                guard let menu = linkMenu(for: url, in: textView) else { return nil }
                // A remote path must never preview the phone's filesystem.
                return UITextItem.MenuConfiguration(preview: nil, menu: menu)
            }
            guard let menu = linkMenu(for: url, in: textView) else { return UITextItem.MenuConfiguration(menu: defaultMenu) }
            // No preview: UIKit would load the page from this device, and a
            // remote loopback address names the host's server, not this device's.
            return UITextItem.MenuConfiguration(preview: nil, menu: menu)
        }

        /// A file link's path actions, or the terminal's web link menu.
        func linkMenu(for url: URL, in textView: UITextView) -> UIMenu? {
            if AgentTranscriptLinkDestination.filePath(url) != nil {
                return AgentTranscriptFileLinkMenu.menu(for: url, in: textView)
            }
            guard let link = TerminalLinkDetector.validate(url.absoluteString) else { return nil }
            var actions = [
                UIAction(title: String(format: String(localized: "Open %@"), link.displayHost)) { [weak self] _ in self?.openURL(url) },
                UIAction(title: String(localized: "Copy Link")) { _ in UIPasteboard.general.string = link.target },
            ]
            if !ArtifactsWebPolicy.isLoopback(link.target) {
                actions.append(UIAction(title: String(localized: "Open in Safari")) { _ in
                    ArtifactTerminalLinkRouting.open(link.target, onOpenLink: nil) { UIApplication.shared.open($0) }
                })
            }
            return UIMenu(children: actions)
        }
    }
}

/// A transcript link paragraph's text view. On iPadOS 27, when selectable
/// SwiftUI `Text` sits beside it, SwiftUI's own container
/// (`PlatformGroupContainer`) wins the hit test for the paragraph, so UIKit
/// never hands this view a touch: a tap opens nothing and a press shows no
/// menu (iPhone delivers both). `AgentTranscriptLinkRecovery` opens the link
/// or shows its menu for exactly that case.
final class AgentTranscriptLinkTextView: UITextView {
    var openLink: (URL) -> Void = { _ in }
    /// The link's menu, the same one UIKit shows on a delivered press.
    var linkMenu: (URL) -> UIMenu? = { _ in nil }
    private var menuPresenter: AgentTranscriptLinkMenuPresenter?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        AgentTranscriptLinkRecovery.track(self)
    }

    /// Whether the text holds a link: only those views need link recovery,
    /// which every touch in the window checks.
    private(set) var containsLinks = false

    override var attributedText: NSAttributedString! {
        didSet {
            var found = false
            if let text = attributedText {
                text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                    if value != nil { found = true; stop.pointee = true }
                }
            }
            if found != containsLinks {
                containsLinks = found
                AgentTranscriptLinkRecovery.track(self)
            }
        }
    }

    /// The selection as plain text: a list marker as "• " rather than its
    /// layout tabs, and a line break as a newline.
    var selectedPlainText: String? {
        // A selection across mixed-direction text can be several ranges;
        // `selectedRange` is their union, unselected text between included.
        var ranges = [selectedRange]
        if #available(iOS 26.0, *) { ranges = selectedRanges }
        let text = AgentTranscriptProse.plainText(attributedText, ranges: ranges)
        return text.isEmpty ? nil : text
    }

    override func copy(_ sender: Any?) {
        guard let text = selectedPlainText else { return super.copy(sender) }
        UIPasteboard.general.string = text
    }

    /// The scroll views this paragraph moves in, innermost first (a table's
    /// horizontal scroller, then the transcript). This view never scrolls.
    var enclosingScrollViews: [UIScrollView] {
        var scrolls: [UIScrollView] = []
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView { scrolls.append(scroll) }
            view = current.superview
        }
        return scrolls
    }

    /// The link whose glyphs lie under `point`, in this view's coordinates.
    func link(at point: CGPoint) -> URL? {
        guard let text = attributedText, text.length > 0, let position = closestPosition(to: point) else { return nil }
        let offset = self.offset(from: beginningOfDocument, to: position)
        for index in [offset, offset - 1] where index >= 0 && index < text.length {
            var range = NSRange()
            let value = text.attribute(.link, at: index, effectiveRange: &range)
            guard let url = value as? URL ?? (value as? String).flatMap(URL.init(string:)),
                  let start = self.position(from: beginningOfDocument, offset: range.location),
                  let end = self.position(from: start, offset: range.length),
                  let span = textRange(from: start, to: end) else { continue }
            if selectionRects(for: span).contains(where: { $0.rect.insetBy(dx: -2, dy: -4).contains(point) }) { return url }
        }
        return nil
    }

    /// Shows `url`'s menu at `point` with an edit menu of its own (a separate
    /// delegate, so the text view's own selection menu is untouched).
    func presentLinkMenu(for url: URL, at point: CGPoint) {
        guard let menu = linkMenu(url) else { return }
        let presenter = menuPresenter ?? AgentTranscriptLinkMenuPresenter(view: self)
        menuPresenter = presenter
        presenter.present(menu, at: point)
    }
}

private final class AgentTranscriptLinkMenuPresenter: NSObject, UIEditMenuInteractionDelegate {
    private var interaction: UIEditMenuInteraction?
    private var menu: UIMenu?

    init(view: UIView) {
        super.init()
        let interaction = UIEditMenuInteraction(delegate: self)
        view.addInteraction(interaction)
        self.interaction = interaction
    }

    func present(_ menu: UIMenu, at point: CGPoint) {
        self.menu = menu
        interaction?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? { menu }
}

/// Opens a transcript link, or shows its menu, when SwiftUI's container took
/// the touch (see `AgentTranscriptLinkTextView`). One tap and one press
/// observer per window; neither claims a touch: they cancel nothing, delay
/// nothing, and recognize alongside every other gesture. They act only when
/// all of these hold:
/// - the hit view is not inside a link view (UIKit's own link handling runs
///   then, so a link never opens twice);
/// - the hit view encloses a link view and sits inside that view's nearest
///   scroll view (a sheet, popover or overlay above the transcript never
///   encloses it);
/// - no scroll view around the link is dragging or decelerating (a tap that
///   stops a fling only stops it, as in UIKit);
/// - the point is on a link's glyphs.
@MainActor
enum AgentTranscriptLinkRecovery {
    private static let views = NSHashTable<AgentTranscriptLinkTextView>.weakObjects()
    /// Longer is a press. Measured between the touch's own timestamps, so a
    /// busy main thread delaying the tap's action never turns it into a press.
    static let longestTap: TimeInterval = 0.5

    static func track(_ view: AgentTranscriptLinkTextView) {
        guard let window = view.window, view.containsLinks else { views.remove(view); return }
        views.add(view)
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is AgentTranscriptLinkTapRecovery }) else { return }
        window.addGestureRecognizer(AgentTranscriptLinkTapRecovery())
        window.addGestureRecognizer(AgentTranscriptLinkPressRecovery())
    }

    /// The link view whose touch SwiftUI's container took, if the touch is on
    /// one of its links. Every touch in the window (the terminal's too)
    /// passes through here, so the cheap exits come first.
    static func swallowedLinkView(for touch: UITouch) -> AgentTranscriptLinkTextView? {
        guard views.count > 0, let hit = touch.view, let window = hit.window, hit !== window else { return nil }
        let live = views.allObjects.filter { $0.window === window }
        if live.contains(where: { hit.isDescendant(of: $0) }) { return nil }
        return live.first { view in
            guard view.isDescendant(of: hit), !view.isHidden, view.alpha > 0.01 else { return false }
            let scrolls = view.enclosingScrollViews
            guard let nearest = scrolls.first, hit.isDescendant(of: nearest),
                  !scrolls.contains(where: { $0.isDragging || $0.isDecelerating }) else { return false }
            let point = touch.location(in: view)
            return view.bounds.contains(point) && view.link(at: point) != nil
        }
    }
}

final class AgentTranscriptLinkTapRecovery: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var candidate: AgentTranscriptLinkTextView?
    private var touchDown: TimeInterval?
    private var touchUp: TimeInterval?

    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(recover))
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        candidate = AgentTranscriptLinkRecovery.swallowedLinkView(for: touch)
        return candidate != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touchDown == nil { touchDown = touches.first?.timestamp }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        touchUp = touches.first?.timestamp
        super.touchesEnded(touches, with: event)
    }

    override func reset() {
        super.reset()
        touchDown = nil
        touchUp = nil
    }

    @objc private func recover() {
        guard state == .ended, let view = candidate, view.window != nil else { return }
        candidate = nil
        guard let down = touchDown, let up = touchUp, up - down <= AgentTranscriptLinkRecovery.longestTap,
              let url = view.link(at: location(in: view)) else { return }
        view.openLink(url)
    }
}

final class AgentTranscriptLinkPressRecovery: UILongPressGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var candidate: AgentTranscriptLinkTextView?

    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(recover))
        minimumPressDuration = AgentTranscriptLinkRecovery.longestTap
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        candidate = AgentTranscriptLinkRecovery.swallowedLinkView(for: touch)
        return candidate != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func recover() {
        guard state == .began, let view = candidate, view.window != nil else { return }
        candidate = nil
        let point = location(in: view)
        guard let url = view.link(at: point) else { return }
        view.presentLinkMenu(for: url, at: point)
    }
}

/// Shared Core owns parsing and sanitisation. This view only maps its typed
/// document tree to native SwiftUI, so terminal output and tool cards cannot
/// accidentally acquire Markdown interpretation on the Apple surface.
///
/// Text is selectable leaf by leaf: plain runs as selectable SwiftUI `Text`,
/// linked runs as native text views that select on their own, so no
/// selection environment reaches the link views. On iPad, selectable `Text`
/// beside a link paragraph still takes its touches;
/// `AgentTranscriptLinkRecovery` restores them
/// (`testAgentTranscriptLinkOpensOnTheFirstTap`).
private struct AgentMarkdownText: View {
    let source: String
    let isPhone: Bool
    @State private var markdownCache = AgentTranscriptMarkdown.Cache()
    private var document: AgentMarkdownDocument { markdownCache.value(for: source) }
    @Environment(\.designTokens) private var T

    init(source: String, isPhone: Bool) {
        self.source = source
        self.isPhone = isPhone
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            segments(document.blocks, spacing: AgentTranscriptProse.blockSpacing)
            if document.truncated { Text("…").foregroundStyle(T.fgDim) }
        }
    }

    /// Runs of paragraphs, headings and lists as native text (one selection
    /// spans the run); other blocks as SwiftUI views between them.
    @ViewBuilder
    private func segments(_ nodes: [AgentMarkdownNode], spacing: CGFloat) -> some View {
        ForEach(Array(AgentTranscriptProse.segments(nodes).enumerated()), id: \.offset) { _, segment in
            switch segment {
            case .prose(let run):
                AgentTranscriptProseText(nodes: run, isPhone: isPhone, foreground: T.fg,
                                         marker: T.fgDim, checked: T.green, accent: T.accent, spacing: spacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .block(let node):
                block(node)
            }
        }
    }

    // Erase at the recursive boundary. Otherwise the opaque type contains
    // itself through nested lists/quotes and the SwiftUI type checker stalls.
    private func block(_ node: AgentMarkdownNode) -> AnyView {
        AnyView(blockContent(node))
    }

    @ViewBuilder
    private func blockContent(_ node: AgentMarkdownNode) -> some View {
        switch node.kind {
        case .paragraph:
            inlineText(node.children)
                .tesseraSansScaled(size: AgentTranscriptTypography.proseSize(isPhone: isPhone), relativeTo: .body)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .heading:
            inlineText(node.children, size: headingSize(node.level), textStyle: headingTextStyle(node.level), semibold: true)
                .tesseraSansScaled(size: headingSize(node.level), relativeTo: headingTextStyle(node.level))
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .quote:
            VStack(alignment: .leading, spacing: 7) { blocks(node.children, spacing: 7) }
            .padding(.leading, 11)
            .overlay(alignment: .leading) { Rectangle().fill(T.border).frame(width: 2) }
            .foregroundStyle(T.fgMuted)
            .environment(\.agentTranscriptMarkdownForeground, T.fgMuted)
        case .unorderedList:
            list(node, ordered: false)
        case .orderedList:
            list(node, ordered: true)
        case .listItem:
            listItem(node, marker: "•")
        case .codeBlock:
            codeBlock(node)
        case .thematicBreak:
            Rectangle().fill(T.border).frame(height: 1).padding(.vertical, 4)
        case .table:
            table(node)
        case .tableRow, .tableCell:
            inlineText(node.children)
                .tesseraSansScaled(size: AgentTranscriptTypography.proseSize(isPhone: isPhone), relativeTo: .body)
        case .text, .strong, .emphasis, .strikethrough, .inlineCode, .link,
             .softBreak, .lineBreak, .image:
            inlineText([node])
                .tesseraSansScaled(size: AgentTranscriptTypography.proseSize(isPhone: isPhone), relativeTo: .body)
        }
    }

    /// `spacing` is the enclosing stack's, so a run's blocks keep it.
    @ViewBuilder
    private func blocks(_ nodes: [AgentMarkdownNode], spacing: CGFloat) -> some View {
        segments(nodes, spacing: spacing)
    }

    private func list(_ node: AgentMarkdownNode, ordered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(node.children.enumerated()), id: \.offset) { index, child in
                listItem(
                    child,
                    marker: ordered ? "\((node.start ?? 1) + index)." : "•"
                )
            }
        }
    }

    private func listItem(_ node: AgentMarkdownNode, marker: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text(node.checked.map { $0 ? "☑" : "☐" } ?? marker)
                .tesseraSansScaled(size: isPhone ? 13 : 11.5)
                .foregroundStyle(node.checked == true ? T.green : T.fgDim)
                .frame(minWidth: 18, alignment: .trailing)
            VStack(alignment: .leading, spacing: 6) {
                blocks(node.children, spacing: AgentTranscriptProse.itemSpacing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func codeBlock(_ node: AgentMarkdownNode) -> some View {
        let source = node.text ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let language = node.language, !language.isEmpty {
                    Text(language)
                        .tesseraSansScaled(size: isPhone ? 10.5 : 9.5, weight: .medium)
                        .foregroundStyle(T.fgDim)
                }
                Spacer()
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": source]], options: [.localOnly: true])
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .tesseraSansScaled(size: isPhone ? 10.5 : 9.5)
                .foregroundStyle(T.fgMuted)
                .accessibilityLabel("Copy Code")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(source)
                    .font(Typography.code(size: isPhone ? 13 : 12))
                    .foregroundStyle(T.fg)
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .preventHiddenStatusBarScrollToTop()
            }
        }
        .padding(10)
        .background(T.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T.border, lineWidth: 1))
    }

    private func table(_ node: AgentMarkdownNode) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(node.children.enumerated()), id: \.offset) { _, row in
                    GridRow(alignment: .top) {
                        ForEach(Array(row.children.enumerated()), id: \.offset) { _, cell in
                            inlineText(cell.children, size: isPhone ? 14 : 12.5, semibold: cell.level == 1, alignment: cell.alignment == "right" ? .right : cell.alignment == "center" ? .center : .left)
                                .tesseraSansScaled(size: isPhone ? 14 : 12.5, relativeTo: .body)
                                .fontWeight(cell.level == 1 ? .semibold : .regular)
                                .frame(minWidth: isPhone ? 120 : 140, alignment: cellAlignment(cell.alignment))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                                .overlay(alignment: .trailing) { Rectangle().fill(T.border).frame(width: 1) }
                        }
                    }
                    .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 1) }
                }
            }
            .background(T.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .fixedSize(horizontal: true, vertical: false)
            .preventHiddenStatusBarScrollToTop()
        }
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T.border, lineWidth: 1))
    }

    @ViewBuilder
    private func inlineText(_ nodes: [AgentMarkdownNode], size: CGFloat? = nil,
                            textStyle: UIFont.TextStyle = .body, semibold: Bool = false, alignment: NSTextAlignment = .left) -> some View {
        let content = inlineAttributed(nodes)
        if content.runs.contains(where: { $0.link != nil }) {
            AgentTranscriptFileLinkText(content: content, size: size ?? AgentTranscriptTypography.proseSize(isPhone: isPhone),
                                        textStyle: textStyle, semibold: semibold, isPhone: isPhone,
                                        foreground: T.fg, accent: T.accent, alignment: alignment)
        } else {
            Text(content).textSelection(.enabled).transcriptTextHitShape()
        }
    }

    private func inlineAttributed(_ nodes: [AgentMarkdownNode]) -> AttributedString {
        let started = Date()
        defer { AgentCenterV2PerformanceDiagnostics.shared.record("nativeTextSync", since: started) }
        return AgentTranscriptInline.attributed(nodes, isPhone: isPhone)
    }

    private func headingSize(_ level: Int?) -> CGFloat {
        AgentTranscriptHeading.size(level, isPhone: isPhone)
    }

    private func headingTextStyle(_ level: Int?) -> UIFont.TextStyle {
        AgentTranscriptHeading.textStyle(level)
    }

    private func cellAlignment(_ alignment: String?) -> Alignment {
        switch alignment {
        case "center": .center
        case "right": .trailing
        default: .leading
        }
    }
}

/// Consecutive tool activity, folded into one quiet row until the reader
/// opens it. Opened, the run's own rows follow it as transcript rows (see
/// `AgentThreadDetailView.liveConversation`), and each opens its arguments.
/// A run of one call reads as that call ("Read FilesPanelView.swift"); two
/// or more calls, or a run whose preview was shortened, read as the run
/// ("6 tool calls · Bash"), with its latest call.
struct AgentToolRunView: View, Equatable {
    let run: AgentToolRun
    let expanded: Bool
    let onToggle: () -> Void
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.run == rhs.run && lhs.expanded == rhs.expanded
    }

    /// The one tool activity this run stands for, if it stands for one. A
    /// shortened run keeps its summary, which says so.
    private var singleActivity: AgentBlock? {
        guard !run.entries.contains(where: { $0.block == .shortenedPreviewNotice }) else { return nil }
        let calls = run.entries.filter { if case .toolCall = $0.block { return true }; return false }
        if calls.count == 1 { return calls[0].block }
        let results = run.entries.filter { if case .toolResult = $0.block { return true }; return false }
        return calls.isEmpty && results.count == 1 ? results[0].block : nil
    }

    var body: some View {
        let single = singleActivity
        Button { onToggle() } label: {
            HStack(spacing: 9) {
                switch single {
                case .toolCall(let name, let preview, _)?:
                    Image(systemName: AgentActivitySummary.symbol(name)).frame(width: 14).foregroundStyle(T.fgDim)
                    AgentActivitySummary.toolText(name, preview: preview, size: AgentTranscriptTypography.quietRowSize)
                        .lineLimit(AgentTranscriptTypography.quietRowLines(dynamicTypeSize))
                case .toolResult(_, let truncated, _)?:
                    Image(systemName: "terminal").frame(width: 14).foregroundStyle(T.fgDim)
                    Text(truncated ? String(localized: "Result · truncated") : String(localized: "Result"))
                        .lineLimit(AgentTranscriptTypography.quietRowLines(dynamicTypeSize))
                default:
                    Image(systemName: "wrench.and.screwdriver").frame(width: 14).foregroundStyle(T.fgDim)
                    // At accessibility sizes the latest call goes under the
                    // count; beside it, the count would leave it a few
                    // characters per line.
                    let stacked = dynamicTypeSize.isAccessibilitySize
                    let pair = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                        : AnyLayout(HStackLayout(spacing: 9))
                    pair {
                        Text(run.summaryTitle).foregroundStyle(T.fg).monospacedDigit()
                            .lineLimit(AgentTranscriptTypography.quietRowLines(dynamicTypeSize))
                            .layoutPriority(1)
                        if let latest = run.latestCall {
                            HStack(spacing: 9) {
                                if !stacked { Text(verbatim: "·").foregroundStyle(T.fgFaint) }
                                AgentActivitySummary.toolText(latest.name, preview: latest.preview, size: AgentTranscriptTypography.quietRowSize)
                                    .lineLimit(AgentTranscriptTypography.quietRowLines(dynamicTypeSize))
                            }
                        }
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
            }
            .tesseraSansScaled(size: AgentTranscriptTypography.quietRowSize)
            .foregroundStyle(T.fgMuted)
            .padding(.vertical, AgentTranscriptTypography.quietRowPadding(isPhone: CompactLayout.isPhone(horizontalSizeClass)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle(single))
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("agent-tool-run-\(run.id)")
        .padding(.horizontal, 10)
    }

    private func accessibilityTitle(_ single: AgentBlock?) -> String {
        switch single {
        case .toolCall(let name, let preview, _)?:
            return AgentActivitySummary.tool(name, preview: preview)
        case .toolResult(_, let truncated, _)?:
            return truncated ? String(localized: "Result · truncated") : String(localized: "Result")
        default:
            let latest = run.latestCall.map { AgentActivitySummary.tool($0.name, preview: $0.preview) }
            return ([run.summaryTitle] + (latest.map { [$0] } ?? [])).joined(separator: ", ")
        }
    }
}

/// One tool call, result or subagent: a quiet row whose arguments open below it.
private struct AgentToolCard: View {
    let icon: String
    let title: String
    let preview: String
    var disclosure: Binding<Bool>? = nil
    var toolName: String? = nil
    @State private var localExpanded = false
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        DisclosureGroup(isExpanded: disclosure ?? $localExpanded) {
            Text(preview)
                .font(Typography.code(size: 10.5))
                .foregroundStyle(T.fgMuted)
                .textSelection(.enabled)
                .transcriptTextHitShape()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 7)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).frame(width: 14).foregroundStyle(T.fgDim)
                if let toolName {
                    AgentActivitySummary.toolText(toolName, preview: preview, size: AgentTranscriptTypography.quietRowSize)
                        .foregroundStyle(T.fgMuted).lineLimit(AgentTranscriptTypography.quietRowLines(dynamicTypeSize))
                } else {
                    Text(title).foregroundStyle(T.fgMuted).lineLimit(AgentTranscriptTypography.quietRowLines(dynamicTypeSize))
                }
            }
            .tesseraSansScaled(size: AgentTranscriptTypography.quietRowSize)
            .padding(.vertical, AgentTranscriptTypography.quietRowPadding(isPhone: CompactLayout.isPhone(horizontalSizeClass)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        // A quiet row: the disclosure chevron is monochrome, not the accent.
        .tint(T.fgMuted)
        .padding(.horizontal, 10)
    }
}

private struct AgentEditCard: View {
    let path: String?
    let diff: String?
    var hostID: UUID? = nil
    var sessionID: UUID? = nil
    var disclosure: Binding<Bool>? = nil
    @State private var localExpanded = false
    @Environment(\.designTokens) private var T
    @Environment(\.openArtifact) private var openArtifact
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        DisclosureGroup(isExpanded: disclosure ?? $localExpanded) {
            if let diff {
                Text(diff)
                    .font(Typography.code(size: 10))
                    .foregroundStyle(T.fgMuted)
                    .textSelection(.enabled)
                    .transcriptTextHitShape()
            }
            if let path, let diff, let hostID, let openArtifact {
                Button {
                    // Snapshots expose the host/binding but no thread cwd;
                    // keep relative paths intact rather than guessing a root.
                    let firstLine = String(diff.prefix { !$0.isNewline })
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
                    )
                    openArtifact(ArtifactOpenRequest(
                        hostID: hostID,
                        target: .change(
                            path: path, diff: diff,
                            summary: firstLine.isEmpty ? String(localized: "Edit") : firstLine
                        ),
                        origin: .agentEdit,
                        sessionID: sessionID
                    ))
                } label: {
                    Label("Open as a Tab", systemImage: "square.stack.3d.up")
                        .tesseraSansScaled(size: 10.5)
                        .foregroundStyle(T.fgMuted)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(T.border, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
                .padding(.bottom, 7)
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "pencil.line").frame(width: 14).foregroundStyle(T.fgDim)
                // Quiet like "Read …": a disclosure label otherwise takes the accent.
                Group {
                    if let path {
                        Text("Edited \(Text(verbatim: (path as NSString).lastPathComponent).font(Typography.code(size: AgentTranscriptTypography.quietRowSize)))")
                    } else { Text("Edited File") }
                }
                .foregroundStyle(T.fgMuted)
                .lineLimit(1)
                Spacer(minLength: 4)
                if let diff {
                    let lines = diff.components(separatedBy: .newlines)
                    Text(verbatim: "+\(lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count)")
                        .foregroundStyle(T.green).monospacedDigit()
                    Text(verbatim: "−\(lines.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count)")
                        .foregroundStyle(T.red).monospacedDigit()
                }
            }
            .tesseraSansScaled(size: AgentTranscriptTypography.quietRowSize)
            .padding(.vertical, AgentTranscriptTypography.quietRowPadding(isPhone: CompactLayout.isPhone(horizontalSizeClass)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .tint(T.fgMuted)
        .padding(.horizontal, 10)
    }
}

private struct AgentWorkflowTasksView: View {
    let tasks: [AgentWorkflowTask]
    @Environment(\.designTokens) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text("Workflow"); Spacer(); Text("\(tasks.filter { $0.state == .completed }.count) of \(tasks.count)") }
                .tesseraSansScaled(size: 10)
                .monospacedDigit()
                .foregroundStyle(T.fgDim)
                .padding(10)
                .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 1) }
            ForEach(tasks) { task in
                HStack(spacing: 9) {
                    Image(systemName: task.state == .completed ? "checkmark.square.fill" : task.state == .working ? "circle.dotted" : "square")
                        .foregroundStyle(task.state == .completed ? T.green : task.state == .working ? T.amber : T.fgDim)
                    Text(task.title).foregroundStyle(task.state == .completed ? T.fgDim : T.fgMuted)
                    Spacer()
                    if let owner = task.owner { Text(owner).foregroundStyle(T.fgFaint) }
                }
                .tesseraSansScaled(size: 10.5)
                .padding(.horizontal, 10).padding(.vertical, 8)
            }
        }
    }
}

private struct AgentSubagentGroupView: View {
    let subagents: [AgentSubagentSummary]
    let onOpen: (AgentThreadID) -> Void
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(subagents) { subagent in
                DisclosureGroup {
                    if let summary = subagent.summary {
                        AgentMarkdownText(source: summary, isPhone: CompactLayout.isPhone(horizontalSizeClass))
                            .foregroundStyle(T.fgDim)
                            .environment(\.agentTranscriptMarkdownForeground, T.fgDim)
                    }
                    Text(verbatim: subagent.id).font(Typography.code(size: 12))
                    if let threadID = subagent.threadID {
                        Button("Open") { onOpen(threadID) }.frame(minWidth: 44, minHeight: 44)
                    }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "point.3.connected.trianglepath.dotted").frame(width: 14)
                        Text(verbatim: [subagent.summary ?? subagent.id, subagent.type, statusText(subagent.status)]
                            .compactMap { $0 }.joined(separator: " · "))
                    }
                    .tesseraSansScaled(size: AgentTranscriptTypography.quietRowSize).foregroundStyle(T.fgMuted)
                    .padding(.vertical, AgentTranscriptTypography.quietRowPadding(isPhone: CompactLayout.isPhone(horizontalSizeClass)))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .tint(T.fgMuted)
            }
        }
        .padding(.horizontal, 10)
    }

    private func statusText(_ status: TesseraCore.AgentStatus) -> String {
        AgentThreadTitleStatus.resolve(program: nil, enabled: false, status: status, attention: .none).text
    }
}

struct AgentChangesView: View {
    let changes: AgentChangeSummary
    var hostID: UUID? = nil
    var sessionID: UUID? = nil
    @Environment(\.designTokens) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Text("\(changes.edits.count) files").foregroundStyle(T.fgMuted)
                if let added = changes.authoritativeTotals.linesAdded { Text("+\(added)").foregroundStyle(T.green) }
                if let removed = changes.authoritativeTotals.linesRemoved { Text("−\(removed)").foregroundStyle(T.red) }
                Spacer()
                Text("Provider totals").foregroundStyle(T.fgFaint)
            }
            .tesseraSansScaled(size: 10.5)
            .monospacedDigit()
            if changes.edits.isEmpty {
                Text("No file changes in this thread yet.")
                    .tesseraSansScaled(size: 11)
                    .foregroundStyle(T.fgDim)
            } else {
                ForEach(changes.edits) { edit in
                    AgentEditCard(path: edit.path, diff: edit.diff, hostID: hostID, sessionID: sessionID)
                }
            }
        }
        .padding(12)
        .background(T.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(T.border, lineWidth: 1))
    }
}

/// A disclosure whose state the detail keeps when it supplies one.
private struct AgentBlockDisclosureGroup<Content: View, Label: View>: View {
    let isExpanded: Binding<Bool>?
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label
    @State private var localExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: isExpanded ?? $localExpanded, content: content, label: label)
    }
}

/// Shared command styling for a canonical record and its pending send.
struct AgentShellCommandView: View {
    let command: String
    var output: String? = nil
    var exitCode: Int? = nil
    var outputTruncated = false
    var disclosure: Binding<Bool>? = nil
    @State private var localExpanded = false
    @Environment(\.designTokens) private var T

    private var expanded: Bool { disclosure?.wrappedValue ?? localExpanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Shell Command", systemImage: "terminal")
                .tesseraSansScaled(size: 10).foregroundStyle(T.fgMuted)
            Text(verbatim: command).font(Typography.code(size: 12)).textSelection(.enabled).transcriptTextHitShape()
            if let output, !output.isEmpty {
                Text(verbatim: output + (outputTruncated ? "\n…" : ""))
                    .font(Typography.code(size: 11))
                    .lineLimit(expanded ? nil : 4).textSelection(.enabled).transcriptTextHitShape()
                // Short output shows whole; offer more whenever 4 lines may cut it (120 bytes wraps past 4 lines on the narrowest phone bubble).
                if outputTruncated || output.utf8.count > 120 || output.split(separator: "\n", omittingEmptySubsequences: false).count > 4 {
                    Button {
                        if let disclosure { disclosure.wrappedValue.toggle() }
                        else { localExpanded.toggle() }
                    } label: {
                        Text(expanded ? "Less" : "More")
                            .tesseraSansScaled(size: 10)
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if let exitCode, exitCode != 0 {
                Text(String(format: String(localized: "Exit %d"), exitCode))
                    .tesseraSansScaled(size: 10).monospacedDigit().foregroundStyle(T.fgMuted)
            }
        }
        .foregroundStyle(T.fg)
        .stackBoundary()
    }
}

/// Display-only summaries. The original arguments and answer IDs remain authoritative.
enum AgentActivitySummary {
    static func providerName(_ id: AgentProviderID, fallback: String) -> String {
        AgentProviderRegistry.builtIn.manifest(for: id)?.displayName ?? fallback
    }

    static func tool(_ name: String, preview: String) -> String {
        let arguments = preview.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let path = (arguments?["file_path"] ?? arguments?["path"] ?? arguments?["filename"]) as? String
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainPath = arguments == nil && !trimmed.contains("\n") && !trimmed.contains("{") && !trimmed.contains("[")
            ? trimmed : nil
        let file = (path ?? plainPath).map { ($0 as NSString).lastPathComponent }
        switch name.lowercased() {
        case "read", "read_file", "readfile":
            return file.map { String(localized: "Read \($0)") } ?? String(localized: "Read File")
        case "edit", "edit_file", "write", "write_file", "multiedit":
            return file.map { String(localized: "Edited \($0)") } ?? String(localized: "Edited File")
        default:
            // Arbitrary tool arguments (including shell commands) stay behind disclosure.
            return name
        }
    }

    static func toolText(_ name: String, preview: String, size: CGFloat = 13) -> Text {
        let summary = tool(name, preview: preview)
        let arguments = preview.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let path = (arguments?["file_path"] ?? arguments?["path"] ?? arguments?["filename"]) as? String
        let file = ((path ?? preview) as NSString).lastPathComponent
        return Typography.uiText(summary, size: size, codeTokens: file.isEmpty ? [] : [file])
    }

    static func symbol(_ name: String) -> String {
        switch name.lowercased() {
        case "read", "read_file", "readfile": "doc.text"
        case "edit", "edit_file", "write", "write_file", "multiedit": "pencil.line"
        case "bash", "shell", "exec_command": "terminal"
        default: "wrench.adjustable"
        }
    }

    static func isPermission(_ prompt: AgentActionPrompt) -> Bool {
        prompt.kind == nil || prompt.kind == .permission
    }

    static func offersDetailDisclosure(_ detail: String, permission: Bool) -> Bool {
        // Approval text can wrap past the line limit at any length.
        permission || detail.components(separatedBy: "\n").count > 8 || detail.count > 240
    }

    static func optionLabel(_ option: TesseraCore.AgentPromptOption, prompt: AgentActionPrompt) -> String {
        guard isPermission(prompt) else { return option.label }
        switch option.label.lowercased() {
        case "yes", "allow", "approve once": return String(localized: "Allow")
        case "always", "always allow": return String(localized: "Always Allow")
        case "no", "deny", "reject": return String(localized: "Deny")
        default: return option.label
        }
    }

    static func isAllow(_ option: TesseraCore.AgentPromptOption) -> Bool {
        ["yes", "allow", "approve once"].contains(option.label.lowercased())
    }

    static func prominentOptionID(_ prompt: AgentActionPrompt) -> String? {
        prompt.options.first(where: isAllow)?.id ?? prompt.options.first(where: { $0.isDefault })?.id
    }

    static func orderedOptions(_ prompt: AgentActionPrompt) -> [TesseraCore.AgentPromptOption] {
        guard isPermission(prompt) else { return prompt.options }
        func rank(_ option: TesseraCore.AgentPromptOption) -> Int {
            switch option.label.lowercased() {
            case "no", "deny", "reject": 0
            case "always", "always allow": 1
            case "yes", "allow", "approve once": 3
            default: 2
            }
        }
        return prompt.options.enumerated().sorted {
            let lhs = rank($0.element), rhs = rank($1.element)
            return lhs == rhs ? $0.offset < $1.offset : lhs < rhs
        }.map(\.element)
    }

    /// A shell command approval (Claude "Bash command", Codex "run the following
    /// command"), as opposed to an edit, a new file or a plan.
    static func isCommandPermission(_ prompt: AgentActionPrompt) -> Bool { permissionAction(prompt) == .command }

    /// The agent as its permission question names it: "Claude", not the
    /// product name "Claude Code" the list and header show.
    static func agentName(_ id: AgentProviderID, fallback: String) -> String {
        id == .claude ? "Claude" : providerName(id, fallback: fallback)
    }

    /// What a permission would let the agent do, as far as the provider's title and
    /// question say ("Edit file", "Do you want to make this edit to …?").
    enum PermissionAction: Equatable { case command, edit, create, fetch, read, tool }

    /// Titles and questions that name no action.
    static let genericPermissionWording: Set<String> = ["", "permission requested", "permission request", "permission",
        "do you want to proceed?", "would you like to proceed?"]

    /// Whole words only: "Ready to code?" is a plan, not a read, and an edit to
    /// "ChangesetCommands.swift" is not a command.
    private static func permissionWords(_ text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
    }

    private static func permissionAction(words: Set<String>, bash: Bool = false) -> PermissionAction? {
        if bash || words.contains("command") { return .command }
        if !words.isDisjoint(with: ["edit", "edits", "overwrite"]) { return .edit }
        if !words.isDisjoint(with: ["create", "write"]) { return .create }
        if words.contains("fetch") { return .fetch }
        if words.contains("read") { return .read }
        if !words.isDisjoint(with: ["tool", "mcp"]) { return .tool }
        return nil
    }

    static func permissionAction(_ prompt: AgentActionPrompt) -> PermissionAction? {
        // The title first ("Bash command", "Edit file", "Create file"), then the
        // question, which can name a file whose name looks like an action.
        let title = prompt.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let titleWords = permissionWords(title)
        if let action = permissionAction(words: titleWords, bash: titleWords.contains("bash")) { return action }
        let question = (prompt.question ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let action = permissionAction(words: permissionWords(question)) { return action }
        // Only a generic title and question fall back to the command shown under
        // them ("Bash   swift build", "$ swift build"): a plan's text can quote
        // commands without asking to run them.
        guard genericPermissionWording.contains(title), genericPermissionWording.contains(question) else { return nil }
        let lines = (prompt.detail ?? "").components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.contains { $0.hasPrefix("$ ") || $0.hasPrefix("Bash ") } ? .command : nil
    }

    /// A card's heading. A permission asks in the platform's words, naming
    /// the agent and what it would do ("Allow Claude to run this command?");
    /// one that says neither keeps the provider's own question ("Exit plan
    /// mode?"), or asks to continue. Other prompts keep their title.
    static func promptHeadline(_ prompt: AgentActionPrompt, agent: String) -> String {
        guard isPermission(prompt) else { return prompt.title }
        switch permissionAction(prompt) {
        case .command: return String(localized: "Allow \(agent) to run this command?")
        case .edit: return String(localized: "Allow \(agent) to make this edit?")
        case .create: return String(localized: "Allow \(agent) to create this file?")
        case .fetch: return String(localized: "Allow \(agent) to fetch this page?")
        case .read: return String(localized: "Allow \(agent) to read this file?")
        case .tool: return String(localized: "Allow \(agent) to use this tool?")
        case nil:
            let headline = permissionHeadline(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
            return genericPermissionWording.contains(headline.lowercased()) ? String(localized: "Allow \(agent) to continue?") : headline
        }
    }

    /// The specific question ("Do you want to make this edit to X?"); a bare
    /// "proceed?" says less than the provider's title ("Ready to code?").
    static func permissionHeadline(_ prompt: AgentActionPrompt) -> String {
        guard let question = prompt.question?.trimmingCharacters(in: .whitespaces), !question.isEmpty else { return prompt.title }
        let generic = ["do you want to proceed?", "would you like to proceed?"].contains(question.lowercased())
        return generic && !prompt.title.isEmpty ? prompt.title : question
    }

    static func permissionCommand(_ prompt: AgentActionPrompt) -> String {
        guard let detail = prompt.detail else { return prompt.question ?? prompt.title }
        let lines = detail.components(separatedBy: .newlines)
        if let command = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("$") }) {
            return String(command.trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        let first = lines.first(where: { !$0.hasPrefix("cwd:") && !$0.isEmpty }) ?? prompt.title
        return first.hasPrefix("Bash   ") ? String(first.dropFirst(7)) : first
    }
}
