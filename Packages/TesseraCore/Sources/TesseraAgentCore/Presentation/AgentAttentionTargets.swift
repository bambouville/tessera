import Foundation

/// The kind of attention an agent thread is asking for. The terminal chrome's
/// attention chip, the jump list behind it, and the Agents navigation badges
/// all classify through here, so a count can never disagree with its rows.
public enum AgentAttentionKind: Int, Comparable, Sendable, CaseIterable {
    /// Blocked on the user. Listed first: it is the only kind that stops work.
    case needsInput = 0
    /// Completed away from the user's view and not yet seen.
    case finished = 1

    /// `nil` when the thread needs no attention. A thread that is waiting for
    /// input is never also counted as finished.
    public init?(_ summary: AgentThreadSummary) {
        if summary.attention == .needsYou || summary.status == .waitingForInput {
            self = .needsInput
        } else if summary.attention == .unreadCompletion {
            self = .finished
        } else {
            return nil
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct AgentAttentionCounts: Equatable, Sendable {
    public var needsInput: Int
    public var finished: Int

    public init(needsInput: Int = 0, finished: Int = 0) {
        self.needsInput = needsInput
        self.finished = finished
    }

    public init(threads: [AgentThreadSummary]) {
        self.init()
        for thread in threads {
            switch AgentAttentionKind(thread) {
            case .needsInput: needsInput += 1
            case .finished: finished += 1
            case nil: break
            }
        }
    }

    public var total: Int { needsInput + finished }
}

/// Where one attention row can take the user.
public enum AgentAttentionDestination: Equatable, Sendable {
    /// The exact terminal the agent runs in is still live: its tmux pane, or
    /// the single foreground program of a raw SSH/mosh session. Platforms
    /// re-prove this binding against the live terminal before moving focus.
    case terminal(AgentTerminalBinding)
    /// No live terminal proves where the agent is any more: its session is
    /// disconnected, the pane closed, or the thread is known only from
    /// history. The thread can still be reviewed in Agent Center. Nothing may
    /// start a connection to reach it.
    case agentCenter
}

public struct AgentAttentionEntry: Equatable, Sendable, Identifiable {
    public let threadID: AgentThreadID
    public let kind: AgentAttentionKind
    public let title: String
    public let providerName: String
    public let hostDisplayLabel: String
    /// The binding Core last knew, for a location label ("window 3 · pane
    /// %21"). Display only: it may be stale, and only `destination` routes.
    public let lastKnownBinding: AgentTerminalBinding?
    public let destination: AgentAttentionDestination

    public var id: AgentThreadID { threadID }

    public var terminalBinding: AgentTerminalBinding? {
        if case .terminal(let binding) = destination { return binding }
        return nil
    }

    public init(
        threadID: AgentThreadID,
        kind: AgentAttentionKind,
        title: String,
        providerName: String,
        hostDisplayLabel: String,
        lastKnownBinding: AgentTerminalBinding?,
        destination: AgentAttentionDestination
    ) {
        self.threadID = threadID
        self.kind = kind
        self.title = title
        self.providerName = providerName
        self.hostDisplayLabel = hostDisplayLabel
        self.lastKnownBinding = lastKnownBinding
        self.destination = destination
    }
}

/// Builds the attention chip's jump list: every thread that needs input or
/// finished unseen, needs-input first, newest first within a kind, each with
/// the one place a tap can take the user.
///
/// Visiting the agent's terminal is what marks a completion seen; opening the
/// list does not. The platform supplies the two facts Core cannot know: the
/// thread's current binding and whether that binding is still backed by a
/// live, registered terminal route.
public enum AgentAttentionTargets {
    public static func entries(
        threads: [AgentThreadSummary],
        binding: (AgentThreadID) -> AgentTerminalBinding?,
        isLive: (AgentThreadID, AgentTerminalBinding) -> Bool
    ) -> [AgentAttentionEntry] {
        let ranked: [(summary: AgentThreadSummary, kind: AgentAttentionKind)] = threads.compactMap { summary in
            AgentAttentionKind(summary).map { (summary, $0) }
        }
        return ranked.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            let lhsActivity = lhs.summary.lastActivity ?? .distantPast
            let rhsActivity = rhs.summary.lastActivity ?? .distantPast
            if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
            if lhs.summary.lastActivitySequence != rhs.summary.lastActivitySequence {
                return lhs.summary.lastActivitySequence > rhs.summary.lastActivitySequence
            }
            return stableKey(lhs.summary.id) < stableKey(rhs.summary.id)
        }.map { summary, kind in
            let known = binding(summary.id)
            // Opening a pane re-proves the agent's process in it. A binding
            // observed without a process ID can never pass that proof, so it
            // is reviewable only, never offered as a jump that must fail.
            let destination: AgentAttentionDestination = if let known, known.agentPID != nil, isLive(summary.id, known) {
                .terminal(known)
            } else {
                .agentCenter
            }
            return AgentAttentionEntry(
                threadID: summary.id,
                kind: kind,
                title: summary.title,
                providerName: summary.providerName,
                hostDisplayLabel: summary.hostDisplayLabel,
                lastKnownBinding: known,
                destination: destination
            )
        }
    }

    private static func stableKey(_ id: AgentThreadID) -> String {
        "\(id.hostID.uuidString)\u{1F}\(id.providerID.rawValue)\u{1F}\(id.providerSessionID)"
    }
}


/// Transport-independent pane → thread chip policy. Platforms supply only an
/// exact, current, unambiguous route and the existing merged attention counts.
public enum PaneThreadChip {
    public struct Input: Codable, Sendable {
        public var enabled: Bool
        public var status: String?
        public var attention: String
        /// Canonical lifecycle activity only; transcript prose never enters here.
        public var lifecycleEvents: [String]
        public var programState: String?
        /// Existing merged attention for this terminal: waiting, failed, finished.
        public var ownTone: String?
        /// Retained for input ABI compatibility. Chip urgency now follows all
        /// displayed counts, including programs, so its sparkle and capsule agree.
        public var agentWaiting: Int?
        public var waiting: Int
        public var failed: Int
        public var finished: Int
        public var compact: Bool
        public var reduceMotion: Bool
        public var active: Bool

        public init(enabled: Bool = true, status: String? = nil, attention: String = "none", lifecycleEvents: [String] = [],
                    programState: String? = nil, ownTone: String? = nil,
                    agentWaiting: Int? = nil, waiting: Int = 0, failed: Int = 0, finished: Int = 0,
                    compact: Bool = false, reduceMotion: Bool = false, active: Bool = true) {
            self.enabled = enabled; self.status = status; self.attention = attention; self.lifecycleEvents = lifecycleEvents
            self.programState = programState; self.ownTone = ownTone
            self.agentWaiting = agentWaiting
            self.waiting = waiting; self.failed = failed; self.finished = finished
            self.compact = compact; self.reduceMotion = reduceMotion; self.active = active
        }
    }

    /// Static status marks retain the existing waiting → failed → finished order.
    public struct CountGlyph: Codable, Equatable, Sendable {
        public let kind: String
        public let count: Int
        public let tone: String
    }

    public struct Presentation: Codable, Equatable, Sendable {
        public let state: String?
        /// Most urgent own state or displayed count; working can breathe amber or red.
        public let glyphTone: String?
        public let countGlyphs: [CountGlyph]
        public let waiting: Int
        public let failed: Int
        public let finished: Int
        public let route: String
        public let breathes: Bool
        public let workingMark: Bool
        public var visible: Bool { route != "none" }
    }

    public static func project(_ input: Input) -> Presentation {
        var state: String?
        if input.enabled, let status = input.status {
            // Only an agent-owned root report is supplied by adapters. Live
            // work/input reports can advance a stale lifecycle observation;
            // retained results cannot override an agent already working again.
            let stateEvents: Set<String> = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                "PermissionRequest", "Stop", "StopFailure", "SessionEnd", "WrapperExit"]
            let lastEvent = input.lifecycleEvents.last(where: stateEvents.contains)
            if input.programState == "working" { state = "working" }
            else if input.programState == "blocked" { state = "needsYou" }
            else if lastEvent == "StopFailure" && status == "unavailable" { state = "failed" }
            else if lastEvent == "Stop" && (status == "idle" || status == "finished") && input.attention != "needsYou" { state = "finished" }
            else if input.attention == "needsYou" || status == "waitingForInput" { state = "needsYou" }
            else if status == "working" { state = "working" }
            else if input.programState == "error" { state = "failed" }
            else if input.programState == "done" || status == "finished" || input.attention == "unreadCompletion" { state = "finished" }
            else { state = "idle" }
        }
        let hasThread = state != nil
        let waiting = input.compact ? 0 : max(0, input.waiting - (hasThread && input.ownTone == "waiting" ? 1 : 0))
        let failed = input.compact ? 0 : max(0, input.failed - (hasThread && input.ownTone == "failed" ? 1 : 0))
        let finished = input.compact ? 0 : max(0, input.finished - (hasThread && input.ownTone == "finished" ? 1 : 0))
        let other = waiting + failed + finished > 0
        let glyphTone: String?
        if state == "needsYou" || waiting > 0 { glyphTone = "amber" }
        else if state == "failed" || failed > 0 { glyphTone = "red" }
        else if state == "working" || state == "finished" || finished > 0 { glyphTone = "green" }
        else { glyphTone = hasThread ? "neutral" : nil }
        let countGlyphs = [CountGlyph(kind: "waiting", count: waiting, tone: "amber"),
            CountGlyph(kind: "failed", count: failed, tone: "red"),
            CountGlyph(kind: "finished", count: finished, tone: "green")].filter { $0.count > 0 }
        return Presentation(state: state, glyphTone: glyphTone, countGlyphs: countGlyphs,
            waiting: waiting, failed: failed, finished: finished,
            route: other ? "list" : hasThread ? "thread" : "none",
            breathes: state == "working" && !input.reduceMotion && input.active,
            workingMark: state == "working" && input.reduceMotion)
    }
}
