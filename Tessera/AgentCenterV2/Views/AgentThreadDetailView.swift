import SwiftUI
import UIKit
import TesseraCore
import TesseraArtifactsCore

struct AgentThreadDetailView: View {
    @Environment(\.openArtifact) private var openArtifact
    @Bindable var model: AgentCenterV2PresentationModel
    let isCompact: Bool
    /// The viewer above the fold on a laptop-folded Duo. It draws its own
    /// title row (there is no navigation bar) and leaves its composer to the
    /// laptop layout, which docks it on the hinge.
    var isLaptopViewer = false
    var composerVisible = true
    /// Laptop's composer is a sibling on the hinge. Extend drawing through
    /// that measured deck only; the reading viewport still ends above it.
    var transcriptBottomUnderlap: CGFloat = 0
    @State private var presentation = AgentThreadPresentationState()
    @State private var promptReading = AgentPromptBarReading()
    @State private var transcriptURLOpener = StableOpenURLAction()
    @State private var infoArtifactOpener = StableOpenArtifactAction()
    @State private var showingInfo = false
    @State private var showingIdentityNotice = false
    #if DEBUG
    @State private var readingProbeRow = "pending"
    #endif
    @State private var presentationThreadID: AgentThreadID?
    @State private var presentationOwner = UUID()
    @State private var scrollHoldOwner = UUID()
    @State private var positionedPresentation = false
    @State private var restoredAnchorID: String?
    @State private var restoredAnchorFraction: CGFloat?
    @State private var restoredAnchorGap: CGFloat?
    @State private var reconnectAnchor: AgentTranscriptReadingAnchor?
    @State private var displayRowsCache = AgentTranscriptDisplayRowsCache()
    @State private var pagingEnabled = true
    @Environment(AgentThreadPresentationStore.self) private var presentationStore: AgentThreadPresentationStore?
    @State private var nearHistoryEdge = false
    @State private var nearNewerEdge = false
    @State private var atNewest = true
    @State private var transcriptSize = CGSize.zero
    @State private var topChromeHeight: CGFloat = 0
    @State private var containerBottomInset: CGFloat = 0
    @Environment(\.sidebarUnderlayContainerBottom) private var sidebarUnderlayContainerBottom
    // Rendered rows extend before the reader reaches their edge.
    @State private var nearRenderedTop = false
    @State private var nearRenderedBottom = false
    // The same edges within the reach rows are built ahead at rest.
    @State private var aheadRenderedTop = false
    @State private var aheadRenderedBottom = false
    /// Counts arrivals at rest. A gesture's start writes nothing: SwiftUI
    /// state written at touch-down re-evaluates the transcript just as the
    /// reader starts moving. Whether it is still at rest is read from UIKit.
    @State private var restGeneration = 0
    // A rendered edge inside the viewport while more rows are retained.
    @State private var renderedTopVisible = false
    @State private var renderedBottomVisible = false
    // Rendered rows are shorter than the viewport: nothing can be scrolled
    // to ask for history, so older pages load without a pan.
    @State private var underfilled = false
    @State private var anchorKeeper = AgentTranscriptAnchorKeeper()
    @State private var followPulse = AgentFollowPulse()
    /// Counts changes the follow pass has to see, at most one per turn of the
    /// main queue (`AgentFollowPulse`).
    @State private var followGeneration = 0
    /// The row the reader is on when the scroll position names another (a
    /// landing, a move without a pan); it reports its frame for the save.
    @State private var readingFrameRowID: String?
    @State private var blockDisclosures = AgentBlockDisclosures()
    @State private var promptCard: AgentPromptCardFrame?
    /// The prompt whose landing was decided; each lands at most once.
    @State private var decidedPromptToken: AgentActionToken?
    /// Landings asked again after one waited under a finger.
    @State private var promptLandingAttempt = 0
    /// The search match just landed on, marked for a moment.
    @State private var searchHighlightRowID: String?
    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.duoRailMode) private var duoRailMode
    @Environment(\.duoOpenSwitcher) private var openSwitcher
    @Environment(\.duoWorkspace) private var duoWorkspace
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var chromeMaterial: ChromeMaterial { reduceTransparency ? .solid : (appearance?.chromeMaterial ?? .highestSupported).resolved }
    private var floatsOverTranscript: Bool { chromeMaterial != .solid }

    /// Eager layout cost is proportional to rendered content, not retained
    /// history. The shared window may retain thousands of records; revealing
    /// retained rows needs no network round trip. Budgets are estimated
    /// layout cost (see `layoutCost`): a reveal chunk is one or two rich
    /// Markdown rows or a dozen collapsed tool runs, so each stays within a
    /// frame instead of one long hitch.
    ///
    /// The budget sets the range a thread opens or parks at: about two iPad
    /// screens. Every rendered row costs each scroll frame (hit testing,
    /// graph updates), and a replay of a long Claude transcript scrolled at
    /// 46 fps with this budget against 16 fps with 32k, with no more arrivals
    /// at a rendered edge (`renderedEdgeWall`); the history-scroll probes
    /// check that flings keep travelling. Reveals and releases keep a reader who
    /// scrolls on within the bands below (`nearRenderedTop`/`Bottom`).
    static let renderedCostBudget = debugRowSetting("TESSERA_AGENT_RENDERED_COST") ?? 8_000
    static let renderedCostChunk = debugRowSetting("TESSERA_AGENT_RENDERED_CHUNK_COST") ?? 2_000
    /// A reader at rest has rows built this many viewports ahead in their
    /// last direction, a chunk at a time. Building a rich row takes several
    /// frames of SwiftUI graph work that no layout change avoids; built while
    /// nothing moves, a fling crosses rows that exist instead of stalling to
    /// build them mid-flight, where deceleration then catches up in a jump.
    /// A DEBUG override of 3 or less builds rows only within the bands.
    static let idleRevealViewports = CGFloat(debugRowSetting("TESSERA_AGENT_IDLE_REVEAL_VIEWPORTS") ?? 6)
    /// Older pages a short transcript may ask for before it fills.
    static let fillPageLimit = 8

    private static func debugRowSetting(_ name: String) -> Int? {
        #if DEBUG
        return ProcessInfo.processInfo.environment[name].flatMap(Int.init).map { max(1, $0) }
        #else
        return nil
        #endif
    }

    var body: some View {
        GeometryReader { pane in
            Group {
                if let thread = model.selectedThreadForDetail {
                    if isLaptopViewer {
                        conversation(thread, navigationTopInset: pane.safeAreaInsets.top)
                    } else {
                        VStack(spacing: 0) {
                            conversation(thread, navigationTopInset: pane.safeAreaInsets.top)
                            AgentThreadComposerSlot(model: model, thread: thread, isCompact: isCompact)
                                .zIndex(1)
                        }
                    }
                } else if let candidate = model.selectedCandidate {
                    if isLaptopViewer {
                        // Laptop pose has no tab bar: every viewer state keeps
                        // the title's ⌄, the only touch route to another section.
                        VStack(spacing: 0) {
                            laptopSectionTitleRow
                            candidateDetail(candidate)
                        }
                    } else {
                        candidateDetail(candidate)
                    }
                } else if isLaptopViewer, model.listSnapshot.threads.isEmpty, model.listSnapshot.candidates.isEmpty {
                    laptopEmptyState
                } else if isLaptopViewer {
                    VStack(spacing: 0) {
                        laptopSectionTitleRow
                        ContentUnavailableView("Select a Thread", systemImage: "bubble.left.and.bubble.right")
                    }
                } else {
                    ContentUnavailableView("Select a Thread", systemImage: "bubble.left.and.bubble.right")
                }
            }
            .overlay(alignment: .topTrailing) {
                #if DEBUG
                AgentCenterV2HarnessAccessibilityMarker(identifier: "agent-center-v2-pane-insets",
                    value: "top=\(pane.safeAreaInsets.top);bottom=\(pane.safeAreaInsets.bottom);containerBottom=\(sidebarUnderlayContainerBottom ?? containerBottomInset)")
                #endif
            }
            .overlay(alignment: .top) {
                if chromeMaterial == .frosted, isCompact, !isLaptopViewer {
                    Color.clear
                        .frame(height: pane.safeAreaInsets.top)
                        .modifier(AgentThreadChromeSurface(shape: Rectangle()))
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("agent-center-v2-navigation-chrome")
                        .offset(y: -pane.safeAreaInsets.top)
                        .allowsHitTesting(false)
                }
            }
            // Only the scroll view stops clipping. Constrain its drawing to this
            // pane, including the compact navigation bar's safe area, so it cannot
            // paint over the adjacent list or the laptop's desk.
            .clipShape(AgentThreadPaneClip(topInset: floatsOverTranscript && isCompact && !isLaptopViewer ? pane.safeAreaInsets.top : 0,
                                          bottomInset: AgentThreadPaneClip.bottomUnderlap(
                                            floating: floatsOverTranscript, paneBottomInset: pane.safeAreaInsets.bottom,
                                            containerBottomInset: sidebarUnderlayContainerBottom ?? containerBottomInset,
                                            transcriptBottomUnderlap: transcriptBottomUnderlap)))
        }
        .background {
            // Read only the container safe area, even while the foreground pane
            // is shortened by the keyboard. No scroll preferences or frame state.
            GeometryReader { container in
                Color.clear
                    .onChange(of: container.safeAreaInsets.bottom, initial: true) { _, inset in
                        if containerBottomInset != inset { containerBottomInset = inset }
                    }
            }
            // Beside a glass sidebar the shell's own reading wins (see
            // SidebarUnderlayLayout.containerBottom).
            .ignoresSafeArea(.keyboard)
        }
        // Outside the drawing clip so every material paints the home-indicator band.
        .background(T.panelBg, ignoresSafeAreaEdges: .all)
        .stackBoundary()
        .onChange(of: model.selectedThreadForDetail?.summary.id, initial: true) { _, _ in
            model.releaseDetailScroll(owner: scrollHoldOwner)
            showingInfo = false
            showingIdentityNotice = false
            promptReading.release()
            promptReading.firstVisibleRecordID = nil
            restorePresentation()
        }
        .onAppear { restorePresentation() }
        .onChange(of: model.latestOpening) { _, opening in
            if let opening, opening == presentationThreadID { openAtLatest(opening) }
        }
        .onDisappear {
            model.releaseDetailScroll(owner: scrollHoldOwner)
            if let presentationThreadID {
                presentationStore?.unmountReader(for: presentationThreadID, owner: presentationOwner)
            }
            presentationThreadID = nil
        }
        .navigationTitle(duoRailMode || isLaptopViewer ? "" : isCompact ? model.selectedThreadForDetail?.summary.title ?? model.selectedCandidate?.title ?? "Agents" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(duoRailMode ? .hidden : .automatic, for: .navigationBar)
        .modifier(AgentThreadNavigationMaterial(material: chromeMaterial,
                                                isEnabled: isCompact && !isLaptopViewer,
                                                isRail: duoRailMode))
        .ignoresSafeArea(.container, edges: duoRailMode ? .top : [])
        .toolbar {
            if duoRailMode, openSwitcher != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button { openSwitcher?() } label: {
                        Image(systemName: "chevron.down").frame(width: 44, height: 44)
                            .background {
                                if floatsOverTranscript { Color.clear.modifier(AgentThreadChromeSurface(shape: Circle())) }
                            }
                    }
                        .accessibilityLabel("Switcher")
                        .accessibilityIdentifier("duo-agent-rail-switcher")
                }
            }
            if isCompact, !isLaptopViewer, let thread = model.selectedThreadForDetail {
                ToolbarItem(placement: .principal) {
                    AgentThreadStatusTitle(thread: thread, placement: .title)
                        .dynamicTypeSize(.large)
                        .accessibilityHidden(dynamicTypeSize.isAccessibilitySize)
                }
                if #available(iOS 26, *) {
                    ToolbarItemGroup(placement: .topBarTrailing) { threadActions(thread) }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItemGroup(placement: .topBarTrailing) { threadActions(thread) }
                }
            }
        }
        .onAppear {
            model.updatePromptKeyboardFocus()
        }
        .overlay(alignment: .topLeading) {
            #if DEBUG
            AgentCenterV2HarnessAccessibilityMarker(identifier: "agent-center-v2-thread-detail")
            #endif
        }
        .stackBoundary()
    }

    /// The thread draws its own header (title, status, actions) rather than
    /// the compact navigation bar's.
    private var drawsOwnHeader: Bool { !isCompact || isLaptopViewer || dynamicTypeSize.isAccessibilitySize }

    /// Liquid Glass's scroll edge under the compact navigation bar.
    private var topScrollEdge: AgentThreadTopEdge {
        !isLaptopViewer && !duoRailMode && chromeMaterial == .liquidGlass && !drawsOwnHeader ? .soft : .none
    }

    /// Under Liquid Glass the thread's own header (and read status) sits on
    /// the pane's background, fading into the transcript at its lower edge.
    /// The system scroll edge under a clear safe-area bar faded rows only near
    /// the top of the bar, and its hard style did not show reliably, so rows
    /// stayed legible behind the title and status on iPad (peer r10d).
    private var drawsOwnHeaderBacking: Bool {
        drawsOwnHeader && floatsOverTranscript && !isLaptopViewer && !duoRailMode && chromeMaterial == .liquidGlass
    }

    /// Under the compact navigation bar the system's soft edge covers only
    /// the bar's own height, so rows ran sharp between the title and the
    /// prompt bar or read status below it. With either showing, the header
    /// region takes the same backing as the regular header.
    private var drawsCompactChromeBacking: Bool { topScrollEdge == .soft && topChromeHeight > 0 }

    /// The thread's header, read status and transcript, above its composer.
    private func conversation(_ thread: AgentThreadSnapshot, navigationTopInset: CGFloat) -> some View {
        let topUnderlap = floatsOverTranscript && !isLaptopViewer && !duoRailMode
            ? topChromeHeight + (isCompact ? navigationTopInset : 0) : 0
        // The prompt bar extends its 32 pt labels by 6 pt on each edge for
        // touch. Reserve that top extension below the regular thread header.
        let promptClearance: CGFloat = isCompact || isLaptopViewer ? 0 : 6
        return VStack(spacing: 0) {
            VStack(spacing: promptClearance) {
                VStack(spacing: 0) {
                    if drawsOwnHeader { threadHeader(thread) }
                    readStatus(thread)
                }
                AgentPromptBar(model: model, thread: thread, reading: promptReading,
                               followingLatest: presentation.followingLatest, isCompact: isCompact,
                               drawsSurface: floatsOverTranscript && !drawsOwnHeaderBacking && topScrollEdge != .soft)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topChromeHeight = $0 }
            .background {
                if drawsOwnHeaderBacking || drawsCompactChromeBacking {
                    // The pane's own colour, opaque: light mode's `panelBg` is
                    // translucent and let rows show through.
                    T.opaquePanelBg
                        .overlay(alignment: .bottom) {
                            LinearGradient(colors: [T.opaquePanelBg, T.opaquePanelBg.opacity(0)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                                .offset(y: 14)
                        }
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .zIndex(1)
            if presentationThreadID == thread.summary.id {
                liveConversation(thread, topUnderlap: topUnderlap)
            } else {
                Color.clear
            }
            returnToLatestFooter(thread).zIndex(1)
        }
        // The prompt bar's list: once the thread has a route to read it by.
        .task(id: AgentPromptScanTrigger(thread: thread.summary.id, opened: thread.ingestionWindow != nil || !thread.messages.isEmpty)) {
            model.onAction?(.scanPrompts(thread.summary.id))
        }
        .stackBoundary()
    }

    @ViewBuilder
    private func readStatus(_ thread: AgentThreadSnapshot) -> some View {
        if let status = model.visibleReadStatus(for: thread) {
            HStack {
                Text(status.message)
                    .tesseraSansScaled(size: 11).foregroundStyle(T.fgDim)
                    .accessibilityIdentifier("agent-center-v2-read-status")
                Spacer(minLength: 4)
                if !status.isProgress {
                    Button("Retry") { model.onAction?(.returnToLatest(thread.summary.id)) }
                        .tesseraSansScaled(size: 11).foregroundStyle(T.fg)
                        .frame(minHeight: 44)
                        .disabled(model.loadingTranscriptThreads.contains(thread.summary.id))
                        .accessibilityIdentifier("agent-center-v2-read-retry")
                }
            }
            .padding(.horizontal, isCompact ? 16 : 22)
            .background {
                if floatsOverTranscript {
                    Color.clear.modifier(AgentThreadChromeSurface(shape: RoundedRectangle(cornerRadius: 12)))
                }
            }
            .stackBoundary()
        }
    }

    /// The laptop viewer's title row: there is no navigation bar above it.
    private func laptopTitleRow(_ thread: AgentThreadSnapshot) -> some View {
        HStack(spacing: 0) {
            AgentThreadStatusTitle(thread: thread, placement: .laptop)
            Spacer(minLength: 4)
            threadActions(thread)
        }
        .font(.system(size: 15, weight: .regular))
        .foregroundStyle(T.fgMuted)
        .padding(.trailing, -10)
    }

    /// The viewer's title row with no thread open: the section's name and ⌄.
    private var laptopSectionTitleRow: some View {
        HStack(spacing: 0) {
            AgentLaptopTitle(title: Text("Agents"))
            Spacer(minLength: 4)
        }
        .frame(minHeight: 44)
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 1) }
    }

    /// No threads yet: the viewer offers a new agent, and the list keeps its
    /// place on the desk, empty, so nothing moves when the first one arrives.
    private var laptopEmptyState: some View {
        VStack(spacing: 0) {
            // New agent sits in the empty state below and on the desk's header.
            laptopSectionTitleRow
            ContentUnavailableView {
                Label("No Threads", systemImage: "sparkles")
            } description: {
                Text("Connected hosts with agent transcripts appear here.")
            } actions: {
                Button { model.openLaunch(.spawn) } label: {
                    Label("New Agent", systemImage: "plus")
                        .tesseraSansScaled(size: 12, weight: .medium)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .foregroundStyle(T.accent)
                        .background(T.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(T.accent.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent-center-v2-laptop-empty-new")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static func holdsPrompt(_ item: AgentTranscriptItem, token: AgentActionToken) -> Bool {
        guard case .message(let part) = item else { return false }
        return part.blocks.contains { if case .actionPrompt(let prompt) = $0 { prompt.token == token } else { false } }
    }

    /// A notification opens the newest reply rather than the place the
    /// reader kept (`latestOpening`), as Return to latest does.
    private func openAtLatest(_ threadID: AgentThreadID) {
        presentation.followingLatest = true
        presentation.historyDemand = ""; presentation.automaticPages = 0
        presentation.historyDemandGeneration += 1
        model.finishLatestOpening(threadID)
    }

    private func restorePresentation() {
        let thread = model.selectedThreadForDetail
        guard presentationThreadID != thread?.summary.id else { return }
        if let presentationThreadID {
            presentationStore?.unmountReader(for: presentationThreadID, owner: presentationOwner)
        }
        presentationThreadID = thread?.summary.id
        guard let thread else { return }
        let saved = presentationStore?.mountReader(for: thread.summary.id, owner: presentationOwner,
            snapshot: { [state = $presentation, keeper = anchorKeeper, disclosures = blockDisclosures] in
                var held = keeper.reading(state.wrappedValue)
                held.expandedBlocks = disclosures.expanded
                return held
            })
        presentation = saved ?? AgentThreadPresentationState(followingLatest: thread.ingestionWindow?.atLiveHead != false)
        if model.latestOpening == thread.summary.id { openAtLatest(thread.summary.id) }
        blockDisclosures.expanded = presentation.expandedBlocks
        restoredAnchorID = presentation.followingLatest ? nil : presentation.visibleRowID
        restoredAnchorFraction = presentation.followingLatest ? nil : presentation.visibleRowFraction
        restoredAnchorGap = presentation.followingLatest ? nil : presentation.visibleRowGap
        reconnectAnchor = nil
        positionedPresentation = false
        // A retained pan is not a new history request. A fresh gesture or an
        // actual page update resumes it, with its old counters and backoff.
        pagingEnabled = saved?.positionedThread != thread.summary.id
        nearHistoryEdge = false; nearNewerEdge = false
        nearRenderedTop = false; nearRenderedBottom = false
        aheadRenderedTop = false; aheadRenderedBottom = false
        renderedTopVisible = false; renderedBottomVisible = false
        underfilled = false
        atNewest = presentation.followingLatest
        transcriptSize = .zero
        anchorKeeper.reset()
    }

    private func candidateDetail(_ candidate: AgentTerminalCandidate) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "terminal")
                    .foregroundStyle(candidate.fallback.status == .waitingForInput ? T.amber : T.fgMuted)
                    .frame(width: 26, height: 26)
                    .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.title)
                        .tesseraSansScaled(size: isCompact ? 14 : 15, weight: .medium)
                        .foregroundStyle(T.fg)
                        .lineLimit(1)
                    Typography.uiText("\(candidate.providerName) · \(candidate.fallback.location)", size: 9.5, codeTokens: candidate.fallback.binding.paneID.map { ["%" + $0] } ?? [])
                        .tesseraSansScaled(size: 9.5)
                        .foregroundStyle(T.fgMuted)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    model.onAction?(.openCandidateTerminal(candidate.id))
                } label: {
                    Label(isCompact ? "Terminal" : "Open Pane", systemImage: "terminal")
                        .tesseraSansScaled(size: 10)
                        .padding(.horizontal, 8)
                        .frame(minHeight: isCompact ? 44 : 36)
                        .foregroundStyle(T.accent)
                        .background(T.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
            .padding(.horizontal, isCompact ? 16 : 22)
            .padding(.vertical, isCompact ? 9 : 16)
            .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DisclosureGroup(isExpanded: $showingIdentityNotice) {
                        Text("This live agent has no proven provider conversation identity. Transcript history, search, cost, changes, spawn, and fork remain unavailable.")
                            .textSelection(.enabled)
                    } label: {
                        Label("Conversation identity unavailable", systemImage: "exclamationmark.circle")
                            .lineLimit(1)
                    }
                    .tesseraSansScaled(size: 10.5)
                    .foregroundStyle(T.fgDim)
                    .accessibilityIdentifier("agent-center-v2-identity-notice")
                    if let prompt = candidate.fallback.prompt,
                       AgentCenterV2CandidateActionPolicy.canAnswer(candidate.fallback.binding) {
                        Text(verbatim: AgentActivitySummary.promptHeadline(prompt, agent: AgentActivitySummary.agentName(
                            candidate.id.providerID, fallback: candidate.providerName)))
                            .tesseraSansScaled(size: 12, weight: .medium)
                            .foregroundStyle(T.fg)
                        ForEach(prompt.options) { option in
                            Button {
                                model.onAction?(.answerCandidate(
                                    candidateID: candidate.id,
                                    token: prompt.token,
                                    optionID: option.id
                                ))
                            } label: {
                                Text(option.label)
                                    .tesseraSansScaled(size: 11)
                                    .frame(maxWidth: .infinity, minHeight: isCompact ? 44 : 38, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .background(option.isDefault ? T.accentSoft : T.inputBgSoft, in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(option.isDefault ? T.accent.opacity(0.35) : T.border, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    } else if candidate.fallback.prompt != nil {
                        Button {
                            model.onAction?(.openCandidateTerminal(candidate.id))
                        } label: {
                            Label("Open Terminal to Answer", systemImage: "terminal")
                                .tesseraSansScaled(size: 10.5)
                                .frame(maxWidth: .infinity, minHeight: isCompact ? 44 : 38)
                                .foregroundStyle(T.accent)
                                .background(T.accentSoft, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                    if !candidate.fallback.liveTail.isEmpty {
                        Text(candidate.fallback.liveTail)
                            .font(Typography.code(size: 10.5))
                            .foregroundStyle(T.fgMuted)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isCompact ? 16 : 22)
                .padding(.vertical, 14)
                .preventHiddenStatusBarScrollToTop()
            }
        }
    }

    private var usesIPadStrip: Bool { !isCompact && !isLaptopViewer && ChromeStrip.isIPad }

    private func threadHeader(_ thread: AgentThreadSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if isLaptopViewer {
                laptopTitleRow(thread)
            } else if isCompact {
                // At accessibility sizes the full title reflows on content;
                // the navigation bar retains its bounded system title.
                AgentThreadStatusTitle(thread: thread, placement: .title)
            } else {
                // The status line extends below the shared title and action
                // centerline. The measured header still clears the prompt bar.
                HStack(alignment: usesIPadStrip ? .chromeStripLine : .center, spacing: 0) {
                    if usesIPadStrip { ChromeStrip.Centerline() }
                    AgentThreadStatusTitle(thread: thread, placement: usesIPadStrip ? .strip : .title)
                    Spacer(minLength: 28)
                    threadActions(thread)
                }
                .menuStyle(.borderlessButton)
            }
        }
        .padding(.horizontal, isCompact ? 16 : 22)
        .padding(.top, usesIPadStrip ? 0 : 8)
        .padding(.bottom, 8)
        .background {
            // The transcript underlaps floating chrome. Under Liquid Glass the header
            // sits on the pane's background (`drawsOwnHeaderBacking`); other materials
            // need the header's own surface, or transcript text runs behind the title.
            if floatsOverTranscript, !isLaptopViewer, !duoRailMode, chromeMaterial != .liquidGlass {
                Color.clear.modifier(AgentThreadChromeSurface(shape: Rectangle()))
            }
        }
        .overlay(alignment: .bottom) { if !floatsOverTranscript { Rectangle().fill(T.border).frame(height: 1) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-center-v2-thread-chrome")
        .stackBoundary()
    }

    /// Shared by pushed, split and Duo headers. Layout actions formerly on the
    /// Duo rail remain in More; shortcuts are still owned by the root view.
    private func threadActions(_ thread: AgentThreadSnapshot) -> some View {
        let knownDirectory = model.threadFilesDirectories[thread.summary.id]
        let cwd = knownDirectory?.binding == thread.binding ? knownDirectory?.path : nil
        return HStack(spacing: 0) {
            Button { model.onAction?(.openTerminal(thread.summary.id)) } label: {
                AgentHeaderGlyph(symbol: "terminal")
            }
            .accessibilityIdentifier("agent-center-v2-open-terminal")
            .accessibilityLabel("Open Terminal")
            // One tap to the thread's changes (a menu of change sets when it has
            // several); shown only once the thread has edits with resolvable paths.
            ChangesetThreadEntryView(thread: thread, cwd: cwd, style: .glyph, editedPaths: thread.changes.editedPaths)
            Menu {
                Button("Info", systemImage: "info.circle") { showingInfo = true }
                    .accessibilityIdentifier("agent-center-v2-info")
                if thread.summary.availability.fork {
                    Button("Fork Thread", systemImage: "arrow.triangle.branch") { model.openLaunch(.fork(thread.summary.id)) }
                        .accessibilityIdentifier("agent-center-v2-fork")
                }
                if duoRailMode, let duoWorkspace, duoWorkspace.arrangement != .single {
                    Button("Context", systemImage: "book") { duoWorkspace.toggleContext() }
                        .accessibilityIdentifier("duo-agent-rail-context")
                }
                AgentThreadInterruptMenuItem(thread: thread, composerVisible: composerVisible) {
                    model.onAction?(.interrupt(thread.summary.id))
                }
            } label: {
                AgentHeaderGlyph(symbol: "ellipsis")
            }
            .menuOrder(.fixed)
            .accessibilityLabel("More")
            .accessibilityIdentifier("agent-center-v2-more")
            .popover(isPresented: $showingInfo, arrowEdge: .top) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        metadataChips(thread)
                        if let directory = cwd {
                            Text(verbatim: directory).font(Typography.code(size: 10.5))
                        }
                        Text(verbatim: thread.summary.id.providerSessionID)
                            .font(Typography.code(size: 10.5))
                        ChangesetThreadEntryView(thread: thread, cwd: cwd, editedPaths: thread.changes.editedPaths)
                            .environment(\.openArtifact, infoArtifactOpener.update { [openArtifact, showingInfo = $showingInfo] request in
                                showingInfo.wrappedValue = false
                                openArtifact?(request)
                            })
                    }
                    .textSelection(.enabled)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .modifier(AgentInfoSheetChrome(onClose: { showingInfo = false }))
                .frame(idealWidth: 360, idealHeight: 420)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("agent-center-v2-thread-info")
                .stackBoundary()
            }
        }
        .buttonStyle(.plain)
        .font(ChromeStrip.glyphFont)
        .foregroundStyle(T.fgMuted)
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: ChromeStrip.buttonSize)
        .modifier(AgentThreadChromeSurface(shape: Capsule()))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-center-v2-thread-actions")
        .stackBoundary()
    }

    private func metadataChips(_ thread: AgentThreadSnapshot) -> some View {
        Group {
            AgentThreadStatusTitle(thread: thread, placement: .metadata)
            if !thread.summary.hostDisplayLabel.isEmpty { metaChip(thread.summary.hostDisplayLabel) }
            metaChip("\(thread.summary.providerName)\(thread.summary.model.map { " · \($0)" } ?? "")")
            if thread.summary.permissionMode != .unavailable {
                metaChip(thread.summary.permissionMode.label, tint: modeColor(thread.summary.permissionMode))
            }
            if let project = thread.summary.projectBasename { metaChip(project + (thread.summary.branch.map { " · \($0)" } ?? "")) }
            if let binding = thread.binding {
                metaChip(location(for: binding))
            }
            if let percent = thread.summary.context.percentUsed {
                metaChip("\(Int(percent))% ctx")
            } else if let count = thread.summary.context.compactTokenCount {
                metaChip(String(localized: "\(count) tokens"))
            }
            if let cost = thread.summary.cost.totalCost { metaChip("$\(cost.formatted())") }
            if thread.summary.isFork { metaChip("Fork", tint: T.accent) }
        }
    }

    private func metaChip(_ label: String, tint: Color? = nil) -> some View {
        Text(label)
            .tesseraSansScaled(size: 9.5)
            .foregroundStyle(tint ?? T.fgMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background((tint ?? T.border).opacity(tint == nil ? 0 : 0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(tint?.opacity(0.35) ?? T.border, lineWidth: 1))
    }

    private func liveConversation(_ thread: AgentThreadSnapshot, topUnderlap: CGFloat) -> some View {
        let items = model.transcriptItems(for: thread.messages)
        let displayRows = displayRowsCache.rows(items, toolAnchors: presentation.toolRunAnchors,
                                                expanded: presentation.expandedToolEntries)
        let displayItems = displayRows.items
        let rendered = thread.ingestionWindow == nil ? displayItems.indices : renderedRange(of: displayItems)
        let renderedItems = displayItems[rendered]
        let rendersNewest = rendered.upperBound == displayItems.count
        // A send the transcript already shows is that transcript row; its
        // local bubble would repeat it under the newest reply.
        let outgoing = (thread.outgoingMessages ?? []).filter { $0.status != .observed }
        let tailID = outgoing.last.map { "agent-outgoing:\($0.id)" } ?? thread.messages.last.map { "agent-tail:\($0.recordID)" }
        let canAnswer = thread.summary.availability.actions
            && thread.binding.map(AgentCenterV2CandidateActionPolicy.canAnswer) == true
        let loading = model.loadingTranscriptThreads.contains(thread.summary.id)
        let pagesForward = thread.ingestionWindow == nil && [AgentProviderID.pi, .opencode].contains(thread.summary.id.providerID)
        // Filling a short viewport stops before the window would trim its
        // live head to admit another older page, and waits out a failed
        // read: asking again would clear the failure and its Retry. Rows
        // that collapse into one tool run could otherwise read every page.
        let pagesToFill = underfilled && presentation.fillPages < Self.fillPageLimit && thread.ingestionWindow?.olderPageFits == true
            && model.ingestionReadStatuses[thread.summary.id]?.isProgress != false
            && !model.ingestionCapacityThreads.contains(thread.summary.id)
        anchorKeeper.pinsBottom = presentation.followingLatest && rendersNewest
            && (thread.ingestionWindow?.atLiveHead != false || !outgoing.isEmpty)
        #if DEBUG
        let windowed = thread.ingestionWindow != nil && !AgentIngestionHeldProbe.usesLegacyAnchor
        #else
        let windowed = thread.ingestionWindow != nil
        #endif
        let firstRow = renderedItems.first?.id ?? (thread.livePreview != nil ? "agent-live-preview" : outgoing.first.map { "agent-outgoing:\($0.id)" })
        anchorKeeper.willRender(first: windowed ? firstRow : nil, positioned: positionedPresentation)
        func publishViewportCoverage() {
            guard let orderedIDs = anchorKeeper.changedViewportRows() else { return }
            let reading = anchorKeeper.see(orderedIDs, scrollRow: presentation.visibleRowID)
            if readingFrameRowID != reading { readingFrameRowID = reading }
            func edge(_ id: String?, last: Bool) -> String? {
                guard let id, let row = renderedItems.first(where: { $0.id == id }) else { return nil }
                switch row.item {
                case .message(let part): return part.recordID
                case .toolRun(let run): return (last ? run.entries.last : run.entries.first)?.recordID
                }
            }
            if let first = edge(orderedIDs.first, last: false), let last = edge(orderedIDs.last, last: true) {
                if promptReading.firstVisibleRecordID != first { promptReading.firstVisibleRecordID = first }
                model.onAction?(.viewportCoverage(threadID: thread.summary.id, first: first, last: last))
            }
        }
        return GeometryReader { viewport in
        let _ = followPulse.note(AgentFollowInputs(content: transcriptSize, viewport: viewport.size,
                                                   landing: positionedPresentation ? nil : atNewest,
                                                   following: presentation.followingLatest,
                                                   atLiveHead: thread.ingestionWindow?.atLiveHead != false, tail: tailID)) {
            followGeneration &+= 1
        }
        ScrollViewReader { proxy in
            ScrollView {
                // The shared window already bounds retained rows. Eager
                // placement avoids SwiftUI lazy-placement feedback while
                // the anchor keeper holds the reader's row across reveals,
                // releases and segment eviction.
                AgentTranscriptStackLayout {
                    ForEach(renderedItems) { row in
                        let copyGap = row.hasCopyFooter ? AgentTranscriptStackLayout.rowGap : 0
                        Group {
                            switch row.item {
                            case .message(let part):
                                AgentMessageView(message: part.message, model: model,
                                                 promptActionsAvailable: canAnswer, isCompact: isCompact,
                                                 artifactHostID: thread.summary.id.hostID,
                                                 artifactSessionID: thread.binding?.liveSessionID,
                                                 firstBlockIndex: part.firstBlockIndex,
                                                 copyText: part.copyText)
                                    .equatable()
                            case .toolRun(let run):
                                AgentToolRunView(run: run,
                                    expanded: run.entries.contains { presentation.expandedToolEntries.contains($0.id) },
                                    onToggle: {
                                        let ids = Set(run.entries.map(\.id))
                                        if run.entries.contains(where: { presentation.expandedToolEntries.contains($0.id) }) {
                                            presentation.expandedToolEntries.subtract(ids)
                                        } else { presentation.expandedToolEntries.formUnion(ids) }
                                    })
                                    .equatable()
                            }
                        }
                            // Keep gutters inside each scroll target. An
                            // outer lazy-stack gutter lets scrollPosition
                            // shift the horizontal offset when anchoring a
                            // prepended row, even in a vertical ScrollView.
                            .padding(.horizontal, isCompact ? 16 : 22)
                            .background {
                                let selected = row.id == presentation.visibleRowID
                                let reading = row.id == readingFrameRowID && !selected
                                if windowed || selected || reading || row.hasCopyFooter {
                                    GeometryReader { geometry in
                                        // Durable reading fractions measure only the row's original content.
                                        let frame = AgentTranscriptAnchorFrame(id: row.id,
                                            minY: geometry.frame(in: .named("agent-rows")).minY,
                                            height: geometry.size.height - copyGap,
                                            top: geometry.frame(in: .named("agent-row-stack")).minY,
                                            hasCopyFooter: row.hasCopyFooter)
                                        Color.clear
                                            .preference(key: AgentTranscriptAnchorPreference.self, value: selected ? frame : nil)
                                            .preference(key: AgentTranscriptReadingFramePreference.self, value: reading ? frame : nil)
                                            .preference(key: AgentWindowLayoutPreference.self,
                                                        value: windowed || row.hasCopyFooter ? .init(rows: [frame]) : .init())
                                    }
                                }
                            }
                            #if DEBUG
                            .background {
                                if AgentIngestionHeldProbe.displayRowID == row.item.id {
                                    AgentIngestionHeldProbe().allowsHitTesting(false)
                                }
                            }
                            #endif
                            .background {
                                if row.id == searchHighlightRowID {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(T.inputBgSoft)
                                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T.border, lineWidth: 1))
                                        .padding(.horizontal, isCompact ? 8 : 12).padding(.vertical, -3)
                                        .padding(.bottom, copyGap)
                                        .transition(.opacity)
                                }
                            }
                            .id(row.id)
                            .layoutValue(key: AgentTranscriptOwnsGapKey.self, value: row.hasCopyFooter)
                    }
                    if rendersNewest, let recordID = thread.messages.last?.recordID {
                        Color.clear.frame(height: 1)
                            .id("agent-tail:\(recordID)")
                            .background(GeometryReader { geometry in
                                Color.clear.preference(key: AgentTranscriptTailPreference.self,
                                    value: geometry.frame(in: .named("agent-transcript")))
                            })
                    }
                    if rendersNewest, let preview = thread.livePreview {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(preview.hasGap ? "Live preview · awaiting missing text" : "Live preview · syncing transcript")
                                .tesseraSansScaled(size: 9.5).foregroundStyle(T.fgDim)
                            Text(preview.text).tesseraSansScaled(size: 11.5).textSelection(.enabled).transcriptTextHitShape()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, isCompact ? 16 : 22)
                        .background { if windowed { AgentWindowExtraRow(id: "agent-live-preview") } }
                        .id("agent-live-preview")
                        .accessibilityIdentifier("agent-center-v2-live-preview")
                    }
                    ForEach(rendersNewest ? outgoing : []) { message in
                        VStack(alignment: .leading, spacing: 4) {
                            if let command = AgentTextInsertion.shellCommand(provider: thread.summary.id.providerID.rawValue, text: message.text) {
                                AgentShellCommandView(command: command)
                            } else {
                                Text(message.text).tesseraSansScaled(size: 11.5).textSelection(.enabled)
                            }
                            Text(AgentOutgoingPresentation.label(message.status, provider: thread.summary.id.providerID.rawValue, text: message.text)).tesseraSansScaled(size: 9.5)
                        }
                        .foregroundStyle(T.fgDim)
                        .padding(10)
                        .frame(maxWidth: isCompact ? 320 : 560, alignment: .leading)
                        .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 9))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .accessibilityIdentifier("agent-center-v2-outgoing-\(message.status.rawValue)")
                        .padding(.horizontal, isCompact ? 16 : 22)
                        .background { if windowed { AgentWindowExtraRow(id: "agent-outgoing:\(message.id)") } }
                        .id("agent-outgoing:\(message.id)")
                    }
                    if pagesForward {
                        AgentTranscriptLoadingGlyph(loading: loading && thread.hasMore)
                            .frame(maxWidth: .infinity).frame(height: 24)
                    }
                    if let window = thread.ingestionWindow, !window.atLiveHead || model.ingestionCapacityThreads.contains(thread.summary.id) {
                        if model.ingestionCapacityThreads.contains(thread.summary.id) {
                            Text("Live updates paused while this history view is retained.")
                                .tesseraSansScaled(size: 11).foregroundStyle(T.fgDim)
                        }
                    }
                    Color.clear.frame(height: 1).id("agent-conversation-bottom")
                }
                .scrollTargetLayout()
                .padding(.vertical, 8)
                .padding(.top, 24)
                // The transcript bounds' own origin, which a change of the
                // viewport's height does not move.
                .environment(\.openURL, transcriptURLOpener.update { [openArtifact, hostID = thread.summary.id.hostID, threadID = thread.summary.id,
                                                                     sessionID = thread.binding?.liveSessionID] url in
                    if AgentTranscriptSelectionRegistry.openLinkPath(url, threadID: threadID) { return .handled }
                    if ["mailto", "tel"].contains(url.scheme?.lowercased() ?? "") { return .systemAction }
                    // The thread's own connection carries its links' forwards.
                    guard let openArtifact, let request = ArtifactTerminalLinkRouting.request(for: url.absoluteString,
                        hostID: hostID, sessionID: sessionID, canOpenArtifact: true) else { return .discarded }
                    openArtifact(request)
                    return .handled
                })
                .coordinateSpace(name: "agent-row-stack")
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: AgentTranscriptBoundsPreference.self,
                        value: .init(thread: thread.summary.id, frame: geometry.frame(in: .named("agent-transcript"))))
                })
                .background {
                    AgentTranscriptScrollProbe(anchorKeeper: anchorKeeper) { direction, began in
                        pagingEnabled = true
                        anchorKeeper.landedRowID = nil
                        if direction == "before" { presentation.followingLatest = false }
                        else if atNewest { presentation.followingLatest = true }
                        if began || direction != presentation.historyDemand || presentation.automaticPages >= 4 {
                            presentation.automaticPages = 0
                            presentation.historyDemandGeneration += 1
                        }
                        presentation.historyDemand = direction
                    }.allowsHitTesting(false)
                    // Selected text here gains the terminal's path actions.
                    AgentTranscriptSelectionScope(model: model, threadID: thread.summary.id)
                }
                // A transcript shorter than the viewport rests on the
                // composer, and grows upward from there.
                .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .bottom)
                // Scroll-invariant row positions: only layout moves them.
                // Measured on the bottom-aligned frame, so a short
                // transcript's rows move up as it grows; the anchor keeper
                // clamps any shift that implies to the scrollable range.
                .coordinateSpace(name: "agent-rows")
                .background {
                    if windowed {
                        GeometryReader { geometry in
                            Color.clear.preference(key: AgentWindowLayoutPreference.self,
                                                   value: .init(height: geometry.size.height))
                        }
                    }
                }
                .preventHiddenStatusBarScrollToTop()
            }
            // Extend the native scroll frame so rows are laid out beneath
            // top chrome, with an equal inset preserving .top landings. The
            // outer GeometryReader remains the keeper's reading coordinates.
            // Only chrome size is observed; no scrolling enters SwiftUI state.
            .modifier(AgentThreadTopUnderlap(height: topUnderlap, edge: topScrollEdge))
            .padding(.top, -topUnderlap)
            .scrollIndicators(thread.ingestionWindow?.positions == nil ? .automatic : .hidden, axes: .vertical)
            .onScrollPhaseChange { old, phase in scrollPhaseChanged(from: old, to: phase) }
            // A transcript replaced mid-fling never reports idle; its hold
            // must not outlive it.
            .onDisappear { model.releaseDetailScroll(owner: scrollHoldOwner) }
            .scrollClipDisabled(floatsOverTranscript)
            .environment(\.agentBlockDisclosures, blockDisclosures)
            .accessibilityIdentifier("agent-center-v2-transcript")
            // After the identifier: a container identifier overrides its
            // children's, and the DEBUG probe publishes its own element.
            .overlay(alignment: .topTrailing) {
                transcriptIndicator(thread, displayRows: displayRows, renderedItems: renderedItems, rendersNewest: rendersNewest,
                                    height: viewport.size.height)
            }
            .overlay(alignment: .topLeading) {
                #if DEBUG
                if ReadingPlaceShellFixture.isEnabled {
                    Text(verbatim: readingProbeRow)
                        .font(.system(size: 1)).foregroundStyle(Color.white.opacity(0.01))
                        .frame(width: 2, height: 2)
                        .accessibilityIdentifier("reading-place-thread-row")
                        .accessibilityLabel("reading-place-thread-row " + readingProbeRow)
                        .allowsHitTesting(false)
                        .task {
                            while !Task.isCancelled {
                                readingProbeRow = anchorKeeper.readingProbeRowID ?? "pending"
                                try? await Task.sleep(for: .milliseconds(100))
                            }
                        }
                }
                #endif
            }
            // A row written here starts the viewport. Without an anchor
            // SwiftUI scrolls the least amount to it, which leaves a row
            // taller than the viewport, above it, showing its end (a search
            // match on a phone or a narrow Duo pane). The top row is still
            // the one reported.
            .scrollPosition(id: $presentation.visibleRowID, anchor: .top)
            .transaction { transaction in
                if windowed, positionedPresentation, anchorKeeper.holdsWindowPlace {
                    // The keeper owns incidental offset adjustments during window edits.
                    // Search and restore issue their explicit top landings while positioning.
                    transaction.scrollContentOffsetAdjustmentBehavior = .disabled
                }
            }
            // The scroll position follows only the reader's own scrolling.
            // Visibility follows every move: a landing, VoiceOver, a keyboard.
            .onScrollTargetVisibilityChange(idType: String.self, threshold: AgentTranscriptAnchorKeeper.visibilityThreshold) { ids in
                let visible = Set(ids)
                anchorKeeper.nativeVisibleRows = renderedItems.compactMap { visible.contains($0.id) ? $0.id : nil }
                publishViewportCoverage()
            }
            .onChange(of: AgentWindowPlacement(thread: thread.summary.id, atLiveHead: thread.ingestionWindow?.atLiveHead),
                      initial: true) { old, new in
                // An initial callback after restoration must not turn a held
                // read into a newly opened detached window. An actual window
                // transition while hidden still follows the existing policy.
                let restored = old == new && presentation.positionedThread == new.thread
                if restored, presentation.windowAtLiveHead == new.atLiveHead { return }
                defer { presentation.windowAtLiveHead = new.atLiveHead }
                // A seek's page is placed by its search landing; one opened
                // later is placed as any window away from the head.
                if thread.ingestionWindow?.transition == .seek, model.searchLanding?.threadID == thread.summary.id {
                    presentation.followingLatest = false
                    return
                }
                let opened = !restored && (old == new || old.thread != new.thread)
                if opened { presentation.renderedLowerID = nil; presentation.renderedUpperID = nil }
                guard new.atLiveHead == false else {
                    // Newer paging reached the head under a following reader.
                    if presentation.followingLatest { presentation.renderedLowerID = nil; presentation.renderedUpperID = nil }
                    return
                }
                if !opened, presentation.followingLatest, let lane = thread.ingestionWindow?.transition, lane == .revisions || lane == .head {
                    // The window left the head under a following reader,
                    // across more rows than Core bridges (`bridgesToHead`).
                    // Take them back to it rather than onto history.
                    model.onAction?(.returnToLatest(thread.summary.id))
                    return
                }
                presentation.followingLatest = false
                anchorKeeper.landedRowID = nil
                guard !displayItems.isEmpty else { return }
                if opened {
                    // A window opened away from the live head starts at its
                    // oldest retained row, as the whole window did before
                    // rendering was bounded.
                    var upper = 0, cost = 0
                    while upper < displayItems.count, cost < Self.renderedCostBudget {
                        cost += Self.layoutCost(displayItems[upper]); upper += 1
                    }
                    pinRenderedRange(displayItems, 0..<upper)
                } else if !rendered.isEmpty {
                    // A reader already here keeps their rows, and newer pages
                    // no longer append to a range that ended at the head.
                    pinRenderedRange(displayItems, rendered)
                }
            }
            // A search result opens at its match once the transcript holds
            // it and no read can move the window off it: the row starts the
            // viewport, marked for a moment, and the reader keeps it while the
            // head rolls. It is placed after this update's other handlers (a
            // new thread's restore, its placement).
            .onChange(of: AgentSearchLandingAttempt(
                landing: model.searchLanding?.threadID == thread.summary.id ? model.searchLanding : nil,
                restored: presentationThreadID == thread.summary.id, loading: loading,
                version: thread.ingestionWindow?.version, rows: displayItems.count), initial: true) { _, attempt in
                guard let landing = attempt.landing, attempt.restored else { reconnectAnchor = nil; return }
                // Capture before a reconnect replaces the laid-out window.
                if !landing.marked, reconnectAnchor == nil { reconnectAnchor = readingAnchor() }
                guard !attempt.loading else { return }
                let exact = landing.marked ? nil : reconnectAnchor
                let exactIndex = exact.flatMap { anchor in
                    displayItems.firstIndex { $0.id == anchor.rowID && Self.holdsRecord($0.item, landing.recordID) }
                }
                guard let index = exactIndex ?? displayItems.firstIndex(where: { Self.holdsRecord($0.item, landing.recordID) }) else { return }
                let row = displayItems[index].id
                let range = thread.ingestionWindow == nil ? nil : (exactIndex == nil
                    ? Self.renderedRange(displayItems, around: index) : Self.restoredReaderRange(displayItems, around: index))
                Task { @MainActor in
                    guard presentationThreadID == landing.threadID, model.searchLanding == landing else { return }
                    model.finishSearchLanding(landing)
                    presentation.followingLatest = false
                    presentation.historyDemand = ""; presentation.automaticPages = 0
                    if let range { pinRenderedRange(displayItems, range) }
                    restoredAnchorID = row
                    restoredAnchorFraction = exactIndex == nil ? 0 : exact?.fraction
                    restoredAnchorGap = exactIndex == nil ? nil : exact?.gap
                    presentation.visibleRowID = row
                    anchorKeeper.landedRowID = row
                    positionedPresentation = false
                    followGeneration &+= 1
                    guard landing.marked else { return }
                    withAnimation(.easeOut(duration: 0.2)) { searchHighlightRowID = row }
                    do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
                    guard searchHighlightRowID == row else { return }
                    withAnimation(.easeOut(duration: 0.6)) { searchHighlightRowID = nil }
                }
            }
            .stackBoundary()
            .onPreferenceChange(AgentTranscriptTailPreference.self) { bounds in
                // Eager construction is not visibility. Only a tail actually
                // inside the viewport may acknowledge that the latest was read.
                guard let bounds, bounds.maxY >= 0, bounds.minY <= viewport.size.height,
                      thread.ingestionWindow?.atLiveHead != false, thread.ingestionWindow?.hasNewer != true,
                      let recordID = thread.messages.last?.recordID else { return }
                model.onAction?(.newestRecordVisible(threadID: thread.summary.id, recordID: recordID))
                #if DEBUG
                AgentColdPageFixture.visibleTail(thread: thread.summary.id)
                #endif
            }
            // A finish that adds no record, or lands while the tail is already
            // on screen, moves no tail bounds. Read it whenever the live end is
            // in view; an empty transcript is read on selection.
            .onChange(of: positionedPresentation && thread.summary.attention == .unreadCompletion && !loading
                        && (thread.messages.isEmpty || (rendersNewest && atNewest))
                        && thread.ingestionWindow?.atLiveHead != false
                        && thread.ingestionWindow?.hasNewer != true
                        ? thread.attentionEpoch : nil, initial: true) { _, epoch in
                guard let epoch else { return }
                model.onAction?(.completionVisible(threadID: thread.summary.id, attentionEpoch: epoch))
            }
            // A loading row inside scrollTargetLayout becomes the anchor at
            // the top, pinning the reader to new history instead of their
            // message when a page arrives. Keep it outside the row targets.
            .overlay(alignment: .top) {
                AgentTranscriptLoadingGlyph(loading: loading && thread.hasMore && !pagesForward && nearHistoryEdge)
                    .frame(maxWidth: .infinity).frame(height: 24)
                    .allowsHitTesting(false)
            }
            .onChange(of: AgentPresentationPageIdentity(cursor: thread.cursor, after: thread.ingestionWindow?.after,
                version: thread.ingestionWindow?.version)) { _, _ in pagingEnabled = true }
            .onChange(of: items, initial: true) { _, _ in
                var anchors: [String: String] = [:]
                for row in displayItems {
                    if case .toolRun(let run) = row.item {
                        for entry in run.entries { anchors[entry.id] = row.id }
                    }
                }
                presentation.toolRunAnchors = anchors
            }
            // Rows revealed, released or resized above the reader, and window
            // updates that drop older rows, move the reader's row in content
            // space. SwiftUI's scrollPosition does not hold it through a fling
            // (or at all for eager rows); shift the offset in the same update.
            // While a search or restore landing positions the reader, its row is
            // held as before; once positioned, the whole window layout holds place.
            .onPreferenceChange(AgentTranscriptAnchorPreference.self) {
                anchorKeeper.observe($0, adjust: !windowed || !positionedPresentation)
            }
            .onPreferenceChange(AgentWindowLayoutPreference.self) { layout in
                anchorKeeper.recordCopyFrames(layout.rows)
                anchorKeeper.observeWindow(layout, positioned: positionedPresentation && windowed)
                publishViewportCoverage()
            }
            // Measured only: holding that row is the scroll position's frame's job.
            .onPreferenceChange(AgentTranscriptReadingFramePreference.self) { anchorKeeper.readingFrame = $0 }
            .onPreferenceChange(AgentPromptCardPreference.self) { promptCard = $0 }
            .onChange(of: AgentPromptLandingAttempt(landing: AgentPromptLanding.decide(
                promptCard, decided: decidedPromptToken, waiting: thread.summary.status == .waitingForInput,
                following: presentation.followingLatest && rendersNewest, positioned: positionedPresentation,
                viewportHeight: viewport.size.height
            ), attempt: promptLandingAttempt), initial: true) { _, request in
                guard let landing = request.landing else { return }
                if let rowY = landing.rowY {
                    // Under a finger it waits; the finger lifting decides
                    // again, from the layout and reading state then.
                    guard anchorKeeper.land(atRowY: rowY, margin: AgentPromptLanding.margin,
                                            retry: { promptLandingAttempt += 1 }) else { return }
                    presentation.followingLatest = false
                    // The scroll position reports only the reader's own
                    // scrolling, and setting it scrolls a tall row again. The
                    // keeper keeps the card's row, so a rebuilt detail (book
                    // to laptop) returns to it, not to the conversation's top.
                    anchorKeeper.landedRowID = displayItems.last { Self.holdsPrompt($0.item, token: landing.token) }?.id
                }
                decidedPromptToken = landing.token
            }
            // Keyed by thread: another thread laid out to the same frame
            // still re-derives the edge flags a switch reset.
            .onPreferenceChange(AgentTranscriptBoundsPreference.self) { measured in
                guard let bounds = measured?.frame else { return }
                // The bottom of a partial rendered range is not the newest row.
                atNewest = rendersNewest && bounds.maxY <= viewport.size.height + 40 && bounds.maxY >= 0
                transcriptSize = bounds.size
                // Runs every scroll frame: write the shared presentation only on change.
                if positionedPresentation, atNewest && presentation.historyDemand == "after", !presentation.followingLatest {
                    presentation.followingLatest = true
                }
                nearNewerEdge = bounds.maxY <= viewport.size.height * 2 && bounds.maxY >= 0
                if !nearNewerEdge, positionedPresentation, presentation.requestedNewerCursor != nil { presentation.requestedNewerCursor = nil }
                nearHistoryEdge = pagesForward
                    ? bounds.maxY <= viewport.size.height * 2 && bounds.maxY >= 0
                    : bounds.minY >= -viewport.size.height
                nearRenderedTop = bounds.minY >= -viewport.size.height * 3
                nearRenderedBottom = bounds.maxY <= viewport.size.height * 4
                aheadRenderedTop = bounds.minY >= -viewport.size.height * max(3, Self.idleRevealViewports)
                aheadRenderedBottom = bounds.maxY <= viewport.size.height * max(4, Self.idleRevealViewports + 1)
                // Resting on an edge counts: VoiceOver, keyboard and
                // status-bar scrolling stop there without overscrolling.
                renderedTopVisible = bounds.minY > -1
                renderedBottomVisible = bounds.maxY < viewport.size.height + 1
                // Bounds changes that land at a rendered edge that is not the
                // transcript's: a fling arriving there before a reveal lands.
                // It counts arrivals (layout changes), not the frames held
                // there, and layout settling at startup can count too.
                if bounds.minY > -1 && rendered.lowerBound > 0 || bounds.maxY < viewport.size.height + 1 && !rendersNewest {
                    AgentCenterV2PerformanceDiagnostics.shared.recordCount("renderedEdgeWall", value: 1)
                }
                underfilled = bounds.height < viewport.size.height - 1
                if !underfilled, positionedPresentation, presentation.fillPages != 0 { presentation.fillPages = 0 }
                anchorKeeper.bounds = bounds; anchorKeeper.viewportHeight = viewport.size.height
                publishViewportCoverage()
                if !nearHistoryEdge, positionedPresentation, presentation.requestedCursor != nil
                    || presentation.pageRetryDelay != 1 || presentation.nextPageAttempt != .distantPast {
                    presentation.requestedCursor = nil
                    presentation.pageRetryDelay = 1
                    presentation.nextPageAttempt = .distantPast
                }
            }
            .task(id: AgentChatFollowTrigger(thread: thread.summary.id, inputs: followGeneration)) {
                // Follow the actual end after layout, including same-ID text,
                // regrouped tools, pending bubbles, and keyboard resizing.
                await Task.yield()
                guard !Task.isCancelled, model.selectedThreadForDetail?.summary.id == thread.summary.id else { return }
                if !positionedPresentation, !presentation.followingLatest {
                    // Bounds can have been evicted while hidden. The existing
                    // cost-bounded range already falls back around a survivor.
                    let anchor = restoredAnchorID.flatMap { id in displayItems.contains { $0.id == id } ? id : nil }
                        ?? (rendered.isEmpty ? nil : displayItems[rendered.lowerBound].id)
                    if let anchor {
                        presentation.visibleRowID = anchor
                        // A held reader returns to the same place inside a
                        // long reply, not to its first line. The keeper lands
                        // before positioning below lets paging read the edges;
                        // scrollTo lands on a later layout, and a reveal that
                        // reads the unscrolled top in between brings in rows
                        // the reader never neared.
                        let fraction = anchor == restoredAnchorID ? restoredAnchorFraction : nil
                        let gap = anchor == restoredAnchorID ? restoredAnchorGap : nil
                        if !anchorKeeper.scroll(into: anchor, fraction: fraction ?? 0, gap: gap ?? 0) {
                            proxy.scrollTo(anchor, anchor: .top)
                            // A row not laid out yet, or a survivor of an
                            // eviction: paging waits for the landing, as for
                            // a follower below. A restart lands it again.
                            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                        } else if (gap ?? 0) > 0 {
                            // The rows above show in the gap, and after a
                            // resize the scroll position can name the one
                            // whose sliver is at the top. The reader is on
                            // this row until they scroll, as after a landing.
                            anchorKeeper.landedRowID = anchor
                        }
                    }
                    // The restore's range outlives its anchor: an unpinned
                    // walk back would drop the rows above the reader again.
                    if thread.ingestionWindow != nil, let range = heldReaderRange(displayItems) { pinRenderedRange(displayItems, range) }
                    restoredAnchorID = nil
                    restoredAnchorFraction = nil
                    restoredAnchorGap = nil
                }
                if presentation.followingLatest && (model.selectedThreadForDetail?.ingestionWindow?.atLiveHead != false || !outgoing.isEmpty) {
                    // The keeper already follows layout; scrollTo's anchor
                    // sits above the bottom padding and would fight it.
                    // A follower's own fling or bounce at the end settles
                    // first; opening, Return and a reader carried away by
                    // growth land at once.
                    if anchorKeeper.scroll != nil { anchorKeeper.pinBottom(stoppingScroll: !atNewest) }
                    else { proxy.scrollTo("agent-conversation-bottom", anchor: .bottom) }
                    // Paging waits for the opening scroll to land: until then
                    // the edge geometry describes the unscrolled top, which a
                    // slow first layout can leave in place long enough to page.
                    if presentation.positionedThread != thread.summary.id, !atNewest {
                        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    }
                }
                // A detached window is ready for paging too. Following the
                // live head is not a prerequisite for displaying history.
                presentation.positionedThread = thread.summary.id
                positionedPresentation = true
            }
            .task(id: AgentHistoryLoadTrigger(threadID: thread.summary.id, cursor: thread.cursor,
                                            nearEdge: pagingEnabled && nearHistoryEdge && (thread.ingestionWindow == nil || presentation.historyDemand == "before" || pagesToFill), loading: loading,
                                            positioned: positionedPresentation && presentation.positionedThread == thread.summary.id, demandGeneration: presentation.historyDemandGeneration,
                                            renderedEdge: rendered.lowerBound)) {
                // Retained rows are revealed locally before asking the host.
                guard thread.ingestionWindow == nil || rendered.lowerBound == 0 else { return }
                let demanded = thread.ingestionWindow == nil || (presentation.historyDemand == "before" && presentation.automaticPages < 4)
                guard pagingEnabled, positionedPresentation, presentation.positionedThread == thread.summary.id, nearHistoryEdge, !loading,
                      demanded || pagesToFill, thread.hasMore, let cursor = thread.cursor else { return }
                // An unchanged cursor can mean a transient read failure or
                // an in-flight refresh. Retry without a button or a tight loop.
                if cursor == presentation.requestedCursor {
                    let wait = max(0, presentation.nextPageAttempt.timeIntervalSinceNow)
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                    presentation.pageRetryDelay = min(30, presentation.pageRetryDelay * 2)
                } else { presentation.pageRetryDelay = 1 }
                presentation.requestedCursor = cursor
                presentation.nextPageAttempt = .now.addingTimeInterval(presentation.pageRetryDelay)
                // A fill never spends the pages a history gesture is allowed.
                if demanded {
                    presentation.automaticPages += 1
                    model.onAction?(.requestOlderPage(thread.summary.id))
                } else {
                    presentation.fillPages += 1
                    model.onAction?(.fillOlderPage(thread.summary.id))
                }
            }
            .task(id: AgentHistoryLoadTrigger(threadID: thread.summary.id, cursor: thread.ingestionWindow?.after,
                                            nearEdge: pagingEnabled && nearNewerEdge && presentation.historyDemand == "after", loading: loading,
                                            positioned: positionedPresentation && presentation.positionedThread == thread.summary.id, demandGeneration: presentation.historyDemandGeneration,
                                            renderedEdge: rendered.upperBound)) {
                guard pagingEnabled, positionedPresentation, rendersNewest, presentation.positionedThread == thread.summary.id, nearNewerEdge, !loading,
                      presentation.historyDemand == "after", presentation.automaticPages < 4,
                      let window = thread.ingestionWindow, window.hasNewer, !window.atLiveHead,
                      let cursor = window.after else { return }
                if presentation.requestedNewerCursor == cursor {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                presentation.requestedNewerCursor = cursor
                presentation.automaticPages += 1
                model.onAction?(.requestNewerPage(thread.summary.id))
            }
            // A bridged window reads as live: its newest rows are shown but
            // not retained, so nothing revises them. A follower asks for the
            // newer page that retains them, backing off an unchanged cursor.
            .task(id: AgentBridgeTrigger(thread: thread.summary.id, cursor: thread.ingestionWindow?.bridgesToHead == true
                ? thread.ingestionWindow?.after : nil, version: thread.ingestionWindow?.version,
                following: positionedPresentation && pagingEnabled && presentation.followingLatest, loading: loading)) {
                guard pagingEnabled, positionedPresentation, presentation.followingLatest, !loading, let window = thread.ingestionWindow, window.bridgesToHead == true,
                      let cursor = window.after else { return }
                if cursor == presentation.requestedBridgeCursor {
                    do { try await Task.sleep(for: .seconds(presentation.bridgeRetryDelay)) } catch { return }
                    presentation.bridgeRetryDelay = min(30, presentation.bridgeRetryDelay * 2)
                } else { presentation.bridgeRetryDelay = 1 }
                presentation.requestedBridgeCursor = cursor
                model.onAction?(.retainBridgedRows(thread.summary.id))
            }
            .task(id: AgentRenderedRevealTrigger(threadID: thread.summary.id, rendered: rendered, count: displayItems.count,
                                                 older: (nearRenderedTop || buildsAhead(rendersNewest) && aheadRenderedTop) && demands("before"),
                                                 newer: (nearRenderedBottom || buildsAhead(rendersNewest) && aheadRenderedBottom) && demands("after"),
                                                 topVisible: renderedTopVisible, bottomVisible: renderedBottomVisible,
                                                 positioned: positionedPresentation && presentation.positionedThread == thread.summary.id,
                                                 rest: restGeneration)) {
                // A range pinned since this update rendered is not this one,
                // and its own update restarts this task: the fallback below
                // must not pin this one back over it.
                guard positionedPresentation, thread.ingestionWindow != nil, presentation.positionedThread == thread.summary.id,
                      renderedRange(of: displayItems) == rendered else { return }
                // A rebuilt fallback range becomes the range, so it does not
                // follow the reader's row from frame to frame.
                if !rendered.isEmpty, presentation.renderedLowerID != nil || presentation.renderedUpperID != nil {
                    let bounds = renderedBounds(displayItems, rendered)
                    if bounds.lower != presentation.renderedLowerID || bounds.upper != presentation.renderedUpperID { pinRenderedRange(displayItems, rendered) }
                }
                // An exposed edge is repaired first, whatever the direction,
                // and without releasing rows the reader may be heading for.
                let repairTop = renderedTopVisible && rendered.lowerBound > 0
                let repairBottom = renderedBottomVisible && !rendersNewest
                let ahead = buildsAhead(rendersNewest)
                let older = repairTop || !repairBottom && (nearRenderedTop || ahead && aheadRenderedTop) && demands("before") && rendered.lowerBound > 0
                // A reader parked above a growing tail keeps a bounded range:
                // head updates add rows the budget releases from the top.
                let overBudget = displayItems[rendered].reduce(0, { $0 + Self.layoutCost($1) }) > Self.renderedCostBudget + Self.renderedCostChunk
                let trimTop = !older && !repairBottom && !nearRenderedTop && rendersNewest && presentation.renderedLowerID != nil && overBudget
                let newer = (nearRenderedBottom || ahead && aheadRenderedBottom) && demands("after") && !rendersNewest
                if !older, !repairBottom, !trimTop, !newer {
                    // A moving reader's releases are capped, and nothing else
                    // releases what they left once no reveal is due (at the
                    // oldest row, say): a reader at rest sheds it without
                    // revealing more.
                    guard overBudget, !rendersNewest, anchorKeeper.scrollAtRest else { return }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled, anchorKeeper.scrollAtRest, renderedRange(of: displayItems) == rendered else { return }
                    revealRetainedRows(displayItems, rendered: rendered, older: !demands("after"), release: true, extend: false)
                    return
                }
                // Building ahead waits for the reader to settle, so a quick
                // next flick does not start behind a frame of row building.
                if !repairTop, !repairBottom, !trimTop, older ? !nearRenderedTop : !nearRenderedBottom {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled, anchorKeeper.scrollAtRest else { return }
                }
                // Let the previous reveal's layout report its new edge, and
                // reveal only while the reason holds: an edge still exposed,
                // or demand toward one still near. The keeper's shift over
                // rows just revealed can cover the edge in the same frame,
                // and SwiftUI then does not restart this task. A search
                // landing, placed from a task of its own, can pin its range
                // meanwhile: a reveal from this one would leave its match
                // outside the rendered rows.
                await Task.yield()
                // Rows revealed above the reader shift it until the keeper sees
                // their layout and UIKit's content grows. Until then the
                // stack's bounds are stale and read as near the top, so each
                // reveal re-ran this task into the next: up to three chunks
                // ahead of UIKit, and SwiftUI then held the last layout's
                // preference until the finger lifted, leaving the reader a
                // chunk (~830 pt) away for the rest of the touch.
                if older {
                    var waited = 0
                    while !anchorKeeper.windowSettled, waited < 60 {
                        try? await Task.sleep(nanoseconds: 16_000_000)
                        guard !Task.isCancelled else { return }
                        waited += 1
                    }
                    #if DEBUG
                    // A keeper that never settles turns this wait into a
                    // reveal a second; the held probe reports any timeout.
                    if waited == 60 { AgentIngestionHeldProbe.revealWaitTimeouts += 1 }
                    if AgentScrollTrace.enabled, waited > 0 {
                        NSLog("TESSERA_V2_TRACE reveal-wait t=%.4f polls=%d settled=%d", CACurrentMediaTime(), waited,
                              anchorKeeper.windowSettled ? 1 : 0)
                    }
                    #endif
                }
                guard !Task.isCancelled, renderedRange(of: displayItems) == rendered, trimTop || (older
                        ? renderedTopVisible || (nearRenderedTop || buildsAhead(rendersNewest) && aheadRenderedTop) && demands("before")
                        : renderedBottomVisible || (nearRenderedBottom || buildsAhead(rendersNewest) && aheadRenderedBottom) && demands("after")) else { return }
                // A repair releases only once over budget: it serves readers
                // without pans (VoiceOver, keyboard), whose reveals must not
                // grow the range back to the whole window.
                revealRetainedRows(displayItems, rendered: rendered, older: older,
                                   release: overBudget || (!repairTop && !repairBottom))
            }
            .onChange(of: AgentViewportPinTrigger(rowID: presentation.visibleRowID, followingLatest: presentation.followingLatest), initial: true) { _, pin in
                reportViewportAnchor(pin, thread: thread, displayItems: displayItems, rendered: rendered)
            }
            .onChange(of: presentation.followingLatest) { _, following in
                if following { anchorKeeper.landedRowID = nil }
                // Only the live head's tail is followed. The bottom of a
                // detached window is history: newer pages reveal in chunks
                // from the reader's rows rather than jumping to their end.
                if following, thread.ingestionWindow?.atLiveHead != false { presentation.renderedLowerID = nil; presentation.renderedUpperID = nil }
                else if following { if !rendered.isEmpty { pinRenderedRange(displayItems, rendered) } }
                // Hold the reader's rows: newer tail rows must not trim the
                // top of the range under a history read.
                else if presentation.renderedLowerID == nil, thread.ingestionWindow != nil, !rendered.isEmpty {
                    presentation.renderedLowerID = displayItems[rendered.lowerBound].id
                }
            }
            // A new send follows the tail. Watch every send, not the drawn
            // bubbles: a send the transcript showed stops drawing one, and
            // that must not pull a reader out of history.
            .onChange(of: thread.outgoingMessages?.last?.id) { previous, next in
                if next != nil && next != previous {
                    presentation.followingLatest = true; presentation.historyDemand = ""; presentation.automaticPages = 0
                }
            }
        }
        }
        .coordinateSpace(name: "agent-transcript")
    }

    private func readingAnchor() -> AgentTranscriptReadingAnchor? {
        if let restoredAnchorID {
            return .init(rowID: restoredAnchorID, fraction: restoredAnchorFraction, gap: restoredAnchorGap)
        }
        guard !presentation.followingLatest else { return nil }
        let held = anchorKeeper.reading(presentation)
        return held.visibleRowID.map { .init(rowID: $0, fraction: held.visibleRowFraction, gap: held.visibleRowGap) }
    }

    /// The body's rendered range, read again from a task to tell whether a
    /// pin changed it since that update.
    private func renderedRange(of items: [TranscriptDisplayItem]) -> Range<Int> {
        heldReaderRange(items) ?? Self.renderedRange(items, lowerID: presentation.renderedLowerID,
            upperID: presentation.renderedUpperID, anchorID: restoredAnchorID ?? presentation.visibleRowID)
    }

    /// A held reader returning into a range that walks back from its end
    /// (no lower bound): rows appended while they were away, or a tail
    /// that starts at their row, leave none above it for their gap. Until
    /// their restore lands and pins it, they get `restoredReaderRange`,
    /// laid out in the first pass. Nil when the walk back already renders
    /// a chunk above their row, for followers, and once positioning has
    /// finished (a follower can supersede a restore and leave its anchor).
    private func heldReaderRange(_ items: [TranscriptDisplayItem]) -> Range<Int>? {
        guard !positionedPresentation, presentation.renderedLowerID == nil, !presentation.followingLatest,
              let id = restoredAnchorID, let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let walk = Self.renderedRange(items, lowerID: nil, upperID: presentation.renderedUpperID, anchorID: id)
        if walk.contains(index), walk.lowerBound == 0
            || items[walk.lowerBound..<index].reduce(0, { $0 + Self.layoutCost($1) }) >= Self.renderedCostChunk {
            return nil
        }
        // Rows the walk already renders below a tall row stay: the reader's
        // place deep inside it needs them under the viewport.
        let range = Self.restoredReaderRange(items, around: index)
        return walk.contains(index) ? range.lowerBound..<max(range.upperBound, walk.upperBound) : range
    }

    /// The range a held reader returns into: half a budget of rows above
    /// their row, for their gap whatever its height, and a whole budget
    /// from it down, as a live tail has below a reader near its top. A
    /// landing's half budget below can be shorter than the viewport, and
    /// the offset then clamps at the bottom under any gap. At most one
    /// and a half budgets, until reveals and releases take over.
    private static func restoredReaderRange(_ items: [TranscriptDisplayItem], around index: Int) -> Range<Int> {
        var lower = index, upper = index, above = 0, below = 0
        while upper < items.count, below < renderedCostBudget { below += layoutCost(items[upper]); upper += 1 }
        while lower > 0, above < renderedCostBudget / 2 { lower -= 1; above += layoutCost(items[lower]) }
        return lower..<upper
    }

    /// A nil upper ID renders through the newest row; both nil is the live
    /// tail. When a bound's row has left the window (eviction, a rolling
    /// head, a collapsed tool run) the budget is rebuilt around the reader's
    /// row, else the surviving bound: a range is never unbounded.
    private static func renderedRange(_ items: [TranscriptDisplayItem], lowerID: String?, upperID: String?,
                                      anchorID: String?) -> Range<Int> {
        func index(_ id: String?) -> Int? { id.flatMap { id in items.firstIndex { $0.id == id } } }
        let lower = index(lowerID), upper = index(upperID).map { $0 + 1 }
        if lowerID == nil || lower != nil, upperID == nil || upper != nil {
            let end = upper ?? items.count
            if let lower { return min(lower, end)..<end }
            var start = end, cost = 0
            while start > 0, cost < renderedCostBudget { start -= 1; cost += layoutCost(items[start]) }
            return start..<end
        }
        guard let center = index(anchorID) ?? lower ?? upper.map({ $0 - 1 }) else {
            return renderedRange(items, lowerID: nil, upperID: nil, anchorID: nil)
        }
        // The reader sees the rows below their top row first.
        var start = center, end = center + 1, cost = layoutCost(items[center])
        while end < items.count, cost < renderedCostBudget / 2 { cost += layoutCost(items[end]); end += 1 }
        while start > 0, cost < renderedCostBudget { start -= 1; cost += layoutCost(items[start]) }
        while end < items.count, cost < renderedCostBudget { cost += layoutCost(items[end]); end += 1 }
        return start..<end
    }

    /// A pan toward older or newer rows. A retained one is not a new
    /// request (`restorePresentation`): it reveals rows only once a gesture
    /// or a page update resumes paging, as it loads pages.
    private func demands(_ direction: String) -> Bool {
        pagingEnabled && presentation.historyDemand == direction
    }

    /// A live-following reader must not pin the old rolling page. Only an
    /// explicit history-reading gesture owns an anchor, and it always names
    /// a row: Core reads no anchor as following, which never trades the live
    /// head for history. A method, not a closure in `liveConversation`'s
    /// modifier chain, which type-checks as one expression.
    private func reportViewportAnchor(_ pin: AgentViewportPinTrigger, thread: AgentThreadSnapshot,
                                      displayItems: [TranscriptDisplayItem], rendered: Range<Int>) {
        guard thread.ingestionWindow != nil else { return }
        let row = pin.followingLatest ? nil : displayItems.first { $0.id == pin.rowID }
            ?? (rendered.isEmpty ? nil : displayItems[rendered.lowerBound])
        let recordID: String?
        switch row?.item {
        case .message(let part): recordID = part.recordID
        case .toolRun(let run): recordID = run.entries.first?.recordID
        case nil: recordID = nil
        }
        model.onAction?(.viewportAnchor(threadID: thread.summary.id, recordID: recordID))
    }

    /// Arrival at rest builds rows ahead; the keeper reads the phase for
    /// animated scrolls UIKit's flags miss.
    private func scrollPhaseChanged(from old: ScrollPhase, to phase: ScrollPhase) {
        anchorKeeper.scrollPhaseIdle = phase == .idle
        // Scrolling by hand re-aims the prompt bar at the reader's place.
        if phase == .interacting { promptReading.release() }
        if phase == .idle, old != .idle { restGeneration &+= 1 }
        model.setDetailScrollActive(phase == .tracking || phase == .interacting || phase == .decelerating,
                                    owner: scrollHoldOwner)
    }

    /// Whole-conversation placement for windowed transcripts with known
    /// positions; others keep the system indicator.
    @ViewBuilder
    private func transcriptIndicator(_ thread: AgentThreadSnapshot, displayRows: AgentTranscriptDisplayRows,
                                     renderedItems: ArraySlice<TranscriptDisplayItem>, rendersNewest: Bool,
                                     height: CGFloat) -> some View {
        if let window = thread.ingestionWindow, let positions = window.positions {
            AgentTranscriptIndicator(keeper: anchorKeeper, positions: positions, displayRows: displayRows,
                atLiveHead: rendersNewest && window.atLiveHead, atOldest: !window.hasOlder,
                windowEpoch: window.epoch, windowVersion: window.version,
                renderedIDs: indicatorProbeRenderedIDs(renderedItems), color: UIColor(T.fgDim))
                .id(thread.summary.id)
                .frame(width: 9, height: height)
                .allowsHitTesting(false)
        }
    }

    /// The rendered rows, for the DEBUG indicator probe only.
    private func indicatorProbeRenderedIDs(_ rows: ArraySlice<TranscriptDisplayItem>) -> [String] {
        #if DEBUG
        AgentTranscriptIndicator.recordsSamples ? rows.map(\.id) : []
        #else
        []
        #endif
    }

    /// Rows are built ahead only for a reader at rest in history. A range
    /// through the newest row is trimmed from the top as the head grows
    /// (`trimTop`), which rows built above it would only fight.
    private func buildsAhead(_ rendersNewest: Bool) -> Bool {
        anchorKeeper.scrollAtRest && !rendersNewest && Self.idleRevealViewports > 0
    }

    /// Extends the rendered range by one cost chunk toward older or newer
    /// rows and releases the far side beyond the budget. Rows within half
    /// the budget past the scroll anchor (the top visible row) are never
    /// released, which covers the viewport even for light rows, and nothing
    /// is released before an anchor exists. Cost only estimates height, so
    /// releases also stay within the measured content past the reveal bands.
    /// The anchor keeper holds the visible row in place.
    /// Without `extend` it only releases, on the side away from `older`.
    private func revealRetainedRows(_ items: [TranscriptDisplayItem], rendered: Range<Int>, older: Bool, release: Bool,
                                    extend: Bool = true) {
        var lower = rendered.lowerBound, upper = rendered.upperBound, added = 0
        let anchor = presentation.visibleRowID.flatMap { id in items[rendered].firstIndex { $0.id == id } }
        let renderedCost = items[rendered].reduce(0) { $0 + Self.layoutCost($1) }
        if extend, older {
            while lower > 0, added < Self.renderedCostChunk { lower -= 1; added += Self.layoutCost(items[lower]) }
        } else if extend {
            while upper < items.count, added < Self.renderedCostChunk { added += Self.layoutCost(items[upper]); upper += 1 }
        }
        if release, let anchor, let bounds = anchorKeeper.bounds, anchorKeeper.viewportHeight > 0, renderedCost > 0 {
            var total = renderedCost + added
            var keep = anchor, kept = 0
            let pointsPerCost = bounds.height / CGFloat(renderedCost)
            // Releases stop a viewport past the reveal bands (three above,
            // four below the screen), so a release never re-arms a reveal.
            var spare = older ? bounds.maxY - anchorKeeper.viewportHeight * 5 : -bounds.minY - anchorKeeper.viewportHeight * 4
            // Rows built ahead at rest can leave many past the far band. A
            // moving reader's reveal releases about two chunks of them, and
            // always at least one row: tearing rows down also costs frames,
            // but a single row costlier than the allowance must not block
            // every release. The rest go at rest.
            var releasable = anchorKeeper.scrollAtRest ? Int.max : 2 * Self.renderedCostChunk
            if older {
                while keep < upper - 1, kept < Self.renderedCostBudget / 2 { kept += Self.layoutCost(items[keep]); keep += 1 }
                while upper - 1 > keep, total > Self.renderedCostBudget {
                    let cost = Self.layoutCost(items[upper - 1])
                    spare -= CGFloat(cost) * pointsPerCost
                    guard spare >= 0, releasable > 0 else { break }
                    releasable -= cost
                    upper -= 1; total -= cost
                }
            } else {
                while keep > lower, kept < Self.renderedCostBudget / 2 { kept += Self.layoutCost(items[keep]); keep -= 1 }
                while lower < keep, total > Self.renderedCostBudget {
                    let cost = Self.layoutCost(items[lower])
                    spare -= CGFloat(cost) * pointsPerCost
                    guard spare >= 0, releasable > 0 else { break }
                    releasable -= cost
                    total -= cost; lower += 1
                }
            }
        }
        guard lower < upper, extend || lower..<upper != rendered else { return }
        #if DEBUG
        if lower < rendered.lowerBound, AgentIngestionHeldProbe.markerIndex != nil, let scroll = anchorKeeper.scroll,
           scroll.isTracking || scroll.isDragging {
            AgentIngestionHeldProbe.prepends += 1
        }
        if AgentScrollTrace.enabled {
            NSLog("TESSERA_V2_TRACE reveal t=%.4f older=%d release=%d from=%ld..%ld to=%ld..%ld", CACurrentMediaTime(), older ? 1 : 0,
                  release ? 1 : 0, rendered.lowerBound, rendered.upperBound, lower, upper)
        }
        #endif
        pinRenderedRange(items, lower..<upper)
    }

    /// A range around a landed row: half the budget from it down, for
    /// reading on, then rows above it, for scrolling back.
    private static func renderedRange(_ items: [TranscriptDisplayItem], around index: Int) -> Range<Int> {
        var lower = index, upper = index + 1, cost = layoutCost(items[index])
        while upper < items.count, cost < renderedCostBudget / 2 { cost += layoutCost(items[upper]); upper += 1 }
        while lower > 0, cost < renderedCostBudget { lower -= 1; cost += layoutCost(items[lower]) }
        while upper < items.count, cost < renderedCostBudget { cost += layoutCost(items[upper]); upper += 1 }
        return lower..<upper
    }

    private static func holdsRecord(_ item: AgentTranscriptItem, _ recordID: String) -> Bool {
        switch item {
        case .message(let part): part.recordID == recordID
        case .toolRun(let run): run.entries.contains { $0.recordID == recordID }
        }
    }

    /// Through-the-newest (a nil upper ID) exists only at the live head; a
    /// detached window's newer pages are revealed, never appended.
    private func pinRenderedRange(_ items: [TranscriptDisplayItem], _ range: Range<Int>) {
        (presentation.renderedLowerID, presentation.renderedUpperID) = renderedBounds(items, range)
    }

    private func renderedBounds(_ items: [TranscriptDisplayItem], _ range: Range<Int>) -> (lower: String, upper: String?) {
        let throughNewest = range.upperBound == items.count && model.selectedThreadForDetail?.ingestionWindow?.atLiveHead != false
        return (items[range.lowerBound].id, throughNewest ? nil : items[range.upperBound - 1].id)
    }

    /// Estimated eager layout cost of one row: a fixed view cost plus the
    /// text it lays out. A collapsed tool run shows only its summary;
    /// expanded entries are rows of their own.
    private static func layoutCost(_ row: TranscriptDisplayItem) -> Int {
        guard case .message(let part) = row.item else { return 400 }
        return 400 + min(20_000, part.blocks.reduce(0) { total, block in
            switch block {
            case .text(let text), .queuedMessage(let text), .systemEvent(let text): total + text.utf8.count
            // Collapsed cards lay out a label and at most a one-line preview.
            case .thinking, .compactSummary: total + 200
            case .shellCommand(let command, let output, _, _): total + command.utf8.count + min(800, output?.utf8.count ?? 0)
            case .workflow(let title): total + 200 + title.utf8.count
            case .toolCall(let name, let preview, _): total + 200 + name.utf8.count + min(400, preview.utf8.count)
            case .toolResult(let preview, _, _): total + 200 + min(400, preview.utf8.count)
            case .edit(let path, _): total + 200 + (path?.utf8.count ?? 0)
            default: total + 200
            }
        })
    }

    @ViewBuilder
    private func returnToLatestFooter(_ thread: AgentThreadSnapshot) -> some View {
        // Keep a content margin above the composer for this control, while
        // glass mode lets scrolling glyphs draw through its surrounding space.
        // A match still being read can be given up for the newest page.
        let landing = model.searchLanding?.threadID == thread.summary.id && model.loadingTranscriptThreads.contains(thread.summary.id)
        if landing || !presentation.followingLatest || thread.ingestionWindow?.atLiveHead == false || model.ingestionCapacityThreads.contains(thread.summary.id) {
            HStack {
                Spacer(minLength: 0)
                Button {
                    #if DEBUG
                    NSLog("[AgentChat] return-to-latest atHead=%@ loading=%@", String(describing: thread.ingestionWindow?.atLiveHead),
                        String(model.loadingTranscriptThreads.contains(thread.summary.id)))
                    #endif
                    presentation.followingLatest = true
                    presentation.historyDemand = ""; presentation.automaticPages = 0
                    presentation.historyDemandGeneration += 1
                    promptReading.release()
                    model.onAction?(.returnToLatest(thread.summary.id))
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.body.weight(.medium)).foregroundStyle(T.fg)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .background {
                    if floatsOverTranscript { Color.clear.modifier(AgentThreadChromeSurface(shape: Circle())) }
                    else { Circle().fill(T.panelBg).overlay(Circle().stroke(T.border, lineWidth: 1)) }
                }
                .disabled(!landing && model.loadingTranscriptThreads.contains(thread.summary.id))
                .accessibilityIdentifier("agent-center-v2-return-to-latest")
                .accessibilityLabel("Return to Latest")
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background { if !floatsOverTranscript { T.panelBg } }
            .stackBoundary()
        }
    }

    private func modeColor(_ mode: AgentPermissionMode) -> Color? {
        switch mode {
        case .plan: return T.accent
        case .auto: return T.amber
        case .defaultMode, .readOnly, .unavailable: return nil
        }
    }

    /// tmux's window ID is no window number, so only the pane shows, in
    /// tmux's own `%21` syntax.
    private func location(for binding: AgentTerminalBinding) -> String {
        var values = [binding.transport.rawValue]
        values.append(binding.tmuxSession ?? binding.liveSessionID.uuidString)
        if let pane = binding.paneID { values.append("pane " + (pane.hasPrefix("%") ? pane : "%" + pane)) }
        return values.joined(separator: " · ")
    }

}

/// A thread's composer, or why it has none. Below the transcript in the
/// stack and in two columns; on the hinge in laptop pose, where sending also
/// puts the keyboard away so the composer docks and the list comes back.
struct AgentThreadComposerSlot: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let thread: AgentThreadSnapshot
    let isCompact: Bool
    @Environment(\.duoDeckPlacement) private var deckPlacement
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?

    var body: some View {
        Group {
            if AgentThreadBarPolicy.showsComposer(thread) {
                AgentComposerView(model: model, thread: thread, isCompact: isCompact)
            } else {
                Text("Replies need this agent running in a connected terminal.")
                    .tesseraSansScaled(size: 10.5)
                    .foregroundStyle(T.fgDim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, isCompact ? 16 : 22)
                    .padding(.vertical, 12)
                    .background {
                        if (appearance?.chromeMaterial ?? .highestSupported) == .solid { T.panelBg }
                        else { Color.clear.modifier(AgentThreadChromeSurface(shape: RoundedRectangle(cornerRadius: 12))) }
                    }
                    .overlay(alignment: .top) {
                        if (appearance?.chromeMaterial ?? .highestSupported) == .solid { Rectangle().fill(T.border).frame(height: 1) }
                    }
                    .stackBoundary()
            }
        }
        .onChange(of: model.pendingSends[thread.summary.id] != nil) { _, sending in
            if sending, deckPlacement?.keyboardUp == true { AgentComposerView.hideKeyboard() }
        }
    }
}

/// The reading viewport is inset by real chrome layout, while scroll drawing
/// may reach the pane's edges. Compact navigation lives in the top safe area.
struct AgentThreadPaneClip: Shape {
    var topInset: CGFloat
    var bottomInset: CGFloat = 0

    static func bottomUnderlap(floating: Bool, paneBottomInset: CGFloat, containerBottomInset: CGFloat,
                               transcriptBottomUnderlap: CGFloat) -> CGFloat {
        guard floating else { return 0 }
        // Keyboard overlap is not drawing room. Laptop's measured composer deck
        // still bounds its own extension, including while the keyboard is up.
        let containerUnderlap = paneBottomInset > containerBottomInset + 1 ? 0 : containerBottomInset
        return max(transcriptBottomUnderlap, containerUnderlap)
    }

    func path(in rect: CGRect) -> Path {
        let top = max(0, topInset)
        return Path(CGRect(x: rect.minX, y: rect.minY - top, width: rect.width,
                           height: rect.height + top + max(0, bottomInset)))
    }
}

enum AgentThreadTopEdge { case none, soft }

/// The clear top inset the transcript scrolls under the header with. On iOS 26
/// it is a safe-area *bar*: only a bar draws the scroll edge effect, so a plain
/// inset let transcript text run straight through the title in regular
/// layouts (the compact navigation bar drew its own). Liquid Glass shows its
/// edge there (`AgentThreadDetailView.topScrollEdge`). Frosted draws its own
/// header surface over the bar, and solid has no underlap, so its bar is
/// empty. Availability is stable for the mounted reader, and changing
/// material only changes values, preserving the scroll view's identity.
private struct AgentThreadTopUnderlap: ViewModifier {
    let height: CGFloat
    let edge: AgentThreadTopEdge

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .scrollEdgeEffectStyle(edge == .soft ? .soft : nil, for: .top)
                .safeAreaBar(edge: .top, spacing: 0) { Color.clear.frame(height: height).allowsHitTesting(false) }
        } else {
            content
                .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: height).allowsHitTesting(false) }
        }
    }
}

private struct AgentThreadNavigationMaterial: ViewModifier {
    let material: ChromeMaterial
    let isEnabled: Bool
    let isRail: Bool
    @Environment(\.designTokens) private var T

    func body(content: Content) -> some View {
        content
            .toolbarBackground(T.panelBg, for: .navigationBar)
            .toolbarBackgroundVisibility(isRail ? .hidden : isEnabled ? (material == .solid ? .visible : .hidden) : .automatic,
                                        for: .navigationBar)
            .stackBoundary()
    }
}

/// A laptop screen's title. With the shell's switcher (the sections and the
/// screen's own entries) it gains ⌄ and opens it; without one it is a label.
struct AgentLaptopTitle: View {
    let title: Text
    var status: String? = nil
    @Environment(\.duoOpenSwitcher) private var openSwitcher
    @Environment(\.designTokens) private var T

    var body: some View {
        let label = title
            .tesseraSansScaled(size: 14, weight: .medium)
            .foregroundStyle(T.fg)
            .lineLimit(1)
        if let openSwitcher {
            Button { openSwitcher() } label: {
                HStack(spacing: 6) {
                    label
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(T.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(status.map { title + Text(verbatim: ", " + $0) } ?? title)
            .accessibilityIdentifier("agent-center-v2-laptop-title")
        } else {
            label
                .frame(minHeight: 44)
                .accessibilityLabel(status.map { title + Text(verbatim: ", " + $0) } ?? title)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

private struct AgentPresentationPageIdentity: Equatable {
    let cursor: String?
    let after: String?
    let version: UInt64?
}

private struct AgentPromptScanTrigger: Equatable {
    let thread: AgentThreadID
    let opened: Bool
}

private struct AgentSearchLandingAttempt: Equatable {
    let landing: AgentCenterV2PresentationModel.SearchLanding?
    let restored: Bool
    let loading: Bool
    let version: UInt64?
    let rows: Int
}

private struct AgentTranscriptReadingAnchor {
    let rowID: String
    let fraction: CGFloat?
    let gap: CGFloat?
}

private struct AgentViewportPinTrigger: Equatable {
    let rowID: String?
    let followingLatest: Bool
}

private struct AgentChatFollowTrigger: Equatable {
    let thread: AgentThreadID
    /// `AgentFollowInputs` changes, collapsed per frame.
    let inputs: Int
}

/// What the follow pass reads: the transcript's layout and the follow state.
private struct AgentFollowInputs: Equatable {
    let content: CGSize
    let viewport: CGSize
    /// Watched only until the thread is positioned: later scrolls without a
    /// pan (VoiceOver, keyboard) must not re-run the follow.
    let landing: Bool?
    let following: Bool
    let atLiveHead: Bool
    let tail: String?
}

/// The follow task's id may change only once per frame, and one frame can
/// change its inputs several times: a detail opened in a navigation stack lays
/// out under a large-title bar, then again under its inline one, and the
/// positioning the follow pass ends with lands a prompt card, which stops
/// following. Every change reaches the task as one bump on the next turn of
/// the main queue; the task reads the current state when it runs.
private final class AgentFollowPulse {
    private var inputs: AgentFollowInputs?
    private var pending = false

    func note(_ next: AgentFollowInputs, bump: @escaping () -> Void) {
        guard next != inputs else { return }
        inputs = next
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            self?.pending = false
            bump()
        }
    }
}

private struct AgentBridgeTrigger: Equatable {
    let thread: AgentThreadID
    let cursor: String?
    let version: UInt64?
    let following: Bool
    let loading: Bool
}

private struct AgentHistoryLoadTrigger: Equatable {
    let threadID: AgentThreadID
    let cursor: String?
    let nearEdge: Bool
    let loading: Bool
    let positioned: Bool
    let demandGeneration: Int
    let renderedEdge: Int
}

/// Which thread is open and whether its window is at the live head.
private struct AgentWindowPlacement: Equatable {
    let thread: AgentThreadID
    let atLiveHead: Bool?
}

private struct AgentRenderedRevealTrigger: Equatable {
    let threadID: AgentThreadID
    let rendered: Range<Int>
    let count: Int
    let older: Bool
    let newer: Bool
    let topVisible: Bool
    let bottomVisible: Bool
    let positioned: Bool
    /// A new rest re-runs the task, which then builds rows ahead.
    let rest: Int
}

/// Only this native layer updates on a scroll frame. No Observable/State
/// writes, transcript invalidation, delegate replacement or extra row probes.
private struct AgentTranscriptIndicator: UIViewRepresentable {
    let keeper: AgentTranscriptAnchorKeeper
    let positions: AgentTranscriptRecordPositions
    let displayRows: AgentTranscriptDisplayRows
    let atLiveHead: Bool
    /// The window holds the conversation's first record: its first row is
    /// the top of the track, whatever records before it show no row.
    let atOldest: Bool
    let windowEpoch: String
    let windowVersion: UInt64
    let renderedIDs: [String]
    let color: UIColor
    #if DEBUG
    static let recordsSamples = ProcessInfo.processInfo.environment["TESSERA_AGENT_SCROLL_INDICATOR_PROBE"] == "1"
    #endif

    func makeUIView(context: Context) -> IndicatorView { IndicatorView() }
    func updateUIView(_ view: IndicatorView, context: Context) {
        view.configure(self)
    }
    static func dismantleUIView(_ view: IndicatorView, coordinator: ()) { view.detach() }

    final class IndicatorView: UIView {
        private let capsule = CALayer()
        private weak var keeper: AgentTranscriptAnchorKeeper?
        private var positions: AgentTranscriptRecordPositions?
        private var displayRows: AgentTranscriptDisplayRows?
        private var windowEpoch: String?
        private var windowVersion: UInt64?
        private var rows: [String: (position: UInt64, next: UInt64?)] = [:]
        /// The first row's position once the window reaches the oldest record.
        private var firstRowPosition: UInt64?
        private var atOldest = false
        private var atLiveHead = false
        private var tailJustExposed = false
        private var tailApproachHeight: CGFloat = 0
        private var hasPlacement = false
        /// The thumb on screen, its reader's latest direction of motion and
        /// offset (net of the keeper's compensation): placement follows the
        /// reader rather than every frame's measurement.
        private var shownFraction: Double?
        private var motionDirection = 0
        /// Motion against `motionDirection` since it was last confirmed: a
        /// slow drag moves under half a point a frame and still turns it.
        private var reverseTravel = 0.0
        private var previousOffset: Double?
        /// The reader was put somewhere (Return to latest, a landing, a
        /// restore): the thumb goes where they are until they scroll again.
        private var landed = false
        private var seenLanding = 0
        private var link: CADisplayLink?
        private var lastActive: CFTimeInterval = 0
        #if DEBUG
        private let recordsSamples = AgentTranscriptIndicator.recordsSamples
        private var samples = 0
        private var settledError = 0.0
        private var reversals = 0
        private var unjustified = 0
        private var largestJump = 0.0
        private var previous: (fraction: Double, offset: Double, slope: Double)?
        private var version: UInt64?
        private var pages = 0
        private var rendered: [String] = []
        private var renders = 0
        private var reveals = 0
        private var releases = 0
        private var olderMotion = 0.0
        private var newerMotion = 0.0
        private var missingFrames = 0
        #endif

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            capsule.cornerRadius = 1.5
            capsule.opacity = 0
            layer.addSublayer(capsule)
            #if DEBUG
            if recordsSamples {
                isAccessibilityElement = true
                accessibilityIdentifier = "agent-transcript-indicator-summary"
                accessibilityLabel = "scroll indicator samples"
                publishSummary()
            }
            #endif
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ input: AgentTranscriptIndicator) {
            keeper = input.keeper
            keeper?.indicatorNeedsTick = { [weak self] in self?.wake() }
            if displayRows !== input.displayRows || windowEpoch != input.windowEpoch || windowVersion != input.windowVersion {
                positions = input.positions
                displayRows = input.displayRows
                windowEpoch = input.windowEpoch
                windowVersion = input.windowVersion
                let items = input.displayRows.items
                let resolved = input.positions.resolving(input.displayRows.recordIDs)
                // A repeated row ID keeps its first row rather than trapping.
                rows = Dictionary(items.indices.compactMap { index in
                    guard let position = resolved[index] else { return nil }
                    return (items[index].id, (position, index + 1 < resolved.count ? resolved[index + 1] : nil))
                }, uniquingKeysWith: { first, _ in first })
                firstRowPosition = resolved.lazy.compactMap { $0 }.first
            }
            atOldest = input.atOldest
            if !atLiveHead, input.atLiveHead { tailJustExposed = true }
            atLiveHead = input.atLiveHead
            capsule.backgroundColor = input.color.cgColor
            #if DEBUG
            if recordsSamples {
                if let version, version != input.windowVersion { pages += 1 }
                version = input.windowVersion
                if !rendered.isEmpty, rendered != input.renderedIDs {
                    renders += 1
                    let old = Set(rendered), new = Set(input.renderedIDs)
                    if !new.isSubset(of: old) { reveals += 1 }
                    if !old.isSubset(of: new) { releases += 1 }
                }
                rendered = input.renderedIDs
            }
            #endif
            wake()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { detach() } else { wake() }
        }
        func detach() {
            link?.invalidate(); link = nil
            // The weak callback is replaced by the next configure. An old
            // view disappearing must not clear a replacement's callback.
        }
        private func wake() {
            guard window != nil, link == nil else { return }
            let target = TickTarget(); target.owner = self
            let link = CADisplayLink(target: target, selector: #selector(TickTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        private final class TickTarget: NSObject {
            weak var owner: IndicatorView?
            @objc func tick(_ link: CADisplayLink) {
                guard let owner else { link.invalidate(); return }
                owner.tick(link.timestamp)
            }
        }
        private func tick(_ now: CFTimeInterval) {
            guard let keeper, let scroll = keeper.scroll, let positions else {
                link?.invalidate(); link = nil; return
            }
            // Keyboard and VoiceOver pages animate without UIKit's flags.
            let active = !keeper.scrollAtRest
            if active { lastActive = now }
            if keeper.indicatorLandings != seenLanding { seenLanding = keeper.indicatorLandings; landed = true }
            if active { landed = false }
            let inset = scroll.adjustedContentInset
            let bottom = max(-inset.top, scroll.contentSize.height + inset.bottom - scroll.bounds.height)
            if let frame = keeper.indicatorFrame(in: self), let row = rows[frame.id] {
                // Records before the first row (session metadata, say) show
                // nothing: at the oldest record the first row starts the track.
                let oldest = atOldest ? max(positions.oldest, min(firstRowPosition ?? positions.oldest, positions.newest)) : positions.oldest
                let placed = AgentTranscriptScrollPosition.fraction(position: row.position, next: row.next,
                    rowFraction: frame.fraction, oldest: oldest, newest: positions.newest)
                let distanceToTail = max(0, bottom - scroll.contentOffset.y)
                if tailJustExposed {
                    // A final reveal below an unchanged reader must not
                    // suddenly enable a nonzero tail correction. Start the
                    // approach here, reaching 1 only with subsequent motion.
                    tailApproachHeight = hasPlacement && !keeper.pinsBottom
                        ? min(bounds.height, distanceToTail) : bounds.height
                    tailJustExposed = false
                } else if tailApproachHeight == 0, distanceToTail > 0 {
                    tailApproachHeight = min(bounds.height, distanceToTail)
                }
                if keeper.pinsBottom, tailApproachHeight == 0 {
                    tailApproachHeight = bounds.height
                }
                // Never over more than there is to scroll: a transcript under
                // two viewports tall would otherwise start the approach above
                // its own top, and its top would not read 0.
                let approach = min(tailApproachHeight, max(1, bottom + inset.top))
                let target = atLiveHead ? AgentTranscriptScrollPosition.includingTail(placed,
                    distanceToTail: Double(distanceToTail), viewportHeight: Double(approach)) : placed
                hasPlacement = true
                let offset = Double(scroll.contentOffset.y - keeper.indicatorCompensation)
                let motion = previousOffset.map { offset - $0 } ?? 0
                previousOffset = offset
                if motion != 0 {
                    let sign = motion > 0 ? 1 : -1
                    if sign == motionDirection { reverseTravel = 0 }
                    else {
                        reverseTravel += abs(motion)
                        if motionDirection == 0 || abs(motion) > 0.5 || reverseTravel > 2 { motionDirection = sign; reverseTravel = 0 }
                    }
                }
                let rowSlope = positions.newest > oldest && frame.height > 0
                    ? Double((row.next ?? row.position) >= row.position ? (row.next ?? row.position) - row.position : 0)
                        / Double(positions.newest - oldest) / Double(frame.height) : 0
                let tailSlope = atLiveHead && distanceToTail < approach && approach > 0
                    ? 1 / Double(approach) : 0
                // A hidden thumb has nothing on screen to keep continuous:
                // it appears where the reader is. A shown one follows them.
                let visible = capsule.opacity > 0
                if !visible || landed { motionDirection = abs(motion) > 0.5 ? (motion > 0 ? 1 : -1) : 0; reverseTravel = 0 }
                let fraction = (visible && !landed ? shownFraction : nil).map {
                    AgentTranscriptScrollPosition.follow(shown: $0, target: target, direction: motionDirection,
                                                         motion: motion, slope: rowSlope + tailSlope)
                } ?? target
                shownFraction = fraction
                #if DEBUG
                if AgentScrollTrace.enabled, active {
                    NSLog("TESSERA_V2_TRACE thumb t=%.4f f=%.6f placed=%.6f row=%@ rf=%.4f fh=%.1f y=%.1f comp=%.1f %@ target=%.6f", now, fraction, placed,
                          AgentScrollTrace.id(frame.id), frame.fraction, frame.height, scroll.contentOffset.y, keeper.indicatorCompensation, keeper.indicatorTrace, target)
                }
                #endif
                let length = min(40, max(0, bounds.height - 8))
                CATransaction.begin(); CATransaction.setDisableActions(true)
                capsule.frame = CGRect(x: bounds.width - 6, y: 4 + CGFloat(fraction) * max(0, bounds.height - 8 - length), width: 3, height: length)
                capsule.opacity = opacity(at: now)
                CATransaction.commit()
                #if DEBUG
                if recordsSamples {
                    let currentSlope = rowSlope + tailSlope
                    // The thumb's last visible place: by then it has caught
                    // up with the reader, or it was left behind.
                    if visible, capsule.opacity == 0 { settledError = max(settledError, abs(fraction - target)) }
                    // A hidden thumb's placement is not seen: it reappears
                    // where the reader is, so only visible steps count. A
                    // landing moves it with the reader by design.
                    if let previous, visible, !landed, active || now < lastActive + 1.3 {
                        let delta = fraction - previous.fraction
                        let distance = offset - previous.offset
                        largestJump = max(largestJump, abs(delta))
                        if abs(delta) > 0.0005,
                           (abs(distance) > 0.5 && delta * distance < 0 || delta * Double(keeper.indicatorMotionDirection) < 0) {
                            reversals += 1
                        }
                        if abs(delta) > abs(distance) * max(currentSlope, previous.slope) + 0.002 { unjustified += 1 }
                        if distance < -0.5 { olderMotion += max(0, -delta) }
                        if distance > 0.5 { newerMotion += max(0, delta) }
                    }
                    previous = (fraction, offset, currentSlope)
                    if active { samples += 1 }
                }
                #endif
            } else {
                // No row to place it by: keep fading where it is.
                CATransaction.begin(); CATransaction.setDisableActions(true)
                capsule.opacity = opacity(at: now)
                CATransaction.commit()
                #if DEBUG
                if recordsSamples, active { missingFrames += 1; previous = nil }
                #endif
            }
            if !active, now > lastActive + 1.3 {
                link?.invalidate(); link = nil
                #if DEBUG
                if recordsSamples { publishSummary() }
                #endif
            }
        }
        private func opacity(at now: CFTimeInterval) -> Float {
            lastActive > 0 ? Float(max(0, min(1, (lastActive + 1.25 - now) / 0.25))) : 0
        }
        #if DEBUG
        private func publishSummary() {
            accessibilityValue = "settled=\(settledError);samples=\(samples);reversals=\(reversals);unjustified=\(unjustified);maxJump=\(largestJump);pages=\(pages);renders=\(renders);reveals=\(reveals);releases=\(releases);older=\(olderMotion);newer=\(newerMotion);missing=\(missingFrames)"
        }
        #endif
    }
}

private struct AgentTranscriptOwnsGapKey: LayoutValueKey {
    static let defaultValue = false
}

/// A copy footer already measures the space up to the next sibling. Other
/// rows still need a gap, including the original gaps around tail sentinels.
struct AgentTranscriptStackLayout: Layout {
    static let rowGap: CGFloat = 7
    static var layoutProperties: LayoutProperties { VStackLayout.layoutProperties }

    struct Cache {
        var width: CGFloat?
        var sizes: [CGSize] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(width: proposal.width, subviews: subviews, cache: &cache)
        let gaps = subviews.dropLast().reduce(CGFloat.zero) { $0 + gap(after: $1) }
        return CGSize(width: cache.sizes.map(\.width).max() ?? 0,
                      height: cache.sizes.reduce(gaps) { $0 + $1.height })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if cache.width != proposal.width || cache.sizes.count != subviews.count {
            measure(width: proposal.width, subviews: subviews, cache: &cache)
        }
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        var y = bounds.minY
        for (subview, size) in zip(subviews, cache.sizes) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: childProposal)
            y += size.height + gap(after: subview)
        }
    }

    private func measure(width: CGFloat?, subviews: Subviews, cache: inout Cache) {
        cache.width = width
        let proposal = ProposedViewSize(width: width, height: nil)
        cache.sizes = subviews.map { $0.sizeThatFits(proposal) }
    }

    private func gap(after subview: LayoutSubview) -> CGFloat {
        subview[AgentTranscriptOwnsGapKey.self] ? 0 : Self.rowGap
    }
}

struct AgentTranscriptAnchorFrame: Equatable {
    let id: String
    /// In the bottom-aligned agent-rows frame, where the keeper holds it.
    let minY: CGFloat
    /// Content height at layout time, excluding the inter-row gap.
    var height: CGFloat = 0
    /// From the row stack's origin, the origin of the keeper's `bounds`. In
    /// agent-rows a short transcript's rows sit lower by the viewport's
    /// spare height.
    let top: CGFloat
    var hasCopyFooter = false
}

/// One committed layout of the cost-bounded row stack. All coordinates are
/// content-relative, so ordinary scrolling does not publish a new layout.
struct AgentWindowLayout: Equatable {
    var rows: [AgentTranscriptAnchorFrame] = []
    var height: CGFloat?

    func survivor(in next: Self, visible: Range<CGFloat>) -> (old: AgentTranscriptAnchorFrame, new: AgentTranscriptAnchorFrame)? {
        for row in rows where row.minY < visible.upperBound && row.minY + row.height > visible.lowerBound {
            if let match = next.rows.first(where: { $0.id == row.id }) { return (row, match) }
        }
        return nil
    }
}

private struct AgentWindowExtraRow: View {
    let id: String
    var body: some View {
        GeometryReader { geometry in
            let frame = AgentTranscriptAnchorFrame(id: id, minY: geometry.frame(in: .named("agent-rows")).minY,
                height: geometry.size.height, top: geometry.frame(in: .named("agent-row-stack")).minY)
            Color.clear.preference(key: AgentWindowLayoutPreference.self, value: .init(rows: [frame]))
        }
    }
}

private struct AgentWindowLayoutPreference: PreferenceKey {
    static let defaultValue = AgentWindowLayout()
    static func reduce(value: inout AgentWindowLayout, nextValue: () -> AgentWindowLayout) {
        let next = nextValue()
        value.rows.append(contentsOf: next.rows)
        if let height = next.height { value.height = height }
    }
}

private struct AgentTranscriptAnchorPreference: PreferenceKey {
    static let defaultValue: AgentTranscriptAnchorFrame? = nil
    static func reduce(value: inout AgentTranscriptAnchorFrame?, nextValue: () -> AgentTranscriptAnchorFrame?) {
        value = value ?? nextValue()
    }
}

/// The frame of the row `AgentTranscriptAnchorKeeper.see` says the reader
/// is on, when that is not the scroll position's row. Measured from the row
/// stack's origin, the transcript bounds' own: in the bottom-aligned
/// `agent-rows` space a short transcript's rows move with the viewport's
/// height, which a container can change twice in one frame.
private struct AgentTranscriptReadingFramePreference: PreferenceKey {
    static let defaultValue: AgentTranscriptAnchorFrame? = nil
    static func reduce(value: inout AgentTranscriptAnchorFrame?, nextValue: () -> AgentTranscriptAnchorFrame?) {
        value = value ?? nextValue()
    }
}

#if DEBUG
/// Per-frame scroll trace for stutter rigs (DEBUG env TESSERA_AGENT_SCROLL_TRACE=1):
/// display-link frames, the keeper's offset moves and rendered-range reveals,
/// all on the CACurrentMediaTime clock.
enum AgentScrollTrace {
    static let enabled = ProcessInfo.processInfo.environment["TESSERA_AGENT_SCROLL_TRACE"] == "1"
    static func id(_ value: String?) -> String { value.map { String(UInt32(truncatingIfNeeded: $0.hashValue), radix: 36) } ?? "-" }
}
#endif

/// Keeps the reader's top visible row at the same screen position when
/// layout above it changes. The row reports its content-space position,
/// which scrolling never changes, so any movement is layout above it.
/// A reader following the live tail is held at the bottom instead.
final class AgentTranscriptAnchorKeeper {
    private(set) weak var scroll: UIScrollView?
    /// SwiftUI's scroll phase is idle: no animated scroll (a keyboard or
    /// VoiceOver page, a scroll-to) is under way, which UIKit's flags miss.
    var scrollPhaseIdle = true {
        didSet { if scrollPhaseIdle != oldValue { indicatorNeedsTick?() } }
    }
    /// No finger, trackpad, deceleration or scroll animation moves the
    /// transcript now.
    var scrollAtRest: Bool {
        guard let scroll else { return scrollPhaseIdle }
        return scrollPhaseIdle && !scroll.isTracking && !scroll.isDragging && !scroll.isDecelerating
    }
    /// Counts the times the reader was put somewhere rather than scrolled:
    /// the indicator then follows them instead of its last direction.
    private(set) var indicatorLandings = 0
    private func noteLanding() {
        indicatorLandings &+= 1
        indicatorNeedsTick?()
    }
    private var last: AgentTranscriptAnchorFrame?
    private var windowLayout = AgentWindowLayout()
    // Capture before SwiftUI edits the eager stack. A suffix eviction can
    // already have clamped the native offset by the time preferences arrive.
    private var windowEdit: (first: String, offset: CGFloat, pan: CGFloat?)?
    private var remainingWindowShift: CGFloat = 0
    private var offsetBeforeSizing: CGFloat?
    private var nativeClamp: (height: CGFloat, previousY: CGFloat)?

    private func clearWindowEdit() {
        windowEdit = nil
        remainingWindowShift = 0
        nativeClamp = nil
    }

    private func translation(_ scroll: UIScrollView) -> CGFloat? {
        let pan = scroll.panGestureRecognizer
        guard pan.state == .began || pan.state == .changed else { return nil }
        return pan.translation(in: scroll.window).y
    }

    /// The last rendered window edit is observed and fully corrected: no new
    /// first row awaits its layout, no correction awaits the content size.
    /// Content still short of the layout is the deferral's own test
    /// (`finishWindowShift`); taller content never holds a reveal back.
    var windowSettled: Bool {
        guard let scroll else { return true }
        if windowEdit != nil || abs(remainingWindowShift) > 0.5 { return false }
        if let height = windowLayout.height, scroll.contentSize.height < height - 1 { return false }
        return true
    }

    var holdsWindowPlace: Bool {
        !pinsBottom || scroll?.isTracking == true || scroll?.isDragging == true || scroll?.isDecelerating == true
    }

    func willRender(first: String?, positioned: Bool) {
        #if DEBUG
        if AgentScrollTrace.enabled {
            NSLog("TESSERA_V2_TRACE render t=%.4f first=%@ layoutFirst=%@ y=%.1f remaining=%.1f", CACurrentMediaTime(),
                  AgentScrollTrace.id(first), AgentScrollTrace.id(windowLayout.rows.first?.id), scroll?.contentOffset.y ?? -1, remainingWindowShift)
        }
        #endif
        guard let first else { windowLayout = .init(); clearWindowEdit(); return }
        guard positioned, let scroll, !windowLayout.rows.isEmpty, holdsWindowPlace else { clearWindowEdit(); return }
        guard first != windowLayout.rows.first?.id else { windowEdit = nil; return }
        if windowEdit?.first != first {
            windowEdit = (first, scroll.contentOffset.y + remainingWindowShift, translation(scroll))
        }
    }

    func observeWindow(_ layout: AgentWindowLayout, positioned: Bool) {
        #if DEBUG
        if AgentScrollTrace.enabled {
            NSLog("TESSERA_V2_TRACE observe t=%.4f h=%.1f rows=%d first=%@ prevH=%.1f prevFirst=%@ edit=%@ y=%.1f remaining=%.1f nativeH=%.1f",
                  CACurrentMediaTime(), layout.height ?? -1, layout.rows.count, AgentScrollTrace.id(layout.rows.first?.id),
                  windowLayout.height ?? -1, AgentScrollTrace.id(windowLayout.rows.first?.id), AgentScrollTrace.id(windowEdit?.first),
                  scroll?.contentOffset.y ?? -1, remainingWindowShift, scroll?.contentSize.height ?? -1)
        }
        #endif
        // Preferences can temporarily reduce to their default when the tree
        // changes. willRender and reset clear a genuinely empty or new thread.
        guard let height = layout.height, !layout.rows.isEmpty else { return }
        let previous = windowLayout
        windowLayout = layout
        let edit = windowEdit
        windowEdit = nil
        guard positioned, let scroll, !previous.rows.isEmpty else {
            clearWindowEdit()
            return
        }
        if !holdsWindowPlace {
            clearWindowEdit()
            pinBottom()
            return
        }
        let inset = scroll.adjustedContentInset
        var baseline = scroll.contentOffset.y + remainingWindowShift
        if let clamp = nativeClamp, abs(clamp.height - height) <= 1, abs(scroll.contentOffset.y - Self.maximumOffset(scroll)) <= 0.5 {
            baseline = max(baseline, clamp.previousY)
        }
        nativeClamp = nil
        if let edit, edit.first == layout.rows.first?.id {
            if let oldPan = edit.pan, let pan = translation(scroll) {
                baseline = edit.offset - (pan - oldPan)
            } else if scrollAtRest {
                baseline = edit.offset
            } else if edit.offset > Self.maximumOffset(scroll), abs(baseline - Self.maximumOffset(scroll)) < 0.5 {
                baseline = edit.offset
            }
        }
        let top = baseline + inset.top, bottom = baseline + scroll.bounds.height - inset.bottom
        guard bottom > top, let row = previous.survivor(in: layout, visible: top..<bottom) else {
            #if DEBUG
            if AgentScrollTrace.enabled {
                NSLog("TESSERA_V2_TRACE observe-nosurvivor t=%.4f top=%.1f bottom=%.1f prevRows=%.1f..%.1f dropped=%.1f",
                      CACurrentMediaTime(), top, bottom, previous.rows.first?.minY ?? -1,
                      (previous.rows.last.map { $0.minY + $0.height }) ?? -1, remainingWindowShift)
            }
            #endif
            remainingWindowShift = 0
            return
        }
        let delta = row.new.minY - row.old.minY
        #if DEBUG
        if AgentScrollTrace.enabled, delta == 0 {
            NSLog("TESSERA_V2_TRACE observe-zero t=%.4f row=%@ baseline=%.1f", CACurrentMediaTime(), AgentScrollTrace.id(row.old.id), baseline)
        }
        #endif
        guard delta != 0 || remainingWindowShift != 0 || abs(baseline - scroll.contentOffset.y) > 0.5 else { return }
        let newBottom = max(-inset.top, height + inset.bottom - scroll.bounds.height)
        let target = min(newBottom, max(-inset.top, baseline + delta))
        remainingWindowShift = target - scroll.contentOffset.y
        #if DEBUG
        if AgentScrollTrace.enabled {
            NSLog("TESSERA_V2_TRACE window t=%.4f row=%@ delta=%.1f y=%.1f target=%.1f h=%.1f nativeH=%.1f",
                  CACurrentMediaTime(), AgentScrollTrace.id(row.old.id), delta, scroll.contentOffset.y, target, height, scroll.contentSize.height)
        }
        #endif
        finishWindowShift(scroll)
    }

    private func finishWindowShift(_ scroll: UIScrollView) {
        guard abs(remainingWindowShift) > 0.5 else { remainingWindowShift = 0; return }
        let y = scroll.contentOffset.y
        // SwiftUI publishes the rows' new positions before UIKit's content
        // grows, but it moves them on screen only with that size. A partial
        // move to the old limit would show for a frame as a jump; the whole
        // correction waits for the size notification instead.
        if remainingWindowShift > 0, y + remainingWindowShift > Self.maximumOffset(scroll) + 0.5,
           let h = windowLayout.height, scroll.contentSize.height < h - 1 { return }
        defer {
            // Once this layout is in UIKit, any distance still outside its
            // limits is unreachable. Never spend it on a later head update.
            if let h = windowLayout.height, abs(h - scroll.contentSize.height) <= 1 { remainingWindowShift = 0 }
        }
        // A bounce or a second clamp cannot turn a pending positive
        // correction into a move in the opposite direction.
        let next = remainingWindowShift > 0
            ? min(y + remainingWindowShift, max(y, Self.maximumOffset(scroll)))
            : max(y + remainingWindowShift, min(y, -scroll.adjustedContentInset.top))
        guard abs(next - y) > 0.5 else { return }
        remainingWindowShift -= next - y
        move(scroll, to: next)
    }
    private var observations: [NSKeyValueObservation] = []
    /// Latest row-stack frame in viewport coordinates and viewport height.
    /// Plain storage: reveals read them without invalidating the view.
    var bounds: CGRect?
    var viewportHeight: CGFloat = 0
    /// Following the live tail. Content growth, rows released above and
    /// viewport resizes re-pin the bottom from the scroll view's own size
    /// observers, in the layout pass that changed them. A scroll requested
    /// after the next update drew at least one frame at the stale offset.
    /// Starting to follow at rest is Return to latest (or opening at the
    /// end), not the reader scrolling there.
    var pinsBottom = false {
        didSet {
            if pinsBottom, !oldValue, scroll != nil, scrollAtRest { noteLanding() }
        }
    }

    /// A pin skipped under a finger or fling, retried once it settles.
    private var pendingPin: CADisplayLink?
    /// A landing skipped under a finger, asked again once it lifts.
    private var landingRetry: (() -> Void)?

    /// The row a prompt landing put the reader on, until they scroll, return
    /// to the latest or the window moves them into history.
    var landedRowID: String?
    /// The rendered rows on screen, top first. Plain storage, like `bounds`.
    static let visibilityThreshold = 0.01
    var nativeVisibleRows: [String] = []
    private var copyFrames: [String: AgentTranscriptAnchorFrame] = [:]
    private var visibleRowIDs: [String] = []
    #if DEBUG
    var readingProbeRowID: String? { visibleRowIDs.first }
    var indicatorMotionDirection = 0
    var traceAnchor: (id: String, top: CGFloat)? { last.map { ($0.id, $0.top) } }
    #endif
    /// The scroll position's row once it was on screen. A row it names that
    /// never was is a restore still on its way, not a reader gone elsewhere.
    private var shownRowID: String?
    /// The frame of the row `see` named, measured like `last`.
    var readingFrame: AgentTranscriptAnchorFrame?
    /// UIKit reads the existing row-stack probe's origin in the indicator's
    /// reading region. It follows native offsets immediately, including the
    /// keeper's compensation, without waiting for SwiftUI preferences.
    weak var rowStackView: UIView?
    var indicatorNeedsTick: (() -> Void)?
    private(set) var indicatorCompensation: CGFloat = 0

    func indicatorFrame(in view: UIView) -> (id: String, fraction: Double, height: CGFloat)? {
        guard let rowStackView else { return nil }
        let origin = view.convert(.zero, from: rowStackView).y
        let frames = [last, readingFrame].compactMap { $0 }.filter { $0.height > 0 }
        // Both measurements already exist for anchoring. Prefer the frame
        // covering the reading top; the visible-row callback can trail KVO.
        let gap = AgentTranscriptStackLayout.rowGap
        let frame = frames.filter { origin + $0.top <= 0 && origin + $0.top + $0.height + gap > 0 }.max { $0.top < $1.top }
            ?? frames.first { $0.id == visibleRowIDs.first }
            ?? frames.max { $0.top < $1.top }
        guard let frame else { return nil }
        #if DEBUG
        if AgentScrollTrace.enabled {
            indicatorTrace = String(format: "src=%@ origin=%.1f top=%.1f", frame.id == last?.id ? "anchor" : "reading", origin, frame.top)
        }
        #endif
        return (frame.id, Double(-(origin + frame.top) / (frame.height + gap)), frame.height + gap)
    }
    #if DEBUG
    var indicatorTrace = ""
    #endif

    func reset() {
        last = nil; bounds = nil; landingRetry = nil; landedRowID = nil
        windowLayout = .init(); clearWindowEdit()
        nativeVisibleRows = []; copyFrames.removeAll()
        visibleRowIDs = []; shownRowID = nil; readingFrame = nil
    }

    func recordCopyFrames(_ rows: [AgentTranscriptAnchorFrame]) {
        copyFrames.removeAll(keepingCapacity: true)
        for row in rows where row.hasCopyFooter { copyFrames[row.id] = row }
    }

    func changedViewportRows() -> [String]? {
        var rows = nativeVisibleRows
        // SwiftUI sees the enlarged touch target. Once only its trailing gap
        // is visible, advance the reading and prompt positions to the next row.
        if let id = rows.first, let row = copyFrames[id], let bounds, viewportHeight > 0 {
            let bottom = bounds.minY + row.top + row.height
            if bottom < min(row.height, viewportHeight) * CGFloat(Self.visibilityThreshold) {
                rows.removeFirst()
            }
        }
        return rows == visibleRowIDs ? nil : rows
    }

    /// Takes the rendered rows on screen and returns the row the reader is
    /// on when the scroll position names another, which must then report
    /// its frame (`readingFrame`) for `reading` to save how far into it
    /// they are.
    func see(_ rows: [String], scrollRow: String?) -> String? {
        visibleRowIDs = rows
        if let scrollRow, rows.contains(scrollRow) { shownRowID = scrollRow }
        let reader = readerRowID(scrollRow: scrollRow)
        // The anchor already measures `reader` when it is scrollRow. Do not
        // move the probe to the top row for the indicator: the probe's row is
        // view state, and changing it per row crossed re-renders the transcript.
        return reader == scrollRow ? nil : reader
    }

    /// The scroll position names the row the reader last panned to, even
    /// from before Return to latest. A landing, VoiceOver or a keyboard
    /// moved them since without it: the rows on screen say where they are.
    /// None yet (no layout, no height) keeps it.
    private func readerRowID(scrollRow: String?) -> String? {
        let shown = visibleRowIDs
        if let landedRowID, shown.isEmpty || shown.contains(landedRowID) { return landedRowID }
        if let top = shown.first, scrollRow.map({ $0 == shownRowID && !onScreen($0, shown: shown) }) ?? true { return top }
        return scrollRow
    }

    func attach(_ found: UIScrollView?) {
        guard found !== scroll else { return }
        scroll = found; observations = []
        clearWindowEdit()
        guard let found else { return }
        observations = [
            found.observe(\.contentSize, options: [.old, .new, .prior]) { [weak self] scroll, change in
                guard let self else { return }
                if change.isPrior {
                    self.offsetBeforeSizing = scroll.contentOffset.y + self.remainingWindowShift
                    return
                }
                if let old = change.oldValue, let new = change.newValue, new != old {
                    #if DEBUG
                    if AgentScrollTrace.enabled {
                        NSLog("TESSERA_V2_TRACE size t=%.4f oldH=%.1f newH=%.1f y=%.1f", CACurrentMediaTime(),
                              old.height, new.height, scroll.contentOffset.y)
                    }
                    #endif
                    if new.height < old.height, let previous = self.offsetBeforeSizing,
                       previous > Self.maximumOffset(scroll), abs((self.windowLayout.height ?? -1) - new.height) > 1 {
                        self.nativeClamp = (new.height, previous)
                    }
                    self.finishWindowShift(scroll)
                    self.pinBottom()
                }
                self.offsetBeforeSizing = nil
                self.indicatorNeedsTick?()
            },
            // Bounds also carry the offset; only a size change re-pins.
            found.observe(\.bounds, options: [.old, .new]) { [weak self] scroll, change in
                if change.oldValue?.size != change.newValue?.size {
                    self?.finishWindowShift(scroll)
                    self?.pinBottom()
                }
                self?.indicatorNeedsTick?()
            },
        ]
        pinBottom()
        indicatorNeedsTick?()
    }

    /// Never moves content under the reader's finger. A fling finishes
    /// first unless the reader asked for the end (`stoppingScroll`): a
    /// thread switch or Return to latest.
    func pinBottom(stoppingScroll: Bool = false) {
        guard pinsBottom, let scroll else { return }
        if scroll.isTracking || (scroll.isDecelerating && !stoppingScroll) { pinWhenSettled(); return }
        clearWindowEdit()
        let bottom = Self.maximumOffset(scroll)
        guard abs(scroll.contentOffset.y - bottom) > 0.5 else { return }
        move(scroll, to: bottom, endingFling: true)
    }

    /// Moves the viewport, and `bounds` with it: until layout reports again,
    /// a landing converts with the frame at the new offset. Only the
    /// animated setter ends a fling; assignment lets one carry on from the
    /// new offset.
    private func move(_ scroll: UIScrollView, to y: CGFloat, endingFling: Bool = false) {
        #if DEBUG
        if AgentScrollTrace.enabled {
            NSLog("TESSERA_V2_TRACE move t=%.4f from=%.1f to=%.1f ending=%d decel=%d track=%d", CACurrentMediaTime(),
                  scroll.contentOffset.y, y, endingFling ? 1 : 0, scroll.isDecelerating ? 1 : 0, scroll.isTracking ? 1 : 0)
        }
        #endif
        indicatorCompensation += y - scroll.contentOffset.y
        bounds = bounds?.offsetBy(dx: 0, dy: scroll.contentOffset.y - y)
        let offset = CGPoint(x: scroll.contentOffset.x, y: y)
        if endingFling, scroll.isDecelerating { scroll.setContentOffset(offset, animated: false) }
        else { scroll.contentOffset = offset }
    }

    private func pinWhenSettled() {
        guard pendingPin == nil else { return }
        let link = CADisplayLink(target: AgentTranscriptPinTick(self), selector: #selector(AgentTranscriptPinTick.tick(_:)))
        link.add(to: .main, forMode: .common)
        pendingPin = link
    }

    fileprivate func settledTick() {
        guard let scroll, pinsBottom || landingRetry != nil else { pendingPin?.invalidate(); pendingPin = nil; return }
        guard !scroll.isTracking, !scroll.isDecelerating else { return }
        pendingPin?.invalidate(); pendingPin = nil
        if let retry = landingRetry {
            // A landing decided again moves the reader itself; if it no
            // longer lands, the pin it held back still applies.
            landingRetry = nil
            retry()
            DispatchQueue.main.async { [weak self] in self?.pinBottom() }
            return
        }
        pinBottom()
    }

    private static func maximumOffset(_ scroll: UIScrollView) -> CGFloat {
        let inset = scroll.adjustedContentInset
        return max(-inset.top, scroll.contentSize.height + inset.bottom - scroll.bounds.height)
    }

    /// The reading state with how far into its top row the reader sits.
    func reading(_ presentation: AgentThreadPresentationState) -> AgentThreadPresentationState {
        var held = presentation
        held.visibleRowFraction = nil
        held.visibleRowGap = nil
        if !held.followingLatest { held.visibleRowID = readerRowID(scrollRow: held.visibleRowID) }
        guard !held.followingLatest, let id = held.visibleRowID,
              let frame = [last, readingFrame].lazy.compactMap({ $0 }).first(where: { $0.id == id }),
              frame.height > 0, let bounds else { return held }
        // `bounds` is the row stack in viewport space, so this is the row's
        // top below the viewport's: negative once the reader is inside it.
        let rowTop = bounds.minY + frame.top
        if rowTop > 0 {
            // The row starts below the viewport's top, the rows before it
            // showing. Older rows paged in above keep the scroll position's
            // row, so that gap can be several rows tall. It is theirs, so it
            // is kept in points: a fraction of this row would scale it with
            // a reply that grew while hidden.
            held.visibleRowFraction = 0
            held.visibleRowGap = viewportHeight > 0 ? min(rowTop, viewportHeight) : rowTop
        } else {
            held.visibleRowFraction = min(1, -rowTop / frame.height)
        }
        return held
    }

    /// The scroll position's row reports its frame on every layout, so its
    /// own frame says whether it is on screen; visibility can trail a frame.
    private func onScreen(_ id: String, shown: [String]) -> Bool {
        guard let last, last.id == id, let bounds else { return shown.contains(id) }
        let rowTop = bounds.minY + last.top
        return rowTop + last.height > 0 && rowTop < viewportHeight
    }

    /// Puts the viewport top `margin` above a row-stack position and stops
    /// following. Never under the reader's finger: then `retry` runs once
    /// the finger lifts and any fling ends.
    func land(atRowY y: CGFloat, margin: CGFloat, retry: @escaping () -> Void = {}) -> Bool {
        guard let scroll, let bounds else { return false }
        guard !scroll.isTracking else {
            landingRetry = retry
            pinWhenSettled()
            return false
        }
        landingRetry = nil
        clearWindowEdit()
        pinsBottom = false
        pendingPin?.invalidate(); pendingPin = nil
        let top = scroll.contentOffset.y + bounds.minY + y - margin
        move(scroll, to: min(Self.maximumOffset(scroll), max(-scroll.adjustedContentInset.top, top)), endingFling: true)
        noteLanding()
        return true
    }

    /// Puts the viewport top `fraction` of the way into a laid-out row, in
    /// the row's current height, or `gap` points above its top, at once.
    /// False leaves the landing to `scrollTo`.
    func scroll(into id: String, fraction: CGFloat, gap: CGFloat = 0) -> Bool {
        guard let scroll, let last, last.id == id, last.height > 0, let bounds else { return false }
        clearWindowEdit()
        let rowTop = scroll.contentOffset.y + bounds.minY + last.top
        move(scroll, to: min(Self.maximumOffset(scroll), max(-scroll.adjustedContentInset.top, rowTop + fraction * last.height - gap)))
        noteLanding()
        return true
    }

    func observe(_ frame: AgentTranscriptAnchorFrame?, adjust: Bool) {
        #if DEBUG
        if adjust, AgentScrollTrace.enabled, let scroll {
            NSLog("TESSERA_V2_TRACE anchor t=%.4f old=%@ new=%@ oldY=%.1f newY=%.1f y=%.1f max=%.1f",
                  CACurrentMediaTime(), AgentScrollTrace.id(last?.id), AgentScrollTrace.id(frame?.id),
                  last?.minY ?? .nan, frame?.minY ?? .nan, scroll.contentOffset.y, Self.maximumOffset(scroll))
        }
        #endif
        defer { last = frame }
        guard adjust, let frame, let last, frame.id == last.id, frame.minY != last.minY, let scroll else { return }
        // Layout moved the same row. A new row ID is the reader scrolling
        // (VoiceOver, the status bar, a keyboard): never pull that back.
        if pinsBottom { pinBottom(); return }
        // Held in range: a viewport growing over short content moves the
        // row by more than there is left to scroll.
        move(scroll, to: min(Self.maximumOffset(scroll),
                             max(-scroll.adjustedContentInset.top, scroll.contentOffset.y + frame.minY - last.minY)))
    }
}

/// Breaks the display link's strong reference to its target.
private final class AgentTranscriptPinTick: NSObject {
    private weak var keeper: AgentTranscriptAnchorKeeper?
    init(_ keeper: AgentTranscriptAnchorKeeper) { self.keeper = keeper }
    @objc func tick(_ link: CADisplayLink) {
        guard let keeper else { link.invalidate(); return }
        keeper.settledTick()
    }
}

private struct AgentTranscriptBounds: Equatable {
    let thread: AgentThreadID
    let frame: CGRect
}

private struct AgentTranscriptBoundsPreference: PreferenceKey {
    static let defaultValue: AgentTranscriptBounds? = nil
    static func reduce(value: inout AgentTranscriptBounds?, nextValue: () -> AgentTranscriptBounds?) {
        if let next = nextValue() { value = next }
    }
}

/// A prompt card's frame in the row stack's scroll-invariant space.
struct AgentPromptCardFrame: Equatable {
    let token: AgentActionToken
    let frame: CGRect
}

/// The newest (lowest) card wins: older prompts stay in the transcript.
struct AgentPromptCardPreference: PreferenceKey {
    static let defaultValue: AgentPromptCardFrame? = nil
    static func reduce(value: inout AgentPromptCardFrame?, nextValue: () -> AgentPromptCardFrame?) {
        guard let next = nextValue() else { return }
        if value.map({ next.frame.minY >= $0.frame.minY }) ?? true { value = next }
    }
}

/// Pinned to the bottom, a question taller than the transcript keeps its
/// title and first answers above the viewport: the laptop's upper half has
/// about 240 pt for it. Such a question lands once at its own top instead.
/// A card that fits is decided too, so a keyboard shrinking the viewport
/// later never pulls a typing reader up to it.
/// A landing with how often one that waited under a finger was asked again,
/// so the finger lifting decides it anew even when nothing else changed.
private struct AgentPromptLandingAttempt: Equatable {
    let landing: AgentPromptLanding?
    let attempt: Int
}

struct AgentPromptLanding: Equatable {
    static let margin: CGFloat = 8

    let token: AgentActionToken
    /// The row-stack position to land at; nil when the card fits.
    let rowY: CGFloat?

    static func decide(
        _ card: AgentPromptCardFrame?, decided: AgentActionToken?, waiting: Bool, following: Bool,
        positioned: Bool, viewportHeight: CGFloat
    ) -> AgentPromptLanding? {
        guard waiting, following, positioned, let card, card.token != decided,
              card.frame.height > 0, viewportHeight > 0 else { return nil }
        let lands = card.frame.height > viewportHeight - 2 * margin
        return AgentPromptLanding(token: card.token, rowY: lands ? card.frame.minY : nil)
    }
}

private struct AgentTranscriptTailPreference: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let next = nextValue() { value = next }
    }
}

/// The same translation contract is used by UIKit for direct and indirect
/// scrolling. Accumulate sub-threshold movement; a new gesture rearms paging.
struct AgentTranscriptPanDemand {
    private var lastTranslation: CGFloat = 0
    private var emitted = false
    mutating func update(state: UIGestureRecognizer.State, translation: CGFloat) -> (direction: String, began: Bool)? {
        if state == .began { lastTranslation = 0; emitted = false }
        guard state == .began || state == .changed else {
            lastTranslation = 0; emitted = false; return nil
        }
        let delta = translation - lastTranslation
        guard abs(delta) > 2 else { return nil }
        let value = (delta < 0 ? "after" : "before", !emitted)
        lastTranslation = translation; emitted = true
        return value
    }
}

/// Observes the native scroll pan, which already accepts touch, trackpad and
/// discrete wheel input. No competing recognizer or delegate replacement. The
/// display link is diagnostic-only; normal history demand is event-driven.
private struct AgentTranscriptScrollProbe: UIViewRepresentable {
    var anchorKeeper: AgentTranscriptAnchorKeeper
    var onDemand: (String, Bool) -> Void
    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView(); view.onDemand = onDemand; view.anchorKeeper = anchorKeeper; return view
    }
    func updateUIView(_ view: ProbeView, context: Context) {
        view.onDemand = onDemand; view.anchorKeeper = anchorKeeper; view.configure()
    }
    static func dismantleUIView(_ view: ProbeView, coordinator: ()) { view.detach() }

    final class ProbeView: UIView {
        private var link: CADisplayLink?
        private weak var scroll: UIScrollView?
        private var lastTick: CFTimeInterval?
        private var started: CFTimeInterval = 0
        private var ticks = 0
        private var maximumGap: Double = 0
        private var gapsOver50 = 0
        private var gapsOver34 = 0
        #if DEBUG
        // Input shape per gesture, for comparing touch with trackpad: pan
        // events (a trackpad's momentum may arrive as events), whether the
        // pan had no touches (indirect scroll), and frames spent tracking
        // versus decelerating.
        private var panEvents = 0
        private var indirect = false
        private var trackingTicks = 0
        private var deceleratingTicks = 0
        #endif
        var onDemand: ((String, Bool) -> Void)?
        private var demand = AgentTranscriptPanDemand()
        weak var anchorKeeper: AgentTranscriptAnchorKeeper?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            configure()
        }

        func detach() {
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(panned(_:)))
            scroll = nil; link?.invalidate(); link = nil; lastTick = nil
            demand = AgentTranscriptPanDemand()
        }

        @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
            anchorKeeper?.indicatorNeedsTick?()
            #if DEBUG
            if AgentScrollTrace.enabled {
                NSLog("TESSERA_V2_TRACE pan t=%.4f state=%ld touches=%ld dy=%.1f vy=%.1f", CACurrentMediaTime(),
                      recognizer.state.rawValue, recognizer.numberOfTouches,
                      recognizer.translation(in: window).y, recognizer.velocity(in: window).y)
            }
            if recognizer.state == .began {
                anchorKeeper?.indicatorMotionDirection = 0
                indirect = recognizer.numberOfTouches == 0
                // A pan during an earlier gesture's fling joins its span.
                if lastTick == nil { panEvents = 0; trackingTicks = 0; deceleratingTicks = 0 }
            }
            panEvents += 1
            #endif
            if let value = demand.update(state: recognizer.state, translation: recognizer.translation(in: scroll).y) {
                #if DEBUG
                anchorKeeper?.indicatorMotionDirection = value.direction == "before" ? -1 : 1
                #endif
                onDemand?(value.direction, value.began)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            configure()
        }

        func configure() {
            guard window != nil else { detach(); return }
            var ancestor = superview
            var found: UIScrollView?
            while let view = ancestor {
                if let candidate = view as? UIScrollView { found = candidate; break }
                ancestor = view.superview
            }
            if found !== scroll {
                detach(); scroll = found
                scroll?.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
            }
            anchorKeeper?.attach(found)
            anchorKeeper?.rowStackView = self
            guard window != nil, DiagnosticLogStore.isVerboseEnabled else {
                link?.invalidate(); link = nil; lastTick = nil
                return
            }
            guard link == nil else { return }
            let target = Target()
            target.owner = self
            let displayLink = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
            displayLink.add(to: .main, forMode: .common)
            link = displayLink
        }

        fileprivate func tick(_ link: CADisplayLink) {
            guard DiagnosticLogStore.isVerboseEnabled else {
                configure()
                return
            }
            guard let scroll else { return }
            let now = link.timestamp
            let active = scroll.isTracking || scroll.isDragging || scroll.isDecelerating
            if let previous = lastTick {
                let gap = (now - previous) * 1_000
                maximumGap = max(maximumGap, gap)
                if gap > 50 { gapsOver50 += 1 }
                if gap > 34 { gapsOver34 += 1 }
                ticks += 1
                if !active {
                    DiagnosticLogStore.appendAgentCenter("v2-scroll frames=\(ticks) durationMs=\(Int((now - started) * 1_000)) maxFrameGapMs=\(Int(maximumGap)) gapsOver50ms=\(gapsOver50)")
                    #if DEBUG
                    // The diagnostic store is rate limited; benchmarks read every gesture.
                    NSLog("TESSERA_V2_SCROLL frames=%ld durationMs=%ld maxFrameGapMs=%ld gapsOver50ms=%ld gapsOver34ms=%ld panEvents=%ld indirect=%ld trackingFrames=%ld deceleratingFrames=%ld",
                          ticks, Int((now - started) * 1_000), Int(maximumGap), gapsOver50, gapsOver34,
                          panEvents, indirect ? 1 : 0, trackingTicks, deceleratingTicks)
                    #endif
                    lastTick = nil
                    return
                }
            } else if active {
                started = now; ticks = 0; maximumGap = 0; gapsOver50 = 0; gapsOver34 = 0
            }
            #if DEBUG
            if scroll.isTracking { trackingTicks += 1 } else if scroll.isDecelerating { deceleratingTicks += 1 }
            if AgentScrollTrace.enabled, active || lastTick != nil {
                let origin = convert(CGPoint.zero, to: nil).y
                let anchor = anchorKeeper?.traceAnchor
                NSLog("TESSERA_V2_TRACE frame t=%.4f y=%.1f h=%.1f origin=%.1f anchor=%@ top=%.1f comp=%.1f track=%d decel=%d pans=%ld",
                      now, scroll.contentOffset.y, scroll.contentSize.height, origin, AgentScrollTrace.id(anchor?.id), anchor?.top ?? .nan,
                      anchorKeeper?.indicatorCompensation ?? 0, scroll.isTracking ? 1 : 0, scroll.isDecelerating ? 1 : 0, panEvents)
            }
            #endif
            if active { lastTick = now }
        }
    }

    private final class Target: NSObject {
        weak var owner: ProbeView?
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.tick(link)
        }
    }
}

private struct AgentTranscriptLoadingGlyph: View {
    let loading: Bool
    @State private var visible = false

    var body: some View {
        ProgressView().controlSize(.small).opacity(visible ? 1 : 0)
            .accessibilityLabel("Loading messages")
            .accessibilityHidden(!visible)
            .task(id: loading) {
                visible = false
                guard loading else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                visible = true
            }
    }
}

private struct TranscriptDisplayItem: Identifiable {
    let id: String
    let item: AgentTranscriptItem

    var hasCopyFooter: Bool {
        if case .message(let part) = item { return part.copyText != nil }
        return false
    }
}

private final class AgentTranscriptDisplayRows {
    let items: [TranscriptDisplayItem]
    lazy var recordIDs = items.map { row -> String? in
        switch row.item {
        case .message(let part): return part.recordID
        case .toolRun(let run): return run.entries.first?.recordID
        }
    }

    init(_ items: [TranscriptDisplayItem]) { self.items = items }
}

/// View-owned memoization. Visibility and geometry updates reuse the projection.
private final class AgentTranscriptDisplayRowsCache {
    private var grouped: [AgentTranscriptItem] = []
    private var toolAnchors: [String: String] = [:]
    private var expanded: Set<String> = []
    private var displayRows = AgentTranscriptDisplayRows([])

    func rows(_ items: [AgentTranscriptItem], toolAnchors: [String: String], expanded: Set<String>) -> AgentTranscriptDisplayRows {
        guard grouped != items || self.toolAnchors != toolAnchors || self.expanded != expanded else { return displayRows }
        grouped = items
        self.toolAnchors = toolAnchors
        self.expanded = expanded
        var usedKeys: Set<String> = []
        displayRows = AgentTranscriptDisplayRows(items.flatMap { item in
            let candidate: String
            if case .toolRun(let run) = item {
                candidate = run.entries.lazy.compactMap { toolAnchors[$0.id] }.first ?? item.id
            } else { candidate = item.id }
            let key = usedKeys.insert(candidate).inserted ? candidate : item.id
            let header = TranscriptDisplayItem(id: key, item: item)
            guard case .toolRun(let run) = item,
                  run.entries.contains(where: { expanded.contains($0.id) }) else { return [header] }
            // Top-level child keys keep the reader anchored as a run grows.
            return [header] + run.entries.map { entry in
                TranscriptDisplayItem(id: "agent-tool-detail:\(entry.id)", item: .message(.init(
                    recordID: entry.recordID, role: entry.role, displayTime: entry.displayTime,
                    blocks: [entry.block], firstBlockIndex: entry.blockIndex
                )))
            }
        })
        return displayRows
    }
}

private extension AgentPermissionMode {
    var label: String {
        switch self {
        case .defaultMode: return "default mode"
        case .plan: return "plan mode"
        case .auto: return "auto mode"
        case .readOnly: return "read only"
        case .unavailable: return "mode unavailable"
        }
    }
}

struct AgentCenterV2FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .greatestFiniteMagnitude
        var point = CGPoint.zero
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = Self.size(of: view, within: width)
            if point.x + size.width > width, point.x > 0 { point.x = 0; point.y += rowHeight + spacing; rowHeight = 0 }
            point.x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? point.x, height: point.y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var point = bounds.origin
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = Self.size(of: view, within: bounds.width)
            if point.x + size.width > bounds.maxX, point.x > bounds.minX { point.x = bounds.minX; point.y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: point, proposal: ProposedViewSize(size))
            point.x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }

    /// A child keeps its single-line width when that fits a row. One wider
    /// than the row, such as Codex's "Yes, and don't ask again for commands
    /// that start with `npm test -- billing`" on a phone, wraps to the row
    /// instead of running past the card's edge.
    private static func size(of view: LayoutSubview, within width: CGFloat) -> CGSize {
        let ideal = view.sizeThatFits(.unspecified)
        guard ideal.width > width else { return ideal }
        return view.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }
}

/// Center an uncompressed title when it fits between symmetric action insets.
/// Otherwise give it the full space between the glyph and trailing actions,
/// as the solid header does. Actions retain their 44 pt hit targets.
struct AgentThreadHeaderLayout: Layout {
    static func titleFrame(width: CGFloat, glyphWidth: CGFloat, actionsWidth: CGFloat, titleWidth: CGFloat) -> CGRect {
        let inset = max(glyphWidth, actionsWidth) + 9
        if titleWidth <= max(0, width - 2 * inset) {
            return CGRect(x: (width - titleWidth) / 2, y: 0, width: titleWidth, height: 0)
        }
        let leading = glyphWidth + 9
        return CGRect(x: leading, y: 0, width: min(titleWidth, max(0, width - leading - actionsWidth - 9)), height: 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: proposal.width ?? sizes.reduce(18) { $0 + $1.width },
                      height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let glyph = subviews[0].sizeThatFits(.unspecified)
        let title = subviews[1].sizeThatFits(.unspecified)
        let actions = subviews[2].sizeThatFits(.unspecified)
        let frame = Self.titleFrame(width: bounds.width, glyphWidth: glyph.width,
                                    actionsWidth: actions.width, titleWidth: title.width)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(glyph))
        subviews[1].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: frame.width, height: bounds.height))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(actions))
    }
}

enum AgentOutgoingPresentation {
    static func label(_ status: AgentOutgoingMessage.Status, provider: String, text: String) -> String {
        switch status {
        case .sending: String(localized: "Sending…")
        case .queueing: String(localized: "Queueing…")
        case .awaitingReceipt:
            AgentTextInsertion.shellCommand(provider: provider, text: text) != nil
                ? String(localized: "Running command…") : String(localized: "Sent · waiting for transcript…")
        case .observed: String(localized: "Sent · matching transcript observed")
        case .sentUnconfirmed: String(localized: "Sent · transcript receipt unavailable")
        case .unconfirmed: String(localized: "Receipt unconfirmed · check terminal before retrying")
        }
    }
}

private struct AgentInfoSheetChrome: ViewModifier {
    var onClose: () -> Void
    func body(content: Content) -> some View {
        NavigationStack {
            content.navigationTitle("Info").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        SheetCloseButton(action: onClose).accessibilityIdentifier("agent-center-v2-info-close")
                    }
                }.stackBoundary()
        }
    }
}
