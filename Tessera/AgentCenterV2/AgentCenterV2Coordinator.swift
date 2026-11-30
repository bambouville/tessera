import Foundation
import Observation
import TesseraCore
import TmuxControlCore

/// Content-free, amortized wall timings for physical-device diagnostics.
/// Async spans include carrier/scheduler waits; they are not CPU measurements.
@MainActor
final class AgentCenterV2PerformanceDiagnostics {
    static let shared = AgentCenterV2PerformanceDiagnostics()
    private var started = Date()
    private var samples: [String: (count: Int, total: Double, max: Double)] = [:]

    func record(_ operation: String, since start: Date) {
        recordSample(operation, value: max(0, Date().timeIntervalSince(start) * 1_000))
    }

    /// Keeps the existing parseable stage format: for count samples,
    /// wallMs is the sum and maxMs the largest value; count is publications.
    func recordCount(_ operation: String, value: Int) {
        recordSample(operation, value: Double(value))
    }

    private func recordSample(_ operation: String, value: Double) {
        guard DiagnosticLogStore.isVerboseEnabled else { return }
        let previous = samples[operation] ?? (0, 0, 0)
        samples[operation] = (previous.count + 1, previous.total + value, max(previous.max, value))
        guard Date().timeIntervalSince(started) >= 10 else { return }
        let detail = samples.keys.sorted().map { name in
            let value = samples[name]!
            return "\(name){count=\(value.count),wallMs=\(Int(value.total)),maxMs=\(Int(value.max))}"
        }.joined(separator: " ")
        DiagnosticLogStore.appendAgentCenter("v2-performance windowMs=\(Int(Date().timeIntervalSince(started) * 1_000)) \(detail)")
        samples.removeAll(keepingCapacity: true)
        started = Date()
    }
}

/// Content-free wall timings for one projection read (a thread open or page):
/// where it waited (`noteProjectionStage` names), what the host read cost and
/// how crowded the client was. One `v2-open-timing` line per read; opens and
/// reads of a second or more always log, the rest only when verbose.
struct AgentOpenTiming {
    let started = ContinuousClock.now
    private var stage = "queued"
    private var stageStarted = ContinuousClock.now
    private var order: [String] = []
    private var spans: [String: Duration] = [:]
    /// Other projection reads in flight when this one began, on any host.
    var concurrent = 0
    /// Consecutive failed reads before this one (the retry ladder's rung).
    var retry = 0
    var initial = false
    var pages = 0, busyRetries = 0, records = 0, frameBytes = 0
    var queued: Duration = .zero, hostWait: Duration = .zero, stream: Duration = .zero
    var hostBytesRead: UInt64 = 0
    private var hostTiming: AppleAgentIngestionConnection.HostTiming?

    mutating func enter(_ next: String) {
        let now = ContinuousClock.now
        if spans[stage] == nil { order.append(stage) }
        spans[stage, default: .zero] += now - stageStarted
        stage = next; stageStarted = now
    }

    mutating func note(_ read: AppleAgentIngestionConnection.ReadTiming, records: Int, bytesRead: UInt64?) {
        if hostTiming == nil { hostTiming = read.host } else { hostTiming?.add(read.host) }
        pages += 1; busyRetries += read.busyRetries; frameBytes += read.frameBytes
        queued += read.queued; hostWait += read.hostWait; stream += read.stream
        // Host-reported; wrapping keeps a malformed value from trapping.
        self.records += records; hostBytesRead &+= bytesRead ?? 0
    }

    var elapsed: Duration { ContinuousClock.now - started }

    mutating func line(provider: String, direction: String, result: String) -> String {
        enter("end")
        func ms(_ value: Duration) -> Int { Int(value / .milliseconds(1)) }
        let stages = order.map { "\($0):\(ms(spans[$0] ?? .zero))" }.joined(separator: ",")
        func field(_ value: Int?) -> String { value.map(String.init) ?? "-" }
        return "v2-open-timing provider=\(provider) direction=\(direction) initial=\(initial) result=\(result) totalMs=\(ms(elapsed)) "
            + "concurrent=\(concurrent) retry=\(retry) stages=\(stages) pages=\(pages) busy=\(busyRetries) "
            + "queuedMs=\(ms(queued)) hostWaitMs=\(ms(hostWait)) streamMs=\(ms(stream)) hostReadBytes=\(hostBytesRead) records=\(records) frameBytes=\(frameBytes)"
            + " hostQueueMs=\(field(hostTiming?.queueMs)) hostRunMs=\(field(hostTiming?.runMs)) hostSlices=\(field(hostTiming?.slices)) hostIndexMs=\(field(hostTiming?.indexMs))"
    }
}

/// A raw terminal is a real focused surface, not an absent focus value.  Keep
/// that distinction explicit so Dictionary's `nil` removal semantics cannot
/// erase raw SSH/mosh SwipePad evidence.
enum AgentCenterV2SwipePadFocus: Equatable {
    case raw
    case pane(Int)

    init(paneID: Int?) {
        self = paneID.map(Self.pane) ?? .raw
    }

    var paneID: Int? {
        switch self {
        case .raw: nil
        case .pane(let paneID): paneID
        }
    }
}

/// Pure retry predicate used by the lifecycle boundary and focused tests. A
/// cold route remains in the bounded opaque inbox while paused, but it never
/// drives remote rediscovery/inspection while the app is inactive.
enum AgentCenterV2NotificationRetryPolicy {
    static func shouldRun(
        isEnabled: Bool,
        applicationActive: Bool,
        hasPendingRoute: Bool,
        hasSessionSource: Bool
    ) -> Bool {
        isEnabled && applicationActive && hasPendingRoute && hasSessionSource
    }
}

/// A session has at most one generic output refresh and one latest lifecycle
/// event per conversation and agent process. Terminal output can be arbitrarily
/// chatty, but it never needs to schedule more than one subsequent discovery.
struct AgentCenterV2SessionRefreshRequest {
    let paneID: Int?
    let lifecycle: AgentLifecycleEvent?
}

private enum AgentCenterV2LifecycleRefreshScope: Hashable {
    case raw
    case pane(Int)

    init(paneID: Int?) {
        self = paneID.map(Self.pane) ?? .raw
    }

    var paneID: Int? {
        switch self {
        case .raw: nil
        case .pane(let paneID): paneID
        }
    }
}

/// Agents an agent runs in the background (Codex started by Claude) share its
/// pane, so one agent's newer frame must not displace another's still queued.
private struct AgentCenterV2LifecycleRefreshKey: Hashable {
    let scope: AgentCenterV2LifecycleRefreshScope
    let agentPID: Int?
    let provider: String
    let providerSessionID: String
}

struct AgentCenterV2SessionRefreshQueue {
    static let maximumLifecycleScopes = 128
    private var needsGenericRefresh = false
    private var lastDequeuedWasGeneric = false
    private var latestLifecycleByPane: [AgentCenterV2LifecycleRefreshKey: AgentLifecycleEvent] = [:]
    private var lifecyclePaneOrder: [AgentCenterV2LifecycleRefreshKey] = []

    var isEmpty: Bool {
        !needsGenericRefresh && lifecyclePaneOrder.isEmpty
    }

    mutating func enqueue(paneID: Int?, lifecycle: AgentLifecycleEvent?) {
        guard let lifecycle else {
            needsGenericRefresh = true
            return
        }
        let scope = AgentCenterV2LifecycleRefreshKey(
            scope: AgentCenterV2LifecycleRefreshScope(paneID: paneID),
            agentPID: lifecycle.agentPID,
            provider: lifecycle.provider,
            providerSessionID: lifecycle.providerSessionID
        )
        if let previous = latestLifecycleByPane[scope],
           previous.timestampNanoseconds > lifecycle.timestampNanoseconds { return }
        if latestLifecycleByPane[scope] == nil {
            guard lifecyclePaneOrder.count < Self.maximumLifecycleScopes else {
                needsGenericRefresh = true
                return
            }
            lifecyclePaneOrder.append(scope)
        }
        latestLifecycleByPane[scope] = lifecycle
    }

    /// A failed read is older than every arrival already queued, including equal timestamps.
    mutating func requeueIfAbsent(_ request: AgentCenterV2SessionRefreshRequest) {
        if let lifecycle = request.lifecycle {
            let key = AgentCenterV2LifecycleRefreshKey(
                scope: AgentCenterV2LifecycleRefreshScope(paneID: request.paneID),
                agentPID: lifecycle.agentPID,
                provider: lifecycle.provider,
                providerSessionID: lifecycle.providerSessionID
            )
            guard latestLifecycleByPane[key] == nil else { return }
        }
        enqueue(paneID: request.paneID, lifecycle: request.lifecycle)
    }

    mutating func dequeue(allowGeneric: Bool = true) -> AgentCenterV2SessionRefreshRequest? {
        // Alternate when both are queued: continuous output must not starve
        // lifecycle events, nor may a busy agent starve generic discovery.
        if allowGeneric && needsGenericRefresh && (!lastDequeuedWasGeneric || lifecyclePaneOrder.isEmpty) {
            needsGenericRefresh = false
            lastDequeuedWasGeneric = true
            return .init(paneID: nil, lifecycle: nil)
        }
        guard !lifecyclePaneOrder.isEmpty else { return nil }
        let scope = lifecyclePaneOrder.removeFirst()
        guard let lifecycle = latestLifecycleByPane.removeValue(forKey: scope) else {
            return dequeue(allowGeneric: allowGeneric)
        }
        lastDequeuedWasGeneric = false
        return .init(paneID: scope.scope.paneID, lifecycle: lifecycle)
    }
}

extension AgentCenterRuntime {
    /// Capture the wire checkpoint in the same actor turn as the reducer commit.
    fileprivate func applyReturningWindow(_ page: AgentProjectionPage, to thread: AgentThreadID)
        -> (result: AgentProjectionApplyResult, window: AgentIngestionWindowSnapshot?) {
        let result = apply(page: page, to: thread)
        return (result, ingestionWindowSnapshot(for: thread))
    }

    func releasableReaderPlaces(for threads: Set<AgentThreadID>) -> [AgentThreadID: AgentSearchResult]? {
        var places: [AgentThreadID: AgentSearchResult] = [:]
        for thread in threads {
            guard ingestionWindowSnapshot(for: thread)?.retainsOutgoing != true else { return nil }
            places[thread] = ingestionReaderPlace(for: thread)
        }
        return places
    }

    fileprivate func updateReaderPlace(_ recordID: String?, for thread: AgentThreadID) -> (Bool, AgentSearchResult?) {
        setIngestionViewportAnchor(recordID, for: thread)
        return (ingestionWindowSnapshot(for: thread) != nil, ingestionReaderPlace(for: thread))
    }
}

struct AppleTranscriptPresentationHold {
    let token: UUID
    let ownerTaskID: UUID?
    var replacement: AgentTranscriptReplacement?
    var positions: AgentTranscriptPositions
    var suspended = false
    var suspendedForInvisibility = false
    // Discarded staging stays filtered until a new bootstrap or bounded release.
    var protectingDiscardedProjection = false
}

/// App-scoped Apple integration point for Agent Center V2.
///
/// The portable `AgentCenterRuntime` remains the sole reducer. This object
/// only mirrors its snapshots into SwiftUI and routes semantic requests into
/// carrier-fenced adapters installed by the owning session. Until a session
/// installs one of those adapters, actions explicitly report unavailable;
/// they never infer a terminal from a host address, title, or v1 card.
@MainActor
@Observable
final class AgentCenterV2Coordinator {
    /// A conversation or terminal candidate can disappear before a blocked/hidden shell observes
    /// its list. Retain the useful-notifications trigger for this app lifetime.
    private(set) var hasDiscoveredAgent = false
    @ObservationIgnored let runtime: AgentCenterRuntime
    @ObservationIgnored let bridge: AppleAgentCenterRuntimeBridge
    @ObservationIgnored let metadata: AppleAgentMetadataRepository
    @ObservationIgnored let notifications: AppleAgentNotificationAdapter
    @ObservationIgnored let notificationRouter: AppleAgentNotificationRouter
    @ObservationIgnored private var speech: AppleAgentSpeechToDraftAdapter?
    @ObservationIgnored private var attachments: AgentComposerAttachments?
    @ObservationIgnored var onUploadAttachment: ((AgentTerminalBinding, URL) async throws -> String)?
    @ObservationIgnored var onChangesetAgentTurnEnded: ((UUID) -> Void)?
    @ObservationIgnored var onAgentEditObserved: ((UUID, String, Int64?) -> Void)?
    @ObservationIgnored var terminalAdapters: [AgentThreadID: AppleAgentTerminalAdapter] = [:]
    @ObservationIgnored private var launchPort: (any AgentLaunchPort)?
    @ObservationIgnored var sessionRoutes: [UUID: AppleAgentSessionRoute] = [:] {
        didSet { refreshPaneAgentProviders() }
    }
    /// Read-only inventory/search carrier for a connected session before it
    /// has a live agent binding. Never used by terminal mutations.
    @ObservationIgnored var sessionReadCarriers: [UUID: AgentTerminalBinding] = [:]
    @ObservationIgnored var ingestionHosts: [AppleAgentIngestionHostKey: AppleAgentIngestionHost] = [:]
    @ObservationIgnored var closingIngestionHosts: [ObjectIdentifier: (sessionID: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var warmAttempts: [UUID: AppleAgentWarmAttempt] = [:]
    @ObservationIgnored var heartbeatSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var warmSuppressed = false
    @ObservationIgnored var warmInstallations: [UUID: UUID] = [:]
    @ObservationIgnored var recentWarmTargets: [AppleAgentWarmTarget] = []
    @ObservationIgnored var returningDetail: AgentThreadID?
    struct SelectedWatchRestore: Equatable {
        let id = UUID()
        let thread: AgentThreadID
        let key: AppleAgentIngestionHostKey
        let registrationID: UUID
        let generation: UInt64
        var peer: ObjectIdentifier?
        var readTaskID: UUID?
    }
    @ObservationIgnored var pendingSelectedWatch: SelectedWatchRestore?
    @ObservationIgnored var dirtyInventoryHosts = Set<UUID>()
    @ObservationIgnored var nativeInterestPasses: [ObjectIdentifier: AppleNativeInterestPass] = [:]
    @ObservationIgnored var nativeWindowReads: [UUID: (relay: ObjectIdentifier, thread: AgentThreadID)] = [:]
    @ObservationIgnored var committedWindowPeers: [AgentThreadID: ObjectIdentifier] = [:]
    @ObservationIgnored var ingestionScopes: [AppleAgentIngestionHostKey: String] = [:]
    @ObservationIgnored var ingestionVisibleCards = Set<AgentThreadID>()
    /// List instances showing each card. A layout change can mount the new
    /// list's rows before the old list's rows disappear.
    @ObservationIgnored var ingestionVisibleCardCounts: [AgentThreadID: Int] = [:]
    @ObservationIgnored var ingestionOpenDetails = Set<AgentThreadID>()
    /// A discarded mount cannot relinquish a later mount's display demand.
    @ObservationIgnored var detailMounts: [AgentThreadID: Set<UUID>] = [:]
    @ObservationIgnored var threadRoutes: [AgentThreadID: AppleAgentThreadRoute] = [:] {
        didSet { refreshPaneAgentProviders() }
    }
    @ObservationIgnored var candidateRoutes: [AgentSourceCandidateID: AppleAgentThreadRoute] = [:]
    @ObservationIgnored var sessionRefreshTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var sessionRefreshTaskIDs: [UUID: UUID] = [:]
    @ObservationIgnored var sessionRefreshQueues: [UUID: AgentCenterV2SessionRefreshQueue] = [:]
    @ObservationIgnored var sessionRefreshInFlight = Set<UUID>()
    @ObservationIgnored var sessionLivenessRequested = Set<UUID>()
    @ObservationIgnored var sessionDiscoveryAfter: [UUID: Date] = [:]
    @ObservationIgnored var projectionTasks: [AgentThreadID: Task<Void, Never>] = [:]
    /// Match queued reads by route until hello identifies their connection.
    @ObservationIgnored var waitingProjectionReads: [UUID: (key: AppleAgentIngestionHostKey, connection: AppleAgentIngestionConnection?)] = [:]
    @ObservationIgnored var livePromptWatchTasks: [AgentThreadID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var sleepingLivePromptWatches = Set<UUID>()
    @ObservationIgnored var livePromptSleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var livePromptLifecycleSequences: [AgentThreadID: UInt64] = [:]
    @ObservationIgnored var livePromptFrameTimes: [AgentThreadID: ContinuousClock.Instant] = [:]
    /// Optional initial history never owns the foreground read/Send gate.
    @ObservationIgnored var initialPrefetchTasks: [AgentThreadID: Task<Void, Never>] = [:]
    @ObservationIgnored var initialPrefetchTaskIDs: [AgentThreadID: UUID] = [:]
    @ObservationIgnored var ingestionReadRetryTasks: [AgentThreadID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var ingestionReadFailureCounts: [AgentThreadID: Int] = [:]
    @ObservationIgnored var ingestionManualReadThreads = Set<AgentThreadID>()
    @ObservationIgnored var ingestionRetryPageRequests: [AgentThreadID: (cursor: String?, direction: String)] = [:]
    @ObservationIgnored var pendingProjectionRefreshes: Set<AgentThreadID> = []
    @ObservationIgnored var pendingHistoryRequests: Set<AgentThreadID> = []
    /// Fill requests that waited for the initial prefetch to finish.
    @ObservationIgnored var pendingFillRequests: Set<AgentThreadID> = []
    @ObservationIgnored var pendingLatestRequests: Set<AgentThreadID> = []
    /// A search match to read around once the thread's current read ends.
    @ObservationIgnored var pendingSeekRequests: [AgentThreadID: AgentSearchResult] = [:]
    /// Threads a seek opens on a connection that holds no window for them,
    /// by the read's token: the newest page it reads first is not shown, so
    /// the detail keeps its rows (or its loading state) until the match is
    /// read or refused.
    @ObservationIgnored var presentationHolds: [AgentThreadID: AppleTranscriptPresentationHold] = [:]
    @ObservationIgnored var presentedTranscriptPositions: [AgentThreadID: AgentTranscriptPositions] = [:]
    @ObservationIgnored var presentationHoldDeadlines: [AgentThreadID: Task<Void, Never>] = [:]
    @ObservationIgnored var presentationHoldDeadlineDueTimes: [AgentThreadID: ContinuousClock.Instant] = [:]
    /// Prompt scans under way, and the thread activity each finished scan
    /// covered (`scanUserPrompts`).
    @ObservationIgnored var promptScanTasks: [AgentThreadID: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var promptScanRecoveries: [AgentThreadID: ApplePromptScanRecovery] = [:]
    @ObservationIgnored var promptScanRefusals: [AgentThreadID: ApplePromptScanRefusal] = [:]
    @ObservationIgnored var promptScansAwaitingPage: Set<AgentThreadID> = []
    @ObservationIgnored var promptScanRetrySleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var visibleTranscriptBounds: [AgentThreadID: (first: String, last: String)] = [:]
    /// The last proven row in history survives a hidden mount or an evicted Core window.
    @ObservationIgnored var readerPlaces: [AgentThreadID: AgentSearchResult] = [:]
    @ObservationIgnored private var readerPlaceUpdates: [AgentThreadID: UUID] = [:]
    /// A notification keeps asking for the newest page until it lands or the reader navigates.
    @ObservationIgnored var readerPlacesGivenUp: Set<AgentThreadID> = []
    /// Receipt reads share the thread's native window with history. The lease
    /// token prevents cleanup from a retired action releasing a new owner's gate.
    @ObservationIgnored var outgoingReceiptLeases: [AgentThreadID: UUID] = [:]
    @ObservationIgnored var performanceDiagnostics = AgentCenterV2PerformanceDiagnostics.shared
    @ObservationIgnored private var launchTargetsRefreshing = false
    @ObservationIgnored private var invalidatedAttentionThreads: Set<AgentThreadID> = []
    private struct CompletionKeys: Equatable { var unread: String?; var acknowledged: String? }
    /// The completion identities last written per thread, so publishing
    /// writes the metadata document only when Core's read state moves.
    @ObservationIgnored private var persistedCompletionKeys: [AgentThreadID: CompletionKeys] = [:]
    /// Threads to re-check on the next publish besides the ones it changed:
    /// every thread after enabling, and any whose write failed.
    @ObservationIgnored private var completionSweepPending = true
    @ObservationIgnored private var completionRetries: Set<AgentThreadID> = []
    @ObservationIgnored private var launchTargetsRefreshAfter = Date.distantPast
    /// A refresh asked for while one runs or inside the throttle, owed for
    /// when it may run.
    @ObservationIgnored private var launchTargetsTrailingRefresh: Task<Void, Never>?
    static let launchTargetsRefreshInterval: TimeInterval = 2
    @ObservationIgnored var projectionTaskIDs: [AgentThreadID: UUID] = [:]
    /// Where each projection read waits, for the log a slow one writes.
    @ObservationIgnored var projectionStages: [AgentThreadID: String] = [:]
    /// The current projection read's timing, keyed like `projectionStages`.
    @ObservationIgnored var openTimings: [AgentThreadID: AgentOpenTiming] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// The query whose rows the list shows; another one replaces them at once.
    @ObservationIgnored private var presentedSearchQuery = ""
    /// The query's search has not ended. Once none runs (the app or the
    /// surface went away first), the next finished inventory runs it again.
    @ObservationIgnored var searchUnfinished = false
    var searchAwaitsRerun: Bool { searchUnfinished && searchTask == nil }
    @ObservationIgnored var projectionRoutes: [AgentThreadID: AppleAgentProjectionRoute] = [:]
    @ObservationIgnored var initialProjectionRoutes: [AgentThreadID: AppleAgentProjectionRoute] = [:]
    @ObservationIgnored var historicalRoutes: [AgentThreadID: AppleAgentProjectionRoute] = [:]
    @ObservationIgnored var inventoryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var inventoryTaskIDs: [String: UUID] = [:]
    @ObservationIgnored var inventoryRetryAfter: [String: Date] = [:]
    @ObservationIgnored var inventoryRetryTasks: [UUID: Task<Void, Never>] = [:]
    /// Sessions asked for a native pass while one ran: it may have listed
    /// past what they asked about, so one more follows it.
    @ObservationIgnored var inventoryRerunRequests: Set<UUID> = []
    /// Per session, the unlisted conversations that asked for a pass at their
    /// first hook and at their first Stop. A refused hook repeats with every
    /// tool call and must not walk the host each time.
    @ObservationIgnored var inventoryAskedConversations: [UUID: Set<String>] = [:]
    /// Per session, whether its last native pass reached the end (true) or
    /// failed (false); none yet for a session that has not finished one.
    @ObservationIgnored var nativeInventoryWorked: [UUID: Bool] = [:]
    /// Sessions whose last pass ended incomplete and was retried once.
    @ObservationIgnored var inventoryIncompleteRetried: Set<UUID> = []
    /// Tier-C live gates are scoped to the authenticated session that proved
    /// them. The core registry is the union needed to normalize accepted
    /// pages; presentation and mutations still consult the per-session set so
    /// one conforming host cannot bless a drifting adapter on another host.
    @ObservationIgnored var sessionConformingProviders: [UUID: Set<AgentProviderID>] = [:]
    @ObservationIgnored var lifecycleScanners: [AgentInstanceID: AgentLifecycleOSCScanner] = [:]
    /// The last lifecycle frame each pane delivered. tmux re-announces a
    /// pane's option with every metadata change (a spinner in the pane
    /// title), and a repeat must not buy another all-pane discovery.
    @ObservationIgnored var lastLifecycleDeliveries: [AgentInstanceID: (event: AgentLifecycleEvent, admittedAt: Date)] = [:]
    /// Each session's last occupancy reconcile outcome, logged on change.
    @ObservationIgnored var occupancyDiagnosticOutcomes: [UUID: String] = [:]
    /// Each session pane's last logged lifecycle frame admission.
    @ObservationIgnored var lifecycleDiagnosticOutcomes: [String: String] = [:]
    /// Each live-prompt watch's last logged pass outcome and exit.
    @ObservationIgnored var livePromptWatchOutcomes: [AgentThreadID: (pass: String?, exit: String?)] = [:]
    /// Agent PIDs a fresh process read found outside their pane's
    /// foreground, until their expiry. Children an agent runs in the
    /// background share its tmux pane option; while a proven agent holds the
    /// pane their frames start no pass.
    @ObservationIgnored var foreignLifecyclePIDs: [AgentInstanceID: [Int: Date]] = [:]
    /// Pane holders a retired connection proved, by host and tmux pane. A
    /// foreground restore replaces the connection; while background agents
    /// write the pane option, its replacement has only these to re-prove.
    @ObservationIgnored var retiredPaneHolders: [AppleAgentRetiredPaneHolder.Key: AppleAgentRetiredPaneHolder] = [:]
    /// The terminal-only evidence used by SwipePad and the optional scroll
    /// lock.  This is deliberately a V2 projection: it is derived from the
    /// exact current binding and fresh prompt observation, never from a
    /// transcript block or the retired card reducer.
    @ObservationIgnored private var swipePadContexts: [UUID: SwipePadAgentContext] = [:]
    private var swipePadFocusedLocations: [UUID: AgentCenterV2SwipePadFocus] = [:]
    @ObservationIgnored var candidateActionIDs: Set<AgentSourceCandidateID> = []
    /// Ephemeral, source-attested directory -> exact binding anchors. These
    /// never enter metadata and are revalidated again before launch.
    @ObservationIgnored var validatedLaunchDirectories: [UUID: [String: AgentTerminalBinding]] = [:]
    @ObservationIgnored var pendingNotificationRoutes: [AppleAgentNotificationRoute] = []
    @ObservationIgnored private var notificationRetryTask: Task<Void, Never>?
    @ObservationIgnored private var notificationRetryGeneration: UInt64 = 0
    @ObservationIgnored var restoredSelection: AgentThreadID?
    @ObservationIgnored var nextCarrierGeneration: UInt64 = 0
    @ObservationIgnored var lifecycleArrivalGeneration: UInt64 = 0
    /// Observed: session chrome reads it through `integrationState(sessionID:)`
    /// and must re-render when a check settles, even on a quiet terminal.
    /// Writers skip identical values so rechecks do not repaint every bar.
    var integrationStates: [UUID: AgentIntegrationWarningState] = [:]
    @ObservationIgnored var integrationInstallations: [String: AgentLifecycleHostInstallation] = [:]
    @ObservationIgnored var integrationInstallationDates: [String: Date] = [:]
    @ObservationIgnored var integrationFailureCounts: [UUID: Int] = [:]
    @ObservationIgnored var integrationRefreshNotBefore: [UUID: Date] = [:]
    @ObservationIgnored var integrationActivityDeadlines: [UUID: Date] = [:]
    @ObservationIgnored var integrationRetryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var integrationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var integrationActivityTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var pendingIntegrationActivityRegistrations: [UUID: UUID] = [:]
    @ObservationIgnored var integrationGenerations: [UUID: UInt64] = [:]

    let presentation: AgentCenterV2PresentationModel
    private(set) var isEnabled = false
    private(set) var hasSurfaceDemand = false
    private(set) var applicationActive = true
    private(set) var notificationsEnabled = false
    @ObservationIgnored private(set) var visibilityGeneration: UInt64 = 0
    @ObservationIgnored private(set) var enablementGeneration: UInt64 = 0
    @ObservationIgnored var searchGeneration: UInt64 = 0
    @ObservationIgnored var onOpenExactTerminal: ((AgentTerminalBinding) -> Void)?
    /// ContentView owns the app-level shell selection. This callback lets an
    /// opaque cold-start route reveal V2 only after it has a fresh binding.
    @ObservationIgnored var onNotificationThreadSelected: ((AgentThreadID) -> Void)?
    /// Reveals V2 on a thread the user chose from terminal chrome (the
    /// attention chip). ContentView owns the shell selection.
    @ObservationIgnored var onRevealThread: ((AgentThreadID) -> Void)?

    /// A host-free test barrier at the privacy boundary, before async cleanup.
    @ObservationIgnored private let afterRuntimeDisable: (@MainActor () async -> Void)?

    init(
        runtime: AgentCenterRuntime = .init(),
        metadata: AppleAgentMetadataRepository = .init(),
        notifications: AppleAgentNotificationAdapter? = nil,
        bridge: AppleAgentCenterRuntimeBridge? = nil,
        afterRuntimeDisable: (@MainActor () async -> Void)? = nil
    ) {
        self.runtime = runtime
        self.afterRuntimeDisable = afterRuntimeDisable
        self.bridge = bridge ?? AppleAgentCenterRuntimeBridge(runtime: runtime)
        self.metadata = metadata
        self.notifications = notifications ?? AppleAgentNotificationAdapter()
        self.notificationRouter = AppleAgentNotificationRouter()
        self.presentation = AgentCenterV2PresentationModel()
        self.attachments = AgentComposerAttachments(
            model: presentation,
            targetFor: { [weak self] thread in
                guard let self, self.isEnabled, self.onUploadAttachment != nil,
                      let binding = thread.binding,
                      let route = self.threadRoutes[thread.summary.id], route.binding == binding,
                      self.isLiveRouteCurrent(binding, registrationID: route.registrationID) else { return nil }
                return .init(threadID: thread.summary.id, binding: binding,
                             registrationID: route.registrationID, generation: self.enablementGeneration)
            },
            isCurrent: { [weak self] target in
                guard let self else { return false }
                return self.enablementGeneration == target.generation &&
                    self.threadRoutes[target.threadID]?.binding == target.binding &&
                    self.isLiveRouteCurrent(target.binding, registrationID: target.registrationID)
            },
            upload: { [weak self] binding, url in
                guard let upload = self?.onUploadAttachment else { throw CancellationError() }
                return try await upload(binding, url)
            }
        )
        presentation.onAction = { [weak self] action in
            let surfaceGeneration = self?.presentation.surfaceGeneration ?? 0
            let visibilityGeneration = self?.visibilityGeneration ?? 0
            Task { @MainActor [weak self] in
                await self?.perform(action, surfaceGeneration: surfaceGeneration, visibilityGeneration: visibilityGeneration)
            }
        }
        self.bridge.onOutgoingPresentationExpired = { [weak self] in
            guard let self, self.isEnabled else { return }
            await self.synchronizePresentation(refreshLaunchSuggestions: false,
                expectedEnablementGeneration: self.enablementGeneration)
        }
        notificationRouter.onRoute = { [weak self] route in
            Task { @MainActor [weak self] in
                self?.enqueueNotificationRoute(route)
            }
        }
    }

    /// Transcript retention tier for this device; Core owns the tier table.
    static var deviceContentBudget: AgentContentBudget {
        #if DEBUG
        switch ProcessInfo.processInfo.environment["TESSERA_AGENT_CONTENT_TIER"] {
        case "compact": return .compact
        case "standard": return .standard
        case "large": return .large
        default: break
        }
        #endif
        return .forDevice(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
    }

    func configureSpeech(controller: SpeechDictationController) {
        guard speech == nil else { return }
        speech = AppleAgentSpeechToDraftAdapter(controller: controller)
    }

    /// Enables the runtime only after metadata has been loaded. Disable is a
    /// privacy boundary: runtime content, terminal routes, drafts, durable
    /// metadata, and V2 notifications are all discarded together.
    func setExperimentEnabled(_ enabled: Bool) async {
        // A disabled cold launch still crosses the cleanup boundary: the core
        // runtime is enabled by default for portable use, while the Apple
        // runtime starts inert until the persisted preference is applied.
        guard enabled != isEnabled || !enabled else { return }
        enablementGeneration &+= 1
        let generation = enablementGeneration
        isEnabled = enabled
        refreshPaneAgentProviders()
        if !enabled {
            warmInstallations.removeAll()
            recentWarmTargets.removeAll()
            returningDetail = nil
            pendingSelectedWatch = nil
            dirtyInventoryHosts.removeAll()
            cancelPromptScans()
            presentation.clearPromptIndexes()
            presentation.dropSearchLanding()
            attachments?.cancelAll()
            closeIngestionHosts(preservingSuspendedHolds: false)
        }
        refreshLiveAttentionCounts()
        if enabled {
            warmSuppressed = false
            for (id, route) in sessionRoutes { sessionReadCarriers[id] = route.source.readCarrier?() }
            let savedMetadata = await metadata.allMetadata()
            let savedView = await metadata.viewMetadata()
            guard generation == enablementGeneration, isEnabled else { return }
            await runtime.configure(metadata: savedMetadata)
            await runtime.configure(budget: Self.deviceContentBudget)
            await bridge.setGrouping(savedView.grouping)
            await bridge.setFilter(.init(providerIDs: savedView.providerIDs))
            presentation.grouping = savedView.grouping
            presentation.showSystemEvents = savedView.showSystemEvents
            restoredSelection = savedView.lastSelectedThreadID
            guard generation == enablementGeneration, isEnabled else { return }
            await runtime.setEnabled(true)
            guard generation == enablementGeneration, isEnabled else { return }
            let listers = nativeInventoryListers()
            for sessionID in sessionRoutes.keys {
                scheduleSessionRefresh(sessionID: sessionID)
                scheduleIntegrationRefresh(sessionID: sessionID)
                startInventory(sessionID: sessionID, native: listers.contains(sessionID))
            }
            await synchronizePresentation()
            if let route = notificationRouter.consume() { enqueueNotificationRoute(route) }
            return
        }

        bridge.cancelOutgoingPresentationExpiry()
        await runtime.setEnabled(false)
        await afterRuntimeDisable?()
        guard generation == enablementGeneration, !isEnabled else { return }
        terminalAdapters.removeAll()
        sessionRefreshTasks.values.forEach { $0.cancel() }
        cancelInitialPrefetches()
        cancelNativeReadRetries()
        ingestionReadFailureCounts.removeAll()
        ingestionManualReadThreads.removeAll()
        projectionTasks.values.forEach { $0.cancel() }
        livePromptWatchTasks.values.forEach { $0.task.cancel() }
        livePromptWatchTasks.removeAll()
        detailMounts.removeAll()
        ingestionOpenDetails.removeAll()
        livePromptWatchOutcomes.removeAll()
        livePromptLifecycleSequences.removeAll()
        livePromptFrameTimes.removeAll()
        searchTask?.cancel()
        cancelTrailingLaunchTargetsRefresh()
        sessionRefreshTasks.removeAll()
        sessionRefreshTaskIDs.removeAll()
        sessionRefreshQueues.removeAll()
        sessionRefreshInFlight.removeAll()
        sessionLivenessRequested.removeAll()
        sessionDiscoveryAfter.removeAll()
        projectionTasks.removeAll()
        if !presentation.loadingTranscriptThreads.isEmpty { presentation.loadingTranscriptThreads.removeAll() }
        projectionTaskIDs.removeAll()
        projectionStages.removeAll()
        pendingProjectionRefreshes.removeAll()
        pendingHistoryRequests.removeAll()
        pendingFillRequests.removeAll()
        pendingLatestRequests.removeAll()
        pendingSeekRequests.removeAll()
        presentationHolds.removeAll()
        presentedTranscriptPositions.removeAll()
        presentationHoldDeadlines.values.forEach { $0.cancel() }
        presentationHoldDeadlines.removeAll()
        presentationHoldDeadlineDueTimes.removeAll()
        visibleTranscriptBounds.removeAll()
        readerPlaces.removeAll()
        readerPlacesGivenUp.removeAll()
        presentation.dropSearchLanding()
        outgoingReceiptLeases.removeAll()
        searchTask = nil
        projectionRoutes.removeAll()
        initialProjectionRoutes.removeAll()
        inventoryTasks.values.forEach { $0.cancel() }
        inventoryTasks.removeAll()
        inventoryTaskIDs.removeAll()
        inventoryRetryAfter.removeAll()
        cancelInventoryRetries()
        // Each pass outcome stands for its session's proven providers.
        nativeInventoryWorked.removeAll()
        sessionConformingProviders.removeAll()
        await configureRegistryForLiveGates()
        historicalRoutes.removeAll()
        ingestionScopes.removeAll()
        sessionReadCarriers.removeAll()
        threadRoutes.removeAll()
        candidateRoutes.removeAll()
        candidateActionIDs.removeAll()
        validatedLaunchDirectories.removeAll()
        pendingNotificationRoutes.removeAll()
        pauseNotificationRouteRetry()
        lifecycleScanners.removeAll()
        lastLifecycleDeliveries.removeAll()
        foreignLifecyclePIDs.removeAll()
        retiredPaneHolders.removeAll()
        integrationTasks.values.forEach { $0.cancel() }
        integrationActivityTasks.values.forEach { $0.cancel() }
        integrationTasks.removeAll()
        integrationActivityTasks.removeAll()
        pendingIntegrationActivityRegistrations.removeAll()
        if !integrationStates.isEmpty { integrationStates.removeAll() }
        integrationInstallations.removeAll()
        integrationInstallationDates.removeAll()
        integrationFailureCounts.removeAll()
        integrationRefreshNotBefore.removeAll()
        integrationActivityDeadlines.removeAll()
        integrationRetryTasks.values.forEach { $0.cancel() }
        integrationRetryTasks.removeAll()
        integrationGenerations = integrationGenerations.mapValues { $0 &+ 1 }
        swipePadContexts.values.forEach { $0.publish(nil) }
        swipePadContexts.removeAll()
        swipePadFocusedLocations.removeAll()
        launchPort = nil
        speech?.cancel()
        // The cleanup below deletes the document these mirror.
        persistedCompletionKeys.removeAll()
        completionRetries.removeAll()
        completionSweepPending = true
        await AppleAgentExperimentDisableCleanup(
            metadata: metadata,
            notifications: notifications
        ).perform()
        guard generation == enablementGeneration, !isEnabled else { return }
        await bridge.reloadSnapshotsAfterDisable()
        guard generation == enablementGeneration, !isEnabled else { return }
        presentation.clearForExperimentDisable()
        if !boundThreadAttention.isEmpty { boundThreadAttention.removeAll() }
        await synchronizePresentation()
    }

    /// Session-owned code calls this after it has established a canonical core
    /// thread identity and an exact binding. No address or terminal title is
    /// accepted as a substitute identity.
    func register(
        summary: AgentThreadSummary,
        binding: AgentTerminalBinding?,
        terminal: AppleAgentTerminalAdapter? = nil
    ) async {
        guard isEnabled else { return }
        if let terminal { terminalAdapters[summary.id] = terminal }
        await bridge.register(summary, binding: binding)
        await synchronizePresentation()
    }

    func updateHostDisplayLabels(_ labels: [UUID: String]) async {
        await bridge.updateHostDisplayLabels(labels)
        await synchronizePresentation()
    }

    func replaceBinding(
        _ binding: AgentTerminalBinding?,
        terminal: AppleAgentTerminalAdapter?,
        for threadID: AgentThreadID
    ) async {
        guard isEnabled else { return }
        if bridge.threadSnapshots[threadID]?.binding != binding {
            finishReplacementHold(threadID, shows: false)
            cancelLivePromptWatch(threadID)
        }
        if let terminal {
            terminalAdapters[threadID] = terminal
        } else {
            terminalAdapters.removeValue(forKey: threadID)
        }
        await bridge.replaceBinding(binding, for: threadID)
        await synchronizePresentation()
    }

    /// A retired connection's cleanup: clears the binding its connection held,
    /// never one a replacement connection has registered since. Returns nil
    /// when Agent Center is off.
    @discardableResult
    func clearRetiredBinding(_ retired: AgentTerminalBinding, for threadID: AgentThreadID) async -> AgentCenterRuntime.CarrierClear? {
        guard isEnabled else { return nil }
        let outcome = await bridge.clearBinding(onCarrierOf: retired, for: threadID)
        guard outcome == .cleared else { return outcome }
        // A replacement may have stored its route during the refresh above;
        // its hold, watch and adapter are its own.
        if threadRoutes[threadID] == nil {
            finishReplacementHold(threadID, shows: false)
            cancelLivePromptWatch(threadID)
            terminalAdapters.removeValue(forKey: threadID)
        }
        await synchronizePresentation()
        return outcome
    }

    func apply(page: AgentProjectionPage, to threadID: AgentThreadID, refreshLaunchSuggestions: Bool = true,
               owningHold: UUID? = nil, whenCurrent: (() -> Bool)? = nil) async -> AgentProjectionApplyResult {
        await applyWindowPage(page, to: threadID, refreshLaunchSuggestions: refreshLaunchSuggestions,
                              owningHold: owningHold, whenCurrent: whenCurrent).result
    }

    func applyWindowPage(_ page: AgentProjectionPage, to threadID: AgentThreadID, refreshLaunchSuggestions: Bool = true,
                         owningHold: UUID? = nil, whenCurrent: (() -> Bool)? = nil) async
        -> (result: AgentProjectionApplyResult, window: AgentIngestionWindowSnapshot?) {
        guard isEnabled else { return (.resyncRequired, nil) }
        await consumeIngestionEvictions()
        guard isEnabled, whenCurrent?() != false else { return (.resyncRequired, nil) }
        let (result, committed) = await runtime.applyReturningWindow(page, to: threadID)
        await bridge.refresh(threadID)
        if result.accepted, whenCurrent?() != false {
            clearNativeReadFailure(threadID)
            if let window = committed {
                if var hold = presentationHolds[threadID], hold.token == owningHold, !hold.suspended {
                    if var target = hold.replacement {
                        target.observe(page, window: window, previous: hold.positions)
                        hold.replacement = target
                    }
                    hold.positions.observe(page, window: window)
                    presentationHolds[threadID] = hold
                    if hold.replacement?.step == .release {
                        releasePresentationHold(threadID, hold.token, shows: false)
                        presentedTranscriptPositions[threadID] = hold.positions
                    }
                } else if presentationHolds[threadID] == nil {
                    var positions = presentedTranscriptPositions[threadID] ?? .init()
                    positions.observe(page, window: window)
                    presentedTranscriptPositions[threadID] = positions
                }
            }
        }
        await consumeIngestionEvictions()
        if DiagnosticLogStore.isVerboseEnabled {
            let snapshot = bridge.threadSnapshots[threadID]
            DiagnosticLogStore.appendAgentCenter("v2-page provider=\(threadID.providerID.rawValue) result=\(result) older=\(page.from != nil) incoming=\(page.records.count) messages=\(snapshot?.messages.count ?? 0) continued=\(page.summary?.objectValue?["continuedFrom"] != nil) hasMore=\(snapshot?.hasMore ?? false)")
            // Where the window sits after the page: a reader's place survives
            // only while its row stays inside it.
            let window = snapshot?.ingestionWindow
            DiagnosticLogStore.appendAgentCenter("v2-window provider=\(threadID.providerID.rawValue) lane=\(page.ingestion?.window?.lane.rawValue ?? "-") transition=\(window?.transition.rawValue ?? "-") first=\(snapshot?.messages.first?.recordID ?? "-") last=\(snapshot?.messages.last?.recordID ?? "-") segments=\(window?.viewportSegmentIDs.count ?? 0) detachedHead=\(window.map { $0.headSegmentID != nil && $0.viewportSegmentIDs.last != $0.headSegmentID } ?? false) atLiveHead=\(window?.atLiveHead ?? false) selected=\(presentation.selectedThreadID == threadID)")
        }
        await synchronizePresentation(refreshLaunchSuggestions: refreshLaunchSuggestions)
        return (result, committed)
    }

    func installLaunchPort(_ port: any AgentLaunchPort) {
        launchPort = port
    }

    func removeRoutes(for threadID: AgentThreadID) {
        terminalAdapters.removeValue(forKey: threadID)
        cancelLivePromptWatch(threadID)
    }

    /// Notification routing fields contain only opaque route tokens. Resolution
    /// uses protected metadata, then the live runtime selects the canonical
    /// thread ID; routing never includes terminal addresses, transcript locators,
    /// or raw provider session IDs. Display copy uses only list metadata.
    func receiveNotification(userInfo: [AnyHashable: Any]) {
        notificationRouter.receive(userInfo: userInfo)
    }

    func consumeColdStartNotifications() async {
        for route in AppleAgentNotificationInbox.shared.consumeAll() {
            enqueueNotificationRoute(route)
        }
    }

    func scheduleAttention(
        for threadID: AgentThreadID,
        sceneAllowsDelivery: Bool,
        presentation notificationPresentation: AppleAgentNotificationPresentation? = nil
    ) async {
        defer {
            AgentAttentionBackgroundKeepAlive.shared.notificationProcessingFinished(
                reason: "agent-v2-schedule-finished"
            )
        }
        guard isEnabled,
              let token = try? await metadata.routeToken(for: threadID),
              let event = await runtime.attentionEvent(for: threadID, routeToken: token)
        else { return }
        // Suppression precedes both epoch de-duplication and durable tap fencing.
        // A later suppressed outcome withdraws the earlier route without consuming either.
        guard AppleAgentNotificationPolicy.shouldDeliver(event, preferences: .load()) else {
            notifications.suppress(event)
            return
        }
        guard // Discovery re-schedules on every pass and each frame bumps the
              // generation; the same attention alerts once and keeps the
              // delivered notification's fence.
              notifications.needsAlert(event)
        else { return }
        // Commit the generation fence before the OS can present the opaque
        // token. A delivered notification must never outlive its durable
        // validity record across a process restart.
        do {
            invalidatedAttentionThreads.remove(threadID)
            try await metadata.saveNotificationGeneration(
                event.deliveryGeneration,
                for: threadID
            )
        } catch {
            return
        }
        _ = await notifications.schedule(
            event,
            presentation: notificationPresentation ?? .init(),
            sceneAllowsDelivery: sceneAllowsDelivery,
            presentationProvider: { notificationPresentation ?? self.notificationPresentationForThread(threadID) }
        )
    }

    private func notificationPresentationForThread(_ threadID: AgentThreadID) -> AppleAgentNotificationPresentation {
        let summary = presentation.listSnapshot.threads.first { $0.id == threadID }
            ?? presentation.threadSnapshots[threadID]?.summary
        return .init(summary: summary, detailsEnabled: AppleAgentNotificationPreferences.load().details)
    }

    func configureNotificationDelivery(enabled: Bool, applicationActive: Bool) async {
        notificationsEnabled = enabled
        // Production calls configuration before the lifecycle entry point.
        // Do not suspend that transition on notification storage or own its flag.
        guard applicationActive == self.applicationActive else { return }
        if !enabled || applicationActive {
            notifications.withdraw(routeTokens: await metadata.allRouteTokens())
        }
    }

    func scheduleAttentionIfNeeded(for threadID: AgentThreadID) async {
        guard notificationsEnabled, !applicationActive else { return }
        await scheduleAttention(for: threadID, sceneAllowsDelivery: true)
    }

    /// Lifecycle discovery is the authoritative signal that a previously
    /// notified thread no longer needs attention. Advance the protected
    /// generation before removing the OS notification so a stale delivered
    /// tap cannot revive it after a cold restart.
    func invalidateAttentionIfPresent(for threadID: AgentThreadID) async {
        guard invalidatedAttentionThreads.insert(threadID).inserted else { return }
        guard let record = await metadata.metadata(for: threadID),
              let rawToken = record.routeToken,
              let generation = await metadata.notificationGeneration(for: threadID)
        else { return }
        let token = AgentRouteToken(rawValue: rawToken)
        notifications.withdraw(routeTokens: [token])
        do { try await metadata.saveNotificationGeneration(generation &+ 1, for: threadID) }
        catch { invalidatedAttentionThreads.remove(threadID) }
    }

    private func perform(_ action: AgentCenterV2PresentationModel.Action, surfaceGeneration: UInt64, visibilityGeneration: UInt64) async {
        defer {
            if case .send(let request) = action {
                presentation.finishSend(request)
                scheduleNativeInterests()
            }
        }
        guard isEnabled else {
            if case .send(let request) = action { presentation.refuseReviewBeforeWrite(request, error: .unavailable) }
            presentation.reportUnavailable(String(localized: "Agent Center is disabled in Settings → agents."))
            return
        }
        switch action {
        case .answer, .interrupt, .openTerminal,
             .openCandidateTerminal, .answerCandidate, .beginDictation, .launch:
            presentation.invalidateSendAnyway()
        default: break
        }
        switch action {
        case .cardVisibility(let thread, let visible):
            // Unclamped, so the count commutes: each action runs in its own task.
            let count = ingestionVisibleCardCounts[thread, default: 0] + (visible ? 1 : -1)
            ingestionVisibleCardCounts[thread] = count == 0 ? nil : count
            if count > 0 { ingestionVisibleCards.insert(thread) } else { ingestionVisibleCards.remove(thread) }
            if count > 0 { recoverVisibleCard(thread) }
            if count == 0, !ingestionOpenDetails.contains(thread), presentation.selectedThreadID != thread {
                ingestionReadRetryTasks.removeValue(forKey: thread)?.task.cancel()
            }
            scheduleNativeInterests()
        case .detailVisibility(let thread, let visible, let mount):
            if let mount {
                if visible {
                    guard surfaceGeneration == presentation.surfaceGeneration else { return }
                    detailMounts[thread, default: []].insert(mount)
                } else {
                    guard detailMounts[thread]?.remove(mount) != nil else { return }
                    if detailMounts[thread]?.isEmpty == false { return }
                    detailMounts.removeValue(forKey: thread)
                }
            } else {
                guard surfaceGeneration == presentation.surfaceGeneration,
                      visible || visibilityGeneration == self.visibilityGeneration else { return }
            }
            if visible {
                guard hasSurfaceDemand else { return }
                let mounted = ingestionOpenDetails.insert(thread).inserted
                noteWindowSelection(thread)
                if mounted { beginSelectedWatchRestore(thread) }
                if returningDetail == thread { returningDetail = nil }
                // Notification navigation can replace selection without a select action.
                for id in Array(presentationHolds.keys) where id != thread && !ingestionOpenDetails.contains(id) {
                    finishReplacementHold(id, shows: true)
                    visibleTranscriptBounds.removeValue(forKey: id)
                }
                wakeLivePromptWatch(thread)
                scanUserPrompts(thread)
            } else {
                ingestionOpenDetails.remove(thread)
                cancelPromptScan(thread)
                // A retired mount relinquishes display demand across activity
                // transitions, but cannot cancel or publish the return's read.
                guard visibilityGeneration == self.visibilityGeneration else {
                    scheduleNativeInterests()
                    return
                }
                if returningDetail == thread { returningDetail = nil }
                if pendingSelectedWatch?.thread == thread { finishSelectedWatchRestore(pendingSelectedWatch) }
                if (hasSurfaceDemand && applicationActive) || presentationHolds[thread]?.suspended != true {
                    finishReplacementHold(thread, shows: true)
                    visibleTranscriptBounds.removeValue(forKey: thread)
                }
                cancelInitialPrefetch(thread)
                ingestionReadRetryTasks.removeValue(forKey: thread)?.task.cancel()
                if presentation.threadSnapshots[thread]?.summary.livePromptWatch != true { cancelLivePromptWatch(thread) }
                // A seek can set Core's anchor before the view reports its first viewport.
                if readerPlaces[thread] == nil, !readerPlacesGivenUp.contains(thread), let peer = committedWindowPeers[thread],
                   let place = await runtime.ingestionReaderPlace(for: thread), committedWindowPeers[thread] == peer,
                   !isDisplayingThread(thread), !readerPlacesGivenUp.contains(thread), readerPlaces[thread] == nil {
                    readerPlaces[thread] = place
                }
            }
            scheduleNativeInterests()
        case .select(let threadID):
            if returningDetail != threadID { returningDetail = nil }
            if let pendingSelectedWatch, pendingSelectedWatch.thread != threadID { finishSelectedWatchRestore(pendingSelectedWatch) }
            noteWindowSelection(threadID)
            for id in Array(presentationHolds.keys) where id != threadID { finishReplacementHold(id, shows: true) }
            visibleTranscriptBounds = visibleTranscriptBounds.filter { $0.key == threadID }
            pendingHistoryRequests = pendingHistoryRequests.filter { $0 == threadID }
            cancelInitialPrefetches(except: threadID)
            pendingSeekRequests = pendingSeekRequests.filter { $0.key == threadID }
            clearNativeReadFailure(threadID)
            await bridge.select(threadID: threadID)
            projectHistoricalIfNeeded(threadID)
            await persistViewMetadata(lastSelectedThreadID: threadID)
            publishIntegrationNotice(
                preferredSessionID: presentation.threadSnapshots[threadID]?.binding?.liveSessionID,
                allowFallback: false
            )

        case .selectCandidate(let candidateID):
            returningDetail = nil
            if let pendingSelectedWatch { finishSelectedWatchRestore(pendingSelectedWatch) }
            for id in Array(presentationHolds.keys) { finishReplacementHold(id, shows: true) }
            cancelInitialPrefetches()
            await bridge.select(threadID: nil)
            let sessionID = presentation.listSnapshot.candidates
                .first(where: { $0.id == candidateID })?
                .fallback.binding.liveSessionID
            publishIntegrationNotice(preferredSessionID: sessionID, allowFallback: false)

        case .search(let query):
            scheduleSearch(query: query)

        case .openSearchResult(let result):
            openSearchResult(result)
        case .openPromptResult(let result, let onLand):
            openSearchResult(result, onPromptLand: onLand)

        case .setGrouping(let grouping):
            await bridge.setGrouping(grouping)
            await persistViewMetadata(grouping: grouping)
            await synchronizePresentation()

        case .setShowSystemEvents(let showSystemEvents):
            await persistViewMetadata(showSystemEvents: showSystemEvents)

        case .setTitleCharacterBudget(let characters):
            await bridge.setTitleCharacterBudget(characters)
            await synchronizePresentation()

        case .answer(let threadID, let token, let goal):
            await answer(threadID: threadID, token: token, goal: goal)

        case .send(let request):
            guard presentation.pendingSends[request.threadID] == request.id,
                  presentation.threadSnapshots[request.threadID]?.binding == request.binding else {
                // Peer r9: every iPad send to one devbox pane was refused here while Android
                // delivered to it. Name the failed check and the changed binding fields
                // (names only, no identifiers or text) so a refusal can be diagnosed.
                DiagnosticLogStore.appendAgentCenter(Self.staleSendDiagnostic(request,
                    pending: presentation.pendingSends[request.threadID],
                    current: presentation.threadSnapshots[request.threadID]?.binding))
                presentation.refuseReviewBeforeWrite(request, error: .staleBinding)
                presentation.reportActionError(.staleBinding)
                return
            }
            if request.composerVerification == .userOverride,
               (presentation.selectedThreadID != request.threadID
                || presentation.draftBinding(for: request.threadID) != request.draftToReplace) {
                presentation.refuseReviewBeforeWrite(request, error: .staleBinding)
                presentation.reportUnavailable(String(localized: "The draft changed before sending. Review it and send again."))
                return
            }
            finishReplacementHold(request.threadID, shows: true)
            cancelInitialPrefetch(request.threadID)
            await send(request)

        case .interrupt(let threadID):
            await interrupt(threadID: threadID)

        case .openTerminal(let threadID):
            await openTerminal(threadID: threadID)

        case .openCandidateTerminal(let candidateID):
            await openCandidateTerminal(candidateID)

        case .answerCandidate(let candidateID, let token, let optionID):
            await answerCandidate(candidateID, token: token, optionID: optionID)

        case .beginDictation(let threadID):
            await beginDictation(for: threadID)

        case .requestOlderPage(let threadID):
            readerPlacesGivenUp.remove(threadID)
            requestOlderPage(threadID)
        case .fillOlderPage(let threadID):
            requestOlderPage(threadID, fill: true)
        case .requestNewerPage(let threadID):
            readerPlacesGivenUp.remove(threadID)
            requestNewerPage(threadID)
        case .retainBridgedRows(let threadID):
            requestNewerPage(threadID, bridge: true)
        case .returnToLatest(let threadID):
            returnThreadToLatest(threadID)
        case .viewportCoverage(let threadID, let first, let last):
            visibleTranscriptBounds[threadID] = (first, last)
        case .scanPrompts(let threadID):
            scanUserPrompts(threadID, requested: true)
        case .viewportAnchor(let threadID, let recordID):
            let update = UUID(), peer = committedWindowPeers[threadID]
            readerPlaceUpdates[threadID] = update
            defer { if readerPlaceUpdates[threadID] == update { readerPlaceUpdates.removeValue(forKey: threadID) } }
            if recordID == nil { readerPlaces.removeValue(forKey: threadID) }
            let (hasWindow, place) = await runtime.updateReaderPlace(recordID, for: threadID)
            guard readerPlaceUpdates[threadID] == update, committedWindowPeers[threadID] == peer, isEnabled else { return }
            if hasWindow, recordID != nil, !readerPlacesGivenUp.contains(threadID), presentationHolds[threadID] == nil {
                readerPlaces[threadID] = place
            }
            if DiagnosticLogStore.isVerboseEnabled {
                // Core keeps no anchor on a row only its rolling head holds.
                let held = place?.recordID
                DiagnosticLogStore.appendAgentCenter("v2-anchor provider=\(threadID.providerID.rawValue) asked=\(recordID ?? "-") held=\(held ?? "-")")
            }
        case .refreshTranscript(let threadID):
            refreshVisibleTranscript(threadID)

        case .newestRecordVisible(let threadID, let recordID):
            guard visibilityGeneration == self.visibilityGeneration, isDisplayingThread(threadID) else { return }
            await acknowledgeVisibleNewest(threadID: threadID, recordID: recordID, generation: visibilityGeneration)

        case .completionVisible(let threadID, let attentionEpoch):
            guard visibilityGeneration == self.visibilityGeneration, isDisplayingThread(threadID) else { return }
            await acknowledgeVisibleCompletion(threadID: threadID, attentionEpoch: attentionEpoch)

        case .launch(let intent):
            await launch(intent)

        case .fixIntegration(let sessionID, let action):
            fixIntegration(sessionID: sessionID, requestedAction: action)
        }
    }

    /// Projection reads are surface-scoped. Lifecycle discovery deliberately
    /// remains active in the background so finite attention work can still be
    /// scheduled, but transcript/search channels are cancelled immediately.
    func setApplicationActive(_ active: Bool) async {
        // This entry point owns activity, generation and read suspension before
        // notification metadata can suspend the transition.
        if applicationActive != active {
            visibilityGeneration &+= 1
            if active { warmSuppressed = false }
        }
        applicationActive = active
        guard isEnabled else { return }
        if active {
            resumeSuspendedTranscripts()
            inventoryRetryAfter.removeAll()
            notifications.withdraw(routeTokens: await metadata.allRouteTokens())
            guard applicationActive, isEnabled else { return }
            for sessionID in sessionRoutes.keys { scheduleIntegrationRefresh(sessionID: sessionID) }
            // An agent may have exited while the app was away. Sweep its
            // processes now; a full pass would also re-check focused panes.
            for sessionID in sessionRoutes.keys where threadRoutes.values.contains(where: {
                $0.binding.liveSessionID == sessionID && $0.binding.agentPID != nil
            }) {
                scheduleLivenessSweep(sessionID: sessionID)
            }
            if hasSurfaceDemand {
                let listers = nativeInventoryListers()
                for sessionID in sessionRoutes.keys {
                    // Same reason as `setSurfaceDemand`: a backgrounded app
                    // kept discovering on the unattended floor, and coming back
                    // to a visible surface is the moment that floor stops
                    // applying.
                    sessionDiscoveryAfter.removeValue(forKey: sessionID)
                    scheduleSessionRefresh(sessionID: sessionID)
                    startInventory(sessionID: sessionID, native: listers.contains(sessionID))
                }
            }
            for snapshot in presentation.threadSnapshots.values where snapshot.summary.livePromptWatch == true {
                startLivePromptWatch(snapshot.summary.id)
            }
            for threadID in ingestionOpenDetails {
                startLivePromptWatch(threadID)
                scanUserPrompts(threadID)
            }
            if !pendingNotificationRoutes.isEmpty { startNotificationRouteRetry() }
            return
        }
        parkTranscriptDisplay(closingHosts: true)
        pauseIntegrationChecks()
        livePromptWatchTasks.values.forEach { $0.task.cancel() }
        livePromptWatchTasks.removeAll()
        outgoingReceiptLeases.removeAll()
        pauseNotificationRouteRetry()
        if !notificationsEnabled { notifications.withdraw(routeTokens: await metadata.allRouteTokens()) }
    }

    func setSurfaceDemand(_ demanded: Bool, restoring detail: AgentThreadID? = nil) {
        guard demanded != hasSurfaceDemand else {
            if demanded, returningDetail != nil, returningDetail != detail {
                returningDetail = nil
                finishSelectedWatchRestore(pendingSelectedWatch)
                scheduleNativeInterests()
            }
            return
        }
        DiagnosticLogStore.appendAgentCenter("latency-agent-v3 surfaceDemand=\(demanded) enabled=\(isEnabled)")
        hasSurfaceDemand = demanded
        visibilityGeneration &+= 1
        presentation.surfaceGeneration &+= 1
        if demanded {
            warmSuppressed = false
            resumeSuspendedTranscripts()
            if let detail, detail == presentation.selectedThreadID {
                returningDetail = detail
                beginSelectedWatchRestore(detail)
            } else { returningDetail = nil }
            scheduleNativeInterests()
            if pendingSelectedWatch == nil, searchAwaitsRerun { scheduleSearch(query: presentation.searchQuery) }
            scheduleTrailingLaunchTargetsRefresh()
            for threadID in ingestionOpenDetails { startLivePromptWatch(threadID) }
            inventoryRetryAfter.removeAll()
            let listers = nativeInventoryListers()
            let dirty = dirtyInventoryHosts
            for sessionID in sessionRoutes.keys {
                // A closed surface discovers on a sixty-second floor. Opening
                // one must not inherit the remainder of that wait: drop each
                // session's cooldown and ask once, or the list the user just
                // opened can be a minute out of date before it refreshes.
                sessionDiscoveryAfter.removeValue(forKey: sessionID)
                scheduleSessionRefresh(sessionID: sessionID)
                guard let route = sessionRoutes[sessionID] else { continue }
                let needsSelectionRoute = presentation.selectedThreadID.map {
                    $0.hostID == route.hostID && projectionRoutes[$0] == nil && historicalRoutes[$0] == nil && threadRoutes[$0] == nil
                } ?? false
                if nativeInventoryWorked[sessionID] != true || dirty.contains(route.hostID) || needsSelectionRoute {
                    startInventory(sessionID: sessionID, native: listers.contains(sessionID))
                }
            }
        } else {
            returningDetail = presentation.selectedThreadID.flatMap { ingestionOpenDetails.contains($0) ? $0 : nil }
            pendingSelectedWatch = nil
            dirtyInventoryHosts.formUnion(sessionRoutes.values.map(\.hostID))
            let extensionInterval = AgentCenterV2DiscoveryPolicy.unattendedInterval - AgentCenterV2DiscoveryPolicy.attendedInterval
            sessionDiscoveryAfter = sessionDiscoveryAfter.mapValues { $0.addingTimeInterval(extensionInterval) }
            parkTranscriptDisplay(closingHosts: false)
            // Retained rows keep their suspended gate, not a discarded mount's
            // display demand. A later mount owns its own eventual hide.
            detailMounts.removeAll()
            for thread in ingestionOpenDetails where presentation.threadSnapshots[thread]?.summary.livePromptWatch != true {
                cancelLivePromptWatch(thread)
            }
            ingestionOpenDetails.removeAll()
            parkNativeInterests()
        }
    }

    private func parkTranscriptDisplay(closingHosts: Bool) {
        if closingHosts {
            var details = ingestionOpenDetails
            if let returningDetail { details.insert(returningDetail) }
            for thread in details where presentationHolds[thread] == nil { beginReplacementHold(thread) }
        }
        for thread in Array(presentationHolds.keys) where presentationHolds[thread]?.replacement != nil {
            presentationHolds[thread]?.suspended = true
            presentationHolds[thread]?.suspendedForInvisibility = true
            presentationHoldDeadlines.removeValue(forKey: thread)?.cancel()
            presentationHoldDeadlineDueTimes.removeValue(forKey: thread)
        }
        projectionTasks.values.forEach { $0.cancel() }
        cancelInitialPrefetches()
        cancelNativeReadRetries()
        cancelPromptScans()
        cancelTrailingLaunchTargetsRefresh()
        for (id, route) in sessionRoutes where inventoryRetryTasks[id] != nil || inventoryRerunRequests.contains(id) ||
            inventoryTasks.keys.contains(where: { $0.hasPrefix(id.uuidString + ":") }) {
            dirtyInventoryHosts.insert(route.hostID)
        }
        cancelInventoryRetries()
        inventoryTasks.values.forEach { $0.cancel() }
        inventoryTasks.removeAll()
        inventoryTaskIDs.removeAll()
        presentation.loadingTranscriptThreads.removeAll()
        projectionStages.removeAll()
        pendingProjectionRefreshes.removeAll()
        pendingHistoryRequests.removeAll()
        pendingFillRequests.removeAll()
        pendingLatestRequests.removeAll()
        pendingSeekRequests.removeAll()
        presentation.dropSearchLanding()
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        presentation.isSearching = false
        if closingHosts {
            projectionTasks.removeAll()
            projectionTaskIDs.removeAll()
            pendingSelectedWatch = nil
            closeIngestionHosts(preservingSuspendedHolds: true)
        }
    }

    private func resumeSuspendedTranscripts() {
        guard hasSurfaceDemand, applicationActive else { return }
        for (thread, hold) in presentationHolds where hold.suspended {
            presentationHolds[thread]?.suspendedForInvisibility = false
            if presentationHoldDeadlines[thread] == nil { armReplacementDeadline(thread, token: hold.token) }
        }
    }

    /// One shared post-await proof for terminal mutations and launch. The
    /// route maps are cleared when Agent Center is disabled, so this also
    /// makes an in-flight operation fail closed after disable.
    func isLiveRouteCurrent(
        _ binding: AgentTerminalBinding,
        registrationID: UUID
    ) -> Bool {
        isEnabled
            && sessionRoutes[binding.liveSessionID]?.source.registrationID == registrationID
            && threadRoutes.values.contains { route in
                route.registrationID == registrationID && route.binding == binding
            }
    }

    func isSessionRegistrationCurrent(_ sessionID: UUID, registrationID: UUID) -> Bool {
        isEnabled && sessionRoutes[sessionID]?.source.registrationID == registrationID
    }

    func isSessionReadCarrierCurrent(
        _ binding: AgentTerminalBinding,
        registrationID: UUID
    ) -> Bool {
        isEnabled
            && applicationActive
            && sessionRoutes[binding.liveSessionID]?.source.registrationID == registrationID
            && sessionReadCarriers[binding.liveSessionID] == binding
    }

    /// A session-owned terminal asks for this once and keeps the reference for
    /// its lifetime. The published value is equality-gated by the context, so
    /// output chatter in another pane cannot repaint this SwipePad.
    func swipePadContext(sessionID: UUID) -> SwipePadAgentContext {
        if let existing = swipePadContexts[sessionID] { return existing }
        let context = SwipePadAgentContext()
        context.onAnswer = { [weak self] displayed, option in
            guard let self, self.isEnabled, self.applicationActive,
                  self.swipePadContexts[sessionID]?.snapshot == displayed,
                  let prompt = displayed.prompt,
                  prompt.options.contains(option),
                  let snapshot = self.presentation.threadSnapshots.values.first(where: {
                      $0.binding?.liveSessionID == sessionID &&
                      $0.binding?.paneID == displayed.agentID.paneID.map(String.init) &&
                      $0.summary.id.providerSessionID == displayed.providerSessionID
                  }),
                  let action = self.latestPrompt(in: snapshot),
                  action.token.rawValue == prompt.signature
            else { return }
            await self.answer(threadID: snapshot.summary.id, token: action.token, goal: .option(String(option.id)))
        }
        swipePadContexts[sessionID] = context
        return context
    }

    func setSwipePadFocus(sessionID: UUID, paneID: Int?) {
        let focus = AgentCenterV2SwipePadFocus(paneID: paneID)
        if swipePadFocusedLocations[sessionID] != focus { swipePadFocusedLocations[sessionID] = focus }
        publishSwipePadEvidence(for: sessionID)
    }

    func clearSwipePadFocus(sessionID: UUID) {
        swipePadFocusedLocations.removeValue(forKey: sessionID)
        swipePadContexts[sessionID]?.publish(nil)
    }

    /// The scroll gate is intentionally a small platform policy over V2
    /// evidence, not a second lifecycle reducer. A pane can only be blocked
    /// when the currently focused, hook-proven process is still working.
    func scrollPrevention(
        sessionID: UUID,
        paneID: Int?,
        claudeCodeEnabled: Bool,
        codexEnabled: Bool
    ) -> AgentScrollPrevention? {
        guard isEnabled,
              swipePadFocusedLocations[sessionID] == .init(paneID: paneID),
              let snapshot = swipePadContexts[sessionID]?.snapshot,
              snapshot.status == .working,
              snapshot.agentID.paneID == paneID
        else { return nil }
        let enabled = snapshot.profileID == SwipePadProfile.builtInClaudeCodeID
            ? claudeCodeEnabled
            : snapshot.profileID == SwipePadProfile.builtInCodexCLIID
                ? codexEnabled
                : false
        guard enabled else { return nil }
        return AgentScrollPrevention(agentID: snapshot.agentID, agentName: snapshot.profileName)
    }

    /// Lightweight presentation evidence for existing host/session chrome.
    /// It exposes no transcript content and keeps the list's canonical core
    /// thread identity separate from terminal routing details.
    func sessionAttention(sessionID: UUID, windowID: Int? = nil) -> (hasAgent: Bool, needsInput: Bool, unreadCompletion: Bool, total: Int) {
        guard isEnabled else { return (false, false, false, 0) }
        let threads = boundThreadAttention.values.filter { thread in
            thread.sessionID == sessionID && (windowID == nil || thread.windowID == windowID.map(String.init))
        }
        return (
            !threads.isEmpty,
            threads.contains(where: \.needsInput),
            threads.contains(where: \.unreadCompletion),
            threads.count
        )
    }

    /// The verified agent bound to one terminal, for merging with the
    /// program status that agent reports itself (OSC 7501). `paneID` is nil
    /// for a raw SSH or mosh terminal.
    func paneAgentAttention(sessionID: UUID, paneID: Int?) -> (needsInput: Bool, unreadCompletion: Bool)? {
        guard isEnabled else { return nil }
        let pane = paneID.map(String.init)
        let threads = boundThreadAttention.values.filter { $0.sessionID == sessionID && $0.paneID == pane }
        guard !threads.isEmpty else { return nil }
        return (threads.contains(where: \.needsInput), threads.contains(where: \.unreadCompletion))
    }

    private struct PaneAgentKey: Hashable {
        let sessionID: UUID
        let paneID: String?
    }

    /// Chrome observes only provider changes, not transcript publications.
    private var paneAgentProviders: [PaneAgentKey: AgentProviderID] = [:]

    /// Provider identity for a pane with a current registered thread route.
    func paneAgentProvider(sessionID: UUID, paneID: Int) -> String? {
        paneAgentProviders[.init(sessionID: sessionID, paneID: String(paneID))]?.rawValue
    }

    struct PaneThread: Equatable {
        let threadID: AgentThreadID
        let binding: AgentTerminalBinding
        let title: String
        let provider: String
        let status: AgentStatus
        let attention: AgentAttention
        let lifecycleEvents: [String]
    }
    private var paneThreads: [PaneAgentKey: PaneThread] = [:]

    func paneThread(sessionID: UUID, paneID: Int?) -> PaneThread? {
        guard isEnabled else { return nil }
        return paneThreads[.init(sessionID: sessionID, paneID: paneID.map(String.init))]
    }

    /// Reverse the same verified, unambiguous route terminal chrome uses.
    func threadProgramStatus(_ thread: AgentThreadSnapshot, programs: ProgramStatusCenter?) -> ProgramStatusEntry? {
        guard isEnabled, let binding = thread.binding,
              let key = AgentThreadTitleStatus.terminalKey(binding),
              let route = paneThread(sessionID: binding.liveSessionID, paneID: key.paneNumber),
              route.threadID == thread.summary.id, route.binding == binding else { return nil }
        return AgentThreadTitleStatus.currentEntry(programs?.terminal(sessionID: binding.liveSessionID, key: key))
    }

    func paneFocus(sessionID: UUID) -> AgentCenterV2SwipePadFocus? { swipePadFocusedLocations[sessionID] }

    func focusedPaneThread(sessionID: UUID) -> PaneThread? {
        guard let focus = swipePadFocusedLocations[sessionID] else { return nil }
        return paneThread(sessionID: sessionID, paneID: focus.paneID)
    }

    private func refreshPaneAgentProviders() {
        var providers: [PaneAgentKey: AgentProviderID] = [:]
        var threads: [PaneAgentKey: PaneThread] = [:]
        var ambiguous = Set<PaneAgentKey>()
        var ambiguousProviders = Set<PaneAgentKey>()
        if isEnabled {
            for (threadID, route) in threadRoutes {
                let binding = route.binding
                guard let snapshot = presentation.threadSnapshots[threadID],
                      snapshot.binding == binding,
                      isSessionRegistrationCurrent(binding.liveSessionID, registrationID: route.registrationID)
                else { continue }
                let key = PaneAgentKey(sessionID: binding.liveSessionID, paneID: binding.paneID)
                if threads[key] != nil { ambiguous.insert(key) }
                if let previous = providers[key], previous != threadID.providerID { ambiguousProviders.insert(key) }
                providers[key] = threadID.providerID
                threads[key] = PaneThread(threadID: threadID, binding: binding,
                    title: snapshot.summary.title, provider: snapshot.summary.providerName,
                    status: AgentStatus(core: snapshot.summary.status), attention: snapshot.summary.attention,
                    lifecycleEvents: snapshot.activity.last {
                        $0.id.hasPrefix("lifecycle-") && ($0.kind == .lifecycle || $0.kind == .permission)
                            && !["Notification", "SubagentStart", "SubagentStop"].contains($0.title)
                    }.map { [$0.title] } ?? [])
            }
        }
        for key in ambiguous { threads[key] = nil }
        for key in ambiguousProviders { providers[key] = nil }
        if paneAgentProviders != providers { paneAgentProviders = providers }
        if paneThreads != threads { paneThreads = threads }
    }

    /// The same live-head request used by the reader's Return to latest.
    private func returnThreadToLatest(_ threadID: AgentThreadID) {
        let replacing = presentationHolds[threadID]?.replacement != nil
        let localScroll = presentation.threadSnapshots[threadID]?.ingestionWindow?.atLiveHead == true
            && presentation.searchLanding?.threadID != threadID && pendingSeekRequests[threadID] == nil
            && !presentation.ingestionCapacityThreads.contains(threadID)
            && presentation.ingestionReadStatuses[threadID]?.isProgress != false
            && !ingestionManualReadThreads.contains(threadID) && ingestionReadRetryTasks[threadID] == nil
        if replacing && localScroll {
            pendingHistoryRequests.remove(threadID)
            pendingFillRequests.remove(threadID)
            pendingLatestRequests.remove(threadID)
            pendingProjectionRefreshes.remove(threadID)
        }
        finishReplacementHold(threadID, shows: true)
        if localScroll {
            readerPlacesGivenUp.remove(threadID)
            readerPlaces.removeValue(forKey: threadID)
            if replacing {
                cancelInitialPrefetch(threadID)
                for host in ingestionHosts.values { host.initialPrefetchStarted.insert(threadID) }
            }
            return
        }
        pendingSeekRequests.removeValue(forKey: threadID)
        readerPlaces.removeValue(forKey: threadID)
        presentation.dropSearchLanding(threadID)
        requestNewerPage(threadID, latest: true)
    }

    /// Re-resolve at tap time; an old chip/menu may outlive a restart in its pane.
    @discardableResult
    func openPaneThread(sessionID: UUID, paneID: Int?) -> Bool {
        guard let thread = paneThread(sessionID: sessionID, paneID: paneID) else { return false }
        presentation.select(thread.threadID)
        presentation.requestLatestOpening(thread.threadID)
        presentation.requestNarrowThreadNavigation(thread.threadID)
        onRevealThread?(thread.threadID)
        Task { @MainActor in
            await openNotificationThread(thread.threadID)
            guard paneThread(sessionID: sessionID, paneID: paneID)?.threadID == thread.threadID else { return }
            returnThreadToLatest(thread.threadID)
        }
        return true
    }

    /// Every terminal of one session with a verified agent, one entry per
    /// pane (nil pane: the raw terminal), for chrome that merges agents with
    /// program status per terminal.
    func boundAgentTerminals(sessionID: UUID) -> [(windowID: Int?, paneID: Int?, needsInput: Bool, unreadCompletion: Bool)] {
        guard isEnabled else { return [] }
        var byPane: [String?: (windowID: Int?, needsInput: Bool, unreadCompletion: Bool)] = [:]
        for thread in boundThreadAttention.values where thread.sessionID == sessionID {
            let previous = byPane[thread.paneID]
            byPane[thread.paneID] = (
                previous?.windowID ?? thread.windowID.flatMap(Int.init),
                (previous?.needsInput ?? false) || thread.needsInput,
                (previous?.unreadCompletion ?? false) || thread.unreadCompletion
            )
        }
        return byPane.map { pane, value in
            (value.windowID, pane.flatMap(Int.init), value.needsInput, value.unreadCompletion)
        }
    }

    /// A bound thread's chrome state, kept per publish from the snapshots
    /// that changed. Chrome observes this rather than every snapshot, so a
    /// transcript publish neither redraws it nor scans inventoried threads.
    private struct BoundThreadAttention: Equatable {
        let sessionID: UUID
        let windowID: String?
        let paneID: String?
        let needsInput: Bool
        let unreadCompletion: Bool
    }
    private var boundThreadAttention: [AgentThreadID: BoundThreadAttention] = [:]

    private func refreshBoundThreadAttention(_ changed: [AgentThreadSnapshot]) {
        guard isEnabled else {
            if !boundThreadAttention.isEmpty { boundThreadAttention.removeAll() }
            return
        }
        for snapshot in changed {
            let attention = snapshot.binding.map { binding in
                BoundThreadAttention(sessionID: binding.liveSessionID, windowID: binding.windowID,
                    paneID: binding.paneID,
                    needsInput: snapshot.summary.attention == .needsYou || snapshot.summary.status == .waitingForInput,
                    unreadCompletion: snapshot.summary.attention == .unreadCompletion)
            }
            if boundThreadAttention[snapshot.summary.id] != attention { boundThreadAttention[snapshot.summary.id] = attention }
        }
        // Changes never report a removed thread (Core migrates identities);
        // the index holds bound threads only, so checking each is cheap.
        let removed = boundThreadAttention.keys.filter { bridge.threadSnapshots[$0] == nil }
        for threadID in removed { boundThreadAttention[threadID] = nil }
    }

    var attentionBadgeCounts: (waiting: Int, finished: Int, working: Int, total: Int) {
        guard isEnabled else { return (0, 0, 0, 0) }
        let counts = liveAttentionCounts
        return (counts.waiting, counts.finished, counts.working, counts.total)
    }

    struct LiveAttentionCounts: Equatable {
        var waiting = 0
        var finished = 0
        var working = 0
        var total = 0
    }

    /// Badges, the attention chip and the background keep-alive count every
    /// live agent. The Agent Center list is the wrong source: its search and
    /// provider filter persist after the user leaves it. Equality-gated, so
    /// chrome observing it redraws only when a count moves.
    private(set) var liveAttentionCounts = LiveAttentionCounts()

    /// Every live thread, unfiltered: the list's rows plus any registered live
    /// route the list's filter hides. Empty while Agent Center is disabled.
    private func liveThreadSummaries() -> [AgentThreadSummary] {
        guard isEnabled else { return [] }
        var seen = Set<AgentThreadID>()
        var summaries = presentation.listSnapshot.threads.filter { seen.insert($0.id).inserted }
        for threadID in threadRoutes.keys where seen.insert(threadID).inserted {
            if let summary = presentation.threadSnapshots[threadID]?.summary { summaries.append(summary) }
        }
        return summaries
    }

    private func refreshLiveAttentionCounts() {
        let summaries = liveThreadSummaries()
        // Core's classifier, so the chip's count matches its jump list.
        let attention = AgentAttentionCounts(threads: summaries)
        let counts = LiveAttentionCounts(
            waiting: attention.needsInput,
            finished: attention.finished,
            working: summaries.count { $0.status == .working },
            total: summaries.count
        )
        if liveAttentionCounts != counts { liveAttentionCounts = counts }
    }

    /// Rows behind the terminal chrome's attention chip. A row targets its
    /// terminal only while the exact binding is still backed by a registered
    /// live route; otherwise it can only be reviewed in Agent Center.
    func attentionEntries() -> [AgentAttentionEntry] {
        AgentAttentionTargets.entries(
            threads: liveThreadSummaries(),
            binding: { presentation.threadSnapshots[$0]?.binding },
            isLive: { threadID, binding in
                guard terminalAdapters[threadID] != nil,
                      let route = threadRoutes[threadID],
                      route.binding == binding
                else { return false }
                return isLiveRouteCurrent(binding, registrationID: route.registrationID)
            }
        )
    }

    /// The attention chip's "open pane": the same exact-binding path as Agent
    /// Center's open pane, which re-proves the agent's process in that pane
    /// before focusing it and only selects an already-live session. Returns
    /// false without moving focus when the pane can no longer be proven.
    func revealAttentionTerminal(threadID: AgentThreadID) async -> Bool {
        guard isEnabled else { return false }
        let binding = presentation.threadSnapshots[threadID]?.binding
        let opened = await openTerminal(threadID: threadID)
        DiagnosticLogStore.appendAgentCenter(
            "attention-jump provider=\(threadID.providerID.rawValue) transport=\(binding?.transport.rawValue ?? "none") result=\(opened ? "revealed" : "unavailable")"
        )
        // Visiting the pane is what marks a completion seen. A pane that
        // already had focus reports no focus change, so re-check it now.
        if opened, let binding { publishSwipePadEvidence(for: binding.liveSessionID) }
        return opened
    }

    /// Shows one attention thread in Agent Center: the chip row's own tap, and
    /// the fallback when its terminal is gone. Never starts a connection.
    func reviewAttentionThread(_ threadID: AgentThreadID) {
        guard isEnabled else { return }
        presentation.select(threadID)
        presentation.requestNarrowThreadNavigation(threadID)
        onRevealThread?(threadID)
    }

    func publishSwipePadEvidence(for sessionID: UUID) {
        guard let focus = swipePadFocusedLocations[sessionID] else {
            swipePadContexts[sessionID]?.publish(nil)
            return
        }
        let focusedPaneID = focus.paneID
        let match = presentation.threadSnapshots.values.first { snapshot in
            snapshot.binding?.liveSessionID == sessionID
                && snapshot.binding?.paneID == focusedPaneID.map(String.init)
        }
        guard let snapshot = match,
              let binding = snapshot.binding,
              let route = threadRoutes[snapshot.summary.id],
              route.binding == binding
        else {
            swipePadContexts[sessionID]?.publish(nil)
            return
        }
        if applicationActive, snapshot.summary.attention == .unreadCompletion {
            Task { @MainActor [weak self] in
                guard let self, self.applicationActive,
                      self.swipePadFocusedLocations[sessionID] == .init(paneID: focusedPaneID),
                      await self.runtime.acknowledgeTerminal(threadID: snapshot.summary.id,
                        binding: binding, observedGeneration: snapshot.deliveryGeneration) else { return }
                await self.invalidateAttentionIfPresent(for: snapshot.summary.id)
                if let recordID = snapshot.messages.last?.recordID {
                    var durable = await self.metadata.metadata(for: snapshot.summary.id) ?? AgentThreadMetadata(threadID: snapshot.summary.id)
                    durable.lastReadRecordID = recordID
                    try? await self.metadata.save(durable)
                }
                await self.bridge.refresh(snapshot.summary.id)
                await self.synchronizePresentation()
                self.publishSwipePadEvidence(for: sessionID)
            }
        }
        let profileName = route.profile.name
        let legacyStatus = AgentStatus(core: snapshot.summary.status)
        let prompt = snapshot.messages.reversed().flatMap(\.blocks).compactMap { block -> AgentPrompt? in
            guard case .actionPrompt(let action) = block else { return nil }
            let options = action.options.enumerated().compactMap { index, option -> AgentPromptOption? in
                let ordinal = index + 1
                return AgentPromptOption(
                    id: ordinal,
                    label: option.label,
                    responseMacro: option.id,
                    isDefault: option.isDefault
                )
            }
            guard !options.isEmpty else { return nil }
            return AgentPrompt(signature: action.token.rawValue, summary: action.title, options: options)
        }.first
        swipePadContext(sessionID: sessionID).publish(
            SwipePadAgentSnapshot(
                agentID: AgentInstanceID(sessionID: sessionID, paneID: focusedPaneID),
                profileID: route.profile.id,
                profileName: profileName,
                status: legacyStatus,
                prompt: legacyStatus == .waitingForInput ? prompt : nil,
                statusChangedAt: snapshot.summary.lastActivity ?? .now,
                detectedAt: snapshot.summary.lastActivity ?? .now,
                providerSessionID: snapshot.summary.id.providerSessionID,
                agentPID: binding.agentPID
            )
        )
    }

    /// Transcript blocks are private, reconstructible cache data. Evict them
    /// at the OS memory-warning boundary while retaining durable metadata and
    /// live bindings.
    func handleMemoryWarning() async {
        guard isEnabled else { return }
        warmSuppressed = true
        pendingSelectedWatch = nil
        returningDetail = nil
        cancelPromptScans()
        cancelTrailingLaunchTargetsRefresh()
        inventoryTasks.values.forEach { $0.cancel() }
        inventoryTasks.removeAll()
        inventoryTaskIDs.removeAll()
        cancelInventoryRetries()
        cancelInitialPrefetches()
        cancelNativeReadRetries()
        closeIngestionHosts(preservingSuspendedHolds: false)
        projectionTasks.values.forEach { $0.cancel() }
        projectionTasks.removeAll()
        if !presentation.loadingTranscriptThreads.isEmpty { presentation.loadingTranscriptThreads.removeAll() }
        projectionTaskIDs.removeAll()
        projectionStages.removeAll()
        pendingProjectionRefreshes.removeAll()
        pendingHistoryRequests.removeAll()
        pendingFillRequests.removeAll()
        pendingLatestRequests.removeAll()
        pendingSeekRequests.removeAll()
        presentation.dropSearchLanding()
        outgoingReceiptLeases.removeAll()
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        presentation.isSearching = false
        // At most 400 short excerpts: the rows a reader is looking at stay.
        // A query typed meanwhile shows its own rows instead.
        let search = bridge.searchSnapshot, generation = searchGeneration
        await runtime.memoryWarning()
        presentedTranscriptPositions.removeAll()
        if searchGeneration == generation { await bridge.applySearch(search) }
        _ = await runtime.takeIngestionEvictions()
        presentation.discardTranscriptLayoutCache()
        for id in bridge.threadSnapshots.keys {
            await bridge.refresh(id, refreshList: false)
        }
        await synchronizePresentation(refreshLaunchSuggestions: false)
    }

    private enum NotificationRouteResult { case routed, retry, discard }

    private func enqueueNotificationRoute(_ route: AppleAgentNotificationRoute) {
        pendingNotificationRoutes.removeAll { $0.token == route.token && $0.generation <= route.generation }
        pendingNotificationRoutes.append(route)
        if pendingNotificationRoutes.count > 8 {
            pendingNotificationRoutes.removeFirst(pendingNotificationRoutes.count - 8)
        }
        guard isEnabled else { return }
        for sessionID in sessionRoutes.keys { scheduleSessionRefresh(sessionID: sessionID) }
        startNotificationRouteRetry()
    }

    func resolvePendingNotificationRoutes() async {
        guard isEnabled, applicationActive, !pendingNotificationRoutes.isEmpty else { return }
        var retained: [AppleAgentNotificationRoute] = []
        for route in pendingNotificationRoutes {
            switch await routeNotification(route) {
            case .routed, .discard: break
            case .retry: retained.append(route)
            }
        }
        pendingNotificationRoutes = retained
    }

    func startNotificationRouteRetry() {
        guard notificationRetryTask == nil,
              AgentCenterV2NotificationRetryPolicy.shouldRun(
                  isEnabled: isEnabled,
                  applicationActive: applicationActive,
                  hasPendingRoute: !pendingNotificationRoutes.isEmpty,
                  hasSessionSource: !sessionRoutes.isEmpty
              )
        else { return }
        notificationRetryGeneration &+= 1
        let generation = notificationRetryGeneration
        notificationRetryTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.notificationRetryGeneration == generation {
                    self.notificationRetryTask = nil
                }
            }
            // Do not discard a cold-start token merely because session restore
            // or remote discovery takes longer than an arbitrary retry window.
            // The queue is bounded and opaque; a later registered owner wakes
            // the loop, and disable clears it at the privacy boundary.
            while true {
                guard !Task.isCancelled,
                      let self,
                      AgentCenterV2NotificationRetryPolicy.shouldRun(
                          isEnabled: self.isEnabled,
                          applicationActive: self.applicationActive,
                          hasPendingRoute: !self.pendingNotificationRoutes.isEmpty,
                          hasSessionSource: !self.sessionRoutes.isEmpty
                      )
                else { return }
                await self.resolvePendingNotificationRoutes()
                guard !self.pendingNotificationRoutes.isEmpty else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func pauseNotificationRouteRetry() {
        notificationRetryGeneration &+= 1
        notificationRetryTask?.cancel()
        notificationRetryTask = nil
    }

    private func routeNotification(_ route: AppleAgentNotificationRoute) async -> NotificationRouteResult {
        guard isEnabled, applicationActive, !Task.isCancelled else { return .retry }
        guard let threadID = await metadata.resolve(route.token) else { return .discard }
        // Runtime delivery counters are intentionally volatile. A process
        // restart rebuilds them from fresh lifecycle frames, so the durable
        // opaque-token fence is the sole cold-start generation authority.
        guard await metadata.notificationGeneration(for: threadID) == route.generation else {
            return .discard
        }
        guard let binding = presentation.threadSnapshots[threadID]?.binding else {
            // A cold tap may arrive before the session owner has rediscovered
            // the canonical thread. Keep only the opaque token and ask every
            // already-owned carrier to refresh; never infer a route from
            // persisted metadata.
            for sessionID in sessionRoutes.keys { scheduleSessionRefresh(sessionID: sessionID) }
            return .retry
        }
        scheduleSessionRefresh(sessionID: binding.liveSessionID)
        try? await Task.sleep(for: .milliseconds(120))
        guard applicationActive, !Task.isCancelled else { return .retry }
        guard presentation.threadSnapshots[threadID]?.binding == binding,
              let route = threadRoutes[threadID],
              route.binding == binding,
              sessionRoutes[binding.liveSessionID]?.source.registrationID == route.registrationID
        else { return .retry }
        guard await currentBindingIsProven(threadID: threadID, binding: binding) else {
            return .retry
        }
        await openNotificationThread(threadID)
        presentation.requestNarrowThreadNavigation(threadID)
        await bridge.select(threadID: threadID)
        await synchronizePresentation()
        onNotificationThreadSelected?(threadID)
        return .routed
    }

    private func acknowledgeVisibleNewest(threadID: AgentThreadID, recordID: String, generation: UInt64) async {
        guard presentation.selectedThreadID == threadID,
              presentation.threadSnapshots[threadID]?.messages.last?.recordID == recordID,
              // The tail reports visibility on every scroll frame.
              await runtime.needsAcknowledgement(threadID: threadID, visibleRecordID: recordID)
        else { return }
        let pendingEvent: AgentAttentionEvent? = if let token = try? await metadata.routeToken(for: threadID) {
            await runtime.attentionEvent(for: threadID, routeToken: token)
        } else {
            nil
        }
        guard generation == visibilityGeneration, isDisplayingThread(threadID), presentation.selectedThreadID == threadID else { return }
        await bridge.acknowledge(threadID: threadID, visibleRecordID: recordID)
        var durable = await metadata.metadata(for: threadID) ?? AgentThreadMetadata(threadID: threadID)
        durable.lastReadRecordID = recordID
        try? await metadata.save(durable)
        if let pendingEvent {
            notifications.invalidate(pendingEvent)
            try? await metadata.saveNotificationGeneration(
                pendingEvent.deliveryGeneration &+ 1,
                for: threadID
            )
        }
        await synchronizePresentation()
    }

    /// A finish is read once the reader sees the thread's live end, whether or
    /// not it produced a record. Core fences the read to the epoch on screen.
    private func acknowledgeVisibleCompletion(threadID: AgentThreadID, attentionEpoch: UInt64) async {
        guard presentation.selectedThreadID == threadID,
              await bridge.acknowledgeCompletion(threadID: threadID, observedEpoch: attentionEpoch)
        else { return }
        await invalidateAttentionIfPresent(for: threadID)
        await synchronizePresentation()
    }

    private func answer(threadID: AgentThreadID, token: AgentActionToken, goal: AgentPromptAnswerGoal) async {
        guard !presentation.answeringPromptThreads.contains(threadID) else { return }
        presentation.answeringPromptThreads.insert(threadID)
        defer { presentation.answeringPromptThreads.remove(threadID) }
        guard let snapshot = presentation.threadSnapshots[threadID],
              let binding = snapshot.binding,
              binding.capabilities.contains(.promptAnswer),
              let terminal = terminalAdapters[threadID],
              let prompt = latestPrompt(in: snapshot), prompt.token == token
        else {
            presentation.reportUnavailable(String(localized: "This prompt is no longer available on its original terminal."))
            return
        }
        do {
            let inspection = try await terminal.inspect(binding: binding)
            let screen = await bridge.answerScreen(inspection, threadID: threadID)
            let optionID: String
            switch goal.kind {
            case .option: optionID = goal.optionID ?? ""
            case .text: optionID = prompt.options.first(where: { $0.acceptsText == true })?.id ?? "text"
            case .control: optionID = goal.control?.rawValue ?? ""
            }
            guard let signature = screen?.signature,
                  token == AgentPromptGrammar.actionToken(for: signature),
                  goal.isValid,
                  let request = AgentPromptAnswerRequest(
                    threadID: threadID,
                    binding: binding,
                    actionToken: token,
                    expectedSignature: signature,
                    optionID: optionID,
                    text: goal.text,
                    control: goal.control
                  )
            else {
                presentation.reportActionError(.stalePrompt)
                return
            }
            handle(await bridge.answer(request, observation: inspection.observation, terminal: terminal), promptAnswer: true)
        } catch {
            presentation.reportActionError((error as? AgentActionError) ?? .unavailable, promptAnswer: true)
        }
    }

    private func send(_ composer: AgentCenterV2PresentationModel.ComposerSend) async {
        finishReplacementHold(composer.threadID, shows: true)
        let threadID = composer.threadID, text = composer.text
        guard presentation.threadSnapshots[threadID]?.conversationEnded != true else {
            presentation.documentReviewNotWritten(composer.id)
            presentation.completeChangesetSend(composer, result: .failure(.unavailable))
            presentation.reportConversationEnded()
            return
        }
        guard let binding = presentation.threadSnapshots[threadID]?.binding,
              binding.capabilities.contains(.send),
              let terminal = terminalAdapters[threadID],
              let request = AgentTextSendRequest(
                threadID: threadID,
                binding: binding,
                text: text,
                queueWhenWorking: composer.queueWhenWorking,
                composerVerification: composer.composerVerification
              )
        else {
            presentation.documentReviewNotWritten(composer.id)
            presentation.completeChangesetSend(composer, result: .failure(.unavailable))
            presentation.reportUnavailable(String(localized: "Sending is unavailable because this terminal is no longer live."))
            return
        }
        let isChangesetSend = presentation.isChangesetSend(composer)
        var notSent: (refusal: AppleAgentSendNotWritten, draft: AgentCenterV2PresentationModel.NotSentDraft)?
        // Disabling purges drafts; a refusal that lands afterwards must not
        // put the message back.
        let generation = enablementGeneration
        var clearedDraft = false
        let result = await bridge.submit(request, terminal: terminal, requestedAt: composer.requestedAt, prepareReceipt: { [self] lease in
            try await prepareOutgoingReceipt(lease)
            try await presentation.associateDocumentReview(composer.id, outgoingID: lease.token)
        }, onAccepted: { [self] in
            if presentation.draftBinding(for: threadID) == composer.draftToReplace {
                presentation.setDraft(composer.replacementDraft, for: threadID)
                clearedDraft = true
            }
            // Publish the optimistic bubble before sending, but don't wait for
            // unrelated remote launch-directory suggestions on every session.
            await synchronizePresentation(refreshLaunchSuggestions: false)
        }, onNotSent: { [self] refusal in
            presentation.documentReviewNotWritten(composer.id)
            guard isEnabled, generation == enablementGeneration, !isChangesetSend else { return }
            // Nothing was typed, so hand the text back. Anything typed or
            // attached during the readiness wait stays below it.
            notSent = (refusal, presentation.returnUnsentText(text, for: threadID, boxWasCleared: clearedDraft))
            await synchronizePresentation(refreshLaunchSuggestions: false)
        })
        presentation.completeChangesetSend(composer, result: result)
        guard isEnabled, generation == enablementGeneration else { return }
        if let notSent {
            let providerName: String? = switch threadID.providerID {
            case .claude: "Claude"
            case .codex: "Codex"
            default: nil
            }
            presentation.reportNotSent(notSent.refusal.error, reason: notSent.refusal.reason, providerName: providerName, draft: notSent.draft)
            presentation.offerSendAnyway(for: composer, refusal: notSent.refusal, draft: notSent.draft)
        } else if case .failure(.unavailable) = result,
                  await runtime.snapshot(for: threadID)?.conversationEnded == true {
            presentation.reportConversationEnded()
        } else {
            handle(result)
        }
    }

    private func interrupt(threadID: AgentThreadID) async {
        guard let binding = presentation.threadSnapshots[threadID]?.binding,
              binding.capabilities.contains(.interrupt),
              let terminal = terminalAdapters[threadID]
        else {
            presentation.reportUnavailable(String(localized: "Interrupt is unavailable because this terminal is no longer live."))
            return
        }
        handle(await bridge.interrupt(threadID: threadID, binding: binding, terminal: terminal))
    }

    @discardableResult
    private func openTerminal(threadID: AgentThreadID) async -> Bool {
        guard let binding = presentation.threadSnapshots[threadID]?.binding,
              let terminal = terminalAdapters[threadID]
        else {
            presentation.reportUnavailable(String(localized: "The original terminal is unavailable."))
            return false
        }
        do {
            try await terminal.openTerminal(binding: binding)
            onOpenExactTerminal?(binding)
            return true
        } catch {
            presentation.reportActionError((error as? AgentActionError) ?? .unavailable)
            return false
        }
    }

    private func beginDictation(for threadID: AgentThreadID) async {
        guard let speech else {
            presentation.reportUnavailable(String(localized: "Dictation is unavailable in this app context."))
            return
        }
        switch await speech.begin(for: threadID, applyDraft: { [weak self] id, text in
            self?.presentation.setDraft(text, for: id)
        }) {
        case .listening: break
        case .unavailable: presentation.reportUnavailable(String(localized: "On-device dictation is unavailable."))
        case .busy: presentation.reportUnavailable(String(localized: "Dictation is already in use."))
        }
    }

    private func launch(_ intent: AgentLaunchIntent) async {
        let matchingBindings = presentation.threadSnapshots.values.compactMap(\.binding).filter {
            $0.liveSessionID == intent.liveSessionID
                && $0.hasCurrentTmuxTarget
                && $0.capabilities.contains(.send)
        }
        let binding: AgentTerminalBinding?
        switch intent.placement {
        case .newWindow:
            binding = matchingBindings.first
        case .split(let windowID, let paneID, _):
            binding = matchingBindings.first {
                $0.windowID == windowID && (paneID == nil || $0.paneID == paneID)
            }
        }
        guard let binding,
              let session = sessionRoutes[intent.liveSessionID],
              session.source.supportsTmuxLaunch(),
              threadRoutes.values.contains(where: {
                  $0.registrationID == session.source.registrationID && $0.binding == binding
              })
        else {
            presentation.reportUnavailable(String(localized: "That tmux session is no longer connected. Choose another session to launch in."))
            return
        }
        let registrationID = session.source.registrationID
        guard isLiveRouteCurrent(binding, registrationID: registrationID) else {
            presentation.reportActionError(.staleBinding)
            return
        }
        guard let directoryAnchor = validatedLaunchDirectories[intent.liveSessionID]?[intent.workingDirectory.value],
              let directoryRoute = threadRoutes.values.first(where: {
                  $0.registrationID == session.source.registrationID && $0.binding == directoryAnchor
              }),
              let directorySource = session.source.validatedRemoteDirectories,
              let freshDirectoryTarget = await session.source.inspect(directoryRoute.location),
              isLiveRouteCurrent(binding, registrationID: registrationID),
              isLiveRouteCurrent(directoryAnchor, registrationID: registrationID),
              target(freshDirectoryTarget, stillMatches: directoryRoute.profile, binding: directoryAnchor),
              (await directorySource(directoryAnchor)).contains(intent.workingDirectory.value)
        else {
            presentation.reportUnavailable(String(localized: "Choose a current directory from a live tmux pane before launching."))
            return
        }
        guard isLiveRouteCurrent(binding, registrationID: registrationID) else {
            presentation.reportActionError(.staleBinding)
            return
        }
        if case .fork(let source, _) = intent.kind {
            guard let sourceSnapshot = presentation.threadSnapshots[source.threadID],
                  let sourceBinding = sourceSnapshot.binding,
                  sourceBinding.liveSessionID == intent.liveSessionID,
                  sourceBinding.hasCurrentTmuxTarget,
                  sourceBinding.capabilities.contains(.send),
                  source.threadID.providerID == intent.providerID,
                  AgentProviderRegistry.builtIn.manifest(for: intent.providerID)?.actions.contains(.fork) == true
            else {
                presentation.reportUnavailable(String(localized: "Forking requires the original agent provider and its connected tmux pane."))
                return
            }
        }
        let validator = AgentLaunchValidator(registry: .builtIn)
        switch validator.plan(intent, binding: binding) {
        case .failure(let error):
            presentation.reportActionError(error)
        case .success(let plan):
            do {
                let existingIDs = Set(presentation.listSnapshot.threads.map(\.id))
                let receipt: AgentLaunchReceipt
                guard isLiveRouteCurrent(binding, registrationID: registrationID) else {
                    throw AgentActionError.staleBinding
                }
                if let launchAgent = session.source.launchAgent {
                    receipt = try await launchAgent(plan)
                } else if let launchPort {
                    receipt = try await launchPort.execute(plan)
                } else {
                    throw AgentActionError.unavailable
                }
                guard receipt.verifies(plan) else {
                    throw AgentActionError.verificationFailed
                }
                guard isLiveRouteCurrent(binding, registrationID: registrationID) else {
                    throw AgentActionError.staleBinding
                }
                guard let child = await awaitLaunchedThread(
                    intent: intent,
                    receipt: receipt,
                    excluding: existingIDs,
                    registrationID: registrationID
                ) else {
                    presentation.reportUnavailable(
                        String(localized: "The tmux pane or window was created, but Tessera could not find the new agent. Check the new pane.")
                    )
                    return
                }
                let placement: String = switch intent.placement {
                case .newWindow: "tmux window"
                case .split(_, _, let axis): axis == .right ? "tmux split right" : "tmux split down"
                }
                let parent: AgentThreadID?
                let sourceTurn: String?
                let sourceRecord: String?
                switch intent.kind {
                case .spawn:
                    parent = nil
                    sourceTurn = nil
                    sourceRecord = nil
                case .fork(let source, _):
                    parent = source.threadID
                    sourceTurn = source.turnID
                    sourceRecord = source.recordID
                }
                let lineage = AgentThreadLineage(
                    parentThreadID: parent,
                    sourceTurnID: sourceTurn,
                    sourceRecordID: sourceRecord,
                    creationReceipt: .init(
                        receiptID: receipt.value,
                        createdAt: .now,
                        placement: placement
                    )
                )
                // The acknowledged tmux child remains usable even if the
                // optional local lineage write fails. Select it first, then
                // surface a truthful metadata warning without recasting a
                // successful launch as an unavailable action.
                presentation.launchMode = nil
                guard isEnabled,
                      sessionRoutes[intent.liveSessionID]?.source.registrationID == registrationID
                else { return }
                presentation.select(child)
                await synchronizePresentation()
                do {
                    try await metadata.saveLineage(lineage, for: child)
                    await runtime.setLineage(lineage, for: child)
                    if let parent {
                        var parentLineage = await metadata.lineage(for: parent) ?? .init()
                        if !parentLineage.childThreadIDs.contains(child) {
                            parentLineage.childThreadIDs.append(child)
                        }
                        try await metadata.saveLineage(parentLineage, for: parent)
                        await runtime.setLineage(parentLineage, for: parent)
                    }
                } catch {
                    presentation.reportUnavailable(
                        String(localized: "The agent launched successfully, but Tessera could not save its launch details.")
                    )
                }
                await synchronizePresentation()
            } catch let error as AgentActionError {
                presentation.reportActionError(error)
            } catch {
                presentation.reportActionError(.unavailable)
            }
        }
    }

    private func awaitLaunchedThread(
        intent: AgentLaunchIntent,
        receipt: AgentLaunchReceipt,
        excluding existingIDs: Set<AgentThreadID>,
        registrationID: UUID
    ) async -> AgentThreadID? {
        // A launch is not attributed from timing or title. The acknowledged
        // receipt must identify the exact tmux pane/window; the child must
        // then independently arrive through lifecycle with the requested
        // provider and its canonical provider-session identity before it can
        // inherit local lineage.
        guard let receiptPaneID = receipt.paneID.map(Self.normalizedPaneID),
              let receiptWindowID = receipt.windowID.map(Self.normalizedWindowID)
        else { return nil }
        for _ in 0..<80 {
            guard isEnabled,
                  sessionRoutes[intent.liveSessionID]?.source.registrationID == registrationID,
                  !Task.isCancelled
            else { return nil }
            scheduleSessionRefresh(sessionID: intent.liveSessionID)
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return nil }
            guard isEnabled,
                  sessionRoutes[intent.liveSessionID]?.source.registrationID == registrationID,
                  !Task.isCancelled
            else { return nil }
            await synchronizePresentation()
            if let child = presentation.listSnapshot.threads.first(where: { summary in
                !existingIDs.contains(summary.id)
                    && summary.id.providerID == intent.providerID
                    && presentation.threadSnapshots[summary.id]?.binding?.liveSessionID == intent.liveSessionID
                    && presentation.threadSnapshots[summary.id]?.binding?.paneID == receiptPaneID
                    && presentation.threadSnapshots[summary.id]?.binding?.windowID == receiptWindowID
            })?.id {
                return child
            }
        }
        return nil
    }

    private static func normalizedPaneID(_ value: String) -> String {
        value.hasPrefix("%") ? String(value.dropFirst()) : value
    }

    private static func normalizedWindowID(_ value: String) -> String {
        value.hasPrefix("@") ? String(value.dropFirst()) : value
    }

    private func handle(_ result: Result<Void, AgentActionError>, promptAnswer: Bool = false) {
        if case .failure(let error) = result { presentation.reportActionError(error, promptAnswer: promptAnswer) }
    }

    /// Re-runs the current query when a connected source finishes inventory.
    /// Kept coordinator-owned so the projector cannot mutate search state
    /// without the active-surface and generation checks below.
    func scheduleSearch(query: String) {
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchUnfinished = !trimmed.isEmpty
        guard isEnabled, applicationActive, hasSurfaceDemand else {
            searchTask = nil
            presentation.isSearching = false
            return
        }
        presentation.isSearching = !trimmed.isEmpty
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.searchGeneration == generation {
                    self.searchTask = nil
                    self.presentation.isSearching = false
                }
            }
            await self.bridge.setFilter(.init(query: query))
            let loaded = await self.bridge.loadedMatches(query: query)
            guard !Task.isCancelled, self.searchGeneration == generation else { return }
            // A new query replaces the last one's rows at once with what the
            // loaded messages match; the same query run again keeps its rows
            // until it ends.
            if trimmed != self.presentedSearchQuery {
                self.presentedSearchQuery = trimmed
                await self.bridge.applySearch(loaded)
                self.presentation.searchSnapshot = self.bridge.searchSnapshot
            }
            // Hosts are searched once typing pauses: each keystroke's search
            // would otherwise queue on the hosts ahead of transcript reads.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled,
                  self.isEnabled,
                  self.applicationActive,
                  self.searchGeneration == generation,
                  self.hasSurfaceDemand
            else { return }
            await self.searchConnectedSources(query: query, generation: generation, loaded: loaded.results)
            guard !Task.isCancelled, self.searchGeneration == generation else { return }
            await self.synchronizePresentation()
        }
    }

    private func latestPrompt(in snapshot: AgentThreadSnapshot) -> AgentActionPrompt? {
        snapshot.messages.reversed().flatMap(\.blocks).compactMap { block in
            if case .actionPrompt(let prompt) = block { return prompt }
            return nil
        }.first
    }

    func synchronizePresentation(refreshLaunchSuggestions: Bool = true, expectedEnablementGeneration: UInt64? = nil) async {
        await consumeIngestionEvictions()
        let started = Date()
        defer { performanceDiagnostics.record("publish", since: started) }
        await bridge.refreshList()
        if let expectedEnablementGeneration {
            guard isEnabled, enablementGeneration == expectedEnablementGeneration else { return }
        }
        let applyStarted = Date()
        var changed = bridge.takePresentationChanges()
        if !presentationHolds.isEmpty { changed.removeAll { presentationHolds[$0.summary.id] != nil } }
        let removals = bridge.takePresentationRemovals()
        for id in removals.removed {
            finishReplacementHold(id, shows: false)
            presentedTranscriptPositions.removeValue(forKey: id)
            readerPlaces.removeValue(forKey: id)
            readerPlacesGivenUp.remove(id)
        }
        reportArtifactEdits(changed)
        if !bridge.listSnapshot.threads.isEmpty || !bridge.listSnapshot.candidates.isEmpty {
            hasDiscoveredAgent = true
        }
        performanceDiagnostics.recordCount("publishChanged", value: changed.count)
        let presentationApplyStarted = Date()
        presentation.apply(list: bridge.listSnapshot, changed: changed, removed: removals.removed,
                           successors: removals.successors)
        performanceDiagnostics.record("publishApply", since: presentationApplyStarted)
        for snapshot in bridge.threadSnapshots.values where snapshot.summary.livePromptWatch == true {
            startLivePromptWatch(snapshot.summary.id)
        }
        for threadID in ingestionOpenDetails where isDisplayingThread(threadID) { startLivePromptWatch(threadID) }
        if presentation.searchSnapshot != bridge.searchSnapshot { presentation.searchSnapshot = bridge.searchSnapshot }
        refreshBoundThreadAttention(changed)
        refreshPaneAgentProviders()
        performanceDiagnostics.record("publishSync", since: applyStarted)
        if let restoredSelection,
           bridge.listSnapshot.threads.contains(where: { $0.id == restoredSelection }) {
            presentation.selectedThreadID = restoredSelection
            await bridge.select(threadID: restoredSelection)
            self.restoredSelection = nil
        }
        refreshLiveAttentionCounts()
        await persistCompletionReads(changed)
        if refreshLaunchSuggestions { await refreshLaunchTargets() }
    }

    private func consumeIngestionEvictions() async {
        let evicted = await runtime.takeIngestionEvictions()
        for id in evicted {
            // A queued eviction names the discarded cache window, never a
            // later bootstrap. Held rows and their positions may be the only
            // copy on screen; cache eviction cannot retire that protection.
            guard await runtime.ingestionWindowSnapshot(for: id) == nil else { continue }
            for host in ingestionHosts.values where host.bootstrapped.contains(id) { host.evictedWindows.insert(id) }
            if presentationHolds[id]?.replacement != nil { continue }
            presentedTranscriptPositions.removeValue(forKey: id)
            await bridge.refresh(id, refreshList: false)
        }
        if !evicted.isEmpty { scheduleNativeInterests() }
    }

    func suspendReplacementForBootstrap(_ threadID: AgentThreadID) {
        if presentationHolds[threadID] == nil { beginReplacementHold(threadID) }
        guard var hold = presentationHolds[threadID], hold.replacement != nil else { return }
        // Keep one gate through asynchronous resync setup. Only the successor
        // bootstrap replaces its token; retired reads cannot drive this hold.
        hold.suspended = true
        hold.suspendedForInvisibility = !hasSurfaceDemand || !applicationActive
        presentationHolds[threadID] = hold
        // Resync keeps its running bound; genuine suspension removes the timer.
        if presentationHoldDeadlines[threadID] == nil { armReplacementDeadline(threadID, token: hold.token) }
    }

    /// Ends a held read (see `presentationHolds`), unless a later read holds
    /// the thread now. What it applied `shows` in this same turn, so the
    /// read's end decides on the rows the detail shows; the next publish
    /// finishes the rest of its bookkeeping. Otherwise the rows before stay
    /// until the thread changes again.
    func releasePresentationHold(_ threadID: AgentThreadID, _ token: UUID, shows: Bool) {
        guard let hold = presentationHolds[threadID], hold.token == token else { return }
        // A close racing an apply already past Core may still publish after
        // this gate is removed. No suppression survives the hold's lifetime.
        presentationHolds.removeValue(forKey: threadID)
        presentationHoldDeadlines.removeValue(forKey: threadID)?.cancel()
        presentationHoldDeadlineDueTimes.removeValue(forKey: threadID)
        guard shows, let snapshot = bridge.threadSnapshots[threadID] else { return }
        if snapshot.messages.isEmpty { presentedTranscriptPositions.removeValue(forKey: threadID) }
        else { presentedTranscriptPositions[threadID] = hold.positions }
        reportArtifactEdits([snapshot])
        presentation.apply(thread: snapshot)
        bridge.notePresentationChange(threadID)
        Task { [weak self] in await self?.synchronizePresentation(refreshLaunchSuggestions: false) }
    }

    func endReplacementHold(_ threadID: AgentThreadID, token: UUID, shows: Bool, includingSuspended: Bool = false) {
        guard let hold = presentationHolds[threadID], hold.token == token, hold.replacement != nil,
              includingSuspended || !hold.suspended,
              !shows || (hasSurfaceDemand && applicationActive) else { return }
        releasePresentationHold(threadID, token, shows: shows)
        // A surviving refill still owns this bootstrap's ordinary budget.
        if initialPrefetchTasks[threadID] == nil {
            for host in ingestionHosts.values { host.initialPrefetchStarted.remove(threadID) }
        }
        scheduleNativeInterests()
        if shows { Task { @MainActor [weak self] in self?.drainReplacementNavigation(threadID) } }
    }

    func protectInterruptedReplacement(_ threadID: AgentThreadID, token: UUID, includingSuspended: Bool = false) {
        guard let hold = presentationHolds[threadID], hold.token == token, hold.replacement != nil,
              !hold.suspendedForInvisibility, !hold.protectingDiscardedProjection,
              includingSuspended || !hold.suspended,
              hasSurfaceDemand, applicationActive else { return }
        let due = presentationHoldDeadlineDueTimes[threadID]
        let protection = UUID()
        var kept = AppleTranscriptPresentationHold(token: protection, ownerTaskID: nil,
            replacement: hold.replacement, positions: hold.positions)
        kept.suspended = true
        kept.protectingDiscardedProjection = true
        // Retire the read's token atomically, retaining the original deadline.
        // Metadata-only refreshes must not publish its discarded staging.
        presentationHolds[threadID] = kept
        for host in ingestionHosts.values where host.threads[threadID] != nil { host.bootstrapped.remove(threadID) }
        armReplacementDeadline(threadID, token: protection, due: due)
        scheduleNativeInterests()
    }

    func endInterruptedReplacementRead(_ threadID: AgentThreadID, taskID: UUID, protectedToken: UUID?) {
        guard projectionTaskIDs[threadID] == taskID else { return }
        if let hold = presentationHolds[threadID], hold.ownerTaskID == taskID, !hold.suspendedForInvisibility {
            protectInterruptedReplacement(threadID, token: hold.token, includingSuspended: true)
        }
        if let protectedToken, let hold = presentationHolds[threadID], hold.token == protectedToken, !hold.suspendedForInvisibility {
            protectInterruptedReplacement(threadID, token: protectedToken, includingSuspended: true)
        }
    }

    // Synchronous user/connection events take ownership of the current token.
    // Task cleanup must instead pass the token captured by that task.
    func finishReplacementHold(_ threadID: AgentThreadID, shows: Bool) {
        guard let hold = presentationHolds[threadID], hold.replacement != nil else { return }
        endReplacementHold(threadID, token: hold.token, shows: shows, includingSuspended: true)
    }

    func drainReplacementNavigation(_ threadID: AgentThreadID) {
        guard presentation.selectedThreadID == threadID,
              projectionTasks[threadID] == nil, initialPrefetchTasks[threadID] == nil,
              outgoingReceiptLeases[threadID] == nil, presentation.pendingSends[threadID] == nil else { return }
        if pendingHistoryRequests.remove(threadID) != nil { requestOlderPage(threadID) }
    }

    @discardableResult
    func beginReplacementHold(_ threadID: AgentThreadID, connection: AppleAgentIngestionConnection? = nil) -> UUID? {
        let taskID = projectionTaskIDs[threadID]
        guard presentation.searchLanding?.threadID != threadID,
              presentationHolds[threadID] == nil || presentationHolds[threadID]?.suspended == true,
              presentation.pendingSends[threadID] == nil, outgoingReceiptLeases[threadID] == nil,
              presentation.selectedThreadID == threadID || ingestionOpenDetails.contains(threadID),
              !Task.isCancelled, connection?.isClosed != true,
              let shown = presentation.threadSnapshots[threadID], shown.ingestionWindow != nil,
              let positions = presentedTranscriptPositions[threadID], let source = positions.source,
              let firstID = visibleTranscriptBounds[threadID]?.first ?? shown.messages.first?.recordID,
              let lastID = shown.messages.last?.recordID,
              let first = positions.position(of: firstID), let last = positions.position(of: lastID)
        else { return nil }
        // A successor can own the gate without extending the visible wait.
        let inheritedDue = presentationHolds[threadID]?.suspended == true && presentationHoldDeadlines[threadID] != nil
            ? presentationHoldDeadlineDueTimes[threadID] : nil
        let token = UUID()
        presentationHolds[threadID] = .init(token: token, ownerTaskID: taskID,
            replacement: .init(source: source, first: first, last: last,
                pageBudget: connection?.maxWindowSegments ?? 4, firstRecordID: firstID), positions: positions)
        armReplacementDeadline(threadID, token: token, due: inheritedDue)
        return token
    }

    private func armReplacementDeadline(_ threadID: AgentThreadID, token: UUID, due: ContinuousClock.Instant? = nil) {
        guard hasSurfaceDemand, applicationActive else { return }
        presentationHoldDeadlines.removeValue(forKey: threadID)?.cancel()
        presentationHoldDeadlineDueTimes.removeValue(forKey: threadID)
        let due = due ?? ContinuousClock.now.advanced(by: .milliseconds(AgentTranscriptReplacement.deadlineMilliseconds))
        presentationHoldDeadlineDueTimes[threadID] = due
        presentationHoldDeadlines[threadID] = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: due) } catch { return }
            guard !Task.isCancelled, let self else { return }
            // A spent timer bounds nothing, even if publication is now hidden.
            self.presentationHoldDeadlines.removeValue(forKey: threadID)
            self.presentationHoldDeadlineDueTimes.removeValue(forKey: threadID)
            self.endReplacementHold(threadID, token: token, shows: true, includingSuspended: true)
        }
    }

    private func reportArtifactEdits(_ changed: [AgentThreadSnapshot]) {
        for snapshot in changed {
            let previous = presentation.threadSnapshots[snapshot.summary.id]
            if previous?.summary.status == .working && snapshot.summary.status != .working {
                onChangesetAgentTurnEnded?(snapshot.summary.id.hostID)
            }
            let messages = Dictionary((previous?.messages ?? []).map { ($0.recordID, $0) }, uniquingKeysWith: { _, b in b })
            var reported = Set<String>()
            var editTimes: [String: Date] = [:]
            var unknownEditTimes = Set<String>()
            let edits = Dictionary(snapshot.changes.edits.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            for message in snapshot.messages {
                let oldBlocks = messages[message.recordID]?.blocks ?? []
                for (index, block) in message.blocks.enumerated() {
                    // Projected snapshots have no authoritative cwd for relative paths.
                    guard case let .edit(path?, _) = block,
                          path.hasPrefix("/"), !path.contains("\0"),
                          (index >= oldBlocks.count || oldBlocks[index] != block) else { continue }
                    reported.insert(path)
                    if let time = edits[message.recordID]?.editedAt ?? message.displayTime {
                        editTimes[path] = max(editTimes[path] ?? time, time)
                    } else {
                        unknownEditTimes.insert(path)
                    }
                }
            }
            for path in reported {
                // An undated edit must still invalidate bytes beside dated history.
                let editedAt = unknownEditTimes.contains(path) ? nil : editTimes[path]
                onAgentEditObserved?(snapshot.summary.id.hostID, path, editedAt.map { Int64($0.timeIntervalSince1970 * 1_000) })
            }
        }
    }

    /// Persists Core's content-free completion identities, so a relaunch
    /// neither resurrects a finish already read nor loses one still unread.
    /// Only snapshots that changed can carry new keys, so a publish checks
    /// those (plus pending retries) rather than every stored session.
    private func persistCompletionReads(_ changed: [AgentThreadSnapshot]) async {
        guard isEnabled else { completionSweepPending = true; return }
        var threadIDs = completionRetries
        completionRetries.removeAll()
        if completionSweepPending {
            completionSweepPending = false
            threadIDs.formUnion(bridge.threadSnapshots.keys)
        } else {
            threadIDs.formUnion(changed.map(\.summary.id))
        }
        for threadID in threadIDs {
            // Read at write time: an overlapping publish may already have
            // persisted newer keys while this loop was suspended.
            guard isEnabled, let snapshot = bridge.threadSnapshots[threadID] else { continue }
            let keys = CompletionKeys(unread: snapshot.unreadCompletionKey, acknowledged: snapshot.acknowledgedCompletionKey)
            guard persistedCompletionKeys[threadID] != keys else { continue }
            persistedCompletionKeys[threadID] = keys
            do { try await metadata.saveCompletion(unread: keys.unread, acknowledged: keys.acknowledged, for: threadID) }
            catch {
                if persistedCompletionKeys[threadID] == keys { persistedCompletionKeys[threadID] = nil }
                completionRetries.insert(threadID)
            }
        }
    }

    private func persistViewMetadata(
        grouping: AgentListGrouping? = nil,
        lastSelectedThreadID: AgentThreadID? = nil,
        showSystemEvents: Bool? = nil
    ) async {
        let existing = await metadata.viewMetadata()
        let view = AppleAgentViewMetadata(
            grouping: grouping ?? existing.grouping,
            providerIDs: existing.providerIDs,
            lastSelectedThreadID: lastSelectedThreadID ?? presentation.selectedThreadID,
            showSystemEvents: showSystemEvents ?? existing.showSystemEvents
        )
        try? await metadata.saveViewMetadata(view)
    }

    private func refreshLaunchTargets() async {
        // Output discoveries can complete many times per second. These
        // read-only directory probes are launch suggestions, not authority:
        // launch revalidates its exact binding/path independently.
        // One asked for meanwhile is deferred, not dropped: an idle thread
        // may publish nothing more, and its Files would stay on the home
        // directory instead of the agent's cwd (G-02).
        guard isEnabled, applicationActive, hasSurfaceDemand, pendingSelectedWatch == nil else { return }
        guard !launchTargetsRefreshing, Date() >= launchTargetsRefreshAfter else {
            scheduleTrailingLaunchTargetsRefresh()
            return
        }
        launchTargetsTrailingRefresh?.cancel()
        launchTargetsTrailingRefresh = nil
        let started = Date()
        let generation = enablementGeneration
        let visibility = visibilityGeneration
        launchTargetsRefreshing = true
        defer {
            launchTargetsRefreshing = false
            launchTargetsRefreshAfter = Date().addingTimeInterval(Self.launchTargetsRefreshInterval)
            performanceDiagnostics.record("launchDirectories", since: started)
        }
        var targets: [AgentCenterV2PresentationModel.LaunchTarget] = []
        var directoryAnchors: [UUID: [String: AgentTerminalBinding]] = [:]
        var filesDirectories: [AgentThreadID: AgentCenterV2PresentationModel.ThreadFilesDirectory] = [:]
        var probes = 0, emptyProbes = 0
        for session in sessionRoutes.values {
            guard session.source.launchAgent != nil,
                  session.source.supportsTmuxLaunch(),
                  let directorySource = session.source.validatedRemoteDirectories
            else { continue }
            let routes = threadRoutes.values.filter {
                $0.registrationID == session.source.registrationID
                    && $0.binding.hasCurrentTmuxTarget
                    && $0.binding.capabilities.contains(.send)
            }.sorted { lhs, rhs in
                let lhsWindow = lhs.binding.windowID ?? ""
                let rhsWindow = rhs.binding.windowID ?? ""
                if lhsWindow != rhsWindow { return lhsWindow < rhsWindow }
                return (lhs.binding.paneID ?? "") < (rhs.binding.paneID ?? "")
            }
            guard !routes.isEmpty else { continue }

            var directories: [String: AgentTerminalBinding] = [:]
            for route in routes {
                let discovered = await directorySource(route.binding)
                probes += 1
                // Disabled meanwhile: cleanup already ran, and nothing here
                // may publish or probe after it.
                guard generation == enablementGeneration, isEnabled, visibility == visibilityGeneration,
                      applicationActive, hasSurfaceDemand else { return }
                // The source may have been replaced while its control request
                // was in flight. Keep no directory from a stale owner.
                guard sessionRoutes[session.source.sessionID]?.source.registrationID == session.source.registrationID else {
                    break
                }
                for directory in discovered where AgentRemotePath(directory) != nil {
                    if directories[directory] == nil { directories[directory] = route.binding }
                }
                if !discovered.contains(where: { $0.hasPrefix("/") && AgentRemotePath($0) != nil }) { emptyProbes += 1 }
                if let path = discovered.first(where: { $0.hasPrefix("/") && AgentRemotePath($0) != nil }) {
                    for (id, current) in threadRoutes
                    where current.registrationID == route.registrationID && current.binding == route.binding {
                        filesDirectories[id] = .init(binding: route.binding, path: path)
                    }
                }
            }
            guard !directories.isEmpty else { continue }
            directoryAnchors[session.source.sessionID] = directories
            let windows = Dictionary(grouping: routes, by: { $0.binding.windowID ?? "" })
                .filter { !$0.key.isEmpty }
                .map { windowID, windowRoutes in
                    AgentCenterV2PresentationModel.LaunchTarget.Window(
                        id: windowID,
                        title: windowRoutes.first?.location.windowName ?? "Window \(windowID)",
                        paneIDs: windowRoutes.compactMap(\.binding.paneID)
                    )
                }
                .sorted { $0.id < $1.id }
            let summary = presentation.threadSnapshots.values.first {
                $0.binding?.liveSessionID == session.source.sessionID
            }?.summary
            let providers = AgentProviderRegistry.builtIn.allManifests
                .filter { $0.actions.contains(.spawn) || $0.actions.contains(.fork) }
                .map(\.id)
            targets.append(AgentCenterV2PresentationModel.LaunchTarget(
                id: session.source.sessionID,
                title: summary?.hostDisplayLabel ?? "connected tmux session",
                detail: routes.first?.location.transportLabel ?? "tmux",
                providerIDs: providers,
                recentDirectories: directories.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                windows: windows
            ))
        }
        validatedLaunchDirectories = directoryAnchors
        if presentation.threadFilesDirectories != filesDirectories {
            presentation.threadFilesDirectories = filesDirectories
            // A thread's Files take its directory only for the binding its
            // snapshot shows (G-02); count the ones that would not.
            let unmatched = filesDirectories.filter { id, known in
                presentation.threadSnapshots[id].map { $0.binding != known.binding } ?? false
            }.count
            DiagnosticLogStore.appendAgentCenter(
                "thread-files-directories threads=\(filesDirectories.count) probes=\(probes) emptyProbes=\(emptyProbes) bindingMismatches=\(unmatched)"
            )
        }
        let sorted = targets.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        if presentation.launchTargets != sorted { presentation.launchTargets = sorted }
    }

    func scheduleTrailingLaunchTargetsRefresh() {
        guard isEnabled, applicationActive, hasSurfaceDemand, pendingSelectedWatch == nil, launchTargetsTrailingRefresh == nil else { return }
        // A refresh in flight sets the next window when it ends; check back
        // then rather than spin.
        let wait = launchTargetsRefreshing
            ? Self.launchTargetsRefreshInterval
            : max(0.05, launchTargetsRefreshAfter.timeIntervalSinceNow)
        launchTargetsTrailingRefresh = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self, self.isEnabled else { return }
            self.launchTargetsTrailingRefresh = nil
            await self.refreshLaunchTargets()
        }
    }

    private func cancelTrailingLaunchTargetsRefresh() {
        launchTargetsTrailingRefresh?.cancel()
        launchTargetsTrailingRefresh = nil
    }
}

extension AgentCenterV2Coordinator {
    /// "send-refused" with the failed check and the binding fields that changed between
    /// preparing the send and running it. Field names only: no session, pane or text.
    static func staleSendDiagnostic(_ request: AgentCenterV2PresentationModel.ComposerSend, pending: UUID?, current: AgentTerminalBinding?) -> String {
        let review = request.composerVerification == .required && request.draftToReplace.isEmpty ? "maybe-review" : "composer"
        var reasons: [String] = []
        if pending != request.id { reasons.append(pending == nil ? "pending=none" : "pending=other") }
        if let current {
            let drift = AppleAgentCenterRuntimeBridge.bindingDrift(held: request.binding, current: current)
            if drift != "binding=same" { reasons.append(drift) }
        } else { reasons.append("thread=gone") }
        return "send-refused stale kind=\(review) \(reasons.joined(separator: " "))"
    }
}
