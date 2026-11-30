import SwiftUI
import UIKit
import TesseraCore

struct AgentThreadListView: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let isCompact: Bool
    /// The desk of a laptop-folded Duo, below the viewer: no tab bar to clear
    /// and no floating button, and search rides the hinge, because the
    /// keyboard covers the desk.
    let isOnDesk: Bool
    /// Retained initializer inputs for the shared layout's per-thread state.
    let shownBesideThreadID: AgentThreadID?
    var onOpenThread: ((AgentThreadID) -> Void)?
    var onOpenCandidate: ((AgentSourceCandidateID) -> Void)?
    private let answerFolds: Binding<AgentRowAnswerFolds>?
    @State private var visibleRows = AgentThreadListSection.Visibility()

    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.agentCenterRevealSidebar) private var revealSidebar

    init(
        model: AgentCenterV2PresentationModel,
        isCompact: Bool,
        isOnDesk: Bool = false,
        answerFolds: Binding<AgentRowAnswerFolds>? = nil,
        shownBesideThreadID: AgentThreadID? = nil,
        onOpenThread: ((AgentThreadID) -> Void)? = nil,
        onOpenCandidate: ((AgentSourceCandidateID) -> Void)? = nil
    ) {
        self.model = model
        self.isCompact = isCompact
        self.isOnDesk = isOnDesk
        self.answerFolds = answerFolds
        self.shownBesideThreadID = shownBesideThreadID
        self.onOpenThread = onOpenThread
        self.onOpenCandidate = onOpenCandidate
    }

    @State private var searchPresented = false
    @FocusState private var searchFocused: Bool
    @State private var splitSearch = AgentSplitSearchBar.Mount()
    @State private var visibleSearchResults = Set<AgentSearchResult.ListID>()
    @State private var showingStatusHelp = false

    private var usesIPadStrip: Bool { !isCompact && !isOnDesk && ChromeStrip.isIPad }

    var body: some View {
        Group {
            if !isCompact && !isOnDesk && !usesIPadStrip {
                NavigationStack { listPage }
            } else {
                listPage
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { reportTitleWidth(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in reportTitleWidth(width) }
            }
        }
        .onChange(of: model.searchFocusRequest) { _, _ in
            if !usesIPadStrip && !isOnDesk { searchPresented = true; searchFocused = true }
        }
        .onChange(of: model.searchQuery) { _, query in model.onAction?(.search(query)) }
        .onChange(of: searchFocused) { _, focused in updateSearchFocus(focused) }
        .overlay(alignment: .topLeading) {
            #if DEBUG
            AgentCenterV2HarnessAccessibilityMarker(identifier: "agent-center-v2-thread-list")
            #endif
        }
        .stackBoundary()
    }

    @ViewBuilder
    private var listPage: some View {
        if isOnDesk {
            VStack(spacing: 0) {
                HStack {
                    Text("Agents").font(.largeTitle.bold())
                    Spacer()
                    Button { model.requestSearchFocus() } label: { AgentHeaderGlyph(symbol: "magnifyingglass") }
                        .accessibilityLabel("Search Agent Threads")
                        .accessibilityIdentifier("agent-center-v2-desk-search")
                    listActions
                }
                .padding(.horizontal, 16)
                threadList
            }
        } else if !usesIPadStrip {
            threadList
                .searchable(text: $model.searchQuery, isPresented: $searchPresented,
                            placement: .navigationBarDrawer(displayMode: .always), prompt: "Search all transcripts")
                .searchFocused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .background(AgentSystemSearchIdentity().allowsHitTesting(false))
                .navigationTitle("Agents")
                .navigationBarTitleDisplayMode(isCompact ? .large : .inline)
                .toolbar {
                    if let revealSidebar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { revealSidebar() } label: {
                                AgentHeaderGlyph(symbol: "sidebar.left")
                            }
                            .accessibilityLabel("Show Sidebar")
                            .accessibilityIdentifier("agent-center-show-sidebar")
                        }
                    }
                    if #available(iOS 26, *) {
                        ToolbarItemGroup(placement: .topBarTrailing) { listActions }
                            .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItemGroup(placement: .topBarTrailing) { listActions }
                    }
                }
                .stackBoundary()
        } else {
            VStack(spacing: 0) {
                stripHeader
                AgentSplitSearchBar(text: $model.searchQuery, focusRequest: model.searchFocusRequest, mount: splitSearch,
                                    onFocusChanged: updateSearchFocus, onDown: openFirstVisibleSearchResult)
                    .frame(height: 60)
                threadList
            }
            .background(T.opaquePanelBg)
            .stackBoundary()
        }
    }

    private func updateSearchFocus(_ focused: Bool) {
        if focused { model.keyboardFocus = .search }
        else if model.keyboardFocus == .search { model.keyboardFocus = .none }
    }

    private func takeListFocus() -> Bool {
        guard !usesIPadStrip || splitSearch.resignForSelection() else { return false }
        model.keyboardFocus = .list
        return true
    }

    private func openSearchResult(_ result: AgentSearchResult) {
        if usesIPadStrip {
            guard splitSearch.resignForSelection() else { return }
            // The root's list shortcuts walk threads; keep them out of the
            // transcript results while the query is still shown.
            model.keyboardFocus = .none
        }
        model.openSearchResult(result)
        onOpenThread?(result.threadID)
    }

    private func openFirstVisibleSearchResult() {
        guard !model.searchQuery.isEmpty,
              let result = model.searchSnapshot.results.first(where: { visibleSearchResults.contains($0.listID) }) else { return }
        openSearchResult(result)
    }

    private func searchResultVisibilityChanged(_ result: AgentSearchResult, _ visible: Bool) {
        if visible { visibleSearchResults.insert(result.listID) }
        else { visibleSearchResults.remove(result.listID) }
    }

    private var stripHeader: some View {
        // Own the row so UIKit leaves each Menu at its label size and keeps
        // the three actions visible when the sidebar button joins the strip.
        HStack(alignment: .chromeStripLine, spacing: 0) {
            ChromeStrip.Centerline()
            if let revealSidebar {
                Button { revealSidebar() } label: { AgentHeaderGlyph(symbol: "sidebar.left") }
                    .buttonStyle(.plain)
                    .modifier(AgentThreadChromeSurface(shape: Circle()))
                    .accessibilityLabel("Show Sidebar")
                    .accessibilityIdentifier("agent-center-show-sidebar")
                    .padding(.trailing, 8)
            }
            Text("Agents")
                .foregroundStyle(T.fg)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("agent-center-v2-list-title")
                .chromeStripTitle()
            Spacer(minLength: 8)
            listActions
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("agent-center-v2-list-actions")
        }
        .padding(.horizontal, 10)
    }

    private var threadList: some View {
        List {
            if !model.searchQuery.isEmpty {
                Section {
                    AgentThreadSearchResults(model: model, isCompact: isCompact,
                                             onVisibilityChanged: usesIPadStrip ? searchResultVisibilityChanged : nil,
                                             onOpen: openSearchResult)
                } header: { sectionHeader(Text("Transcript Matches")) }
            }
            if !model.listSnapshot.candidates.isEmpty {
                Section {
                    ForEach(model.listSnapshot.candidates) { candidate in
                        candidateRow(candidate).preventHiddenStatusBarScrollToTop()
                    }
                } header: { sectionHeader(Text("Live Terminals")) }
            }
            ForEach(groupedRows) { section in
                Section {
                    ForEach(section.keyedRows) { row in
                        threadRow(row.summary)
                            .onAppear { setRowVisible(row.id, true) }
                            .onDisappear { setRowVisible(row.id, false) }
                            // iPad: a tap in the hidden status-bar band (toolbar, search)
                            // must not scroll the list away from the user's place.
                            .preventHiddenStatusBarScrollToTop()
                    }
                } header: { sectionHeader(section.displayTitle, urgent: section.isUrgent) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Context menus sit on an opaque native list, with no backdrop to suppress.
        .background(T.opaquePanelBg)
        .overlay {
            if model.listSnapshot.threads.isEmpty && model.listSnapshot.candidates.isEmpty && model.searchQuery.isEmpty && !isOnDesk {
                ContentUnavailableView {
                    Label("No Threads", systemImage: "sparkles")
                } description: { Text("Connected hosts with agent transcripts appear here.") }
            }
        }
        .popover(isPresented: $showingStatusHelp) {
            AgentStatusLegendView()
                .frame(idealWidth: 360, idealHeight: 620)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.large])
        }
        .stackBoundary()
    }

    private var listActions: some View {
        HStack(spacing: 0) {
            Menu {
                Button("Attention") { setGrouping(.attention) }
                Button("Host") { setGrouping(.host) }
            } label: { AgentHeaderGlyph(symbol: "line.3.horizontal.decrease") }
                .accessibilityLabel("Group Threads")
                .accessibilityIdentifier("agent-center-v2-group-threads")
            Button { model.openLaunch(.spawn) } label: { AgentHeaderGlyph(symbol: "square.and.pencil") }
                .accessibilityIdentifier(isOnDesk ? "agent-center-v2-desk-new" : isCompact ? "agent-center-v2-new-fab" : "agent-center-v2-new")
                .accessibilityLabel("New Agent")
            Menu {
                Button("Agent Status Colours", systemImage: "questionmark.circle") { showingStatusHelp = true }
                    .accessibilityIdentifier("agent-status-help")
            } label: { AgentHeaderGlyph(symbol: "ellipsis") }
                .accessibilityLabel("More")
                .accessibilityIdentifier("agent-center-v2-list-more")
        }
        .buttonStyle(.plain)
        .frame(height: ChromeStrip.buttonSize)
        .modifier(AgentThreadChromeSurface(shape: Capsule()))
    }

    /// The list's pre-redesign density: rows draw their own vertical padding
    /// inside their tap target, and the list adds none around them.
    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: isCompact ? 16 : 20, bottom: 0, trailing: isCompact ? 16 : 20)
    }

    /// A small section label, as before the redesign, over the native list.
    private func sectionHeader(_ title: Text, urgent: Bool = false) -> some View {
        title
            .tesseraSansScaled(size: 10, weight: .semibold)
            .foregroundStyle(urgent ? T.amber : T.fgDim)
            .listRowInsets(EdgeInsets(top: 12, leading: rowInsets.leading, bottom: 5, trailing: rowInsets.trailing))
    }

    private func setRowVisible(_ key: AgentThreadListSection.Row.Key, _ visible: Bool) {
        if let changed = visibleRows.set(key, visible: visible) {
            model.onAction?(.cardVisibility(key.thread, changed))
        }
    }

    private static let rowChromeWidth: CGFloat = 47
    private static let titleGlyphWidth: CGFloat = 7.5
    private func reportTitleWidth(_ width: CGFloat) {
        let available = width - Self.rowChromeWidth
        guard available > 0 else { return }
        model.reportTitleCharacterBudget(Int(available / Self.titleGlyphWidth))
    }

    private func setGrouping(_ grouping: AgentListGrouping) {
        model.grouping = grouping
        model.onAction?(.setGrouping(grouping))
    }

    private func threadRow(_ summary: AgentThreadSummary) -> some View {
        let waitingPrompt = AgentCenterV2PresentationModel.rendersInlinePromptOptions(for: summary) ? prompt(for: summary.id) : nil
        let status = rowStatus(summary, prompt: waitingPrompt)
        let accessibilityStatus = AgentThreadDot.accessibilityStatus(status: summary.status, attention: summary.attention)
        return Button {
            guard takeListFocus() else { return }
            model.select(summary.id)
            onOpenThread?(summary.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    statusDot(for: summary)
                    Text(summary.title)
                        .tesseraSansScaled(size: 12.5, weight: .medium)
                        .foregroundStyle(T.fg)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    Spacer(minLength: 4)
                    age(summary.lastActivity)
                }
                Text(identity(for: summary))
                    .tesseraSansScaled(size: 10)
                    .foregroundStyle(T.fgMuted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                Text(status)
                    .tesseraSansScaled(size: 10)
                    .foregroundStyle(summary.attention == .needsYou ? T.amber : T.fgDim)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(rowInsets)
        .listRowBackground(model.selectedThreadID == summary.id ? T.inputBg : T.opaquePanelBg)
        .accessibilityIdentifier("agent-center-v2-thread-\(summary.id.providerSessionID)")
        .accessibilityLabel([summary.title, identity(for: summary), status == accessibilityStatus ? nil : status]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(accessibilityStatus)
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if let waitingPrompt { rowAnswers(waitingPrompt, threadID: summary.id) }
        }
        .contextMenu {
            if let waitingPrompt { rowAnswers(waitingPrompt, threadID: summary.id) }
            Button("Open Terminal", systemImage: "terminal") { model.onAction?(.openTerminal(summary.id)) }
        }
        .stackBoundary()
    }

    private func rowStatus(_ summary: AgentThreadSummary, prompt: AgentActionPrompt?) -> String {
        if let prompt {
            if prompt.kind == nil || prompt.kind == .permission {
                let command = AgentActivitySummary.permissionCommand(prompt)
                return String(localized: "Waiting for permission: \(command)")
            }
            return prompt.question ?? prompt.title
        }
        let status = AgentThreadTitleStatus.resolve(program: nil, enabled: false, status: summary.status, attention: summary.attention).text
        let preview = summary.preview.flatMap { text -> String? in
            guard !text.isEmpty else { return nil }
            return AgentReviewPointer.kind(of: text) == nil ? text : AgentReviewPointerChip.title
        }
        let queued = summary.queuedMessageCount > 0 ? String(localized: "\(summary.queuedMessageCount) queued") : nil
        return [preview ?? status, queued].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private func rowAnswers(_ prompt: AgentActionPrompt, threadID: AgentThreadID) -> some View {
        let canAnswer = model.threadSnapshots[threadID]?.summary.availability.actions == true
            && model.threadSnapshots[threadID]?.binding?.capabilities.contains(.promptAnswer) == true
        if canAnswer {
            ForEach(AgentAnswerDeckPolicy.oneTapOptions(prompt)) { option in
                Button(AgentActivitySummary.optionLabel(option, prompt: prompt)) {
                    model.keyboardFocus = .action
                    model.onAction?(.answer(threadID: threadID, token: prompt.token, goal: .option(option.id)))
                }
                .disabled(model.answeringPromptThreads.contains(threadID))
                .accessibilityLabel("Answer \(option.label)")
                .accessibilityIdentifier("agent-center-v2-row-answer-\(threadID.providerSessionID)-\(option.id)")
            }
            if let control = AgentAnswerDeckPolicy.openControl(prompt) {
                Button("Answer") { model.onAction?(.answer(threadID: threadID, token: prompt.token, goal: .control(control.kind))) }
                    .accessibilityIdentifier("agent-center-v2-answer-control-open")
                    .disabled(model.answeringPromptThreads.contains(threadID))
            }
            if AgentAnswerDeckPolicy.overflows(prompt) {
                Button("More") { model.showPromptOverflow(threadID: threadID, prompt: prompt) }
                    .disabled(model.answeringPromptThreads.contains(threadID))
            }
        } else {
            Button("Open Terminal to Answer", systemImage: "terminal") { model.onAction?(.openTerminal(threadID)) }
        }
    }

    private func candidateRow(_ candidate: AgentTerminalCandidate) -> some View {
        let selected = model.selectedCandidateID == candidate.id
        return Button {
            guard takeListFocus() else { return }
            model.selectCandidate(candidate.id)
            onOpenCandidate?(candidate.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    AgentThreadStatusDot(color: AgentThreadDot.color(AgentThreadDot.tone(
                        status: candidate.fallback.status.rawValue, attention: "none"), T),
                        status: candidate.fallback.status.rawValue)
                    Text(candidate.title)
                        .tesseraSansScaled(size: 12.5, weight: .medium)
                        .foregroundStyle(T.fg)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    Spacer()
                    Text("Live")
                        .tesseraSansScaled(size: 9)
                        .foregroundStyle(T.fgDim)
                }
                Text("\(candidate.providerName) · \(candidate.hostDisplayLabel)")
                    .tesseraSansScaled(size: 10)
                    .foregroundStyle(T.fgMuted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .padding(.leading, 14)
                Text(candidate.fallback.status == .waitingForInput
                     ? "Needs you · transcript identity unavailable"
                     : "Status unavailable · transcript identity unavailable")
                    .tesseraSansScaled(size: 9)
                    .foregroundStyle(candidate.fallback.status == .waitingForInput ? T.amber : T.fgFaint)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .padding(.leading, 14)
            }
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(rowInsets)
        .listRowBackground(selected ? T.inputBg : T.opaquePanelBg)
        .accessibilityIdentifier("agent-center-v2-candidate-\(candidate.id.sourceIdentity)")
    }

    private func prompt(for id: AgentThreadID) -> AgentActionPrompt? {
        model.threadSnapshots[id].flatMap { AgentAnswerDeckPolicy.latestPrompt(in: $0.messages) }
    }

    private func identity(for summary: AgentThreadSummary) -> String {
        var values = [AgentActivitySummary.providerName(summary.id.providerID, fallback: summary.providerName)]
        if let project = summary.projectBasename { values.append(project) }
        if let branch = summary.branch { values.append(branch) }
        if summary.isFork { values.append("fork") }
        return values.joined(separator: " · ")
    }

    private func statusDot(for summary: AgentThreadSummary) -> some View {
        AgentThreadStatusDot(color: statusColor(summary), status: summary.status.rawValue)
    }

    private func statusColor(_ summary: AgentThreadSummary) -> Color {
        AgentThreadDot.color(AgentThreadDot.tone(status: summary.status.rawValue,
            attention: summary.attention.rawValue), T)
    }

    @ViewBuilder
    private func age(_ date: Date?) -> some View {
        if let date {
            RelativeAgeText(date: date)
                .tesseraSansScaled(size: 9)
                .monospacedDigit()
                .foregroundStyle(T.fgDim)
        }
    }

    private var groupedRows: [AgentThreadListSection] {
        AgentThreadListSection.sections(for: model.listSnapshot.threads, grouping: model.grouping)
    }
}

/// Transcript matches for the list's query: in the list, and over the
/// laptop viewer while the query rides the hinge.
private extension AgentSearchResult {
    /// `AgentSearchSnapshot.merging` keeps one result per record of a thread.
    struct ListID: Hashable { let threadID: AgentThreadID; let recordID: String }
    var listID: ListID { ListID(threadID: threadID, recordID: recordID) }
}

struct AgentThreadSearchResults: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let isCompact: Bool
    var onVisibilityChanged: ((AgentSearchResult, Bool) -> Void)? = nil
    let onOpen: (AgentSearchResult) -> Void
    @Environment(\.designTokens) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Rows show as sources find them; the spinner stays below them
            // until the search ends.
            if !model.searchSnapshot.results.isEmpty {
                // Rows keep their identity as replies land around them.
                ForEach(model.searchSnapshot.results, id: \.listID) { result in
                    if let onVisibilityChanged {
                        resultButton(result)
                            .onScrollVisibilityChange(threshold: 0.01) { onVisibilityChanged(result, $0) }
                            .onDisappear { onVisibilityChanged(result, false) }
                    } else {
                        resultButton(result)
                    }
                }
            }
            if model.isSearching {
                ProgressView().padding(.horizontal, 16).padding(.vertical, 10)
                    .accessibilityIdentifier("agent-center-v2-search-progress")
            } else if model.searchSnapshot.results.isEmpty {
                Text("No transcript matches on connected sources")
                    .tesseraSansScaled(size: 11)
                    .foregroundStyle(T.fgDim)
                    .padding(.horizontal, 16).padding(.vertical, 10)
            }
            // Hosts that were unreachable or stopped early, including ones
            // whose results above are only partial.
            if !model.isSearching, !model.searchSnapshot.unavailableHostIDs.isEmpty {
                Text("\(model.searchSnapshot.unavailableHostIDs.count) connected sources could not be fully searched")
                    .tesseraSansScaled(size: 10).monospacedDigit()
                    .foregroundStyle(T.fgDim)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
    }

    private func resultButton(_ result: AgentSearchResult) -> some View {
        Button { onOpen(result) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    if let summary = model.threadSnapshots[result.threadID]?.summary
                        ?? model.listSnapshot.threads.first(where: { $0.id == result.threadID }) {
                        AgentThreadStatusDot(color: AgentThreadDot.color(AgentThreadDot.tone(
                            status: summary.status.rawValue, attention: summary.attention.rawValue), T),
                            status: summary.status.rawValue)
                    }
                    Text(model.threadSnapshots[result.threadID]?.summary.title ?? "Agent Thread")
                        .tesseraSansScaled(size: 10.5, weight: .medium)
                }
                Text(result.excerpt)
                    .tesseraSansScaled(size: 10.5)
                    .foregroundStyle(T.fgMuted)
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, minHeight: isCompact ? 44 : 36, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 6)
        }
        .accessibilityIdentifier("agent-center-v2-search-result-\(result.threadID.providerID.rawValue)-\(result.recordID)")
        .buttonStyle(.plain)
    }
}

/// One list section. Its identity is its category (or host), never its
/// position, and its rows are keyed by section as well as thread. A pinned
/// lazy stack that saw a thread's id move from one section to another kept
/// drawing the row it first built there: stale content that took no taps.
struct AgentThreadListSection: Identifiable {
    struct Row: Identifiable {
        struct Key: Hashable {
            let section: String
            let thread: AgentThreadID
        }

        let id: Key
        let summary: AgentThreadSummary
    }

    let title: String
    let localizedTitle: LocalizedStringResource?
    let rows: [AgentThreadSummary]
    let isUrgent: Bool
    var id: String { title }

    var displayTitle: Text {
        if let localizedTitle { return Text(localizedTitle) }
        return Text(verbatim: title)
    }

    var keyedRows: [Row] {
        rows.map { Row(id: .init(section: id, thread: $0.id), summary: $0) }
    }

    /// A section move shows a thread under its new key before or after it
    /// hides the old one, in no fixed order. A card is visible while any of
    /// its keys is.
    struct Visibility {
        private(set) var keys = Set<Row.Key>()

        /// The thread's new visibility when this key changes it, else nil.
        mutating func set(_ key: Row.Key, visible: Bool) -> Bool? {
            let wasVisible = keys.contains { $0.thread == key.thread }
            if visible { keys.insert(key) } else { keys.remove(key) }
            let isVisible = keys.contains { $0.thread == key.thread }
            return isVisible == wasVisible ? nil : isVisible
        }
    }

    /// Attention grouping puts each thread in exactly one section, the first
    /// that applies: needs you, working, finished, recent.
    static func sections(for rows: [AgentThreadSummary], grouping: AgentListGrouping) -> [AgentThreadListSection] {
        switch grouping {
        case .attention:
            let needsYou = rows.filter { $0.attention == .needsYou }
            let working = rows.filter { $0.attention != .needsYou && $0.status == .working }
            let finished = rows.filter { $0.attention == .unreadCompletion && $0.status != .working }
            let recent = rows.filter { $0.attention == .none && $0.status != .working }
            return [
                AgentThreadListSection(title: "needs you", localizedTitle: LocalizedStringResource("Needs You"), rows: needsYou, isUrgent: true),
                AgentThreadListSection(title: "working", localizedTitle: LocalizedStringResource("Working"), rows: working, isUrgent: false),
                AgentThreadListSection(title: "finished", localizedTitle: LocalizedStringResource("Finished"), rows: finished, isUrgent: false),
                AgentThreadListSection(title: "recent", localizedTitle: LocalizedStringResource("Recent"), rows: recent, isUrgent: false),
            ].filter { !$0.rows.isEmpty }
        case .host:
            return Dictionary(grouping: rows, by: \.hostDisplayLabel)
                .sorted { $0.key < $1.key }
                .map { AgentThreadListSection(title: $0.key, localizedTitle: nil, rows: $0.value, isUrgent: false) }
        }
    }
}

/// SwiftUI exposes no searchable-field identifier parameter. Name the native
/// field without replacing its system behavior or owning its focus delegate.
private struct AgentSystemSearchIdentity: UIViewRepresentable {
    func makeUIView(context: Context) -> SearchIdentityView { SearchIdentityView() }
    func updateUIView(_ view: SearchIdentityView, context: Context) { view.identifySearch() }

    final class SearchIdentityView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            identifySearch()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            identifySearch()
        }
        func identifySearch() {
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window else { return }
                self?.identify(in: window)
            }
        }
        private func identify(in view: UIView) {
            if let search = view as? UISearchBar,
               search.placeholder == String(localized: "Search all transcripts") {
                search.searchTextField.accessibilityIdentifier = "agent-center-v2-search"
            }
            for child in view.subviews { identify(in: child) }
        }
    }
}

/// Keep the native search field below the split strip, with its clear button,
/// Cancel, and the same query and keyboard shortcut as the compact drawer.
private struct AgentSplitSearchBar: UIViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let mount: Mount
    let onFocusChanged: (Bool) -> Void
    let onDown: () -> Void

    @MainActor
    final class Mount {
        weak var coordinator: Coordinator?

        func resignForSelection() -> Bool { coordinator?.resignForSelection() ?? true }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIStackView {
        let bar = SearchBar()
        bar.searchBarStyle = .minimal
        bar.backgroundImage = UIImage()
        bar.backgroundColor = .clear
        bar.placeholder = String(localized: "Search all transcripts")
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.searchTextField.clearButtonMode = .always
        bar.searchTextField.accessibilityLabel = bar.placeholder
        bar.searchTextField.accessibilityIdentifier = "agent-center-v2-search"
        let coordinator = context.coordinator
        bar.delegate = coordinator
        bar.onWindowChange = { [weak coordinator] in coordinator?.scheduleFocusRequest() }
        bar.onCancelKey = { [weak coordinator] in coordinator?.cancelSearch($0) }
        bar.onDownKey = { [weak coordinator] in coordinator?.openVisibleResult($0) }

        // A standalone iPad search bar can leave out its native Cancel even
        // with the field focused. Keep the dismiss action beside the field.
        let cancel = UIButton(type: .system)
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "Cancel")
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 10)
        cancel.configuration = configuration
        cancel.accessibilityIdentifier = "agent-center-v2-search-cancel"
        cancel.isHidden = true
        cancel.setContentHuggingPriority(.required, for: .horizontal)
        cancel.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancel.addAction(UIAction { [weak bar, weak coordinator] _ in
            if let bar { coordinator?.cancelSearch(bar) }
        }, for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: [bar, cancel])
        row.alignment = .center
        cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let minimumWidth = cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minimumWidth.priority = .defaultHigh
        minimumWidth.isActive = true
        coordinator.bar = bar
        coordinator.cancelButton = cancel
        mount.coordinator = coordinator
        return row
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIStackView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ row: UIStackView, context: Context) {
        let coordinator = context.coordinator
        guard mount.coordinator === coordinator, let bar = coordinator.bar else { return }
        coordinator.parent = self
        coordinator.applyModelText(to: bar)
        coordinator.receiveFocusRequest(focusRequest)
    }

    static func dismantleUIView(_ row: UIStackView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    final class SearchBar: UISearchBar {
        var onWindowChange: (() -> Void)?
        var onCancelKey: ((UISearchBar) -> Void)?
        var onDownKey: ((UISearchBar) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?()
        }

        private var handlesSearchKeys: Bool { searchTextField.isFirstResponder && searchTextField.markedTextRange == nil }

        override var keyCommands: [UIKeyCommand]? {
            guard handlesSearchKeys else { return super.keyCommands }
            let cancel = UIKeyCommand(input: BindingKey.escape.keyCommandInput, modifierFlags: [], action: #selector(cancelSearch))
            let down = UIKeyCommand(input: BindingKey.down.keyCommandInput, modifierFlags: [], action: #selector(openResult))
            for command in [cancel, down] { command.wantsPriorityOverSystemBehavior = true }
            return [cancel, down] + (super.keyCommands ?? [])
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(cancelSearch) || action == #selector(openResult) { return handlesSearchKeys }
            return super.canPerformAction(action, withSender: sender)
        }

        @objc private func cancelSearch() {
            if handlesSearchKeys { onCancelKey?(self) }
        }

        @objc private func openResult() {
            if handlesSearchKeys { onDownKey?(self) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: AgentSplitSearchBar
        weak var bar: SearchBar?
        weak var cancelButton: UIButton?
        private var lastFocusRequest: Int
        private var wantsFocus = false
        private var focusScheduled = false
        private var reportedFocus = false
        private var synchronizedText: String?
        private var modelEditPending = false
        private var textTask: Task<Void, Never>?

        init(_ parent: AgentSplitSearchBar) {
            self.parent = parent
            lastFocusRequest = parent.focusRequest
        }

        private func owns(_ searchBar: UISearchBar) -> Bool {
            bar === searchBar && parent.mount.coordinator === self && searchBar.window != nil
        }

        func receiveFocusRequest(_ request: Int) {
            guard lastFocusRequest != request else { return }
            lastFocusRequest = request
            wantsFocus = true
            scheduleFocusRequest()
        }

        func scheduleFocusRequest() {
            guard wantsFocus, !focusScheduled else { return }
            focusScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.focusScheduled = false
                guard self.wantsFocus, let bar = self.bar, self.owns(bar) else { return }
                self.wantsFocus = !bar.searchTextField.becomeFirstResponder()
            }
        }

        func resignForSelection() -> Bool {
            wantsFocus = false
            guard let bar, owns(bar), bar.searchTextField.isFirstResponder else { return true }
            return bar.searchTextField.resignFirstResponder()
        }

        func openVisibleResult(_ searchBar: UISearchBar) {
            guard owns(searchBar), !modelEditPending, (searchBar.text ?? "") == parent.text else { return }
            parent.onDown()
        }

        func applyModelText(to searchBar: UISearchBar) {
            let modelText = parent.text
            guard modelEditPending || synchronizedText != modelText else { return }
            guard searchBar.searchTextField.markedTextRange == nil else {
                modelEditPending = true
                scheduleTextReconciliation(searchBar)
                return
            }
            modelEditPending = false
            synchronizedText = modelText
            if searchBar.text != modelText { searchBar.text = modelText }
        }

        /// An IME can commit without changing the displayed text. Wait only
        /// during active composition so a commit still reaches the binding.
        private func scheduleTextReconciliation(_ searchBar: UISearchBar) {
            guard owns(searchBar), textTask == nil else { return }
            textTask = Task { @MainActor [weak self, weak searchBar] in
                if let searchBar {
                    while self?.owns(searchBar) == true, searchBar.searchTextField.isFirstResponder,
                          searchBar.searchTextField.markedTextRange != nil {
                        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    }
                }
                guard !Task.isCancelled, let self else { return }
                self.textTask = nil
                guard let searchBar, self.owns(searchBar), searchBar.searchTextField.markedTextRange == nil else { return }
                self.reconcileCommittedText(searchBar)
            }
        }

        private func reconcileCommittedText(_ searchBar: UISearchBar) {
            // A model edit during composition (such as a clear) supersedes
            // the composition, even when the end-editing callback is queued.
            if modelEditPending || synchronizedText != parent.text {
                applyModelText(to: searchBar)
                return
            }
            let text = searchBar.text ?? ""
            guard synchronizedText != text else { return }
            synchronizedText = text
            parent.text = text
        }

        private func scheduleFocusReport(_ searchBar: UISearchBar) {
            DispatchQueue.main.async { [weak self, weak searchBar] in
                guard let self, let searchBar, self.owns(searchBar) else { return }
                let focused = searchBar.searchTextField.isFirstResponder
                guard self.reportedFocus != focused else { return }
                self.reportedFocus = focused
                self.cancelButton?.isHidden = !focused
                self.parent.onFocusChanged(focused)
            }
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            scheduleTextReconciliation(searchBar)
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            scheduleFocusReport(searchBar)
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            scheduleTextReconciliation(searchBar)
            scheduleFocusReport(searchBar)
        }

        func cancelSearch(_ searchBar: UISearchBar) {
            DispatchQueue.main.async { [weak self, weak searchBar] in
                guard let self, let searchBar, self.owns(searchBar) else { return }
                self.textTask?.cancel()
                self.textTask = nil
                self.modelEditPending = false
                self.synchronizedText = ""
                searchBar.text = ""
                if !self.parent.text.isEmpty { self.parent.text = "" }
                _ = self.resignForSelection()
            }
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            DispatchQueue.main.async { [weak self, weak searchBar] in
                guard let self, let searchBar, self.owns(searchBar) else { return }
                _ = self.resignForSelection()
            }
        }

        func invalidate() {
            wantsFocus = false
            textTask?.cancel()
            textTask = nil
            bar?.delegate = nil
            bar?.onWindowChange = nil
            bar?.onCancelKey = nil
            bar?.onDownKey = nil
            bar = nil
            cancelButton = nil

            let mount = parent.mount
            guard mount.coordinator === self else { return }
            mount.coordinator = nil
            if reportedFocus {
                let onFocusChanged = parent.onFocusChanged
                DispatchQueue.main.async {
                    if mount.coordinator == nil { onFocusChanged(false) }
                }
            }
        }
    }
}
