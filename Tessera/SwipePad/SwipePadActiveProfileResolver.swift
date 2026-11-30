// Tessera/SwipePad/SwipePadActiveProfileResolver.swift
// Pick the active swipe-pad profile by querying tmux for the foreground
// process name when tmux is available, or by asking a non-tmux
// process-name provider when it is not. Fires once per puck press.
//
// We don't cache. tmux's notification protocol has no signal for "the
// foreground process within this pane just changed" (running `claude` from
// a shell doesn't switch panes), so any persistent cache silently goes
// stale the moment the user launches a new agent. The roundtrip cost
// (~3 ms locally, 30–100 ms remote) is acceptable for always-correct
// detection — gestures fire once per prompt cycle, not in tight bursts.
//
import Foundation
import TmuxControl
import TesseraCore

public typealias SwipePadProcessNameProvider = @MainActor () async -> [String]
public typealias SwipePadPaneProcessNameProvider = @MainActor (
    _ paneID: PaneId?,
    _ panePID: Int
) async -> [String]

enum SwipePadDiagnostics {
    static func log(_ message: @autoclosure () -> String) {
        DiagnosticLogStore.appendSwipePad(message())
    }

    /// Per-tick chatter (poll cadence, query round trips, drag deltas) that
    /// the standard filter would drop anyway. Gating on the verbose flag
    /// *before* the autoclosure evaluates skips the interpolation entirely
    /// on the hot path instead of discarding it later on the log queue.
    static func verbose(_ message: @autoclosure () -> String) {
        guard DiagnosticLogStore.isVerboseEnabled else { return }
        DiagnosticLogStore.appendSwipePad(message())
    }

    static func preview(_ bytes: some Collection<UInt8>, limit: Int = 160) -> String {
        guard !bytes.isEmpty else { return "<empty>" }

        let prefixBytes = Array(bytes.prefix(limit))
        var out = ""
        out.reserveCapacity(prefixBytes.count * 2)

        for byte in prefixBytes {
            switch byte {
            case 0x1B:
                out += "\\e"
            case 0x07:
                out += "\\a"
            case 0x0D:
                out += "\\r"
            case 0x0A:
                out += "\\n"
            case 0x09:
                out += "\\t"
            case 0x20...0x7E:
                out.append(Character(UnicodeScalar(Int(byte))!))
            default:
                out += String(format: "\\x%02X", byte)
            }
        }

        if bytes.count > limit {
            out += "..."
        }
        return out
    }

    static func preview(_ text: String, limit: Int = 500) -> String {
        preview(Array(text.utf8), limit: limit)
    }
}

/// Per-session circuit breaker for plain-mosh's SSH sidecar process probe.
/// Refreshes honor bounded exponential backoff after a failure and join an
/// already running attempt so polling never stacks SSH work.
@MainActor
final class SwipePadSidecarProbeGate {
    enum Outcome {
        case success([String])
        case failure(type: String)

        var names: [String] {
            if case .success(let names) = self { return names }
            return []
        }
    }

    private struct Attempt {
        let id: UInt64
        let identity: String
        let task: Task<Outcome, Never>
    }

    private static let retryDelays: [TimeInterval] = [5, 15, 30, 60]

    private let now: @MainActor () -> Date
    private var identity: String?
    private var attempt: Attempt?
    private var attemptID: UInt64 = 0
    private(set) var consecutiveFailures = 0
    private(set) var retryAfter: Date?

    init(now: @escaping @MainActor () -> Date = { .now }) {
        self.now = now
    }

    func reset() {
        identity = nil
        attemptID &+= 1
        attempt?.task.cancel()
        attempt = nil
        consecutiveFailures = 0
        retryAfter = nil
    }

    func probe(
        identity newIdentity: String,
        operation: @escaping @MainActor () async -> Outcome
    ) async -> [String] {
        if identity != newIdentity {
            reset()
            identity = newIdentity
        }

        if let attempt {
            let outcome = await attempt.task.value
            guard attemptID == attempt.id,
                  identity == attempt.identity,
                  identity == newIdentity
            else { return [] }
            return outcome.names
        }

        let requestedAt = now()
        if let retryAfter, requestedAt < retryAfter {
            SwipePadDiagnostics.verbose(
                "provider mosh source=ssh-sidecar cooldown remainingMs=\(Int(retryAfter.timeIntervalSince(requestedAt) * 1_000))"
            )
            return []
        }

        attemptID &+= 1
        let id = attemptID
        let task = Task { @MainActor in await operation() }
        attempt = Attempt(id: id, identity: newIdentity, task: task)
        let outcome = await task.value
        guard attemptID == id, identity == newIdentity else { return [] }
        guard attempt?.id == id else { return [] }
        attempt = nil

        switch outcome {
        case .success(let names):
            let priorFailures = consecutiveFailures
            consecutiveFailures = 0
            retryAfter = nil
            if priorFailures > 0 {
                SwipePadDiagnostics.log(
                    "provider mosh source=ssh-sidecar transition=recovered priorFailures=\(priorFailures)"
                )
            }
            return names
        case .failure(let type):
            consecutiveFailures += 1
            let delay = Self.retryDelays[min(
                consecutiveFailures - 1,
                Self.retryDelays.count - 1
            )]
            retryAfter = now().addingTimeInterval(delay)
            if consecutiveFailures == 1 {
                SwipePadDiagnostics.log(
                    "provider mosh source=ssh-sidecar failed failureType=\(type) retrySeconds=\(Int(delay))"
                )
            } else {
                SwipePadDiagnostics.verbose(
                    "provider mosh source=ssh-sidecar failure-repeat count=\(consecutiveFailures) failureType=\(type) retrySeconds=\(Int(delay))"
                )
            }
            return []
        }
    }
}

@MainActor
@Observable
public final class SwipePadActiveProfileResolver {
    /// The most recently resolved profile. Used by the overlay to drive
    /// the at-rest "matched" indicator on the puck, so the user can see
    /// without pressing whether their active agent is recognized. `nil`
    /// until the first resolution completes. Set by every successful
    /// `resolveActiveProfile` call regardless of caller.
    public private(set) var currentProfile: SwipePadProfile?
    private var refreshInFlight = false
    private var refreshPending = false
    /// True while the overlay's polling gates are closed (hook mode, hidden
    /// session, backgrounded app). A suspended resolver drops background
    /// refreshes and never publishes from queries already in flight —
    /// stopping the polling *task* alone would still let a queued completion
    /// schedule work or overwrite state after the gate closed.
    private var isSuspended = false
    /// Bumped by `invalidate()`. Queries capture the epoch when they start;
    /// a completion whose epoch is stale publishes nothing, so an in-flight
    /// resolution from before a focus/hook transition can never re-install
    /// the very state the invalidation just cleared.
    private var resolutionEpoch: UInt64 = 0

    /// Live origin gates for asynchronous callers (the VoiceOver fallback
    /// action). Suspension and invalidation stop *publication* but never
    /// cancel caller completions — a completion that lands after its
    /// originating surface was suspended (hidden session, backgrounded
    /// app, hook mode) or invalidated must re-check these and refuse.
    public var isCurrentlySuspended: Bool { isSuspended }
    public var currentResolutionEpoch: UInt64 { resolutionEpoch }

    public init() {}

    /// Equality-gated publish: the 1 s polling loop re-resolves the same
    /// profile almost every tick, and `@Observable` has no built-in equality
    /// check — an unguarded write would invalidate the puck once per second
    /// even when nothing changed.
    private func publishCurrentProfile(_ profile: SwipePadProfile) {
        guard currentProfile != profile else { return }
        currentProfile = profile
    }

    /// Forget the retained profile. Called when the surface it described is
    /// gone — hook proof just vanished (agent exited, pane focus moved off
    /// the hooked pane): the retained profile belongs to the *previous*
    /// program, and an immediate gesture would otherwise fire its macro into
    /// the new foreground. A nil profile shows no petals until a fresh
    /// resolution lands.
    public func invalidate(reason: String) {
        resolutionEpoch &+= 1
        SwipePadDiagnostics.log("resolver-invalidate reason=\(reason)")
        if currentProfile != nil { currentProfile = nil }
    }

    /// Open/close the background-work gate. Closing also clears any queued
    /// coalesced refresh.
    public func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        if suspended { refreshPending = false }
    }

    /// Background refresh — fire a resolution and update `currentProfile`
    /// without anyone waiting for the result. Concurrent refreshes are
    /// coalesced so output-triggered pulses and polling cannot stack
    /// side-channel process probes.
    public func refresh(
        tmux: TmuxController,
        store: SwipePadProfileStore,
        processNameProvider: SwipePadProcessNameProvider? = nil,
        paneProcessNameProvider: SwipePadPaneProcessNameProvider? = nil
    ) {
        guard !isSuspended else {
            SwipePadDiagnostics.verbose("refresh-dropped reason=suspended")
            return
        }
        guard !refreshInFlight else {
            refreshPending = true
            SwipePadDiagnostics.log("refresh-coalesced reason=in-flight")
            return
        }

        refreshInFlight = true
        resolveActiveProfile(
            tmux: tmux,
            store: store,
            processNameProvider: processNameProvider,
            paneProcessNameProvider: paneProcessNameProvider
        ) { [weak self, tmux, store, processNameProvider, paneProcessNameProvider] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshInFlight = false

                guard !self.isSuspended, self.refreshPending else {
                    self.refreshPending = false
                    return
                }
                self.refreshPending = false
                SwipePadDiagnostics.log("refresh-coalesced action=run-pending")
                self.refresh(
                    tmux: tmux,
                    store: store,
                    processNameProvider: processNameProvider,
                    paneProcessNameProvider: paneProcessNameProvider
                )
            }
        }
    }

    /// Resolve the active profile. Always fires a tmux query unless the
    /// session isn't in -CC mode. Non-tmux sessions can provide an async
    /// process-name source; sessions without either source return fallback.
    /// Completion is invoked on the main actor. Also updates
    /// `currentProfile` so the rest-state indicator stays in sync with
    /// whatever the radial just saw.
    public func resolveActiveProfile(
        tmux: TmuxController,
        store: SwipePadProfileStore,
        processNameProvider: SwipePadProcessNameProvider? = nil,
        paneProcessNameProvider: SwipePadPaneProcessNameProvider? = nil,
        completion: @escaping (SwipePadProfile) -> Void
    ) {
        let candidates = store.profiles
        let fallback = candidates.first(where: { $0.id == SwipePadProfile.fallbackID })
            ?? SwipePadProfile.fallback
        // Queries publish only if no invalidation happened while they were
        // in flight; the caller's completion still always fires (fresh data
        // for the gesture in progress) so coalescing can never deadlock.
        let startEpoch = resolutionEpoch

        SwipePadDiagnostics.log(
            "resolve begin tmux.mode=\(tmux.mode) activeWindowPresent=\(tmux.activeWindowId != nil) activePanePresent=\(tmux.activePaneId != nil) candidateCount=\(candidates.count) customMatcherCount=\(candidates.filter { !$0.matchProcess.isEmpty }.count)"
        )

        guard tmux.mode == .tmuxControl else {
            guard let processNameProvider else {
                SwipePadDiagnostics.log("resolve fallback reason=no-tmux-no-provider")
                publishCurrentProfile(fallback)
                completion(fallback)
                return
            }

            SwipePadDiagnostics.log("resolve provider-query source=plain-ssh")
            Task { @MainActor in
                let processNames = await processNameProvider()
                let resolved = Self.resolve(
                    candidates: candidates,
                    fallback: fallback,
                    processNames: processNames
                )
                SwipePadDiagnostics.verbose(
                    "resolve complete source=plain-ssh candidateCount=\(processNames.count) matched=\(resolved.id != fallback.id)"
                )
                if self.resolutionEpoch == startEpoch, !self.isSuspended {
                    self.publishCurrentProfile(resolved)
                }
                completion(resolved)
            }
            return
        }

        // Capture the pane identity together with the query. Focus can change
        // before the async response arrives; consulting `tmux.activePaneId`
        // later could apply a lifecycle hint from the new pane to the old
        // pane's PID.
        let queriedPaneID = tmux.activePaneId
        let command = Self.tmuxProcessQuery(activePaneId: queriedPaneID)
        if queriedPaneID == nil {
            SwipePadDiagnostics.log(
                "tmux-query warning=missing-active-pane using-client-scoped-command activeWindow=\(String(describing: tmux.activeWindowId))"
            )
        }
        SwipePadDiagnostics.log(
            "tmux-query activePanePresent=\(tmux.activePaneId != nil) commandCategory=process-query"
        )

        tmux.sendBackgroundControlQuery(command) { [weak self] result in
            Task { @MainActor in
                let parsed = Self.parseTmuxResult(result)
                var processNames = parsed.processNames
                var resolved = Self.resolve(
                    candidates: candidates,
                    fallback: fallback,
                    processNames: processNames
                )
                if resolved.id == fallback.id,
                   let panePID = parsed.panePID,
                   let paneProcessNameProvider {
                    SwipePadDiagnostics.log(
                        "tmux-pane-ps begin panePID=\(panePID) existingCandidateCount=\(processNames.count)"
                    )
                    let paneNames = await paneProcessNameProvider(queriedPaneID, panePID)
                    SwipePadDiagnostics.log(
                        "tmux-pane-ps result panePID=\(panePID) candidateCount=\(paneNames.count)"
                    )
                    processNames.append(contentsOf: paneNames)
                    resolved = Self.resolve(
                        candidates: candidates,
                        fallback: fallback,
                        processNames: processNames
                    )
                }
                guard tmux.mode == .tmuxControl,
                      tmux.activePaneId == queriedPaneID else {
                    SwipePadDiagnostics.log(
                        "resolve discard source=tmux reason=focus-changed queriedPane=\(queriedPaneID?.rawValue.description ?? "missing") activePane=\(tmux.activePaneId?.rawValue.description ?? "missing")"
                    )
                    // A suspended resolver must not chain fresh queries off
                    // a stale completion — answer with fallback (no matcher,
                    // no petals) instead of following the focus further.
                    guard let self, !self.isSuspended else {
                        completion(fallback)
                        return
                    }
                    self.resolveActiveProfile(
                        tmux: tmux,
                        store: store,
                        processNameProvider: processNameProvider,
                        paneProcessNameProvider: paneProcessNameProvider,
                        completion: completion
                    )
                    return
                }
                SwipePadDiagnostics.verbose(
                    "resolve complete source=tmux candidateCount=\(processNames.count) matched=\(resolved.id != fallback.id) panePIDPresent=\(parsed.panePID != nil)"
                )
                if let self, self.resolutionEpoch == startEpoch, !self.isSuspended {
                    self.publishCurrentProfile(resolved)
                }
                completion(resolved)
            }
        }
    }

    private struct TmuxProcessResult {
        var processNames: [String]
        var panePID: Int?
    }

    /// Parse tmux command response into direct process-name candidates and
    /// optional pane PID for a scoped `ps` fallback.
    private static func parseTmuxResult(
        _ result: Result<[String], TmuxController.CommandError>
    ) -> TmuxProcessResult {
        switch result {
        case .success(let lines):
            let payload = lines.first(where: { !$0.isEmpty }) ?? ""
            SwipePadDiagnostics.log(
                "tmux-response lines=\(lines.count) payloadBytes=\(payload.utf8.count)"
            )
            let parsed = parseTmuxProcessPayload(payload)
            if parsed.commandName.isEmpty {
                SwipePadDiagnostics.log("tmux-response empty-command")
                return TmuxProcessResult(processNames: [], panePID: parsed.panePID)
            }
            return TmuxProcessResult(
                processNames: [parsed.commandName],
                panePID: parsed.panePID
            )
        case .failure(let error):
            SwipePadDiagnostics.log("tmux-response failure error='\(error)'")
            return TmuxProcessResult(processNames: [], panePID: nil)
        }
    }

    nonisolated static func tmuxProcessQuery(activePaneId: PaneId?) -> String {
        if let activePaneId {
            return "display-message -p -t \(activePaneId.description) 'cmd=#{pane_current_command}|pid=#{pane_pid}'"
        }
        return "display-message -p 'cmd=#{pane_current_command}|pid=#{pane_pid}'"
    }

    nonisolated static func parseTmuxProcessPayload(_ payload: String) -> (commandName: String, panePID: Int?) {
        var commandName = ""
        var panePID: Int?
        for field in payload.split(separator: "|", omittingEmptySubsequences: false) {
            if field.hasPrefix("cmd=") {
                commandName = String(field.dropFirst(4))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            } else if field.hasPrefix("pid=") {
                panePID = Int(field.dropFirst(4))
            }
        }
        if commandName.isEmpty, !payload.contains("|") {
            commandName = payload
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }
        return (commandName, panePID)
    }

    /// Match a profile against a (lowercased, trimmed) process name. Two
    /// matcher forms — see `SwipePadProfile.matchProcess` docs.
    nonisolated static func matches(profile: SwipePadProfile, processName: String) -> Bool {
        matches(spec: profile.matchProcess, processName: processName)
    }

    /// The matcher itself, over a bare spec string. Split out so custom
    /// shortcuts scoped to a program use the identical semantics rather than a
    /// second implementation that drifts.
    nonisolated static func matches(spec: String, processName: String) -> Bool {
        guard !spec.isEmpty else { return false }

        let normalizedProcessName = processName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedProcessName.isEmpty else { return false }

        if spec.hasPrefix("regex:") {
            let pattern = String(spec.dropFirst(6))
            guard let regex = AgentRegexCache.regex(pattern) else {
                SwipePadDiagnostics.log("match-check invalid-regex")
                return false
            }
            let range = NSRange(normalizedProcessName.startIndex..., in: normalizedProcessName)
            return regex.firstMatch(in: normalizedProcessName, range: range) != nil
        }
        return spec.lowercased() == normalizedProcessName
    }

    nonisolated static func resolve(
        candidates: [SwipePadProfile],
        fallback: SwipePadProfile,
        processNames: [String]
    ) -> SwipePadProfile {
        for raw in processNames {
            let processName = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !processName.isEmpty else { continue }

            if let match = candidates.first(where: { matches(profile: $0, processName: processName) }) {
                return match
            }
        }

        return fallback
    }
}

/// Origin token for the VoiceOver fallback action. The action starts an
/// asynchronous foreground resolution; by the time it completes, the
/// surface that offered it can be gone — session hidden, app backgrounded,
/// or hook mode started (all folded into resolver suspension by the
/// overlay's gate wiring), the resolver invalidated, or tmux focus moved
/// to another pane (the resolver deliberately retries an in-flight query
/// against the NEW pane and answers the original completion). Equal
/// resolved data would then pass a profile/petal equality check and fire a
/// user-configured macro into a surface the user never aimed at. The token
/// pins everything about the origin that must still hold at completion.
struct SwipePadAccessibilityOrigin: Equatable {
    let tmuxMode: TmuxController.Mode
    let paneID: PaneId?
    let resolutionEpoch: UInt64
}

enum SwipePadAccessibilityFallbackGate {
    /// nil when the surface is already inactive — the action refuses at
    /// invoke instead of starting a resolution it may not honor.
    @MainActor
    static func captureOrigin(
        resolver: SwipePadActiveProfileResolver,
        tmux: TmuxController
    ) -> SwipePadAccessibilityOrigin? {
        guard !resolver.isCurrentlySuspended else { return nil }
        return SwipePadAccessibilityOrigin(
            tmuxMode: tmux.mode,
            paneID: tmux.activePaneId,
            resolutionEpoch: resolver.currentResolutionEpoch
        )
    }

    /// Completion-time verdict: nil allows the fire, otherwise the
    /// diagnostic refusal reason. `current` must be re-captured at
    /// completion from live references (resolver, tmux, agent context) —
    /// never from values frozen into the closure at invoke time.
    static func refusalReason(
        origin: SwipePadAccessibilityOrigin,
        current: SwipePadAccessibilityOrigin?,
        liveHookSnapshot: SwipePadAgentSnapshot?,
        resolvedProfile: SwipePadProfile,
        model: SwipePadPetalModel
    ) -> String? {
        guard let current else { return "surface-inactive" }
        guard current.resolutionEpoch == origin.resolutionEpoch else {
            return "state-invalidated"
        }
        guard current.tmuxMode == origin.tmuxMode,
              current.paneID == origin.paneID else {
            return "focus-changed"
        }
        guard liveHookSnapshot == nil else { return "hook-mode-started" }
        guard SwipePadPetalLayout.petals(for: resolvedProfile).contains(model) else {
            return "foreground-changed"
        }
        return nil
    }
}

enum SwipePadPlainSSHProcessProbe {
    struct Snapshot: Equatable, Sendable {
        struct Process: Equatable, Sendable {
            let pid: Int
            let processNames: [String]
        }

        let processNames: [String]
        let processIDs: Set<Int>
        let attachedProcesses: [Process]
        let truncated: Bool
        let complete: Bool
        /// Shells among `processIDs`, each true when it sits at a prompt and
        /// false when it runs a script or a `-c` command
        /// (`AgentIntegrationForegroundClassifier.isInteractiveShellInvocation`).
        let shellInvocations: [Int: Bool]

        init(processNames: [String], processIDs: Set<Int>, attachedProcesses: [Process] = [],
             truncated: Bool = false, complete: Bool = false, shellInvocations: [Int: Bool] = [:]) {
            self.processNames = processNames
            self.processIDs = processIDs
            self.attachedProcesses = attachedProcesses
            self.truncated = truncated
            self.complete = complete
            self.shellInvocations = shellInvocations
        }

        /// True when shells hold the foreground but none of them is at a
        /// prompt: the foreground is a script, not a shell.
        var shellsOnlyRunPrograms: Bool {
            !shellInvocations.isEmpty && !shellInvocations.values.contains(true)
        }
    }
    /// Side-channel process snapshot used when the terminal is plain SSH
    /// passthrough rather than tmux control mode. `exit 0` is load-bearing:
    /// unsupported `ps` options should produce an empty snapshot, not a
    /// thrown `CommandFailed` that tears through gesture handling.
    ///
    /// The final awk/tail/cut cap is also load-bearing. On busy hosts, a
    /// full per-user `ps -ww` snapshot can exceed Citadel's response cap
    /// before the app gets a chance to parse it.
    ///
    /// `$PPID` of this exec-channel shell is the SSH server-side process for
    /// the current connection. Filtering to descendants of that process keeps
    /// codex/claude runs in other SSH sessions from holding this puck in a
    /// stale matched state after the local session returns to the shell.
    static let outputLineLimit = AgentProcessSnapshotCommand.outputLineLimit
    static let outputColumnLimit = AgentProcessSnapshotCommand.outputColumnLimit
    static let maximumExpectedOutputBytes = AgentProcessSnapshotCommand.maximumExpectedOutputBytes

    static var command: String { makeCommand(rootPID: nil) }

    #if DEBUG
    /// Shell text run before the probe. Live tests define a `ps` function
    /// that never returns, as `ps` can hang on a loaded host.
    nonisolated(unsafe) static var commandPrefixForTesting = ""
    #endif

    static func makeCommand(rootPID: Int?, expectedPID: Int? = nil) -> String {
        let command = AgentProcessSnapshotCommand.makeCommand(rootPID: rootPID, expectedPID: expectedPID)
        #if DEBUG
        return commandPrefixForTesting + command
        #else
        return command
        #endif
    }

    static func processNames(from psOutput: String) -> [String] {
        snapshot(from: psOutput).processNames
    }

    static func snapshot(from psOutput: String) -> Snapshot {
        let lines = psOutput.split(whereSeparator: \.isNewline)
        let parsed = lines.compactMap(parseRecord)
        let records = parsed.filter { !$0.hasDetachedTTY }
        let truncated = lines.count >= outputLineLimit

        let foregroundRecords = records.filter(\.isForeground)
        let activeRecords = foregroundRecords.isEmpty ? records : foregroundRecords

        var seen = Set<String>()
        var result: [String] = []

        for record in activeRecords.sorted(by: compareRecords) {
            for name in candidateNames(for: record) {
                guard seen.insert(name).inserted else { continue }
                result.append(name)
            }
        }

        SwipePadDiagnostics.log(
            "ps-parse lines=\(lines.count) attachedRecords=\(records.count) foregroundRecords=\(foregroundRecords.count) activeRecords=\(activeRecords.count) candidateCount=\(result.count)"
        )
        return Snapshot(
            processNames: result,
            processIDs: Set(activeRecords.map(\.pid)),
            attachedProcesses: records.map {
                .init(pid: $0.pid, processNames: SwipePadProcessNameExtractor.executableNames(comm: $0.comm, args: $0.args))
            },
            truncated: truncated,
            complete: !truncated && !lines.isEmpty && parsed.count == lines.count,
            shellInvocations: activeRecords.reduce(into: [:]) { result, record in
                if let interactive = SwipePadProcessNameExtractor.shellIsInteractive(comm: record.comm, args: record.args) {
                    result[record.pid] = interactive
                }
            }
        )
    }

    private static func parseRecord(_ line: Substring) -> ProcessRecord? {
        let fields = line.split(
            maxSplits: 5,
            omittingEmptySubsequences: true
        ) { char in
            char == " " || char == "\t"
        }

        guard fields.count >= 5,
              let pid = Int(fields[0]),
              let ppid = Int(fields[1])
        else { return nil }

        return ProcessRecord(
            pid: pid,
            ppid: ppid,
            stat: String(fields[2]),
            tty: String(fields[3]),
            comm: String(fields[4]),
            args: fields.count >= 6 ? String(fields[5]) : ""
        )
    }

    private static func compareRecords(_ lhs: ProcessRecord, _ rhs: ProcessRecord) -> Bool {
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        return lhs.pid > rhs.pid
    }

    private static func candidateNames(for record: ProcessRecord) -> [String] {
        SwipePadProcessNameExtractor.candidateNames(
            comm: record.comm,
            args: record.args
        )
    }

    private struct ProcessRecord: Equatable {
        let pid: Int
        let ppid: Int
        let stat: String
        let tty: String
        let comm: String
        let args: String

        var isForeground: Bool {
            stat.contains("+")
        }

        var hasDetachedTTY: Bool {
            tty == "?" || tty == "??" || tty == "-"
        }

        var score: Int {
            (isForeground ? 1000 : 0) + pid
        }
    }
}

enum SwipePadProcessNameExtractor {
    static func candidateNames(comm: String, args: String) -> [String] {
        var names: [String] = []
        if let comm = normalizedProcessName(comm, allowLeadingDash: true) {
            names.append(comm)
        }
        for (index, token) in argumentTokens(args).enumerated() {
            if let name = normalizedProcessName(
                token,
                allowLeadingDash: index == 0
            ) {
                names.append(name)
            }
        }
        return deduplicated(names)
    }

    /// The names a process runs as: its `comm`, `argv[0]` and, under a script
    /// interpreter, the script it runs. Later arguments (a prompt that says
    /// "claude") never name the executable.
    static func executableNames(comm: String, args: String) -> [String] {
        var names: [String] = []
        if let comm = normalizedProcessName(comm, allowLeadingDash: true) { names.append(comm) }
        let tokens = argumentTokens(args)
        if let first = tokens.first, let program = normalizedProcessName(first, allowLeadingDash: true) {
            names.append(program)
        }
        let interpreters: Set<String> = ["node", "nodejs", "bun", "deno", "python", "python3"]
        if names.contains(where: { interpreters.contains($0) || ($0.hasPrefix("python3.") && $0.dropFirst(8).allSatisfy(\.isNumber)) }),
           let script = tokens.dropFirst().first(where: { !$0.hasPrefix("-") }),
           let name = normalizedProcessName(script) {
            names.append(name)
            for suffix in [".js", ".mjs", ".cjs", ".py"] where name.hasSuffix(suffix) && name.count > suffix.count {
                names.append(String(name.dropLast(suffix.count)))
            }
        }
        return deduplicated(names)
    }

    /// nil unless the process is a shell; then whether it sits at a prompt
    /// rather than running a script or a `-c` command. Unreadable arguments
    /// leave it nil.
    static func shellIsInteractive(comm: String, args: String) -> Bool? {
        let tokens = argumentTokens(args)
        guard let first = tokens.first else { return nil }
        let names = [comm, first]
        guard names.contains(where: {
            AgentIntegrationForegroundClassifier.isSupportedShell($0)
                || AgentIntegrationForegroundClassifier.isUnsupportedShell($0)
        }) else { return nil }
        return AgentIntegrationForegroundClassifier.isInteractiveShellInvocation(arguments: Array(tokens.dropFirst()))
    }

    static func processNames(fromCommandLine commandLine: String) -> [String] {
        let names = argumentTokens(commandLine).compactMap {
            normalizedProcessName($0, allowLeadingDash: false)
        }
        return deduplicated(names)
    }

    private static func deduplicated(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for name in names where seen.insert(name).inserted {
            result.append(name)
        }
        return result
    }

    private static func argumentTokens(_ args: String) -> [String] {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        for char in trimmed {
            if escaping {
                current.append(char)
                escaping = false
                continue
            }
            if char == "\\" {
                escaping = true
                continue
            }
            if let activeQuote = quote {
                if char == activeQuote {
                    quote = nil
                } else {
                    current.append(char)
                }
                continue
            }
            if char == "'" || char == "\"" {
                quote = char
                continue
            }
            if char == " " || char == "\t" {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                continue
            }
            current.append(char)
        }
        if escaping { current.append("\\") }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func normalizedProcessName(
        _ raw: String,
        allowLeadingDash: Bool = false
    ) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("-") {
            guard allowLeadingDash else { return nil }
            value.removeFirst()
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        guard !value.isEmpty else { return nil }
        guard !value.hasPrefix("-") else { return nil }
        guard !(value.hasPrefix("[") && value.hasSuffix("]")) else { return nil }

        let basename = value.split(separator: "/").last.map(String.init) ?? value
        let normalized = basename
            .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard !normalized.isEmpty,
              normalized != "command",
              normalized != "comm"
        else { return nil }

        return normalized
    }
}

@MainActor
@Observable
final class SwipePadShellIntegrationTracker {
    private(set) var processNames: [String] = []
    private(set) var diagnosticSummary = "no shell-integration events"
    private var parser = OSCParser()

    func feed(_ bytes: ArraySlice<UInt8>) {
        for payload in parser.feed(bytes) {
            handle(payload)
        }
    }

    private func handle(_ payload: String) {
        if payload.hasPrefix("633;") {
            diagnosticSummary = "last OSC 633 bytes=\(payload.utf8.count)"
            SwipePadDiagnostics.log("shell-osc family=633 bytes=\(payload.utf8.count)")
            handleVSCode(payload)
        } else if payload.hasPrefix("133;") {
            diagnosticSummary = "last OSC 133 bytes=\(payload.utf8.count)"
            SwipePadDiagnostics.log("shell-osc family=133 bytes=\(payload.utf8.count)")
            handleFinalTerm(payload)
        } else if payload.hasPrefix("1337;") {
            diagnosticSummary = "last OSC 1337 bytes=\(payload.utf8.count)"
            SwipePadDiagnostics.log("shell-osc family=1337 bytes=\(payload.utf8.count)")
            handleITermExtension(payload)
        } else if payload.hasPrefix("0;") || payload.hasPrefix("1;") || payload.hasPrefix("2;") || payload.hasPrefix("7;") {
            diagnosticSummary = "last non-command OSC bytes=\(payload.utf8.count)"
            SwipePadDiagnostics.log("shell-osc ignored bytes=\(payload.utf8.count)")
        }
    }

    private func handleVSCode(_ payload: String) {
        if payload == "633;D" || payload.hasPrefix("633;D;") {
            clear(source: "OSC 633 D")
            return
        }

        let prefix = "633;E;"
        guard payload.hasPrefix(prefix) else { return }
        let rest = String(payload.dropFirst(prefix.count))
        let encodedCommand = rest.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? ""
        let commandLine = Self.decodeVSCodeCommandLine(encodedCommand)
        SwipePadDiagnostics.log("shell-vscode commandLineBytes=\(commandLine.utf8.count)")
        update(commandLine: commandLine, source: "OSC 633 E")
    }

    private func handleFinalTerm(_ payload: String) {
        if payload == "133;D" || payload.hasPrefix("133;D;") {
            clear(source: "OSC 133 D")
            return
        }

        guard payload == "133;C" || payload.hasPrefix("133;C;") else { return }
        for field in payload.split(separator: ";", omittingEmptySubsequences: false).dropFirst(2) {
            let prefix = "cmdline_url="
            guard field.hasPrefix(prefix) else { continue }
            let encoded = String(field.dropFirst(prefix.count))
            let commandLine = encoded.removingPercentEncoding ?? encoded
            SwipePadDiagnostics.log("shell-finalterm commandLineBytes=\(commandLine.utf8.count)")
            update(
                commandLine: commandLine,
                source: "OSC 133 C"
            )
            return
        }
    }

    private func handleITermExtension(_ payload: String) {
        let prefix = "1337;SetUserVar="
        guard payload.hasPrefix(prefix) else { return }
        let rest = String(payload.dropFirst(prefix.count))
        guard let separator = rest.firstIndex(of: "=") else { return }

        let key = String(rest[..<separator])
        guard Self.isProgramUserVar(key) else { return }

        let encodedValue = String(rest[rest.index(after: separator)...])
        guard let data = Data(base64Encoded: encodedValue) else { return }
        let commandLine = String(decoding: data, as: UTF8.self)
        SwipePadDiagnostics.log("shell-uservar key=\(key) commandLineBytes=\(commandLine.utf8.count)")
        update(
            commandLine: commandLine,
            source: "OSC 1337 \(key)"
        )
    }

    private func update(commandLine: String, source: String) {
        let names = SwipePadProcessNameExtractor.processNames(fromCommandLine: commandLine)
        if names.isEmpty {
            clear(source: source)
            return
        }
        processNames = names
        diagnosticSummary = "\(source) commandLineBytes=\(commandLine.utf8.count) candidateCount=\(names.count)"
        SwipePadDiagnostics.log("shell-update source='\(source)' candidateCount=\(names.count)")
    }

    private func clear(source: String) {
        let hadProcessNames = !processNames.isEmpty
        processNames = []
        diagnosticSummary = "\(source) cleared"
        if hadProcessNames {
            SwipePadDiagnostics.log("shell-clear source='\(source)'")
        } else {
            SwipePadDiagnostics.log("shell-clear source='\(source)' already-empty")
        }
    }

    private static func isProgramUserVar(_ key: String) -> Bool {
        switch key.uppercased() {
        case "WEZTERM_PROG", "WAKTERM_PROG", "TESSERA_PROG":
            return true
        default:
            return false
        }
    }

    private static func decodeVSCodeCommandLine(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        var decoded: [UInt8] = []
        var index = 0

        while index < bytes.count {
            let byte = bytes[index]
            guard byte == 0x5C else {
                decoded.append(byte)
                index += 1
                continue
            }

            if index + 1 < bytes.count, bytes[index + 1] == 0x5C {
                decoded.append(0x5C)
                index += 2
                continue
            }

            if index + 3 < bytes.count,
               bytes[index + 1] == 0x78,
               let high = hexValue(bytes[index + 2]),
               let low = hexValue(bytes[index + 3]) {
                decoded.append((high << 4) | low)
                index += 4
                continue
            }

            decoded.append(byte)
            index += 1
        }

        return String(decoding: decoded, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    private struct OSCParser {
        private enum State {
            case ground
            case escape
            case osc
            case oscEscape
        }

        private var state: State = .ground
        private var buffer: [UInt8] = []
        private let maxPayloadLength = 16 * 1024

        mutating func feed(_ bytes: ArraySlice<UInt8>) -> [String] {
            var payloads: [String] = []

            for byte in bytes {
                switch state {
                case .ground:
                    if byte == 0x1B { state = .escape }
                case .escape:
                    if byte == 0x5D {
                        buffer.removeAll(keepingCapacity: true)
                        state = .osc
                    } else {
                        state = byte == 0x1B ? .escape : .ground
                    }
                case .osc:
                    if byte == 0x07 {
                        payloads.append(String(decoding: buffer, as: UTF8.self))
                        buffer.removeAll(keepingCapacity: true)
                        state = .ground
                    } else if byte == 0x1B {
                        state = .oscEscape
                    } else {
                        append(byte)
                    }
                case .oscEscape:
                    if byte == 0x5C {
                        payloads.append(String(decoding: buffer, as: UTF8.self))
                        buffer.removeAll(keepingCapacity: true)
                        state = .ground
                    } else {
                        append(0x1B)
                        append(byte)
                        state = .osc
                    }
                }
            }

            return payloads
        }

        private mutating func append(_ byte: UInt8) {
            guard buffer.count < maxPayloadLength else {
                buffer.removeAll(keepingCapacity: true)
                state = .ground
                return
            }
            buffer.append(byte)
        }
    }
}
