import Observation
import SwiftUI
import UIKit
import TesseraArtifactsCore

struct BrowserPageIdentity: Equatable {
    let tabID: String
    let url: URL
    let handlerID: ObjectIdentifier?
    /// The tab's address submissions: a new one loads `url` again.
    var navigation = 0
    var isForwarded = false
    var target: ArtifactsTarget? = nil
    var proxyID: ObjectIdentifier? = nil
}

@MainActor
struct BrowserPageSession {
    let identity: BrowserPageIdentity
    let model: ArtifactWebViewModel
}

/// Each browser surface owns one session; a workspace shares its session
/// between the retained slot and its sheet. Metadata does not replace a page.
@MainActor @Observable
final class ArtifactPageSession {
    private(set) var session: BrowserPageSession?
    private let keepsPlace: Bool
    private var rememberedIdentity: BrowserPageIdentity?
    private var rememberedURL: URL?
    private var rememberedOffset = CGPoint.zero

    init(keepsPlace: Bool = false) { self.keepsPlace = keepsPlace }

    func evict() {
        if let session {
            rememberedIdentity = session.identity
            let place = session.model.readingPlace
            rememberedURL = place.address
            rememberedOffset = place.offset
        }
        session?.model.discard()
        session = nil
    }


    static func pageIdentity(for tab: ArtifactTab?, store: any ArtifactsBrowserStore) -> BrowserPageIdentity? {
        guard let tab else { return nil }
        switch store.content(for: tab.id) {
        case let .externalPage(url):
            return .init(tabID: tab.id, url: url, handlerID: nil, navigation: store.pageNavigation(for: tab.id), target: tab.target)
        case let .servedPage(url, registration):
            return .init(tabID: tab.id, url: url, handlerID: ObjectIdentifier(registration.handler),
                         navigation: store.pageNavigation(for: tab.id), target: tab.target)
        case let .forwardedPage(url, _, _):
            return .init(tabID: tab.id, url: url,
                         handlerID: previewRegistration(tab.id, store: store).map { ObjectIdentifier($0.handler) },
                         navigation: store.pageNavigation(for: tab.id), isForwarded: true, target: tab.target,
                         proxyID: store.throughHostProxy(tab.id).map(ObjectIdentifier.init))
        default: return nil
        }
    }

    func webModel(for tab: ArtifactTab?, store: any ArtifactsBrowserStore) -> ArtifactWebViewModel? {
        session?.identity == Self.pageIdentity(for: tab, store: store) ? session?.model : nil
    }

    func updatePageSession(for tab: ArtifactTab?, store: any ArtifactsBrowserStore) {
        guard let identity = Self.pageIdentity(for: tab, store: store) else {
            end()
            return
        }
        guard session?.identity != identity else { return }
        // A tab's edited address on the same origin loads in its web view,
        // as a browser's does, keeping its history for back.
        if let current = session, current.identity.tabID == identity.tabID,
           current.identity.handlerID == identity.handlerID, current.identity.proxyID == identity.proxyID, current.model.isExternal == (tab?.isExternal == true),
           (current.model.isExternal || Self.sameOrigin(current.identity.url, identity.url)), current.model.containsInOrigin(identity.url) {
            if let tab {
                current.model.onCommittedURL = { [weak store] url, sameDocument in
                    store?.webNavigationCommitted(tab.id, url: url, target: tab.target, sameDocument: sameDocument)
                }
            }
            current.model.load(identity.url)
            session = .init(identity: identity, model: current.model)
            return
        }
        let previous = session?.identity ?? rememberedIdentity
        let restores = keepsPlace && previous?.tabID == identity.tabID
            && previous?.url == identity.url && previous?.navigation == identity.navigation && previous?.target == identity.target
        if keepsPlace { evict() } else { end() }
        if !restores { rememberedOffset = .zero; rememberedURL = nil }
        let registration: ArtifactWebSchemeRegistration?
        if case let .servedPage(_, value) = store.content(for: identity.tabID) { registration = value }
        else { registration = Self.previewRegistration(identity.tabID, store: store) }
        let external = tab?.isExternal == true
        let committed = tab.flatMap { ArtifactPageForwarder.readingURL(for: $0, loadedURL: identity.url) }
            ?? tab?.currentURL.flatMap { raw -> URL? in
            guard ArtifactsWebPolicy.valid(raw), let address = URL(string: raw) else { return nil }
            if external { return address }
            return ArtifactsSOCKS.endpoint(url: raw) == ArtifactsSOCKS.endpoint(url: identity.url.absoluteString) ? address : nil
        }
        let address = (restores ? rememberedURL : nil) ?? committed ?? identity.url
        let canRestore = (restores || committed != nil) && (external || Self.sameOrigin(address, identity.url))
            && ((registration?.handler as? ArtifactSchemeHandler)?.canServe(address) ?? true)
        let model = ArtifactWebViewModel(url: identity.url, schemeRegistration: registration, isExternal: tab?.isExternal == true,
                                         throughHostProxy: store.throughHostProxy(identity.tabID))
        if let tab {
            model.onCommittedURL = { [weak store] url, sameDocument in
                store?.webNavigationCommitted(tab.id, url: url, target: identity.target ?? tab.target, sameDocument: sameDocument)
            }
            model.fallbackHostLabel = tab.hostLabel
            model.openArtifactURL = { [weak store] url in
                guard let current = store?.tab(tab.id) else { return }
                store?.openExternal(url, from: current)
            }
            model.loadThroughHost = { [weak store] url in store?.loadThroughHost(tab.id, url: url, networkFailure: true) }
            model.canLoadThroughHost = { [weak store] url in
                store?.canLoadThroughHost(tab.id, url: url, networkFailure: true) == true
            }
        }
        #if DEBUG
        if tab?.isExternal == true, store is ArtifactsBrowserPreviewStore {
            let scheme = ProcessInfo.processInfo.environment["TESSERA_EXTERNAL_PREVIEW_DARK"] == "1"
                ? "<meta name='color-scheme' content='light dark'>" : ""
            model.externalPreviewHTML = "<html>\(scheme)<meta name='viewport' content='width=device-width'><title>external page</title><body style='font:18px system-ui;padding:24px'><h1>external page</h1><p>loaded from the device</p><input placeholder='type here'></body></html>"
        }
        #endif
        if canRestore { model.restoreReadingOffset(rememberedOffset, address: address) }
        session = .init(identity: identity, model: model)
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && lhs.port == rhs.port
    }

    func stop() { session?.model.stop() }

    func end() {
        session?.model.discard()
        session = nil
        rememberedIdentity = nil
        rememberedURL = nil
        rememberedOffset = .zero
    }

    func refresh(_ tab: ArtifactTab?, store: any ArtifactsBrowserStore) {
        Self.refresh(tab, store: store, webModel: webModel(for: tab, store: store))
    }

    static func refresh(_ tab: ArtifactTab?, store: any ArtifactsBrowserStore, webModel: ArtifactWebViewModel? = nil) {
        guard let tab else { return }
        if store.filesReconnect(for: tab.id) != nil { store.connectFiles(tab.id); return }
        if tab.isExternal { webModel?.reload(); return }
        guard store.presentation(for: tab.id).canRefresh || store.canRetry(tab.id), store.isLive(hostID: tab.hostID) else { return }
        let isServedPage: Bool
        if case .servedPage = store.content(for: tab.id) { isServedPage = true }
        else { isServedPage = false }
        store.refresh(tab.id)
        if !isServedPage { webModel?.reload() }
    }

    private static func previewRegistration(_ tabID: String, store: any ArtifactsBrowserStore) -> ArtifactWebSchemeRegistration? {
        #if DEBUG
        return (store as? ArtifactsBrowserPreviewStore)?.registration(for: tabID)
        #else
        return nil
        #endif
    }
}

extension EnvironmentValues {
    @Entry var artifactSurfaceVisible = true
    /// A review may take bare keys (j/k) as first responder: the browser holds
    /// the keyboard and nothing covers it. A Duo pane says no: the terminal
    /// beside it keeps the keyboard and reclaims it on every update.
    @Entry var artifactReviewTakesKeys = true
    @Entry var artifactPresentationObscured = false
    /// The regular shell's sidebar is hidden: the address bar leads with its
    /// show control, so the page needs no strip above it for the floating one.
    @Entry var artifactsRevealSidebar: DuoSwitcherAction? = nil
}

struct ArtifactCoveringSheetPreferenceKey: PreferenceKey {
    static var defaultValue: Bool { false }

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// The store follows one visible tab. A disappearing or opacity-hidden
/// surface releases only its own claim, so it cannot clear another browser.
@MainActor
final class ArtifactVisibilitySession {
    private struct Claim {
        let tabID: String
        let priority: Int
    }

    @MainActor
    private final class Entry {
        weak var store: (any ArtifactsBrowserStore)?
        var claims: [UUID: Claim] = [:]
        var publishedID: String?

        init(store: any ArtifactsBrowserStore) { self.store = store }

        func publish(force: Bool) {
            let next = claims.sorted {
                $0.value.priority == $1.value.priority
                    ? $0.key.uuidString < $1.key.uuidString : $0.value.priority > $1.value.priority
            }.first?.value.tabID
            if next != publishedID || (force && next != nil) {
                publishedID = next
                store?.noteVisible(next)
            }
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]
    private let id = UUID()
    private var storeID: ObjectIdentifier?

    func update(_ tabID: String?, store: any ArtifactsBrowserStore, priority: Int = 0, force: Bool = false) {
        let key = ObjectIdentifier(store)
        if storeID != key { release() }
        guard let tabID else { release(); return }
        Self.entries = Self.entries.filter { $0.value.store != nil }
        let entry = Self.entries[key] ?? Entry(store: store)
        Self.entries[key] = entry
        storeID = key
        entry.claims[id] = Claim(tabID: tabID, priority: priority)
        entry.publish(force: force)
    }

    func release() {
        guard let key = storeID, let entry = Self.entries[key] else { storeID = nil; return }
        storeID = nil
        entry.claims[id] = nil
        entry.publish(force: false)
        if entry.claims.isEmpty { Self.entries[key] = nil }
    }
}

/// Only browser pages share this owner. Duo keeps its independent session,
/// since a web model can occupy only one mounted surface.
@MainActor @Observable
final class ArtifactBrowserReadingStore {
    private var pages: [String: ArtifactPageSession] = [:]
    // Per tab, survives section navigation but never reaches the saved browser state.
    private var commentModes: [String: Bool] = [:]
    func commentMode(_ id: String) -> Bool { commentModes[id] ?? false }
    func setCommentMode(_ id: String, _ value: Bool) { commentModes[id] = value }

    @ObservationIgnored private var places: [String: ArtifactReadingPlace] = [:]
    @ObservationIgnored private var retention = ArtifactReadingRetention()
    @ObservationIgnored private var pressure: NSObjectProtocol?

    init() {
        pressure = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseHidden() }
        }
    }

    deinit { if let pressure { NotificationCenter.default.removeObserver(pressure) } }

    @ObservationIgnored private weak var store: (any ArtifactsBrowserStore)?
    @ObservationIgnored private var shownID: String?
    private(set) var backgrounded = false

    func place(for id: String, target: ArtifactsTarget? = nil) -> ArtifactReadingPlace {
        if let place = places[id], place.target == target { return place }
        let place = ArtifactReadingPlace(target: target)
        places[id] = place
        return place
    }

    func place(for tab: ArtifactTab) -> ArtifactReadingPlace { place(for: tab.id, target: tab.target) }
    func page(for id: String) -> ArtifactPageSession? { pages[id] }

    private func release(_ id: String) {
        pages[id]?.evict()
        places[id]?.previewController = nil
    }

    func show(_ tab: ArtifactTab?, store: any ArtifactsBrowserStore, visible: Bool) {
        self.store = store
        shownID = visible ? tab?.id : nil
        let identity = ArtifactPageSession.pageIdentity(for: tab, store: store)
        let heavy: Bool
        if let tab, case let .document(url, title, _, _) = store.content(for: tab.id) {
            heavy = ArtifactDocumentView.usesQuickLook(localURL: url, title: title)
        } else { heavy = identity != nil }
        for id in retention.show(visible && heavy ? tab?.id : nil) { release(id) }
        for (id, page) in pages where id != shownID { page.session?.model.setSurfaceActive(false) }
        guard let tab, visible else { return }
        _ = place(for: tab)
        guard identity != nil else { return }
        let page = pages[tab.id] ?? ArtifactPageSession(keepsPlace: true)
        if pages[tab.id] == nil { pages[tab.id] = page }
        page.updatePageSession(for: tab, store: store)
        guard let model = page.session?.model else { return }
        model.onProcessTermination = { [weak self, weak model] in
            guard let self, let model, self.pages[tab.id]?.session?.model === model,
                  self.shownID != tab.id || self.backgrounded else { return false }
            self.release(tab.id)
            self.retention.remove(tab.id)
            return true
        }
        model.setApplicationBackgrounded(backgrounded)
        model.setSurfaceActive(true)
    }

    func hide() {
        shownID = nil
        retention.show(nil)
        for page in pages.values { page.session?.model.setSurfaceActive(false) }
    }

    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .background: setBackgrounded(true)
        case .active: setBackgrounded(false)
        case .inactive: break
        @unknown default: break
        }
    }

    func setBackgrounded(_ value: Bool) {
        guard backgrounded != value else { return }
        backgrounded = value
        for page in pages.values { page.session?.model.setApplicationBackgrounded(value) }
        if !value, let shownID, let store { show(store.tab(shownID), store: store, visible: true) }
    }

    func releaseHidden() {
        if backgrounded { retention.show(nil) }
        for id in retention.releaseHidden() { release(id) }
    }

    func reconcile(store: any ArtifactsBrowserStore) {
        let openIDs = Set(store.state.tabs.map(\.id))
        commentModes = commentModes.filter { openIDs.contains($0.key) }
        let tabs = Dictionary(uniqueKeysWithValues: store.state.tabs.map { ($0.id, $0) })
        for id in Array(places.keys) where id != "overview" {
            guard let tab = tabs[id] else { places[id] = nil; retention.remove(id); continue }
            if let target = places[id]?.target, target != tab.target {
                places[id] = nil
                // A same-origin page can survive the edit; keep its LRU admission.
                if pages[id]?.session == nil { retention.remove(id) }
            }
        }
        for id in Array(pages.keys) {
            guard let tab = tabs[id] else {
                pages.removeValue(forKey: id)?.end()
                retention.remove(id)
                continue
            }
            let page = pages[id]!
            switch store.content(for: id) {
            case .loading:
                // Losing a forward is a source boundary even if its new lease
                // happens to reuse the same loopback port.
                if page.session?.identity.isForwarded == true { release(id); retention.remove(id) }
            case .servedPage, .forwardedPage, .externalPage:
                if let old = page.session?.identity,
                   let next = ArtifactPageSession.pageIdentity(for: tab, store: store), old != next {
                    if old.handlerID == next.handlerID && old.proxyID == next.proxyID && old.isForwarded == next.isForwarded
                        && (tab.isExternal || ArtifactPageSession.sameOrigin(old.url, next.url)) {
                        page.updatePageSession(for: tab, store: store)
                    } else { release(id); retention.remove(id) }
                }
            default: release(id); retention.remove(id)
            }
        }
    }

}

@MainActor @Observable
final class ArtifactReadingPlace {
    let target: ArtifactsTarget?
    init(target: ArtifactsTarget? = nil) { self.target = target }
    @ObservationIgnored var offset = CGPoint.zero
    // Quick Look's remote view exposes no scroll position. Its controller keeps
    // the place until four distinct other heavy tabs are shown or hidden memory
    // pressure releases it; an evicted document reopens at its start.
    var previewController: UIViewController?
}

extension EnvironmentValues {
    @Entry var artifactReadingPlace: ArtifactReadingPlace? = nil
    @Entry var artifactHeavySurfaceMounted = true
    @Entry var artifactBrowserBackgrounded = false
}

/// Applied only after a document's content exists, before its first layout.
private struct ArtifactReadingScroll: ViewModifier {
    let place: ArtifactReadingPlace?
    @State private var position = ScrollPosition()
    @State private var restoring = true

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGPoint.self) { geometry in
                CGPoint(x: geometry.contentOffset.x + geometry.contentInsets.leading,
                        y: geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, offset in
                if restoring {
                    if let place, abs(offset.y - place.offset.y) < 1 { restoring = false }
                } else { place?.offset = offset }
            }
            .task {
                if let place { position.scrollTo(point: place.offset) }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { restoring = false }
            }
    }
}

extension View {
    func artifactReadingScroll(_ place: ArtifactReadingPlace?) -> some View {
        modifier(ArtifactReadingScrollIfPresent(place: place))
    }
}

private struct ArtifactReadingScrollIfPresent: ViewModifier {
    let place: ArtifactReadingPlace?
    @ViewBuilder func body(content: Content) -> some View {
        if let place { content.modifier(ArtifactReadingScroll(place: place)) }
        else { content }
    }
}
