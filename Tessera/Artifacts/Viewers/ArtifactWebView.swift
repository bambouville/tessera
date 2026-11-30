import Observation
import SwiftUI
import WebKit
import UIKit.UIGestureRecognizerSubclass
import TesseraArtifactsCore

/// Browser documents own their canvas, including the UA's light default and
/// author-provided color-scheme. Only our token-colored templates are clear.
enum ArtifactWebCanvas: CaseIterable {
    case browserPage, renderedViewer

    var isOpaque: Bool { self == .browserPage }
}

enum ArtifactWebNavigationPolicy {
    enum Trigger: Equatable { case linkActivated, formSubmitted, other }
    enum Decision: Equatable { case allow, openExternal, cancel }

    static func decision(
        initialURL: URL,
        destination: URL,
        trigger: Trigger,
        targetsMainFrame: Bool,
        userInitiatedForm: Bool = false,
        isExternal: Bool = false,
        throughHost: Bool = false,
        currentURL: URL? = nil
    ) -> Decision {
        let scheme = destination.scheme?.lowercased() ?? ""
        // An iframe's inline document (`srcdoc`) or a blank frame a script
        // writes into: the page's own content, loaded from nowhere. Cancelled,
        // a srcdoc frame stayed empty (peer H-01). Never the main frame.
        if !targetsMainFrame, scheme == "about",
           ["about:srcdoc", "about:blank"].contains(destination.absoluteString.lowercased()) { return .allow }
        if ["mailto", "tel"].contains(scheme) {
            return targetsMainFrame && trigger == .linkActivated ? .openExternal : .cancel
        }
        if targetsMainFrame && trigger == .linkActivated,
           isSameDocument(destination, currentURL: currentURL ?? initialURL) { return .allow }
        if !isExternal && containsInOrigin(destination, initialURL: initialURL) { return .allow }
        guard ["http", "https"].contains(scheme), ArtifactsWebPolicy.valid(destination.absoluteString) else { return .cancel }
        if isExternal { return .allow } // Always device-direct, including private/loopback navigation.
        // A network page may embed another origin. Its exact allowed pairs
        // use SSH; every other subresource is device-direct in the SOCKS pump.
        if throughHost && !targetsMainFrame { return .allow }
        if case .remoteLoopback = ArtifactsLinkClassifier.classify(destination.absoluteString) { return .cancel }
        return targetsMainFrame ? .openExternal : .cancel
    }

    static func isSameDocument(_ destination: URL, currentURL: URL) -> Bool {
        guard ["http", "https", ArtifactSchemeHandler.scheme].contains(destination.scheme?.lowercased() ?? ""),
              currentURL.user == nil, currentURL.password == nil,
              containsInOrigin(destination, initialURL: currentURL),
              var a = URLComponents(url: destination, resolvingAgainstBaseURL: true),
              var b = URLComponents(url: currentURL, resolvingAgainstBaseURL: true) else { return false }
        a.fragment = nil
        b.fragment = nil
        a.scheme = a.scheme?.lowercased(); b.scheme = b.scheme?.lowercased()
        a.host = a.host?.lowercased(); b.host = b.host?.lowercased()
        a.port = effectivePort(destination); b.port = effectivePort(currentURL)
        if a.percentEncodedPath.isEmpty { a.percentEncodedPath = "/" }
        if b.percentEncodedPath.isEmpty { b.percentEncodedPath = "/" }
        guard let first = a.string, let second = b.string else { return false }
        return first.utf8.elementsEqual(second.utf8)
    }

    static func containsInOrigin(_ candidate: URL, initialURL: URL) -> Bool {
        guard candidate.user == nil, candidate.password == nil else { return false }
        return candidate.scheme?.lowercased() == initialURL.scheme?.lowercased()
            && candidate.host?.lowercased() == initialURL.host?.lowercased()
            && effectivePort(candidate) == effectivePort(initialURL)
    }

    static func canDownloadBlob(_ destination: URL, source: URL) -> Bool {
        guard destination.scheme?.lowercased() == "blob",
              let embedded = URL(string: String(destination.absoluteString.dropFirst(5))) else { return false }
        return embedded.host != nil && containsInOrigin(embedded, initialURL: source)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}

struct ArtifactWebFormSubmission {
    let action: URL
    let source: URL
    let uptime: TimeInterval

    func matches(destination: URL, source: URL?, now: TimeInterval) -> Bool {
        // GET forms add their fields to the query after the submit event.
        source == self.source && now >= uptime && now - uptime <= 1
            && ArtifactWebNavigationPolicy.containsInOrigin(destination, initialURL: action)
            && destination.path == action.path
    }
}

enum ArtifactServedPageRules {
    static func applies(to url: URL) -> Bool { url.scheme?.lowercased() == "tessera-artifact" }

    static func blocks(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let embedded: String
        if address.hasPrefix("::ffff:") { embedded = String(address.dropFirst(7)) }
        else if address.hasPrefix("::") { embedded = String(address.dropFirst(2)) }
        else { embedded = "" }
        let embeddedLoopback = embedded.range(of: #"^7f[0-9a-f][0-9a-f]:[0-9a-f]+$"#, options: .regularExpression) != nil
        return isIPv4Loopback(host) || isIPv4Loopback(embedded) || embeddedLoopback
            || ["localhost", "::1", "0.0.0.0", "::", "::ffff:0:0", "::ffff:0.0.0.0"].contains(address)
            || address.hasSuffix(".localhost")
    }

    private static func isIPv4Loopback(_ host: String) -> Bool {
        host.hasPrefix("127.") && host.dropFirst(4).utf8.allSatisfy { $0 == 46 || (48...57).contains($0) }
    }

    // WebKit has neither alternation nor counted repetition. Each host has
    // one rule, with no resource-type or scheme restriction (including ws and wss).
    static let json = #"""
    [
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?127\\.[0-9.]+([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?([^/:@?#]*\\.)?localhost\\.?([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?\\[::1\\]([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?0\\.0\\.0\\.0\\.?([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?\\[::\\]([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?\\[::ffff:7f[0-9a-f][0-9a-f]:[0-9a-f]+\\]([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?\\[::7f[0-9a-f][0-9a-f]:[0-9a-f]+\\]([:/?#].*)?$"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^[a-z][a-z0-9+.-]*://([^/?#@]*@)?\\[::ffff:0:0\\]([:/?#].*)?$"},"action":{"type":"block"}}
    ]
    """#
}

@MainActor
private enum ArtifactServedPageRuleList {
    private static var compilation: Task<WKContentRuleList?, Never>?

    static func compiled() async -> WKContentRuleList? {
        if let compilation { return await compilation.value }
        let task = Task<WKContentRuleList?, Never> {
            await withCheckedContinuation { continuation in
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "tessera-artifact-device-local-v1", encodedContentRuleList: ArtifactServedPageRules.json
                ) { list, error in
                    if let error { NSLog("Artifacts: page rules failed: %@", error.localizedDescription) }
                    else if list == nil { NSLog("Artifacts: page rules were not compiled") }
                    continuation.resume(returning: list)
                }
            }
        }
        compilation = task
        return await task.value
    }
}

struct ArtifactWebSchemeRegistration {
    let scheme: String
    let handler: any WKURLSchemeHandler

    init(scheme: String, handler: any WKURLSchemeHandler) {
        self.scheme = scheme.lowercased()
        self.handler = handler
    }
}

/// A page inside the browser's layout. The browser may hide this small
/// toolbar and drive the same model from its own address/menu controls.
@MainActor
struct ArtifactWebView: View {
    private enum Source {
        case url(URL, ArtifactWebSchemeRegistration?)
        case model(ArtifactWebViewModel)
    }
    private struct Identity: Hashable {
        let url: URL
        let scheme: String?
        let handler: ObjectIdentifier?
    }
    private let source: Source
    private let showsControls: Bool
    private let onTitleChange: (String) -> Void

    init(
        url: URL,
        schemeRegistration: ArtifactWebSchemeRegistration? = nil,
        showsControls: Bool = true,
        onTitleChange: @escaping (String) -> Void = { _ in }
    ) {
        source = .url(url, schemeRegistration)
        self.showsControls = showsControls
        self.onTitleChange = onTitleChange
    }

    init(
        model: ArtifactWebViewModel,
        showsControls: Bool = true,
        onTitleChange: @escaping (String) -> Void = { _ in }
    ) {
        source = .model(model)
        self.showsControls = showsControls
        self.onTitleChange = onTitleChange
    }

    @ViewBuilder
    var body: some View {
        switch source {
        case .url(let url, let registration):
            ArtifactWebContent(model: ArtifactWebViewModel(url: url, schemeRegistration: registration),
                               showsControls: showsControls, onTitleChange: onTitleChange)
                .id(Identity(url: url, scheme: registration?.scheme,
                             handler: registration.map { ObjectIdentifier($0.handler) }))
        case .model(let model):
            ArtifactWebContent(model: model, showsControls: showsControls, onTitleChange: onTitleChange)
                .id(ObjectIdentifier(model))
        }
    }
}

@MainActor
private struct ArtifactWebContent: View {
    @Environment(AppLockController.self) private var appLockController
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.openURL) private var openURL
    @State private var model: ArtifactWebViewModel
    #if DEBUG
    @State private var probeScrollY = "pending"
    @State private var probeDocumentGeneration = "pending"
    #endif

    let showsControls: Bool
    let onTitleChange: (String) -> Void

    init(model: ArtifactWebViewModel, showsControls: Bool, onTitleChange: @escaping (String) -> Void) {
        _model = State(initialValue: model)
        self.showsControls = showsControls
        self.onTitleChange = onTitleChange
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsControls { controls }
            GeometryReader { geometry in
                Rectangle()
                    .fill(T.accent)
                    .frame(width: geometry.size.width * model.progress)
                    .animation(.easeOut(duration: 0.15), value: model.progress)
            }
            .frame(height: 2)
            .opacity(model.isLoading ? 1 : 0)
            ZStack {
                ArtifactWebSurface(model: model) { url in
                    if !appLockController.isLocked { openURL(url) }
                }
                    .id(ObjectIdentifier(model))
                if let failure = model.failure { failureCard(failure) }
                #if DEBUG
                // Capture the real error surface over the host-free served-page fixture.
                if model.failure == nil,
                   ProcessInfo.processInfo.environment["TESSERA_DEBUG_ARTIFACT_WEB_ERROR"] == "1" {
                    failureCard(String(localized: "This page did not answer"))
                }
                #endif
            }
        }
        .background(T.bg)
        .systemShareSheet(item: $model.downloadedFile) { [$0.fileURL] }
        .onChange(of: model.downloadedFile?.fileURL) { previous, current in
            if current == nil, let previous { try? FileManager.default.removeItem(at: previous.deletingLastPathComponent()) }
        }
        // No ignored keyboard safe area: a page's form scrolls above the
        // software keyboard on iPhone and in a narrow iPad pane.
        .overlay(alignment: .topLeading) {
            #if DEBUG
            if ReadingPlaceShellFixture.isEnabled {
                VStack(alignment: .leading, spacing: 0) {
                    // Enclosing identifiers replace these: find labels by prefix.
                    Text(verbatim: probeScrollY)
                        .font(.system(size: 1)).foregroundStyle(Color.white.opacity(0.01))
                        .frame(width: 2, height: 2)
                        .accessibilityIdentifier("reading-place-web-scroll")
                        .accessibilityLabel("reading-place-web-scroll " + probeScrollY)
                    Text(verbatim: probeDocumentGeneration)
                        .font(.system(size: 1)).foregroundStyle(Color.white.opacity(0.01))
                        .frame(width: 2, height: 2)
                        .accessibilityIdentifier("reading-place-web-generation")
                        .accessibilityLabel("reading-place-web-generation " + probeDocumentGeneration)
                }
                    .allowsHitTesting(false)
                    .task {
                        while !Task.isCancelled {
                            if let y = await model.probeScrollY() { probeScrollY = String(format: "%.1f", y) }
                            if let generation = await model.probeDocumentGeneration() { probeDocumentGeneration = generation }
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                    }
            }
            #endif
        }
        .onChange(of: model.title, initial: true) { _, title in
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onTitleChange(title)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            chromeButton("chevron.left", label: "Back", enabled: model.canGoBack) { model.goBack() }
            chromeButton("chevron.right", label: "Forward", enabled: model.canGoForward) { model.goForward() }
            chromeButton(model.isLoading ? "xmark" : "arrow.clockwise",
                         label: model.isLoading ? "Stop" : "Reload") {
                if model.isLoading { model.stop() } else { model.reload() }
            }
            HStack(spacing: 5) {
                Image(systemName: addressSymbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(T.fgMuted)
                Text(verbatim: model.displayURL)
                    .font(Typography.code(size: 11))
                    .foregroundStyle(T.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, minHeight: 32)
            .padding(.horizontal, 8)
            .background(T.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(T.border, lineWidth: 1))
            .accessibilityLabel(Text(verbatim: model.displayURL))
            if model.canOpenInBrowser {
                chromeButton("arrow.up.forward.square", label: "Open in Safari") {
                    if !appLockController.isLocked, let url = model.url { openURL(url) }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .floatingGlass((appearance?.chromeMaterial ?? .highestSupported), tint: T.sidebarBg,
                       solidFill: T.opaquePanelBg, in: Rectangle())
        .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 1) }
    }

    private var addressSymbol: String {
        switch model.url?.scheme?.lowercased() {
        case "https": return "lock"
        case "http": return "arrow.left.arrow.right" // SSH encrypts the tunnel.
        default: return "doc.richtext"
        }
    }

    private func chromeButton(
        _ symbol: String,
        label: LocalizedStringKey,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(enabled ? T.fg : T.fgFaint)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func failureCard(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text("This page did not answer")
                .font(Typography.ui(size: 13, weight: .medium))
                .foregroundStyle(T.fg)
            Text(verbatim: message)
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgMuted)
                .multilineTextAlignment(.center)
            if model.isExternal, model.networkFailure, let address = model.url,
               model.canLoadThroughHost?(address) == true {
                Btn(style: .primary, compact: true, action: { model.loadThroughHost?(address) }) {
                    Text("Load Through \(model.fallbackHostLabel)").frame(minHeight: 44)
                }
            }
            Btn(style: .primary, compact: true, action: { model.reload() }) {
                Text("Retry").frame(minHeight: 32)
            }
        }
        .padding(24)
        .frame(maxWidth: 420)
        .floatingGlass((appearance?.chromeMaterial ?? .highestSupported), tint: T.sidebarBg,
                       solidFill: T.opaquePanelBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            if reduceTransparency || (appearance?.chromeMaterial ?? .highestSupported).resolved != .liquidGlass {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(T.border, lineWidth: 1)
            }
        }
        .padding(16)
    }
}

/// The DOM is in CSS pixels; a remembered place is in UIScrollView points.
struct ArtifactWebReadingGeometry {
    let offset: CGPoint
    let atLoad: CGPoint
    let height: CGFloat
    let scale: CGFloat
    private let tolerance: CGFloat

    init(offset: CGPoint, atLoad: CGPoint, height: CGFloat, scale: CGFloat, inset: CGPoint) {
        self.offset = CGPoint(x: offset.x * scale - inset.x, y: offset.y * scale - inset.y)
        self.atLoad = CGPoint(x: atLoad.x * scale - inset.x, y: atLoad.y * scale - inset.y)
        self.height = height * scale
        self.scale = scale
        self.tolerance = max(1, scale)
    }

    func matchesNative(offset: CGPoint, height: CGFloat) -> Bool {
        abs(self.offset.x - offset.x) < tolerance && abs(self.offset.y - offset.y) < tolerance && abs(self.height - height) < tolerance
    }
}

/// A page session retains its web view and private data store while surfaces
/// come and go. Only one surface may mount it; a transition's newcomer waits.
@Observable
@MainActor
final class ArtifactWebViewModel: NSObject {
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var progress: Double = 0
    private(set) var title: String?
    private(set) var url: URL?
    private(set) var failure: String?
    private(set) var networkFailure = false
    let isExternal: Bool
    @ObservationIgnored let throughHostProxy: ArtifactThroughHostProxy?
    private var isNetworkPage: Bool { isExternal || throughHostProxy != nil }
    var fallbackHostLabel = ""
    static let externalDataStoreID = UUID(uuidString: "815C1F7D-2074-4CAA-968B-66413A730220")!
    @ObservationIgnored var openArtifactURL: ((URL) -> Void)?
    @ObservationIgnored var canLoadThroughHost: ((URL) -> Bool)?
    @ObservationIgnored var loadThroughHost: ((URL) -> Void)?
    @ObservationIgnored private(set) weak var javaScriptPanel: ArtifactJavaScriptPanel?
    var downloadedFile: ArtifactWebDownload?
    @ObservationIgnored private var downloadFiles: [ObjectIdentifier: URL] = [:]

    @ObservationIgnored private weak var requestedDocumentReview: DocumentReviewModel?
    @ObservationIgnored private var documentReviewTokens: DesignTokens?
    @ObservationIgnored private var documentReviewBridge: DocumentReviewPageBridge?
    let initialURL: URL
    /// The address last given to the tab: its first URL or a same-origin edit.
    /// A remembered subpage that is gone falls back here, not to the first URL.
    @ObservationIgnored private var submittedURL: URL
    @ObservationIgnored private let schemeRegistration: ArtifactWebSchemeRegistration?
    @ObservationIgnored private let idiom: UIUserInterfaceIdiom
    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private weak var mountedSurface: ArtifactWebSurfaceContainer?
    @ObservationIgnored private var waitingSurfaces: [WaitingSurface] = []
    @ObservationIgnored private var isDiscarded = false
    @ObservationIgnored private var processTerminated = false
    @ObservationIgnored private var surfaceActive = true
    private final class ReadingRestore {
        let address: URL
        let offset: CGPoint
        // Supply real loading movement to the policy; its phase rule ignores it.
        let offsetAtStart: CGPoint
        var navigation: WKNavigation?
        var committed = false
        var atLoad: CGPoint?
        var finished = false
        var layoutReady = false
        var geometry: ArtifactWebReadingGeometry?
        var applied: CGPoint?
        var applyID: String?
        var waitingForSurface = false
        var workerID: UUID?
        init(address: URL, offset: CGPoint, offsetAtStart: CGPoint) {
            self.address = address; self.offset = offset; self.offsetAtStart = offsetAtStart
        }
    }
    // Pending belongs to an armed load, a surface waiting to resume, or its bounded
    // retry worker; every other retry exit clears it.
    // Touch always wins; an address change wins after our navigation commits.
    // Initial anchor/script movement is part of loading, deliberately ignored until
    // the new document supplies its completion baseline. Native layout can still
    // belong to the preceding document at didFinish: only DOM movement cancels
    // until that layout arrives, and our apply stays pending until native acknowledgment.
    // Native geometry/baselines belong to their sampled zoom: a noninteractive
    // zoom settlement invalidates them, not the DOM baseline or remembered place.
    // A snapshot pairs pending address+offset
    // until cancelled, then live address+offset; never one of each.
    @ObservationIgnored private var pendingReadingRestore: ReadingRestore?
    @ObservationIgnored private weak var activatedView: WKWebView?
    @ObservationIgnored private var appliedSurfaceActive: Bool?
    @ObservationIgnored private var appliedMediaSuspended: Bool?
    private(set) var surfaceActivationApplications = 0
    private(set) var mediaSuspensionApplications = 0
    @ObservationIgnored private var applicationBackgrounded = false
    @ObservationIgnored var onProcessTermination: (() -> Bool)?
    @ObservationIgnored private var readingRestoreTask: Task<Void, Never>?

    #if DEBUG
    // Only the reading-place harness traces: otherwise every scroll after a
    // reload would build and log a line on the main thread.
    private static let tracesReadingRestore = ReadingPlaceShellFixture.isEnabled
    @ObservationIgnored private var lastTracedRestore: ReadingRestore?

    var readingRestoreDiagnostics: String {
        guard let pending = pendingReadingRestore else { return "none" }
        let phase = pending.finished ? "waiting" : pending.committed ? "committed" : pending.navigation != nil ? "provisional" : "armed"
        return "\(phase) pending=\(pending.address.absoluteString) offset=\(pending.offset) start=\(pending.offsetAtStart) completed=\(String(describing: pending.atLoad)) layoutReady=\(pending.layoutReady) sampleScale=\(String(describing: pending.geometry?.scale)) applied=\(String(describing: pending.applied))"
    }

    func probeDocumentGeneration() async -> String? {
        guard !isNetworkPage, surfaceActive, let webView, !webView.isLoading, webView.estimatedProgress == 1,
              webView.url == url else { return nil }
        // Without a handler, the frame-and-world evaluateJavaScript resolves
        // to the fire-and-forget overload and yields `()`, whatever the page
        // holds: bridge its completion handler instead.
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("globalThis.__tesseraReadingGeneration", in: nil, in: Self.formWorld) { result in
                continuation.resume(returning: (try? result.get()) as? String)
            }
        }
    }

    func probeScrollY() async -> Double? {
        guard !isNetworkPage, surfaceActive, let webView else { return nil }
        return try? await webView.evaluateJavaScript("window.scrollY") as? Double
    }
    #endif

    private func traceReadingRestore(_ event: @autoclosure () -> String, pending: ReadingRestore? = nil, view: WKWebView? = nil,
                                     navigation: WKNavigation? = nil,
                                     decision: ArtifactWebReadingRestore.Decision? = nil, remaining: Int? = nil) {
        #if DEBUG
        guard Self.tracesReadingRestore,
              let pending = pending ?? pendingReadingRestore ?? lastTracedRestore else { return }
        lastTracedRestore = pending
        let view = view ?? webView
        let scroll = view?.scrollView
        let action = decision.map { String(describing: $0) } ?? "-"
        let boundNavigation = pending.navigation.map { String(describing: ObjectIdentifier($0)) } ?? "none"
        let observedNavigation = navigation.map { String(describing: ObjectIdentifier($0)) } ?? "none"
        let message = "Artifacts reading-restore t=\(ProcessInfo.processInfo.systemUptime) model=\(ObjectIdentifier(self)) "
            + "restore=\(ObjectIdentifier(pending)) event=\(event()) remaining=\(remaining.map { String($0) } ?? "-") decision=\(action) boundNav=\(boundNavigation) observedNav=\(observedNavigation) "
            + "pending=\(pendingReadingRestore === pending) committed=\(pending.committed) layoutReady=\(pending.layoutReady) sampleScale=\(String(describing: pending.geometry?.scale)) applied=\(String(describing: pending.applied)) paused=\(pending.waitingForSurface) target=\(pending.offset) "
            + "start=\(pending.offsetAtStart) atLoad=\(String(describing: pending.atLoad)) native=\(String(describing: scroll?.contentOffset)) "
            + "size=\(String(describing: scroll?.contentSize)) bounds=\(String(describing: scroll?.bounds.size)) "
            + "tracking=\(scroll?.isTracking ?? false) dragging=\(scroll?.isDragging ?? false) decelerating=\(scroll?.isDecelerating ?? false) zooming=\(scroll?.isZooming ?? false) zoomBouncing=\(scroll?.isZoomBouncing ?? false) "
            + "url=\(view?.url?.absoluteString ?? "none") loading=\(view?.isLoading ?? false) zoom=\(scroll?.zoomScale ?? 0) pageZoom=\(view?.pageZoom ?? 0)"
        NSLog("%@", message)
        #endif
    }

    struct ReadingPlace {
        let address: URL
        let offset: CGPoint
    }

    var readingPlace: ReadingPlace {
        if let view = webView { reconcileReadingRestore(in: view) }
        if let pending = pendingReadingRestore { return .init(address: pending.address, offset: pending.offset) }
        return .init(address: webView?.url ?? url ?? initialURL, offset: webView?.scrollView.contentOffset ?? .zero)
    }
    var readingOffset: CGPoint { readingPlace.offset }

    private func invalidateReadingGeometryIfZoomSettled(in view: WKWebView, pending: ReadingRestore, interacting: Bool) {
        guard !interacting, pending.applyID == nil, pending.applied == nil,
              let geometry = pending.geometry, geometry.scale != view.scrollView.zoomScale * view.pageZoom else { return }
        // WebKit can install the viewport tag after native layout first matches
        // the DOM. Points at that zoom cannot identify movement at the new zoom.
        // Keep the DOM completion baseline: a script's actual scroll still wins.
        traceReadingRestore("zoom-settled oldScale=\(geometry.scale)", pending: pending, view: view)
        pending.geometry = nil
        pending.layoutReady = false
        pending.atLoad = nil
    }

    private func reconcileReadingRestore(in view: WKWebView, touched: Bool = false, source: String = "snapshot") {
        guard let pending = pendingReadingRestore else { return }
        let scroll = view.scrollView
        let interacting = touched || scroll.isTracking || scroll.isDragging || scroll.isDecelerating || scroll.isZooming || scroll.isZoomBouncing
        invalidateReadingGeometryIfZoomSettled(in: view, pending: pending, interacting: interacting)
        if !pending.layoutReady, let geometry = pending.geometry,
           geometry.matchesNative(offset: scroll.contentOffset, height: scroll.contentSize.height) {
            pending.layoutReady = true
            pending.atLoad = scroll.contentOffset
            traceReadingRestore("native-layout-arrived", pending: pending, view: view)
        }
        let atLoad = pending.atLoad ?? pending.offsetAtStart
        let decision = ArtifactWebReadingRestore.decide(remembered: pending.offset.y, current: scroll.contentOffset.y,
            atLoad: atLoad.y, maximum: scroll.contentSize.height - scroll.bounds.height,
            tracking: interacting,
            addressMatches: view.url == pending.address, remaining: 1,
            committed: pending.committed, completed: pending.layoutReady && pending.applied == nil,
            horizontalMoved: scroll.contentOffset.x != atLoad.x)
        traceReadingRestore("reconcile:" + source, pending: pending, view: view, decision: decision)
        if decision == .cancel { cancelReadingRestore(reason: "decision:" + source) }
    }
    var discarded: Bool { isDiscarded }

    func restoreReadingOffset(_ offset: CGPoint, address: URL? = nil) {
        let address = address ?? url ?? initialURL
        guard containsInOrigin(address) else { return }
        cancelReadingRestore()
        url = address
        pendingReadingRestore = ReadingRestore(address: address, offset: offset, offsetAtStart: webView?.scrollView.contentOffset ?? .zero)
        traceReadingRestore("arm")
    }

    private func cancelReadingRestore(reason: @autoclosure () -> String = "explicit") {
        if let pending = pendingReadingRestore { traceReadingRestore("cancel:" + reason(), pending: pending) }
        readingRestoreTask?.cancel()
        readingRestoreTask = nil
        pendingReadingRestore = nil
    }

    private func bindReadingRestore(_ navigation: WKNavigation?, address: URL) {
        traceReadingRestore("bind-attempt", navigation: navigation)
        guard let pending = pendingReadingRestore, pending.navigation == nil, pending.address == address else { return }
        pending.navigation = navigation
        traceReadingRestore("bind", navigation: navigation)
    }

    /// The page's address after a navigation commits (`false`) or after the
    /// page changes it in place, by fragment or history API (`true`).
    var onCommittedURL: ((URL, _ sameDocument: Bool) -> Void)?
    #if DEBUG
    var externalPreviewHTML: String?
    #endif

    private func loadPage(_ address: URL, in view: WKWebView) {
        provisionalRequestIsGET = nil
        #if DEBUG
        if isExternal, let html = externalPreviewHTML {
            bindReadingRestore(view.loadHTMLString(html, baseURL: address), address: address)
            return
        }
        #endif
        bindReadingRestore(view.load(URLRequest(url: address)), address: address)
    }

    func setSurfaceActive(_ active: Bool) {
        documentReviewBridge?.setActive(active && !applicationBackgrounded)
        surfaceActive = active
        if !active { javaScriptPanel?.finish(accepting: false) }
        guard let view = webView else { return }
        let changed = activatedView !== view || appliedSurfaceActive != active
        if activatedView !== view { appliedMediaSuspended = nil }
        activatedView = view
        appliedSurfaceActive = active
        updateMediaSuspension()
        updateReadingRestoreActivity()
        guard changed else { return }
        surfaceActivationApplications += 1
        if !active {
            focusLeftAt = nil
            view.endEditing(true)
            if !isNetworkPage { view.evaluateJavaScript("document.activeElement?.blur(); document.querySelectorAll('video,audio').forEach(m => m.pause())", completionHandler: nil) }
        }
    }

    func setApplicationBackgrounded(_ value: Bool) {
        applicationBackgrounded = value
        if value { javaScriptPanel?.finish(accepting: false) }
        documentReviewBridge?.setActive(surfaceActive && !value)
        updateMediaSuspension()
        updateReadingRestoreActivity()
    }

    private func updateMediaSuspension() {
        guard let view = webView else { return }
        let suspended = !surfaceActive || applicationBackgrounded
        guard appliedMediaSuspended != suspended else { return }
        appliedMediaSuspended = suspended
        mediaSuspensionApplications += 1
        view.setAllMediaPlaybackSuspended(suspended, completionHandler: nil)
    }

    private func updateReadingRestoreActivity() {
        guard let pending = pendingReadingRestore, pending.finished else { return }
        if !surfaceActive || applicationBackgrounded || mountedSurface == nil {
            guard !pending.waitingForSurface else { return }
            pending.waitingForSurface = true
            pending.layoutReady = false
            pending.geometry = nil
            pending.workerID = nil
            readingRestoreTask?.cancel()
            readingRestoreTask = nil
            traceReadingRestore("paused-for-surface", pending: pending)
        } else if pending.waitingForSurface, let view = webView {
            resumeReadingRestore(view, pending: pending)
        }
    }

    @MainActor
    private final class ReadingJavaScriptResult {
        private var continuation: CheckedContinuation<Any?, Never>?
        private var completed = false
        func install(_ continuation: CheckedContinuation<Any?, Never>) {
            if completed { continuation.resume(returning: nil) }
            else { self.continuation = continuation }
        }
        func finish(_ value: Any?) {
            guard !completed else { return }
            completed = true
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(returning: value)
        }
    }

    // WebKit's async calls are not cancellation-aware. A callback gate bounds
    // each reply without retaining a task group that waits for WebContent forever.
    private static func readingJavaScript(_ body: String, arguments: [String: Any] = [:],
                                          in view: WKWebView, deadline: TimeInterval) async -> Any? {
        guard (view as? ArtifactPageWebView)?.externalPage != true else { return nil }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return nil }
        let result = ReadingJavaScriptResult()
        return await withTaskCancellationHandler { () async -> Any? in
            await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
                result.install(continuation)
                guard !Task.isCancelled else { result.finish(nil); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { result.finish(nil) }
                view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: Self.formWorld) { value in
                    switch value {
                    case let .success(value): result.finish(value)
                    case .failure: result.finish(nil)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in result.finish(nil) }
        }
    }

    private struct ReadingLayout {
        let address: String
        let documentID: String
        let offset: CGPoint
        let atLoad: CGPoint
        let height: CGFloat
        let touched: Bool
        let applyID: String?
        let appliedOffset: CGPoint?

        init?(_ value: Any?) {
            guard let value = value as? [String: Any], let address = value["address"] as? String,
                  let documentID = value["documentID"] as? String, let x = value["x"] as? Double, let y = value["y"] as? Double,
                  let loadX = value["loadX"] as? Double, let loadY = value["loadY"] as? Double,
                  let height = value["height"] as? Double, let touched = value["touched"] as? Bool else { return nil }
            self.address = address; self.documentID = documentID; self.offset = CGPoint(x: x, y: y)
            self.atLoad = CGPoint(x: loadX, y: loadY); self.height = height; self.touched = touched
            self.applyID = value["applyID"] as? String
            if let x = value["applyX"] as? Double, let y = value["applyY"] as? Double {
                self.appliedOffset = CGPoint(x: x, y: y)
            } else { self.appliedOffset = nil }
        }

        @MainActor func geometry(in view: WKWebView) -> ArtifactWebReadingGeometry {
            let scroll = view.scrollView
            return ArtifactWebReadingGeometry(offset: offset, atLoad: atLoad, height: height,
                scale: scroll.zoomScale * view.pageZoom,
                inset: CGPoint(x: scroll.adjustedContentInset.left, y: scroll.adjustedContentInset.top))
        }
    }

    private func restoreAfterLoad(_ view: WKWebView, navigation: WKNavigation?) {
        guard let pending = pendingReadingRestore, let navigation, pending.navigation === navigation,
              !pending.finished else { return }
        readingRestoreTask?.cancel()
        pending.committed = true
        pending.finished = true
        reconcileReadingRestore(in: view)
        guard pendingReadingRestore === pending else { return }
        traceReadingRestore("completion-awaiting-DOM", pending: pending, view: view)
        resumeReadingRestore(view, pending: pending)
    }

    private func resumeReadingRestore(_ view: WKWebView, pending: ReadingRestore) {
        guard surfaceActive, !applicationBackgrounded, mountedSurface != nil else {
            pending.waitingForSurface = true
            return
        }
        pending.waitingForSurface = false
        let workerID = UUID()
        pending.workerID = workerID
        // Three seconds for growth, then a bounded reply/acknowledgment allowance.
        let restoreUntil = ProcessInfo.processInfo.systemUptime + 3
        let deadline = restoreUntil + 0.25
        readingRestoreTask = Task { @MainActor [weak self, weak view] in
            var nativeSize: CGSize?
            var nativeOffset: CGPoint?
            defer {
                if self?.pendingReadingRestore === pending, pending.workerID == workerID {
                    self?.cancelReadingRestore(reason: "worker-exit")
                }
            }
            for _ in 0...60 {
                guard !Task.isCancelled, let self, let view, self.webView === view,
                      self.pendingReadingRestore === pending else { return }
                self.reconcileReadingRestore(in: view)
                guard self.pendingReadingRestore === pending else { return }
                if self.isNetworkPage {
                    // Network pages have no reading script. Wait for two native
                    // layout samples, then restore within the same three-second
                    // growth budget. Touch, navigation and subsequent movement win.
                    let scroll = view.scrollView
                    let remaining = max(0, Int(ceil((restoreUntil - ProcessInfo.processInfo.systemUptime) / 0.05)))
                    if !pending.layoutReady, !view.isLoading, scroll.bounds.height > 0,
                       scroll.contentSize.height > 0, nativeSize == scroll.contentSize,
                       nativeOffset == scroll.contentOffset {
                        pending.layoutReady = true
                        pending.atLoad = scroll.contentOffset
                    }
                    nativeSize = scroll.contentSize
                    nativeOffset = scroll.contentOffset
                    guard ProcessInfo.processInfo.systemUptime < deadline else { return }
                    let baseline = pending.atLoad ?? pending.offsetAtStart
                    let top = -scroll.adjustedContentInset.top
                    let maximum = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                    let decision = ArtifactWebReadingRestore.decide(remembered: pending.offset.y,
                        current: scroll.contentOffset.y, atLoad: baseline.y, maximum: maximum,
                        tracking: scroll.isTracking || scroll.isDragging || scroll.isDecelerating || scroll.isZooming || scroll.isZoomBouncing,
                        addressMatches: view.url == pending.address, remaining: remaining,
                        committed: pending.committed, completed: pending.layoutReady,
                        horizontalMoved: scroll.contentOffset.x != baseline.x)
                    switch decision {
                    case .cancel: return
                    case .restore, .clamp:
                        let left = -scroll.adjustedContentInset.left
                        let right = max(left, scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right)
                        let target = CGPoint(x: min(right, max(left, pending.offset.x)), y: min(maximum, max(top, pending.offset.y)))
                        self.cancelReadingRestore(reason: "native-apply")
                        scroll.setContentOffset(target, animated: false)
                        return
                    case .wait: break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                    continue
                }
                let value = await Self.readingJavaScript("return globalThis.__tesseraReadingLayout?.begin(workerID);",
                    arguments: ["workerID": workerID.uuidString], in: view, deadline: deadline)
                guard !Task.isCancelled, self.webView === view, self.pendingReadingRestore === pending,
                      pending.workerID == workerID else { return }
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    self.traceReadingRestore("DOM-reply-deadline", pending: pending, view: view)
                    return
                }
                let remaining = max(0, Int(ceil((restoreUntil - ProcessInfo.processInfo.systemUptime) / 0.05)))
                guard let layout = ReadingLayout(value) else {
                    self.traceReadingRestore("awaiting-DOM", pending: pending, view: view, remaining: remaining)
                    try? await Task.sleep(for: .milliseconds(50))
                    continue
                }
                self.reconcileReadingRestore(in: view, touched: layout.touched, source: "DOM")
                guard self.pendingReadingRestore === pending else { return }
                let scroll = view.scrollView
                let geometry = layout.geometry(in: view)
                pending.geometry = geometry
                if let applyID = pending.applyID {
                    if layout.applyID == applyID, let appliedOffset = layout.appliedOffset {
                        pending.applied = ArtifactWebReadingGeometry(offset: appliedOffset, atLoad: .zero, height: 0,
                            scale: scroll.zoomScale * view.pageZoom,
                            inset: CGPoint(x: scroll.adjustedContentInset.left, y: scroll.adjustedContentInset.top)).offset
                    } else {
                        // A paused worker's queued apply did not run. begin()
                        // invalidates that command before we consider a retry.
                        pending.applied = nil
                        pending.applyID = nil
                    }
                }
                if pending.atLoad == nil { pending.atLoad = geometry.atLoad }
                let baseline = pending.applied ?? geometry.atLoad
                let decision = ArtifactWebReadingRestore.decide(remembered: pending.offset.y,
                    current: geometry.offset.y, atLoad: baseline.y,
                    maximum: max(0, geometry.height - scroll.bounds.height + scroll.adjustedContentInset.bottom),
                    tracking: layout.touched || scroll.isTracking || scroll.isDragging || scroll.isDecelerating || scroll.isZooming || scroll.isZoomBouncing,
                    addressMatches: layout.address == pending.address.absoluteString && view.url == pending.address,
                    remaining: remaining, committed: true, completed: true,
                    horizontalMoved: geometry.offset.x != baseline.x)
                self.traceReadingRestore("DOM x=\(layout.offset.x) y=\(layout.offset.y) height=\(layout.height) baseline=\(layout.atLoad) installed=\(geometry.matchesNative(offset: scroll.contentOffset, height: scroll.contentSize.height))", pending: pending, view: view, decision: decision, remaining: remaining)
                if decision == .cancel { return }
                guard geometry.matchesNative(offset: scroll.contentOffset, height: scroll.contentSize.height) else {
                    // A native-only reset with unchanged DOM is WebKit installing
                    // layout, not a script's choice. Never reapply over DOM movement.
                    self.traceReadingRestore("awaiting-native-layout", pending: pending, view: view, remaining: remaining)
                    try? await Task.sleep(for: .milliseconds(50))
                    continue
                }
                if pending.applied != nil {
                    self.traceReadingRestore("apply-acknowledged", pending: pending, view: view)
                    self.cancelReadingRestore(reason: "acknowledged")
                    return
                }
                if !pending.layoutReady {
                    pending.layoutReady = true
                    pending.atLoad = scroll.contentOffset
                }
                switch decision {
                case .cancel: return
                case .restore, .clamp:
                    let scale = scroll.zoomScale * view.pageZoom
                    guard scale > 0 else { return }
                    let top = -scroll.adjustedContentInset.top
                    let maximum = max(top, geometry.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                    let target = CGPoint(x: pending.offset.x, y: min(maximum, max(top, pending.offset.y)))
                    // Recheck DOM address/movement in the same turn as scrollTo:
                    // a page script or touch between the sample and apply still wins.
                    pending.applied = target
                    let applyID = UUID().uuidString
                    pending.applyID = applyID
                    self.traceReadingRestore("apply-DOM target=\(target)", pending: pending, view: view, decision: decision)
                    let result = await Self.readingJavaScript(Self.applyReadingLayoutScript, arguments: [
                        "address": pending.address.absoluteString, "documentID": layout.documentID,
                        "workerID": workerID.uuidString, "applyID": applyID,
                        "expectedX": layout.offset.x, "expectedY": layout.offset.y,
                        "x": (target.x + scroll.adjustedContentInset.left) / scale,
                        "y": (target.y + scroll.adjustedContentInset.top) / scale,
                        "expiresAt": Date().timeIntervalSince1970 * 1000 + max(0, deadline - ProcessInfo.processInfo.systemUptime) * 1000
                    ], in: view, deadline: deadline)
                    guard !Task.isCancelled, self.webView === view, self.pendingReadingRestore === pending,
                          pending.workerID == workerID else { return }
                    guard let applied = ReadingLayout(result) else {
                        self.traceReadingRestore("apply-DOM-refused", pending: pending, view: view)
                        return
                    }
                    // CSS scroll coordinates may round at the current zoom.
                    pending.applied = applied.geometry(in: view).offset
                case .wait: break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    // Capture after load handlers have chosen their initial place. The private
    // world keeps page scripts from changing the baseline or impersonating our apply.
    private static let readingLayoutScript = """
    (() => {
      const documentID = String(Date.now()) + ':' + Math.random();
      const position = () => ({x: visualViewport?.pageLeft ?? scrollX, y: visualViewport?.pageTop ?? scrollY});
      let baseline = null;
      let touched = false;
      let workerID = null;
      let application = null;
      addEventListener('touchstart', () => { touched = true; }, {capture: true, passive: true});
      addEventListener('pointerdown', () => { touched = true; }, {capture: true, passive: true});
      addEventListener('load', () => setTimeout(() => {
        baseline = position();
      }, 0), {once: true});
      const sample = () => baseline && ({
        address: location.href, documentID, workerID, ...position(), loadX: baseline.x, loadY: baseline.y,
        height: Math.max(document.documentElement.scrollHeight, document.body?.scrollHeight ?? 0), touched,
        applyID: application?.id ?? null, applyX: application?.x ?? null, applyY: application?.y ?? null
      });
      globalThis.__tesseraReadingLayout = {
        sample,
        begin: id => { workerID = id; return sample(); },
        didApply: id => { application = {id, ...position()}; return sample(); }
      };
    })();
    """

    private static let applyReadingLayoutScript = """
    const state = globalThis.__tesseraReadingLayout?.sample();
    if (Date.now() > expiresAt || !state || state.touched || state.address !== address || state.documentID !== documentID || state.workerID !== workerID || state.x !== expectedX || state.y !== expectedY) return null;
    window.scrollTo({left: x - (visualViewport?.offsetLeft ?? 0), top: y - (visualViewport?.offsetTop ?? 0), behavior: 'instant'});
    return globalThis.__tesseraReadingLayout.didApply(applyID);
    """

    private func fallbackFromRememberedAddress(_ view: WKWebView) -> Bool {
        guard !isExternal, let pending = pendingReadingRestore, pending.address != submittedURL else { return false }
        cancelReadingRestore()
        url = submittedURL
        loadPage(submittedURL, in: view)
        return true
    }

    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var openExternalURL: ((URL) -> Void)?
    @ObservationIgnored private var mayLoad = false
    @ObservationIgnored private var artifactFailure: String?
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>?
    @ObservationIgnored private var wantsInitialLoad = false
    @ObservationIgnored private var initialLoadDeferred = false
    @ObservationIgnored private var userFormSubmission: ArtifactWebFormSubmission?
    @ObservationIgnored private var provisionalRequestIsGET: Bool?
    /// When the page last left a window while it held the keyboard.
    @ObservationIgnored private var focusLeftAt: TimeInterval?
    /// Set while the main queue's turn in which the page gave up the
    /// keyboard runs: UIKit resigns a leaving subtree's first responder
    /// before any view in it hears that it is leaving.
    @ObservationIgnored private var resignedThisTurn = false

    /// A pose change moves the page to another surface within one layout
    /// pass; a later return (another section, another tab) is not one.
    var focusHandoverWindow: TimeInterval = 1

    private struct WaitingSurface {
        weak var view: ArtifactWebSurfaceContainer?
    }

    private static let formMessageName = "tesseraArtifactForm"
    private static let formWorld = WKContentWorld.world(name: "tessera-artifact-form")
    private static let formScript = """
    document.addEventListener('submit', event => {
      if (!event.isTrusted || !navigator.userActivation?.isActive) return;
      const form = event.target;
      if (!(form instanceof HTMLFormElement)) return;
      const button = event.submitter;
      const action = button?.hasAttribute('formaction') ? button.formAction : form.action;
      window.webkit.messageHandlers.tesseraArtifactForm.postMessage({action}).catch(() => {});
    }, true);
    // Whether the main page's focus is in a text field, so a selection there
    // isn't offered as a page comment (document review H-05).
    if (window === window.top) {
      let editing = false;
      const report = () => {
        const a = document.activeElement;
        const now = !!a && (a.isContentEditable || /^textarea$/i.test(a.localName) ||
          (/^input$/i.test(a.localName) && !/^(checkbox|radio|button|submit|reset|file|image|range|color|hidden)$/i.test(a.type)));
        if (now === editing) return;
        editing = now;
        window.webkit.messageHandlers.tesseraArtifactForm.postMessage({editing: now ? '1' : '0'}).catch(() => {});
      };
      document.addEventListener('focusin', report, true);
      document.addEventListener('focusout', () => setTimeout(report, 0), true);
    }
    """

    #if DEBUG
    // A document nonce changes even if WebKit reloads cached response bytes.
    private static let readingGenerationScript = """
    globalThis.__tesseraReadingGeneration = 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, character => {
      const value = Math.floor(Math.random() * 16);
      return (character === 'x' ? value : (value & 3) | 8).toString(16);
    });
    """
    #endif

    var displayURL: String { (url ?? initialURL).absoluteString }
    var canOpenInBrowser: Bool { ["http", "https"].contains((url ?? initialURL).scheme?.lowercased() ?? "") }

    init(url: URL, schemeRegistration: ArtifactWebSchemeRegistration? = nil, idiom: UIUserInterfaceIdiom? = nil, isExternal: Bool = false, throughHostProxy: ArtifactThroughHostProxy? = nil) {
        self.isExternal = isExternal
        self.throughHostProxy = throughHostProxy
        self.initialURL = url
        self.submittedURL = url
        self.url = url
        self.schemeRegistration = schemeRegistration
        self.idiom = idiom ?? UIDevice.current.userInterfaceIdiom
        super.init()
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    /// ⌘F: the system's find bar over this page.
    func presentFind() {
        guard let webView, let find = webView.findInteraction else { return }
        find.presentFindNavigator(showingReplace: false)
    }
    func stop() {
        wantsInitialLoad = false
        initialLoadDeferred = false
        userFormSubmission = nil
        provisionalRequestIsGET = nil
        webView?.stopLoading()
        if let webView { (schemeRegistration?.handler as? ArtifactSchemeHandler)?.cancelLoads(for: webView) }
    }

    func reload() {
        if recoverTerminatedProcess() { return }
        guard let webView else { return }
        let place = readingPlace
        restoreReadingOffset(place.offset, address: place.address)
        wantsInitialLoad = true
        if initialLoadTask != nil { return }
        guard mayLoad else { return }
        initialLoadDeferred = false
        artifactFailure = nil
        failure = nil
        if webView.url == nil { loadPage(url ?? initialURL, in: webView) }
        else { bindReadingRestore(webView.reload(), address: url ?? initialURL) }
    }

    private func recoverTerminatedProcess() -> Bool {
        guard processTerminated else { return false }
        processTerminated = false
        if let surface = mountedSurface { mountedSurface = nil; mount(surface) }
        return true
    }

    func load(_ url: URL) {
        guard containsInOrigin(url) else { navigationWasBlocked(); return }
        cancelReadingRestore()
        submittedURL = url
        self.url = url
        wantsInitialLoad = true
        artifactFailure = nil
        failure = nil
        if recoverTerminatedProcess() { return }
        if mayLoad {
            initialLoadDeferred = false
            if let webView { loadPage(url, in: webView) }
        }
    }

    func updateDocumentReviewAppearance(_ tokens: DesignTokens) {
        documentReviewTokens = tokens
        documentReviewBridge?.setAppearance(tokens)
    }

    func configureDocumentReview(_ model: DocumentReviewModel?) {
        guard !isExternal else { return }
        requestedDocumentReview = model
        guard let model else { documentReviewBridge?.disconnect(); documentReviewBridge = nil; return }
        if documentReviewBridge?.model !== model {
            documentReviewBridge?.disconnect()
            guard let webView else { return }
            documentReviewBridge = DocumentReviewPageBridge(view: webView, model: model, origin: initialURL, sourceProvider: { [weak webView, weak handler = schemeRegistration?.handler as? ArtifactSchemeHandler] address in
                guard let webView else { return nil }; return handler?.reviewSource(for: webView, address: address)
            }, oversizedProvider: { [weak webView, weak handler = schemeRegistration?.handler as? ArtifactSchemeHandler] address in
                guard let webView else { return false }; return handler?.reviewSourceExceedsLimit(for: webView, address: address) ?? false
            })
            if let url = webView.url, let bytes = (schemeRegistration?.handler as? ArtifactSchemeHandler)?.reviewSource(for: webView, address: url) {
                documentReviewBridge?.receivedSource(address: url, bytes: bytes)
            }
            if let documentReviewTokens { documentReviewBridge?.setAppearance(documentReviewTokens) }
            documentReviewBridge?.setActive(surfaceActive && !applicationBackgrounded)
        } else {
            documentReviewBridge?.update()
        }
    }

    func containsInOrigin(_ candidate: URL) -> Bool {
        (isExternal && ArtifactsWebPolicy.valid(candidate.absoluteString)) || ArtifactWebNavigationPolicy.containsInOrigin(candidate, initialURL: initialURL)
    }

    static func websiteDataStore(isExternal: Bool) -> WKWebsiteDataStore {
        isExternal ? WKWebsiteDataStore(forIdentifier: externalDataStoreID) : .nonPersistent()
    }

    func makeWebView(openExternalURL: @escaping (URL) -> Void) -> WKWebView {
        self.openExternalURL = openExternalURL
        if let webView { return webView }
        artifactFailure = nil
        failure = nil
        mayLoad = false
        wantsInitialLoad = true
        initialLoadDeferred = false
        userFormSubmission = nil
        let configuration = WKWebViewConfiguration()
        // Artifact sessions discard cookies with the page. External browsing
        // has a dedicated persistent store shared only by external tabs.
        configuration.websiteDataStore = throughHostProxy?.websiteDataStore ?? Self.websiteDataStore(isExternal: isExternal)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        if !isNetworkPage {
            configuration.userContentController.addScriptMessageHandler(
                ArtifactWebFormMessageHandler(model: self), contentWorld: Self.formWorld, name: Self.formMessageName
            )
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.formScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.formWorld
            ))
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.readingLayoutScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.formWorld
            ))
            #if DEBUG
            if ReadingPlaceShellFixture.isEnabled {
                configuration.userContentController.addUserScript(WKUserScript(
                    source: Self.readingGenerationScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.formWorld
                ))
            }
            #endif
        }
        var validRegistration = false
        if !isNetworkPage, let registration = schemeRegistration {
            let first = registration.scheme.unicodeScalars.first
            let letters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz")
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789+.-")
            if let first, letters.contains(first), registration.scheme.unicodeScalars.allSatisfy(allowed.contains),
               !WKWebView.handlesURLScheme(registration.scheme) {
                configuration.setURLSchemeHandler(registration.handler, forURLScheme: registration.scheme)
                validRegistration = registration.scheme == initialURL.scheme?.lowercased()
                if let artifacts = registration.handler as? ArtifactSchemeHandler {
                    artifacts.installFetchSupport(in: configuration.userContentController)
                }
            } else {
                failure = String(localized: "This page's URL scheme cannot be registered")
            }
        }
        let view = ArtifactPageWebView(frame: .zero, configuration: configuration)
        view.externalPage = isNetworkPage
        HiddenStatusBarScrollToTopPolicy.apply(to: view.scrollView, idiom: idiom)
        view.onResignFirstResponder = { [weak self] in
            guard let self, !self.resignedThisTurn else { return }
            self.resignedThisTurn = true
            DispatchQueue.main.async { [weak self] in self?.resignedThisTurn = false }
        }
        view.allowsBackForwardNavigationGestures = true
        view.isFindInteractionEnabled = true
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isOpaque = ArtifactWebCanvas.browserPage.isOpaque
        // Leave backgroundColor and underPageBackgroundColor at WebKit's
        // defaults: they follow the document's canvas and color-scheme. A
        // forced white under-page color would override dark-aware pages.
        view.scrollView.keyboardDismissMode = .interactive
        webView = view
        if let requestedDocumentReview { configureDocumentReview(requestedDocumentReview) }
        (schemeRegistration?.handler as? ArtifactSchemeHandler)?.setReviewSourceHandler(for: view) { [weak self] address, bytes in
            self?.documentReviewBridge?.receivedSource(address: address, bytes: bytes)
        }
        (schemeRegistration?.handler as? ArtifactSchemeHandler)?.setFileLimitHandler(for: view) { [weak self] message in
            self?.artifactFailure = message
            self?.failure = message
        }
        (schemeRegistration?.handler as? ArtifactSchemeHandler)?.setResponseHandler(for: view) { [weak self, weak view] address, _ in
            guard let self, let view, self.webView === view, let pending = self.pendingReadingRestore,
                  var expected = URLComponents(url: pending.address, resolvingAgainstBaseURL: false),
                  var source = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return false }
            // Fragments choose a place within a document, not a source request.
            expected.fragment = nil
            source.fragment = nil
            guard expected.url == source.url else { return false }
            return self.fallbackFromRememberedAddress(view)
        }
        let readingTouch = ArtifactReadingTouchRecognizer(target: nil, action: nil)
        readingTouch.name = "artifact-reading-touch"
        readingTouch.cancelsTouchesInView = false
        readingTouch.onTouch = { [weak self, weak view] in
            if let view { self?.reconcileReadingRestore(in: view, touched: true, source: "touch") }
        }
        view.addGestureRecognizer(readingTouch)
        observe(view)
        setSurfaceActive(surfaceActive)
        // Production creates these models only after openProxy has configured
        // the store. Also fail closed for an unstarted/stopped injected proxy:
        // makeWebView loads network pages immediately below.
        if let throughHostProxy, !throughHostProxy.isRunning {
            failure = String(localized: "This page could not be opened safely")
            return view
        }
        let scheme = initialURL.scheme?.lowercased() ?? ""
        if failure == nil, initialURL.host != nil, initialURL.user == nil, initialURL.password == nil,
           scheme == "http" || scheme == "https" || validRegistration {
            if ArtifactServedPageRules.applies(to: initialURL) {
                initialLoadTask = Task { [weak self, weak view] in
                    let rules = await ArtifactServedPageRuleList.compiled()
                    guard !Task.isCancelled, let self, let view, self.webView === view else { return }
                    self.initialLoadTask = nil
                    // A remote page must never reach this device's own listeners,
                    // so a page without its rules does not load at all.
                    guard let rules else {
                        self.failure = String(localized: "This page could not be opened safely")
                        return
                    }
                    view.configuration.userContentController.add(rules)
                    self.mayLoad = true
                    guard self.wantsInitialLoad else { return }
                    // A pane hid this page while its rules compiled. Out of
                    // sight it requests nothing until a surface shows it.
                    if self.mountedSurface == nil { self.initialLoadDeferred = true }
                    else { self.loadPage(self.url ?? self.initialURL, in: view) }
                }
            } else {
                mayLoad = true
                loadPage(url ?? initialURL, in: view)
            }
        } else if failure == nil {
            failure = String(localized: "This page's URL cannot be opened")
        }
        return view
    }

    fileprivate func mount(_ surface: ArtifactWebSurfaceContainer) {
        guard !isDiscarded else { return }
        if processTerminated { mountedSurface = surface; return }
        waitingSurfaces.removeAll { $0.view == nil || $0.view === surface }
        if let mountedSurface, mountedSurface !== surface {
            waitingSurfaces.append(WaitingSurface(view: surface))
            return
        }
        openExternalURL = surface.openExternalURL
        guard mountedSurface !== surface else { return }
        mountedSurface = surface
        let view = makeWebView(openExternalURL: surface.openExternalURL)
        // A fresh surface starts at zero size. A page laid out at that width
        // reflows many times taller, and when the real width returns WebKit
        // clamps the reader's place to the page's end. Keep the page's last
        // size until the surface has one of its own (see layoutSubviews).
        view.autoresizingMask = []
        if ArtifactWebSurfaceContainer.isUsable(surface.bounds.size) { view.frame = surface.bounds }
        else { surface.clipsToBounds = true }
        surface.onWillLeaveWindow = { [weak self, weak surface] in
            guard let self, self.mountedSurface === surface else { return }
            self.documentReviewBridge?.setActive(false)
            self.javaScriptPanel?.finish(accepting: false)
            self.noteFocusIfLeaving()
        }
        surface.onDidMoveToWindow = { [weak self, weak surface] in
            guard let self, self.mountedSurface === surface else { return }
            self.documentReviewBridge?.setActive(self.surfaceActive && !self.applicationBackgrounded)
            self.restoreFocusIfHandedOver()
        }
        // Moved straight from the previous surface: within one window the
        // page never leaves it, so it keeps first responder and its keyboard.
        surface.addSubview(view)
        setSurfaceActive(surfaceActive)
        restoreFocusIfHandedOver()
        if initialLoadDeferred {
            initialLoadDeferred = false
            if wantsInitialLoad { loadPage(url ?? initialURL, in: view) }
        }
    }

    fileprivate func unmount(_ surface: ArtifactWebSurfaceContainer) {
        waitingSurfaces.removeAll { $0.view == nil || $0.view === surface }
        guard mountedSurface === surface else { return }
        noteFocusIfLeaving()
        mountedSurface = nil
        javaScriptPanel?.finish(accepting: false)
        openExternalURL = nil
        while !waitingSurfaces.isEmpty {
            if let next = waitingSurfaces.removeFirst().view {
                mount(next)
                return
            }
        }
        if let webView, appliedMediaSuspended != true {
            appliedMediaSuspended = true
            mediaSuspensionApplications += 1
            webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
        webView?.removeFromSuperview()
        updateReadingRestoreActivity()
    }

    /// The page holds the keyboard as it leaves, or gave it up in this turn
    /// because it is leaving.
    private func noteFocusIfLeaving() {
        guard let view = webView,
              resignedThisTurn || ArtifactWebSurfaceContainer.holdsFirstResponder(view) else { return }
        focusLeftAt = ProcessInfo.processInfo.systemUptime
    }

    /// A handover keeps the keyboard only if nobody else has taken input.
    private func restoreFocusIfHandedOver() {
        guard let leftAt = focusLeftAt, let view = webView, let window = view.window else { return }
        focusLeftAt = nil
        guard ProcessInfo.processInfo.systemUptime - leftAt <= focusHandoverWindow,
              !ArtifactWebSurfaceContainer.holdsFirstResponder(view) else { return }
        let activeWindows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows)
        guard !ArtifactWebSurfaceContainer.holdsFirstResponder(window),
              !activeWindows.contains(where: { $0.isKeyWindow && ArtifactWebSurfaceContainer.holdsFirstResponder($0) }) else { return }
        view.becomeFirstResponder()
    }

    func discard() {
        onProcessTermination = nil
        discardWebView()
    }

    private func discardWebView() {
        documentReviewBridge?.disconnect(); documentReviewBridge = nil
        isDiscarded = true
        javaScriptPanel?.finish(accepting: false)
        processTerminated = false
        cancelReadingRestore()
        initialLoadTask?.cancel()
        initialLoadTask = nil
        stop()
        if let webView {
            (schemeRegistration?.handler as? ArtifactSchemeHandler)?.removeFileLimitHandler(for: webView)
            (schemeRegistration?.handler as? ArtifactSchemeHandler)?.removeResponseHandler(for: webView)
            (schemeRegistration?.handler as? ArtifactSchemeHandler)?.removeReviewSourceHandler(for: webView)
        }
        webView?.removeFromSuperview()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        for observation in observations { observation.invalidate() }
        observations.removeAll()
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView?.configuration.userContentController.removeAllUserScripts()
        webView = nil
        #if DEBUG
        lastTracedRestore = nil
        #endif
        mountedSurface = nil
        waitingSurfaces.removeAll()
        mayLoad = false
        initialLoadDeferred = false
        openExternalURL = nil
        canGoBack = false
        canGoForward = false
        isLoading = false
        progress = 0
    }

    private func observe(_ view: WKWebView) {
        #if DEBUG
        let offsetOptions: NSKeyValueObservingOptions = [.old, .new]
        #else
        let offsetOptions: NSKeyValueObservingOptions = [.new]
        #endif
        observations = [
            view.scrollView.observe(\.contentOffset, options: offsetOptions) { [weak self, weak view] _, change in
                MainActor.assumeIsolated {
                    if let view {
                        self?.traceReadingRestore("native-offset-notification old=\(String(describing: change.oldValue)) new=\(String(describing: change.newValue))", view: view)
                        self?.reconcileReadingRestore(in: view, source: "offset")
                    }
                }
            },
            view.observe(\.canGoBack, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoForward = view.canGoForward }
            },
            view.observe(\.isLoading, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.isLoading = view.isLoading }
            },
            view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.progress = min(1, max(0, view.estimatedProgress)) }
            },
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let url = view.url, self?.containsInOrigin(url) == true else { return }
                    self?.url = url
                    if !view.isLoading { self?.onCommittedURL?(url, true) }
                    self?.reconcileReadingRestore(in: view, source: "URL")
                }
            },
            view.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.title = view.title }
            },
        ]
    }

    private func decision(for action: WKNavigationAction, destination: URL) -> ArtifactWebNavigationPolicy.Decision {
        let trigger: ArtifactWebNavigationPolicy.Trigger
        switch action.navigationType {
        case .linkActivated: trigger = .linkActivated
        case .formSubmitted: trigger = .formSubmitted
        default: trigger = .other
        }
        let userInitiatedForm = trigger == .formSubmitted && userFormSubmission?.matches(
            destination: destination, source: action.sourceFrame.request.url, now: ProcessInfo.processInfo.systemUptime
        ) == true
        userFormSubmission = nil
        return ArtifactWebNavigationPolicy.decision(initialURL: initialURL, destination: destination, trigger: trigger,
                                                    targetsMainFrame: action.targetFrame?.isMainFrame != false,
                                                    userInitiatedForm: userInitiatedForm, isExternal: isExternal, throughHost: throughHostProxy != nil, currentURL: webView?.url)
    }

    private func routeOutside(_ url: URL) {
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            guard ArtifactsWebPolicy.valid(url.absoluteString) else { return }
            openArtifactURL?(url)
        } else if ["mailto", "tel"].contains(url.scheme?.lowercased() ?? "") { openExternalURL?(url) }
    }

    private func navigationWasBlocked(form: Bool = false) {
        let message = form
            ? String(localized: "This form cannot continue in a different tab.")
            : String(localized: "This page tried to open a link outside this tab. Tap a link to open it.")
        artifactFailure = message
        failure = message
    }

    private func routePopup(_ action: WKNavigationAction, to url: URL, in view: WKWebView) {
        guard popupRequestAllowed(action.request) else { return }
        if !isExternal, ArtifactWebNavigationPolicy.containsInOrigin(url, initialURL: initialURL) {
            view.load(action.request)
        } else if (isExternal && ArtifactsWebPolicy.valid(url.absoluteString)) || decision(for: action, destination: url) == .openExternal {
            routeOutside(url)
        } else {
            navigationWasBlocked()
        }
    }

    private func popupRequestAllowed(_ request: URLRequest) -> Bool {
        // A URL-only tab cannot carry a body or its original request context.
        // Refuse rather than replaying a submitted form as GET.
        guard request.httpMethod?.uppercased() == "GET" else {
            let message = String(localized: "This form opens a new window. Open this page in Safari to submit it.")
            artifactFailure = message
            failure = message
            return false
        }
        return true
    }

    private func report(_ error: Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        if isExternal, let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, ArtifactsWebPolicy.valid(failed.absoluteString) { url = failed }
        networkFailure = error.domain == NSURLErrorDomain && [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet].contains(error.code)
        failure = error.localizedDescription
    }
}

/// WKUserContentController retains its handler. Keep that edge weak so a
/// retained web view cannot keep its page owner and data store alive forever.
@MainActor
private final class ArtifactWebFormMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var model: ArtifactWebViewModel?

    init(model: ArtifactWebViewModel) { self.model = model }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let model else { replyHandler(nil, "page session ended"); return }
        model.userContentController(userContentController, didReceive: message, replyHandler: replyHandler)
    }
}

/// The presentation container leaves its window on dismissal, even when
/// UIKit or a caller still retains the alert. Resume WebKit after it leaves
/// so a script's next dialog can use the same presenter.
@MainActor
final class ArtifactJavaScriptPanel: UIView {
    private(set) weak var alert: UIAlertController?
    private var reply: (@MainActor (String?) -> Void)?
    private var response: String?
    private(set) var isPending = true

    init(alert: UIAlertController, reply: @escaping @MainActor (String?) -> Void) {
        self.alert = alert
        self.reply = reply
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func finish(accepting: Bool) {
        guard isPending else { return }
        isPending = false
        response = accepting ? (alert?.textFields?.first?.text ?? "") : nil
        dismiss()
    }

    fileprivate func didPresent() {
        if isPending {
            alert?.presentationController?.containerView?.addSubview(self)
        } else {
            dismiss()
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil, window != nil {
            // UIKit may run the selected action as the transition completes.
            DispatchQueue.main.async { if self.window == nil { self.deliver() } }
        }
        super.willMove(toWindow: newWindow)
    }

    private func deliver() {
        guard let reply else { return }
        isPending = false
        self.reply = nil
        reply(response)
    }

    private func dismiss() {
        guard let alert, let host = alert.presentingViewController,
              host.presentedViewController === alert else { deliver(); return }
        if !alert.isBeingDismissed {
            host.dismiss(animated: false) { self.deliver() }
        } else if window == nil {
            deliver()
        }
    }

    deinit {
        // A refused presentation can release the alert without ever mounting it.
        if let reply {
            let response = response
            Task { @MainActor in reply(response) }
        }
    }
}

extension ArtifactWebViewModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        presentJavaScriptPanel(webView, frame: frame, message: message, showsCancel: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        presentJavaScriptPanel(webView, frame: frame, message: message) { completionHandler($0 != nil) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        presentJavaScriptPanel(webView, frame: frame, message: prompt, defaultText: defaultText ?? "", reply: completionHandler)
    }

    private func presentJavaScriptPanel(_ view: WKWebView, frame: WKFrameInfo, message: String,
                                        showsCancel: Bool = true, defaultText: String? = nil, attempt: Int = 0,
                                        reply: @escaping @MainActor (String?) -> Void) {
        guard self.webView === view, mountedSurface?.webView === view, surfaceActive, !applicationBackgrounded,
              !isDiscarded, javaScriptPanel?.isPending != true, let window = view.window, !window.isHidden,
              var presenter = window.rootViewController else { reply(nil); return }
        while let presented = presenter.presentedViewController { presenter = presented }
        // The page resumes as soon as a dialog answers, while its alert may still be leaving
        // (animation, keyboard). Wait for it rather than skipping the page's next dialog.
        if let previous = javaScriptPanel?.alert, presenter === previous, attempt < 40 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                guard let self else { reply(nil); return }
                presentJavaScriptPanel(view, frame: frame, message: message, showsCancel: showsCancel,
                                       defaultText: defaultText, attempt: attempt + 1, reply: reply)
            }
            return
        }
        // A covered tab must not present a site's dialog over another sheet.
        guard view.isDescendant(of: presenter.view), !presenter.isBeingPresented,
              !presenter.isBeingDismissed else { reply(nil); return }
        let origin = frame.securityOrigin
        let title = origin.host.isEmpty ? String(localized: "Unknown website")
            : "\(origin.protocol)://\(origin.host)" + (origin.port > 0 ? ":\(origin.port)" : "")
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let panel = ArtifactJavaScriptPanel(alert: alert, reply: reply)
        if let defaultText { alert.addTextField { $0.text = defaultText } }
        if showsCancel {
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in panel.finish(accepting: false) })
        }
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in panel.finish(accepting: true) })
        javaScriptPanel = panel
        presenter.present(alert, animated: false) { panel.didPresent() }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard self.webView === webView, let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if navigationAction.shouldPerformDownload, let source = navigationAction.sourceFrame.request.url,
           containsInOrigin(source), ArtifactWebNavigationPolicy.canDownloadBlob(url, source: source) {
            decisionHandler(.download)
            return
        }
        if navigationAction.targetFrame == nil {
            decisionHandler(.cancel)
            routePopup(navigationAction, to: url, in: webView)
            return
        }
        let isGET = navigationAction.request.httpMethod?.uppercased() == "GET"
        let mayBeRedirect = navigationAction.navigationType == .other
        switch decision(for: navigationAction, destination: url) {
        case .openExternal:
            let canOpen = isGET && (!mayBeRedirect || provisionalRequestIsGET != false)
            provisionalRequestIsGET = nil
            decisionHandler(.cancel)
            if ["mailto", "tel"].contains(url.scheme?.lowercased() ?? "") || canOpen {
                routeOutside(url)
            } else { navigationWasBlocked(form: true) }
            return
        case .cancel:
            decisionHandler(.cancel)
            if navigationAction.targetFrame?.isMainFrame == true {
                provisionalRequestIsGET = nil
                navigationWasBlocked()
            }
            return
        case .allow: break
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            // A redirect can omit the original method from later callbacks.
            provisionalRequestIsGET = isGET && (!mayBeRedirect || provisionalRequestIsGET != false)
        }
        decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard self.webView === webView else { decisionHandler(.cancel); return }
        guard let url = navigationResponse.response.url,
              containsInOrigin(url) || (throughHostProxy != nil && !navigationResponse.isForMainFrame
                  && ArtifactsWebPolicy.valid(url.absoluteString)) else {
            let isGET = provisionalRequestIsGET
            if navigationResponse.isForMainFrame { provisionalRequestIsGET = nil }
            decisionHandler(.cancel)
            // Redirects may arrive without another action callback. They can
            // create an in-app tab, but never launch a system application.
            if navigationResponse.isForMainFrame, let url = navigationResponse.response.url,
               !isExternal, ArtifactsWebPolicy.valid(url.absoluteString),
               ArtifactsLinkClassifier.classify(url.absoluteString) == .external {
                if isGET == true { routeOutside(url) }
                else { navigationWasBlocked(form: isGET == false) }
            }
            else if navigationResponse.isForMainFrame { navigationWasBlocked() }
            return
        }
        if !isExternal, let response = navigationResponse.response as? HTTPURLResponse,
           navigationResponse.isForMainFrame, response.statusCode >= 400,
           pendingReadingRestore?.address != submittedURL, pendingReadingRestore != nil {
            decisionHandler(.cancel)
            _ = fallbackFromRememberedAddress(webView)
            return
        }
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        documentReviewBridge?.started()
        traceReadingRestore("didStart", view: webView, navigation: navigation)
        if let pending = pendingReadingRestore, pending.navigation !== navigation { cancelReadingRestore() }
        userFormSubmission = nil
        networkFailure = false
        artifactFailure = nil
        failure = nil
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        provisionalRequestIsGET = nil
        traceReadingRestore("didCommit", view: webView, navigation: navigation)
        // The new document reports its own field focus.
        (webView as? ArtifactPageWebView)?.editingTextField = false
        if let url = webView.url, containsInOrigin(url) { onCommittedURL?(url, false) }
        // A provisional navigation can still expose the previous document's URL.
        if let pending = pendingReadingRestore, pending.navigation === navigation {
            pending.committed = true
            reconcileReadingRestore(in: webView)
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        traceReadingRestore("didFinish", view: webView, navigation: navigation)
        if let url = webView.url, containsInOrigin(url) { onCommittedURL?(url, false) }
        failure = artifactFailure
        restoreAfterLoad(webView, navigation: navigation)
        if artifactFailure == nil { documentReviewBridge?.loaded() } else { documentReviewBridge?.failed() }
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if pendingReadingRestore?.navigation === navigation { cancelReadingRestore() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if pendingReadingRestore?.navigation === navigation { cancelReadingRestore() }
        report(error)
        documentReviewBridge?.failed()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled {
            provisionalRequestIsGET = nil
            if fallbackFromRememberedAddress(webView) { return }
        }
        if pendingReadingRestore?.navigation === navigation { cancelReadingRestore() }
        report(error)
        documentReviewBridge?.failed()
    }

    func webView(_ webView: WKWebView, willPresentEditMenuWithAnimator animator: any UIEditMenuInteractionAnimating) { documentReviewBridge?.menuPresence(true) }
    func webView(_ webView: WKWebView, willDismissEditMenuWithAnimator animator: any UIEditMenuInteractionAnimating) {
        animator.addCompletion { [weak self] in self?.documentReviewBridge?.menuPresence(false) }
    }

    func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let address = elementInfo.linkURL, ArtifactsWebPolicy.valid(address.absoluteString) else {
            completionHandler(nil)
            return
        }
        completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { suggested in
            var actions = suggested
            if !ArtifactsWebPolicy.isLoopback(address.absoluteString) {
                actions.append(UIAction(title: String(localized: "Open in Safari"), image: UIImage(systemName: "safari")) { _ in
                    UIApplication.shared.open(address)
                })
            }
            return UIMenu(children: actions)
        })
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        if onProcessTermination?() == true { return }
        let surface = mountedSurface
        let place = readingPlace
        // Native recovery keeps the store's membership callback.
        discardWebView()
        isDiscarded = false
        processTerminated = true
        mountedSurface = surface
        restoreReadingOffset(place.offset, address: place.address)
        failure = String(localized: "This page was released to free memory. Reload to open it again.")
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard self.webView === webView, let url = navigationAction.request.url else { return nil }
        routePopup(navigationAction, to: url, in: webView)
        return nil
    }
}

extension ArtifactWebViewModel: WKScriptMessageHandlerWithReply {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard !isNetworkPage, let webView, message.name == Self.formMessageName, message.world === Self.formWorld,
              message.webView === webView, let source = message.frameInfo.request.url, containsInOrigin(source),
              let body = message.body as? [String: String] else {
            replyHandler(nil, "form origin was refused")
            return
        }
        if let editing = body["editing"] {
            if message.frameInfo.isMainFrame { (webView as? ArtifactPageWebView)?.editingTextField = editing == "1" }
            replyHandler(nil, nil)
            return
        }
        guard let rawAction = body["action"], let action = URL(string: rawAction) else {
            replyHandler(nil, "form origin was refused")
            return
        }
        userFormSubmission = .init(action: action, source: source, uptime: ProcessInfo.processInfo.systemUptime)
        replyHandler(nil, nil)
    }
}

@MainActor
struct ArtifactWebSurface: UIViewRepresentable {
    @Environment(\.artifactBrowserChromeTopInset) private var browserChromeInset
    @Environment(\.designTokens) private var T
    @Environment(ShortcutStore.self) private var shortcutStore: ShortcutStore?
    let model: ArtifactWebViewModel
    let openExternalURL: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeUIView(context: Context) -> ArtifactWebSurfaceContainer {
        let surface = context.coordinator.makeUIView(openExternalURL: openExternalURL)
        surface.shortcutStore = shortcutStore
        return surface
    }
    func updateUIView(_ uiView: ArtifactWebSurfaceContainer, context: Context) {
        uiView.openExternalURL = openExternalURL
        uiView.shortcutStore = shortcutStore
        model.mount(uiView)
        uiView.browserChromeInset = browserChromeInset
        uiView.applyBrowserChromeInset()
        model.updateDocumentReviewAppearance(T)
    }

    static func dismantleUIView(_ uiView: ArtifactWebSurfaceContainer, coordinator: Coordinator) {
        coordinator.model.unmount(uiView)
    }

    @MainActor
    final class Coordinator {
        let model: ArtifactWebViewModel
        init(model: ArtifactWebViewModel) { self.model = model }

        func makeUIView(openExternalURL: @escaping (URL) -> Void) -> ArtifactWebSurfaceContainer {
            let surface = ArtifactWebSurfaceContainer(frame: .zero)
            surface.openExternalURL = openExternalURL
            model.mount(surface)
            return surface
        }
    }
}

private final class ArtifactReadingTouchRecognizer: UIGestureRecognizer {
    var onTouch: (() -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        onTouch?()
        // Observe touch-down without claiming the page's gesture.
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}


/// Hosts a page's web view, and so sits on a focused page's way up the
/// responder chain.
///
/// A press the focused page leaves alone still reaches the hidden
/// `.keyboardShortcut` buttons above it, but only after WebKit has offered
/// it to the page, whose own key handling could keep it. The browser's
/// chords wait here instead, as key commands, which UIKit matches along the
/// first responder's chain before the page gets the press, so they win as a
/// browser's do. They relay to the browser holding the keyboard in this
/// window, as a terminal beside a Duo pane does. Nothing here overrides
/// `pressesBegan`: every other press passes through.
/// WebKit sends its content view's resign through the web view, so the page
/// hears when it gives up the keyboard, before the surface hears it leave.

final class ArtifactPageWebView: WKWebView {
    var externalPage = false
    var reviewComment: (() -> Void)?
    var reviewCommentEnabled = false
    /// The page's focus is in a text field (its form script says so): a
    /// selection there is the person's own typing, not page text to comment on.
    var editingTextField = false
    private var offersComment: Bool { reviewCommentEnabled && !editingTextField }
    @objc func commentDocumentSelection(_ sender: Any?) { if offersComment { reviewComment?() } }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(commentDocumentSelection(_:)) { return offersComment }
        return super.canPerformAction(action, withSender: sender)
    }
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard offersComment else { return }
        builder.insertChild(UIMenu(options: .displayInline, children: [UICommand(title: String(localized: "Comment"), action: #selector(commentDocumentSelection(_:)))]), atEndOfMenu: .standardEdit)
    }
    var onResignFirstResponder: (() -> Void)?

    override func resignFirstResponder() -> Bool {
        let held = ArtifactWebSurfaceContainer.holdsFirstResponder(self)
        let resigned = super.resignFirstResponder()
        if held, resigned { onResignFirstResponder?() }
        return resigned
    }
}

final class ArtifactWebSurfaceContainer: UIView {
    var openExternalURL: (URL) -> Void = { _ in }
    var shortcutStore: ShortcutStore?
    var browserChromeInset: CGFloat = 0
    var webView: WKWebView? { subviews.first as? WKWebView }

    func applyBrowserChromeInset() {
        guard let webView else { return }
        if #available(iOS 26.0, *) {
            // WebKit owns its scroll view's insets here and overrode a
            // contentInset set on it: the page's first lines stayed under the
            // floating address bar and tab strip. Obscured insets lay the page
            // out below the chrome and keep fixed and sticky elements clear.
            if webView.obscuredContentInsets.top != browserChromeInset {
                let scroll = webView.scrollView
                let atTop = scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1
                webView.obscuredContentInsets.top = browserChromeInset
                // A page laid out before the chrome measured itself stayed at
                // its old top: its first lines under the address bar and tab
                // strip (RB5, iPad, slow launch). A page at its top stays there.
                if atTop {
                    DispatchQueue.main.async { [weak webView] in
                        // Either way: a grown inset left the page under the
                        // chrome, a shrunk one a gap above it.
                        guard let scroll = webView?.scrollView,
                              abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) > 0.5 else { return }
                        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
                    }
                }
            }
            return
        }
        let scroll = webView.scrollView
        guard scroll.contentInset.top != browserChromeInset else { return }
        let atTop = scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1
        scroll.contentInset.top = browserChromeInset
        scroll.verticalScrollIndicatorInsets.top = browserChromeInset
        if atTop { scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false) }
    }

    /// Zero (or sub-point) sizes are a surface still waiting for layout, not a
    /// width to lay the page out at.
    static func isUsable(_ size: CGSize) -> Bool { size.width >= 1 && size.height >= 1 }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyBrowserChromeInset()
        // Until then the page keeps its old size; don't let it draw outside.
        clipsToBounds = !Self.isUsable(bounds.size)
        guard !clipsToBounds, let webView, webView.frame != bounds else { return }
        webView.frame = bounds
    }

    /// The page's model notes whether its page leaves the window with the
    /// keyboard, and gives it back once this surface is in one.
    var onWillLeaveWindow: (() -> Void)?
    var onDidMoveToWindow: (() -> Void)?

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil, window != nil { onWillLeaveWindow?() }
        super.willMove(toWindow: newWindow)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onDidMoveToWindow?() }
    }

    /// WebKit's first responder is a view deep inside the web view.
    static func holdsFirstResponder(_ view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains(where: holdsFirstResponder)
    }

    override var keyCommands: [UIKeyCommand]? {
        guard ArtifactsKeyboardFocus.shared.relay(in: window) != nil else { return super.keyCommands }
        let browser = ArtifactsBrowserKeyCommands.make(selector: #selector(browserShortcutFired(_:))) { [shortcutStore] in
            StoredShortcut.binding($0, in: shortcutStore)
        }
        return browser + (super.keyCommands ?? [])
    }

    @objc func browserShortcutFired(_ sender: UIKeyCommand) {
        guard let command = ArtifactsBrowserKeyCommands.command(for: sender) else { return }
        ArtifactsKeyboardFocus.shared.relay(in: window)?.fire(command)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(browserShortcutFired(_:)) else { return super.canPerformAction(action, withSender: sender) }
        guard let relay = ArtifactsKeyboardFocus.shared.relay(in: window) else { return false }
        guard let command = (sender as? UIKeyCommand).flatMap(ArtifactsBrowserKeyCommands.command(for:)) else { return true }
        return relay.available.contains(command)
    }
}


struct ArtifactWebDownload: Identifiable {
    let id = UUID()
    let fileURL: URL
}

extension ArtifactWebViewModel: WKDownloadDelegate {
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { completionHandler(nil); return }
        let file = directory.appendingPathComponent((suggestedFilename as NSString).lastPathComponent)
        downloadFiles[ObjectIdentifier(download)] = file
        completionHandler(file)
    }
    func downloadDidFinish(_ download: WKDownload) {
        if let file = downloadFiles.removeValue(forKey: ObjectIdentifier(download)) { downloadedFile = .init(fileURL: file) }
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let file = downloadFiles.removeValue(forKey: ObjectIdentifier(download)) { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        report(error)
    }
}
