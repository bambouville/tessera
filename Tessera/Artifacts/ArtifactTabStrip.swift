import SwiftUI
import TesseraArtifactsCore

/// Safari's tab bar: one rounded track across the chrome band, its tabs
/// equal segments that shrink to share it and scroll only past a minimum
/// width. The selected segment is lifted and carries Close; another tab
/// shows Close under the pointer. The toolbar row above carries New Tab and
/// Tab Overview; the strip hides in the overview.
@MainActor
struct ArtifactTabStrip: View {
    @Environment(\.designTokens) private var T
    @Environment(\.displayScale) private var displayScale
    let store: any ArtifactsBrowserStore
    let onSelect: (String) -> Void
    @State private var hoveredTabID: String?

    /// The drawn segment; its controls keep the full 44 pt lane.
    private static let segmentHeight: CGFloat = 32
    private static let segmentCorner: CGFloat = 8
    /// The track's padding around the segments.
    private static let trackInset: CGFloat = 3
    /// The leading slot Close takes on the selected or hovered segment: a
    /// whole 44 pt target, reserved on every segment so titles don't move
    /// as it comes and goes.
    private static let closeSlot: CGFloat = 44

    var body: some View {
        let tabs = store.state.tabs
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                        stripTab(tab, count: tabs.count, previousID: index > 0 ? tabs[index - 1].id : nil)
                            .id(tab.id)
                    }
                }
                .padding(.horizontal, Self.trackInset)
                .preventHiddenStatusBarScrollToTop()
            }
            // Tabs that share the track exactly don't bounce; past the
            // minimum width the track scrolls, and follows the selection.
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onChange(of: store.state.selectedID, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
            // A narrower strip (a smaller window, or the sidebar opening
            // beside the browser) can leave the selected segment past its
            // edge; bring it back into view. Follow the scroll view's own
            // width, not the strip's layout: an animated resize reaches the
            // scroll view frame by frame, and a scroll clamps to the end the
            // current width allows, so following the layout's final width
            // left a selection near the end cut off at the old, wider end.
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.width } action: { old, new in
                guard old != new, let id = store.state.selectedID else { return }
                proxy.scrollTo(id, anchor: .center)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: Self.segmentCorner + Self.trackInset, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
                .frame(height: Self.segmentHeight + 2 * Self.trackInset)
        }
        // Bound the horizontal scroller's vertical proposal; every segment
        // keeps a complete 44 pt interaction lane.
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 44)
        .padding(.horizontal, 8)
        .accessibilityIdentifier("artifacts-tab-strip")
    }

    private var selectedFill: Color {
        T.isLight ? T.opaquePanelBg : Color(uiColor: .systemGray3)
    }

    private func stripTab(_ tab: ArtifactTab, count: Int, previousID: String?) -> some View {
        let selected = store.state.selectedID == tab.id
        let hovered = hoveredTabID == tab.id
        let showsClose = selected || hovered
        // Safari's thin rules part plain tabs; a lifted or hovered one needs none.
        let showsDivider = previousID.map { previous in
            !selected && !hovered && previous != store.state.selectedID && previous != hoveredTabID
        } ?? false
        let shape = ArtifactTabSegmentShape(height: Self.segmentHeight, cornerRadius: Self.segmentCorner)
        let inset = Self.trackInset
        let scale = displayScale
        return Button { onSelect(tab.id) } label: {
            tabLabel(tab, selected: selected)
                .foregroundStyle(selected ? T.fg : T.fgMuted)
                .chromeBarTextCap()
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("artifacts-tab-\(tab.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(Text(verbatim: tabDetail(tab)))
        // Equal segments: the track's width shared by every tab, down to a
        // minimum past which the track scrolls.
        .containerRelativeFrame(.horizontal) { length, _ in
            ArtifactsBrowserPresentation.tabSegmentWidth(trackWidth: length - 2 * inset, count: count, scale: scale)
        }
        .overlay(alignment: .leading) {
            if showsDivider {
                Rectangle().fill(T.fgFaint).frame(width: 1, height: 16).offset(x: -0.5)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .leading) {
            if showsClose {
                Button { store.close(tab.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(T.fgMuted)
                        .frame(width: Self.closeSlot, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(tab.title)")
                .accessibilityIdentifier(selected ? "artifacts-close-\(tab.id)" : "artifacts-strip-close-\(tab.id)")
            }
        }
        .background {
            if selected { shape.fill(selectedFill) }
            else if hovered { shape.fill(Color(uiColor: .quaternarySystemFill)) }
        }
        .onHover { hovering in
            if hovering { hoveredTabID = tab.id }
            else if hoveredTabID == tab.id { hoveredTabID = nil }
        }
        .draggable(tab.id)
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first, store.tab(id) != nil, id != tab.id else { return false }
            store.moveTab(id, before: tab.id)
            return true
        }
        .modifier(ArtifactTabStripMenu(store: store, tab: tab, shape: shape))
        .stackBoundary()
    }

    /// Kind icon and title, centred as Safari's are, clear of Close's slot.
    /// The host follows the title only when both fit.
    private func tabLabel(_ tab: ArtifactTab, selected: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ArtifactsBrowserPresentation.kindSymbol(tab))
                .font(.system(size: 11))
            if tab.unseenChange {
                Circle().fill(T.fg).frame(width: 4, height: 4)
                    .accessibilityLabel("Unseen change")
            }
            ViewThatFits(in: .horizontal) {
                tabTitle(tab, selected: selected, detail: true)
                tabTitle(tab, selected: selected, detail: false)
            }
            if tab.pinned {
                Image(systemName: "pin.fill").font(.system(size: 8))
            }
        }
        .padding(.leading, Self.closeSlot)
        .padding(.trailing, 12)
    }

    private func tabTitle(_ tab: ArtifactTab, selected: Bool, detail: Bool) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: tab.title)
                .font(ArtifactsBrowserPresentation.titleFont(tab, size: 12, weight: selected ? .medium : .regular))
                .lineLimit(1)
            if detail {
                // Read as the button's value, which holds whether or not it shows.
                Text(verbatim: tabDetail(tab))
                    .font(Typography.ui(size: 10))
                    .foregroundStyle(T.fgDim)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
    }

    /// The page's label, if any, and the host: what the title doesn't say.
    private func tabDetail(_ tab: ArtifactTab) -> String {
        [ArtifactsBrowserPresentation.webLabel(tab), tab.hostLabel].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A tab's drawn segment: the middle of its 44 pt lane, rounded.
private struct ArtifactTabSegmentShape: Shape {
    var height: CGFloat
    var cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let inset = max(0, (rect.height - height) / 2)
        return Path(roundedRect: rect.insetBy(dx: 0, dy: inset), cornerRadius: cornerRadius, style: .continuous)
    }
}

@MainActor
struct ArtifactTabNavigationButtons: View {
    let store: any ArtifactsBrowserStore
    let onSelect: (String) -> Void

    var body: some View {
        Group {
            ArtifactChromeButton(symbol: "chevron.left.square", label: "Previous Tab", enabled: store.state.tabs.count > 1) {
                move(-1)
            }
            ArtifactChromeButton(symbol: "chevron.right.square", label: "Next Tab", enabled: store.state.tabs.count > 1) {
                move(1)
            }
        }
    }

    private func move(_ offset: Int) {
        if let id = ArtifactsBrowserPresentation.adjacentTabID(
            tabs: store.state.tabs, selectedID: store.state.selectedID, offset: offset
        ) { onSelect(id) }
    }
}

/// The segment's context menu: the system's own lift, which a drag
/// continues into a reorder, as Safari's tabs do (a custom preview opened
/// the menu and press-and-drag never moved the tab). A DEBUG launch with
/// TESSERA_TAB_STRIP_NO_MENU=1 leaves it off for the reorder UI test:
/// XCUITest's press-and-drag can't carry a drag out of a presented context
/// menu, as a finger does.
private struct ArtifactTabStripMenu: ViewModifier {
    let store: any ArtifactsBrowserStore
    let tab: ArtifactTab
    let shape: ArtifactTabSegmentShape
    func body(content: Content) -> some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TESSERA_TAB_STRIP_NO_MENU"] == "1" {
            content
        } else {
            menu(content)
        }
        #else
        menu(content)
        #endif
    }

    private func menu(_ content: Content) -> some View {
        content.contextMenu { ArtifactTabMenuActions(store: store, tab: tab) }
            .contentShape(.contextMenuPreview, shape)
            .contentShape(.dragPreview, shape)
    }
}
