import SwiftUI
import SwiftData
import Observation
import TesseraCore
import TmuxControlCore

/// Floating navigation panel. Hosts and active sessions share a native List
/// on the existing material surface. Fixed 240pt wide; `ContentView`
/// shows or hides it (no rail/wide collapse variant).
struct SessionSidebar: View {
    /// Fixed width of the sidebar column. Shared with `ContentView` so the
    /// push-aside inset on non-terminal pages matches exactly.
    static let width: CGFloat = 240
    /// The Liquid Glass panel's gap from the screen edges, inside `width`.
    static let glassInset: CGFloat = 8
    static let glassCornerRadius: CGFloat = 26

    private var floatsAsGlass: Bool { appearance.chromeMaterial.resolved == .liquidGlass }

    @Query(sort: \PersistedHost.sortOrder) private var hosts: [PersistedHost]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(HostTerminalBackgroundStore.self) private var hostBackgrounds
    @Environment(ConnectionActivityStore.self) private var connectionActivity
    @Environment(AgentCenterV2Coordinator.self) private var agentCenterV2

    @Binding var activeSessions: [LiveSession]
    @Binding var selectedItem: SidebarItem?
    var onDisconnectSession: (LiveSession) -> Void
    var onNewHost: () -> Void = {}
    /// Hides the sidebar — backs the in-panel `sidebar.left` button (Apple's
    /// in-sidebar toggle). Reopen via the terminal top-bar `line.3.horizontal` button, or
    /// the floating reveal button on browse pages.
    var onCollapse: () -> Void = {}

    @Binding var settingsSection: SettingsSection?
    var artifactCount: Int
    var onOpenSettings: (() -> Void)?
    var onBackFromSettings: (() -> Void)?
    let alignsAgentCenterStrip: Bool
    let keepsNavigationAboveKeyboard: Bool

    @State private var activeExpanded = true
    @State private var hostsExpanded = true
    @State private var editMode: EditMode = .inactive
    @State private var deletingHost: PersistedHost?
    @State private var disconnectingSession: LiveSession?
    @State private var menuBackstop = SidebarMenuBackstop()

    init(
        activeSessions: Binding<[LiveSession]>,
        selectedItem: Binding<SidebarItem?>,
        onDisconnectSession: @escaping (LiveSession) -> Void,
        onNewHost: @escaping () -> Void = {},
        onCollapse: @escaping () -> Void = {},
        settingsSection: Binding<SettingsSection?> = .constant(nil),
        artifactCount: Int = 0,
        onOpenSettings: (() -> Void)? = nil,
        onBackFromSettings: (() -> Void)? = nil,
        alignsAgentCenterStrip: Bool = false,
        keepsNavigationAboveKeyboard: Bool = false
    ) {
        _activeSessions = activeSessions
        _selectedItem = selectedItem
        self.onDisconnectSession = onDisconnectSession
        self.onNewHost = onNewHost
        self.onCollapse = onCollapse
        _settingsSection = settingsSection
        self.artifactCount = artifactCount
        self.onOpenSettings = onOpenSettings
        self.onBackFromSettings = onBackFromSettings
        self.alignsAgentCenterStrip = alignsAgentCenterStrip
        self.keepsNavigationAboveKeyboard = keepsNavigationAboveKeyboard
    }

    var body: some View {
        #if DEBUG
        let _ = SidebarRenderLog.enabled ? Self._logChanges() : ()
        #endif
        sidebarPanel
            .confirmationDialog(
                "Delete \(deletingHost.map { $0.name.isEmpty ? $0.address : $0.name } ?? "")?",
                isPresented: Binding(get: { deletingHost != nil }, set: { if !$0 { deletingHost = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let host = deletingHost { delete(host) }
                    deletingHost = nil
                }
                Button("Cancel", role: .cancel) { deletingHost = nil }
            }
            .confirmationDialog(
                "Disconnect \(disconnectingSession?.hostName ?? "")?",
                isPresented: Binding(get: { disconnectingSession != nil }, set: { if !$0 { disconnectingSession = nil } }),
                titleVisibility: .visible
            ) {
                Button("Disconnect", role: .destructive) {
                    if let live = disconnectingSession { onDisconnectSession(live) }
                    disconnectingSession = nil
                }
                Button("Cancel", role: .cancel) { disconnectingSession = nil }
            }
            .onDisappear { menuBackstop.reset() }
            .stackBoundary()
    }

    private var sidebarPanel: some View {
        VStack(spacing: 0) {
            if selectedItem == .settings {
                settingsTitleBar
                SettingsCategoryList(selection: settingsSection ?? .appearance, isSidebar: true) {
                    settingsSection = $0
                }
            } else {
                titleBar
                sidebarList
                bottomNavigation
            }
        }
        .frame(width: Self.width - (floatsAsGlass ? Self.glassInset : 0))
        .frame(maxHeight: .infinity)
        // The backstop guards the host and session context menus. Settings has
        // none, and its rows must take trackpad clicks undisturbed.
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in menuBackstop.touchChanged(true) }
                .onEnded { _ in menuBackstop.touchChanged(false) },
            including: selectedItem == .settings ? .subviews : .all
        )
        .modifier(SidebarPanelSurface(backstop: menuBackstop))
        .padding(floatsAsGlass
            ? EdgeInsets(top: Self.glassInset, leading: Self.glassInset, bottom: Self.glassInset, trailing: 0)
            : EdgeInsets())
        .ignoresSafeArea(keepsNavigationAboveKeyboard ? .container : .all, edges: .bottom)
        .stackBoundary()
    }

    /// The brand bar: the logo and wordmark lead; New Host and the sidebar
    /// toggle share the trailing group. Settings lives in `bottomNavigation`.
    private var titleBar: some View {
        let alignment: VerticalAlignment = alignsAgentCenterStrip ? .chromeStripLine : .center
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: alignment, spacing: 0) {
                titleBarCenterline
                TesseraLogo(size: 18).padding(.trailing, 8)
                titleBarWordmark
                Spacer(minLength: alignsAgentCenterStrip ? 8 : 24)
                titleBarActions
            }
            .padding(.leading, 20)
            .padding(.trailing, 4)

            // Give the full wordmark its own row when Dynamic Type uses the
            // width normally occupied by the two adjacent touch targets.
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: alignment, spacing: 0) {
                    titleBarCenterline
                    titleBarWordmark
                }
                titleBarActions.frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 4)
        }
        .frame(minHeight: alignsAgentCenterStrip ? nil : 48)
    }

    @ViewBuilder
    private var titleBarCenterline: some View {
        if alignsAgentCenterStrip {
            ChromeStrip.Centerline(panelTopInset: floatsAsGlass ? Self.glassInset : 0)
        }
    }

    private var titleBarWordmark: some View {
        Group {
            if alignsAgentCenterStrip {
                wordmark.chromeStripTitle()
            } else {
                wordmark.font(Typography.code(size: ChromeStrip.titleSize))
            }
        }
        .fixedSize()
    }

    private var titleBarActions: some View {
        // Each glyph already has a 44 pt square target.
        HStack(spacing: 0) {
            SidebarIconButton(systemName: "plus", accessibilityLabel: "New Host", action: onNewHost)
            hideSidebarButton
        }
    }

    private var wordmark: some View {
        Text(verbatim: "Tessera")
            .foregroundStyle(T.fg)
            .accessibilityIdentifier("session-sidebar-wordmark")
    }

    private var settingsTitleBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                hideSidebarButton
                Button {
                    if let onBackFromSettings { onBackFromSettings() } else { selectedItem = nil }
                } label: {
                    Label { Text(verbatim: "Tessera") } icon: { Image(systemName: "chevron.left") }
                        .font(.body)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings-back-to-tessera")
                Spacer(minLength: 0)
            }
            Text("Settings")
                .font(.title.bold())
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 8)
        }
        .padding(.leading, 4)
        .padding(.bottom, 4)
    }

    /// `sidebar.left`, not a back chevron: the control hides the panel.
    private var hideSidebarButton: some View {
        SidebarIconButton(systemName: "sidebar.left", accessibilityLabel: "Hide Sidebar", action: onCollapse)
    }

    private var sidebarList: some View {
        List {
            if !activeSessions.isEmpty {
                activeSessionsSection
            }
            hostsSection
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, $editMode)
        .stackBoundary()
    }

    /// Agents, Artifacts and Settings, pinned under a hairline at the foot of
    /// the panel: they stay put while Active and Hosts scroll above them.
    private var bottomNavigation: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(T.sidebarBorder)
                .frame(height: 0.5)

            VStack(spacing: 2) {
                if appearance.agentCenterEnabled {
                    SidebarNavigationRow(
                        item: .agents,
                        systemName: "sparkles",
                        label: "Agents",
                        badges: AgentSidebarBadgeFactory.make(
                            waitingCount: agentCenterV2.attentionBadgeCounts.waiting,
                            justFinishedCount: agentCenterV2.attentionBadgeCounts.finished,
                            totalCount: agentCenterV2.attentionBadgeCounts.total
                        ),
                        isSelected: selectedItem == .agents
                    ) { selectedItem = .agents }
                    .onboardingAnchor(.agentsNav)
                }
                SidebarNavigationRow(
                    item: .artifacts,
                    systemName: "square.stack.3d.up",
                    label: "Artifacts",
                    count: artifactCount,
                    isSelected: selectedItem == .artifacts
                ) { selectedItem = .artifacts }
                .onboardingAnchor(.artifactsNav)

                SidebarNavigationRow(
                    item: .settings,
                    systemName: "gearshape",
                    label: "Settings",
                    isSelected: selectedItem == .settings
                ) {
                    if let onOpenSettings { onOpenSettings() } else { selectedItem = .settings }
                }
                .onboardingAnchor(.settingsNav)
            }
            .padding(.top, 8)
            // The panel ignores the bottom safe area (`sidebarPanel`), so this
            // keeps the last row clear of the iPad home indicator.
            .padding(.bottom, 14)
            .padding(.horizontal, 12)
        }
        .stackBoundary()
    }

    private var activeSessionsSection: some View {
        Section {
            if activeExpanded {
                ForEach(activeSessions) { live in
                    ActiveSessionRow(
                        live: live,
                        isSelected: selectedItem == .session(live.id),
                        action: { toggleSelection(.session(live.id)) },
                        onDisconnect: { disconnectingSession = live },
                        onMenuPresence: { menuBackstop.menuPresenceChanged($0) }
                    )
                    // Inside each row, so the marker finds the List's scroller
                    // among its superviews (a modifier on the List itself never does).
                    .preventHiddenStatusBarScrollToTop()
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .onDelete { offsets in
                    if let index = offsets.first { disconnectingSession = activeSessions[index] }
                }
                .onMove { activeSessions.move(fromOffsets: $0, toOffset: $1) }
            }
        } header: {
            sectionHeader("Active", expanded: $activeExpanded)
                .accessibilityIdentifier("sidebar-section-active")
        }
    }

    private var hostsSection: some View {
        Section {
            if hostsExpanded {
                ForEach(hosts) { host in
                    HostRow(
                        host: host,
                        isSelected: selectedItem == .host(host.id),
                        action: { selectedItem = .host(host.id) },
                        onDelete: { deletingHost = host },
                        onMenuPresence: { menuBackstop.menuPresenceChanged($0) }
                    )
                    .preventHiddenStatusBarScrollToTop()
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .onDelete { offsets in
                    if let index = offsets.first { deletingHost = hosts[index] }
                }
                .onMove(perform: moveHosts)
            }
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeader("Hosts", expanded: $hostsExpanded)
                    .accessibilityIdentifier("sidebar-section-hosts")
                ViewThatFits(in: .horizontal) {
                    HStack { viewAllButton; Spacer(minLength: 0); editButton }
                    VStack(alignment: .leading, spacing: 0) { viewAllButton; editButton }
                }
            }
            .textCase(nil)
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey, expanded: Binding<Bool>) -> some View {
        Button { expanded.wrappedValue.toggle() } label: {
            HStack(alignment: .firstTextBaseline) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
            }
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .accessibilityValue(expanded.wrappedValue ? Text("Expanded") : Text("Collapsed"))
    }

    /// View All and Edit sit in the Hosts header as quiet text buttons at the
    /// row-detail size, not in the header's own heavy face, so they don't
    /// read as a second header.
    private var viewAllButton: some View {
        Button { selectedItem = nil } label: {
            Text("View All")
                .modifier(SidebarHeaderTextButtonLabel())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View All Hosts")
    }

    private var editButton: some View {
        Button {
            withAnimation { editMode = editMode.isEditing ? .inactive : .active }
        } label: {
            Text(editMode.isEditing ? LocalizedStringKey("Done") : LocalizedStringKey("Edit"))
                .fontWeight(editMode.isEditing ? Font.Weight.semibold : Font.Weight.regular)
                .modifier(SidebarHeaderTextButtonLabel())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar-edit")
    }

    private func moveHosts(from offsets: IndexSet, to destination: Int) {
        var ordered = hosts
        ordered.move(fromOffsets: offsets, toOffset: destination)
        for (index, host) in ordered.enumerated() { host.sortOrder = index }
        try? modelContext.save()
    }

    private func delete(_ host: PersistedHost) {
        if selectedItem == .host(host.id) { selectedItem = nil }
        hostBackgrounds.removeOverride(for: host.id)
        connectionActivity.removeHost(host.id)
        HostJumpChainResolver.removeOutgoingLink(for: host.id, in: modelContext)
        try? HostAgentForwardingSettings.remove(for: host.id, in: modelContext)
        modelContext.delete(host)
        try? modelContext.save()
    }

    private func toggleSelection(_ item: SidebarItem) {
        selectedItem = selectedItem == item ? nil : item
    }
}

/// Thin enum-branching wrapper. SwiftUI's `@ObservedObject` can't bind
/// `any TerminalSession` (an existential doesn't itself satisfy
/// `ObservableObject` — see `LiveSession` docs), so we branch on the
/// transport here and hand the concrete `SSHSession` / `MoshSession`
/// to a generic body that observes its `@Published state`.
private struct ActiveSessionRow: View {
    let live: LiveSession
    let isSelected: Bool
    let action: () -> Void
    var onDisconnect: () -> Void = {}
    var onMenuPresence: (Bool) -> Void = { _ in }

    var body: some View {
        switch live.session {
        case .ssh(let session):
            ActiveSessionRowBody(
                session: session,
                live: live,
                isSelected: isSelected,
                action: action,
                onDisconnect: onDisconnect,
                onMenuPresence: onMenuPresence
            )
        case .mosh(let session):
            ActiveSessionRowBody(
                session: session,
                live: live,
                isSelected: isSelected,
                action: action,
                onDisconnect: onDisconnect,
                onMenuPresence: onMenuPresence
            )
        }
    }
}

private struct ActiveSessionRowBody<S: ObservableObject & TerminalSession>: View {
    @ObservedObject var session: S
    let live: LiveSession
    let isSelected: Bool
    let action: () -> Void
    var onDisconnect: () -> Void = {}
    var onMenuPresence: (Bool) -> Void = { _ in }

    @State private var sharedState: SharedSessionState = .idle
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(SessionRegistry.self) private var registry
    @Environment(AgentCenterV2Coordinator.self) private var agentCenterV2
    @Environment(ProgramStatusCenter.self) private var programStatusCenter

    // Dot color mirrors `SessionTopBar.dotColor(for:)` so the sidebar
    // and the top-bar chrome agree on what each state looks like.
    private func dotColor(for state: SessionState) -> Color {
        switch state {
        case .idle:                 return T.fgDim
        case .connecting:           return T.amber
        case .connected:            return T.green
        case .disconnected, .failed: return T.red
        }
    }

    // Pulse only while there's live motion to convey (connecting /
    // connected); terminal states are static.
    private func pulses(for state: SessionState) -> Bool {
        switch state {
        case .connecting, .connected: return true
        default:                      return false
        }
    }

    private func label(for state: SessionState) -> LocalizedStringResource {
        switch state {
        case .idle:         return LocalizedStringResource("Idle", comment: "Session state in the sidebar")
        case .connecting:   return LocalizedStringResource("Connecting…", comment: "Session state in the sidebar")
        case .connected:    return LocalizedStringResource("Connected", comment: "Session state in the sidebar")
        case .disconnected: return LocalizedStringResource("Disconnected", comment: "Session state in the sidebar")
        case .failed:       return LocalizedStringResource("Failed", comment: "Session state in the sidebar")
        }
    }

    var body: some View {
        #if DEBUG
        let _ = SidebarRenderLog.enabled ? Self._logChanges() : ()
        #endif
        // Read once from the retained shared coordinator projection; helpers
        // take the Sendable presentation mapping rather than transport state.
        //
        // A tmux session reports `.connected` the moment the SSH/mosh
        // handshake lands, but the user is still watching the "attaching
        // tmux" launch shield until the first pane paints. Hold the row in
        // its connecting appearance (amber dot, pulsing, "connecting…")
        // until `SessionView` marks the launch complete in the registry —
        // otherwise the sidebar reads "connected" over the loading screen.
        let rawState = legacySessionState(from: sharedState)
        let state: SessionState = (rawState == .connected && !registry.isRenderReady(live.id))
            ? .connecting
            : rawState
        let agentAttention = agentCenterV2.sessionAttention(sessionID: live.id)
        // Agents' own reports merge into their glyph; every reporting
        // program counts in the state line.
        let terminals = programStatusCenter.mergedTerminals(sessionID: live.id, agentCenter: agentCenterV2)
        let agentTone = terminals.filter(\.hasAgent).compactMap { $0.attention?.tone }.min()
        let sessionNeedsInput = agentTone == .needsInput
        let sessionHasUnreadFinished = agentTone == .finished || agentTone == .failed
        let resultTint = agentTone == .failed ? T.red : T.green
        let attentionCounts = programStatusCenter.sessionCounts(sessionID: live.id, agentCenter: agentCenterV2)
        let authorityPeerName = registry.gridAuthorityPeerName(for: live.id)

        HStack(spacing: 0) {
            Button(action: action) {
                HStack(alignment: .top, spacing: 8) {
                    StatusDot(color: dotColor(for: state), pulse: pulses(for: state), size: 6)
                        .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 0) {
                            Text(live.hostName)
                                .font(Typography.ui(size: 13))
                                .foregroundStyle(T.fg)
                                .fixedSize(horizontal: false, vertical: true)

                            if live.autoTmux {
                                Text(verbatim: " · tmux")
                                    .font(Typography.ui(size: 13))
                                    .foregroundStyle(T.fgDim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        // "connected · 1 needs approval · 1 finished"
                        (Text(label(for: state)).foregroundColor(T.fgMuted)
                            + (attentionCounts.total > 0
                                ? Text(verbatim: " · ").foregroundColor(T.fgDim)
                                    + ProgramStatusWords.countText(attentionCounts, specificKinds: true, T: T)
                                : Text(verbatim: "")))
                            .font(Typography.ui(size: 11).monospacedDigit())
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if appearance.agentCenterEnabled, agentAttention.hasAgent {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(
                                sessionNeedsInput
                                    ? T.amber
                                    : (sessionHasUnreadFinished ? resultTint : T.fgMuted)
                            )
                            .shadow(
                                color: sessionNeedsInput ? T.amber.opacity(0.55) : .clear,
                                radius: 3
                            )
                            .accessibilityLabel(
                                sessionNeedsInput
                                    ? "Agent needs input"
                                    : (sessionHasUnreadFinished
                                        ? (agentTone == .failed ? "Agent failed" : "Agent just finished")
                                        : "Agent active")
                            )
                    }

                    if let authorityPeerName {
                        let peerKind = GridAuthorityDeviceIdentity
                            .peerKind(authorityPeerName)
                        Image(systemName: authorityPeerName == "iPhone"
                            ? "iphone"
                            : (authorityPeerName == "iPad"
                                ? "ipad.landscape"
                                : "display"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(T.fgMuted)
                            // One whole sentence per case: "another iPad"
                            // does not survive as a separable fragment.
                            .accessibilityLabel({
                                switch peerKind {
                                case .anotherOfOwnClass(let name):
                                    String(localized: "Continued on another \(name)")
                                case .named(let name):
                                    String(localized: "Continued on \(name)")
                                case .unknownDevice:
                                    String(localized: "Continued elsewhere")
                                }
                            }())
                    }

                    Spacer(minLength: 0)
                }
                // The label owns a full-height tap target as rows grow with Dynamic Type.
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)


        }
        .onReceive(session.sessionCommands.statePublisher) { if sharedState != $0 { sharedState = $0 } }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sidebarRowSelection(isSelected)
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive, action: onDisconnect) {
                Label("Disconnect", systemImage: "xmark")
            }
            .accessibilityLabel(String(localized: "Disconnect \(live.hostName)"))
        }
        .contextMenu {
            Button(role: .destructive, action: onDisconnect) {
                Label("Disconnect", systemImage: "xmark")
            }
            .accessibilityLabel(String(localized: "Disconnect \(live.hostName)"))
        } preview: {
            SidebarMenuPreview(title: live.hostName, onPresence: onMenuPresence)
        }
        .accessibilityAction(named: Text("Disconnect"), onDisconnect)
        .stackBoundary()
    }
}

private struct HostRow: View {
    let host: PersistedHost
    let isSelected: Bool
    let action: () -> Void
    var onDelete: () -> Void = {}
    var onMenuPresence: (Bool) -> Void = { _ in }

    @Environment(\.designTokens) private var T

    private var title: String {
        host.name.isEmpty ? host.address : host.name
    }

    private var subtitle: String {
        let user = host.effectiveUser
        return "\(user.isEmpty ? "—" : user)@\(host.address):\(host.port)"
    }

    var body: some View {
        #if DEBUG
        let _ = SidebarRenderLog.enabled ? Self._logChanges() : ()
        #endif
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(alignment: .top, spacing: 0) {
                    OSBadge(osHint: host.osHint, size: 16)
                        .padding(.top, 1)
                        .padding(.trailing, 12)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title)
                            .font(host.name.isEmpty ? Typography.code(size: 13) : Typography.ui(size: 13))
                            .foregroundStyle(T.fg)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(verbatim: subtitle)
                            .font(Typography.code(size: 11))
                            .foregroundStyle(T.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }
                // The label owns a full-height tap target as rows grow with Dynamic Type.
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sidebar-host-\(host.id.uuidString)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sidebarRowSelection(isSelected)
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityLabel(String(localized: "Delete \(title)"))
            Button(action: action) { Label("Edit", systemImage: "pencil") }
                .tint(T.fgMuted)
        }
        .contextMenu {
            Button(action: action) { Label("Edit", systemImage: "pencil") }
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityLabel(String(localized: "Delete \(title)"))
        } preview: {
            SidebarMenuPreview(title: title, onPresence: onMenuPresence)
        }
        .accessibilityAction(named: Text("Edit"), action)
        .accessibilityAction(named: Text("Delete"), onDelete)
        .stackBoundary()
    }
}

struct BottomNavigationBadge: Identifiable, Equatable {
    enum Tone: Equatable {
        case needsInput
        case justFinished
        case neutral
    }

    let id: String
    let count: Int
    let tone: Tone
    let accessibilityLabel: String
}

enum AgentSidebarBadgeFactory {
    static func make(
        waitingCount: Int,
        justFinishedCount: Int,
        totalCount: Int
    ) -> [BottomNavigationBadge] {
        guard totalCount > 0 else { return [] }
        return [
            waitingCount > 0
                ? BottomNavigationBadge(
                    id: "needs-input",
                    count: waitingCount,
                    tone: .needsInput,
                    accessibilityLabel: String(localized: "\(waitingCount) agents need input")
                ) : nil,
            justFinishedCount > 0
                ? BottomNavigationBadge(
                    id: "just-finished",
                    count: justFinishedCount,
                    tone: .justFinished,
                    accessibilityLabel: String(localized: "\(justFinishedCount) agents just finished")
                ) : nil,
            BottomNavigationBadge(
                id: "total",
                count: totalCount,
                tone: .neutral,
                accessibilityLabel: String(localized: "\(totalCount) agents total")
            ),
        ].compactMap { $0 }
    }
}

struct SidebarNavigationRow: View {
    let item: SidebarItem
    let systemName: String
    let label: LocalizedStringKey
    var badges: [BottomNavigationBadge] = []
    var count: Int? = nil
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var attentionPulse = false

    /// A system sidebar shows a row's count only when there is something
    /// to count: an empty mailbox reads "Inbox", never "Inbox 0".
    private var shownCount: Int? {
        count.flatMap { $0 > 0 ? $0 : nil }
    }

    var body: some View {
        #if DEBUG
        let _ = SidebarRenderLog.enabled ? Self._logChanges() : ()
        #endif
        Button(action: action) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        navigationLabel
                        badgeCluster
                    }
                } else {
                    HStack(spacing: 10) {
                        navigationLabel
                        Spacer(minLength: 0)
                        badgeCluster
                    }
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarRowSelection(isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityValue(
            shownCount.map { String($0) } ?? badges.map(\.accessibilityLabel).joined(separator: ", ")
        )
        .accessibilityIdentifier(
            item == .agents ? "agent-sidebar-row" : "sidebar-navigation-\(item.identifier)"
        )
        .onAppear { updateAttentionPulse() }
        .onChange(of: badges) { _, _ in updateAttentionPulse() }
        .stackBoundary()
    }

    private var navigationLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            navIcon
            Text(label)
                .font(Typography.ui(size: 13))
                .foregroundStyle(isSelected ? T.accent : T.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var badgeCluster: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            if let count = shownCount {
                Text(verbatim: "\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ForEach(badges) { badge in
                let tint = badgeTint(badge.tone)
                Text(verbatim: "\(badge.count)")
                    .font(Typography.ui(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(tint)
                    .frame(minWidth: 17, minHeight: 17)
                    .padding(.horizontal, badge.count > 9 ? 2 : 0)
                    .background(tint.opacity(badge.tone == .neutral ? 0.06 : 0.12), in: Capsule())
                    .overlay(Capsule().stroke(tint.opacity(0.38), lineWidth: 1))
                    .opacity(badge.tone == .needsInput && attentionPulse ? 0.62 : 1)
                    .accessibilityLabel(badge.accessibilityLabel)
                    .accessibilityIdentifier("agent-sidebar-badge-\(badge.id)")
            }
        }
        .stackBoundary()
    }

    private func updateAttentionPulse() {
        attentionPulse = false
        guard badges.contains(where: { $0.tone == .needsInput }) else { return }
        // Automation holds the attention frame rather than pulsing forever.
        guard !ContinuousMotion.isSuppressed else {
            attentionPulse = true
            return
        }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
            attentionPulse = true
        }
    }

    private func badgeTint(_ tone: BottomNavigationBadge.Tone) -> Color {
        switch tone {
        case .needsInput: T.amber
        case .justFinished: T.green
        case .neutral: T.fgDim
        }
    }

    private var navIcon: some View {
        Image(systemName: systemName)
            .resizable()
            .scaledToFit()
            .frame(width: 15, height: 15)
            .foregroundStyle(T.fgMuted)
    }
}

private extension View {
    /// A selected sidebar row's rounded fill: the system sidebar's, and the
    /// same as the Settings category list drilled into this panel.
    func sidebarRowSelection(_ isSelected: Bool) -> some View {
        background(isSelected ? Color(uiColor: .tertiarySystemFill) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct SidebarHeaderTextButtonLabel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.subheadline)
            .foregroundStyle(.tint)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

private struct SidebarIconButton: View {
    let systemName: String
    let accessibilityLabel: LocalizedStringKey
    let action: () -> Void

    @Environment(\.designTokens) private var T

    var body: some View {
        Button(action: action) {
            // Font-sized like every glyph on the top strip (`ChromeStrip`),
            // not fitted to a box: a fitted `plus` and `sidebar.left` came out
            // smaller than the Agents list's and the thread's glyphs.
            Image(systemName: systemName)
                .font(ChromeStrip.glyphFont)
                .foregroundStyle(T.fgMuted)
                // 26 pt visual box (press wash) inside a 44 pt hit frame. The
                // hit frame must not shrink below 44 pt: iPadOS 26 expands
                // sub-44 pt targets itself and mis-assigns taps between
                // adjacent small controls (the `+` fired the chevron).
                .frame(width: 26, height: 26)
                .frame(width: ChromeStrip.buttonSize, height: ChromeStrip.buttonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableIconButtonStyle(cornerRadius: 6, washSize: 26))
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Press feedback for the small chrome icon buttons (the title-bar `+` and
/// `‹`). `.plain` buttons give no on-press response on iPad, so a tap felt
/// dead. This fills the glyph's bounds with a faint wash and nudges it down
/// in scale while the finger is held, then springs back on release.
private struct PressableIconButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    /// When set, the press wash is a centered square of this size instead of
    /// filling the label — lets a 26 pt visual sit inside a 44 pt hit frame.
    var washSize: CGFloat?
    @Environment(\.designTokens) private var T

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? T.fgFaint : Color.clear)
                    .frame(width: washSize, height: washSize)
            )
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Discriminated union for sidebar selection.
enum SidebarItem: Hashable, Equatable {
    case session(UUID)
    case host(UUID)
    case agents
    case artifacts
    case keys
    case knownHosts
    case tunnels
    case settings

    /// Stable accessibility token. Derived from the case, never from the
    /// row's visible label, which changes with the language.
    var identifier: String {
        switch self {
        case .session(let id):  return "session-\(id)"
        case .host(let id):     return "host-\(id)"
        case .agents:           return "agents"
        case .artifacts:        return "artifacts"
        case .keys:             return "keys"
        case .knownHosts:       return "known-hosts"
        case .tunnels:          return "tunnels"
        case .settings:         return "settings"
        }
    }
}

/// The preview lifecycle reports the whole menu interaction, including dismissal.
private struct SidebarMenuPreview: View {
    let title: String
    let onPresence: (Bool) -> Void
    @Environment(\.designTokens) private var T

    var body: some View {
        Text(verbatim: title)
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: SessionSidebar.width - 24, alignment: .leading)
            .background(T.isLight ? Color(rgbInt: 0xF2F2F7) : Color(rgbInt: 0x1C1C1E))
            .onAppear { onPresence(true) }
            .onDisappear { onPresence(false) }
    }
}

/// FilesPanelView's touch-down → preview → delayed-dismissal backstop pattern.
/// Only the surface observes these transitions, so arming it does not rebuild
/// the row's live UIMenu and cancel tracking under the user's finger.
@MainActor @Observable
private final class SidebarMenuBackstop {
    private(set) var isOn = false
    private var touchActive = false
    private var presentedMenus = 0
    private var releaseTask: Task<Void, Never>?
    private var failsafeTask: Task<Void, Never>?

    func touchChanged(_ active: Bool) {
        guard touchActive != active else { return }
        touchActive = active
        failsafeTask?.cancel()
        if active {
            releaseTask?.cancel()
            isOn = true
            failsafeTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, presentedMenus == 0 else { return }
                touchActive = false
                scheduleRelease(after: 0)
            }
        } else if presentedMenus == 0 {
            scheduleRelease(after: 0.8)
        }
    }

    func menuPresenceChanged(_ present: Bool) {
        presentedMenus = max(0, presentedMenus + (present ? 1 : -1))
        if presentedMenus > 0 {
            releaseTask?.cancel()
            isOn = true
        } else {
            touchActive = false
            scheduleRelease(after: 0.9)
        }
    }

    private func scheduleRelease(after seconds: Double) {
        releaseTask?.cancel()
        releaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, !touchActive, presentedMenus == 0 else { return }
            isOn = false
        }
    }

    func reset() {
        releaseTask?.cancel()
        failsafeTask?.cancel()
        releaseTask = nil
        failsafeTask = nil
        touchActive = false
        presentedMenus = 0
        isOn = false
    }
}

private struct SidebarPanelSurface: ViewModifier {
    let backstop: SidebarMenuBackstop
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance

    func body(content: Content) -> some View {
        let floats = appearance.chromeMaterial.resolved == .liquidGlass
        let shape = RoundedRectangle(cornerRadius: floats ? SessionSidebar.glassCornerRadius : 0,
                                     style: .continuous)
        let floor = T.isLight ? Color(rgbInt: 0xF2F2F7) : Color(rgbInt: 0x1C1C1E)
        content
            .floatingGlass(appearance.chromeMaterial, tint: floats ? .clear : T.sidebarBg,
                           solidFill: floor, in: shape)
            // No permanent opaque floor: it would flatten the live glass.
            .background {
                shape.fill(T.isLight ? floor : .black)
                    .opacity(backstop.isOn ? 1 : 0)
                    .animation(backstop.isOn ? .easeIn(duration: 0.08) : .easeOut(duration: 0.5),
                               value: backstop.isOn)
            }
            .overlay(alignment: .trailing) {
                if !floats { Rectangle().fill(T.sidebarBorder).frame(width: 0.5) }
            }
            .stackBoundary()
    }
}
