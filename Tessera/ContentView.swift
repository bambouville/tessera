import SwiftUI
import SwiftData
import Combine
import PortForwarding
import TesseraArtifactsCore
import TesseraCore
import TesseraSessionCore
import TmuxControl
import UIKit
#if DEBUG
import CoreFoundation
#endif

extension Notification.Name {
    static let tesseraToggleArtifacts = Notification.Name("tesseraToggleArtifacts")
}

extension View {
    /// Ends a long modifier chain's concrete type here. A view's first render
    /// builds its whole nested value on the main thread: unoptimized code
    /// keeps a copy of the growing value for every link in each getter's
    /// frame, and the Swift runtime recurses once per generic nesting level to
    /// resolve its type. A device gives the main thread 1 MB of stack (a
    /// simulator gives it 8 MB); the root shell and the session views each
    /// outgrew it, so every iPad launch, and every session opened, overflowed.
    /// The wrapped type never changes, so identity and state are kept.
    func stackBoundary() -> AnyView { AnyView(self) }
}

private struct RestoreStateEvent {
    let liveSessionID: UUID
    let persistedHostID: UUID?
    let transport: String
    let state: SessionState
    /// The transport object that published it: a restore can reuse a
    /// snapshot's live session id for a new session.
    let source: AnyObject
}

/// The state each live session's handler last acted on. SwiftUI rebuilds
/// `sessionStatePublisher` on every body evaluation and `@Published` replays
/// the current state to each new subscriber, so most deliveries repeat a
/// state already handled: each one used to persist the restore snapshot (a
/// defaults write), write the share extension's targets and restart the
/// continuity broadcast. Not observed, so recording never renders.
@MainActor
final class SessionStateLedger {
    private struct Entry {
        weak var source: AnyObject?
        let state: SessionState
    }

    private var entries: [UUID: Entry] = [:]

    /// Records a delivery; false when it repeats the state its session
    /// object was last handled in.
    func admit(liveSessionID: UUID, state: SessionState, source: AnyObject) -> Bool {
        if let entry = entries[liveSessionID], entry.source === source, entry.state == state {
            return false
        }
        entries[liveSessionID] = Entry(source: source, state: state)
        return true
    }

    func retain(_ liveSessionIDs: Set<UUID>) {
        entries = entries.filter { liveSessionIDs.contains($0.key) }
    }
}

/// What a restore write reads besides the sessions, the selection and the
/// app phase, which persist on their own changes. Replays of session state
/// used to write after any of these changed.
private struct RestorePersistInputs: Equatable {
    let startupEvaluated: Bool
    let inactivePreserved: Bool
    let windowOpen: Bool
    let cohort: [UUID]
}

private struct ShareExtensionUploadTargetsDocument: Codable {
    var version = 1
    var updatedAt: Date
    var targets: [ShareExtensionUploadTarget]
}

private struct ShareExtensionUploadTarget: Codable {
    var id: UUID
    var label: String
    var isConnected: Bool
    var isConnecting: Bool
    var isActiveSession: Bool
    var isFailed: Bool
    var sessionCwd: String?

    init(candidate: UploadHostCandidate) {
        id = candidate.id
        label = candidate.label
        isConnected = candidate.isConnected
        isConnecting = candidate.isConnecting
        isActiveSession = candidate.isActiveSession
        isFailed = candidate.isFailed
        sessionCwd = candidate.sessionCwd
    }
}

private struct ShareInboxMetadata: Codable {
    var version: Int
    var targetHostID: UUID?
}

private struct ShareInboxQueuedFile {
    let itemID: String
    let inboxURL: URL
    let hostID: UUID?
    let fileURL: URL
}

private struct ActiveShareQueueUpload {
    let itemID: String
    let inboxURL: URL
    let hostID: UUID
    let sourceFileURL: URL
}

private struct ContinuationDraft {
    let descriptor: SessionActivityDescriptor
    let rootHostID: UUID
    let insertedHostIDs: Set<UUID>
}

private struct ContinuityFailureBanner: Identifiable, Equatable {
    enum Source {
        case incoming
        case outgoing
    }

    let id = UUID()
    let source: Source
    let message: String

    var title: String {
        switch source {
        case .incoming:
            String(
                localized: "Couldn't continue session",
                comment: "Alert title when taking over a session from another device fails"
            )
        case .outgoing:
            String(
                localized: "Couldn't make session available",
                comment: "Alert title when offering a session to another device fails"
            )
        }
    }
}

/// One saved-host admission prompt: the first over-limit attempt shows the
/// full explainer, later attempts only the compact limit notice (the store's
/// `hasSeenUnlimitedHostsOffer` presentation flag picks the variant).
private struct UnlimitedHostsPromptItem: Identifiable {
    let id = UUID()
    enum Kind { case explainer, limitNotice }
    var kind: Kind
}

/// A nearby-import quota decision awaiting the user's pick. `respond` is the
/// run-once bridge back into the bootstrap admission continuation.
private struct BootstrapQuotaDecisionItem: Identifiable {
    let id = UUID()
    let plan: BootstrapImportPlan
    let remainingFreeSlots: Int
    let respond: (BootstrapAdmissionResponse) -> Void
}

/// Sheet dismissal can race the user's pick (swipe-away vs. an explicit
/// decision); the checked continuation behind a quota decision must resume
/// exactly once.
private final class BootstrapQuotaResponder {
    private var continuation: CheckedContinuation<BootstrapAdmissionResponse, Never>?

    init(_ continuation: CheckedContinuation<BootstrapAdmissionResponse, Never>) {
        self.continuation = continuation
    }

    func respond(_ response: BootstrapAdmissionResponse) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: response)
    }
}

/// Top-level navigation: NavigationSplitView with a sidebar
/// session/host switcher and a detail pane that shows either a
/// host edit form or a live terminal session.
///
/// Multi-session: all active sessions render in a ZStack in the
/// detail pane. Only the selected session is visible; the others
/// are hidden but alive (TerminalView + SSHSession preserved).
/// The sidebar's "Active" section lets the user switch between them.
struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(HostTerminalBackgroundStore.self) private var hostBackgrounds
    @Environment(ConnectionActivityStore.self) private var connectionActivity
    @Environment(AppLockController.self) private var appLockController
    @Environment(OnboardingController.self) private var onboarding
    @Environment(AppPhase.self) private var appPhase
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SwipePadProfileStore.self) private var swipePadStore
    @Environment(BellController.self) private var bellController
    @Environment(ActivityBroadcaster.self) private var activityBroadcaster
    @Environment(ContinuationCoordinator.self) private var continuationCoordinator
    @Environment(CrossDevicePairingCoordinator.self) private var crossDevicePairingCoordinator
    @Environment(BootstrapCoordinator.self) private var bootstrapCoordinator
    @Environment(EnrollmentCoordinator.self) private var enrollmentCoordinator
    @Environment(HostAccessStore.self) private var hostAccessStore
    @Environment(SpeechDictationController.self) private var dictationController
    /// Optional so a view mounted outside `RootView` (previews, harnesses) falls
    /// back to the shipped chords instead of trapping on a missing store.
    @Environment(ShortcutStore.self) private var shortcutStore: ShortcutStore?

    @State private var activeSessions: [LiveSession] = []
    @State private var selectedItem: SidebarItem?
    /// Whether the session/host sidebar is expanded. Stored as a plain Bool:
    /// the shell is a custom ZStack, not a NavigationSplitView, and comparing
    /// `NavigationSplitViewVisibility.automatic` against `.detailOnly` is
    /// orientation-dependent on iPadOS 26 (equal in portrait, distinct in
    /// landscape), which made the portrait reveal button a no-op.
    @State private var sidebarVisible = true
    /// Measured before a browse page applies the sidebar inset. Agent Center
    /// uses this parent-owned width to collapse the existing sidebar without
    /// feeding its child layout decision back into the measurement.
    @State private var regularShellWidth: CGFloat = 0
    /// A narrow Agent Center normally borrows the sidebar's width, but the
    /// existing reveal control must still let the user inspect navigation.
    /// This override lasts only until the automatic-collapse boundary changes.
    @State private var agentCenterSidebarTemporarilyRevealed = false
    @State private var agentCenterUsesSplitStrip = false
    @State private var restorePrompt: SessionRestorePrompt?
    @State private var restoreAlwaysReopen = false
    @State private var didEvaluateStartupRestore = false
    @State private var sessionStateLedger = SessionStateLedger()
    #if DEBUG
    @State private var onboardingMatrixTask: Task<Void, Never>?
    /// `TESSERA_SHOW_EDGE_PROBE`: the show coordinator's app facts, read by
    /// `SessionShowEdgeLaunchTests` on the production shell.
    @State private var showEdgeProbe: String?
    #endif
    @State private var hasInactivePreservedRestoreSnapshots = false
    @State private var foregroundRestoreTickTask: Task<Void, Never>?
    /// Sessions believed alive when the app last went inactive, each awaiting a
    /// verdict at the next foreground. Entries only ever leave — restored,
    /// confirmed alive, or claimed by the user. Nothing is added while the
    /// window is open, so a replacement that fails cannot re-enter as a fresh
    /// candidate and loop.
    @State private var foregroundRestoreCohort: [SessionRestoreSnapshot] = []
    @State private var foregroundRestoreWindowOpenedAt: Date?
    /// The window's own clock, charged the way the SSH handshake budget is —
    /// in clamped steps, and only while no handshake prompt is up. Kept apart
    /// from `foregroundRestoreWindowOpenedAt`, which stays wall time and is
    /// only asked whether a window exists.
    @State private var foregroundRestoreChargedSeconds: TimeInterval = 0
    @State private var foregroundRestoreLastChargeAt: Date?
    /// Restoring writes snapshots, and writing re-evaluates. Without this the
    /// two would recurse through each other once per cohort entry.
    @State private var foregroundRestoreEvaluating = false

    @State private var agentReconnectSessions: Set<UUID> = []
    @State private var agentReconnectBindingsPending: Set<UUID> = []
    @State private var sessionReconnectAttempts: [UUID: Int] = [:]
    @State private var sessionReconnectWaits: [UUID: SessionReconnectWait] = [:]
    @State private var sessionReconnectTimers: [UUID: Task<Void, Never>] = [:]
    @State private var automaticSessionStarts: Set<UUID> = []
    @State private var sessionReconnectAdmissionWake = ConnectivityRetryWake(observesSystemEvents: false)

    /// Host key verification request from any connecting session.
    @State private var hostKeyRequest: HostKeyVerificationRequest?

    /// Show/hide edges for the tmux grid authority (S2′, §6.9): only a show
    /// or a veil tap may move control. Starts in the background and locked
    /// (fail closed) until the scene phase and the lock state are mirrored
    /// on appear.
    @State private var showEdges = SessionShowCoordinator(
        appForeground: false,
        locked: true
    )

    /// Share-in ("Copy to Tessera"): staged incoming file driving the
    /// Upload sheet. Requests always park first and present only when
    /// no sibling sheet (host-key prompt, restore prompt) is up and the
    /// app is unlocked — two sheets set in one transaction means one
    /// silently never presents.
    @State private var uploadRequest: UploadRequest?
    @State private var pendingUploadRequests: [UploadRequest] = []
    /// Share-in transfers can fail with no panel/strip on screen (the
    /// sheet is long dismissed) — this alert is their only surface.
    @State private var uploadFailureMessage: String?
    @State private var uploadCompletionMessage: String?
    /// Live host rows for the presented Upload sheet. A share often
    /// foregrounds (or relaunches) the app while sessions are still
    /// auto-reconnecting — a snapshot taken at presentation would call
    /// every host disconnected, so rows refresh on session-state
    /// events for as long as the sheet is up.
    @State private var uploadSheetModel = UploadSheetModel()
    /// Hosts with an on-demand cwd discovery running (dedup guard).
    @State private var cwdResolutionsInFlight: Set<UUID> = []
    /// Source inbox item for the currently presented upload sheet when
    /// it came from the screenshot/share extension's per-host queue.
    @State private var activeShareQueueUpload: ActiveShareQueueUpload?

    /// Unlimited Hosts purchase prompt (explainer / compact notice) and the
    /// nearby-import quota decision. Both follow the upload sheet's parking
    /// discipline: park while any sibling sheet (host-key, restore, upload,
    /// each other) or the app lock is up, then re-present from the same
    /// onChange chains.
    @State private var unlimitedHostsPrompt: UnlimitedHostsPromptItem?
    @State private var pendingUnlimitedHostsPrompt: UnlimitedHostsPromptItem?
    @State private var bootstrapQuotaDecision: BootstrapQuotaDecisionItem?
    @State private var pendingBootstrapQuotaDecision: BootstrapQuotaDecisionItem?
    @State private var automaticAgentPermissionTrigger = AgentNotificationPermissionTrigger.none
    @State private var bootstrapAgentNotificationDenied = false
    @State private var bootstrapNotifications = BootstrapNotificationPermissionDeferral()
    /// The single in-flight entitlement wait behind a manual add. Later taps
    /// coalesce onto it instead of spawning parallel retry chains.
    @State private var admissionWaitTask: Task<Void, Never>?
    /// Content-specific cancellation paired with the store's run-once resume
    /// token. Handoff uses this to release ContinuationCoordinator.active when
    /// an offer is declined; manual New Host has no cancellation work.
    @State private var pendingAdmissionCancellation: (() -> Void)?
    @State private var pendingApprovalWasDismissed = false
    @State private var hostAdmissionFailureMessage: String?

    /// Switcher: shared observable mirror of `activeSessions` plus
    /// per-session last-touched timestamps. Read by the command
    /// palette via the environment.
    @State private var sessionRegistry = SessionRegistry()
    @State private var commandPalette = CommandPalette()
    @State private var railActionCenter = SessionRailActionCenter()
    @State private var artifactsStore = ArtifactsStore()
    @State private var artifactOpener = StableOpenArtifactAction()
    #if DEBUG
    @State private var readingFixture: ReadingPlaceShellFixture? = ReadingPlaceShellFixture.isEnabled ? ReadingPlaceShellFixture() : nil
    #endif

    private var readerAgentModel: AgentCenterV2PresentationModel {
        #if DEBUG
        if let readingFixture { return readingFixture.agents }
        #endif
        return agentCenterV2.presentation
    }

    @ViewBuilder
    private var readerArtifactsRoot: some View {
        #if DEBUG
        if let readingFixture { ArtifactsBrowserView(store: readingFixture.artifacts) }
        else { ArtifactsRootView() }
        #else
        ArtifactsRootView()
        #endif
    }

    @Query private var artifactHosts: [PersistedHost]
    /// Production starts inert. `onAppear` applies the persisted Agent Center
    /// preference before any registered session source is allowed to discover.
    /// The shared runtime is the only Agent Center reducer in the app shell.
    @State private var agentCenterV2 = AgentCenterV2Coordinator()
    @State private var programStatusCenter = ProgramStatusCenter()
    @State private var agentCenterReturnItem: SidebarItem?
    @State private var agentCenterReturnTab: CompactRootTab = .hosts
    @State private var artifactsReturnItem: SidebarItem?
    @State private var artifactsReturnTab: CompactRootTab = .hosts

    /// One FileBridge (dedicated SSH + SFTP) per remote endpoint, shared
    /// across all sessions to that host regardless of transport. Bridges
    /// are created lazily by the session views' Files panels; nothing
    /// connects until the user opens a panel.
    @State private var fileBridges = FileBridgeRegistry()
    @State private var compactPresentation = CompactNavigationPresentation()
    @State private var railEdge: HorizontalEdge?
    /// The settled fold in window coordinates.
    @State private var shellFold: DuoFold?
    /// The safe area's bottom in window coordinates, whatever the keyboard.
    @State private var shellSafeBottom: CGFloat = 0
    /// Global frames of the rail-mode tabs' content and of the detail layer
    /// beside the TabView; their difference is the rail the layer must leave.
    @State private var railTabContentFrames: [CompactRootTab: CGRect] = [:]
    @State private var compactOverlayFrame: CGRect = .zero
    /// The window's global frame: the canvas a rail-mode session's picture spans.
    @State private var railCanvas: CGRect?
    @State private var lastRailSessionID: UUID?
    @State private var duoWorkspaceStates: [UUID: DuoWorkspaceState] = [:]
    @State private var duoContextSelections: [UUID: DuoContextSelection] = [:]
    @State private var inactiveDuoWorkspaceState = DuoWorkspaceState()
    @State private var inactiveDuoContextSelection = DuoContextSelection.automatic
    @State private var duoArrangement: DuoPaneArrangement = .single
    @State private var artifactChildSheetPresented = false
    @State private var continuationOverlay: ContinuationOverlayPresentation?
    @State private var continuationLiveSessionID: UUID?
    @State private var continuationConnectionHostID: UUID?
    @State private var continuationCompletionTask: Task<Void, Never>?
    @State private var continuityBroadcastTask: Task<Void, Never>?
    @State private var continuationDraft: ContinuationDraft?
    @State private var continuationSecurityPolicySnapshot:
        ContinuationSecurityPolicySnapshot?
    @State private var crossDeviceSecurityPolicySnapshot:
        ContinuationSecurityPolicySnapshot?
    @State private var enrollmentSecurityPolicySnapshot:
        ContinuationSecurityPolicySnapshot?
    @State private var continuityFailureBanner: ContinuityFailureBanner?
    @State private var continuityFailureDismissTask: Task<Void, Never>?
    @State private var keysPagePresentation = KeysPagePresentationState()
    @State private var settingsReturnItem: SidebarItem?
    @State private var settingsSection: SettingsSection?

    private let sessionRestoreStore = SessionRestoreStore()
    private let shareInboxAppGroupID = "group.com.bambouville.TesseraApp"
    private let shareInboxFolderName = "ShareInbox"
    private let shareInboxTargetsFileName = "upload-targets.json"
    private let shareInboxMetadataFileName = "metadata.json"
    private let shareInboxConsumedDefaultsKey = "ShareInbox.ConsumedIDs"
    private let shareInboxConsumedLimit = 200
    @State private var shareInboxQueued = ShareInboxQueuedSignal()

    #if DEBUG
    /// Test-only fixture seam for production-shell transition coverage. The
    /// companion harness intercepts socket startup so supplied sessions remain
    /// inert while the real ContentView changes shells.
    init(
        debugInitialSessions: [LiveSession] = [],
        debugInitialSelectedItem: SidebarItem? = nil
    ) {
        _activeSessions = State(initialValue: debugInitialSessions)
        _selectedItem = State(initialValue: debugInitialSelectedItem)
        if case .session(let id) = debugInitialSelectedItem {
            _lastRailSessionID = State(initialValue: id)
        }
    }
    #endif

    private var isPhone: Bool {
        CompactLayout.isPhone(horizontalSizeClass)
    }

    private var isRailMode: Bool {
        RailShellPolicy.isRailMode(isPhone: isPhone, railEdge: railEdge)
    }

    /// Laptop pose has no tab bar: its sections ride the switcher instead.
    private var isLaptopShell: Bool {
        LaptopShellPolicy.isLaptopPose(isPhone: isPhone, railEdge: railEdge, fold: shellFold)
    }

    private var selectedRailSessionID: UUID? {
        guard case .session(let id) = selectedItem,
              activeSessions.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    private var compactOverlayBackgroundEdges: Edge.Set {
        RailShellPolicy.overlayIgnoredEdges(isPhone: isPhone, railEdge: railEdge)
    }

    private var railOverlayInset: CGFloat {
        guard isRailMode else { return 0 }
        return RailShellPolicy.overlayRailInset(
            railEdge: railEdge, overlay: compactOverlayFrame,
            tabContent: railTabContentFrames[railOverlayTab]
        )
    }

    /// The tab under the layer. Its frame outlives a visit to another section,
    /// so returning never lays the panes out without the rail first.
    private var railOverlayTab: CompactRootTab {
        switch selectedItem {
        case .session: return .sessions
        case .host: return .hosts
        default: return compactPresentation.tab
        }
    }

    /// The session's terminal theme, for the chrome around it in rail mode:
    /// the rail's backdrop and the docked context.
    private var railSessionTheme: TerminalTheme? {
        guard isRailMode, isSessionSelected else { return nil }
        return TerminalTheme.find(id: appearance.terminalThemeID)
    }

    /// The selected session's background picture. In rail mode it spans the
    /// whole window, one image across both panes, the strip between them and
    /// the rail, each painting its crop through `terminalBackdropCanvas`.
    private var railSessionBackground: ResolvedTerminalBackground? {
        guard railSessionTheme != nil, let id = selectedRailSessionID,
              let live = activeSessions.first(where: { $0.id == id }) else { return nil }
        return ResolvedTerminalBackground.resolve(
            hostID: live.session.terminalSession.host.id,
            appearance: appearance,
            hostStore: hostBackgrounds
        )
    }

    /// The session's canvas for the chrome around its panes in rail mode.
    @ViewBuilder
    private func railSessionCanvas(_ theme: TerminalTheme) -> some View {
        if let background = railSessionBackground {
            TerminalBackdrop(background: background, baseColor: theme.bg)
        } else {
            theme.bg
        }
    }

    private func noteRailTabContentFrame(_ frame: CGRect, for tab: CompactRootTab) {
        if railTabContentFrames[tab] != frame { railTabContentFrames[tab] = frame }
    }

    private var selectedDuoWorkspaceState: Binding<DuoWorkspaceState> {
        guard let id = selectedRailSessionID else { return $inactiveDuoWorkspaceState }
        return Binding(
            get: { duoWorkspaceStates[id] ?? DuoWorkspaceState() },
            set: { state in
                guard activeSessions.contains(where: { $0.id == id }) else { return }
                duoWorkspaceStates[id] = state
            }
        )
    }

    private var duoMainIdealWidth: CGFloat {
        let font = TerminalFontResolver.uiFont(
            id: appearance.terminalFontID,
            size: CGFloat(appearance.fontSize)
        )
        let cell = TerminalCellMetrics.cellSize(font: font, scale: UIScreen.main.scale)
        return RailShellPolicy.mainIdealWidth(
            cellWidth: cell.width,
            isPhone: isPhone,
            cornerInset: SessionView.cornerInset
        )
    }

    private var selectedDuoContextSelection: Binding<DuoContextSelection> {
        guard let id = selectedRailSessionID else { return $inactiveDuoContextSelection }
        return Binding(
            get: { duoContextSelections[id] ?? .automatic },
            set: { selection in
                guard activeSessions.contains(where: { $0.id == id }) else { return }
                duoContextSelections[id] = selection
            }
        )
    }

    private func toggleRailContext() {
        guard isRailMode, selectedRailSessionID != nil else { return }
        selectedDuoWorkspaceState.wrappedValue.toggleContext(arrangement: duoArrangement)
    }

    /// Two panes, beside each other or the context on the laptop's desk: the
    /// context already lists the session's files, so Files opens there
    /// instead of in a sheet over both panes.
    private var duoFilesDocked: Bool { (isRailMode || isLaptopShell) && duoArrangement != .single }

    private var duoShowFilesInContext: DuoPaneAction? {
        guard duoFilesDocked else { return nil }
        return DuoPaneAction { id in showFilesInContext(sessionID: id) }
    }

    private var duoLeaveFilesInContext: DuoPaneAction? {
        guard duoFilesDocked else { return nil }
        return DuoPaneAction { id in leaveFilesInContext(sessionID: id) }
    }

    /// The folder button while the context shows the session's files: the
    /// tab it showed last comes back, and leaving the slot closes the panel.
    /// With no tab for the host, files stay.
    private func leaveFilesInContext(sessionID id: UUID) {
        guard let live = activeSessions.first(where: { $0.id == id }),
              let tabID = DuoContextPolicy.tabLeavingFiles(hostID: live.session.terminalSession.host.id,
                                                           tabs: artifactsStore.state.tabs)
        else { return }
        duoContextSelections[id] = .tab(tabID)
    }

    /// Runs from the panel's animated open: the panes must not inherit its
    /// animation, which would drag a live terminal across the frame.
    private func showFilesInContext(sessionID id: UUID) {
        guard activeSessions.contains(where: { $0.id == id }) else { return }
        // On the laptop's desk the keyboard would cover the files.
        if duoArrangement == .stacked {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            duoContextSelections[id] = .extra("files")
            duoWorkspaceStates[id] = DuoContextPolicy.revealingContext(duoWorkspaceStates[id] ?? DuoWorkspaceState())
        }
    }

    /// Laptop pose: from the fold's bottom to the safe area's, where a
    /// half-height sheet rests instead of ending on the hinge.
    private var laptopDeskHeight: CGFloat? {
        guard isLaptopShell else { return nil }
        return LaptopSheetLayout.deskHeight(safeBottom: shellSafeBottom, fold: shellFold)
    }

    private var shellSafeBottomReader: some View {
        Color.clear
            .ignoresSafeArea(.keyboard)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { bottom in
                if shellSafeBottom != bottom { shellSafeBottom = bottom }
            }
    }
    /// Compact has no multi-session restore chooser. A legacy/default `.ask`
    /// preference therefore means reopen on phone until the user explicitly
    /// chooses the phone's restore-on-launch toggle; the stored preference is
    /// left untouched so opening the same app on iPad still honors "ask".
    private var effectiveSessionRestorePolicy: SessionRestorePolicy {
        SessionRestorePresentationPolicy.effective(
            stored: appearance.sessionRestorePolicy,
            usesCompactShell: isPhone
        )
    }

    private var restorePersistInputs: RestorePersistInputs {
        RestorePersistInputs(
            startupEvaluated: didEvaluateStartupRestore,
            inactivePreserved: hasInactivePreservedRestoreSnapshots,
            windowOpen: foregroundRestoreWindowOpenedAt != nil,
            cohort: foregroundRestoreCohort.map(\.liveSessionID)
        )
    }

    /// The V2 list + detail pair can use the post-sidebar width on a regular
    /// iPad. Below this full-shell boundary, keep the current sidebar intent
    /// but temporarily collapse its presentation so the child receives the
    /// full width. This is deliberately independent of the child's own
    /// list/detail breakpoint, avoiding an inset-width feedback loop.
    private var agentCenterAutomaticallyCollapsesSidebar: Bool {
        !isPhone
            && selectedItem == .agents
            && regularShellWidth > 0
            && regularShellWidth < 920
    }

    private var effectiveRegularSidebarVisible: Bool {
        sidebarVisible
            && (!agentCenterAutomaticallyCollapsesSidebar
                || agentCenterSidebarTemporarilyRevealed)
    }

    private var contentShell: some View {
        let showsAgentCenterStrip = selectedItem == .agents && appearance.agentCenterEnabled
            && ChromeStrip.isIPad && agentCenterUsesSplitStrip
        return ZStack(alignment: .leading) {
            // One detail tree survives the regular/compact shell boundary.
            // SessionView and MoshSessionView own live terminal/tmux state and
            // output-consumer tasks; remounting them on a width change can reset
            // that state or reconnect a failed/disconnected transport. Keep it
            // first: inserting the compact root ahead of this subtree changes
            // its variadic child identity even though detailContent itself is
            // unconditional.
            DuoWorkspace(
                state: selectedDuoWorkspaceState,
                isEnabled: isRailMode && isSessionSelected,
                primaryTakesInput: isSessionSelected,
                mainIdealWidth: isRailMode ? duoMainIdealWidth : 0,
                primaryHasDesk: isPhone && isSessionSelected
            ) {
                detailContent
                    .environment(\.duoFilesDocked, duoFilesDocked)
                    .environment(\.duoShowFilesInContext, duoShowFilesInContext)
                    .environment(\.duoLeaveFilesInContext, duoLeaveFilesInContext)
                    .environment(\.duoPanesOverPicture, railSessionBackground != nil)
                    .background {
                        RailWorkspaceArrangementReader { arrangement in
                            duoArrangement = arrangement ?? .single
                        }
                    }
            } secondary: {
                if let id = selectedRailSessionID, let live = activeSessions.first(where: { $0.id == id }) {
                    // Docked beside the terminal, the context belongs to it,
                    // as the iPad's inspector does.
                    let theme = TerminalTheme.find(id: appearance.terminalThemeID)
                    let tokens = theme.chromeTokens(applying: appearance)
                    let actions = RailShellPolicy.sessionActions(for: id, published: railActionCenter.actions)
                    SessionDuoContextPane(live: live, selection: selectedDuoContextSelection,
                                          filesPanel: actions?.filesPanel, openFiles: actions?.toggleFiles,
                                          filesConnectUnprompted: duoFilesDocked && actions?.filesConnectUnprompted == true,
                                          // A context in a sheet keeps the listing: the panel docks only beside.
                                          openFilesInPlace: duoFilesDocked ? actions?.openFilesInPlace : nil)
                        // The session's picture, drawn behind both panes, runs on under it.
                        .environment(\.designTokens, railSessionBackground == nil ? tokens : tokens.overPicture())
                        .environment(\.colorScheme, theme.isLight ? .light : .dark)
                        .id(live.id)
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if isPhone {
                        // A session's fold strip and pane gaps belong to its
                        // terminal, as does what shows under its context.
                        if let theme = railSessionTheme {
                            railSessionCanvas(theme)
                                .ignoresSafeArea(.all, edges: compactOverlayBackgroundEdges)
                        } else {
                            T.presentationBg
                                .ignoresSafeArea(.all, edges: compactOverlayBackgroundEdges)
                        }
                    }
                }
                .onPreferenceChange(KeyboardSpanningBarFrameKey.self) { keyboardSpanningBar = $0 }
                // Session and host-editor backgrounds ignore their own safe
                // areas. Bound their drawing and input before leaving the
                // rail's inset intact; the other three edges remain full bleed,
                // keyboard included, as before rail mode existed. The accessory
                // bar alone runs on over the rail with the keyboard under it.
                .mask {
                    CompactOverlayMask(
                        bottom: hostsSplitTabBottom, railEdge: railEdge,
                        railInset: railOverlayInset, keyboardBar: keyboardSpanningBar
                    )
                    // A mask draws nothing past its own frame: reach over the
                    // rail for the bar, and inset everything else back off it.
                    .padding(railEdge == .leading ? .leading : .trailing, -railOverlayInset)
                    .ignoresSafeArea(.all, edges: compactOverlayBackgroundEdges)
                }
                .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin in
                    if compactOverlayOrigin != origin { compactOverlayOrigin = origin }
                }
                // Only the compact shell bounds input. A full-frame content
                // shape on this layer in the regular iPad shell won the hit
                // test over the floating "show sidebar" overlay. Switching the
                // shape's kinds rather than the modifier keeps this one detail
                // tree's identity across a width change.
                .contentShape(
                    isPhone ? .interaction : [],
                    CompactOverlayHitShape(
                        bottom: hostsSplitTabBottom.map { $0 - compactOverlayOrigin.y },
                        keyboardBar: keyboardSpanningBar.map {
                            $0.offsetBy(dx: -compactOverlayOrigin.x, dy: -compactOverlayOrigin.y)
                        }
                    )
                )
                // Drawing, input and the panes' container all stop at the rail.
                .padding(railEdge == .leading ? .leading : .trailing, railOverlayInset)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if compactOverlayFrame != frame { compactOverlayFrame = frame }
                }
                .ignoresSafeArea(.container, edges: isRailMode ? compactOverlayBackgroundEdges : [])
                .opacity(!isPhone || isCompactOverlaySelected || showsHostsSplitOverlay ? 1 : 0)
                .allowsHitTesting(!isPhone || isCompactOverlaySelected || showsHostsSplitOverlay)
                .accessibilityHidden(isPhone && !isCompactOverlaySelected && !showsHostsSplitOverlay)
                .stackBoundary()
                .zIndex(isPhone ? 10 : 0)

            if isPhone {
                compactNavigationShell
                    .stackBoundary()
            }

            if !isPhone && effectiveRegularSidebarVisible && isSessionSelected {
                // The regular terminal remains full-width beneath the floating
                // sidebar. This scrim prevents input from reaching it while the
                // sidebar is open and collapses navigation when tapped.
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { collapseSidebar() }
                    .transition(.opacity)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Hide Sidebar")
                    .zIndex(1)
            }

            if !isPhone && effectiveRegularSidebarVisible {
                SessionSidebar(
                    activeSessions: $activeSessions,
                    selectedItem: $selectedItem,
                    onDisconnectSession: dismiss,
                    onNewHost: createAndEditNewHost,
                    onCollapse: collapseSidebar,
                    settingsSection: $settingsSection,
                    artifactCount: artifactsStore.state.tabs.count,
                    onOpenSettings: openSettings,
                    onBackFromSettings: closeSettings,
                    alignsAgentCenterStrip: showsAgentCenterStrip,
                    // The bottom navigation stays reachable while the split search owns the keyboard.
                    keepsNavigationAboveKeyboard: showsAgentCenterStrip && readerAgentModel.keyboardFocus == .search
                )
                .transition(.move(edge: .leading))
                .zIndex(2)
            }
        }
        // Reveal affordance for regular browse pages when the sidebar is hidden.
        .overlay(alignment: .topLeading) {
            if !isPhone && !effectiveRegularSidebarVisible && !isSessionSelected && !pageLeadsSidebarReveal {
                sidebarRevealButton
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea(.container, edges: isPhone ? [] : .horizontal)
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { regularShellWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in
                        regularShellWidth = width
                    }
            }
        }
        .background(T.bg)
        .background {
            Color.clear
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if railCanvas != frame { railCanvas = frame }
                }
                // Read over the whole window, keyboard included, so the
                // fold is reported in window coordinates.
                .onDuoFoldChange { fold in
                    if shellFold != fold { shellFold = fold }
                }
                .ignoresSafeArea()
        }
        .background(shellSafeBottomReader)
        .environment(\.terminalBackdropCanvas, isRailMode ? railCanvas : nil)
        .environment(\.duoWindowFrame, isRailMode ? railCanvas : nil)
        .environment(\.laptopDeskHeight, laptopDeskHeight)
        .environment(\.laptopFoldBottom, laptopDeskHeight == nil ? nil : shellFold?.frame.maxY)
        .onDuoRailEdgeChange { railEdge = $0 }
        .onChange(of: railOverlayInset) { _, inset in
            NSLog(
                "duo-rail inset=%.1f overlay=%@ content=%@", inset, String(describing: compactOverlayFrame),
                railTabContentFrames[railOverlayTab].map { String(describing: $0) } ?? "none"
            )
        }
        // The rail's colours switch with the section at once; a fade would
        // show the next section's rail beside the departing session.
        .animation(isRailMode ? nil : .easeInOut(duration: 0.18), value: isCompactOverlaySelected)
        .animation(.easeInOut(duration: 0.24), value: sidebarVisible)
        .animation(.easeInOut(duration: 0.24), value: agentCenterAutomaticallyCollapsesSidebar)
        .onChange(of: AgentSidebarCollapseContext(
            selection: selectedItem,
            automaticallyCollapses: agentCenterAutomaticallyCollapsesSidebar
        )) { previous, next in
            // Settings replaces the sidebar's contents, so returning preserves
            // the user's reveal on narrow regular layouts.
            if next.automaticallyCollapses, previous.selection != .settings {
                agentCenterSidebarTemporarilyRevealed = false
            }
        }
        .stackBoundary()
        // The four chords below come from the user's keymap, not from literals:
        // these hidden buttons are the *only* registration for ⌘N (the terminal
        // container has no selector for it), so a literal here means the editor
        // records a rebind that never takes effect and an unbind that releases
        // nothing. See `storedKeyboardShortcut(_:in:)`.
        .background(
            Button("New Host", action: createAndEditNewHost)
                .storedKeyboardShortcut(.newHost, in: shortcutStore)
                .opacity(0)
                .frame(width: 0, height: 0)
        )
        .background(
            // Global ⌘K — works even when the focused view doesn't
            // forward keyCommands (host editor, settings, landing).
            // Inside a session SwiftTerm grabs first responder, so
            // `TesseraTerminalContainer` registers its own UIKeyCommand
            // for "k" too; both routes funnel through `openPalette`.
            Button("Open Switcher", action: openPalette)
                .storedKeyboardShortcut(.quickSwitchPalette, in: shortcutStore)
                .opacity(0)
                .frame(width: 0, height: 0)
        )
        .background {
            if appearance.agentCenterEnabled {
                Button(ShortcutAction.toggleAgentCenter.title, action: toggleAgentCenter)
                    .storedKeyboardShortcut(.toggleAgentCenter, in: shortcutStore)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
        .background(
            Button("Toggle Artifacts", action: toggleArtifacts)
                .storedKeyboardShortcut(.toggleArtifacts, in: shortcutStore)
                .opacity(0)
                .frame(width: 0, height: 0)
        )
        .background(
            // Global ⌘, — the platform-standard "open Settings" chord.
            // Covers the landing page, host editor, and other browse
            // pages where no terminal holds first responder. Inside a
            // session SwiftTerm grabs first responder, so
            // `TesseraTerminalContainer` registers its own UIKeyCommand
            // for "," too; both routes funnel through `openSettings`.
            Button("Open Settings", action: openSettings)
                .storedKeyboardShortcut(.openSettings, in: shortcutStore)
                .opacity(0)
                .frame(width: 0, height: 0)
        )
        .environment(sessionRegistry)
        .environment(commandPalette)
        .environment(railActionCenter)
        .environment(agentCenterV2)
        .environment(artifactsStore)
        .environment(\.openArtifact, artifactOpenAction)
        .environment(programStatusCenter)
        .environment(\.programStatusObscured, programStatusObscured)
        .environment(\.artifactPresentationObscured, artifactPresentationObscured)
        .onPreferenceChange(ArtifactCoveringSheetPreferenceKey.self) { artifactChildSheetPresented = $0 }
        .environment(\.duoRailMode, isRailMode)
        .environment(\.duoOpenSwitcher, isRailMode || isLaptopShell ? DuoSwitcherAction { openPalette() } : nil)
        .onChange(of: programStatusObscured, initial: true) { _, obscured in
            programStatusCenter.setApplicationObscured(obscured)
        }
        .onChange(of: appPhase.isActive, initial: true) { _, active in
            programStatusCenter.setApplicationObscured(programStatusObscured)
            programStatusCenter.setApplicationActive(active)
        }
        .environment(fileBridges)
        .onChange(of: artifactsHostDirectory, initial: true) { _, directory in
            artifactsStore.syncHosts(directory)
        }
        .onChange(of: artifactsStore.state.tabs, initial: true) { _, tabs in
            commandPalette.updateArtifacts(tabs)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            artifactsStore.setApplicationForeground(phase != .background)
        }
        // Education is modal: a mounted terminal must not reclaim the keyboard under it.
        .environment(\.onboardingInputSuppressed, onboarding.phase != .inactive)
        .overlay {
            if commandPalette.isOpen {
                CommandPaletteView(
                    palette: commandPalette,
                    sections: laptopPaletteSections,
                    onTmuxClose: sessionRegistry.requestTmuxClose,
                    onTmuxMutation: sessionRegistry.requestTmuxMutation,
                    onCommit: handleCommandPaletteCommit
                )
                // The overlay sits outside this view's environment modifiers.
                .environment(agentCenterV2)
                .environment(artifactsStore)
                .environment(\.openArtifact, artifactOpenAction)
                .environment(programStatusCenter)
                .transition(.opacity)
                .zIndex(50)
            }
        }
        .stackBoundary()
    }

    private var compactNavigationShell: some View {
        compactRootTabs
            .modifier(CompactTabBarMinimization())
            .stackBoundary()
    }

    private var compactRootTabs: some View {
        TabView(selection: compactTabSelection) {
            compactHostsTab
                .compactTabRoot(hidesTabBar: hidesCompactTabBar) { noteTabBarRequest(.hosts, $0) }
                .tag(CompactRootTab.hosts)
                .tabItem {
                    Label("Hosts", systemImage: "server.rack")
                }

            compactSessionsTab
            .compactTabRoot(hidesTabBar: hidesCompactTabBar) { noteTabBarRequest(.sessions, $0) }
            .tag(CompactRootTab.sessions)
            .tabItem {
                Label("Sessions", systemImage: "terminal")
            }
            .badge(compactSessionBadge)

            if appearance.agentCenterEnabled {
                AgentCenterV2RootView(
                    model: readerAgentModel,
                    includesNavigationSidebar: false,
                    onReaderLayoutChange: updateAgentSurfaceDemand
                ) { EmptyView() }
                .compactTabRoot(hidesTabBar: hidesCompactTabBar) { noteTabBarRequest(.agents, $0) }
                .tag(CompactRootTab.agents)
                .tabItem {
                    Label("Agents", systemImage: "sparkles")
                }
                .badge(compactAgentBadge)
            }

            readerArtifactsRoot
                .environment(\.artifactSurfaceVisible, selectedItem == .artifacts)
                .compactTabRoot(hidesTabBar: hidesCompactTabBar) { noteTabBarRequest(.artifacts, $0) }
                .tag(CompactRootTab.artifacts)
                .tabItem {
                    Label("Artifacts", systemImage: "square.stack.3d.up")
                }

            settingsPage
                .compactTabRoot(hidesTabBar: hidesCompactTabBar) { noteTabBarRequest(.settings, $0) }
                .tag(CompactRootTab.settings)
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                }
        }
        .tint(T.accent)
        .background(T.bg)
        .onboardingTabBarAnchors(
            agentCenterEnabled: appearance.agentCenterEnabled,
            isVisible: !isLaptopShell && (isRailMode || !isCompactOverlaySelected)
        )
        .onChange(of: compactPresentation.tab) { previousTab, tab in
            // Rail taps are handled by the binding setter. Programmatic tab
            // reconciliation must keep a newly selected session/host intact.
            if isRailMode { return }
            guard !isCompactOverlaySelected else { return }
            if tab == .artifacts, previousTab != .artifacts {
                if selectedItem != .artifacts { artifactsReturnItem = selectedItem }
                artifactsReturnTab = previousTab
            }
            if tab == .agents, previousTab != .agents {
                if selectedItem != .agents { agentCenterReturnItem = selectedItem }
                agentCenterReturnTab = previousTab
            }
            switch tab {
            case .hosts, .sessions:
                selectedItem = nil
            case .agents:
                selectedItem = .agents
            case .artifacts:
                selectedItem = .artifacts
            case .settings:
                selectedItem = .settings
            }
            updateAgentSurfaceDemand()
        }
    }

    /// Tabs whose pushed page asks to hide the tab bar (an artifact page or an
    /// Agent Center thread on a phone on its side); the selected one decides.
    @State private var tabBarRequests: Set<CompactRootTab> = []
    private var hidesCompactTabBar: Bool {
        LaptopShellPolicy.compactTabBarHidden(laptopPose: isLaptopShell, selected: compactTabSelection.wrappedValue,
                                              requesting: tabBarRequests)
    }
    private func noteTabBarRequest(_ tab: CompactRootTab, _ hides: Bool) {
        guard hides != tabBarRequests.contains(tab) else { return }
        if hides { tabBarRequests.insert(tab) } else { tabBarRequests.remove(tab) }
    }

    /// A disappearing Agents tab must never remain the TabView's selection,
    /// even for the update before the preference's onChange reconciles routes.
    private var compactTabSelection: Binding<CompactRootTab> {
        Binding(
            get: {
                let tab = compactPresentation.tab
                return tab == .agents && !appearance.agentCenterEnabled ? .sessions : tab
            },
            set: { tab in
                let tab = tab == .agents && !appearance.agentCenterEnabled ? .sessions : tab
                if isRailMode {
                    navigateRail(from: compactPresentation.tab, to: tab)
                } else {
                    compactPresentation.tab = tab
                }
            }
        )
    }

    @ViewBuilder
    private var compactHostsTab: some View {
        if isRailMode {
            NavigationStack {
                compactHostsLanding
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                    .ignoresSafeArea(.container, edges: .top)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        noteRailTabContentFrame($0, for: .hosts)
                    }
                    .toolbar {
                        RailSessionToolbar(
                            sessionID: nil,
                            actions: nil,
                            onBack: { selectedItem = nil },
                            onOpenPalette: openPalette,
                            onToggleContext: toggleRailContext,
                            showsContext: false,
                            onNewHost: createAndEditNewHost
                        )
                    }
            }
        } else {
            compactHostsLanding
        }
    }

    @State private var hostsFold: DuoFold?
    @State private var hostsSearch = ""
    @State private var hostsUsesSharedSearch = false
    @State private var hostsSearchFocused = false
    @State private var hostsLastEditorSize: CGSize?
    @State private var hostsContainerSize: CGSize = .zero
    /// The Hosts tab's content bottom, above the tab bar, in global space.
    @State private var hostsTabContentMaxY: CGFloat?
    @State private var compactOverlayOrigin: CGPoint = .zero
    /// The session's accessory bar while it spans the docked keyboard, which
    /// runs under the rail too.
    @State private var keyboardSpanningBar: CGRect?

    private var hasHostsLaptopFold: Bool {
        isPhone && hostsFold?.splitsSideBySide == false
    }

    private var selectedHostsHostID: UUID? {
        guard case .host(let id) = selectedItem else { return nil }
        return id
    }

    /// The shell's overlay visibility and hit testing include this even with
    /// no host selected; the split list and its empty detail remain present.
    private var showsHostsSplitOverlay: Bool {
        guard isPhone,
              selectedHostsHostID != nil || (selectedItem == nil && compactPresentation.tab == .hosts) else { return false }
        return hostsLayout(container: hostsContainerSize, selectedHostID: selectedHostsHostID).isSplit
    }

    /// With no host selected, a split without a rail still belongs to the Hosts
    /// tab, so it stops above the tab bar (global y). An editor covers the bar
    /// as it does on every iPhone. Laptop pose has no bar to stop above.
    private var hostsSplitTabBottom: CGFloat? {
        guard showsHostsSplitOverlay, !isRailMode, !isLaptopShell, selectedHostsHostID == nil else { return nil }
        return hostsTabContentMaxY
    }

    private func noteHostsFold(_ settledFold: DuoFold?) {
        if isRailMode || settledFold != nil { hostsUsesSharedSearch = true }
        if hostsFold != settledFold { hostsFold = settledFold }
    }

    private func hostsLayout(container: CGSize, selectedHostID: UUID?) -> HostsSplitLayout {
        HostsSplitLayout.layout(
            isPhone: isPhone, isRailMode: isRailMode, container: container,
            fold: hostsFold, selectedHostID: selectedHostID,
            isSearching: hostsSearchFocused, retainedEditorSize: hostsLastEditorSize
        )
    }

    @ViewBuilder
    private var compactHostsLanding: some View {
        if isRailMode || hasHostsLaptopFold {
            GeometryReader { geometry in
                let layout = hostsLayout(container: geometry.size, selectedHostID: selectedHostsHostID)
                Group {
                    if layout.isSplit {
                        // The split's one list lives beside the stable editor
                        // in the overlay, including while nothing is selected.
                        Color.clear
                    } else {
                        landing
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if hostsContainerSize != frame.size { hostsContainerSize = frame.size }
                    if hostsTabContentMaxY != frame.maxY { hostsTabContentMaxY = frame.maxY }
                }
            }
            .background {
                // Read against the keyboard-free frame: typing on the desk
                // ends the landing at the fold's top, and the split must hold.
                Color.clear
                    .ignoresSafeArea(.keyboard)
                    .onDuoFoldChange(noteHostsFold)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            landing.onDuoFoldChange(noteHostsFold)
        }
    }

    private func hostsSplitLanding(_ layout: HostsSplitLayout) -> some View {
        ZStack(alignment: .topLeading) {
            landing(isSplit: layout.isSplit)
                .frame(width: layout.list.width, height: layout.list.height)
                .clipped()
                .position(x: layout.list.midX, y: layout.list.midY)
            if layout.detailContent == .empty {
                hostsEmptyDetail
                    .frame(width: layout.detail.width, height: layout.detail.height)
                    .clipped()
                    .position(x: layout.detail.midX, y: layout.detail.midY)
            }
            if case .listBesideDetail = layout.arrangement, hostsFold == nil {
                Rectangle()
                    .fill(T.border)
                    .frame(width: 0.5, height: layout.list.height)
                    .offset(x: layout.list.maxX - 0.25)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T.bg)
    }

    private var hostsEmptyDetail: some View {
        VStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(T.fgDim)
                .accessibilityHidden(true)
            Text("Select a host")
                .font(Typography.ui(size: 13))
                .foregroundStyle(T.fgMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T.panelBg.opacity(0.65))
        .background(.regularMaterial)
        .overlay { Rectangle().stroke(T.border, lineWidth: 0.5) }
        .accessibilityIdentifier("duo-hosts-empty-detail")
    }

    @ViewBuilder
    private var compactSessionsTab: some View {
        if isRailMode {
            NavigationStack {
                compactSessionsPage
                    // The session's layer leaves the rail to the TabView, so
                    // the rail's backdrop is this tab's: the terminal's colour.
                    .overlay {
                        if let theme = railSessionTheme {
                            railSessionCanvas(theme)
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                    .toolbarColorScheme(railSessionTheme.map { $0.isLight ? .light : .dark }, for: .navigationBar, .tabBar)
                    .ignoresSafeArea(.container, edges: .top)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        noteRailTabContentFrame($0, for: .sessions)
                    }
                    .toolbar {
                        RailSessionToolbar(
                            sessionID: selectedRailSessionID,
                            actions: railActionCenter.actions,
                            onBack: { selectedItem = nil },
                            onOpenPalette: openPalette,
                            onToggleContext: toggleRailContext,
                            showsContext: duoArrangement != .single,
                            contextShown: selectedDuoWorkspaceState.wrappedValue
                                .showsContextPane(arrangement: duoArrangement),
                            onNewHost: createAndEditNewHost
                        )
                    }
                    .duoRailPrefersActions(RailShellPolicy.prefersRailActions(
                        sessionShown: selectedRailSessionID != nil,
                        otherTabBadged: appearance.agentCenterEnabled && compactAgentBadge > 0
                    ))
            }
        } else {
            compactSessionsPage
        }
    }

    private var compactSessionsPage: some View {
        CompactSessionsPage(
            activeSessions: activeSessions,
            onSelectSession: selectSession,
            onDisconnectSession: dismiss
        )
    }

    private func navigateRail(from previousTab: CompactRootTab, to tab: CompactRootTab) {
        if tab == .artifacts, previousTab != .artifacts {
            if selectedItem != .artifacts { artifactsReturnItem = selectedItem }
            artifactsReturnTab = previousTab
        }
        if tab == .agents, previousTab != .agents, appearance.agentCenterEnabled {
            if selectedItem != .agents { agentCenterReturnItem = selectedItem }
            agentCenterReturnTab = previousTab
        }
        let selection = RailNavigationPolicy.selection(
            previousTab: previousTab,
            newTab: tab,
            currentSelection: selectedItem,
            lastSessionID: lastRailSessionID,
            liveSessionIDs: Set(activeSessions.map(\.id)),
            agentCenterEnabled: appearance.agentCenterEnabled
        )
        let visibleTab = RailNavigationPolicy.visibleTab(tab, agentCenterEnabled: appearance.agentCenterEnabled)
        if compactPresentation.tab != visibleTab { compactPresentation.tab = visibleTab }
        if case .session(let id) = selection {
            selectSession(id)
        } else {
            selectedItem = selection
        }
        updateAgentSurfaceDemand()
    }

    /// Laptop pose: the switcher carries the sections, laid out like the tab
    /// bar it replaces, and hangs above the fold.
    private var laptopPaletteSections: CommandPaletteSections? {
        guard isLaptopShell, let fold = shellFold else { return nil }
        return CommandPaletteSections(
            sections: LaptopShellPolicy.sections(agentCenterEnabled: appearance.agentCenterEnabled),
            current: compactTabSelection.wrappedValue,
            foldTop: fold.frame.minY,
            badges: [.sessions: compactSessionBadge, .agents: compactAgentBadge],
            onSelect: selectLaptopSection
        )
    }

    /// A section does what its tab would. From a session or host editor,
    /// which the tab bar never shows beside it, it leaves that first.
    private func selectLaptopSection(_ tab: CompactRootTab) {
        let change = LaptopShellPolicy.change(
            to: tab,
            currentTab: compactPresentation.tab,
            currentSelection: selectedItem,
            agentCenterEnabled: appearance.agentCenterEnabled
        )
        switch change {
        case .stay:
            break
        case .selectTab(let tab):
            compactTabSelection.wrappedValue = tab
        case .leave(let destination, let tab):
            // A destination's own onChange keeps the return route, as
            // ⌘⇧A and the artifacts chord do.
            selectedItem = destination
            if destination == nil { sidebarVisible = true }
            compactPresentation.tab = tab
        }
    }

    private var settingsPage: some View {
        SettingsPageView(
            selectedSection: $settingsSection,
            keysPagePresentation: keysPagePresentation,
            onUploadDiagnosticLog: uploadDiagnosticLog
        )
    }

    private var isCompactOverlaySelected: Bool {
        switch selectedItem {
        case .session, .host:
            return true
        default:
            return false
        }
    }

    private var programStatusObscured: Bool {
        artifactPresentationObscured
            || !isSessionSelected
            || (isPhone && !isCompactOverlaySelected)
    }

    private var artifactPresentationObscured: Bool {
        appLockController.isLocked
            || artifactChildSheetPresented
            || hostKeyRequest != nil
            || restorePrompt != nil
            || uploadRequest != nil
            || unlimitedHostsPrompt != nil
            || bootstrapQuotaDecision != nil
            || continuationOverlay != nil
            || bootstrapCoordinator.isPresented
            || crossDevicePairingCoordinator.showsPresentation
            || enrollmentCoordinator.phase.isPresented
            || onboarding.phase != .inactive
            || uploadFailureMessage != nil
            || uploadCompletionMessage != nil
            || hostAdmissionFailureMessage != nil
            || commandPalette.isOpen
    }

    private var compactSessionBadge: Int {
        // The same records the iPad chip counts: agents (Agent Center on)
        // and every program reporting its own status.
        programStatusCenter.counts(agentCenter: agentCenterV2).total
    }

    private var compactAgentBadge: Int {
        let counts = agentCenterV2.attentionBadgeCounts
        return counts.waiting + counts.finished
    }

    /// Keep the compact shell ready for the authoritative regular route before
    /// it is mounted, then run the same reconciliation again at the actual
    /// width boundary as a safety net for restore/lifecycle updates.
    private func reconcileCompactPresentation(with selection: SidebarItem?) {
        compactPresentation.reconcile(
            with: selection,
            agentCenterEnabled: appearance.agentCenterEnabled
        )
    }

    private var agentAwareContent: some View {
        contentShell
        // First-launch walkthrough. Mounted last so it floats above the sidebar
        // (zIndex 2) and the command palette (zIndex 50). `overlayPreferenceValue`
        // resolves the onboarding anchors published by the landing CTA and the
        // sidebar navigation rows — descendants of this ZStack — so the overlay can
        // spotlight elements that live in different subtrees.
        .overlayPreferenceValue(OnboardingAnchorKey.self) { anchors in
            GeometryReader { proxy in
                OnboardingOverlay(
                    controller: onboarding,
                    anchors: anchors,
                    geometry: proxy,
                    compact: isPhone
                )
            }
            .ignoresSafeArea()
        }
        .onChange(of: activeSessions.map(\.id), initial: true) { _, newIDs in
            let liveIDs = Set(newIDs)
            duoWorkspaceStates = RailShellPolicy.workspaceStates(duoWorkspaceStates, liveSessionIDs: liveIDs)
            duoContextSelections = DuoContextPolicy.retainedSelections(duoContextSelections, liveSessionIDs: liveIDs)
            if let id = lastRailSessionID, !liveIDs.contains(id) { lastRailSessionID = nil }
        }
        .onChange(of: activeSessions.map(\.id)) { oldIDs, newIDs in
            // A closed session's controller is going away. A replaced one was
            // already renamed in place by `replaceSlot`.
            for removed in Set(oldIDs).subtracting(newIDs) {
                showEdges.removeSlot(removed)
                clearSessionReconnect(removed)
                agentReconnectSessions.remove(removed)
                agentReconnectBindingsPending.remove(removed)
                automaticSessionStarts.remove(removed)
            }
            sessionStateLedger.retain(Set(newIDs))
            sessionRegistry.syncActiveSessions(activeSessions)
            artifactsStore.updateSessions(activeSessions)
            refreshCommandPaletteSnapshot()
            logRestoreDiag(
                "active-sessions-changed count=\(activeSessions.count) sessions=\(activeSessionSummary())"
            )
            persistRestoreSnapshots()
            refreshUploadCandidatesIfPresented()
            publishShareExtensionTargets(reason: "active-sessions")
            presentQueuedShareForSelectedHostIfClear(reason: "active-sessions")
        }
        .onChange(of: selectedItem) { oldValue, newValue in
            if newValue == .settings, oldValue != .settings,
               SettingsSection.legacyDestination(for: oldValue) == nil {
                settingsReturnItem = oldValue
            }
            // The tunnels page left the sidebar: its pages are artifact tabs.
            if newValue == .tunnels {
                selectedItem = .artifacts
                return
            }
            if let section = SettingsSection.legacyDestination(for: newValue) {
                if oldValue != .settings { settingsReturnItem = oldValue }
                settingsSection = section
                selectedItem = .settings
                reconcileCompactPresentation(with: .settings)
                return
            }
            if newValue == .agents, oldValue != .agents {
                agentCenterReturnItem = oldValue
                if compactPresentation.tab != .agents {
                    agentCenterReturnTab = compactPresentation.tab
                }
            }
            if newValue == .artifacts, oldValue != .artifacts {
                artifactsReturnItem = oldValue
                if compactPresentation.tab != .artifacts {
                    artifactsReturnTab = compactPresentation.tab
                }
            }
            // A nil selection means the regular Hosts destination, but in the
            // compact shell it also represents the Sessions root. Preserve a
            // compact tab the user just chose; regular navigation and the
            // actual regular -> compact boundary remain authoritative.
            if !isPhone || newValue != nil {
                reconcileCompactPresentation(with: newValue)
            }
            if case .session(let id) = newValue {
                lastRailSessionID = id
                sessionRegistry.markTouched(id)
            }
            logRestoreDiag(
                "selected-changed selected=\(sidebarItemDescription(newValue)) active=\(appPhase.isActive)"
            )
            persistRestoreSnapshots()
            refreshUploadCandidatesIfPresented()
            publishShareExtensionTargets(reason: "selected")
            presentQueuedShareForSelectedHostIfClear(reason: "selected")
            updateAgentSurfaceDemand()
        }
        .onChange(of: isPhone, initial: true) { _, usesCompactShell in
            if selectedItem == .tunnels {
                selectedItem = .artifacts
            }
            if let section = SettingsSection.legacyDestination(for: selectedItem) {
                settingsSection = section
                selectedItem = .settings
            }
            guard usesCompactShell else { return }
            reconcileCompactPresentation(with: selectedItem)
        }
        .onChange(of: commandPalette.isOpen) { _, _ in
            updateAgentSurfaceDemand()
        }
        .onChange(of: agentCenterV2.presentation.listSnapshot) { _, _ in
            refreshCommandPaletteSnapshot()
        }
        .onChange(of: agentCenterV2.liveAttentionCounts) { _, _ in
            // Unfiltered: an agent hidden by the list's search still counts.
            updateAgentAttentionBackgroundKeepAlive(reason: "agent-activity")
        }
        .onChange(of: appearance.agentCenterEnabled) { _, enabled in
            if !enabled, selectedItem == .agents {
                toggleAgentCenter()
            }
            updateAgentV2Experiment(enabled: enabled)
            updateAgentAttentionBackgroundKeepAlive(reason: "agent-center-setting")
            refreshCommandPaletteSnapshot()
            updateAgentSurfaceDemand()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .tesseraToggleArtifacts
        )) { _ in
            toggleArtifacts()
        }
        .onChange(of: appearance.agentCenterNotificationsEnabled) { _, enabled in
            updateAgentV2NotificationDelivery(enabled: enabled)
            updateAgentAttentionBackgroundKeepAlive(reason: "notification-setting")
        }
        .stackBoundary()
    }

    private var presentedContent: some View {
        agentAwareContent
        .background {
            continuationLifecycleObserver
            hostAccessAdmissionPresenter
            hostAdmissionFailurePresenter
            automaticAgentNotificationPermissionObserver
        }
        .overlay {
            if let continuationOverlay {
                ContinuationOverlayView(
                    presentation: continuationOverlay,
                    onDismiss: {
                        continuationCompletionTask?.cancel()
                        continuationCompletionTask = nil
                        self.continuationOverlay = nil
                        continuationLiveSessionID = nil
                        continuationConnectionHostID = nil
                        continuationCoordinator.finishActive()
                    }
                )
                .zIndex(100)
            }
        }
        .overlay {
            bootstrapFlowOverlay
        }
        .overlay {
            if crossDevicePairingCoordinator.showsPresentation {
                CrossDevicePairingView(coordinator: crossDevicePairingCoordinator,
                                       onReceivedSetupFinished: showBootstrapHosts)
                    .zIndex(115)
            }
        }
        .overlay {
            if enrollmentCoordinator.phase.isPresented {
                EnrollmentApprovalView(coordinator: enrollmentCoordinator)
                    .zIndex(120)
            }
        }
        .overlay(alignment: .bottom) {
            #if DEBUG
            let displayedBanner = continuityFailureBanner
                ?? (ProcessInfo.processInfo.environment["TESSERA_CHROME_SWEEP_SURFACE"] == "failure-banner"
                    ? ContinuityFailureBanner(source: .incoming, message: "Capture fixture: continuation failed.") : nil)
            #else
            let displayedBanner = continuityFailureBanner
            #endif
            if let banner = displayedBanner {
                Button {
                    continuityFailureDismissTask?.cancel()
                    continuityFailureBanner = nil
                } label: {
                    // Styled like the app's other transient banners
                    // (PaneCommandToast, sync-offline capsule): system type on
                    // DesignTokens surfaces, amber accent for the failure.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(banner.title)
                            .font(Typography.ui(size: 13, weight: .medium))
                            .foregroundStyle(T.fg)
                        Text(banner.message)
                            .font(Typography.ui(size: 11))
                            .foregroundStyle(T.fgMuted)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .floatingGlass(appearance.chromeMaterial, tint: T.sidebarBg, solidFill: T.chromeSolidBg,
                                   in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(T.amber.opacity(0.55), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(140)
            }
        }
        .stackBoundary()
    }

    /// Keep continuation observation out of `body`'s already-large generic
    /// modifier expression. This zero-sized view is mounted with the content
    /// and owns only the two observable inputs that advance the continuation
    /// state machine.
    private var continuationLifecycleObserver: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: continuationCoordinator.ready) { _, pending in
                guard let pending else { return }
                handleIncomingContinuation(pending)
            }
            .onChange(of: enrollmentCoordinator.phase) { oldPhase, newPhase in
                guard newPhase.requiresSecurityPolicyMonitoring else {
                    enrollmentSecurityPolicySnapshot = nil
                    return
                }
                if !oldPhase.requiresSecurityPolicyMonitoring
                    || enrollmentSecurityPolicySnapshot == nil {
                    enrollmentSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
                }
            }
            .onChange(of: crossDevicePairingCoordinator.phase) { oldPhase, newPhase in
                Task { await releaseBootstrapNotificationPermissionIfReady() }
                if case .idle = newPhase {
                    crossDeviceSecurityPolicySnapshot = nil
                } else if case .idle = oldPhase {
                    crossDeviceSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
                }
            }
            .onChange(of: sessionRegistry.renderReadyIDs) { oldReadyIDs, readyIDs in
                for hostID in ConnectionActivityAttribution.newlyReadyHostIDs(
                    oldReadyIDs: oldReadyIDs,
                    newReadyIDs: readyIDs,
                    connectedSessionIDs: Set(activeSessions.compactMap { session in
                        sharedState(of: session) == .connected ? session.id : nil
                    }),
                    sessions: activeSessions
                ) where fetchHost(hostID) != nil {
                    connectionActivity.recordHostConnection(hostID)
                }
                guard let continuationLiveSessionID,
                      readyIDs.contains(continuationLiveSessionID)
                else { return }
                finishContinuationAfterRenderReady()
            }
    }

    /// The unlimited-hosts purchase prompt, nearby-import quota decision, and
    /// their observation chains live outside `body`'s already-large generic
    /// modifier expression (same discipline as `continuationLifecycleObserver`)
    /// — mounted as a zero-sized background presenter on `presentedContent`.
    private var hostAccessAdmissionPresenter: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .sheet(item: $unlimitedHostsPrompt, onDismiss: {
                // A notice → explainer swap replaces the item without a real
                // dismissal; only a genuine dismiss (item now nil) records the
                // presentation flag and drops the deferred add. After a
                // completed purchase the store's run-once token owns the resume,
                // so it must survive.
                guard unlimitedHostsPrompt == nil else { return }
                if hostAccessStore.accessState == .free {
                    hostAccessStore.hasSeenUnlimitedHostsOffer = true
                }
                if case .unlimited = hostAccessStore.accessState {
                    finishPendingAdmissionBookkeeping()
                    return
                }
                if hostAccessStore.purchasePending {
                    // Ask to Buy may be approved after the sheet closes. Keep
                    // the exact user action until approval or a completed
                    // foreground rescan proves the request is no longer pending.
                    pendingApprovalWasDismissed = true
                    return
                }
                cancelPendingAdmission()
            }) { item in
                switch item.kind {
                case .explainer:
                    UnlimitedHostsSheet()
                case .limitNotice:
                    HostLimitNoticeSheet(
                        onViewOffer: {
                            unlimitedHostsPrompt = UnlimitedHostsPromptItem(kind: .explainer)
                        },
                        onCancel: {
                            unlimitedHostsPrompt = nil
                        }
                    )
                }
            }
            .sheet(item: $bootstrapQuotaDecision) { item in
                BootstrapQuotaDecisionSheet(
                    plan: item.plan,
                    remainingFreeSlots: item.remainingFreeSlots,
                    showsOfferInitially: !hostAccessStore.hasSeenUnlimitedHostsOffer,
                    onDecision: { decision in
                        bootstrapQuotaDecision = nil
                        item.respond(decision)
                    }
                )
                .onDisappear {
                    // Swipe-away (or any dismissal without a pick) cancels the
                    // import; the responder is run-once, so an explicit decision
                    // above always wins.
                    item.respond(.cancel)
                }
            }
            .onChange(of: uploadRequest == nil) { _, _ in
                presentParkedUnlimitedHostsPromptIfClear()
                presentParkedBootstrapQuotaDecisionIfClear()
            }
            .onChange(of: appLockController.isLocked) { _, _ in
                presentParkedUnlimitedHostsPromptIfClear()
                presentParkedBootstrapQuotaDecisionIfClear()
            }
            // The two admission sheets also park behind EACH OTHER, so each
            // one's dismissal is itself a re-presentation trigger. Without
            // these two observers a dismissed explainer strands a parked
            // quota decision — and its nearby-transfer continuation, plus
            // the origin waiting on the acceptance frame — forever.
            .onChange(of: unlimitedHostsPrompt == nil) { _, _ in
                presentParkedBootstrapQuotaDecisionIfClear()
            }
            .onChange(of: bootstrapQuotaDecision == nil) { _, _ in
                presentParkedUnlimitedHostsPromptIfClear()
            }
            .onChange(of: hostAccessStore.accessState) { _, newState in
                // A purchase/restore completing dismisses the add-triggered
                // prompt; the store's deferred token then resumes the original
                // add exactly once. No success banner or toast.
                guard case .unlimited = newState else { return }
                pendingUnlimitedHostsPrompt = nil
                unlimitedHostsPrompt = nil
                finishPendingAdmissionBookkeeping()
                // A parked quota decision must not present just to
                // auto-resolve: a PRESENTED quota sheet answers .proceedFull
                // from its own accessState observer, so resolve the parked
                // one the same way, in place.
                if let parked = pendingBootstrapQuotaDecision {
                    pendingBootstrapQuotaDecision = nil
                    parked.respond(.proceedFull)
                }
            }
            .onChange(of: hostAccessStore.purchasePending) { wasPending, isPending in
                guard wasPending,
                      !isPending,
                      pendingApprovalWasDismissed,
                      hostAccessStore.accessState != .unlimited(.purchasedIAP),
                      hostAccessStore.accessState != .unlimited(.legacyPaid)
                else { return }
                cancelPendingAdmission()
            }
            .onChange(of: bootstrapCoordinator.isPresented) { _, isPresented in
                // The nearby flow can be cancelled (e.g. app lock) with a quota
                // decision still open or parked; answer `cancel` so the import
                // continuation never outlives its flow.
                guard !isPresented else { return }
                if let item = bootstrapQuotaDecision {
                    bootstrapQuotaDecision = nil
                    item.respond(.cancel)
                }
                if let parked = pendingBootstrapQuotaDecision {
                    pendingBootstrapQuotaDecision = nil
                    parked.respond(.cancel)
                }
            }
    }

    /// Keep persistence-error presentation out of `body`'s already-large
    /// generic modifier expression.
    private var hostAdmissionFailurePresenter: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .alert(
                "Couldn't Save Host",
                isPresented: Binding(
                    get: { hostAdmissionFailureMessage != nil },
                    set: { if !$0 { hostAdmissionFailureMessage = nil } }
                )
            ) {
                Button("Ok", role: .cancel) {}
            } message: {
                Text(hostAdmissionFailureMessage ?? "")
            }
    }

    private func refreshShowEdgeProbe() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["TESSERA_SHOW_EDGE_PROBE"] == "1" else { return }
        showEdgeProbe = showEdges.appFactsForTesting
        #endif
    }

    @ViewBuilder
    private var showEdgeProbeOverlay: some View {
        #if DEBUG
        if let showEdgeProbe {
            Text(showEdgeProbe)
                .font(.system(size: 2))
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityIdentifier("show-edges.app-facts")
        }
        #endif
    }

    /// Split the root modifier graph into two independently type-checked
    /// expressions. ContentView already coordinates several app-wide flows;
    /// keeping its lifecycle half separate prevents new Agent Center observers
    /// from pushing the complete generic chain past the Swift type-checker's
    /// complexity limit.
    private var contentWithAppLifecycle: some View {
        presentedContent
        .onAppear {
            #if DEBUG
            if ReadingPlaceShellFixture.isEnabled {
                didEvaluateStartupRestore = true
                onboarding.phase = .inactive
                appearance.agentCenterEnabled = true
                selectedItem = .artifacts
                compactPresentation.tab = .artifacts
                return
            }
            #endif
            recoverAbandonedContinuationDraftIfNeeded()
            #if DEBUG
            prepareContinuityHarnessSavedHostIfNeeded()
            prepareContinuityLiveHarnessSavedHostIfNeeded()
            presentContinuityHostKeyHarnessIfNeeded()
            #endif
            prepareBootstrapFlow()
            configureCrossDevicePairing()
        }
        .onChange(of: selectedItem) { _, selection in
            abandonContinuationDraftIfNeeded(afterSelecting: selection)
            refreshContinuityBroadcast(reason: "selection")
        }
        .onChange(of: appearance.handoffSessionsEnabled) { _, _ in
            refreshContinuityBroadcast(reason: "preference")
        }
        .onChange(of: continuationCoordinator.lastFailure, initial: true) { _, failure in
            guard let failure else { return }
            continuationCoordinator.clearLastFailure()
            presentContinuityFailure(failure, source: .incoming)
        }
        .onChange(of: activityBroadcaster.lastFailure, initial: true) { _, failure in
            guard let failure else { return }
            activityBroadcaster.clearLastFailure()
            presentContinuityFailure(failure, source: .outgoing)
        }
        .onChange(of: bootstrapCoordinator.isPresented) { wasPresented, isPresented in
            switch OnboardingController.bootstrapPresentationAction(
                wasPresented: wasPresented,
                isPresented: isPresented,
                hasCompletedFirstOpen: bootstrapCoordinator.hasCompletedFirstOpen
            ) {
            case .hideOnboarding: onboarding.phase = .inactive
            case .completeWelcome: onboarding.completeWelcome()
            case .resumeOnboarding: maybeBeginOnboarding()
            case .none: break
            }
        }
        .onChange(of: bootstrapCoordinator.isPresented) { _, _ in
            Task { await releaseBootstrapNotificationPermissionIfReady() }
        }
        .onReceive(bootstrapNotificationPermissionRecorded) { _ in
            Task { await releaseBootstrapNotificationPermissionIfReady() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                Task { await releaseBootstrapNotificationPermissionIfReady() }
            }
        }
        .sheet(isPresented: $bootstrapAgentNotificationDenied) {
            NotificationPermissionDenialSheet(
                detail: String(localized: "Tessera can't notify you when an off-screen agent finishes, fails or needs input while the app is backgrounded. Turn notifications on in Settings, then come back.")
            )
        }
        .onChange(of: appLockController.isLocked) { _, isLocked in
            logRestoreDiag("app-lock-changed locked=\(isLocked)")
            if !isLocked {
                if !attemptForegroundRestoreIfNeeded(reason: "unlock") {
                    attemptStartupRestoreIfReady()
                }
                // After the restore attempt: it may have set
                // restorePrompt in this same transaction, in which case
                // the parked share-in stays parked until that sheet
                // clears (its onChange re-attempts).
                presentParkedUploadIfClear()
                scheduleShareInboxSweep(reason: "unlock")
                presentQueuedShareForSelectedHostIfClear(reason: "unlock")
                maybeBeginOnboarding()
                reconsiderMoshServerLoss()
            } else {
                continuityBroadcastTask?.cancel()
            }
            refreshContinuityBroadcast(reason: isLocked ? "lock" : "unlock")
        }
        .onChange(of: appearance.requireBiometricForKeyUse) { _, required in
            SSHAuthenticationPolicyStore.shared.observeGlobalKeyRequirement(
                required
            )
            reconcileContinuationSecurityPolicy(
                requiresBiometricForKeyUse: required
            )
            reconcileEnrollmentSecurityPolicy(
                requiresBiometricForKeyUse: required
            )
            reconcileCrossDevicePairingSecurityPolicy(
                requiresBiometricForKeyUse: required
            )
        }
        .onReceive(
            NotificationCenter.default.publisher(for: ModelContext.didSave)
                .filter { notification in
                    guard let context = notification.object as? ModelContext else {
                        return false
                    }
                    return context === modelContext
                }
        ) { _ in
            // Re-read only active saved-host signatures. The authority compares
            // them before invalidating, so unrelated SwiftData saves are cheap
            // and do not break a valid 30-second same-policy grant.
            SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
            reconcileContinuationSecurityPolicy()
            reconcileEnrollmentSecurityPolicy()
            reconcileCrossDevicePairingSecurityPolicy()
            // A host edit changes what the share extension offers, and with
            // sessions open, which may be restored and whether the selected
            // one broadcasts.
            publishShareExtensionTargets(reason: "hosts-saved")
            guard !activeSessions.isEmpty else { return }
            persistRestoreSnapshots()
            refreshUploadCandidatesIfPresented()
            if case .session = selectedItem {
                refreshContinuityBroadcast(reason: "hosts-saved")
            }
        }
        .onChange(of: effectiveSessionRestorePolicy) { _, _ in
            guard !activeSessions.isEmpty else { return }
            persistRestoreSnapshots()
        }
        .onChange(of: appearance.sessionRestorePolicy) { _, _ in
            // The preference, not the effective policy: a window narrowed to
            // compact width must not rerun a kept session's launch command.
            reconsiderMoshServerLoss()
        }
        .onChange(of: restorePersistInputs) { _, _ in
            guard !activeSessions.isEmpty else { return }
            persistRestoreSnapshots()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .map { _ in
                    UserDefaults.standard.bool(
                        forKey: "tessera.pref.requireBiometricForKeyUse"
                    )
                }
                .removeDuplicates()
                .receive(on: RunLoop.main)
        ) { capturedValue in
            SSHAuthenticationPolicyStore.shared.observeGlobalKeyRequirement(
                capturedValue
            )
            reconcileContinuationSecurityPolicy(
                requiresBiometricForKeyUse: capturedValue
            )
            reconcileEnrollmentSecurityPolicy(
                requiresBiometricForKeyUse: capturedValue
            )
            reconcileCrossDevicePairingSecurityPolicy(
                requiresBiometricForKeyUse: capturedValue
            )
        }
        .onChange(of: restorePrompt == nil) { _, cleared in
            if cleared {
                #if DEBUG
                startFixtureConnectionsIfReady()
                #endif
                maybeBeginOnboarding()
            }
        }
        .onChange(of: onboarding.phase) { _, newPhase in
            // The add-host spotlight needs the host list on screen, so drop
            // back home and reveal the sidebar. The bar's own spotlights
            // (agents, artifacts, settings) keep the current screen and fall
            // back to a centered card when a full-screen session hides them.
            guard case .touring(let index) = newPhase,
                  onboarding.steps.indices.contains(index),
                  case .spotlight(.addHost, _) = onboarding.steps[index].presentation(compact: isPhone).kind
            else { return }
            selectedItem = nil
            sidebarVisible = true
            if isPhone {
                compactPresentation.tab = .hosts
            }
        }
        .onChange(of: appPhase.isActive) { _, isActive in
            updateAgentV2ApplicationActive(isActive)
            logRestoreDiag(
                "app-phase-changed active=\(isActive) didEvaluateStartupRestore=\(didEvaluateStartupRestore) activeCount=\(activeSessions.count) inactivePreserved=\(hasInactivePreservedRestoreSnapshots)"
            )
            if !isActive {
                // The window belongs to one wake. Carrying it across the
                // background edge would leave the next foreground reusing a
                // stale cohort against an `openedAt` from the previous visit —
                // so the alive floor reads as long spent, entries retire on the
                // first pass, and wake 2 gets no detection window at all. The
                // background-edge persist re-arms the latch; the next
                // foreground seeds a fresh window from the document it wrote.
                cancelForegroundRestoreTick(reason: "background")
                foregroundRestoreCohort = []
                foregroundRestoreWindowOpenedAt = nil
                foregroundRestoreChargedSeconds = 0
                foregroundRestoreLastChargeAt = nil
            }
            guard didEvaluateStartupRestore || !isActive else {
                logRestoreDiag("app-phase-skip reason=startup-restore-not-evaluated")
                return
            }
            if isActive,
               attemptForegroundRestoreIfNeeded(reason: "foreground") {
                publishShareExtensionTargets(reason: "foreground")
                scheduleShareInboxSweep(reason: "foreground")
                presentQueuedShareForSelectedHostIfClear(reason: "foreground")
                // The inactive edge withdrew Handoff; a session that kept its
                // state through the trip publishes no change to bring it back.
                refreshContinuityBroadcast(reason: "foreground")
                return
            }
            if isActive {
                publishShareExtensionTargets(reason: "foreground")
                scheduleShareInboxSweep(reason: "foreground")
                presentQueuedShareForSelectedHostIfClear(reason: "foreground")
            }
            refreshContinuityBroadcast(reason: isActive ? "foreground" : "background")
            persistRestoreSnapshots()
        }
        .onChange(of: appPhase.state) { _, state in
            updateAgentAttentionBackgroundKeepAlive(
                reason: "app-phase-\(state.rawValue)"
            )
        }
        .stackBoundary()
    }

    var body: some View {
        contentWithAppLifecycle
        .task {
            let wake = ConnectivityRetryWake.shared
            while !Task.isCancelled {
                let observed = wake.generation
                guard await wake.sleep(seconds: nil, unlessSignalledSince: observed) == .signalled else { break }
                runSessionReconnects()
            }
        }
        .onChange(of: readerAgentModel.reconnectSessionIDs, initial: true) { _, ids in
            refreshAgentReconnectSessions(ids)
            runSessionReconnects()
        }
        .onChange(of: reconnectableSessionIDs, initial: true) { _, _ in runSessionReconnects() }
        .onChange(of: foregroundRestoreCohort.map(\.liveSessionID)) { _, _ in runSessionReconnects() }
        .onChange(of: hasInactivePreservedRestoreSnapshots) { _, _ in runSessionReconnects() }
        .onChange(of: appPhase.isActive) { _, _ in
            sessionReconnectAdmissionWake.signal(reason: "app-phase-changed")
            runSessionReconnects()
        }
        .onChange(of: appLockController.isLocked) { _, _ in
            sessionReconnectAdmissionWake.signal(reason: "lock-changed")
            runSessionReconnects()
        }
        .onChange(of: restorePrompt?.id) { _, _ in runSessionReconnects() }
        .stackBoundary()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await agentCenterV2.handleMemoryWarning() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tesseraAgentV2NotificationTapped)) { notification in
            handleAgentV2Notification(notification)
        }
        // Grid-authority show edges. Only background/foreground count:
        // inactive (Control Center, a system alert, Face ID) is transparent,
        // so `appPhase.isActive` does not feed the tracker. The scene phase,
        // read on appear, rather than willEnterForeground: a cold launch
        // never posts that notification, and `applicationState` still reads
        // background while this view is built.
        .environment(\.sessionShowCoordinator, showEdges)
        .onChange(of: scenePhase, initial: true) { _, phase in
            showEdges.setAppForeground(phase != .background)
            refreshShowEdgeProbe()
        }
        .onChange(of: appLockController.isLocked, initial: true) { _, locked in
            // ContentView stays mounted under the lock: no show fires behind
            // it, and its falling edge after authentication is the show.
            showEdges.setLocked(locked)
            refreshShowEdgeProbe()
        }
        .overlay(alignment: .topLeading) { showEdgeProbeOverlay }
        .onChange(of: selectedItem, initial: true) { _, item in
            if case .session(let id) = item {
                showEdges.setSelectedSlot(id)
            } else {
                showEdges.setSelectedSlot(nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tesseraHandshakePromptChanged)) { _ in
            updateGridAuthorityPromptPause()
        }
        .onAppear {
            if isPhone,
               UserDefaults.standard.object(
                   forKey: "tessera.pref.swipePadEnabled"
               ) == nil {
                // The puck is core phone input, but remains opt-in on iPad.
                // Persist the device-local default once so Settings reflects
                // the actual session UI and an explicit later "off" sticks.
                appearance.swipePadEnabled = true
            }
            configureCurrentSSHAuthenticationPolicy()
            logRestoreDiag(
                "content-appear locked=\(appLockController.isLocked) active=\(appPhase.isActive) activeCount=\(activeSessions.count) didEvaluateStartupRestore=\(didEvaluateStartupRestore)"
            )
            sessionRegistry.syncActiveSessions(activeSessions)
            artifactsStore.syncHosts(artifactsHostDirectory)
            artifactsStore.configure(bridges: fileBridges, sessions: activeSessions) { hostID, rule in
                guard let host = fetchHost(hostID) else { throw CocoaError(.fileNoSuchFile) }
                let previous = host.portForwardRulesData
                let rules = RuleCodec.decode(previous)
                guard PortForwarding.PortForwardRuleValidator.validate(rule, against: rules) == nil else {
                    throw FileBridgeError.remoteOperationFailed(String(localized: "This forwarding rule conflicts with an existing rule"))
                }
                host.setPortForwardRules(rules + [rule])
                do { try modelContext.save() }
                catch { host.portForwardRulesData = previous; throw error }
            }
            agentCenterV2.onChangesetAgentTurnEnded = { hostID in
                artifactsStore.changesetAgentTurnEnded(hostID: hostID)
            }
            agentCenterV2.onAgentEditObserved = { hostID, absolutePath, editedAtMillis in
                artifactsStore.agentEditObserved(hostID: hostID, absolutePath: absolutePath, editedAtMillis: editedAtMillis)
            }
            agentCenterV2.configureSpeech(controller: dictationController)
            agentCenterV2.onUploadAttachment = { binding, url in
                guard let live = activeSessions.first(where: { $0.id == binding.liveSessionID }) else {
                    throw CancellationError()
                }
                let bridge: FileBridge
                switch live.session {
                case .ssh(let session):
                    bridge = fileBridges.bridge(for: session.host, requireBiometric: session.requireBiometric, isSecureEnclave: session.isSecureEnclave)
                case .mosh(let session):
                    bridge = fileBridges.bridge(for: session.host, requireBiometric: session.requireBiometric, isSecureEnclave: session.isSecureEnclave)
                }
                return try await fileBridges.transferQueue(for: bridge).uploadAgentAttachment(localURL: url)
            }
            agentCenterV2.onOpenExactTerminal = { binding in
                selectSession(binding.liveSessionID)
                // Agent Center's "open terminal" (and the agent notification
                // routes that land there) is an explicit open: it shows the
                // session even if it is already on screen.
                showEdges.explicitOpen(binding.liveSessionID)
                if let rawWindowID = binding.windowID,
                   let windowID = WindowId(wireValue: "@\(rawWindowID)") {
                    sessionRegistry.requestTmuxFocus(
                        sessionID: binding.liveSessionID,
                        windowID: windowID,
                        paneID: binding.paneID.flatMap { PaneId(wireValue: "%\($0)") }
                    )
                }
                if isPhone {
                    compactPresentation.tab = .sessions
                }
            }
            programStatusCenter.onOpenTerminal = { sessionID, windowID, paneID in
                selectSession(sessionID)
                showEdges.explicitOpen(sessionID)
                if let windowID {
                    sessionRegistry.requestTmuxFocus(
                        sessionID: sessionID,
                        windowID: WindowId(windowID),
                        paneID: paneID.map(PaneId.init)
                    )
                }
                if isPhone {
                    compactPresentation.tab = .sessions
                }
            }
            agentCenterV2.onNotificationThreadSelected = { _ in
                // The coordinator calls this only after opaque-token
                // resolution and a fresh exact binding. It also covers a
                // delegate callback that arrived before SwiftUI subscribed.
                revealAgentCenterOnSelectedThread()
            }
            agentCenterV2.onRevealThread = { _ in
                if selectedItem != .agents {
                    agentCenterReturnItem = selectedItem
                    agentCenterReturnTab = compactPresentation.tab
                }
                // The attention chip's row, or its fallback when the agent's
                // terminal is no longer live. The coordinator has already
                // selected the thread.
                revealAgentCenterOnSelectedThread()
            }
            updateAgentV2Experiment(enabled: appearance.agentCenterEnabled)
            updateAgentAttentionBackgroundKeepAlive(reason: "content-appear")
            updateAgentSurfaceDemand()
            if case .session(let id) = selectedItem {
                sessionRegistry.markTouched(id)
            }
            attemptStartupRestoreIfReady()
            publishShareExtensionTargets(reason: "appear")
            scheduleShareInboxSweep(reason: "appear")
            presentQueuedShareForSelectedHostIfClear(reason: "appear")
            if !bootstrapCoordinator.isPresented {
                maybeBeginOnboarding()
            }
            refreshContinuityBroadcast(reason: "appear")
        }
        .stackBoundary()
        .statusBarHidden(isPhone ? isSessionSelected : true)
        .persistentSystemOverlays(isPhone ? .automatic : .hidden)
        .sheet(item: $hostKeyRequest) { request in
            HostKeyVerificationView(
                request: request,
                onTrust: {
                    respondToHostKeyRequest(request, decision: .approve)
                    hostKeyRequest = nil
                },
                onReject: {
                    respondToHostKeyRequest(request, decision: .reject)
                    hostKeyRequest = nil
                }
            )
            .interactiveDismissDisabled()
        }
        .sheet(item: $restorePrompt) { prompt in
            SessionRestoreSheet(
                prompt: prompt,
                alwaysReopen: $restoreAlwaysReopen,
                onReopen: { reopenPreviousConnections(prompt) },
                onNotNow: { skipPreviousConnections() }
            )
            .interactiveDismissDisabled()
        }
        .sheet(item: $uploadRequest) { request in
            uploadSheetContent(request)
        }
        .onOpenURL { url in
            handleIncomingOpenURL(url)
        }
        .onChange(of: restorePrompt == nil) { _, _ in
            presentParkedUploadIfClear()
            presentParkedUnlimitedHostsPromptIfClear()
            presentParkedBootstrapQuotaDecisionIfClear()
            presentQueuedShareForSelectedHostIfClear(reason: "restore-cleared")
        }
        .onChange(of: hostKeyRequest == nil) { _, _ in
            updateGridAuthorityPromptPause()
            presentParkedUploadIfClear()
            presentParkedUnlimitedHostsPromptIfClear()
            presentParkedBootstrapQuotaDecisionIfClear()
            presentQueuedShareForSelectedHostIfClear(reason: "hostkey-cleared")
        }
        .alert(
            uploadCompletionMessage == nil
                ? String(localized: "Upload failed")
                : String(localized: "Upload complete"),
            isPresented: Binding(
                get: { uploadFailureMessage != nil || uploadCompletionMessage != nil },
                set: {
                    if !$0 {
                        uploadFailureMessage = nil
                        uploadCompletionMessage = nil
                    }
                }
            )
        ) {
            Button("Ok", role: .cancel) {}
        } message: {
            Text(uploadCompletionMessage ?? uploadFailureMessage ?? "")
        }
        .onReceive(hostKeyVerificationPublisher) { request in
            guard let request else {
                // A session rejects its request before publishing nil. Clear
                // only that resolved global presentation; initial nil values
                // from unrelated sessions must not dismiss a live prompt.
                if hostKeyRequest?.isResolved == true {
                    hostKeyRequest = nil
                }
                return
            }
            if request.isResolved {
                return
            }
            if hostKeyRequest?.id == request.id {
                return
            }
            if let current = hostKeyRequest,
               current.isSameChallenge(as: request) {
                current.coalesce(request)
                DiagnosticLogStore.appendSSH(
                    "hostkey prompt coalesced duplicate endpoint=\(request.endpoint) keyType=\(request.keyType)"
                )
                return
            }
            // If a previous request is still pending (two sessions
            // connecting simultaneously), reject it so its continuation
            // doesn't leak. Only one prompt at a time.
            if let previous = hostKeyRequest {
                respondToHostKeyRequest(previous, decision: .cancel)
            }
            hostKeyRequest = request
        }
        .onReceive(detectedOSHintPublisher) { detection in
            persistDetectedOSHint(detection.osHint, forHostID: detection.hostID)
        }
        .onReceive(sessionStatePublisher) { event in
            let isNew = sessionStateLedger.admit(
                liveSessionID: event.liveSessionID,
                state: event.state,
                source: event.source
            )
            if isNew {
                logRestoreDiag(
                    "session-state live=\(shortID(event.liveSessionID)) host=\(shortID(event.persistedHostID)) transport=\(event.transport) state=\(stateDescription(event.state)) active=\(appPhase.isActive)"
                )
                if event.transport == "mosh", case .failed = event.state {
                    attemptMoshJumpFallback(liveSessionID: event.liveSessionID)
                    attemptMoshServerLossReconnect(liveSessionID: event.liveSessionID)
                }
                updateSessionReconnect(from: event)
            }
            updateContinuationOverlay(for: event)
            // A replay changes nothing below; the inputs these read besides
            // session state trigger them on their own changes.
            guard isNew else { return }
            if case .session(event.liveSessionID) = selectedItem {
                refreshContinuityBroadcast(reason: "session-state")
            }
            persistRestoreSnapshots()
            refreshUploadCandidatesIfPresented()
            publishShareExtensionTargets(reason: "session-state")
            presentQueuedShareForSelectedHostIfClear(reason: "session-state")
        }
        .onReceive(shareInboxQueued.queued) { _ in
            // The extension queued an upload while this scene stayed active.
            scheduleShareInboxSweep(reason: "share-queued")
        }
        .onReceive(remoteCwdPublisher) { _ in
            refreshUploadCandidatesIfPresented()
            publishShareExtensionTargets(reason: "remote-cwd")
            presentQueuedShareForSelectedHostIfClear(reason: "remote-cwd")
        }
    }

    private func uploadSheetContent(_ request: UploadRequest) -> some View {
        UploadSheetView(
            request: request,
            model: uploadSheetModel,
            onUpload: { candidate, destination, pastePath in
                startUpload(
                    request: request,
                    candidate: candidate,
                    destination: destination,
                    pastePath: pastePath
                )
            },
            onContinueInBackground: continueUploadInBackground,
            onCancel: { cancelUploadSheet(request) },
            onResolveCwd: { candidate in
                resolveSessionCwdIfNeeded(for: candidate.id)
            }
        )
    }

    private func continueUploadInBackground(_ execution: UploadExecution) -> Bool {
        let copyPath: Bool
        if case .foreground(let pastePath) = execution.delivery {
            copyPath = pastePath
        } else {
            copyPath = false
        }
        guard BackgroundUploadCoordinator.shared.continueUpload(execution) else {
            return false
        }
        execution.delivery = .background(copyPath: copyPath)
        execution.queue.markContinuedInBackground(execution.item)

        let queuedUpload = activeShareQueueUpload
        uploadRequest = nil
        scheduleParkedUploadAfterDismissal()
        if let queuedUpload {
            finishQueuedShareUpload(queuedUpload, reason: "backgrounded")
        }
        return true
    }

    private func cancelUploadSheet(_ request: UploadRequest) {
        let queuedUpload = activeShareQueueUpload
        discardStagedUpload(request)
        uploadRequest = nil
        scheduleParkedUploadAfterDismissal()
        if let queuedUpload {
            finishQueuedShareUpload(queuedUpload, reason: "cancelled")
        }
    }

    private func presentContinuityFailure(
        _ message: String,
        source: ContinuityFailureBanner.Source
    ) {
        continuityFailureDismissTask?.cancel()
        let banner = ContinuityFailureBanner(source: source, message: message)
        withAnimation(.easeOut(duration: 0.2)) {
            continuityFailureBanner = banner
        }
        continuityFailureDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, continuityFailureBanner?.id == banner.id else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                continuityFailureBanner = nil
            }
        }
    }

    @ViewBuilder
    private var bootstrapFlowOverlay: some View {
        if bootstrapCoordinator.isPresented {
            BootstrapFlowView(
                coordinator: bootstrapCoordinator,
                onConfigureHost: configureBootstrapHost,
                onReceivedSetupFinished: showBootstrapHosts
            )
            .zIndex(110)
        }
    }

    private func prepareBootstrapFlow() {
        bootstrapCoordinator.configure(
            modelContext: modelContext,
            appearance: appearance,
            admissionHandler: { plan in
                await admitBootstrapImport(plan)
            },
            finalAdmissionValidator: { newRowCount in
                guard let existingHostCount = savedHostCountForAdmission() else {
                    return false
                }
                return SavedHostAdmissionPolicy.decision(
                    existingHostCount: existingHostCount,
                    newRowCount: newRowCount,
                    access: hostAccessStore.accessState
                ) == .allow
            }
        )
        #if DEBUG
        // The visual regression harness intentionally asks for one exact
        // legacy-tour state at a time. First-open Nearby Setup normally owns
        // this presentation boundary, but letting it cover the forced state
        // makes every capture after step one identical and leaves the tour
        // untestable. This hook is DEBUG-only and does not change production
        // first-open ordering.
        if ProcessInfo.processInfo.environment["TESSERA_ONBOARDING_MATRIX_AUTOPLAY"] == "1"
            || ProcessInfo.processInfo.environment["TESSERA_FORCE_TOUR_STEP"] != nil
            || ProcessInfo.processInfo.environment["TESSERA_FORCE_TOUR_WELCOME"] == "1" {
            return
        }
        #endif
        let descriptor = FetchDescriptor<PersistedHost>()
        let hasHosts = ((try? modelContext.fetchCount(descriptor)) ?? 0) > 0
        bootstrapCoordinator.beginIfFirstOpen(hasHosts: hasHosts)
    }

    /// Binds the portable Pairing-v1 runtime to the already-shipped iOS
    /// persistence, biometric, continuation, and SSH services. Nothing in
    /// these closures is serialized into a pairing record.
    private func configureCrossDevicePairing() {
        crossDevicePairingCoordinator.configure(
            adapters: CrossDevicePairingPlatformAdapters(
                receiveDescriptor: { descriptor, binding in
                    guard let data = try? descriptor.encoded(),
                          continuationCoordinator.receive(
                            data: data,
                            transportBinding: binding,
                            isLocked: appLockController.isLocked
                          )
                    else { return nil }
                    return continuationCoordinator.ready?.id
                        ?? continuationCoordinator.stashedWhileLocked?.id
                },
                cancelDescriptor: { continuationID in
                    continuationCoordinator.cancel(continuationID: continuationID)
                },
                recipientKey: {
                    let key = try BootstrapCoordinator.liveRecipientKey(in: modelContext)
                    return DevicePublicKeyDescriptorV2(legacy: key.publicKey.core)
                },
                exportManifest: { peerSupportsAgentCenterEnabled in
                    try await BootstrapManifestAdapter.export(
                        from: modelContext,
                        appearance: appearance,
                        peerSupportsAgentCenterEnabled: peerSupportsAgentCenterEnabled
                    )
                },
                importManifest: { manifest, recipientKey in
                    guard let mutationFence = crossDevicePairingCoordinator.mutationFence(),
                          !appLockController.isLocked
                    else { throw CancellationError() }
                    let plan = try BootstrapManifestAdapter.plannedInsertions(
                        manifest,
                        to: modelContext
                    )
                    let restriction: Set<UUID>?
                    switch await admitBootstrapImport(plan) {
                    case .proceedFull: restriction = nil
                    case .restrictTo(let ids): restriction = ids
                    case .cancel: throw CancellationError()
                    }
                    try Task.checkCancellation()
                    reconcileCrossDevicePairingSecurityPolicy()
                    guard crossDevicePairingCoordinator.isMutationAuthorized(by: mutationFence),
                          !appLockController.isLocked
                    else { throw CancellationError() }
                    let receipt = try await BootstrapManifestAdapter.apply(
                        manifest,
                        fromPeer: "paired device",
                        to: modelContext,
                        appearance: appearance,
                        save: persistPairedBootstrapMutation,
                        restrictTo: restriction,
                        finalAdmissionValidator: { count in
                            guard let existing = savedHostCountForAdmission() else { return false }
                            return SavedHostAdmissionPolicy.decision(
                                existingHostCount: existing,
                                newRowCount: count,
                                access: hostAccessStore.accessState
                            ) == .allow
                        }
                    )
                    try Task.checkCancellation()
                    guard crossDevicePairingCoordinator.isMutationAuthorized(by: mutationFence),
                          !appLockController.isLocked
                    else { throw CancellationError() }
                    let localKey = try legacyEnrollmentKey(recipientKey)
                    let bootstrapKey = try BootstrapRecipientKey(
                        storedKeyID: recipientKey.id,
                        publicKey: localKey
                    )
                    for hostID in receipt.acceptedHostIDs {
                        guard let descriptor = manifest.hosts.first(where: { $0.id == hostID }),
                              descriptor.authenticationHint == .publicKey
                        else { continue }
                        BootstrapCoordinator.liveRecordRecipientGrantIntent(
                            BootstrapRecipientGrantRecord(
                                hostID: hostID,
                                hostName: descriptor.name,
                                endpoint: "\(descriptor.user)@\(descriptor.address):\(descriptor.port)",
                                routeIdentity: try BootstrapTransactionV1.routeIdentity(for: hostID, in: manifest),
                                peerDeviceName: "paired device",
                                recipientKey: bootstrapKey
                            )
                        )
                    }
                    // This import is the explicitly approved mutation of the
                    // recipient's baseline; subsequent unrelated edits still
                    // invalidate the attempt before remote grant processing.
                    crossDeviceSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
                    return Array(receipt.acceptedHostIDs)
                },
                verifyGrants: { request in
                    await verifyPairedBootstrapGrants(request)
                },
                recordAccess: { receipt, recipientKey, manifest in
                    // A user may have edited a route/credential without saving
                    // while the sender was installing the key. Never adopt that
                    // unrelated edit as part of our approved key-link save.
                    try PairedBootstrapPersistence.requireCurrentMutation(
                        captureFence: { crossDevicePairingCoordinator.mutationFence() },
                        reconcile: { reconcileCrossDevicePairingSecurityPolicy() },
                        isAuthorized: { crossDevicePairingCoordinator.isMutationAuthorized(by: $0) },
                        isLocked: { appLockController.isLocked }
                    )
                    let localKey = try legacyEnrollmentKey(recipientKey)
                    let bootstrapKey = try BootstrapRecipientKey(storedKeyID: recipientKey.id, publicKey: localKey)
                    for result in receipt.results {
                        guard let descriptor = manifest.hosts.first(where: { $0.id == result.hostID }),
                              descriptor.authenticationHint == .publicKey
                        else { continue }
                        let record = BootstrapRecipientGrantRecord(
                            hostID: result.hostID,
                            hostName: descriptor.name,
                            endpoint: "\(descriptor.user)@\(descriptor.address):\(descriptor.port)",
                            routeIdentity: try BootstrapTransactionV1.routeIdentity(for: result.hostID, in: manifest),
                            peerDeviceName: "paired device",
                            recipientKey: bootstrapKey
                        )
                        switch result.status {
                        case .installed, .alreadyInstalled:
                            try BootstrapCoordinator.liveRecordRecipientGrant(
                                record, in: modelContext, save: persistPairedBootstrapMutation
                            )
                        case .failed, .skipped:
                            BootstrapCoordinator.liveDiscardRecipientGrantIntent(record)
                        }
                    }
                    try BootstrapManifestAdapter.refreshImportProvenance(for: manifest, in: modelContext)
                    crossDeviceSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
                },
                freshOwnerApproval: { reason in
                    switch await BiometricGate.evaluate(reason: reason) {
                    case .authenticated: return Date()
                    case .userCancelled: throw CancellationError()
                    case .unavailable, .failed: throw PairingLocalTCPTransportError.network
                    }
                }
            )
        )
        continuationCoordinator.onDurableAcceptance = { continuationID, hostID in
            crossDevicePairingCoordinator.continuationDurablyAccepted(
                continuationID: continuationID,
                hostID: hostID
            )
        }
        continuationCoordinator.onConnectionReceipt = { continuationID, hostID in
            crossDevicePairingCoordinator.continuationConnectionCompleted(
                continuationID: continuationID,
                hostID: hostID
            )
        }
    }

    private func legacyEnrollmentKey(
        _ descriptor: DevicePublicKeyDescriptorV2
    ) throws -> EnrollmentPublicKey {
        try descriptor.validate()
        return EnrollmentPublicKey(
            id: descriptor.id,
            displayName: descriptor.displayName,
            algorithm: descriptor.algorithm == .ed25519 ? .ed25519 : .secureEnclaveP256,
            blob: descriptor.sshBlob,
            fingerprint: descriptor.fingerprint,
            protection: descriptor.protectionClaim == .softwareExportable ? .software : .secureEnclave
        )
    }

    private func verifyPairedBootstrapGrants(
        _ request: CrossDeviceBootstrapGrantRequestV1
    ) async -> [BootstrapHostGrantResultV1] {
        guard let mutationFence = crossDevicePairingCoordinator.mutationFence(),
              !appLockController.isLocked
        else {
            return request.acceptance.acceptedHostIDs.map {
                BootstrapHostGrantResultV1(hostID: $0, status: .failed, errorCode: "attempt_cancelled")
            }
        }
        let accepted = Set(request.acceptance.acceptedHostIDs)
        guard let publicKey = try? legacyEnrollmentKey(request.recipientKey),
              let persisted = try? modelContext.fetch(FetchDescriptor<PersistedHost>())
        else {
            return request.acceptance.acceptedHostIDs.map {
                BootstrapHostGrantResultV1(hostID: $0, status: .failed, errorCode: "local_state")
            }
        }
        var requests: [SyncDeviceAccessGrantEngine.InstallRequest] = []
        var immediate: [UUID: BootstrapHostGrantResultV1] = [:]
        for hostID in request.acceptance.acceptedHostIDs where accepted.contains(hostID) {
            guard let descriptor = request.approvedManifest.manifest.hosts.first(where: { $0.id == hostID }),
                  descriptor.authenticationHint == .publicKey,
                  let stored = persisted.first(where: { $0.id == hostID })
            else {
                immediate[hostID] = .init(hostID: hostID, status: .skipped)
                continue
            }
            let host = Host(from: stored)
            guard (try? BootstrapTransactionV1.routeIdentity(
                for: hostID,
                in: request.approvedManifest.manifest
            )) == RemoteAccessRouteIdentity.value(for: host) else {
                immediate[hostID] = .init(hostID: hostID, status: .failed, errorCode: "route_changed")
                continue
            }
            requests.append(.init(
                host: host,
                hostLabel: host.name,
                endpoint: "\(host.user)@\(host.address):\(host.port)",
                peerDeviceName: "paired device",
                flow: .bootstrap,
                publicKey: publicKey
            ))
        }
        guard !requests.isEmpty else {
            return request.acceptance.acceptedHostIDs.map { immediate[$0] ?? .init(hostID: $0, status: .skipped) }
        }
        let grants = SyncDeviceAccessGrantEngine()
        do {
            let authorization = try await grants.authorize(
                snapshots: requests.map(\.grantSnapshot),
                authenticating: {
                    guard case .authenticated = await BiometricGate.evaluate(
                        reason: String(localized: "Install the Paired Device Key")
                    ) else { throw CancellationError() }
                    try Task.checkCancellation()
                    guard crossDevicePairingCoordinator.isMutationAuthorized(by: mutationFence),
                          !appLockController.isLocked
                    else { throw CancellationError() }
                }
            )
            defer { grants.invalidate(authorization) }
            for grant in requests {
                do {
                    try Task.checkCancellation()
                    guard crossDevicePairingCoordinator.isMutationAuthorized(by: mutationFence),
                          !appLockController.isLocked
                    else { throw CancellationError() }
                    try await grants.install(grant, authorization: authorization)
                    immediate[grant.hostID] = .init(hostID: grant.hostID, status: .installed)
                } catch {
                    immediate[grant.hostID] = .init(hostID: grant.hostID, status: .failed, errorCode: "installation_failed")
                }
            }
        } catch {
            for grant in requests {
                immediate[grant.hostID] = .init(hostID: grant.hostID, status: .failed, errorCode: "authorization_failed")
            }
        }
        return request.acceptance.acceptedHostIDs.map { immediate[$0] ?? .init(hostID: $0, status: .skipped) }
    }

    /// Nearby setup persists real saved-host rows, so the accepted batch
    /// preflights through the same admission policy as a manual add before
    /// any mutation. The coordinator may invoke the handler off-main; the
    /// store, the model context, and the quota sheet are all MainActor.
    ///
    /// The quota sheet suspends user-paced while a concurrent Handoff prefill
    /// can still insert rows, so the decision re-validates against the live
    /// host count after every resume — admission-time math alone could
    /// over-persist beyond the free limit.
    @MainActor
    private func admitBootstrapImport(
        _ plan: BootstrapImportPlan
    ) async -> BootstrapAdmissionResponse {
        var response: BootstrapAdmissionResponse = .proceedFull
        while true {
            // Do not make a new-device customer tap Restore before importing
            // multiple hosts. This fresh, silent StoreKit entitlement scan is
            // performed at the exact persistence gate and reconstructs a prior
            // non-consumable purchase even if the app-start scan is still late.
            let access = await hostAccessStore.accessStateForPersistenceAdmission()
            let newRowCount: Int
            switch response {
            case .proceedFull: newRowCount = plan.newHostIDs.count
            case .restrictTo(let ids): newRowCount = ids.count
            case .cancel: return .cancel
            }
            guard let existingHostCount = savedHostCountForAdmission() else {
                return .cancel
            }
            switch SavedHostAdmissionPolicy.decision(
                existingHostCount: existingHostCount,
                newRowCount: newRowCount,
                access: access
            ) {
            case .allow:
                return response
            case .checkingEntitlement:
                // The fresh automatic scan could not establish ownership.
                // Rows must never persist while entitlement truth is unknown;
                // the importer maps .cancel to a CancellationError that
                // unwinds both peers cleanly without offering a duplicate buy.
                return .cancel
            case .requiresPurchase:
                response = await withCheckedContinuation { continuation in
                    presentBootstrapQuotaDecision(
                        plan: plan,
                        remainingFreeSlots: max(
                            0,
                            SavedHostAdmissionPolicy.freeHostLimit - existingHostCount
                        ),
                        respond: BootstrapQuotaResponder(continuation).respond
                    )
                }
            }
        }
    }

    /// Fires when a setup import records a pending permission request. Not
    /// `@AppStorage`: that invalidates this body on every defaults write, and
    /// the restore snapshot that each session-state replay persists is one, so
    /// a launch with a live session re-rendered without end.
    private var bootstrapNotificationPermissionRecorded: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in
                UserDefaults.standard.bool(forKey: BootstrapNotificationPermissionDeferral.pendingKey)
            }
            .removeDuplicates()
            .filter { $0 }
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func releaseBootstrapNotificationPermissionIfReady() async {
        await bootstrapNotifications.releaseIfReady(
            nearbyPresented: bootstrapCoordinator.isPresented,
            pairingPhase: crossDevicePairingCoordinator.phase,
            isAppActive: scenePhase == .active
        ) {
            await requestBootstrapAgentNotificationPermission()
        }
    }

    /// A discovered conversation or a root-tab visit remains useful even if
    /// its row/tab goes away while onboarding, a sheet or backgrounding delays us.
    private var automaticAgentNotificationPermissionObserver: some View {
        Color.clear
            .onChange(of: currentAgentPermissionTrigger, initial: true) { _, trigger in
                if trigger != .none { automaticAgentPermissionTrigger = trigger }
            }
            .task(id: automaticAgentPermissionTrigger != .none && scenePhase == .active
                  && appearance.agentCenterEnabled && appearance.agentCenterNotificationsEnabled) {
                guard automaticAgentPermissionTrigger != .none, scenePhase == .active,
                      appearance.agentCenterEnabled, appearance.agentCenterNotificationsEnabled else { return }
                // Descendant sheets and UIKit pickers are not all shell state.
                // Poll only while a trigger is pending, including their dismissal
                // transitions, without consuming the receipt while blocked.
                while !Task.isCancelled && !appearance.agentNotificationPermissionAutoAsked {
                    if automaticAgentPermissionEligible {
                        let outcome = await bellController.requestPermission(beforeAsking: {
                            guard !Task.isCancelled, automaticAgentPermissionEligible else { return false }
                            return AgentNotificationPermissionReceipt().claim()
                        })
                        if outcome.status != .notDetermined || outcome.prompted { return }
                    }
                    do { try await Task.sleep(for: .milliseconds(500)) }
                    catch { return }
                }
            }
    }

    private var currentAgentPermissionTrigger: AgentNotificationPermissionTrigger {
        guard appearance.agentCenterEnabled else { return .none }
        let agentsVisible = isPhone
            ? compactPresentation.tab == .agents && !isCompactOverlaySelected
            : selectedItem == .agents
        if agentsVisible { return .agentsTab }
        return agentCenterV2.hasDiscoveredAgent ? .firstAgent : .none
    }

    private var automaticAgentPermissionEligible: Bool {
        // Any presented controller covers descendant Settings/host/file sheets,
        // popovers and system pickers as well as the shell-owned blockers.
        let modalPresented = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { !$0.isHidden && $0.rootViewController?.presentedViewController != nil }
        return AgentNotificationPermissionPolicy.shouldAsk(
            enabled: appearance.agentCenterEnabled,
            notificationsEnabled: appearance.agentCenterNotificationsEnabled,
            // BellController checks the real OS status before this final,
            // synchronous eligibility check and receipt claim.
            permission: .notDetermined,
            alreadyAutoAsked: appearance.agentNotificationPermissionAutoAsked,
            appActive: scenePhase == .active && UIApplication.shared.applicationState == .active,
            blockingUIVisible: artifactPresentationObscured || bootstrapAgentNotificationDenied
                || modalPresented
                || UserDefaults.standard.bool(forKey: BootstrapNotificationPermissionDeferral.pendingKey),
            trigger: automaticAgentPermissionTrigger
        )
    }

    private func requestBootstrapAgentNotificationPermission() async {
        guard appearance.agentCenterEnabled, appearance.agentCenterNotificationsEnabled else { return }
        if await bellController.requestPermission().deniedBeforeAsking {
            bootstrapAgentNotificationDenied = true
        }
    }

    private func showBootstrapHosts() {
        selectedItem = nil
        compactPresentation.tab = .hosts
    }

    private func configureBootstrapHost(_ item: BootstrapCredentialChecklistItem) {
        bootstrapCoordinator.finish()
        compactPresentation.tab = .hosts
        selectedItem = .host(item.id)
    }

    private func continuationEnrollmentAction(
        for host: PersistedHost
    ) -> (() -> Void)? {
        guard let draft = continuationDraft,
              draft.rootHostID == host.id,
              let activity = continuationCoordinator.enrollmentActivity,
              activity.supportsContinuationStreams
        else { return nil }
        return {
            enrollmentSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
            enrollmentCoordinator.onRequesterEnrollmentCompleted = { completedHost in
                guard continuationDraft?.rootHostID == completedHost.id else {
                    return
                }
                // The original Authorize tap is the user action that starts
                // this connection. It is deliberately delayed until the
                // requester has persisted its identity/ledger and the origin
                // has returned the final durable-record acknowledgement.
                guard startContinuationConnection(
                    to: completedHost,
                    descriptor: draft.descriptor
                ) else { return }
                continuationDraft = nil
                ContinuationDraftRecoveryStore().clear()
                enrollmentCoordinator.onRequesterEnrollmentCompleted = nil
            }
            enrollmentCoordinator.requestAuthorization(
                through: activity,
                for: host,
                authorizationHostID: draft.descriptor.hostID,
                peerDeviceName: String(localized: "Your other device"),
                in: modelContext,
                defaultKeyUseOwnerAuthentication: appearance.requireBiometricForKeyUse
            )
        }
    }

    /// Merges the retained Apple adapters' shared challenge projections so
    /// the existing one-at-a-time/coalesced sheet does not observe concrete
    /// SSH or mosh policy state directly.
    private var hostKeyVerificationPublisher: some Publisher<HostKeyVerificationRequest?, Never> {
        Publishers.MergeMany(
            activeSessions.map { live -> AnyPublisher<HostKeyVerificationRequest?, Never> in
                switch live.session {
                case .ssh(let session):
                    return session.sessionCommands.challengeRequests
                case .mosh(let session):
                    return session.sessionCommands.challengeRequests
                }
            }
        )
    }

    /// The sheet remains the Apple presenter, but its decision enters the same
    /// retained SessionEngine command path used by every other front end.
    private func respondToHostKeyRequest(
        _ request: HostKeyVerificationRequest,
        decision: ChallengeDecision
    ) {
        for live in activeSessions {
            let facade: AppleSessionCommandFacade
            switch live.session {
            case .ssh(let session): facade = session.sessionCommands
            case .mosh(let session): facade = session.sessionCommands
            }
            if facade.respondToHostKeyChallenge(request.id, decision: decision) {
                return
            }
        }
        DiagnosticLogStore.appendSSH(
            "hostkey shared challenge response dropped reason=no-active-context"
        )
    }

    /// Merges OS detections from active sessions (SSH side-channel probe
    /// for SSH transport; mosh-bootstrap probe for mosh transport) and
    /// carries the persisted host id so the writeback can target SwiftData.
    private var detectedOSHintPublisher: some Publisher<(hostID: UUID, osHint: String), Never> {
        Publishers.MergeMany(
            activeSessions.map { live -> AnyPublisher<(hostID: UUID, osHint: String), Never> in
                let hostID: UUID
                let publisher: AnyPublisher<String?, Never>
                switch live.session {
                case .ssh(let session):
                    hostID = session.host.id
                    publisher = session.$detectedOSHint.eraseToAnyPublisher()
                case .mosh(let session):
                    hostID = session.host.id
                    publisher = session.$detectedOSHint.eraseToAnyPublisher()
                }
                return publisher
                    .compactMap { detected -> (hostID: UUID, osHint: String)? in
                        guard let detected else { return nil }
                        return (hostID: hostID, osHint: detected)
                    }
                    .eraseToAnyPublisher()
            }
        )
    }

    /// Fires when any live session's cwd mirror updates (tmux pane
    /// metadata, OSC 7, poller, on-demand resolve) — keeps the Upload
    /// sheet's "session cwd" row live. dropFirst skips the @Published
    /// replay on every resubscription.
    private var remoteCwdPublisher: AnyPublisher<Void, Never> {
        guard !activeSessions.isEmpty else {
            return Empty().eraseToAnyPublisher()
        }
        return Publishers.MergeMany(
            activeSessions.map { live -> AnyPublisher<Void, Never> in
                live.session.terminalSession.sessionCommands
                    .workingDirectoryPublisher
                    .dropFirst()
                    .map { _ in () }
                    .eraseToAnyPublisher()
            }
        ).eraseToAnyPublisher()
    }

    private var sessionStatePublisher: AnyPublisher<RestoreStateEvent, Never> {
        guard !activeSessions.isEmpty else {
            return Empty().eraseToAnyPublisher()
        }

        return Publishers.MergeMany(
            activeSessions.map { live -> AnyPublisher<RestoreStateEvent, Never> in
                let transport: String
                switch live.session {
                case .ssh: transport = "ssh"
                case .mosh: transport = "mosh"
                }
                let source: AnyObject = live.session.terminalSession
                return live.session.terminalSession.sessionCommands.statePublisher
                    .map {
                        RestoreStateEvent(
                            liveSessionID: live.id,
                            persistedHostID: live.persistedHostID,
                            transport: transport,
                            state: legacySessionState(from: $0),
                            source: source
                        )
                    }
                    .eraseToAnyPublisher()
            }
        )
        .eraseToAnyPublisher()
    }

    @ViewBuilder
    private var detailContent: some View {
        ZStack {
            // All active sessions live here simultaneously.
            // Only the selected one is visible; others stay alive
            // but hidden so their TerminalView state is preserved.
            ForEach(activeSessions) { live in
                let isSelected = selectedItem == .session(live.id)
                let continuityActions = sessionContinuityActions(
                    isSelected: isSelected,
                    hostID: live.persistedHostID
                )
                // Branch on transport: each case wires a concrete
                // session view that owns its `@StateObject` of the
                // matching type. Existentials of `ObservableObject`
                // don't compose with SwiftUI property wrappers, so
                // the enum is the seam between the value-level
                // `Session` and the reference-level view binding.
                switch live.session {
                case .ssh(let sshSession):
                    SessionView(
                        session: sshSession,
                        liveSessionID: live.id,
                        isActive: isSelected,
                        waitForConnectAdmission: connectAdmission(for: live.id),
                        reconnectingElsewhere: foregroundRestoreCohort.count(
                            where: { $0.liveSessionID != live.id }
                        ),
                        onUserClosedSession: {
                            clearSessionReconnect(live.id)
                            retireForegroundRestoreCohortEntry(
                                live.id,
                                reason: "user-closed"
                            )
                            if sshSession.reconnectFailure != nil { removeEndedSession(live.id) }
                        },
                        onToggleSidebar: {
                            withAnimation {
                                sidebarVisible.toggle()
                            }
                        },
                        sidebarVisible: sidebarVisible,
                        onBack: {
                            selectedItem = nil
                            sidebarVisible = true
                        },
                        // Both recovery actions are also reachable from the
                        // stall notice, which fires while the connect is still
                        // running rather than after it failed — so dropping the
                        // tab is not enough. An un-disconnected connect keeps
                        // its own task alive and completes invisibly, holding a
                        // remote shell (and, on the tmux path, a second control
                        // client alongside the retry's replacement). Retire
                        // first, so the state change the disconnect publishes
                        // is not read as a cohort death.
                        onEditHost: {
                            retireForegroundRestoreCohortEntry(live.id, reason: "edit-host")
                            sshSession.sessionCommands.disconnect()
                            activeSessions.removeAll { $0.id == live.id }
                            selectedItem = .host(sshSession.host.id)
                            sidebarVisible = true
                        },
                        onRetry: {
                            retireForegroundRestoreCohortEntry(live.id, reason: "retry")
                            let hostID = sshSession.host.id
                            sshSession.sessionCommands.disconnect()
                            activeSessions.removeAll { $0.id == live.id }
                            if let persisted = fetchHost(hostID),
                               let retried = connect(to: persisted) {
                                // Retry is the user's step: the show it
                                // leads to gets a full R3 window.
                                showEdges.noteUserStep(for: retried.id)
                            }
                        },
                        onSessionEnded: {
                            removeEndedSession(live.id)
                        },
                        onSelectSession: { id in
                            selectSession(id)
                        },
                        onOpenSettings: openSettings,
                        onOpenAgentCenter: appearance.agentCenterEnabled
                            ? toggleAgentCenter : nil,
                        continuityActions: continuityActions,
                        onEffectiveLaunchModeChanged: { mode in
                            updateEffectiveLaunchMode(for: live.id, to: mode)
                        }
                    )
                    .opacity(isSelected ? 1 : 0)
                    .environment(\.terminalDrawingEnabled, isSelected)
                    .allowsHitTesting(isSelected)
                    .accessibilityHidden(!isSelected)
                    .ignoresSafeArea(.container, edges: .bottom)
                case .mosh(let moshSession):
                    MoshSessionView(
                        session: moshSession,
                        liveSessionID: live.id,
                        isActive: isSelected,
                        waitForConnectAdmission: connectAdmission(for: live.id),
                        reconnectingElsewhere: foregroundRestoreCohort.count(
                            where: { $0.liveSessionID != live.id }
                        ),
                        onUserClosedSession: {
                            clearSessionReconnect(live.id)
                            retireForegroundRestoreCohortEntry(
                                live.id,
                                reason: "user-closed"
                            )
                        },
                        onToggleSidebar: {
                            withAnimation {
                                sidebarVisible.toggle()
                            }
                        },
                        sidebarVisible: sidebarVisible,
                        onBack: {
                            selectedItem = nil
                            sidebarVisible = true
                        },
                        // Same teardown rule as the SSH branch, and the stakes
                        // are higher here: an orphaned bootstrap that completes
                        // has already spawned a `mosh-server` on the host, and
                        // nothing left on screen can reach it.
                        onEditHost: {
                            retireForegroundRestoreCohortEntry(live.id, reason: "edit-host")
                            moshSession.sessionCommands.disconnect()
                            activeSessions.removeAll { $0.id == live.id }
                            selectedItem = .host(moshSession.host.id)
                            sidebarVisible = true
                        },
                        onRetry: {
                            retireForegroundRestoreCohortEntry(live.id, reason: "retry")
                            let hostID = moshSession.host.id
                            moshSession.sessionCommands.disconnect()
                            activeSessions.removeAll { $0.id == live.id }
                            if let persisted = fetchHost(hostID),
                               let retried = connect(to: persisted) {
                                // Retry is the user's step: the show it
                                // leads to gets a full R3 window.
                                showEdges.noteUserStep(for: retried.id)
                            }
                        },
                        onSessionEnded: {
                            removeEndedSession(live.id)
                        },
                        onSelectSession: { id in
                            selectSession(id)
                        },
                        onOpenSettings: openSettings,
                        onOpenAgentCenter: appearance.agentCenterEnabled
                            ? toggleAgentCenter : nil,
                        continuityActions: continuityActions
                    )
                    .opacity(isSelected ? 1 : 0)
                    .environment(\.terminalDrawingEnabled, isSelected)
                    .allowsHitTesting(isSelected)
                    .accessibilityHidden(!isSelected)
                    .ignoresSafeArea(.container, edges: .bottom)
                }
            }

            // Host editor identity is independent of the responsive shell.
            // Keeping it at one structural position preserves the staged draft,
            // validation, focus, and transient credential boundary while the
            // iPad crosses compact/regular width classes or Duo changes pose.
            if !isSessionSelected {
                hostsSplitOverlay
                Group {
                    switch selectedItem {
                    case .host(let hostID):
                        if let host = fetchHost(hostID) {
                            hostsEditorPlacement(host)
                        } else if isPhone {
                            Color.clear
                                .allowsHitTesting(false)
                        } else {
                            landing
                        }
                    case .agents:
                        if !isPhone && appearance.agentCenterEnabled {
                            // The surrounding ContentView already owns the
                            // single regular SessionSidebar. Supplying an
                            // empty embedded sidebar here avoids duplicating
                            // it while preserving V2's 300pt list + detail.
                            AgentCenterV2RootView(
                                model: readerAgentModel,
                                includesNavigationSidebar: false,
                                onNarrowComposition: { agentCenterUsesSplitStrip = !$0 },
                                onReaderLayoutChange: updateAgentSurfaceDemand
                            ) { EmptyView() }
                            .environment(\.agentCenterRevealSidebar,
                                         effectiveRegularSidebarVisible ? nil : DuoSwitcherAction(revealSidebar))
                        } else if isPhone {
                            Color.clear
                        } else {
                            landing
                        }
                    case .artifacts:
                        if isPhone {
                            Color.clear
                        } else {
                            readerArtifactsRoot
                                .environment(\.artifactSurfaceVisible, selectedItem == .artifacts)
                                .environment(\.artifactsRevealSidebar,
                                             effectiveRegularSidebarVisible ? nil : DuoSwitcherAction(revealSidebar))
                                .environment(\.artifactsHideSidebar,
                                             effectiveRegularSidebarVisible ? DuoSwitcherAction(collapseSidebar) : nil)
                        }
                    case .settings, .keys, .knownHosts, .tunnels:
                        if isPhone {
                            Color.clear
                        } else {
                            settingsPage
                        }
                    default:
                        if isPhone { Color.clear } else { landing }
                    }
                }
                .allowsHitTesting(!showsHostsSplitOverlay || selectedHostsHostID != nil)
                .modifier(SidebarUnderlay(width: !isPhone && effectiveRegularSidebarVisible ? SessionSidebar.width : 0,
                                            glass: appearance.chromeMaterial.resolved == .liquidGlass,
                                            mirrors: SidebarUnderlayLayout.mirrors(selectedItem)))
                // The strip for the floating show-sidebar button. The
                // artifacts address bar and Agent Center's thread list
                // header lead with it instead.
                .padding(.top, !isPhone && !sidebarVisible && !pageLeadsSidebarReveal ? 50 : 0)
            }
        }
    }

    private var hostsSplitOverlay: some View {
        ZStack {
            if showsHostsSplitOverlay {
                GeometryReader { geometry in
                    let id = selectedHostsHostID.flatMap { fetchHost($0)?.id }
                    let bottom = hostsSplitTabBottom.map { max(0, $0 - geometry.frame(in: .global).minY) }
                    let size = CGSize(width: geometry.size.width, height: min(geometry.size.height, bottom ?? .infinity))
                    let layout = hostsLayout(container: size, selectedHostID: id)
                    hostsSplitLanding(layout)
                        .frame(height: size.height)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .opacity(layout.editorCoversList ? 0 : 1)
                        .allowsHitTesting(!layout.editorCoversList)
                        .accessibilityHidden(layout.editorCoversList)
                }
            }
        }
    }

    private func hostsEditorPlacement(_ host: PersistedHost) -> some View {
        GeometryReader { geometry in
            let layout = hostsLayout(container: geometry.size, selectedHostID: host.id)
            // Only the placement changes. In particular, no arrangement
            // branch or NavigationStack encloses the live editor.
            hostEditor(host)
                .id(host.id)
                .frame(width: layout.isSplit ? layout.editor.width : nil,
                       height: layout.isSplit ? layout.editor.height : nil)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if !layout.editorCoversList && !hostsSearchFocused, size.width > 0, size.height > 0 {
                        hostsLastEditorSize = size
                    }
                }
                .mask {
                    Rectangle().ignoresSafeArea(.all, edges: layout.isSplit ? [] : .all)
                }
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, layout.isSplit ? layout.editor.minX : 0)
                .padding(.top, layout.isSplit ? layout.editor.minY : 0)
        }
    }

    private func sessionContinuityActions(
        isSelected: Bool,
        hostID: UUID?
    ) -> SessionContinuityActions? {
        guard isSelected,
              !crossDevicePairingCoordinator.isPresented,
              let hostID,
              let descriptor = activityBroadcaster.currentDescriptor?.core,
              descriptor.hostID == hostID
        else { return nil }

        return SessionContinuityActions(
            continueSession: {
                crossDevicePairingCoordinator.beginOrigin(
                    purpose: .continueSession,
                    descriptor: descriptor
                )
            },
            setUpAndContinue: {
                crossDevicePairingCoordinator.beginOrigin(
                    purpose: .setUpAndContinue,
                    descriptor: descriptor
                )
            }
        )
    }

    private func hostEditor(_ host: PersistedHost) -> some View {
        HostDetailView(
            host: host,
            onConnect: { persistedHost, password, jumpPasswords in
                if let draft = continuationDraft,
                   draft.rootHostID == persistedHost.id {
                    guard startContinuationConnection(
                        to: persistedHost,
                        password: password,
                        jumpPasswords: jumpPasswords,
                        descriptor: draft.descriptor
                    ) else { return }
                    continuationDraft = nil
                    ContinuationDraftRecoveryStore().clear()
                    enrollmentCoordinator.onRequesterEnrollmentCompleted = nil
                    return
                }
                connect(
                    to: persistedHost,
                    password: password,
                    jumpPasswords: jumpPasswords
                )
            },
            onCancel: {
                if continuationDraft?.rootHostID == host.id {
                    cancelContinuationDraft()
                } else {
                    dismissEditor(host: host, deleteIfDraft: true)
                }
            },
            onSave: {
                if let draft = continuationDraft, draft.rootHostID == host.id {
                    guard startContinuationConnection(
                        to: host,
                        descriptor: draft.descriptor
                    ) else { return }
                    continuationDraft = nil
                    ContinuationDraftRecoveryStore().clear()
                    enrollmentCoordinator.onRequesterEnrollmentCompleted = nil
                } else {
                    selectedItem = nil
                }
            },
            onDelete: { dismissEditor(host: host, deleteIfDraft: false, force: true) },
            continuationSourceLabel: continuationDraft?.rootHostID == host.id
                ? String(localized: "Your other device") : nil,
            continuationAction: continuationDraft?.rootHostID == host.id
                ? continuationDraft?.descriptor.continuationAction : nil,
            continuationTmuxSessionName: continuationDraft?.rootHostID == host.id
                ? continuationDraft?.descriptor.tmuxSessionName : nil,
            compactPrimaryTitle: continuationDraft?.rootHostID == host.id
                ? "Add & Connect" : "Save",
            onAuthorizeFromPeer: continuationEnrollmentAction(for: host)
        )
    }

    private func startContinuationConnection(
        to host: PersistedHost,
        password: String = "",
        jumpPasswords: [UUID: String] = [:],
        descriptor: SessionActivityDescriptor
    ) -> Bool {
        // Creating or selecting a local credential is the expected mutation
        // while this receipt is stopped at `needsCredential`. Adopt only that
        // class of change; endpoint, route, command, forwarding, and global
        // owner-presence changes remain invalidating.
        reconcileContinuationSecurityPolicy(allowingCredentialCompletion: true)
        guard let continuationID = continuationCoordinator.active?.id,
              continuationCoordinator.credentialEnrollmentCompleted(
                continuationID: continuationID,
                hostID: host.id
              )
        else { return false }
        continuationConnectionHostID = host.id
        guard let live = connect(
            to: host,
            password: password,
            jumpPasswords: jumpPasswords,
            continuationDescriptor: descriptor
        ) else {
            continuationCoordinator.connectionFailed()
            return false
        }
        continuationLiveSessionID = live.id
        if sessionRegistry.isRenderReady(live.id) {
            finishContinuationAfterRenderReady()
        }
        return true
    }

    private var isSessionSelected: Bool {
        if case .session = selectedItem { return true }
        return false
    }

    /// Pages whose own top row leads with show sidebar while it is hidden, in
    /// place of the shell's floating button and the strip it needs.
    private var pageLeadsSidebarReveal: Bool {
        selectedItem == .artifacts || (selectedItem == .agents && appearance.agentCenterEnabled)
    }

    /// Hides the sidebar (backs the in-panel `‹` button).
    private func collapseSidebar() {
        withAnimation(.easeInOut(duration: 0.24)) {
            sidebarVisible = false
        }
    }

    /// Shows the sidebar (backs the browse-page reveal button).
    private func revealSidebar() {
        withAnimation(.easeInOut(duration: 0.24)) {
            sidebarVisible = true
            if agentCenterAutomaticallyCollapsesSidebar {
                agentCenterSidebarTemporarilyRevealed = true
            }
        }
    }

    /// Floating glass "show sidebar" control for browse pages when the sidebar
    /// is hidden. Same `line.3.horizontal` glyph as the terminal top-bar toggle.
    private var sidebarRevealButton: some View {
        Button(action: revealSidebar) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(T.fgMuted)
                .frame(width: 34, height: 34)
                .floatingGlass(
                    appearance.chromeMaterial,
                    tint: T.sidebarBg,
                    solidFill: T.isLight ? Color(rgbInt: 0xF2F2F7) : Color(rgbInt: 0x1C1C1E),
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(T.border, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show Sidebar")
        .padding(.leading, 14)
        .padding(.top, 14)
    }


    private var landing: some View {
        landing(isSplit: false)
    }

    private func landing(isSplit: Bool) -> some View {
        HostsLandingView(
            onConnect: { host in
                if hostRouteHasUsableCredentials(host) {
                    connect(to: host)
                } else {
                    selectedItem = .host(host.id)
                    sidebarVisible = false
                }
            },
            onEdit: { host in selectedItem = .host(host.id) },
            onDelete: { host in
                dismissEditor(
                    host: host, deleteIfDraft: false, force: true,
                    clearsSelection: HostsSplitLayout.deletionClearsSelection(
                        deleted: host.id, selected: selectedHostsHostID
                    )
                )
            },
            onNewHost: createAndEditNewHost,
            onQuickConnect: handleQuickConnect,
            onOpenKeys: {
                settingsSection = .keys
                openSettings()
            },
            onGenerateKey: {
                settingsSection = .keys
                openSettings()
                keysPagePresentation.presentGenerator(
                    initialProtection: KeyOwnerPresencePolicy.initialKeyPreference(
                        globalPreference: appearance.requireBiometricForKeyUse
                    )
                )
            },
            activeHostKeys: Set(activeSessions.map { $0.hostKey }),
            activeHostTmuxUsage: HostCardRuntimeBadges.activeTmuxUsage(in: activeSessions),
            isManagementSplit: isSplit,
            selectedHostID: isSplit ? selectedHostsHostID : nil,
            sharedSearch: hostsUsesSharedSearch || isSplit || isRailMode || hasHostsLaptopFold ? $hostsSearch : nil,
            onSearchFocusChange: isSplit ? { hostsSearchFocused = $0 } : nil
        )
    }

    /// Returns to the landing page from the host editor. With `force: true`
    /// the host is always deleted (the trash button). With `deleteIfDraft: true`
    /// the host is deleted only if it's still empty (a never-filled-in ⌘N
    /// draft) so cancel doesn't leave litter in the host list.
    private func dismissEditor(
        host: PersistedHost, deleteIfDraft: Bool, force: Bool = false, clearsSelection: Bool = true
    ) {
        let isDraft = host.name.trimmingCharacters(in: .whitespaces).isEmpty
            && host.address.trimmingCharacters(in: .whitespaces).isEmpty
        if force || (deleteIfDraft && isDraft) {
            hostBackgrounds.removeOverride(for: host.id)
            connectionActivity.removeHost(host.id)
            // GC only this host's outgoing jump link. Links pointing AT
            // this host stay: dependents must fail closed ("jump host no
            // longer exists"), never silently connect direct.
            HostJumpChainResolver.removeOutgoingLink(for: host.id, in: modelContext)
            try? HostAgentForwardingSettings.remove(for: host.id, in: modelContext)
            modelContext.delete(host)
            try? modelContext.save()
        }
        if clearsSelection { selectedItem = nil }
    }

    private func fetchHost(_ id: UUID) -> PersistedHost? {
        let descriptor = FetchDescriptor<PersistedHost>(
            predicate: #Predicate { $0.id == id }
        )
        return try? modelContext.fetch(descriptor).first
    }

    /// Installs the one live SwiftData-backed resolver used by every new SSH
    /// leg, including Mosh side channels, Files, and key/shell installers.
    /// The fallback contributes only an ephemeral password entered for this
    /// session; endpoint, identity, key metadata, and global policy are fetched
    /// again immediately before authentication.
    private func configureCurrentSSHAuthenticationPolicy() {
        SSHAgentDeviceStore.shared.configure(modelContext)
        let context = modelContext
        let preferences = appearance
        SSHAuthenticationPolicyStore.shared.configureCurrentPolicyProvider {
            hostID, fallback in
            let hostDescriptor = FetchDescriptor<PersistedHost>(
                predicate: #Predicate { $0.id == hostID }
            )
            guard let persisted = try? context.fetch(hostDescriptor).first else {
                return nil
            }

            let storedKey: StoredKey?
            if case .key(let keyID) = persisted.identity?.credentialMode {
                let keyDescriptor = FetchDescriptor<StoredKey>(
                    predicate: #Predicate { $0.id == keyID }
                )
                storedKey = try? context.fetch(keyDescriptor).first
            } else {
                storedKey = nil
            }

            let requiresOwnerPresence: Bool
            let preferredOwnerPresence: Bool
            if case .key = persisted.identity?.credentialMode {
                requiresOwnerPresence = requiresOwnerPresenceForKeyUse(
                    key: storedKey,
                    globalPreference: preferences.requireBiometricForKeyUse
                )
                preferredOwnerPresence = preferences.requireBiometricForKeyUse
                    && (storedKey?.requiresBiometric ?? false)
            } else {
                requiresOwnerPresence = false
                preferredOwnerPresence = false
            }

            let transientPassword: String
            let transientRevision: HostPasswordCredentialRevision?
            if case .ephemeral = fallback.passwordCredentialRevision,
               !fallback.password.isEmpty {
                transientPassword = fallback.password
                transientRevision = fallback.passwordCredentialRevision
            } else {
                transientPassword = ""
                transientRevision = nil
            }

            let transientJumpPasswords: [UUID: HostTransientPasswordCredential] = Dictionary(
                uniqueKeysWithValues: fallback.jumpChain.compactMap { hop in
                    guard !hop.password.isEmpty,
                          case .ephemeral = hop.passwordCredentialRevision else {
                        return nil as (UUID, HostTransientPasswordCredential)?
                    }
                    return (
                        hop.id,
                        HostTransientPasswordCredential(
                            password: hop.password,
                            revision: hop.passwordCredentialRevision
                        )
                    )
                }
            )

            var currentHost = Host(
                    from: persisted,
                    transientPassword: transientPassword,
                    transientPasswordCredentialRevision: transientRevision,
                    transientJumpPasswords: transientJumpPasswords
                )
            // Preserve only the public, per-attempt informed-TOFU context when
            // refreshing the authoritative persisted host. Credentials and
            // endpoints still come exclusively from SwiftData/Keychain.
            currentHost.continuationHostKeyFingerprints =
                fallback.continuationHostKeyFingerprints
            currentHost.continuationPeerLabel = fallback.continuationPeerLabel

            return SSHConnectionPolicyDraft(
                host: currentHost,
                requireBiometric: requiresOwnerPresence,
                isSecureEnclave: storedKey?.isSecureEnclave ?? false,
                keyAlgorithm: storedKey?.algorithm,
                ownerPresencePreference: preferredOwnerPresence
            )
        }
        SSHAuthenticationPolicyStore.shared.registerPersistedHosts(
            fetchHosts().map(\.id)
        )
        SSHAuthenticationPolicyStore.shared.observeGlobalKeyRequirement(
            appearance.requireBiometricForKeyUse
        )
        SSHAuthenticationPolicyStore.shared.observePasswordCredentialRevision(
            KeychainHelper.passwordCredentialRevision
        )
    }

    // MARK: - Share-in (Upload sheet)

    private func handleIncomingOpenURL(_ url: URL) {
        if handleShareExtensionURL(url) {
            return
        }
        handleIncomingShareURL(url)
    }

    private func handleShareExtensionURL(_ url: URL) -> Bool {
        guard url.scheme == "tessera", url.host == "share-inbox" else {
            return false
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard
            let itemID = components?.queryItems?.first(where: { $0.name == "id" })?.value,
            UUID(uuidString: itemID) != nil
        else {
            DiagnosticLogStore.appendApp("share-extension open ignored reason=invalid-id")
            return true
        }
        DiagnosticLogStore.appendApp("share-extension open received id=\(String(itemID.prefix(8)))")
        scheduleShareInboxSweep(reason: "open-url")
        presentQueuedShareForSelectedHostIfClear(reason: "open-url")
        return true
    }

    private func scheduleShareInboxSweep(reason: String) {
        processPendingShareInboxItems(reason: reason)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            processPendingShareInboxItems(reason: "\(reason)-delayed")
        }
    }

    private func processPendingShareInboxItems(reason: String) {
        guard !appLockController.isLocked else { return }
        guard let rootURL = shareInboxRootURL() else { return }
        guard FileManager.default.fileExists(atPath: rootURL.path) else { return }

        do {
            for directory in try shareInboxDirectories(rootURL: rootURL) {
                if isShareInboxConsumed(directory.lastPathComponent) {
                    cleanupShareInboxDirectory(directory, reason: "\(reason)-already-consumed")
                    continue
                }
                if shareInboxFiles(in: directory).isEmpty {
                    markShareInboxConsumed(directory.lastPathComponent)
                    cleanupShareInboxDirectory(directory, reason: "\(reason)-empty")
                    continue
                }
                if readShareInboxMetadata(in: directory)?.targetHostID == nil {
                    markShareInboxConsumed(directory.lastPathComponent)
                    cleanupShareInboxDirectory(directory, reason: "\(reason)-untargeted")
                }
            }
            presentQueuedShareForSelectedHostIfClear(reason: reason)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            DiagnosticLogStore.appendApp("share-extension sweep failed reason=\(reason) error=\(error.localizedDescription)")
        }
    }

    private func shareInboxRootURL() -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: shareInboxAppGroupID)?
            .appendingPathComponent(shareInboxFolderName, isDirectory: true)
    }

    private func shareInboxTargetsURL() -> URL? {
        shareInboxRootURL()?
            .appendingPathComponent(shareInboxTargetsFileName, isDirectory: false)
    }

    private func publishShareExtensionTargets(reason: String) {
        publishShareExtensionTargets(candidates: uploadHostCandidates(), reason: reason)
    }

    private func publishShareExtensionTargets(
        candidates: [UploadHostCandidate],
        reason: String
    ) {
        guard let targetsURL = shareInboxTargetsURL() else { return }
        do {
            try FileManager.default.createDirectory(
                at: targetsURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let document = ShareExtensionUploadTargetsDocument(
                updatedAt: Date(),
                targets: candidates.map(ShareExtensionUploadTarget.init(candidate:))
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(document)
            try data.write(to: targetsURL, options: .atomic)
            DiagnosticLogStore.appendApp(
                "share-extension targets published reason=\(reason) count=\(document.targets.count)"
            )
        } catch {
            DiagnosticLogStore.appendApp(
                "share-extension targets publish failed reason=\(reason) error=\(error.localizedDescription)"
            )
        }
    }

    private var shareInboxDefaults: UserDefaults {
        UserDefaults(suiteName: shareInboxAppGroupID) ?? .standard
    }

    private func isShareInboxConsumed(_ itemID: String) -> Bool {
        shareInboxDefaults.stringArray(forKey: shareInboxConsumedDefaultsKey)?
            .contains(itemID) == true
    }

    private func markShareInboxConsumed(_ itemID: String) {
        var consumed = shareInboxDefaults.stringArray(forKey: shareInboxConsumedDefaultsKey) ?? []
        consumed.removeAll { $0 == itemID }
        consumed.append(itemID)
        if consumed.count > shareInboxConsumedLimit {
            consumed = Array(consumed.suffix(shareInboxConsumedLimit))
        }
        shareInboxDefaults.set(consumed, forKey: shareInboxConsumedDefaultsKey)
    }

    private func cleanupShareInboxDirectory(_ inboxURL: URL, reason: String) {
        do {
            try FileManager.default.removeItem(at: inboxURL)
            DiagnosticLogStore.appendApp(
                "share-extension inbox cleanup ok reason=\(reason) id=\(inboxURL.lastPathComponent)"
            )
        } catch CocoaError.fileNoSuchFile {
            return
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            DiagnosticLogStore.appendApp(
                "share-extension inbox cleanup failed reason=\(reason) id=\(inboxURL.lastPathComponent) error=\(error.localizedDescription)"
            )
        }
    }

    private func presentQueuedShareForSelectedHostIfClear(reason: String) {
        guard !appLockController.isLocked,
              pendingUploadRequests.isEmpty,
              uploadRequest == nil,
              restorePrompt == nil,
              hostKeyRequest == nil,
              activeShareQueueUpload == nil,
              let hostID = selectedShareQueueHostID(),
              let queued = nextQueuedShareFile(for: hostID)
        else { return }

        let candidates = uploadHostCandidates()
        guard let candidate = candidates.first(where: { $0.id == hostID }) else {
            DiagnosticLogStore.appendApp(
                "share-extension queue skipped reason=\(reason) host=\(String(hostID.uuidString.prefix(8))) missing-candidate=true"
            )
            return
        }

        do {
            activeShareQueueUpload = ActiveShareQueueUpload(
                itemID: queued.itemID,
                inboxURL: queued.inboxURL,
                hostID: hostID,
                sourceFileURL: queued.fileURL
            )
            uploadSheetModel.candidates = [candidate]
            uploadRequest = try makeUploadRequest(
                from: queued.fileURL,
                displayName: queued.fileURL.lastPathComponent,
                sourceHint: "Share"
            )
            DiagnosticLogStore.appendApp(
                "share-extension queue presenting reason=\(reason) host=\(String(hostID.uuidString.prefix(8))) file=\(queued.fileURL.lastPathComponent)"
            )
        } catch {
            activeShareQueueUpload = nil
            uploadFailureMessage = "\(queued.fileURL.lastPathComponent): \(error.localizedDescription)"
            DiagnosticLogStore.appendApp(
                "share-extension queue staging failed reason=\(reason) host=\(String(hostID.uuidString.prefix(8))) error=\(error.localizedDescription)"
            )
        }
    }

    private func selectedShareQueueHostID() -> UUID? {
        switch selectedItem {
        case .session(let id):
            return activeSessions.first(where: { $0.id == id })?.persistedHostID
        case .host(let id):
            return id
        default:
            return nil
        }
    }

    private func nextQueuedShareFile(for hostID: UUID) -> ShareInboxQueuedFile? {
        guard let rootURL = shareInboxRootURL(),
              FileManager.default.fileExists(atPath: rootURL.path)
        else { return nil }

        do {
            for inboxURL in try shareInboxDirectories(rootURL: rootURL) {
                let itemID = inboxURL.lastPathComponent
                if isShareInboxConsumed(itemID) {
                    cleanupShareInboxDirectory(inboxURL, reason: "queue-already-consumed")
                    continue
                }
                let metadata = readShareInboxMetadata(in: inboxURL)
                guard metadata?.targetHostID == hostID else { continue }
                let files = shareInboxFiles(in: inboxURL)
                guard let fileURL = files.first else {
                    markShareInboxConsumed(itemID)
                    cleanupShareInboxDirectory(inboxURL, reason: "queue-empty")
                    continue
                }
                return ShareInboxQueuedFile(
                    itemID: itemID,
                    inboxURL: inboxURL,
                    hostID: metadata?.targetHostID,
                    fileURL: fileURL
                )
            }
        } catch {
            DiagnosticLogStore.appendApp(
                "share-extension queue scan failed host=\(String(hostID.uuidString.prefix(8))) error=\(error.localizedDescription)"
            )
        }
        return nil
    }

    private func finishQueuedShareUpload(
        _ queued: ActiveShareQueueUpload,
        reason: String
    ) {
        activeShareQueueUpload = nil
        do {
            try FileManager.default.removeItem(at: queued.sourceFileURL)
            DiagnosticLogStore.appendApp(
                "share-extension queue file consumed reason=\(reason) host=\(String(queued.hostID.uuidString.prefix(8))) file=\(queued.sourceFileURL.lastPathComponent)"
            )
        } catch CocoaError.fileNoSuchFile {
            DiagnosticLogStore.appendApp(
                "share-extension queue file already missing reason=\(reason) file=\(queued.sourceFileURL.lastPathComponent)"
            )
        } catch CocoaError.fileReadNoSuchFile {
            DiagnosticLogStore.appendApp(
                "share-extension queue file already missing reason=\(reason) file=\(queued.sourceFileURL.lastPathComponent)"
            )
        } catch {
            DiagnosticLogStore.appendApp(
                "share-extension queue file cleanup failed reason=\(reason) file=\(queued.sourceFileURL.lastPathComponent) error=\(error.localizedDescription)"
            )
        }

        if shareInboxFiles(in: queued.inboxURL).isEmpty {
            markShareInboxConsumed(queued.itemID)
            cleanupShareInboxDirectory(queued.inboxURL, reason: "queue-\(reason)")
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            presentQueuedShareForSelectedHostIfClear(reason: "queue-\(reason)-next")
        }
    }

    private func shareInboxDirectories(rootURL: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .contentModificationDateKey,
                .creationDateKey
            ],
            options: [.skipsHiddenFiles]
        )
        .filter { url in
            ((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) == true
        }
        .sorted { lhs, rhs in
            shareInboxSortDate(lhs) < shareInboxSortDate(rhs)
        }
    }

    private func shareInboxFiles(in inboxURL: URL) -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: inboxURL,
                includingPropertiesForKeys: [
                    .isDirectoryKey,
                    .contentModificationDateKey,
                    .creationDateKey
                ],
                options: [.skipsHiddenFiles]
            )
            .filter { url in
                ((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? true) == false
                    && url.lastPathComponent != shareInboxMetadataFileName
            }
            .sorted { lhs, rhs in
                shareInboxSortDate(lhs) < shareInboxSortDate(rhs)
            }
        } catch {
            return []
        }
    }

    private func readShareInboxMetadata(in inboxURL: URL) -> ShareInboxMetadata? {
        let metadataURL = inboxURL
            .appendingPathComponent(shareInboxMetadataFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: metadataURL) else { return nil }
        do {
            return try JSONDecoder().decode(ShareInboxMetadata.self, from: data)
        } catch {
            DiagnosticLogStore.appendApp(
                "share-extension metadata ignored id=\(inboxURL.lastPathComponent) error=\(error.localizedDescription)"
            )
            return nil
        }
    }

    private func shareInboxSortDate(_ url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [
            .contentModificationDateKey,
            .creationDateKey
        ])
        return values?.contentModificationDate
            ?? values?.creationDate
            ?? .distantPast
    }

    /// "Copy to Tessera" entry point. The provided URL is only readable
    /// inside this callback (security scope), so stage a copy first;
    /// the sheet presents against the staged file. Never auto-connects:
    /// the bridge dials only when the user taps Upload.
    private func handleIncomingShareURL(_ url: URL) {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        stageUploadRequest(
            from: url,
            displayName: url.lastPathComponent,
            sourceHint: nil,
            failureContext: "share-in",
            cleanupURL: nil
        )
    }

    private func uploadDiagnosticLog() {
        guard !DiagnosticLogStore.info().isEmpty else { return }
        stageUploadRequest(
            from: DiagnosticLogStore.logFileURL,
            displayName: "tessera-diagnostics.log",
            sourceHint: "Diagnostics",
            failureContext: "diagnostics-upload",
            cleanupURL: nil
        )
    }

    @discardableResult
    private func stageUploadRequest(
        from url: URL,
        displayName: String,
        sourceHint: String?,
        failureContext: String,
        cleanupURL: URL?
    ) -> Bool {
        do {
            pendingUploadRequests.append(try makeUploadRequest(
                from: url,
                displayName: displayName,
                sourceHint: sourceHint
            ))
            if let cleanupURL {
                try? FileManager.default.removeItem(at: cleanupURL)
            }
            presentParkedUploadIfClear()
            return true
        } catch {
            let message = error.localizedDescription
            DiagnosticLogStore.appendApp("\(failureContext) staging failed: \(message)")
            uploadFailureMessage = "\(displayName): \(message)"
            return false
        }
    }

    private func makeUploadRequest(
        from url: URL,
        displayName: String,
        sourceHint: String?
    ) throws -> UploadRequest {
        let staged = try FilesPanelController.stageLocalCopy(of: url)
        let size = (try? FileManager.default
            .attributesOfItem(atPath: staged.path)[.size] as? NSNumber)?
            .uint64Value
        return UploadRequest(
            stagedURL: staged,
            displayName: displayName,
            fileSize: size,
            sourceHint: sourceHint
        )
    }

    /// Single gate for presenting a parked share-in request: only when
    /// unlocked and no sibling sheet is up. Re-attempted whenever the
    /// lock, the restore prompt, or the host-key prompt clears.
    private func presentParkedUploadIfClear() {
        guard let parked = pendingUploadRequests.first,
              uploadRequest == nil,
              restorePrompt == nil,
              hostKeyRequest == nil,
              !appLockController.isLocked else { return }
        pendingUploadRequests.removeFirst()
        uploadSheetModel.candidates = uploadHostCandidates()
        uploadRequest = parked
    }

    private func refreshUploadCandidatesIfPresented() {
        guard uploadRequest != nil else { return }
        // Change-guarded: the cwd/state publishers replay on
        // resubscription; writing an equal array would re-render (and
        // resubscribe) for nothing.
        let fresh = uploadCandidatesForPresentedSheet()
        if fresh != uploadSheetModel.candidates {
            uploadSheetModel.candidates = fresh
            DiagnosticLogStore.appendApp(
                "upload-sheet candidates refreshed: "
                + fresh.map { "\($0.label):\($0.isConnected ? "up" : $0.isConnecting ? "conn" : $0.isFailed ? "fail" : "down")" }
                    .joined(separator: " ")
            )
        }
    }

    private func uploadCandidatesForPresentedSheet() -> [UploadHostCandidate] {
        let candidates = uploadHostCandidates()
        guard let hostID = activeShareQueueUpload?.hostID else {
            return candidates
        }
        return candidates.filter { $0.id == hostID }
    }

    /// On-demand cwd for the Upload sheet's selected host. The mirror
    /// (session.remoteWorkingDirectory) is only fed organically by tmux
    /// pane metadata, OSC 7, or the panel's poller — on plain SSH/mosh
    /// with no panel ever opened it's empty at share time. This runs
    /// ONE discovery exec over the host's bridge (same machinery as the
    /// panel's poller; the user's share/selection is the gesture that
    /// permits the bridge connect — no terminal session is opened).
    private func resolveSessionCwdIfNeeded(for candidateID: UUID) {
        guard let live = activeSessions.first(where: {
            $0.persistedHostID == candidateID
                && sharedState(of: $0) == .connected
        }) else {
            DiagnosticLogStore.appendApp(
                "upload-cwd resolve skipped host=\(String(candidateID.uuidString.prefix(8))) reason=no-connected-session"
            )
            return
        }
        let terminal = live.session.terminalSession
        if terminal.sessionCommands.workingDirectory != nil {
            // Mirror already knows (e.g. it filled after the sheet
            // presented) — just get the row updated.
            DiagnosticLogStore.appendApp("upload-cwd resolve mirror-already-set")
            refreshUploadCandidatesIfPresented()
            return
        }
        guard !cwdResolutionsInFlight.contains(candidateID) else {
            DiagnosticLogStore.appendApp("upload-cwd resolve already-in-flight")
            return
        }
        let discovery: RemoteCwdPoller.ShellDiscovery
        if live.effectiveLaunchMode != .customCommand {
            // tmux launch modes: NEVER guess with the shell heuristic —
            // the host can run several tmux sessions and it confidently
            // answers with another session's window. Ask tmux itself
            // for OUR named session's active pane: session-scoped, and
            // independent of the -CC side channel, which is
            // deliberately DOWN for backgrounded sessions (007c674
            // steady state), so pane metadata can't answer here.
            guard let name = MoshBootstrap.resolvedTmuxSessionName(
                for: terminal.host) else {
                DiagnosticLogStore.appendApp(
                    "upload-cwd resolve skipped reason=tmux-mode-without-session-name"
                )
                return
            }
            discovery = .tmuxSession(name: name)
        } else if case .mosh(let s) = live.session, let pid = s.remoteServerPID {
            // The PID anchor beats the heuristic when the bootstrap
            // banner delivered one.
            discovery = .moshServerChild(serverPID: pid)
        } else {
            discovery = .newestLoginShell
        }
        // Credential-reuse rule as in performUpload: the live session's
        // snapshot, never a rebuilt DTO.
        let bridge: FileBridge
        switch live.session {
        case .ssh(let s):
            bridge = fileBridges.bridge(
                for: s.host, requireBiometric: s.requireBiometric,
                isSecureEnclave: s.isSecureEnclave)
        case .mosh(let s):
            bridge = fileBridges.bridge(
                for: s.host, requireBiometric: s.requireBiometric,
                isSecureEnclave: s.isSecureEnclave)
        }
        cwdResolutionsInFlight.insert(candidateID)
        DiagnosticLogStore.appendApp(
            "upload-cwd resolve mode=\(live.effectiveLaunchMode.rawValue) discovery=\(String(describing: discovery))"
        )
        Task {
            defer { cwdResolutionsInFlight.remove(candidateID) }
            do {
                try await bridge.connect()
                let output = try await bridge.exec(
                    RemoteCwdPoller.discoveryCommand(for: discovery),
                    inShell: false
                )
                let path = RemoteCwdPoller.reportedPath(in: output)
                DiagnosticLogStore.appendApp(
                    "upload-cwd resolve result=\(path == nil ? "missing" : "present") rawBytes=\(output.utf8.count)"
                )
                // Don't stomp a value that arrived organically (pane
                // metadata / OSC 7) while the probe was in flight.
                if terminal.sessionCommands.workingDirectory == nil, let path {
                    terminal.remoteWorkingDirectory = path
                }
            } catch {
                DiagnosticLogStore.appendApp(
                    "upload-cwd resolve failed error=\(error.localizedDescription)"
                )
                // cwd row simply stays disabled; temp still works.
            }
            refreshUploadCandidatesIfPresented()
        }
    }

    /// Host rows for the Upload sheet. Persisted hosts only — a
    /// quick-connect session's credentials died with its DTO, so the
    /// bridge couldn't be rebuilt for it.
    private func uploadHostCandidates() -> [UploadHostCandidate] {
        let selectedSessionID: UUID? = {
            if case .session(let id) = selectedItem { return id }
            return nil
        }()
        return fetchHosts().map { host in
            let sessions = activeSessions.filter { $0.persistedHostID == host.id }
            let connected = sessions.filter {
                sharedState(of: $0) == .connected
            }
            let connecting = sessions.contains {
                switch sharedState(of: $0) {
                case .idle, .connecting: return true
                default: return false
                }
            }
            let failed = sessions.contains {
                if case .failed = sharedState(of: $0) { return true }
                return false
            }
            let cwdSource = connected.first { $0.id == selectedSessionID }
                ?? connected.max { $0.createdAt < $1.createdAt }
            return UploadHostCandidate(
                id: host.id,
                label: "\(host.user)@\(host.name.isEmpty ? host.address : host.name)",
                isConnected: !connected.isEmpty,
                isConnecting: connected.isEmpty && connecting,
                isActiveSession: connected.contains { $0.id == selectedSessionID },
                isFailed: connected.isEmpty && !connecting && failed,
                sessionCwd: cwdSource?.session.terminalSession.sessionCommands.workingDirectory
            )
        }
    }

    @discardableResult
    private func startUpload(
        request: UploadRequest,
        candidate: UploadHostCandidate,
        destination: UploadDestination,
        pastePath: Bool
    ) -> UploadExecution? {
        let bridge: FileBridge
        if let live = activeSessions.first(where: { $0.persistedHostID == candidate.id }) {
            // A live session exists: reuse ITS credential snapshot. The
            // rebuilt-DTO path below would carry an empty transient
            // password, and the registry refreshes the cached (shared!)
            // bridge's credentials on every hit — rebuilding here would
            // stomp the working password the session typed at connect.
            switch live.session {
            case .ssh(let s):
                bridge = fileBridges.bridge(
                    for: s.host,
                    requireBiometric: s.requireBiometric,
                    isSecureEnclave: s.isSecureEnclave
                )
            case .mosh(let s):
                bridge = fileBridges.bridge(
                    for: s.host,
                    requireBiometric: s.requireBiometric,
                    isSecureEnclave: s.isSecureEnclave
                )
            }
        } else {
            guard let persistedHost = fetchHost(candidate.id) else {
                uploadFailureMessage = String(localized: "The selected host is no longer available.")
                return nil
            }
            let storedKey = configuredStoredKey(for: persistedHost)
            bridge = fileBridges.bridge(
                for: Host(from: persistedHost),
                requireBiometric: requiresBiometricForKeyUse(
                    on: persistedHost, storedKey: storedKey),
                isSecureEnclave: storedKey?.isSecureEnclave ?? false
            )
        }
        let queue = fileBridges.transferQueue(for: bridge)
        let item: TransferItem
        switch destination {
        case .sessionCwd(let directory):
            item = queue.enqueueUpload(localURL: request.stagedURL, toDirectory: directory)
        case .temp:
            item = queue.enqueuePasteUpload(localURL: request.stagedURL)
        }
        let execution = UploadExecution(
            item: item,
            queue: queue,
            hostID: candidate.id,
            displayName: request.displayName,
            stagedURL: request.stagedURL,
            pastePath: pastePath
        )
        let queuedUpload = activeShareQueueUpload
        Task {
            await item.awaitFinished()
            switch item.phase {
            case .failed(let message):
                switch execution.delivery {
                case .foreground:
                    // The sheet stays up and renders the failure beside
                    // the file, with a retry action that reuses the staged
                    // local copy.
                    break
                case .background:
                    discardStagedUpload(request)
                case .none:
                    uploadFailureMessage = "\(request.displayName): \(message)"
                    discardStagedUpload(request)
                    dismissUploadExecution(request: request, queuedUpload: queuedUpload, reason: "cancelled")
                }
            case .completed:
                if let path = item.resolvedRemotePath {
                    let outcome = UploadCompletionDelivery.deliver(
                        path: path,
                        delivery: execution.delivery,
                        injectIntoTerminal: { path in
                            guard let target = uploadTargetSession(for: candidate.id) else {
                                return false
                            }
                            // Do not overwrite a path already waiting for a
                            // connecting terminal. The delivery policy copies
                            // this later completion to the clipboard instead.
                            guard target.pendingPathInjection == nil else {
                                return false
                            }
                            // A connecting session retains this injection until
                            // its connected state arrives.
                            target.pendingPathInjection = path
                            return true
                        },
                        copyToClipboard: { UIPasteboard.general.string = $0 }
                    )
                    if outcome == .clipboardFallback {
                        uploadCompletionMessage = String(localized: "The terminal is no longer available, so the remote path was copied to the clipboard.")
                    }
                }
                discardStagedUpload(request)
                if case .foreground = execution.delivery {
                    dismissUploadExecution(request: request, queuedUpload: queuedUpload, reason: "uploaded")
                }
            case .cancelled:
                discardStagedUpload(request)
                if case .none = execution.delivery {
                    dismissUploadExecution(request: request, queuedUpload: queuedUpload, reason: "cancelled")
                }
            case .queued, .running, .cancelling:
                assertionFailure("awaitFinished returned before the upload reached a terminal phase")
            }
        }
        return execution
    }

    private func dismissUploadExecution(
        request: UploadRequest,
        queuedUpload: ActiveShareQueueUpload?,
        reason: String
    ) {
        if uploadRequest?.id == request.id {
            uploadRequest = nil
            scheduleParkedUploadAfterDismissal()
        }
        if let queuedUpload, activeShareQueueUpload?.itemID == queuedUpload.itemID {
            finishQueuedShareUpload(queuedUpload, reason: reason)
        }
    }

    private func discardStagedUpload(_ request: UploadRequest) {
        do {
            try FileManager.default.removeItem(at: request.stagedURL)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return
        } catch {
            DiagnosticLogStore.appendApp(
                "share upload staging cleanup failed file=\(request.displayName) error=\(error.localizedDescription)"
            )
        }
    }

    /// Direct document-open and extension-queue arrivals share a single
    /// presentation slot. If another document arrived while this sheet was
    /// transferring, wait for UIKit's dismissal transition before promoting
    /// the parked request; setting a replacement item in the same transaction
    /// can leave the second sheet silently unpresented.
    private func scheduleParkedUploadAfterDismissal() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            presentParkedUploadIfClear()
            presentQueuedShareForSelectedHostIfClear(reason: "upload-dismissed")
        }
    }

    /// The session whose terminal receives a paste-path injection: the
    /// selected one when it belongs to this host, else the newest —
    /// Connected or actively connecting sessions. SessionView retains a
    /// pending injection across connecting→connected, so a fast upload cannot
    /// outrun restore and silently swallow the promised path.
    private func uploadTargetSession(for hostID: UUID) -> (any TerminalSession)? {
        let sessions = activeSessions.filter {
            guard $0.persistedHostID == hostID else { return false }
            switch sharedState(of: $0) {
            case .connecting, .connected:
                return true
            case .idle, .disconnected, .failed:
                return false
            }
        }
        if case .session(let id) = selectedItem,
           let selected = sessions.first(where: { $0.id == id }) {
            return selected.session.terminalSession
        }
        return sessions.max { $0.createdAt < $1.createdAt }?.session.terminalSession
    }

    private func fetchHosts() -> [PersistedHost] {
        let descriptor = FetchDescriptor<PersistedHost>()
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    private func persistDetectedOSHint(_ detected: String, forHostID hostID: UUID) {
        guard !HostOSDetectionState.isManuallySet(hostID: hostID),
              let host = fetchHost(hostID),
              host.osHint != detected
        else { return }
        host.osHint = detected
        try? modelContext.save()
    }

    private func createAndEditNewHost() {
        requestSavedHostAdmission(newRowCount: 1, resume: insertAndEditNewHost)
    }

    private func insertAndEditNewHost() {
        var descriptor = FetchDescriptor<PersistedHost>(
            sortBy: [SortDescriptor(\.sortOrder, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        let maxSortOrder = (try? modelContext.fetch(descriptor))?
            .first?.sortOrder ?? 0

        let newHost = PersistedHost(
            name: "",
            address: "",
            port: 22,
            autoTmux: true,
            sortOrder: maxSortOrder + 1,
            identity: nil
        )
        modelContext.insert(newHost)
        try? modelContext.save()
        selectedItem = .host(newHost.id)
    }

    /// Single admission funnel for every saved-host creation path (manual
    /// add, ⌘N, sidebar, Handoff prefill). The policy decides from the live
    /// persisted-host count and the store's access state before any row is
    /// staged or inserted; an entitled or under-limit caller resumes inline,
    /// so those paths stay byte-identical to a direct call. A completed
    /// purchase resumes the original action once via the store's deferred
    /// token — the resumed editor is the only confirmation.
    ///
    /// Coalescing rule: the purchase path admits ONE pending request at a
    /// time. While a prompt is open or parked, a second over-limit request
    /// (⌘N works under a sheet; a concurrent Handoff) must not replace the
    /// deferred token or the presented item — that would silently drop the
    /// first requester. The user resolves the open prompt, then retries the
    /// second action.
    @discardableResult
    private func requestSavedHostAdmission(
        newRowCount: Int,
        resume: @escaping () -> Void,
        onCancel: (() -> Void)? = nil
    ) -> Bool {
        guard let existingHostCount = savedHostCountForAdmission() else {
            return false
        }
        switch SavedHostAdmissionPolicy.decision(
            existingHostCount: existingHostCount,
            newRowCount: newRowCount,
            access: hostAccessStore.accessState
        ) {
        case .allow:
            resume()
            return true
        case .checkingEntitlement, .requiresPurchase:
            // Reconstruct StoreKit ownership at the exact gate before showing
            // purchase UI. This is silent (`Transaction.currentEntitlements`,
            // never AppStore.sync) and covers a prior IAP on a newly installed
            // device even if the app-start scan has not landed yet. Later taps
            // coalesce onto this one admission task.
            guard admissionWaitTask == nil,
                  unlimitedHostsPrompt == nil,
                  pendingUnlimitedHostsPrompt == nil,
                  !pendingApprovalWasDismissed else { return false }
            admissionWaitTask = Task { @MainActor in
                defer { admissionWaitTask = nil }
                let refreshedAccess = await hostAccessStore.accessStateForPersistenceAdmission()
                guard let refreshedHostCount = savedHostCountForAdmission() else {
                    onCancel?()
                    return
                }
                switch SavedHostAdmissionPolicy.decision(
                    existingHostCount: refreshedHostCount,
                    newRowCount: newRowCount,
                    access: refreshedAccess
                ) {
                case .allow:
                    resume()
                case .checkingEntitlement:
                    // Verification is still unavailable. Keep the exact action
                    // behind the neutral explainer, whose error/retry state does
                    // not claim that this customer is free.
                    registerPendingAdmission(resume: resume, onCancel: onCancel)
                    presentUnlimitedHostsPrompt(kind: .explainer)
                case .requiresPurchase:
                    registerPendingAdmission(resume: resume, onCancel: onCancel)
                    presentUnlimitedHostsPrompt(
                        kind: hostAccessStore.hasSeenUnlimitedHostsOffer
                            ? .limitNotice
                            : .explainer
                    )
                }
            }
            return true
        }
    }

    private func registerPendingAdmission(
        resume: @escaping () -> Void,
        onCancel: (() -> Void)?
    ) {
        hostAccessStore.setDeferredPostPurchaseAction(resume)
        pendingAdmissionCancellation = onCancel
        pendingApprovalWasDismissed = false
    }

    private func cancelPendingAdmission() {
        hostAccessStore.clearDeferredPostPurchaseAction()
        let cancellation = pendingAdmissionCancellation
        pendingAdmissionCancellation = nil
        pendingApprovalWasDismissed = false
        cancellation?()
    }

    private func finishPendingAdmissionBookkeeping() {
        pendingAdmissionCancellation = nil
        pendingApprovalWasDismissed = false
    }

    private func savedHostCountForAdmission() -> Int? {
        do {
            return try modelContext.fetchCount(FetchDescriptor<PersistedHost>())
        } catch {
            hostAdmissionFailureMessage = String(
                localized: "Tessera could not read saved hosts. Nothing was changed; try again.",
                comment: "Saved-host count could not be read, so admission was blocked"
            )
            DiagnosticLogStore.appendApp(
                "host admission result=blocked reason=swiftdata-count error='\(error.localizedDescription)'"
            )
            return nil
        }
    }

    /// Parks the prompt when a sibling sheet or the app lock is up — two
    /// sheets set in one transaction means one silently never presents.
    private func presentUnlimitedHostsPrompt(kind: UnlimitedHostsPromptItem.Kind) {
        let item = UnlimitedHostsPromptItem(kind: kind)
        guard hostKeyRequest == nil,
              restorePrompt == nil,
              uploadRequest == nil,
              bootstrapQuotaDecision == nil,
              !appLockController.isLocked else {
            pendingUnlimitedHostsPrompt = item
            return
        }
        unlimitedHostsPrompt = item
        recordExplainerPresentationIfNeeded(item)
    }

    private func presentParkedUnlimitedHostsPromptIfClear() {
        guard let parked = pendingUnlimitedHostsPrompt,
              unlimitedHostsPrompt == nil,
              hostKeyRequest == nil,
              restorePrompt == nil,
              uploadRequest == nil,
              bootstrapQuotaDecision == nil,
              !appLockController.isLocked else { return }
        pendingUnlimitedHostsPrompt = nil
        unlimitedHostsPrompt = parked
        recordExplainerPresentationIfNeeded(parked)
    }

    /// Records the one auto-explainer at presentation, not just dismissal —
    /// if the app is killed while the first explainer is up, a
    /// dismissal-only write would auto-present it a second time on the next
    /// over-limit attempt. The sheet's onDismiss write stays as backstop.
    private func recordExplainerPresentationIfNeeded(_ item: UnlimitedHostsPromptItem) {
        guard item.kind == .explainer,
              hostAccessStore.accessState == .free else { return }
        hostAccessStore.hasSeenUnlimitedHostsOffer = true
    }

    private func presentBootstrapQuotaDecision(
        plan: BootstrapImportPlan,
        remainingFreeSlots: Int,
        respond: @escaping (BootstrapAdmissionResponse) -> Void
    ) {
        let item = BootstrapQuotaDecisionItem(
            plan: plan,
            remainingFreeSlots: remainingFreeSlots,
            respond: respond
        )
        guard hostKeyRequest == nil,
              restorePrompt == nil,
              uploadRequest == nil,
              unlimitedHostsPrompt == nil,
              !appLockController.isLocked else {
            pendingBootstrapQuotaDecision = item
            return
        }
        bootstrapQuotaDecision = item
    }

    private func presentParkedBootstrapQuotaDecisionIfClear() {
        guard let parked = pendingBootstrapQuotaDecision,
              bootstrapQuotaDecision == nil,
              hostKeyRequest == nil,
              restorePrompt == nil,
              uploadRequest == nil,
              unlimitedHostsPrompt == nil,
              !appLockController.isLocked else { return }
        pendingBootstrapQuotaDecision = nil
        bootstrapQuotaDecision = parked
    }

    /// Auto-runs the first-launch walkthrough exactly once. Gated so it never
    /// interrupts a session restore: only fires from a clean landing state
    /// (no active sessions, nothing selected). The controller itself enforces
    /// the `hasSeenWelcome` + zero-hosts conditions, so this is safe to call on
    /// every appearance.
    private func maybeBeginOnboarding() {
        #if DEBUG
        if ReadingPlaceShellFixture.isEnabled { onboarding.phase = .inactive; return }
        #endif

        // The 0.4.2 card waits behind app lock and a restore prompt, as the
        // welcome waits behind the setup sheet; each re-runs this on clearing.
        guard !appLockController.isLocked, restorePrompt == nil else { return }
        #if DEBUG
        if activeSessions.isEmpty, selectedItem == nil {
            if ProcessInfo.processInfo.environment["TESSERA_ONBOARDING_MATRIX_AUTOPLAY"] == "1" {
                beginOnboardingMatrixSequenceIfNeeded()
                return
            }
            if ProcessInfo.processInfo.environment["TESSERA_FORCE_TOUR_WELCOME"] == "1" {
                onboarding.phase = .welcome
                return
            }
            if let rawStep = ProcessInfo.processInfo.environment["TESSERA_FORCE_TOUR_STEP"],
               let step = Int(rawStep),
               onboarding.steps.indices.contains(step) {
                onboarding.phase = .touring(step)
                return
            }
        }
        #endif
        // `presentedContent` mounts before this outer view's onAppear. Start
        // the authoritative first-open flow here as well so the legacy iPad
        // tour cannot arm underneath it due to SwiftUI modifier ordering.
        prepareBootstrapFlow()
        guard !bootstrapCoordinator.isPresented else {
            onboarding.phase = .inactive
            return
        }
        let hostCount = fetchHosts().count
        // Before the empty-landing guard: someone updating with restored
        // sessions still gets the card.
        onboarding.beginWhatsNewIfNeeded(
            hostCount: hostCount,
            isLocked: appLockController.isLocked,
            isSetupPresented: bootstrapCoordinator.isPresented
        )
        guard onboarding.phase == .inactive,
              activeSessions.isEmpty, selectedItem == nil else { return }
        onboarding.beginIfFirstLaunch(
            hasHosts: hostCount > 0,
            hasSeen: appearance.hasSeenWelcome
        )
    }

    #if DEBUG
    /// Drives stable visual states without relaunching between every screenshot.
    /// The exhaustive matrix runner watches the marker in this disposable app
    /// container, waits for SwiftUI to settle, then captures with simctl.
    private func beginOnboardingMatrixSequenceIfNeeded() {
        guard onboardingMatrixTask == nil else { return }
        let states: [(String, OnboardingPhase)] = [
            ("welcome", .welcome),
            ("step-1", .touring(0)),
            ("step-2", .touring(1)),
            ("step-3", .touring(2)),
            ("step-4", .touring(3)),
            ("step-5", .touring(4)),
            ("step-6", .touring(5)),
            ("step-7", .touring(6)),
            ("step-8", .touring(7)),
            ("step-9", .touring(8)),
            ("step-10", .touring(9)),
            ("step-11", .touring(10)),
            ("whats-new", .whatsNew),
        ]
        let markerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tessera-onboarding-matrix-state.txt")

        onboardingMatrixTask = Task { @MainActor in
            for (name, phase) in states {
                guard !Task.isCancelled else { return }
                onboarding.phase = phase
                try? name.write(to: markerURL, atomically: true, encoding: .utf8)
                try? await Task.sleep(for: .seconds(6))
            }
        }
    }
    #endif

    #if DEBUG
    private func startFixtureConnectionsIfReady() {
        guard didEvaluateStartupRestore, !appLockController.isLocked, restorePrompt == nil else { return }
        for (config, hostID) in FixtureConnectDebugLaunch.claimConnections() {
            guard let host = fetchHost(hostID) else {
                FixtureConnectDebugLaunch.log(config, result: "error:host-missing")
                continue
            }
            if let existing = activeSessions.first(where: {
                $0.persistedHostID == hostID && isReusableLiveSession($0)
            }) {
                selectedItem = .session(existing.id)
                sidebarVisible = false
                showEdges.explicitOpen(existing.id)
                FixtureConnectDebugLaunch.log(config, result: "skipped")
                continue
            }
            // The landing tiles, sidebar and host editor all use this exact entry point.
            let started = connect(to: host) != nil
            FixtureConnectDebugLaunch.log(config, result: started ? "started" : "error:connect-rejected")
        }
    }
    #endif

    private func attemptStartupRestoreIfReady() {
        #if DEBUG
        defer { startFixtureConnectionsIfReady() }
        #endif
        #if DEBUG
        if ReadingPlaceShellFixture.isEnabled { didEvaluateStartupRestore = true; return }
        #endif

        logRestoreDiag(
            "startup-restore-check didEvaluate=\(didEvaluateStartupRestore) locked=\(appLockController.isLocked) activeCount=\(activeSessions.count) policy=\(effectiveSessionRestorePolicy.rawValue)"
        )
        guard !didEvaluateStartupRestore else {
            logRestoreDiag("startup-restore-skip reason=already-evaluated")
            return
        }
        guard !appLockController.isLocked else {
            logRestoreDiag("startup-restore-skip reason=locked")
            return
        }
        didEvaluateStartupRestore = true

        // A tab that is already open is not a session to restore, but it says
        // nothing about the others. Refusing to run at all whenever any session
        // existed meant every launch that opens a host before restore evaluates
        // — a share target, an agent notification tap, a continuity handoff, a
        // URL open — silently took restore with it, and then cleared the
        // document it had never read.
        //
        // The shared lift (`ce403609`) was supposed to make this impossible,
        // and it did make the *rule* shared: the core has excluded live hosts
        // entry by entry since. iOS was the caller that declined to ask.
        let liveHostIDs = Set(activeSessions.compactMap(\.persistedHostID))
        if !liveHostIDs.isEmpty {
            logRestoreDiag(
                "startup-restore-live count=\(activeSessions.count) hosts=\(liveHostIDs.count) sessions=\(activeSessionSummary())"
            )
        }

        let document = sessionRestoreStore.load()
        if let document {
            logRestoreDiag(
                "startup-restore-loaded savedAt=\(document.savedAt.timeIntervalSince1970) sessions=\(document.sessions.count) selected=\(shortID(document.selectedSessionID))"
            )
        }
        let hosts = fetchHosts()
        // The hosts a snapshot could actually be reopened against. The core
        // decides *what happens*; which hosts qualify stays here, because
        // credential eligibility reads the keychain.
        let usableHostIDs = Set(hosts.filter(isHostCredentialRestorable).map(\.id))
        let action = ForegroundRestoreStartup.action(
            candidates: (document?.sessions ?? []).map {
                ForegroundRestoreStartupCandidate(
                    sessionID: $0.liveSessionID,
                    hostID: $0.persistedHostID
                )
            },
            hasDocument: document != nil,
            // SwiftData answers synchronously, so an empty list here really is
            // empty. Android's Room flow can emit before a write has landed,
            // which is why the core takes the two facts separately instead of
            // assuming one from the other.
            hostsLoaded: true,
            availableHostIDs: usableHostIDs,
            liveHostIDs: liveHostIDs,
            selectedSessionID: document?.selectedSessionID,
            policy: effectiveSessionRestorePolicy.shared
        )

        switch action {
        case .wait(let reason):
            // Nothing is cleared on a wait. An empty host store is the one
            // case that reaches here, and deleting the document because the
            // hosts are momentarily absent is how a restore loses sessions it
            // could have reopened a moment later.
            logRestoreDiag("startup-restore-skip reason=wait-\(reason.rawValue)")
        case .skip(let reason):
            // A snapshot naming a host that is already on screen was excluded,
            // not judged unrestorable — clearing over it would throw away the
            // one entry that is certainly still wanted. Restore turned off is
            // the user asking for the store to be empty, which is a different
            // thing, so `.policyNever` still clears unconditionally. Android
            // states the same condition in `MainActivity`'s `Skip` branch.
            let keepsLiveSnapshot = reason != .policyNever
                && (document?.sessions.contains { liveHostIDs.contains($0.persistedHostID) } ?? false)
            logRestoreDiag(
                keepsLiveSnapshot
                    ? "startup-restore-keep reason=\(reason.rawValue) detail=live-host-snapshot"
                    : "startup-restore-clear reason=\(reason.rawValue)"
            )
            if reason != .noDocument, !keepsLiveSnapshot {
                sessionRestoreStore.clear()
            }
        case .restore, .offer:
            guard let document else { return }
            // Only the entries the core kept. The resolver answers about the
            // document it is handed, and a snapshot whose host is already on
            // screen would open a second tab against it: the live session
            // carries its own id and can never match the snapshot's, so the
            // idempotency check inside `restorePreviousConnections` — which
            // matches on session id — would not see it.
            let pending = restorableDocument(document, excludingHostIDs: liveHostIDs)
            // The core says which entries qualify; the resolver still produces
            // the records, because it also collapses a session's lineage and a
            // singleton tmux host into one entry, and names them for the sheet.
            let plan = restorePlan(for: pending)
            logRestoreDiag(
                "startup-restore-plan restorable=\(plan.sessions.count) skipped=\(plan.skippedCount) alreadyOpen=\(document.sessions.count - pending.sessions.count) selected=\(shortID(plan.selectedSnapshotID))"
            )
            if case .restore = action {
                logRestoreDiag("startup-restore-action restore-immediately")
                restorePreviousConnections(from: pending)
            } else {
                logRestoreDiag(
                    "startup-restore-action prompt restorable=\(plan.sessions.count) skipped=\(plan.skippedCount)"
                )
                restoreAlwaysReopen = false
                restorePrompt = SessionRestorePrompt(
                    document: pending,
                    hostNames: plan.sessions.map(\.displayName),
                    skippedCount: plan.skippedCount,
                    preserveSnapshotLiveIDs: true
                )
            }
        }
    }

    /// The stored document minus the entries whose host is already on screen.
    ///
    /// Those are not skipped and not unrestorable — they are the sessions the
    /// launch already delivered. Dropping them here keeps the sheet's count
    /// honest ("skipped because the saved host or credentials changed" is the
    /// wording it uses) and keeps the reopen loop from stacking a duplicate tab
    /// on a host the user is already looking at.
    private func restorableDocument(
        _ document: SessionRestoreDocument,
        excludingHostIDs liveHostIDs: Set<UUID>
    ) -> SessionRestoreDocument {
        guard !liveHostIDs.isEmpty else { return document }
        let sessions = document.sessions.filter { !liveHostIDs.contains($0.persistedHostID) }
        guard sessions.count != document.sessions.count else { return document }
        return SessionRestoreDocument(
            schemaVersion: document.schemaVersion,
            savedAt: document.savedAt,
            sessions: sessions,
            selectedSessionID: document.selectedSessionID.flatMap { selected in
                sessions.contains { $0.liveSessionID == selected } ? selected : nil
            }
        )
    }

    private func restorePlan(for document: SessionRestoreDocument) -> SessionRestorePlan {
        SessionRestoreResolver.resolve(
            document,
            hosts: fetchHosts(),
            isCredentialRestorable: isHostCredentialRestorable
        )
    }

    private func reopenPreviousConnections(_ prompt: SessionRestorePrompt) {
        logRestoreDiag(
            "restore-prompt-reopen alwaysReopen=\(restoreAlwaysReopen) storedSessions=\(prompt.document.sessions.count)"
        )
        if restoreAlwaysReopen {
            appearance.sessionRestorePolicy = .always
        }
        // The answer IS the verdict for these entries. Leaving them in the
        // cohort would keep them `.dead` forever — the replacement carries a
        // new liveSessionID and can never match again — so the next tick would
        // re-raise this same sheet and a second tap would duplicate the tab.
        // Retire while the prompt is still up (same order as the "not now"
        // path): a sheet answered after the deadline would otherwise close the
        // window through the backstop arm and log a drop that never happened.
        retireForegroundRestoreCohortEntries(
            prompt.document.sessions.map(\.liveSessionID),
            reason: "prompt-reopen"
        )
        restorePrompt = nil
        restorePreviousConnections(
            from: prompt.document,
            preserveSnapshotLiveIDs: prompt.preserveSnapshotLiveIDs
        )
    }

    private func skipPreviousConnections() {
        logRestoreDiag("restore-prompt-not-now clear-store")
        let declined = restorePrompt?.document.sessions.map(\.liveSessionID) ?? []
        declined.forEach(clearSessionReconnect)
        retireForegroundRestoreCohortEntries(
            declined,
            reason: "prompt-not-now"
        )
        restorePrompt = nil
        restoreAlwaysReopen = false
        closeForegroundRestoreWindow(reason: "skip-restore")
        sessionRestoreStore.clear()
        // The sessions open now are not the ones declined.
        if !activeSessions.isEmpty { persistRestoreSnapshots() }
    }

    private func restorePreviousConnections(
        from document: SessionRestoreDocument,
        preserveSnapshotLiveIDs: Bool = true,
        selectFallback: Bool = true
    ) {
        // Restoring writes snapshots, and the write re-evaluates the cohort.
        // The guard has to live here rather than only in
        // `attemptForegroundRestoreIfNeeded`, because `reopenPreviousConnections`
        // reaches this directly: without it the nested evaluation sees the
        // session being restored as still dead (its replacement carries a new
        // liveSessionID) and restores it a second time.
        let wasEvaluating = foregroundRestoreEvaluating
        foregroundRestoreEvaluating = true
        defer { foregroundRestoreEvaluating = wasEvaluating }

        // Deliberately does NOT close the restore window. Restoring one entry
        // used to clear the latch outright, which stranded every transport that
        // reported after it; the cohort decides when the window is done.
        if foregroundRestoreCohort.isEmpty {
            closeForegroundRestoreWindow(reason: "restore-begin")
        }
        let plan = restorePlan(for: document)
        logRestoreDiag(
            "restore-begin stored=\(document.sessions.count) restorable=\(plan.sessions.count) skipped=\(plan.skippedCount) selected=\(shortID(plan.selectedSnapshotID)) preserveIDs=\(preserveSnapshotLiveIDs) selectFallback=\(selectFallback)"
        )
        guard plan.hasRestorableSessions else {
            logRestoreDiag("restore-clear reason=no-restorable-at-restore-time")
            sessionRestoreStore.clear()
            if !activeSessions.isEmpty { persistRestoreSnapshots() }
            return
        }

        var restoredIDsBySnapshotID: [UUID: UUID] = [:]
        var firstRestoredID: UUID?

        for resolved in plan.sessions {
            let snapshotIDs = Set(resolved.sourceSnapshotIDs)
            let counterparts = activeSessions.filter { snapshotIDs.contains($0.id) }
            let corpses = counterparts.filter { !isReusableLiveSession($0) }

            // A foreground "missing" snapshot can still have its DEAD
            // live session on screen (.failed/.disconnected is what
            // made it missing). This restore is that session's
            // replacement, so drop the corpse first — appending
            // alongside it stacks a duplicate per foreground wake,
            // and the persisted document snowballs them (one mosh
            // host reached 4 copies, all bootstrapping at once).
            // Mirrors the failed-overlay retry gesture.
            let selectedCorpseID = corpses.first { selectedItem == .session($0.id) }?.id
            let selectionWasCorpse = selectedCorpseID != nil
            if !corpses.isEmpty {
                let corpseIDs = Set(corpses.map(\.id))
                corpses.forEach { $0.session.terminalSession.sessionCommands.disconnect() }
                activeSessions.removeAll { corpseIDs.contains($0.id) }
                logRestoreDiag(
                    "restore-replace corpses=\(corpses.map { shortID($0.id) }.joined(separator: ",")) snapshot=\(shortID(resolved.snapshot.liveSessionID))"
                )
            }

            // Idempotency: a still-viable live counterpart means there
            // is nothing left to restore for this snapshot. Re-entrant
            // foreground triggers (grace, persist, repeated scene-phase
            // flips) land here instead of stacking another duplicate.
            if let alive = counterparts.first(where: { isReusableLiveSession($0) }) {
                logRestoreDiag(
                    "restore-session-reuse live=\(shortID(alive.id)) snapshot=\(shortID(resolved.snapshot.liveSessionID))"
                )
                if let selectedCorpseID {
                    // The restore replaces the selected session object in
                    // its slot: transparent for grid authority.
                    showEdges.replaceSlot(selectedCorpseID, with: alive.id)
                    selectSession(alive.id)
                }
                if firstRestoredID == nil {
                    firstRestoredID = alive.id
                }
                for sourceID in resolved.sourceSnapshotIDs {
                    restoredIDsBySnapshotID[sourceID] = alive.id
                }
                continue
            }

            let liveSessionID = preserveSnapshotLiveIDs
                ? resolved.snapshot.liveSessionID
                : UUID()
            guard let host = fetchHost(resolved.host.id),
                  isHostCredentialRestorable(host),
                  let live = connectSavedHost(
                    host,
                    liveSessionID: liveSessionID,
                    createdAt: resolved.snapshot.createdAt,
                    effectiveLaunchModeOverride: resolved.snapshot.effectiveLaunchMode,
                    select: false
                  )
            else {
                logRestoreDiag(
                    "restore-session-skip snapshot=\(shortID(resolved.snapshot.liveSessionID)) host=\(shortID(resolved.snapshot.persistedHostID)) reason=host-missing-or-ineligible-or-connect-failed"
                )
                if selectionWasCorpse {
                    selectedItem = nil
                    sidebarVisible = true
                }
                continue
            }

            for counterpart in corpses where agentReconnectSessions.contains(counterpart.id) {
                holdAgentReconnectBinding(for: live.id)
            }
            if !preserveSnapshotLiveIDs {
                sessionReconnectAttempts[live.id] = 0
                automaticSessionStarts.insert(live.id)
            }

            let sourceIDs = resolved.sourceSnapshotIDs.map(shortID).joined(separator: ",")
            logRestoreDiag(
                "restore-session-opened live=\(shortID(live.id)) snapshot=\(shortID(resolved.snapshot.liveSessionID)) host=\(shortID(live.persistedHostID)) sources=\(sourceIDs) preserveIDs=\(preserveSnapshotLiveIDs)"
            )
            if let selectedCorpseID {
                showEdges.replaceSlot(selectedCorpseID, with: live.id)
                selectSession(live.id)
            }
            if firstRestoredID == nil {
                firstRestoredID = live.id
            }
            for sourceID in resolved.sourceSnapshotIDs {
                restoredIDsBySnapshotID[sourceID] = live.id
            }
        }

        if let selectedSnapshotID = plan.selectedSnapshotID,
           let selectedLiveID = restoredIDsBySnapshotID[selectedSnapshotID] {
            logRestoreDiag(
                "restore-select selectedSnapshot=\(shortID(selectedSnapshotID)) live=\(shortID(selectedLiveID))"
            )
            selectSession(selectedLiveID)
        } else if let firstRestoredID {
            if selectFallback {
                logRestoreDiag("restore-select fallbackFirst live=\(shortID(firstRestoredID))")
                selectSession(firstRestoredID)
            } else {
                logRestoreDiag("restore-select preserve-current firstRestored=\(shortID(firstRestoredID))")
            }
        } else {
            logRestoreDiag("restore-clear reason=no-opened-sessions")
            sessionRestoreStore.clear()
        }

        persistRestoreSnapshots()
    }

    /// Longest a restore window may stay open. Bounds every way a cohort
    /// entry can fail to reach a verdict — a wedged `.connecting`, a transport
    /// that never reports, a host the user never answers a prompt for.
    /// Derived, not chosen: a session wedged in `.connecting` reaches a verdict
    /// only when the SSH handshake budget fires, so a backstop shorter than that
    /// budget would retire it unresolved and drop its snapshot.
    private static let foregroundRestoreWindowMaxSeconds: TimeInterval =
        SSHSession.handshakeBudgetSeconds + 20

    /// Exposed so a test can assert the ordering constraint above rather than
    /// leaving it to a comment that can drift.
    static var foregroundRestoreWindowMaxSecondsForTesting: TimeInterval {
        foregroundRestoreWindowMaxSeconds
    }
    /// Earliest a still-connected entry may be believed. `activeSessions` lags
    /// a session's published state: in the 2026-08-17 repro two SSH transports
    /// died 4ms apart and the summary logged one millisecond later still
    /// printed both as connected. Plain SSH has no reachability signal to
    /// confirm against, so this floor stands in for one. It delays only the
    /// closing of the window — dead entries are restored the moment they are
    /// seen, so reconnection is not held back by it.
    private static let foregroundRestoreAliveFloorSeconds: TimeInterval = 5
    private static let foregroundRestoreTickNanoseconds: UInt64 = 500_000_000
    /// Longest step the window's clock may charge at once. Mirrors the SSH
    /// handshake watchdog's own clamp: a larger gap means the process was
    /// suspended, and a suspension is not time spent waiting on this wake.
    private static let foregroundRestoreMaxChargeSeconds: TimeInterval = 2

    @discardableResult
    private func attemptForegroundRestoreIfNeeded(reason: String) -> Bool {
        guard appPhase.isActive,
              didEvaluateStartupRestore,
              hasInactivePreservedRestoreSnapshots
        else { return false }
        guard !foregroundRestoreEvaluating else { return true }
        let wasEvaluating = foregroundRestoreEvaluating
        foregroundRestoreEvaluating = true
        defer { foregroundRestoreEvaluating = wasEvaluating }

        guard effectiveSessionRestorePolicy != .never else {
            logRestoreDiag("foreground-restore-clear reason=policy-never trigger=\(reason)")
            closeForegroundRestoreWindow(reason: "policy-never")
            sessionRestoreStore.clear()
            return true
        }

        guard let document = sessionRestoreStore.load() else {
            logRestoreDiag("foreground-restore-skip reason=no-document trigger=\(reason)")
            closeForegroundRestoreWindow(reason: "no-document")
            return false
        }

        // Seeded after the lock guard on purpose: charge passes park here, so
        // the window's clock cannot run behind a lock screen — and the persist
        // path treats latched-but-unopened as merge-protected, so the stored
        // document survives every write that lands before the unlock.
        guard !appLockController.isLocked else {
            logRestoreDiag(
                "foreground-restore-preserve reason=locked trigger=\(reason) cohort=\(foregroundRestoreCohort.count)"
            )
            scheduleForegroundRestoreTick(reason: "locked")
            return true
        }

        if foregroundRestoreWindowOpenedAt == nil {
            // Seed from the document written at the background edge, not from
            // `activeSessions`. The stored set is exactly the sessions whose
            // snapshots are at risk, and it does not lag.
            let openedAt = Date()
            foregroundRestoreWindowOpenedAt = openedAt
            foregroundRestoreChargedSeconds = 0
            foregroundRestoreLastChargeAt = openedAt
            foregroundRestoreCohort = document.sessions
            logRestoreDiag(
                "foreground-restore-window-open trigger=\(reason) cohort=\(foregroundRestoreCohort.count)"
            )
        }

        // Advance the window's clock before anything reads it, so both the
        // alive floor and the backstop below see this pass's time.
        chargeForegroundRestoreWindow()

        if activeSessions.isEmpty, foregroundRestoreCohort.count == document.sessions.count {
            // Nothing survived the wake. Restore the document whole rather
            // than entry-by-entry so the stored selection is honoured.
            logRestoreDiag(
                "foreground-restore-action restore-all trigger=\(reason) sessions=\(document.sessions.count)"
            )
            // Only `.always` acts now. Under `.ask` the entries keep their
            // cohort places — and therefore their snapshots — until the user
            // answers, or the write that follows would clear the store while
            // the unanswered sheet holds the only copy.
            if effectiveSessionRestorePolicy == .always {
                foregroundRestoreCohort = []
            }
            restoreForegroundDocument(document, reason: reason)
            // Falls through to settle/arm rather than returning: under `.ask`
            // this leaves a prompt up with an empty cohort, and an early return
            // would park the window open with no timer and no event to re-drive
            // it — after which the next foreground persist wipes the document.
            if closeForegroundRestoreWindowIfSettled(reason: "\(reason)-restore-all") {
                return true
            }
            scheduleForegroundRestoreTick(reason: reason)
            return true
        }

        let evaluation = ForegroundRestoreCohort.evaluate(
            cohort: foregroundRestoreCohort,
            live: foregroundRestoreLiveSessions(),
            elapsedSinceWindowOpened: foregroundRestoreElapsed(),
            aliveFloorSeconds: Self.foregroundRestoreAliveFloorSeconds,
            retiresDeadImmediately: effectiveSessionRestorePolicy == .always
        )
        let dead = evaluation.dead
        let retired = evaluation.retiredIDs

        if !retired.isEmpty {
            // Retire before restoring. An entry that has been acted on can
            // never be reconsidered, which is what stops a replacement that
            // fails from re-entering the cohort and looping.
            let retiredIDs = Set(retired)
            foregroundRestoreCohort.removeAll { retiredIDs.contains($0.liveSessionID) }
        }

        if !dead.isEmpty {
            logRestoreDiag(
                "foreground-restore-cohort-restore trigger=\(reason) dead=\(dead.count) remaining=\(foregroundRestoreCohort.count)"
            )
            let selected = document.selectedSessionID.flatMap { selected in
                dead.contains { $0.liveSessionID == selected } ? selected : nil
            }
            restoreForegroundDocument(
                SessionRestoreDocument(
                    savedAt: document.savedAt,
                    sessions: dead,
                    selectedSessionID: selected
                ),
                reason: "\(reason)-cohort",
                selectFallback: selected != nil,
                isCompleteDocument: false
            )
        }

        if closeForegroundRestoreWindowIfSettled(reason: reason) {
            return true
        }

        scheduleForegroundRestoreTick(reason: reason)
        return true
    }

    /// Lift the live-session facts a verdict depends on out of `LiveSession`,
    /// so the decision itself stays pure and testable.
    private func foregroundRestoreLiveSessions() -> [ForegroundRestoreLiveSession] {
        activeSessions.map { live in
            let transportConfirmed: Bool?
            if case .mosh(let mosh) = live.session {
                transportConfirmed = mosh.transportState == .connected
            } else {
                // SSH reports no reachability separate from `state`.
                transportConfirmed = nil
            }
            return ForegroundRestoreLiveSession(
                liveSessionID: live.id,
                persistedHostID: live.persistedHostID,
                state: legacySessionState(from: sharedState(of: live)),
                transportConfirmed: transportConfirmed
            )
        }
    }

    /// Charge the window's clock for the time since the last pass.
    ///
    /// The lock guard in `attemptForegroundRestoreIfNeeded` returns before
    /// this, so a re-lock mid-window costs the window at most one clamped
    /// step however long the user stays away — deliberate, and the same shape
    /// as the handshake watchdog's treatment of a suspended process.
    private func chargeForegroundRestoreWindow() {
        guard foregroundRestoreWindowOpenedAt != nil else { return }

        let now = Date()
        foregroundRestoreChargedSeconds += ForegroundRestoreCohort.chargeDelta(
            now: now,
            lastChargeAt: foregroundRestoreLastChargeAt,
            isPrompting: SSHHandshakePromptGate.isPrompting,
            maxTick: Self.foregroundRestoreMaxChargeSeconds
        )
        foregroundRestoreLastChargeAt = now
    }

    private func foregroundRestoreElapsed() -> TimeInterval {
        guard foregroundRestoreWindowOpenedAt != nil else { return 0 }
        return foregroundRestoreChargedSeconds
    }

    /// Drop an entry because the user took ownership of that session — closed
    /// it, opened its host editor, or hit retry. Without this the window would
    /// reopen a session the user deliberately dismissed.
    private func retireForegroundRestoreCohortEntries(
        _ liveSessionIDs: [UUID],
        reason: String
    ) {
        guard !liveSessionIDs.isEmpty else { return }

        let ids = Set(liveSessionIDs)
        let before = foregroundRestoreCohort.count
        foregroundRestoreCohort.removeAll { ids.contains($0.liveSessionID) }
        guard foregroundRestoreCohort.count != before else { return }

        logRestoreDiag(
            "foreground-restore-cohort-retire count=\(before - foregroundRestoreCohort.count) reason=\(reason) remaining=\(foregroundRestoreCohort.count)"
        )
        closeForegroundRestoreWindowIfSettled(reason: "retire-\(reason)")
    }

    private func retireForegroundRestoreCohortEntry(
        _ liveSessionID: UUID,
        reason: String
    ) {
        guard foregroundRestoreCohort.contains(where: { $0.liveSessionID == liveSessionID })
        else { return }

        foregroundRestoreCohort.removeAll { $0.liveSessionID == liveSessionID }
        logRestoreDiag(
            "foreground-restore-cohort-retire live=\(shortID(liveSessionID)) reason=\(reason) remaining=\(foregroundRestoreCohort.count)"
        )
        closeForegroundRestoreWindowIfSettled(reason: "retire-\(reason)")
    }

    @discardableResult
    private func closeForegroundRestoreWindowIfSettled(reason: String) -> Bool {
        guard let openedAt = foregroundRestoreWindowOpenedAt else {
            closeForegroundRestoreWindow(reason: "\(reason)-unopened")
            return true
        }

        let elapsed = foregroundRestoreElapsed()
        let wallElapsed = Date().timeIntervalSince(openedAt)
        switch ForegroundRestoreCohort.windowClosure(
            remainingCohortCount: foregroundRestoreCohort.count,
            elapsedSinceWindowOpened: elapsed,
            maxWindowSeconds: Self.foregroundRestoreWindowMaxSeconds,
            hasUnansweredPrompt: restorePrompt != nil
        ) {
        case .open:
            return false
        case .backstop:
            logRestoreDiag(
                "foreground-restore-window-backstop reason=\(reason) unresolved=\(foregroundRestoreCohort.count) elapsedMs=\(Int(elapsed * 1000)) wallMs=\(Int(wallElapsed * 1000))"
            )
            closeForegroundRestoreWindow(reason: "backstop")
            return true
        case .settled:
            logRestoreDiag(
                "foreground-restore-window-settled reason=\(reason) elapsedMs=\(Int(elapsed * 1000)) wallMs=\(Int(wallElapsed * 1000)) activeCount=\(activeSessions.count)"
            )
            closeForegroundRestoreWindow(reason: "settled")
            persistRestoreSnapshots()
            return true
        }
    }

    private func closeForegroundRestoreWindow(reason: String) {
        cancelForegroundRestoreTick(reason: reason)
        foregroundRestoreCohort = []
        foregroundRestoreWindowOpenedAt = nil
        foregroundRestoreChargedSeconds = 0
        foregroundRestoreLastChargeAt = nil
        hasInactivePreservedRestoreSnapshots = false
    }

    /// Re-evaluate on a tick as well as on session events. Some verdicts —
    /// the alive floor, the backstop — turn on elapsed time alone and would
    /// otherwise wait on an unrelated event to notice. `reason` documents the
    /// arming site in call order; the tick itself logs under "tick".
    private func scheduleForegroundRestoreTick(reason _: String) {
        guard foregroundRestoreTickTask == nil else { return }

        foregroundRestoreTickTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: ContentView.foregroundRestoreTickNanoseconds
            )
            guard !Task.isCancelled else { return }
            foregroundRestoreTickTask = nil
            guard appPhase.isActive, hasInactivePreservedRestoreSnapshots else { return }
            attemptForegroundRestoreIfNeeded(reason: "tick")
        }
    }

    private func cancelForegroundRestoreTick(reason: String) {
        guard let task = foregroundRestoreTickTask else { return }

        task.cancel()
        foregroundRestoreTickTask = nil
        logRestoreDiag("foreground-restore-tick-cancel reason=\(reason)")
    }

    @discardableResult
    private func restoreForegroundDocument(
        _ document: SessionRestoreDocument,
        reason: String,
        selectFallback: Bool = true,
        isCompleteDocument: Bool = true
    ) -> Bool {
        let plan = restorePlan(for: document)
        guard plan.hasRestorableSessions else {
            logRestoreDiag(
                "foreground-restore-clear reason=no-restorable-in-document trigger=\(reason) sessions=\(document.sessions.count) complete=\(isCompleteDocument)"
            )
            if isCompleteDocument {
                closeForegroundRestoreWindow(reason: "no-restorable-in-document")
                sessionRestoreStore.clear()
            }
            // A subset (one cohort pass) proving unrestorable — a deleted host,
            // revoked credentials — says nothing about the other entries. Their
            // snapshots stay, and the window closes on its own terms.
            return true
        }

        switch effectiveSessionRestorePolicy {
        case .always:
            logRestoreDiag(
                "foreground-restore-action restore-immediately trigger=\(reason) sessions=\(document.sessions.count)"
            )
            restorePreviousConnections(
                from: document,
                preserveSnapshotLiveIDs: false,
                selectFallback: selectFallback
            )
        case .ask:
            if let presented = restorePrompt {
                // A prompt on screen owns a snapshot set the user has not
                // answered yet, and answering it acts only on that set — so a
                // session that died after the sheet was raised would be left
                // out. Absorb a strictly larger set in place (same identity, so
                // the sheet updates rather than re-presents, and the user's
                // toggle survives); leave it alone otherwise.
                let presentedIDs = Set(presented.document.sessions.map(\.liveSessionID))
                let proposedIDs = Set(document.sessions.map(\.liveSessionID))
                guard proposedIDs.isStrictSuperset(of: presentedIDs) else {
                    logRestoreDiag(
                        "foreground-restore-preserve reason=prompt-present trigger=\(reason) presented=\(presentedIDs.count) proposed=\(proposedIDs.count)"
                    )
                    return true
                }

                logRestoreDiag(
                    "foreground-restore-action prompt-extend trigger=\(reason) presented=\(presentedIDs.count) proposed=\(proposedIDs.count)"
                )
                restorePrompt = SessionRestorePrompt(
                    id: presented.id,
                    document: document,
                    hostNames: plan.sessions.map(\.displayName),
                    skippedCount: plan.skippedCount,
                    preserveSnapshotLiveIDs: false
                )
                return true
            }
            logRestoreDiag(
                "foreground-restore-action prompt trigger=\(reason) restorable=\(plan.sessions.count) skipped=\(plan.skippedCount)"
            )
            restoreAlwaysReopen = false
            restorePrompt = SessionRestorePrompt(
                document: document,
                hostNames: plan.sessions.map(\.displayName),
                skippedCount: plan.skippedCount,
                preserveSnapshotLiveIDs: false
            )
        case .never:
            logRestoreDiag("foreground-restore-clear reason=policy-never-action trigger=\(reason)")
            closeForegroundRestoreWindow(reason: "policy-never-action")
            sessionRestoreStore.clear()
        }

        return true
    }

    private func persistRestoreSnapshots() {
        guard effectiveSessionRestorePolicy != .never else {
            logRestoreDiag("persist-clear reason=policy-never")
            hasInactivePreservedRestoreSnapshots = false
            sessionRestoreStore.clear()
            return
        }

        // Nothing may overwrite the stored document before the launch has read
        // it. The cold-start pass is the only reader of what the previous run
        // left behind, and a foreground `liveOnly` write that lands first
        // replaces that with whatever happens to be on screen — on a launch
        // that opened a host, exactly one session, whose own state change is
        // what triggered the write. The `activeSessions.isEmpty` guard in
        // `attemptStartupRestoreIfReady` used to stand in for this by refusing
        // to restore at all whenever a session existed; read-before-write is
        // the invariant it was really protecting.
        guard didEvaluateStartupRestore else {
            logRestoreDiag(
                "persist-skip reason=startup-restore-not-evaluated activeCount=\(activeSessions.count)"
            )
            return
        }

        let isActive = appPhase.isActive
        let persistMode = ForegroundRestoreCohort.persistMode(
            isActive: isActive,
            hasPreservedSnapshots: hasInactivePreservedRestoreSnapshots,
            isWindowOpen: foregroundRestoreWindowOpenedAt != nil,
            hasCohortEntries: !foregroundRestoreCohort.isEmpty
        )
        let previousDocument = persistMode == .mergeWithStored
            ? sessionRestoreStore.load()
            : nil
        var skippedNoHostMarker = 0
        var skippedMissingHost = 0
        var skippedCredential = 0
        var skippedState = 0
        var preservedInactiveFailure = 0
        let hostsByID = Dictionary(
            uniqueKeysWithValues: fetchHosts().map { ($0.id, $0) }
        )

        let currentSnapshots = activeSessions.compactMap { live -> SessionRestoreSnapshot? in
            guard let hostID = live.persistedHostID else {
                skippedNoHostMarker += 1
                logRestoreDiag(
                    "persist-skip live=\(shortID(live.id)) reason=no-persisted-host-marker state=\(stateDescription(sharedState(of: live)))"
                )
                return nil
            }
            guard let host = hostsByID[hostID] else {
                skippedMissingHost += 1
                logRestoreDiag(
                    "persist-skip live=\(shortID(live.id)) host=\(shortID(hostID)) reason=missing-host"
                )
                return nil
            }
            guard isHostCredentialRestorable(host) else {
                skippedCredential += 1
                logRestoreDiag(
                    "persist-skip live=\(shortID(live.id)) host=\(shortID(hostID)) reason=credential-ineligible mode=\(credentialModeDescription(host))"
                )
                return nil
            }

            switch sharedState(of: live) {
            case .idle, .connecting, .connected:
                break
            case .disconnected, .failed:
                guard !isActive else {
                    skippedState += 1
                    logRestoreDiag(
                        "persist-skip live=\(shortID(live.id)) host=\(shortID(hostID)) reason=foreground-terminal-state state=\(stateDescription(sharedState(of: live)))"
                    )
                    return nil
                }
                preservedInactiveFailure += 1
            }

            logRestoreDiag(
                "persist-include live=\(shortID(live.id)) host=\(shortID(hostID)) state=\(stateDescription(sharedState(of: live))) active=\(isActive)"
            )
            return SessionRestoreSnapshot(
                liveSessionID: live.id,
                persistedHostID: hostID,
                displayName: live.hostName,
                createdAt: live.createdAt,
                effectiveLaunchMode: live.effectiveLaunchMode
            )
        }

        // Which sessions a write contains, and which it selects, is the core's
        // rule — it was spelled out here and again in Kotlin, and a snapshot
        // silently dropped by one copy is a session the next wake cannot
        // reopen. What stays here is the records: they carry display names,
        // launch modes and tmux targets that mean nothing to the core.
        //
        // `storedSelection` reads whichever document this mode is merging
        // over: the one already loaded for a merge, and the store itself while
        // the window is open — where the session the user was last looking at
        // may be mid-reconnect and momentarily absent from `activeSessions`.
        let storedDocument = persistMode == .keepCohort
            ? sessionRestoreStore.load()
            : previousDocument
        var snapshotsByID: [UUID: SessionRestoreSnapshot] = [:]
        for snapshot in storedDocument?.sessions ?? [] {
            snapshotsByID[snapshot.liveSessionID] = snapshot
        }
        for snapshot in foregroundRestoreCohort {
            snapshotsByID[snapshot.liveSessionID] = snapshot
        }
        for snapshot in currentSnapshots {
            snapshotsByID[snapshot.liveSessionID] = snapshot
        }

        let entries = ForegroundRestorePersistPlan.entries(
            mode: persistMode,
            currentSessionIDs: currentSnapshots.map(\.liveSessionID),
            cohortSessionIDs: foregroundRestoreCohort.map(\.liveSessionID),
            storedSessionIDs: (previousDocument?.sessions ?? []).map(\.liveSessionID),
            maxSnapshots: ForegroundRestoreDocumentRules.maxSnapshots
        )
        let snapshots = entries.compactMap { snapshotsByID[$0.sessionID] }

        let presentedSessionID: UUID?
        if case .session(let id) = selectedItem {
            presentedSessionID = id
        } else {
            presentedSessionID = nil
        }
        let selectedSessionID = ForegroundRestorePersistPlan.selection(
            mode: persistMode,
            preferred: presentedSessionID,
            writtenSessionIDs: snapshots.map(\.liveSessionID),
            storedSelection: storedDocument?.selectedSessionID
        )

        sessionRestoreStore.save(
            sessions: snapshots,
            selectedSessionID: selectedSessionID
        )
        if !isActive {
            hasInactivePreservedRestoreSnapshots = !snapshots.isEmpty
        }
        logRestoreDiag(
            "persist-finished active=\(isActive) mode=\(persistMode) activeCount=\(activeSessions.count) previous=\(previousDocument?.sessions.count ?? 0) current=\(currentSnapshots.count) final=\(snapshots.count) selected=\(shortID(selectedSessionID)) savedAction=\(snapshots.isEmpty ? "clear-empty" : "save") skippedNoMarker=\(skippedNoHostMarker) skippedMissingHost=\(skippedMissingHost) skippedCredential=\(skippedCredential) skippedState=\(skippedState) preservedInactiveFailure=\(preservedInactiveFailure) inactivePreserved=\(hasInactivePreservedRestoreSnapshots) cohort=\(foregroundRestoreCohort.count)"
        )

        if isActive, hasInactivePreservedRestoreSnapshots {
            attemptForegroundRestoreIfNeeded(reason: "persist")
        }
    }

    private func isHostCredentialRestorable(_ host: PersistedHost) -> Bool {
        SessionRestoreEligibility.isRestorable(
            host: host,
            storedKey: { fetchStoredKey($0) }
        )
    }

    private func hostRouteHasUsableCredentials(_ host: PersistedHost) -> Bool {
        let resolution = HostJumpChainResolver.resolve(for: host, in: modelContext)
        guard !resolution.isBroken else { return false }
        return (resolution.hops + [host]).allSatisfy(isHostCredentialRestorable)
    }

    // MARK: - Sync & continuity

    private func makeContinuationSecurityPolicySnapshot(
        requiresBiometricForKeyUse: Bool? = nil
    ) -> ContinuationSecurityPolicySnapshot {
        let hosts = fetchHosts().sorted { $0.id.uuidString < $1.id.uuidString }
        let storedKeys = (try? modelContext.fetch(FetchDescriptor<StoredKey>())) ?? []
        let storedKeysByID = Dictionary(uniqueKeysWithValues: storedKeys.map { ($0.id, $0) })
        let links = (try? modelContext.fetch(FetchDescriptor<HostJumpLink>())) ?? []

        let connections = hosts.map { host in
            ContinuationSecurityPolicySnapshot.HostConnection(
                id: host.id,
                user: host.effectiveUser,
                address: host.address,
                port: host.port,
                transport: host.transport,
                launchMode: host.launchMode,
                tmuxSessionName: host.tmuxSessionName,
                launchCommand: host.launchCommand,
                environment: host.envVars,
                startupSnippet: host.startupSnippet,
                portForwardRulesData: host.portForwardRulesData
            )
        }
        let credentials = hosts.map { host in
            let credential: ContinuationSecurityPolicySnapshot.Credential
            guard let identity = host.identity else {
                return ContinuationSecurityPolicySnapshot.HostCredential(
                    hostID: host.id,
                    credential: .none(identityID: nil)
                )
            }
            switch identity.credentialMode {
            case .none:
                credential = .none(identityID: identity.id)
            case .password:
                credential = .password(identityID: identity.id)
            case .key(let keyID):
                let key = storedKeysByID[keyID]
                credential = .key(
                    identityID: identity.id,
                    keyID: keyID,
                    algorithm: key?.algorithm.rawValue,
                    authorizedKeysLine: key?.authorizedKeysLine,
                    requiresBiometric: key?.requiresBiometric,
                    isSecureEnclave: key?.isSecureEnclave
                )
            case .legacyDevKey(let filename):
                credential = .legacyDevKey(
                    identityID: identity.id,
                    filename: filename
                )
            }
            return ContinuationSecurityPolicySnapshot.HostCredential(
                hostID: host.id,
                credential: credential
            )
        }
        let jumpLinks = links
            .map {
                ContinuationSecurityPolicySnapshot.JumpLink(
                    hostID: $0.hostID,
                    jumpHostID: $0.jumpHostID
                )
            }
            .sorted {
                if $0.hostID == $1.hostID {
                    return $0.jumpHostID.uuidString < $1.jumpHostID.uuidString
                }
                return $0.hostID.uuidString < $1.hostID.uuidString
            }

        return ContinuationSecurityPolicySnapshot(
            hostConnections: connections,
            jumpLinks: jumpLinks,
            hostCredentials: credentials,
            requiresBiometricForKeyUse: requiresBiometricForKeyUse
                ?? appearance.requireBiometricForKeyUse,
            passwordCredentialRevision: KeychainHelper.passwordCredentialRevision
        )
    }

    /// Compares semantic host/route/credential policy rather than treating
    /// every SwiftData save as security-sensitive. This keeps unrelated model
    /// writes invisible while preventing an accepted continuation from being
    /// redirected or connected under policy that changed after receipt.
    private func reconcileContinuationSecurityPolicy(
        requiresBiometricForKeyUse: Bool? = nil,
        allowingCredentialCompletion explicitCredentialCompletion: Bool = false
    ) {
        let allowedCredentialCompletionHostID: UUID?
        switch continuationCoordinator.sharedState {
        case .received, .stashedBehindLock, .ready, .resolving,
             .needsHostAdmission, .connecting:
            allowedCredentialCompletionHostID = explicitCredentialCompletion
                ? continuationCoordinator.active?.descriptor.hostID
                : nil
        case .needsCredential(_, let target):
            allowedCredentialCompletionHostID = target.hostID
        case .idle, .completed, .cancelled, .failed:
            continuationSecurityPolicySnapshot = nil
            return
        }

        let current = makeContinuationSecurityPolicySnapshot(
            requiresBiometricForKeyUse: requiresBiometricForKeyUse
        )
        guard let previous = continuationSecurityPolicySnapshot else {
            continuationSecurityPolicySnapshot = current
            return
        }
        guard current.invalidates(
            replacing: previous,
            allowingCredentialCompletionFor: allowedCredentialCompletionHostID
        ) else {
            continuationSecurityPolicySnapshot = current
            return
        }

        continuationSecurityPolicySnapshot = nil
        continuationCoordinator.securityPolicyChanged()
    }

    private func reconcileEnrollmentSecurityPolicy(
        requiresBiometricForKeyUse: Bool? = nil
    ) {
        guard enrollmentCoordinator.phase.requiresSecurityPolicyMonitoring else {
            enrollmentSecurityPolicySnapshot = nil
            return
        }
        let current = makeContinuationSecurityPolicySnapshot(
            requiresBiometricForKeyUse: requiresBiometricForKeyUse
        )
        guard let previous = enrollmentSecurityPolicySnapshot else {
            enrollmentSecurityPolicySnapshot = current
            return
        }
        guard EnrollmentSecurityPolicyMonitor.invalidates(
            current,
            replacing: previous,
            expectedCredentialMutationHostID:
                enrollmentCoordinator.expectedCredentialPolicyMutationHostID
        ) else {
            enrollmentSecurityPolicySnapshot = current
            return
        }

        enrollmentSecurityPolicySnapshot = nil
        enrollmentCoordinator.securityPolicyChanged()
    }

    private func reconcileCrossDevicePairingSecurityPolicy(
        requiresBiometricForKeyUse: Bool? = nil
    ) {
        guard crossDevicePairingCoordinator.isPresented else {
            crossDeviceSecurityPolicySnapshot = nil
            return
        }
        let current = makeContinuationSecurityPolicySnapshot(
            requiresBiometricForKeyUse: requiresBiometricForKeyUse
        )
        guard let previous = crossDeviceSecurityPolicySnapshot else {
            crossDeviceSecurityPolicySnapshot = current
            return
        }
        guard current.invalidates(replacing: previous, allowingCredentialCompletionFor: nil) else {
            crossDeviceSecurityPolicySnapshot = current
            return
        }
        crossDeviceSecurityPolicySnapshot = nil
        crossDevicePairingCoordinator.securityPolicyChanged()
    }

    private func persistPairedBootstrapMutation(_ context: ModelContext) throws {
        // Both callers have already validated their mutation fence. No actor
        // suspension occurs between the approved model edit and this save.
        try PairedBootstrapPersistence.save(
            approvedSnapshot: makeContinuationSecurityPolicySnapshot(),
            previousSnapshot: crossDeviceSecurityPolicySnapshot,
            adopt: { crossDeviceSecurityPolicySnapshot = $0 },
            persist: { try context.save() }
        )
    }

    private func refreshContinuityBroadcast(reason: String) {
        continuityBroadcastTask?.cancel()

        guard appearance.handoffSessionsEnabled,
              !appLockController.isLocked,
              appPhase.isActive,
              case .session(let selectedID) = selectedItem,
              let live = activeSessions.first(where: { $0.id == selectedID }),
              sharedState(of: live) == .connected,
              let persistedID = live.persistedHostID,
              fetchHost(persistedID) != nil
        else {
            activityBroadcaster.onContinuationStreams = nil
            activityBroadcaster.publish(nil)
            return
        }

        let host: Host
        switch live.session {
        case .ssh(let session): host = session.host
        case .mosh(let session): host = session.host
        }
        var broadcastHost = host
        broadcastHost.launchMode = live.effectiveLaunchMode
        broadcastHost.autoTmux = live.effectiveLaunchMode != .customCommand
        if live.effectiveLaunchMode == .customCommand {
            broadcastHost.tmuxSessionName = nil
        }
        let resolvedTmuxName: String?
        switch live.effectiveLaunchMode {
        case .autoTmux:
            resolvedTmuxName = HostRuntimeStateStore.sessionName(for: host)
        case .pinnedTmux:
            resolvedTmuxName = live.pinnedSessionName ?? host.tmuxSessionName
        case .customCommand:
            resolvedTmuxName = nil
        }
        let route = host.jumpChain + [host]
        if host.storedKeyID != nil || host.privateKeyFilename != nil {
            activityBroadcaster.onContinuationStreams = { [enrollmentCoordinator] input, output in
                enrollmentSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
                enrollmentCoordinator.acceptOriginStreams(
                    input: input,
                    output: output,
                    focusedHost: host
                )
            }
        } else {
            // S6 deliberately omits peer enrollment when the origin has only
            // password access. The password path remains locally self-serve.
            activityBroadcaster.onContinuationStreams = nil
        }

        continuityBroadcastTask = Task { @MainActor in
            var fingerprints: [UUID: String] = [:]
            var routeEndpoints: [String] = []
            for routeHost in route {
                if Task.isCancelled { return }
                routeEndpoints.append("\(routeHost.address):\(routeHost.port)")
                let trustEndpoint = sshHostKeyEndpoint(routeEndpoints: routeEndpoints)
                if let fingerprint = await KnownHostsStore.shared.trustedFingerprint(
                    for: trustEndpoint
                ) {
                    fingerprints[routeHost.id] = fingerprint
                }
            }
            guard !Task.isCancelled,
                  selectedItem == .session(selectedID),
                  activeSessions.first(where: { $0.id == selectedID })
                    .map({ sharedState(of: $0) == .connected }) == true
            else { return }

            do {
                let descriptor = try SessionActivityDescriptor(
                    host: broadcastHost,
                    resolvedTmuxSessionName: resolvedTmuxName,
                    hostKeyFingerprint: fingerprints[host.id],
                    viaHostKeyFingerprints: fingerprints
                )
                activityBroadcaster.publish(descriptor)
                DiagnosticLogStore.appendApp(
                    "continuity broadcast refresh reason=\(reason) result=ready"
                )
            } catch {
                activityBroadcaster.reportFailure(error.localizedDescription)
                DiagnosticLogStore.appendApp(
                    "continuity broadcast refresh reason=\(reason) result=invalid error='\(error.localizedDescription)'"
                )
            }
        }
    }

    private func handleIncomingContinuation(_ pending: PendingContinuation) {
        guard !appLockController.isLocked else { return }
        continuationCompletionTask?.cancel()
        continuationCompletionTask = nil
        continuationSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
        let descriptor = pending.descriptor
        continuationOverlay = ContinuationOverlayPresentation(
            descriptor: descriptor,
            phase: .resolving
        )

        let candidates = fetchHosts().map { persisted in
            ContinuationHostCandidate(
                host: Host(from: persisted),
                connectionKey: persisted.connectionKey
            )
        }
        continuationCoordinator.consume(pending.id)
        guard continuationCoordinator.active?.id == pending.id,
              let resolution = continuationCoordinator.resolve(
                pending.id,
                among: candidates,
                hasSavedHost: { fetchHost($0) != nil }
              )
        else { return }

        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["TESSERA_CONTINUITY_HARNESS"],
           let scenario = ContinuityDebugHarnessScenario.make(value: value),
           scenario.pausesAfterResolution {
            let resolvedAs: String
            switch resolution {
            case .fastPath:
                resolvedAs = "exact saved-host match"
            case .endpointMatch:
                resolvedAs = "endpoint saved-host match"
            case .prefill:
                resolvedAs = "unexpected prefill"
            }
            continuationOverlay?.phase = .failed(
                "Harness resolved an \(resolvedAs) and stopped before connecting."
            )
            return
        }
        #endif

        switch resolution {
        case .fastPath(let host), .endpointMatch(let host):
            guard let persisted = fetchHost(host.id) else {
                continuationOverlay?.phase = .failed(
                    String(localized: "The matching saved host disappeared before the continuation could start.")
                )
                continuationCoordinator.credentialEnrollmentFailed()
                return
            }
            guard hostRouteHasUsableCredentials(persisted) else {
                continuationOverlay = nil
                continuationDraft = ContinuationDraft(
                    descriptor: descriptor,
                    rootHostID: persisted.id,
                    insertedHostIDs: []
                )
                selectedItem = .host(persisted.id)
                sidebarVisible = false
                return
            }
            guard continuationCoordinator.credentialEnrollmentCompleted(
                continuationID: pending.id,
                hostID: persisted.id
            ) else { return }
            continuationConnectionHostID = persisted.id
            continuationOverlay?.phase = .connecting
            guard let live = connectSavedHost(
                persisted,
                continuationDescriptor: descriptor,
                select: true
            ) else {
                continuationOverlay?.phase = .failed(
                    String(localized: "Tessera could not create the requested session.")
                )
                continuationCoordinator.connectionFailed()
                return
            }
            continuationLiveSessionID = live.id
            // Handoff/QR receipt is an explicit open of the target session,
            // evaluated once its routing (selection, creation) settles.
            showEdges.explicitOpen(live.id)
            if sessionRegistry.isRenderReady(live.id) {
                finishContinuationAfterRenderReady()
            }

        case .prefill:
            continuationOverlay = nil
            beginContinuationPrefill(descriptor)
        }
    }

    private func updateContinuationOverlay(for event: RestoreStateEvent) {
        guard continuationLiveSessionID == event.liveSessionID else { return }
        // `sessionStatePublisher` is rebuilt on every body evaluation and
        // `@Published` replays the current state to each new subscriber, so
        // the same `.connected` event re-arrives after any state mutation.
        // Once the overlay reached `.attached`, such a replay must be a
        // no-op: downgrading to `.connecting` and re-finishing would cancel
        // and restart the dismissal task on every re-render, keeping the
        // overlay on screen forever.
        switch event.state {
        case .idle, .connecting:
            if continuationOverlay?.phase != .attached {
                continuationOverlay?.phase = .connecting
            }
        case .connected:
            guard continuationOverlay?.phase != .attached else { return }
            // SSH/mosh transport readiness precedes the user-visible launch
            // boundary for every mode. In particular, tmux still has to
            // hydrate and paint its first pane. SessionRegistry owns that
            // shared render-ready signal, so the blocking overlay stays up.
            continuationOverlay?.phase = .connecting
            if sessionRegistry.isRenderReady(event.liveSessionID) {
                finishContinuationAfterRenderReady()
            }
        case .disconnected:
            if case .connecting = continuationCoordinator.sharedState {
                continuationCoordinator.connectionFailed()
            }
            continuationOverlay?.phase = .failed(
                String(localized: "The remote session disconnected before it was ready.")
            )
            if continuationOverlay == nil {
                continuationLiveSessionID = nil
                continuationConnectionHostID = nil
                continuationCoordinator.finishActive()
            }
        case .failed:
            if case .connecting = continuationCoordinator.sharedState {
                continuationCoordinator.connectionFailed()
            }
            continuationOverlay?.phase = .failed(
                String(localized: "Authentication or transport setup failed. Review this device's credential and try again.")
            )
            if continuationOverlay == nil {
                continuationLiveSessionID = nil
                continuationConnectionHostID = nil
                continuationCoordinator.finishActive()
            }
        }
    }

    /// Swap the blocking connect card for the non-interactive S2/S3 toast only
    /// after the terminal surface underneath is genuinely usable. The toast
    /// then gets out of the way without requiring a second user action.
    private func finishContinuationAfterRenderReady() {
        guard let liveID = continuationLiveSessionID,
            sessionRegistry.isRenderReady(liveID),
              let continuationID = continuationCoordinator.active?.id,
              let hostID = continuationConnectionHostID
        else { return }

        if case .connecting = continuationCoordinator.sharedState {
            guard continuationCoordinator.connectionCompleted(
                continuationID: continuationID,
                hostID: hostID
            ) else { return }
        }

        // Editor/enrollment continuations use the normal session surface with
        // no blocking overlay. The shared completion receipt is still recorded
        // at the same render-ready boundary before releasing the activity.
        guard let overlay = continuationOverlay else {
            continuationLiveSessionID = nil
            continuationConnectionHostID = nil
            continuationCoordinator.finishActive()
            return
        }
        guard overlay.phase != .attached else { return }

        DiagnosticLogStore.appendApp("continuity overlay phase=attached")
        continuationOverlay?.phase = .attached
        continuationCompletionTask?.cancel()
        let overlayID = overlay.id
        continuationCompletionTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled,
                  continuationOverlay?.id == overlayID,
                  continuationOverlay?.phase == .attached
            else { return }
            DiagnosticLogStore.appendApp("continuity overlay phase=dismissed")
            continuationOverlay = nil
            continuationLiveSessionID = nil
            continuationConnectionHostID = nil
            continuationCompletionTask = nil
            continuationCoordinator.finishActive()
        }
    }

    private func beginContinuationPrefill(_ descriptor: SessionActivityDescriptor) {
        if let conflict = continuationRouteConflict(for: descriptor) {
            continuationCoordinator.hostAdmissionDenied()
            continuationOverlay = ContinuationOverlayPresentation(
                descriptor: descriptor,
                phase: .failed(conflict)
            )
            DiagnosticLogStore.appendApp(
                "continuity prefill result=rejected-route-conflict error='\(conflict)'"
            )
            return
        }

        let plannedInsertedIDs = ContinuationInsertionPlanner.plannedInsertedHostIDs(
            for: descriptor
        ) { id in
            fetchHost(id) != nil
        }
        guard let existingHostCount = savedHostCountForAdmission() else {
            continuationCoordinator.hostAdmissionDenied()
            continuationCoordinator.finishActive()
            return
        }

        // A Handoff that would persist new saved-host rows funnels through
        // the same admission policy as a manual add, before anything is
        // staged or inserted. The resume re-enters this function whole, so
        // the conflict preflight and the quota both re-evaluate against
        // current state; a declined purchase leaves zero mutation.
        switch SavedHostAdmissionPolicy.decision(
            existingHostCount: existingHostCount,
            newRowCount: plannedInsertedIDs.count,
            access: hostAccessStore.accessState
        ) {
        case .allow:
            stageContinuationPrefill(descriptor, plannedInsertedIDs: plannedInsertedIDs)
        case .checkingEntitlement, .requiresPurchase:
            // The coordinator owns entitlement-readiness, the deferred token,
            // and the prompt; its resume re-enters this function rather than
            // the insert, so nothing can stage a row before the decision.
            let accepted = requestSavedHostAdmission(
                newRowCount: plannedInsertedIDs.count,
                resume: { self.beginContinuationPrefill(descriptor) },
                onCancel: {
                    self.continuationCoordinator.hostAdmissionDenied()
                    self.continuationCoordinator.finishActive()
                }
            )
            if !accepted {
                continuationCoordinator.hostAdmissionDenied()
                continuationCoordinator.finishActive()
                presentContinuityFailure(
                    String(localized: "Finish the current host setup, then try Handoff again."),
                    source: .incoming
                )
            }
        }
    }

    private func stageContinuationPrefill(
        _ descriptor: SessionActivityDescriptor,
        plannedInsertedIDs: Set<UUID>
    ) {
        var insertedIDs = Set<UUID>()
        ContinuationDraftRecoveryStore().stage(hostIDs: plannedInsertedIDs)

        func persistedHost(for endpoint: SessionActivityEndpoint) -> PersistedHost {
            if let existing = fetchHost(endpoint.hostID) {
                return existing
            }
            let host = PersistedHost(
                id: endpoint.hostID,
                name: endpoint.name,
                address: endpoint.address,
                port: endpoint.port,
                autoTmux: false,
                transport: endpoint.transport,
                launchMode: .customCommand,
                sortOrder: fetchHosts().count
            )
            host.user = endpoint.user
            modelContext.insert(host)
            insertedIDs.insert(host.id)
            return host
        }

        let viaHosts = descriptor.via.map(persistedHost(for:))
        let root = PersistedHost(
            id: descriptor.hostID,
            name: descriptor.name,
            address: descriptor.address,
            port: descriptor.port,
            autoTmux: descriptor.launchMode != .customCommand,
            transport: descriptor.transport,
            launchMode: descriptor.launchMode,
            tmuxSessionName: descriptor.launchMode == .pinnedTmux
                ? descriptor.tmuxSessionName : nil,
            sortOrder: fetchHosts().count
        )
        root.user = descriptor.user
        modelContext.insert(root)
        insertedIDs.insert(root.id)

        if !viaHosts.isEmpty {
            for index in 1..<viaHosts.count {
                // Existing route hosts passed the preflight below and must
                // remain byte-for-byte local configuration. Only a host
                // inserted for this draft is allowed to acquire a link.
                if insertedIDs.contains(viaHosts[index].id) {
                    HostJumpChainResolver.setJumpHost(
                        viaHosts[index - 1].id,
                        for: viaHosts[index].id,
                        in: modelContext
                    )
                }
            }
            HostJumpChainResolver.setJumpHost(
                viaHosts.last?.id,
                for: root.id,
                in: modelContext
            )
        }

        continuationDraft = ContinuationDraft(
            descriptor: descriptor,
            rootHostID: root.id,
            insertedHostIDs: insertedIDs
        )
        guard let continuationID = continuationCoordinator.active?.id,
              continuationCoordinator.hostAdmissionCompleted(
                continuationID: continuationID,
                admittedHostID: root.id,
                insertedHostIDs: insertedIDs
              )
        else {
            for hostID in insertedIDs {
                HostJumpChainResolver.removeOutgoingLink(for: hostID, in: modelContext)
            }
            for hostID in insertedIDs {
                if let host = fetchHost(hostID) {
                try? HostAgentForwardingSettings.remove(for: host.id, in: modelContext)
                modelContext.delete(host)
            }
            }
            try? modelContext.save()
            continuationDraft = nil
            ContinuationDraftRecoveryStore().clear()
            return
        }
        // The shared coordinator approved this exact host insertion plan.
        // Treat the admitted route as the new baseline before SwiftData's
        // autosave notification arrives, so expected credential setup may
        // continue without making unrelated route edits acceptable.
        continuationSecurityPolicySnapshot = makeContinuationSecurityPolicySnapshot()
        selectedItem = .host(root.id)
        sidebarVisible = false
    }

    #if DEBUG
    /// Seeds only public host metadata for the simulator resolver oracle. The
    /// matching flow is stopped before connection creation, so this helper
    /// never stores or invents credentials and never initiates a connection.
    private func prepareContinuityHarnessSavedHostIfNeeded() {
        guard let value = ProcessInfo.processInfo.environment["TESSERA_CONTINUITY_HARNESS"],
              let scenario = ContinuityDebugHarnessScenario.make(value: value)
        else { return }

        let savedID: UUID
        switch scenario.savedHostSeed {
        case .none:
            return
        case .exact(let id), .endpoint(let id):
            savedID = id
        }
        guard fetchHost(savedID) == nil else { return }

        let endpoint = scenario.descriptor.endpoint
        let host = PersistedHost(
            id: savedID,
            name: endpoint.name,
            address: endpoint.address,
            port: endpoint.port,
            autoTmux: scenario.descriptor.launchMode != .customCommand,
            transport: endpoint.transport,
            launchMode: scenario.descriptor.launchMode,
            tmuxSessionName: scenario.descriptor.tmuxSessionName,
            sortOrder: fetchHosts().count
        )
        host.user = endpoint.user
        modelContext.insert(host)
        try? modelContext.save()
    }

    /// Seeds the saved host + local credential for the live continuation
    /// harness so the injected descriptor takes the production fast path.
    private func prepareContinuityLiveHarnessSavedHostIfNeeded() {
        guard let cfg = ContinuityLiveHarnessConfiguration.load() else { return }
        guard fetchHost(ContinuityLiveHarnessConfiguration.hostID) == nil else {
            NSLog("[ContinuityLiveHarness] saved host already present")
            return
        }
        let identity = Identity(
            name: "Live Harness",
            user: cfg.user,
            credentialMode: .none
        )
        modelContext.insert(identity)
        do {
            if cfg.generateSourceKey == true {
                let key = try KeyStore.generateEd25519(
                    name: "QR live source", context: modelContext
                )
                modelContext.insert(key)
                identity.credentialMode = .key(key.id)
                // Only the public line leaves Keychain/the simulator. The
                // fixture driver installs it before requesting continuation.
                let documents = FileManager.default.urls(
                    for: .documentDirectory, in: .userDomainMask
                )[0]
                try Data(key.authorizedKeysLine.utf8).write(
                    to: documents.appendingPathComponent("qr-live-source.pub"),
                    options: .atomic
                )
            } else if let password = cfg.password {
                try KeychainHelper.setPassword(password, forIdentityID: identity.id)
                identity.credentialMode = .password
            } else {
                NSLog("[ContinuityLiveHarness] missing credential configuration")
                modelContext.delete(identity)
                return
            }
        } catch {
            NSLog("[ContinuityLiveHarness] keychain seed failed: \(error)")
            return
        }
        let host = PersistedHost(
            id: ContinuityLiveHarnessConfiguration.hostID,
            name: cfg.name,
            address: cfg.address,
            port: cfg.port,
            autoTmux: cfg.launchMode != .customCommand,
            transport: cfg.transport,
            launchMode: cfg.launchMode,
            tmuxSessionName: cfg.tmuxSessionName,
            sortOrder: fetchHosts().count,
            identity: identity
        )
        host.user = cfg.user
        modelContext.insert(host)
        try? modelContext.save()
        NSLog("[ContinuityLiveHarness] seeded host id=\(host.id)")
    }

    /// Presents the real informed-TOFU sheet with a continuation fingerprint,
    /// but no SSH session. The test must choose a safe terminal action so the
    /// continuation backing the request is always resumed.
    private func presentContinuityHostKeyHarnessIfNeeded() {
        guard hostKeyRequest == nil,
              let mode = ProcessInfo.processInfo.environment[
                "TESSERA_CONTINUITY_HOSTKEY_HARNESS"
              ],
              mode == "match" || mode == "mismatch"
        else { return }

        let actual = "SHA256:continuity-harness-actual"
        let challenge = HostKeyVerificationChallenge(
            endpoint: "continuity-harness.invalid:22",
            fingerprint: actual,
            keyType: "ssh-ed25519",
            isChanged: false,
            oldFingerprint: nil,
            peerFingerprint: mode == "match"
                ? actual
                : "SHA256:continuity-harness-other-device",
            peerLabel: "iPad"
        )
        Task { @MainActor in
            _ = await withCheckedContinuation { continuation in
                hostKeyRequest = HostKeyVerificationRequest(
                    challenge: challenge,
                    continuation: continuation
                )
            }
        }
    }
    #endif

    /// A Handoff descriptor may reference a bastion that already exists on
    /// this device. Reusing it is safe only when both its endpoint and its
    /// complete outward route already match. The prefill is never allowed to
    /// rewrite saved routing as a side effect of merely opening an activity.
    private func continuationRouteConflict(
        for descriptor: SessionActivityDescriptor
    ) -> String? {
        let existingVia = Dictionary(uniqueKeysWithValues: descriptor.via.compactMap {
            endpoint -> (UUID, ContinuationSavedRouteEndpoint)? in
            guard let existing = fetchHost(endpoint.hostID) else { return nil }
            return (
                endpoint.hostID,
                ContinuationSavedRouteEndpoint(
                    endpoint: SessionActivityEndpoint(
                        hostID: existing.id,
                        name: existing.name,
                        user: existing.effectiveUser,
                        address: existing.address,
                        port: existing.port,
                        transport: existing.transport
                    ),
                    jumpHostID: HostJumpChainResolver.link(
                        for: existing.id,
                        in: modelContext
                    )?.jumpHostID
                )
            )
        })
        let conflict = ContinuationRouteReusePolicy.conflict(
            for: descriptor,
            destinationIdentifierExists: fetchHost(descriptor.hostID) != nil,
            savedVia: existingVia
        )

        switch conflict {
        case .destinationIdentifierAlreadyExists:
            return String(localized: "A saved host already uses this continuation identifier but does not match its endpoint. Review that host before reconnecting.")
        case .endpointDiffers(let hostID):
            guard let existing = fetchHost(hostID) else { return String(localized: "A saved jump host has different connection details. Tessera did not change it.") }
            let existingLabel = existing.name.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty ? existing.address : existing.name
            return String(localized: "The saved jump host \(existingLabel) has different connection details. Tessera did not change it.")
        case .routeDiffers(let hostID):
            guard let existing = fetchHost(hostID) else { return String(localized: "A saved jump route differs from the other device. Tessera did not reroute it.") }
            let existingLabel = existing.name.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty ? existing.address : existing.name
            return String(localized: "The saved jump route for \(existingLabel) differs from the other device. Tessera did not reroute it.")
        case nil:
            return nil
        }
    }

    private func cancelContinuationDraft(resetNavigation: Bool = true) {
        guard let draft = continuationDraft else { return }
        for hostID in draft.insertedHostIDs {
            HostJumpChainResolver.removeOutgoingLink(
                for: hostID,
                in: modelContext
            )
        }
        for hostID in draft.insertedHostIDs {
            if let host = fetchHost(hostID) {
                try? HostAgentForwardingSettings.remove(for: host.id, in: modelContext)
                modelContext.delete(host)
            }
        }
        try? modelContext.save()
        continuationDraft = nil
        ContinuationDraftRecoveryStore().clear()
        enrollmentCoordinator.onRequesterEnrollmentCompleted = nil
        continuationCoordinator.cancel()
        if resetNavigation {
            selectedItem = nil
            sidebarVisible = true
        }
    }

    /// A continuation prefill uses staged SwiftData rows because the shared
    /// host editor is model-backed. Leaving that editor is an explicit abandon
    /// boundary: delete every staged row immediately and release the active
    /// continuation so another Handoff can be accepted without relaunching.
    private func abandonContinuationDraftIfNeeded(afterSelecting selection: SidebarItem?) {
        guard let draft = continuationDraft,
              selection != .host(draft.rootHostID)
        else { return }
        cancelContinuationDraft(resetNavigation: false)
    }

    private func recoverAbandonedContinuationDraftIfNeeded() {
        guard continuationDraft == nil,
              continuationCoordinator.active == nil,
              let recovery = ContinuationDraftRecoveryStore().load()
        else { return }

        let hostIDs = Set(recovery.hostIDs)
        for hostID in hostIDs {
            HostJumpChainResolver.removeOutgoingLink(
                for: hostID,
                in: modelContext
            )
        }
        for host in fetchHosts() where hostIDs.contains(host.id) {
            try? HostAgentForwardingSettings.remove(for: host.id, in: modelContext)
            modelContext.delete(host)
        }

        if let identities = try? modelContext.fetch(FetchDescriptor<Identity>()) {
            let identityIDs = Set(recovery.identityIDs)
            for identity in identities where identityIDs.contains(identity.id) {
                _ = try? KeychainHelper.deletePassword(forIdentityID: identity.id)
                modelContext.delete(identity)
            }
        }
        try? modelContext.save()
        ContinuationDraftRecoveryStore().clear()
        DiagnosticLogStore.appendApp(
            "continuity prefill recovered abandonedHosts=\(hostIDs.count) abandonedIdentities=\(recovery.identityIDs.count)"
        )
    }

    private func handleQuickConnect(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let userAndHost = trimmed.split(
            separator: "@",
            omittingEmptySubsequences: false
        )
        guard userAndHost.count == 2 else { return }

        let user = String(userAndHost[0])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hostAndPort = userAndHost[1].split(
            separator: ":",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard !user.isEmpty, !hostAndPort.isEmpty else { return }

        let address = String(hostAndPort[0])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }

        let port: Int
        if hostAndPort.count == 2 {
            let portString = String(hostAndPort[1])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedPort = Int(portString),
                  (1...65535).contains(parsedPort) else { return }
            port = parsedPort
        } else {
            port = 22
        }

        let hostDTO = Host(
            name: address,
            address: address,
            port: port,
            user: user
        )
        let session: Session
        let requireBiometric = appearance.requireBiometricForKeyUse
        switch hostDTO.transport {
        case .ssh:
            session = .ssh(SSHSession(
                host: hostDTO,
                requireBiometric: requireBiometric
            ))
        case .mosh:
            session = .mosh(MoshSession(
                host: hostDTO,
                requireBiometric: requireBiometric
            ))
        }
        let live = LiveSession(
            session: session,
            hostName: hostDTO.name.isEmpty ? hostDTO.address : hostDTO.name,
            hostKey: "\(hostDTO.transport.rawValue):\(hostDTO.user)@\(hostDTO.address):\(hostDTO.port)",
            launchMode: hostDTO.launchMode,
            pinnedSessionName: hostDTO.tmuxSessionName?
                .trimmingCharacters(in: .whitespaces)
        )
        activeSessions.append(live)
        selectedItem = .session(live.id)
        sidebarVisible = false
    }

    @discardableResult
    private func connect(
        to persistedHost: PersistedHost,
        password: String = "",
        jumpPasswords: [UUID: String] = [:],
        continuationDescriptor: SessionActivityDescriptor? = nil
    ) -> LiveSession? {
        connectSavedHost(
            persistedHost,
            password: password,
            jumpPasswords: jumpPasswords,
            continuationDescriptor: continuationDescriptor,
            select: true
        )
    }

    /// Rebuild a mosh session as plain SSH after its driver never made UDP
    /// contact through a jump chain (the bastioned-topology common case —
    /// `MoshSession.recommendsSSHFallback`). Same launch mode and host
    /// snapshot, fresh LiveSession id so SessionView restarts its connect
    /// task; selection follows.
    private func attemptMoshJumpFallback(liveSessionID: UUID) {
        guard let index = activeSessions.firstIndex(where: { $0.id == liveSessionID }),
              case .mosh(let moshSession) = activeSessions[index].session,
              moshSession.recommendsSSHFallback else { return }

        let old = activeSessions[index]
        var fallbackHost = moshSession.host
        fallbackHost.transport = .ssh
        let sshSession = SSHSession(
            host: fallbackHost,
            requireBiometric: moshSession.requireBiometric,
            isSecureEnclave: moshSession.isSecureEnclave
        )
        // hostKey is deliberately kept: it is the logical endpoint identity
        // used for singleton-tmux reuse and the landing tile's active badge,
        // both of which compare against the persisted host's (still mosh)
        // connectionKey. Only the running transport changed.
        let replacement = LiveSession(
            session: .ssh(sshSession),
            hostName: old.hostName,
            persistedHostID: old.persistedHostID,
            hostKey: old.hostKey,
            launchMode: old.launchMode,
            effectiveLaunchMode: old.effectiveLaunchMode,
            pinnedSessionName: old.pinnedSessionName,
            createdAt: old.createdAt
        )
        activeSessions[index] = replacement
        transferSessionReferences(from: old.id, to: replacement.id)
        // The fallback IS this session's recovery, and the replacement carries a
        // new liveSessionID the cohort entry can never match again. Left in, the
        // entry would read `.dead` forever and be restored alongside the
        // fallback — two tabs for one host.
        retireForegroundRestoreCohortEntry(old.id, reason: "mosh-jump-fallback")
        logRestoreDiag(
            "mosh-jump-fallback live=\(shortID(old.id)) replacement=\(shortID(replacement.id)) host=\(shortID(old.persistedHostID))"
        )
    }

    /// Rebuild a mosh session whose host answered that its mosh-server is
    /// gone (`MoshSession.recommendsReconnectAfterServerLoss` — a reboot or
    /// an OOM kill). Nothing will ever answer the old client again, and the
    /// user's only other way out is closing the tab and reconnecting, which is
    /// exactly this: same transport, launch mode and host snapshot on a fresh
    /// server, a new LiveSession id so SessionView restarts its connect task,
    /// and everything that pointed at the old session follows. A replacement
    /// that cannot connect fails on its own with the ordinary retry overlay,
    /// so this cannot loop. Sessions that `MoshServerLossRecovery` keeps stay
    /// failed, with the reason and Retry on screen.
    private func attemptMoshServerLossReconnect(liveSessionID: UUID) {
        guard let index = activeSessions.firstIndex(where: { $0.id == liveSessionID }),
              case .mosh(let moshSession) = activeSessions[index].session,
              moshSession.recommendsReconnectAfterServerLoss else { return }

        let old = activeSessions[index]
        let decision = MoshServerLossRecovery.decide(
            launchMode: moshSession.host.launchMode,
            launchCommand: moshSession.host.launchCommand,
            restorePolicy: effectiveSessionRestorePolicy,
            isAppLocked: appLockController.isLocked
        )
        guard decision == .rebuild else {
            logRestoreDiag(
                "mosh-server-lost-kept live=\(shortID(old.id)) host=\(shortID(old.persistedHostID)) reason=\(decision.rawValue)"
            )
            return
        }
        let replacementSession = MoshSession(
            host: moshSession.host,
            requireBiometric: moshSession.requireBiometric,
            isSecureEnclave: moshSession.isSecureEnclave,
            preserveTmuxGeometry: moshSession.preserveTmuxGeometry,
            // The decision above saw this session's snapshot, and so does the
            // rebuild's launch (mode, command, tmux name); only credentials
            // and endpoints are read from the live host.
            serverLossRecoveryRestorePolicy: effectiveSessionRestorePolicy
        )
        let replacement = LiveSession(
            session: .mosh(replacementSession),
            hostName: old.hostName,
            persistedHostID: old.persistedHostID,
            hostKey: old.hostKey,
            launchMode: old.launchMode,
            effectiveLaunchMode: old.effectiveLaunchMode,
            pinnedSessionName: old.pinnedSessionName,
            createdAt: old.createdAt
        )
        activeSessions[index] = replacement
        transferSessionReferences(from: old.id, to: replacement.id)
        // Same reasoning as the jump fallback: the replacement IS this
        // entry's recovery, and its new id can never match the entry again.
        retireForegroundRestoreCohortEntry(old.id, reason: "mosh-server-lost")
        logRestoreDiag(
            "mosh-server-lost-reconnect live=\(shortID(old.id)) replacement=\(shortID(replacement.id)) host=\(shortID(old.persistedHostID))"
        )
    }

    /// A mosh session whose server is gone stays failed while the recovery
    /// keeps it: behind the lock, or under a policy that keeps it. Its state
    /// does not change when those do.
    private func reconsiderMoshServerLoss() {
        let failed = activeSessions.filter { live in
            guard case .mosh = live.session, case .failed = sharedState(of: live) else { return false }
            return true
        }
        for live in failed {
            attemptMoshServerLossReconnect(liveSessionID: live.id)
        }
    }

    /// Host-key and Face ID prompts (both behind the handshake prompt gate)
    /// pause the pending show clocks of sessions still connecting: the
    /// user's step is in progress.
    private func updateGridAuthorityPromptPause() {
        showEdges.setGlobalPromptActive(
            SSHHandshakePromptGate.isPrompting || hostKeyRequest != nil
        )
    }

    /// A rebuilt session takes over everything that pointed at the one it
    /// replaced: the selection, a Handoff overlay still waiting for it to
    /// render, and Agent Center's way back. Left behind, the old id's
    /// `.failed` would finish the Handoff as a failure and the return from
    /// Agent Center would land on the host list.
    private func transferSessionReferences(from oldID: UUID, to newID: UUID) {
        // Same slot, new session object: transparent for grid authority, and
        // an unresolved show or tap follows the slot to the replacement.
        showEdges.replaceSlot(oldID, with: newID)
        if selectedItem == .session(oldID) {
            selectedItem = .session(newID)
        }
        if continuationLiveSessionID == oldID {
            continuationLiveSessionID = newID
        }
        if agentCenterReturnItem == .session(oldID) {
            agentCenterReturnItem = .session(newID)
        }
        if agentReconnectSessions.contains(oldID) {
            holdAgentReconnectBinding(for: newID)
        }
        if artifactsReturnItem == .session(oldID) {
            artifactsReturnItem = .session(newID)
        }
    }

    private var agentReconnectSurfaceVisible: Bool {
        guard appearance.agentCenterEnabled else { return false }
        return isPhone
            ? compactPresentation.tab == .agents && !isCompactOverlaySelected
            : selectedItem == .agents
    }

    private var reconnectableSessionIDs: Set<UUID> {
        var ids = agentReconnectSurfaceVisible ? agentReconnectSessions : []
        if case .session(let id) = selectedItem { ids.insert(id) }
        return ids
    }

    private func refreshAgentReconnectSessions(_ current: Set<UUID>) {
        let liveIDs = Set(activeSessions.map(\.id))
        let connectedIDs = Set(activeSessions.filter { sharedState(of: $0) == .connected }.map(\.id))
        agentReconnectBindingsPending.subtract(current)
        // Binding invalidation takes the rows away just as the transport
        // needs them. Keep those exact IDs across an outage, never a route.
        agentReconnectSessions = current.union(agentReconnectSessions.subtracting(connectedIDs))
            .union(agentReconnectBindingsPending)
            .intersection(liveIDs)
    }

    private func holdAgentReconnectBinding(for id: UUID) {
        agentReconnectBindingsPending.insert(id)
        agentReconnectSessions.insert(id)
    }

    private func removeEndedSession(_ id: UUID) {
        clearSessionReconnect(id)
        activeSessions.removeAll { $0.id == id }
        if selectedItem == .session(id) {
            selectedItem = nil
            sidebarVisible = true
        }
    }

    private func clearSessionReconnect(_ id: UUID) {
        sessionReconnectTimers.removeValue(forKey: id)?.cancel()
        sessionReconnectWaits.removeValue(forKey: id)
        sessionReconnectAttempts.removeValue(forKey: id)
    }

    private func updateSessionReconnect(from event: RestoreStateEvent) {
        guard let live = activeSessions.first(where: { $0.id == event.liveSessionID }),
              (live.session.terminalSession as AnyObject) === event.source else { return }
        let id = live.id
        switch event.state {
        case .connected:
            let used = sessionReconnectAttempts[id, default: 0]
            clearSessionReconnect(id)
            sessionReconnectAttempts[id] = used
            return
        case .failed, .disconnected:
            break
        case .idle, .connecting:
            return
        }
        let observed: ConnectivityRetryWake.Snapshot?
        let delay: TimeInterval?
        switch live.session {
        case .ssh(let session):
            observed = session.reconnectFailure?.wake
            if session.reconnectFailure?.wasHealthy == true { sessionReconnectAttempts[id] = 0 }
            if let used = sessionReconnectAttempts[id], SessionRetryPolicy.permitsAttempt(used + 1) {
                delay = SessionRetryPolicy.retryDelaySeconds(attempt: used + 1)
            } else {
                delay = nil
            }
        case .mosh(let session):
            // Bootstrap already spent Mosh's transport-specific retry budget.
            observed = session.reconnectFailure
            delay = nil
        }
        guard let observed else {
            clearSessionReconnect(id)
            return
        }

        let deadline = delay.map { ContinuousClock.now.advanced(by: .seconds($0)) }
        sessionReconnectWaits[id] = SessionReconnectWait(observed: observed, deadline: deadline)
        sessionReconnectTimers.removeValue(forKey: id)?.cancel()
        if let deadline {
            sessionReconnectTimers[id] = Task { @MainActor in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard !Task.isCancelled else { return }
                sessionReconnectTimers.removeValue(forKey: id)
                runSessionReconnects()
            }
        }
        runSessionReconnects()
    }

    private func runSessionReconnects() {
        guard !sessionReconnectWaits.isEmpty, appPhase.isActive, !appLockController.isLocked,
              !foregroundRestoreEvaluating, restorePrompt == nil else { return }
        // The foreground edge seeds the cohort before a retry can own a tab.
        guard !hasInactivePreservedRestoreSnapshots || foregroundRestoreWindowOpenedAt != nil else { return }
        let inUse = reconnectableSessionIDs
        let restoring = Set(foregroundRestoreCohort.map(\.liveSessionID))
        let wake = ConnectivityRetryWake.shared.snapshot
        for id in sessionReconnectWaits.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard !restoring.contains(id), let wait = sessionReconnectWaits[id],
                  let reason = wait.reason(now: .now, current: wake,
                                           inUse: inUse.contains(id), foreground: appPhase.isActive,
                                           locked: appLockController.isLocked),
                  let index = activeSessions.firstIndex(where: { $0.id == id }),
                  !isReusableLiveSession(activeSessions[index]) else { continue }
            rebuildForNetworkRecovery(
                at: index, used: sessionReconnectAttempts[id], wait: wait, reason: reason
            )
        }
    }

    private func rebuildForNetworkRecovery(at index: Int, used: Int?, wait: SessionReconnectWait, reason: String) {
        let old = activeSessions[index]
        // Hosts may have opened the same singleton while its old tab was
        // parked. A custom command or a different pin is a separate session.
        if let alive = activeSessions.first(where: { candidate in
            guard candidate.id != old.id, candidate.hostKey == old.hostKey,
                  candidate.launchMode == old.launchMode, isReusableLiveSession(candidate) else { return false }
            switch old.launchMode {
            case .autoTmux:
                return ContinuationTmuxReusePolicy.mayReuseAutoTmuxSession(
                    requestedSessionName: old.pinnedSessionName, activeSessionName: candidate.pinnedSessionName
                )
            case .pinnedTmux:
                return old.pinnedSessionName != nil && old.pinnedSessionName == candidate.pinnedSessionName
            case .customCommand:
                return false
            }
        }) {
            clearSessionReconnect(old.id)
            activeSessions.remove(at: index)
            transferSessionReferences(from: old.id, to: alive.id)
            return
        }

        func recoveryHost(_ host: Host) -> Host {
            guard old.effectiveLaunchMode == .autoTmux, let name = old.pinnedSessionName,
                  MoshBootstrap.isShellSafeSessionName(name) else { return host }
            var host = host
            host.networkRecoveryTmuxSessionName = name
            return host
        }

        let session: Session
        switch old.session {
        case .ssh(let ssh):
            guard ssh.reconnectFailure?.wake == wait.observed else { return }
            session = .ssh(SSHSession(host: recoveryHost(ssh.host), requireBiometric: ssh.requireBiometric,
                                      isSecureEnclave: ssh.isSecureEnclave))
        case .mosh(let mosh):
            guard mosh.reconnectFailure == wait.observed else { return }
            session = .mosh(mosh.replacementAfterNetworkFailure(host: recoveryHost(mosh.host)))
        }
        let replacement = LiveSession(
            session: session, hostName: old.hostName, persistedHostID: old.persistedHostID,
            hostKey: old.hostKey, launchMode: old.launchMode, effectiveLaunchMode: old.effectiveLaunchMode,
            pinnedSessionName: old.pinnedSessionName, createdAt: old.createdAt
        )
        clearSessionReconnect(old.id)
        if let used { sessionReconnectAttempts[replacement.id] = wait.deadline == nil ? used : used + 1 }
        automaticSessionStarts.insert(replacement.id)
        activeSessions[index] = replacement
        transferSessionReferences(from: old.id, to: replacement.id)
        if reason != "backoff-elapsed" {
            DiagnosticLogStore.appendSSH("session_reconnect_network_wake reason=\(reason)")
        }
        let admission = selectedItem == .session(replacement.id) ? "terminal-presented" : "agent-center-in-use"
        DiagnosticLogStore.appendSSH("session_reconnect_resumed reason=\(admission)")
    }

    /// Automatic starts (restore, network recovery) wait for the app to be
    /// active and unlocked; a user-started session connects at once.
    private func connectAdmission(for id: UUID) -> (@MainActor () async -> Bool)? {
        guard automaticSessionStarts.contains(id) else { return nil }
        let admit: @MainActor () async -> Bool = { await awaitAutomaticSessionStart() }
        return admit
    }

    private func awaitAutomaticSessionStart() async -> Bool {
        let wake = sessionReconnectAdmissionWake
        while appLockController.isLocked || !appPhase.isActive {
            guard await wake.sleep(seconds: nil, unlessSignalledSince: wake.generation) == .signalled else {
                return false
            }
        }
        return !Task.isCancelled
    }

    @discardableResult
    private func connectSavedHost(
        _ persistedHost: PersistedHost,
        password: String = "",
        jumpPasswords: [UUID: String] = [:],
        liveSessionID: UUID = UUID(),
        createdAt: Date = Date(),
        continuationDescriptor: SessionActivityDescriptor? = nil,
        effectiveLaunchModeOverride: HostLaunchMode? = nil,
        select: Bool
    ) -> LiveSession? {
        SSHAuthenticationPolicyStore.shared.registerPersistedHost(persistedHost.id)
        let hostKey = persistedHost.connectionKey
        let mode = effectiveLaunchModeOverride
            ?? continuationDescriptor?.launchMode
            ?? persistedHost.launchMode
        let continuationTmuxName = continuationDescriptor?.tmuxSessionName?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Singleton tmux: if an auto-tmux session (default OR pinned-
        // with-the-same-name) to this host is already active, just
        // switch to it instead of connecting again. A different pinned
        // name or a custom command always spawns a fresh session.
        if mode == .autoTmux,
           let existing = activeSessions.first(where: {
               $0.hostKey == hostKey
               && $0.launchMode == .autoTmux
               && isReusableLiveSession($0)
               && ContinuationTmuxReusePolicy.mayReuseAutoTmuxSession(
                    requestedSessionName: continuationTmuxName,
                    activeSessionName: $0.pinnedSessionName
               )
           }) {
            if select {
                selectedItem = .session(existing.id)
                sidebarVisible = false
                // Reopening a saved host that already has a live session
                // is an explicit open of that session.
                showEdges.explicitOpen(existing.id)
            }
            return existing
        }
        if mode == .pinnedTmux {
            let pinned = (continuationTmuxName ?? persistedHost.tmuxSessionName)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if !pinned.isEmpty,
               let existing = activeSessions.first(where: {
                   $0.hostKey == hostKey
                   && $0.launchMode == .pinnedTmux
                   && $0.pinnedSessionName == pinned
                   && isReusableLiveSession($0)
               }) {
                if select {
                    selectedItem = .session(existing.id)
                    sidebarVisible = false
                    showEdges.explicitOpen(existing.id)
                }
                return existing
            }
        }

        let transientJumpPasswords = jumpPasswords.mapValues {
            HostTransientPasswordCredential(password: $0, revision: nil)
        }
        var hostDTO = Host(
            from: persistedHost,
            transientPassword: password,
            transientJumpPasswords: transientJumpPasswords
        )
        hostDTO.launchMode = mode
        hostDTO.autoTmux = mode != .customCommand
        if let continuationDescriptor {
            hostDTO.launchMode = continuationDescriptor.launchMode
            hostDTO.autoTmux = continuationDescriptor.launchMode != .customCommand
            switch continuationDescriptor.launchMode {
            case .autoTmux:
                if let continuationTmuxName, !continuationTmuxName.isEmpty {
                    HostRuntimeStateStore.recordSessionUsed(
                        continuationTmuxName,
                        for: hostDTO
                    )
                }
                hostDTO.tmuxSessionName = nil
            case .pinnedTmux:
                hostDTO.tmuxSessionName = continuationTmuxName
            case .customCommand:
                hostDTO.tmuxSessionName = nil
            }
            hostDTO.continuationHostKeyFingerprints = ContinuationTrustHintMapper.hints(
                from: continuationDescriptor,
                for: hostDTO
            )
            hostDTO.continuationPeerLabel = String(localized: "Your other device")
        }
        // Nearby bootstrap fingerprints are absent by default. When the sender
        // opts into trusted host keys, exact non-conflicting records are
        // imported and the same fingerprints remain available as comparison
        // hints if a local conflict was preserved. Feed any such hint through
        // the Handoff verification UI; an activity descriptor wins if both
        // exist because it describes the exact session just selected.
        let bootstrapTrustHints = BootstrapTrustHintStore()
        for routeHost in hostDTO.jumpChain + [hostDTO]
        where hostDTO.continuationHostKeyFingerprints[routeHost.id] == nil {
            guard let hint = bootstrapTrustHints.hint(for: routeHost.id) else {
                continue
            }
            hostDTO.continuationHostKeyFingerprints[routeHost.id] = hint.fingerprint
            if hostDTO.continuationPeerLabel == nil {
                hostDTO.continuationPeerLabel = hint.peerDeviceName
            }
        }
        let session: Session
        let storedKey = configuredStoredKey(for: persistedHost)
        let requireBiometric = requiresBiometricForKeyUse(
            on: persistedHost,
            storedKey: storedKey
        )
        let isSecureEnclave = storedKey?.isSecureEnclave ?? false
        switch hostDTO.transport {
        case .ssh:
            session = .ssh(SSHSession(
                host: hostDTO,
                requireBiometric: requireBiometric,
                isSecureEnclave: isSecureEnclave
            ))
        case .mosh:
            session = .mosh(MoshSession(
                host: hostDTO,
                requireBiometric: requireBiometric,
                isSecureEnclave: isSecureEnclave
            ))
        }
        let liveTmuxSessionName: String?
        switch mode {
        case .autoTmux:
            liveTmuxSessionName = continuationTmuxName
                ?? HostRuntimeStateStore.sessionName(for: hostDTO)
        case .pinnedTmux:
            liveTmuxSessionName = continuationTmuxName
                ?? persistedHost.tmuxSessionName
        case .customCommand:
            liveTmuxSessionName = nil
        }
        let live = LiveSession(
            id: liveSessionID,
            session: session,
            hostName: persistedHost.name.isEmpty
                ? persistedHost.address
                : persistedHost.name,
            persistedHostID: persistedHost.id,
            hostKey: hostKey,
            launchMode: mode,
            effectiveLaunchMode: mode,
            pinnedSessionName: liveTmuxSessionName?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: createdAt
        )
        activeSessions.append(live)
        if select {
            selectedItem = .session(live.id)
            sidebarVisible = false
        }
        persistRestoreSnapshots()
        return live
    }

    private func updateEffectiveLaunchMode(
        for liveSessionID: UUID,
        to mode: HostLaunchMode
    ) {
        guard let index = activeSessions.firstIndex(where: { $0.id == liveSessionID }),
              activeSessions[index].effectiveLaunchMode != mode
        else { return }
        activeSessions[index].effectiveLaunchMode = mode
        persistRestoreSnapshots()
        refreshContinuityBroadcast(reason: "effective-launch-mode")
    }

    private func isReusableLiveSession(_ live: LiveSession) -> Bool {
        switch sharedState(of: live) {
        case .idle, .connecting, .connected:
            return true
        case .disconnected, .failed:
            return false
        }
    }

    private func requiresBiometricForKeyUse(
        on host: PersistedHost,
        storedKey: StoredKey? = nil
    ) -> Bool {
        guard case .key(let keyID) = host.identity?.credentialMode else {
            return false
        }
        let key = storedKey ?? fetchStoredKey(keyID)
        return requiresOwnerPresenceForKeyUse(
            key: key,
            globalPreference: appearance.requireBiometricForKeyUse
        )
    }

    private func configuredStoredKey(for host: PersistedHost) -> StoredKey? {
        guard case .key(let keyID) = host.identity?.credentialMode else {
            return nil
        }
        return fetchStoredKey(keyID)
    }

    private func fetchStoredKey(_ id: UUID) -> StoredKey? {
        let descriptor = FetchDescriptor<StoredKey>(
            predicate: #Predicate { $0.id == id }
        )
        return try? modelContext.fetch(descriptor).first
    }

    private func dismiss(_ live: LiveSession) {
        // An explicit close is the user taking ownership of this session; the
        // restore window must not reopen it.
        retireForegroundRestoreCohortEntry(live.id, reason: "dismissed")
        let wasSelected = selectedItem == .session(live.id)
        live.session.terminalSession.sessionCommands.disconnect()
        activeSessions.removeAll { $0.id == live.id }
        if wasSelected {
            selectedItem = nil
            sidebarVisible = true
        }
    }

    /// Single switch-to-session entry point shared by the sidebar tap,
    /// the command palette commit, and the MRU cycle commit. Guards
    /// against ids that have since disconnected so an in-flight chord
    /// can't strand the user on the landing page.
    private func selectSession(_ id: UUID) {
        guard activeSessions.contains(where: { $0.id == id }) else { return }
        selectedItem = .session(id)
        sidebarVisible = false
        sessionRegistry.markTouched(id)
    }

    private var commandPaletteTmuxContext: (sessionID: UUID, snapshot: CommandPaletteTmuxSnapshot?)? {
        guard case .session(let id) = selectedItem,
              activeSessions.contains(where: { $0.id == id }) else { return nil }
        // Retain the target through initial hydration so its first published
        // window snapshot can refresh a palette that is already open.
        return (id, sessionRegistry.tmuxPaletteSnapshots[id])
    }

    /// Opens the ⌘K quick-switch palette with a fresh snapshot of the
    /// active session set + last-touched timestamps. Gated by the app
    /// lock so the chord is a no-op while the lock overlay is up.
    private func openPalette() {
        let context = commandPaletteTmuxContext
        let sync = context?.snapshot
        let activeTitle = sync?.windows.first(where: { $0.id == sync?.activeWindowID })?.title
        commandPalette.open(
            sessions: activeSessions,
            paneTitles: context.flatMap { context in activeTitle.map { [context.sessionID: $0] } } ?? [:],
            lastTouched: sessionRegistry.lastTouched,
            tmuxWindows: sync?.windows ?? [],
            currentSessionID: context?.sessionID,
            activeWindowID: sync?.activeWindowID,
            activePaneID: sync?.activePaneID,
            allowsTmuxMutation: sync?.allowsMutation ?? false,
            canReorderTmuxWindows: sync?.canReorder ?? false,
            canTidyTmuxWindows: sync?.canTidy ?? false,
            isTmuxWindowMutationPending: sync?.isPending ?? false,
            tmuxWindowOrderError: sync?.error
        )
    }

    private func refreshCommandPaletteSnapshot() {
        guard commandPalette.isOpen else { return }
        let context = commandPaletteTmuxContext
        // A terminal shortcut can hand the open palette to a session other
        // than the selected one; that session's chrome keeps its rows current.
        if let owner = commandPalette.currentSessionID, owner != context?.sessionID,
           activeSessions.contains(where: { $0.id == owner }) {
            commandPalette.refreshSnapshot(
                sessions: activeSessions,
                paneTitles: commandPalette.paneTitles,
                lastTouched: sessionRegistry.lastTouched
            )
            return
        }
        let sync = context?.snapshot
        let activeTitle = sync?.windows.first(where: { $0.id == sync?.activeWindowID })?.title
        commandPalette.refreshSnapshot(
            sessions: activeSessions,
            paneTitles: context.flatMap { context in activeTitle.map { [context.sessionID: $0] } } ?? [:],
            lastTouched: sessionRegistry.lastTouched,
            tmuxWindows: sync?.windows ?? [],
            currentSessionID: context?.sessionID,
            activeWindowID: sync?.activeWindowID,
            activePaneID: sync?.activePaneID,
            allowsTmuxMutation: sync?.allowsMutation ?? false,
            canReorderTmuxWindows: sync?.canReorder ?? false,
            canTidyTmuxWindows: sync?.canTidy ?? false,
            isTmuxWindowMutationPending: sync?.isPending ?? false,
            tmuxWindowOrderError: sync?.error
        )
    }

    private func handleCommandPaletteCommit(_ result: CommandPaletteCommit) {
        switch result {
        case .artifact(let tabID):
            guard let tab = artifactsStore.tab(tabID) else { return }
            artifactsStore.select(tabID)
            showArtifact(tabID: tabID, hostID: UUID(uuidString: tab.hostID))
        case .home:
            selectedItem = nil
            sidebarVisible = true
            if isPhone { compactPresentation.tab = .hosts }
        case .pane(let sessionID, let windowID, let paneID):
            selectSession(sessionID)
            sessionRegistry.requestTmuxFocus(
                sessionID: sessionID,
                windowID: windowID,
                paneID: paneID
            )
        case .session(let id): selectSession(id)
        case .window(let sessionID, let windowID):
            selectSession(sessionID)
            sessionRegistry.requestTmuxFocus(
                sessionID: sessionID,
                windowID: windowID
            )
        }
    }

    private func toggleAgentCenter() {
        guard appearance.agentCenterEnabled || selectedItem == .agents else { return }
        if selectedItem == .agents {
            returnFromNavigationToggle(to: agentCenterReturnItem, tab: agentCenterReturnTab)
        } else {
            agentCenterReturnItem = selectedItem
            agentCenterReturnTab = compactPresentation.tab
            if case .session(let sessionID) = selectedItem,
               let thread = agentCenterV2.focusedPaneThread(sessionID: sessionID),
               agentCenterV2.openPaneThread(sessionID: sessionID, paneID: thread.binding.paneID.flatMap(Int.init)) {
                return
            }
            selectedItem = .agents
            // Arrive collapsed so the thread list and conversation get the
            // whole width. Every route here is a deliberate "show me Agent
            // Center" — the ⌘⇧A chord (or its remap) from a browse page or a
            // terminal, the ⌘ chip, the in-session agent buttons — while the
            // sidebar's own agents row selects `.agents` directly and keeps
            // the sidebar it was tapped in. The reveal control still brings
            // navigation back, and toggling out restores it as before.
            if !isPhone { sidebarVisible = false }
        }
    }

    private func toggleArtifacts() {
        if selectedItem == .artifacts {
            returnFromNavigationToggle(to: artifactsReturnItem, tab: artifactsReturnTab)
        } else {
            showArtifacts()
        }
    }

    private var artifactsHostDirectory: [ArtifactsHostDirectoryEntry] {
        artifactHosts.map {
            ArtifactsHostDirectoryEntry(id: $0.id, label: $0.name.isEmpty ? $0.address : $0.name,
                                        rules: RuleCodec.decode($0.portForwardRulesData))
        }
    }

    private var artifactOpenAction: OpenArtifactAction {
        artifactOpener.update { [artifactsStore, directory = artifactsHostDirectory, present = artifactPresenter] request in
            artifactsStore.syncHosts(directory)
            guard let tabID = artifactsStore.open(request) else { return }
            present(tabID, request.hostID)
        }
    }

    /// Beside the session, in its context, when the tab is on the session's
    /// host and the shell lays the context out; otherwise the artifacts
    /// section.
    private func showArtifact(tabID: String, hostID: UUID?) {
        artifactPresenter(tabID, hostID)
    }

    // Capture the routing inputs and bindings, not ContentView (which owns
    // artifactOpener), so its stored handler cannot retain its own box.
    private var artifactPresenter: @MainActor (String, UUID?) -> Void {
        let live = activeSessions.first { $0.id == selectedRailSessionID }
        return { [docksContext = isRailMode || isLaptopShell, live, duoArrangement,
                  selections = $duoContextSelections, states = $duoWorkspaceStates,
                  showBrowser = artifactBrowserPresenter] tabID, hostID in
            let destination = hostID.map {
                DuoContextPolicy.openDestination(
                    docksContext: docksContext, selectedSessionID: live?.id,
                    selectedHostID: live?.session.terminalSession.host.id,
                    requestHostID: $0, arrangement: duoArrangement
                )
            } ?? .artifacts
            switch destination {
            case .artifacts:
                showBrowser()
            case let .context(sessionID):
                selections.wrappedValue[sessionID] = .tab(tabID)
                states.wrappedValue[sessionID] = DuoContextPolicy.revealingContext(
                    states.wrappedValue[sessionID] ?? DuoWorkspaceState()
                )
            }
        }
    }

    private func showArtifacts() {
        artifactBrowserPresenter()
    }

    private var artifactBrowserPresenter: @MainActor () -> Void {
        { [selectedItem = $selectedItem, returnItem = $artifactsReturnItem,
           returnTab = $artifactsReturnTab, compactPresentation = $compactPresentation, isPhone, sidebarVisible = $sidebarVisible] in
            if selectedItem.wrappedValue != .artifacts {
                returnItem.wrappedValue = selectedItem.wrappedValue
                returnTab.wrappedValue = compactPresentation.wrappedValue.tab
            }
            selectedItem.wrappedValue = .artifacts
            if isPhone { compactPresentation.wrappedValue.tab = .artifacts }
            else { sidebarVisible.wrappedValue = false }
        }
    }

    private func returnFromNavigationToggle(to item: SidebarItem?, tab: CompactRootTab) {
        var target = item
        switch item {
        case .session(let id) where !activeSessions.contains(where: { $0.id == id }):
            target = nil
        case .host(let id) where fetchHost(id) == nil:
            target = nil
        case .agents where !appearance.agentCenterEnabled:
            target = nil
        default:
            break
        }

        selectedItem = target
        if isPhone {
            if target == nil {
                // Hosts and Sessions both use nil selection in the compact shell.
                compactPresentation.tab = item == nil && tab == .sessions ? .sessions : .hosts
            } else {
                reconcileCompactPresentation(with: target)
            }
        }
        if case .session = target {
            sidebarVisible = false
        } else {
            sidebarVisible = true
        }
        updateAgentSurfaceDemand()
    }

    /// Shows Agent Center on the thread the coordinator already selected.
    /// Idempotent, unlike `toggleAgentCenter`. Like every deliberate "show me
    /// Agent Center" route (⌘⇧A from a pane with a thread, the attention chip,
    /// a notification), it arrives with the regular sidebar collapsed so the
    /// list and conversation get the whole width; the reveal control brings
    /// navigation back.
    private func revealAgentCenterOnSelectedThread() {
        selectedItem = .agents
        if isPhone {
            compactPresentation.tab = .agents
        } else {
            sidebarVisible = false
        }
        updateAgentSurfaceDemand()
    }

    private func updateAgentSurfaceDemand() {
        let compactAgentListVisible = isPhone
            && compactPresentation.tab == .agents
            && !isCompactOverlaySelected
        let readerVisible = readerAgentModel.readerLayoutOwner != nil && (compactAgentListVisible || (!isPhone && selectedItem == .agents))
        let demanded = appearance.agentCenterEnabled && (readerVisible || commandPalette.isOpen)
        let detail = readerVisible && readerAgentModel.threadDetailVisible ? readerAgentModel.selectedThreadForDetail?.summary.id : nil
        agentCenterV2.setSurfaceDemand(demanded, restoring: detail)
        if demanded {
            let names = Dictionary(fetchHosts().map { ($0.id, $0.name.isEmpty ? $0.address : $0.name) }, uniquingKeysWith: { _, latest in latest })
            Task { await agentCenterV2.updateHostDisplayLabels(names) }
        }
    }

    private func updateAgentV2Experiment(enabled: Bool) {
        Task {
            await agentCenterV2.setExperimentEnabled(enabled)
            await agentCenterV2.consumeColdStartNotifications()
            await agentCenterV2.configureNotificationDelivery(
                enabled: enabled && appearance.agentCenterNotificationsEnabled,
                applicationActive: appPhase.isActive
            )
        }
    }

    private func updateAgentV2NotificationDelivery(enabled: Bool) {
        Task {
            await agentCenterV2.configureNotificationDelivery(
                enabled: enabled && appearance.agentCenterEnabled,
                applicationActive: appPhase.isActive
            )
        }
    }

    private func updateAgentV2ApplicationActive(_ isActive: Bool) {
        Task {
            await agentCenterV2.configureNotificationDelivery(
                enabled: appearance.agentCenterNotificationsEnabled && appearance.agentCenterEnabled,
                applicationActive: isActive
            )
            await agentCenterV2.setApplicationActive(isActive)
        }
    }

    private func handleAgentV2Notification(_ notification: Notification) {
        guard appearance.agentCenterEnabled,
              let info = notification.object as? [AnyHashable: Any]
        else { return }
        // Keep an opaque cold-start tap in the coordinator until rediscovery
        // proves its current exact binding. Navigation happens only through
        // `onNotificationThreadSelected`, never from notification payload.
        agentCenterV2.receiveNotification(userInfo: info)
    }

    private func updateAgentAttentionBackgroundKeepAlive(reason: String) {
        AgentAttentionBackgroundKeepAlive.shared.update(
            enabled: appearance.agentCenterEnabled
                && appearance.agentCenterNotificationsEnabled,
            workingCount: agentCenterV2.attentionBadgeCounts.working,
            appPhase: appPhase,
            reason: reason
        )
    }

    /// Opens the Settings page from the ⌘, chord (global button when no
    /// session holds first responder; `TesseraTerminalContainer`'s
    /// UIKeyCommand when one does). Leaves any live session alive in the
    /// background — Settings is a browse page, so reveal the sidebar
    /// layout the same way a sidebar tap on Settings would.
    private func openSettings() {
        if selectedItem != .settings { settingsReturnItem = selectedItem }
        selectedItem = .settings
        if isPhone {
            compactPresentation.tab = .settings
        } else if settingsSection == nil {
            settingsSection = .appearance
        }
        sidebarVisible = true
    }

    private func closeSettings() {
        // A session can end or a host can be removed while Settings is open.
        switch settingsReturnItem {
        case .session(let id) where !activeSessions.contains(where: { $0.id == id }):
            selectedItem = nil
        case .host(let id) where fetchHost(id) == nil:
            selectedItem = nil
        case .agents where !appearance.agentCenterEnabled:
            selectedItem = nil
        case .settings, .keys, .knownHosts, .tunnels:
            selectedItem = nil
        default:
            selectedItem = settingsReturnItem
        }
        sidebarVisible = true
    }

    private func logRestoreDiag(_ message: String) {
        DiagnosticLogStore.appendRestore(message)
        #if DEBUG
        // A UI test runs out of process and cannot read the app container, so
        // the restore report is mirrored to the system log while the harness is
        // on and the runner script asserts against `log show`.
        SessionRestoreDebugHarness.mirror(message)
        #endif
    }

    private func activeSessionSummary(limit: Int = 8) -> String {
        guard !activeSessions.isEmpty else { return "[]" }

        let parts = activeSessions.prefix(limit).map { live in
            "live=\(shortID(live.id)),host=\(shortID(live.persistedHostID)),transport=\(transportDescription(live)),state=\(stateDescription(sharedState(of: live))),mode=\(live.effectiveLaunchMode.rawValue)"
        }
        let suffix = activeSessions.count > limit ? ",..." : ""
        return "[" + parts.joined(separator: ";") + suffix + "]"
    }

    private func transportDescription(_ live: LiveSession) -> String {
        switch live.session {
        case .ssh:
            return "ssh"
        case .mosh:
            return "mosh"
        }
    }

    /// Lifecycle policy is read only from the retained shared coordinator.
    /// Concrete transport state observation is confined to the Apple backend
    /// adapter in `AppleSessionCommandFacade`.
    private func sharedState(of live: LiveSession) -> SharedSessionState {
        live.session.terminalSession.sessionCommands.state
    }

    private func stateDescription(_ state: SharedSessionState) -> String {
        switch state {
        case .idle:
            return "idle"
        case .connecting:
            return "connecting"
        case .connected:
            return "connected"
        case .disconnected:
            return "disconnected"
        case .failed:
            return "failed"
        }
    }

    private func stateDescription(_ state: SessionState) -> String {
        switch state {
        case .idle:
            return "idle"
        case .connecting:
            return "connecting"
        case .connected:
            return "connected"
        case .disconnected:
            return "disconnected"
        case .failed:
            return "failed"
        }
    }

    private func sidebarItemDescription(_ item: SidebarItem?) -> String {
        guard let item else { return "nil" }

        switch item {
        case .session(let id):
            return "session:\(shortID(id))"
        case .host(let id):
            return "host:\(shortID(id))"
        case .keys:
            return "keys"
        case .agents:
            return "agents"
        case .artifacts:
            return "artifacts"
        case .knownHosts:
            return "knownHosts"
        case .tunnels:
            return "tunnels"
        case .settings:
            return "settings"
        }
    }

    private func credentialModeDescription(_ host: PersistedHost) -> String {
        guard let identity = host.identity else { return "nil" }

        switch identity.credentialMode {
        case .none:
            return "none"
        case .password:
            return "password"
        case .key:
            return "key"
        case .legacyDevKey:
            return "legacyDevKey"
        }
    }

    private func shortID(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return shortID(id)
    }

    private func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }
}

@MainActor
private struct SessionDuoContextPane: View {
    @Environment(\.designTokens) private var T
    @Environment(FileBridgeRegistry.self) private var fileBridges
    let live: LiveSession
    @Binding var selection: DuoContextSelection
    /// The session's Files panel; open, it takes the files slot.
    let filesPanel: FilesPanelController?
    let openFiles: (() -> Void)?
    let filesConnectUnprompted: Bool
    let openFilesInPlace: (() -> Bool)?
    @State private var directory: String?

    init(live: LiveSession, selection: Binding<DuoContextSelection>,
         filesPanel: FilesPanelController?, openFiles: (() -> Void)?,
         filesConnectUnprompted: Bool, openFilesInPlace: (() -> Bool)?) {
        self.live = live
        self._selection = selection
        self.filesPanel = filesPanel
        self.openFiles = openFiles
        self.filesConnectUnprompted = filesConnectUnprompted
        self.openFilesInPlace = openFilesInPlace
        self._directory = State(initialValue: live.session.terminalSession.sessionCommands.workingDirectory)
    }

    /// The bridge the panel opens on, not any of the host's: only this one
    /// lets the panel open without a dial.
    private var panelBridgeConnected: Bool {
        fileBridges.bridges[FileBridgeKey(host: live.session.terminalSession.host)]?.state == .connected
    }

    var body: some View {
        let hostID = live.session.terminalSession.host.id
        DuoContextPane(
            hostID: hostID,
            extras: [DuoContextExtra(id: "files", title: "Files", systemImage: "folder", content: {
                let slot = DuoContextPolicy.filesSlot(panelOpen: filesPanel?.isOpen == true,
                                                      panelBridgeConnected: panelBridgeConnected,
                                                      connectsUnprompted: filesConnectUnprompted)
                let listing = AnyView(DuoFilesContext(hostID: hostID, directory: directory, onOpenFiles: openFiles))
                if let filesPanel, slot == .panel {
                    // A dead bridge heals by itself only when that asks for
                    // nothing; otherwise the panel offers its retry.
                    return AnyView(FilesPanelView(controller: filesPanel, T: T, sessionIsActive: filesConnectUnprompted,
                                                  docked: true)
                        // Open only while on screen: another context, a hidden
                        // pane or the other session's context closes it.
                        .onDisappear { filesPanel.close() })
                } else if slot == .opensPanel, let openFilesInPlace {
                    return AnyView(DuoFilesInPlaceOpener(open: openFilesInPlace, listing: listing))
                } else {
                    return listing
                }
            })],
            fallbackExtraID: "files", selection: $selection
        )
        .onReceive(live.session.terminalSession.sessionCommands.workingDirectoryPublisher) { if directory != $0 { directory = $0 } }
    }
}

/// Opens the session's Files panel in the files slot once the pane is on
/// screen, so a locked or covered pane connects nothing. A refused open
/// leaves the listing rather than an empty slot.
private struct DuoFilesInPlaceOpener: View {
    @Environment(\.artifactSurfaceVisible) private var visible
    let open: () -> Bool
    let listing: AnyView
    @State private var refused = false

    var body: some View {
        if refused {
            listing
        } else {
            Color.clear
                .onAppear(perform: attempt)
                .onChange(of: visible) { _, _ in attempt() }
        }
    }

    private func attempt() {
        if visible, !open() { refused = true }
    }
}

/// The toolbar lives below the workspace's sibling layer, so relay only the
/// arrangement instead of copying the workspace's geometry or action closures.
private struct RailWorkspaceArrangementReader: View {
    @Environment(\.duoWorkspace) private var workspace
    let onChange: (DuoPaneArrangement?) -> Void

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: workspace?.arrangement, initial: true) { _, arrangement in
                onChange(arrangement)
            }
    }
}

enum CompactRootTab: Hashable {
    case hosts
    case sessions
    case agents
    case artifacts
    case settings
}

struct CompactNavigationPresentation: Equatable {
    var tab: CompactRootTab = .hosts

    mutating func reconcile(with selection: SidebarItem?, agentCenterEnabled: Bool = true) {
        switch selection {
        case nil, .host:
            tab = .hosts
        case .session:
            tab = .sessions
        case .agents:
            tab = agentCenterEnabled ? .agents : .sessions
        case .artifacts, .tunnels:
            tab = .artifacts
        case .settings, .keys, .knownHosts:
            tab = .settings
        }
    }
}

private struct CompactSessionsPage: View {
    let activeSessions: [LiveSession]
    let onSelectSession: (UUID) -> Void
    let onDisconnectSession: (LiveSession) -> Void

    @Environment(\.designTokens) private var T
    @State private var fold: DuoFold?

    /// Laptop pose: the list ends above the fold, so no row waits on the
    /// hinge.
    private var heightAboveTheFold: CGFloat? {
        guard let fold, !fold.splitsSideBySide else { return nil }
        return max(0, fold.frame.minY)
    }

    var body: some View {
        VStack(spacing: 0) {
            DuoTitleSwitcher(identifier: "sessions-title-switcher") {
                Text("Sessions")
                    .font(Typography.pageTitle)
                    .foregroundStyle(T.fg)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 14)

            sessionList
        }
        .frame(maxWidth: .infinity, maxHeight: heightAboveTheFold ?? .infinity, alignment: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(T.bg.ignoresSafeArea())
        .onDuoFoldChange { next in
            if fold != next { fold = next }
        }
    }

    private var sessionList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                Text("Active · \(activeSessions.count)")
                    .font(Typography.ui(size: 11).monospacedDigit())
                    .tracking(0.4)
                    .foregroundStyle(T.fgMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 18)
                    .padding(.bottom, 8)

                if activeSessions.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "rectangle.stack")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(T.fgDim)

                        Text("No active sessions")
                            .font(Typography.ui(size: 13))
                            .foregroundStyle(T.fgMuted)

                        Text("Connect from Hosts; leaving a terminal keeps it running here")
                            .font(Typography.ui(size: 11))
                            .foregroundStyle(T.fgDim)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    ForEach(activeSessions) { live in
                        CompactSessionRow(
                            live: live,
                            allSessions: activeSessions,
                            action: { onSelectSession(live.id) },
                            onDisconnect: { onDisconnectSession(live) }
                        )
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 28)
        }
    }
}

private struct CompactSessionRow: View {
    let live: LiveSession
    let allSessions: [LiveSession]
    let action: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        switch live.session {
        case .ssh(let session):
            CompactSessionRowBody(
                session: session,
                live: live,
                allSessions: allSessions,
                transport: "ssh",
                action: action,
                onDisconnect: onDisconnect
            )
        case .mosh(let session):
            CompactSessionRowBody(
                session: session,
                live: live,
                allSessions: allSessions,
                transport: "mosh",
                action: action,
                onDisconnect: onDisconnect
            )
        }
    }
}

private struct CompactSessionRowBody<S: ObservableObject & TerminalSession>: View {
    @ObservedObject var session: S
    let live: LiveSession
    let allSessions: [LiveSession]
    let transport: String
    let action: () -> Void
    let onDisconnect: () -> Void

    @State private var confirmingDisconnect = false
    @State private var sharedState: SharedSessionState = .idle
    @Environment(\.designTokens) private var T
    @Environment(SessionRegistry.self) private var registry
    @Environment(ProgramStatusCenter.self) private var programStatusCenter
    @Environment(AgentCenterV2Coordinator.self) private var agentCenterV2

    var body: some View {
        let rawState = legacySessionState(from: sharedState)
        let state: SessionState = (rawState == .connected && !registry.isRenderReady(live.id))
            ? .connecting
            : rawState
        let attentionCounts = programStatusCenter.sessionCounts(sessionID: live.id, agentCenter: agentCenterV2)

        // spacing 0: the disconnect button's 44 pt hit frame supplies the gap.
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 11) {
                    StatusDot(
                        color: statusColor(state),
                        pulse: state == .connecting || state == .connected,
                        size: 7
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(live.displayLabel(in: allSessions))
                            .font(Typography.ui(size: 13, weight: .medium))
                            .foregroundStyle(T.fg)
                            .lineLimit(1)

                        // "ssh+tmux · connected · 1 needs approval · 1 finished"
                        HStack(spacing: 4) {
                            Text(verbatim: "\(transportLabel) · \(stateLabel(state))")
                                .foregroundStyle(T.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if attentionCounts.total > 0 {
                                Text(verbatim: "·").foregroundStyle(T.fgDim)
                                ProgramStatusWords.countText(attentionCounts, specificKinds: true, T: T)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                            }
                        }
                        .font(Typography.ui(size: 11).monospacedDigit())
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T.fgDim)
                }
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                confirmingDisconnect = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(T.red)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(T.red.opacity(0.14)))
                    .overlay(Circle().stroke(T.red.opacity(0.35), lineWidth: 0.5))
                    // trailing 4: where the old 38 pt frame centered the circle.
                    .padding(.trailing, 4)
                    // 30 pt visual circle inside a 44 pt-wide, row-height hit
                    // frame. Must not shrink below 44 pt: iPadOS 26 expands
                    // sub-44 pt targets itself and mis-assigns taps between
                    // adjacent controls (the row's open button would fire).
                    .frame(width: 44, height: 54, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Disconnect \(live.displayLabel(in: allSessions))")
        }
        .onReceive(session.sessionCommands.statePublisher) { if sharedState != $0 { sharedState = $0 } }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T.border)
                .frame(height: 1)
        }
        .confirmationDialog(
            "Disconnect \(live.displayLabel(in: allSessions))?",
            isPresented: $confirmingDisconnect,
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive, action: onDisconnect)
            Button("Cancel", role: .cancel) {}
        }
    }

    private var transportLabel: String {
        live.autoTmux ? "\(transport)+tmux" : transport
    }

    private func stateLabel(_ state: SessionState) -> String {
        switch state {
        case .idle: return String(localized: "Idle")
        case .connecting: return String(localized: "Connecting…")
        case .connected: return String(localized: "Connected")
        case .disconnected: return String(localized: "Disconnected")
        case .failed: return String(localized: "Failed")
        }
    }

    private func statusColor(_ state: SessionState) -> Color {
        switch state {
        case .idle: return T.fgDim
        case .connecting: return T.amber
        case .connected: return T.green
        case .disconnected, .failed: return T.red
        }
    }
}

private func requiresOwnerPresenceForKeyUse(
    key: StoredKey?,
    globalPreference: Bool,
    metadata: KeySecurityMetadataStore = KeySecurityMetadataStore()
) -> Bool {
    KeyOwnerPresencePolicy.isRequired(
        globalPreference: globalPreference,
        key: key,
        metadata: metadata
    )
}

#Preview {
    ContentView()
        // Build through the shared factory so even the preview container goes
        // through the migration plan — every container in the repo now has a
        // single source of truth for schema + plan.
        .modelContainer(try! TesseraModelContainer.make(inMemory: true))
}

/// Posted by the share extension once a queued upload's metadata lands. Same
/// name as its `ShareInbox.queuedNotification`.
private let shareInboxQueuedNotification = "com.bambouville.TesseraApp.share-inbox.queued"

/// Tessera can stay active beside the app that shares to it (Split View,
/// Slide Over, Stage Manager), so no foreground edge sweeps the inbox when the
/// extension queues an upload. Darwin notifications carry no payload: the
/// sweep reads the inbox itself.
private final class ShareInboxQueuedSignal {
    let queued = PassthroughSubject<Void, Never>()

    init() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            shareInboxQueuedNotificationCallback,
            shareInboxQueuedNotification as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            nil,
            nil
        )
    }

    fileprivate func receive() {
        DispatchQueue.main.async { [weak self] in
            self?.queued.send()
        }
    }
}

private let shareInboxQueuedNotificationCallback: CFNotificationCallback = {
    _, observer, _, _, _ in
    guard let observer else { return }
    Unmanaged<ShareInboxQueuedSignal>.fromOpaque(observer).takeUnretainedValue().receive()
}

#if DEBUG
private let compactNavigationCompactNotification =
    "com.bambouville.TesseraApp.tests.compact-navigation.compact"
private let compactNavigationRegularNotification =
    "com.bambouville.TesseraApp.tests.compact-navigation.regular"

private final class CompactNavigationHarnessWidthController: ObservableObject {
    @Published var usesCompactWidth: Bool

    init(startsCompact: Bool) {
        usesCompactWidth = startsCompact
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            compactNavigationWidthNotificationCallback,
            compactNavigationCompactNotification as CFString,
            nil,
            .deliverImmediately
        )
        CFNotificationCenterAddObserver(
            center,
            observer,
            compactNavigationWidthNotificationCallback,
            compactNavigationRegularNotification as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            nil,
            nil
        )
    }

    fileprivate func receive(_ notificationName: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if notificationName == compactNavigationCompactNotification {
                usesCompactWidth = true
            } else if notificationName == compactNavigationRegularNotification {
                usesCompactWidth = false
            }
        }
    }
}

private let compactNavigationWidthNotificationCallback: CFNotificationCallback = {
    _, observer, name, _, _ in
    guard let observer, let name else { return }
    let controller = Unmanaged<CompactNavigationHarnessWidthController>
        .fromOpaque(observer)
        .takeUnretainedValue()
    controller.receive(name.rawValue as String)
}

/// Host-free wrapper that changes the size-class environment around one
/// retained production ContentView instance. XCUITest still selects routes
/// through the real sidebar and compact controls; a Darwin test signal stands
/// in for an iPad window resize that XCTest cannot drive deterministically.
struct CompactNavigationTransitionHarnessView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AppearancePreferences.self) private var appearance
    @StateObject private var widthController: CompactNavigationHarnessWidthController
    @StateObject private var fixtureSSHSession: SSHSession
    private let fixtureSession: LiveSession
    private let initialRoute: String
    private let usesSystemSizeClass: Bool

    init() {
        let initialSize = ProcessInfo.processInfo.environment[
            "TESSERA_COMPACT_NAVIGATION_INITIAL_SIZE"
        ]
        usesSystemSizeClass = initialSize == "system"
        _widthController = StateObject(
            wrappedValue: CompactNavigationHarnessWidthController(
                startsCompact: initialSize == "compact"
            )
        )
        initialRoute = ProcessInfo.processInfo.environment[
            "TESSERA_COMPACT_NAVIGATION_INITIAL_ROUTE"
        ] ?? "hosts"

        let host = Host(
            name: "navigation fixture session",
            address: "192.0.2.20",
            port: 22,
            user: "fixture"
        )
        let sshSession = SSHSession(host: host)
        _fixtureSSHSession = StateObject(wrappedValue: sshSession)
        fixtureSession = LiveSession(
            session: .ssh(sshSession),
            hostName: host.name,
            hostKey: "ssh:fixture@192.0.2.20:22",
            launchMode: .customCommand
        )
    }

    private var initialSelection: SidebarItem? {
        switch initialRoute {
        case "session": return .session(fixtureSession.id)
        case "keys": return .keys
        case "known-hosts": return .knownHosts
        case "tunnels": return .tunnels
        case "agents": return .agents
        case "artifacts": return .artifacts
        case "settings": return .settings
        default: return nil
        }
    }

    /// The shell reaches the screen's top edge, as in the app; the counters
    /// stay readable to accessibility only.
    private let fullBleed = ProcessInfo.processInfo.environment["TESSERA_COMPACT_NAVIGATION_FULL_BLEED"] == "1"

    private var harnessLabels: some View {
        HStack(spacing: 12) {
            Text(verbatim: usesSystemSizeClass ? "system" : (widthController.usesCompactWidth ? "compact" : "regular"))
                .accessibilityIdentifier("compact-navigation-harness-size")

            Text(String(fixtureSSHSession.compactNavigationHarnessSessionTaskStartCount))
                .accessibilityIdentifier(
                    "compact-navigation-session-task-start-count"
                )

            Text(String(fixtureSSHSession.compactNavigationHarnessConnectCallCount))
                .accessibilityIdentifier("compact-navigation-connect-call-count")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !fullBleed { harnessLabels }

            ContentView(
                debugInitialSessions: [fixtureSession],
                debugInitialSelectedItem: initialSelection
            )
                .transformEnvironment(\.horizontalSizeClass) { sizeClass in
                    sizeClass = RailShellPolicy.harnessSizeClass(
                        usesSystemSizeClass: usesSystemSizeClass,
                        usesCompactWidth: widthController.usesCompactWidth,
                        systemSizeClass: sizeClass
                    )
                }
        }
        .overlay(alignment: .bottomLeading) {
            if fullBleed { harnessLabels.opacity(0.02).allowsHitTesting(false) }
        }
        .task { seedFixtureHostIfNeeded() }
        .onAppear {
            // The harness asserts navigation state, never motion. The fixture
            // session's terminal caret is a repeating UIView animation that
            // would otherwise hold XCUITest's quiescence wait for 60 s around
            // every width toggle; the launch-overlay halo and status-dot
            // pulses are held static by TESSERA_STATIC_RINGS at launch.
            appearance.cursorBlink = false
        }
    }

    private func seedFixtureHostIfNeeded() {
        let fixtureID = UUID(uuidString: "C011CA7E-0000-4000-8000-000000000001")!
        let descriptor = FetchDescriptor<PersistedHost>(
            predicate: #Predicate { $0.id == fixtureID }
        )
        guard (try? modelContext.fetchCount(descriptor)) == 0 else { return }
        let fixture = PersistedHost(
            id: fixtureID,
            name: "navigation fixture host",
            address: "192.0.2.10"
        )
        fixture.user = "fixture"
        modelContext.insert(fixture)
        try? modelContext.save()
    }
}
#endif

/// What the compact overlay draws: the band above a global `bottom`, short of
/// the rail by `railInset`, plus the accessory bar spanning a docked keyboard
/// (in global coordinates).
struct CompactOverlayMask: View {
    var bottom: CGFloat?
    var railEdge: HorizontalEdge?
    var railInset: CGFloat
    var keyboardBar: CGRect?

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            Rectangle()
                .frame(height: bottom.map { max(0, $0 - origin.y) })
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(railEdge == .leading ? .leading : .trailing, railInset)
                // An overlay, so the bar takes no part in sizing. As a stack
                // sibling it widened the stack to the window on the outer
                // display, the stack handed that width back to the rectangle
                // above, and the session covered the whole rail while typing.
                .overlay(alignment: .topLeading) {
                    if let keyboardBar {
                        Rectangle()
                            .frame(width: keyboardBar.width, height: keyboardBar.height)
                            .offset(x: keyboardBar.minX - origin.x, y: keyboardBar.minY - origin.y)
                    }
                }
        }
    }
}

/// The compact overlay's hit area: its whole frame, or only the band above a
/// local `bottom` so the tab bar below keeps its taps.
struct CompactOverlayHitShape: Shape {
    var bottom: CGFloat?
    /// In the shape's own space.
    var keyboardBar: CGRect?

    func path(in rect: CGRect) -> Path {
        var path = Path(bottom.map {
            CGRect(x: rect.minX, y: rect.minY, width: rect.width,
                   height: max(0, min(rect.height, $0 - rect.minY)))
        } ?? rect)
        if let keyboardBar { path.addRect(keyboardBar) }
        return path
    }
}

/// Makes room for the regular sidebar. A Liquid Glass sidebar floats over
/// the page: the page's background runs on underneath and iOS 26 mirrors
/// its content edge into that strip, so the glass has content to refract
/// and its rounded corners sit on the page rather than on the shell's black.
/// Frosted and solid sidebars sit beside the page. One structure for every
/// state: toggling the sidebar must not rebuild the page (a web view, a
/// transcript's place).
struct SidebarUnderlay: ViewModifier {
    let width: CGFloat
    let glass: Bool
    /// Whether the page lays out in the leading safe area and has iOS mirror
    /// it under the glass. Off for pages built on List, Form or
    /// NavigationStack: UIKit-backed, they extend into a SwiftUI leading
    /// safe area without insetting their rows, so their content would sit
    /// under the sidebar. Those pages are padded beside it instead.
    var mirrors = true
    @State private var containerInsets = SidebarUnderlayLayout.Insets()
    @State private var keyboardUp = false

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            let mirrored = glass && mirrors
            let enabled = mirrored && width > 0
            let restoration = SidebarUnderlayLayout.restoration(enabled: enabled, container: containerInsets,
                                                               keyboardUp: keyboardUp)
            content
                .environment(\.sidebarUnderlayContainerBottom,
                             SidebarUnderlayLayout.containerBottom(enabled: enabled, container: containerInsets))
                .safeAreaPadding(.top, restoration.top)
                .safeAreaPadding(.bottom, restoration.bottom)
                .backgroundExtensionEffect(isEnabled: enabled)
                // Remove vertical safe area at the EFFECT, then restore it at
                // the content above. Only the leading safe-area strip remains
                // for iOS to mirror into. Keyboard avoidance stays native.
                .ignoresSafeArea(.container, edges: enabled ? .vertical : [])
                .safeAreaPadding(.leading, mirrored ? width : 0)
                .padding(.leading, mirrored ? 0 : width)
                .background {
                    // Outside the expansion: these are the shell's original
                    // container insets, including in a windowed scene.
                    GeometryReader { container in
                        Color.clear
                            .onChange(of: SidebarUnderlayLayout.Insets(top: container.safeAreaInsets.top,
                                                                     bottom: container.safeAreaInsets.bottom), initial: true) { _, insets in
                                if containerInsets != insets { containerInsets = insets }
                            }
                    }
                    .ignoresSafeArea(.keyboard)
                }
                .background {
                    GeometryReader { pane in
                        Color.clear
                            // Observe the decision, not each intermediate inset
                            // in a keyboard animation. No scroll preferences.
                            .onChange(of: SidebarUnderlayLayout.keyboardIsUp(containerBottom: containerInsets.bottom,
                                                                           keyboardInclusiveBottom: pane.safeAreaInsets.bottom), initial: true) { _, up in
                                if keyboardUp != up { keyboardUp = up }
                            }
                    }
                }
        } else {
            content.padding(.leading, width)
        }
    }
}

/// Geometry policy only; scrolling does not participate in these readings.
enum SidebarUnderlayLayout {
    /// Artifacts and the landing page lay out in the safe area (their web
    /// views and scroll views inset themselves), so the glass can mirror
    /// them. Agent Center's thread List, Settings' Forms and the host
    /// editor's Form cannot: see `SidebarUnderlay.mirrors`.
    static func mirrors(_ selection: SidebarItem?) -> Bool {
        switch selection {
        case .agents, .settings, .keys, .knownHosts, .tunnels, .host: false
        default: true
        }
    }

    struct Insets: Equatable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
    }

    static func keyboardIsUp(containerBottom: CGFloat, keyboardInclusiveBottom: CGFloat) -> Bool {
        keyboardInclusiveBottom > max(0, containerBottom) + 1
    }

    /// The container padding restored to the content. The bottom is dropped
    /// while the keyboard is up: keyboard avoidance already clears it.
    static func restoration(enabled: Bool, container: Insets, keyboardUp: Bool) -> Insets {
        guard enabled else { return Insets() }
        return Insets(top: max(0, container.top), bottom: keyboardUp ? 0 : max(0, container.bottom))
    }

    /// The shell's measured container bottom, for descendants that compare
    /// it with their keyboard-inclusive inset. Their own keyboard-free reader
    /// can't be trusted under the effect: with the keyboard up, iOS 27 hands
    /// the ignored container inset back to `.ignoresSafeArea(.keyboard)`, so
    /// the restored value depends on the OS. Nil when the underlay is off.
    static func containerBottom(enabled: Bool, container: Insets) -> CGFloat? {
        enabled ? max(0, container.bottom) : nil
    }
}

private struct SidebarUnderlayContainerBottomKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var sidebarUnderlayContainerBottom: CGFloat? {
        get { self[SidebarUnderlayContainerBottomKey.self] }
        set { self[SidebarUnderlayContainerBottomKey.self] = newValue }
    }
}

/// iOS 18 keeps its system tab bar; iOS 26 follows the native scroll behavior.
private struct CompactTabBarMinimization: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}

private struct AgentSidebarCollapseContext: Equatable {
    let selection: SidebarItem?
    let automaticallyCollapses: Bool
}
