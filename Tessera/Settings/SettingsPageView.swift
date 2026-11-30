// Tessera/Settings/SettingsPageView.swift
import Foundation
import MessageUI
import SwiftUI
import UIKit

struct SettingsPageView: View {
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.duoRailMode) private var duoRailMode
    @Environment(\.duoOpenSwitcher) private var duoOpenSwitcher
    @Environment(SwipePadProfileStore.self) private var swipePadStore

    private let selectedSection: Binding<SettingsSection?>?
    private let keysPagePresentation: KeysPagePresentationState
    private let onUploadDiagnosticLog: () -> Void

    @State private var localSelectedSection: SettingsSection?
    @State private var fold: DuoFold?
    @FocusState private var categorySearchFocused: Bool

    init(
        selectedSection: Binding<SettingsSection?>? = nil,
        keysPagePresentation: KeysPagePresentationState = KeysPagePresentationState(),
        onUploadDiagnosticLog: @escaping () -> Void = {}
    ) {
        self.selectedSection = selectedSection
        self.keysPagePresentation = keysPagePresentation
        self.onUploadDiagnosticLog = onUploadDiagnosticLog
    }

    private var sectionSelection: Binding<SettingsSection?> {
        selectedSection ?? $localSelectedSection
    }

    private var managementSelection: ManagementSelection<SettingsSection> {
        ManagementSelection(section: sectionSelection.wrappedValue)
    }

    private var currentSection: SettingsSection {
        managementSelection.detail(defaultSection: .appearance)
    }

    private var phonePath: Binding<[SettingsSection]> {
        Binding(
            get: { managementSelection.phonePath },
            set: {
                var selection = managementSelection
                selection.phonePath = $0
                sectionSelection.wrappedValue = selection.section
            }
        )
    }

    private var isPhone: Bool {
        CompactLayout.isPhone(horizontalSizeClass)
    }

    /// Laptop pose has no rail; its settled fold alone stacks the list over the detail.
    private var hasLaptopFold: Bool {
        isPhone && fold?.splitsSideBySide == false
    }

    @ViewBuilder
    var body: some View {
        if duoRailMode || hasLaptopFold {
            GeometryReader { geometry in
                railBody(container: geometry.size)
            }
            .background {
                // Read against the keyboard-free frame: typing on the desk
                // ends the page at the fold's top, and the split must hold.
                Color.clear
                    .ignoresSafeArea(.keyboard)
                    .onDuoFoldChange(noteFold)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .ignoresSafeArea(.container, edges: duoRailMode ? .top : [])
        } else if isPhone {
            // Inert off Duo: only a Duo reports a fold.
            phoneBody
                .onDuoFoldChange(noteFold)
        } else {
            // The regular shell owns the category list in SessionSidebar.
            rightPane()
        }
    }

    private func noteFold(_ settledFold: DuoFold?) {
        if fold != settledFold { fold = settledFold }
    }

    private func railBody(container: CGSize) -> some View {
        let arrangement = ManagementSplitPolicy.arrangement(isRailMode: duoRailMode, container: container, fold: fold)
        return Group {
            switch arrangement {
            case .single:
                phoneBody
            case .listBesideDetail(let listWidth):
                railSplitBody {
                    HStack(spacing: railFoldGap(container: container)) {
                        leftPane(width: listWidth)
                        rightPane(showsSwitcher: false)
                    }
                }
            case .listOverDetail(let split):
                let detail = ManagementSplitPolicy.detailFrame(split, listOwnsFocus: categorySearchFocused)
                let coversList = detail != split.detail
                railSplitBody {
                    ZStack(alignment: .topLeading) {
                        leftPane(width: split.list.width, showsTrailingBorder: false)
                            .frame(width: split.list.width, height: split.list.height)
                            .clipped()
                            .position(x: split.list.midX, y: split.list.midY)
                            .opacity(coversList ? 0 : 1)
                            .allowsHitTesting(!coversList)
                            .accessibilityHidden(coversList)
                        rightPane(showsSwitcher: coversList)
                            .frame(width: detail.width, height: detail.height)
                            .clipped()
                            .position(x: detail.midX, y: detail.midY)
                            .allowsHitTesting(detail.height > 0)
                            .accessibilityHidden(detail.height == 0)
                    }
                }
            }
        }
        .onChange(of: arrangement, initial: true) { _, next in
            retainSection(for: next)
        }
    }

    /// A split displays the default section even before the first row tap.
    /// Remember it so returning to the phone stack shows that same detail.
    private func retainSection(for arrangement: ManagementSplitPolicy.Arrangement) {
        var selection = managementSelection
        selection.retainDetail(for: arrangement, defaultSection: .appearance)
        if sectionSelection.wrappedValue != selection.section {
            sectionSelection.wrappedValue = selection.section
        }
    }

    private func railFoldGap(container: CGSize) -> CGFloat {
        guard fold?.splitsSideBySide == true,
              let split = ManagementSplitPolicy.foldSplit(container: container, fold: fold) else { return 0 }
        return split.detail.minX - split.list.maxX
    }

    private func railSplitBody<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(T.bg)
            .tint(T.accent)
            .stackBoundary()
    }

    @ToolbarContentBuilder
    private var railSwitcherToolbar: some ToolbarContent {
        if let openSwitcher = duoOpenSwitcher {
            ToolbarItem(placement: .primaryAction) {
                Button("Switcher", systemImage: "chevron.down") { openSwitcher() }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier(duoRailMode ? "duo-rail-switcher" : "settings-title-switcher")
            }
        }
    }

    private var phoneBody: some View {
        NavigationStack(path: phonePath) {
            // Preserve the compact policy: Appearance contains its theme menu;
            // the full theme gallery remains available in split layouts.
            SettingsCategoryList(pushesPages: true, includesThemes: false)
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.large)
                .modifier(SettingsRailChrome(isEnabled: duoRailMode))
                .toolbar { railSwitcherToolbar }
                .navigationDestination(for: SettingsSection.self) { section in
                    hostedSection(section)
                        .modifier(SettingsRailChrome(isEnabled: duoRailMode))
                        .toolbar { railSwitcherToolbar }
                }
        }
        .tint(T.accent)
        .stackBoundary()
    }

    private func leftPane(width: CGFloat = 220, showsTrailingBorder: Bool = true) -> some View {
        NavigationStack {
            SettingsCategoryList(selection: currentSection, searchFocus: $categorySearchFocused) { section in
                sectionSelection.wrappedValue = section
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .modifier(SettingsRailChrome(isEnabled: duoRailMode))
            .toolbar { railSwitcherToolbar }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .trailing) {
            if showsTrailingBorder {
                Rectangle().fill(T.border).frame(width: 0.5)
            }
        }
        .stackBoundary()
    }

    /// Beside the category list, only the list carries the rail switcher: two
    /// would show twice and share one identifier.
    private func rightPane(showsSwitcher: Bool = true) -> some View {
        NavigationStack {
            hostedSection(currentSection)
                .modifier(SettingsRailChrome(isEnabled: duoRailMode))
                .toolbar { if showsSwitcher { railSwitcherToolbar } }
        }
        // A category change also discards the previous category's pushed pages.
        .id(currentSection)
        .tint(T.accent)
        .stackBoundary()
    }

    private func hostedSection(_ section: SettingsSection) -> some View {
        // Every page owns its Form/List and its scrolling, including Keys and Known Hosts.
        sectionContent(section)
            .navigationTitle(Text(section.title))
            .navigationBarTitleDisplayMode(.inline)
            .stackBoundary()
    }

    @ViewBuilder
    private func sectionContent(_ section: SettingsSection) -> some View {
        switch section {
        case .appearance:
            AppearanceSettingsView()
        case .continuity:
            ContinuitySettingsView()
        case .terminal:
            TerminalSettingsView()
        case .files:
            FilesSettingsView()
        case .agents:
            AgentsSettingsView()
        case .themes:
            ThemeSettingsView()
        case .keyboard:
            KeyboardSettingsView()
        case .security:
            SecuritySettingsView()
        case .keys:
            KeysPageView(presentation: keysPagePresentation)
        case .knownHosts:
            KnownHostsPageView()
        case .experimental:
            ExperimentalSettingsView(store: swipePadStore)
        case .diagnostics:
            DiagnosticsSettingsView(onUploadLog: onUploadDiagnosticLog)
        case .unlimited:
            UnlimitedHostsSettingsView()
        case .about:
            AboutSettingsView()
        }
    }
}

/// One category list for the regular sidebar, compact Settings tab and Duo splits.
struct SettingsCategoryList: View {
    var selection: SettingsSection? = nil
    var pushesPages = false
    var includesThemes = true
    var isSidebar = false
    var searchFocus: FocusState<Bool>.Binding? = nil
    var onSelect: (SettingsSection) -> Void = { _ in }

    @Environment(\.designTokens) private var T
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    private var searchFocusBinding: FocusState<Bool>.Binding { searchFocus ?? $searchFocused }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            categoryList
        }
        // The page reads as iOS Settings: grouped grey behind white (or
        // raised dark) cards, in both appearances. The sidebar keeps its glass.
        .background(isSidebar || T.picturesBehind ? Color.clear : Color(uiColor: .systemGroupedBackground))
        .stackBoundary()
    }

    /// The system search field's look: a flat fill, a leading magnifying
    /// glass and a clear button once there is text. It stays a plain text
    /// field (not `.searchable`), so it keeps its identifier and its place
    /// above the list in the sidebar, the phone stack and Duo splits alike.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search Settings", text: $search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused(searchFocusBinding)
                .submitLabel(.search)
                .onSubmit { searchFocusBinding.wrappedValue = false }
                .accessibilityIdentifier("settings-search")
                .frame(minHeight: 44)
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .font(.body)
        .padding(.leading, 10)
        .padding(.trailing, search.isEmpty ? 10 : 0)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, isSidebar ? 12 : 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var categoryList: some View {
        if isSidebar {
            list.listStyle(.sidebar)
        } else {
            list.listStyle(.insetGrouped)
        }
    }

    private var list: some View {
        List {
            ForEach(SettingsCategoryGroup.allCases) { group in
                let sections = matchingSections(in: group)
                if !sections.isEmpty {
                    Section {
                        ForEach(sections, id: \.self) { section in
                            categoryRow(section).preventHiddenStatusBarScrollToTop(isEnabled: isSidebar)
                        }
                    } header: {
                        Text(group.title)
                            .textCase(nil)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("settings-category-list")
    }

    @ViewBuilder private func categoryRow(_ section: SettingsSection) -> some View {
        if pushesPages {
            NavigationLink(value: section) {
                categoryLabel(section)
            }
            .accessibilityIdentifier("settings-section-\(section.identifier)")
        } else {
            Button {
                searchFocusBinding.wrappedValue = false
                onSelect(section)
            } label: {
                categoryLabel(section)
                    .foregroundStyle(T.fg)
                    // The whole row answers a click, as the other sidebar rows do.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            // In the sidebar a list-styled button row is selected through the
            // List's own row selection, which trackpad clicks did not reach on
            // iPad (touches did). A plain button takes clicks and touches alike,
            // like the panel's Agents, Artifacts and host rows.
            .buttonStyle(SettingsCategoryRowButtonStyle(isSidebar: isSidebar))
            .listRowBackground(rowBackground(selected: selection == section))
            // A system sidebar draws no rules between its rows.
            .listRowSeparator(isSidebar ? .hidden : .automatic)
            .listRowInsets(isSidebar ? EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 8) : nil)
            .accessibilityAddTraits(selection == section ? [.isSelected] : [])
            .accessibilityIdentifier("settings-section-\(section.identifier)")
        }
    }

    /// The sidebar marks its selection with a rounded fill, as a system
    /// sidebar does; the grouped list keeps its cards and greys the selected one.
    @ViewBuilder private func rowBackground(selected: Bool) -> some View {
        if isSidebar {
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
            } else {
                Color.clear
            }
        } else {
            Color(uiColor: selected ? .systemGray5 : .secondarySystemGroupedBackground)
        }
    }

    private func categoryLabel(_ section: SettingsSection) -> some View {
        Label {
            Text(section.title)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: section.systemImage)
                .foregroundStyle(.secondary)
        }
        // The sidebar's narrower column sets its rows at 16 pt so names
        // such as "Keyboard & Input" stay on one line; pages use 17 pt.
        .font(isSidebar ? .callout : .body)
        .frame(minHeight: 44, alignment: .leading)
    }

    private func matchingSections(in group: SettingsCategoryGroup) -> [SettingsSection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return group.sections.filter {
            (includesThemes || $0 != .themes)
                && (query.isEmpty || String(localized: $0.title).localizedStandardContains(query))
        }
    }
}

private enum SettingsCategoryGroup: String, CaseIterable, Identifiable {
    case general, connections, security, tessera
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .general: return "General"
        case .connections: return "Connections"
        case .security: return "Security"
        case .tessera: return "Tessera"
        }
    }

    var sections: [SettingsSection] {
        switch self {
        case .general: return [.appearance, .terminal, .themes, .keyboard]
        case .connections: return [.continuity, .files, .agents]
        case .security: return [.security, .keys, .knownHosts]
        case .tessera: return [.unlimited, .experimental, .diagnostics, .about]
        }
    }
}

private struct SettingsRailChrome: ViewModifier {
    var isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .toolbar(.visible, for: .navigationBar)
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .ignoresSafeArea(.container, edges: .top)
        } else {
            content
        }
    }
}

struct SettingsH: View {
    let title: LocalizedStringKey

    @Environment(\.designTokens) private var T

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(Typography.ui(size: 22, weight: .medium))
            .foregroundStyle(T.fg)
            .padding(.bottom, 24)
    }
}

enum SettingsSection: String, CaseIterable {
    case appearance
    case continuity = "sync & continuity"
    case terminal
    case files
    case agents
    case themes
    case keyboard = "keyboard & input"
    case security
    case keys
    case knownHosts = "known hosts"
    case experimental
    case diagnostics
    case unlimited = "unlimited hosts"
    case about

    var identifier: String {
        self == .knownHosts ? "known-hosts" : rawValue
    }

    var systemImage: String {
        switch self {
        case .appearance: return "circle.lefthalf.filled"
        case .continuity: return "rectangle.on.rectangle.angled"
        case .terminal: return "terminal"
        case .files: return "folder"
        case .agents: return "sparkles"
        case .themes: return "paintpalette"
        case .keyboard: return "keyboard"
        case .security: return "lock.shield"
        case .keys: return "key"
        case .knownHosts: return "server.rack"
        case .experimental: return "flask"
        case .diagnostics: return "stethoscope"
        case .unlimited: return "infinity"
        case .about: return "info.circle"
        }
    }

    /// Compatibility for old call sites: keys and known hosts are settings
    /// sections now. Tunnels is not: its pages open as artifact tabs and its
    /// rules live in each host's editor (see `SidebarItem.artifacts`).
    static func legacyDestination(for selection: SidebarItem?) -> SettingsSection? {
        switch selection {
        case .keys: return .keys
        case .knownHosts: return .knownHosts
        default: return nil
        }
    }

    /// The nav label. Separate from `rawValue`, which is the stable
    /// persistence/identity token and must not change with the language.
    var title: LocalizedStringResource {
        switch self {
        case .appearance:   return "Appearance"
        case .continuity:   return "Sync & Continuity"
        case .terminal:     return "Terminal"
        case .files:        return "Files"
        case .agents:       return "Agents"
        case .themes:       return "Themes"
        case .keyboard:     return "Keyboard & Input"
        case .security:     return "Security"
        case .keys:         return "Keys"
        case .knownHosts:   return "Known Hosts"
        case .experimental: return "Experimental"
        case .diagnostics:  return "Diagnostics"
        case .unlimited:    return "Unlimited Hosts"
        case .about:        return "About"
        }
    }
}

struct DiagnosticLogInfo: Equatable {
    var exists: Bool
    var byteCount: Int64
    var modifiedAt: Date?

    var isEmpty: Bool {
        byteCount <= 0
    }

    var displaySize: String {
        guard exists else { return String(localized: "No file") }
        return ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    var displayUpdatedAt: String {
        guard let modifiedAt else { return String(localized: "Not written") }
        return modifiedAt.formatted(date: .abbreviated, time: .shortened)
    }
}

enum DiagnosticLogCategory: String {
    case agentCenter = "AgentCenterDiag"
    case app = "AppDiag"
    case forwarding = "ForwardingDiag"
    case knownHosts = "KnownHostsDiag"
    case keys = "KeysDiag"
    case mosh = "MoshTrace"
    case sessionRestore = "SessionRestoreDiag"
    case scroll = "ScrollDiag"
    case ssh = "SSHDiag"
    case speech = "SpeechDiag"
    case swipePad = "SwipePadDiag"
    case terminalPerformance = "TerminalPerfDiag"
    case tmux = "TmuxControlDiag"
}

enum DiagnosticLogStore {
    static let verboseDiagnosticsDefaultsKey = "Diagnostics.VerboseEnabled"
    static let scrollDiagnosticsDefaultsKey = "Diagnostics.ScrollEnabled"

    private static let maxBytes: Int64 = 20_000_000
    private static let maxAttachmentBytes = 4_000_000
    private static let maxLineCharacters = 900
    private static let retainedTailLineCount = 100
    private static let maxEntriesPerSignaturePerWindow = 18
    private static let rateLimitWindow: TimeInterval = 60
    private static let fileName = "tessera-diagnostics.log"
    private static let queue = DispatchQueue(label: "app.tessera.diagnostic-log")
    private static var rateStates: [String: RateState] = [:]
    /// Applied in order, before the shared endpoint stage.
    private static let fieldRules: [(NSRegularExpression, String)] = [
        (
            try! NSRegularExpression(
                pattern: #"(?i)\b(currentProfile|title)=.*?(?=\s+[A-Za-z][A-Za-z0-9_-]*=|$)"#
            ),
            "$1=<redacted>"
        ),
        (
            try! NSRegularExpression(
                pattern: #"(?i)\b(commandLine|command|preview|payload|prompt|summary|target|endpoint|user|address|remoteHost|names|process|profile|session|spec|matchProcess|pane_current_command|path|env|environment|error)=('.*?'|".*?"|[^\s]+)"#
            ),
            "$1=<redacted>"
        ),
        (
            try! NSRegularExpression(
                pattern: #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#
            ),
            "<uuid>"
        ),
    ]
    /// Applied in order, after the shared endpoint stage.
    private static let trailingRules: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"failed\([^)]*\)"#), "failed(<redacted>)"),
        (try! NSRegularExpression(pattern: #" {2,}"#), " "),
    ]
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private struct RateState {
        var windowStart: Date
        var emitted: Int
        var suppressed: Int
    }

    static var logFileURL: URL {
        diagnosticsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    static var isVerboseEnabled: Bool {
        UserDefaults.standard.bool(forKey: verboseDiagnosticsDefaultsKey)
    }

    static var isScrollDiagnosticsEnabled: Bool {
        UserDefaults.standard.bool(forKey: scrollDiagnosticsDefaultsKey)
    }

    static func append(_ category: DiagnosticLogCategory, _ message: @autoclosure () -> String) {
        let recordedAt = Date()
        let rawMessage = message()
        let enqueuedAt = DispatchTime.now().uptimeNanoseconds
        queue.async {
            appendOnQueue(category, [rawMessage], recordedAt: recordedAt, enqueuedAt: enqueuedAt)
        }
    }

    /// One filesystem append for a sampling tick; retain individually bounded,
    /// sanitized and rate-limited records instead of truncating one huge line.
    static func appendSSHBatch(_ messages: [String]) {
        let recordedAt = Date()
        let enqueuedAt = DispatchTime.now().uptimeNanoseconds
        queue.async {
            appendOnQueue(.ssh, messages, recordedAt: recordedAt, enqueuedAt: enqueuedAt)
        }
    }

    static func appendApp(_ message: @autoclosure () -> String) {
        append(.app, message())
    }

    /// An error's case name without its payload (an enum's label), or its
    /// domain and code, for a `case=` field. `error=` is redacted because
    /// error values can carry text; these never do.
    static func caseName(of error: Error) -> String {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            return mirror.children.first?.label ?? String(describing: error)
        }
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code)"
    }

    static func appendAgentCenter(_ message: @autoclosure () -> String) {
        append(.agentCenter, message())
    }

    static func appendForwarding(_ message: @autoclosure () -> String) {
        append(.forwarding, message())
    }

    static func appendKnownHosts(_ message: @autoclosure () -> String) {
        append(.knownHosts, message())
    }

    static func appendKeys(_ message: @autoclosure () -> String) {
        append(.keys, message())
    }

    static func appendMosh(_ message: @autoclosure () -> String) {
        append(.mosh, message())
    }

    static func appendRestore(_ message: String) {
        append(.sessionRestore, message)
    }

    static func appendScroll(_ message: @autoclosure () -> String) {
        append(.scroll, message())
    }

    static func appendSSH(_ message: @autoclosure () -> String) {
        append(.ssh, message())
    }

    static func appendSpeech(_ message: @autoclosure () -> String) {
        append(.speech, message())
    }

    static func appendSwipePad(_ message: @autoclosure () -> String) {
        append(.swipePad, message())
    }

    static func appendTerminalPerformance(_ message: @autoclosure () -> String) {
        append(.terminalPerformance, message())
    }

    static func appendTmux(_ message: @autoclosure () -> String) {
        append(.tmux, message())
    }

    static func clear() {
        queue.sync {
            rateStates.removeAll(keepingCapacity: true)
            try? FileManager.default.removeItem(at: logFileURL)
        }
    }

    static func info() -> DiagnosticLogInfo {
        queue.sync {
            let url = logFileURL
            guard
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            else {
                return DiagnosticLogInfo(exists: false, byteCount: 0, modifiedAt: nil)
            }

            let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let modifiedAt = attributes[.modificationDate] as? Date
            return DiagnosticLogInfo(
                exists: true,
                byteCount: byteCount,
                modifiedAt: modifiedAt
            )
        }
    }

    /// A snapshot of the log for attaching to a message, read on the same
    /// serial queue the writers use so a rotation can never tear the read.
    /// Returns `nil` when the file is missing, empty, or unreadable — callers
    /// send the report without it rather than trapping on a force-unwrap. A
    /// log longer than `maxAttachmentBytes` is cut down to its tail at a line
    /// boundary, so an oversized attachment stays a parseable log instead of
    /// bouncing off a mail server.
    static func attachmentData() -> Data? {
        queue.sync { () -> Data? in
            guard
                let data = try? Data(contentsOf: logFileURL),
                !data.isEmpty
            else {
                return nil
            }

            guard data.count > maxAttachmentBytes else { return data }

            let tail = data.suffix(maxAttachmentBytes)
            guard let firstNewline = tail.firstIndex(of: UInt8(ascii: "\n")) else {
                return tail
            }

            return tail[tail.index(after: firstNewline)...]
        }
    }

    private static var diagnosticsDirectoryURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory

        return base.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    private static func appendOnQueue(_ category: DiagnosticLogCategory, _ rawMessages: [String], recordedAt: Date, enqueuedAt: UInt64) {
        let logQueueMs = Int((DispatchTime.now().uptimeNanoseconds - enqueuedAt) / 1_000_000)
        let manager = FileManager.default
        let directoryURL = diagnosticsDirectoryURL
        let fileURL = logFileURL
        do {
            var lines = ""
            for rawMessage in rawMessages {
                let safeMessage = bounded(sanitize(rawMessage))
                guard shouldEmit(category: category, message: safeMessage) else { continue }
                let signature = "\(category.rawValue):\(signature(for: safeMessage))"
                let rateLimitSummary = applyRateLimit(category: category, signature: signature)
                guard rateLimitSummary.shouldEmit else { continue }
                if let suppressionLine = rateLimitSummary.suppressionLine {
                    lines += suppressionLine
                }
                let queueNote = logQueueMs >= 50 ? " logQueueMs=\(logQueueMs)" : ""
                lines += "\(timestampFormatter.string(from: recordedAt)) [Tessera][\(category.rawValue)] \(safeMessage)\(queueNote)\n"
            }
            guard !lines.isEmpty else { return }
            try manager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )

            var payload = (shouldWriteHeader(fileURL: fileURL, manager: manager) ? headerLine() : "") + lines
            guard var data = payload.data(using: .utf8) else { return }

            if shouldRotate(fileURL: fileURL, appendingBytes: data.count) {
                let retainedTail = retainedTailPayload(fileURL: fileURL)
                try? manager.removeItem(at: fileURL)
                payload = headerLine()
                    + "\(timestamp()) [Tessera][DiagnosticLog] rotated retainedTailLines=\(retainedTail.lineCount) maxBytes=\(maxBytes)\n"
                    + retainedTail.payload
                    + lines
                guard let rotatedData = payload.data(using: .utf8) else { return }
                data = rotatedData
            }

            if !manager.fileExists(atPath: fileURL.path) {
                _ = manager.createFile(atPath: fileURL.path, contents: data)
                return
            }

            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            return
        }
    }

    private static func shouldWriteHeader(fileURL: URL, manager: FileManager) -> Bool {
        !manager.fileExists(atPath: fileURL.path)
            || ((try? manager.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0) == 0
    }

    private static func shouldRotate(fileURL: URL, appendingBytes: Int) -> Bool {
        guard
            let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
            let size = attributes[.size] as? NSNumber
        else {
            return false
        }

        return size.int64Value + Int64(appendingBytes) > maxBytes
    }

    private static func retainedTailPayload(fileURL: URL) -> (payload: String, lineCount: Int) {
        guard
            let data = try? Data(contentsOf: fileURL),
            !data.isEmpty
        else {
            return ("", 0)
        }

        let content = String(decoding: data, as: UTF8.self)
        let retainedLines = content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(retainedTailLineCount)
            .map { bounded(sanitize(String($0))) }

        guard !retainedLines.isEmpty else {
            return ("", 0)
        }

        return (retainedLines.joined(separator: "\n") + "\n", retainedLines.count)
    }

    private static func applyRateLimit(
        category: DiagnosticLogCategory,
        signature: String
    ) -> (shouldEmit: Bool, suppressionLine: String?) {
        let now = Date()
        var state = rateStates[signature] ?? RateState(
            windowStart: now,
            emitted: 0,
            suppressed: 0
        )
        var suppressionLine: String?

        if now.timeIntervalSince(state.windowStart) >= rateLimitWindow {
            if state.suppressed > 0 {
                suppressionLine = "\(timestamp()) [Tessera][DiagnosticLog] suppressed=\(state.suppressed) category=\(category.rawValue) signature='\(signature)' windowSeconds=\(Int(rateLimitWindow))\n"
            }
            state = RateState(windowStart: now, emitted: 0, suppressed: 0)
        }

        let maxEntries: Int
        switch category {
        case .ssh where signature.contains("latency-input-v3"):
            maxEntries = 240
        case .app where signature.contains("session-input"):
            maxEntries = 240
        case .agentCenter, .scroll:
            // Lifecycle/tool transitions and gesture frames are bounded at
            // their producers. Preserve a complete short repro timeline.
            maxEntries = 240
        default:
            maxEntries = maxEntriesPerSignaturePerWindow
        }
        guard state.emitted < maxEntries else {
            state.suppressed += 1
            rateStates[signature] = state
            return (false, nil)
        }

        state.emitted += 1
        rateStates[signature] = state
        return (true, suppressionLine)
    }

    private static func shouldEmit(category: DiagnosticLogCategory, message: String) -> Bool {
        if isVerboseEnabled {
            return true
        }

        switch category {
        case .agentCenter, .app, .forwarding, .knownHosts, .keys, .ssh, .speech:
            return true
        case .sessionRestore:
            return shouldEmitStandardRestore(message)
        case .scroll:
            return isScrollDiagnosticsEnabled
        case .mosh:
            return shouldEmitStandardMosh(message)
        case .swipePad:
            return shouldEmitStandardSwipePad(message)
        case .terminalPerformance:
            // The producer is itself gated by verbose diagnostics and emits
            // one bounded aggregate per output burst. Never add this sampling
            // path to standard diagnostics implicitly.
            return false
        case .tmux:
            return shouldEmitStandardTmux(message)
        }
    }

    private static func shouldEmitStandardRestore(_ message: String) -> Bool {
        if message.hasPrefix("persist-include ")
            || message.hasPrefix("persist-finished ")
            || message.hasPrefix("selected-changed ")
            || message.hasPrefix("session-state ") {
            return false
        }
        return true
    }

    private static func shouldEmitStandardMosh(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("failed")
            || lower.contains("error")
            || lower.contains("rejected")
            || lower.contains("invalid")
            || lower.contains("cancelled")
            || lower.contains("degraded")
            || lower.contains("hostkey")
            || lower.contains("host-key") {
            return true
        }

        return message.hasPrefix("connect begin ")
            || message.hasPrefix("connect result=")
            || message.hasPrefix("bootstrap begin ")
            || message.hasPrefix("bootstrap success ")
            || message.hasPrefix("bootstrap retry ")
            || message.hasPrefix("driver connected ")
            || message.hasPrefix("driver finished ")
            || message.hasPrefix("driver transport reachability=")
            || message.hasPrefix("mosh launch overlay dismissed ")
            || message.hasPrefix("mosh tmux sidechannel reconnect loop ended ")
    }

    private static func shouldEmitStandardSwipePad(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("failed")
            || lower.contains("invalid")
            || lower.contains("refused")
            || lower.contains("rejected")
            || lower.contains("error") {
            return true
        }

        return message.hasPrefix("profile-store ")
            || message.hasPrefix("resolve fallback ")
            || message.hasPrefix("plain-ssh detect failed ")
            || message.hasPrefix("tmux-response failure ")
            || message.hasPrefix("provider mosh source=ssh-sidecar transition=recovered ")
    }

    private static func shouldEmitStandardTmux(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("failed")
            || lower.contains("rejected")
            || lower.contains("retry exhausted")
            || lower.contains("dropped")
            || lower.contains("unknown")
            || lower.contains("not-in-tmux")
            || lower.contains("no-active-pane")
            // Root-cause markers for a host whose tmux mangles command
            // replies (2026-08-17 field report): rare, bounded, and the
            // exact evidence a stuck-launch report needs.
            || lower.contains("separator-probe")
            || lower.contains("fallback engaged")
            || lower.contains("force-recovery")
            || lower.contains("grid-authority")
    }

    private static func sanitize(_ message: String) -> String {
        // First stage is the shared redaction authority
        // (`TesseraSessionCore.SensitiveDataRedaction`, reached through this
        // app's `SensitiveDataRedactor` name): the mosh CONNECT-line and
        // bare-key patterns, in that order.
        //
        // The shared list's two later stages are deliberately NOT applied
        // here. `credentialAssignment` keys on the literal word `token`,
        // which this file's own traces use for numeric correlation counters
        // (`token=` in the SwipePad and tmux launch lines) — redacting those
        // would cost the correlation the lines exist for, exactly as
        // `LaunchDiagnosticsPrivacyTests` documents for `nameHash=`.
        // `endpointIdentifier` IS applied, but below, where it has always
        // run: after the field allowlists, which would otherwise see
        // `<redacted-endpoint>` as a field's value, and before `failed(…)`.
        // It is the shared stage itself, not a copy: a copy kept the old
        // `\S+@\S+`, which erased every `(@3` and `=@3` window id the shared
        // rule was narrowed to keep.
        var sanitized = SensitiveDataRedactor.redact(message)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")

        for (expression, template) in fieldRules {
            sanitized = replacingMatches(in: sanitized, expression: expression, template: template)
        }
        sanitized = SensitiveDataRedactor.redactEndpoints(sanitized)
        for (expression, template) in trailingRules {
            sanitized = replacingMatches(in: sanitized, expression: expression, template: template)
        }
        return sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #if DEBUG
    /// Exercises the exact diagnostic-file boundary without mutating the
    /// user's diagnostic log from a unit test.
    static func sanitizedMessageForTesting(_ message: String) -> String {
        sanitize(message)
    }
    #endif

    private static func bounded(_ message: String) -> String {
        guard message.count > maxLineCharacters else {
            return message
        }
        return String(message.prefix(maxLineCharacters)) + "... truncated"
    }

    private static func signature(for message: String) -> String {
        let tokens = message
            .split(separator: " ")
            .prefix(4)
            .map { token in
                String(token.map { $0.isNumber ? "#" : $0 })
            }
        return tokens.isEmpty ? "empty" : tokens.joined(separator: " ")
    }

    private static func replacingMatches(
        in string: String,
        expression: NSRegularExpression,
        template: String
    ) -> String {
        let range = NSRange(location: 0, length: (string as NSString).length)
        return expression.stringByReplacingMatches(
            in: string,
            options: [],
            range: range,
            withTemplate: template
        )
    }

    private static func headerLine() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(timestamp()) [Tessera][DiagnosticLog] file-created version=\(version) build=\(build) maxBytes=\(maxBytes) lineLimit=\(maxLineCharacters) rateWindowSeconds=\(Int(rateLimitWindow)) verbose=\(isVerboseEnabled)\n"
    }

    private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}

struct DiagnosticsSettingsView: View {
    @Environment(\.designTokens) private var T
    @AppStorage(DiagnosticLogStore.verboseDiagnosticsDefaultsKey) private var verboseDiagnostics = false
    @AppStorage(DiagnosticLogStore.scrollDiagnosticsDefaultsKey) private var scrollDiagnostics = false

    var onUploadLog: () -> Void

    @State private var logInfo = DiagnosticLogStore.info()
    @State private var mailComposerVisible = false
    @State private var mailUnavailableVisible = false
    @State private var logShareVisible = false
    /// Snapshotted when the composer is presented, because
    /// `MFMailComposeViewController` refuses edits once it is on screen.
    @State private var mailAttachment: Data?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $verboseDiagnostics) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Verbose Diagnostics")
                        Text("Full tmux, Mosh, SwipePad, and restore trace")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $scrollDiagnostics) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Scroll Diagnostics")
                        Text("Include ScrollDiag lines in exported logs")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                logActions
            } header: {
                Text("Debug Log")
            } footer: {
                Text("\(logInfo.displaySize) · updated \(logInfo.displayUpdatedAt)")
            }
        }
        .formStyle(.grouped)
        .systemShareSheet(isPresented: $logShareVisible) {
            [DiagnosticLogStore.logFileURL]
        }
        .sheet(isPresented: $mailComposerVisible) {
            DiagnosticsMailComposer(
                recipient: developerEmailAddress,
                subject: mailSubject,
                body: mailBody(attachmentBytes: mailAttachment?.count),
                attachment: mailAttachment,
                attachmentFileName: diagnosticLogFileName
            ) { result in
                DiagnosticLogStore.appendApp(
                    "diagnostics mail composer finished result=\(Self.label(for: result))"
                )
                mailComposerVisible = false
                mailAttachment = nil
                refresh()
            }
        }
        .sheet(isPresented: $mailUnavailableVisible) {
            DiagnosticsMailUnavailableSheet(address: developerEmailAddress)
        }
        .onAppear {
            refresh()
        }
        .onChange(of: verboseDiagnostics) { _, enabled in
            DiagnosticLogStore.appendApp("diagnostics verbose changed enabled=\(enabled)")
            refresh()
        }
        .onChange(of: scrollDiagnostics) { _, enabled in
            DiagnosticLogStore.appendApp("diagnostics scroll changed enabled=\(enabled)")
            refresh()
        }
        .stackBoundary()
    }

    /// The exported file's actual name — the same on every device in every
    /// language, so it is never a translatable key.
    private let diagnosticLogFileName = "tessera-diagnostics.log"

    /// Where reports go. An address is data, not prose, so it is never a
    /// translatable key either.
    private let developerEmailAddress = "dev@bambouville.com"

    @ViewBuilder private var logActions: some View {
        Button("Export Log", systemImage: "square.and.arrow.up") {
            logShareVisible = true
        }
        .disabled(logInfo.isEmpty)

        Button("Upload Log") {
            onUploadLog()
            refresh()
        }
        .disabled(logInfo.isEmpty)

        Button("Send to Developer") { presentDeveloperMail() }
            .disabled(logInfo.isEmpty)

        Button("Refresh", action: refresh)

        Button("Clear", role: .destructive) {
            DiagnosticLogStore.clear()
            refresh()
        }
        .disabled(logInfo.isEmpty)
    }

    private func refresh() {
        logInfo = DiagnosticLogStore.info()
    }

    /// Hands the log to Mail when iOS has an account to send it from. Without
    /// one — no account configured, or a simulator that never has one —
    /// `canSendMail()` is false and the composer would come up blank, so the
    /// sheet points at "export log" and spells out the address instead.
    private func presentDeveloperMail() {
        guard MFMailComposeViewController.canSendMail() else {
            DiagnosticLogStore.appendApp("diagnostics mail unavailable canSendMail=false")
            mailUnavailableVisible = true
            return
        }

        mailAttachment = DiagnosticLogStore.attachmentData()
        DiagnosticLogStore.appendApp(
            "diagnostics mail composer presented attachmentBytes=\(mailAttachment?.count ?? 0)"
        )
        mailComposerVisible = true
    }

    /// The subject and the signature block are read by the developer, not by
    /// the user, so they stay English for the same reason the diagnostics log
    /// does — a translated bug report is harder to act on, not easier.
    /// `String(localized:)` is deliberately absent from both.
    private var mailSubject: String {
        "Tessera diagnostics \(versionLine)"
    }

    /// The opening line is the exception: it is an instruction the *user*
    /// reads and acts on in the compose sheet before sending, so it is
    /// translated even though everything below the separator is not.
    private func mailBody(attachmentBytes: Int?) -> String {
        let attachmentLine = attachmentBytes.map { "\(diagnosticLogFileName) attached (\($0) bytes)" }
            ?? "\(diagnosticLogFileName) could not be read — nothing attached"
        let prompt = String(
            localized: "Describe what happened above this line.",
            comment: "First line of the diagnostics report email, addressed to the user composing it"
        )

        return """
        \(prompt)

        --
        Tessera \(versionLine)
        \(deviceModelIdentifier) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)
        \(attachmentLine)
        """
    }

    private var versionLine: String {
        "v\(AppVersion.marketing ?? "0.0.0") (build \(AppVersion.build ?? "0"))"
    }

    /// The hardware identifier ("iPad16,3"), not the marketing name: it is
    /// what pins a rendering or performance report to a chip, and UIKit has no
    /// API for it.
    private var deviceModelIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func label(for result: MFMailComposeResult) -> String {
        switch result {
        case .cancelled: return "cancelled"
        case .saved: return "saved"
        case .sent: return "sent"
        case .failed: return "failed"
        @unknown default: return "unknown"
        }
    }
}

/// Wraps the system mail composer so a diagnostics report can leave the app
/// without the user hand-assembling one. Every field is set before the
/// controller is presented — `MFMailComposeViewController` throws if they are
/// touched afterwards — which is why `updateUIViewController` does nothing.
private struct DiagnosticsMailComposer: UIViewControllerRepresentable {
    let recipient: String
    let subject: String
    let body: String
    let attachment: Data?
    let attachmentFileName: String
    let onFinish: (MFMailComposeResult) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let composer = MFMailComposeViewController()
        composer.mailComposeDelegate = context.coordinator
        composer.setToRecipients([recipient])
        composer.setSubject(subject)
        composer.setMessageBody(body, isHTML: false)

        if let attachment {
            composer.addAttachmentData(
                attachment,
                mimeType: "text/plain",
                fileName: attachmentFileName
            )
        }

        return composer
    }

    func updateUIViewController(
        _ uiViewController: MFMailComposeViewController,
        context: Context
    ) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: (MFMailComposeResult) -> Void

        init(onFinish: @escaping (MFMailComposeResult) -> Void) {
            self.onFinish = onFinish
        }

        func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: Error?
        ) {
            onFinish(result)
        }
    }
}

/// Shown when iOS has no account the composer could send from. The log is
/// still reachable through "export log", so this hands over the destination
/// address rather than leaving the button looking broken.
private struct DiagnosticsMailUnavailableSheet: View {
    /// Resolved by the caller so the address stays a single constant.
    let address: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.designTokens) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tessera can't open a message because this device has no mail account. Use “export log” to save the diagnostics log, then send the file from any mail app to this address:")
                .font(Typography.ui(size: 13))
                .foregroundStyle(T.fgMuted)
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: address)
                .font(Typography.code(size: 13, weight: .medium))
                .foregroundStyle(T.fg)
                .textSelection(.enabled)


            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(T.presentationBg)
        .modifier(NativeSheetChrome(title: Text("Mail Not Set Up"), onClose: { dismiss() }))
        .stackBoundary()
    }
}

/// Plain in the sidebar (see `SettingsCategoryList.categoryRow`); the grouped
/// page keeps the system list row style, whose cards already take clicks.
private struct SettingsCategoryRowButtonStyle: PrimitiveButtonStyle {
    let isSidebar: Bool

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if isSidebar {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(.plain)
        } else {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(.automatic)
        }
    }
}
