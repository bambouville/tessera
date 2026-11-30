import SwiftUI
import UIKit
import TesseraCore
import TmuxControl
import TmuxControlCore
import PortForwarding

/// The session top bar's attention-chip list: agents and other programs that
/// need input, failed or finished away from the user's view. Each row offers
/// its own pane; an agent's row itself opens its thread in Agent Center, a
/// program's opens its pane. Opening the list acknowledges nothing; visiting
/// the pane does, so the unread model stays honest.
///
/// iPad list mode. Phones use the chip for their own pane only; other attention
/// stays in the switcher and the Sessions badge.
struct AgentAttentionPopover: View {
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    /// A tmux window as the top bar's own strip shows it: 1-based position
    /// (the ⌘N number) and name.
    struct WindowLabel: Equatable {
        let position: Int
        let name: String
    }

    /// An agent's merged state: Agent Center's verdict combined with the
    /// status the agent reports itself, plus its reported message.
    struct AgentStatus: Equatable {
        let attention: ProgramStatusAttention
        let message: String?
    }

    private enum Row: Identifiable {
        case agent(AgentAttentionEntry, AgentStatus)
        case program(ProgramAttentionItem)

        var id: String {
            switch self {
            case .agent(let entry, _): "agent|\(entry.threadID)"
            case .program(let item): "program|\(item.id)"
            }
        }

        var attention: ProgramStatusAttention {
            switch self {
            case .agent(_, let status): status.attention
            case .program(let item): item.attention
            }
        }
    }

    let thisPane: AgentCenterV2Coordinator.PaneThread?
    let onOpenThisPane: () -> Void
    let thisPaneState: String?
    let entries: [AgentAttentionEntry]
    let programItems: [ProgramAttentionItem]
    let T: DesignTokens
    /// Resolves a binding's window for the session this bar belongs to. Other
    /// sessions fall back to tmux's window id, as the legacy list did.
    let windowLabel: (AgentTerminalBinding) -> WindowLabel?
    /// Merges an agent's own report into its row; nil hides a stale row (the
    /// agent reports working again since Agent Center saw it finish).
    let agentStatus: (AgentAttentionEntry) -> AgentStatus?
    let onOpenPane: (AgentAttentionEntry) -> Void
    let onReview: (AgentAttentionEntry) -> Void
    let onOpenProgram: (ProgramAttentionItem) -> Void
    let onOpenAgentCenter: (() -> Void)?

    init(
        entries: [AgentAttentionEntry],
        programItems: [ProgramAttentionItem] = [],
        thisPane: AgentCenterV2Coordinator.PaneThread? = nil,
        onOpenThisPane: @escaping () -> Void = {},
        thisPaneState: String? = nil,
        T: DesignTokens,
        windowLabel: @escaping (AgentTerminalBinding) -> WindowLabel?,
        agentStatus: @escaping (AgentAttentionEntry) -> AgentStatus? = { entry in
            AgentStatus(attention: entry.kind == .needsInput ? .needsInput(nil) : .finished, message: nil)
        },
        onOpenPane: @escaping (AgentAttentionEntry) -> Void,
        onReview: @escaping (AgentAttentionEntry) -> Void,
        onOpenProgram: @escaping (ProgramAttentionItem) -> Void = { _ in },
        onOpenAgentCenter: (() -> Void)?
    ) {
        self.thisPane = thisPane
        self.onOpenThisPane = onOpenThisPane
        self.thisPaneState = thisPaneState
        self.entries = entries
        self.programItems = programItems
        self.T = T
        self.windowLabel = windowLabel
        self.agentStatus = agentStatus
        self.onOpenPane = onOpenPane
        self.onReview = onReview
        self.onOpenProgram = onOpenProgram
        self.onOpenAgentCenter = onOpenAgentCenter
    }

    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 64
    private static let rowSpacing: CGFloat = 6
    /// Beyond this many rows the list scrolls, so a busy fleet cannot grow the
    /// popover past a landscape iPad's usable height.
    private static let unscrolledRowLimit = 4

    /// Needs input, then failed, then finished; agents before programs of
    /// the same state, each in its source's order.
    private var allRows: [Row] {
        let agents = entries.compactMap { entry in agentStatus(entry).map { Row.agent(entry, $0) } }
        let rows = agents + programItems.map(Row.program)
        return rows.enumerated().sorted { lhs, rhs in
            let l = lhs.element.attention.tone, r = rhs.element.attention.tone
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    var body: some View {
        let rows = allRows
        VStack(alignment: .leading, spacing: 0) {
            Text("Needs Attention", comment: "Attention list title, for agents and other programs alike.")
                .font(Typography.ui(size: 13, weight: .semibold))
                .foregroundStyle(T.fg)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("agent-attention-popover")
                .padding(.bottom, 4)

            Text("Visiting a pane marks it checked", comment: "Attention list caption: how a finished or failed row goes away.")
                .font(Typography.ui(size: 10))
                .foregroundStyle(T.fgDim)
                .padding(.bottom, 12)

            if let thisPane {
                Text("This Pane")
                    .font(Typography.ui(size: 10, weight: .medium))
                    .foregroundStyle(T.fgDim)
                Button(action: onOpenThisPane) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: thisPane.title).foregroundStyle(T.fg)
                            Text(verbatim: [thisPane.provider, PaneThreadGlyph.words(thisPaneState ?? "idle"),
                                attentionWindowText(thisPane.binding)].compactMap { $0 }.joined(separator: " · "))
                                .foregroundStyle(T.fgMuted).lineLimit(1)
                        }
                        .font(Typography.ui(size: 11))
                        Spacer()
                        Label("Open Thread", systemImage: "chevron.right")
                            .font(Typography.ui(size: 10)).foregroundStyle(T.fgMuted)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent-attention-this-pane")
                Divider().padding(.vertical, 8)
            }
            if rows.isEmpty, thisPane == nil {
                Text("All caught up")
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgMuted)
                    .frame(minHeight: 44)
            } else if rows.count > Self.unscrolledRowLimit {
                // Popovers collapse greedy ScrollViews to zero, so the
                // scrolling list is sized explicitly.
                ScrollView { rowStack(rows).preventHiddenStatusBarScrollToTop() }
                    .frame(height: (rowHeight + Self.rowSpacing) * (CGFloat(Self.unscrolledRowLimit) + 0.5))
            } else {
                rowStack(rows)
            }

            if let onOpenAgentCenter {
                Rectangle()
                    .fill(T.border)
                    .frame(height: 0.5)
                    .padding(.top, 10)
                Button(action: onOpenAgentCenter) {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                        Text("Open Agent Center")
                            .font(Typography.ui(size: 11, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(T.fgMuted)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent-attention-open-agent-center")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, onOpenAgentCenter == nil ? 14 : 4)
        .frame(width: 380, alignment: .leading)
        .chromePresentationBackground((appearance?.chromeMaterial ?? .highestSupported), solidFill: T.chromeSolidBg)
        .presentationCornerRadius(13)
    }

    private func attentionWindowText(_ binding: AgentTerminalBinding) -> String? {
        guard let label = windowLabel(binding) else { return nil }
        return label.name.isEmpty ? String(localized: "Window \(label.position)")
            : String(localized: "Window \(label.position) “\(label.name)”")
    }

    private func rowStack(_ rows: [Row]) -> some View {
        VStack(spacing: Self.rowSpacing) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                switch row {
                case .agent(let entry, let status): agentRow(entry, status: status, index: index)
                case .program(let item): programRow(item, index: index)
                }
            }
        }
    }

    private func icon(_ attention: ProgramStatusAttention) -> String {
        switch attention {
        case .needsInput: "person.crop.circle.badge.exclamationmark"
        case .failed: "xmark.circle"
        case .finished: "checkmark.circle"
        }
    }

    /// The shared row body: icon, title (with the agent glyph), state line,
    /// optional message and location.
    private func rowLabel(
        title: String,
        isAgent: Bool,
        source: String?,
        attention: ProgramStatusAttention,
        message: String?,
        location: String,
        paneID: String?
    ) -> some View {
        let tint = attention.tone.color(T)
        return HStack(spacing: 10) {
            Image(systemName: icon(attention))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(T.fgMuted)
                .frame(width: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if isAgent {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(tint)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: title)
                        .font(Typography.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(T.fg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: 6) {
                    if let source, !source.isEmpty {
                        Text(verbatim: source)
                            .foregroundStyle(T.fgMuted)
                    }
                    Text(verbatim: ProgramStatusWords.attention(attention))
                        .foregroundStyle(tint)
                }
                .font(Typography.ui(size: 10, weight: .medium))
                .lineLimit(1)
                if let message, !message.isEmpty {
                    // Reported prose reads in the system face, like transcripts.
                    Text(verbatim: message)
                        .font(.system(size: 11))
                        .foregroundStyle(T.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // Two lines: a named window plus its pane rarely fit
                // beside the open-pane pill, and longer locales less so.
                Typography.uiText(location, size: 9, codeTokens: paneID.map { ["%" + $0] } ?? [])
                    .font(Typography.ui(size: 9))
                    .foregroundStyle(T.fgDim)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func openPaneButton(label: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Open Pane", systemImage: "terminal")
                .font(Typography.ui(size: 10, weight: .medium))
                .foregroundStyle(T.accent)
                .padding(.horizontal, 9)
                .frame(minHeight: 30)
                .background(T.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                // Visual pill stays compact; the hit frame is full pitch.
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func rowChrome(_ content: some View) -> some View {
        content
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(minHeight: rowHeight)
            .background(T.inputBgSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(T.border, lineWidth: 0.5))
    }

    private func agentRow(_ entry: AgentAttentionEntry, status: AgentStatus, index: Int) -> some View {
        let location = locationText(entry)
        return rowChrome(HStack(spacing: 8) {
            Button { onReview(entry) } label: {
                rowLabel(
                    title: entry.title,
                    isAgent: true,
                    source: entry.providerName,
                    attention: status.attention,
                    message: status.message,
                    location: location,
                    paneID: entry.lastKnownBinding?.paneID
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(
                localized: "\(entry.title), agent \(entry.providerName), \(ProgramStatusWords.attention(status.attention)), \(location)",
                comment: "Attention list row for VoiceOver. Arguments: agent title, provider name, state words, location."
            ))
            .accessibilityValue(Text(verbatim: status.message ?? ""))
            .accessibilityHint("Shows this agent in Agent Center")
            .accessibilityIdentifier("agent-attention-row-\(index)")

            if entry.terminalBinding != nil {
                openPaneButton(
                    label: String(
                        localized: "Open \(entry.title) on \(entry.hostDisplayLabel)",
                        comment: "Attention list: go to the terminal pane of an agent. Arguments: agent title, host name."
                    ),
                    identifier: "agent-attention-open-\(index)"
                ) { onOpenPane(entry) }
            } else {
                Text("Pane unavailable")
                    .font(Typography.ui(size: 9.5))
                    .foregroundStyle(T.fgFaint)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("agent-attention-unavailable-\(index)")
            }
        })
    }

    private func programRow(_ item: ProgramAttentionItem, index: Int) -> some View {
        let title = ProgramStatusWords.name(item.entry, windowName: item.location?.windowName)
        let location = programLocationText(item)
        let words = ProgramStatusWords.attention(item.attention)
        return rowChrome(HStack(spacing: 8) {
            Button { onOpenProgram(item) } label: {
                rowLabel(
                    title: title,
                    isAgent: item.hasAgent,
                    source: item.entry.title == nil ? nil : item.entry.app,
                    attention: item.attention,
                    message: item.entry.message,
                    location: location,
                    paneID: item.terminal.paneNumber.map(String.init)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(
                localized: "\(title), \(words), \(location)",
                comment: "Attention list row for a program, for VoiceOver. Arguments: program name, state words, location."
            ))
            .accessibilityValue(Text(verbatim: item.entry.message ?? ""))
            .accessibilityHint("Opens this pane")
            .accessibilityIdentifier("program-attention-row-\(index)")

            openPaneButton(
                label: String(
                    localized: "Open \(title) on \(item.hostLabel)",
                    comment: "Attention list: go to the terminal pane of a program. Arguments: program name, host name."
                ),
                identifier: "program-attention-open-\(index)"
            ) { onOpenProgram(item) }
        })
    }

    /// `host · window 2 “claude” · pane %21`, or `host · raw session`.
    private func programLocationText(_ item: ProgramAttentionItem) -> String {
        let host = item.hostLabel
        guard let pane = item.terminal.paneNumber else {
            return String(
                localized: "\(host) · raw session",
                comment: "Agent location when the session is not running under tmux"
            )
        }
        var parts = host.isEmpty ? [] : [host]
        if let location = item.location {
            parts.append(location.windowName.isEmpty
                ? String(localized: "Window \(location.windowPosition)", comment: "Agent location: tmux window number")
                : String(
                    localized: "Window \(location.windowPosition) “\(location.windowName)”",
                    comment: "Agent location: tmux window number and its name"
                ))
        }
        let identifier = "%" + String(pane)
        parts.append(String(localized: "Pane \(identifier)", comment: "Program or agent location: tmux pane identifier, including its percent prefix."))
        return parts.joined(separator: " · ")
    }

    /// `host · window 2 “claude” · pane %21`, or `host · raw session`. The
    /// window part uses the bar's own strip numbering when the agent is in
    /// this session.
    private func locationText(_ entry: AgentAttentionEntry) -> String {
        let host = entry.hostDisplayLabel
        guard let binding = entry.lastKnownBinding else { return host }
        guard binding.windowID != nil || binding.paneID != nil else {
            return String(
                localized: "\(host) · raw session",
                comment: "Agent location when the session is not running under tmux"
            )
        }
        var parts = host.isEmpty ? [] : [host]
        if let label = windowLabel(binding) {
            parts.append(label.name.isEmpty
                ? String(localized: "Window \(label.position)", comment: "Agent location: tmux window number")
                : String(
                    localized: "Window \(label.position) “\(label.name)”",
                    comment: "Agent location: tmux window number and its name"
                ))
        }
        // Without its position, a window shows nothing: tmux's window ID is no window number.
        // `%21` is tmux's own pane identifier syntax, not prose.
        if let paneID = binding.paneID {
            let identifier = "%" + paneID
            parts.append(String(localized: "Pane \(identifier)", comment: "Program or agent location: tmux pane identifier, including its percent prefix."))
        }
        return parts.joined(separator: " · ")
    }
}

#if DEBUG
/// Host-free harness for the attention chip (`TESSERA_AGENT_ATTENTION_HARNESS=1`;
/// add `TESSERA_AGENT_ATTENTION_AUTO_OPEN=1` to open the list). It mounts the
/// production iPad top bar over a real V2 coordinator fed by in-memory session
/// sources: a finished agent in this session's tmux window 3, one in a second
/// live raw-mosh session, and one whose session has disconnected. No transport
/// is opened; "open pane" only records what it would focus.
struct AgentAttentionHarnessView: View {
    private static let sessionID = UUID(uuidString: "A77E0000-0000-4000-8000-0000000000A1")!
    private static let rawSessionID = UUID(uuidString: "A77E0000-0000-4000-8000-0000000000A2")!
    private static let droppedSessionID = UUID(uuidString: "A77E0000-0000-4000-8000-0000000000A3")!
    private static let failedSessionID = UUID(uuidString: "A77E0000-0000-4000-8000-0000000000A4")!

    @State private var appearance: AppearancePreferences
    @State private var agentCenterV2: AgentCenterV2Coordinator
    @State private var programStatusCenter = ProgramStatusCenter()
    @State private var registry = SessionRegistry()
    @State private var palette = CommandPalette()
    @State private var tmux: TmuxController
    @State private var commandSession = SessionTopBarHarnessSession()
    @State private var findController = FindController()
    @State private var phoneBarForwarder = PortForwarderManager()
    @State private var ready = false
    @State private var result = "none"
    @Environment(BellController.self) private var bellController
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    init() {
        let appearance = AppearancePreferences()
        appearance.mode = .dark
        appearance.agentCenterEnabled = true
        _appearance = State(initialValue: appearance)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-attention-harness-\(UUID().uuidString)")
        _agentCenterV2 = State(initialValue: AgentCenterV2Coordinator(
            metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json"))
        ))

        // @1 editor, @2 dashboard (%20/%21), @3 logs (%30 zoomed over %31),
        // hydrated through the controller's own command order.
        let controller = TmuxController(controlPath: .sideChannel)
        let server = TmuxHarnessServer(
            controller: controller,
            windows: [
                .init(
                    id: 1, name: "editor", layout: "595f,80x24,0,0,10",
                    panes: [
                        .init(id: 10, left: 0, top: 0, width: 80, height: 24, command: "zsh", title: "editor"),
                    ]
                ),
                .init(
                    id: 2, name: "dashboard", layout: "bb11,80x24,0,0{40x24,0,0,20,39x24,41,0,21}",
                    panes: [
                        .init(id: 20, left: 0, top: 0, width: 80, height: 24, command: "zsh", title: "dashboard-left"),
                        .init(id: 21, left: 0, top: 0, width: 80, height: 24, active: false, command: "zsh", title: "dashboard-right"),
                    ]
                ),
                .init(
                    id: 3, name: "logs", layout: "fb12,80x24,0,0{40x24,0,0,30,39x24,41,0,31}",
                    visibleLayout: "5960,80x24,0,0,30", zoomed: true,
                    panes: [
                        .init(id: 30, left: 0, top: 0, width: 80, height: 24, command: "zsh", title: "logs-top"),
                        .init(id: 31, left: 0, top: 0, width: 80, height: 24, active: false, command: "zsh", title: "logs-bottom"),
                    ]
                ),
            ],
            activeWindowID: 1,
            version: "3.5a"
        )
        server.attach()
        // `TESSERA_PROGRAM_STATUS_HARNESS=1`: programs report too, beside
        // the agent in %30. "deploy prod" is the title, base64 as on the wire.
        if ProcessInfo.processInfo.environment["TESSERA_PROGRAM_STATUS_HARNESS"] == "1" {
            ProgramStatusHarnessReports.ingest(into: controller, [
                (31, "state=blocked:kind=permission:app=deploy:title=ZGVwbG95IHByb2Q="),
                (20, "state=error:app=cargo"),
                (21, "state=done:app=pytest"),
                (10, "state=working:app=vim:progress=42"),
            ])
        }
        let manager = PortForwarderManager()
        if let fixture = ProcessInfo.processInfo.environment["TESSERA_SESSION_BAR_TUNNELS"], fixture != "0" {
            let count = Int(fixture) ?? 1
            for index in 0..<count {
                let forwarder = PortForwarder(rule: .localForward(localPort: UInt16(8080 + index), remotePort: 8080))
                forwarder.harnessForceState(fixture == "unconfirmed" ? .listening : .active(connectionCount: 1))
                forwarder.harnessServiceProbe = { _ in fixture == "unconfirmed" ? .notServing : .serving }
                manager.harnessInsert(forwarder)
            }
        }
        _phoneBarForwarder = State(initialValue: manager)
        _tmux = State(initialValue: controller)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                if ready {
                    SessionTopBar(
                        state: .connected,
                        host: Host(name: "mac mini", address: "mac-mini.local", autoTmux: true, launchMode: .autoTmux),
                        sessionID: Self.sessionID,
                        sessionIsActive: true,
                        tmux: tmux,
                        sessionCommands: commandSession.sessionCommands(tmux: tmux),
                        tmuxIsDegraded: false,
                        connectionStatus: .ssh(state: .connected),
                        onToggleSidebar: {},
                        sidebarVisible: false,
                        onBack: {},
                        onDisconnect: { result = "disconnect" },
                        findController: findController,
                        filesPanelOpen: false,
                        onToggleFiles: {},
                        bellController: bellController,
                        forwarderManager: phoneBarForwarder,
                        T: DesignTokens.make(mode: .dark, accent: .blue),
                        onOpenAgentCenter: { result = "agent-center" },
                        continuityActions: ProcessInfo.processInfo.environment["TESSERA_SESSION_BAR_HARNESS"] == "1"
                            ? SessionContinuityActions(continueSession: { result = "continue" }, setUpAndContinue: { result = "setup" }) : nil
                    )
                    .frame(height: SessionTopBar.reservedHeight(
                        pillHeight: appearance.topBarHeight,
                        compact: CompactLayout.isPhone(horizontalSizeClass)
                    ))
                }
                Text(verbatim: "attention harness · \(result)")
                    .font(Typography.ui(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .padding(.top, 28)
                    .accessibilityLabel(Text(verbatim: "Attention harness result"))
                    .accessibilityValue(result)
                    .accessibilityIdentifier("agent-attention-harness-result")
                Spacer()
            }
            // `TESSERA_AGENT_ATTENTION_AUTO_OPEN=palette`: the iPhone switcher.
            if palette.isOpen {
                CommandPaletteView(palette: palette) { _ in }
                    .zIndex(20)
            }
        }
        .environment(appearance)
        .environment(agentCenterV2)
        .environment(programStatusCenter)
        .environment(registry)
        .environment(palette)
        .statusBarHidden(true)
        .task { await populate() }
    }

    private func populate() async {
        let coordinator = agentCenterV2
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.onOpenExactTerminal = { binding in
            result = "pane session=\(binding.liveSessionID.uuidString.suffix(2)) window=\(binding.windowID ?? "raw") pane=\(binding.paneID ?? "raw")"
        }
        coordinator.onRevealThread = { _ in result = "review" }
        let env = ProcessInfo.processInfo.environment
        if let state = env["TESSERA_PANE_THREAD_STATE"] {
            if state != "shell" {
                _ = Self.register(coordinator, sessionID: Self.sessionID, host: "mac mini", windowID: 1, paneID: 10, state: state)
            }
            let others = env["TESSERA_PANE_THREAD_OTHERS"] ?? ""
            let hasWaiting = ["1", "waiting", "mixed"].contains(others)
            if hasWaiting {
                _ = Self.register(coordinator, sessionID: Self.rawSessionID, host: "linux box", windowID: nil, paneID: nil, state: "needsYou")
            }
            if others == "mixed" || others == "finished" {
                _ = Self.register(coordinator, sessionID: Self.droppedSessionID, host: "finished box", windowID: nil, paneID: nil, state: "finished")
            }
            if others == "mixed" || others == "failed" {
                _ = Self.register(coordinator, sessionID: Self.failedSessionID, host: "failed box", windowID: nil, paneID: nil, state: "failed")
                let failed = TmuxController(controlPath: .inline)
                failed.programStatusEnabled = true
                failed.feedTerminal = { _ in }
                failed.ingest(Array("\u{1B}]7501;state=error:app=codex\u{7}".utf8))
                programStatusCenter.publish(sessionID: Self.failedSessionID,
                    state: .init(hostLabel: "failed box", snapshot: failed.programStatus, locations: [:]), acknowledge: { _, _ in })
            }
            var attempts = 0
            while attempts < 150 {
                let own = coordinator.paneThread(sessionID: Self.sessionID, paneID: 10)
                let ownReady = state == "shell" ? own == nil
                    : state == "working" ? own?.status == .working
                    : state == "needsYou" ? own?.status == .waitingForInput
                    : state == "idle" ? own?.status == .idle
                    : state == "failed" ? own?.status == .unavailable && own?.lifecycleEvents.last == "StopFailure"
                    : own?.attention == .unreadCompletion
                let other = coordinator.paneThread(sessionID: Self.rawSessionID, paneID: nil)
                let finishedReady = others != "mixed" && others != "finished" ||
                    coordinator.paneThread(sessionID: Self.droppedSessionID, paneID: nil)?.attention == .unreadCompletion
                let failedReady = others != "mixed" && others != "failed" ||
                    coordinator.paneThread(sessionID: Self.failedSessionID, paneID: nil)?.status == .unavailable
                if ownReady && (!hasWaiting || other?.status == .waitingForInput) && finishedReady && failedReady { break }
                attempts += 1; try? await Task.sleep(for: .milliseconds(40))
            }
        } else {
            _ = Self.register(coordinator, sessionID: Self.sessionID, host: "mac mini", windowID: 3, paneID: 30)
            _ = Self.register(coordinator, sessionID: Self.rawSessionID, host: "linux box", windowID: nil, paneID: nil)
            let dropped = Self.register(coordinator, sessionID: Self.droppedSessionID, host: "windows", windowID: 1, paneID: 4)
            var attempts = 0
            while coordinator.attentionEntries().filter({ $0.terminalBinding != nil }).count < 3, attempts < 150 {
                attempts += 1; try? await Task.sleep(for: .milliseconds(40))
            }
            coordinator.unregisterSessionSource(sessionID: Self.droppedSessionID, registrationID: dropped)
        }
        programStatusCenter.publish(sessionID: Self.sessionID, hostLabel: "mac mini", tmux: tmux)
        ready = true
    }

    /// Registers one in-memory session whose only agent has just finished.
    private static func register(
        _ coordinator: AgentCenterV2Coordinator,
        sessionID: UUID,
        host: String,
        windowID: Int?,
        paneID: Int?,
        state: String = "finished"
    ) -> UUID {
        let registrationID = UUID()
        let hostID = UUID()
        // Core keeps a Codex PermissionRequest working (guardian approval may
        // answer it); Claude's means the person must act.
        let provider = state == "needsYou" ? "claude" : "codex"
        let event = AgentLifecycleEvent(
            version: 9, provider: provider,
            event: state == "working" ? "UserPromptSubmit" : state == "needsYou" ? "PermissionRequest" : state == "idle" ? "SessionStart" : state == "failed" ? "StopFailure" : "Stop",
            state: state == "working" ? .working : state == "needsYou" ? .waitingForInput : state == "failed" ? .unavailable : .idle,
            reason: state == "finished" || state == "failed" ? "turn-stopped" : "harness",
            timestampNanoseconds: 100, providerSessionID: "harness-\(host)", turnID: "turn",
            notificationType: "", permissionMode: "", agentPID: 42, transcriptRef: "c2Vzc2lvbg"
        )
        let location = AgentLocation(
            sessionID: sessionID, hostName: host, transportLabel: paneID == nil ? "mosh" : "ssh+tmux",
            tmuxSessionName: paneID == nil ? nil : "harness", windowID: windowID,
            windowName: nil, paneID: paneID
        )
        let target = AgentProbeTarget(
            location: location, processNames: [provider], processIDs: [42], visibleText: "completed",
            lifecycleEvent: paneID == nil ? nil : event, bracketedPasteEnabled: false
        )
        let source = AgentSessionSource(
            registrationID: registrationID, sessionID: sessionID,
            discover: { .success([target]) }, observe: { _ in nil },
            inspect: { _ in target }, automaticallyProbeLifecycleIntegration: false,
            send: { _, _ in false }, jump: { _ in }
        )
        coordinator.registerSessionSource(source, hostID: hostID, hostDisplayLabel: host, profiles: { [.builtInCodexCLI, .builtInClaudeCode] })
        if paneID == nil {
            coordinator.scheduleSessionRefresh(sessionID: sessionID, lifecycle: event)
        }
        return registrationID
    }
}
#endif


/// Only this UIImageView's layer animates: no per-frame bar/body publications.
struct PaneThreadGlyph: UIViewRepresentable {
    let state: String
    let provider: String
    let T: DesignTokens
    let glyphTone: String?
    var breathes = false
    var workingMark = false
    /// The top-bar chip and count glyphs speak one combined label; a pane
    /// header glyph is its own VoiceOver element.
    var accessible = true
    var pointSize: CGFloat = 14

    static func toneColor(_ tone: String?, _ T: DesignTokens) -> Color {
        switch tone {
        case "green": T.green
        case "amber": T.amber
        case "red": T.red
        default: T.fgMuted
        }
    }

    static func countSummary(_ glyphs: [PaneThreadChip.CountGlyph]) -> String {
        glyphs.map { glyph in
            switch glyph.kind {
            case "waiting": String(localized: "\(glyph.count) waiting")
            case "failed": String(localized: "\(glyph.count) failed")
            default: String(localized: "\(glyph.count) finished")
            }
        }.joined(separator: ", ")
    }

    static func words(_ state: String) -> String {
        switch state {
        case "working": String(localized: "Working")
        case "finished": String(localized: "Finished")
        case "needsYou": String(localized: "Needs you")
        case "failed": String(localized: "Failed")
        default: String(localized: "Idle")
        }
    }

    func makeUIView(context: Context) -> PaneThreadGlyphView {
        let view = PaneThreadGlyphView(frame: .zero)
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "pane-thread-glyph"
        return view
    }

    func updateUIView(_ view: PaneThreadGlyphView, context: Context) {
        let image = view.image
        let dots = view.dots
        image.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        let color = UIColor(Self.toneColor(glyphTone, T))
        image.tintColor = color; dots.textColor = color; dots.isHidden = !workingMark
        view.isAccessibilityElement = accessible
        view.accessibilityLabel = accessible ? String(localized: "\(provider), \(Self.words(state))") : nil
        let shouldBreathe = breathes && !ContinuousMotion.isSuppressed
        view.setOpacityPulseEnabled(shouldBreathe)
        if !shouldBreathe { image.layer.opacity = 1 }
    }

    static func dismantleUIView(_ view: PaneThreadGlyphView, coordinator: ()) {
        view.setOpacityPulseEnabled(false)
    }
}


/// The image is centred on the slot, with a separate overlay below its centre.
/// Layout, including the image centre, never depends on the working state.
final class PaneThreadGlyphView: OpacityPulseView {
    let image: UIImageView
    let dots = UILabel()

    init(frame: CGRect) {
        let image = UIImageView(image: UIImage(systemName: "sparkles",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)))
        self.image = image
        super.init(frame: frame, pulseKey: "pane-working", pulseLayer: image.layer)
        image.tag = 1; image.contentMode = .center
        addSubview(image)
        dots.tag = 2; dots.text = "•••"
        dots.font = .systemFont(ofSize: 6, weight: .bold); dots.textAlignment = .center
        addSubview(dots)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
        dots.frame = CGRect(x: bounds.midX - 8, y: bounds.midY + 7, width: 16, height: 8)
    }
}

/// The bar has one identity sparkle, even when only other agents need attention.
struct PaneThreadChipGlyphs: View {
    let chip: PaneThreadChip.Presentation
    let provider: String
    let T: DesignTokens
    var scale: CGFloat = 1

    var body: some View {
        HStack(spacing: 5 * scale) {
            PaneThreadGlyph(state: chip.state ?? "idle", provider: provider, T: T,
                glyphTone: chip.glyphTone, breathes: chip.breathes, workingMark: chip.workingMark,
                accessible: false, pointSize: 14 * scale)
                .frame(width: 20 * scale, height: 20 * scale)
                .accessibilityHidden(true)
            if !chip.countGlyphs.isEmpty {
                PaneThreadCountGlyphs(glyphs: chip.countGlyphs, T: T, scale: scale)
            }
        }
    }
}

struct PaneThreadCountGlyphs: View {
    let glyphs: [PaneThreadChip.CountGlyph]
    let T: DesignTokens
    var scale: CGFloat = 1

    static func symbol(_ kind: String) -> String {
        switch kind {
        case "waiting": "exclamationmark"
        case "failed": "xmark"
        default: "checkmark"
        }
    }

    var body: some View {
        HStack(spacing: 6 * scale) {
            ForEach(glyphs, id: \.kind) { glyph in
                HStack(alignment: .firstTextBaseline, spacing: 3 * scale) {
                    Image(systemName: Self.symbol(glyph.kind))
                        .font(.system(size: 10 * scale, weight: .semibold))
                        .foregroundStyle(PaneThreadGlyph.toneColor(glyph.tone, T))
                    Text(verbatim: glyph.count.formatted())
                        .font(Typography.ui(size: 10 * scale, weight: .medium).monospacedDigit())
                        .foregroundStyle(T.fg)
                }
                .accessibilityIdentifier("pane-thread-count-\(glyph.kind)")
            }
        }
        // The chip supplies one localized, complete summary for VoiceOver.
        .accessibilityHidden(true)
    }
}

struct PaneThreadHeaderGlyph: View {
    let isFocused: Bool
    let thread: AgentCenterV2Coordinator.PaneThread
    let T: DesignTokens
    let sessionIsActive: Bool
    @Environment(ProgramStatusCenter.self) private var programs
    @Environment(AppPhase.self) private var appPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.paneThreadReduceMotionOverride) private var reduceMotionOverride

    var body: some View {
        let key: ProgramStatusTerminalKey = thread.binding.paneID.flatMap(Int.init).map { .pane(PaneId($0)) } ?? .raw
        let program = programs.terminal(sessionID: thread.binding.liveSessionID, key: key)?.entries.first {
            !$0.isHistorical && $0.idPath.isEmpty && $0.app == thread.threadID.providerID.rawValue
        }
        let chip = PaneThreadChip.project(.init(status: thread.status.coreName,
            attention: thread.attention.rawValue, lifecycleEvents: thread.lifecycleEvents,
            programState: program.flatMap { $0.isHistorical ? nil : $0.state.rawValue },
            reduceMotion: reduceMotionOverride ?? (reduceMotion || PaneThreadMotion.forcedReduce),
            active: sessionIsActive && appPhase.isActive))
        PaneThreadGlyph(state: chip.state ?? "idle", provider: thread.provider, T: T,
            glyphTone: chip.glyphTone, breathes: chip.breathes, workingMark: chip.workingMark)
            .paneThreadHoverHelp(provider: thread.provider, state: chip.state, focused: isFocused)
    }
}

extension EnvironmentValues {
    /// Overrides Reduce Motion for pane → thread glyphs (tests); the system
    /// `accessibilityReduceMotion` value itself is read-only.
    @Entry var paneThreadReduceMotionOverride: Bool? = nil
}
