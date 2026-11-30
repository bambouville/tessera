import SwiftUI
import TesseraArtifactsCore

/// An address being edited in this bar, and what its keys do.
struct ArtifactAddressEditing {
    let entry: ArtifactAddressEntry
    let submit: () -> Void
    let cancel: () -> Void
}

extension EnvironmentValues {
    /// The regular shell's sidebar is shown: the address bar's sidebar
    /// toggle hides it (`artifactsRevealSidebar` shows it again).
    @Entry var artifactsHideSidebar: DuoSwitcherAction? = nil
}

/// Regular widths: the sidebar toggle, back, forward, the address field,
/// reload, share, new tab, tab overview and the tab's actions, one row. A
/// phone: back to the overview, the address and close.
@MainActor
struct ArtifactAddressBar: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.duoTitleSwitcher) private var openSwitcher
    @Environment(\.artifactsRevealSidebar) private var revealSidebar
    @Environment(\.artifactsHideSidebar) private var hideSidebar
    let store: any ArtifactsBrowserStore
    let tab: ArtifactTab?
    let webModel: ArtifactWebViewModel?
    var compact = false
    var showsOverview = false
    let editing: ArtifactAddressEditing?
    let onEditAddress: () -> Void
    var onNewTab: () -> Void = {}
    var onOverview: () -> Void = {}
    var onBackToOverview: (() -> Void)?
    let onRefresh: () -> Void
    var shareRequest: Binding<ArtifactFileShareRequest?> = .constant(nil)

    var body: some View {
        HStack(spacing: 8) {
            navigationGroup
                .artifactFloatingCapsule(interactive: true)
            if let editing {
                ArtifactAddressEditor(editing: editing, compact: compact)
            } else {
                address
            }
            if compact {
                compactTrailing.artifactFloatingCapsule(interactive: true)
            } else {
                trailingGroup.artifactFloatingCapsule(interactive: true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .stackBoundary()
    }

    private var navigationGroup: some View {
        HStack(spacing: 0) {
            if compact {
                ArtifactChromeButton(symbol: "chevron.left", label: "Artifacts Overview") {
                    if let editing { editing.cancel() } else { onBackToOverview?() }
                }.accessibilityIdentifier("artifacts-overview-back")
            } else {
                // Shown or hidden, the sidebar keeps one toggle here, so there
                // is always a visible way back to Agents and Hosts.
                if let revealSidebar {
                    ArtifactChromeButton(symbol: "sidebar.left", label: "Show Sidebar") { revealSidebar() }
                        .accessibilityIdentifier("artifacts-show-sidebar")
                } else if let hideSidebar {
                    ArtifactChromeButton(symbol: "sidebar.left", label: "Hide Sidebar") { hideSidebar() }
                        .accessibilityIdentifier("artifacts-hide-sidebar")
                }
                ArtifactPageHistoryButtons(model: webModel)
            }
        }
    }

    private var compactTrailing: some View {
        HStack(spacing: 0) {
            if editing == nil { commentButton }
            if let openSwitcher, editing == nil {
                ArtifactChromeButton(symbol: "chevron.down", label: "Switcher") { openSwitcher() }
                    .accessibilityIdentifier("artifacts-title-switcher")
            }
            if let tab {
                ArtifactChromeButton(symbol: "xmark", label: "Close Tab") { store.close(tab.id) }
                    .accessibilityIdentifier("artifacts-close-\(tab.id)")
            }
        }
    }

    /// One capsule, as Safari's: comment, share, new tab, the tab overview,
    /// and the tab's actions last. The address editor disables the comment
    /// button rather than removing it: New Tab opens the editor, and the
    /// buttons sliding under a pressed Liquid Glass capsule left its "+" over
    /// the tab overview for a second.
    private var trailingGroup: some View {
        HStack(spacing: 0) {
            commentButton
            if let tab { shareButton(tab) }
            ArtifactChromeButton(symbol: "plus", label: "New Tab", action: onNewTab)
                .accessibilityIdentifier("artifacts-new-tab")
            ArtifactChromeButton(symbol: "square.grid.2x2", label: "Tab Overview", enabled: !store.state.tabs.isEmpty,
                                 action: onOverview)
                .accessibilityIdentifier("artifacts-show-overview")
                .accessibilityAddTraits(showsOverview ? .isSelected : [])
            if let tab { ArtifactTabMenu(store: store, tab: tab, currentPageURL: webModel?.url) }
        }
    }

    @ViewBuilder
    private func shareButton(_ tab: ArtifactTab) -> some View {
        if case .none = store.shareableFile(for: tab.id) {
            if let url = ArtifactsBrowserPresentation.webShareURL(tab) {
                ShareLink(item: url) { shareIcon }
                    .chromeHover(appearance.chromeMaterial)
                    .accessibilityLabel("Share Link").accessibilityIdentifier("artifacts-share-link")
            } else if case .web = tab.target {
                EmptyView()
            } else {
                ShareLink(item: ArtifactsBrowserPresentation.shareValue(tab, webURL: webModel?.url)) { shareIcon }
                    .chromeHover(appearance.chromeMaterial)
                    .accessibilityLabel("Share Link").accessibilityIdentifier("artifacts-share-link")
            }
        } else {
            ArtifactShareFileButton(store: store, tab: tab, request: shareRequest)
        }
    }

    /// The bar's glyph size, weight and muted colour (ArtifactChromeButton);
    /// left alone, a ShareLink label took the accent tint and a larger size.
    private var shareIcon: some View {
        Image(systemName: "square.and.arrow.up")
            .font(.system(size: 13, weight: .medium)).foregroundStyle(T.fgMuted)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    @ViewBuilder
    private var commentButton: some View {
        if let tab, let review = store.documentReview(tab.id) {
            #if DEBUG
            let available = review.harnessAgentCenter ?? appearance.agentCenterEnabled
            #else
            let available = appearance.agentCenterEnabled
            #endif
            if available {
                DocumentCommentModeButton(model: review, isOn: store.browserReading.commentMode(tab.id),
                                          enabled: editing == nil) {
                    let next = !store.browserReading.commentMode(tab.id)
                    if next { review.userAction() }
                    store.browserReading.setCommentMode(tab.id, next)
                    review.commentMode = next
                }
            }
        } else if let tab, let review = store.changesetReview(tab.id), appearance.agentCenterEnabled {
            ArtifactChromeButton(symbol: review.showComments ? "bubble.left.fill" : "bubble.left", label: "Comments",
                                 enabled: editing == nil) {
                review.showComments.toggle()
            }.accessibilityIdentifier("changeset-comments")
        }
    }

    private var canRefresh: Bool {
        tab.map { store.canRefreshOrReconnect($0.id) } ?? false
    }

    private var address: some View {
        let origin = tab.flatMap(ArtifactsBrowserPresentation.webOrigin)
        return HStack(spacing: 0) {
            Button(action: onEditAddress) {
                VStack(alignment: .leading, spacing: 3) {
                    if let tab {
                        Label {
                            Text(verbatim: origin ?? tab.title)
                                .font(origin == nil ? ArtifactsBrowserPresentation.titleFont(tab, size: 12, weight: .medium)
                                      : Typography.code(size: 12, weight: .medium))
                        } icon: {
                            Image(systemName: addressSymbol(tab)).font(.system(size: 10))
                        }
                        .foregroundStyle(T.fg).lineLimit(1).truncationMode(.middle)
                        addressDetail(tab, source: origin != nil ? tab.title : tab.hostLabel)
                    } else {
                        Text("Host:path or a port").font(Typography.ui(size: 12)).foregroundStyle(T.fgDim)
                    }
                }
                // A fixed-height capsule: its text stops growing at the bar cap, and the
                // largest sizes read it in the Large Content Viewer, as system bars do
                // (at AX5 the title and host ran out of the capsule; peer r7 R-23).
                .chromeBarTextCap()
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.leading, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityShowsLargeContentViewer {
                if let tab { Label(origin ?? tab.title, systemImage: addressSymbol(tab)) } else { Text("Host:path or a port") }
            }
            .accessibilityIdentifier("artifacts-address")
            .accessibilityHint(tab == nil ? "Open a path or a port in a new tab" : "Edit this tab's address")
            if tab != nil {
                ArtifactRefreshButton(enabled: canRefresh, action: onRefresh)
            }
        }
        .artifactFloatingCapsule(interactive: true)
    }

    /// One line under the title: the capsule doesn't grow, so a narrow bar
    /// (a phone upright) drops the cache age, then the page's label, before
    /// it truncates the host.
    private func addressDetail(_ tab: ArtifactTab, source: String) -> some View {
        let label = ArtifactsBrowserPresentation.webLabel(tab)
        return ViewThatFits(in: .horizontal) {
            addressDetailLine(tab, source: source, label: label, age: true)
            if label != nil { addressDetailLine(tab, source: source, label: label, age: false) }
            addressDetailLine(tab, source: source, label: nil, age: false)
            Text(verbatim: source).font(Typography.code(size: 10)).lineLimit(1).truncationMode(.middle)
        }.font(Typography.ui(size: 10)).foregroundStyle(T.fgMuted)
    }

    private func addressDetailLine(_ tab: ArtifactTab, source: String, label: String?, age: Bool) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: source).font(Typography.code(size: 10)).lineLimit(1)
            if let label { Text(verbatim: "· " + label).lineLimit(1) }
            freshness(tab, age: age)
        }
    }

    /// Without `age`, an offline copy says only "Offline": the age it was
    /// cached at matters less than that it can't refresh.
    @ViewBuilder
    private func freshness(_ tab: ArtifactTab, age: Bool = true) -> some View {
        if case .forwardedPage = store.content(for: tab.id) {
            Text("Forwarded")
        } else {
            let offline = store.presentation(for: tab.id).state == .cached && !store.isLive(hostID: tab.hostID)
            if age || !offline { ArtifactCacheBadge(presentation: store.presentation(for: tab.id)) }
            if offline { Text("Offline") }
        }
        if let reconnect = store.filesReconnect(for: tab.id) {
            if reconnect == .connecting { ProgressView().controlSize(.mini).accessibilityLabel("Loading") }
            if case let .failed(message) = reconnect {
                Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func addressSymbol(_ tab: ArtifactTab) -> String {
        if case let .page(scheme, _, _) = tab.target {
            return scheme == "https" ? "lock" : "arrow.left.arrow.right"
        }
        return ArtifactsBrowserPresentation.kindSymbol(tab)
    }
}

/// The field in the bar's address slot, at the address's size. Laptop pose
/// also types in it under the title with no tab on top, and in a Duo pane.
@MainActor
struct ArtifactAddressEditor: View {
    @Environment(\.designTokens) private var T
    let editing: ArtifactAddressEditing
    let compact: Bool

    var body: some View {
        let entry = editing.entry
        HStack(spacing: 6) {
            ArtifactAddressField(
                text: Binding(get: { entry.input }, set: { entry.input = $0 }),
                placeholder: String(localized: "Host:path or a port"),
                focusToken: entry.request.id,
                selectsAll: !entry.carriesDraft,
                onSubmit: editing.submit,
                onCancel: editing.cancel,
                onMove: { entry.moveSelection($0) },
                onEndEditing: editing.cancel
            )
            if entry.isOpening {
                ProgressView().controlSize(.small).frame(width: 28, height: 28)
            }
            Button("Cancel", action: editing.cancel).font(Typography.ui(size: 11))
                .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("artifacts-address-cancel")
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(T.inputBg, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(T.borderStrong, lineWidth: 0.5))
    }
}

@MainActor
struct ArtifactPageHistoryButtons: View {
    let model: ArtifactWebViewModel?

    var body: some View {
        Group {
            ArtifactChromeButton(symbol: "chevron.left", label: "Back", enabled: model?.canGoBack == true) {
                model?.goBack()
            }
            .accessibilityIdentifier("artifacts-back")
            ArtifactChromeButton(symbol: "chevron.right", label: "Forward", enabled: model?.canGoForward == true) {
                model?.goForward()
            }
            .accessibilityIdentifier("artifacts-forward")
        }
    }
}

struct ArtifactRefreshButton: View {
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        ArtifactChromeButton(symbol: "arrow.clockwise", label: "Reload", enabled: enabled, action: action)
            .accessibilityIdentifier("artifacts-refresh")
    }
}

@MainActor
struct DocumentCommentModeButton: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    var model: DocumentReviewModel
    var isOn: Bool
    var enabled = true
    var toggle: () -> Void
    var body: some View {
        let material = appearance?.chromeMaterial ?? .highestSupported
        Button(action: toggle) {
            // The same glyph size and weight as the bar's other buttons (ArtifactChromeButton).
            Image(systemName: isOn ? "bubble.left.fill" : "bubble.left")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(enabled ? T.fgMuted : T.fgFaint)
                // On, a circle inset 6 pt all round: this button leads its 44 pt
                // capsule group, so the circle follows the bar's own curve. Glass
                // in Liquid Glass, as the terminal bar's toggles.
                .frame(width: 32, height: 32)
                .chromeSelection(material, isOn: isOn, tint: T.inputBg, solidFill: T.chromeSolidBg, in: Circle())
                .chromeBorder(material, color: isOn ? T.borderStrong : Color.clear, in: Circle())
                .overlay(alignment: .topTrailing) {
                    if model.draftCount > 0 {
                        Text(verbatim: "\(model.draftCount)").font(Typography.ui(size: 9).monospacedDigit())
                            .foregroundStyle(T.fg).padding(.horizontal, 3).background(T.panelBg, in: Capsule())
                            .chromeBarTextCap()
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if model.hasProblem { Circle().fill(T.red).frame(width: 5, height: 5) }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).chromeHover(material, isEnabled: enabled).disabled(!enabled)
            .accessibilityLabel("Comment Mode")
            .accessibilityValue(model.commentModeValue)
            .accessibilityIdentifier("document-review-mode")
    }
}
