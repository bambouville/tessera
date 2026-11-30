import SwiftUI
import TesseraArtifactsCore

/// The browser only reads presentation and sends explicit user actions. A
/// DEBUG fixture can supply the same surface without owning a connection.
@MainActor
protocol ArtifactsBrowserStore: AnyObject {
    var state: ArtifactsState { get }
    var browserReading: ArtifactBrowserReadingStore { get }
    var selectedTab: ArtifactTab? { get }
    /// Whether the browser shows its overview rather than the selected tab.
    /// The store outlives every browser view, so an app-tab switch that
    /// rebuilds the view comes back to what the user left.
    var showsBrowserOverview: Bool { get set }
    var quickOpenHosts: [ArtifactsQuickOpenHost] { get }
    func tab(_ id: String) -> ArtifactTab?
    func overview(query: String) -> ArtifactsOverview
    func documentReview(_ tabID: String) -> DocumentReviewModel?
    func changesetReview(_ tabID: String) -> ChangesetReviewModel?
    func content(for tabID: String) -> ArtifactContent
    func presentation(for tabID: String) -> ArtifactsCachePresentation
    func isLive(hostID: String) -> Bool
    func select(_ tabID: String)
    func moveTab(_ tabID: String, before destinationID: String)
    func close(_ tabID: String)
    func closeAll(hostID: String)
    func setPinned(_ tabID: String, _ pinned: Bool)
    func setFilter(_ filter: ArtifactsFilter)
    func refresh(_ tabID: String)
    func noteVisible(_ tabID: String?)
    func noteOverviewVisible(_ id: UUID, _ visible: Bool)
    func titleLearned(_ tabID: String, _ title: String)
    func webNavigationCommitted(_ tabID: String, url: URL, target: ArtifactsTarget, sameDocument: Bool)
    func canKeepAsRule(_ tabID: String) -> Bool
    func keepAsRule(_ tabID: String)
    func quickOpenSuggestions(_ input: String, currentHostID: String?) -> [ArtifactsSuggestion]
    /// A typed or picked address. `.newTab` always opens a new tab;
    /// `.navigate` shows it in that tab, where its kind allows.
    func quickOpen(_ input: String, currentHostID: String?, placement: ArtifactOpenPlacement) async -> ArtifactQuickOpenOutcome
    /// Nil unless the tab's host is connected in a terminal but not over
    /// Files, and the tab is a file, or a page on a mosh host with no SSH
    /// connection to forward it.
    func filesReconnect(for tabID: String) -> ArtifactFilesReconnect?
    /// Opens that Files connection, as opening Files does: only ever from a
    /// refresh the user asked for, since a tab never reconnects on its own.
    func connectFiles(_ tabID: String)
    /// ⌘⇧T, from a small in-memory stack of closed tabs.
    var canReopenClosedTab: Bool { get }
    @discardableResult func reopenClosedTab() -> String?
    func shareableFile(for tabID: String) -> ArtifactFileShare
    /// Counts the address submissions that sent a page tab somewhere, so
    /// its web view goes there even when the tab's target is unchanged
    /// (the page had followed a link away from it).
    func pageNavigation(for tabID: String) -> Int
    func openExternal(_ url: URL, from tab: ArtifactTab)
    /// Native file links replace this tab; another host or web route opens separately.
    @discardableResult func openDocumentLink(_ request: ArtifactOpenRequest, from tab: ArtifactTab) -> Bool
    func canLoadThroughHost(_ tabID: String, url: URL, networkFailure: Bool) -> Bool
    func loadThroughHost(_ tabID: String, url: URL, networkFailure: Bool)
    func throughHostProxy(_ tabID: String) -> ArtifactThroughHostProxy?
}

/// Where a tab the user asked for goes.
enum ArtifactOpenPlacement: Equatable {
    /// A picked suggestion opens or focuses its current document.
    case automatic
    /// ⌘T, +, or the overview's open field.
    case newTab
    /// The tab whose address was edited. A tab keeps its host and an agent
    /// edit's snapshot cannot be retargeted, so an address on another host,
    /// or typed on an agent edit, opens as a new tab instead.
    case navigate(tabID: String)
}

/// What a tab's share control offers.
enum ArtifactFileShare: Equatable {
    /// Not a file: a forwarded page or an agent edit has no file to send.
    case none
    /// The complete cached copy, with its own name.
    case ready(URL)
    /// A file without a complete copy yet, and why.
    case unavailable(String)
}

/// Closed tabs for reopening, newest last, bounded.
struct ArtifactClosedTabStack {
    static let capacity = 20
    private(set) var tabs: [ArtifactTab] = []

    mutating func push(_ tab: ArtifactTab) {
        tabs.append(tab)
        if tabs.count > Self.capacity { tabs.removeFirst(tabs.count - Self.capacity) }
    }

    mutating func pop() -> ArtifactTab? { tabs.popLast() }

    mutating func retain(where keep: (ArtifactTab) -> Bool) { tabs.removeAll { !keep($0) } }

    func contains(where predicate: (ArtifactTab) -> Bool) -> Bool { tabs.contains(where: predicate) }
}

/// A file tab's way back to fresh content while its host's terminal is
/// connected and Files is not.
enum ArtifactFilesReconnect: Equatable {
    case available
    case connecting
    case failed(String)
}

extension ArtifactsBrowserStore {
    func moveTab(_ tabID: String, before destinationID: String) {}
    func documentReview(_ tabID: String) -> DocumentReviewModel? { nil }
    func changesetReview(_ tabID: String) -> ChangesetReviewModel? { nil }
    func noteOverviewVisible(_ id: UUID, _ visible: Bool) {}
    func filesReconnect(for tabID: String) -> ArtifactFilesReconnect? { nil }
    func connectFiles(_ tabID: String) {}
    var canReopenClosedTab: Bool { false }
    @discardableResult func reopenClosedTab() -> String? { nil }
    func shareableFile(for tabID: String) -> ArtifactFileShare { .none }
    func pageNavigation(for tabID: String) -> Int { 0 }
    func openExternal(_ url: URL, from tab: ArtifactTab) {}
    func openDocumentLink(_ request: ArtifactOpenRequest, from tab: ArtifactTab) -> Bool { false }
    func canLoadThroughHost(_ tabID: String, url: URL, networkFailure: Bool) -> Bool { false }
    func loadThroughHost(_ tabID: String, url: URL, networkFailure: Bool) {}
    func throughHostProxy(_ tabID: String) -> ArtifactThroughHostProxy? { nil }

    /// A failed load is worth another try while its host is reachable. A
    /// page counts as refreshable only once forwarded, so this is the way
    /// back for one whose forward failed.
    func canRetry(_ tabID: String) -> Bool {
        guard case .unavailable(.failed) = content(for: tabID), let tab = tab(tabID) else { return false }
        return isLive(hostID: tab.hostID)
    }

    /// Refresh controls also reconnect a connected terminal's host over Files.
    func canRefreshOrReconnect(_ tabID: String) -> Bool {
        if presentation(for: tabID).canRefresh || canRetry(tabID) { return true }
        switch filesReconnect(for: tabID) {
        case .available?, .failed?: return true
        case .connecting?, nil: return false
        }
    }
}

extension ArtifactsStore: ArtifactsBrowserStore {}

struct ArtifactChromeButton: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    let symbol: String
    let label: LocalizedStringKey
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(enabled ? T.fgMuted : T.fgFaint)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .chromeHover(appearance?.chromeMaterial ?? .highestSupported, isEnabled: enabled)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

private struct ArtifactsChromeSurface: ViewModifier {
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T

    func body(content: Content) -> some View {
        content
            // Shared bars meet the reader/pane edges; keep their rectangular
            // geometry without an opaque panel masking the selected material.
            .floatingGlass((appearance?.chromeMaterial ?? .highestSupported), tint: T.sidebarBg,
                           solidFill: T.opaquePanelBg, in: Rectangle())
            .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 0.5) }
    }
}

extension View {
    func artifactsChromeSurface() -> some View { modifier(ArtifactsChromeSurface()) }
}

extension ArtifactsBrowserStore {
    func webNavigationCommitted(_ tabID: String, url: URL, target: ArtifactsTarget, sameDocument: Bool) {}
}


private struct ArtifactFloatingCapsule: ViewModifier {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.designTokens) private var T
    var interactive = false

    func body(content: Content) -> some View {
        content
            .floatingGlass(appearance.chromeMaterial.resolved, tint: T.sidebarBg,
                           solidFill: T.opaquePanelBg, in: Capsule(), interactive: interactive)
            .chromeBorder(appearance.chromeMaterial.resolved, color: T.border, in: Capsule())
    }
}

/// Like FilesPanelView, arm at touch-down, hold through the preview's lifetime,
/// and linger after dismissal while UIKit restores the suppressed backdrop.
///
/// A view holding the row itself, not a `ViewModifier`: the preview is hosted
/// apart from the row, where a modifier's `content` placeholder draws nothing
/// (the row lifted as a blank card, or a dot when it had no ideal size).
private struct ArtifactRowContextMenu<Row: View, MenuContent: View>: View {
    let row: Row
    var capsule: Bool
    @ViewBuilder var menu: () -> MenuContent
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @State private var armed = false
    @State private var previewVisible = false
    @State private var release: Task<Void, Never>?
    @State private var failsafe: Task<Void, Never>?
    /// The row's laid-out size: a row built from flexible frames has no ideal size of its own.
    @State private var size: CGSize = .zero

    var body: some View {
        if capsule {
            // A tab capsule: the system's own lift, which a drag continues into
            // a reorder, as Safari's tabs do. UIKit drags only from a targeted
            // preview; a custom preview (below) opened the menu and the strip's
            // press-and-drag never moved the tab.
            row.contextMenu { menu() }
                .contentShape(.contextMenuPreview, Capsule())
                .contentShape(.dragPreview, Capsule())
        } else {
            menuRow
        }
    }

    private var menuRow: some View {
        row
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .background {
                if armed {
                    if capsule { Capsule().fill(T.opaquePanelBg) }
                    else { Rectangle().fill(T.opaquePanelBg) }
                }
            }
            // No touch-down sensor here: a zero-distance drag on the same view as
            // `.contextMenu` keeps the long press from opening the menu. The preview
            // arms the backstop as the row lifts; a container that needs touch-down
            // arming (FilesPanelView, DocumentReviewView) attaches its own sensor.
            .contextMenu { menu() } preview: {
                row
                    .frame(width: size.width > 0 ? size.width : nil, height: size.height > 0 ? size.height : nil)
                    .background(T.opaquePanelBg)
                    .clipShape(capsule ? AnyShape(Capsule()) : AnyShape(Rectangle()))
                    // The preview's own host: carry what the row reads.
                    .environment(\.designTokens, T)
                    .environment(appearance)
                    .onAppear { previewVisible = true; arm() }
                    .onDisappear { previewVisible = false; scheduleRelease() }
            }
            .onDisappear { release?.cancel(); failsafe?.cancel(); armed = false; previewVisible = false }
    }
    private func arm() {
        armed = true; release?.cancel(); failsafe?.cancel()
        failsafe = Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled, !previewVisible { armed = false }
        }
    }
    private func scheduleRelease() {
        release?.cancel()
        release = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            if !Task.isCancelled, !previewVisible { armed = false }
        }
    }
}

extension View {
    /// `interactive`: a group of controls whose Liquid Glass answers a press.
    func artifactFloatingCapsule(interactive: Bool = false) -> some View { modifier(ArtifactFloatingCapsule(interactive: interactive)) }
    func artifactRowContextMenu<MenuContent: View>(capsule: Bool = false, @ViewBuilder menu: @escaping () -> MenuContent) -> some View {
        ArtifactRowContextMenu(row: self, capsule: capsule, menu: menu)
    }
}

private struct ArtifactBrowserChromeInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var artifactBrowserChromeTopInset: CGFloat {
        get { self[ArtifactBrowserChromeInsetKey.self] }
        set { self[ArtifactBrowserChromeInsetKey.self] = newValue }
    }
}

struct ArtifactBrowserChromeHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
