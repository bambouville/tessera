import Foundation
import TesseraCore
import TmuxControlCore

enum AgentCenterV2TaskOwnership {
    static func owns(currentTaskID: UUID?, taskID: UUID) -> Bool {
        currentTaskID == taskID
    }
}

enum AppleAgentPromptCapture {
    /// A tmux capture keeps its SGR (`capture-pane -e`); the grammar reads the
    /// cells, so escapes go before the rows are bounded. A local grid brings
    /// its own (`AgentProbeTarget.promptText`).
    static func bottomWholeRows(_ text: String, limit: Int = 16_384) -> String {
        AgentPromptGrammar.promptText(fromCapture: text, limit: limit)
    }

    /// Claude marks its current question tab only by its background, which a
    /// local grid's plain text loses; the other providers read no background.
    @MainActor static func inspection(_ providerID: AgentProviderID, _ source: AgentSessionSource)
        -> @MainActor (AgentLocation, Int?) async -> AgentProbeTarget? {
        providerID == .claude ? source.inspectPromptTarget : source.inspectInputTarget
    }

    /// A target's screen as a prompt observation reads it.
    static func request(_ providerID: AgentProviderID, _ target: AgentProbeTarget) -> AgentPromptObservationRequest? {
        target.visibleText.flatMap { visible in
            AgentPromptObservationRequest(providerID: providerID,
                visibleText: target.promptText ?? bottomWholeRows(visible),
                currentCursorLine: target.currentInputLine.map { utf8Prefix($0, limit: 2_048) })
        }
    }

    static func utf8Prefix(_ text: String, limit: Int) -> String {
        var bytes = 0
        return String(text.prefix { character in
            let next = character.utf8.count
            guard bytes + next <= limit else { return false }
            bytes += next
            return true
        })
    }
}

enum AgentCenterV2ReadPolicy {
    static func allows(isEnabled: Bool, applicationActive: Bool, hasSurfaceDemand: Bool) -> Bool {
        isEnabled && applicationActive && hasSurfaceDemand
    }
}

/// How often a session's terminal output may be turned into a full remote
/// all-pane inspection.
///
/// Discovery deliberately keeps running with no surface open: that is how a
/// background agent's waiting/finished transition is noticed at all, and it is
/// the whole reason the mosh side channel is held for a connected tmux session.
/// What must not keep running at surface rates is the *cost* — a discovery pass
/// is four remote commands and, on the reporter's device, 813 ms.
///
/// V1 said this with a `minimumInterval` of 2 s while a central surface was
/// visible and 60 s while it was not (`AgentCenter.noteOutput`, `b0da44df^`).
/// The V2 rewrite kept the unconditional discovery and dropped the rate half,
/// flattening both to one second — so a closed surface paid sixty times V1's
/// bill, and the `surfaceDemand=` it logged next to every pass decided nothing.
///
/// Hook-driven passes are not rate-limited here at all. A lifecycle event is a
/// prompt or a completion, it is already proof of what happened, and nothing
/// waits behind a quiet terminal's cooldown for it.
enum AgentCenterV2DiscoveryPolicy {
    /// Surface open: fast enough that a visible list is not stale.
    static let attendedInterval: TimeInterval = 2
    /// Surface closed: slow enough that a busy TUI is not a poller, frequent
    /// enough that a background transition is still noticed.
    static let unattendedInterval: TimeInterval = 60

    /// How long a fresh process read's verdict that a lifecycle PID runs
    /// outside its pane keeps that PID's hooks from starting passes while a
    /// proven agent holds the pane. On tmux a generic pass still reads the
    /// pane's retained frame meanwhile; raw SSH and mosh have none, so a
    /// frame dropped there is gone.
    static let foreignLifecycleInterval: TimeInterval = 30
    /// A repeated frame starts another pass only this long after the last:
    /// often enough to notice a prompt drawn after its hook, rarely enough
    /// that a title spinner is not a poller.
    static let lifecycleRepeatInterval: TimeInterval = 5
    static let livenessInterval: TimeInterval = 5

    static func genericDiscoveryInterval(hasSurfaceDemand: Bool) -> TimeInterval {
        hasSurfaceDemand ? attendedInterval : unattendedInterval
    }
}

enum AgentCenterV2CandidateActionPolicy {
    static func canAnswer(_ binding: AgentTerminalBinding) -> Bool {
        binding.capabilities.contains(.promptAnswer) && binding.agentPID != nil
    }
}

/// The exact discovery slice an authoritative source just returned. A pane
/// refresh may only retire entries in that pane; a full refresh owns every
/// live location for its session. Keeping this pure makes the absence fence
/// deterministic and prevents one tmux pane from evicting another.
struct AgentCenterV2DiscoveryScope: Equatable {
    let sessionID: UUID
    let paneID: Int?

    func contains(_ location: AgentLocation) -> Bool {
        guard location.sessionID == sessionID else { return false }
        guard let paneID else { return true }
        return location.paneID == paneID
    }

    func absentRouteIDs<ID: Hashable>(
        locations: [ID: AgentLocation],
        seenIDs: Set<ID>
    ) -> Set<ID> {
        Set(locations.compactMap { id, location in
            contains(location) && !seenIDs.contains(id) ? id : nil
        })
    }
}

@MainActor
struct AppleAgentSessionRoute {
    let hostID: UUID
    let hostDisplayLabel: String
    let source: AgentSessionSource
    let profiles: @MainActor () -> [SwipePadProfile]
    let carrierGeneration: UInt64
    var existingExec: AppleAgentExistingExec?
}

typealias AppleAgentExistingExec = @MainActor (AgentTerminalBinding,
    @escaping @MainActor @Sendable (AgentTerminalBinding) -> Bool) -> AppleAgentExecAvailability

struct AppleAgentWarmTarget: Equatable {
    let thread: AgentThreadID
    let locator: String
    let scope: String?
    let registrationID: UUID
    let key: AppleAgentIngestionHostKey
    let installationKey: String

    var wire: AgentJSONValue {
        .object(["provider": .string(thread.providerID.rawValue), "sessionID": .string(thread.providerSessionID),
                 "transcriptRef": .string(locator)])
    }
}

@MainActor
final class AppleAgentWarmAttempt {
    let registrationID: UUID
    let carrier: AgentTerminalBinding
    let started = ContinuousClock.now
    weak var host: AppleAgentIngestionHost?
    var sent: [AppleAgentWarmTarget]?
    var refined = false
    var task: Task<Void, Never>?
    init(registrationID: UUID, carrier: AgentTerminalBinding) {
        self.registrationID = registrationID
        self.carrier = carrier
    }
}

@MainActor
struct AppleAgentThreadRoute {
    let registrationID: UUID
    let location: AgentLocation
    let profile: SwipePadProfile
    let binding: AgentTerminalBinding
    let sourceIdentity: String
    var lifecycleEvent: AgentLifecycleEvent? = nil
    /// Recovered from a retired connection's holder: a fresh read proved the
    /// process, not that it still runs this conversation (`/clear` or
    /// `/resume` while suspended). Observe-only until the agent's own frame.
    var restoredFromRetiredConnection = false
}

/// A proven pane holder a retired connection left behind: identity
/// evidence only, never a binding or carrier. A replacement must find the PID
/// in the pane's foreground with its own fresh read before it uses the event.
struct AppleAgentRetiredPaneHolder {
    struct Key: Hashable {
        let hostID: UUID
        let paneID: Int
        let provider: String
        let providerSessionID: String
    }

    static let limit = 64
    let lifecycleEvent: AgentLifecycleEvent
    let agentPID: Int
    let retiredAt: Date
}

@MainActor
struct AppleAgentProjectionRoute {
    let transcriptRef: String
    let providerID: AgentProviderID
    let binding: AgentTerminalBinding
    let source: AgentSessionSource

    func matchesInventorySource(transcriptRef: String, binding: AgentTerminalBinding, registrationID: UUID) -> Bool {
        self.transcriptRef == transcriptRef && self.binding == binding && source.registrationID == registrationID
    }
}

@MainActor
final class ApplePromptScanRecovery {
    static let delays = [1_000, 3_000, 10_000, 30_000]

    enum Wake { case page, requested, timer }
    private var waiter: AsyncStream<Wake>.Continuation?
    private var acceptsPage = false
    private var attemptPeer: ObjectIdentifier?
    private var replacementAcknowledged = false
    private(set) var canonicalPage: String?

    func beginAttempt() {
        attemptPeer = nil
        replacementAcknowledged = false
        canonicalPage = nil
    }

    func using(_ peer: AppleAgentIngestionConnection) { attemptPeer = ObjectIdentifier(peer) }
    func pageSucceeded() { if acceptsPage { waiter?.yield(.page) } }

    func pageAcknowledged(on peer: AppleAgentIngestionConnection, canonicalSource: String?) {
        if let attemptPeer {
            if attemptPeer != ObjectIdentifier(peer) {
                // The old request can still be unwinding when its successor
                // successfully reads. Only a different current peer proves that handoff.
                replacementAcknowledged = true
            } else if let canonicalSource {
                canonicalPage = canonicalSource
            }
        }
        pageSucceeded()
    }

    func listRequested() { waiter?.yield(.requested) }

    /// Only a page acknowledged after a failure can wake that attempt's wait.
    func wait(delayMs: Int?, acceptsPage: Bool, sleep: @escaping @Sendable (Duration) async throws -> Void) async -> Wake? {
        if acceptsPage, replacementAcknowledged { return .page }
        let (stream, continuation) = AsyncStream<Wake>.makeStream(bufferingPolicy: .bufferingOldest(1))
        waiter = continuation
        self.acceptsPage = acceptsPage
        let timer = delayMs.map { delayMs in
            Task {
                do {
                    try await sleep(.milliseconds(delayMs))
                    continuation.yield(.timer)
                } catch { continuation.finish() }
            }
        }
        defer { timer?.cancel(); continuation.finish(); waiter = nil; self.acceptsPage = false }
        var iterator = stream.makeAsyncIterator()
        let wake = await iterator.next()
        return Task.isCancelled ? nil : wake
    }
}

@MainActor
struct ApplePromptScanRefusal {
    let route: AppleAgentProjectionRoute
    let epoch: String
    let sourceLevel: Bool
    let checkedCanonicalSource: String?

    func matches(_ route: AppleAgentProjectionRoute, epoch: String) -> Bool {
        self.epoch == epoch && self.route.matchesInventorySource(transcriptRef: route.transcriptRef,
            binding: route.binding, registrationID: route.source.registrationID)
    }
}

private enum ApplePromptScanStop: String, Error {
    case staleBinding, cancelled, remote, timeout, other, unsupported

    init(_ error: Error) {
        switch error {
        case let reason as Self: self = reason
        case is CancellationError, AgentActionError.cancelled, AppleAgentPlatformError.cancelled: self = .cancelled
        case AgentActionError.staleBinding, AgentActionError.unavailable, AppleAgentPlatformError.staleBinding,
             AgentIngestionError.remote("staleBinding"), AgentIngestionError.remote("staleEpoch"),
             AppleAgentPlatformError.staleCarrierGeneration, AgentIngestionError.staleEpoch: self = .staleBinding
        case AgentIngestionError.remote("deadlineExceeded"): self = .timeout
        case AgentIngestionError.remote("unsupported"), AgentIngestionError.remote("searchUnsupported"): self = .unsupported
        case AgentIngestionError.remote("cancelled"): self = .cancelled
        case AgentIngestionError.remote(_): self = .remote
        default: self = .other
        }
    }
}

@MainActor
final class AppleNativeInterestPass {
    struct Demand: Equatable {
        let desired: Set<AgentThreadID>
        let ordered: [AgentThreadID]
        let fast: Set<AgentThreadID>
        let parked: Set<AgentThreadID>
        let draining: Set<AgentThreadID>
    }

    var demand: Demand
    private(set) var thread: AgentThreadID?
    private(set) var operation: Task<Void, Error>?
    var revoked = false

    init(_ demand: Demand) { self.demand = demand }

    /// Only the control for this handle, including its local commit, is a read barrier.
    func perform(_ thread: AgentThreadID, _ body: @escaping @MainActor () async throws -> Void) async throws {
        self.thread = thread
        revoked = false
        let task = Task {
            try Task.checkCancellation()
            try await body()
        }
        operation = task
        defer { self.thread = nil; operation = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

/// The matches a host search accepted so far, kept when an outer deadline
/// ends the search before it returns them.
@MainActor
final class AgentSearchAccepted {
    var results: [AgentSearchResult] = []
}

@MainActor
extension AgentCenterV2Coordinator {
    private static let nativeRelayLimit = 3

    private func uniqueIngestionHosts(sessionID: UUID? = nil) -> [AppleAgentIngestionHost] {
        var seen = Set<ObjectIdentifier>()
        return ingestionHosts.compactMap { key, host in
            guard (sessionID == nil || key.sessionID == sessionID), seen.insert(ObjectIdentifier(host)).inserted else { return nil }
            return host
        }
    }

    private func isNativeHostCurrent(_ host: AppleAgentIngestionHost, sessionID: UUID) -> Bool {
        ingestionHosts.contains { $0.key.sessionID == sessionID && $0.value === host }
    }

    private func closeNativeRelay(_ host: AppleAgentIngestionHost) {
        let id = ObjectIdentifier(host)
        guard closingIngestionHosts[id] == nil else { return }
        let close = host.close()
        closingIngestionHosts[id] = (host.binding.liveSessionID, Task { @MainActor in
            await close.value
            closingIngestionHosts.removeValue(forKey: id)
        })
    }

    private func discardNativeHost(_ host: AppleAgentIngestionHost, preservingSuspendedHolds: Bool = false) {
        if let restore = pendingSelectedWatch, let peer = host.connection, restore.peer == ObjectIdentifier(peer) {
            finishSelectedWatchRestore(restore)
        }
        if let connection = host.connection {
            committedWindowPeers = committedWindowPeers.filter { $0.value != ObjectIdentifier(connection) }
        }
        // Relay disposal is not conversation or binding retirement.
        for thread in host.threads.keys {
            if let route = readRoute(for: thread) {
                guard ingestionHosts[.init(sessionID: route.source.sessionID, binding: route.binding)] === host else { continue }
            } else if uniqueIngestionHosts().contains(where: {
                $0 !== host && $0.connection?.isClosed == false && $0.claimedThreads.contains(thread)
            }) { continue }
            if let hold = presentationHolds[thread], hold.replacement != nil,
               hold.suspendedForInvisibility != true, hold.protectingDiscardedProjection != true,
               !preservingSuspendedHolds || !hold.suspended {
                if preservingSuspendedHolds || (host.connection?.isClosed == true && ingestionHosts.values.contains(where: { $0 === host })) {
                    protectInterruptedReplacement(thread, token: hold.token, includingSuspended: true)
                } else { finishReplacementHold(thread, shows: false) }
            }
            cancelInitialPrefetch(thread)
        }
        ingestionHosts = ingestionHosts.filter { $0.value !== host }
        closeNativeRelay(host)
        let retained = Set(uniqueIngestionHosts().filter { $0.connection?.isClosed == false }.flatMap { $0.threads.keys })
        let retired = Set(host.threads.keys).subtracting(retained)
        presentation.ingestionReadStatuses = presentation.ingestionReadStatuses.filter {
            !retired.contains($0.key) || $0.value.survivesReaderClosure
        }
    }

    private func releaseNativeBorrow(_ host: AppleAgentIngestionHost, waiter: UUID, sessionID: UUID) {
        guard host.openingWaiters.remove(waiter) != nil else { return }
        if host.openingWaiters.isEmpty, host.connection == nil,
           isNativeHostCurrent(host, sessionID: sessionID),
           hasSurfaceDemand || !isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID) {
            discardNativeHost(host)
        }
    }

    func claimNativeThread(_ thread: AgentThreadID, host: AppleAgentIngestionHost) throws {
        try validateNativeThreadClaim(thread, host: host)
        host.claimedThreads.insert(thread)
    }

    private func validateNativeThreadClaim(_ thread: AgentThreadID, host: AppleAgentIngestionHost) throws {
        guard !uniqueIngestionHosts().contains(where: {
            $0 !== host && $0.claimedThreads.contains(thread) && $0.connection?.isClosed == false &&
            ($0.connection?.epoch != host.connection?.epoch || $0.connection?.contextScope != host.connection?.contextScope)
        }) else { throw AgentIngestionError.remote("contextIdentityConflict") }
    }

    private func closeIngestionHosts(sessionID: UUID, preservingSuspendedHolds: Bool = false) {
        for (id, attempt) in warmAttempts where attempt.carrier.liveSessionID == sessionID {
            attempt.task?.cancel()
            warmAttempts.removeValue(forKey: id)
        }
        let work = Set(presentationHolds.keys).union(initialPrefetchTasks.keys).union(ingestionReadRetryTasks.keys)
        for thread in work where readRoute(for: thread)?.source.sessionID == sessionID {
            if preservingSuspendedHolds, let hold = presentationHolds[thread] {
                protectInterruptedReplacement(thread, token: hold.token)
            } else { finishReplacementHold(thread, shows: false) }
            cancelInitialPrefetch(thread)
            ingestionReadRetryTasks.removeValue(forKey: thread)?.task.cancel()
        }
        for host in uniqueIngestionHosts(sessionID: sessionID) {
            discardNativeHost(host, preservingSuspendedHolds: preservingSuspendedHolds)
        }
        if let owner = pendingSelectedWatch, owner.key.sessionID == sessionID { finishSelectedWatchRestore(owner) }
    }

    func closeIngestionHosts(preservingSuspendedHolds: Bool = true) {
        warmAttempts.values.forEach { $0.task?.cancel() }
        warmAttempts.removeAll()
        let hosts = uniqueIngestionHosts()
        for thread in Array(presentationHolds.keys)
            where !preservingSuspendedHolds || (presentationHolds[thread]?.suspendedForInvisibility != true
                && presentationHolds[thread]?.protectingDiscardedProjection != true) {
            finishReplacementHold(thread, shows: false)
        }
        ingestionHosts.removeAll()
        committedWindowPeers.removeAll()
        for host in hosts { closeNativeRelay(host) }
        // Closed readers cannot finish their displayed preparation. Keep
        // terminal failures and their recovery instructions across resume.
        presentation.ingestionReadStatuses = presentation.ingestionReadStatuses.filter { $0.value.survivesReaderClosure }
    }

    /// Bound the alias table independently of the three relay channels.
    private func reclaimUnusedNativeContexts(sessionID: UUID, keeping requested: AppleAgentIngestionHostKey) {
        let keys = Set(ingestionHosts.keys).union(ingestionScopes.keys).filter { $0.sessionID == sessionID }
        guard keys.count >= 128 else { return }
        let bindings = threadRoutes.values.map(\.binding) + projectionRoutes.values.map(\.binding)
            + historicalRoutes.values.map(\.binding) + initialProjectionRoutes.values.map(\.binding)
        var retained = Set(bindings.filter { $0.liveSessionID == sessionID }.map {
            AppleAgentIngestionHostKey(sessionID: sessionID, binding: $0)
        })
        retained.insert(requested)
        // The default scope is the session's inventory carrier and is useful
        // even while no process has a live thread binding.
        retained.insert(AppleAgentIngestionHostKey(sessionID: sessionID))
        for key in keys where !retained.contains(key) {
            if let host = ingestionHosts[key] {
                guard host.openingWaiters.isEmpty,
                      ingestionHosts.contains(where: { $0.key != key && $0.value === host }) else { continue }
                ingestionHosts.removeValue(forKey: key)
            }
            ingestionScopes.removeValue(forKey: key)
        }
    }

    private func retireIdleRelay(for key: AppleAgentIngestionHostKey, forInventory: Bool) async throws -> Bool {
        func demanded() -> Bool {
            guard hasSurfaceDemand, applicationActive else { return false }
            if forInventory { return !hasWaitingForegroundRead(sessionID: key.sessionID) }
            if pendingSelectedWatch?.key == key { return true }
            if projectionTaskIDs.contains(where: { thread, owner in
                waitingProjectionReads[owner]?.key == key && projectionTasks[thread]?.isCancelled == false &&
                    (presentation.selectedThreadID == thread || isDisplayingThread(thread))
            }) { return true }
            return outgoingReceiptLeases.keys.contains { thread in
                guard let live = threadRoutes[thread] else { return false }
                return AppleAgentIngestionHostKey(sessionID: live.binding.liveSessionID, binding: live.binding) == key
            }
        }
        func idle(_ host: AppleAgentIngestionHost) -> Bool {
            guard let peer = host.connection, !peer.isClosed, !peer.hasPendingTransaction,
                  host.openingWaiters.isEmpty, host.windowReleases.isEmpty, host.windowReservations.isEmpty,
                  !hasWaitingForegroundRead(on: peer),
                  !nativeWindowReads.values.contains(where: { $0.relay == ObjectIdentifier(host) }) else { return false }
            var protected = ingestionOpenDetails.union(outgoingReceiptLeases.keys).union(presentation.pendingSends.keys)
            protected.formUnion(presentationHolds.compactMap { $0.value.suspended ? nil : $0.key })
            if let returningDetail { protected.insert(returningDetail) }
            if presentation.threadDetailVisible, let selected = presentation.selectedThreadID { protected.insert(selected) }
            return !protected.contains { thread in
                guard let route = readRoute(for: thread) else { return host.bootstrapped.contains(thread) }
                return ingestionHosts[.init(sessionID: route.source.sessionID, binding: route.binding)] === host
            }
        }
        guard demanded() else { return false }
        let hosts = uniqueIngestionHosts(sessionID: key.sessionID).sorted { $0.lastUse < $1.lastUse }
        for host in hosts where idle(host) {
            let use = host.lastUse
            let windows = Set(host.windowOrder).union(host.bootstrapped)
            let places = await runtime.releasableReaderPlaces(for: windows)
            try Task.checkCancellation()
            guard demanded() else { return false }
            // Another admission may have retired a peer or acquired this key during the Core read.
            if ingestionHosts[key] != nil || uniqueIngestionHosts(sessionID: key.sessionID).count < Self.nativeRelayLimit { return true }
            guard let places, host.lastUse == use, isNativeHostCurrent(host, sessionID: key.sessionID),
                  windows == Set(host.windowOrder).union(host.bootstrapped), idle(host) else { continue }
            for (thread, place) in places where !readerPlacesGivenUp.contains(thread) { readerPlaces[thread] = place }
            discardNativeHost(host, preservingSuspendedHolds: true)
            return true
        }
        return false
    }

    private func readCarrier(for source: AgentSessionSource) -> AgentTerminalBinding? {
        guard let next = source.readCarrier?() else { return nil }
        // Inline tmux attaches on the same SSH client. Only its terminal binding changes.
        if let old = sessionReadCarriers[source.sessionID], old.liveSessionID == next.liveSessionID,
           old.incarnation == next.incarnation, old.carrierGeneration == next.carrierGeneration,
           old.capabilities == [.observe], next.capabilities == [.observe], old.agentPID == nil, next.agentPID == nil,
           [.ssh, .sshTmux].contains(old.transport), [.ssh, .sshTmux].contains(next.transport) { return old }
        return next
    }

    func nativeHost(source: AgentSessionSource, context: AgentTerminalBinding? = nil, forInventory: Bool = false,
                    existingExec: (carrier: AgentTerminalBinding, factory: AppleAgentStreamingExecFactory)? = nil) async throws -> (AppleAgentIngestionHost, AppleAgentIngestionConnection) {
        let key = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: context)
        var reclaimedForInventory = false
        while true {
            guard isSessionRegistrationCurrent(source.sessionID, registrationID: source.registrationID),
                  applicationActive, let carrier = readCarrier(for: source) else { throw AgentActionError.unavailable }
            if let existingExec, existingExec.carrier != carrier { throw AgentActionError.staleBinding }
            sessionReadCarriers[source.sessionID] = carrier
            for stale in uniqueIngestionHosts().filter({ $0.connection?.isClosed == true || $0.opening.isCancelled }) {
                discardNativeHost(stale)
            }
            if let existing = ingestionHosts[key] {
                if existing.binding == carrier, existing.registrationID == source.registrationID { break }
                discardNativeHost(existing)
            }
            if existingExec != nil, hasWaitingForegroundRead(sessionID: source.sessionID) { throw CancellationError() }
            if existingExec == nil { reclaimUnusedNativeContexts(sessionID: source.sessionID, keeping: key) }
            let closing = closingIngestionHosts.values.filter { $0.sessionID == source.sessionID }
            let occupied = uniqueIngestionHosts(sessionID: source.sessionID).count + closing.count
            if forInventory, occupied >= Self.nativeRelayLimit - 1, hasWaitingForegroundRead(sessionID: source.sessionID) {
                throw AgentIngestionError.capacityExceeded
            }
            if occupied >= Self.nativeRelayLimit, existingExec == nil {
                if let retiring = closing.first {
                    try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(15)) { await retiring.task.value }
                } else {
                    guard !reclaimedForInventory, try await retireIdleRelay(for: key, forInventory: forInventory)
                    else { throw AgentIngestionError.capacityExceeded }
                    reclaimedForInventory = forInventory
                }
                try Task.checkCancellation()
                continue
            }
            guard Set(ingestionHosts.keys).union(ingestionScopes.keys).contains(key) ||
                  Set(ingestionHosts.keys).union(ingestionScopes.keys).filter({ $0.sessionID == source.sessionID }).count < 128 else { throw AgentIngestionError.capacityExceeded }
            guard ingestionHosts.keys.filter({ $0.sessionID == source.sessionID }).count < 128,
                  occupied < Self.nativeRelayLimit else { throw AgentIngestionError.capacityExceeded }
            let current: @MainActor @Sendable (AgentTerminalBinding) -> Bool = { [weak self] candidate in
                self?.isSessionReadCarrierCurrent(candidate, registrationID: source.registrationID) == true
            }
            guard current(carrier) else { throw AgentActionError.unavailable }
            let factory: AppleAgentStreamingExecFactory
            if let existingExec { factory = existingExec.factory }
            else if hasSurfaceDemand, case .available(let normal) = source.projectorExecAvailability(carrier, current) { factory = normal }
            else { throw AgentActionError.unavailable }
            ingestionHosts[key] = AppleAgentIngestionHost(binding: carrier, registrationID: source.registrationID, factory: factory,
                contextPID: context?.agentPID, contextScope: ingestionScopes[key], speculative: existingExec != nil, heartbeatSleep: heartbeatSleep)
            break
        }
        guard var host = ingestionHosts[key] else { throw AgentActionError.unavailable }
        let carrier = host.binding
        let borrowed = host
        let waiter = UUID()
        borrowed.openingWaiters.insert(waiter)
        defer { releaseNativeBorrow(borrowed, waiter: waiter, sessionID: source.sessionID) }
        do {
            var connection = try await withTaskCancellationHandler {
                try await borrowed.opening.value
            } onCancel: { [weak self, weak borrowed] in
                Task { @MainActor in
                    guard let self, let borrowed else { return }
                    self.releaseNativeBorrow(borrowed, waiter: waiter, sessionID: source.sessionID)
                }
            }
            try Task.checkCancellation()
            // Another waiter may already have merged this alias while we were
            // awaiting the same opening. Borrow its winner, not the closed relay.
            if let winner = ingestionHosts[key], winner !== host,
               winner.binding == carrier, winner.registrationID == source.registrationID,
               let shared = winner.connection, shared.epoch == connection.epoch, shared.contextScope == connection.contextScope {
                host = winner; connection = shared
            }
            guard ingestionHosts[key] === host, !connection.isClosed,
                  isSessionReadCarrierCurrent(carrier, registrationID: source.registrationID) else { throw AgentActionError.staleBinding }
            // Different panes can have identical effective provider roots.
            // Deduplicate only after the authenticated host chose its scope;
            // process IDs and app-local UUIDs never define remote cardinality.
            if host.connection == nil, let shared = uniqueIngestionHosts(sessionID: source.sessionID).first(where: {
                $0 !== host && $0.binding == carrier && $0.registrationID == source.registrationID &&
                $0.connection?.isClosed == false && $0.connection?.epoch == connection.epoch && $0.connection?.contextScope == connection.contextScope
            }), let sharedConnection = shared.connection {
                let redundant = host
                ingestionHosts[key] = shared; host = shared; connection = sharedConnection
                closeNativeRelay(redundant)
            }
            if host.connection == nil, let scope = connection.contextScope {
                for (alias, known) in ingestionScopes where alias.sessionID == source.sessionID && known == scope && ingestionHosts[alias] == nil {
                    ingestionHosts[alias] = host
                }
            }
            host.connection = connection
            if context?.agentPID != nil, let scope = connection.contextScope { ingestionScopes[key] = scope }
            // Hello already recorded the capabilities. An ordinary borrower installs observers and starts discovery.
            if existingExec != nil { return (host, connection) }
            host.lastUse = .now
            connection.onClose = { [weak self, weak host, weak connection] in
                guard let self, let host, let connection, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      self.isSessionRegistrationCurrent(source.sessionID, registrationID: host.registrationID),
                      let route = self.sessionRoutes[source.sessionID] else { return }
                self.dirtyInventoryHosts.insert(route.hostID)
                if self.ingestionHosts[AppleAgentIngestionHostKey(sessionID: source.sessionID)] === host {
                    self.nativeInventoryWorked.removeValue(forKey: source.sessionID)
                    if !self.ingestionOpenDetails.contains(where: { $0.hostID == route.hostID }) {
                        self.scheduleInventoryRetry(sessionID: source.sessionID, registrationID: host.registrationID)
                    }
                }
                if let restore = self.pendingSelectedWatch, restore.peer == ObjectIdentifier(connection) {
                    self.finishSelectedWatchRestore(restore)
                }
            }
            connection.onInventoryInvalidated = { [weak self, weak host] in
                guard let self, let host, !self.hasSurfaceDemand, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      let route = self.sessionRoutes[source.sessionID] else { return }
                self.dirtyInventoryHosts.insert(route.hostID)
            }
            connection.onPage = { [weak self, weak host] handle, page in
                guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key,
                      host.bootstrapped.contains(thread), self.matchesWindowRoute(thread, on: host) else { return false }
                return await self.apply(page: page, to: thread, whenCurrent: {
                    self.hasSurfaceDemand && self.isNativeHostCurrent(host, sessionID: source.sessionID) &&
                        self.matchesWindowRoute(thread, on: host)
                }).accepted
            }
            connection.onWindowPage = { [weak self, weak host] handle, page in
                guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key,
                      host.bootstrapped.contains(thread), let peer = host.connection,
                      self.committedWindowPeers[thread] == ObjectIdentifier(peer), self.matchesWindowRoute(thread, on: host) else { return nil }
                let scanRoute = self.readRoute(for: thread)
                let (result, window) = await self.applyWindowPage(page, to: thread, whenCurrent: {
                    self.hasSurfaceDemand && self.isNativeHostCurrent(host, sessionID: source.sessionID) &&
                        self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID) &&
                        host.threads[thread] == handle && self.matchesWindowRoute(thread, on: host)
                })
                guard result.accepted || result == .capacityExceeded, let snapshot = window else { return nil }
                if result.accepted, let scanRoute {
                    // The connection's reader must return before it can process
                    // window.acked. Drain the watch, then verify this exact ACK.
                    let sourceIdentity = page.sourceIdentity
                    Task { @MainActor [weak self, weak host, weak peer] in
                        guard let host, let peer else { return }
                        await peer.waitForWatchCommit(handle)
                        self?.promptScanPageSucceeded(thread, sourceIdentity: sourceIdentity, snapshot: snapshot,
                            from: scanRoute, host: host, connection: peer, handle: handle)
                    }
                }
                return .init(snapshot: snapshot, accepted: result.accepted)
            }
            connection.onResync = { [weak self, weak host] handle in
                guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      let peer = host.connection, !peer.isClosed,
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key, self.matchesWindowRoute(thread, on: host) else { return }
                if self.committedWindowPeers[thread].map({ $0 != ObjectIdentifier(peer) }) == true {
                    host.bootstrapped.remove(thread)
                    host.interests.removeValue(forKey: thread)
                    self.scheduleNativeInterests()
                    return
                }
                // Retire the read owner while its gate remains in place.
                // The successor joins cleanup before replacing that gate.
                let retired = self.presentationHolds[thread]?.replacement != nil
                    ? self.projectionTasks.removeValue(forKey: thread) : nil
                if retired != nil { self.projectionTaskIDs.removeValue(forKey: thread) }
                retired?.cancel()
                self.suspendReplacementForBootstrap(thread)
                self.cancelInitialPrefetch(thread)
                host.bootstrapped.remove(thread)
                host.initialPrefetchStarted.remove(thread)
                let wasInstalled = host.interests.removeValue(forKey: thread) != nil
                if let pass = self.nativeInterestPasses[ObjectIdentifier(host)],
                   pass.thread == thread || (wasInstalled && pass.demand.ordered.contains(thread)) {
                    if pass.thread == thread { pass.revoked = true }
                    host.interestRevision &+= 1
                }
                self.refreshVisibleTranscript(thread, after: retired)
                self.scheduleNativeInterests()
            }
            connection.onCapacity = { [weak self, weak host] handle in
                guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      host.connection?.isClosed == false, self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key, self.matchesWindowRoute(thread, on: host) else { return }
                self.finishReplacementHold(thread, shows: true)
                self.cancelInitialPrefetch(thread)
                host.pausedThreads.insert(thread); host.interests.removeValue(forKey: thread)
                if host.windowReleases[thread] != nil { host.capacityDuringRelease.insert(thread) }
                if let pass = self.nativeInterestPasses[ObjectIdentifier(host)], pass.thread == thread {
                    pass.revoked = true
                    host.interestRevision &+= 1
                }
                self.presentation.ingestionCapacityThreads.insert(thread)
                self.finishSelectedWatchRestore(self.selectedWatchOwner(thread, host: host))
                self.scheduleNativeInterests()
            }
            connection.onReadStatus = { [weak self, weak host, weak connection] handle, status in
                guard let self, let host, let connection,
                      self.isNativeHostCurrent(host, sessionID: source.sessionID), host.connection === connection,
                      !connection.isClosed,
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key, self.matchesWindowRoute(thread, on: host) else { return }
                // The bootstrap owner can reclaim one window before entering typed recovery.
                if status.code != "windowCapacity" || !host.windowReservations.contains(thread) {
                    self.handleNativeReadStatus(status, threadID: thread, host: host)
                }
            }
            connection.onReadComplete = { [weak self, weak host, weak connection] handle in
                guard let self, let host, let connection,
                      self.isNativeHostCurrent(host, sessionID: source.sessionID), host.connection === connection,
                      !connection.isClosed,
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key,
                      self.matchesWindowRoute(thread, on: host),
                      self.presentation.ingestionReadStatuses[thread]?.isProgress == true else { return }
                // An unchanged read ended successfully, but only a committed
                // page resets read-failure backoff or releases a manual error.
                self.presentation.ingestionReadStatuses.removeValue(forKey: thread)
            }
            connection.onSummary = { [weak self, weak host] handle, summary in
                guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key, self.matchesWindowRoute(thread, on: host) else { return false }
                // A card whose native title the host could not read (for
                // example a Codex state store it refused) shows a generated
                // title with no trace in the log; name the host's code once,
                // and once more when a previously reported issue clears.
                let previous = self.presentation.summaryMetadataIssues[thread]
                let current = summary.metadataIssue.map { issue in
                    Self.diagnosticToken(["issue", Self.diagnosticCode(issue)] + (summary.metadataReason.map { [Self.diagnosticCode($0)] } ?? []))
                }
                if previous != current {
                    self.presentation.summaryMetadataIssues[thread] = current
                    if let current {
                        DiagnosticLogStore.appendAgentCenter("v2-summary provider=\(thread.providerID.rawValue) metadata=\(current)")
                    } else if previous != nil {
                        DiagnosticLogStore.appendAgentCenter("v2-summary provider=\(thread.providerID.rawValue) metadata=ok")
                    }
                }
                let applied = await self.runtime.apply(summary: summary, to: thread)
                if applied { await self.synchronizePresentation() }
                return applied
            }
            connection.onHook = { [weak self, weak host] handle, hook in
                guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      let thread = host.threads.first(where: { $0.value == handle })?.key, self.matchesWindowRoute(thread, on: host) else { return }
                if await self.runtime.apply(hook: hook, to: thread) { await self.synchronizePresentation() }
            }
            if connection.supportsPiSessions {
                await markProviderConforming(.pi, sessionID: source.sessionID)
                guard !Task.isCancelled, isNativeHostCurrent(host, sessionID: source.sessionID),
                      isSessionReadCarrierCurrent(carrier, registrationID: source.registrationID) else { throw AgentActionError.staleBinding }
            }
            if connection.supportsOpenCodeSessions {
                await markProviderConforming(.opencode, sessionID: source.sessionID)
                guard !Task.isCancelled, isNativeHostCurrent(host, sessionID: source.sessionID),
                      isSessionReadCarrierCurrent(carrier, registrationID: source.registrationID) else { throw AgentActionError.staleBinding }
            }
            if connection.supportsKimiSessions {
                await markProviderConforming(.kimi, sessionID: source.sessionID)
                guard !Task.isCancelled, isNativeHostCurrent(host, sessionID: source.sessionID),
                      isSessionReadCarrierCurrent(carrier, registrationID: source.registrationID) else { throw AgentActionError.staleBinding }
            }
            return (host, connection)
        } catch {
            // This task only borrows the shared opening. Cancelling a history
            // or selection waiter must not dispose sibling subscriptions.
            let failedOpening: Bool
            if case .failure = await borrowed.opening.result { failedOpening = true } else { failedOpening = false }
            if failedOpening || !Task.isCancelled, isNativeHostCurrent(host, sessionID: source.sessionID) {
                discardNativeHost(host)
            }
            if borrowed.speculative, borrowed.connection == nil, existingExec == nil, !Task.isCancelled, hasSurfaceDemand,
               isSessionReadCarrierCurrent(carrier, registrationID: source.registrationID) {
                return try await nativeHost(source: source, context: context, forInventory: forInventory)
            }
            throw error
        }
    }

    private func readRoute(for thread: AgentThreadID) -> AppleAgentProjectionRoute? {
        if let live = threadRoutes[thread], let locator = live.lifecycleEvent?.transcriptRef,
           let source = sessionRoutes[live.binding.liveSessionID]?.source, source.registrationID == live.registrationID {
            return .init(transcriptRef: locator, providerID: thread.providerID, binding: live.binding, source: source)
        }
        return projectionRoutes[thread] ?? initialProjectionRoutes[thread] ?? historicalRoutes[thread]
    }

    func noteWindowSelection(_ thread: AgentThreadID) {
        guard let route = readRoute(for: thread) else { return }
        let key = AppleAgentIngestionHostKey(sessionID: route.source.sessionID, binding: route.binding)
        guard let host = ingestionHosts[key], host.connection?.isClosed == false, host.threads[thread] != nil,
              host.registrationID == route.source.registrationID, matchesWindowRoute(thread, on: host) else { return }
        if host.bootstrapped.contains(thread) { host.touchWindow(thread) }
        host.lastUse = .now
        guard let target = warmTarget(thread, locator: route.transcriptRef, binding: route.binding, source: route.source) else { return }
        recentWarmTargets.removeAll { $0.thread == thread }
        recentWarmTargets.insert(target, at: 0)
        if recentWarmTargets.count > 32 { recentWarmTargets.removeLast() }
    }

    private func warmTarget(_ thread: AgentThreadID, locator: String, binding: AgentTerminalBinding,
                            source: AgentSessionSource) -> AppleAgentWarmTarget? {
        guard [.claude, .pi].contains(thread.providerID), !locator.isEmpty,
              locator.utf8.count <= 2732, !locator.hasPrefix("native:") else { return nil }
        if locator.hasPrefix("/") {
            guard locator.utf8.count <= 2048, !locator.utf8.contains(0) else { return nil }
        } else {
            var encoded = locator.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
            guard let path = Data(base64Encoded: encoded), path.first == 47, path.count <= 2048, !path.contains(0),
                  path.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "") == locator else { return nil }
        }
        let key = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding)
        return AppleAgentWarmTarget(thread: thread, locator: locator, scope: ingestionHosts[key]?.connection?.contextScope ?? ingestionScopes[key],
            registrationID: source.registrationID, key: key, installationKey: source.lifecycleIntegrationCacheKey)
    }

    private func warmCandidates(_ route: AppleAgentSessionRoute) -> [AppleAgentWarmTarget] {
        let source = route.source
        var candidates = recentWarmTargets.filter {
            [.claude, .pi].contains($0.thread.providerID) && $0.scope != nil && $0.thread.hostID == route.hostID &&
                $0.installationKey == source.lifecycleIntegrationCacheKey
        }
        if let selected = presentation.selectedThreadID ?? restoredSelection,
           let known = readRoute(for: selected),
           known.source.registrationID == source.registrationID,
           ingestionHosts[AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: known.binding)]?.threads[selected] != nil,
           let target = warmTarget(selected, locator: known.transcriptRef, binding: known.binding, source: source) {
            candidates.insert(target, at: 0)
        }
        for (thread, live) in threadRoutes where live.registrationID == source.registrationID &&
            live.binding.agentPID != nil && !live.restoredFromRetiredConnection {
            if let locator = live.lifecycleEvent?.transcriptRef,
               let target = warmTarget(thread, locator: locator, binding: live.binding, source: source) { candidates.append(target) }
        }
        if let selected = presentation.selectedThreadID ?? restoredSelection, let first = candidates.firstIndex(where: { $0.thread == selected }) {
            let target = candidates.remove(at: first)
            candidates.insert(target, at: 0)
        }
        return candidates
    }

    func noteWarmInstallation(_ installation: AgentLifecycleHostInstallation, source: AgentSessionSource) {
        guard isSessionRegistrationCurrent(source.sessionID, registrationID: source.registrationID) else { return }
        warmInstallations[source.sessionID] = installation == .current ? source.registrationID : nil
        scheduleWarm(sessionID: source.sessionID)
    }

    func agentCarrierChanged(sessionID: UUID, registrationID: UUID, connected: Bool, transport: AgentTransportKind? = nil) {
        guard let route = sessionRoutes[sessionID], route.source.registrationID == registrationID,
              transport == nil || route.source.readCarrier?()?.transport == transport else { return }
        // A plain Mosh TCP lease can turn over inside the foreground relay factory.
        // Its UDP binding and borrowers acquiring the successor are still current.
        let auxiliary = transport == .mosh
        let carrier = connected || auxiliary ? readCarrier(for: route.source) : nil
        if !connected || sessionReadCarriers[sessionID] != carrier {
            nativeInventoryWorked.removeValue(forKey: sessionID)
            dirtyInventoryHosts.insert(route.hostID)
            if auxiliary, sessionReadCarriers[sessionID] == carrier {
                if let attempt = warmAttempts[route.hostID], attempt.registrationID == registrationID {
                    attempt.task?.cancel()
                    warmAttempts.removeValue(forKey: route.hostID)
                }
                for host in uniqueIngestionHosts(sessionID: sessionID) where host.connection != nil {
                    discardNativeHost(host, preservingSuspendedHolds: true)
                }
            } else { closeIngestionHosts(sessionID: sessionID, preservingSuspendedHolds: true) }
        }
        sessionReadCarriers[sessionID] = carrier
        guard connected, carrier != nil else { return }
        warmSuppressed = false
        Task(priority: .utility) { @MainActor [weak self] in
            guard let self, self.isSessionRegistrationCurrent(sessionID, registrationID: registrationID),
                  self.sessionReadCarriers[sessionID] == carrier else { return }
            if self.hasSurfaceDemand, self.dirtyInventoryHosts.contains(route.hostID) {
                if let selected = self.presentation.selectedThreadID, self.isDisplayingThread(selected),
                   self.readRoute(for: selected)?.source.registrationID == registrationID {
                    self.beginSelectedWatchRestore(selected)
                }
                self.startInventory(sessionID: sessionID, native: self.nativeInventoryListers().contains(sessionID))
            }
            self.scheduleWarm(sessionID: sessionID)
        }
    }

    func scheduleWarm(sessionID: UUID) {
        guard isEnabled, applicationActive, !warmSuppressed, let route = sessionRoutes[sessionID],
              warmInstallations[sessionID] == route.source.registrationID,
              let carrier = readCarrier(for: route.source), sessionReadCarriers[sessionID] == carrier,
              let existingExec = route.existingExec else { return }
        let source = route.source
        let current: @MainActor @Sendable (AgentTerminalBinding) -> Bool = { [weak self] candidate in
            self?.isSessionReadCarrierCurrent(candidate, registrationID: source.registrationID) == true
        }
        if let attempt = warmAttempts[route.hostID] {
            guard attempt.registrationID == source.registrationID, attempt.carrier == carrier, attempt.task == nil,
                  let host = attempt.host, let connection = host.connection else { return }
            sendWarmHints(attempt, route: route, host: host, connection: connection)
            return
        }
        guard case .available(let factory) = existingExec(carrier, current) else { return }
        let candidates = warmCandidates(route)
        let known = uniqueIngestionHosts(sessionID: sessionID).filter { $0.registrationID == source.registrationID && $0.binding == carrier && $0.connection?.isClosed == false }
        let preferred = candidates.first { $0.registrationID == source.registrationID }
        let established = preferred.flatMap { ingestionHosts[$0.key] }.flatMap { $0.connection?.isClosed == false ? $0 : nil } ?? known.first
        if established == nil, let other = sessionRoutes.values.first(where: { other in
            other.hostID == route.hostID && other.source.sessionID != sessionID &&
                warmInstallations[other.source.sessionID] == other.source.registrationID && other.existingExec != nil &&
                uniqueIngestionHosts(sessionID: other.source.sessionID).contains { $0.connection?.isClosed == false }
        }) {
            scheduleWarm(sessionID: other.source.sessionID)
            return
        }
        let context = preferred.flatMap { candidate in
            [threadRoutes[candidate.thread]?.binding, projectionRoutes[candidate.thread]?.binding,
             historicalRoutes[candidate.thread]?.binding].compactMap { $0 }.first {
                $0.liveSessionID == sessionID && AppleAgentIngestionHostKey(sessionID: sessionID, binding: $0) == candidate.key
            }
        }
        guard established != nil || !hasWaitingForegroundRead(sessionID: sessionID) else { return }
        let attempt = AppleAgentWarmAttempt(registrationID: source.registrationID, carrier: carrier)
        warmAttempts[route.hostID] = attempt
        attempt.task = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            defer { attempt.task = nil }
            do {
                try Task.checkCancellation()
                let host: AppleAgentIngestionHost, connection: AppleAgentIngestionConnection
                if let established, let open = established.connection {
                    host = established
                    connection = open
                } else {
                    (host, connection) = try await self.nativeHost(source: source, context: context, existingExec: (carrier, factory))
                }
                guard self.warmAttempts[route.hostID] === attempt else { return }
                attempt.host = host
                try await self.writeWarmHints(attempt, route: route, host: host, connection: connection)
            } catch is CancellationError {
                if attempt.host == nil, self.warmAttempts[route.hostID] === attempt { self.warmAttempts.removeValue(forKey: route.hostID) }
            } catch { /* Speculation ends on this carrier. */ }
        }
    }

    private func sendWarmHints(_ attempt: AppleAgentWarmAttempt, route: AppleAgentSessionRoute,
                               host: AppleAgentIngestionHost, connection: AppleAgentIngestionConnection) {
        guard connection.supportsWarm, !attempt.refined, ContinuousClock.now - attempt.started < .seconds(20) else { return }
        attempt.task = Task(priority: .utility) { @MainActor [weak self] in
            defer { attempt.task = nil }
            try? await self?.writeWarmHints(attempt, route: route, host: host, connection: connection)
        }
    }

    private func writeWarmHints(_ attempt: AppleAgentWarmAttempt, route: AppleAgentSessionRoute,
                                host: AppleAgentIngestionHost, connection: AppleAgentIngestionConnection) async throws {
        guard !Task.isCancelled, connection.supportsWarm, !connection.isClosed, host.connection === connection,
              warmAttempts[route.hostID] === attempt, warmInstallations[route.source.sessionID] == host.registrationID,
              isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
              ContinuousClock.now - attempt.started < .seconds(20), !hasWaitingForegroundRead(on: connection) else { return }
        var seen = Set<AgentThreadID>()
        let targets = warmCandidates(route).filter {
            let sameAlias = $0.registrationID == host.registrationID && ingestionHosts[$0.key] === host
            let sameScope = $0.scope != nil && $0.scope == connection.contextScope
            return ($0.scope == nil ? sameAlias : sameScope) && seen.insert($0.thread).inserted
        }.prefix(2)
        let selected = Array(targets)
        guard !attempt.refined, selected != attempt.sent else { return }
        _ = try await connection.request(["kind": .string("warm"), "targets": .array(selected.map(\.wire)),
            "recent": .number(selected.count < 2 ? 1 : 0)], beforeSend: {
                guard self.warmAttempts[route.hostID] === attempt, self.warmInstallations[route.source.sessionID] == host.registrationID,
                      self.isNativeHostCurrent(host, sessionID: route.source.sessionID),
                      self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                      ContinuousClock.now - attempt.started < .seconds(20), !self.hasWaitingForegroundRead(on: connection) else { return false }
                if attempt.sent != nil { attempt.refined = true }
                attempt.sent = selected
                return true
            })
    }

    private func hasWaitingForegroundRead(on connection: AppleAgentIngestionConnection) -> Bool {
        if let owner = pendingSelectedWatch, ingestionHosts[owner.key]?.connection === connection {
            return true
        }
        return projectionTaskIDs.contains { thread, owner in
            guard let read = waitingProjectionReads[owner], projectionTasks[thread]?.isCancelled == false else { return false }
            return (read.connection ?? ingestionHosts[read.key]?.connection) === connection
        }
    }

    private func hasWaitingForegroundRead(sessionID: UUID) -> Bool {
        pendingSelectedWatch?.key.sessionID == sessionID ||
        outgoingReceiptLeases.keys.contains { threadRoutes[$0]?.binding.liveSessionID == sessionID } ||
        presentation.pendingSends.keys.contains { threadRoutes[$0]?.binding.liveSessionID == sessionID } ||
        projectionTaskIDs.contains { thread, owner in
            waitingProjectionReads[owner]?.key.sessionID == sessionID && projectionTasks[thread]?.isCancelled == false
        }
    }

    /// A foreground owner can join cancelled prefetch cleanup, or keep seeking
    /// after its first page. Waiting for the whole task would couple those lifetimes.
    private func yieldToForegroundReads(on connection: AppleAgentIngestionConnection) async throws {
        while !connection.isClosed && hasWaitingForegroundRead(on: connection) {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard !connection.isClosed else { throw AgentIngestionError.remote("disconnected") }
    }

    /// Reads the thread's page for `direction`; true when a seek landed the
    /// window apart from the newest page.
    @discardableResult
    private func projectNative(transcriptRef: String, providerID: AgentProviderID, threadID: AgentThreadID,
                               binding: AgentTerminalBinding, source: AgentSessionSource, cursor: String?, direction: String = "before",
                               seek: AgentSearchResult? = nil,
                               requiredConnection: AppleAgentIngestionConnection? = nil, owningHold: UUID? = nil,
                               pagedPrompt: AgentSearchResult? = nil, discovery: Bool = false) async throws -> Bool {
        try Task.checkCancellation()
        let readOwner = requiredConnection == nil ? projectionTaskIDs[threadID] : initialPrefetchTaskIDs[threadID]
        // The optional prefetch passes its connection and is not the read the view waits on.
        let stage = { (name: String) in if requiredConnection == nil { self.noteProjectionStage(threadID, name) } }
        let host: AppleAgentIngestionHost, connection: AppleAgentIngestionConnection
        stage("host")
        if let requiredConnection {
            guard !requiredConnection.isClosed,
                  let current = uniqueIngestionHosts(sessionID: source.sessionID).first(where: { $0.connection === requiredConnection })
            else { throw AgentActionError.staleBinding }
            host = current; connection = requiredConnection
        } else {
            (host, connection) = try await nativeHost(source: source, context: binding)
            if let readOwner { waitingProjectionReads[readOwner]?.connection = connection }
            if let owner = pendingSelectedWatch, owner.thread == threadID, owner.registrationID == source.registrationID,
               owner.generation == visibilityGeneration, ingestionHosts[owner.key] === host, owner.peer == nil,
               projectionTaskIDs[threadID] == readOwner, !Task.isCancelled {
                pendingSelectedWatch?.peer = ObjectIdentifier(connection)
            }
        }
        try Task.checkCancellation()
        guard providerID != .pi || connection.supportsPiSessions else { throw AgentIngestionError.remote("unsupportedPiReader") }
        guard providerID != .opencode || connection.supportsOpenCodeSessions else { throw AgentIngestionError.remote("unsupportedOpenCodeReader") }
        guard providerID != .kimi || connection.supportsKimiSessions else { throw AgentIngestionError.remote("unsupportedKimiReader") }
        func ownsReadSource() -> Bool {
            let currentOwner = requiredConnection == nil ? projectionTaskIDs[threadID] : initialPrefetchTaskIDs[threadID]
            return readOwner != nil && currentOwner == readOwner &&
                matchesReadSource(threadID, locator: transcriptRef, binding: binding, registrationID: source.registrationID)
        }
        guard ownsReadSource() else { throw AgentActionError.staleBinding }
        let changedLocator = host.handleLocators[threadID].map { $0 != transcriptRef } == true
        if host.threads[threadID] == nil || changedLocator {
            stage("resolve")
            let handle = try await connection.resolve(threadID, locator: transcriptRef,
                onReadStatus: { [weak self, weak host] status in
                    guard let self, let host, self.isNativeHostCurrent(host, sessionID: source.sessionID),
                          self.projectionTaskIDs[threadID] == readOwner,
                          self.isProjectionEndpointCurrent(binding, threadID: threadID,
                        registrationID: source.registrationID),
                        self.matchesReadSource(threadID, locator: transcriptRef, binding: binding, registrationID: source.registrationID)
                    else { return }
                    if self.presentationHolds[threadID]?.suspended == true {
                        self.handleNativeReadStatus(status, threadID: threadID, host: host)
                    } else { self.presentation.ingestionReadStatuses[threadID] = status }
                })
            guard !Task.isCancelled, ownsReadSource() else { throw AgentActionError.staleBinding }
            if let old = host.threads[threadID], old != handle {
                guard requiredConnection == nil, let readOwner, projectionTaskIDs[threadID] == readOwner,
                      host.handleLocators[threadID].map({ $0 != transcriptRef }) == true else { throw AgentActionError.staleBinding }
                try host.reserveHandles([(threadID, handle)], changingSources: [threadID])
                stage("release")
                guard try await releaseNativeWindow(threadID, host: host, connection: connection, evicted: false, replacing: readOwner)
                else { throw AgentActionError.staleBinding }
                try Task.checkCancellation()
                guard ownsReadSource(), isNativeHostCurrent(host, sessionID: source.sessionID),
                      host.connection === connection, !connection.isClosed else { throw AgentActionError.staleBinding }
                host.retireHandle(old, for: threadID)
            }
            guard ownsReadSource(), isNativeHostCurrent(host, sessionID: source.sessionID),
                  isProjectionEndpointCurrent(binding, threadID: threadID, registrationID: source.registrationID) else { throw AgentActionError.staleBinding }
            try claimNativeThread(threadID, host: host)
            try host.reserveHandles([(threadID, handle)], locators: [threadID: transcriptRef])
            host.threads[threadID] = handle
        } else { try claimNativeThread(threadID, host: host) }
        host.handleLocators[threadID] = transcriptRef
        if changedLocator { host.bootstrapped.remove(threadID) }
        guard let handle = host.threads[threadID] else { throw AgentIngestionError.malformedFrame }
        for peer in uniqueIngestionHosts() {
            if let release = peer.windowReleases[threadID] { _ = try await release.value }
        }
        func ownsCarrier() -> Bool {
            ingestionHosts[.init(sessionID: source.sessionID, binding: binding)] === host &&
                host.connection === connection && !connection.isClosed &&
                host.registrationID == source.registrationID && host.threads[threadID] == handle &&
                isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID) &&
                isRouteEndpointCurrent(binding, threadID: threadID, registrationID: source.registrationID)
        }
        func publishCommittedRoute() throws {
            guard ownsCarrier(), ownsReadSource(), host.handleLocators[threadID] == transcriptRef else {
                throw AgentActionError.staleBinding
            }
            projectionRoutes[threadID] = readRoute(for: threadID)
            initialProjectionRoutes.removeValue(forKey: threadID)
        }
        try Task.checkCancellation()
        guard ownsCarrier(), hasSurfaceDemand else { throw AgentActionError.staleBinding }
        let mayReclaim: @MainActor () -> Bool = {
            !discovery || self.isDisplayingThread(threadID) || self.pendingSelectedWatch?.thread == threadID
        }
        if !mayReclaim(), connection.atWindowCapacity || projectionRoutes[threadID] != nil ||
            (!host.windowOrder.contains(threadID) && Set(host.windowOrder).union(host.bootstrapped).count >= 4) {
            scheduleNativeInterests()
            return false
        }
        if requiredConnection == nil, direction == "bootstrap" || cursor != nil, presentation.ingestionCapacityThreads.contains(threadID) {
            presentation.ingestionCapacityThreads.remove(threadID)
        }
        // A host from before seeks reads no page around a match: the thread
        // opens at its newest page, as for a refused seek.
        let seeking = direction == "seek" && connection.supportsWindowSeek
        let openAtLatest = readerPlacesGivenUp.contains(threadID) && cursor == nil && seek == nil &&
            presentation.threadSnapshots[threadID]?.ingestionWindow?.atLiveHead == false
        if host.bootstrapped.contains(threadID), direction != "bootstrap", !openAtLatest, !seeking, cursor == nil,
           presentationHolds[threadID]?.suspended != true, host.handleLocators[threadID] == transcriptRef {
            await connection.waitForWatchCommit(handle)
            let window = await runtime.ingestionWindowSnapshot(for: threadID)
            guard ownsCarrier(), !Task.isCancelled, hasSurfaceDemand else { throw AgentActionError.staleBinding }
            if committedWindowPeers[threadID] == ObjectIdentifier(connection), connection.ownsWindow(handle, snapshot: window) {
                try publishCommittedRoute()
                if window?.atLiveHead == true { readerPlacesGivenUp.remove(threadID) }
                if DiagnosticLogStore.isVerboseEnabled {
                    DiagnosticLogStore.appendAgentCenter("v2-open provider=\(providerID.rawValue) direction=\(direction) reused=true")
                }
                if direction == "seek", let seek,
                   presentation.searchLanding.map({ $0.threadID == threadID && $0.recordID == seek.recordID }) == true,
                   presentation.threadSnapshots[threadID]?.ingestionWindow?.atLiveHead == false {
                    pendingLatestRequests.insert(threadID)
                }
                scheduleNativeInterests(); return false
            }
        }
        let relay = ObjectIdentifier(host)
        let readToken = readOwner ?? UUID()
        nativeWindowReads[readToken] = (relay, threadID)
        defer {
            nativeWindowReads.removeValue(forKey: readToken)
            if !isReadingNativeWindow(threadID, on: relay) { host.pausedThreads.remove(threadID) }
            scheduleNativeInterests()
        }
        stage("interest")
        if let pass = nativeInterestPasses[relay] {
            scheduleNativeInterests(for: host)
            if pass.thread == threadID { _ = await pass.operation?.result }
        }
        try Task.checkCancellation()
        stage("unsubscribe")
        // A control abandoned in flight leaves the remote watch unknown, so
        // the connection retires with every thread on it. Optional history is
        // cancelled by any tap or selection; its unsubscribe runs to the reply.
        _ = try await Task { try await connection.request(["kind": .string("unsubscribe"), "thread": .string(handle)]) }.value
        host.interests.removeValue(forKey: threadID)
        host.parkedWatches.remove(threadID)
        try Task.checkCancellation()
        let previous = await runtime.ingestionWindowSnapshot(for: threadID)
        guard ownsCarrier(), hasSurfaceDemand else { throw AgentActionError.staleBinding }
        if committedWindowPeers[threadID] != ObjectIdentifier(connection) || !connection.ownsWindow(handle, snapshot: previous) ||
            host.handleLocators[threadID] != transcriptRef ||
            presentationHolds[threadID]?.suspended == true {
            host.bootstrapped.remove(threadID)
        }
        let initial = !host.bootstrapped.contains(threadID) || direction == "bootstrap" || openAtLatest
        if initial, requiredConnection != nil {
            await connection.onResync?(handle)
            throw AgentActionError.staleBinding
        }
        var bootstrapMayOwnWindow = false
        if initial {
            try await reserveNativeWindow(threadID, host: host, connection: connection, mayReclaim: mayReclaim)
            host.initialPrefetchStarted.remove(threadID)
            // A bootstrap sizes the new window from this connection's hello.
            await runtime.setIngestionHostSegments(connection.maxWindowSegments, for: threadID.hostID, thread: threadID)
        }
        defer {
            if initial {
                host.windowReservations.remove(threadID)
                if !connection.hasAcknowledgedWindow(handle) {
                    if bootstrapMayOwnWindow, ownsCarrier() {
                        drainUncommittedBootstrap(threadID, handle: handle, host: host, connection: connection)
                    } else { host.windowOrder.removeAll { $0 == threadID } }
                }
            }
        }
        // Any other read that opens the thread here opens a reader who was in
        // history at their place instead (`readerPlace`), where the host can
        // read around a row.
        let place = initial && seek == nil && direction != "bootstrap" && requiredConnection == nil && connection.supportsWindowSeek
            && Self.seeksNatively(providerID) ? await readerPlace(threadID) : nil
        let target = seek ?? place
        if DiagnosticLogStore.isVerboseEnabled {
            DiagnosticLogStore.appendAgentCenter("v2-open provider=\(providerID.rawValue) direction=\(direction) initial=\(initial) seek=\(seek != nil) place=\(place?.recordID ?? "-") givenUp=\(readerPlacesGivenUp.contains(threadID))")
        }
        let begunReplacement: UUID?
        if initial, place == nil, requiredConnection == nil, seek == nil, direction != "bootstrap", !openAtLatest {
            begunReplacement = beginReplacementHold(threadID, connection: connection)
        } else { begunReplacement = nil }
        // A seek that opens the thread here reads its newest page first; the
        // detail shows none of it (`presentationHolds`).
        let replacementToken = requiredConnection == nil ? begunReplacement : owningHold
        let hold = replacementToken == nil && (seeking || place != nil) && initial && requiredConnection == nil ? UUID() : nil
        if let hold {
            presentationHoldDeadlines.removeValue(forKey: threadID)?.cancel()
            presentationHoldDeadlineDueTimes.removeValue(forKey: threadID)
            presentationHolds[threadID] = .init(token: hold, ownerTaskID: projectionTaskIDs[threadID], replacement: nil,
                positions: presentedTranscriptPositions[threadID] ?? .init())
        }
        let pageHoldToken = hold ?? replacementToken
        var outcome = NativeSeekOutcome.interrupted
        defer {
            if Task.isCancelled || connection.isClosed, let replacementToken, readOwner != nil,
               (requiredConnection == nil ? projectionTaskIDs[threadID] : initialPrefetchTaskIDs[threadID]) == readOwner {
                protectInterruptedReplacement(threadID, token: replacementToken)
            }
            if let hold {
                // An interrupted read leaves the place, and the rows before,
                // to the next read; any other end settles it. A place that
                // did not land leaves no landing behind.
                let kept = place != nil && outcome == .interrupted
                if let place, presentationHolds[threadID]?.token == hold {
                    if outcome == .ended { readerPlaces.removeValue(forKey: threadID) }
                    if outcome != .landed, let landing = presentation.searchLanding, landing.threadID == threadID,
                       !landing.marked, landing.recordID == place.recordID { presentation.dropSearchLanding(threadID) }
                }
                releasePresentationHold(threadID, hold, shows: !kept)
            }
        }
        if initial || cursor != nil {
            let window = await runtime.ingestionWindowSnapshot(for: threadID)
            var fields: [String: AgentJSONValue] = ["kind": .string("window.read"), "operation": .string(initial ? "bootstrap" : direction),
                "thread": .string(handle), "windowVersion": .number(Decimal(initial ? 0 : window?.version ?? 0))]
            if !initial, let cursor { fields["cursor"] = .string(cursor) }
            var limit = 100
            var reclaimed = false
            while true {
            fields["limit"] = .number(Decimal(limit))
            stage("read")
            let reply: AppleAgentIngestionConnection.Reply
            var capacityStatus: AgentIngestionReadStatus?
            do {
                if initial { bootstrapMayOwnWindow = true }
                reply = try await connection.request(fields, onReadStatus: { if $0.code == "windowCapacity" { capacityStatus = $0 } })
            } catch AgentIngestionError.remote("windowCapacity") where initial {
                bootstrapMayOwnWindow = false
                guard mayReclaim() else { return false }
                if !reclaimed, ownsCarrier(), !Task.isCancelled, hasSurfaceDemand,
                   (try? await reclaimNativeWindow(on: host, connection: connection, except: threadID, whenNeeded: mayReclaim)) == true {
                    try Task.checkCancellation()
                    guard ownsCarrier(), hasSurfaceDemand else { throw AgentActionError.staleBinding }
                    reclaimed = true
                    continue
                }
                try Task.checkCancellation()
                if let capacityStatus, ownsCarrier() { handleNativeReadStatus(capacityStatus, threadID: threadID, host: host) }
                throw AgentIngestionError.remote("windowCapacity")
            }
            if requiredConnection == nil, projectionTaskIDs[threadID] == readOwner {
                let bytesRead = reply.object["bytesRead"]?.numberValue.map { NSDecimalNumber(decimal: $0).uint64Value }
                openTimings[threadID]?.note(reply.timing, records: reply.page?.records.count ?? 0, bytesRead: bytesRead)
            }
            guard let page = reply.page else { throw AgentIngestionError.malformedFrame }
            guard !Task.isCancelled, ownsCarrier(), ownsReadSource(),
                  hasSurfaceDemand else {
                if let transaction = page.ingestion?.requestID { try? await connection.cancelWindow(transaction, thread: handle) }
                throw AgentActionError.staleBinding
            }
            if let pagedPrompt, !isPagingToPrompt(pagedPrompt) {
                if let transaction = page.ingestion?.requestID { try? await connection.cancelWindow(transaction, thread: handle) }
                return false
            }
            stage("apply")
            let (applied, committed) = await applyWindowPage(page, to: threadID, owningHold: pageHoldToken, whenCurrent: {
                !Task.isCancelled && self.hasSurfaceDemand && ownsCarrier() && ownsReadSource()
            })
            if !applied.accepted {
                if let transaction = page.ingestion?.requestID { try? await connection.cancelWindow(transaction, thread: handle) }
                try Task.checkCancellation()
                if applied == .capacityExceeded {
                    if let replacementToken { endReplacementHold(threadID, token: replacementToken, shows: true) }
                    guard limit > 1 else { throw AgentIngestionError.capacityExceeded }
                    limit = max(1, limit / 2); continue
                }
                // Cache eviction can invalidate a navigation already on the
                // wire. Keep its presented range protected through bootstrap.
                if applied == .resyncRequired, !initial, let replacementToken,
                   presentationHolds[threadID]?.token == replacementToken {
                    await connection.onResync?(handle)
                }
                host.bootstrapped.remove(threadID); throw AgentIngestionError.remote("resyncRequired")
            }
            // A cancellation after Core accepted this page still finalizes its
            // ACK. Explicit navigation joins only this local cleanup, never the
            // remaining optional history requests.
            guard let committed else { throw AgentIngestionError.staleEpoch }
            stage("ack")
            try await connection.acknowledgeWindow(page, thread: handle, snapshot: committed)
            // A seek keeps foreground priority through the landing page's ACK.
            if requiredConnection == nil, target == nil, let readOwner { waitingProjectionReads.removeValue(forKey: readOwner) }
            try publishCommittedRoute()
            host.bootstrapped.insert(threadID)
            if initial, committed.atLiveHead, requiredConnection == nil { readerPlacesGivenUp.remove(threadID) }
            host.evictedWindows.remove(threadID)
            committedWindowPeers[threadID] = ObjectIdentifier(connection)
            if initial, mayReclaim(), isDisplayingThread(threadID) || presentation.selectedThreadID == threadID { noteWindowSelection(threadID) }
            try Task.checkCancellation()
            guard hasSurfaceDemand else { throw AgentActionError.staleBinding }
            if let route = readRoute(for: threadID) {
                promptScanPageSucceeded(threadID, sourceIdentity: page.sourceIdentity, snapshot: committed,
                    from: route, host: host, connection: connection, handle: handle)
            }
            if initial, providerID == .codex {
                // Provider names are out-of-band metadata. The first page is
                // already committed, and metadata failure must not erase it.
                if host.metadataTasks[threadID] == nil {
                    let taskID = UUID()
                    let task = Task(priority: .utility) { @MainActor [weak self, weak host, weak connection] in
                        defer {
                            if host?.metadataTasks[threadID]?.id == taskID { host?.metadataTasks.removeValue(forKey: threadID) }
                        }
                        guard let self, let host, let connection else { return }
                        do {
                            try await self.yieldToForegroundReads(on: connection)
                            guard host.metadataTasks[threadID]?.id == taskID, host.connection === connection,
                                  self.isNativeHostCurrent(host, sessionID: source.sessionID),
                                  self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
                                  let current = self.projectionRoutes[threadID] ?? self.historicalRoutes[threadID],
                                  self.ingestionHosts[AppleAgentIngestionHostKey(sessionID: current.source.sessionID, binding: current.binding)] === host,
                                  host.threads[threadID] == handle, self.isSearchRouteCurrent(current, threadID: threadID) else { return }
                            _ = try await connection.request(["kind": .string("summary"), "thread": .string(handle)])
                        } catch { /* Metadata is best effort. */ }
                    }
                    host.metadataTasks[threadID] = (taskID, task)
                }
            }
            break
            }
        }
        if seeking || place != nil, let target {
            stage("seek")
            outcome = try await seekNative(target, handle: handle, host: host, connection: connection, binding: binding,
                                           source: source, owningHold: pageHoldToken, readOwner: readOwner)
        } else { outcome = .ended }
        return outcome == .landed
    }

    @discardableResult
    func cancelInitialPrefetch(_ threadID: AgentThreadID) -> Task<Void, Never>? {
        let task = initialPrefetchTasks[threadID]
        if task != nil, presentationHolds[threadID]?.suspended != true { finishReplacementHold(threadID, shows: false) }
        task?.cancel()
        // Keep it addressable until its defer releases the native read pause.
        // An explicit page request may join that cleanup; Send never joins it.
        return task
    }

    /// Marks where the thread's projection read waits; nil `taskID` marks
    /// whichever projection read is current.
    func noteProjectionStage(_ threadID: AgentThreadID, taskID: UUID? = nil, _ stage: String) {
        guard let current = projectionTaskIDs[threadID], taskID.map({ $0 == current }) ?? true else { return }
        projectionStages[threadID] = stage
        openTimings[threadID]?.enter(stage)
    }

    func cancelInitialPrefetches(except retained: AgentThreadID? = nil) {
        for thread in initialPrefetchTasks.keys where thread != retained { cancelInitialPrefetch(thread) }
    }

    func clearNativeReadFailure(_ threadID: AgentThreadID) {
        if presentation.ingestionReadStatuses[threadID] != nil { presentation.ingestionReadStatuses.removeValue(forKey: threadID) }
        ingestionReadRetryTasks.removeValue(forKey: threadID)?.task.cancel()
        ingestionReadFailureCounts.removeValue(forKey: threadID)
        ingestionRetryPageRequests.removeValue(forKey: threadID)
        ingestionManualReadThreads.remove(threadID)
    }

    func cancelNativeReadRetries() {
        ingestionReadRetryTasks.values.forEach { $0.task.cancel() }
        ingestionReadRetryTasks.removeAll()
        ingestionRetryPageRequests.removeAll()
    }

    func handleNativeReadStatus(_ status: AgentIngestionReadStatus, threadID: AgentThreadID, host: AppleAgentIngestionHost) {
        let changed = presentation.ingestionReadStatuses[threadID] != status
        if changed { presentation.ingestionReadStatuses[threadID] = status }
        guard !status.isProgress else { return }
        // The status code is the host's allowlisted classifier token, never
        // transcript content. Without it a failed read logs only "transport".
        // One slash-joined token (see diagnosticToken for the sanitizer
        // rule). Repeats of an unchanged status (a resync churn loop) add
        // nothing and stay out of the log.
        if changed {
            DiagnosticLogStore.appendAgentCenter(
                "v2-read-status provider=\(threadID.providerID.rawValue) status=\(Self.diagnosticToken([status.state.rawValue, status.domain.rawValue, status.recovery.rawValue, Self.diagnosticCode(status.code)]))"
            )
        }
        switch status.recovery {
        case .continue: break
        case .manual:
            finishReplacementHold(threadID, shows: true)
            ingestionManualReadThreads.insert(threadID)
            finishSelectedWatchRestore(selectedWatchOwner(threadID, host: host))
            ingestionReadRetryTasks.removeValue(forKey: threadID)?.task.cancel()
            ingestionRetryPageRequests.removeValue(forKey: threadID)
            pendingProjectionRefreshes.remove(threadID)
            pendingHistoryRequests.remove(threadID)
            pendingFillRequests.remove(threadID)
            pendingLatestRequests.remove(threadID)
            if let seek = pendingSeekRequests.removeValue(forKey: threadID) {
                presentation.abandonSearchLanding(threadID, recordID: seek.recordID)
            }
            cancelInitialPrefetch(threadID)
            scheduleNativeInterests()
        case .retryRead:
            finishReplacementHold(threadID, shows: true)
            cancelInitialPrefetch(threadID)
            scheduleNativeReadRetry(threadID)
        case .renewConnection:
            finishReplacementHold(threadID, shows: true)
            let affected = Array(host.threads.keys)
            discardNativeHost(host)
            restartNativeInventoryAfterConnectionLoss(sessionID: host.binding.liveSessionID)
            for thread in affected { scheduleNativeReadRetry(thread) }
        case .rebootstrap:
            // The connection's onResync callback owns rebootstrap ordering.
            ingestionManualReadThreads.remove(threadID)
            ingestionReadRetryTasks.removeValue(forKey: threadID)?.task.cancel()
            ingestionRetryPageRequests.removeValue(forKey: threadID)
        }
    }

    private func scheduleNativeReadRetry(_ threadID: AgentThreadID) {
        guard AgentCenterV2ReadPolicy.allows(isEnabled: isEnabled, applicationActive: applicationActive, hasSurfaceDemand: hasSurfaceDemand),
              presentation.selectedThreadID == threadID || ingestionOpenDetails.contains(threadID) || ingestionVisibleCards.contains(threadID),
              !ingestionManualReadThreads.contains(threadID), ingestionReadRetryTasks[threadID] == nil,
              let route = projectionRoutes[threadID] ?? historicalRoutes[threadID] else { return }
        let failures = min(ingestionReadFailureCounts[threadID, default: 0] + 1, 32)
        ingestionReadFailureCounts[threadID] = failures
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(AgentIngestionReadRetryPolicy.delayMilliseconds(consecutiveFailures: failures))) }
            catch { return }
            guard let self, self.ingestionReadRetryTasks[threadID]?.id == id else { return }
            self.ingestionReadRetryTasks.removeValue(forKey: threadID)
            guard self.isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID),
                  !self.ingestionManualReadThreads.contains(threadID),
                  self.presentation.selectedThreadID == threadID || self.ingestionOpenDetails.contains(threadID) || self.ingestionVisibleCards.contains(threadID) else { return }
            for host in self.uniqueIngestionHosts(sessionID: route.source.sessionID) {
                // Demand is unchanged, so a pass already past this thread must
                // start over to subscribe it again.
                if let handle = host.threads[threadID], host.connection?.isSubscribed(handle) == false,
                   host.interests.removeValue(forKey: threadID) != nil {
                    host.interestRevision &+= 1
                }
            }
            if self.presentation.selectedThreadID == threadID || self.ingestionOpenDetails.contains(threadID) {
                let retry = self.ingestionRetryPageRequests.removeValue(forKey: threadID)
                self.project(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: threadID,
                    binding: route.binding, source: route.source, cursor: retry?.cursor, nativeDirection: retry?.direction ?? "before")
            } else {
                let closed = self.uniqueIngestionHosts(sessionID: route.source.sessionID).filter { $0.connection?.isClosed == true }
                if !closed.isEmpty {
                    for host in closed { self.discardNativeHost(host) }
                    self.restartNativeInventoryAfterConnectionLoss(sessionID: route.source.sessionID)
                }
                self.startNativeInventory(sessionID: route.source.sessionID)
            }
            self.scheduleNativeInterests()
        }
        ingestionReadRetryTasks[threadID] = (id, task)
    }

    private func scheduleInitialProjectionRetry(_ threadID: AgentThreadID, route: AppleAgentProjectionRoute) {
        guard ingestionReadRetryTasks[threadID] == nil else { return }
        let failures = ingestionReadFailureCounts[threadID, default: 0]
        guard failures < 5 else {
            ingestionManualReadThreads.insert(threadID)
            return
        }
        ingestionReadFailureCounts[threadID] = failures + 1
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(500 << failures)) } catch { return }
            guard let self, self.ingestionReadRetryTasks[threadID]?.id == id else { return }
            self.ingestionReadRetryTasks.removeValue(forKey: threadID)
            guard self.initialProjectionRoutes[threadID]?.matchesInventorySource(transcriptRef: route.transcriptRef,
                      binding: route.binding, registrationID: route.source.registrationID) == true,
                  self.isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID)
            else { return }
            self.project(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: threadID,
                binding: route.binding, source: route.source, cursor: nil, discovery: true)
        }
        ingestionReadRetryTasks[threadID] = (id, task)
    }

    private func restartNativeInventoryAfterConnectionLoss(sessionID: UUID) {
        let key = "\(sessionID.uuidString):native"
        inventoryTasks.removeValue(forKey: key)?.cancel()
        inventoryTaskIDs.removeValue(forKey: key)
        inventoryRetryAfter.removeValue(forKey: key)
        inventoryRetryTasks.removeValue(forKey: sessionID)?.cancel()
    }

    private func scheduleInitialPrefetch(threadID: AgentThreadID, route: AppleAgentProjectionRoute,
                                         nativeConnection: AppleAgentIngestionConnection? = nil) {
        guard hasSurfaceDemand, applicationActive, initialPrefetchTasks[threadID] == nil, presentationHolds[threadID]?.suspended != true,
              pendingSelectedWatch == nil || presentationHolds[threadID]?.replacement != nil,
              presentation.selectedThreadID == threadID || ingestionOpenDetails.contains(threadID) else { return }
        if let nativeConnection {
            guard let host = uniqueIngestionHosts(sessionID: route.source.sessionID).first(where: { $0.connection === nativeConnection }),
                  host.initialPrefetchStarted.insert(threadID).inserted || presentationHolds[threadID]?.replacement != nil else { return }
        }
        let taskID = UUID()
        initialPrefetchTaskIDs[threadID] = taskID
        let foreground = projectionTasks[threadID]
        let replacementToken = presentationHolds[threadID]?.replacement == nil ? nil : presentationHolds[threadID]?.token
        initialPrefetchTasks[threadID] = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            var rearmUnusedPrefetch = false
            defer {
                if self.initialPrefetchTaskIDs[threadID] == taskID {
                    self.initialPrefetchTasks.removeValue(forKey: threadID)
                    self.initialPrefetchTaskIDs.removeValue(forKey: threadID)
                    // A pending send can retire this owner before it reads any
                    // history. Return that unused budget only after ownership ends.
                    if rearmUnusedPrefetch, let nativeConnection {
                        for host in self.ingestionHosts.values where host.connection === nativeConnection {
                            host.initialPrefetchStarted.remove(threadID)
                        }
                    }
                    self.scheduleNativeInterests()
                    if replacementToken != nil { self.drainReplacementNavigation(threadID) }
                    if self.pendingFillRequests.remove(threadID) != nil { self.requestOlderPage(threadID, fill: true) }
                }
            }
            await foreground?.value
            var completedPages = 1
            var requestedCursor: String?
            do {
                while true {
                    try Task.checkCancellation()
                    let snapshot = await self.runtime.snapshot(for: threadID)
                    let current = self.initialPrefetchTaskIDs[threadID] == taskID &&
                        (self.presentation.selectedThreadID == threadID || self.ingestionOpenDetails.contains(threadID)) &&
                        self.isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID) &&
                        (nativeConnection == nil || (nativeConnection?.isClosed == false && snapshot?.ingestionWindow?.epoch == nativeConnection?.epoch))
                    let priorityDemand = self.projectionTasks[threadID] != nil || self.outgoingReceiptLeases[threadID] != nil ||
                        self.pendingHistoryRequests.contains(threadID) || self.pendingLatestRequests.contains(threadID) ||
                        self.presentation.pendingSends[threadID] != nil || self.presentation.ingestionCapacityThreads.contains(threadID) ||
                        self.ingestionManualReadThreads.contains(threadID) || self.ingestionReadRetryTasks[threadID] != nil
                    let replacement = self.presentationHolds[threadID]?.token == replacementToken
                        ? self.presentationHolds[threadID]?.replacement : nil
                    let replacing = replacement != nil
                    let allowed = replacing ? current :
                        AgentInitialLoadPolicy.shouldPrefetch(completedPages: completedPages,
                            hasOlder: snapshot?.hasMore == true, isCurrent: current, hasPriorityDemand: priorityDemand)
                    if replacing, self.presentation.pendingSends[threadID] != nil || self.outgoingReceiptLeases[threadID] != nil {
                        rearmUnusedPrefetch = completedPages == 1
                        if let replacementToken { self.endReplacementHold(threadID, token: replacementToken, shows: true) }
                        return
                    }
                    guard allowed, let cursor = snapshot?.cursor else { return }
                    if !replacing, let nativeConnection, self.hasWaitingForegroundRead(on: nativeConnection) {
                        try await self.yieldToForegroundReads(on: nativeConnection)
                        continue // Recheck the cursor, ownership and demand with the same page budget.
                    }
                    requestedCursor = cursor
                    if let nativeConnection {
                        try await self.projectNative(transcriptRef: route.transcriptRef, providerID: route.providerID,
                            threadID: threadID, binding: route.binding, source: route.source, cursor: cursor,
                            requiredConnection: nativeConnection, owningHold: replacementToken)
                    } else {
                        let isCurrent: @MainActor @Sendable (AgentTerminalBinding) -> Bool = { [weak self] binding in
                            self?.isProjectionEndpointCurrent(binding, threadID: threadID, registrationID: route.source.registrationID) == true
                        }
                        guard case .available(let factory) = route.source.projectorExecAvailability(route.binding, isCurrent),
                              let request = AgentProjectionRequest(kind: .project, providerID: route.providerID,
                                transcriptRef: route.transcriptRef, cursor: cursor,
                                limitBytes: AgentProjectionRequest.maximumBytes, limitRecords: AgentProjectionRequest.maximumRecords)
                        else { return }
                        let exec = AppleAgentStreamingExecPort(binding: route.binding, factory: factory)
                        let channel = AppleAgentRemoteDataChannel(binding: route.binding,
                            endpoint: AppleAgentProjectionEndpoint.projector(exec: exec, searchThreadID: threadID))
                        for try await page in try await channel.project(request) {
                            try Task.checkCancellation()
                            guard self.initialPrefetchTaskIDs[threadID] == taskID, isCurrent(route.binding),
                                  await self.apply(page: page, to: threadID, owningHold: replacementToken).accepted else { return }
                        }
                    }
                    completedPages += 1
                }
            } catch {
                guard self.initialPrefetchTaskIDs[threadID] == taskID,
                      self.isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID) else { return }
                if self.presentation.ingestionReadStatuses[threadID]?.recovery == .retryRead, let requestedCursor {
                    self.ingestionRetryPageRequests[threadID] = (requestedCursor, "before")
                }
                if let replacementToken {
                    if error is CancellationError || nativeConnection?.isClosed == true {
                        self.protectInterruptedReplacement(threadID, token: replacementToken)
                    } else { self.endReplacementHold(threadID, token: replacementToken, shows: true) }
                }
                if error is CancellationError { return }
                // Optional history leaves the acknowledged newest page usable.
                DiagnosticLogStore.appendAgentCenter("v2-initial-history result=stopped provider=\(route.providerID.rawValue)")
            }
        }
    }

    func parkNativeInterests() {
        for host in uniqueIngestionHosts() {
            host.metadataTasks.values.forEach { $0.task.cancel() }
            host.metadataTasks.removeAll()
            host.connection?.parkWatches()
            host.watchGeneration &+= 1
            host.parkedWatches.formUnion(host.interests.keys)
        }
        scheduleNativeInterests()
    }

    func beginSelectedWatchRestore(_ thread: AgentThreadID) {
        guard pendingSelectedWatch == nil, applicationActive, hasSurfaceDemand, presentation.selectedThreadID == thread,
              presentation.threadSnapshots[thread]?.ingestionWindow != nil,
              let route = readRoute(for: thread),
              isProjectionEndpointCurrent(route.binding, threadID: thread, registrationID: route.source.registrationID),
              presentationHolds[thread] == nil, !ingestionManualReadThreads.contains(thread),
              !presentation.ingestionCapacityThreads.contains(thread), ingestionReadRetryTasks[thread] == nil,
              outgoingReceiptLeases[thread] == nil else { return }
        let key = AppleAgentIngestionHostKey(sessionID: route.source.sessionID, binding: route.binding)
        let host = ingestionHosts[key]
        let peer = host?.connection.flatMap { $0.isClosed ? nil : ObjectIdentifier($0) }
        if let host, let handle = host.threads[thread], host.interests[thread] == true, !host.parkedWatches.contains(thread),
           host.connection?.isSubscribed(handle) == true { return }
        pendingSelectedWatch = .init(thread: thread, key: key, registrationID: route.source.registrationID,
                                     generation: visibilityGeneration, peer: peer)
        refreshVisibleTranscript(thread)
        pendingSelectedWatch?.readTaskID = projectionTaskIDs[thread]
    }

    private func selectedWatchOwner(_ thread: AgentThreadID, host: AppleAgentIngestionHost) -> SelectedWatchRestore? {
        guard let owner = pendingSelectedWatch, owner.thread == thread, owner.generation == visibilityGeneration,
              owner.registrationID == host.registrationID, ingestionHosts[owner.key] === host,
              let connection = host.connection, ObjectIdentifier(connection) == owner.peer else { return nil }
        return owner
    }

    func finishSelectedWatchRestore(_ owner: SelectedWatchRestore?) {
        guard let owner, pendingSelectedWatch?.id == owner.id else { return }
        pendingSelectedWatch = nil
        scheduleNativeInterests()
        guard hasSurfaceDemand, applicationActive else { return }
        refreshDirtyInventories()
        if searchAwaitsRerun { scheduleSearch(query: presentation.searchQuery) }
        scheduleTrailingLaunchTargetsRefresh()
    }

    private func refreshDirtyInventories() {
        guard pendingSelectedWatch == nil, hasSurfaceDemand, applicationActive, !dirtyInventoryHosts.isEmpty else { return }
        let listers = nativeInventoryListers()
        let dirty = dirtyInventoryHosts
        for (id, route) in sessionRoutes where dirty.contains(route.hostID) {
            startInventory(sessionID: id, native: listers.contains(id))
        }
    }

    func scheduleNativeInterests() {
        for host in uniqueIngestionHosts() { scheduleNativeInterests(for: host) }
    }

    private func isReadingNativeWindow(_ thread: AgentThreadID, on relay: ObjectIdentifier) -> Bool {
        nativeWindowReads.values.contains { $0.relay == relay && $0.thread == thread }
    }

    private func scheduleNativeInterests(for host: AppleAgentIngestionHost) {
        let sessionID = host.binding.liveSessionID
        guard isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID), isNativeHostCurrent(host, sessionID: sessionID),
              let connection = host.connection, !connection.isClosed else { return }
        let relay = ObjectIdentifier(host)
        let reading = Set(nativeWindowReads.values.compactMap { $0.relay == relay ? $0.thread : nil }).union(host.windowReleases.keys)
        for thread in host.evictedWindows.subtracting(reading) where projectionTasks[thread] == nil && initialPrefetchTasks[thread] == nil &&
            outgoingReceiptLeases[thread] == nil && presentation.pendingSends[thread] == nil && host.drainingEvictions.insert(thread).inserted {
            Task {
                defer { host.drainingEvictions.remove(thread) }
                while host.evictedWindows.contains(thread), !connection.isClosed {
                    do {
                        _ = try await releaseNativeWindow(thread, host: host, connection: connection, evicted: true)
                        return
                    } catch AgentIngestionError.remote(let code) where ["busy", "controlBusy", "windowBusy"].contains(code) {
                        try? await Task.sleep(for: .milliseconds(400))
                    } catch { return }
                }
            }
        }
        var details = ingestionOpenDetails
        if let returningDetail, hasSurfaceDemand { details.insert(returningDetail) }
        let candidates = hasSurfaceDemand ? ingestionVisibleCards.union(details) : []
        let ordered = candidates.filter {
            host.threads[$0] != nil && !reading.contains($0) && !host.evictedWindows.contains($0) && !host.pausedThreads.contains($0) &&
                !presentation.ingestionCapacityThreads.contains($0) && !ingestionManualReadThreads.contains($0) &&
                ingestionReadRetryTasks[$0] == nil && presentationHolds[$0]?.replacement == nil &&
                matchesWindowRoute($0, on: host)
        }.sorted { left, right in
            if left == presentation.selectedThreadID { return right != left }
            if right == presentation.selectedThreadID { return false }
            if details.contains(left) != details.contains(right) { return details.contains(left) }
            return (host.threads[left] ?? "") < (host.threads[right] ?? "")
        }.prefix(64)
        let desired = Set(ordered)
        let draining = reading.filter { host.interests[$0] != nil || nativeInterestPasses[relay]?.thread == $0 }
        let parked = host.parkedWatches.intersection(host.interests.keys).subtracting(reading)
        let admissions = ordered.filter { pendingSelectedWatch == nil || (host.bootstrapped.contains($0) && selectedWatchOwner($0, host: host) != nil) }
        let demand = AppleNativeInterestPass.Demand(desired: desired, ordered: Array(admissions),
            fast: desired.intersection(details).intersection(host.bootstrapped), parked: parked, draining: draining)
        if let pass = nativeInterestPasses[relay] {
            if pass.demand != demand {
                pass.demand = demand
                host.interestRevision &+= 1
            }
            return
        }
        guard !parked.isEmpty || host.interests.keys.contains(where: { !desired.contains($0) && !reading.contains($0) }) ||
                admissions.contains(where: { host.interests[$0] != demand.fast.contains($0) }) else { return }

        let pass = AppleNativeInterestPass(demand)
        nativeInterestPasses[relay] = pass
        host.interestRevision &+= 1
        host.interestTask = Task { @MainActor [weak self] in
            defer {
                self?.nativeInterestPasses.removeValue(forKey: relay)
                host.interestTask = nil
            }
            guard let self else { return }
            interestPass: repeat {
                let revision = host.interestRevision
                let demand = pass.demand
                var retryDrain = false
                do {
                    let desired = demand.desired
                    let obsolete = host.interests.keys.filter { !desired.contains($0) && !demand.draining.contains($0) }
                    for thread in Set(obsolete).union(demand.parked) {
                        guard revision == host.interestRevision else { continue interestPass }
                        guard let handle = host.threads[thread], host.interests[thread] != nil,
                              !desired.contains(thread) || host.parkedWatches.contains(thread) else { continue }
                        do {
                            try await pass.perform(thread) {
                                try await self.updateNativeWatch(thread, handle: handle, fast: nil, host: host,
                                                                 connection: connection, pass: pass, revision: revision)
                            }
                        } catch {
                            if connection.isClosed || Task.isCancelled { return }
                            retryDrain = true
                        }
                    }
                    for thread in demand.ordered {
                        guard revision == host.interestRevision else { continue interestPass }
                        let fast = demand.fast.contains(thread)
                        guard host.interests[thread] != fast, !host.parkedWatches.contains(thread), !self.isReadingNativeWindow(thread, on: relay),
                              let handle = host.threads[thread] else { continue }
                        try await pass.perform(thread) {
                            try await self.updateNativeWatch(thread, handle: handle, fast: fast, host: host,
                                                             connection: connection, pass: pass, revision: revision)
                        }
                    }
                } catch AgentIngestionError.remote("busy") {
                    retryDrain = true
                } catch { /* A failed admission ends with its owner. */ }
                if retryDrain, revision == host.interestRevision {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    self.scheduleNativeInterests(for: host)
                    continue interestPass
                }
                if revision == host.interestRevision { return }
            } while !Task.isCancelled
        }
    }

    private func matchesWindowRoute(_ thread: AgentThreadID, on host: AppleAgentIngestionHost) -> Bool {
        guard let route = readRoute(for: thread) else { return true }
        let key = AppleAgentIngestionHostKey(sessionID: route.source.sessionID, binding: route.binding)
        guard route.source.registrationID == host.registrationID, ingestionHosts[key] === host else { return false }
        return host.handleLocators[thread].map { $0 == route.transcriptRef } ?? true
    }

    private func updateNativeWatch(_ thread: AgentThreadID, handle: String, fast: Bool?, host: AppleAgentIngestionHost,
                                   connection: AppleAgentIngestionConnection, pass: AppleNativeInterestPass, revision: UInt64) async throws {
        func current() -> Bool {
            !Task.isCancelled && host.connection === connection && !connection.isClosed &&
                isNativeHostCurrent(host, sessionID: host.binding.liveSessionID) && host.threads[thread] == handle &&
                isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID)
        }
        guard current(), revision == host.interestRevision else { return }
        if let fast {
            let restore = fast ? selectedWatchOwner(thread, host: host) : nil
            var request: [String: AgentJSONValue] = ["kind": .string("subscribe"), "thread": .string(handle),
                "interest": .string(fast ? "fast" : "slow")]
            let generation = host.watchGeneration
            if fast {
                await connection.waitForWatchCommit(handle)
                let snapshot = await runtime.ingestionWindowSnapshot(for: thread)
                guard current(), revision == host.interestRevision else { return }
                guard committedWindowPeers[thread] == ObjectIdentifier(connection), let window = snapshot,
                      let cursor = window.liveCursor, connection.ownsWindow(handle, snapshot: window) else {
                    host.bootstrapped.remove(thread)
                    if projectionTasks[thread] == nil { refreshVisibleTranscript(thread) }
                    return
                }
                request["liveCursor"] = .string(cursor)
                request["windowVersion"] = .number(Decimal(window.version))
            }
            await connection.waitForControl(handle)
            guard current(), revision == host.interestRevision else { return }
            do {
                _ = try await connection.request(request, beforeSend: {
                    current() && self.hasSurfaceDemand && generation == host.watchGeneration &&
                        self.matchesWindowRoute(thread, on: host) &&
                        (pass.demand.ordered.contains(thread) || pass.demand.draining.contains(thread))
                })
            } catch AgentIngestionError.remote(let code) where code == "busy" || code == "controlBusy" {
                throw AgentIngestionError.remote("busy")
            }
            catch { finishSelectedWatchRestore(restore); throw error }
            guard current() else { return }
            host.interests[thread] = fast
            if generation != host.watchGeneration { host.parkedWatches.insert(thread) }
            // A valid ACK survives a sibling's revision. A manual reader that
            // arrived in the meantime owns its own watch drain.
            let wanted = pass.demand.desired.contains(thread) && pass.demand.fast.contains(thread) == fast
            if !pass.revoked, generation == host.watchGeneration, connection.isSubscribed(handle),
               wanted || pass.demand.draining.contains(thread) {
                if fast, let owner = selectedWatchOwner(thread, host: host), restore?.id != owner.id {
                    host.parkedWatches.insert(thread)
                    scheduleNativeInterests(for: host)
                } else { finishSelectedWatchRestore(restore) }
                return
            }
            host.parkedWatches.insert(thread)
            scheduleNativeInterests(for: host)
            return
        }
        // A refused local control still belongs to the caller that sent it.
        // Resume the drain when that caller finishes and recheck its owner.
        await connection.waitForControl(handle)
        guard current(), revision == host.interestRevision else { return }
        _ = try await connection.request(["kind": .string("unsubscribe"), "thread": .string(handle)])
        if current() {
            host.interests.removeValue(forKey: thread)
            host.parkedWatches.remove(thread)
        }
    }

    private func reserveNativeWindow(_ thread: AgentThreadID, host: AppleAgentIngestionHost,
                                     connection: AppleAgentIngestionConnection, mayReclaim: @escaping @MainActor () -> Bool) async throws {
        // Recheck the count on the actor after each release. Two bootstraps
        // waiting on the same victim cannot both take its slot.
        while !host.bootstrapped.contains(thread), !host.windowOrder.contains(thread), Set(host.windowOrder).union(host.bootstrapped).count >= 4 {
            guard mayReclaim() else { throw CancellationError() }
            let released: Bool
            if let other = host.windowReleases.values.first { released = try await other.value }
            else { released = try await reclaimNativeWindow(on: host, connection: connection, except: thread, whenNeeded: mayReclaim) }
            try Task.checkCancellation()
            guard hasSurfaceDemand, isNativeHostCurrent(host, sessionID: host.binding.liveSessionID),
                  !connection.isClosed else { throw AgentActionError.staleBinding }
            guard released else {
                if let route = initialProjectionRoutes[thread] { scheduleInitialProjectionRetry(thread, route: route) }
                else { scheduleNativeReadRetry(thread) }
                throw AgentIngestionError.remote("windowCapacity")
            }
        }
        if !host.windowOrder.contains(thread) { host.windowOrder.insert(thread, at: 0) }
        if mayReclaim(), isDisplayingThread(thread) || presentation.selectedThreadID == thread { host.touchWindow(thread) }
        host.windowReservations.insert(thread)
    }

    private func drainUncommittedBootstrap(_ thread: AgentThreadID, handle: String, host: AppleAgentIngestionHost,
                                           connection: AppleAgentIngestionConnection) {
        // Cancel discards a staged page. The peer's empty window still occupies a slot.
        host.windowReleases[thread] = Task {
            defer {
                host.windowReleases.removeValue(forKey: thread)
                scheduleNativeInterests()
            }
            let deadline = ContinuousClock.now + .seconds(30)
            while isNativeHostCurrent(host, sessionID: host.binding.liveSessionID), !connection.isClosed {
                do {
                    _ = try await connection.request(["kind": .string("window.release"), "thread": .string(handle)])
                    host.windowOrder.removeAll { $0 == thread }
                    return true
                } catch AgentIngestionError.remote(let code) where ["busy", "windowBusy"].contains(code) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            return false
        }
    }

    func reclaimNativeWindow(on host: AppleAgentIngestionHost, connection: AppleAgentIngestionConnection,
                             except opening: AgentThreadID, whenNeeded: @escaping @MainActor () -> Bool = { true }) async throws -> Bool {
        let owner = projectionTaskIDs[opening]
        let candidates = host.windowOrder + host.bootstrapped.filter { !host.windowOrder.contains($0) }
        for thread in candidates where thread != opening {
            try Task.checkCancellation()
            guard hasSurfaceDemand else { return false }
            if try await releaseNativeWindow(thread, host: host, connection: connection, evicted: false, needed: {
                whenNeeded() && (owner == nil || (self.projectionTaskIDs[opening] == owner && self.projectionTasks[opening]?.isCancelled == false))
            }) { return true }
        }
        return false
    }

    @discardableResult
    func releaseNativeWindow(_ thread: AgentThreadID, host: AppleAgentIngestionHost,
                             connection: AppleAgentIngestionConnection, evicted: Bool, replacing owner: UUID? = nil,
                             needed: @escaping @MainActor () -> Bool = { true }) async throws -> Bool {
        func current() -> Bool {
            isNativeHostCurrent(host, sessionID: host.binding.liveSessionID) && host.connection === connection &&
                !connection.isClosed && isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID)
        }
        let relay = ObjectIdentifier(host)
        guard let handle = host.threads[thread] else { return false }
        if evicted { await connection.waitForWatchCommit(handle) }
        func eligible() -> Bool {
            guard current(), needed(), !connection.isCommittingWatch(handle), !isReadingNativeWindow(thread, on: relay), !host.windowReservations.contains(thread),
                  outgoingReceiptLeases[thread] == nil, presentation.pendingSends[thread] == nil else { return false }
            if let owner { return hasSurfaceDemand && projectionTaskIDs[thread] == owner && projectionTasks[thread]?.isCancelled == false }
            return projectionTasks[thread] == nil && initialPrefetchTasks[thread] == nil &&
                (evicted || (hasSurfaceDemand && !isDisplayingThread(thread) && pendingSelectedWatch?.thread != thread &&
                    !(presentation.threadDetailVisible && presentation.selectedThreadID == thread) && presentationHolds[thread] == nil))
        }
        if let release = host.windowReleases[thread] { return try await release.value }
        guard eligible(), host.threads[thread] == handle else { return false }
        let control = nativeInterestPasses[relay].flatMap { $0.thread == thread ? $0.operation : nil }
        let release = Task { @MainActor in
            defer {
                host.windowReleases.removeValue(forKey: thread)
                host.capacityDuringRelease.remove(thread)
                scheduleNativeInterests()
            }
            _ = await control?.result
            let before = await runtime.ingestionWindowSnapshot(for: thread)
            guard eligible(), host.threads[thread] == handle,
                  committedWindowPeers[thread] != ObjectIdentifier(connection) || (before?.retainsOutgoing != true && (!evicted || before == nil))
            else { return false }
            let place = await runtime.ingestionReaderPlace(for: thread)
            guard eligible(), host.threads[thread] == handle else { return false }
            _ = try await connection.request(["kind": .string("unsubscribe"), "thread": .string(handle)])
            host.interests.removeValue(forKey: thread)
            host.parkedWatches.remove(thread)
            let retained = await runtime.ingestionWindowSnapshot(for: thread)
            guard eligible(), host.threads[thread] == handle,
                  committedWindowPeers[thread] != ObjectIdentifier(connection) || (retained?.retainsOutgoing != true && (!evicted || retained == nil))
            else { return false }
            do {
                _ = try await connection.request(["kind": .string("window.release"), "thread": .string(handle)], beforeSend: {
                    eligible() && host.threads[thread] == handle
                })
            } catch is CancellationError { return false }
            guard current(), host.threads[thread] == handle else { return false }
            let ownedProjection = committedWindowPeers[thread] == ObjectIdentifier(connection)
            if ownedProjection {
                committedWindowPeers.removeValue(forKey: thread)
                if let place { readerPlaces[thread] = place }
            }
            host.bootstrapped.remove(thread)
            host.windowOrder.removeAll { $0 == thread }
            host.evictedWindows.remove(thread)
            host.initialPrefetchStarted.remove(thread)
            if !host.capacityDuringRelease.contains(thread) {
                host.pausedThreads.remove(thread)
                presentation.ingestionCapacityThreads.remove(thread)
            }
            if ownedProjection, !evicted, owner == nil {
                if isDisplayingThread(thread) || presentation.selectedThreadID == thread && hasSurfaceDemand {
                    suspendReplacementForBootstrap(thread)
                }
                await runtime.releaseIngestionWindow(for: thread)
                await bridge.refresh(thread, refreshList: false)
            }
            if owner == nil, current(), isDisplayingThread(thread) { refreshVisibleTranscript(thread) }
            return true
        }
        host.windowReleases[thread] = release
        scheduleNativeInterests(for: host)
        return try await release.value
    }

    /// Search uses the same carrier-fenced persistent native connection as
    /// transcript projection. It never falls back to cached blocks when a
    /// connected source can answer, so cross-host results remain current.
    private func isSearchRouteCurrent(_ route: AppleAgentProjectionRoute, threadID: AgentThreadID) -> Bool {
        matchesReadSource(threadID, locator: route.transcriptRef, binding: route.binding, registrationID: route.source.registrationID) &&
            isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID)
    }

    private func searchNativeProvider(threadID: AgentThreadID, route: AppleAgentProjectionRoute, query: String, remaining: Duration) async throws -> [AgentSearchResult] {
        try await AppleAgentIngestionConnection.withSearchDeadline(remaining) { [self] in
            try await searchNativeProviderPages(threadID: threadID, route: route, query: query)
        }
    }

    private func searchNativeProviderPages(threadID: AgentThreadID, route: AppleAgentProjectionRoute, query: String) async throws -> [AgentSearchResult] {
        let (host, connection) = try await nativeHost(source: route.source, context: route.binding)
        guard providerSearchable(route, on: connection) else {
            throw AgentIngestionError.remote("unsupportedNativeReader")
        }
        let handle = try await connection.resolve(threadID, locator: route.transcriptRef)
        try host.reserveHandles([(threadID, handle)], changingSources: [threadID])
        var results: [AgentSearchResult] = []
        var cursor: String?
        var identity: String?
        var previousOrder: UInt64?
        for _ in 0..<512 {
            try Task.checkCancellation()
            guard isNativeHostCurrent(host, sessionID: route.source.sessionID),
                  isSearchRouteCurrent(route, threadID: threadID) else { throw AgentActionError.staleBinding }
            var fields: [String: AgentJSONValue] = ["kind": .string(cursor == nil ? "bootstrap" : "history"), "thread": .string(handle), "limit": .number(100)]
            if let cursor { fields["cursor"] = .string(cursor) }
            let reply = try await connection.request(fields)
            guard !Task.isCancelled, isNativeHostCurrent(host, sessionID: route.source.sessionID),
                  isSearchRouteCurrent(route, threadID: threadID) else {
                throw AgentActionError.staleBinding
            }
            guard let page = reply.page, identity == nil || identity == page.sourceIdentity,
                  previousOrder == nil || page.records.first.map({ $0.sequence < previousOrder! }) == true else {
                throw AgentIngestionError.remote("sourceChanged")
            }
            identity = page.sourceIdentity; previousOrder = page.records.first?.sequence
            results.append(contentsOf: AgentNativePageSearch.matches(page: page, threadID: threadID, query: query).prefix(25 - results.count))
            if results.count == 25 || !page.hasMore { return results }
            guard let next = page.cursor, next != cursor else { throw AgentIngestionError.malformedFrame }
            cursor = next
        }
        throw AgentIngestionError.capacityExceeded
    }

    private func providerSearchable(_ route: AppleAgentProjectionRoute, on connection: AppleAgentIngestionConnection) -> Bool {
        [.codex, .claude].contains(route.providerID) ||
            (route.providerID == .pi && connection.supportsPiSessions) ||
            (route.providerID == .kimi && connection.supportsKimiSessions) ||
            (route.providerID == .opencode && connection.supportsOpenCodeSessions)
    }

    /// The threads one Agent Host connection holds handles for, searched by
    /// that host in a few bounded requests instead of paging every transcript
    /// through the app. Threads it cannot read itself, or whose handle it no
    /// longer knows, come back for paging; an older host without `search.v1`,
    /// or one refusing the search, pages them all. Out of time or connection,
    /// what was found stands and `complete` is false.
    private func searchHost(_ group: [(AgentThreadID, AppleAgentProjectionRoute)], host: AppleAgentIngestionHost,
                            connection: AppleAgentIngestionConnection, sessionID: UUID, query: String,
                            admitted: Int, remaining: Duration, accepted: AgentSearchAccepted,
                            progress: @escaping @MainActor ([AgentSearchResult]) async -> Void) async throws
        -> (results: [AgentSearchResult], paged: [(AgentThreadID, AppleAgentProjectionRoute)], complete: Bool) {
        let started = ContinuousClock.now
        guard connection.supportsSearch else { return ([], group, true) }
        var held: [String: (AgentThreadID, AppleAgentProjectionRoute)] = [:]
        var routes: [AgentThreadID: AppleAgentProjectionRoute] = [:]
        var order: [String] = []
        var paged: [(AgentThreadID, AppleAgentProjectionRoute)] = []
        for (threadID, route) in group {
            // A reader this host lacks is paged, and fails there as before.
            guard providerSearchable(route, on: connection), let handle = host.threads[threadID], held[handle] == nil else {
                paged.append((threadID, route)); continue
            }
            held[handle] = (threadID, route); routes[threadID] = route; order.append(handle)
        }
        let outcome = try await AgentHostSearchRun.run(
            handles: order, threads: held.mapValues(\.0), query: query, admitted: admitted,
            timeLeft: { remaining - (ContinuousClock.now - started) },
            request: { @MainActor [self] fields, deadline in
                guard isNativeHostCurrent(host, sessionID: sessionID), host.connection === connection else { throw AgentActionError.staleBinding }
                let reply = try await connection.request(fields, deadline: deadline)
                guard !Task.isCancelled, isNativeHostCurrent(host, sessionID: sessionID),
                      let id = reply.object["id"]?.stringValue, let epoch = connection.epoch else { throw AgentActionError.staleBinding }
                return try await Self.searchReply(frames: reply.search, epoch: epoch, requestID: id)
            },
            accept: { @MainActor [self] match in
                guard routes[match.threadID].map({ isSearchRouteCurrent($0, threadID: match.threadID) }) == true else { return false }
                accepted.results.append(match)
                return true
            },
            progress: progress)
        return (outcome.results, paged + outcome.paged.compactMap { held[$0] }, outcome.complete)
    }

    /// Lists a thread's user prompts for the prompt bar: its Agent Host scans
    /// the transcript newest first (`search` with `prompts`, `prompts.v1`) in
    /// replies of up to 192 KiB, which shared Core classifies as the
    /// transcript does, up to `AgentUserPromptIndex.maximumPrompts`. Each
    /// reply shows as it lands. A scan runs once per thread activity: a later
    /// request with no new activity keeps the list it made. Without a host
    /// that lists prompts, the bar covers loaded history.
    func scanUserPrompts(_ threadID: AgentThreadID, requested: Bool = false, canonicalSource: String? = nil) {
        guard isEnabled, isDisplayingThread(threadID) else { return }
        if promptScanTasks[threadID] != nil {
            if requested { promptScanRecoveries[threadID]?.listRequested() }
            return
        }
        guard let route = readRoute(for: threadID), isSearchRouteCurrent(route, threadID: threadID) else {
            promptScansAwaitingPage.insert(threadID)
            return
        }
        promptScansAwaitingPage.remove(threadID)
        let taskID = UUID()
        let generation = enablementGeneration
        let recovery = ApplePromptScanRecovery()
        let task = Task(priority: .utility) { @MainActor [weak self] in
            defer {
                if let self, self.promptScanTasks[threadID]?.id == taskID {
                    self.promptScanTasks.removeValue(forKey: threadID)
                    self.promptScanRecoveries.removeValue(forKey: threadID)
                    self.presentation.scanningPromptThreads.remove(threadID)
                }
            }
            // Main-actor isolated like the task: its reads are the endpoint's state.
            @MainActor func wanted() -> Bool {
                guard let self else { return false }
                return !Task.isCancelled && self.isEnabled && self.enablementGeneration == generation &&
                    self.applicationActive && self.hasSurfaceDemand && self.ingestionOpenDetails.contains(threadID) &&
                    self.isSearchRouteCurrent(route, threadID: threadID)
            }
            var timedRetries = 0
            var retries = 0
            var usedEarlyPage = false
            var usedLatePage = false
            var canonicalRecheck = canonicalSource
            while wanted() {
                recovery.beginAttempt()
                let retry = await self?.runPromptScan(threadID, route: route, recovery: recovery, requested: requested,
                                                      canonicalSource: canonicalRecheck, wanted: wanted)
                guard wanted(), let sleep = self?.promptScanRetrySleep else { return }
                if retry != true {
                    // Canonical history may have been ACKed while a refusal was decoding.
                    guard let identity = recovery.canonicalPage, let refusal = self?.promptScanRefusals[threadID],
                          refusal.sourceLevel, refusal.checkedCanonicalSource != identity else { return }
                    canonicalRecheck = identity
                    continue
                }
                self?.presentation.scanningPromptThreads.remove(threadID)
                let delays = ApplePromptScanRecovery.delays
                let delayMs = timedRetries < delays.count ? delays[timedRetries] : nil
                let acceptsPage = delayMs == nil ? !usedLatePage : !usedEarlyPage
                guard let wake = await recovery.wait(delayMs: delayMs, acceptsPage: acceptsPage, sleep: sleep),
                      wanted() else { return }
                switch wake {
                case .timer: timedRetries += 1
                case .page:
                    if delayMs == nil { usedLatePage = true } else { usedEarlyPage = true }
                case .requested: break
                }
                retries += 1
                DiagnosticLogStore.appendAgentCenter("v2-prompts result=retry provider=\(route.providerID.rawValue) attempt=\(retries) delayMs=\(wake == .timer ? delayMs ?? 0 : 0)")
            }
        }
        promptScanTasks[threadID] = (taskID, task)
        promptScanRecoveries[threadID] = recovery
    }

    func cancelPromptScan(_ threadID: AgentThreadID) {
        promptScansAwaitingPage.remove(threadID)
        promptScanRefusals.removeValue(forKey: threadID)
        promptScanRecoveries.removeValue(forKey: threadID)
        promptScanTasks.removeValue(forKey: threadID)?.task.cancel()
        presentation.scanningPromptThreads.remove(threadID)
    }

    func cancelPromptScans() {
        promptScansAwaitingPage.removeAll()
        promptScanRefusals.removeAll()
        for threadID in Array(promptScanTasks.keys) { cancelPromptScan(threadID) }
    }

    /// A replacement binding must acquire its own scan after its first page.
    /// The detail can keep its rows throughout, so its mount will not request one again.
    private func invalidatePromptScanRoute(_ threadID: AgentThreadID) {
        cancelPromptScan(threadID)
        if isEnabled, isDisplayingThread(threadID) { promptScansAwaitingPage.insert(threadID) }
    }

    private func promptScanPageSucceeded(_ threadID: AgentThreadID, sourceIdentity: String, snapshot: AgentIngestionWindowSnapshot,
                                         from route: AppleAgentProjectionRoute, host: AppleAgentIngestionHost,
                                         connection: AppleAgentIngestionConnection, handle: String) {
        guard isDisplayingThread(threadID), host.connection === connection, host.threads[threadID] == handle,
              isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID),
              isSearchRouteCurrent(route, threadID: threadID), matchesWindowRoute(threadID, on: host),
              connection.ownsWindow(handle, snapshot: snapshot) else { return }
        let canonicalSource = threadID.providerID == .codex &&
            (sourceIdentity.hasPrefix("codex-history:") || sourceIdentity.hasPrefix("jsonl:")) ? sourceIdentity : nil
        if let recovery = promptScanRecoveries[threadID] {
            recovery.pageAcknowledged(on: connection, canonicalSource: canonicalSource)
        }
        else if promptScansAwaitingPage.contains(threadID) { scanUserPrompts(threadID) }
        else if let canonicalSource, let epoch = connection.epoch,
                let refusal = promptScanRefusals[threadID], refusal.sourceLevel, refusal.matches(route, epoch: epoch),
                refusal.checkedCanonicalSource != canonicalSource {
            scanUserPrompts(threadID, canonicalSource: canonicalSource)
        }
    }

    /// Returns whether this attempt stopped with unfinished work to retry.
    private func runPromptScan(_ threadID: AgentThreadID, route: AppleAgentProjectionRoute, recovery: ApplePromptScanRecovery,
                               requested: Bool, canonicalSource: String?, wanted: @MainActor () -> Bool) async -> Bool {
        var index = AgentUserPromptIndex()
        var foundCount = 0
        var attemptedEpoch: String?
        do {
            let (host, connection) = try await nativeHost(source: route.source, context: route.binding)
            recovery.using(connection)
            func requireCurrent() throws {
                try Task.checkCancellation()
                guard wanted(), isNativeHostCurrent(host, sessionID: route.source.sessionID),
                      host.connection === connection, !connection.isClosed,
                      isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID)
                else { throw ApplePromptScanStop.staleBinding }
            }
            try requireCurrent()
            guard let epoch = connection.epoch else { throw ApplePromptScanStop.staleBinding }
            attemptedEpoch = epoch
            if let refusal = promptScanRefusals[threadID], refusal.matches(route, epoch: epoch),
               !refusal.sourceLevel || (!requested && canonicalSource == nil) { return false }
            guard connection.supportsPrompts, providerSearchable(route, on: connection) else {
                throw ApplePromptScanStop.unsupported
            }
            try await yieldToForegroundReads(on: connection)
            // A held landing may still own the thread's first presentation.
            if presentation.threadSnapshots[threadID] == nil, let read = projectionTasks[threadID] { await read.value }
            try requireCurrent()
            guard let activity = presentation.threadSnapshots[threadID]?.summary.lastActivitySequence else {
                throw ApplePromptScanStop.other
            }
            let mark = AgentCenterV2PresentationModel.PromptScanMark(activity: activity, epoch: epoch, connection: connection.instanceID,
                registrationID: route.source.registrationID, binding: route.binding, transcriptRef: route.transcriptRef)
            if let previous = presentation.promptScanMarks[threadID] {
                guard previous != mark else { return false }
                if previous.binding != mark.binding || previous.registrationID != mark.registrationID ||
                    previous.transcriptRef != mark.transcriptRef {
                    presentation.setPromptIndex(nil, for: threadID)
                }
            }
            index = presentation.promptIndexes[threadID] ?? AgentUserPromptIndex()
            // Keep a finished list visible until its replacement is ready.
            var rescan = index.hasScan && (index.scanComplete || index.capped)
            presentation.scanningPromptThreads.insert(threadID)
            let handle: String
            if let held = host.threads[threadID], host.handleLocators[threadID].map({ $0 == route.transcriptRef }) != false {
                handle = held
            } else {
                try await yieldToForegroundReads(on: connection)
                try requireCurrent()
                let resolvedHandle = try await connection.resolve(threadID, locator: route.transcriptRef)
                try requireCurrent()
                try host.reserveHandles([(threadID, resolvedHandle)], changingSources: [threadID])
                handle = resolvedHandle
            }
            var cursor: String?
            var first = true
            // The host keeps one cursor for the whole scan and always reads on:
            // a reply's first record fits its budget. The bound covers 2,000
            // prompts of about 20 KB each.
            for attempt in 0..<256 {
                try await yieldToForegroundReads(on: connection)
                try requireCurrent()
                var fields: [String: AgentJSONValue] = ["kind": .string("search")]
                if let cursor { fields["cursor"] = .string(cursor) }
                else { fields["prompts"] = .bool(true); fields["threads"] = .array([.string(handle)]) }
                let reply: AppleAgentIngestionConnection.Reply
                do { reply = try await connection.request(fields) }
                catch AgentIngestionError.remote("busy") where attempt < 255 {
                    // Admission busy consumes no cursor. Retry the same batch
                    // after giving foreground reads first use of the connection.
                    try await Task.sleep(for: .milliseconds(400))
                    continue
                }
                catch AgentIngestionError.remote("cursorExpired") where cursor != nil {
                    // The host can expire the cursor during a long foreground read.
                    cursor = nil; first = true; rescan = true
                    continue
                }
                try requireCurrent()
                guard let id = reply.object["id"]?.stringValue else { throw ApplePromptScanStop.other }
                let decoded = try await Self.searchReply(frames: reply.search, epoch: epoch, requestID: id)
                try requireCurrent()
                if let skipped = decoded.skipped.first(where: { $0.thread == handle }) {
                    throw AgentIngestionError.remote(skipped.code)
                }
                let found = await Self.promptEntries(decoded, thread: handle, threadID: threadID)
                try requireCurrent()
                if first { index.beginScan(); first = false }
                let done = index.appendScan(found, finished: decoded.cursor == nil, omitted: decoded.oversizedRecords > 0)
                foundCount = index.scanned.count
                if !rescan || done { presentation.setPromptIndex(index, for: threadID, mark: done ? mark : nil) }
                if done {
                    promptScanRefusals.removeValue(forKey: threadID)
                    DiagnosticLogStore.appendAgentCenter("v2-prompts result=completed provider=\(route.providerID.rawValue) found=\(index.scanned.count) capped=\(index.capped)")
                    return false
                }
                guard decoded.cursor != nil else { throw ApplePromptScanStop.other }
                cursor = decoded.cursor
            }
            throw ApplePromptScanStop.other
        } catch {
            let reason: ApplePromptScanStop = Task.isCancelled ? .cancelled : .init(error)
            if reason == .unsupported, wanted() {
                let sourceLevel = (error as? AgentIngestionError) == .remote("searchUnsupported")
                if let attemptedEpoch {
                    let previous = promptScanRefusals[threadID].flatMap { $0.matches(route, epoch: attemptedEpoch) ? $0 : nil }
                    promptScanRefusals[threadID] = .init(route: route, epoch: attemptedEpoch, sourceLevel: sourceLevel,
                        checkedCanonicalSource: canonicalSource ?? previous?.checkedCanonicalSource)
                }
                let mark = presentation.promptScanMarks[threadID]
                let finishedSameSource = mark?.binding == route.binding && mark?.registrationID == route.source.registrationID &&
                    mark?.transcriptRef == route.transcriptRef
                if !sourceLevel || !finishedSameSource {
                    presentation.setPromptIndex(nil, for: threadID)
                }
            }
            DiagnosticLogStore.appendAgentCenter("v2-prompts result=stopped provider=\(route.providerID.rawValue) found=\(foundCount) reason=\(reason.rawValue)")
            return reason != .unsupported && (error as? AgentIngestionError) != .remote("busy")
        }
    }

    nonisolated private static func promptEntries(_ reply: AgentHostSearchReply, thread: String, threadID: AgentThreadID) async -> [AgentUserPrompt] {
        AgentUserPromptIndex.entries(in: reply, thread: thread, threadID: threadID)
    }

    /// A reply of up to a megabyte decodes off the main actor.
    nonisolated private static func searchReply(frames: [[String: AgentJSONValue]], epoch: String, requestID: String) async throws
        -> AgentHostSearchReply {
        try AgentHostSearchReply(frames: frames, epoch: epoch, requestID: requestID)
    }

    /// `loaded` are what the app's loaded messages match. The rows shown when
    /// the search starts stay while it runs, each reply that finds more adds
    /// them, and the end shows `loaded` then everything found.
    func searchConnectedSources(query: String, generation: UInt64, loaded: [AgentSearchResult] = []) async {
        let needle = AgentHostSearchReply.needle(query)
        guard !needle.isEmpty else { return }
        let shown = bridge.searchSnapshot
        let routes = projectionRoutes.merging(historicalRoutes) { live, _ in live }
        var results: [AgentSearchResult] = []
        // In the order found, so the same search keeps the same hosts within
        // the snapshot's four.
        var unavailableHosts: [UUID] = []
        func markUnavailable(_ hostID: UUID) { if !unavailableHosts.contains(hostID) { unavailableHosts.append(hostID) } }
        var resultCounts = [UUID: Int]()
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        func wanted() -> Bool { searchWanted(generation: generation) }
        // Open conversations first, then each Agent Host connection's threads
        // together: it searches the handles it holds in one pass. A thread no
        // open connection holds a handle for is paged.
        var hosts: [ObjectIdentifier] = []
        var grouped: [ObjectIdentifier: (host: AppleAgentIngestionHost, connection: AppleAgentIngestionConnection, sessionID: UUID,
                                          threads: [(AgentThreadID, AppleAgentProjectionRoute)])] = [:]
        var paged: [(AgentThreadID, AppleAgentProjectionRoute)] = []
        for (threadID, route) in routes.sorted(by: { (projectionRoutes[$0.key] != nil ? 0 : 1) < (projectionRoutes[$1.key] != nil ? 0 : 1) }) {
            let routeIsCurrent = sessionRoutes[route.binding.liveSessionID]?.source.registrationID == route.source.registrationID
                && (threadRoutes[threadID]?.binding == route.binding || historicalRoutes[threadID]?.binding == route.binding)
            guard routeIsCurrent else { markUnavailable(threadID.hostID); continue }
            let sessionID = route.source.sessionID
            guard let host = ingestionHosts[.init(sessionID: sessionID, binding: route.binding)],
                  host.threads[threadID] != nil, host.handleLocators[threadID].map({ $0 == route.transcriptRef }) != false,
                  let connection = host.connection, !connection.isClosed else { paged.append((threadID, route)); continue }
            let key = ObjectIdentifier(host)
            if grouped[key] == nil { hosts.append(key); grouped[key] = (host, connection, sessionID, []) }
            grouped[key]?.threads.append((threadID, route))
        }
        var hostPaged: [(AgentThreadID, AppleAgentProjectionRoute)] = []
        for key in hosts {
            guard wanted() else { return }
            guard let group = grouped[key], let hostID = group.threads.first?.0.hostID else { continue }
            if resultCounts[hostID, default: 0] >= 100 { continue }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { markUnavailable(hostID); continue }
            let accepted = AgentSearchAccepted()
            do {
                let admitted = resultCounts[hostID, default: 0]
                let earlier = results
                // The outer bound only covers reaching the host: the search
                // itself stops in time and keeps what it found.
                let found = try await AppleAgentIngestionConnection.withSearchDeadline(remaining + .seconds(2)) { [self] in
                    try await searchHost(group.threads, host: group.host, connection: group.connection, sessionID: group.sessionID,
                                         query: needle, admitted: admitted, remaining: remaining, accepted: accepted,
                                         progress: { [self] hostFound in
                                             await publishInterimSearch(shown: shown, loaded: loaded, found: earlier + hostFound,
                                                                        generation: generation)
                                         })
                }
                guard wanted() else { return }
                results.append(contentsOf: found.results); resultCounts[hostID, default: 0] += found.results.count
                hostPaged.append(contentsOf: found.paged)
                if !found.complete { markUnavailable(hostID) }
            } catch {
                // A connection closed under the search fails it with a
                // cancellation of its own: only this search's ends it. What
                // the host found before it stopped still shows.
                guard wanted() else { return }
                results.append(contentsOf: accepted.results); resultCounts[hostID, default: 0] += accepted.results.count
                markUnavailable(hostID)
            }
        }
        paged = hostPaged + paged
        for (threadID, route) in paged {
            guard wanted() else { return }
            if resultCounts[threadID.hostID, default: 0] >= 100 { continue }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { markUnavailable(threadID.hostID); continue }
            do {
                let matches = try await searchNativeProvider(threadID: threadID, route: route, query: needle, remaining: remaining)
                guard wanted() else { return }
                guard isSearchRouteCurrent(route, threadID: threadID) else {
                    markUnavailable(threadID.hostID); continue
                }
                let admitted = matches.prefix(max(0, 100 - resultCounts[threadID.hostID, default: 0]))
                results.append(contentsOf: admitted); resultCounts[threadID.hostID, default: 0] += admitted.count
                if !admitted.isEmpty { await publishInterimSearch(shown: shown, loaded: loaded, found: results, generation: generation) }
            } catch {
                guard wanted() else { return }
                markUnavailable(threadID.hostID)
            }
        }
        guard wanted() else { return }
        await bridge.applySearch(.merging(loaded, results, unavailableHostIDs: unavailableHosts))
        guard wanted() else { return }
        presentation.searchSnapshot = bridge.searchSnapshot
        searchUnfinished = false
        DiagnosticLogStore.appendAgentCenter("v2-search result=completed sources=\(routes.count) results=\(bridge.searchSnapshot.results.count) found=\(results.count) paged=\(paged.count) unavailableHosts=\(bridge.searchSnapshot.unavailableHostIDs.count)")
    }

    private func searchWanted(generation: UInt64) -> Bool {
        !Task.isCancelled && isEnabled && searchGeneration == generation && applicationActive && hasSurfaceDemand
    }

    /// Rows found so far, after the ones shown when the search started.
    private func publishInterimSearch(shown: AgentSearchSnapshot, loaded: [AgentSearchResult], found: [AgentSearchResult],
                                      generation: UInt64) async {
        guard searchWanted(generation: generation) else { return }
        await bridge.applySearch(.merging(shown.results + loaded, found, unavailableHostIDs: shown.unavailableHostIDs))
        guard searchWanted(generation: generation) else { return }
        presentation.searchSnapshot = bridge.searchSnapshot
    }

    /// Registers an already-owned interactive session. This never connects a
    /// transport; discovery and projector acquisition are allowed to use only
    /// the carrier operations supplied by the session owner.
    func registerSessionSource(
        _ source: AgentSessionSource,
        hostID: UUID,
        hostDisplayLabel: String = "",
        existingExec: AppleAgentExistingExec? = nil,
        profiles: @escaping @MainActor () -> [SwipePadProfile]
    ) {
        if let previous = sessionRoutes[source.sessionID],
           previous.source.registrationID != source.registrationID {
            closeIngestionHosts(sessionID: source.sessionID)
            ingestionScopes = ingestionScopes.filter { $0.key.sessionID != source.sessionID }
            invalidateSessionRefresh(sessionID: source.sessionID)
            retireIntegration(
                sessionID: source.sessionID,
                registrationID: previous.source.registrationID
            )
            retireRoutes(forRegistrationID: previous.source.registrationID)
            if sessionConformingProviders.removeValue(forKey: source.sessionID) != nil {
                scheduleProviderRegistryRefresh()
            }
            inventoryRetryTasks.removeValue(forKey: source.sessionID)?.cancel()
            inventoryRerunRequests.remove(source.sessionID)
            inventoryAskedConversations.removeValue(forKey: source.sessionID)
            nativeInventoryWorked.removeValue(forKey: source.sessionID)
            inventoryIncompleteRetried.remove(source.sessionID)
            let taskPrefix = "\(source.sessionID.uuidString):"
            inventoryRetryAfter = inventoryRetryAfter.filter { !$0.key.hasPrefix(taskPrefix) }
            for key in inventoryTasks.keys.filter({ $0.hasPrefix(taskPrefix) }) {
                inventoryTasks.removeValue(forKey: key)?.cancel()
                inventoryTaskIDs.removeValue(forKey: key)
            }
        }
        nextCarrierGeneration &+= 1
        sessionRoutes[source.sessionID] = AppleAgentSessionRoute(
            hostID: hostID,
            hostDisplayLabel: String(hostDisplayLabel.prefix(512)),
            source: source,
            profiles: profiles,
            carrierGeneration: nextCarrierGeneration, existingExec: existingExec
        )
        if let readCarrier = source.readCarrier?() {
            sessionReadCarriers[source.sessionID] = readCarrier
        } else {
            sessionReadCarriers.removeValue(forKey: source.sessionID)
        }
        scheduleSessionRefresh(sessionID: source.sessionID)
        scheduleIntegrationRefresh(sessionID: source.sessionID)
        if !pendingNotificationRoutes.isEmpty { startNotificationRouteRetry() }
        warmSuppressed = false
        scheduleWarm(sessionID: source.sessionID)
        if hasSurfaceDemand { startInventory(sessionID: source.sessionID) }
    }

    func unregisterSessionSource(sessionID: UUID, registrationID: UUID) {
        guard let route = sessionRoutes[sessionID], route.source.registrationID == registrationID else { return }
        closeIngestionHosts(sessionID: sessionID)
        ingestionScopes = ingestionScopes.filter { $0.key.sessionID != sessionID }
        retireIntegration(sessionID: sessionID, registrationID: registrationID)
        sessionRoutes.removeValue(forKey: sessionID)
        if !sessionRoutes.values.contains(where: { $0.hostID == route.hostID }) {
            livePromptWatchOutcomes = livePromptWatchOutcomes.filter { $0.key.hostID != route.hostID }
        }
        if sessionConformingProviders.removeValue(forKey: sessionID) != nil {
            scheduleProviderRegistryRefresh()
        }
        sessionReadCarriers.removeValue(forKey: sessionID)
        validatedLaunchDirectories.removeValue(forKey: sessionID)
        occupancyDiagnosticOutcomes.removeValue(forKey: sessionID)
        lifecycleDiagnosticOutcomes = lifecycleDiagnosticOutcomes.filter { !$0.key.hasPrefix("\(sessionID.uuidString):") }
        invalidateSessionRefresh(sessionID: sessionID)
        inventoryRetryTasks.removeValue(forKey: sessionID)?.cancel()
        inventoryRerunRequests.remove(sessionID)
        inventoryAskedConversations.removeValue(forKey: sessionID)
        nativeInventoryWorked.removeValue(forKey: sessionID)
        inventoryIncompleteRetried.remove(sessionID)
        inventoryRetryAfter = inventoryRetryAfter.filter { !$0.key.hasPrefix("\(sessionID.uuidString):") }
        inventoryTasks.keys.filter { $0.hasPrefix("\(sessionID.uuidString):") }.forEach {
            inventoryTasks.removeValue(forKey: $0)?.cancel()
        }
        lifecycleScanners = lifecycleScanners.filter { $0.key.sessionID != sessionID }
        clearSwipePadFocus(sessionID: sessionID)
        retireRoutes(forRegistrationID: registrationID, rememberingHostID: isEnabled ? route.hostID : nil)
        // Its listings read through this session. Another one on the host
        // lists them, and its live conversations, again; any one lists the
        // whole host, preferably one whose last pass worked.
        let others = sessionRoutes.filter { $0.value.hostID == route.hostID }.keys.sorted { $0.uuidString < $1.uuidString }
        if let other = others.first(where: { nativeInventoryWorked[$0] == true }) ?? others.first {
            startInventory(sessionID: other)
        }
    }

    func noteOutput(
        sessionID: UUID,
        paneID: Int?,
        registrationID: UUID,
        data: ArraySlice<UInt8>
    ) {
        guard isEnabled,
              sessionRoutes[sessionID]?.source.registrationID == registrationID,
              !data.isEmpty else { return }
        scheduleIntegrationActivityRefresh(sessionID: sessionID)
        let id = AgentInstanceID(sessionID: sessionID, paneID: paneID)
        var scanner = lifecycleScanners[id] ?? AgentLifecycleOSCScanner()
        let events = scanner.feed(data)
        lifecycleScanners[id] = scanner
        let admitted = events.filter { admitLifecycle($0, at: id) }
        if admitted.isEmpty {
            scheduleSessionRefresh(sessionID: sessionID)
        }
        for event in admitted {
            scheduleSessionRefresh(sessionID: sessionID, paneID: paneID, lifecycle: event)
        }
    }

    func noteLifecyclePayload(
        sessionID: UUID,
        paneID: Int?,
        registrationID: UUID,
        json: String
    ) {
        guard isEnabled,
              sessionRoutes[sessionID]?.source.registrationID == registrationID,
              let event = AgentLifecycleEvent.decode(json: json),
              admitLifecycle(event, at: AgentInstanceID(sessionID: sessionID, paneID: paneID))
        else { return }
        scheduleIntegrationActivityRefresh(sessionID: sessionID, delay: .milliseconds(100))
        scheduleSessionRefresh(sessionID: sessionID, paneID: paneID, lifecycle: event)
    }

    /// Whether a delivered lifecycle frame may start a discovery pass. tmux
    /// announces a pane's option again with every change to the pane's other
    /// metadata, so an agent's title spinner repeats its last frame many times
    /// a second; and agents an agent runs in the background (Codex started by
    /// Claude) inherit its pane and write the option too. Every pass costs
    /// the host a process read and several tmux commands, so a repeat starts
    /// one only after `lifecycleRepeatInterval`, and a background agent's
    /// frames none while a proven agent holds the pane.
    private func admitLifecycle(_ event: AgentLifecycleEvent, at id: AgentInstanceID) -> Bool {
        let now = Date()
        if let last = lastLifecycleDeliveries[id], last.event == event,
           now.timeIntervalSince(last.admittedAt) < AgentCenterV2DiscoveryPolicy.lifecycleRepeatInterval {
            return false
        }
        // A session boundary is rare and may be a judged process taking the
        // pane after all, so it always gets a pass.
        let boundary = event.event == AgentLifecycleEventKind.sessionStart.rawValue
            || event.event == AgentLifecycleEventKind.sessionEnd.rawValue
        if let pid = event.agentPID, !boundary, foreignLifecyclePIDs[id]?[pid] != nil {
            let holders = paneHolderPIDs(at: id)
            if !isKnownForeign(pid, at: id) || holders?.contains(pid) == true {
                foreignLifecyclePIDs[id]?[pid] = nil
            } else if holders != nil {
                return false
            }
        }
        lastLifecycleDeliveries[id] = (event, now)
        return true
    }

    /// The PIDs proven agents hold `id`'s pane with; nil when none does.
    private func paneHolderPIDs(at id: AgentInstanceID) -> Set<Int>? {
        guard let registrationID = sessionRoutes[id.sessionID]?.source.registrationID else { return nil }
        let pids = Set(threadRoutes.values.compactMap { held -> Int? in
            guard held.registrationID == registrationID,
                  held.location.sessionID == id.sessionID, held.location.paneID == id.paneID
            else { return nil }
            return held.binding.agentPID
        })
        return pids.isEmpty ? nil : pids
    }

    func scheduleSessionRefresh(
        sessionID: UUID,
        paneID: Int? = nil,
        lifecycle: AgentLifecycleEvent? = nil
    ) {
        guard isEnabled, sessionRoutes[sessionID] != nil else { return }
        var queue = sessionRefreshQueues[sessionID] ?? .init()
        queue.enqueue(paneID: paneID, lifecycle: lifecycle)
        sessionRefreshQueues[sessionID] = queue
        guard sessionRefreshTasks[sessionID] == nil else { return }
        let taskID = UUID()
        sessionRefreshTaskIDs[sessionID] = taskID
        sessionRefreshTasks[sessionID] = Task { @MainActor [weak self] in
            await self?.runSessionRefreshWorker(sessionID: sessionID, taskID: taskID)
        }
    }

    /// Runs the quiet process sweep at once, as when the app returns from the
    /// background, without a full discovery pass or a SwipePad republish.
    func scheduleLivenessSweep(sessionID: UUID) {
        guard isEnabled, sessionRoutes[sessionID] != nil else { return }
        sessionLivenessRequested.insert(sessionID)
        guard sessionRefreshTasks[sessionID] == nil else { return }
        let taskID = UUID()
        sessionRefreshTaskIDs[sessionID] = taskID
        sessionRefreshTasks[sessionID] = Task { @MainActor [weak self] in
            await self?.runSessionRefreshWorker(sessionID: sessionID, taskID: taskID)
        }
    }

    /// A killed pane or window sends no lifecycle frame of its own, so its
    /// disappearance asks for fresh occupancy proof. Only a complete window
    /// list can show one is gone.
    func noteTmuxTopology(_ snapshot: TmuxSnapshot, replacing previous: TmuxSnapshot?,
                          sessionID: UUID, registrationID: UUID) {
        guard let previous, previous.isWindowListHydrated, snapshot.isWindowListHydrated else { return }
        let panes = Set(snapshot.windows.flatMap { $0.panes.map(\.id) })
        guard previous.windows.contains(where: { $0.panes.contains { !panes.contains($0.id) } }) else { return }
        noteTmuxPanesRemoved(sessionID: sessionID, registrationID: registrationID)
    }

    /// Topology is a reason to inspect, never proof that a process exited.
    func noteTmuxPanesRemoved(sessionID: UUID, registrationID: UUID) {
        guard isSessionRegistrationCurrent(sessionID, registrationID: registrationID),
              threadRoutes.values.contains(where: {
                  $0.registrationID == registrationID && $0.binding.liveSessionID == sessionID
                      && $0.binding.agentPID != nil
              }) else { return }
        scheduleLivenessSweep(sessionID: sessionID)
    }

    private func invalidateSessionRefresh(sessionID: UUID) {
        lastLifecycleDeliveries = lastLifecycleDeliveries.filter { $0.key.sessionID != sessionID }
        foreignLifecyclePIDs = foreignLifecyclePIDs.filter { $0.key.sessionID != sessionID }
        sessionDiscoveryAfter.removeValue(forKey: sessionID)
        sessionRefreshQueues.removeValue(forKey: sessionID)
        sessionRefreshInFlight.remove(sessionID)
        sessionLivenessRequested.remove(sessionID)
        sessionRefreshTaskIDs.removeValue(forKey: sessionID)
        sessionRefreshTasks.removeValue(forKey: sessionID)?.cancel()
    }

    private func runSessionRefreshWorker(sessionID: UUID, taskID: UUID) async {
        defer {
            if AgentCenterV2TaskOwnership.owns(
                currentTaskID: sessionRefreshTaskIDs[sessionID], taskID: taskID
            ) {
                sessionRefreshTasks.removeValue(forKey: sessionID)
                sessionRefreshTaskIDs.removeValue(forKey: sessionID)
                sessionRefreshQueues.removeValue(forKey: sessionID)
                sessionRefreshInFlight.remove(sessionID)
                sessionLivenessRequested.remove(sessionID)
            }
        }
        do { try await Task.sleep(for: .milliseconds(100)) }
        catch { return }
        var consecutiveReadMisses = 0
        var livenessAfter = Date().addingTimeInterval(AgentCenterV2DiscoveryPolicy.livenessInterval)
        while !Task.isCancelled,
              AgentCenterV2TaskOwnership.owns(
                  currentTaskID: sessionRefreshTaskIDs[sessionID], taskID: taskID
              ),
              isEnabled,
              sessionRoutes[sessionID] != nil {
            var queue = sessionRefreshQueues[sessionID] ?? .init()
            let sweepDue = applicationActive
                && (Date() >= livenessAfter || sessionLivenessRequested.contains(sessionID)) && threadRoutes.values.contains {
                $0.binding.liveSessionID == sessionID && $0.binding.agentPID != nil
            }
            if queue.isEmpty, !sweepDue {
                guard applicationActive, threadRoutes.values.contains(where: {
                    $0.binding.liveSessionID == sessionID && $0.binding.agentPID != nil
                }) else { return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                continue
            }
            // Generic terminal bytes can be continuous. Rate-limit the
            // expensive all-pane inspection, but let lifecycle hooks bypass
            // the cooldown; no prompt/completion waits for a quiet terminal.
            let queued = sweepDue ? nil : queue.dequeue(allowGeneric: Date() >= (sessionDiscoveryAfter[sessionID] ?? .distantPast))
            let livenessOnly = queued == nil && sweepDue
            if livenessOnly { sessionLivenessRequested.remove(sessionID) }
            guard let request = queued ?? (livenessOnly ? .init(paneID: nil, lifecycle: nil) : nil) else {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                continue
            }
            if request.lifecycle == nil, !livenessOnly {
                sessionDiscoveryAfter[sessionID] = Date().addingTimeInterval(
                    AgentCenterV2DiscoveryPolicy.genericDiscoveryInterval(
                        hasSurfaceDemand: hasSurfaceDemand
                    )
                )
            }
            if queue.isEmpty {
                sessionRefreshQueues.removeValue(forKey: sessionID)
            } else {
                sessionRefreshQueues[sessionID] = queue
            }
            let registrationID = sessionRoutes[sessionID]?.source.registrationID
            sessionRefreshInFlight.insert(sessionID)
            let retry = await refreshSession(
                sessionID: sessionID,
                paneID: request.paneID,
                lifecycle: request.lifecycle,
                taskID: taskID,
                livenessOnly: livenessOnly
            )
            guard sessionRefreshTaskIDs[sessionID] == taskID else { return }
            if livenessOnly { livenessAfter = Date().addingTimeInterval(AgentCenterV2DiscoveryPolicy.livenessInterval) }
            if retry {
                consecutiveReadMisses = min(consecutiveReadMisses + 1, 6)
                let retrySeconds = min(30, 1 << (consecutiveReadMisses - 1))
                repeat {
                    do { try await Task.sleep(for: .seconds(retrySeconds)) } catch { return }
                    guard !Task.isCancelled,
                          sessionRefreshTaskIDs[sessionID] == taskID,
                          sessionRoutes[sessionID]?.source.registrationID == registrationID else { return }
                } while !applicationActive
                if hasSurfaceDemand, request.lifecycle == nil, !livenessOnly { sessionDiscoveryAfter.removeValue(forKey: sessionID) }
                if livenessOnly {
                    livenessAfter = .distantPast
                } else {
                    var pending = sessionRefreshQueues[sessionID] ?? .init()
                    pending.requeueIfAbsent(request)
                    sessionRefreshQueues[sessionID] = pending
                }
            } else {
                consecutiveReadMisses = 0
            }
            sessionRefreshInFlight.remove(sessionID)
        }
    }

    func sessionRefreshIsIdle(_ sessionID: UUID) -> Bool {
        !sessionRefreshInFlight.contains(sessionID) && sessionRefreshQueues[sessionID]?.isEmpty != false
            && !sessionLivenessRequested.contains(sessionID)
    }

    private func refreshSession(
        sessionID: UUID,
        paneID: Int?,
        lifecycle: AgentLifecycleEvent?,
        taskID: UUID,
        livenessOnly: Bool = false
    ) async -> Bool {
        guard !Task.isCancelled,
              !livenessOnly || applicationActive,
              AgentCenterV2TaskOwnership.owns(
                  currentTaskID: sessionRefreshTaskIDs[sessionID], taskID: taskID
              ),
              isEnabled,
              let route = sessionRoutes[sessionID]
        else { return false }
        let scope = AgentCenterV2DiscoveryScope(sessionID: sessionID, paneID: paneID)
        if livenessOnly {
            route.source.invalidateProcessSnapshots?()
            if await reconcileOccupancy(route: route) {
                await synchronizePresentation(refreshLaunchSuggestions: false)
                publishSwipePadEvidence(for: sessionID)
            }
            return false
        }
        defer {
            if lifecycle?.event == "SessionEnd" || lifecycle?.event == "WrapperExit" {
                scheduleLivenessSweep(sessionID: sessionID)
            }
        }
        let discoveryStarted = Date()
        DiagnosticLogStore.appendAgentCenter("latency-agent-v3 sid=\(sessionID.uuidString.prefix(8)) stage=discovery-start surfaceDemand=\(hasSurfaceDemand) trigger=\(lifecycle == nil ? "generic-output" : "lifecycle") nextGenericAfterSeconds=\(Int(AgentCenterV2DiscoveryPolicy.genericDiscoveryInterval(hasSurfaceDemand: hasSurfaceDemand)))")
        let discoveryResult = await route.source.discoverForLifecycle(lifecycle?.agentPID)
        DiagnosticLogStore.appendAgentCenter("latency-agent-v3 sid=\(sessionID.uuidString.prefix(8)) stage=discovery-end durationMs=\(Int(Date().timeIntervalSince(discoveryStarted) * 1_000))")
        performanceDiagnostics.record("discover", since: discoveryStarted)
        // Retain the request when a read misses: an idle pane may never emit another hook.
        guard case .success(let discovered) = discoveryResult else { return true }
        let reductionStarted = Date()
        defer { performanceDiagnostics.record("discoveryReduce", since: reductionStarted) }
        // Discovery is asynchronous over a transport-owned carrier. A
        // replacement may reuse the LiveSession ID while this await is in
        // flight; never let the former owner's result register or retire
        // routes after the new owner has taken over.
        guard !Task.isCancelled,
              !livenessOnly || applicationActive,
              AgentCenterV2TaskOwnership.owns(
                  currentTaskID: sessionRefreshTaskIDs[sessionID], taskID: taskID
              ),
              sessionRoutes[sessionID]?.source.registrationID == route.source.registrationID else {
            return false
        }
        let targets = discovered
        if let pid = lifecycle?.agentPID,
           threadRoutes.values.contains(where: { $0.registrationID == route.source.registrationID && $0.binding.agentPID == pid }),
           !targets.contains(where: { scope.contains($0.location) && $0.processIDs.contains(pid) }) {
            scheduleLivenessSweep(sessionID: sessionID)
        }
        var seenThreadIDs = Set<AgentThreadID>()
        var seenCandidateIDs = Set<AgentSourceCandidateID>()
        var frames: [(target: AgentProbeTarget, restored: AgentLifecycleEvent?)] = []
        for target in targets where scope.contains(target.location) {
            var currentIsOlderThanRestoredRoot = false
            if let paneID = target.location.paneID, target.processSnapshotTakenAt.map({ $0 >= discoveryStarted }) ?? true {
                let remembered = retiredPaneHolders.filter { key, _ in key.hostID == route.hostID && key.paneID == paneID }
                for (key, retired) in remembered {
                    retiredPaneHolders.removeValue(forKey: key)
                    // A remembered conversation whose process still runs in
                    // the pane comes back for confirmation, also beside another
                    // proved agent there (a background or suspended holder):
                    // only its process's absence, read by occupancy, ends it.
                    if target.processIDs.contains(retired.agentPID) {
                        frames.append((target, retired.lifecycleEvent))
                        if let current = lifecycle ?? target.lifecycleEvent,
                           current.agentPID == retired.agentPID, current.provider == retired.lifecycleEvent.provider,
                           retired.lifecycleEvent.provider != "codex" || retired.lifecycleEvent.agentID == nil,
                           current.timestampNanoseconds < retired.lifecycleEvent.timestampNanoseconds {
                            currentIsOlderThanRestoredRoot = true
                        }
                    }
                }
            }
            if !currentIsOlderThanRestoredRoot { frames.append((target, nil)) }
        }
        // Remembered siblings precede the pane's current frame. A fresh root
        // boundary can then replace old restored conversations in Core.
        let frameTime: ((target: AgentProbeTarget, restored: AgentLifecycleEvent?)) -> UInt64 = { frame in
            let event: AgentLifecycleEvent? = frame.restored ?? lifecycle ?? frame.target.lifecycleEvent
            return event?.timestampNanoseconds ?? 0
        }
        frames.sort { frameTime($0) < frameTime($1) }
        for (target, restoredEvent) in frames {
            guard !Task.isCancelled,
                  isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID)
            else { return false }
            // Raw SSH/mosh deliver hooks through OSC, not retained tmux
            // metadata. Keep the last proven hook on its exact process route
            // so ordinary output cannot demote an identified thread to a
            // fallback or prevent observing a prompt drawn after the hook.
            let holder = paneHolder(of: target, registrationID: route.source.registrationID)
            var event = restoredEvent ?? lifecycle ?? target.lifecycleEvent ?? holder?.lifecycleEvent
            // A foreground restore replaces the connection and retires the
            // route that kept this pane its foreground agent's while background
            // agents wrote the pane option. The live session ID and tmux view
            // session change; the host's pane does not. Recover the retired
            // holder there only when nothing current is proven and this
            // connection's own fresh read finds its PID in the pane's
            // foreground. The binding below is minted from this carrier.
            let restoredThisPass = restoredEvent != nil
            // Agents an agent runs in the background (Codex started by Claude)
            // inherit its pane, so their hooks write the pane's lifecycle too,
            // naming a process outside the pane's foreground. While a proven
            // agent still runs there, the pane stays that agent's; the frame
            // must not turn it into an unproven row and unbind it until its
            // own next hook.
            if let foreignPID = event?.agentPID, !target.processIDs.contains(foreignPID) {
                if threadRoutes.values.contains(where: {
                    $0.registrationID == route.source.registrationID && $0.binding.agentPID == foreignPID
                }) { scheduleLivenessSweep(sessionID: sessionID) }
                if target.processSnapshotTakenAt.map({ $0 >= discoveryStarted }) ?? true {
                    let place = AgentInstanceID(sessionID: sessionID, paneID: target.location.paneID)
                    if !isKnownForeign(foreignPID, at: place) {
                        DiagnosticLogStore.appendAgentCenter(
                            "lifecycle-foreign sid=\(sessionID.uuidString.prefix(8)) pane=\(target.location.paneID.map(String.init) ?? "raw") holder=\(holder == nil ? "none" : "kept")"
                        )
                    }
                    let now = Date()
                    var judged = (foreignLifecyclePIDs[place] ?? [:]).filter { $0.value > now }
                    judged[foreignPID] = now.addingTimeInterval(AgentCenterV2DiscoveryPolicy.foreignLifecycleInterval)
                    foreignLifecyclePIDs[place] = judged
                }
                // The pane's own retained event, when this read proves it,
                // holds the pane even without a route that held it before.
                let current = target.lifecycleEvent.flatMap { option in
                    option.agentPID.map(target.processIDs.contains) == true ? option : nil
                }
                event = current ?? holder?.lifecycleEvent
            }
            if event?.agentPID != nil,
               target.processSnapshotTakenAt == .distantPast {
                event = nil
            }
            // A memo (including one a stale read has not consumed yet) is
            // identity, never authority from the retired carrier. Confirm it
            // only against this pass's process proof and the pane's own frame,
            // not the holder fallback used to protect it from foreign writers.
            let restoring = restoredThisPass || threadRoutes.values.contains { held in
                held.restoredFromRetiredConnection && held.registrationID == route.source.registrationID
                    && held.location.paneID == target.location.paneID && held.lifecycleEvent == event
            } || retiredPaneHolders.contains { key, retired in
                key.hostID == route.hostID && key.paneID == target.location.paneID
                    && retired.lifecycleEvent.provider == event?.provider && retired.agentPID == event?.agentPID
            }
            let currentFrameConfirmsRestore = target.location.paneID != nil
                && target.processSnapshotTakenAt.map { $0 >= discoveryStarted } == true
                && event?.agentPID.map(target.processIDs.contains) == true
                && (target.lifecycleEvent == event || (paneID == target.location.paneID && lifecycle == event))
            let unconfirmed = restoring && !currentFrameConfirmsRestore
            guard let profile = matchingProfile(target.processNames, profiles: route.profiles()),
                  let providerID = providerID(event: event, processNames: target.processNames),
                  let provider = providerManifest(for: providerID, sessionID: sessionID)
            else { continue }

            // A decoded OSC is only a syntactically valid hook envelope.  Do
            // not let a Tier-C provider acquire lifecycle status until this
            // exact session has passed its shared live capability gate.  The
            // binding/PID proof below remains the independent authority for
            // every accepted event.
            if let event,
               !supportsLifecycle(event, provider: provider) {
                continue
            }

            let provenAgentPID = event?.agentPID.flatMap { pid in
                target.processIDs.contains(pid) ? pid : nil
            }
            // A proven agent is its own process, not the pane's descendants:
            // every tool shell and hook comes and goes under it each turn.
            // Counting those rebound the thread mid-turn, which revoked a send
            // in flight, stranded its bubble at "receipt unavailable", opened
            // another reader per process set and made Core refuse the agent's
            // next frames as another route. An unproven pane keeps the set.
            let processIdentity = provenAgentPID.map { "agent-\($0)" } ?? String(
                target.processIDs.sorted().map(String.init).joined(separator: ",").prefix(160)
            )
            guard let incarnation = AgentIncarnationToken(
                "\(route.source.registrationID.uuidString):\(providerID.rawValue):\(processIdentity)"
            ) else { continue }

            // A lifecycle frame is transport input, not process proof. Until
            // the session-owned discovery target independently correlates its
            // PID, retain a useful observe-only row but advertise no mutations.
            var capabilities: AgentTerminalCapabilities = [.observe]
            if provenAgentPID != nil, !unconfirmed {
                capabilities.formUnion([.send, .interrupt, .promptAnswer])
            }
            if target.location.paneID != nil { capabilities.insert(.tmux) }
            let binding = AgentTerminalBinding(
                liveSessionID: sessionID,
                carrierGeneration: route.carrierGeneration,
                incarnation: incarnation,
                transport: transportKind(target.location),
                tmuxSession: target.location.tmuxSessionName,
                windowID: target.location.windowID.map(String.init),
                paneID: target.location.paneID.map(String.init),
                agentPID: provenAgentPID,
                capabilities: capabilities
            )
            let sourceIdentity = "live:\(route.source.registrationID.uuidString):\(target.location.paneID.map(String.init) ?? "raw"):\(processIdentity)"
            let threadRoute = AppleAgentThreadRoute(
                registrationID: route.source.registrationID,
                location: target.location,
                profile: profile,
                binding: binding,
                sourceIdentity: sourceIdentity,
                lifecycleEvent: event,
                restoredFromRetiredConnection: unconfirmed
            )

            let arrivalSequence = lifecycleArrivalGeneration &+ 1
            let envelope = event.flatMap { coreEnvelope($0, providerID: providerID, arrivalSequence: arrivalSequence) }
            if let event, event.agentID == nil, provenAgentPID != nil {
                let roots = threadRoutes.filter { id, held in
                    id.providerID == providerID && held.lifecycleEvent?.agentID == nil
                        && AgentCenterRuntime.sameProcess(held.binding, binding)
                }
                let blankRoot = event.providerSessionID.isEmpty && providerID == .codex
                let unlocatableSuccessor = !event.providerSessionID.isEmpty && envelope == nil
                    && roots.contains { id, held in
                        id.providerSessionID != event.providerSessionID
                            && (held.lifecycleEvent?.timestampNanoseconds ?? 0) < event.timestampNanoseconds
                    }
                if blankRoot || unlocatableSuccessor {
                    guard !roots.values.contains(where: {
                        ($0.lifecycleEvent?.timestampNanoseconds ?? 0) >= event.timestampNanoseconds
                    }) else { continue }
                    let bindings = threadRoutes.mapValues(\.binding)
                    let cleared = await runtime.clearConversations(providerID: providerID, binding: binding,
                        timestampNanoseconds: event.timestampNanoseconds)
                    for id in cleared { await retirePlatformRoute(id, matching: bindings[id]) }
                }
            }

            guard let event,
                  !event.providerSessionID.isEmpty,
                  let threadID = AgentThreadID(
                      hostID: route.hostID,
                      providerID: providerID,
                      providerSessionID: event.providerSessionID
                  ) else {
                if let candidateID = AgentSourceCandidateID(
                    hostID: route.hostID,
                    providerID: providerID,
                    sourceIdentity: sourceIdentity
                ) {
                    seenCandidateIDs.insert(candidateID)
                }
                await registerCandidate(
                    target,
                    provider: provider,
                    providerID: providerID,
                    hostID: route.hostID,
                    route: threadRoute
                )
                guard !Task.isCancelled,
                      isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID)
                else { return false }
                continue
            }
            // A conversation not held or listed here may have written a
            // transcript the inventory has not listed. Ask at its first hook
            // and again when its first turn ends, when its transcript exists;
            // a refused hook repeats with every tool call.
            if threadRoutes[threadID] == nil, historicalRoutes[threadID] == nil {
                var asked = inventoryAskedConversations[sessionID] ?? []
                if asked.count >= 1024 { asked.removeAll() }
                let first = asked.insert("\(providerID.rawValue):\(event.providerSessionID)").inserted
                let stop = ["Stop", "StopFailure", "SessionEnd"].contains(event.event) && asked.insert("\(providerID.rawValue):\(event.providerSessionID):stop").inserted
                inventoryAskedConversations[sessionID] = asked
                if first || stop { startInventory(sessionID: sessionID) }
            }
            guard let envelope else { continue }
            lifecycleArrivalGeneration &+= 1
            let availability = availability(
                provider: provider,
                lifecycle: event,
                binding: binding,
                source: route.source
            )
            let summary = AgentThreadSummary(
                id: threadID,
                title: event.agentType?.isEmpty == false ? event.agentType! : provider.displayName,
                providerName: provider.displayName,
                hostDisplayLabel: route.hostDisplayLabel.isEmpty ? target.location.hostName : route.hostDisplayLabel,
                permissionMode: permissionMode(event.permissionMode),
                status: providerID == .codex && event.event == "PermissionRequest" ? .working : coreStatus(event.state, event: event.event),
                attention: providerID == .codex && event.event == "PermissionRequest" ? .none : attention(event),
                lastActivitySequence: arrivalSequence,
                lastActivity: event.timestamp,
                preview: Self.rowPreview(for: target, provider: provider),
                isFork: event.rootAgentID?.isEmpty == false,
                availability: availability
            )
            if let current = await runtime.snapshot(for: threadID)?.binding,
               !AgentCenterRuntime.sameProcess(current, binding),
               !AgentCenterRuntime.competesForLiveRoute(held: current, incoming: binding) {
                await runtime.replaceBinding(nil, for: threadID, ifCurrent: current)
            }
            var registration = await runtime.register(summary, binding: binding)
            if case .liveElsewhere = registration {
                _ = await reconcileOccupancy(route: route)
                guard !Task.isCancelled,
                      isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID)
                else { return false }
                registration = await runtime.register(summary, binding: binding)
                if case .liveElsewhere = registration {
                    DiagnosticLogStore.appendAgentCenter(
                        "lifecycle-conflict sid=\(sessionID.uuidString.prefix(8)) pane=\(target.location.paneID.map(String.init) ?? "raw") result=kept"
                    )
                    continue
                }
            }
            guard !Task.isCancelled,
                  isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID)
            else { return false }
            do {
                let previousBindings = threadRoutes.mapValues(\.binding)
                let proof = AgentLifecycleBindingProof(
                    hostID: route.hostID,
                    binding: binding,
                    sourceIdentity: sourceIdentity,
                    processIDs: target.processIDs
                )
                let acceptance = await runtime.applyLifecycle(
                    envelope,
                    proof: proof,
                    expectedSourceIdentity: sourceIdentity
                )
                guard !Task.isCancelled,
                      isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID) else { return false }
                // The conversation this frame replaced on its pane (`/clear`)
                // left Core; the presentation drops it, and a reader on it
                // follows the pane to the conversation that holds it now.
                let replaced = await runtime.takeReplacedConversations()
                for (old, successor) in replaced {
                    await retirePlatformRoute(old, matching: previousBindings[old])
                    await bridge.refresh(old, refreshList: false, successor: successor)
                }
                let pane = target.location.paneID.map(String.init) ?? "raw"
                if case .rejected(let reason) = acceptance {
                    noteLifecycleOutcome(sessionID, pane: pane, frame: event.timestampNanoseconds,
                        "lifecycle-rejected sid=\(sessionID.uuidString.prefix(8)) pane=\(pane) provider=\(providerID.rawValue) event=\(event.event) reason=\(reason.rawValue) proven=\(provenAgentPID != nil)")
                } else if event.event == "PermissionRequest" || event.event == "Notification" {
                    noteLifecycleOutcome(sessionID, pane: pane, frame: event.timestampNanoseconds,
                        "lifecycle-accepted sid=\(sessionID.uuidString.prefix(8)) pane=\(pane) provider=\(providerID.rawValue) event=\(event.event) proven=\(provenAgentPID != nil)")
                }
                guard case .accepted = acceptance else {
                    if provenAgentPID == nil { scheduleLivenessSweep(sessionID: sessionID) }
                    if await runtime.snapshot(for: threadID)?.binding != threadRoutes[threadID]?.binding {
                        // Undo only this pass's own registration: another
                        // connection may have registered since.
                        await runtime.replaceBinding(nil, for: threadID, ifCurrent: binding)
                        await retirePlatformRoute(threadID, matching: threadRoutes[threadID]?.binding)
                    }
                    await bridge.refresh(threadID, refreshList: false)
                    continue
                }
                if event.event == "SessionEnd" || event.event == "WrapperExit" {
                    scheduleLivenessSweep(sessionID: sessionID)
                }
            }
            guard !Task.isCancelled,
                  isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID),
                  await runtime.snapshot(for: threadID)?.binding == binding else { return false }
            seenThreadIDs.insert(threadID)
            if let previous = threadRoutes[threadID],
               AgentCenterRuntime.confirmsObservation(held: previous.binding, incoming: binding) {
                // Captures fence the exact binding. Restart the watcher on
                // confirmation, while retaining Core's prompt and reader state.
                cancelLivePromptWatch(threadID)
            }
            func displaced(_ held: AgentTerminalBinding, registration: UUID) -> Bool {
                registration != threadRoute.registrationID ||
                    (held != binding && !AgentCenterRuntime.confirmsObservation(held: held, incoming: binding))
            }
            let previous = threadRoutes[threadID]
            let stored = projectionRoutes[threadID] ?? initialProjectionRoutes[threadID] ?? historicalRoutes[threadID]
            let replacedSource = stored.map { read in
                guard let locator = event.transcriptRef else { return previous?.lifecycleEvent?.transcriptRef != nil }
                return read.transcriptRef != locator || displaced(read.binding, registration: read.source.registrationID)
            } ?? false
            let changedLive = previous.map {
                $0.lifecycleEvent?.transcriptRef != event.transcriptRef || displaced($0.binding, registration: $0.registrationID)
            } ?? false
            if event.transcriptRef != nil, previous == nil || changedLive {
                // Inventory reserves claims before it publishes routes. Only the accepted live peer can keep this claim.
                let liveHost = ingestionHosts[.init(sessionID: sessionID, binding: binding)]
                for host in uniqueIngestionHosts() where host !== liveHost { host.claimedThreads.remove(threadID) }
            }
            if replacedSource || changedLive {
                cancelLivePromptWatch(threadID)
                invalidatePromptScanRoute(threadID)
                clearNativeReadFailure(threadID)
                initialProjectionRoutes.removeValue(forKey: threadID)
                if replacedSource {
                    if let owner = pendingSelectedWatch, owner.thread == threadID { finishSelectedWatchRestore(owner) }
                    readerPlaces.removeValue(forKey: threadID)
                    cancelInitialPrefetch(threadID)
                    projectionRoutes.removeValue(forKey: threadID)
                }
                if projectionRoutes[threadID] == nil {
                    projectionTasks.removeValue(forKey: threadID)?.cancel()
                    projectionTaskIDs.removeValue(forKey: threadID)
                    projectionStages.removeValue(forKey: threadID)
                    pendingProjectionRefreshes.remove(threadID)
                    pendingSeekRequests.removeValue(forKey: threadID)
                    presentation.abandonSearchLanding(threadID)
                    presentation.loadingTranscriptThreads.remove(threadID)
                }
            }
            // Only an accepted frame for this same first-read source renews
            // its bounded retry budget. Other failures still require their
            // existing recovery, and ordinary refreshes cannot renew it.
            if projectionRoutes[threadID] == nil, provenAgentPID != nil,
               lifecycle != nil || threadRoutes[threadID]?.lifecycleEvent != event,
               presentation.ingestionReadStatuses[threadID]?.code == "sourceMissing",
               presentation.threadSnapshots[threadID]?.messages.isEmpty != false,
               let transcriptRef = event.transcriptRef,
               initialProjectionRoutes[threadID]?.matchesInventorySource(transcriptRef: transcriptRef,
                   binding: binding, registrationID: route.source.registrationID) == true {
                clearNativeReadFailure(threadID)
            }
            let newPromptFrame = threadRoutes[threadID]?.lifecycleEvent != event
            threadRoutes[threadID] = threadRoute
            if replacedSource { scheduleNativeInterests() }
            if provenAgentPID != nil { scheduleWarm(sessionID: sessionID) }
            historicalRoutes.removeValue(forKey: threadID)
            terminalAdapters[threadID] = makeTerminalAdapter(threadID: threadID, session: route, thread: threadRoute)
            if newPromptFrame {
                livePromptLifecycleSequences[threadID] = arrivalSequence
                livePromptFrameTimes[threadID] = .now
            }
            // A candidate's process set changes before its PID is named.
            for (candidateID, candidate) in candidateRoutes
            where candidate.registrationID == route.source.registrationID
                && candidate.location.sessionID == target.location.sessionID && candidate.location.paneID == target.location.paneID {
                candidateRoutes.removeValue(forKey: candidateID)
                await runtime.removeCandidate(candidateID)
            }
            if newPromptFrame { wakeLivePromptWatch(threadID) } else { startLivePromptWatch(threadID) }
            guard !Task.isCancelled,
                  isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID),
                  threadRoutes[threadID]?.binding == binding
            else { return false }
            await bridge.refresh(threadID, refreshList: false)
            await synchronizePresentation()
            publishSwipePadEvidence(for: sessionID)
            if presentation.threadSnapshots[threadID]?.summary.attention == AgentAttention.none {
                await invalidateAttentionIfPresent(for: threadID)
            } else {
                await scheduleAttentionIfNeeded(for: threadID)
            }
            // Bootstrap metadata once. The visible transcript owns its
            // periodic refresh; output discovery must not continuously scan
            // every agent's entire remote transcript in the background.
            if let transcriptRef = event.transcriptRef {
                projectDiscoveredTranscript(threadID, route: .init(transcriptRef: transcriptRef, providerID: providerID,
                    binding: binding, source: route.source))
            }
        }
        await retireAbsentRoutes(
            registrationID: route.source.registrationID,
            scope: scope,
            seenThreadIDs: seenThreadIDs,
            seenCandidateIDs: seenCandidateIDs
        )
        await synchronizePresentation()
        publishSwipePadEvidence(for: sessionID)
        await resolvePendingNotificationRoutes()
        return false
    }

    private func isKnownForeign(_ pid: Int, at place: AgentInstanceID) -> Bool {
        (foreignLifecyclePIDs[place]?[pid]).map { $0 > Date() } ?? false
    }

    /// The newest route whose proven agent still runs in `target`'s pane.
    /// Matched by place and process, not by the whole location: a tmux
    /// window renames itself after its active command.
    private func paneHolder(of target: AgentProbeTarget, registrationID: UUID) -> AppleAgentThreadRoute? {
        threadRoutes.values.filter { held in
            held.registrationID == registrationID
                && held.location.sessionID == target.location.sessionID && held.location.paneID == target.location.paneID
                && (held.binding.agentPID.map(target.processIDs.contains) ?? false)
        }.max { ($0.lifecycleEvent?.timestampNanoseconds ?? 0) < ($1.lifecycleEvent?.timestampNanoseconds ?? 0) }
    }

    private func reconcileOccupancy(route: AppleAgentSessionRoute) async -> Bool {
        let sessionID = route.source.sessionID
        guard applicationActive,
              isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID),
              let observeOccupancy = route.source.observeOccupancy else { return false }
        let live = threadRoutes.filter {
            $0.value.registrationID == route.source.registrationID && $0.value.location.sessionID == sessionID
                && $0.value.binding.agentPID != nil
        }
        let bindings = live.mapValues(\.binding)
        guard !bindings.isEmpty else { return false }
        let observed = await observeOccupancy(Array(bindings.values))
        guard let observed,
              !Task.isCancelled, applicationActive,
              isSessionRegistrationCurrent(sessionID, registrationID: route.source.registrationID),
              threadRoutes.filter({
                  $0.value.registrationID == route.source.registrationID && $0.value.location.sessionID == sessionID
                      && $0.value.binding.agentPID != nil
              }).mapValues(\.binding) == bindings else {
            noteOccupancyOutcome(sessionID, observed == nil ? "unobserved" : "superseded")
            return false
        }
        var contexts: [AgentTerminalBinding] = []
        for binding in bindings.values where !contexts.contains(where: {
            $0.transport == binding.transport && $0.tmuxSession == binding.tmuxSession
        }) { contexts.append(binding) }
        var didRetire = false
        var retiredCount = 0
        var heldCount = 0
        for context in contexts {
            let observation = AgentOccupancyObservation(hostID: route.hostID, liveSessionID: sessionID,
                carrierGeneration: route.carrierGeneration, transport: context.transport,
                tmuxSession: context.tmuxSession, panes: observed.panes, allPaneIDs: observed.allPaneIDs)
            // Routes the observation proves absent that Core declines to
            // retire hold a binding Core no longer treats as live.
            let provedAbsent = Set(AgentOccupancyPolicy.retirements(live: bindings.map { ($0.key, $0.value) },
                observation: observation))
            let retired = await runtime.reconcileOccupancy(observation)
            for id in retired { await retirePlatformRoute(id, matching: bindings[id]) }
            didRetire = didRetire || !retired.isEmpty
            retiredCount += retired.count
            heldCount += provedAbsent.subtracting(retired).count
        }
        let staleCarrier = bindings.values.filter { $0.carrierGeneration != route.carrierGeneration }.count
        noteOccupancyOutcome(sessionID,
            "observed retired=\(retiredCount) held=\(heldCount) staleCarrier=\(staleCarrier) contexts=\(contexts.count)")
        return didRetire
    }

    /// Every discovery pass re-reads a pane's retained frame; log each frame's
    /// admission once.
    private func noteLifecycleOutcome(_ sessionID: UUID, pane: String, frame: UInt64, _ line: String) {
        let key = "\(sessionID.uuidString):\(pane)"
        let outcome = "\(frame) \(line)"
        guard lifecycleDiagnosticOutcomes[key] != outcome else { return }
        lifecycleDiagnosticOutcomes[key] = outcome
        DiagnosticLogStore.appendAgentCenter(line)
    }

    private func noteOccupancyOutcome(_ sessionID: UUID, _ outcome: String) {
        guard occupancyDiagnosticOutcomes[sessionID] != outcome else { return }
        occupancyDiagnosticOutcomes[sessionID] = outcome
        DiagnosticLogStore.appendAgentCenter("occupancy-reconcile sid=\(sessionID.uuidString.prefix(8)) result=\(outcome)")
    }

    private func retirePlatformRoute(_ threadID: AgentThreadID, matching binding: AgentTerminalBinding?) async {
        guard let route = threadRoutes[threadID], route.binding == binding else { return }
        if let owner = pendingSelectedWatch, owner.thread == threadID, owner.registrationID == route.registrationID {
            finishSelectedWatchRestore(owner)
        }
        finishReplacementHold(threadID, shows: false)
        let place = AgentInstanceID(sessionID: route.location.sessionID, paneID: route.location.paneID)
        lastLifecycleDeliveries.removeValue(forKey: place)
        foreignLifecyclePIDs.removeValue(forKey: place)
        cancelInitialPrefetch(threadID)
        invalidatePromptScanRoute(threadID)
        clearNativeReadFailure(threadID)
        threadRoutes.removeValue(forKey: threadID)
        terminalAdapters.removeValue(forKey: threadID)
        projectionTasks.removeValue(forKey: threadID)?.cancel()
        cancelLivePromptWatch(threadID)
        presentation.loadingTranscriptThreads.remove(threadID)
        projectionTaskIDs.removeValue(forKey: threadID)
        projectionStages.removeValue(forKey: threadID)
        pendingProjectionRefreshes.remove(threadID)
        pendingHistoryRequests.remove(threadID)
        pendingFillRequests.remove(threadID)
        pendingLatestRequests.remove(threadID)
        pendingSeekRequests.removeValue(forKey: threadID)
        presentation.abandonSearchLanding(threadID)
        outgoingReceiptLeases.removeValue(forKey: threadID)
        projectionRoutes.removeValue(forKey: threadID)
        initialProjectionRoutes.removeValue(forKey: threadID)
        // A live bind dropped its listing; only a pass lists it as history.
        if sessionRoutes[route.location.sessionID]?.source.registrationID == route.registrationID {
            startInventory(sessionID: route.location.sessionID)
        }
        await invalidateAttentionIfPresent(for: threadID)
        await bridge.refresh(threadID, refreshList: false)
    }

    /// Successful discovery is authoritative for the scope it was asked to
    /// inspect. Remove only absent live routes/candidates from that scope;
    /// historic inventory remains read-only and is intentionally untouched.
    private func retireAbsentRoutes(
        registrationID: UUID,
        scope: AgentCenterV2DiscoveryScope,
        seenThreadIDs: Set<AgentThreadID>,
        seenCandidateIDs: Set<AgentSourceCandidateID>,
        refreshLaunchSuggestions: Bool = true
    ) async {
        let liveLocations = Dictionary(uniqueKeysWithValues: threadRoutes.compactMap { id, route in
            route.registrationID == registrationID && route.binding.agentPID == nil ? (id, route.location) : nil
        })
        let absentThreads = scope.absentRouteIDs(
            locations: liveLocations,
            seenIDs: seenThreadIDs
        )
        // tmux announces a retired place's unchanged option again when it
        // returns (a reattach, `fg`); that announcement must buy a pass.
        let retiredPlaces = absentThreads.compactMap { liveLocations[$0] }.map {
            AgentInstanceID(sessionID: $0.sessionID, paneID: $0.paneID)
        }
        for place in retiredPlaces {
            lastLifecycleDeliveries.removeValue(forKey: place)
            // Judged against the agent that held the place, now gone.
            foreignLifecyclePIDs.removeValue(forKey: place)
        }
        for threadID in absentThreads {
            // An earlier iteration's awaits may have let this registration
            // retire, or a replacement register: clear only this route's own.
            guard let binding = threadRoutes[threadID]?.binding else { continue }
            await runtime.replaceBinding(nil, for: threadID, ifCurrent: binding)
            await retirePlatformRoute(threadID, matching: binding)
        }

        let candidateLocations = Dictionary(uniqueKeysWithValues: candidateRoutes.compactMap { id, route in
            route.registrationID == registrationID ? (id, route.location) : nil
        })
        let absentCandidates = scope.absentRouteIDs(
            locations: candidateLocations,
            seenIDs: seenCandidateIDs
        )
        for candidateID in absentCandidates {
            if let location = candidateLocations[candidateID] {
                lastLifecycleDeliveries.removeValue(forKey: AgentInstanceID(sessionID: location.sessionID, paneID: location.paneID))
            }
            candidateRoutes.removeValue(forKey: candidateID)
            await bridge.removeCandidate(candidateID)
        }
        if !absentThreads.isEmpty || !absentCandidates.isEmpty {
            publishSwipePadEvidence(for: scope.sessionID)
            await synchronizePresentation(refreshLaunchSuggestions: refreshLaunchSuggestions)
        }
    }

    /// Keeps each retired conversation's newest proven frame for the
    /// connection that replaces its tmux pane's carrier.
    private func rememberRetiredPaneHolder(_ route: AppleAgentThreadRoute, hostID: UUID) {
        guard let paneID = route.location.paneID,
              let pid = route.binding.agentPID,
              let event = route.lifecycleEvent, event.agentPID == pid else { return }
        let key = AppleAgentRetiredPaneHolder.Key(hostID: hostID, paneID: paneID,
            provider: event.provider, providerSessionID: event.providerSessionID)
        if let previous = retiredPaneHolders[key],
           previous.lifecycleEvent.timestampNanoseconds >= event.timestampNanoseconds { return }
        retiredPaneHolders[key] = AppleAgentRetiredPaneHolder(lifecycleEvent: event, agentPID: pid, retiredAt: Date())
        if retiredPaneHolders.count > AppleAgentRetiredPaneHolder.limit,
           let oldest = retiredPaneHolders.min(by: { $0.value.retiredAt < $1.value.retiredAt })?.key {
            retiredPaneHolders.removeValue(forKey: oldest)
        }
    }

    private func retireRoutes(forRegistrationID registrationID: UUID, rememberingHostID hostID: UUID? = nil) {
        let readRoutes = projectionRoutes.merging(initialProjectionRoutes) { current, _ in current }
            .merging(historicalRoutes) { current, _ in current }
        let historicalReaders = readRoutes.keys.filter { threadRoutes[$0] == nil && readRoutes[$0]?.source.registrationID == registrationID }
        let live = threadRoutes.filter { $0.value.registrationID == registrationID }.keys
        historicalRoutes = historicalRoutes.filter { $0.value.source.registrationID != registrationID }
        projectionRoutes = projectionRoutes.filter { $0.value.source.registrationID != registrationID }
        initialProjectionRoutes = initialProjectionRoutes.filter { $0.value.source.registrationID != registrationID }
        if let owner = pendingSelectedWatch, owner.registrationID == registrationID { finishSelectedWatchRestore(owner) }
        for threadID in Set(live).union(historicalReaders) {
            invalidatePromptScanRoute(threadID)
            if returningDetail == threadID { returningDetail = nil }
            let retiredBinding = threadRoutes[threadID]?.binding
            finishReplacementHold(threadID, shows: false)
            if let hostID, let route = threadRoutes[threadID] {
                rememberRetiredPaneHolder(route, hostID: hostID)
            }
            cancelInitialPrefetch(threadID)
            clearNativeReadFailure(threadID)
            threadRoutes.removeValue(forKey: threadID)
            terminalAdapters.removeValue(forKey: threadID)
            projectionTasks.removeValue(forKey: threadID)?.cancel()
            cancelLivePromptWatch(threadID)
            if presentation.loadingTranscriptThreads.contains(threadID) { presentation.loadingTranscriptThreads.remove(threadID) }
            projectionTaskIDs.removeValue(forKey: threadID)
            projectionStages.removeValue(forKey: threadID)
            pendingProjectionRefreshes.remove(threadID)
            pendingHistoryRequests.remove(threadID)
            pendingFillRequests.remove(threadID)
            pendingLatestRequests.remove(threadID)
            pendingSeekRequests.removeValue(forKey: threadID)
            presentation.abandonSearchLanding(threadID)
            outgoingReceiptLeases.removeValue(forKey: threadID)
            guard let retiredBinding else { continue }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A replacement source can rediscover the same stable thread
                // before this cleanup task runs. Never let the retired source
                // clear a binding already owned by that newer registration.
                guard self.threadRoutes[threadID] == nil else { return }
                await self.invalidateAttentionIfPresent(for: threadID)
                // The replacement may have restored the thread meanwhile.
                guard self.threadRoutes[threadID] == nil else { return }
                // Its discovery registers the new binding in Core several awaits
                // before it records the route here: clear only the retired one.
                if case .heldElsewhere(let held)? = await self.clearRetiredBinding(retiredBinding, for: threadID) {
                    DiagnosticLogStore.appendAgentCenter(
                        "route-retire kept-newer-binding provider=\(threadID.providerID.rawValue) retired=\(retiredBinding.liveSessionID.uuidString.prefix(8)):\(retiredBinding.carrierGeneration) held=\(held.liveSessionID.uuidString.prefix(8)):\(held.carrierGeneration)")
                }
            }
        }
        let removedCandidates = candidateRoutes.filter {
            $0.value.registrationID == registrationID
        }.map(\.key)
        for candidateID in removedCandidates {
            candidateRoutes.removeValue(forKey: candidateID)
            Task { @MainActor [weak self] in
                guard let self, self.candidateRoutes[candidateID] == nil else { return }
                await self.bridge.removeCandidate(candidateID)
            }
        }
    }

    func makeTerminalAdapter(
        threadID: AgentThreadID,
        session: AppleAgentSessionRoute,
        thread: AppleAgentThreadRoute
    ) -> AppleAgentTerminalAdapter {
        let source = session.source
        let location = thread.location
        let profile = thread.profile
        let binding = thread.binding
        let registrationID = thread.registrationID
        let operations = AppleAgentTerminalOperations(
            inspect: { [weak self] expected in
                // Read-only inspection/navigation may finish across an exact
                // observation confirmation. Old observe-only bindings still
                // cannot pass any mutation's independent capability checks.
                guard let self,
                      self.isCurrent(expected, threadID: threadID, registrationID: registrationID,
                        allowingObservationConfirmation: true)
                else { throw AgentActionError.staleBinding }
                // No settled frame (tmux moved the cursor mid-capture, a redraw
                // was in flight, or a process probe missed). Callers may retry.
                guard let target = await AppleAgentPromptCapture.inspection(threadID.providerID, source)(location, expected.agentPID)
                else { throw AppleAgentInspectionUnavailable.capture }
                guard self.isCurrent(expected, threadID: threadID, registrationID: registrationID,
                        allowingObservationConfirmation: true),
                      self.target(target, stillMatches: profile, binding: expected),
                      expected.agentPID.map(target.processIDs.contains) ?? true
                else { throw AgentActionError.staleBinding }
                let promptRequest = AppleAgentPromptCapture.request(threadID.providerID, target)
                // A dialog whose question scrolled off still blocks the
                // composer; only its thread's waiting call lets it answer.
                let parsed = promptRequest.flatMap { AgentPromptGrammar.observe($0, allowingCroppedTop: true) }
                return AppleAgentTerminalInspection(
                    observation: AgentTerminalObservation(
                        binding: expected,
                        liveTail: target.visibleText ?? "",
                        prompt: parsed.flatMap { observed in
                            AgentAuthoritativePrompt(signature: observed.signature,
                                options: observed.options.map {
                                    TesseraCore.AgentPromptOption(id: $0.id, label: $0.label, isDefault: $0.isDefault)
                                }, cursorOwned: true, visiblyBlocking: observed.blocksComposer)
                        }
                    ),
                    promptScreen: parsed,
                    promptRequest: promptRequest,
                    composerText: target.currentInputLine,
                    queueSupported: true,
                    composerRow: target.cursorRow,
                    composerColumn: target.cursorColumn,
                    composerVisibleText: target.visibleText,
                    composerCursorVisible: target.cursorVisible,
                    screenEvidence: target.screenEvidence,
                    bracketedPasteEnabled: target.bracketedPasteEnabled
                )
            },
            sendText: { [weak self] data, purpose, expected, inspection in
                // Both refusals precede the first byte; only `send` itself is
                // ambiguous.
                guard let self,
                      self.isCurrent(expected, threadID: threadID, registrationID: registrationID),
                      expected.capabilities.contains(purpose == .promptAnswer ? .promptAnswer : .send),
                      expected.agentPID != nil,
                      inspection.observation.binding == expected
                else { throw AppleAgentSendNotWritten(error: .staleBinding, reason: "route", attempts: 0, shape: nil) }
                // An end accepted while this action awaited its inspection
                // revokes it: the process may already run the next conversation.
                guard !self.conversationEnded(threadID)
                else { throw AppleAgentSendNotWritten(error: .staleBinding, reason: "conversation-ended", attempts: 0, shape: nil) }
                guard let bytes = AppleAgentTerminalInputPolicy.bytes(data, purpose: purpose, provider: threadID.providerID.rawValue,
                        bracketedPasteEnabled: inspection.bracketedPasteEnabled)
                else { throw AppleAgentSendNotWritten(error: .unavailable, reason: "input-policy", attempts: 0, shape: nil) }
                // Checked just before `send`; a refusal `send` still makes
                // after this check stays ambiguous, the safe direction.
                if let refusal = source.sendRefusal?(location, Array(bytes)) {
                    throw AppleAgentSendNotWritten(error: refusal == "empty" ? .unavailable : .staleBinding,
                        reason: "transport-\(refusal)", attempts: 0, shape: nil)
                }
                // An answer's last admission: a prompt transition Core accepted
                // since its check stops the bytes here, before they go.
                if let commit = inspection.commitWrite, !commit() {
                    throw AppleAgentSendNotWritten(error: .stalePrompt, reason: "prompt-changed", attempts: 0, shape: nil)
                }
                return await source.send(location, Array(bytes))
            },
            sendKey: { [weak self] key, expected, inspection in
                guard let self,
                      self.isCurrent(expected, threadID: threadID, registrationID: registrationID),
                      !self.conversationEnded(threadID),
                      (key == .escape
                        ? expected.capabilities.contains(.interrupt)
                        : expected.capabilities.contains(.send)),
                      expected.agentPID != nil,
                      inspection.observation.binding == expected
                else { return false }
                // The acknowledged byte path delivers Tab to the exact raw
                // or tmux carrier; it does not enter bracketed paste mode.
                if key == .tab { return await source.send(location, [0x09]) }
                if let semantic = source.sendKey {
                    return await semantic(location, key == .return ? .enter : .escape)
                }
                return await source.send(location, key == .return ? [0x0D] : [0x1B])
            },
            verifySubmission: { [weak self] _, submittedText, expected in
                guard let self,
                      self.isCurrent(expected, threadID: threadID, registrationID: registrationID),
                      let fresh = await source.inspectInputTarget(location, expected.agentPID),
                      self.isCurrent(expected, threadID: threadID, registrationID: registrationID),
                      fresh.location == location,
                      expected == binding,
                      self.target(fresh, stillMatches: profile, binding: expected),
                      expected.agentPID.map(fresh.processIDs.contains) ?? false,
                      let cursor = fresh.currentInputLine,
                      let visible = fresh.visibleText
                else { return false }
                // Return is confirmed only after the exact pane/raw cursor no
                // longer owns the inserted composer payload. Echoed transcript
                // text may remain in the terminal body and is not used here.
                return AgentComposerEvidence.presence(provider: threadID.providerID.rawValue,
                    visibleText: visible, cursorLine: cursor, text: submittedText, cursorRow: fresh.cursorRow) == .absent
            },
            openExactBinding: { [weak self] expected in
                // The adapter proved this pane moments ago. A capture that
                // races a redraw is retried briefly, not read as a new pane.
                var fresh: AgentProbeTarget?
                for attempt in 0..<3 where fresh == nil {
                    if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
                    guard let self, self.isCurrent(expected, threadID: threadID, registrationID: registrationID,
                        allowingObservationConfirmation: true) else { return .staleBinding }
                    fresh = await source.inspectInputTarget(location, expected.agentPID)
                }
                guard let self,
                      self.isCurrent(expected, threadID: threadID, registrationID: registrationID,
                        allowingObservationConfirmation: true)
                else { return .staleBinding }
                guard let fresh else { return .inputNotReady }
                guard self.target(fresh, stillMatches: profile, binding: expected),
                      expected.agentPID.map(fresh.processIDs.contains) ?? true
                else { return .staleBinding }
                source.jump(location)
                return .opened
            }
        )
        return AppleAgentTerminalAdapter(binding: binding, operations: operations)
    }

    /// Cold notification routing must not trust a cached presentation binding.
    /// Re-inspect the exact owner route so a queued tap cannot select a pane
    /// which was replaced, moved, or lost while the app was suspended.
    func currentBindingIsProven(
        threadID: AgentThreadID,
        binding: AgentTerminalBinding
    ) async -> Bool {
        guard let route = threadRoutes[threadID],
              route.binding == binding,
              let session = sessionRoutes[binding.liveSessionID],
              session.source.registrationID == route.registrationID,
              let fresh = await session.source.inspectInputTarget(route.location, route.binding.agentPID),
              isCurrent(binding, threadID: threadID, registrationID: route.registrationID)
        else { return false }
        return target(fresh, stillMatches: route.profile, binding: binding)
            && (binding.agentPID.map(fresh.processIDs.contains) ?? true)
    }

    func projectDiscoveredTranscript(_ thread: AgentThreadID, route: AppleAgentProjectionRoute) {
        guard projectionRoutes[thread] == nil, isSessionRegistrationCurrent(route.source.sessionID, registrationID: route.source.registrationID)
        else { return }
        initialProjectionRoutes[thread] = route
        if let host = ingestionHosts[.init(sessionID: route.source.sessionID, binding: route.binding)],
           host.connection?.atWindowCapacity == true, host.connection?.isClosed == false, host.handleLocators[thread] == route.transcriptRef,
           !isDisplayingThread(thread), pendingSelectedWatch?.thread != thread { return }
        project(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: thread,
                binding: route.binding, source: route.source, cursor: nil, discovery: true)
    }

    func recoverVisibleCard(_ thread: AgentThreadID) {
        guard pendingSelectedWatch == nil, ingestionVisibleCards.contains(thread), !isDisplayingThread(thread),
              projectionTasks[thread] == nil, projectionRoutes[thread] != nil,
              let route = readRoute(for: thread), route.binding.agentPID != nil,
              isProjectionEndpointCurrent(route.binding, threadID: thread, registrationID: route.source.registrationID) else { return }
        let key = AppleAgentIngestionHostKey(sessionID: route.source.sessionID, binding: route.binding)
        if let host = ingestionHosts[key], host.connection?.isClosed == false,
           host.threads[thread] != nil, matchesWindowRoute(thread, on: host) { return }
        project(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: thread,
                binding: route.binding, source: route.source, cursor: nil, discovery: true)
    }

    private func project(
        transcriptRef: String,
        providerID: AgentProviderID,
        threadID: AgentThreadID,
        binding: AgentTerminalBinding,
        source: AgentSessionSource,
        cursor: String?, nativeDirection: String = "before", seek: AgentSearchResult? = nil,
        after predecessor: Task<Void, Never>? = nil, pagedPrompt: AgentSearchResult? = nil, discovery: Bool = false
    ) {
        guard AgentCenterV2ReadPolicy.allows(
            isEnabled: isEnabled,
            applicationActive: applicationActive,
            hasSurfaceDemand: hasSurfaceDemand
        ), !ingestionManualReadThreads.contains(threadID), ingestionReadRetryTasks[threadID] == nil else {
            if let seek { presentation.abandonSearchLanding(threadID, recordID: seek.recordID) }
            return
        }
        if cursor == nil, nativeDirection != "bootstrap", nativeDirection != "seek",
           initialPrefetchTasks[threadID]?.isCancelled == false { return }
        // A newest-page refresh must let its bounded in-flight read finish.
        // Source retirement cancels the old task separately; repeatedly
        // replacing it on terminal output can otherwise starve projection.
        if projectionTasks[threadID]?.isCancelled == false || outgoingReceiptLeases[threadID] != nil {
            if nativeDirection == "bootstrap" { pendingLatestRequests.insert(threadID) }
            else if let seek { pendingSeekRequests[threadID] = seek }
            else if cursor == nil { pendingProjectionRefreshes.insert(threadID) }
            else if nativeDirection == "before" { pendingHistoryRequests.insert(threadID) }
            return
        }
        pendingProjectionRefreshes.remove(threadID)
        if cursor == nil, projectionRoutes[threadID] == nil, historicalRoutes[threadID] == nil {
            initialProjectionRoutes[threadID] = AppleAgentProjectionRoute(transcriptRef: transcriptRef,
                providerID: providerID, binding: binding, source: source)
        }
        let cancelledPrefetch = cancelInitialPrefetch(threadID)
        let retired = projectionTasks[threadID]
        let registrationID = source.registrationID
        let taskID = UUID()
        let protectedToken = presentationHolds[threadID].flatMap { $0.suspended ? $0.token : nil }
        projectionTaskIDs[threadID] = taskID
        let displayGeneration = visibilityGeneration
        if let owner = pendingSelectedWatch, owner.thread == threadID, owner.registrationID == registrationID,
           owner.key == AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding), owner.generation == displayGeneration {
            pendingSelectedWatch?.readTaskID = taskID
        }
        // Only a thread the reader opened holds optional work back; a card's
        // discovery read does not.
        if Self.readsNatively(providerID), (!discovery && presentation.selectedThreadID == threadID) ||
            ingestionOpenDetails.contains(threadID) || pendingSelectedWatch?.thread == threadID {
            waitingProjectionReads[taskID] = (AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding), nil)
        }
        projectionStages[threadID] = "queued"
        var timing = AgentOpenTiming()
        timing.concurrent = projectionTasks.values.count
        timing.retry = ingestionReadFailureCounts[threadID, default: 0]
        timing.initial = cursor == nil && presentation.threadSnapshots[threadID]?.messages.isEmpty != false
        openTimings[threadID] = timing
        if cursor != nil || nativeDirection == "seek" || pagedPrompt != nil || presentation.threadSnapshots[threadID]?.messages.isEmpty != false {
            if !presentation.loadingTranscriptThreads.contains(threadID) { presentation.loadingTranscriptThreads.insert(threadID) }
        }
        // A read that outlasts these marks logs where it waits.
        let slowRead = Task { @MainActor [weak self] in
            for (mark, wait) in [(5, 5), (30, 25)] {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                guard let self, AgentCenterV2TaskOwnership.owns(currentTaskID: self.projectionTaskIDs[threadID], taskID: taskID) else { return }
                DiagnosticLogStore.appendAgentCenter(
                    "v2-project slow seconds=\(mark) stage=\(self.projectionStages[threadID] ?? "none") provider=\(providerID.rawValue) direction=\(cursor == nil && nativeDirection == "before" ? "latest" : nativeDirection) loading=\(self.presentation.loadingTranscriptThreads.contains(threadID)) prefetch=\(self.initialPrefetchTasks[threadID] != nil)"
                )
            }
        }
        projectionTasks[threadID] = Task { @MainActor [weak self] in
            guard let self else { slowRead.cancel(); return }
            @MainActor func protectInterruptedRead() {
                guard self.visibilityGeneration == displayGeneration else { return }
                self.endInterruptedReplacementRead(threadID, taskID: taskID, protectedToken: protectedToken)
            }
            let started = Date()
            var timingResult = "ok"
            defer {
                self.waitingProjectionReads.removeValue(forKey: taskID)
                if Task.isCancelled {
                    protectInterruptedRead()
                }
                slowRead.cancel()
                self.performanceDiagnostics.record(cursor == nil ? "refresh" : "history", since: started)
                if AgentCenterV2TaskOwnership.owns(
                    currentTaskID: self.projectionTaskIDs[threadID], taskID: taskID
                ) {
                    if var timing = self.openTimings.removeValue(forKey: threadID),
                       timing.initial || timing.elapsed >= .seconds(1) || DiagnosticLogStore.isVerboseEnabled {
                        DiagnosticLogStore.appendAgentCenter(timing.line(provider: providerID.rawValue,
                            direction: cursor == nil && nativeDirection == "before" ? "latest" : nativeDirection,
                            result: Task.isCancelled ? "cancelled" : timingResult))
                    }
                    self.projectionTasks.removeValue(forKey: threadID)
                    self.projectionTaskIDs.removeValue(forKey: threadID)
                    let key = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding)
                    if let owner = self.pendingSelectedWatch, owner.thread == threadID, owner.key == key,
                       owner.generation == displayGeneration, owner.registrationID == registrationID, owner.readTaskID == taskID,
                       timingResult != "ok" || self.ingestionHosts[key]?.connection?.isClosed != false ||
                        self.ingestionHosts[key]?.bootstrapped.contains(threadID) != true || self.presentationHolds[threadID] != nil ||
                        self.ingestionManualReadThreads.contains(threadID) || self.presentation.ingestionCapacityThreads.contains(threadID) {
                        self.finishSelectedWatchRestore(owner)
                    }
                    self.scheduleWarm(sessionID: source.sessionID)
                    if self.isDisplayingThread(threadID) { self.refreshDirtyInventories() }
                    if self.ingestionHosts.values.contains(where: { $0.evictedWindows.contains(threadID) }) { self.scheduleNativeInterests() }
                    self.projectionStages.removeValue(forKey: threadID)
                    if self.presentation.loadingTranscriptThreads.contains(threadID) { self.presentation.loadingTranscriptThreads.remove(threadID) }
                    let queuedSeek = self.pendingSeekRequests.removeValue(forKey: threadID)
                    // A read that ended short of the match opens at the newest
                    // page, as does a queued match a cancelled read won't replay.
                    for ended in [queuedSeek == nil ? seek : nil, Task.isCancelled ? queuedSeek : nil, pagedPrompt].compactMap({ $0 }) {
                        self.presentation.abandonSearchLanding(threadID, recordID: ended.recordID)
                    }
                    if let queuedSeek, !Task.isCancelled { self.requestSeek(queuedSeek, replayed: true) }
                    // A match that needs no read leaves navigation queued
                    // after it (the newest page chosen over it) to run.
                    let idle = !Task.isCancelled && self.projectionTasks[threadID] == nil && self.pendingSeekRequests[threadID] == nil
                    if idle, self.pendingLatestRequests.remove(threadID) != nil {
                        self.pendingHistoryRequests.remove(threadID)
                        self.pendingProjectionRefreshes.remove(threadID)
                        self.requestNewerPage(threadID, latest: true)
                    } else if idle, self.pendingHistoryRequests.remove(threadID) != nil {
                        self.requestOlderPage(threadID)
                    } else if idle, self.pendingProjectionRefreshes.remove(threadID) != nil {
                        self.project(
                            transcriptRef: transcriptRef, providerID: providerID,
                            threadID: threadID, binding: binding, source: source, cursor: nil, discovery: discovery
                        )
                    } else if idle, self.pendingFillRequests.remove(threadID) != nil {
                        self.requestOlderPage(threadID, fill: true)
                    }
                }
            }
            let isCurrent: @MainActor @Sendable (AgentTerminalBinding) -> Bool = { [weak self] candidate in
                self?.isProjectionEndpointCurrent(
                    candidate,
                    threadID: threadID,
                    registrationID: registrationID
                ) == true
            }
            // Wait only for canceled optional work to release its local window
            // ownership. Its unanswered read is canceled independently.
            self.noteProjectionStage(threadID, taskID: taskID, "prefetch-join")
            await cancelledPrefetch?.value
            await retired?.value
            await predecessor?.value
            self.noteProjectionStage(threadID, taskID: taskID, "started")
            guard !Task.isCancelled else { return }
            guard case .available(let factory) = source.projectorExecAvailability(binding, isCurrent) else {
                if self.ingestionHosts[AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding)]?.connection?.isClosed == true {
                    protectInterruptedRead()
                } else if let protectedToken { self.endReplacementHold(threadID, token: protectedToken, shows: true, includingSuspended: true) }
                return
            }
            do {
                if let pagedPrompt {
                    let route = AppleAgentProjectionRoute(transcriptRef: transcriptRef, providerID: providerID,
                        binding: binding, source: source)
                    try await self.pageToOpenCodePrompt(pagedPrompt, route: route)
                    return
                }
                if [.codex, .claude, .pi, .opencode, .kimi].contains(providerID) {
                    // A page read around a row (a match, the reader's place)
                    // is not the newest page older history prefetches from.
                    let apart = try await self.projectNative(transcriptRef: transcriptRef, providerID: providerID,
                        threadID: threadID, binding: binding, source: source, cursor: cursor, direction: nativeDirection, seek: seek,
                        discovery: discovery)
                    if cursor == nil, !apart, let route = self.projectionRoutes[threadID],
                       let connection = self.ingestionHosts[AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding)]?.connection {
                        self.scheduleInitialPrefetch(threadID: threadID, route: route, nativeConnection: connection)
                    }
                    return
                }
                let exec = AppleAgentStreamingExecPort(binding: binding, factory: factory)
                let endpoint = AppleAgentProjectionEndpoint.projector(exec: exec, searchThreadID: threadID)
                let channel = AppleAgentRemoteDataChannel(binding: binding, endpoint: endpoint)
                let initialSnapshot = await self.runtime.snapshot(for: threadID)
                let isInitial = cursor == nil && initialSnapshot?.cursor == nil
                    && initialSnapshot?.messages.isEmpty != false
                guard !Task.isCancelled,
                      let request = AgentProjectionRequest(kind: .project, providerID: providerID,
                        transcriptRef: transcriptRef, cursor: cursor,
                        limitBytes: AgentProjectionRequest.maximumBytes,
                        limitRecords: AgentProjectionRequest.maximumRecords,
                        continuationCursor: cursor == nil ? initialSnapshot?.cursor : nil) else { return }
                self.noteProjectionStage(threadID, taskID: taskID, "project-stream")
                for try await page in try await channel.project(request) {
                    guard !Task.isCancelled,
                          self.isProjectionEndpointCurrent(binding, threadID: threadID, registrationID: registrationID),
                          self.projectionTaskIDs[threadID] == taskID else { return }
                    guard await self.apply(page: page, to: threadID).accepted else { return }
                    guard !Task.isCancelled,
                          self.isProjectionEndpointCurrent(binding, threadID: threadID, registrationID: registrationID),
                          self.projectionTaskIDs[threadID] == taskID else { return }
                    // A read route is published only by an accepted page on a
                    // current endpoint; a retired or superseded projector must
                    // not become the route later navigation reuses.
                    let route = AppleAgentProjectionRoute(transcriptRef: transcriptRef, providerID: providerID,
                        binding: binding, source: source)
                    self.projectionRoutes[threadID] = route
                    if isInitial, page.hasMore, page.cursor != cursor {
                        self.scheduleInitialPrefetch(threadID: threadID, route: route)
                    }
                }
            } catch is CancellationError {
                timingResult = "cancelled"
                protectInterruptedRead()
                return
            } catch {
                // A closed set: a host can send any word as an error code. The
                // `v2-project` failure line carries the classified reason.
                timingResult = error as? AgentIngestionError == .remote("busy") ? "busy" : "failed"
                if Task.isCancelled || error as? AgentIngestionError == .remote("disconnected") ||
                    self.ingestionHosts[AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: binding)]?.connection?.isClosed == true {
                    protectInterruptedRead()
                    return
                }
                guard !Task.isCancelled,
                      self.isProjectionEndpointCurrent(binding, threadID: threadID, registrationID: registrationID),
                      self.projectionTaskIDs[threadID] == taskID else { return }
                if let hold = self.presentationHolds[threadID], hold.ownerTaskID == taskID {
                    self.endReplacementHold(threadID, token: hold.token, shows: true)
                }
                if let protectedToken { self.endReplacementHold(threadID, token: protectedToken, shows: true, includingSuspended: true) }
                // Before a first page lands no thread handle exists for the
                // connection's typed recovery to act on, so a first read that
                // raced a transcript replacement, an interrupted read or a
                // renewed connection retries here, bounded, as a missing source does.
                let sourceMissing = error as? AgentIngestionError == .remote("sourceMissing")
                let recoverable = sourceMissing || error as? AgentProjectionError == .sourceChanged
                    || self.presentation.ingestionReadStatuses[threadID].map {
                        [.retryRead, .rebootstrap, .renewConnection].contains($0.recovery)
                    } == true
                if let route = self.initialProjectionRoutes[threadID], recoverable {
                    if sourceMissing, self.presentation.ingestionReadStatuses[threadID] == nil {
                        self.presentation.ingestionReadStatuses[threadID] = try? AgentIngestionReadStatus.decode(.object([
                            "v": .number(1), "state": .string("failed"), "domain": .string("source"),
                            "recovery": .string("manual"), "code": .string("sourceMissing")]))
                    }
                    self.scheduleInitialProjectionRetry(threadID, route: route)
                } else if self.initialProjectionRoutes[threadID] != nil,
                          self.presentation.ingestionReadStatuses[threadID]?.recovery == .manual {
                    self.ingestionManualReadThreads.insert(threadID)
                }
                if self.presentationHolds[threadID]?.suspended == true,
                   self.presentation.ingestionReadStatuses[threadID].map({ [.manual, .retryRead, .renewConnection].contains($0.recovery) }) == true {
                    self.finishReplacementHold(threadID, shows: true)
                }
                if self.presentation.ingestionReadStatuses[threadID]?.recovery == .retryRead {
                    // A retried seek has lost its landing; it reads the newest page.
                    self.ingestionRetryPageRequests[threadID] = (cursor, seek == nil ? nativeDirection : "before")
                }
                DiagnosticLogStore.appendAgentCenter(
                    "v2-project result=failed provider=\(providerID.rawValue) older=\(cursor != nil) reason=\(Self.projectionFailureReason(error))"
                )
                if cursor != nil, error as? AgentProjectionError == .sourceChanged {
                    self.pendingProjectionRefreshes.insert(threadID)
                }
            }
        }
    }

    /// The sessions whose native pass lists their host. Any one session's
    /// pass lists the whole host; each other session on it would walk the
    /// host again. A session that has not finished a pass still runs its own,
    /// since that pass also proves its Tier-C providers, and the host's lister
    /// is a session whose last pass worked: one with a dropped carrier would
    /// fail every time while a working tab on the host stayed unasked.
    func nativeInventoryListers() -> Set<UUID> {
        var listers = Set<UUID>()
        let hosts = Dictionary(grouping: sessionRoutes.keys.sorted { $0.uuidString < $1.uuidString }) { sessionRoutes[$0]!.hostID }
        for sessions in hosts.values {
            let unfinished = sessions.filter { nativeInventoryWorked[$0] == nil }
            listers.formUnion(unfinished)
            if let worked = sessions.first(where: { nativeInventoryWorked[$0] == true }) { listers.insert(worked) }
            else if unfinished.isEmpty, let first = sessions.first { listers.insert(first) }
        }
        return listers
    }

    func startInventory(sessionID: UUID, native: Bool = true) {
        guard isEnabled, let session = sessionRoutes[sessionID] else { return }
        guard applicationActive, hasSurfaceDemand, pendingSelectedWatch == nil else {
            dirtyInventoryHosts.insert(session.hostID)
            return
        }
        if native { dirtyInventoryHosts.remove(session.hostID) }
        // A session can move into or out of tmux after registration. Refresh
        // the read-only carrier at demand time; it remains deliberately
        // distinct from a pane-authorized action binding.
        if let refreshedCarrier = readCarrier(for: session.source) {
            sessionReadCarriers[sessionID] = refreshedCarrier
        }
        let carrier = threadRoutes.values.first(where: {
            $0.registrationID == session.source.registrationID
        })?.binding ?? sessionReadCarriers[sessionID]
        guard let carrier else { return }
        // Tier-C providers must be asked to prove themselves. Their fixed
        // projector routes fail closed when the CLI, schema, hook install, or
        // RPC wire does not match; only a clean completed inventory enables
        // the manifest for this authenticated session.
        if native { startNativeInventory(sessionID: sessionID) }
        let providers = AgentProviderRegistry.builtIn.allManifests.filter { ![.custom, .codex, .claude, .pi, .opencode, .kimi].contains($0.id) }
        for provider in providers {
            let taskKey = "\(sessionID.uuidString):\(provider.id.rawValue)"
            guard inventoryTasks[taskKey]?.isCancelled != false else { continue }
            // Terminal output can arrive continuously; a completed or missing
            // provider inventory is not a reason to probe the host per frame.
            guard inventoryRetryAfter[taskKey].map({ $0 <= Date() }) ?? true else { continue }
            inventoryRetryAfter[taskKey] = Date().addingTimeInterval(10)
            let taskID = UUID()
            inventoryTaskIDs[taskKey] = taskID
            inventoryTasks[taskKey] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if AgentCenterV2TaskOwnership.owns(
                        currentTaskID: self.inventoryTaskIDs[taskKey], taskID: taskID
                    ) {
                        self.inventoryTasks.removeValue(forKey: taskKey)
                        self.inventoryTaskIDs.removeValue(forKey: taskKey)
                    }
                }
                let binding = carrier
                let isCurrent: @MainActor @Sendable (AgentTerminalBinding) -> Bool = { [weak self] candidate in
                    guard let self, self.applicationActive, self.hasSurfaceDemand, candidate == binding else { return false }
                    if self.threadRoutes.values.contains(where: {
                        $0.registrationID == session.source.registrationID && $0.binding == binding
                    }) {
                        return self.isLiveRouteCurrent(binding, registrationID: session.source.registrationID)
                    }
                    return self.isSessionReadCarrierCurrent(binding, registrationID: session.source.registrationID)
                }
                guard case .available(let factory) = session.source.projectorExecAvailability(binding, isCurrent) else { return }
                do {
                    let exec = AppleAgentStreamingExecPort(binding: binding, factory: factory)
                    let endpoint = AppleAgentProjectionEndpoint.projector(exec: exec)
                    let channel = AppleAgentRemoteDataChannel(binding: binding, endpoint: endpoint)
                    var inventoryCursor: String?
                    var completedInventory = false
                    var inventoryChanged = false
                    var seenCursors = Set<String>()
                    for _ in 0..<32 {
                        guard let request = AgentProjectionRequest(
                            kind: .inventory,
                            providerID: provider.id,
                            cursor: inventoryCursor,
                            limitBytes: AgentProjectionRequest.maximumBytes,
                            limitRecords: AgentProjectionRequest.maximumRecords
                        ) else { throw AppleAgentPlatformError.malformedStreamFrame }
                        let pages = try await channel.inventory(request)
                        var receivedPage = false
                        for try await page in pages {
                            receivedPage = true
                        guard !Task.isCancelled,
                              self.isEnabled,
                              self.applicationActive,
                              self.hasSurfaceDemand,
                              AgentCenterV2TaskOwnership.owns(
                                  currentTaskID: self.inventoryTaskIDs[taskKey], taskID: taskID
                              ),
                              isCurrent(binding)
                        else { return }
                        for record in page.records {
                            guard let object = record.record.objectValue,
                                  let providerSessionID = object["providerSessionID"]?.stringValue,
                                  let transcriptRef = object["transcriptRef"]?.stringValue,
                                  let threadID = AgentThreadID(
                                      hostID: session.hostID,
                                      providerID: provider.id,
                                      providerSessionID: providerSessionID
                                  ) else { continue }
                            let nanos = object["lastActivityNs"]?.numberValue.map {
                                NSDecimalNumber(decimal: $0).uint64Value
                            } ?? 0
                            let activity = nanos > 0
                                ? Date(timeIntervalSince1970: Double(nanos) / 1_000_000_000)
                                : .distantPast
                            if self.historicalRoutes[threadID]?.matchesInventorySource(
                                transcriptRef: transcriptRef, binding: binding,
                                registrationID: session.source.registrationID
                            ) == true { continue }
                            inventoryChanged = true
                            self.historicalRoutes[threadID] = AppleAgentProjectionRoute(
                                transcriptRef: transcriptRef,
                                providerID: provider.id,
                                binding: binding,
                                source: session.source
                            )
                            guard self.threadRoutes[threadID] == nil else { continue }
                            let summary = AgentThreadSummary(
                                id: threadID,
                                title: "\(provider.displayName) · \(String(providerSessionID.prefix(8)))",
                                providerName: provider.displayName,
                                hostDisplayLabel: session.hostDisplayLabel,
                                status: .unavailable,
                                attention: .none,
                                lastActivitySequence: nanos,
                                lastActivity: activity,
                                preview: nil,
                                availability: .init(
                                    content: true,
                                    status: false,
                                    actions: false,
                                    spawn: false,
                                    fork: false,
                                    search: false,
                                    reason: nil
                                )
                            )
                            await self.register(summary: summary, binding: nil)
                        }
                            if page.hasMore {
                                guard let next = page.cursor,
                                      next != inventoryCursor,
                                      seenCursors.insert(next).inserted else {
                                    throw AppleAgentPlatformError.malformedStreamFrame
                                }
                                inventoryCursor = next
                            } else {
                                completedInventory = true
                            }
                        }
                        guard receivedPage else { throw AppleAgentPlatformError.malformedStreamFrame }
                        if completedInventory { break }
                    }
                    guard completedInventory else { throw AppleAgentPlatformError.boundedPayloadExceeded }
                    if provider.id == .opencode || provider.id == .pi || provider.id == .kimi {
                        await self.markProviderConforming(provider.id, sessionID: sessionID)
                    }
                    await self.synchronizePresentation()
                    if inventoryChanged || self.searchAwaitsRerun,
                       !self.presentation.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       self.isEnabled,
                       self.applicationActive,
                       self.hasSurfaceDemand,
                       AgentCenterV2TaskOwnership.owns(
                           currentTaskID: self.inventoryTaskIDs[taskKey], taskID: taskID
                       ) {
                        self.scheduleSearch(query: self.presentation.searchQuery)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    DiagnosticLogStore.appendAgentCenter(
                        "v2-inventory result=failed provider=\(provider.id.rawValue) failureType=\(String(describing: type(of: error))) reason=\((error as? AgentProjectionError).map { String(describing: $0) } ?? (error as? AppleAgentPlatformError).map { String(describing: $0) } ?? "transport")"
                    )
                    await self.markProviderNonconforming(provider.id, sessionID: sessionID)
                }
            }
        }
    }

    /// Validate the entire bounded page before reserving any identity. Route
    /// publication is the retry-success marker, so it follows Core acceptance
    /// and the post-await ownership check, never an individual decoded row.
    func applyNativeInventoryPage(
        _ objects: [[String: AgentJSONValue]], host: AppleAgentIngestionHost,
        session: AppleAgentSessionRoute, isCurrent: () -> Bool
    ) async throws -> Bool {
        guard objects.count <= 500 else { throw AgentIngestionError.capacityExceeded }
        guard isCurrent() else { return false }
        var staged: [(AgentThreadID, String, AppleAgentProjectionRoute)] = []
        var summaries: [AgentThreadSummary] = []
        var seen = Set<AgentThreadID>()
        func canList(_ thread: AgentThreadID, locator: String) -> Bool {
            guard let live = threadRoutes[thread], let liveLocator = live.lifecycleEvent?.transcriptRef else { return true }
            return liveLocator == locator && live.registrationID == session.source.registrationID &&
                ingestionHosts[.init(sessionID: live.binding.liveSessionID, binding: live.binding)] === host
        }
        for object in objects {
            guard let rawProvider = object["provider"]?.stringValue,
                  let provider = AgentProviderRegistry.builtIn.allManifests.first(where: { $0.id.rawValue == rawProvider }),
                  [.codex, .claude, .pi, .opencode, .kimi].contains(provider.id),
                  provider.id != .pi || host.connection?.supportsPiSessions == true,
                  provider.id != .opencode || host.connection?.supportsOpenCodeSessions == true,
                  provider.id != .kimi || host.connection?.supportsKimiSessions == true,
                  let sessionID = object["sessionID"]?.stringValue,
                  let handle = object["thread"]?.stringValue, AgentIngestionRange.identifier(handle),
                  let path = object["transcriptRef"]?.stringValue,
                  path.hasPrefix("/") || (path.isEmpty && [.codex, .opencode].contains(provider.id) && object["nativeSessionID"]?.stringValue == sessionID)
            else { throw AgentIngestionError.malformedFrame }
            // A session ID no thread can carry (a control character in a
            // file name) is that row's problem: failing the page failed the
            // pass, which retried every 10 s and listed nothing past it.
            guard let thread = AgentThreadID(hostID: session.hostID, providerID: provider.id, providerSessionID: sessionID)
            else { continue }
            // Two rows for one thread (a session ID differing only by
            // surrounding space, or one rollout in two directories): keep the
            // first rather than fail the page for good.
            guard seen.insert(thread).inserted else { continue }
            let locator = path.isEmpty ? "native:" + sessionID : Data(path.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            guard canList(thread, locator: locator) else { continue }
            // Another live context owns this thread (it resumed there) and
            // lists it itself. Skip the row; failing the page would hide
            // every other thread on it until a tab reconnects.
            guard (try? validateNativeThreadClaim(thread, host: host)) != nil else { continue }
            let route = AppleAgentProjectionRoute(transcriptRef: locator, providerID: provider.id,
                binding: host.binding, source: session.source)
            staged.append((thread, handle, route))
            let unchanged = historicalRoutes[thread]?.matchesInventorySource(transcriptRef: locator,
                binding: host.binding, registrationID: host.registrationID) == true
            guard !unchanged, threadRoutes[thread] == nil else { continue }
            let seconds = object["modified"]?.numberValue.map { NSDecimalNumber(decimal: $0).doubleValue } ?? 0
            // Filesystem time is display metadata, never lifecycle authority.
            summaries.append(AgentThreadSummary(id: thread,
                title: "\(provider.displayName) · \(String(sessionID.prefix(8)))", providerName: provider.displayName,
                hostDisplayLabel: session.hostDisplayLabel, status: .unavailable, attention: .none,
                lastActivity: Date(timeIntervalSince1970: seconds), availability: .init(content: true,
                    status: false, actions: false, spawn: false, fork: false, search: false)))
        }
        // Reserve all claims without suspension so another context cannot win
        // the same identity while Core processes this page.
        let changedSources = Set(staged.compactMap { thread, _, route -> AgentThreadID? in
            guard host.handleLocators[thread].map({ $0 != route.transcriptRef }) == true,
                  threadRoutes[thread] == nil || threadRoutes[thread]?.lifecycleEvent?.transcriptRef == route.transcriptRef
            else { return nil }
            return thread
        })
        try host.reserveHandles(staged.map { ($0.0, $0.1) }, changingSources: changedSources,
                                locators: Dictionary(uniqueKeysWithValues: staged.map { ($0.0, $0.2.transcriptRef) }))
        for (thread, _, _) in staged { host.claimedThreads.insert(thread) }
        for offset in stride(from: 0, to: summaries.count, by: 100) {
            try await bridge.registerInventoryPage(Array(summaries[offset..<min(offset + 100, summaries.count)]))
            guard isCurrent() else { return false }
        }
        guard isCurrent() else { return false }
        for (thread, handle, route) in staged where host.claimedThreads.contains(thread) {
            guard canList(thread, locator: route.transcriptRef) else { continue }
            if changedSources.contains(thread), threadRoutes[thread] == nil,
               readRoute(for: thread)?.transcriptRef != route.transcriptRef {
                invalidatePromptScanRoute(thread)
            }
            if threadRoutes[thread] == nil, initialProjectionRoutes[thread]?.transcriptRef != route.transcriptRef {
                initialProjectionRoutes.removeValue(forKey: thread)
            }
            if changedSources.contains(thread), host.threads[thread] != nil {
                if projectionRoutes[thread]?.transcriptRef != route.transcriptRef {
                    projectionRoutes.removeValue(forKey: thread)
                }
            } else if threadRoutes[thread] == nil || host.threads[thread] == nil {
                host.threads[thread] = handle
                host.handleLocators[thread] = route.transcriptRef
            }
            historicalRoutes[thread] = route
        }
        return true
    }

    func cancelInventoryRetries() {
        inventoryRetryTasks.values.forEach { $0.cancel() }
        inventoryRetryTasks.removeAll()
        inventoryRerunRequests.removeAll()
        inventoryAskedConversations.removeAll()
        inventoryIncompleteRetried.removeAll()
    }

    /// A quiet shell emits no output after a failed inventory. Keep exactly
    /// one bounded retry per session while its Agent Center surface is visible,
    /// rather than relying on another terminal packet or an app relaunch.
    private func scheduleInventoryRetry(sessionID: UUID, registrationID: UUID) {
        guard inventoryRetryTasks[sessionID] == nil,
              AgentCenterV2ReadPolicy.allows(isEnabled: isEnabled, applicationActive: applicationActive,
                  hasSurfaceDemand: hasSurfaceDemand),
              sessionRoutes[sessionID]?.source.registrationID == registrationID else { return }
        let retryAfter = inventoryRetryAfter["\(sessionID.uuidString):native"] ?? Date().addingTimeInterval(10)
        inventoryRetryTasks[sessionID] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, retryAfter.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled,
                  self.sessionRoutes[sessionID]?.source.registrationID == registrationID else { return }
            self.inventoryRetryTasks.removeValue(forKey: sessionID)
            self.startInventory(sessionID: sessionID)
        }
    }

    private func startNativeInventory(sessionID: UUID) {
        guard isEnabled, applicationActive, hasSurfaceDemand, let session = sessionRoutes[sessionID] else { return }
        let key = "\(sessionID.uuidString):native"
        guard inventoryTasks[key] == nil else {
            inventoryRerunRequests.insert(sessionID)
            return
        }
        guard inventoryRetryAfter[key].map({ $0 <= Date() }) ?? true else {
            scheduleInventoryRetry(sessionID: sessionID, registrationID: session.source.registrationID)
            return
        }
        inventoryRetryTasks.removeValue(forKey: sessionID)?.cancel()
        inventoryRerunRequests.remove(sessionID)
        inventoryRetryAfter[key] = Date().addingTimeInterval(10)
        let taskID = UUID()
        inventoryTaskIDs[key] = taskID
        inventoryTasks[key] = Task { @MainActor [weak self] in
            guard let self else { return }
            var completed = false
            defer {
                if self.inventoryTaskIDs[key] == taskID {
                    self.inventoryTasks.removeValue(forKey: key); self.inventoryTaskIDs.removeValue(forKey: key)
                    let rerun = self.inventoryRerunRequests.remove(sessionID) != nil
                    if !completed || rerun, !Task.isCancelled {
                        self.scheduleInventoryRetry(sessionID: sessionID, registrationID: session.source.registrationID)
                    }
                }
            }
            do {
                let (host, connection) = try await self.nativeHost(source: session.source, forInventory: true)
                try await self.yieldToForegroundReads(on: connection)
                var cursor: String?
                var seen = Set<String>()
                for _ in 0..<164 {
                    var fields: [String: AgentJSONValue] = ["kind": .string("inventory"), "limit": .number(500)]
                    if let cursor { fields["cursor"] = .string(cursor) }
                    let reply = try await connection.request(fields)
                    guard !Task.isCancelled, self.isEnabled, self.applicationActive, self.hasSurfaceDemand,
                          self.inventoryTaskIDs[key] == taskID, self.isNativeHostCurrent(host, sessionID: sessionID),
                          self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID) else { return }
                    let applied = try await self.applyNativeInventoryPage(reply.inventory, host: host, session: session) {
                        !Task.isCancelled && self.isEnabled && self.applicationActive && self.hasSurfaceDemand &&
                        self.inventoryTaskIDs[key] == taskID && self.isNativeHostCurrent(host, sessionID: sessionID) &&
                        self.isSessionReadCarrierCurrent(host.binding, registrationID: host.registrationID)
                    }
                    guard applied else { return }
                    await self.synchronizePresentation()
                    self.scheduleNativeInterests()
                    guard reply.object["hasMore"]?.boolValue == true else {
                        self.nativeInventoryWorked[sessionID] = true
                        for card in self.ingestionVisibleCards where card.hostID == session.hostID {
                            self.recoverVisibleCard(card)
                        }
                        // The host skipped a source still being written: one
                        // retry lists it once written. Only one: a source the
                        // host cannot read while its agent keeps writing ends
                        // every pass incomplete.
                        let incomplete = reply.object["incomplete"]?.boolValue == true
                        let retried = self.inventoryIncompleteRetried.remove(sessionID) != nil
                        completed = !incomplete || retried
                        if !completed {
                            self.inventoryIncompleteRetried.insert(sessionID)
                            DiagnosticLogStore.appendAgentCenter("v2-native-inventory result=incomplete")
                        }
                        return
                    }
                    guard let next = reply.object["cursor"]?.stringValue, seen.insert(next).inserted else {
                        throw AgentIngestionError.malformedFrame
                    }
                    cursor = next
                }
                throw AgentIngestionError.capacityExceeded
            } catch is CancellationError { return }
            catch {
                if self.inventoryTaskIDs[key] == taskID { self.nativeInventoryWorked[sessionID] = false }
                DiagnosticLogStore.appendAgentCenter("v2-native-inventory result=failed failureType=\(String(describing: type(of: error))) reason=\(Self.projectionFailureReason(error))")
            }
        }
    }

    private func providerManifest(
        for providerID: AgentProviderID,
        sessionID: UUID
    ) -> AgentProviderManifest? {
        guard let base = AgentProviderRegistry.builtIn.manifest(for: providerID) else { return nil }
        guard sessionConformingProviders[sessionID]?.contains(providerID) == true,
              let conformance = Self.compiledConformance(for: providerID)
        else { return base }
        return AgentProviderCapabilityGate().manifest(base, enabling: conformance)
    }

    private func markProviderConforming(
        _ providerID: AgentProviderID,
        sessionID: UUID
    ) async {
        guard sessionRoutes[sessionID] != nil,
              Self.compiledConformance(for: providerID) != nil
        else { return }
        let inserted = sessionConformingProviders[sessionID, default: []].insert(providerID).inserted
        guard inserted else { return }
        await configureRegistryForLiveGates()
        DiagnosticLogStore.appendAgentCenter(
            "v2-provider-gate result=passed provider=\(providerID.rawValue) sid=\(String(sessionID.uuidString.prefix(8)))"
        )
        scheduleSessionRefresh(sessionID: sessionID)
    }

    private func markProviderNonconforming(
        _ providerID: AgentProviderID,
        sessionID: UUID
    ) async {
        guard Self.compiledConformance(for: providerID) != nil else { return }

        var removedGate = false
        if var conforming = sessionConformingProviders[sessionID] {
            removedGate = conforming.remove(providerID) != nil
            if conforming.isEmpty {
                sessionConformingProviders.removeValue(forKey: sessionID)
            } else {
                sessionConformingProviders[sessionID] = conforming
            }
        }

        let affected = Set(
            historicalRoutes.compactMap { threadID, route in
                route.providerID == providerID && route.binding.liveSessionID == sessionID
                    ? threadID
                    : nil
            } + projectionRoutes.compactMap { threadID, route in
                route.providerID == providerID && route.binding.liveSessionID == sessionID
                    ? threadID
                    : nil
            }
        )
        for threadID in affected {
            finishReplacementHold(threadID, shows: true)
            cancelInitialPrefetch(threadID)
            cancelPromptScan(threadID)
            clearNativeReadFailure(threadID)
            historicalRoutes.removeValue(forKey: threadID)
            projectionRoutes.removeValue(forKey: threadID)
            projectionTasks.removeValue(forKey: threadID)?.cancel()
            if presentation.loadingTranscriptThreads.contains(threadID) { presentation.loadingTranscriptThreads.remove(threadID) }
            projectionTaskIDs.removeValue(forKey: threadID)
            projectionStages.removeValue(forKey: threadID)
            pendingProjectionRefreshes.remove(threadID)
            pendingHistoryRequests.remove(threadID)
            pendingFillRequests.remove(threadID)
            pendingLatestRequests.remove(threadID)
            pendingSeekRequests.removeValue(forKey: threadID)
            presentation.abandonSearchLanding(threadID)
            await bridge.retireProjection(for: threadID)
        }

        if removedGate {
            await configureRegistryForLiveGates()
            DiagnosticLogStore.appendAgentCenter(
                "v2-provider-gate result=revoked provider=\(providerID.rawValue) sid=\(String(sessionID.uuidString.prefix(8)))"
            )
        }
        scheduleSessionRefresh(sessionID: sessionID)
        await synchronizePresentation()
    }

    private func scheduleProviderRegistryRefresh() {
        Task { @MainActor [weak self] in
            await self?.configureRegistryForLiveGates()
        }
    }

    func configureRegistryForLiveGates() async {
        let enabled = Set(sessionConformingProviders.values.flatMap { $0 })
        let gate = AgentProviderCapabilityGate()
        let registry = AgentProviderRegistry(manifests: AgentProviderRegistry.builtIn.allManifests.map { base in
            guard enabled.contains(base.id), let conformance = Self.compiledConformance(for: base.id) else {
                return base
            }
            return gate.manifest(base, enabling: conformance)
        })
        await bridge.configure(registry: registry)
    }

    private static func compiledConformance(
        for providerID: AgentProviderID
    ) -> AgentAdapterConformance? {
        let adapterID: String
        switch providerID {
        case .opencode: adapterID = AgentOpenCodeSQLiteAdapter.adapterID
        case .pi: adapterID = AgentPiSessionAdapter.adapterID
        case .kimi: adapterID = AgentKimiWireAdapter.adapterID
        default: return nil
        }
        guard let digest = AgentProviderCapabilityGate.expectedFixtureDigests[providerID] else { return nil }
        return AgentAdapterConformance(
            providerID: providerID,
            adapterID: adapterID,
            sourceFixtureDigest: digest,
            liveGatePassed: true
        )
    }

    func projectHistoricalIfNeeded(_ threadID: AgentThreadID) {
        guard threadRoutes[threadID] == nil,
              let route = historicalRoutes[threadID] else { return }
        project(
            transcriptRef: route.transcriptRef,
            providerID: route.providerID,
            threadID: threadID,
            binding: route.binding,
            source: route.source,
            cursor: nil
        )
    }

    /// A bounded source frontier is independent of transcript/window indexing.
    /// Optional history is canceled, but its network reply is never a Send gate.
    func prepareOutgoingReceipt(_ lease: AgentActionLease) async throws {
        let threadID = lease.threadID, binding = lease.binding
        finishReplacementHold(threadID, shows: true)
        cancelInitialPrefetch(threadID)
        guard outgoingReceiptLeases[threadID] == nil else { throw AgentActionError.actionInFlight }
        outgoingReceiptLeases[threadID] = lease.token
        defer {
            if outgoingReceiptLeases[threadID] == lease.token {
                outgoingReceiptLeases.removeValue(forKey: threadID)
                scheduleNativeInterests()
                if Task.isCancelled, let seek = pendingSeekRequests.removeValue(forKey: threadID) {
                    presentation.abandonSearchLanding(threadID, recordID: seek.recordID)
                }
                if !Task.isCancelled {
                    // No read ran for a match queued behind the receipt.
                    if let seek = pendingSeekRequests.removeValue(forKey: threadID) { requestSeek(seek) }
                    let idle = projectionTasks[threadID] == nil && pendingSeekRequests[threadID] == nil
                    if idle, pendingLatestRequests.remove(threadID) != nil {
                        pendingHistoryRequests.remove(threadID)
                        pendingProjectionRefreshes.remove(threadID)
                        requestNewerPage(threadID, latest: true)
                    } else if idle, pendingHistoryRequests.remove(threadID) != nil {
                        requestOlderPage(threadID)
                    } else if idle, pendingProjectionRefreshes.remove(threadID) != nil {
                        refreshVisibleTranscript(threadID)
                    } else if idle, pendingFillRequests.remove(threadID) != nil {
                        requestOlderPage(threadID, fill: true)
                    }
                }
            }
        }
        let route = readRoute(for: threadID).flatMap { $0.binding == binding ? $0 : nil }
        var frontier = AgentOutgoingFrontier.unavailable(for: lease)
        if let route, [.codex, .claude, .pi, .opencode, .kimi].contains(route.providerID) {
            @MainActor func ownsAction(on host: AppleAgentIngestionHost, peer: AppleAgentIngestionConnection) -> Bool {
                outgoingReceiptLeases[threadID] == lease.token && host.connection === peer && !peer.isClosed &&
                    isNativeHostCurrent(host, sessionID: route.source.sessionID) &&
                    isSessionReadCarrierCurrent(host.binding, registrationID: route.source.registrationID) &&
                    isCurrent(binding, threadID: threadID, registrationID: route.source.registrationID) &&
                    matchesReadSource(threadID, locator: route.transcriptRef, binding: binding, registrationID: route.source.registrationID)
            }
            do {
                let (observed, host, peer) = try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(2)) { [self] in
                    let (host, connection) = try await nativeHost(source: route.source, context: binding)
                    try Task.checkCancellation()
                    guard ownsAction(on: host, peer: connection) else { throw AgentActionError.staleBinding }
                    let handle: String
                    if let cached = host.threads[threadID], host.handleLocators[threadID] == route.transcriptRef {
                        handle = cached
                    } else {
                        handle = try await connection.resolve(threadID, locator: route.transcriptRef)
                        guard ownsAction(on: host, peer: connection) else { throw AgentActionError.staleBinding }
                        try claimNativeThread(threadID, host: host)
                        try host.reserveHandles([(threadID, handle)], changingSources: [threadID])
                    }
                    let reply = try await connection.request(["kind": .string("receipt.frontier"), "thread": .string(handle),
                        "actionID": .string(lease.token.uuidString)])
                    try Task.checkCancellation()
                    guard let raw = reply.object["frontier"] else { throw AgentActionError.staleBinding }
                    let observed = try JSONDecoder().decode(AgentOutgoingFrontier.self, from: JSONEncoder().encode(raw))
                    guard observed.serviceEpoch == nil || observed.serviceEpoch == connection.epoch else { throw AgentActionError.staleBinding }
                    return (observed, host, connection)
                }
                guard ownsAction(on: host, peer: peer) else { throw AgentActionError.staleBinding }
                frontier = observed
            } catch {
                // Relay cancellation is distinct from caller cancellation. A
                // canceled optional control can retire that child while the
                // exact live terminal is still authorized for this Send.
                try Task.checkCancellation()
                // A missing/older reader only limits receipt observation. The
                // exact live process/composer is still proven before dispatch.
                DiagnosticLogStore.appendAgentCenter("v2-receipt-frontier result=unavailable provider=\(threadID.providerID.rawValue)")
            }
        }
        try Task.checkCancellation()
        // A send needs its route, not a reader. Reads wait for an Agent Center surface on
        // screen; a document review is sent from the review, with none showing, and that read
        // policy refused every such send as "the terminal changed" before its first byte
        // (peer r9/r10 R-09: Android delivered to the same pane). The terminal adapter still
        // proves the exact pane, process and composer before writing.
        // The live route is the write's own; a transcript route must also still be this one.
        let live = threadRoutes[threadID]
        let refusal: String? = if !isEnabled { "enabled=false" }
            else if let live, live.binding != binding { AppleAgentCenterRuntimeBridge.bindingDrift(held: binding, current: live.binding) }
            else if let live, !isLiveRouteCurrent(binding, registrationID: live.registrationID) { "registration=stale" }
            else if live == nil { "live=none" }
            else if let route, !isRouteEndpointCurrent(binding, threadID: threadID, registrationID: route.source.registrationID) { "route=stale" }
            else { nil }
        if let refusal {
            DiagnosticLogStore.appendAgentCenter("send-receipt-refused provider=\(threadID.providerID.rawValue) step=endpoint \(refusal)")
            throw AgentActionError.staleBinding
        }
        try await runtime.armOutgoing(lease, frontier: frontier)
    }

    func refreshVisibleTranscript(_ threadID: AgentThreadID, after predecessor: Task<Void, Never>? = nil) {
        guard presentation.selectedThreadID == threadID,
              let route = readRoute(for: threadID),
              isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID)
        else { return }
        project(
            transcriptRef: route.transcriptRef, providerID: route.providerID,
            threadID: threadID, binding: route.binding, source: route.source, cursor: nil, after: predecessor
        )
    }

    func requestOlderPage(_ threadID: AgentThreadID, fill: Bool = false) {
        if presentationHolds[threadID]?.replacement != nil {
            if fill { pendingFillRequests.insert(threadID) } else { pendingHistoryRequests.insert(threadID) }
            return
        }
        if fill {
            // Filling a short transcript is optional: it stops where a page
            // would trim the live head, never clears a failed read or its
            // Retry, and waits for other reads rather than cancelling one
            // (the initial prefetch reads that same history). Queued fills
            // replay here, so a thread left since then is not read.
            guard presentation.threadSnapshots[threadID]?.ingestionWindow?.olderPageFits == true,
                  presentation.selectedThreadID == threadID || ingestionOpenDetails.contains(threadID),
                  presentation.ingestionReadStatuses[threadID]?.isProgress != false,
                  !ingestionManualReadThreads.contains(threadID), ingestionReadRetryTasks[threadID] == nil,
                  !presentation.ingestionCapacityThreads.contains(threadID) else { return }
            if projectionTasks[threadID] != nil || outgoingReceiptLeases[threadID] != nil ||
                initialPrefetchTasks[threadID]?.isCancelled == false {
                pendingFillRequests.insert(threadID); return
            }
        } else {
            cancelInitialPrefetch(threadID)
            clearNativeReadFailure(threadID)
        }
        // The view retries after the current projection publishes its cursor.
        // Never cancel a refresh or issue duplicate reads during a drag.
        if projectionTasks[threadID] != nil || outgoingReceiptLeases[threadID] != nil {
            pendingHistoryRequests.insert(threadID)
            return
        }
        // Pagination belongs to the shared transcript snapshot. A connection
        // route can be retired/recreated independently and is not a second
        // authority for what history is already loaded.
        guard let snapshot = presentation.threadSnapshots[threadID], snapshot.hasMore, let cursor = snapshot.cursor else { return }
        guard let route = readRoute(for: threadID),
              isProjectionEndpointCurrent(
                  route.binding,
                  threadID: threadID,
                  registrationID: route.source.registrationID
              )
        else {
            return
        }
        project(
            transcriptRef: route.transcriptRef,
            providerID: route.providerID,
            threadID: threadID,
            binding: route.binding,
            source: route.source,
            cursor: cursor
        )
    }

    func requestNewerPage(_ threadID: AgentThreadID, latest: Bool = false, bridge: Bool = false) {
        if latest { finishReplacementHold(threadID, shows: true) }
        else if presentationHolds[threadID]?.replacement != nil { return }
        if bridge {
            // Retaining bridged rows is optional, like a fill.
            guard presentation.threadSnapshots[threadID]?.ingestionWindow?.bridgesToHead == true,
                  presentation.ingestionReadStatuses[threadID]?.isProgress != false,
                  !ingestionManualReadThreads.contains(threadID), ingestionReadRetryTasks[threadID] == nil else { return }
        } else {
            cancelInitialPrefetch(threadID)
            clearNativeReadFailure(threadID)
        }
        guard AgentCenterV2ReadPolicy.allows(isEnabled: isEnabled, applicationActive: applicationActive,
            hasSurfaceDemand: hasSurfaceDemand) else { return }
        if projectionTasks[threadID] != nil || outgoingReceiptLeases[threadID] != nil {
            if latest {
                pendingLatestRequests.insert(threadID)
                pendingHistoryRequests.remove(threadID)
                pendingProjectionRefreshes.remove(threadID)
            }
            return
        }
        let window = presentation.threadSnapshots[threadID]?.ingestionWindow
        // A bridged window reads as live, but its newest rows are not
        // retained until a newer page arrives (bridgesToHead).
        guard latest || (window?.hasNewer == true && window?.atLiveHead == false) || window?.bridgesToHead == true,
              let route = readRoute(for: threadID),
              isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID) else { return }
        project(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: threadID, binding: route.binding,
            source: route.source, cursor: latest ? nil : window?.after, nativeDirection: latest ? "bootstrap" : "after")
    }

    /// A tapped result is marked in the same turn its open is decided, and
    /// only while its thread is still the one selected.
    func openSearchResult(_ result: AgentSearchResult, onPromptLand: (() -> Void)? = nil) {
        guard presentation.beginSearchLanding(result, onPromptLand: onPromptLand) else { return }
        // The match supersedes navigation queued before it, and the place.
        readerPlacesGivenUp.remove(result.threadID)
        readerPlaces.removeValue(forKey: result.threadID)
        pendingLatestRequests.remove(result.threadID)
        pendingHistoryRequests.remove(result.threadID)
        pendingFillRequests.remove(result.threadID)
        requestSeek(result)
    }

    /// Opens a search match where it lies, for as long as the reader waits on
    /// it. A read in flight may still move the window, so the match waits for
    /// its end (the open read's, or a receipt's) and is checked again. A match
    /// loaded by then needs no read; otherwise the host reads the page around
    /// it from the live cursor (`window.seek.v1`), opening the thread first
    /// if it has no window yet. A provider that cannot seek opens an empty
    /// thread at its newest page, which may hold the match. A refused or
    /// unreadable match leaves the thread at its newest page. `replayed`
    /// marks the check after this match's own newest-page read.
    func requestSeek(_ result: AgentSearchResult, replayed: Bool = false) {
        let threadID = result.threadID
        pendingSeekRequests.removeValue(forKey: threadID)
        guard let landing = presentation.searchLanding, landing.threadID == threadID,
              landing.recordID == result.recordID else { return }
        guard projectionTasks[threadID] == nil, outgoingReceiptLeases[threadID] == nil else {
            pendingSeekRequests[threadID] = result
            // The read in flight may replace the rows on screen; the detail
            // lands only once it ends (its end clears this).
            if projectionTasks[threadID] != nil, !presentation.loadingTranscriptThreads.contains(threadID) {
                presentation.loadingTranscriptThreads.insert(threadID)
            }
            return
        }
        let messages = presentation.threadSnapshots[threadID]?.messages ?? []
        let route = readRoute(for: threadID)
        // Rows no host holds open are an earlier window's, which the next
        // read replaces: a match among them is read again.
        let stale = !messages.isEmpty && Self.readsNatively(threadID.providerID) && !(route.map { route in
            uniqueIngestionHosts(sessionID: route.source.sessionID).contains { $0.bootstrapped.contains(threadID) }
        } ?? false)
        guard stale || !messages.contains(where: { $0.recordID == result.recordID }) else { return }
        let pages = threadID.providerID == .opencode && isPagingToPrompt(result)
        let seeks = result.sequence != nil && Self.seeksNatively(threadID.providerID)
        guard seeks || pages || ((messages.isEmpty || stale) && !replayed),
              AgentCenterV2ReadPolicy.allows(isEnabled: isEnabled, applicationActive: applicationActive,
                  hasSurfaceDemand: hasSurfaceDemand),
              let route,
              isProjectionEndpointCurrent(route.binding, threadID: threadID, registrationID: route.source.registrationID) else {
            presentation.abandonSearchLanding(threadID, recordID: result.recordID)
            return
        }
        cancelInitialPrefetch(threadID)
        clearNativeReadFailure(threadID)
        // The match's read replaces the window any queued navigation was for.
        pendingLatestRequests.remove(threadID)
        pendingHistoryRequests.remove(threadID)
        pendingFillRequests.remove(threadID)
        project(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: threadID, binding: route.binding,
            source: route.source, cursor: nil, nativeDirection: seeks ? "seek" : "before", seek: seeks ? result : nil,
            pagedPrompt: pages ? result : nil)
        if pages, projectionTasks[threadID] == nil {
            presentation.dropSearchLanding(threadID)
        } else if !seeks, !pages {
            // The newest page's end checks it once more.
            if projectionTasks[threadID] != nil { pendingSeekRequests[threadID] = result }
            else { presentation.abandonSearchLanding(threadID, recordID: result.recordID) }
        }
    }

    private func isPagingToPrompt(_ result: AgentSearchResult) -> Bool {
        !Task.isCancelled && isEnabled && applicationActive && hasSurfaceDemand
            && ingestionOpenDetails.contains(result.threadID) && presentation.isPromptLanding(result)
    }

    /// OpenCode's search and window use different relative positions. Walk
    /// the normal history windows and match the stable SQLite record ID.
    private func pageToOpenCodePrompt(_ result: AgentSearchResult, route: AppleAgentProjectionRoute) async throws {
        let threadID = result.threadID
        func read(_ direction: String, cursor: String?) async throws {
            _ = try await projectNative(transcriptRef: route.transcriptRef, providerID: route.providerID, threadID: threadID,
                binding: route.binding, source: route.source, cursor: cursor, direction: direction, pagedPrompt: result)
        }
        guard isPagingToPrompt(result) else { return }
        // A detached window can be older than this target. Starting at the
        // head is the only direction that works without comparable order.
        let window = await runtime.ingestionWindowSnapshot(for: threadID)
        let bootstrapped = uniqueIngestionHosts(sessionID: route.source.sessionID).contains { $0.bootstrapped.contains(threadID) }
        if !bootstrapped || window?.atLiveHead != true {
            guard isPagingToPrompt(result) else { return }
            try await read("bootstrap", cursor: nil)
        }
        await runtime.setIngestionViewportAnchor(nil, for: threadID)
        var visited = Set<String>()
        while isPagingToPrompt(result), let snapshot = await runtime.snapshot(for: threadID) {
            guard isPagingToPrompt(result) else { return }
            if snapshot.messages.contains(where: { $0.recordID == result.recordID }) {
                await runtime.setIngestionViewportAnchor(result.recordID, for: threadID)
                return
            }
            let window = snapshot.ingestionWindow
            guard window?.hasOlder == true, let cursor = window?.before, visited.insert(cursor).inserted else { return }
            try await read("before", cursor: cursor)
        }
    }

    /// Where a read that opens the selected thread on a connection with no
    /// window for it (the app was away, the connection dropped) opens a
    /// reader who was in history: the page around the row their view starts
    /// at, landed there unmarked. A place kept from an interrupted read
    /// comes first (`readerPlaces`); Core knows it only until the newest page
    /// replaces its window. A reader following the newest page, or one the
    /// newest page or a match is already opening for, has none.
    private func readerPlace(_ threadID: AgentThreadID) async -> AgentSearchResult? {
        func open() -> Bool {
            !Task.isCancelled && applicationActive && presentation.selectedThreadID == threadID
                && presentation.searchLanding?.threadID != threadID && !pendingLatestRequests.contains(threadID)
                && !readerPlacesGivenUp.contains(threadID)
        }
        guard open() else { return nil }
        var place = readerPlaces[threadID]
        if place == nil, presentation.threadSnapshots[threadID]?.ingestionWindow != nil {
            place = await runtime.ingestionReaderPlace(for: threadID)
        }
        guard let place, open(), presentation.beginSearchLanding(place, marked: false) else { return nil }
        readerPlaces[threadID] = place
        if !presentation.loadingTranscriptThreads.contains(threadID) { presentation.loadingTranscriptThreads.insert(threadID) }
        return place
    }

    /// Opens a notification's conversation at its newest reply, unless a
    /// window on a live connection still shows the reader's place there: a
    /// notification never waits on a read of that place (`readerPlace`). A
    /// place read already under way shows the newest page it read first.
    func openNotificationThread(_ threadID: AgentThreadID) async {
        let retained = uniqueIngestionHosts().contains { $0.connection?.isClosed == false && $0.bootstrapped.contains(threadID) }
        let seekingPlace = presentation.searchLanding.map { $0.threadID == threadID && !$0.marked } == true
        let shown = isDisplayingThread(threadID) && presentation.selectedThreadID == threadID
        guard !retained || !shown || seekingPlace else { return }
        if !retained || presentation.threadSnapshots[threadID]?.ingestionWindow?.atLiveHead == false {
            readerPlacesGivenUp.insert(threadID)
        }
        if !shown { finishReplacementHold(threadID, shows: true) }
        readerPlaces.removeValue(forKey: threadID)
        presentation.requestLatestOpening(threadID)
        if let landing = presentation.searchLanding, landing.threadID == threadID, !landing.marked {
            presentation.dropSearchLanding(threadID)
            if let hold = presentationHolds[threadID] {
                releasePresentationHold(threadID, hold.token, shows: true)
                // The newest page shows; the seek's reply, dropped, is not waited on.
                if retained { presentation.loadingTranscriptThreads.remove(threadID) }
            }
        }
        await runtime.setIngestionViewportAnchor(nil, for: threadID)
    }

    /// OpenCode orders count from wherever a read began, so no seek lands
    /// there; the host refuses it too.
    private static func seeksNatively(_ providerID: AgentProviderID) -> Bool {
        [.codex, .claude, .pi, .kimi].contains(providerID)
    }

    private static func readsNatively(_ providerID: AgentProviderID) -> Bool {
        [.codex, .claude, .pi, .opencode, .kimi].contains(providerID)
    }

    /// How a seek ended: its page applied for the reader still waiting on
    /// it, refused or left (`ended`), or cut off with its connection.
    enum NativeSeekOutcome { case landed, ended, interrupted }

    /// Reads the page around a match, from the live cursor, into a viewport
    /// apart from the head. A refusal (the record moved, a source that cannot
    /// seek, a cursor the head moved past) opens the thread at its newest
    /// page.
    private func seekNative(_ target: AgentSearchResult, handle: String, host: AppleAgentIngestionHost,
                            connection: AppleAgentIngestionConnection, binding: AgentTerminalBinding,
                            source: AgentSessionSource, owningHold: UUID?, readOwner: UUID?) async throws -> NativeSeekOutcome {
        let threadID = target.threadID
        let scanRoute = readRoute(for: threadID)
        // A reader who left the match (another thread, the newest page)
        // keeps the window they chose.
        var landingID = target.recordID
        // Not a [weak self] closure: Swift 6.4 reads self as nil in one that
        // also captures a mutated local (swiftlang/swift#94251, open and
        // still reproducing on Swift 6.4.2 as of 2026-11-24).
        func awaited() -> Bool {
            presentation.searchLanding.map { $0.threadID == threadID && $0.recordID == landingID } == true
        }
        guard awaited(), let order = target.sequence,
              let window = await runtime.ingestionWindowSnapshot(for: threadID), let live = window.liveCursor else { return .ended }
        var fields: [String: AgentJSONValue] = ["kind": .string("window.read"), "operation": .string("seek"),
            "thread": .string(handle), "windowVersion": .number(Decimal(window.version)), "cursor": .string(live),
            // The record ID names the generation the order counts in.
            "order": .number(Decimal(order)), "recordID": .string(target.recordID)]
        if let offset = target.sourceOffset { fields["sourceOffset"] = .number(Decimal(offset)) }
        if let token = target.seekToken { fields["seekToken"] = .string(token) }
        var limit = 100
        do {
            while true {
                fields["limit"] = .number(Decimal(limit))
                let reply = try await connection.request(fields)
                if let readOwner, projectionTaskIDs[threadID] == readOwner {
                    let bytesRead = reply.object["bytesRead"]?.numberValue.map { NSDecimalNumber(decimal: $0).uint64Value }
                    openTimings[threadID]?.note(reply.timing, records: reply.page?.records.count ?? 0, bytesRead: bytesRead)
                }
                func current() -> Bool {
                    host.connection === connection && host.threads[threadID] == handle && !connection.isClosed &&
                        isNativeHostCurrent(host, sessionID: source.sessionID) &&
                        isSessionReadCarrierCurrent(host.binding, registrationID: source.registrationID) &&
                        isRouteEndpointCurrent(binding, threadID: threadID, registrationID: source.registrationID)
                }
                guard let page = reply.page else { throw AgentIngestionError.malformedFrame }
                guard !Task.isCancelled, hasSurfaceDemand, current() else {
                    if let transaction = page.ingestion?.requestID { try? await connection.cancelWindow(transaction, thread: handle) }
                    throw AgentActionError.staleBinding
                }
                guard awaited() else {
                    if let transaction = page.ingestion?.requestID { try? await connection.cancelWindow(transaction, thread: handle) }
                    DiagnosticLogStore.appendAgentCenter("v2-seek result=dropped provider=\(threadID.providerID.rawValue)")
                    return .ended
                }
                let (applied, committed) = await applyWindowPage(page, to: threadID, owningHold: owningHold, whenCurrent: {
                    !Task.isCancelled && self.hasSurfaceDemand && current() && awaited()
                })
                if !applied.accepted {
                    if let transaction = page.ingestion?.requestID { try? await connection.cancelWindow(transaction, thread: handle) }
                    guard applied == .capacityExceeded, limit > 4 else { throw AgentIngestionError.remote("seekRejected") }
                    limit /= 2; continue
                }
                guard let committed else { throw AgentIngestionError.staleEpoch }
                try await connection.acknowledgeWindow(page, thread: handle, snapshot: committed)
                if let readOwner { waitingProjectionReads.removeValue(forKey: readOwner) }
                try Task.checkCancellation()
                guard current(), hasSurfaceDemand else { throw AgentActionError.staleBinding }
                if let scanRoute {
                    promptScanPageSucceeded(threadID, sourceIdentity: page.sourceIdentity, snapshot: committed,
                        from: scanRoute, host: host, connection: connection, handle: handle)
                }
                // An index the host rebuilt since the search (its cache
                // evicted it) numbers the same record under a new ID.
                let record = page.records.first(where: { $0.sequence == order })
                if let landed = record?.recordID, landed != landingID,
                   presentation.retargetSearchLanding(threadID, from: landingID, to: landed) { landingID = landed }
                // Core clears the anchor with the old viewport; a head that
                // rolls before the reader lands keeps the match. A reader who
                // left it while the page applied goes back to the newest page;
                // one who tapped another match here lands there instead.
                if awaited() {
                    if let record, record.recordID == landingID, !readerPlacesGivenUp.contains(threadID) {
                        readerPlaces[threadID] = .init(threadID: threadID, recordID: landingID, excerpt: "",
                            sequence: record.sequence, sourceOffset: record.sourceOffset, seekToken: record.seekToken)
                    }
                    await runtime.setIngestionViewportAnchor(landingID, for: threadID)
                    return .landed
                }
                if presentation.searchLanding?.threadID != threadID { pendingLatestRequests.insert(threadID) }
                return .ended
            }
        } catch {
            DiagnosticLogStore.appendAgentCenter(
                "v2-seek result=refused provider=\(threadID.providerID.rawValue) reason=\(Self.projectionFailureReason(error))")
            if error is CancellationError || error as? AgentActionError == .staleBinding { throw error }
            // The connection went, not the record: the next connection tries again.
            if connection.isClosed || !isNativeHostCurrent(host, sessionID: source.sessionID) { return .interrupted }
            // Even from another match's page; the read's end reads it. Core's
            // window, since a held detail still shows the rows before.
            if awaited(), await runtime.ingestionWindowSnapshot(for: threadID)?.atLiveHead == false {
                pendingLatestRequests.insert(threadID)
            }
            return .ended
        }
    }

    func cancelLivePromptWatch(_ threadID: AgentThreadID) {
        livePromptWatchTasks.removeValue(forKey: threadID)?.task.cancel()
        livePromptLifecycleSequences.removeValue(forKey: threadID)
        livePromptFrameTimes.removeValue(forKey: threadID)
    }

    /// The conversation on screen is watched even when no hook announced a
    /// question: older integrations send no hint, and a dialog raised before
    /// the app connected announces nothing. A selection alone is not on
    /// screen: the narrow list keeps one behind it.
    func isDisplayingThread(_ threadID: AgentThreadID) -> Bool {
        applicationActive && hasSurfaceDemand && ingestionOpenDetails.contains(threadID)
    }

    func wakeLivePromptWatch(_ threadID: AgentThreadID) {
        if let watch = livePromptWatchTasks[threadID], sleepingLivePromptWatches.remove(watch.id) != nil {
            livePromptWatchTasks.removeValue(forKey: threadID)?.task.cancel()
        }
        startLivePromptWatch(threadID)
    }

    func startLivePromptWatch(_ threadID: AgentThreadID) {
        guard livePromptWatchTasks[threadID] == nil else { return }
        guard applicationActive, let route = threadRoutes[threadID],
              isCurrent(route.binding, threadID: threadID, registrationID: route.registrationID) else {
            let reason = !applicationActive ? "inactive" : threadRoutes[threadID] == nil ? "no-route" : "not-current"
            noteLivePromptWatch(threadID, "refused-\(reason)")
            return
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var exit = "cancelled"
            defer {
                self.noteLivePromptWatch(threadID, "ended-\(exit)")
                if self.livePromptWatchTasks[threadID]?.id == id { self.livePromptWatchTasks.removeValue(forKey: threadID) }
            }
            while !Task.isCancelled,
                  self.applicationActive,
                  self.isCurrent(route.binding, threadID: threadID, registrationID: route.registrationID) {
                let sequence = self.livePromptLifecycleSequences[threadID]
                let frameTime = self.livePromptFrameTimes[threadID]
                let elapsed = frameTime.map { $0.duration(to: .now) } ?? .seconds(3)
                let snapshot = await self.runtime.snapshot(for: threadID)
                guard self.livePromptLifecycleSequences[threadID] == sequence else { continue }
                let displayed = self.isDisplayingThread(threadID)
                guard snapshot?.summary.livePromptWatch == true || elapsed < .milliseconds(1_500) || displayed else {
                    exit = "unwatched"
                    break
                }
                // A thread this route has forwarded no frame for yet (a
                // rebind whose frames Core already held) is fenced by its
                // delivery generation instead, read before the capture.
                let generation = sequence == nil ? snapshot?.deliveryGeneration : nil
                var outcome = "unfenced"
                if sequence != nil || generation != nil,
                   let source = self.sessionRoutes[route.binding.liveSessionID]?.source,
                   source.registrationID == route.registrationID {
                    let inspect = AppleAgentPromptCapture.inspection(threadID.providerID, source)
                    var inspected = await inspect(route.location, route.binding.agentPID)
                    if inspected?.visibleText == nil {
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled,
                              self.isCurrent(route.binding, threadID: threadID, registrationID: route.registrationID) else {
                            exit = "superseded"
                            break
                        }
                        inspected = await inspect(route.location, route.binding.agentPID)
                    }
                    outcome = inspected == nil ? "inspect-failed"
                        : inspected.map { self.target($0, stillMatches: route.profile, binding: route.binding) } == false ? "target-moved"
                        : inspected?.visibleText == nil ? "no-screen" : "unparsed"
                    if !Task.isCancelled, let fresh = inspected,
                       self.isCurrent(route.binding, threadID: threadID, registrationID: route.registrationID),
                       self.target(fresh, stillMatches: route.profile, binding: route.binding),
                       let request = AppleAgentPromptCapture.request(threadID.providerID, fresh) {
                        // The conversation can leave the screen while the capture runs.
                        let changed = await self.runtime.observeLivePrompt(request, threadID: threadID,
                            binding: route.binding, observedGeneration: generation, observedLifecycleSequence: sequence,
                            onDisplay: self.isDisplayingThread(threadID))
                        if changed {
                            await self.bridge.refresh(threadID, refreshList: false)
                            await self.synchronizePresentation()
                            self.publishSwipePadEvidence(for: route.binding.liveSessionID)
                            if self.presentation.threadSnapshots[threadID]?.summary.attention == TesseraCore.AgentAttention.none {
                                await self.invalidateAttentionIfPresent(for: threadID)
                            } else {
                                await self.scheduleAttentionIfNeeded(for: threadID)
                            }
                        }
                        let attention = self.presentation.threadSnapshots[threadID]?.summary.attention
                        outcome = "observed attention=\(attention.map { "\($0)" } ?? "none") watch=\(snapshot?.summary.livePromptWatch == true) displayed=\(displayed)"
                    }
                }
                self.noteLivePromptWatch(threadID, outcome)
                guard self.livePromptLifecycleSequences[threadID] == sequence,
                      displayed == self.isDisplayingThread(threadID) else { continue }
                let interval: Duration = elapsed < .seconds(2) ? .milliseconds(250) : .seconds(self.hasSurfaceDemand ? 1 : 5)
                self.sleepingLivePromptWatches.insert(id)
                try? await self.livePromptSleep(interval)
                self.sleepingLivePromptWatches.remove(id)
            }
            if exit == "cancelled", !Task.isCancelled { exit = self.applicationActive ? "not-current" : "inactive" }
        }
        livePromptWatchTasks[threadID] = (id, task)
    }

    /// A retained frame restarts the watch on every discovery pass, so a
    /// steady pass/exit cycle logs once: a pass outcome when it changes, an
    /// exit or refusal once after each logged pass.
    private func noteLivePromptWatch(_ threadID: AgentThreadID, _ outcome: String) {
        // A cancelled watch ends after the cleanup that disabled Agent Center
        // or unregistered its host's last session; keep that cleanup final.
        guard isEnabled, sessionRoutes.values.contains(where: { $0.hostID == threadID.hostID }) else { return }
        var last = livePromptWatchOutcomes[threadID] ?? (pass: nil, exit: nil)
        if outcome.hasPrefix("ended-") || outcome.hasPrefix("refused-") {
            guard last.exit != outcome else { return }
            last.exit = outcome
        } else {
            guard last.pass != outcome else { return }
            last = (pass: outcome, exit: nil)
        }
        livePromptWatchOutcomes[threadID] = last
        DiagnosticLogStore.appendAgentCenter(
            "live-prompt-watch provider=\(threadID.providerID.rawValue) thread=\(threadID.providerSessionID.prefix(8)) result=\(outcome)"
        )
    }

    /// The route's last accepted frame ended its conversation. Navigation
    /// and observation stay possible; no write may follow until a newer
    /// frame reopens it.
    private func conversationEnded(_ threadID: AgentThreadID) -> Bool {
        guard let event = threadRoutes[threadID]?.lifecycleEvent?.event else { return false }
        return event == AgentLifecycleEventKind.sessionEnd.rawValue || event == AgentLifecycleEventKind.wrapperExit.rawValue
    }

    private func isCurrent(
        _ binding: AgentTerminalBinding,
        threadID: AgentThreadID,
        registrationID: UUID,
        allowingObservationConfirmation: Bool = false
    ) -> Bool {
        guard isEnabled,
              let route = threadRoutes[threadID],
              route.registrationID == registrationID,
              (route.binding == binding || allowingObservationConfirmation
                && AgentCenterRuntime.confirmsObservation(held: binding, incoming: route.binding)),
              sessionRoutes[binding.liveSessionID]?.source.registrationID == registrationID
        else { return false }
        return true
    }

    private func matchesReadSource(_ thread: AgentThreadID, locator: String, binding: AgentTerminalBinding, registrationID: UUID) -> Bool {
        guard let route = readRoute(for: thread), route.source.registrationID == registrationID,
              route.transcriptRef == locator else { return false }
        return route.binding == binding || AgentCenterRuntime.confirmsObservation(held: binding, incoming: route.binding)
    }

    /// Historical inventory rows have no live terminal route. Their reads are
    /// still allowed through the already-connected, generation-current source;
    /// mutation authority remains restricted to `isCurrent` above.
    private func isProjectionEndpointCurrent(
        _ binding: AgentTerminalBinding,
        threadID: AgentThreadID,
        registrationID: UUID
    ) -> Bool {
        AgentCenterV2ReadPolicy.allows(
            isEnabled: isEnabled,
            applicationActive: applicationActive,
            hasSurfaceDemand: hasSurfaceDemand
        ) && isRouteEndpointCurrent(binding, threadID: threadID, registrationID: registrationID)
    }

    /// The thread still reaches `binding` through this registration, whether or not a
    /// surface wants reads: what a send checks.
    private func isRouteEndpointCurrent(
        _ binding: AgentTerminalBinding,
        threadID: AgentThreadID,
        registrationID: UUID
    ) -> Bool {
        guard isEnabled, sessionRoutes[binding.liveSessionID]?.source.registrationID == registrationID else {
            return false
        }
        if let live = threadRoutes[threadID], live.lifecycleEvent?.transcriptRef != nil {
            return live.registrationID == registrationID &&
                (live.binding == binding || AgentCenterRuntime.confirmsObservation(held: binding, incoming: live.binding))
        }
        return threadRoutes[threadID]?.binding == binding
            || projectionRoutes[threadID]?.binding == binding
            || initialProjectionRoutes[threadID]?.binding == binding
            || historicalRoutes[threadID]?.binding == binding
    }

    func target(
        _ target: AgentProbeTarget,
        stillMatches profile: SwipePadProfile,
        binding: AgentTerminalBinding
    ) -> Bool {
        guard target.location.sessionID == binding.liveSessionID,
              target.location.windowID.map(String.init) == binding.windowID,
              target.location.paneID.map(String.init) == binding.paneID else { return false }
        return target.processNames.contains {
            SwipePadActiveProfileResolver.matches(profile: profile, processName: $0)
        }
    }

    private func matchingProfile(
        _ processNames: [String],
        profiles: [SwipePadProfile]
    ) -> SwipePadProfile? {
        profiles.first { profile in
            let isBuiltInTierCDetectionProfile = profile.isBuiltIn && [
                SwipePadProfile.builtInOpenCodeID,
                SwipePadProfile.builtInPiID,
                SwipePadProfile.builtInKimiID,
            ].contains(profile.id)
            return (profile.agentDetection != nil || isBuiltInTierCDetectionProfile) && processNames.contains {
                SwipePadActiveProfileResolver.matches(profile: profile, processName: $0)
            }
        }
    }

    private func providerID(
        event: AgentLifecycleEvent?,
        processNames: [String]
    ) -> AgentProviderID? {
        if let event, let providerID = AgentProviderID(rawValue: event.provider) {
            return providerID
        }
        return AgentProviderRegistry.builtIn.allManifests.first { manifest in
            manifest.id != .custom && manifest.processMatchers.contains { matcher in
                processNames.contains { process in
                    matcher.executableNames.contains {
                        $0.caseInsensitiveCompare(process) == .orderedSame
                    }
                }
            }
        }?.id
    }

    private func registerCandidate(
        _ target: AgentProbeTarget,
        provider: AgentProviderManifest,
        providerID: AgentProviderID,
        hostID: UUID,
        route: AppleAgentThreadRoute
    ) async {
        guard let candidateID = AgentSourceCandidateID(
            hostID: hostID,
            providerID: providerID,
            sourceIdentity: route.sourceIdentity
        ) else { return }
        guard isSessionRegistrationCurrent(route.binding.liveSessionID, registrationID: route.registrationID) else {
            return
        }
        let parsed = target.visibleText.map {
            AgentPromptParser.parse(
                visibleText: $0,
                profile: route.profile,
                currentInputLine: target.currentInputLine
            )
        }
        let prompt = parsed?.prompt.flatMap { prompt -> AgentActionPrompt? in
            let tokenValue = "candidate-\(Self.stablePromptToken(prompt.signature))"
            guard let token = AgentActionToken(tokenValue) else { return nil }
            return AgentActionPrompt(
                title: prompt.summary,
                options: prompt.options.map {
                    TesseraCore.AgentPromptOption(
                        id: $0.responseMacro,
                        label: $0.label,
                        isDefault: $0.isDefault
                    )
                },
                token: token
            )
        }
        let fallback = AgentFallbackSnapshot(
            status: prompt == nil ? .unavailable : .waitingForInput,
            location: target.location.addressText,
            integrationAvailable: target.lifecycleEvent != nil,
            liveTail: parsed?.text ?? "",
            prompt: prompt,
            binding: route.binding
        )
        candidateRoutes[candidateID] = route
        await runtime.registerCandidate(
            candidateID,
            fallback: fallback,
            providerName: provider.displayName,
            title: Self.candidateTitle(for: target, provider: provider),
            hostDisplayLabel: target.location.hostName,
            lastActivity: .now,
            processIDs: target.processIDs
        )
        guard isCandidateCurrent(candidateID, route: route) else { return }
    }

    /// Diagnostics name the failure class and the host's classifier code as
    /// one slash-joined token. A code is logged only if it satisfies the read
    /// status rule (ASCII alphanumerics, at most 80), so an old host's raw
    /// error text never reaches the log. The diagnostics sanitizer redacts any
    /// bare run of exactly 22 key characters as a mosh key, and eight host
    /// codes are 22 characters long; joined to their class the run is longer
    /// (the shortest host code is four characters), so it survives.
    nonisolated static func projectionFailureReason(_ error: Error) -> String {
        switch error {
        case let projection as AgentProjectionError: return diagnosticToken([String(describing: projection)])
        case AgentIngestionError.remote(let code): return diagnosticToken(["ingestion", "remote", diagnosticCode(code)])
        case let ingestion as AgentIngestionError: return diagnosticToken(["ingestion", String(describing: ingestion)])
        case let action as AgentActionError: return diagnosticToken(["action", String(describing: action)])
        default: return "transport"
        }
    }

    /// Joins diagnostic parts with `/`. The diagnostics sanitizer redacts any
    /// run of exactly 22 key characters (`[A-Za-z0-9+/]`) as a mosh key, and
    /// `/` is in that class, so a token whose joined length lands on 22 is
    /// padded past it; every other length passes through unchanged.
    nonisolated static func diagnosticToken(_ parts: [String]) -> String {
        let joined = parts.joined(separator: "/")
        return joined.utf8.count == 22 ? joined + "/padded" : joined
    }

    nonisolated static func diagnosticCode(_ code: String) -> String {
        guard !code.isEmpty, code.utf8.count <= 80,
              code.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) })
        else { return "unclassified" }
        return code
    }

    /// The composer's current line names a live candidate, or previews a
    /// thread, only when the user typed it. A provider placeholder such as
    /// "Ask Codex to do anything", a DIM suggestion or a bare prompt glyph
    /// would otherwise become the row title.
    nonisolated static func candidateTitle(for target: AgentProbeTarget, provider: AgentProviderManifest) -> String {
        guard let line = rowPreview(for: target, provider: provider) else { return provider.displayName }
        return String(line.prefix(512))
    }

    nonisolated static func rowPreview(for target: AgentProbeTarget, provider: AgentProviderManifest) -> String? {
        guard let line = target.currentInputLine,
              !AgentComposerEvidence.isPlaceholderTitleLine(provider: provider.id.rawValue, line: line,
                  visibleText: target.visibleText, cursorRow: target.cursorRow, screen: target.screenEvidence)
        else { return nil }
        return line
    }

    func openCandidateTerminal(_ candidateID: AgentSourceCandidateID) async {
        guard let route = candidateRoutes[candidateID],
              let session = sessionRoutes[route.binding.liveSessionID],
              session.source.registrationID == route.registrationID,
              let target = await session.source.inspectInputTarget(route.location, route.binding.agentPID),
              isCandidateCurrent(candidateID, route: route),
              target.location == route.location,
              self.target(target, stillMatches: route.profile, binding: route.binding)
        else {
            presentation.reportUnavailable(String(localized: "The original terminal is unavailable."))
            return
        }
        onOpenExactTerminal?(route.binding)
        session.source.jump(route.location)
    }

    func answerCandidate(
        _ candidateID: AgentSourceCandidateID,
        token: AgentActionToken,
        optionID: String
    ) async {
        guard candidateActionIDs.insert(candidateID).inserted else {
            presentation.reportActionError(.actionInFlight)
            return
        }
        defer { candidateActionIDs.remove(candidateID) }
        guard let route = candidateRoutes[candidateID],
              AgentCenterV2CandidateActionPolicy.canAnswer(route.binding),
              let session = sessionRoutes[route.binding.liveSessionID],
              session.source.registrationID == route.registrationID,
              let target = await session.source.inspectInputTarget(route.location, route.binding.agentPID),
              isCandidateCurrent(candidateID, route: route),
              self.target(target, stillMatches: route.profile, binding: route.binding),
              route.binding.agentPID.map(target.processIDs.contains) ?? false,
              let visible = target.visibleText
        else {
            presentation.reportActionError(.staleBinding)
            return
        }
        let parsed = AgentPromptParser.parse(
            visibleText: visible,
            profile: route.profile,
            currentInputLine: target.currentInputLine
        )
        guard let prompt = parsed.prompt,
              token.rawValue == "candidate-\(Self.stablePromptToken(prompt.signature))",
              let option = prompt.options.first(where: { $0.responseMacro == optionID }),
              isCandidateCurrent(candidateID, route: route),
              await session.source.send(route.location, MacroEncoder.encode(option.responseMacro)),
              let after = await session.source.verifySend(route.location),
              isCandidateCurrent(candidateID, route: route),
              route.binding.agentPID.map(after.processIDs.contains) ?? false,
              let afterVisible = after.visibleText
        else {
            presentation.reportActionError(.stalePrompt)
            return
        }
        let afterParsed = AgentPromptParser.parse(
            visibleText: afterVisible,
            profile: route.profile,
            currentInputLine: after.currentInputLine
        )
        // A parse that ran out of time cannot show the prompt went away.
        guard !afterParsed.timedOut, afterParsed.prompt?.signature != prompt.signature else {
            presentation.reportActionError(.verificationFailed)
            return
        }
        scheduleSessionRefresh(sessionID: route.binding.liveSessionID)
    }

    private func isCandidateCurrent(
        _ candidateID: AgentSourceCandidateID,
        route: AppleAgentThreadRoute
    ) -> Bool {
        isEnabled
            && candidateRoutes[candidateID]?.registrationID == route.registrationID
            && candidateRoutes[candidateID]?.binding == route.binding
            && candidateRoutes[candidateID]?.location == route.location
            && sessionRoutes[route.binding.liveSessionID]?.source.registrationID == route.registrationID
    }

    private func availability(
        provider: AgentProviderManifest,
        lifecycle: AgentLifecycleEvent,
        binding: AgentTerminalBinding,
        source: AgentSessionSource
    ) -> AgentAvailability {
        let hasContent = lifecycle.transcriptRef != nil && provider.hasTranscript
        let projectionAvailable: Bool
        if hasContent {
            projectionAvailable = {
                let current: @MainActor @Sendable (AgentTerminalBinding) -> Bool = { _ in true }
                if case .available = source.projectorExecAvailability(binding, current) { return true }
                return false
            }()
        } else { projectionAvailable = false }
        return AgentAvailability(
            content: hasContent && projectionAvailable,
            status: true,
            actions: binding.capabilities.contains(.send) && !provider.actions.isEmpty,
            spawn: source.launchAgent != nil && source.supportsTmuxLaunch() && binding.capabilities.contains(.send) && provider.actions.contains(.spawn) && binding.hasCurrentTmuxTarget,
            fork: source.launchAgent != nil && source.supportsTmuxLaunch() && binding.capabilities.contains(.send) && provider.actions.contains(.fork) && binding.hasCurrentTmuxTarget,
            search: hasContent && projectionAvailable,
            reason: hasContent && !projectionAvailable ? .channelUnavailable : hasContent ? nil : .unsupported
        )
    }

    private func supportsLifecycle(
        _ event: AgentLifecycleEvent,
        provider: AgentProviderManifest
    ) -> Bool {
        guard case .hooks(let supportedVersion) = provider.lifecycle else {
            return false
        }
        return AgentLifecycleEvent.compatibleVersions.contains(event.version)
            && event.version <= supportedVersion
    }

    private func transportKind(_ location: AgentLocation) -> AgentTransportKind {
        let mosh = location.transportLabel.lowercased().contains("mosh")
        if location.paneID != nil { return mosh ? .moshTmux : .sshTmux }
        return mosh ? .mosh : .ssh
    }

    private func coreEnvelope(
        _ event: AgentLifecycleEvent,
        providerID: AgentProviderID,
        arrivalSequence: UInt64
    ) -> AgentLifecycleEnvelope? {
        guard let kind = AgentLifecycleEventKind(rawValue: event.event) else { return nil }
        return AgentLifecycleEnvelope(
            version: event.version,
            providerID: providerID,
            event: kind,
            status: coreStatus(event.state, event: event.event),
            providerSessionID: event.providerSessionID,
            agentPID: event.agentPID,
            transcriptRef: event.transcriptRef,
            agentID: event.agentID,
            agentType: event.agentType,
            rootAgentID: event.rootAgentID,
            eventSequence: arrivalSequence,
            sourceTimestampNanoseconds: event.timestampNanoseconds
        )?.withInputHint(AgentLifecycleInputHint(reason: event.reason, event: kind), toolUseID: event.toolUseID)
            .withTurnID(event.turnID)
    }

    private func coreStatus(_ status: AgentStatus, event: String) -> TesseraCore.AgentStatus {
        if event == "Stop" { return .finished }
        switch status {
        case .waitingForInput: return .waitingForInput
        case .justFinished: return .finished
        case .working: return .working
        case .idle: return .idle
        case .unavailable: return .unavailable
        }
    }

    private func attention(_ event: AgentLifecycleEvent) -> TesseraCore.AgentAttention {
        if event.state == .waitingForInput { return .needsYou }
        if event.event == "Stop" { return .unreadCompletion }
        return .none
    }

    private func permissionMode(_ value: String) -> AgentPermissionMode {
        switch value.lowercased() {
        case "default", "defaultmode": return .defaultMode
        case "plan": return .plan
        case "auto", "accept-edits", "bypasspermissions": return .auto
        case "readonly", "read-only": return .readOnly
        default: return .unavailable
        }
    }

    private static func authoritativePrompt(_ prompt: AgentPrompt) -> AgentAuthoritativePrompt? {
        AgentAuthoritativePrompt(
            signature: prompt.signature,
            options: prompt.options.map {
                TesseraCore.AgentPromptOption(
                    id: $0.responseMacro,
                    label: $0.label,
                    isDefault: $0.isDefault
                )
            },
            cursorOwned: true,
            visiblyBlocking: true
        )
    }

    private static func stablePromptToken(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
            .prefix(128)
            .description
    }
}
