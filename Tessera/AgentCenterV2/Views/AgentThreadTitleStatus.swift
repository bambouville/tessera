import SwiftUI
import TesseraCore
import TmuxControlCore

/// Display-only: the shared runtime already owns protocol parsing and thread state.
struct AgentThreadTitleStatus: Equatable {
    enum Word { case ready, working, needsInput, needsApproval, needsAnswer, signInNeeded, finished, failed, unavailable }
    enum Tone { case green, amber, red, muted }
    let word: Word
    let tone: Tone
    let progress: Int?
    /// Preserve working+attention for the amber dot, while the text says needs input.
    var workingWithAttention = false
    var dotStatus: String { word == .working || workingWithAttention ? "working" : "steady" }
    /// Retained only to render through the existing OSC vocabulary/percent formatter.
    private var program: ProgramStatusEntry? = nil

    var localizedWord: String {
        if let program { return ProgramStatusWords.state(program) }
        switch word {
        case .ready: return String(localized: "Ready")
        case .working: return String(localized: "Working")
        case .needsInput: return ProgramStatusWords.blocked(nil)
        case .needsApproval: return ProgramStatusWords.blocked(.permission)
        case .needsAnswer: return ProgramStatusWords.blocked(.question)
        case .signInNeeded: return ProgramStatusWords.blocked(.auth)
        case .finished: return String(localized: "Finished")
        case .failed: return String(localized: "Failed")
        case .unavailable: return String(localized: "Unavailable")
        }
    }

    var text: String {
        [localizedWord, program.flatMap(ProgramStatusWords.progress)].compactMap { $0 }.joined(separator: " ")
    }

    static func resolve(program: ProgramStatusEntry?, enabled: Bool,
                        status: TesseraCore.AgentStatus, attention: AgentAttention) -> Self {
        if enabled, let program, !program.isHistorical {
            let word: Word = switch program.state {
            case .idle: .ready
            case .working: .working
            case .blocked: switch program.kind {
                case .permission?: .needsApproval
                case .question?: .needsAnswer
                case .auth?: .signInNeeded
                case nil: .needsInput
                }
            case .done: .finished
            case .error: .failed
            }
            let tone: Tone = switch program.state {
            case .working, .done: .green
            case .blocked: .amber
            case .error: .red
            case .idle: .muted
            }
            return Self(word: word, tone: tone, progress: program.progress, program: program)
        }
        if attention == .needsYou || status == .waitingForInput {
            return Self(word: .needsInput, tone: .amber, progress: nil, workingWithAttention: status == .working)
        }
        switch status {
        case .working: return Self(word: .working, tone: .green, progress: nil)
        case .finished: return Self(word: .finished, tone: .green, progress: nil)
        case .idle: return Self(word: .ready, tone: .muted, progress: nil)
        case .unavailable: return Self(word: .unavailable, tone: .muted, progress: nil)
        case .waitingForInput: return Self(word: .needsInput, tone: .amber, progress: nil)
        }
    }

    /// The terminal's current record. `primaryEntry` can still name a historical
    /// root after a reconnect while a child reports fresh state; attention never
    /// comes from a historical record, so only that root fallback needs skipping.
    static func currentEntry(_ terminal: ProgramStatusTerminalSnapshot?) -> ProgramStatusEntry? {
        guard let terminal else { return nil }
        if let primary = terminal.primaryEntry, !primary.isHistorical { return primary }
        let current = terminal.entries.filter { !$0.isHistorical }
        return current.first { $0.idPath.isEmpty } ?? current.max { $0.updateToken < $1.updateToken }
    }

    /// Malformed tmux routes must never select the raw terminal's record.
    static func terminalKey(_ binding: AgentTerminalBinding) -> ProgramStatusTerminalKey? {
        switch binding.transport {
        case .ssh, .mosh: return .raw
        case .sshTmux, .moshTmux:
            guard let pane = binding.paneID else { return nil }
            let number = pane.hasPrefix("%") ? String(pane.dropFirst()) : pane
            guard !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(number), value >= 0 else { return nil }
            return .pane(PaneId(value))
        }
    }

    /// The dot keeps the thread rows' faint idle tone; the word stays muted text.
    func color(_ tokens: DesignTokens) -> Color {
        switch tone {
        case .green: tokens.green
        case .amber: tokens.amber
        case .red: tokens.red
        case .muted: tokens.fgFaint
        }
    }
}

/// Observation is deliberately confined to this small title/info child,
/// never the transcript's body. Queries have no acknowledgement side effects.
struct AgentThreadStatusTitle: View {
    enum Placement { case title, strip, laptop, metadata }
    let thread: AgentThreadSnapshot
    let placement: Placement
    /// Info normally names only the status, since the bar already names the thread.
    var announcesTitle = false
    @Environment(ProgramStatusCenter.self) private var programs: ProgramStatusCenter?
    @Environment(AgentCenterV2Coordinator.self) private var coordinator: AgentCenterV2Coordinator?
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if DEBUG
    @Environment(\.agentThreadTitleStatusFixture) private var fixtureStatus
    #endif

    var body: some View {
        let enabled = appearance?.programStatusEnabled == true
        let program = enabled ? coordinator?.threadProgramStatus(thread, programs: programs) : nil
        let resolved = AgentThreadTitleStatus.resolve(program: program, enabled: enabled,
            status: thread.summary.status, attention: thread.summary.attention)
        #if DEBUG
        let status = fixtureStatus ?? resolved
        #else
        let status = resolved
        #endif
        if placement == .strip {
            VStack(alignment: .leading, spacing: 3) {
                Text(thread.summary.title)
                    .foregroundStyle(T.fg)
                    .accessibilityLabel(titleAccessibilityLabel(status))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("agent-center-v2-title-status")
                    .chromeStripTitle()
                titleSubtitle(status).accessibilityHidden(true)
            }
        } else {
            Group {
                if placement == .title {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(thread.summary.title)
                            .tesseraSansScaled(size: 15, weight: .semibold)
                            .foregroundStyle(T.fg)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        titleSubtitle(status)
                    }
                } else {
                    HStack(spacing: 8) {
                        if placement == .laptop {
                            dot(status)
                            AgentLaptopTitle(title: Text(thread.summary.title), status: status.text)
                        }
                        HStack(spacing: 5) {
                            if placement != .laptop { dot(status) }
                            Text(verbatim: status.text)
                                .font(Typography.ui(size: placement == .metadata ? 9.5 : 11))
                                .foregroundStyle(T.fgMuted)
                        }
                        .accessibilityHidden(placement == .laptop)
                    }
                }
            }
            .accessibilityElement(children: placement == .laptop ? .contain : .ignore)
            .accessibilityLabel(placement == .laptop ? Text(verbatim: "")
                : placement == .metadata && !announcesTitle ? Text(verbatim: status.text) : titleAccessibilityLabel(status))
            .accessibilityIdentifier("agent-center-v2-title-status")
        }
    }

    private func titleAccessibilityLabel(_ status: AgentThreadTitleStatus) -> Text {
        Text(verbatim: "\(thread.summary.title), \(status.text)")
    }

    private func titleSubtitle(_ status: AgentThreadTitleStatus) -> some View {
        HStack(spacing: 5) {
            dot(status)
            Text(verbatim: subtitle(status))
                .tesseraSansScaled(size: 11).foregroundStyle(T.fgMuted)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        }
    }

    private func subtitle(_ status: AgentThreadTitleStatus) -> String {
        let provider = AgentActivitySummary.providerName(thread.summary.id.providerID, fallback: thread.summary.providerName)
        let waiting = [.needsInput, .needsApproval, .needsAnswer].contains(status.word)
        let state = waiting ? String(localized: "waiting for you") : status.text
        return "\(provider) · \(state)"
    }

    private func dot(_ status: AgentThreadTitleStatus) -> some View {
        AgentThreadStatusDot(color: status.color(T), status: status.dotStatus)
    }
}

#if DEBUG
private struct AgentThreadTitleStatusFixtureKey: EnvironmentKey {
    static let defaultValue: AgentThreadTitleStatus? = nil
}

extension EnvironmentValues {
    var agentThreadTitleStatusFixture: AgentThreadTitleStatus? {
        get { self[AgentThreadTitleStatusFixtureKey.self] }
        set { self[AgentThreadTitleStatusFixtureKey.self] = newValue }
    }
}
#endif

/// Visibility only: sending and interruption still use the existing guarded actions.
enum AgentThreadBarPolicy {
    static func showsComposer(_ thread: AgentThreadSnapshot) -> Bool {
        thread.summary.availability.actions && thread.binding?.capabilities.contains(.send) == true
    }
    static func canInterrupt(_ thread: AgentThreadSnapshot, program: ProgramStatusEntry? = nil, enabled: Bool = false) -> Bool {
        guard thread.summary.status == .working, thread.summary.availability.actions,
              thread.binding?.capabilities.contains(.interrupt) == true else { return false }
        // Use the header's current OSC report; disabled, missing and historical
        // reports leave lifecycle authority intact (including working+attention).
        guard enabled, let program, !program.isHistorical else { return true }
        return AgentThreadTitleStatus.resolve(program: program, enabled: enabled,
            status: thread.summary.status, attention: thread.summary.attention).word == .working
    }
    static func showsInterruptInMore(_ thread: AgentThreadSnapshot, composerVisible: Bool = true,
                                     program: ProgramStatusEntry? = nil, enabled: Bool = false) -> Bool {
        canInterrupt(thread, program: program, enabled: enabled) && (!showsComposer(thread) || !composerVisible)
    }
}

/// Shows Stop only while the header would say Working. Program status changes
/// on every OSC update in any session, so only this small view observes it,
/// never the composer around it (its text view re-renders are not free).
struct AgentInterruptGate<Content: View>: View {
    let thread: AgentThreadSnapshot
    @ViewBuilder let content: () -> Content
    @Environment(ProgramStatusCenter.self) private var programs: ProgramStatusCenter?
    @Environment(AgentCenterV2Coordinator.self) private var coordinator: AgentCenterV2Coordinator?
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?

    var body: some View {
        let enabled = appearance?.programStatusEnabled == true
        let program = enabled ? coordinator?.threadProgramStatus(thread, programs: programs) : nil
        if AgentThreadBarPolicy.canInterrupt(thread, program: program, enabled: enabled) { content() }
    }
}

/// Keep program observation in chrome, outside the transcript's layout body.
struct AgentThreadInterruptMenuItem: View {
    let thread: AgentThreadSnapshot
    let composerVisible: Bool
    let interrupt: () -> Void
    @Environment(ProgramStatusCenter.self) private var programs: ProgramStatusCenter?
    @Environment(AgentCenterV2Coordinator.self) private var coordinator: AgentCenterV2Coordinator?
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?

    var body: some View {
        let enabled = appearance?.programStatusEnabled == true
        let program = enabled ? coordinator?.threadProgramStatus(thread, programs: programs) : nil
        if AgentThreadBarPolicy.showsInterruptInMore(thread, composerVisible: composerVisible, program: program, enabled: enabled) {
            Divider()
            Button("Interrupt", systemImage: "stop.fill", role: .destructive, action: interrupt)
                .accessibilityIdentifier("agent-center-v2-interrupt")
        }
    }
}
