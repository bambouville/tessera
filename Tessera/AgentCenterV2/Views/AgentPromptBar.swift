import SwiftUI
import TesseraCore

private extension AgentUserPrompt {
    var reviewPointerKind: AgentReviewPointer.Kind? {
        guard !isCommand, hasWholeText else { return nil }
        return AgentReviewPointer.kind(of: availableText)
    }
}

/// Where the reader is, for the prompt bar: the first record on screen, and
/// the bar's next step after a tap. Its own object, so scrolling redraws the
/// bar and not the transcript.
@MainActor @Observable
final class AgentPromptBarReading {
    var firstVisibleRecordID: String?
    /// The prompt held after a successful jump, until the reader scrolls by
    /// hand or returns to the latest.
    var held: Held?

    struct Held: Equatable {
        let threadID: AgentThreadID
        let recordID: String
    }

    func release() { if held != nil { held = nil } }
}

/// A thread's prompts as the bar and its list show them: the Agent Host's
/// scan merged with loaded history (shared Core), oldest first.
struct AgentPromptList {
    let entries: [AgentUserPrompt]
    let positions: [String: Int]
    /// Prompt at or above each loaded record, including assistant-only ranges.
    let readingPositions: [String: Int]
    /// Every prompt of the thread is listed, so the count is exact.
    let exact: Bool
    /// No host scan: loaded history only, with older history unloaded.
    let loadedOnly: Bool
    /// The scan stopped at its limit; older prompts are unlisted.
    let capped: Bool

    static let empty = AgentPromptList(entries: [], positions: [:], readingPositions: [:], exact: true, loadedOnly: false, capped: false)
}

/// Rebuilds the merged list only when the scan or the loaded prompts change:
/// a thread snapshot changes many times a second while an agent works.
@MainActor
final class AgentPromptListCache {
    private struct LoadedRecord {
        let message: AgentMessage
        let sequence: UInt64?
        let prompt: AgentUserPrompt?
    }

    private var threadID: AgentThreadID?
    private var index: AgentUserPromptIndex?
    private var messages: [AgentMessage] = []
    private var windowVersion: UInt64?
    private var windowEpoch: String?
    private var records: [String: LoadedRecord] = [:]
    private var loaded: [AgentUserPrompt] = []
    private var hasOlder = false
    private var hasNewer = false
    private var list = AgentPromptList.empty

    func list(for thread: AgentThreadSnapshot, index: AgentUserPromptIndex?) -> AgentPromptList {
        let window = thread.ingestionWindow
        let sameThread = threadID == thread.summary.id
        let changed = !sameThread || window?.version != windowVersion || window?.epoch != windowEpoch || messages != thread.messages
        let older = window?.hasOlder ?? thread.hasMore
        let newer = window?.hasNewer ?? false
        guard changed || self.index != index || hasOlder != older || hasNewer != newer else { return list }

        if changed {
            var next: [String: LoadedRecord] = [:]
            loaded = thread.messages.compactMap { message in
                guard message.role == .user else { return nil }
                let sequence = window?.positions?.records[message.recordID]
                if sameThread, let cached = records[message.recordID],
                   cached.sequence == sequence, cached.message == message {
                    next[message.recordID] = cached
                    return cached.prompt
                }
                let prompt = AgentUserPromptIndex.entry(for: message, sequence: sequence, includesText: true)
                next[message.recordID] = .init(message: message, sequence: sequence, prompt: prompt)
                return prompt
            }
            records = next
            messages = thread.messages
            windowVersion = window?.version
            windowEpoch = window?.epoch
        }

        threadID = thread.summary.id; self.index = index; hasOlder = older; hasNewer = newer
        let merge = (index ?? AgentUserPromptIndex()).merge(with: loaded, hasOlder: older, hasNewer: newer)
        let positions = Dictionary(merge.entries.enumerated().map { ($1.recordID, $0) }, uniquingKeysWith: { first, _ in first })
        // A detached viewport may start between prompts. Compare positions
        // only in the same canonical generation.
        let firstLoaded = loaded.lazy.compactMap { positions[$0.recordID] }.first
        let firstRecord = messages.first { window?.positions?.records[$0.recordID] != nil }
        var preceding: Int?
        if let firstRecord, let sequence = window?.positions?.records[firstRecord.recordID],
           let source = AgentUserPrompt.positionSource(recordID: firstRecord.recordID, sequence: sequence) {
            preceding = merge.entries.lastIndex { $0.positionSource == source && ($0.sequence ?? .max) <= sequence }
        } else if let firstLoaded, firstLoaded > 0 {
            preceding = firstLoaded - 1
        }
        // Scanned records absent from a loaded interval cannot be displayed
        // there. Each loaded row uses the most recent prompt in that interval.
        var readingPositions: [String: Int] = [:]
        for message in messages {
            if let position = positions[message.recordID] { preceding = position }
            if let preceding { readingPositions[message.recordID] = preceding }
        }
        list = AgentPromptList(entries: merge.entries, positions: positions, readingPositions: readingPositions,
            exact: merge.exact, loadedOnly: !merge.usedScan && (older || newer), capped: merge.capped)
        return list
    }

}

/// One line under the thread header: the prompt the reader's place answers
/// to (the latest at the bottom, the newest prompt above the screen when
/// scrolled up). A tap jumps to it and the bar steps to the one before,
/// wrapping to the latest after the first. The button at its end lists
/// every prompt. Shown from the second prompt.
struct AgentPromptBar: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let thread: AgentThreadSnapshot
    let reading: AgentPromptBarReading
    let followingLatest: Bool
    let isCompact: Bool
    /// Over the transcript without the header's own backing.
    let drawsSurface: Bool
    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingList = false

    var body: some View {
        let list = model.promptListCache.list(for: thread, index: model.promptIndexes[thread.summary.id])
        if list.entries.count >= 2 {
            bar(list, shown: shownIndex(list))
        }
    }

    // MARK: Following the reader

    private func shownIndex(_ list: AgentPromptList) -> Int {
        let last = list.entries.count - 1
        if let held = reading.held, held.threadID == thread.summary.id, let index = list.positions[held.recordID] { return index }
        if followingLatest, thread.ingestionWindow?.atLiveHead != false { return last }
        guard let first = reading.firstVisibleRecordID else { return last }
        return list.readingPositions[first] ?? last
    }

    private func jump(to index: Int, _ list: AgentPromptList, stepBack: Bool = false) {
        guard list.entries.indices.contains(index) else { return }
        let count = list.entries.count
        let held = stepBack ? (index - 1 + count) % count : index
        let threadID = thread.summary.id
        let heldID = list.entries[held].recordID
        model.openPromptResult(list.entries[index].landing(threadID: threadID)) {
            reading.held = .init(threadID: threadID, recordID: heldID)
        }
    }

    // MARK: Bar

    private func countLabel(_ index: Int, _ list: AgentPromptList) -> String {
        let number = (index + 1).formatted(), total = list.entries.count.formatted()
        if list.loadedOnly { return String(localized: "\(number)/\(total) loaded", comment: "Prompt bar count over loaded history only: prompt 3 of the 9 loaded") }
        // Not prose: "+" marks a list the host capped (prompt 7 of 2,000 or more).
        if !list.exact { return "\(number)/\(total)+" }
        return "\(number)/\(total)"
    }

    /// The bar as VoiceOver reads it, with the count's qualifier spelled out.
    private func spokenLabel(_ index: Int, _ list: AgentPromptList, _ line: String) -> String {
        let number = (index + 1).formatted(), total = list.entries.count.formatted()
        if list.loadedOnly {
            return String(localized: "Prompt \(number) of \(total) loaded: \(line)",
                          comment: "VoiceOver label of the prompt bar when only loaded history is counted")
        }
        if !list.exact {
            return String(localized: "Prompt \(number) of \(total) or more: \(line)",
                          comment: "VoiceOver label of the prompt bar when older prompts are not listed")
        }
        return String(localized: "Prompt \(number) of \(total): \(line)", comment: "VoiceOver label of the prompt bar")
    }

    private func bar(_ list: AgentPromptList, shown: Int) -> some View {
        let entry = list.entries[shown]
        let reviewKind = entry.reviewPointerKind
        let count = countLabel(shown, list)
        return HStack(spacing: 0) {
            Button { jump(to: shown, list, stepBack: true) } label: {
                HStack(spacing: 8) {
                    track(shown: shown, count: list.entries.count)
                    Text(count)
                        .tesseraSansScaled(size: 12, weight: .semibold, relativeTo: .footnote)
                        .monospacedDigit()
                        .foregroundStyle(T.accent)
                        .fixedSize()
                    promptLine(entry, reviewKind: reviewKind)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, isCompact ? 16 : 22)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(spokenLabel(shown, list, reviewKind == nil ? entry.line : AgentReviewPointerChip.title))
            .accessibilityHint(String(localized: "Shows this prompt in the conversation.", comment: "VoiceOver hint of the prompt bar"))
            .accessibilityAction(named: Text("Previous prompt", comment: "VoiceOver action on the prompt bar")) {
                jump(to: max(0, shown - 1), list)
            }
            .accessibilityAction(named: Text("Next prompt", comment: "VoiceOver action on the prompt bar")) {
                jump(to: min(list.entries.count - 1, shown + 1), list)
            }
            .accessibilityAction(named: Text("All prompts", comment: "VoiceOver action on the prompt bar")) { openList() }
            .accessibilityIdentifier("agent-prompt-bar")
            Button { openList() } label: {
                Image(systemName: "list.bullet")
                    .font(.body.weight(.medium))
                    .foregroundStyle(T.fg)
                    .frame(width: 44, height: 32)
                    .contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(.plain)
            .padding(.trailing, isCompact ? 6 : 12)
            .accessibilityLabel(String(localized: "All Prompts", comment: "Button that lists every prompt of the thread"))
            .accessibilityIdentifier("agent-prompt-bar-list")
            .popover(isPresented: isCompact ? .constant(false) : $showingList, arrowEdge: .top) {
                AgentPromptListView(model: model, thread: thread, list: list, current: shown, isCompact: false,
                                    onJump: { index in showingList = false; jump(to: index, list) })
                    .frame(idealWidth: 400, idealHeight: 520)
                    .presentationCompactAdaptation(.popover)
            }
        }
        // Frosted chrome continues the header's own surface, hairline edged
        // like it; on a backing the header draws (Liquid Glass) the bar is a
        // row ruled off from the transcript.
        .background {
            if drawsSurface { Color.clear.modifier(AgentThreadChromeSurface(shape: Rectangle())) }
        }
        .overlay(alignment: .bottom) { if !drawsSurface { Rectangle().fill(T.border).frame(height: 0.5) } }
        .sheet(isPresented: isCompact ? $showingList : .constant(false)) {
            AgentPromptListView(model: model, thread: thread, list: list, current: shown, isCompact: true,
                                onJump: { index in showingList = false; jump(to: index, list) })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .stackBoundary()
    }

    private func openList() {
        model.onAction?(.scanPrompts(thread.summary.id))
        showingList = true
    }

    /// A 2 pt track whose thumb says where the bar's prompt sits.
    private func track(shown: Int, count: Int) -> some View {
        let height: CGFloat = 18
        let thumb = max(4, height / CGFloat(count))
        let top = count > 1 ? CGFloat(shown) / CGFloat(count - 1) * (height - thumb) : 0
        return Capsule().fill(T.border)
            .frame(width: 2, height: height)
            .overlay(alignment: .top) {
                Capsule().fill(T.accent).frame(width: 2, height: thumb).offset(y: top)
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func promptLine(_ entry: AgentUserPrompt, reviewKind: AgentReviewPointer.Kind?) -> some View {
        HStack(spacing: 4) {
            if let attachment = entry.attachments.first {
                Image(systemName: "photo").imageScale(.small).foregroundStyle(T.fgDim)
                if entry.line.isEmpty { Text(attachment).lineLimit(1) }
            }
            if let reviewKind {
                AgentReviewPointerChip(kind: reviewKind)
                    .tesseraSansScaled(size: 13, relativeTo: .subheadline).lineLimit(1)
            } else if entry.isCommand {
                Text(entry.line).font(Typography.code(size: 12)).lineLimit(1)
            } else {
                Text(entry.line).tesseraSansScaled(size: 13, relativeTo: .subheadline).lineLimit(1)
            }
        }
        .foregroundStyle(T.fg)
        .truncationMode(.tail)
    }
}

/// Every prompt of the thread, oldest at the top, opened at the bar's.
/// Rows show two lines; a chevron opens the prompt as written. Tapping a
/// row closes the list and jumps there.
struct AgentPromptListView: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let thread: AgentThreadSnapshot
    let list: AgentPromptList
    let current: Int
    let isCompact: Bool
    let onJump: (Int) -> Void
    @Environment(\.designTokens) private var T
    @State private var filter = ""
    @State private var expanded: Set<String> = []
    /// The list keeps the bar's prompt in view as rows arrive, until the
    /// reader scrolls it.
    @State private var anchored = true

    private var scanning: Bool {
        model.scanningPromptThreads.contains(thread.summary.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Prompts", comment: "Title of the list of a thread's prompts")
                    .tesseraSansScaled(size: 15, weight: .semibold, relativeTo: .headline)
                Text(list.entries.count.formatted())
                    .tesseraSansScaled(size: 13, relativeTo: .subheadline).monospacedDigit()
                    .foregroundStyle(T.fgDim)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, isCompact ? 18 : 14).padding(.bottom, 8)
            TextField(String(localized: "Filter prompts", comment: "Placeholder of the prompt list's filter"), text: $filter)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 16).padding(.bottom, 8)
                .accessibilityIdentifier("agent-prompt-list-filter")
            Divider()
            ScrollViewReader { proxy in
                List {
                    // Every note is about prompts above the first row.
                    if let note {
                        Text(note)
                            .tesseraSansScaled(size: 12, relativeTo: .footnote).foregroundStyle(T.fgDim)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .accessibilityIdentifier("agent-prompt-list-note")
                    }
                    if scanning {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading earlier prompts", comment: "While the Agent Host lists a thread's older prompts")
                                .tesseraSansScaled(size: 12, relativeTo: .footnote).foregroundStyle(T.fgDim)
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                    ForEach(rows, id: \.entry.recordID) { row in
                        AgentPromptRow(entry: row.entry, number: row.number, isCurrent: row.index == current,
                                       isExpanded: expanded.contains(row.entry.recordID),
                                       toggle: { toggle(row.entry.recordID) }, open: { onJump(row.index) })
                            .id(row.entry.recordID)
                            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 4))
                            .listRowBackground(row.index == current ? T.accentSoft : Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                // Opened at the bar's prompt: once laid out, and again with
                // the rows around it realized (a first jump lands on estimated
                // heights); again when a scan adds older rows above it.
                .task(id: list.entries.count) {
                    guard anchored, list.entries.indices.contains(current) else { return }
                    let id = list.entries[current].recordID
                    await Task.yield()
                    guard anchored else { return }
                    proxy.scrollTo(id, anchor: .center)
                    try? await Task.sleep(for: .milliseconds(120))
                    guard anchored else { return }
                    proxy.scrollTo(id, anchor: .center)
                }
                .onScrollPhaseChange { _, phase in if phase == .interacting { anchored = false } }
            }
        }
        .accessibilityIdentifier("agent-prompt-list")
        // The presentation follows the app's tokens, not only the system's.
        .preferredColorScheme(T.isLight ? .light : .dark)
        .stackBoundary()
    }

    private struct Row { let index: Int; let number: Int; let entry: AgentUserPrompt }

    private var rows: [Row] {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return list.entries.enumerated().compactMap { offset, entry in
            guard needle.isEmpty || entry.line.localizedCaseInsensitiveContains(needle)
                || entry.attachments.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) else { return nil }
            return Row(index: offset, number: offset + 1, entry: entry)
        }
    }

    private var note: String? {
        if list.loadedOnly {
            return String(localized: "Earlier prompts appear as history loads. Update the Agent Host to list the whole session.",
                          comment: "Note atop the prompt list when the host cannot list prompts")
        }
        if list.capped {
            return String(localized: "\(list.entries.count.formatted()) prompts listed. Older ones aren't: scroll the conversation up to read them.",
                          comment: "Note atop the prompt list past the 2,000-prompt limit")
        }
        if !list.exact, !scanning {
            return String(localized: "Some earlier prompts couldn't be listed. Scroll the conversation up to read them.",
                          comment: "Note atop the prompt list when the host stopped listing early")
        }
        return nil
    }

    private func toggle(_ recordID: String) {
        if expanded.remove(recordID) == nil { expanded.insert(recordID) }
    }
}

private struct AgentPromptRow: View {
    let entry: AgentUserPrompt
    let number: Int
    let isCurrent: Bool
    let isExpanded: Bool
    let toggle: () -> Void
    let open: () -> Void
    @Environment(\.designTokens) private var T

    var body: some View {
        let reviewKind = entry.reviewPointerKind
        let spokenLine = if reviewKind != nil {
            isExpanded ? entry.availableText : AgentReviewPointerChip.title
        } else {
            entry.line
        }
        HStack(alignment: .top, spacing: 8) {
            Button(action: open) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(number.formatted())
                        .tesseraSansScaled(size: 12, relativeTo: .footnote).monospacedDigit()
                        .foregroundStyle(isCurrent ? T.accent : T.fgDim)
                        .frame(minWidth: 26, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 3) {
                        text(reviewKind: reviewKind)
                        if let time = entry.displayTime {
                            Text(time, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                                .tesseraSansScaled(size: 11, relativeTo: .caption1).foregroundStyle(T.fgDim)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Prompt \(number.formatted()): \(spokenLine)", comment: "VoiceOver label of a row in the prompt list"))
            .contextMenu {
                if !entry.availableText.isEmpty {
                    Button {
                        UIPasteboard.general.string = entry.availableText
                    } label: {
                        Label(entry.hasWholeText ? String(localized: "Copy Prompt", comment: "Copies a prompt from the prompt list")
                              : String(localized: "Copy Prompt Preview", comment: "Copies only the text available in the prompt list"),
                              systemImage: "doc.on.doc")
                    }
                }
            }
            if entry.longer || reviewKind != nil {
                Button(action: toggle) {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .imageScale(.small)
                        .foregroundStyle(T.fgDim)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? String(localized: "Show Less", comment: "Collapses a prompt in the prompt list")
                                              : entry.hasWholeText
                                                ? String(localized: "Show the Whole Prompt", comment: "Expands a prompt in the prompt list")
                                                : String(localized: "Show Prompt Preview", comment: "Expands the available portion of a shortened prompt"))
            }
        }
    }

    @ViewBuilder
    private func text(reviewKind: AgentReviewPointer.Kind?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let attachment = entry.attachments.first {
                Label(attachment, systemImage: "photo")
                    .tesseraSansScaled(size: 12, relativeTo: .footnote).foregroundStyle(T.fgDim).lineLimit(1)
            }
            if isExpanded {
                let text = entry.availableText
                if !text.isEmpty {
                    Group {
                        if reviewKind != nil {
                            styled(text).fixedSize(horizontal: false, vertical: true)
                        } else {
                            written(text)
                        }
                    }
                    .textSelection(.enabled)
                    if text.count > 300 {
                        Button(action: toggle) {
                            Text("Show Less", comment: "Collapses a prompt in the prompt list")
                                .tesseraSansScaled(size: 12, weight: .medium, relativeTo: .footnote).foregroundStyle(T.accent)
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                    }
                }
                if !entry.hasWholeText, entry.textIsIncomplete != true {
                    Text("Tap to read the whole prompt in the conversation.", comment: "A prompt too long to keep in the prompt list")
                        .tesseraSansScaled(size: 12, relativeTo: .footnote).foregroundStyle(T.fgDim)
                }
            } else if let reviewKind {
                AgentReviewPointerChip(kind: reviewKind)
                    .tesseraSansScaled(size: 14, relativeTo: .body).foregroundStyle(T.fg).lineLimit(1)
            } else if !entry.line.isEmpty {
                styled(entry.line).lineLimit(2)
            }
        }
    }

    /// The prompt as its bubble shows it: fenced blocks in code style,
    /// inline markdown in the prose, line breaks kept.
    @ViewBuilder
    private func written(_ value: String) -> some View {
        if entry.isCommand {
            styled(value).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Self.segments(value).enumerated()), id: \.offset) { _, segment in
                    if segment.code {
                        Text(segment.text)
                            .font(Typography.code(size: 12))
                            .foregroundStyle(T.fg)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Text((try? AttributedString(markdown: segment.text,
                                                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                             ?? AttributedString(segment.text))
                            .tesseraSansScaled(size: 14, relativeTo: .body)
                            .foregroundStyle(T.fg)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Prose and ``` fenced blocks, in order; blank lines at a prose
    /// segment's ends dropped.
    static func segments(_ text: String) -> [(code: Bool, text: String)] {
        var result: [(code: Bool, text: String)] = []
        var lines: [Substring] = []
        var inCode = false
        func flush() {
            var body = lines.joined(separator: "\n")
            if !inCode { body = body.trimmingCharacters(in: .newlines) }
            if inCode || !body.trimmingCharacters(in: .whitespaces).isEmpty { result.append((inCode, body)) }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.drop(while: { $0 == " " }).hasPrefix("```") { flush(); inCode.toggle(); continue }
            lines.append(line)
        }
        flush()
        return result
    }

    private func styled(_ value: String) -> some View {
        Group {
            if entry.isCommand { Text(value).font(Typography.code(size: 13)) }
            else { Text(value).tesseraSansScaled(size: 14, relativeTo: .body) }
        }
        .foregroundStyle(T.fg)
    }
}
