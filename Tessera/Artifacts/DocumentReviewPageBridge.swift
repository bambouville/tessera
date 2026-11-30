import Foundation
import Network
import TesseraArtifactsCore
import UIKit
import WebKit

@MainActor
final class DocumentReviewPageBridge: NSObject, UIGestureRecognizerDelegate {
    static let world = WKContentWorld.world(name: "tessera-document-review-v1")
    weak var view: WKWebView?
    weak var model: DocumentReviewModel?
    private let origin: URL
    private var sourceProvider: ((URL) -> Data?)?
    private var oversizedProvider: ((URL) -> Bool)?
    private var navigation = UUID()
    private var tokens: DesignTokens?
    func setAppearance(_ tokens: DesignTokens) {
        guard self.tokens != tokens else { return }
        self.tokens = tokens
        update()
    }
    private var installed = false
    private var loading = false
    private var ready = false
    private var captureID: UUID?
    private var retryAfterSend = false
    private var capturePending = true
    private var active = true
    private var overlay: UIView?
    private var offsetObservation: NSKeyValueObservation?
    private var tap: UITapGestureRecognizer?
    private var pins: [UIButton] = []
    private var pinRender = UUID()
    // WebKit settles a page's scale after load (viewport meta) and on pinch without a public
    // callback; markers are laid out in points from CSS pixels, so re-lay them once it settles.
    private var geometryObservations: [NSKeyValueObservation] = []
    private var pinScale: CGFloat = 0
    private var pinViewport = CGSize.zero
    private var pinContentSize = CGSize.zero
    private var zoomRefresh = 0
    private var pendingZoomScale: CGFloat?
    private var read: Task<Void, Never>?
    private var composerGeometry: Task<Void, Never>?
    private var exactSource: (address: URL, bytes: Data, navigation: UUID)?
    /// A served page over the review source limit renders without review.
    private var oversizedSource: (address: URL, navigation: UUID)?
    func receivedSource(address: URL, bytes: Data) {
        guard ArtifactWebNavigationPolicy.containsInOrigin(address, initialURL: origin) else { return }
        guard bytes.count <= DocumentReviewLimits.sourceBytes else { oversizedSource = (address, navigation); return }
        exactSource = (address, bytes, navigation)
    }
    init(view: WKWebView, model: DocumentReviewModel, origin: URL, sourceProvider: ((URL) -> Data?)? = nil, oversizedProvider: ((URL) -> Bool)? = nil) {
        self.view = view; self.model = model; self.origin = origin; self.sourceProvider = sourceProvider; self.oversizedProvider = oversizedProvider
        super.init()
        let shield = DocumentReviewMarkShield(frame: CGRect(origin: view.scrollView.contentOffset, size: view.bounds.size))
        shield.backgroundColor = .clear; shield.isHidden = true
        shield.onEscape = { [weak model] in if model?.composer == nil { model?.marking = false } }
        // A native sibling above WKContentView intercepts touch before any
        // page handler. UIScrollView remains its ancestor, preserving scrolling.
        view.scrollView.addSubview(shield); overlay = shield
        let tap = UITapGestureRecognizer(target: self, action: #selector(mark(_:)))
        tap.delegate = self; tap.cancelsTouchesInView = true; shield.addGestureRecognizer(tap); self.tap = tap
        shield.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
        offsetObservation = view.scrollView.observe(\.contentOffset, options: [.new]) { [weak self, weak view] _, _ in
            MainActor.assumeIsolated { if let self, let view { self.overlay?.frame = CGRect(origin: view.scrollView.contentOffset, size: view.bounds.size); self.zoomMayHaveChanged() } }
        }
        if let view = view as? ArtifactPageWebView { view.reviewComment = { [weak self] in self?.comment() } }
        geometryObservations = [
            view.scrollView.observe(\.zoomScale, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.zoomMayHaveChanged() } },
            view.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.zoomMayHaveChanged() } },
            view.observe(\.bounds, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.zoomMayHaveChanged() } },
        ]
        model.updatePage = { [weak self] in self?.update() }
        model.scrollToAnchor = { [weak self] anchor in
            guard let self else { return }
            self.call("tesseraDocumentReview.scroll(locator,position)", arguments: ["locator": anchor.document?.element?.locator as Any? ?? NSNull(), "position": anchor.document?.position ?? 0])
        }
        update()
    }
    /// Esc disarms the viewfinder (H-09). A bare key needs a UIKit first
    /// responder, and tapping the SwiftUI viewfinder button leaves none, so
    /// the shield holds the keyboard while armed. Disarmed, it gives the
    /// keyboard back to the page if the page had it.
    private var armedKeyboard = false
    private var pageHadKeyboard = false
    private func armKeyboard(_ armed: Bool) {
        guard armed != armedKeyboard, let shield = overlay as? DocumentReviewMarkShield, let view else { return }
        armedKeyboard = armed
        shield.acceptsKeyboard = armed
        if armed {
            pageHadKeyboard = ArtifactWebSurfaceContainer.holdsFirstResponder(view)
            // Text the person is typing outside the page keeps its keyboard.
            if !pageHadKeyboard, let window = shield.window,
               DocumentReviewMarkShield.firstResponder(in: window) is UITextInput { return }
            shield.becomeFirstResponder()
        } else if shield.isFirstResponder {
            _ = shield.resignFirstResponder()
            if pageHadKeyboard { _ = view.becomeFirstResponder() }
        }
    }
    func disconnect() {
        geometryObservations = []; zoomRefresh += 1; pendingZoomScale = nil
        read?.cancel(); composerGeometry?.cancel(); model?.pageGate.invalidate()
        call("tesseraDocumentReview.disable()", requireAllowed: false)
        navigation = UUID(); captureID = nil; active = false; installed = false; ready = false
        (view as? ArtifactPageWebView)?.reviewCommentEnabled = false
        overlay?.removeFromSuperview(); overlay = nil; offsetObservation = nil
        pins.forEach { $0.removeFromSuperview() }; pins = []

        (view as? ArtifactPageWebView)?.reviewComment = nil
        model?.updatePage = nil; model?.scrollToAnchor = nil
    }
    func started() {
        model?.rendererCurrent = false; model?.rendererReading = true
        // A hint about the last page's selection doesn't carry to the next.
        if model?.selectionHint != nil { model?.hintSelection(nil) }
        // An element request belongs to the page it was armed on; a reload or
        // navigation returns HTML to text selection.
        if model?.marksOnRequest == true { model?.marking = false }
        navigation = UUID(); captureID = nil; pinRender = UUID(); pinScale = 0; pendingZoomScale = nil; exactSource = nil; oversizedSource = nil; loading = true; installed = false; ready = false; capturePending = true; read?.cancel(); model?.pageGate.invalidate()
        pins.forEach { $0.removeFromSuperview() }; pins = []
        overlay?.isHidden = true
    }
    func setActive(_ active: Bool) {
        self.active = active
        if !active { model?.pageGate.invalidate() }
        update()
    }
    private var allowed: Bool { authorized && ready }
    private var authorized: Bool {
        guard let view, let url = view.url, let model else { return false }
        return active && model.enabled && !loading && !view.isLoading && view.window != nil && UIApplication.shared.applicationState == .active
            && ArtifactWebNavigationPolicy.containsInOrigin(url, initialURL: origin)
    }
    /// A load failed or stopped: nothing more is coming to read, unless a
    /// newer load replaced it.
    func failed() { if view?.isLoading != true { model?.rendererReading = false } }
    func loaded() {
        loading = false; capturePending = true; model?.rendererCurrent = false
        guard authorized else { return }
        guard let view, let url = view.url, ArtifactWebNavigationPolicy.containsInOrigin(url, initialURL: origin), let model, model.enabled else { return }
        let token = navigation, capture = UUID()
        read?.cancel(); captureID = capture
        retryAfterSend = false
        read = Task { [weak self, weak view] in
            guard let self else { return }
            defer { if captureID == capture { captureID = nil } }
            guard let view else { return }
            do {
                _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source, in: nil, contentWorld: Self.world)
                guard captureID == capture, token == navigation, authorized else { return }; installed = true
                let resource = model.resource
                var original = sourceProvider?(url) ?? exactSource.flatMap { $0.navigation == token && $0.address == url ? $0.bytes : nil }
                let oversized = (oversizedSource.map { $0.navigation == token && $0.address == url } ?? false) || (oversizedProvider?(url) ?? false)
                // Size first: on a large page the script's own block limit
                // fails the snapshot, which would read as "too long" rather
                // than the file's size.
                if oversized || (original?.count ?? 0) > DocumentReviewLimits.sourceBytes { throw DocumentReviewUnavailable.fileTooLarge }
                if resource.path == nil, original == nil {
                    // No scheme bytes: a forwarded page (local listener or host
                    // proxy). WebKit's archive is a re-serialized DOM, another
                    // revision than Android and the agent read, so fetch the main
                    // resource again first, as Android does.
                    let probe = try? await view.callAsyncJavaScript(DocumentReviewPageRefetch.probe, arguments: [:], in: nil, contentWorld: Self.world) as? [Any]
                    let displayed = (probe?.first as? NSNumber)?.intValue ?? 0
                    if displayed > DocumentReviewLimits.sourceBytes { throw DocumentReviewUnavailable.fileTooLarge }
                    let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                    // Hidden or replaced while the jar was read: send nothing.
                    guard captureID == capture, token == navigation, authorized else { return }
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.proxyConfigurations = view.configuration.websiteDataStore.proxyConfigurations
                    let fetched = await DocumentReviewPageRefetch.fetch(url, origin: origin, displayedSize: displayed,
                                                                        configuration: configuration, cookies: cookies, userAgent: probe?.last as? String)
                    guard captureID == capture, token == navigation, authorized else { return }
                    if let fetched { original = fetched; exactSource = (url, fetched, token) }
                }
                // After the source, as on Android: a page that filled in during the
                // fetch projects what it shows now.
                let value = try await view.callAsyncJavaScript("return tesseraDocumentReview.snapshot();", arguments: [:], in: nil, contentWorld: Self.world)
                let archive: Data?
                if resource.path == nil, original == nil {
                    archive = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                        view.createWebArchiveData { continuation.resume(with: $0) }
                    }
                } else { archive = nil }
                guard captureID == capture, token == navigation, authorized else { return }
                let parsed = try await Task.detached(priority: .userInitiated) { [original] () -> DocumentReviewSnapshot in
                    let bytes: Data
                    if resource.path != nil {
                        // File source lines require exact bytes delivered by the
                        // scheme reader; a serialized DOM never stands in for it.
                        guard let original else { throw oversized ? DocumentReviewUnavailable.fileTooLarge : DocumentReviewError.unavailable }; bytes = original
                    } else if let original {
                        bytes = original
                    } else {
                        // Last resort, when the refetch failed or differed from the
                        // displayed body (a page that changes per request): the
                        // serialized DOM of what the user sees.
                        guard let archive, let plist = try PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
                              let main = plist["WebMainResource"] as? [String: Any], let archivedBytes = main["WebResourceData"] as? Data,
                              let address = main["WebResourceURL"] as? String, let source = URL(string: address),
                              ArtifactWebNavigationPolicy.containsInOrigin(source, initialURL: url) else { throw DocumentReviewError.unavailable }
                        bytes = archivedBytes
                    }
                    guard bytes.count <= DocumentReviewLimits.sourceBytes else { throw DocumentReviewUnavailable.fileTooLarge }
                    guard let object = value as? [String: Any], Set(object.keys) == ["blocks", "elements"] else { throw DocumentReviewError.unavailable }
                    let data = try JSONSerialization.data(withJSONObject: object)
                    struct Projection: Decodable { var blocks: [ReviewRenderedBlock]; var elements: [ReviewMarkedElement] }
                    let projection = try JSONDecoder().decode(Projection.self, from: DocumentReviewCodec.canonical(data, maximum: 393_216))
                    guard projection.blocks.count <= 1024, projection.elements.count <= 1024,
                          projection.blocks.allSatisfy({ $0.source == nil && $0.headingPath.isEmpty }) else { throw DocumentReviewError.limit }
                    let identity = try DocumentReviewCodec.identity(path: resource.path, address: resource.address, kind: .html, contents: bytes)
                    let elements = Self.snapshotElements(projection.elements)
                    // Only contract-valid elements may reach the core's reanchoring path.
                    _ = try DocumentReviewAnchoring.reanchorComments([], document: identity, contents: bytes, blocks: projection.blocks, elements: elements)
                    return .init(identity: identity, contents: bytes, blocks: projection.blocks, elements: elements)
                }.value
                guard captureID == capture, token == navigation, authorized else { return }
                try await model.reload(parsed, current: { captureID == capture && token == navigation && authorized })
                guard captureID == capture, token == navigation, authorized else { return }; ready = true; model.rendererCurrent = true; model.rendererReading = false
                #if DEBUG
                // The "mark" scene shows the viewfinder armed. Arming before the load
                // doesn't last: a page starts in text selection (started()). So it arms
                // here, once the page is ready and before its pins appear. The real-key
                // Esc lane needs it armed, and AXe can't tap on a rotated simulator.
                if model.harnessScene == "mark", model.marksOnRequest { model.marking = true }
                #endif
                capturePending = false; update()
                #if DEBUG
                if model.harnessScene == "mark" { call("tesseraDocumentReview.preview(100,180)") }
                #endif
            } catch is CancellationError { } catch {
                #if DEBUG
                NSLog("DocumentReviewPage capture failed: %@", String(describing: error))
                #endif
                guard captureID == capture, token == navigation, !Task.isCancelled else { return }
                model.rendererReading = false
                retryAfterSend = model.sending; capturePending = model.sending
                // Over a size limit the page still renders; only review stays off.
                if let reason = DocumentReviewUnavailable.reason(for: error) { model.unavailable = reason; update(); return }
                model.failure = DocumentReviewError.loadMessage(for: error)
            }
        }
    }
    nonisolated static func snapshotElements(_ elements: [ReviewMarkedElement]) -> [ReviewMarkedElement] {
        let valid = elements.compactMap { try? DocumentReviewPageContract.element($0) }
        #if DEBUG
        let dropped = elements.count - valid.count
        if dropped > 0 { NSLog("DocumentReviewPage snapshot dropped %d invalid elements", dropped) }
        #endif
        return valid
    }
    func update() { update(allowReorder: true) }
    private func update(allowReorder: Bool) {
        if (capturePending || retryAfterSend), model?.sending == false, captureID == nil, authorized { loaded(); return }
        tap?.isEnabled = allowed && model?.marking == true
        overlay?.isHidden = !allowed || model?.marking != true
        armKeyboard(allowed && model?.marking == true && model?.composer == nil)
        if let view, let overlay {
            overlay.frame = CGRect(origin: view.scrollView.contentOffset, size: view.bounds.size)
            view.scrollView.bringSubviewToFront(overlay)
        }
        (view as? ArtifactPageWebView)?.reviewCommentEnabled = model?.enabled == true && model?.unavailable == nil && installed && !loading
        guard installed else { return }
        if let tokens, let view {
            // Palette updates only our overlays. The browser owns the page canvas
            // and author CSS, including prefers-color-scheme; never reload it.
            call("tesseraDocumentReview.setTheme(theme)", arguments: ["theme": [
                "highlight": DocumentReviewPagePalette.css(UIColor(tokens.accent), traits: view.traitCollection, alpha: 0.16), "border": DocumentReviewPagePalette.css(UIColor(tokens.accent), traits: view.traitCollection, alpha: 0.6),
                "outline": DocumentReviewPagePalette.css(UIColor(tokens.fgDim), traits: view.traitCollection)
            ]], requireAllowed: false)
        }
        if !allowed { call("tesseraDocumentReview.disable()", requireAllowed: false); pins.forEach { $0.removeFromSuperview() }; pins = []; return }
        call("tesseraDocumentReview.setMark(on)", arguments: ["on": model?.marking == true])
        guard let model, let projection = try? DocumentReviewPageContract.pins(model.orderedComments),
              let bytes = try? JSONEncoder().encode(projection), let json = String(data: bytes, encoding: .utf8), let view else { return }
        let token = navigation, render = UUID(), comments = model.orderedComments
        pinRender = render
        let scale = view.scrollView.zoomScale
        pinScale = scale
        pinViewport = view.bounds.size
        pinContentSize = view.scrollView.contentSize
        let font = UIFont.systemFont(ofSize: 17)
        // Reserve the widest possible capsule before measuring page geometry.
        let numbers = Array((1...max(1, comments.count)).reversed())
        let gutter = DocumentReviewMarkers.width(numbers, font: font) + 4
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await view.callAsyncJavaScript("const pins=JSON.parse(input); pins.gutterPoints=gutter; pins.zoomScale=scale; return tesseraDocumentReview.pins(pins);", arguments: ["input": json, "gutter": gutter, "scale": scale], in: nil, contentWorld: Self.world)
                guard token == navigation, render == pinRender, allowed, comments.map(\.id) == model.orderedComments.map(\.id) else { return }
                pins.forEach { $0.removeFromSuperview() }; pins = []
                guard let points = result as? [[String: Any]], points.count <= 128 else { return }
                let order = Self.pageOrder(points, commentIDs: comments.map(\.id))
                for point in points {
                    guard let number = point["token"] as? Int, number > 0, number <= comments.count,
                          let x = point["x"] as? Double, let y = point["y"] as? Double, x.isFinite, y.isFinite else { continue }
                    let comment = comments[number - 1]
                    let numbers = (point["tokens"] as? [Int] ?? [number]).filter { $0 > 0 && $0 <= comments.count }
                    guard let ys = point["ys"] as? [Double], ys.count == numbers.count, ys.allSatisfy(\.isFinite) else { continue }
                    let button = UIButton(type: .system); button.setTitle(String(number), for: .normal)
                    DocumentReviewMarkers.configure(button, numbers: numbers, color: button.tintColor, font: font)
                    button.frame = CGRect(x: 0, y: y * scale - 12, width: DocumentReviewMarkers.width(numbers, font: font), height: 44)
                    button.accessibilityIdentifier = "document-review-pin-\(number)"
                    button.addAction(UIAction { [weak model] _ in model?.focus(comment, compact: UIDevice.current.userInterfaceIdiom == .phone || view.bounds.width < 500) }, for: .touchUpInside)
                    view.scrollView.addSubview(button); pins.append(button)
                }
                if model.pageOrder != order { model.pageOrder = order }
                // One immediate correction per external render generation bounds even
                // hostile/dynamic page layouts that keep changing their geometry.
                if allowReorder, comments.map(\.id) != model.orderedComments.map(\.id) { update(allowReorder: false) }
                else { zoomMayHaveChanged() }
            } catch {
                #if DEBUG
                NSLog("DocumentReviewPage pins failed: %@", String(describing: error))
                #endif
                // The page cleared its highlights; markers from the previous
                // list would still open its comments.
                if token == navigation, render == pinRender { pins.forEach { $0.removeFromSuperview() }; pins = [] }
                // A page that grew past the script's limits reads without review.
                if let reason = DocumentReviewUnavailable.reason(for: error) { model.unavailable = reason }
                else { model.failure = DocumentReviewError.display(error) }
            }
        }
    }
    /// The page redraws its highlights on reflow; native gutter buttons must
    /// remeasure too, even when folding the rail leaves the zoom scale unchanged.
    /// Debounce WebKit's intermediate viewport/content sizes during that layout.
    private func zoomMayHaveChanged() {
        refreshComposerRect()
        guard let view, !pins.isEmpty || pinScale != 0 else { return }
        let scale = view.scrollView.zoomScale
        guard abs(scale - pinScale) > 0.001 || view.bounds.size != pinViewport || view.scrollView.contentSize != pinContentSize else { pendingZoomScale = nil; return }
        // Scrolling after a pinch reports the same scale every frame; keep that refresh's deadline.
        if let pending = pendingZoomScale, abs(pending - scale) <= 0.001 { return }
        pendingZoomScale = scale
        zoomRefresh += 1
        let refresh = zoomRefresh
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, refresh == self.zoomRefresh else { return }
                self.pendingZoomScale = nil
                guard let view = self.view,
                      abs(view.scrollView.zoomScale - self.pinScale) > 0.001 || view.bounds.size != self.pinViewport || view.scrollView.contentSize != self.pinContentSize else { return }
                self.update()
            }
        }
    }
    static func pageOrder(_ points: [[String: Any]], commentIDs: [String]) -> [String: Double] {
        var order: [String: Double] = [:]
        for point in points {
            guard let tokens = point["tokens"] as? [Int], let ys = point["ys"] as? [Double], tokens.count == ys.count else { continue }
            for (token, y) in zip(tokens, ys) where token > 0 && token <= commentIDs.count && y.isFinite {
                order[commentIDs[token - 1]] = y
            }
        }
        return order
    }
    private func call(_ body: String, arguments: [String: Any] = [:], requireAllowed: Bool = true) {
        guard let view, installed, !requireAllowed || allowed else { return }
        view.callAsyncJavaScript(body + ";", arguments: arguments, in: nil, in: Self.world) { _ in }
    }
    func menuPresence(_ present: Bool) { model?.menuPresence(present) }
    func comment() { request(.selection, point: nil) }
    @objc private func mark(_ tap: UITapGestureRecognizer) {
        guard let view, tap.state == .ended else { return }
        request(.element, point: tap.location(in: overlay))
    }
    @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
        guard allowed, model?.marking == true else { return }
        guard let view else { return }
        let point = gesture.location(in: view.scrollView)
        let scale = max(0.001, view.scrollView.zoomScale * view.pageZoom)
        call("tesseraDocumentReview.preview(x-scrollX,y-scrollY)", arguments: ["x": point.x / scale, "y": point.y / scale])
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !(touch.view is UIButton) }
    private func request(_ action: DocumentReviewPageGate.Action, point: CGPoint?) {
        guard allowed, installed, let model, let view,
              let request = model.pageGate.begin(action, enabled: model.enabled, marking: model.marking, gesture: true) else { return }
        var arguments: [String: Any] = ["requestID": request.id]
        let script: String
        if let point {
            let contentPoint = overlay?.convert(point, to: view.scrollView) ?? view.convert(point, to: view.scrollView)
            let scale = max(0.001, view.scrollView.zoomScale * view.pageZoom)
            arguments["x"] = contentPoint.x / scale; arguments["y"] = contentPoint.y / scale
            script = "const px=x-scrollX,py=y-scrollY; return {observation:tesseraDocumentReview.element(requestID,px,py),rect:tesseraDocumentReview.selectionBounds(px,py)};"
        } else { script = "return {observation:tesseraDocumentReview.selection(requestID),rect:tesseraDocumentReview.selectionBounds()};" }
        let token = navigation
        // Bind the response to the request that actually triggered the main-frame
        // evaluation. An older reply must never consume a newer tap's pending gate.
        Task { [weak self] in
            guard let self else { return }
            do {
                let body = try await view.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: Self.world)
                let response = body as? [String: Any]
                let rect = selectionRect(response?["rect"], in: view)
                await model.receivePageObservation(response?["observation"], selectionRect: rect, request: request, mainFrame: true,
                    ownOrigin: view.url.map { ArtifactWebNavigationPolicy.containsInOrigin($0, initialURL: origin) } == true,
                    current: { token == self.navigation && self.allowed })
            } catch {
                guard token == navigation, model.pageGate.isCurrent(request) else { return }
                if let refusal = DocumentReviewSelectionRefusal(error) { model.hintSelection(refusal.hint); return }
                if let reason = DocumentReviewUnavailable.reason(for: error) { model.unavailable = reason }
                else { model.failure = DocumentReviewError.display(error) }
            }
        }
    }
    private func refreshComposerRect() {
        guard allowed, installed, let view, let model, let composer = model.composer,
              let anchor = composer.anchor.document else { return }
        composerGeometry?.cancel()
        let token = navigation, generation = model.generation, id = composer.id
        let arguments: [String: Any] = ["anchor": ["locator": anchor.element?.locator as Any? ?? NSNull(),
            "quote": anchor.quote.bytes.base64EncodedString(), "position": anchor.position]]
        composerGeometry = Task { [weak self, weak view] in
            guard let self, let view else { return }
            do {
                try await Task.sleep(for: .milliseconds(40))
                try Task.checkCancellation()
                let value = try await view.callAsyncJavaScript("return tesseraDocumentReview.selectionBounds(null,null,anchor);",
                    arguments: arguments, in: nil, contentWorld: Self.world)
                guard !Task.isCancelled, self.navigation == token, self.allowed, model.generation == generation,
                      model.composer?.id == id, let rect = selectionRect(value, in: view) else { return }
                if model.composerSelectionRect != rect { model.composerSelectionRect = rect }
            } catch { /* Geometry is presentation-only; the validated anchor remains authoritative. */ }
        }
    }
    private func selectionRect(_ value: Any?, in view: WKWebView) -> CGRect? {
        guard let rect = value as? [String: Double],
              let x = rect["x"], let y = rect["y"], let width = rect["width"], let height = rect["height"],
              [x, y, width, height].allSatisfy({ $0.isFinite }), width >= 0, height >= 0 else { return nil }
        let scale = view.scrollView.zoomScale * view.pageZoom
        let local = CGRect(x: CGFloat(x) * scale, y: CGFloat(y) * scale,
                           width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        return view.scrollView.convert(local, to: view.window)
    }

}

/// Resolve dynamic UIKit colours for CSS in the mounted page's traits.
enum DocumentReviewPagePalette {
    static func css(_ color: UIColor, traits: UITraitCollection, alpha: CGFloat = 1) -> String {
        let resolved = color.resolvedColor(with: traits)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        return "rgba(\(Int(r * 255)),\(Int(g * 255)),\(Int(b * 255)),\(a * alpha))"
    }
}

/// The viewfinder's touch shield, which also holds the keyboard while armed.
final class DocumentReviewMarkShield: UIView {
    var onEscape: (() -> Void)?
    var acceptsKeyboard = false
    override var canBecomeFirstResponder: Bool { acceptsKeyboard && window != nil }
    override var keyCommands: [UIKeyCommand]? {
        guard acceptsKeyboard else { return super.keyCommands }
        return [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape(_:)))] + (super.keyCommands ?? [])
    }
    @objc private func escape(_ sender: Any?) { onEscape?() }
    static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews { if let found = firstResponder(in: subview) { return found } }
        return nil
    }
}

/// The exact main resource of a forwarded page: WebKit loads it from a local listener
/// or through the host proxy, and neither hands Tessera the body. Mirrors Android's
/// DocumentReviewForwardedFetcher: same origin only, at most five redirects, no
/// cookie writes, and kept only when its size matches the body the displayed
/// navigation decoded.
enum DocumentReviewPageRefetch {
    /// The displayed navigation's decoded body size and the user agent that fetched it.
    static let probe = "const n = performance.getEntriesByType('navigation')[0]; return [n ? n.decodedBodySize : 0, navigator.userAgent];"
    static let accept = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8"

    static func fetch(_ address: URL, origin: URL, displayedSize: Int, configuration: URLSessionConfiguration,
                      cookies: [HTTPCookie], userAgent: String?) async -> Data? {
        guard displayedSize > 0, displayedSize <= DocumentReviewLimits.sourceBytes,
              var components = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = nil
        guard let url = components.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              ArtifactWebNavigationPolicy.containsInOrigin(url, initialURL: origin) else { return nil }
        configuration.timeoutIntervalForResource = 10
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        // The ephemeral session's own in-memory jar: the page's cookies go out, nothing comes back.
        if let jar = configuration.httpCookieStorage, jar !== HTTPCookieStorage.shared {
            jar.cookieAcceptPolicy = .always
            cookies.forEach(jar.setCookie)
        } else { configuration.httpShouldSetCookies = false }
        let session = URLSession(configuration: configuration, delegate: SameOriginRedirects(origin: origin), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  ["text/html", "application/xhtml+xml"].contains(http.mimeType?.lowercased() ?? ""),
                  http.expectedContentLength <= Int64(displayedSize) else { return nil }
            var data = Data(capacity: displayedSize)
            for try await byte in bytes {
                data.append(byte)
                if data.count > displayedSize { return nil }
            }
            return data.count == displayedSize ? data : nil
        } catch { return nil }
    }

    private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let origin: URL
        private var redirects = 0
        init(origin: URL) { self.origin = origin }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            redirects += 1
            // Never another origin, even one that would redirect back.
            guard redirects <= 5, let url = request.url, ArtifactWebNavigationPolicy.containsInOrigin(url, initialURL: origin) else { return nil }
            return request
        }
    }
}
