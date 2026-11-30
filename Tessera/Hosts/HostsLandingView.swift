import SwiftData
import SwiftUI
import UIKit

/// "Set up as new" already makes a device key, so the empty state offers to
/// generate a key only when there is none; otherwise it opens the keys.
enum HostsEmptyKeyAction: Equatable {
    case generate
    case view

    init(hasKeys: Bool) { self = hasKeys ? .view : .generate }
}

private enum HostsLandingQueries {
    /// One key is enough to tell which way the empty state's key action goes.
    static var anyKey: FetchDescriptor<StoredKey> {
        var descriptor = FetchDescriptor<StoredKey>()
        descriptor.fetchLimit = 1
        return descriptor
    }
}

struct HostsLandingView: View {
    @Query(sort: \PersistedHost.sortOrder) private var hosts: [PersistedHost]
    @Query(HostsLandingQueries.anyKey) private var anyKey: [StoredKey]

    let onConnect: (PersistedHost) -> Void
    let onEdit: (PersistedHost) -> Void
    let onDelete: (PersistedHost) -> Void
    let onNewHost: () -> Void
    let onQuickConnect: (String) -> Void
    let onOpenKeys: () -> Void
    let onGenerateKey: () -> Void
    let activeHostKeys: Set<String>
    let activeHostTmuxUsage: [UUID: Bool]
    var isManagementSplit = false
    var selectedHostID: UUID?
    var sharedSearch: Binding<String>?
    var onSearchFocusChange: ((Bool) -> Void)?

    @Environment(\.designTokens) private var T
    @Environment(ConnectionActivityStore.self) private var connectionActivity
    @State private var localSearch = ""
    @State private var availableWidth: CGFloat = 0
    @State private var pendingRemovalHost: PersistedHost?
    @FocusState private var searchFocused: Bool

    private var searchBinding: Binding<String> { sharedSearch ?? $localSearch }
    private var search: String {
        get { searchBinding.wrappedValue }
        nonmutating set { searchBinding.wrappedValue = newValue }
    }

    private var isNarrowColumn: Bool {
        HostsSplitLayout.usesSingleColumn(isSplit: isManagementSplit, width: availableWidth)
    }

    private var isPhone: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    /// The full quick-connect instruction truncates inside the ~300 pt field a
    /// phone offers; the empty state's bottom hint already teaches `user@host`,
    /// so the compact placeholder stays short.
    /// One sentence rather than three concatenated `Text` fragments. The
    /// fragments only existed so `user@host` could be tinted, but they also
    /// froze the English word order — every language has to be free to put
    /// the literal wherever its own grammar needs it, so it travels as an
    /// argument and the tint is applied to wherever it lands.
    private var quickConnectHint: AttributedString {
        let token = "user@host"
        var hint = AttributedString(
            String(
                localized: "Or type \(token) in the search bar above to connect right away",
                comment: "Empty-state hint. The argument is the literal text user@host, shown as-is."
            )
        )
        if let range = hint.range(of: token) {
            hint[range].foregroundColor = T.fgMuted
        }
        return hint
    }

    private var searchPlaceholder: LocalizedStringKey {
        guard isPhone else {
            return "Search hosts, or type user@host to quick-connect"
        }
        return hosts.isEmpty
            ? "Search hosts or add new ones below"
            : "Search hosts or user@host"
    }

    var body: some View {
        Group {
            if hosts.isEmpty {
                // Empty state replaces the scrolling sections: header + quick-
                // connect bar stay, then a centered call-to-action fills the rest.
                VStack(alignment: .leading, spacing: 0) {
                    pageHeader
                    quickConnectRow
                    if isManagementSplit {
                        ScrollView { emptyState }
                    } else {
                        emptyState
                    }
                }
            } else {
                // A split's title carries the only section switcher in laptop
                // pose (no tab bar), so it stays put above its scrolling hosts
                // as on the other pages. One tree either way: the search field
                // keeps its focus across a pose change.
                VStack(alignment: .leading, spacing: 0) {
                    if isManagementSplit { pageHeader }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if !isManagementSplit { pageHeader }
                            quickConnectRow
                            if search.isEmpty, !recentHosts.isEmpty {
                                recentSection
                            }
                            allHostsSection
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(T.bg.ignoresSafeArea())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .onChange(of: searchFocused) { _, focused in onSearchFocusChange?(focused) }
        .onChange(of: selectedHostID) { _, id in
            if id != nil { searchFocused = false }
        }
        .onDisappear {
            if searchFocused { onSearchFocusChange?(false) }
        }
        .confirmationDialog(
            pendingRemovalHost.map { "Remove \($0.name.isEmpty ? $0.address : $0.name)?" }
                ?? "Remove Host?",
            isPresented: Binding(
                get: { pendingRemovalHost != nil },
                set: { if !$0 { pendingRemovalHost = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove Host", role: .destructive) {
                guard let host = pendingRemovalHost else { return }
                onDelete(host)
                pendingRemovalHost = nil
            }
            Button("Cancel", role: .cancel) {
                pendingRemovalHost = nil
            }
        } message: {
            Text("This removes the saved host. Existing live sessions are not disconnected.")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            TesseraLogo(size: 60)
                .padding(.bottom, 22)

            Text("No hosts yet")
                .font(Typography.ui(size: 19, weight: .medium))
                .foregroundStyle(T.fg)
                .padding(.bottom, 10)

            Text("Add a server to open a session over SSH or Mosh — with tmux, truecolor, and trackpad scrolling built in.")
                .tesseraSansScaled(size: 14)
                .foregroundStyle(T.fgMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)
                .padding(.bottom, 24)

            emptyStateActionsLayout {
                // ⌘N shows in the ⌘-hold shortcut overlay, not on the button.
                Btn(style: .primary, action: onNewHost) {
                    Text("Add Your First Host")
                }
                .onboardingAnchor(.addHost)

                switch HostsEmptyKeyAction(hasKeys: !anyKey.isEmpty) {
                case .generate:
                    Btn(style: .default, action: onGenerateKey) {
                        Text("Generate a Key")
                    }
                case .view:
                    Btn(style: .default, action: onOpenKeys) {
                        Text("View Your Keys")
                    }
                }
            }

            Group {
                Text(quickConnectHint)
            }
            .font(Typography.ui(size: 12))
            .foregroundStyle(T.fgDim)
            .multilineTextAlignment(.center)
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, isPhone ? 20 : 40)
        .padding(.bottom, isPhone ? 20 : 60)
    }

    private var emptyStateActionsLayout: AnyLayout {
        isNarrowColumn ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
    }

    private func editHost(_ host: PersistedHost) {
        if isManagementSplit { searchFocused = false }
        onEdit(host)
    }

    private var filteredHosts: [PersistedHost] {
        guard !search.isEmpty else { return hosts }

        let q = search.lowercased()
        return hosts.filter { host in
            let user = host.effectiveUser
            let addr = (user.isEmpty ? "" : user + "@") + host.address
            return host.name.lowercased().contains(q) || addr.lowercased().contains(q)
        }
    }

    private var recentHosts: [PersistedHost] {
        let dates = Dictionary(uniqueKeysWithValues: hosts.compactMap { host in
            connectionActivity.lastConnectedAt(for: host.id).map { (host.id, $0) }
        })
        let orderedIDs = RecentHostOrdering.sortedIDs(
            hostIDs: hosts.map(\.id),
            sortOrder: Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.sortOrder) }),
            lastConnectedAt: dates,
            limit: isPhone ? 2 : 3
        )
        let hostsByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        return orderedIDs.compactMap { hostsByID[$0] }
    }

    private var pageHeader: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                DuoTitleSwitcher(identifier: "hosts-title-switcher") {
                    Text("Hosts")
                        .font(Typography.heroTitle)
                        .foregroundStyle(T.fg)
                        .lineLimit(isNarrowColumn ? 1 : nil)
                        .minimumScaleFactor(isNarrowColumn ? 0.7 : 1)
                }

                Spacer()

                // ⌘N shows in the ⌘-hold shortcut overlay, not on the button.
                Btn(style: .default, compact: true, action: onNewHost) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                        Text("New Host")
                    }
                }
                .accessibilityIdentifier("hosts-new-host")
                // Spotlight target for the replay walkthrough's step ①, where the
                // host list is populated so the empty-state CTA isn't rendered.
                .onboardingAnchor(.addHost, if: !hosts.isEmpty)
            }
            .padding(.top, isPhone ? 14 : 28)
            .padding(.bottom, isPhone ? 14 : 24)
            .padding(.horizontal, isPhone ? 18 : 40)

            Rectangle()
                .fill(T.border)
                .frame(height: 1)
        }
    }

    private var quickConnectRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(T.fgMuted)

            TextField(searchPlaceholder, text: searchBinding)
                .focused($searchFocused)
                .font(Typography.ui(size: 13))
                .foregroundStyle(T.fg)
                .textFieldStyle(.plain)
                .frame(minWidth: isNarrowColumn ? 0 : nil, maxWidth: isNarrowColumn ? .infinity : nil)
                .layoutPriority(isNarrowColumn ? 1 : 0)
                .literalTextInput()
                .submitLabel(.go)
                .onSubmit {
                    let value = search.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard value.contains("@") else { return }

                    onQuickConnect(value)
                    search = ""
                }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .background(T.inputBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(T.border, lineWidth: 1)
        }
        .padding(.top, isPhone ? 14 : 20)
        .padding(.horizontal, isPhone ? 18 : 40)
    }

    private var allHostsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("All Hosts · \(filteredHosts.count)")
                .padding(.bottom, 12)

            if isPhone {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(filteredHosts) { host in
                        CompactHostRow(
                            host: host,
                            isActive: activeHostKeys.contains(host.connectionKey),
                            onConnect: onConnect,
                            onEdit: editHost,
                            onDelete: { pendingRemovalHost = $0 },
                            isSelected: isManagementSplit && selectedHostID == host.id,
                            fitsNarrowColumn: isNarrowColumn,
                            onSelect: isManagementSplit ? { editHost(host) } : nil
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    hostTableHeader

                    ForEach(filteredHosts) { host in
                        HostRow(host: host, onConnect: onConnect, onEdit: onEdit)
                    }
                }
            }
        }
        .accessibilityIdentifier("hosts-landing-page")
        .padding(.top, isPhone ? 26 : 32)
        .padding(.horizontal, isPhone ? 18 : 40)
        .padding(.bottom, isPhone ? 24 : 40)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("Recent")

            LazyVGrid(columns: recentColumns, spacing: 12) {
                ForEach(recentHosts) { host in
                    HostCard(
                        host: host,
                        isActive: activeHostKeys.contains(host.connectionKey),
                        activeSessionUsesTmux: activeHostTmuxUsage[host.id],
                        onOpen: { onConnect(host) },
                        onEdit: isPhone ? { editHost(host) } : nil,
                        onDelete: isPhone ? { pendingRemovalHost = host } : nil,
                        isSelected: isManagementSplit && selectedHostID == host.id,
                        fitsNarrowColumn: isNarrowColumn,
                        onSelect: isManagementSplit ? { editHost(host) } : nil
                    )
                }
            }
            .padding(.top, 12)
        }
        .padding(.top, isPhone ? 22 : 28)
        .padding(.horizontal, isPhone ? 18 : 40)
    }

    private var recentColumns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: 10),
            count: isNarrowColumn ? 1 : (isPhone ? 2 : 3)
        )
    }

    private var hostTableHeader: some View {
        HStack(spacing: 0) {
            Text(verbatim: "")
                .frame(width: 24, alignment: .leading)
            headerCell("Name")
                .hostTableCell()
            headerCell("Address")
                .hostTableCell()
            headerCell("Port")
                .hostTableCell(width: HostTableColumns.port)
            headerCell("Identity")
                .hostTableCell(width: HostTableColumns.identity)
            headerCell("Last Seen")
                .frame(width: HostTableColumns.lastSeen, alignment: .leading)
            Text(verbatim: "")
                .frame(width: 28, alignment: .leading)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T.border)
                .frame(height: 1)
        }
    }

    private func sectionHeader(_ text: LocalizedStringKey) -> some View {
        // Section labels retain the caller's case.
        Text(text)
            .font(Typography.ui(size: 11))
            .foregroundStyle(T.fgMuted)
            .kerning(0.4)
    }

    private func headerCell(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Typography.ui(size: 10))
            .foregroundStyle(T.fgMuted)
            .kerning(0.4)
            .lineLimit(1)
    }
}

/// The iPad host table's column widths, shared by its header and rows.
private enum HostTableColumns {
    static let port: CGFloat = 80
    static let identity: CGFloat = 136
    static let lastSeen: CGFloat = 100
    /// Space a cell keeps clear before the next column, so a truncated
    /// value never runs into its neighbour.
    static let gutter: CGFloat = 16
}

private extension View {
    /// One table cell: its content truncates inside the column, a gutter
    /// short of the next one. `nil` width is a flexible column.
    func hostTableCell(width: CGFloat? = nil) -> some View {
        padding(.trailing, HostTableColumns.gutter)
            .frame(minWidth: width, maxWidth: width ?? .infinity, alignment: .leading)
    }
}

private struct CompactHostRow: View {
    let host: PersistedHost
    let isActive: Bool
    let onConnect: (PersistedHost) -> Void
    let onEdit: (PersistedHost) -> Void
    let onDelete: (PersistedHost) -> Void
    var isSelected = false
    var fitsNarrowColumn = false
    var onSelect: (() -> Void)?

    @Environment(\.designTokens) private var T
    @Environment(ConnectionActivityStore.self) private var connectionActivity

    var body: some View {
        HStack(spacing: 11) {
            Button {
                if let onSelect { onSelect() } else { onConnect(host) }
            } label: {
                HStack(spacing: 11) {
                    ZStack(alignment: .topTrailing) {
                        OSBadge(osHint: host.osHint, size: 18)

                        if isActive {
                            StatusDot(color: T.green, pulse: true, size: 6)
                                .offset(x: 4, y: -4)
                        }
                    }
                    .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.name)
                            .font(Typography.ui(size: 13, weight: .medium))
                            .foregroundStyle(T.fg)
                            .lineLimit(1)

                        Text(verbatim: endpoint)
                            .font(Typography.code(size: 11))
                            .foregroundStyle(T.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 4) {
                            Text("Last Seen")
                            if let date = connectionActivity.lastConnectedAt(for: host.id) {
                                RelativeAgeText(date: date)
                            } else {
                                Text("Not recorded")
                            }
                        }
                        .font(Typography.ui(size: 10))
                        .foregroundStyle(T.fgDim)
                    }
                    .frame(minWidth: fitsNarrowColumn ? 0 : nil,
                           maxWidth: fitsNarrowColumn ? .infinity : nil, alignment: .leading)

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 3) {
                        Text(String(host.port))
                            .font(Typography.code(size: 11))
                            .foregroundStyle(T.fgDim)
                        // Protocol names, identical in every language.
                        Text(verbatim: host.transport == .mosh ? "mosh" : "ssh")
                            .font(Typography.ui(size: 10))
                            .foregroundStyle(T.fgDim)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("host-row-\(host.id)")

            Button {
                onEdit(host)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T.fgMuted)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(host.name)")
        }
        .frame(minHeight: 58)
        .contextMenu {
            Button("Connect", systemImage: "terminal") {
                onConnect(host)
            }
            Button("Edit…", systemImage: "pencil") {
                onEdit(host)
            }
            Button("Remove…", systemImage: "trash", role: .destructive) {
                onDelete(host)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T.border)
                .frame(height: 1)
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(T.accent, lineWidth: 0.5)
            }
        }
    }

    private var endpoint: String {
        let user = host.effectiveUser
        return user.isEmpty ? host.address : "\(user)@\(host.address)"
    }
}

private struct HostRow: View {
    let host: PersistedHost
    let onConnect: (PersistedHost) -> Void
    let onEdit: (PersistedHost) -> Void

    @Environment(\.designTokens) private var T
    @Environment(ConnectionActivityStore.self) private var connectionActivity
    @State private var hover = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                OSBadge(osHint: host.osHint, size: 16)
                    .frame(width: 24, alignment: .leading)

                Text(host.name)
                    .font(Typography.ui(size: 12, weight: .medium))
                    .foregroundStyle(T.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .hostTableCell()

                rowText(host.address, color: T.fgMuted, mono: true)
                    .hostTableCell()

                rowText(String(host.port), color: T.fgDim, mono: true)
                    .hostTableCell(width: HostTableColumns.port)

                rowText(host.identity?.name ?? "—", color: T.fgDim)
                    .hostTableCell(width: HostTableColumns.identity)

                Group {
                    if let date = connectionActivity.lastConnectedAt(for: host.id) {
                        RelativeAgeText(date: date)
                    } else {
                        Text("Not recorded")
                    }
                }
                .font(Typography.ui(size: 12))
                .foregroundStyle(T.fgDim)
                .lineLimit(1)
                .frame(width: HostTableColumns.lastSeen, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                onConnect(host)
            }

            Button {
                onEdit(host)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(T.fgMuted)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(hover ? hoverTint : .clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T.border)
                .frame(height: 1)
        }
    }

    private var hoverTint: Color {
        T.isLight ? Color.black.opacity(0.03) : Color.white.opacity(0.03)
    }

    private func rowText(_ text: String, color: Color, mono: Bool = false) -> some View {
        Text(verbatim: text)
            .font(mono ? Typography.code(size: 12) : Typography.ui(size: 12))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}
