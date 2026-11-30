import SwiftUI
import TesseraCore

@MainActor
struct DocumentReviewView<Content: View>: View {
    @Bindable var model: DocumentReviewModel
    var title: String
    var sessionID: UUID? = nil
    var agentCenterOverride: Bool? = nil
    var fixtureAgents: [ChangesetAgentChoice]? = nil
    var fixtureSend: (@Sendable (String, UUID) async throws -> Void)? = nil
    var mode: Binding<Bool>? = nil
    var retryPage: () -> Void = {}
    var tabActions: AnyView? = nil
    @ViewBuilder var content: (Bool) -> Content
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(SessionRegistry.self) private var sessions: SessionRegistry?
    @Environment(AgentCenterV2Coordinator.self) private var coordinator: AgentCenterV2Coordinator?
    @Environment(\.designTokens) private var T
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.artifactBrowserChromeTopInset) private var browserChromeInset
    /// Mirrors the composer field's focus; the composer owns the real `FocusState`.
    @State private var composerFocus = false
    /// Earlier reviews' comments start folded away each time the list appears.
    @State private var showsEarlier = false
    @State private var commentCard = ReviewCommentCardState()
    /// The review this view last set up, flushed when another page's replaces it.
    @State private var shownModel: DocumentReviewModel?
    @State private var prepared: DocumentReviewDocument?
    @State private var preparedRecipient: String?
    @State private var sendError: String?
    @State private var harnessSendPrepared = false
    @State private var cachedPreviewDocument: DocumentReviewDocument?
    @State private var cachedPreview = ""
    @State private var previewFailure: String?
    @State private var cachedCopyReady = false
    private var available: Bool {
        #if DEBUG
        if let enabled = model.harnessAgentCenter { return enabled }
        #endif
        return agentCenterOverride ?? appearance.agentCenterEnabled
    }
    private var enabled: Bool { available && model.commentMode }
    private var directory: ReviewBytes { ReviewBytes(model.resource.path.map { ($0.text as NSString).deletingLastPathComponent } ?? "/") }
    private var agents: [ChangesetAgentChoice] {
        #if DEBUG
        if let agents = model.harnessAgents { return agents }
        #endif
        if let fixtureAgents { return fixtureAgents }
        guard available, let presentation = coordinator?.presentation else { return [] }
        return presentation.listSnapshot.threads.compactMap { summary in
            guard summary.id.hostID.uuidString == model.hostID,
                  let thread = presentation.threadSnapshots[summary.id], thread.conversationEnded != true,
                  thread.binding?.capabilities.contains(.send) == true else { return nil }
            return .init(id: ChangesetAgentChoice.identity(summary.id), title: summary.title, detail: summary.providerName,
                cwd: presentation.threadFilesDirectories[summary.id].map { ReviewBytes($0.path) } ?? {
                    guard let binding = thread.binding, !binding.hasCurrentTmuxTarget,
                          let path = sessions?.session(for: binding.liveSessionID)?.session.terminalSession.remoteWorkingDirectory else { return nil }
                    return ReviewBytes(path)
                }(),
                enqueue: { pointer in try await presentation.submitChangesetReview(pointer, to: summary.id) })
        }
    }
    private var groups: ReviewAgentGroups {
        ReviewAgentPicker.groups(agents: agents.map { .init(id: $0.id, host: model.hostID, cwd: $0.cwd) }, host: model.hostID, workingTree: directory, worktrees: [])
    }
    private var preferredAgent: ChangesetAgentChoice? {
        guard let presentation = coordinator?.presentation else { return nil }
        let available = agents
        var writer: (ChangesetAgentChoice, Date)?
        for choice in available {
            guard let thread = presentation.threadSnapshots.values.first(where: { ChangesetAgentChoice.identity($0.summary.id) == choice.id }) else { continue }
            let edits = thread.changes.edits.filter { edit in model.resource.path.map { edit.path == $0.text } ?? false }
            if !edits.isEmpty {
                let date = edits.compactMap(\.editedAt).max() ?? .distantPast
                if writer == nil || date > writer!.1 { writer = (choice, date) }
            }
        }
        if let writer { return writer.0 }
        if let sessionID { return available.first { choice in presentation.threadSnapshots.values.contains { ChangesetAgentChoice.identity($0.summary.id) == choice.id && $0.binding?.liveSessionID == sessionID } } }
        return nil
    }
    private var recipient: ChangesetAgentChoice? {
        agents.first { $0.id == model.selectedAgent } ?? preferredAgent ?? groups.workingTree.first.flatMap { here in agents.first { $0.id == here.id } } ?? agents.first
    }
    var body: some View {
        GeometryReader { geometry in
            // A narrow regular pane (iPad split, a page docked in the Duo
            // context) keeps the phone layout: the system inspector's split
            // view, given less room than its column and a page need, re-decided
            // its columns on every layout pass and hung the app (iPadOS 26).
            let compact = CompactLayout.isPhone(sizeClass) || geometry.size.width < 700
            reviewPage(compact: compact)
                .regularLayoutInspector(isPhone: compact, isPresented: Binding(get: { inspectorShown(compact: compact) },
                    set: { if !compact { model.railVisible = $0; if !$0 { model.showList = false } } })) {
                    inspectorContent
                        .padding(.top, browserChromeInset)
                        .environment(\.artifactBrowserChromeTopInset, 0)
                        .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if enabled, let reason = model.unavailable, !model.showsReview {
                        unavailableBar(reason).padding(8)
                    } else if enabled && model.composer == nil && !inspectorShown(compact: compact) {
                        // Never beside the inspector: the inset spans the inspector too, so the
                        // bar sat over the rail's Send button (Comments from Tab Actions opens the
                        // inspector without the rail; peer r7 R-23).
                        reviewBar(compact: compact).padding(8)
                    }
                }
            .background(T.panelBg)
            .background { (T.isLight ? Color(rgbInt: 0xF2F2F7) : Color(rgbInt: 0x121212)).opacity(model.menuBackstop ? 1 : 0) }
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
                if !model.menuBackstop { model.armMenuBackstop() }
            }.onEnded { _ in model.releaseMenuBackstop() })
            .sheet(isPresented: Binding(get: { compact && model.showList }, set: { if compact { model.showList = $0 } })) {
                NavigationStack {
                    commentList(compact: true)
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            sendFooter(identifier: "document-review-list-send") {
                                countLabel.font(Typography.ui(size: 15).monospacedDigit()).foregroundStyle(T.fgMuted)
                            }.padding(.horizontal, 16).padding(.vertical, 6).artifactsChromeSurface()
                        }
                        .background(T.panelBg).navigationTitle("Comments").navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { SheetCloseButton { model.showList = false } }
                            ToolbarItem(placement: .primaryAction) { elementPicker }
                            ToolbarItem(placement: .primaryAction) { sourceToggle }
                            ToolbarItem(placement: .primaryAction) { if let tabActions { tabActions } }
                        }
                }.presentationDetents([.large])
                    .sheet(isPresented: Binding(get: { model.showList && model.showSend }, set: { model.showSend = $0 })) { sendSheet }
                    .sheet(isPresented: Binding(get: { model.showList && model.showComparison }, set: { model.showComparison = $0 })) { comparisonSheet }
            }
            .sheet(isPresented: Binding(get: { (!compact || !model.showList) && model.showSend }, set: { model.showSend = $0 })) { sendSheet }
            .sheet(isPresented: Binding(get: { (!compact || !model.showList) && model.showComparison }, set: { model.showComparison = $0 })) { comparisonSheet }
            .onChange(of: available, initial: true) { _, available in
                model.reviewAvailable = available
                if !available { composerFocus = false }
            }
            .onChange(of: mode?.wrappedValue, initial: true) { _, value in
                if let value { model.commentMode = value }
            }
            .onChange(of: enabled) { _, active in
                if !active { composerFocus = false }
            }
            .onChange(of: commentCard.isPresented) { _, presented in
                if !compact && !presented { composerFocus = false }
            }
            .onChange(of: model.rendererCurrent) { _, current in
                #if DEBUG
                if current, !harnessSendPrepared, ["send", "send-failure"].contains(model.harnessScene ?? "") {
                    prepareHarnessSend()
                }
                #endif
            }
            .onChange(of: model.marking) { model.updatePage?() }
            .onChange(of: model.composer?.id) { _, id in
                composerFocus = enabled && id != nil
                if compact, let anchor = model.composer?.anchor {
                    Task { try? await Task.sleep(for: .milliseconds(300)); if model.enabled { model.scrollToAnchor?(anchor) } }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { model.pageGate.invalidate(); Task { try? await model.persistNow() } }
                model.updatePage?()
            }
            // Keyed by the model: a link to another page of an HTML file, or
            // another address of a forwarded page, hands this view that page's
            // own review. The onChange(initial:) calls above ran only for the
            // first one, so the new model was never made available, put in the
            // tab's comment mode or restored (a dead review after H-06's fix).
            .task(id: ObjectIdentifier(model)) {
                if let previous = shownModel, previous !== model {
                    previous.pageGate.invalidate(); Task { try? await previous.persistNow() }
                }
                shownModel = model
                model.reviewAvailable = available
                if let value = mode?.wrappedValue { model.commentMode = value }
                await model.restore()
                #if DEBUG
                if let setup = model.harnessSetup { await setup(); model.harnessSetup = nil }
                #endif
                model.scheduleLoad()
                #if DEBUG
                if model.harnessScene != nil {
                    await model.waitForSavedLoad()
                    if model.harnessScene == "comparison" { await model.openComparison() }
                }
                if model.harnessScene == "send" || model.harnessScene == "send-failure" {
                    prepareHarnessSend()
                }
                if model.harnessScene == "composer" { composerFocus = true }
                #endif
            }
            .onDisappear { model.pageGate.invalidate(); Task { try? await model.persistNow() } }
            .accessibilityElement(children: .contain).accessibilityIdentifier("document-review").stackBoundary()
        }
        .stackBoundary()
    }

    private func reviewPage(compact: Bool) -> some View {
        content(available)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if !compact, enabled, model.composer != nil, commentCard.isPresented {
                    ReviewDocumentCommentCard(selectionRect: model.composerSelectionRect, topInset: browserChromeInset,
                        identifier: "document-review-comment-input") { height in
                        composer(availableHeight: height, dismissCard: commentCard.hide)
                    }
                }
            }
            .modifier(ReviewComposerPresentation(compact: compact, enabled: enabled,
                composerID: model.composer?.id, identifier: "document-review-comment-input",
                resumeTopInset: browserChromeInset, moves: model.composerMoves, card: commentCard,
                composer: { composer(availableHeight: $0) }))
            .stackBoundary()
    }
    private var inspectorContent: some View {
        NavigationStack {
            commentList(compact: false)
                .modifier(ReviewInspectorFooter { inspectorActions })
                .navigationTitle("Comments").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { model.railVisible = false; model.showList = false } label: {
                            Image(systemName: "sidebar.right").frame(minWidth: 44, minHeight: 44)
                        }.accessibilityLabel("Hide Comments").accessibilityIdentifier("document-review-fold")
                    }
                    ToolbarItem(placement: .primaryAction) { elementPicker }
                    ToolbarItem(placement: .primaryAction) { sourceToggle }
                }
                .accessibilityElement(children: .contain).accessibilityIdentifier("document-review-rail")
                .stackBoundary()
        }
    }

    /// The count (quiet secondary text) and one prominent Send in a single row.
    private var inspectorActions: some View {
        VStack(alignment: .leading, spacing: 4) {
            unavailableLine
            reviewProblem
            if !enabled || model.composer == nil {
                sendFooter(identifier: model.showList && !enabled ? "document-review-list-send" : "document-review-bar-send") {
                    commentsButton(compact: false, quiet: true)
                }
            } else {
                commentsButton(compact: false, quiet: true)
            }
        }.padding(.horizontal, 16).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading).stackBoundary()
    }

    /// One row: the count leading, a prominent 44 pt Send trailing. Send moves
    /// under the count only when the row can't hold both (a long agent name,
    /// a narrow inspector or large text). Only the count is muted: a muted
    /// style around Send tinted its label, which then read as disabled.
    private func sendFooter<Count: View>(identifier: String, @ViewBuilder count: () -> Count) -> some View {
        let label = count()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                label.fixedSize()
                Spacer(minLength: 0)
                sendButton(identifier: identifier, large: true).fixedSize()
            }.lineLimit(1)
            // Narrow rails and the largest text sizes: the button takes the full width
            // and its title wraps rather than truncating ("Copy Rev…").
            VStack(alignment: .leading, spacing: 4) {
                label.lineLimit(1)
                sendButton(identifier: identifier, large: true, fullWidth: true).lineLimit(2)
            }
        }.stackBoundary()
    }
    /// Whether the regular-width inspector (rail or comment list) is on screen.
    private func inspectorShown(compact: Bool) -> Bool {
        !compact && available && model.showsReview && ((enabled && model.railVisible) || model.showList)
    }

    /// Markdown only: switch between the rendered page and its source. A
    /// toolbar button, not a link in the comment list.
    @ViewBuilder
    private var sourceToggle: some View {
        if model.resource.kind == .markdown {
            Button { model.sourceMode.toggle() } label: {
                Image(systemName: model.sourceMode ? "doc.richtext" : "chevron.left.forwardslash.chevron.right")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(model.sourceMode ? Text("Rendered") : Text("Source"))
            .accessibilityIdentifier("document-review-source")
        }
    }

    @ViewBuilder
    private var elementPicker: some View {
        if model.marksOnRequest && model.unavailable == nil {
            Button {
                model.marking.toggle()
                if CompactLayout.isPhone(sizeClass) { model.showList = false }
            } label: {
                Image(systemName: "viewfinder").frame(minWidth: 44, minHeight: 44)
                    .foregroundStyle(model.marking ? T.fg : T.fgMuted)
            }
            .keyboardShortcut(model.marking && model.composer == nil ? KeyboardShortcut.cancelAction : nil)
            .accessibilityLabel(Text("Comment on an Element"))
            .accessibilityValue(model.marking ? Text("On") : Text("Off"))
            .accessibilityIdentifier("document-review-mark-element")
        }
    }

    @ViewBuilder
    private var comparisonSheet: some View {
        if let baseline = model.baseline, let snapshot = model.snapshot {
            DocumentReviewComparisonView(old: baseline, new: snapshot.contents)
        } else { ProgressView().accessibilityIdentifier("document-review-comparison-loading") }
    }
    private var recoveryBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let pending = model.pendingDelivery {
                Text("May have been sent to \(pending.recipient) at \(displayTime(pending.savedAt))")
                    .font(Typography.ui(size: 11).monospacedDigit())
                HStack(spacing: 12) {
                    Button { Task { await model.deliveryArrived() } } label: {
                        Text("It arrived").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.accessibilityIdentifier("document-review-arrived")
                    Button(action: retryDelivery) {
                        Text("Send Again").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.accessibilityIdentifier("document-review-send-again")
                }.buttonStyle(.plain).font(Typography.ui(size: 12)).disabled(model.sending)
            }
        }.foregroundStyle(T.fgMuted).padding(.horizontal, 12).padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading).artifactsChromeSurface()
            .accessibilityElement(children: .contain).accessibilityIdentifier("document-review-pending-delivery").stackBoundary()
    }
    private func retryDelivery() {
        guard let pending = model.pendingDelivery else { return }
        let enqueue: @Sendable (String, UUID) async throws -> Void
        let acceptedOutgoing: UUID?
        if let fixture = effectiveFixtureSend {
            enqueue = fixture; acceptedOutgoing = nil
        } else if let presentation = coordinator?.presentation,
                  let id = presentation.listSnapshot.threads.first(where: { ChangesetAgentChoice.identity($0.id) == pending.recipientID })?.id {
            acceptedOutgoing = presentation.threadSnapshots[id]?.outgoingMessages?.first {
                $0.id == pending.outgoingID && [.awaitingReceipt, .observed].contains($0.status)
            }?.id
            enqueue = { [model] pointer, deliveryID in
                try await presentation.submitDocumentReview(pointer, to: id, deliveryID: deliveryID, retry: true,
                    recordOutgoing: { try await model.recordOutgoing(deliveryID: deliveryID, outgoingID: $0) })
            }
        } else {
            enqueue = { _, _ in throw DocumentReviewError.unavailable }; acceptedOutgoing = nil
        }
        Task {
            do { try await model.sendAgain(enqueue, acceptedOutgoing: acceptedOutgoing) }
            catch { model.failure = error.localizedDescription }
        }
    }
    @ViewBuilder
    private var countLabel: some View {
        if model.marking && model.marksOnRequest { Text("Tap an element to comment") }
        else if model.draftCount == 0 { Text("No comments") }
        else { Text("\(model.draftCount) comments") }
    }

    /// `quiet`: the inspector footer's count, plain secondary text beside Send.
    @ViewBuilder
    private func commentsButton(compact: Bool, quiet: Bool = false) -> some View {
        let button = Button {
            if compact { model.showList = true } else { model.railVisible = true }
        } label: {
            HStack(spacing: 5) {
                if !quiet { Image(systemName: "list.bullet").accessibilityHidden(true) }
                countLabel
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
        if quiet {
            button.buttonStyle(.plain).font(Typography.ui(size: 15).monospacedDigit()).foregroundStyle(T.fgMuted)
                .accessibilityIdentifier("document-review-comments")
        } else {
            button.accessibilityIdentifier("document-review-comments")
        }
    }

    private func reviewBar(compact: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Group { commentsButton(compact: compact); if compact { elementPicker } }.foregroundStyle(T.fgMuted)
                Spacer(minLength: 0)
                barStatus
                if compact { sendAction() }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack { commentsButton(compact: compact); if compact { elementPicker } }.foregroundStyle(T.fgMuted)
                barStatus
                if compact { sendAction() }
            }
        }
        // Muted per item: on the bar it tinted the prominent Send's label.
        .font(Typography.ui(size: 12))
        .padding(.horizontal, 12).artifactFloatingCapsule()
        .accessibilityElement(children: .contain).accessibilityIdentifier("document-review-bar").stackBoundary()
    }

    /// Where the comment control would be: one quiet line, no actions.
    private func unavailableBar(_ reason: DocumentReviewUnavailable) -> some View {
        Text(verbatim: reason.message)
            .font(Typography.ui(size: 12)).foregroundStyle(T.fgMuted)
            .frame(minHeight: 44).padding(.horizontal, 12).artifactFloatingCapsule()
            .accessibilityIdentifier("document-review-unavailable").stackBoundary()
    }

    /// Past a size limit with something still to send: the reason, beside Send.
    @ViewBuilder
    private var unavailableLine: some View {
        if let reason = model.unavailable {
            Text(verbatim: reason.message).font(Typography.ui(size: 12)).foregroundStyle(T.fgMuted)
                .accessibilityIdentifier("document-review-unavailable")
            if !model.offersSend, model.draftCount > 0 {
                Text("Unsent comments are kept until the file is small enough to send them")
                    .font(Typography.ui(size: 12)).foregroundStyle(T.fgMuted)
                    .accessibilityIdentifier("document-review-unavailable-kept")
            }
        }
    }

    @ViewBuilder
    private var barStatus: some View {
        unavailableLine
        // Beside the bar's problem, never in its place: "Send Waiting ·
        // Confirm" or Retry stays one tap away while the hint shows.
        if let hint = model.selectionHint {
            Text(verbatim: hint).foregroundStyle(T.fgMuted).accessibilityIdentifier("document-review-selection-hint")
        }
        reviewProblem.foregroundStyle(T.fgMuted)
    }

    @ViewBuilder
    private var reviewProblem: some View {
        switch model.chromeProblem {
        case .pendingDelivery:
            Button("Send Waiting · Confirm") { model.showList = true }
                .accessibilityIdentifier("document-review-pending-delivery-action")
        case .conflict:
            Button("Comments Reloaded · Send Again", action: prepareSend)
                .disabled(model.sendBlocked || !model.offersSend)
                .accessibilityIdentifier("document-review-conflict")
        case .unreadable:
            Button("Can't Read This Page · Retry") {
                model.userAction(); model.failure = nil
                if model.rendererCurrent { Task { await model.loadSaved() } } else { retryPage(); model.updatePage?() }
            }.disabled(model.loadingSaved).accessibilityIdentifier("document-review-retry")
        case .changed:
            Button("Page Changed · Review Changes") { Task { await model.openComparison() } }
                .accessibilityIdentifier("document-review-comparison")
        case .loading:
            Button("Comments Not Loaded · Retry") { Task { await model.loadSaved() } }
                .disabled(model.loadingSaved).accessibilityIdentifier("document-review-load-pending")
        case nil: EmptyView()
        }
    }

    /// The floating review bar's Send; footers use `sendFooter`.
    private func sendAction(identifier: String = "document-review-bar-send") -> some View {
        sendButton(identifier: identifier).stackBoundary()
    }
    /// `large`: a 44 pt-tall capsule for the comment footers. The floating bar
    /// keeps the regular control inside its own 44 pt capsule.
    @ViewBuilder
    private func sendButton(identifier: String, large: Bool = false, fullWidth: Bool = false) -> some View {
        // Past a size limit with nothing to review, no dead button: the line above says why.
        if model.offersSend {
            Button(action: prepareSend) {
                Group {
                    // The send sheet names and picks the recipient; a session
                    // title made this a sentence-long button.
                    if recipient != nil { Text("Send") } else { Text("Copy Review") }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: fullWidth ? .infinity : nil)
            }
            .accessibilityLabel(recipient.map { Text("Send to \($0.title)") } ?? Text("Copy Review"))
            .modifier(NativeButtonStyle(prominent: true))
            .buttonBorderShape(.capsule)
            .modifier(ReviewLargeControl(isLarge: large))
            .frame(minHeight: 44)
            .disabled(model.sendBlocked)
            .accessibilityIdentifier(identifier)
        }
    }
    @ViewBuilder
    private var reviewDetails: some View {
        if let saved = model.saved?.review.savedAt {
            Text("Latest review · \(displayTime(saved, includeDate: true))")
                .font(Typography.ui(size: 10).monospacedDigit()).foregroundStyle(T.fgDim)
                .accessibilityIdentifier("document-review-latest")
        }
        if model.changedSinceReview {
            Button("Changes Since Your Review") { Task { await model.openComparison() } }
                .frame(minHeight: 44).accessibilityIdentifier("document-review-changes-since")
        }
        // Source/Rendered is `sourceToggle`, in the comment list's toolbar.
        if let failure = model.failure ?? model.persistenceFailure {
            Text(verbatim: failure).foregroundStyle(T.red).accessibilityIdentifier("document-review-error")
        }
        if let notice = model.notice { Text(verbatim: notice).foregroundStyle(T.fgDim) }
        if let hint = model.selectionHint {
            Text(verbatim: hint).foregroundStyle(T.fgMuted).accessibilityIdentifier("document-review-rail-selection-hint")
        }
        if model.pendingDelivery != nil { recoveryBar }
    }
    private func composer(availableHeight: CGFloat, dismissCard: (() -> Void)? = nil) -> some View {
        ReviewCommentComposer(location: model.composer?.anchor.document?.blocks.first?.headingPath.joined(separator: " › ") ?? "",
            quote: model.composer?.anchor.document?.quote.text ?? "", text: $model.composerText,
            outdated: model.composer?.placement == "noLongerOnPage", lineHint: model.sourceMode || model.resource.kind == .text,
            codeQuote: quoteUsesCode(model.composer?.anchor),
            preventOutdatedAdd: true,
            error: model.failure ?? model.persistenceFailure,
            addBlocked: model.composerTextTooLong ? String(localized: "Comments can be up to 16 KB") : nil,
            availableHeight: availableHeight, identifier: "document-review-comment-input", focus: $composerFocus,
            cancel: model.cancelComposer, add: model.addComment, dismissCard: dismissCard)
            .disabled(model.sending)
            .onAppear { composerFocus = true }
    }
    private func commentList(compact: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    reviewDetails
                    if let failure = model.loadFailure {
                        Text(verbatim: failure).foregroundStyle(T.red).accessibilityIdentifier("document-review-load-failure")
                        Button("Try Again") { Task { await model.loadSaved() } }.disabled(model.loadingSaved).frame(minHeight: 44)
                    }
                    if model.showsConnectionHint {
                        Text("Saved comments load when the host is connected").font(Typography.ui(size: 11))
                            .foregroundStyle(T.fgDim).accessibilityIdentifier("document-review-offline")
                    }
                    if model.comments.isEmpty, !model.showsConnectionHint {
                        Text("Select words and choose comment").font(Typography.ui(size: 11)).foregroundStyle(T.fgDim)
                            .padding(12).accessibilityIdentifier("document-review-empty")
                    }
                    ForEach(model.orderedComments.filter { $0.placement != "noLongerOnPage" }, id: \.id) { card($0, compact: compact) }
                    if model.orderedComments.contains(where: { $0.placement == "noLongerOnPage" }) {
                        Text("No longer on the page").font(Typography.ui(size: 11)).foregroundStyle(T.fgDim)
                            .padding(.top, 12).accessibilityIdentifier("document-review-missing")
                        ForEach(model.orderedComments.filter { $0.placement == "noLongerOnPage" }, id: \.id) { card($0, compact: compact) }
                    }
                    earlierSection(compact: compact)
                }.padding(.horizontal, 16).padding(.vertical, 12)
            }.onChange(of: model.focusedComment, initial: true) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
        }.stackBoundary()
    }
    /// Earlier reviews' comments, folded away under one row: for reference
    /// only, never numbered, pinned or sent again.
    @ViewBuilder
    private func earlierSection(compact: Bool) -> some View {
        if !model.earlierComments.isEmpty {
            Button { showsEarlier.toggle() } label: {
                HStack(spacing: 8) {
                    Text("Earlier Comments (\(model.earlierComments.count))")
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(Typography.ui(size: 12, weight: .semibold))
                        .rotationEffect(.degrees(showsEarlier ? 90 : 0)).accessibilityHidden(true)
                }
                .font(Typography.ui(size: 13, weight: .semibold)).foregroundStyle(T.fgMuted)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.top, 8)
            .accessibilityValue(showsEarlier ? Text("Expanded") : Text("Collapsed"))
            .accessibilityIdentifier("document-review-earlier")
            if showsEarlier {
                ForEach(model.earlierComments.filter { $0.placement != "noLongerOnPage" }, id: \.id) { card($0, compact: compact, earlier: true) }
                if model.earlierComments.contains(where: { $0.placement == "noLongerOnPage" }) {
                    Text("No longer on the page").font(Typography.ui(size: 11)).foregroundStyle(T.fgDim)
                        .padding(.top, 4).accessibilityIdentifier("document-review-earlier-missing")
                    ForEach(model.earlierComments.filter { $0.placement == "noLongerOnPage" }, id: \.id) { card($0, compact: compact, earlier: true) }
                }
            }
        }
    }
    /// A rounded card: the number as a small monochrome badge beside the
    /// card's context line, the quoted words on an accent bar, then the comment.
    /// An earlier review's card has no number: it has no pin on the page.
    private func card(_ comment: ReviewComment, compact: Bool, earlier: Bool = false) -> some View {
        let number = model.number(comment)
        let quote = comment.anchor.document?.quote.text ?? ""
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !earlier {
                    Button { model.focus(comment, compact: false); if compact { model.showList = false } } label: {
                        Text(verbatim: "\(number)")
                            .font(Typography.ui(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(T.fg)
                            .padding(.horizontal, 6)
                            .frame(minWidth: 22, minHeight: 22)
                            .background(T.fgFaint, in: Capsule())
                            // A 44 pt target around the badge. The negative padding
                            // below keeps the header one text line tall; the target
                            // overhangs into the card's own padding.
                            .padding(11)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(-11)
                    .accessibilityIdentifier("document-review-comment-\(number)")
                }
                cardContext(comment)
                Spacer(minLength: 0)
            }
            if !quote.isEmpty {
                Text(verbatim: quote)
                    .font(quoteUsesCode(comment.anchor) ? Typography.code(size: 12) : Typography.ui(size: 13))
                    .foregroundStyle(T.fgMuted).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .reviewQuoteBar()
            }
            Text(verbatim: comment.text).font(Typography.ui(size: 15)).foregroundStyle(T.fg)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemFill), in: shape)
        .overlay(shape.strokeBorder(T.border, lineWidth: 0.5))
        .contentShape(.contextMenuPreview, shape)
        .artifactRowContextMenu {
            if model.state.comments.contains(where: { $0.id == comment.id }) {
                Button("Delete Comment", role: .destructive) { model.remove(comment.id) }
                    .accessibilityIdentifier("document-review-delete-\(number)")
            }
        }
        .id(comment.id).stackBoundary()
    }
    /// Sent or saved state, else the nearest heading of an unsent draft.
    private func cardContext(_ comment: ReviewComment) -> some View {
        Group {
            if let saved = comment.firstSavedAt {
                if let agent = comment.recipient {
                    // The host keeps the recipient before delivery: "Sent" would be untrue on
                    // another device when that delivery was refused (peer r9 devbox).
                    Text("Saved \(displayTime(saved)) for \(agent)").accessibilityIdentifier("document-review-sent")
                } else {
                    Text("Saved \(displayTime(saved))").accessibilityIdentifier("document-review-saved")
                }
            } else if let heading = comment.anchor.document?.blocks.first?.headingPath.last, !heading.isEmpty {
                Text(verbatim: heading)
            }
        }
        .font(Typography.ui(size: 13).monospacedDigit()).foregroundStyle(T.fgMuted).lineLimit(1)
    }
    private func quoteUsesCode(_ anchor: ReviewAnchor?) -> Bool {
        guard let document = anchor?.document else { return false }
        if document.element?.tag == "pre" || document.element?.tag == "code" { return true }
        return document.kind == "lines" && (model.resource.kind == .markdown || ArtifactsBrowserPresentation.documentUsesCode(title: model.resource.path?.text ?? ""))
    }

    private func displayTime(_ timestamp: String, includeDate: Bool = false) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: timestamp)
        if date == nil { formatter.formatOptions = [.withInternetDateTime]; date = formatter.date(from: timestamp) }
        guard let date else { return timestamp }
        if includeDate { return DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short) }
        return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }
    private func prepareSend() {
        do { prepared = try model.document(recipient: recipient?.title, includingSummaryEdit: false); preparedRecipient = recipient?.id; sendError = nil; model.showSend = true }
        catch { model.failure = DocumentReviewError.message(for: error) }
    }
    #if DEBUG
    private func prepareHarnessSend() {
        guard !harnessSendPrepared, model.rendererCurrent else { return }
        prepareSend()
        harnessSendPrepared = model.showSend
        if model.harnessScene == "send-failure" {
            sendError = String(localized: "could not save the review on the host")
        }
    }
    #endif
    private var previewReady: Bool {
        model.connected && model.rendererCurrent && !model.loadingSaved && model.savedStatus != .notLoaded
    }
    private var previewCurrent: Bool { previewReady && preview != nil && cachedPreviewDocument == preview && previewFailure == nil }
    private var copyCurrent: Bool { previewReady && preview != nil && cachedPreviewDocument == preview && cachedCopyReady }
    private var previewText: String {
        guard previewReady, preview != nil else {
            return model.loadingSaved ? DocumentReviewError.loading.localizedDescription : DocumentReviewError.needsHost.localizedDescription
        }
        return cachedPreviewDocument == preview ? cachedPreview : ""
    }
    private var preview: DocumentReviewDocument? { guard var value = prepared else { return nil }; value.summary = model.summary.isEmpty ? nil : model.summary; return value }
    private var sendSheet: some View {
        ReviewSendSheet(recipient: agents.first { $0.id == preparedRecipient }?.title ?? String(localized: "No agent to send to"),
            recipientPicker: AnyView(SharedReviewAgentPicker(agents: agents, groups: groups, recipient: recipient,
                select: { model.selectedAgent = $0; prepareSend() }, identifier: "document-review-bar-agent")),
            note: $model.summary, json: previewText, commentCount: prepared.map { DocumentReviewCodec.outgoing($0).comments.count },
            previewLoading: previewReady && preview != nil && cachedPreviewDocument != preview,
            pointer: "Review comments: \"$TMPDIR/tessera-review-<uid>/document-…/\(DocumentReviewDelivery.outgoingName)\" (tessera.document-review v1).",
            error: sendError, previewError: cachedPreviewDocument == preview ? previewFailure : nil,
            emptyReason: model.nothingToSend ? String(localized: "Add a comment or a note to send") : nil,
            outdated: model.orderedComments.contains { $0.placement == "noLongerOnPage" }, sending: model.sending,
            sendDisabled: !previewCurrent || model.nothingToSend, copyDisabled: !copyCurrent || model.nothingToSend, copyDisabledWhileSending: true, preventDismissal: true, readablePreview: true, canSend: agents.contains { $0.id == preparedRecipient }, identifier: "document-review-send",
            cancel: { model.showSend = false }, copy: { deliver(copy: true) }, send: { deliver(copy: false) })
            .task(id: preview) {
                guard let value = preview else { return }
                let drafts = model.state, saved = model.displaySaved, status = model.savedStatus
                do {
                    try await Task.sleep(for: .milliseconds(200))
                    let result = await Task.detached {
                        DocumentReviewSendPreview.prepare(value, drafts: drafts, saved: saved, status: status)
                    }.value
                    guard !Task.isCancelled else { return }
                    cachedPreview = result.text ?? DocumentReviewError.saveLimit.localizedDescription
                    previewFailure = result.text == nil ? cachedPreview : nil
                    cachedCopyReady = result.canCopy; cachedPreviewDocument = value
                } catch is CancellationError { }
                catch {
                    guard !Task.isCancelled else { return }
                    cachedPreview = DocumentReviewError.saveLimit.localizedDescription
                    previewFailure = cachedPreview; cachedCopyReady = false; cachedPreviewDocument = value
                }
            }
    }
    private var effectiveFixtureSend: (@Sendable (String, UUID) async throws -> Void)? {
        #if DEBUG
        return fixtureSend ?? model.harnessSend
        #else
        return fixtureSend
        #endif
    }
    private func deliver(copy: Bool) {
        guard var document = preview, available, (copy ? copyCurrent : previewCurrent) else { return }
        // Copy and Send have different recipient metadata. Reprepare the same
        // cumulative review time so the preview cannot stamp Copy as an agent send.
        do {
            document = try DocumentReviewCodec.prepareSave(drafts: model.state, saved: model.displaySaved,
                status: model.savedStatus, savedAt: document.savedAt,
                recipient: copy ? nil : agents.first { $0.id == preparedRecipient }?.title, summary: model.summary)
        } catch { sendError = DocumentReviewError.message(for: error); reprepareAfterFailure(); return }
        let recipientID = copy ? nil : preparedRecipient
        let enqueue: (@Sendable (String, UUID) async throws -> Void)?
        if copy { enqueue = nil }
        else if let fixtureSend = effectiveFixtureSend { enqueue = fixtureSend }
        else if let presentation = coordinator?.presentation,
                let id = presentation.listSnapshot.threads.first(where: { ChangesetAgentChoice.identity($0.id) == recipientID })?.id {
            enqueue = { [model] pointer, deliveryID in
                try await presentation.submitDocumentReview(pointer, to: id, deliveryID: deliveryID,
                    recordOutgoing: { try await model.recordOutgoing(deliveryID: deliveryID, outgoingID: $0) })
            }
        } else { sendError = DocumentReviewError.unavailable.localizedDescription; return }
        sendError = nil
        Task {
            do { try await model.deliver(document, recipientID: recipientID, enqueue: enqueue, copy: { UIPasteboard.general.string = $0 }) }
            catch { sendError = DocumentReviewError.message(for: error); reprepareAfterFailure() }
        }
    }
    /// A failed send may already have written the host copy, so another
    /// attempt needs a later save time; reusing the shown one is refused.
    private func reprepareAfterFailure() {
        guard model.showSend, !model.sending, let next = try? model.document(
            recipient: agents.first { $0.id == preparedRecipient }?.title, includingSummaryEdit: false) else { return }
        prepared = next
    }
}

/// The inspector's footer. On iOS 26 a safe-area bar, so cards scrolling
/// under it get the system's soft edge; before that the bar material.
private struct ReviewInspectorFooter<Bar: View>: ViewModifier {
    @ViewBuilder var bar: () -> Bar

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.safeAreaBar(edge: .bottom, spacing: 0) { bar() }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) { bar().background(.bar) }
        }
    }
}

private struct ReviewLargeControl: ViewModifier {
    var isLarge: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isLarge { content.controlSize(.large) } else { content }
    }
}

@MainActor
private struct DocumentReviewComparisonView: View {
    var old: Data
    var new: Data
    @State private var rows: [ChangesetDisplayRow] = []
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.designTokens) private var T
    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if let failure { Text(verbatim: failure).padding(16).foregroundStyle(T.red) }
                        ForEach(rows) { row in
                            ChangesetCodeRow(row: row, split: false, wrap: true, width: geometry.size.width, selected: false, current: false, onTap: { _, _ in })
                        }
                    }
                }
            }.background(T.panelBg).navigationTitle("Changes Since Your Review").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { SheetCloseButton { dismiss() } } }
        }.task(id: [old, new]) {
            failure = nil
            do { rows = try await Task.detached { [old, new] in try DocumentReviewComparison.rows(old: old, new: new) }.value }
            catch { failure = error.localizedDescription }
        }.stackBoundary()
    }
}
