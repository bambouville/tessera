import SwiftUI
import TesseraArtifactsCore

@MainActor
struct ArtifactTabContentView: View {
    @Environment(\.designTokens) private var T
    @Environment(\.artifactBrowserChromeTopInset) private var browserChromeInset
    @Environment(\.reviewBrowserChromeCollapsed) private var reviewChromeCollapsed
    let store: any ArtifactsBrowserStore
    let tab: ArtifactTab
    let webModel: ArtifactWebViewModel?
    let onRefresh: () -> Void
    @State private var changeEntryHeight: CGFloat = 0
    @State private var reviewShareRequest: ArtifactFileShareRequest?
    @State private var linkFailure: LinkFailure?
    @State private var documentURLOpener = StableOpenURLAction()

    /// Each failure restarts its banner's timer, even with the same text.
    private struct LinkFailure: Equatable {
        let text: String
        let id = UUID()
    }

    /// The review attaches to whichever web model shows the page. On iPad the model can
    /// arrive after the first render, so it is part of the task's identity, not just the review.
    private struct ReviewAttachment: Hashable { var review: String?; var web: ObjectIdentifier? }

    var body: some View {
        VStack(spacing: 0) {
            if let linkFailure, !reviewChromeCollapsed {
                banner(symbol: "link", text: linkFailure.text)
                    .task(id: linkFailure) {
                        try? await Task.sleep(for: .seconds(4))
                        if !Task.isCancelled { self.linkFailure = nil }
                    }
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(T.presentationBg)
        // A container: on a plain stack the identifier replaces its top
        // element's own, such as the change-set review's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artifacts-content")
        .onChange(of: tab.id) { linkFailure = nil }
    }

    @ViewBuilder
    private var content: some View {
        if let review = store.changesetReview(tab.id) {
            ChangesetReviewView(model: review, usesBrowserChrome: true, sessionID: tab.sessionHint.flatMap(UUID.init(uuidString:)))
        } else if let review = store.documentReview(tab.id) {
            DocumentReviewView(model: review, title: tab.title, sessionID: tab.sessionHint.flatMap(UUID.init(uuidString:)),
                mode: Binding(get: { store.browserReading.commentMode(tab.id) }, set: { store.browserReading.setCommentMode(tab.id, $0) }),
                retryPage: onRefresh,
                tabActions: AnyView(ArtifactTabMenu(store: store, tab: tab, currentPageURL: webModel?.url, shareRequest: $reviewShareRequest))) { available in artifactContent(review: available ? review : nil) }
        } else { artifactContent(review: nil) }
    }

    @ViewBuilder
    private func artifactContent(review: DocumentReviewModel?) -> some View {
        switch store.content(for: tab.id) {
        case .loading:
            VStack(spacing: 12) {
                ProgressView().tint(T.fgMuted)
                Text("Loading artifact")
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
            }
        case let .document(localURL, title, reloadToken, prepareImages):
            ZStack {
                if let review, review.resource.kind != .html {
                    DocumentReviewFileView(url: localURL, title: title, reloadToken: reloadToken, prepareImages: prepareImages, model: review)
                } else {
                    ArtifactDocumentView(localURL: localURL, title: title, prepareImages: prepareImages, reloadToken: reloadToken)
                }
            }.environment(\.openURL, documentURLOpener.update(openDocumentLink))
        case .servedPage, .externalPage:
            page.task(id: ReviewAttachment(review: review?.key, web: webModel.map(ObjectIdentifier.init))) { webModel?.configureDocumentReview(review) }
        case .forwardedPage:
            page.task(id: ReviewAttachment(review: review?.key, web: webModel.map(ObjectIdentifier.init))) { webModel?.configureDocumentReview(review) }
        case let .change(path, diff):
            ArtifactDiffView(path: path, diff: diff)
                .environment(\.artifactBrowserChromeTopInset, browserChromeInset + changeEntryHeight)
                .overlay(alignment: .top) {
                    if let hostID = UUID(uuidString: tab.hostID) {
                        ChangesetFolderEntryView(hostID: hostID, directory: (path as NSString).deletingLastPathComponent,
                            file: path, sessionID: tab.sessionHint.flatMap(UUID.init(uuidString:)), style: .allChanges)
                            .background { GeometryReader { g in
                                Color.clear.preference(key: ArtifactChangeEntryHeight.self, value: g.size.height)
                            } }
                            .padding(.top, browserChromeInset)
                    }
                }
                .onPreferenceChange(ArtifactChangeEntryHeight.self) { changeEntryHeight = $0 }
        case let .unavailable(reason):
            unavailable(reason).padding(.top, browserChromeInset)
        }
    }

    /// File links replace this document. Other host/routes open separately.
    /// Read Markdown links as written, relative to the remote document.
    /// Built from this render's values: `documentURLOpener` keeps one stable
    /// action across renders and calls the latest closure.
    private var openDocumentLink: @MainActor (URL) -> OpenURLAction.Result {
        { [tab, store, linkFailure = $linkFailure] url in
            func failedLink() -> OpenURLAction.Result {
                linkFailure.wrappedValue = LinkFailure(text: String(localized: "This link could not be opened"))
                return .discarded
            }
            guard case let .file(documentPath) = tab.target else { return .discarded }
            let home = store.quickOpenHosts.first { $0.id == tab.hostID }?.home
            let target: ArtifactOpenRequest.Target
            switch ArtifactDocumentLinkRouting.destination(url, documentPath: documentPath, home: home) {
            case let .artifact(value): target = value
            case .system: return .systemAction
            case .ignored: return .discarded
            case .refused: return failedLink()
            }
            guard let hostID = UUID(uuidString: tab.hostID) else { return failedLink() }
            guard store.openDocumentLink(ArtifactOpenRequest(
                hostID: hostID, target: target, origin: .documentLink,
                sessionID: tab.sessionHint.flatMap { UUID(uuidString: $0) }
            ), from: tab) else { return failedLink() }
            linkFailure.wrappedValue = nil
            return .handled
        }
    }

    @ViewBuilder
    private var page: some View {
        if let webModel {
            ArtifactWebView(model: webModel, showsControls: false) { title in
                store.titleLearned(tab.id, title)
            }
        } else {
            ProgressView().tint(T.fgMuted)
        }
    }

    @ViewBuilder
    private func reconnectControl(_ reconnect: ArtifactFilesReconnect, label: LocalizedStringKey) -> some View {
        if reconnect == .connecting {
            ProgressView()
                .controlSize(.small)
                .tint(T.fgMuted)
                .frame(minWidth: 60, minHeight: 44)
                .accessibilityLabel("Connecting")
        } else {
            bannerButton(label, minWidth: 60, action: onRefresh)
        }
    }

    /// The banner's dim line: the rule's own name, unless it only repeats the
    /// tab title, then the tunnel's note for a plain http page.
    nonisolated static func forwardDetail(ruleLabel: String, tabTitle: String, isPlainHTTP: Bool) -> String {
        var parts: [String] = []
        if !ruleLabel.isEmpty, ruleLabel != tabTitle { parts.append(ruleLabel) }
        if isPlainHTTP { parts.append(String(localized: "The SSH tunnel encrypts this connection")) }
        return parts.joined(separator: " · ")
    }

    /// A text button whose whole 44 pt frame takes the tap; a frame outside
    /// the button would grow the layout but not the hit area.
    private func bannerButton(_ label: LocalizedStringKey, minWidth: CGFloat = 44, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .frame(minWidth: minWidth, minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    private func banner(symbol: String, text: String) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
            .font(Typography.ui(size: 10))
            .foregroundStyle(T.fgMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .artifactsChromeSurface()
    }

    private func unavailable(_ reason: ArtifactUnavailable) -> some View {
        let message = unavailableMessage(reason)
        return ScrollView {
            VStack(spacing: 14) {
                Image(systemName: message.symbol)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(T.fgDim)
                Text(verbatim: message.title)
                    .font(Typography.ui(size: 16, weight: .medium))
                    .foregroundStyle(T.fg)
                Text(verbatim: message.detail)
                    .font(Typography.ui(size: 12))
                    .foregroundStyle(T.fgMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if reason == .offline || reason == .noForwarding, let reconnect = store.filesReconnect(for: tab.id) {
                    reconnectControl(reconnect, label: "Load")
                        .font(Typography.ui(size: 12, weight: .medium))
                } else if store.canRetry(tab.id) {
                    bannerButton("Retry", minWidth: 60, action: onRefresh)
                        .font(Typography.ui(size: 12, weight: .medium))
                }
            }
            .padding(28)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            .padding(.top, 36)
            .preventHiddenStatusBarScrollToTop()
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func unavailableMessage(_ reason: ArtifactUnavailable) -> (symbol: String, title: String, detail: String) {
        switch reason {
        case .offline:
            if let reconnect = store.filesReconnect(for: tab.id) {
                if case let .failed(message) = reconnect {
                    return ("exclamationmark.circle", String(localized: "Could not load this artifact"), message)
                }
                return ("arrow.down.circle", String(localized: "Not loaded"),
                        String(localized: "\(tab.hostLabel) is connected; load opens its Files connection"))
            }
            return ("bolt.slash", String(localized: "Offline"),
                    String(localized: "Connect a session to \(tab.hostLabel) to load it"))
        case .noForwarding:
            if let reconnect = store.filesReconnect(for: tab.id) {
                if case let .failed(message) = reconnect {
                    return ("exclamationmark.circle", String(localized: "Could not load this artifact"), message)
                }
                return ("arrow.left.arrow.right", String(localized: "No page connection"),
                        String(localized: "\(tab.hostLabel) is connected; load opens its Files connection"))
            }
            return ("arrow.left.arrow.right", String(localized: "No page connection"),
                    String(localized: "Pages on Mosh hosts open while Files or an SSH session is connected"))
        case let .tooLarge(bytes):
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return ("doc", String(localized: "Too large to preview"),
                    String(localized: "This file is \(size); open a smaller file to preview it here"))
        case .missing:
            return ("doc.badge.ellipsis", String(localized: "File not found"),
                    String(localized: "This file is no longer at \(tab.target.path)"))
        case let .failed(message):
            return ("exclamationmark.circle", String(localized: "Could not load this artifact"), message)
        }
    }
}


/// The same validated destination policy as terminal and Agent Center links.
enum ArtifactDocumentLinkRouting {
    enum Destination: Equatable {
        case artifact(ArtifactOpenRequest.Target)
        case system, ignored, refused
    }

    static func destination(_ url: URL, documentPath: String, home: String?) -> Destination {
        if ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !ArtifactsWebPolicy.valid(url.relativeString) { return .refused }
        switch ArtifactsDocumentLinks.resolve(url.relativeString, documentPath: documentPath, home: home) {
        case let .file(path): return .artifact(.file(path: path))
        case let .page(scheme, port, path): return .artifact(.page(scheme: scheme, port: Int(port), path: path))
        case .external:
            if ["mailto", "tel"].contains(url.scheme?.lowercased() ?? "") { return .system }
            return ArtifactsWebPolicy.valid(url.absoluteString) ? .artifact(.web(url: url.absoluteString)) : .refused
        case .ignored: return .ignored
        case .refused: return .refused
        }
    }
}

private struct ArtifactChangeEntryHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
