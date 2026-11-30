import SwiftUI
import TesseraCore

@MainActor
struct ChangesetReviewView: View {
    @Bindable var model: ChangesetReviewModel
    var usesBrowserChrome = false
    var sessionID: UUID?
    var agentCenterOverride: Bool? = nil
    var fixtureAgents: [ChangesetAgentChoice]? = nil
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(SessionRegistry.self) private var sessions: SessionRegistry?
    @Environment(AgentCenterV2Coordinator.self) private var coordinator: AgentCenterV2Coordinator?
    @Environment(\.openArtifact) private var openArtifact
    @Environment(\.designTokens) private var T
    @Environment(\.scenePhase) private var scenePhase
    /// False while another tab or destination covers the artifacts surface;
    /// compact tabs stay mounted, so the review must not keep the keyboard.
    @Environment(\.artifactSurfaceVisible) private var surfaceVisible
    @Environment(\.artifactReviewTakesKeys) private var takesKeys
    /// The review's key responder is first responder (see `ReviewKeyResponder`).
    @State private var keyboardFocus = false
    /// Bumped to take the keyboard: on opening, and after the composer or a sheet closes.
    @State private var keyClaim = ReviewKeyClaim()
    /// Mirrors the composer field's focus; the composer owns the real `FocusState`.
    @State private var composerFocus = false
    /// Bumped when a tap can't extend the open card's range; scrolls the card back.
    @State private var revealCard = 0
    @State private var commentCard = ReviewCommentCardState()
    @State private var wideCanSplit = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.artifactBrowserChromeTopInset) private var browserChromeInset
    @State private var initializedComments = false
    /// Send or Copy was pressed during a read; the sheet opens when it ends.
    @State private var sendAfterRead = false
    /// The send sheet's Send pressed while a read or an open was running:
    /// it goes when both finish, as the bar's press does.
    @State private var pendingSheetSend: PendingSheetSend?
    struct PendingSheetSend { var document: ChangesetReviewDocument; var expected: ReviewFingerprint; var recipient: ChangesetAgentChoice }
    @State private var fileHeaderHeight: CGFloat = 88
    @State private var statusHeight: CGFloat = 0
    @State private var selectedRow: String?
    @State private var listPosition: String?
    /// The compact list's rows on screen, read to confirm a restore landed.
    @State private var listRowsShown = ChangesetShownRows()
    @State private var diffPosition: String?
    /// The widest loaded line's laid-out width, unwrapped (0 until measured).
    @State private var unwrappedWidth: CGFloat = 0
    #if DEBUG
    @State private var probeEndJump = 0
    #endif
    @State private var userScrolling = false
    @State private var restoringViewport = false
    @State private var preparedReview: ChangesetPreparedReview?
    /// The measured pane's decision (phone, or a pane under 700 pt), for
    /// code outside the GeometryReader.
    @State private var paneCompact = false
    /// A comment to bring into view in the comments list (a gutter mark was tapped).
    @State private var focusedDraft: String?
    @State private var sendError: String?
    @State private var treeSummaries: [ReviewBytes: ChangesetFolderEntry] = [:]
    @State private var treeFailures: [ReviewBytes: String] = [:]
    private var agentCenter: Bool {
        #if DEBUG
        if let value = model.harnessAgentCenter { return value }
        #endif
        return agentCenterOverride ?? appearance.agentCenterEnabled
    }
    private var agents: [ChangesetAgentChoice] {
        #if DEBUG
        if let choices = model.harnessAgents { return choices }
        #endif
        if let fixtureAgents { return fixtureAgents }
        guard agentCenter, let presentation = coordinator?.presentation else { return [] }
        return presentation.listSnapshot.threads.compactMap { summary in
            guard summary.id.hostID.uuidString == model.hostID,
                  let thread = presentation.threadSnapshots[summary.id], thread.conversationEnded != true,
                  thread.binding?.capabilities.contains(.send) == true else { return nil }
            return ChangesetAgentChoice(id: ChangesetAgentChoice.identity(summary.id), title: summary.title,
                detail: summary.providerName, cwd: presentation.threadFilesDirectories[summary.id].map { ReviewBytes($0.path) } ?? {
                    guard let binding = thread.binding, !binding.hasCurrentTmuxTarget,
                          let path = sessions?.session(for: binding.liveSessionID)?.session.terminalSession.remoteWorkingDirectory else { return nil }
                    return ReviewBytes(path)
                }(),
                enqueue: { _ in throw DocumentReviewError.notWritten })
        }
    }
    private var groups: ReviewAgentGroups {
        ReviewAgentPicker.groups(agents: agents.map { .init(id: $0.id, host: model.hostID, cwd: $0.cwd) },
                                 host: model.hostID, workingTree: model.directory, worktrees: model.availableTrees)
    }
    private var recipient: ChangesetAgentChoice? {
        agents.first { $0.id == model.selectedAgent } ?? groups.workingTree.first.flatMap { here in agents.first { $0.id == here.id } } ?? agents.first
    }

    var body: some View {
        GeometryReader { geometry in
            // A narrow regular pane (iPad split, Duo) keeps the regular size
            // class but has no room for a file list beside the diff.
            let compact = CompactLayout.isPhone(sizeClass) || geometry.size.width < 700
            let canSplit = compact ? ChangesetReviewRules.canSplit(width: geometry.size.width) : wideCanSplit
            let split = model.readerState.split && canSplit
            reviewLayout(compact: compact, split: split, canSplit: canSplit, width: geometry.size.width)
            .modifier(ReviewComposerPresentation(compact: compact, enabled: agentCenter && (!compact || model.showFile),
                composerID: model.readerState.composer.map { $0.path.text + ":\($0.startLine)-\($0.endLine)-\(String(describing: $0.side))" },
                identifier: "changeset-comment-input",
                // Below the wide toolbar (46) and file header (40): over the header
                // it covered the file's ⋯ menu.
                resumeTopInset: browserChromeInset + (compact ? statusHeight + (model.showFile ? fileHeaderHeight : 0)
                    : 46 + (model.selectedFile != nil ? 40 : 0)),
                card: commentCard, composer: { composer(availableHeight: $0) }))
            .onPreferenceChange(ChangesetFileHeaderHeight.self) { fileHeaderHeight = $0 }
            .onPreferenceChange(ChangesetStatusHeight.self) { statusHeight = $0 }
            .background(T.panelBg)
            .background {
                ReviewKeyResponder(claim: keyClaim,
                    enabled: reviewOwnsKeys,
                    touchClaims: model.readerState.composer == nil,
                    onFocus: { if keyboardFocus != $0 { keyboardFocus = $0 } },
                    onKey: { handleKey($0, canSplit: canSplit) })
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .screenShortcutContext(.changeset(editing: composerFocus, agentCenter: agentCenter,
                canSplit: canSplit, hasFullFile: model.loadedFile?.full != nil && model.loadedFile?.complete == true,
                hasComment: model.readerState.composer != nil),
                active: (keyboardFocus || composerFocus) && !model.showSend && !model.showTrees && !model.showBranches)
            .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { value in
                if compact && model.showFile && value.startLocation.x < 28 && value.translation.width > 90 {
                    model.showFile = false; model.parkOpenComposer()
                }
            })
            .sheet(item: Binding(get: {
                compact && model.showComments ? nil : preparedReview
            }, set: { preparedReview = $0 }), onDismiss: {
                // Only a sheet the person closed (its item already cleared)
                // ends the send. Rebuilding the review under an open sheet tears
                // it down and dismisses it; the rebuilt review shows it again.
                if preparedReview == nil { model.showSend = false }
            }) { prepared in
                sendSheet(prepared)
            }
            .onChange(of: model.showSend) { _, showing in if !showing { preparedReview = nil; pendingSheetSend = nil } }
            .modifier(SendWaitObservers(barReady: model.reviewSendReady, sheetReady: model.reviewSendReady && !model.opening,
                failure: model.failure, shown: model.visible && model.foreground,
                barReadied: barSendReadied, sheetReadied: sheetSendReadied, cancel: cancelSendWaits))
            .sheet(isPresented: $model.showTrees) { treeChooser }
            .sheet(isPresented: $model.showBranches) { branchChooser }
            .onChange(of: agentCenter) { _, enabled in
                if !enabled { model.showSend = false; composerFocus = false; keyClaim.take(force: false) }
            }
            .onChange(of: model.readerState.split) { _, split in model.readerState.filesHidden = split }
            .onChange(of: commentCard.isPresented) { _, presented in
                if !compact && !presented {
                    composerFocus = false
                    if reviewOwnsKeys { keyClaim.take(force: true) }
                }
            }
            .onChange(of: model.readerState.composerOutdated) { _, outdated in if outdated { selectedRow = nil } }
            .onChange(of: model.showSend || model.showTrees || model.showBranches) { _, open in
                if !open { keyClaim.take(force: true) }
            }
            .onChange(of: reviewOwnsKeys) { _, owns in if owns { keyClaim.take(force: false) } }
            .onChange(of: model.readerState.composer, initial: true) { previous, anchor in
                if let anchor, compact && !model.readerState.composerOutdated {
                    selectedRow = model.rows(split: split).first { row in
                        let line = anchor.side == .old ? row.old : row.new
                        return (anchor.side == .old ? line?.oldLine : line?.newLine) == anchor.endLine
                    }?.id
                } else if anchor == nil {
                    composerFocus = false; selectedRow = nil
                    // The closing composer's field may still hold the keyboard.
                    if previous != nil { keyClaim.take(force: true) }
                }
                else { selectedRow = nil }
            }
            .onAppear {
                keyClaim.take(force: false)
                if !initializedComments {
                    model.showComments = !compact && agentCenter
                    initializedComments = true
                }
                #if DEBUG
                if ProcessInfo.processInfo.environment["TESSERA_CHANGESET_SCENE"] == "trees" { model.showTrees = true }
                if ["send", "send-refused", "send-while-reading"].contains(ProcessInfo.processInfo.environment["TESSERA_CHANGESET_SCENE"] ?? "") {
                    prepareSend()
                }
                if ProcessInfo.processInfo.environment["TESSERA_CHANGESET_KEYBOARD"] == "1", model.readerState.composer != nil { composerFocus = true }
                if compact, let anchor = model.readerState.composer {
                    selectedRow = model.rows(split: split).first { row in
                        let line = anchor.side == .old ? row.old : row.new
                        return (anchor.side == .old ? line?.oldLine : line?.newLine) == anchor.endLine
                    }?.id
                }
                #endif
            }
            .stackBoundary()
            // Inside the GeometryReader, as the document viewer's: the reader
            // measures the whole pane, so the inspector's own column can't
            // flip the decision. A regular pane under 700 pt gets the sheet:
            // the system inspector there re-decided its split-view columns on
            // every layout pass and hung the app (iPadOS 26).
            .regularLayoutInspector(isPhone: compact, isPresented: Binding(get: { !compact && agentCenter && model.showComments },
                set: { if !compact { model.showComments = $0 } })) {
                    let maximum = max(280, min(460, geometry.size.width - 420))
                    changesetComments(compact: false).padding(.top, browserChromeInset)
                        .environment(\.artifactBrowserChromeTopInset, 0)
                        .inspectorColumnWidth(min: 280, ideal: min(340, maximum), max: maximum)
            }
            .sheet(isPresented: Binding(get: { compact && agentCenter && model.showComments },
                set: { if compact { model.showComments = $0 } })) {
                    changesetComments(compact: true).presentationDetents([.large])
                        .sheet(item: $preparedReview, onDismiss: { model.showSend = false }) { sendSheet($0) }
            }
            .onChange(of: compact, initial: true) { old, value in
                paneCompact = value
                model.stepsFollowTree = !value
                // Narrowing closes the column rather than raising it as a sheet.
                if value && !old { model.showComments = false }
            }
        }
        .stackBoundary()
        // A container: an identifier on a plain stack replaces every
        // descendant's own identifier instead of naming the group.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("changeset-review")
    }

    private func reviewLayout(compact: Bool, split: Bool, canSplit: Bool, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !usesBrowserChrome { header }
            if compact { compactLayout(split: split, canSplit: canSplit, width: width) }
            else { wideLayout }
        }
        .stackBoundary()
    }

    private func compactLayout(split: Bool, canSplit: Bool, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            Group {
                if !model.showFile {
                    fileList(compact: true)
                        .contentMargins(.top, browserChromeInset + statusHeight, for: .scrollContent)
                } else {
                    diff(compact: true, split: split, width: width)
                        .contentMargins(.top, browserChromeInset + statusHeight + fileHeaderHeight, for: .scrollContent)
                        .overlay(alignment: .top) {
                            compactFileHeader(canSplit: canSplit)
                                .background { GeometryReader { geometry in
                                    Color.clear.preference(key: ChangesetFileHeaderHeight.self, value: geometry.size.height)
                                } }
                                .padding(.top, browserChromeInset + statusHeight)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .top) {
                readerStatus(compact: true)
                    .background { GeometryReader { geometry in
                        Color.clear.preference(key: ChangesetStatusHeight.self, value: geometry.size.height)
                    } }
                    .padding(.top, browserChromeInset)
            }
            if showsSteppers || sendsFromBar { compactBar }
        }
        .stackBoundary()
    }

    private var wideLayout: some View {
        GeometryReader { geometry in
            let canSplit = ChangesetReviewRules.canSplit(width: geometry.size.width)
            VStack(spacing: 0) {
                wideToolbar(canSplit: canSplit)
                readerStatus(compact: false)
                HStack(spacing: 0) {
                    if !model.readerState.filesHidden {
                        fileList(compact: false, wideWidth: min(250, max(140, geometry.size.width * 0.30)))
                    }
                    wideDiff
                }
            }
            .padding(.top, browserChromeInset)
            .onChange(of: canSplit, initial: true) { _, value in wideCanSplit = value }
            .stackBoundary()
        }
    }

    private var wideDiff: some View {
        VStack(spacing: 0) {
            if let file = model.selectedFile {
                wideFileHeader(file)
                #if DEBUG
                HStack(spacing: 0) { pagingProbeButtons }
                #endif
            }
            ChangesetDiffViewport { width, height in
                let split = model.readerState.split && ChangesetReviewRules.canSplit(width: width)
                VStack(spacing: 0) {
                    if showsCommentCard && !hasDiffRows {
                        inlineCommentCard(width: width, height: height)
                    }
                    diff(compact: false, split: split, width: width, height: height)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .stackBoundary()
    }

    private var showsCommentCard: Bool { agentCenter && commentCard.isPresented && model.readerState.composer != nil }

    private var hasDiffRows: Bool {
        guard let file = model.selectedFile, model.loadedFile != nil,
              model.snapshot?.emptyPaths.contains(file.path) != true else { return false }
        return !model.isCollapsed(file) || model.revealedFiles.contains(file.path)
    }

    private func readerStatus(compact: Bool) -> some View {
        VStack(spacing: 0) {
            if compact {
                sourceControl(compact: true)
                    .padding(.horizontal, 6)
                    .modifier(ChangesetSolidBar())
            }
            if let failure = model.failure { failureBanner(failure) }
            if let notice = model.notice {
                Text(verbatim: notice).font(Typography.ui(size: 10)).foregroundStyle(T.fgDim).padding(8)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus.forwardslash.minus").foregroundStyle(T.fgMuted)
            Text(verbatim: model.directory.text).font(Typography.code(size: 11)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Image(systemName: "circle.fill").font(.system(size: 5)).foregroundStyle(T.fgDim)
            Text("Live").foregroundStyle(T.fgDim)
            ArtifactChromeButton(symbol: "arrow.clockwise", label: "Refresh Changes", enabled: !model.loading) { model.retry() }
                // Always shown, and always its own element: the review's root
                // container can merge into the tab content's identical frame.
                .accessibilityIdentifier("changeset-refresh")
        }
        .font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted).padding(.leading, 12)
        .artifactsChromeSurface().stackBoundary()
    }

    private var treeChooser: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if model.canCompare { compareMenu.padding(12) }
                    ForEach(model.availableTrees, id: \.path) { tree in
                        Button {
                            model.showTrees = false; openTree(tree.path)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: tree.path == model.directory ? "checkmark" : "arrow.triangle.branch")
                                VStack(alignment: .leading, spacing: 5) {
                                    if tree.path == model.mainCheckoutPath { Text("Main Checkout") }
                                    Text(verbatim: tree.path.text).font(Typography.code(size: 11)).lineLimit(2).truncationMode(.middle)
                                    Text(verbatim: tree.branch ?? "HEAD").foregroundStyle(T.fgDim)
                                    let names = treeAgentNames(tree.path)
                                    if !names.isEmpty { Text(verbatim: names).foregroundStyle(T.fgDim) }
                                    if let failure = treeFailures[tree.path] { Text(verbatim: failure).foregroundStyle(T.fgDim) }
                                }
                                Spacer(minLength: 4)
                                if let summary = treeSummaries[tree.path] {
                                    VStack(alignment: .trailing, spacing: 4) {
                                        Text("\(summary.count) changes")
                                        if let added = summary.additions, let removed = summary.deletions {
                                            Text(verbatim: "+\(added) −\(removed)").foregroundStyle(T.fgDim)
                                        }
                                    }
                                }
                                Image(systemName: "chevron.right")
                            }.font(Typography.ui(size: 11).monospacedDigit()).foregroundStyle(T.fgMuted)
                                .padding(14).frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 0.5) }
                    }
                }
            }
            .background(T.panelBg).navigationTitle("Working Trees").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { SheetCloseButton { model.showTrees = false } } }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                treeSummaries = [:]; treeFailures = [:]
                for tree in model.availableTrees {
                    guard !Task.isCancelled else { return }
                    // The shown files are this tree's uncommitted changes only
                    // outside a comparison; comparing reads them like a sibling's.
                    if tree.path == model.directory, model.readerState.compare == nil, let snapshot = model.snapshot {
                        treeSummaries[tree.path] = .init(repository: snapshot.probe.repository, count: model.files.count,
                            additions: model.files.reduce(0) { $0 + ($1.additions ?? 0) }, deletions: model.files.reduce(0) { $0 + ($1.deletions ?? 0) })
                        continue
                    }
                    #if DEBUG
                    if model.harnessFrozen, var repository = model.snapshot?.probe.repository {
                        repository.worktree = tree.path; repository.branch = tree.branch ?? "HEAD"
                        treeSummaries[tree.path] = .init(repository: repository, count: 0, additions: 0, deletions: 0)
                        continue
                    }
                    #endif
                    do { treeSummaries[tree.path] = try await model.reader.entry(directory: tree.path, includeCounts: true) }
                    catch { treeFailures[tree.path] = error.localizedDescription }
                }
            }
        }.presentationDetents(UIDevice.current.userInterfaceIdiom == .phone ? [.large] : [.medium, .large]).stackBoundary()
    }
    private func treeAgentNames(_ path: ReviewBytes) -> String {
        let group = ReviewAgentPicker.groups(agents: agents.map { .init(id: $0.id, host: model.hostID, cwd: $0.cwd) },
            host: model.hostID, workingTree: path, worktrees: model.availableTrees).workingTree
        return group.compactMap { item in agents.first { $0.id == item.id }?.title }.joined(separator: ", ")
    }

    private func fileList(compact: Bool, wideWidth: CGFloat = 250) -> some View {
        let files = model.files
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if compact {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                fileCount
                                Spacer()
                                if let added = ChangesetReviewRules.lineCount(model.files.reduce(0) { $0 + ($1.additions ?? 0) }, removed: false) {
                                    Text(verbatim: added).foregroundStyle(T.green)
                                }
                                if let removed = ChangesetReviewRules.lineCount(model.files.reduce(0) { $0 + ($1.deletions ?? 0) }, removed: true) {
                                    Text(verbatim: removed).foregroundStyle(T.red)
                                }
                            }
                            // Progress through the set lives with the list (it was
                            // in the comments footer, beside Send).
                            if !model.files.isEmpty {
                                Text("\(model.viewedCount) of \(model.files.count) viewed").accessibilityIdentifier("changeset-viewed-count")
                            }
                        }.font(Typography.ui(size: 10).monospacedDigit()).foregroundStyle(T.fgDim).padding(12)
                        // The scroll position and restore steps read each row by its ID.
                        ForEach(files, id: \.id) { file in fileRow(file).id(file.id) }
                    } else {
                        ForEach(model.fileTreeRows) { row in
                            treeRow(row, files: files, width: wideWidth).id(row.id)
                        }
                    }
                    ForEach(model.nestedTrees, id: \.path) { tree in
                        Button { openTree(tree.path) } label: {
                            HStack { Image(systemName: "arrow.triangle.branch"); Text(verbatim: tree.path.text).lineLimit(2); Spacer(); Image(systemName: "chevron.right") }
                                .font(Typography.code(size: 11)).foregroundStyle(T.fgMuted).padding(12).frame(minHeight: 44)
                        }.buttonStyle(.plain)
                    }
                    if model.omittedFiles > 0 {
                        // Past the listed-entry cap: say how many, never fail.
                        Group {
                            if model.omittedFiles == 1 { Text("1 more file not shown") }
                            else { Text("\(model.omittedFiles) more files not shown") }
                        }
                        .font(Typography.ui(size: 10.5)).foregroundStyle(T.fgDim)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.horizontal, 12)
                        .accessibilityIdentifier("changeset-more-files")
                    }
                    // Beside a diff pane the pane says it, once (and once to VoiceOver).
                    if compact && model.files.isEmpty && model.omittedFiles == 0 { emptyState }
                }.scrollTargetLayout()
            }
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.5) { if compact { listRowsShown.ids = Set($0) } }
            .task(id: compact ? nil : selectedTreeFileID) {
                guard !compact, let id = selectedTreeFileID else { return }
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(id) }
            }
            // Also keyed on the selected row: a restored selection exists only
            // once the list has loaded, after this first runs. Later pages keep
            // the same selection, so they never pull the reader back.
            .task(id: "\(model.showFile)|\(model.selectedFile?.id ?? "")") {
                guard compact, !model.showFile, let id = model.selectedFile?.id ?? listPosition else { return }
                await Task.yield()
                // A far jump lands on estimated row heights: in a 600-file list
                // it stopped ~45 rows short, and jumping to the same row again
                // repeats the same estimate. So step from the rows on screen,
                // whose heights are known, a screenful at a time toward the
                // row, then centre it.
                proxy.scrollTo(id, anchor: .center)
                for _ in 0..<40 {
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled else { return }
                    let files = model.files
                    guard let target = files.firstIndex(where: { $0.id == id }) else { return }
                    let shown = listRowsShown.ids.compactMap { shownID in files.firstIndex { $0.id == shownID } }
                    guard let next = ChangesetReviewRules.listStep(shown: shown, target: target) else {
                        proxy.scrollTo(id, anchor: .center); return
                    }
                    proxy.scrollTo(files[next.index].id, anchor: next.forward ? .bottom : .top)
                }
                // Out of steps in a very long list: land on the row directly.
                if !Task.isCancelled { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .frame(width: compact ? nil : wideWidth).frame(maxWidth: compact ? .infinity : nil, maxHeight: .infinity)
        .overlay(alignment: .trailing) { Rectangle().fill(T.border).frame(width: 0.5) }
        .accessibilityIdentifier("changeset-file-list").stackBoundary()
    }

    private var selectedTreeFileID: String? {
        guard let file = model.selectedFile, file.path == model.readerState.selectedFile else { return nil }
        return file.id
    }

    private var fileCount: some View {
        Group {
            if model.omittedFiles > 0 { Text("\(model.files.count) of \(model.files.count + model.omittedFiles) files") }
            else { Text("\(model.files.count) files") }
        }.accessibilityIdentifier("changeset-files-count")
    }

    @ViewBuilder
    private func treeRow(_ row: ChangesetFileTree.Row, files: [ReviewFileSummary], width: CGFloat) -> some View {
        let indent = min(CGFloat(row.depth) * 14, width * 0.25)
        switch row.entry {
        case let .folder(path):
            ChangesetTreeFolderRow(name: ChangesetReviewRules.displayPath(row.name), path: path, indent: indent,
                expanded: !model.collapsedFolders.contains(path), toggle: { model.toggleFolder(path) })
        case let .file(index):
            let file = files[index]
            ChangesetTreeFileRow(name: ChangesetReviewRules.displayPath(row.name), file: file, indent: indent,
                selected: model.selectedFile?.path == file.path, viewed: model.isViewed(file),
                comments: agentCenter ? model.readerState.drafts.filter { $0.comment.anchor.path == file.path }.count : 0) {
                model.select(file.path)
            }
        }
    }

    /// One file: the row opens it; the viewed circle beside it is its own
    /// 44 pt control that marks the file without opening it. Zero counts are
    /// hidden, and a comment count carries the bubble glyph.
    private func fileRow(_ file: ReviewFileSummary) -> some View {
        let viewed = model.isViewed(file)
        return HStack(spacing: 0) {
            Button {
                listPosition = file.id; model.select(file.path)
            } label: {
                // Status in a fixed column on the name's baseline, so every
                // name starts at one x and the letter labels its row.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: ChangesetReviewRules.statusGlyph(file.change)).foregroundStyle(file.change == "deleted" ? T.red : T.fgMuted)
                        .frame(width: 12)
                    VStack(alignment: .leading, spacing: 4) {
                        let path = ChangesetReviewRules.displayPath(file.path.text) as NSString
                        Text(verbatim: path.lastPathComponent).font(Typography.code(size: 10.5)).foregroundStyle(T.fg)
                        if !path.deletingLastPathComponent.isEmpty {
                            Text(verbatim: path.deletingLastPathComponent).font(Typography.code(size: 10.5)).foregroundStyle(T.fgDim)
                        }
                        if let original = file.originalPath { Text("Renamed from \(Text(ChangesetReviewRules.displayPath(original.text)).font(Typography.code(size: 10.5)))").foregroundStyle(T.fgDim) }
                        if file.binary { Text("Binary or large file").foregroundStyle(T.fgDim) }
                        if file.submodule != nil { Text("Submodule").foregroundStyle(T.fgDim) }
                    }.lineLimit(1)
                    Spacer(minLength: 2)
                    if agentCenter {
                        let count = model.readerState.drafts.filter { $0.comment.anchor.path == file.path }.count
                        if count > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "bubble.left")
                                Text(verbatim: "\(count)")
                            }
                            .foregroundStyle(T.fgDim)
                            .accessibilityElement(children: .ignore).accessibilityLabel(Text("\(count) comments"))
                        }
                    }
                    if let added = ChangesetReviewRules.lineCount(file.additions, removed: false) { Text(verbatim: added).foregroundStyle(T.green) }
                    if let removed = ChangesetReviewRules.lineCount(file.deletions, removed: true) { Text(verbatim: removed).foregroundStyle(T.red) }
                }
                .font(Typography.ui(size: 10.5).monospacedDigit()).padding(.leading, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("changeset-file-" + file.path.text)
            // The glyph keeps its size; the frame around it is the target.
            Button { model.markViewed(file) } label: {
                Image(systemName: viewed ? "checkmark.circle.fill" : "circle")
                    .font(Typography.ui(size: 10.5)).foregroundStyle(T.fgDim)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Mark Viewed").accessibilityAddTraits(viewed ? .isSelected : [])
            .accessibilityIdentifier("changeset-viewed-" + file.path.text)
        }
        .padding(.trailing, 2)
        .background(model.selectedFile?.id == file.id ? T.inputBg : Color.clear)
        .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 0.5) }
        .stackBoundary()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if model.snapshot == nil {
                if model.loading { ProgressView() }
                Text(model.failure == nil ? "Reading changes" : "Could not read changes")
            } else {
                if model.readerState.compare != nil {
                    // Only the tip's side is shown. "No changes between these
                    // branches" was false when the base was ahead, and the way to
                    // its commits is the swap action in the source menu.
                    let swapped = model.readerState.compareSwapped == true
                    let tip = swapped ? comparisonLabel : model.displayBranch
                    let base = swapped ? model.displayBranch : comparisonLabel
                    Text("\(tip) has no changes that aren't on \(base)").multilineTextAlignment(.center)
                        .accessibilityIdentifier("changeset-comparison-empty")
                    Button("Compare \(base) with \(tip)") {
                        model.compare(with: model.readerState.compare, swapped: !swapped)
                    }
                    .modifier(NativeButtonStyle(prominent: true)).buttonBorderShape(.capsule).frame(minHeight: 44)
                    .accessibilityIdentifier("changeset-empty-swap")
                } else {
                    Text("Working tree is clean")
                    if model.canCompare { compareMenu }
                }
            }
        }.font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted).padding(24).frame(maxWidth: .infinity)
    }
    private var branchChooser: some View {
        NavigationStack {
            List(sortedBranches(model.pickerBranches), id: \.ref) { branch in
                Button { model.showBranches = false; model.compare(with: branch.ref) } label: {
                    Text(verbatim: branch.ref.replacingOccurrences(of: "refs/heads/", with: ""))
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("changeset-branch-" + branch.ref)
            }
            .navigationTitle("Compare with Branch…")
            .toolbar { ToolbarItem(placement: .cancellationAction) { SheetCloseButton { model.showBranches = false } } }
        }
        .task { await model.loadPickerBranches() }
    }
    private func sourceControl(compact: Bool) -> some View {
        let compare = model.readerState.compare
        let mainPath = model.mainCheckoutPath
        let branch = model.branch.isEmpty ? "…" : model.branch
        let label = ChangesetSourceLabel.make(treePath: model.directory.text, isMainCheckout: model.directory == mainPath,
            branch: branch, compare: compare, swapped: model.readerState.compareSwapped == true,
            commitCount: model.snapshot?.probe.commitCount.flatMap { Int($0) })
        let trees = model.availableTrees.map { tree in
            ChangesetSourceControl.Tree(path: tree.path,
                title: ChangesetSourceLabel.workingTree(path: tree.path.text, isMainCheckout: tree.path == mainPath,
                    branch: tree.path == model.directory ? branch : tree.branch),
                isCurrent: tree.path == model.directory)
        }
        return ChangesetSourceControl(label: label, trees: trees, defaultBranch: model.defaultComparisonBranch,
            canCompare: model.canChooseComparison, isComparing: compare != nil, compact: compact,
            select: { action in
                switch action {
                case .workingCopy: model.compare(with: nil)
                case .compare(let branch): model.compare(with: branch)
                case .branches: model.showBranches = true
                case .swap: model.compare(with: model.readerState.compare, swapped: model.readerState.compareSwapped != true)
                case .tree(let path): openTree(path)
                case .allTrees: model.showTrees = true
                }
            })
            .equatable()
            .id(ObjectIdentifier(model))
    }
    private var compareMenu: some View {
        Menu {
            ForEach(sortedBranches(model.snapshot?.probe.branches ?? []), id: \.ref) { branch in
                Button { model.showTrees = false; model.compare(with: branch.ref) } label: { Text(verbatim: branch.ref) }
            }
        } label: {
            Label("Compare \(model.displayBranch) with \(comparisonLabel)", systemImage: "arrow.triangle.branch").frame(minHeight: 44)
        }
    }
    private var comparisonLabel: String {
        ChangesetSourceLabel.branchName(model.readerState.compare ?? model.defaultComparisonBranch ?? "…")
    }
    private func sortedBranches(_ branches: [ReviewBranch]) -> [ReviewBranch] {
        let defaultBranch = model.snapshot?.probe.defaultBranch
        return branches.filter { $0.symbolicTarget == nil }.sorted {
            if $0.ref == $1.ref { return false }
            if $0.ref == defaultBranch { return true }
            if $1.ref == defaultBranch { return false }
            return $0.ref < $1.ref
        }
    }

    private func compactFileHeader(canSplit: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    ArtifactChromeButton(symbol: "chevron.left", label: "Back to Files") { model.showFile = false; model.parkOpenComposer() }
                    Text(verbatim: model.selectedFile?.path.text ?? model.directory.text)
                        .font(Typography.code(size: 11)).lineLimit(1).truncationMode(.middle).padding(.trailing, 16)
                }
                .frame(minHeight: 44).artifactFloatingCapsule()
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    ArtifactChromeButton(symbol: model.selectedFile.map(model.isViewed) == true ? "checkmark.circle.fill" : "checkmark.circle",
                        label: "Mark Viewed", enabled: model.selectedFile != nil) { model.markViewed() }
                    Menu {
                        Toggle("Wrap Lines", isOn: Binding(get: { wraps }, set: { model.readerState.wrap = $0 }))
                        Toggle("Full File", isOn: $model.readerState.fullFile)
                        if canSplit { Toggle("Side by Side", isOn: $model.readerState.split) }
                        Button("Previous File") { model.stepFile(forward: false) }
                        Button("Next File") { model.stepFile(forward: true) }
                        Button("Copy Path") { UIPasteboard.general.string = model.selectedFile?.path.text ?? model.directory.text }
                        if agentCenter { Button("Comment on File") { model.commentFile() } }
                    } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .accessibilityIdentifier("changeset-file-options")
                }
                .artifactFloatingCapsule()
            }
            #if DEBUG
            pagingProbeButtons
            #endif
        }
        .font(Typography.ui(size: 10.5).monospacedDigit()).foregroundStyle(T.fgMuted)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .stackBoundary()
    }

    #if DEBUG
    @ViewBuilder private var pagingProbeButtons: some View {
        if model.harnessFrozen, model.selectedFile?.path.text == "large.txt" {
            // Exercise real ScrollView appends without thousands of swipes.
            Button {
                probeEndJump &+= 1
            } label: { Image(systemName: "arrow.down.to.line").frame(width: 44, height: 44) }
            .accessibilityLabel(Text(verbatim: "probe: scroll to loaded end"))
            .accessibilityIdentifier("changeset-probe-page-end")
            .accessibilityValue(Text(verbatim: String(model.loadedFile?.diff.hunks.reduce(0) { $0 + $1.lines.count } ?? 0)))
            // A held next page may already have started at the old
            // footer. Let the probe scroll to the new loaded edge before
            // observing and releasing that pending response.
            .disabled(model.loadingMore && !model.harnessHoldsPages)
            if model.harnessHoldsPages {
                Button { model.releaseHarnessPage() } label: {
                    Image(systemName: "play").frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(verbatim: "probe: release page"))
                .accessibilityIdentifier("changeset-probe-release-page")
                .disabled(!model.loadingMore)
            }
            // The real End (⌘↓ or the menu): reads the rest of the file, then goes to its last row.
            Button { model.jumpToEdge(end: true) } label: {
                Image(systemName: "arrow.down.to.line.compact").frame(width: 44, height: 44)
            }
            .accessibilityLabel(Text(verbatim: "probe: end"))
            .accessibilityIdentifier("changeset-probe-jump-end")
        }
    }
    #endif

    private var wraps: Bool { model.readerState.wrap ?? (UIDevice.current.userInterfaceIdiom == .phone) }
    private var positionCounter: String {
        guard let file = model.loadedFile else { return "" }
        let targets = file.targets
        let index = model.currentChange.flatMap { targets.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        return "\(index) / \(targets.count)" + (file.nextOffset != nil ? "+" : "")
    }

    private func wideToolbar(canSplit: Bool) -> some View {
        HStack(spacing: 4) {
            ArtifactChromeButton(symbol: "sidebar.left", label: model.readerState.filesHidden ? "Show Files" : "Hide Files") {
                model.readerState.filesHidden.toggle()
            }
            .accessibilityIdentifier("changeset-toggle-files")
            sourceControl(compact: false)
            fileCount.foregroundStyle(T.fgDim)
            ChangesetLineTotals(additions: model.fileTree.additions, deletions: model.fileTree.deletions)
            Spacer(minLength: 4)
            Text("\(model.viewedCount) / \(model.files.count) viewed")
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(T.fgMuted)
                .accessibilityIdentifier("changeset-viewed-count")
            Divider().frame(height: 18).accessibilityHidden(true)
            changeStepper
            viewOptions(canSplit: canSplit)
            if agentCenter {
                wideCommentsButton
                wideSendButton
            }
        }
        .font(Typography.ui(size: 11).monospacedDigit())
        .lineLimit(1).padding(.trailing, 8).frame(height: 46)
        // A bar: its labels stop at the largest standard size, as system bars
        // do. At AX5 Send Review spilled over the file header.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .modifier(ChangesetSolidBar())
        .stackBoundary()
    }

    private var changeStepper: some View {
        HStack(spacing: 0) {
            ArtifactChromeButton(symbol: "arrow.up", label: "Previous Change") { model.stepChange(forward: false) }
            Text(verbatim: positionCounter).foregroundStyle(T.fgDim).fixedSize()
                .accessibilityIdentifier("changeset-change-position")
            ArtifactChromeButton(symbol: "arrow.down", label: "Next Change") { model.stepChange(forward: true) }
        }
    }

    private func viewOptions(canSplit: Bool) -> some View {
        Menu {
            if canSplit {
                Section("Layout") {
                    Picker("Layout", selection: $model.readerState.split) {
                        Text("Unified").tag(false)
                        Text("Side by Side").tag(true)
                    }
                    .pickerStyle(.inline).labelsHidden()
                    .accessibilityIdentifier("changeset-layout")
                }
            }
            Section("Contents") {
                Picker("Contents", selection: Binding(get: { model.readerState.fullFile },
                                                      set: { if $0 != model.readerState.fullFile { model.toggleFullFile() } })) {
                    Text("Changes Only").tag(false)
                    Text("Full File").tag(true)
                }
                .pickerStyle(.inline).labelsHidden()
                .accessibilityIdentifier("changeset-contents")
            }
            Toggle("Wrap Lines", isOn: Binding(get: { wraps }, set: { model.readerState.wrap = $0 }))
                .accessibilityIdentifier("changeset-wrap")
        } label: {
            ChangesetBarGlyph(symbol: "gearshape")
        }
        .accessibilityLabel("View Options")
        .accessibilityIdentifier("changeset-view-options")
        .stackBoundary()
    }

    private var wideCommentsButton: some View {
        let count = model.readerState.drafts.count
        return Button { model.showComments.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: model.showComments ? "bubble.left.fill" : "bubble.left").font(.system(size: 13))
                if count > 0 { Text(verbatim: String(count)).font(Typography.ui(size: 10).monospacedDigit()) }
            }
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(T.fgMuted)
        .accessibilityLabel("Comments")
        .accessibilityValue(Text("\(count) comments"))
        .accessibilityAddTraits(model.showComments ? .isSelected : [])
        .accessibilityIdentifier("changeset-review-comments")
    }

    private var wideSendButton: some View {
        let count = model.readerState.drafts.count
        return Button(action: requestSend) {
            HStack(spacing: 4) {
                // As the phone bar: with no agent to send to, the sheet copies.
                Text(recipient == nil ? "Copy Review" : "Send Review")
                Text(verbatim: String(count)).monospacedDigit()
            }
            .opacity(sendAfterRead ? 0 : 1)
            .overlay { if sendAfterRead { ProgressView().controlSize(.small) } }
        }
        .modifier(NativeButtonStyle(prominent: true)).buttonBorderShape(.capsule)
        .fixedSize().frame(minHeight: 44)
        .disabled(model.sending || sendBlocked || model.readerState.composer != nil)
        .accessibilityLabel(recipient == nil ? "Copy Review" : "Send Review")
        .accessibilityValue(Text("\(count) comments"))
        .accessibilityIdentifier("changeset-send")
    }

    private func wideFileHeader(_ file: ReviewFileSummary) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: ChangesetReviewRules.displayPath(file.path.text))
                .font(Typography.code(size: 11)).lineLimit(1).truncationMode(.middle)
                .accessibilityIdentifier("changeset-file-path")
            ArtifactChromeButton(symbol: "doc.on.doc", label: "Copy Path") { UIPasteboard.general.string = file.path.text }
            Spacer(minLength: 0)
            ChangesetFileStats(additions: file.additions, deletions: file.deletions)
            wideViewedButton(file)
            if agentCenter {
                ArtifactChromeButton(symbol: "bubble.left", label: "Comment on File") { openFileComment() }
                    .accessibilityIdentifier("changeset-comment-file")
            }
            wideFileMenu(file)
        }
        .padding(.leading, 10).frame(height: 40)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .modifier(ChangesetSolidBar())
        .stackBoundary()
    }

    private func wideViewedButton(_ file: ReviewFileSummary) -> some View {
        let viewed = model.isViewed(file)
        return Button { model.markViewed() } label: {
            HStack(spacing: 4) {
                Image(systemName: viewed ? "checkmark.square" : "square")
                    .foregroundStyle(viewed ? T.green : T.fgMuted)
                Text("Viewed").font(Typography.ui(size: 11))
            }
            .frame(minWidth: 44, minHeight: 44).padding(.horizontal, 6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(viewed ? .isSelected : [])
        .accessibilityIdentifier("changeset-viewed-" + file.path.text)
    }

    private func wideFileMenu(_ file: ReviewFileSummary) -> some View {
        Menu {
            if agentCenter { Button("Comment on File") { openFileComment() } }
            Button("Copy Path") { UIPasteboard.general.string = file.path.text }
            openFileButton(file)
            Button("Previous File") { model.stepFile(forward: false) }
            Button("Next File") { model.stepFile(forward: true) }
        } label: {
            ChangesetBarGlyph(symbol: "ellipsis")
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("changeset-file-options")
    }

    private func openFileComment() {
        model.commentFile()
        if model.readerState.composer != nil { commentCard.show() }
    }

    @ViewBuilder
    private func openFileButton(_ file: ReviewFileSummary) -> some View {
        if file.binary, file.path.validUTF8, model.directory.validUTF8, let hostID = UUID(uuidString: model.hostID) {
            Button("Open File") {
                openArtifact?(.init(hostID: hostID, target: .file(path: model.directory.text + "/" + file.path.text), origin: .files, sessionID: sessionID))
            }
        }
    }

    @ViewBuilder
    private func diff(compact: Bool, split: Bool, width: CGFloat, height: CGFloat = 0) -> some View {
        if let file = model.selectedFile {
            if model.isCollapsed(file) && !model.revealedFiles.contains(file.path) {
                VStack(spacing: 14) {
                    Text("Generated or large file")
                    Button("Show Diff") { model.reveal() }.frame(minHeight: 44)
                }.font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.snapshot?.emptyPaths.contains(file.path) == true {
                VStack(spacing: 12) {
                    Text("The staged and unstaged edits cancel out")
                    if compact && agentCenter { Button("Comment on File") { model.commentFile() }.frame(minHeight: 44) }
                }.font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loaded = model.loadedFile {
                diffRows(loaded, compact: compact, split: split, width: width, height: height)
            } else {
                VStack(spacing: 12) { if model.loading { ProgressView() }; Text("Reading changes"); Button("Retry") { model.retry() }.frame(minHeight: 44) }
                    .font(Typography.ui(size: 11)).foregroundStyle(T.fgDim).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else { emptyState.frame(maxWidth: .infinity, maxHeight: .infinity) }
    }

    /// The diff's first and last views, which Home and End scroll to.
    static let edgeStartID = "changeset-edge-start"
    static let edgeEndID = "changeset-edge-end"
    private static let inlineCardID = ChangesetDiffItems.cardID

    /// DEBUG: the long-line layout before the D-10 fix, so its probes can
    /// show the failure they guard against (TESSERA_CHANGESET_LEGACY_LONG_LINES=1).
    static var legacyLongLines: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["TESSERA_CHANGESET_LEGACY_LONG_LINES"] == "1"
        #else
        false
        #endif
    }
    /// The longest loaded lines, laid out hidden in the row font: their width
    /// is the unwrapped content's (kept apart from `diffRows` for type-check time).
    private var widthProbe: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.widestLines().enumerated()), id: \.offset) { _, text in
                Text(verbatim: text).font(Typography.code(size: 11)).fixedSize()
            }
        }
        .padding(.leading, ChangesetCodeRow.gutter + 26).padding(.trailing, 16)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { unwrappedWidth = $0 }
        .frame(height: 0).hidden().allowsHitTesting(false).accessibilityHidden(true)
    }
    /// A collapsed run of unchanged lines. Its label stays centred in the
    /// viewport; its band spans every row.
    private func gapRow(_ row: ChangesetDisplayRow, width: CGFloat, rowWidth: CGFloat) -> some View {
        Button { model.expandGap(row.id) } label: {
            Text("Show \(row.gapCount) Unchanged Lines").font(Typography.ui(size: 10).monospacedDigit()).frame(width: width, alignment: .center)
                .frame(minWidth: rowWidth, maxWidth: rowWidth, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(T.fgMuted).background(T.inputBg).id(row.id)
    }
    private func diffRows(_ loaded: ChangesetLoadedFile, compact: Bool, split: Bool, width: CGFloat, height: CGFloat) -> some View {
        let rows = model.rows(split: split)
        let hasCard = !compact && showsCommentCard
        let cardRow = (hasCard ? model.composerRowIndex(split: split) : nil).flatMap { rows.indices.contains($0) ? $0 : nil }
        let items = ChangesetDiffItems(rows: rows, dense: !compact, cardIndex: hasCard ? (cardRow.map { $0 + 1 } ?? 0) : nil)
        let cardScroll = ChangesetCardScroll(anchor: hasCard ? cardRow.map { rows[$0].id } ?? Self.edgeStartID : nil,
                                             file: loaded.diff.path)
        // Lines that end a comment carry a bubble in the gutter.
        let marks = ChangesetReviewRules.commentMarks(agentCenter ? model.selectedDrafts : [])
        // Unwrapped, every row spans the widest line, so a change's fill runs
        // the whole line: rows the viewport's width left the rest of a long
        // line white once it scrolled sideways (peer D-10 r6).
        let unwrapped = !wraps && !split && !Self.legacyLongLines
        let rowWidth = unwrapped ? max(width, unwrappedWidth) : width
        return ScrollViewReader { proxy in
            ScrollView(wraps || split ? [.vertical] : [.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                // A lazy stack takes the viewport's width, not its widest row's:
                // unwrapped lines overflowed it, so the scroll content was no
                // wider than the screen and a sideways drag rebounded (peer
                // D-10). The longest loaded lines, laid out hidden in the row
                // font, give the content its real width.
                if unwrapped { widthProbe }
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Home and End scroll to these, so notes above the first row
                    // and below the last one show too.
                    Color.clear.frame(width: 1, height: 1).id(Self.edgeStartID)
                    if loaded.showsStoppedRow && !loaded.stopped {
                        Text("This read is incomplete; retry to see the rest").font(Typography.ui(size: 11)).foregroundStyle(T.fgDim).padding(12)
                            .accessibilityIdentifier("changeset-stopped")
                    }
                    if model.readerState.fullFile && loaded.full == nil && !loaded.diff.binary {
                        // Unavailable only once the contents were asked for: the
                        // note said so while they loaded (peer D-22).
                        if loaded.contentsAttempted || loaded.stopped || model.failure != nil {
                            Text("Showing changes only; the full file is unavailable").font(Typography.ui(size: 10)).foregroundStyle(T.fgDim).padding(12)
                                .accessibilityIdentifier("changeset-full-unavailable")
                        } else {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Loading the full file…")
                            }.font(Typography.ui(size: 10)).foregroundStyle(T.fgDim).padding(12)
                                .accessibilityElement(children: .combine).accessibilityIdentifier("changeset-full-loading")
                        }
                    }
                    if loaded.diff.hunks.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            if loaded.diff.binary { Text("Binary or large file") }
                            ForEach(Array(loaded.diff.headers.enumerated()), id: \.offset) { _, header in Text(verbatim: header.text) }
                            if compact && agentCenter { Button("Comment on File") { model.commentFile() }.frame(minHeight: 44) }
                            if compact, let file = model.selectedFile { openFileButton(file).frame(minHeight: 44) }
                        }.font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted).padding(16)
                    }
                    ForEach(items) { item in
                        switch item.content {
                        case .card:
                            inlineCommentCard(width: width, height: height)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                                    if old > 0 && new > old && composerFocus && !userScrolling {
                                        proxy.scrollTo(Self.inlineCardID, anchor: .bottomLeading)
                                    }
                                }
                        case let .row(row, gapBefore):
                            diffRow(row, gapBefore: gapBefore, compact: compact, split: split,
                                    width: width, rowWidth: rowWidth, marks: marks)
                        case .foldedGap:
                            Color.clear.frame(height: 0).accessibilityHidden(true)
                        }
                    }
                    if loaded.nextOffset != nil {
                        Button { model.loadMore() } label: {
                            HStack(spacing: 8) {
                                if model.loadingMore { ProgressView().controlSize(.small) }
                                if model.loadingMore { Text("Reading changes") }
                                else { Text("Load") }
                            }
                            .font(Typography.ui(size: 10)).foregroundStyle(T.fgDim)
                            .frame(minWidth: width, maxWidth: width, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(model.loadingMore ? String(localized: "Reading changes") : String(localized: "Load")))
                        .accessibilityIdentifier(model.loadingMore ? "changeset-loading-more" : "changeset-more")
                        .disabled(model.loadingMore)
                        .onAppear { model.pageFooterVisibilityChanged(true) }
                        .onDisappear { model.pageFooterVisibilityChanged(false) }
                    } else if loaded.stopped && loaded.showsStoppedRow {
                        Text("This read is incomplete; retry to see the rest")
                            .font(Typography.ui(size: 10)).foregroundStyle(T.fgDim).padding(12)
                            .accessibilityIdentifier("changeset-stopped")
                    }
                    Color.clear.frame(width: 1, height: 1).id(Self.edgeEndID)

                }
                .frame(width: rowWidth, alignment: .leading)
                .scrollTargetLayout()
                }
                // At least the viewport's height, from the top: a scroll view on
                // both axes centred a shorter diff (a few lines, a binary note)
                // in the middle of the page (the alignment anchor didn't apply).
                .frame(minWidth: width, minHeight: height, alignment: .topLeading)
            }
            // Changing the axes in place kept the old offsets: Wrap Off deep in
            // a wrapped line left the content offset past the shorter rows, a
            // blank diff (peer D-10). A new scroll view restores the viewport.
            .id(Self.legacyLongLines ? false : wraps)
            .scrollDismissesKeyboard(compact ? .automatic : .never)
            // Leading anchors: a centred anchor scrolled a long unwrapped row
            // to its middle.
            .scrollPosition(id: $diffPosition, anchor: .topLeading)
            #if DEBUG
            .onChange(of: probeEndJump) { _, _ in
                // Every tap performs a real scroll, including repeated jumps
                // to the same split ID while additions fill existing cells.
                if let id = model.rows(split: split).last?.id { proxy.scrollTo(id, anchor: .topLeading) }
            }
            #endif
            .onScrollPhaseChange { _, phase in
                userScrolling = phase == .interacting || phase == .decelerating
                if phase == .interacting { model.cancelEdgeJump() }
            }
            .onChange(of: diffPosition) { _, id in
                guard !restoringViewport, let id, userScrolling || model.readerState.viewport == nil else { return }
                // The edge markers stand for the first and last rows.
                let rowID = id == Self.edgeStartID ? model.rows(split: split).first?.id
                    : id == Self.edgeEndID ? model.rows(split: split).last?.id : id
                if let rowID, let row = model.row(id: rowID, split: split), let line = row.new ?? row.old { model.rememberViewport(line, userInitiated: userScrolling) }
            }
            .task(id: split ? 2 : wraps && !Self.legacyLongLines ? 1 : 0) {
                restoringViewport = true
                userScrolling = false
                defer { restoringViewport = false }
                await Task.yield()
                guard !Task.isCancelled, let id = model.viewportRowID(split: split) else { return }
                diffPosition = id
                proxy.scrollTo(id, anchor: .topLeading)
                await Task.yield()
            }
            .modifier(EdgeScrollObserver(model: model) { end in
                proxy.scrollTo(end ? Self.edgeEndID : Self.edgeStartID, anchor: end ? .bottomLeading : .topLeading)
            })
            .onChange(of: model.scrollTarget, initial: true) { _, id in
                if let id {
                    let rowID = model.rows(split: split).first { $0.id == id || $0.old?.id == id || $0.new?.id == id }?.id ?? id
                    proxy.scrollTo(rowID, anchor: composerFocus ? .leading : .topLeading)
                }
            }
            .onChange(of: composerFocus) { _, focused in
                if compact, focused, let selectedRow { withAnimation { proxy.scrollTo(selectedRow, anchor: .leading) } }
            }
            // The card comes into view when it opens or moves, and when the
            // keyboard shrinks the viewport under its focused field. Never when
            // the keyboard goes away: a card scrolled far off loses its field's
            // focus, and following it back would undo the reader's scroll.
            .task(id: cardScroll) {
                guard cardScroll.anchor != nil else { return }
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(Self.inlineCardID, anchor: .bottomLeading) }
            }
            .onChange(of: revealCard) { _, _ in
                if cardScroll.anchor != nil { withAnimation { proxy.scrollTo(Self.inlineCardID, anchor: .bottomLeading) } }
            }
            .onChange(of: height) { old, new in
                if cardScroll.anchor != nil, composerFocus, new < old {
                    Task { @MainActor in await Task.yield(); proxy.scrollTo(Self.inlineCardID, anchor: .bottomLeading) }
                }
            }
        }
        .accessibilityIdentifier("changeset-diff").stackBoundary()
    }
    @ViewBuilder
    private func diffRow(_ row: ChangesetDisplayRow, gapBefore: ChangesetDisplayRow?, compact: Bool, split: Bool,
                         width: CGFloat, rowWidth: CGFloat, marks: ChangesetCommentMarks) -> some View {
        if compact && row.gapCount > 0 {
            gapRow(row, width: width, rowWidth: rowWidth)
        } else if !compact && (row.header != nil || row.gapCount > 0) {
            let gap = row.gapCount > 0 ? row : gapBefore
            ChangesetHunkRow(header: row.header, gapCount: gap?.gapCount ?? 0, width: width, rowWidth: rowWidth) {
                if let gap { model.expandGap(gap.id) }
            }
            .id(row.id)
            .onAppear { if row.header != nil { model.rowAppeared(row.id, split: split) } }
            .onDisappear { if row.header != nil { model.rowDisappeared(row.id, split: split) } }
        } else {
            ChangesetCodeRow(row: row, split: split, wrap: wraps, width: rowWidth,
                selected: isSelected(row), current: model.currentChange?.lineID.map { $0 == row.old?.id || $0 == row.new?.id } ?? false,
                onTap: { line, side in
                    guard agentCenter else { return }
                    if compact { selectedRow = row.id }
                    guard model.selectLine(line, side: side) else {
                        // Too far from the open card to extend it: bring the
                        // card back instead of focusing a field off screen.
                        if !compact && model.readerState.composer != nil { revealCard &+= 1 }
                        return
                    }
                    if !compact && model.readerState.composer != nil { commentCard.show() }
                    composerFocus = true
                },
                comments: rowComments(row, split: split, marks: marks),
                onComment: { id in
                    focusedDraft = id
                    model.showComments = true
                },
                dense: !compact)
                .equatable().id(row.id)
                .onAppear { model.rowAppeared(row.id, split: split) }
                .onDisappear { model.rowDisappeared(row.id, split: split) }
        }
    }

    private func inlineCommentCard(width: CGFloat, height: CGFloat) -> some View {
        ReviewCommentCard(identifier: "changeset-comment-input") {
            composer(availableHeight: min(560, max(0, height - 16)), dismissCard: commentCard.hide)
        }
        .frame(width: ReviewComposerLayout.cardWidth(in: width))
        .frame(width: width)
        .padding(.vertical, 8)
        .id(Self.inlineCardID)
        .stackBoundary()
    }

    private func rowComments(_ row: ChangesetDisplayRow, split: Bool, marks: ChangesetCommentMarks) -> ChangesetRowComments {
        guard !marks.old.isEmpty || !marks.new.isEmpty else { return .init() }
        func mark(_ line: ReviewDiffLine?, _ side: ReviewSide?) -> String? {
            line.flatMap { ChangesetReviewRules.commentMark(marks, kind: $0.kind, oldLine: $0.oldLine, newLine: $0.newLine, side: side) }
        }
        return split ? .init(old: mark(row.old, .old), new: mark(row.new, .new)) : .init(new: mark(row.new ?? row.old, nil))
    }
    private func isSelected(_ row: ChangesetDisplayRow) -> Bool {
        guard !model.readerState.composerOutdated, let anchor = model.readerState.composer else { return false }
        let line = anchor.side == .old ? row.old : row.new
        guard let n = anchor.side == .old ? line?.oldLine : line?.newLine else { return false }
        return n >= anchor.startLine && n <= anchor.endLine
    }

    private func composer(availableHeight: CGFloat, dismissCard: (() -> Void)? = nil) -> some View {
        let anchor = model.readerState.composer
        // A file comment ("Comment on File", c) names the file alone: no line,
        // no quote, and no line to extend. Lines read as the cards do.
        let fileLevel = anchor?.resourceKind == "git-file"
        return ReviewCommentComposer(
            location: composerLocation(anchor, card: dismissCard != nil),
            quote: fileLevel ? "" : anchor?.quotedLines.prefix(3).map(\.text).joined(separator: "\n") ?? "",
            text: $model.readerState.composerText, outdated: model.readerState.composerOutdated, lineHint: !fileLevel,
            codeLocation: dismissCard == nil || fileLevel, codeQuote: true,
            addBlocked: ChangesetReviewRules.commentTooLong(model.readerState.composerText)
                ? String(localized: "This comment is too long. Shorten it to 16 KB or less.") : nil,
            availableHeight: availableHeight,
            identifier: "changeset-comment-input", focus: $composerFocus,
            cancel: { model.cancelComposer(); selectedRow = nil }, add: { model.addComment(); selectedRow = nil },
            dismissCard: dismissCard)
            .onAppear { composerFocus = true }
    }
    private func composerLocation(_ anchor: ReviewAnchor?, card: Bool) -> String {
        guard let anchor else { return "" }
        // A card that can't sit under its own line (outdated, or another
        // file's anchor after a refresh) names the file it will comment on.
        let onItsLine = !model.readerState.composerOutdated && model.loadedFile.map {
            anchor.path == $0.diff.path || (anchor.side == .old && anchor.path == $0.diff.oldPath)
        } == true
        if !card || !onItsLine || anchor.resourceKind == "git-file" { return ChangesetReviewRules.commentLocation(anchor) }
        // The removed side keeps the "(−)" the old heading carried: in a split
        // view the same numbers can name either side.
        let side = anchor.side == .old ? " (−)" : ""
        if anchor.startLine == anchor.endLine { return String(localized: "Comment on line \(anchor.endLine)") + side }
        return String(localized: "Comment on lines \(anchor.startLine)–\(anchor.endLine)") + side
    }

    /// A rounded, full-width card like the document review's: "path:line"
    /// on top, the quoted lines on an accent bar, then the comment. Delete
    /// is in its context menu.
    private func draftCard(_ draft: ChangesetDraft) -> some View {
        let anchor = draft.comment.anchor
        let quote = anchor.resourceKind == "git-file" ? "" : anchor.quotedLines.map(\.text).joined(separator: "\n")
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: ChangesetReviewRules.commentLocation(anchor))
                .font(Typography.code(size: 12)).foregroundStyle(T.fgMuted)
                .lineLimit(1).truncationMode(.middle)
                .accessibilityIdentifier("changeset-comment-location-" + draft.id)
            if draft.outdated { Text("Lines Changed Since").font(Typography.ui(size: 13)).foregroundStyle(T.red) }
            if !quote.isEmpty {
                Text(verbatim: quote).font(Typography.code(size: 12)).foregroundStyle(T.fgMuted).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .reviewQuoteBar()
            }
            Text(verbatim: draft.comment.text).font(Typography.ui(size: 15)).foregroundStyle(T.fg)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemFill), in: shape)
        .overlay(shape.strokeBorder(T.border, lineWidth: 0.5))
        .contentShape(.contextMenuPreview, shape)
        .artifactRowContextMenu {
            Button("Delete Comment", role: .destructive) { model.readerState.drafts.removeAll { $0.id == draft.id } }
                .accessibilityIdentifier("changeset-delete-" + draft.id)
        }
        .id(draft.id).stackBoundary()
    }
    /// The one bar under the thumb (changeset-review B3): files ‹ n of m ›,
    /// the comment count and Send. Change stepping stays on the keyboard: most
    /// files hold one change, so ↑ ↓ buttons repeated ‹ ›. The agent is chosen in the
    /// send sheet. On its side a phone keeps this one row, so the diff keeps
    /// its lines; at large text it wraps to two.
    private var compactBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                if showsSteppers { fileSteppers }
                Spacer(minLength: 4)
                if sendsFromBar { compactComments; compactSend }
            }
            VStack(spacing: 0) {
                if showsSteppers { HStack(spacing: 0) { fileSteppers; Spacer(minLength: 4) } }
                if sendsFromBar { HStack(spacing: 0) { compactComments; Spacer(minLength: 4); compactSend } }
            }
        }
        // No bar-wide foreground style: it would tint Send's label.
        .font(Typography.ui(size: 12).monospacedDigit())
        .padding(.horizontal, 4).artifactFloatingCapsule()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(showsSteppers ? "changeset-navigation" : "changeset-review-bar")
        .padding(.horizontal, 8).padding(.vertical, 4)
        .stackBoundary()
    }
    @ViewBuilder private var fileSteppers: some View {
        ArtifactChromeButton(symbol: "chevron.left", label: "Previous File") { model.stepFile(forward: false) }
        Text(verbatim: "\(model.selectedIndex + 1) / \(model.files.count)").font(Typography.ui(size: 11).monospacedDigit())
            .foregroundStyle(T.fgDim).lineLimit(1).fixedSize()
        ArtifactChromeButton(symbol: "chevron.right", label: "Next File") { model.stepFile(forward: true) }
    }
    private var compactComments: some View {
        let count = model.readerState.drafts.count
        return Button { model.showComments = true } label: {
            HStack(spacing: 3) {
                Image(systemName: count > 0 ? "bubble.left.fill" : "bubble.left")
                Text(verbatim: "\(count)").monospacedDigit()
            }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(T.fgMuted).accessibilityLabel(Text("\(count) comments"))
        .accessibilityIdentifier("changeset-review-comments")
    }
    private var compactSend: some View {
        Button(action: requestSend) {
            Text(recipient == nil ? "Copy Review" : "Send…").lineLimit(1)
                .opacity(sendAfterRead ? 0 : 1)
                .overlay { if sendAfterRead { ProgressView().controlSize(.small) } }
        }
            .modifier(NativeButtonStyle(prominent: true)).buttonBorderShape(.capsule)
            .fixedSize().frame(minHeight: 44)
            .disabled(model.sending || sendBlocked)
            .accessibilityLabel(Text(recipient == nil ? "Copy Review" : "Send…"))
            .accessibilityIdentifier("changeset-review-bar-send")
    }
    /// The compact bar carries Send while Agent Center can take a review and
    /// no comment is being written.
    private var sendsFromBar: Bool { agentCenter && model.readerState.composer == nil }
    private var showsSteppers: Bool {
        model.showFile && !model.files.isEmpty
            && ChangesetReviewRules.showsNavigation(agentCenter: agentCenter, hasComposer: model.readerState.composer != nil)
    }
    /// The comments inspector (a sheet on a phone): grouped system
    /// background, full-width cards, and one footer row with the count and
    /// the prominent Send, as the document review's inspector has.
    private func changesetComments(compact: Bool) -> some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.readerState.drafts.isEmpty {
                            Text("Select lines to comment").font(Typography.ui(size: 13)).foregroundStyle(T.fgMuted).padding(.vertical, 12)
                        }
                        ForEach(model.readerState.drafts) { draft in draftCard(draft) }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                // A gutter mark asked for this comment. The list may only now
                // be appearing (the inspector or sheet opens with the tap), so
                // let it lay out before scrolling.
                .task(id: focusedDraft) {
                    guard let id = focusedDraft else { return }
                    try? await Task.sleep(for: .milliseconds(120))
                    if !Task.isCancelled { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                    // Also when the list closed first, so it doesn't jump to this
                    // comment next time; not when another comment replaced it.
                    if focusedDraft == id { focusedDraft = nil }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            // Wide layouts send from the toolbar; a second prominent button in
            // the rail read as a different action (peer r22).
            .modifier(ChangesetCommentsFooter { if compact && model.readerState.composer == nil { reviewBar } })
            .navigationTitle("Comments").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if compact { SheetCloseButton { model.showComments = false } }
                    else {
                        Button { model.showComments = false } label: {
                            Image(systemName: "sidebar.right").frame(minWidth: 44, minHeight: 44)
                        }.accessibilityLabel("Hide Comments").accessibilityIdentifier("changeset-comments-fold")
                    }
                }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("changeset-comments-inspector")
            .stackBoundary()
        }
    }

    /// "N comments" (secondary) beside one prominent "Send to …"; the agent
    /// is chosen in the send sheet.
    private var reviewBar: some View {
        ReviewSendBar(count: {
            Text("\(model.readerState.drafts.count) comments").frame(minHeight: 44)
                .accessibilityIdentifier("changeset-review-count")
        },
            recipient: recipient,
            disabled: model.sending || sendBlocked, waiting: sendAfterRead, identifier: "changeset-review-bar", prepare: requestSend)
    }
    /// Send and Copy stay available while a background read runs. Drafts are
    /// reconciled at the end of each read, so a press waits for that (peer
    /// S-09: every poll greyed them out, and a large file's read kept them
    /// grey, so a tap fell through to the bar).
    /// Reads are failing and the drafts aren't reconciled: the banner says
    /// why, and a press would only wait for the host to come back.
    private var sendBlocked: Bool { model.readerState.pendingDelivery == nil && model.failure != nil && !model.reviewSendReady }
    private func barSendReadied() { if sendAfterRead { sendAfterRead = false; prepareSend() } }
    private func sheetSendReadied() {
        guard let pending = pendingSheetSend else { return }
        pendingSheetSend = nil
        send(pending.document, expected: pending.expected, to: pending.recipient)
    }
    /// A failed read keeps drafts unreconciled (its banner says why), and a
    /// hidden review sends nothing: either way a waiting press is dropped.
    private func cancelSendWaits() { sendAfterRead = false; pendingSheetSend = nil }
    private func requestSend() {
        guard !model.sending, !sendBlocked else { return }
        if model.reviewSendReady || model.readerState.pendingDelivery != nil {
            sendAfterRead = false; prepareSend()
        } else { sendAfterRead = true }
    }
    private func prepareSend() {
        do {
            let prepared = try model.prepareReview(recipientID: recipient?.id)
            sendError = nil
            model.showSend = true
            preparedReview = prepared
        } catch { model.notice = error.localizedDescription }
    }
    private func sendSheet(_ prepared: ChangesetPreparedReview) -> some View {
        let pending = model.readerState.pendingDelivery
        let note = pending?.note ?? model.readerState.overallNote
        let document = pending?.document ?? prepared.document(overallNote: note)
        let preview = document.preview(overallNote: note)
        let targetID = pending?.recipientID ?? prepared.recipientID
        let target = agents.first(where: { $0.id == targetID }) ?? pending.flatMap { pending in
            coordinator?.presentation.listSnapshot.threads.first { ChangesetAgentChoice.identity($0.id) == pending.recipientID }.map {
                ChangesetAgentChoice(id: pending.recipientID, title: $0.title, detail: $0.providerName, cwd: nil,
                    enqueue: { _ in throw DocumentReviewError.uncertainDelivery })
            }
        }
        return ReviewSendSheet(recipient: target?.title ?? String(localized: "No agent to send to"),
            recipientPicker: agents.isEmpty || pending != nil ? nil : AnyView(SharedReviewAgentPicker(agents: agents, groups: groups, recipient: recipient,
                select: { model.selectedAgent = $0; preparedReview?.recipientID = $0; prepareSend() }, identifier: "changeset-review-bar-agent")),
            note: pending.map { .constant($0.note) } ?? $model.readerState.overallNote,
            json: preview.text ?? "", commentCount: document.comments.count,
            pointer: pending.flatMap { try? ReviewDelivery.pointer(path: $0.path) } ??
                "Review comments: \"${TMPDIR:-/tmp}/tessera-review-<uid>/changeset-….json\" (tessera.changeset-review v1).",
            error: sendError, previewError: preview.failure?.message,
            outdated: model.readerState.drafts.contains(where: \.outdated), sending: model.sending || pendingSheetSend != nil,
            // Enabled through background reads (peer S-09: it greyed on every
            // poll); a press during one waits, since send refuses mid-read.
            sendDisabled: pending == nil && (sendBlocked || preview.text == nil), copyDisabled: preview.text == nil,
            canSend: target != nil, identifier: "changeset-send",
            cancel: { preparedReview = nil; model.showSend = false }, copy: {
                guard let text = preview.text else { return }
                UIPasteboard.general.string = text; model.notice = String(localized: "Review copied")
            }, send: {
                guard pending != nil || preview.text != nil, let recipient = target else { return }
                if pending != nil || (model.reviewSendReady && !model.opening) { send(document, expected: prepared.fingerprint, to: recipient) }
                else { pendingSheetSend = .init(document: document, expected: prepared.fingerprint, recipient: recipient) }
            })
    }
    private func send(_ document: ChangesetReviewDocument, expected: ReviewFingerprint, to recipient: ChangesetAgentChoice) {
        sendError = nil
        let enqueue: @Sendable (String, UUID, Bool) async throws -> Void
        if let presentation = coordinator?.presentation,
           let id = presentation.listSnapshot.threads.first(where: { ChangesetAgentChoice.identity($0.id) == recipient.id })?.id {
            enqueue = { pointer, deliveryID, reconcile in
                if reconcile {
                    // The delivery journal can outlive Agent Center's
                    // in-memory attempt table. Require positive queue evidence.
                    guard await presentation.threadSnapshots[id]?.outgoingMessages?.contains(where: {
                        $0.text == pointer && [.awaitingReceipt, .observed].contains($0.status)
                    }) == true else { throw DocumentReviewError.uncertainDelivery }
                } else {
                    try await presentation.submitDocumentReview(pointer, to: id, deliveryID: deliveryID)
                }
            }
        } else {
            let fixtureEnqueue = recipient.enqueue
            enqueue = { pointer, _, reconcile in
                guard !reconcile else { throw DocumentReviewError.uncertainDelivery }
                try await fixtureEnqueue(pointer)
            }
        }
        Task {
            do { try await model.send(document: document, expected: expected, recipientID: recipient.id, enqueue: enqueue) }
            catch { sendError = error.localizedDescription }
        }
    }
    private func openTree(_ directory: ReviewBytes) {
        if let onOpen = model.onOpenTree { onOpen(directory); return }
        guard let hostID = UUID(uuidString: model.hostID) else { return }
        openArtifact?(.init(hostID: hostID, target: .changes(directory: directory, file: nil, agent: nil), origin: .files, sessionID: sessionID))
    }
    private func failureBanner(_ failure: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
            Text(verbatim: failure).lineLimit(4)
            Spacer()
            Button("Retry") { model.retry() }.frame(minHeight: 44)
        }.font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted).padding(.horizontal, 12).background(T.inputBg)
    }
    /// Nothing covers the review and its host lets it take bare keys: not
    /// locked or obscured, no browser or review sheet, not in a Duo pane.
    private var reviewOwnsKeys: Bool {
        takesKeys && surfaceVisible && !model.showSend && !model.showTrees && !model.showBranches
            && !(paneCompact && model.showComments)
    }

    private func handleKey(_ press: ReviewKeyPress, canSplit: Bool) -> Bool {
        guard reviewOwnsKeys else { return false }
        guard let action = ChangesetReviewKey.route(press.key, editing: composerFocus,
            modified: press.modified, command: press.command, agentCenter: agentCenter) else { return false }
        if action == .escape && (!agentCenter || model.readerState.composer == nil) { return false }
        switch action {
        case .nextChange: model.stepChange(forward: true)
        case .previousChange: model.stepChange(forward: false)
        case .nextFile: model.stepFile(forward: true)
        case .previousFile: model.stepFile(forward: false)
        case .layout: if canSplit { model.readerState.split.toggle() }
        case .fullFile: model.toggleFullFile()
        case .viewed: model.markViewed()
        case .fileStart: model.jumpToEdge(end: false)
        case .fileEnd: model.jumpToEdge(end: true)
        case .comment:
            model.commentCurrent()
            if paneCompact {
                let lineID = model.currentChange?.lineID
                selectedRow = model.rows(split: model.readerState.split && canSplit).first {
                    lineID != nil && ($0.old?.id == lineID || $0.new?.id == lineID)
                }?.id
            } else if model.readerState.composer != nil {
                commentCard.show()
            }
            composerFocus = true
        case .escape: return false // The composer’s cancelAction owns Esc.
        }
        return true
    }
}

struct ChangesetSourceLabel: Equatable {
    let title: String
    let detail: String
    var description: String { "\(title) — \(detail)" }

    static func make(treePath: String, isMainCheckout: Bool, branch: String?, compare: String? = nil,
                     swapped: Bool = false, commitCount: Int? = nil) -> Self {
        guard let compare else {
            return .init(title: workingTree(path: treePath, isMainCheckout: isMainCheckout, branch: branch),
                         detail: String(localized: "Uncommitted changes"))
        }
        let current = branchName(branch), chosen = branchName(compare)
        let base = swapped ? current : chosen
        let tip = swapped ? chosen : current
        let detail: String
        switch commitCount {
        case 1?: detail = String(localized: "1 commit")
        case let count?: detail = String(localized: "\(count) commits")
        case nil: detail = String(localized: "… commits")
        }
        return .init(title: "\(base) ← \(tip)", detail: detail)
    }

    static func workingTree(path: String, isMainCheckout: Bool, branch: String?) -> String {
        let tree = isMainCheckout ? String(localized: "Main checkout") : path.split(separator: "/").last.map(String.init) ?? path
        return "\(tree) · \(branchName(branch))"
    }

    static func branchName(_ ref: String?) -> String {
        guard let ref, !ref.isEmpty else { return "HEAD" }
        for prefix in ["refs/heads/", "refs/remotes/"] where ref.hasPrefix(prefix) {
            return String(ref.dropFirst(prefix.count))
        }
        return ref
    }
}

private struct ChangesetSourceControl: View, Equatable {
    struct Tree: Equatable {
        let path: ReviewBytes
        let title: String
        let isCurrent: Bool
    }
    enum Action {
        case workingCopy, compare(String), branches, swap, tree(ReviewBytes), allTrees
    }

    let label: ChangesetSourceLabel
    let trees: [Tree]
    let defaultBranch: String?
    let canCompare: Bool
    let isComparing: Bool
    let compact: Bool
    let select: (Action) -> Void
    @Environment(\.designTokens) private var T

    // Keep the native menu in place during unrelated live-refresh updates.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label && lhs.trees == rhs.trees && lhs.defaultBranch == rhs.defaultBranch &&
        lhs.canCompare == rhs.canCompare && lhs.isComparing == rhs.isComparing && lhs.compact == rhs.compact
    }

    var body: some View {
        HStack(spacing: 0) { menu }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("changeset-comparison-header", isEnabled: isComparing)
    }

    private var menu: some View {
        Menu {
            Section("Show") {
                Button { if isComparing { select(.workingCopy) } } label: {
                    if isComparing { Text("Uncommitted Changes") }
                    else { Label("Uncommitted Changes", systemImage: "checkmark") }
                }
                .accessibilityAddTraits(isComparing ? [] : .isSelected)
                .accessibilityIdentifier("changeset-working-copy")
                if canCompare {
                    if let defaultBranch, !defaultBranch.isEmpty {
                        Button("Compare with \(ChangesetSourceLabel.branchName(defaultBranch))") { select(.compare(defaultBranch)) }
                            .accessibilityIdentifier("changeset-compare-default")
                    }
                    Button("Compare with Branch…") { select(.branches) }
                        .accessibilityIdentifier("changeset-source-compare")
                    if isComparing {
                        Button("Swap Sides") { select(.swap) }.accessibilityIdentifier("changeset-swap")
                    }
                }
            }
            Section("Working Tree") {
                ForEach(trees, id: \.path) { tree in
                    Button { if !tree.isCurrent { select(.tree(tree.path)) } } label: {
                        if tree.isCurrent { Label { Text(verbatim: tree.title) } icon: { Image(systemName: "checkmark") } }
                        else { Text(verbatim: tree.title) }
                    }
                    .accessibilityAddTraits(tree.isCurrent ? .isSelected : [])
                }
                Button("All Working Trees…") { select(.allTrees) }
            }
        } label: {
            HStack(spacing: 5) {
                if !isComparing { Image(systemName: "arrow.triangle.branch") }
                // The source reads first: what this diff is, then its scope.
                Text(verbatim: label.title).truncationMode(.middle)
                    .font(Typography.ui(size: 12, weight: .semibold)).foregroundStyle(T.fg)
                Text(verbatim: "— " + label.detail).layoutPriority(1)
                if compact { Spacer(minLength: 0) }
                Image(systemName: "chevron.down").font(Typography.ui(size: 10))
            }
            .font(Typography.ui(size: 12).monospacedDigit())
            .lineLimit(1)
            .foregroundStyle(T.fgMuted)
            .padding(.horizontal, 6)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Showing: \(label.description)"))
        .accessibilityValue(isComparing ? Text("Commits only · uncommitted changes are left out") : Text(verbatim: ""))
        .accessibilityIdentifier("changeset-source")
    }
}

private struct ChangesetSolidBar: ViewModifier {
    @Environment(\.designTokens) private var T
    func body(content: Content) -> some View {
        content.background(T.chromeSolidBg)
            .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 0.5) }
    }
}

private struct ChangesetBarGlyph: View {
    let symbol: String
    @Environment(\.designTokens) private var T
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(T.fgMuted)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

private struct ChangesetLineTotals: View {
    let additions: Int?
    let deletions: Int?
    @Environment(\.designTokens) private var T
    var body: some View {
        HStack(spacing: 4) {
            if let added = ChangesetReviewRules.lineCount(additions, removed: false) {
                Text(verbatim: added).foregroundStyle(T.green)
            }
            if let removed = ChangesetReviewRules.lineCount(deletions, removed: true) {
                Text(verbatim: removed).foregroundStyle(T.red)
            }
        }
        .font(Typography.ui(size: 10).monospacedDigit()).lineLimit(1)
    }
}

private struct ChangesetFileStats: View {
    let additions: Int?
    let deletions: Int?
    @Environment(\.designTokens) private var T

    var body: some View {
        if additions != nil || deletions != nil {
            HStack(spacing: 6) {
                ChangesetLineTotals(additions: additions, deletions: deletions)
                proportion
            }
        }
    }

    private var proportion: some View {
        let added = Double(additions ?? 0)
        let removed = Double(deletions ?? 0)
        let total = added + removed
        let filled = [1.0, 5, 15, 40, 100].count { $0 <= total }
        let green: Int
        if added == 0 { green = 0 }
        else if removed == 0 { green = filled }
        else { green = min(filled - 1, max(1, Int((added / total * Double(filled)).rounded()))) }
        return HStack(spacing: 2) {
            ForEach(0..<5) { index in
                Rectangle().fill(index < green ? T.green : index < filled ? T.red : T.border)
                    .frame(width: 5, height: 5)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ChangesetTreeFolderRow: View {
    let name: String
    let path: ReviewBytes
    let indent: CGFloat
    let expanded: Bool
    let toggle: () -> Void
    @Environment(\.designTokens) private var T

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .medium))
                    .frame(width: 10)
                Image(systemName: "folder").font(.system(size: 12))
                Text(verbatim: name).font(Typography.ui(size: 11)).lineLimit(1).truncationMode(.middle)
            }
            .padding(.leading, indent + 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(T.fgMuted)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(expanded ? "Expanded" : "Collapsed"))
        .accessibilityIdentifier("changeset-tree-" + path.text)
        .stackBoundary()
    }
}

private struct ChangesetTreeFileRow: View {
    let name: String
    let file: ReviewFileSummary
    let indent: CGFloat
    let selected: Bool
    let viewed: Bool
    let comments: Int
    let open: () -> Void
    @Environment(\.designTokens) private var T

    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: "doc").font(.system(size: 11)).foregroundStyle(T.fgDim)
                Text(verbatim: name).font(Typography.code(size: 11)).foregroundStyle(T.fg)
                    .lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if comments > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "bubble.left")
                        Text(verbatim: "\(comments)")
                    }
                    .font(Typography.ui(size: 10.5).monospacedDigit()).foregroundStyle(T.fgDim)
                    .accessibilityElement(children: .ignore).accessibilityLabel(Text("\(comments) comments"))
                }
                ChangesetLineTotals(additions: file.additions, deletions: file.deletions)
                Group {
                    if viewed { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(T.green) }
                    else { Color.clear }
                }
                .frame(width: 13, height: 13).accessibilityHidden(true)
            }
            .padding(.leading, indent + 26).padding(.trailing, 9)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            .background(selected ? T.inputBg : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityValue(viewed ? Text("Viewed") : Text(""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("changeset-file-" + file.path.text)
        .stackBoundary()
    }
}

private struct ChangesetHunkRow: View {
    let header: String?
    let gapCount: Int
    let width: CGFloat
    let rowWidth: CGFloat
    let expand: () -> Void
    @Environment(\.designTokens) private var T

    var body: some View {
        HStack(spacing: 6) {
            if gapCount > 0 {
                Button(action: expand) {
                    Image(systemName: "arrow.up.and.down")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 44, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Show \(gapCount) Unchanged Lines"))
            } else {
                Color.clear.frame(width: 6, height: 1).accessibilityHidden(true)
            }
            if let header {
                Text(verbatim: header).font(Typography.code(size: 10))
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 2)
            if gapCount > 0 {
                Text("\(gapCount) unchanged lines")
                    .font(Typography.ui(size: 10).monospacedDigit()).lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(T.fgDim).padding(.trailing, 10)
        .frame(width: width, height: 28).frame(width: rowWidth, alignment: .leading)
        .background(T.inputBg)
        .stackBoundary()
    }
}

private struct ChangesetDiffViewport<Content: View>: View {
    @ViewBuilder var content: (CGFloat, CGFloat) -> Content
    @State private var keyboardOverlap: CGFloat = 0
    var body: some View {
        GeometryReader { geometry in
            let height = max(0, geometry.size.height - keyboardOverlap)
            content(geometry.size.width, height).frame(height: height, alignment: .top)
        }
        .background {
            ReviewKeyboardBoundary { if keyboardOverlap != $0 { keyboardOverlap = $0 } }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .stackBoundary()
    }
}

private struct ChangesetCardScroll: Equatable {
    let anchor: String?
    let file: ReviewBytes
}

/// Projects one card into the lazy list with its own stable identity. Hunk
/// folding looks only at adjacent rows, keeping the reader's paging and row
/// IDs intact without copying the loaded arrays.
struct ChangesetDiffItems: RandomAccessCollection {
    static let cardID = "changeset-comment-card-scroll"
    struct Item: Identifiable {
        enum Content {
            case row(ChangesetDisplayRow, gapBefore: ChangesetDisplayRow?)
            case foldedGap
            case card
        }
        let id: String
        let content: Content
    }

    let rows: [ChangesetDisplayRow]
    let dense: Bool
    let cardIndex: Int?
    var startIndex: Int { 0 }
    var endIndex: Int { rows.count + (cardIndex == nil ? 0 : 1) }
    func index(after index: Int) -> Int { index + 1 }
    func index(before index: Int) -> Int { index - 1 }

    subscript(position: Int) -> Item {
        if position == cardIndex { return Item(id: Self.cardID, content: .card) }
        let index = position - (cardIndex.map { $0 < position } == true ? 1 : 0)
        let row = rows[index]
        if dense, row.gapCount > 0, rows.indices.contains(index + 1), rows[index + 1].header != nil {
            return Item(id: row.id, content: .foldedGap)
        }
        let gap = dense && row.header != nil && index > 0 && rows[index - 1].gapCount > 0 ? rows[index - 1] : nil
        return Item(id: row.id, content: .row(row, gapBefore: gap))
    }
}

/// Home/End's scroll, kept out of the diff's long modifier chain.
/// Reads `edgeScroll` here, not in the diff's body, so Home/End don't re-run the rows.
private struct EdgeScrollObserver: ViewModifier {
    let model: ChangesetReviewModel
    let scroll: (Bool) -> Void
    func body(content: Content) -> some View {
        content.onChange(of: model.edgeScroll) { _, edge in
            scroll(edge.end)
            settle(edge.end) { model.edgeScrollCurrent(edge) }
        }
        // A follow comes with the page it read: go once that page is laid out.
        .onChange(of: model.edgeFollow) { _, _ in settle(true) { model.endPending } }
    }
    /// A far programmatic jump over lazy rows lands on estimated row heights (landscape
    /// iPad: End stopped ~1,200 rows short of line 40,000 in gate45). Each later jump, with
    /// the rows around the landing laid out, lands closer. Jumps again while `current`
    /// holds: a newer Home/End, a step or the user's own scroll ends it.
    private func settle(_ end: Bool, while current: @escaping @MainActor () -> Bool) {
        Task { @MainActor in
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(50))
                guard current() else { return }
                scroll(end)
            }
        }
    }
}

/// The Send waits' observers, kept out of the review body's long modifier
/// chain (one expression there must type-check in reasonable time).
private struct SendWaitObservers: ViewModifier {
    let barReady: Bool, sheetReady: Bool, failure: String?, shown: Bool
    let barReadied: () -> Void, sheetReadied: () -> Void, cancel: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: barReady) { _, ready in if ready { barReadied() } }
            .onChange(of: sheetReady) { _, ready in if ready { sheetReadied() } }
            // Any new failure, including one replacing another, drops a waiting press.
            .onChange(of: failure) { _, failure in if failure != nil { cancel() } }
            .onChange(of: shown) { _, shown in if !shown { cancel() } }
    }
}

struct ChangesetCodeRow: View, Equatable {
    var row: ChangesetDisplayRow
    var split: Bool
    var wrap: Bool
    var width: CGFloat
    var selected: Bool
    var current: Bool
    var onTap: (ReviewDiffLine, ReviewSide?) -> Void
    /// The comments ending on this row's lines (one per side when split).
    var comments = ChangesetRowComments()
    var onComment: (String) -> Void = { _ in }
    var dense = false
    @Environment(\.designTokens) private var T
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.split == rhs.split && lhs.wrap == rhs.wrap && lhs.width == rhs.width && lhs.selected == rhs.selected && lhs.current == rhs.current
            && lhs.comments == rhs.comments && lhs.dense == rhs.dense
    }
    var body: some View {
        Group {
            if let header = row.header {
                Text(verbatim: header).font(Typography.code(size: 10)).foregroundStyle(T.fgDim)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).padding(.horizontal, 12).background(T.inputBg)
            } else if split {
                HStack(spacing: 0) {
                    cell(row.old, side: .old, cellWidth: width / 2)
                    Rectangle().fill(T.border).frame(width: 0.5)
                    cell(row.new, side: .new, cellWidth: width / 2)
                }
            } else { cell(row.new ?? row.old, side: nil, cellWidth: width) }
        }
        .background(selected ? T.accent.opacity(0.14) : Color.clear)
        .overlay(alignment: .leading) { if current { Rectangle().fill(T.fg).frame(width: 2) } }
        .stackBoundary()
    }
    private func cell(_ line: ReviewDiffLine?, side: ReviewSide?, cellWidth: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if let line {
                Text(verbatim: (side == .old ? line.oldLine : line.newLine ?? line.oldLine).map(String.init) ?? "")
                    .font(Typography.code(size: 10)).foregroundStyle(T.fgDim).frame(width: 38, alignment: .trailing)
                // The comment mark's own column, as in Xcode's gutter: numbers
                // stay aligned and five-digit ones keep clear. The tap target
                // is the whole gutter below.
                Group {
                    if comment(side) != nil {
                        Image(systemName: "bubble.left.fill")
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(T.fgMuted)
                            .accessibilityHidden(true)
                    } else { Color.clear }
                }
                .frame(width: ChangesetCodeRow.markColumn, height: 12)
                Text(verbatim: line.kind == .addition ? "+" : line.kind == .deletion ? "−" : " ")
                    .foregroundStyle(line.kind == .addition ? T.green : line.kind == .deletion ? T.red : T.fgDim).frame(width: 14)
                codeCell(line.content.text, width: max(1, cellWidth - ChangesetCodeRow.gutter - 26))
                Spacer(minLength: 12)
            } else { Spacer(minLength: 0) }
        }
        .font(Typography.code(size: 11)).padding(.vertical, dense ? 2 : 6)
        .frame(minWidth: cellWidth, minHeight: dense ? 22 : 44, alignment: .leading)
        .overlay(alignment: .leading) {
            if line != nil, let id = comment(side) { commentTarget(id) }
        }
        .background(line?.kind == .addition ? T.green.opacity(0.08) : line?.kind == .deletion ? T.red.opacity(0.08) : Color.clear)
        // One responder per cell, reading where the tap landed. SwiftUI
        // hit-tests a touch's whole contact area, so a separate gesture on the
        // gutter mark also took taps on the code beside it, and won as the
        // child (the first characters of a commented line showed the comment).
        .contentShape(Rectangle()).onTapGesture(coordinateSpace: .local) { point in
            guard let line else { return }
            if point.x < ChangesetCodeRow.gutter, let id = comment(side) { onComment(id) } else { onTap(line, side) }
        }
    }
    @ViewBuilder private func codeCell(_ text: String, width: CGFloat) -> some View {
        if split && !wrap {
            // Keep both columns and their gutters in view while reading a long line.
            ScrollView(.horizontal) {
                code(text).fixedSize()
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(width: width)
            .foregroundStyle(T.fgMuted)
        } else {
            code(text).foregroundStyle(T.fgMuted)
                .fixedSize(horizontal: !wrap, vertical: true)
                .frame(width: wrap ? width : nil, alignment: .leading)
        }
    }
    /// An unwrapped line of thousands of characters draws as short runs side
    /// by side: as one text run, 145,000 pt wide, it went blank for seconds
    /// under repeated sideways flicks and came back once they stopped (peer
    /// D-10 r6). It stays one element to VoiceOver and the tests.
    @ViewBuilder private func code(_ text: String) -> some View {
        if !wrap && text.utf8.count > Self.runLimit && !Self.legacyLongText {
            HStack(spacing: 0) {
                ForEach(Array(Self.runs(text).enumerated()), id: \.offset) { _, run in Text(verbatim: String(run)) }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: text)).accessibilityAddTraits(.isStaticText)
        } else { Text(verbatim: text) }
    }
    static let runLimit = 1_024
    /// Whole characters, so a run never splits a cluster; about 850 pt each.
    static func runs(_ text: String, length: Int = 128) -> [Substring] {
        var runs: [Substring] = [], start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            runs.append(text[start..<end]); start = end
        }
        return runs
    }
    static var legacyLongText: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["TESSERA_CHANGESET_LEGACY_LONG_TEXT"] == "1"
        #else
        false
        #endif
    }
    private func comment(_ side: ReviewSide?) -> String? { side == .old ? comments.old : comments.new }
    /// Line number (38 pt) plus the comment mark's column.
    static let markColumn: CGFloat = 14
    static let gutter: CGFloat = 38 + markColumn
    /// A commented line's whole number gutter (52 pt wide, the cell's full
    /// height) shows its comment in the comments list; the
    /// code beside it still selects the line. The bubble is drawn on the
    /// number's line above. This element is the gutter for VoiceOver and the
    /// probes; touches go to the cell, whose tap reads where it landed.
    private func commentTarget(_ id: String) -> some View {
        Color.clear.frame(width: ChangesetCodeRow.gutter).frame(maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Show Comment")
            .accessibilityIdentifier("changeset-comment-mark-" + id)
            .accessibilityAction { onComment(id) }
    }
}

/// The comment IDs a code row's gutter marks: `old` for a split row's left
/// cell, `new` for its right cell or the unified line.
struct ChangesetRowComments: Equatable {
    var old: String?
    var new: String?
}

/// The comments footer. On iOS 26 a safe-area bar, so cards scrolling under
/// it get the system's soft edge; before that the bar material. (The
/// document review's inspector footer does the same.)
private struct ChangesetCommentsFooter<Bar: View>: ViewModifier {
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

private struct ChangesetFileHeaderHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ChangesetStatusHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A request for the review's key responder to take the keyboard. `force`
/// takes it from a text input too: the composer or sheet that held it is closing.
/// Not observed: scrolling updates it without redrawing the review.
final class ChangesetShownRows { var ids: Set<String> = [] }

struct ReviewKeyClaim: Equatable {
    private(set) var serial = 0
    private(set) var force = false
    mutating func take(force: Bool) { serial += 1; self.force = force }
}

struct ReviewKeyPress {
    let key: String
    let modified: Bool
    /// ⌘ alone (⌘↑/⌘↓ go to the file's start and end).
    let command: Bool
    init(key: String, modified: Bool, command: Bool = false) { self.key = key; self.modified = modified; self.command = command }
    /// Held, these step on through changes and files.
    static let repeats: Set<String> = ["j", "k", "down", "up", "[", "]"]

    init(_ key: UIKey) {
        switch key.keyCode {
        case .keyboardEscape: self.key = "escape"
        case .keyboardDownArrow: self.key = "down"
        case .keyboardUpArrow: self.key = "up"
        case .keyboardHome: self.key = "home"
        case .keyboardEnd: self.key = "end"
        // Caps Lock alone still means j; Shift (J) stays a different key.
        default: self.key = key.modifierFlags.contains(.shift) ? key.characters : key.charactersIgnoringModifiers
        }
        modified = !key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty
        command = key.modifierFlags.contains(.command) && key.modifierFlags.intersection([.control, .alternate, .shift]).isEmpty
    }
}

/// The review's keys (j/k, [, ], u, f, v, c) arrive at a UIKit first responder.
/// SwiftUI focus can't carry them on iPadOS: a `.focusable()` view takes
/// keyboard focus only through Tab, and focus set from code or by a tap is
/// ignored, so j/k did nothing on opening or after the composer closed.
///
/// It never takes the keyboard from a text field or the terminal unless the
/// claim is forced, and passes every press it doesn't handle up the chain,
/// so ⌘ shortcuts keep working. It takes the keyboard back when a field in
/// its window stops editing with nothing else holding it (Esc in the address
/// bar, as in Safari), and at a touch in the review.
struct ReviewKeyResponder: UIViewRepresentable {
    let claim: ReviewKeyClaim
    let enabled: Bool
    let touchClaims: Bool
    let onFocus: (Bool) -> Void
    let onKey: (ReviewKeyPress) -> Bool

    func makeUIView(context: Context) -> KeyView { KeyView() }
    func updateUIView(_ view: KeyView, context: Context) {
        view.onFocus = onFocus; view.onKey = onKey
        view.enabled = enabled; view.touchClaims = touchClaims
        if view.claim != claim { view.claim = claim; view.take(force: claim.force) }
    }
    static func dismantleUIView(_ view: KeyView, coordinator: ()) { view.tearDown() }

    final class KeyView: UIView, UIGestureRecognizerDelegate {
        var claim = ReviewKeyClaim()
        var enabled = true {
            didSet {
                guard !enabled else { return }
                stopRepeat()
                guard isFirstResponder else { return }
                DispatchQueue.main.async { [weak self] in
                    if let self, !self.enabled, self.isFirstResponder { _ = self.resignFirstResponder() }
                }
            }
        }
        var touchClaims = true
        var onFocus: (Bool) -> Void = { _ in }
        var onKey: (ReviewKeyPress) -> Bool = { _ in false }
        private var pending: Bool?
        /// Presses this view handled; their changes and ends stay here too.
        private var handled: Set<UIPress> = []
        private var repeatTimer: Timer?
        private var repeating: UIPress?
        private var recognizer: UITapGestureRecognizer?
        private var editingEnded: [NSObjectProtocol] = []

        override var canBecomeFirstResponder: Bool { enabled && window != nil }

        func take(force: Bool) {
            guard window != nil else { pending = force; return }
            // After this update: a closing composer or sheet still holds the
            // keyboard now, and a forced claim must outlast its resignation.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.enabled, !self.isFirstResponder else { return }
                if !force, Self.textInputIsActive(in: window) { return }
                let became = self.becomeFirstResponder()
                ReviewComposerTrace.log("review keys take force=\(force) became=\(became)")
            }
        }

        /// In this view's own window, which need not be the key window. The
        /// terminal counts: a review must not take its typing.
        private static func textInputIsActive(in window: UIWindow) -> Bool {
            var pending: [UIView] = [window]
            while let view = pending.popLast() {
                if view.isFirstResponder { return view is UITextInput || view is UIKeyInput }
                pending.append(contentsOf: view.subviews.filter { !$0.isHidden })
            }
            return false
        }

        /// A sheet, popover or alert covers the review: touches on it are not the review's.
        private var covered: Bool {
            guard let root = window?.rootViewController, let presented = root.presentedViewController else { return false }
            return !presented.isBeingDismissed
        }

        func tearDown() {
            stopRepeat(); handled.removeAll()
            editingEnded.forEach(NotificationCenter.default.removeObserver)
            editingEnded = []
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            if isFirstResponder { _ = resignFirstResponder() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let recognizer, recognizer.view !== window { recognizer.view?.removeGestureRecognizer(recognizer); self.recognizer = nil }
            guard let window else { stopRepeat(); handled.removeAll(); return }
            if recognizer == nil {
                let observer = UITapGestureRecognizer()
                observer.cancelsTouchesInView = false
                observer.delaysTouchesBegan = false
                observer.delaysTouchesEnded = false
                observer.delegate = self
                window.addGestureRecognizer(observer)
                recognizer = observer
            }
            if editingEnded.isEmpty {
                editingEnded = [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification].map { name in
                    NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                        MainActor.assumeIsolated {
                            guard let self, self.enabled, let window = self.window,
                                  (note.object as? UIView)?.window === window else { return }
                            self.take(force: false)
                        }
                    }
                }
            }
            if let force = pending { pending = nil; take(force: force) }
            #if DEBUG
            ReviewComposerTrace.witnessTouches(in: window)
            #endif
        }

        /// Watches touches in the window and takes none of them.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Which view a touch reached: the review, or a presentation's dimming view.
            ReviewComposerTrace.log("review touch view=\(touch.view.map { String(describing: type(of: $0)) } ?? "nil")")
            if touchClaims, enabled, !isFirstResponder, !isHidden, !covered, bounds.contains(touch.location(in: self)) { take(force: false) }
            return false
        }

        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { report() }
            return became
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { stopRepeat(); handled.removeAll(); report() }
            return resigned
        }

        /// UIKit can resign this inside a SwiftUI update (a field taking over).
        private func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                ReviewComposerTrace.log("review keys focus=\(self.isFirstResponder)")
                self.onFocus(self.isFirstResponder)
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var rest = Set<UIPress>()
            for press in presses {
                guard let key = press.key else { rest.insert(press); continue }
                let review = ReviewKeyPress(key)
                if onKey(review) {
                    handled.insert(press)
                    // ⌘↑/⌘↓ jump once; held, they'd re-run Home/End every 70 ms.
                    if ReviewKeyPress.repeats.contains(review.key), !review.command { startRepeat(press, review) }
                } else { rest.insert(press) }
            }
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = presses.subtracting(handled)
            if !rest.isEmpty { super.pressesChanged(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = release(presses)
            if !rest.isEmpty { super.pressesEnded(rest, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = release(presses)
            if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
        }

        private func release(_ presses: Set<UIPress>) -> Set<UIPress> {
            if let repeating, presses.contains(repeating) { stopRepeat() }
            return presses.filter { handled.remove($0) == nil }
        }

        /// UIKit sends a held key once; navigation keys repeat as a list does.
        private func startRepeat(_ press: UIPress, _ key: ReviewKeyPress) {
            stopRepeat()
            repeating = press
            let held = ObjectIdentifier(press)
            repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.repeating.map(ObjectIdentifier.init) == held else { return }
                    self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            if self.repeating.map(ObjectIdentifier.init) != held || !self.enabled || !self.onKey(key) { self.stopRepeat() }
                        }
                    }
                }
            }
        }

        private func stopRepeat() {
            repeatTimer?.invalidate(); repeatTimer = nil; repeating = nil
        }
    }
}
