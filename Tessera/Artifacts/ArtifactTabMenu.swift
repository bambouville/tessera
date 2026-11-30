import SwiftUI
import TesseraArtifactsCore
import UIKit

@MainActor
struct ArtifactTabMenu: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    let store: any ArtifactsBrowserStore
    let tab: ArtifactTab
    var currentPageURL: URL?
    /// Where no toolbar row carries the share control, as on a phone, the
    /// file's share lives in this menu, its sheet anchored on the menu.
    var shareRequest: Binding<ArtifactFileShareRequest?>?

    var body: some View {
        if let shareRequest {
            menu(onShareFile: {
                shareRequest.wrappedValue = ArtifactShareStaging.request(for: store.shareableFile(for: tab.id))
            })
            .systemShareSheet(item: shareRequest) { [$0.fileURL] }
        } else {
            menu(onShareFile: nil)
        }
    }

    private func menu(onShareFile: (() -> Void)?) -> some View {
        Menu {
            ArtifactTabMenuActions(store: store, tab: tab, currentPageURL: currentPageURL, onShareFile: onShareFile)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16))
                .foregroundStyle(T.fgMuted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .chromeHover(appearance?.chromeMaterial ?? .highestSupported)
        .accessibilityLabel("Tab Actions")
        .accessibilityIdentifier("artifacts-tab-menu")
    }
}

@MainActor
struct ArtifactTabMenuActions: View {
    let store: any ArtifactsBrowserStore
    let tab: ArtifactTab
    var currentPageURL: URL?
    var onShareFile: (() -> Void)?

    var body: some View {
        if tab.isExternal, let url = URL(string: ArtifactsBrowserPresentation.copyValue(tab, webURL: currentPageURL)), ArtifactsWebPolicy.valid(url.absoluteString), !ArtifactsWebPolicy.isLoopback(url.absoluteString) {
            Button { UIApplication.shared.open(url) } label: { Label("Open in Safari", systemImage: "safari") }
        }
        if let onShareFile {
            let share = store.shareableFile(for: tab.id)
            if share != .none {
                Button(action: onShareFile) {
                    Label("Share File", systemImage: "square.and.arrow.up")
                    if let reason = share.reason { Text(verbatim: reason) }
                }
                .disabled(!share.isReady)
                .accessibilityIdentifier("artifacts-menu-share-file")
            }
        }
        Button {
            store.setPinned(tab.id, !tab.pinned)
        } label: {
            if tab.pinned { Label("Unpin Tab", systemImage: "pin.slash") }
            else { Label("Pin Tab", systemImage: "pin") }
        }
        if store.canKeepAsRule(tab.id) {
            Button { store.keepAsRule(tab.id) } label: {
                Label("Keep as a Rule", systemImage: "arrow.left.arrow.right")
            }
        }
        if let url = ArtifactsBrowserPresentation.webShareURL(tab) {
            ShareLink(item: url) { Label("Share Link", systemImage: "square.and.arrow.up") }
        } else if case .web = tab.target {
            EmptyView()
        } else {
            ShareLink(item: ArtifactsBrowserPresentation.shareValue(tab, webURL: currentPageURL)) {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }
        }
        Button {
            if case .web = tab.target {
                UIPasteboard.general.string = ArtifactsBrowserPresentation.copyValue(tab)
            } else {
                UIPasteboard.general.string = ArtifactsBrowserPresentation.copyValue(tab, webURL: currentPageURL)
            }
        } label: {
            Label("Copy Path", systemImage: "doc.on.doc")
        }
        if let review = store.changesetReview(tab.id) {
            // A comparison's header offers another branch too.
            if review.canCompare || review.readerState.compare != nil {
                Button { review.showBranches = true } label: { Label("Compare with Branch…", systemImage: "arrow.triangle.branch") }
                    .accessibilityIdentifier("changeset-menu-compare")
            }
            Button { review.showTrees = true } label: { Label("Working Trees", systemImage: "arrow.triangle.branch") }
            Button("Refresh Changes") { review.refresh(force: true) }
            Text(verbatim: review.displayBranch)
        }
        if let review = store.documentReview(tab.id), review.reviewAvailable {
            Button("Comments") { review.showList = true }
                .accessibilityIdentifier("document-review-menu-comments")
            if review.resource.kind == .markdown {
                Button(review.sourceMode ? "Rendered" : "Source") { review.sourceMode.toggle() }
                    .accessibilityIdentifier("document-review-source")
            }
        }
        Divider()
        Button(role: .destructive) { store.close(tab.id) } label: {
            Label("Close Tab", systemImage: "xmark")
        }
        Button(role: .destructive) { store.closeAll(hostID: tab.hostID) } label: {
            Label("Close All on \(tab.hostLabel)", systemImage: "xmark.square")
        }
        Section {
            if case let .forwardedPage(_, ruleLabel, ephemeral) = store.content(for: tab.id) {
                Text(ephemeral ? String(localized: "Forwarded for this tab · closes with the tab") : String(localized: "Forwarded · \(ruleLabel)"))
                let plainHTTP = if case let .page(scheme, _, _) = tab.target { scheme == "http" } else { false }
                let detail = ArtifactTabContentView.forwardDetail(ruleLabel: ruleLabel, tabTitle: tab.title, isPlainHTTP: plainHTTP)
                if !detail.isEmpty { Text(verbatim: detail) }
            }
            if let origin = ArtifactsBrowserPresentation.openedFrom(tab) { Text(verbatim: origin) }
            if tab.unseenChange { Text("Changed since you last looked") }
        }.accessibilityIdentifier("artifacts-tab-menu-footnote")

    }
}
