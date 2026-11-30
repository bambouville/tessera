import Foundation
import Darwin
import XCTest
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import Network
import Testing
import WebKit
import TesseraArtifactsCore
@testable import Tessera

struct ArtifactWebPolicyTests {
    private let served = URL(string: "tessera-artifact://tab/index.html")!
    private let forwarded = URL(string: "http://127.0.0.1:5173/")!

    @Test func mainFrameAnchorsUseTheLiveDocumentForEveryContentKind() throws {
        for (initial, current, external) in [
            (served, "tessera-artifact://tab/next.html?q=%2F#old", false),
            (forwarded, "http://127.0.0.1:5173/next?q=%2F#old", false),
            (URL(string: "https://example.org/start")!, "https://redirected.org/next?q=%2F#old", true),
        ] {
            let live = try #require(URL(string: current))
            for fragment in ["installation", "", "old"] {
                let destination = try #require(URL(string: current.components(separatedBy: "#")[0] + "#" + fragment))
                #expect(ArtifactWebNavigationPolicy.isSameDocument(destination, currentURL: live))
                #expect(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: destination,
                    trigger: .linkActivated, targetsMainFrame: true, isExternal: external, currentURL: live) == .allow)
            }
            // A link back to the original path still belongs to this tab and its history.
            #expect(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: initial,
                trigger: .linkActivated, targetsMainFrame: true, isExternal: external, currentURL: live) == .allow)
        }
    }

    @Test func sameDocumentComparisonCanonicalizesOnlyOriginAndEmptyRootPath() throws {
        let current = try #require(URL(string: "https://example.org?q=%2F#old"))
        #expect(ArtifactWebNavigationPolicy.isSameDocument(URL(string: "HTTPS://EXAMPLE.ORG:443/?q=%2F#new")!, currentURL: current))
        #expect(decision(current, URL(string: "https://example.org/?q=%2F#new")!, .linkActivated) == .allow)
        for raw in ["https://example.org/?q=/#new", "https://example.org/?q=other#new", "https://example.org/other?q=%2F#new",
                    "https://example.org:8443/?q=%2F#new", "http://example.org/?q=%2F#new", "https://user@example.org/?q=%2F#new",
                    "https://other.org/?q=%2F#new", "file:///secret#new", "javascript:alert(1)#new"] {
            #expect(!ArtifactWebNavigationPolicy.isSameDocument(try #require(URL(string: raw)), currentURL: current))
        }
        #expect(!ArtifactWebNavigationPolicy.isSameDocument(URL(string: "https://example.org/docs/#new")!,
            currentURL: URL(string: "https://example.org/docs#old")!))
    }

    @Test func scriptsRouteWebDestinationsToTabsButCannotLaunchExternalApps() throws {
        for initial in [served, forwarded] {
            for raw in ["tel:+15555550100", "mailto:person@example.com", "https://example.com/", "http://example.com/"] {
                let destination = try #require(URL(string: raw))
                let web = ["http", "https"].contains(destination.scheme ?? "")
                #expect(decision(initial, destination, .other) == (web ? .openExternal : .cancel))
                #expect(decision(initial, destination, .linkActivated) == .openExternal)
                #expect(decision(initial, destination, .formSubmitted) == (web ? .openExternal : .cancel))
                #expect(decision(initial, destination, .formSubmitted, userInitiatedForm: true) == (web ? .openExternal : .cancel))
            }
        }
    }

    @Test func subframesMayHoldTheirInlineOrBlankDocumentButTheMainFrameMayNot() throws {
        for initial in [served, forwarded] {
            for raw in ["about:srcdoc", "about:blank"] {
                let destination = try #require(URL(string: raw))
                #expect(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: destination,
                                                            trigger: .other, targetsMainFrame: false) == .allow)
                #expect(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: destination,
                                                            trigger: .other, targetsMainFrame: true) == .cancel)
            }
            for raw in ["about:config", "about:srcdoc?x", "about:blank#x"] {
                #expect(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: try #require(URL(string: raw)),
                                                            trigger: .other, targetsMainFrame: false) == .cancel)
            }
        }
    }

    @Test func subframesAndUnsupportedSchemesCannotLaunchExternalHandlers() throws {
        for raw in ["https://example.com/", "tel:+15555550100", "mailto:person@example.com"] {
            let destination = try #require(URL(string: raw))
            #expect(ArtifactWebNavigationPolicy.decision(initialURL: served, destination: destination,
                                                        trigger: .linkActivated, targetsMainFrame: false) == .cancel)
        }
        for raw in ["file:///private/data", "javascript:alert(1)", "custom-app://open", "https://user:password@example.com/"] {
            #expect(decision(served, try #require(URL(string: raw)), .linkActivated) == .cancel)
        }
    }

    @Test func scriptsAndHistoryCanStillNavigateInsideTheTabsOrigin() throws {
        for trigger in [ArtifactWebNavigationPolicy.Trigger.linkActivated, .formSubmitted, .other] {
            #expect(decision(served, try #require(URL(string: "tessera-artifact://tab/next.html?q=1#part")), trigger) == .allow)
            #expect(decision(forwarded, try #require(URL(string: "http://127.0.0.1:5173/next")), trigger) == .allow)
            for host in ["localhost", "[::1]", "[::ffff:7f00:1]", "[::7f00:1]", "[::ffff:0:0]"] {
                let initial = try #require(URL(string: "http://\(host):5173/"))
                #expect(decision(initial, try #require(URL(string: "http://\(host):5173/next")), trigger) == .allow)
            }
        }
        let initial = try #require(URL(string: "https://example.com/"))
        #expect(decision(initial, try #require(URL(string: "https://example.com:443/next")), .other) == .allow)
        #expect(decision(initial, try #require(URL(string: "https://example.com:8443/next")), .other) == .openExternal)
        #expect(decision(initial, try #require(URL(string: "http://example.com/next")), .other) == .openExternal)
    }

    @Test func noPageCanHandDeviceLocalURLsToExternalHandlersEvenOnATap() throws {
        for raw in ["http://127.0.0.1:3000/", "https://127.42.0.8/", "http://localhost:80/", "http://LOCALHOST.:8080/",
                    "http://app.localhost:3000/", "http://A.B.LOCALHOST./", "http://[::1]:3000/", "http://0.0.0.0:8000/", "http://[::]:9000/",
                    "http://[::ffff:7f00:1]:8080/", "https://[::ffff:7fff:ffff]/", "http://[::7f00:1]:3000/",
                    "http://[::7fff:ffff]/", "http://[::ffff:0:0]:9000/", "http://[::FFFF:7F00:1]/",
                    "http://[::ffff:127.0.0.1]:8080/", "http://[::127.0.0.1]/", "http://[::ffff:0.0.0.0]/"] {
            let destination = try #require(URL(string: raw))
            #expect(ArtifactServedPageRules.blocks(destination))
            for initial in [served, forwarded] {
                #expect(decision(initial, destination, .linkActivated) == .cancel)
                #expect(decision(initial, destination, .formSubmitted, userInitiatedForm: true) == .cancel)
                #expect(decision(initial, destination, .other) == .cancel)
            }
        }
    }

    @Test func rulesApplyOnlyToServedPages() {
        #expect(ArtifactServedPageRules.applies(to: served))
        #expect(!ArtifactServedPageRules.applies(to: forwarded))
        #expect(!ArtifactServedPageRules.applies(to: URL(string: "https://example.com/")!))
    }

    @Test func ruleJSONHasOneUnrestrictedBlockRulePerHostPatternWithoutAlternation() throws {
        let rules = try rules()
        #expect(rules.count == 8)
        var filters: Set<String> = []
        for rule in rules {
            #expect(Set(rule.keys) == ["trigger", "action"])
            let action = try #require(rule["action"] as? [String: String])
            #expect(action == ["type": "block"])
            let trigger = try #require(rule["trigger"] as? [String: String])
            #expect(Set(trigger.keys) == ["url-filter"])
            let filter = try #require(trigger["url-filter"])
            #expect(!filter.contains("|"))
            #expect(!filter.contains("{") && !filter.contains("}"))
            #expect(filters.insert(filter).inserted)
            _ = try NSRegularExpression(pattern: filter)
        }
    }

    @Test func eachLocalHostMatchesExactlyOneRuleOnEveryScheme() throws {
        let filters = try filters()
        for scheme in ["http", "https", "ws", "wss", "custom+scheme"] {
            for host in ["127.0.0.1", "127.42.8.1", "127.1", "localhost", "localhost.", "app.localhost", "a-b.c.localhost.",
                         "127.localhost", "a..localhost", ".localhost", "a..b.localhost.", "xn--n3h.localhost", "[::1]", "0.0.0.0", "[::]",
                         "[::ffff:7f00:1]", "[::ffff:7f00:0]", "[::ffff:7f42:801]", "[::ffff:7fff:ffff]",
                         "[::7f00:1]", "[::7f00:0]", "[::7fff:ffff]", "[::ffff:0:0]"] {
                #expect(ArtifactServedPageRules.blocks(try #require(URL(string: "\(scheme)://\(host)/"))))
                for suffix in ["", ":8080", "/path", ":8080/path?query=1#part", "?query=1", "#part"] {
                    let url = "\(scheme)://\(host)\(suffix)"
                    #expect(matches(url, filters: filters) == 1, "missing or ambiguous host rule for \(url)")
                }
                #expect(matches("\(scheme)://user:password@\(host):9000/path", filters: filters) == 1)
            }
        }
    }

    @Test func remoteHostsAndLocalStringsInPathsDoNotMatchRules() throws {
        let filters = try filters()
        for raw in ["https://example.com/", "https://localhost.example.com/", "https://notlocalhost/",
                    "https://app.localhost.example.com/", "https://applocalhost/",
                    "https://0.0.0.0.example.com/", "https://127.0.0.1.example.com/", "https://[2001:db8::1]/",
                    "http://[::ffff:a00:1]/", "https://[::a00:1]/", "http://[::ffff:7e00:1]/",
                    "http://[::ffff:8000:1]/", "http://[::7e00:1]/", "http://[::8000:1]/", "http://[::ffff:0:1]/",
                    "https://example.com/127.0.0.1", "https://example.com/?next=http://localhost:3000/",
                    "https://example.com/[::ffff:7f00:1]", "https://example.com/?next=http://[::7f00:1]/",
                    "tessera-artifact://tab/index.html", "http://localhost@example.com/",
                    "https://example.com?.localhost", "https://example.com#.localhost", "https://example?.localhost/",
                    "https://example.com?@localhost/", "https://example.com#@127.0.0.1", "https://example.com?x@[::1]"] {
            #expect(matches(raw, filters: filters) == 0)
            #expect(!ArtifactServedPageRules.blocks(try #require(URL(string: raw))))
        }
    }

    @Test func userFormEvidenceExpiresAndCannotAuthorizeAnotherFrameOrEndpoint() throws {
        let action = try #require(URL(string: "https://example.com/search"))
        let submission = ArtifactWebFormSubmission(action: action, source: served, uptime: 100)
        let destination = try #require(URL(string: "https://example.com/search?q=hello#results"))
        #expect(submission.matches(destination: destination, source: served, now: 100.5))
        #expect(!submission.matches(destination: destination, source: served, now: 101.01))
        #expect(!submission.matches(destination: destination, source: served, now: 99))
        #expect(!submission.matches(destination: destination, source: nil, now: 100.5))
        #expect(!submission.matches(destination: destination, source: forwarded, now: 100.5))
        for raw in ["https://other.example.com/search", "http://example.com/search", "https://example.com/other",
                    "https://example.com:8443/search", "https://user:password@example.com/search"] {
            #expect(!submission.matches(destination: try #require(URL(string: raw)), source: served, now: 100.5))
        }
    }

    private func decision(
        _ initial: URL, _ destination: URL, _ trigger: ArtifactWebNavigationPolicy.Trigger, userInitiatedForm: Bool = false
    ) -> ArtifactWebNavigationPolicy.Decision {
        ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: destination, trigger: trigger,
                                             targetsMainFrame: true, userInitiatedForm: userInitiatedForm)
    }

    private func rules() throws -> [[String: Any]] {
        try #require(JSONSerialization.jsonObject(with: Data(ArtifactServedPageRules.json.utf8)) as? [[String: Any]])
    }

    private func filters() throws -> [NSRegularExpression] {
        try rules().map { rule in
            let trigger = try #require(rule["trigger"] as? [String: String])
            return try NSRegularExpression(pattern: #require(trigger["url-filter"]), options: .caseInsensitive)
        }
    }

    private func matches(_ url: String, filters: [NSRegularExpression]) -> Int {
        filters.filter { $0.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil }.count
    }
}

@MainActor
struct ArtifactWebSurfaceLifetimeTests {
    @Test func aLivePageModelCreatesOnlyOneWebView() {
        let model = makeModel()
        defer { model.stop() }
        let original = model.makeWebView(openExternalURL: { _ in })
        let next = model.makeWebView(openExternalURL: { _ in })
        #expect(next === original)
    }

    @Test func makeUIViewAfterDismantleReusesTheWebViewAndItsPrivateDataStore() throws {
        let model = makeModel()
        defer { model.discard() }
        let slot = ArtifactWebSurface(model: model, openExternalURL: { _ in }).makeCoordinator()
        let first = slot.makeUIView(openExternalURL: { _ in })
        let original = try #require(first.webView)
        let dataStore = original.configuration.websiteDataStore
        #expect(!dataStore.isPersistent)
        ArtifactWebSurface.dismantleUIView(first, coordinator: slot)
        #expect(first.webView == nil)

        let sheet = ArtifactWebSurface(model: model, openExternalURL: { _ in }).makeCoordinator()
        let next = sheet.makeUIView(openExternalURL: { _ in })
        #expect(next.webView === original)
        #expect(next.webView?.configuration.websiteDataStore === dataStore)
        #expect(model.makeWebView(openExternalURL: { _ in }) === original)
        ArtifactWebSurface.dismantleUIView(next, coordinator: sheet)
    }

    @Test func overlappingSurfacesWaitForReleaseInBothHandoffDirections() throws {
        let model = makeModel()
        defer { model.discard() }
        let slot = ArtifactWebSurface.Coordinator(model: model)
        let sheet = ArtifactWebSurface.Coordinator(model: model)
        let first = slot.makeUIView(openExternalURL: { _ in })
        let original = try #require(first.webView)
        let second = sheet.makeUIView(openExternalURL: { _ in })
        #expect(second.webView == nil)
        #expect(first.webView === original)
        #expect(original.superview === first)

        ArtifactWebSurface.dismantleUIView(first, coordinator: slot)
        #expect(first.webView == nil)
        #expect(second.webView === original)
        let returning = slot.makeUIView(openExternalURL: { _ in })
        #expect(returning.webView == nil)
        ArtifactWebSurface.dismantleUIView(second, coordinator: sheet)
        #expect(returning.webView === original)
        #expect(second.webView == nil)
        // Late teardown of an outgoing copy must not detach the new owner.
        ArtifactWebSurface.dismantleUIView(first, coordinator: slot)
        #expect(returning.webView === original)
        ArtifactWebSurface.dismantleUIView(returning, coordinator: slot)
    }

    @Test func aDismantledWaitingSurfaceCannotStealTheNextMount() throws {
        let model = makeModel()
        defer { model.discard() }
        let coordinator = ArtifactWebSurface.Coordinator(model: model)
        let first = coordinator.makeUIView(openExternalURL: { _ in })
        let original = try #require(first.webView)
        let cancelled = coordinator.makeUIView(openExternalURL: { _ in })
        let next = coordinator.makeUIView(openExternalURL: { _ in })
        #expect(cancelled.webView == nil)
        #expect(next.webView == nil)
        ArtifactWebSurface.dismantleUIView(cancelled, coordinator: coordinator)
        ArtifactWebSurface.dismantleUIView(first, coordinator: coordinator)
        #expect(cancelled.webView == nil)
        #expect(next.webView === original)
        ArtifactWebSurface.dismantleUIView(next, coordinator: coordinator)
    }

    @Test func endingAPageDetachesItsViewAndRefusesOldSurfaces() throws {
        let model = makeModel()
        let coordinator = ArtifactWebSurface.Coordinator(model: model)
        let active = coordinator.makeUIView(openExternalURL: { _ in })
        let original = try #require(active.webView)
        let waiting = coordinator.makeUIView(openExternalURL: { _ in })
        model.discard()
        #expect(original.superview == nil)
        #expect(original.navigationDelegate == nil)
        #expect(original.uiDelegate == nil)
        #expect(active.webView == nil)
        #expect(waiting.webView == nil)
        ArtifactWebSurface.dismantleUIView(active, coordinator: coordinator)
        #expect(waiting.webView == nil)
        #expect(coordinator.makeUIView(openExternalURL: { _ in }).webView == nil)
    }

    @Test func anUnmountedWebViewLivesOnlyAsLongAsItsPageModel() async {
        var model: ArtifactWebViewModel? = makeModel()
        weak var view: WKWebView?
        autoreleasepool {
            let coordinator = ArtifactWebSurface.Coordinator(model: model!)
            let surface = coordinator.makeUIView(openExternalURL: { _ in })
            view = surface.webView
            ArtifactWebSurface.dismantleUIView(surface, coordinator: coordinator)
        }
        #expect(view != nil)
        autoreleasepool { model?.discard(); model = nil }
        // WebKit lets go of a stopped view on a later run-loop turn.
        #expect(await webViewReleased { view == nil })
    }

    @Test func aWebViewCannotRetainItsPageModelThroughTheScriptHandler() throws {
        var model: ArtifactWebViewModel? = makeModel()
        weak var released: ArtifactWebViewModel?
        released = model
        let view = try #require(model?.makeWebView(openExternalURL: { _ in }))
        model = nil
        #expect(released == nil)
        view.stopLoading()
    }

    /// A pose change shows the page on another surface. Handed straight
    /// across within one window it keeps first responder, so a form's
    /// keyboard stays up; one that left its window first takes it back.
    @Test func aPageHandedToItsNextSurfaceKeepsTheKeyboard() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousKey?.makeKey() }
        let root = try #require(window.rootViewController?.view)
        let model = makeModel()
        defer { model.discard() }
        // A loaded simulator must not run the hand-over out of time.
        model.focusHandoverWindow = 60
        let coordinator = ArtifactWebSurface.Coordinator(model: model)
        let first = coordinator.makeUIView(openExternalURL: { _ in })
        root.addSubview(first)
        let view = try #require(first.webView)
        #expect(view.becomeFirstResponder())
        #expect(ArtifactWebSurfaceContainer.holdsFirstResponder(view))

        // SwiftUI makes the next surface before it dismantles the old one.
        let next = coordinator.makeUIView(openExternalURL: { _ in })
        root.addSubview(next)
        ArtifactWebSurface.dismantleUIView(first, coordinator: coordinator)
        #expect(next.webView === view)
        #expect(ArtifactWebSurfaceContainer.holdsFirstResponder(view), "the page lost first responder moving across")

        next.removeFromSuperview()
        #expect(!ArtifactWebSurfaceContainer.holdsFirstResponder(view))
        let third = coordinator.makeUIView(openExternalURL: { _ in })
        root.addSubview(third)
        ArtifactWebSurface.dismantleUIView(next, coordinator: coordinator)
        #expect(third.webView === view)
        #expect(ArtifactWebSurfaceContainer.holdsFirstResponder(view), "the page did not take the keyboard back")

        // A return after the hand-over window is not a hand-over.
        model.focusHandoverWindow = 0
        third.removeFromSuperview()
        let fourth = coordinator.makeUIView(openExternalURL: { _ in })
        root.addSubview(fourth)
        ArtifactWebSurface.dismantleUIView(third, coordinator: coordinator)
        #expect(fourth.webView === view)
        #expect(!ArtifactWebSurfaceContainer.holdsFirstResponder(view), "a late return took the keyboard")
        ArtifactWebSurface.dismantleUIView(fourth, coordinator: coordinator)
        #expect(!ArtifactWebSurfaceContainer.holdsFirstResponder(view))
    }

    @Test func aPageDoesNotReclaimTheKeyboardFromAnotherResponderOnRemount() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousKey?.makeKey() }
        let root = try #require(window.rootViewController?.view)
        let model = makeModel()
        defer { model.discard() }
        // Only the other responder may keep the page from reclaiming.
        model.focusHandoverWindow = 60
        let coordinator = ArtifactWebSurface.Coordinator(model: model)
        let first = coordinator.makeUIView(openExternalURL: { _ in })
        root.addSubview(first)
        let view = try #require(first.webView)
        #expect(view.becomeFirstResponder())
        #expect(ArtifactWebSurfaceContainer.holdsFirstResponder(view))

        first.removeFromSuperview()
        ArtifactWebSurface.dismantleUIView(first, coordinator: coordinator)
        #expect(!ArtifactWebSurfaceContainer.holdsFirstResponder(view))
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
        root.addSubview(field)
        #expect(field.becomeFirstResponder())

        let next = coordinator.makeUIView(openExternalURL: { _ in })
        root.addSubview(next)
        #expect(next.webView === view)
        #expect(field.isFirstResponder)
        #expect(!ArtifactWebSurfaceContainer.holdsFirstResponder(view))
        ArtifactWebSurface.dismantleUIView(next, coordinator: coordinator)
    }

    private func makeModel() -> ArtifactWebViewModel {
        // An unregistered private scheme creates a view without any request.
        ArtifactWebViewModel(url: URL(string: "tessera-lifetime://fixture/index.html")!)
    }
}

/// WebKit, not NSRegularExpression, decides whether the rule list compiles and
/// what it blocks. A real listener proves a served page never reaches it.
@MainActor
struct ArtifactServedPageLoopbackTests {
    @Test func servedPagesNeverConnectToALoopbackListenerThatOtherPagesReach() async throws {
        let listener = try await LoopbackListener.start()
        defer { listener.cancel() }
        let images = ["http://127.0.0.1:\(listener.port)/probe.png",
                      "http://[::ffff:127.0.0.1]:\(listener.port)/mapped.png"]

        // Count each request path, so IPv4 retries cannot stand in for a
        // mapped-address control that this runtime never actually reached.
        let control = PageHandler(images: images)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(control, forURLScheme: "tessera-control")
        let controlView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
        controlView.load(URLRequest(url: try #require(URL(string: "tessera-control://tab/index.html"))))
        #expect(await poll { control.paths.contains("/after.png") && !controlView.isLoading }, "the control page did not finish")
        #expect(listener.paths.contains("/probe.png"), "the IPv4 control never reached the listener")
        #expect(listener.paths.contains("/mapped.png"), "the mapped-address control never reached the listener; blocking is unproven for that address on this runtime")
        controlView.stopLoading()
        let reached = listener.connections

        let served = PageHandler(images: images)
        let model = ArtifactWebViewModel(
            url: try #require(URL(string: "tessera-artifact://tab/index.html")),
            schemeRegistration: ArtifactWebSchemeRegistration(scheme: "tessera-artifact", handler: served)
        )
        let coordinator = ArtifactWebSurface.Coordinator(model: model)
        let surface = coordinator.makeUIView(openExternalURL: { _ in Issue.record("no external launch expected") })
        surface.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        defer { ArtifactWebSurface.dismantleUIView(surface, coordinator: coordinator); model.discard() }
        #expect(await poll { served.paths.contains("/after.png") && !model.isLoading }, "the served page did not finish")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(model.failure == nil)
        #expect(listener.connections == reached, "a served page reached a loopback listener")
    }

    /// r23: WebKit's archive re-serializes a forwarded page's DOM, so the iPad's revision
    /// differed from Android's. The refetch that replaces it relies on WebKit reporting the
    /// navigation's decoded body size; this pins that, and the bytes, on the real engine.
    @Test func aForwardedPageRefetchReturnsTheExactBodyWebKitDisplayed() async throws {
        // As served in r23: lowercase doctype, no head or body tags.
        let body = "<!doctype html><title>Trail</title><h1>Trail HTML review</h1><p>The trail marker is visible.</p>\n"
        let listener = try await LoopbackListener.start { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        }
        defer { listener.cancel() }
        let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/r22-review.html"))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: configuration)
        view.load(URLRequest(url: url))
        #expect(await poll { listener.paths.contains("/r22-review.html") && !view.isLoading && view.url == url }, "the page did not finish")
        let probe = try await view.callAsyncJavaScript(DocumentReviewPageRefetch.probe, arguments: [:], in: nil,
                                                       contentWorld: DocumentReviewPageBridge.world) as? [Any]
        let size = try #require((probe?.first as? NSNumber)?.intValue)
        #expect(size == body.utf8.count, "WebKit's navigation timing must report the displayed body")
        let fetched = await DocumentReviewPageRefetch.fetch(url, origin: url, displayedSize: size, configuration: .ephemeral,
                                                            cookies: [], userAgent: probe?.last as? String)
        #expect(fetched == Data(body.utf8))
    }

    /// A pose can hide a docked page while its rules compile. Hidden, it
    /// requests nothing; the next surface to show it starts the load.
    @Test func aPageHiddenBeforeItsRulesCompileWaitsForItsNextSurface() async throws {
        let url = try #require(URL(string: "tessera-artifact://tab/index.html"))
        // A shown page first, so the shared rules are compiled and the
        // hidden page's own wait ends on the next turn.
        let warm = PageHandler(images: [])
        let shownModel = ArtifactWebViewModel(url: url, schemeRegistration: .init(scheme: "tessera-artifact", handler: warm))
        let shownCoordinator = ArtifactWebSurface.Coordinator(model: shownModel)
        let shown = shownCoordinator.makeUIView(openExternalURL: { _ in })
        defer { ArtifactWebSurface.dismantleUIView(shown, coordinator: shownCoordinator); shownModel.discard() }
        #expect(await poll { warm.paths.contains("/index.html") }, "the shown page never loaded")

        let hidden = PageHandler(images: [])
        let model = ArtifactWebViewModel(url: url, schemeRegistration: .init(scheme: "tessera-artifact", handler: hidden))
        defer { model.discard() }
        let coordinator = ArtifactWebSurface.Coordinator(model: model)
        let first = coordinator.makeUIView(openExternalURL: { _ in })
        let view = try #require(first.webView)
        ArtifactWebSurface.dismantleUIView(first, coordinator: coordinator)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(hidden.paths.isEmpty, "a hidden page requested its document")
        #expect(view.url == nil)

        let next = coordinator.makeUIView(openExternalURL: { _ in })
        defer { ArtifactWebSurface.dismantleUIView(next, coordinator: coordinator) }
        #expect(next.webView === view)
        #expect(await poll { hidden.paths.contains("/after.png") && !model.isLoading }, "the shown page did not finish")
        #expect(hidden.paths.filter { $0 == "/index.html" }.count == 1)
        #expect(model.failure == nil)
    }

    /// The first page in a test process also launches WebKit's content and
    /// network processes, which alone took about 7 s and passed 10 s while
    /// other suites ran. The deadline only bounds a hang.
    private func poll(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<600 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}

/// Serves one page with loopback images and a same-scheme sentinel image.
private final class PageHandler: NSObject, WKURLSchemeHandler {
    private let images: [String]
    private(set) var paths: [String] = []

    init(images: [String]) { self.images = images }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        paths.append(url.path)
        let page = url.path == "/index.html"
        let markup = "<!doctype html>" + images.map { "<img src=\"\($0)\">" }.joined() + "<img src=\"after.png\">"
        let body = page ? Data(markup.utf8) : Data()
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: page ? "text/html" : "image/png",
                                             expectedContentLength: body.count, textEncodingName: "utf-8"))
        urlSchemeTask.didReceive(body)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

private final class LoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let response: @Sendable (String) -> String
    private let queue = DispatchQueue(label: "artifact-loopback-probe")
    private let lock = NSLock()
    private var count = 0
    private var accepted: [NWConnection] = []
    private var stopped = false
    private var requestPaths: Set<String> = []
    private var started = false
    private(set) var port: UInt16 = 0

    var connections: Int { lock.withLock { count } }
    var paths: Set<String> { lock.withLock { requestPaths } }

    private init(listener: NWListener, response: @escaping @Sendable (String) -> String) {
        self.listener = listener
        self.response = response
    }

    static func start(bindHost: NWEndpoint.Host = "127.0.0.1",
                      response: @escaping @Sendable (String) -> String = { _ in
                          "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                      }) async throws -> LoopbackListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: bindHost, port: .any)
        let probe = LoopbackListener(listener: try NWListener(using: parameters), response: response)
        probe.listener.newConnectionHandler = { [probe] connection in
            let allowed = probe.lock.withLock {
                guard !probe.stopped else { return false }
                probe.count += 1
                probe.accepted.append(connection)
                return true
            }
            guard allowed else { connection.cancel(); return }
            connection.start(queue: probe.queue)
            probe.receiveRequest(on: connection)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            probe.listener.stateUpdateHandler = { state in
                let outcome: Result<Void, Error>
                switch state {
                case .ready: outcome = .success(())
                case let .failed(error): outcome = .failure(error)
                default: return
                }
                if probe.markStarted() { continuation.resume(with: outcome) }
            }
            probe.listener.start(queue: probe.queue)
        }
        probe.port = try #require(probe.listener.port?.rawValue)
        return probe
    }

    private func receiveRequest(on connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, complete, error in
            let bytes = buffered + (data ?? Data())
            let request = String(decoding: bytes, as: UTF8.self)
            if let headers = bytes.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: bytes[..<headers.lowerBound], as: UTF8.self)
                let rawLength = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .map { $0.split(separator: ":", maxSplits: 1).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "" }
                guard let length = Int(rawLength ?? "0"), (0...65_536).contains(length) else { connection.cancel(); return }
                guard bytes.count >= headers.upperBound + length else {
                    if error == nil, !complete { receiveRequest(on: connection, buffered: bytes) }
                    else { connection.cancel() }
                    return
                }
                let parts = head.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
                if parts.count >= 2 { _ = lock.withLock { requestPaths.insert(String(parts[1])) } }
                let response = Data(self.response(request).utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            } else if error == nil, !complete, bytes.count < 8192 {
                receiveRequest(on: connection, buffered: bytes)
            } else { connection.cancel() }
        }
    }

    /// True only for the first terminal state, which resumes the start.
    private func markStarted() -> Bool {
        lock.withLock {
            defer { started = true }
            return !started
        }
    }

    func cancel() {
        listener.cancel()
        let connections = lock.withLock { stopped = true; let held = accepted; accepted.removeAll(); return held }
        connections.forEach { $0.cancel() }
    }
}

/// Polls across run-loop turns; a view still alive after the timeout is a leak.
@MainActor
func webViewReleased(timeout: Duration = .seconds(3), _ released: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !released() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

@MainActor
final class ArtifactReadingLifetimeTests: XCTestCase {
    func testBrowserReturnTabSwitchAndOverviewReuseTheExactPage() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let first = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        first.restoreReadingOffset(CGPoint(x: 13, y: 1743))
        let firstSurfaceOwner = ArtifactWebSurface.Coordinator(model: first)
        let firstSurface = firstSurfaceOwner.makeUIView(openExternalURL: { _ in })
        let nativePage = try XCTUnwrap(firstSurface.webView)
        ArtifactWebSurface.dismantleUIView(firstSurface, coordinator: firstSurfaceOwner)
        store.browserReading.hide()
        XCTAssertNil(store.visibleTabID)
        store.browserReading.show(tab, store: store, visible: true)
        XCTAssertTrue(store.browserReading.page(for: tab.id)?.session?.model === first)
        let returningSurfaceOwner = ArtifactWebSurface.Coordinator(model: first)
        let returningSurface = returningSurfaceOwner.makeUIView(openExternalURL: { _ in })
        XCTAssertTrue(returningSurface.webView === nativePage)
        ArtifactWebSurface.dismantleUIView(returningSurface, coordinator: returningSurfaceOwner)
        let other = try XCTUnwrap(store.tab("dev-page"))
        store.browserReading.show(other, store: store, visible: true)
        store.browserReading.show(tab, store: store, visible: true)
        XCTAssertTrue(store.browserReading.page(for: tab.id)?.session?.model === first)
        store.browserReading.show(nil, store: store, visible: true)
        store.browserReading.show(tab, store: store, visible: true)
        XCTAssertTrue(store.browserReading.page(for: tab.id)?.session?.model === first)
        XCTAssertFalse(first.discarded)
        XCTAssertEqual(first.readingOffset, CGPoint(x: 13, y: 1743))
        store.close(tab.id)
        XCTAssertTrue(first.discarded)
    }

    func testAutomaticPageReopenKeepsTheNativeReaderAndItsReadingOffset() async throws {
        let store = ArtifactsBrowserPreviewStore(scene: "laptop")
        let first = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(first, store: store, visible: true)
        let original = try XCTUnwrap(store.browserReading.page(for: first.id)?.session?.model)
        original.restoreReadingOffset(CGPoint(x: 0, y: 1234))
        let owner = ArtifactWebSurface.Coordinator(model: original)
        let surface = owner.makeUIView(openExternalURL: { _ in })
        let native = try XCTUnwrap(surface.webView)
        ArtifactWebSurface.dismantleUIView(surface, coordinator: owner)
        guard case let .opened(secondID) = await store.quickOpen("localhost:8001/laptop.html", currentHostID: first.hostID, placement: .automatic) else {
            return XCTFail("expected a second page")
        }
        XCTAssertNotEqual(secondID, first.id)
        store.browserReading.show(store.tab(secondID), store: store, visible: true)
        let navigation = store.pageNavigation(for: first.id)
        guard case let .opened(reopenedID) = await store.quickOpen("localhost:8001/", currentHostID: first.hostID, placement: .automatic) else {
            return XCTFail("expected to focus the first page")
        }
        XCTAssertEqual(reopenedID, first.id)
        store.browserReading.show(store.tab(first.id), store: store, visible: true)
        XCTAssertTrue(store.browserReading.page(for: first.id)?.session?.model === original)
        XCTAssertEqual(store.pageNavigation(for: first.id), navigation)
        XCTAssertEqual(original.readingOffset, CGPoint(x: 0, y: 1234))
        let returningOwner = ArtifactWebSurface.Coordinator(model: original)
        let returningSurface = returningOwner.makeUIView(openExternalURL: { _ in })
        XCTAssertTrue(returningSurface.webView === native)
        ArtifactWebSurface.dismantleUIView(returningSurface, coordinator: returningOwner)
    }

    func testPressureEvictsOnlyHiddenAndRestoresDistinctOffset() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let firstTab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(firstTab, store: store, visible: true)
        let first = try XCTUnwrap(store.browserReading.page(for: firstTab.id)?.session?.model)
        first.restoreReadingOffset(CGPoint(x: 7, y: 2317))
        let other = try XCTUnwrap(store.tab("dev-page"))
        store.browserReading.show(other, store: store, visible: true)
        let shown = try XCTUnwrap(store.browserReading.page(for: other.id)?.session?.model)
        store.browserReading.releaseHidden()
        XCTAssertTrue(first.discarded)
        XCTAssertFalse(shown.discarded)
        store.browserReading.show(firstTab, store: store, visible: true)
        let replacement = try XCTUnwrap(store.browserReading.page(for: firstTab.id)?.session?.model)
        XCTAssertFalse(replacement === first)
        XCTAssertEqual(replacement.readingOffset, CGPoint(x: 7, y: 2317))
    }

    func testFifthLivePageEvictsLeastRecentlyShownAndKeepsItsPlace() async throws {
        let store = ArtifactsBrowserPreviewStore(scene: "forwarded")
        var tabs: [TesseraArtifactsCore.ArtifactTab] = []
        var models: [ArtifactWebViewModel] = []
        for index in 0..<5 {
            let outcome = await store.quickOpen("localhost:5173/review-\(index)", currentHostID: "fixture-web", placement: .newTab)
            guard case let .opened(id) = outcome else { return XCTFail("fixture failed to open page \(index)") }
            let tab = try XCTUnwrap(store.tab(id))
            tabs.append(tab)
            store.browserReading.show(tab, store: store, visible: true)
            let model = try XCTUnwrap(store.browserReading.page(for: id)?.session?.model)
            models.append(model)
            model.restoreReadingOffset(CGPoint(x: CGFloat(index), y: CGFloat(1000 + index * 137)))
        }
        XCTAssertTrue(models[0].discarded)
        XCTAssertTrue(models.dropFirst().allSatisfy { !$0.discarded })
        store.browserReading.show(tabs[0], store: store, visible: true)
        let restored = try XCTUnwrap(store.browserReading.page(for: tabs[0].id)?.session?.model)
        XCTAssertFalse(restored === models[0])
        XCTAssertEqual(restored.readingOffset, CGPoint(x: 0, y: 1000))
        XCTAssertTrue(models[1].discarded)
    }

    func testFollowedFileReplacementKeepsItsDistinctOffset() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let before = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        before.restoreReadingOffset(CGPoint(x: 5, y: 2789))
        store.replacePageForReadingProbe(tab.id)
        XCTAssertTrue(before.discarded)
        store.browserReading.show(tab, store: store, visible: true)
        let after = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        XCTAssertFalse(before === after)
        XCTAssertEqual(after.readingOffset, CGPoint(x: 5, y: 2789))
    }

    func testDocumentDiffAndTextPlacesBelongToTheirStore() {
        let store = ArtifactsBrowserPreviewStore()
        for (id, y) in [("plan", 1041.0), ("change", 2087.0), ("source", 3179.0)] {
            store.browserReading.place(for: id).offset = CGPoint(x: 19, y: y)
        }
        store.browserReading.hide()
        for (id, y) in [("plan", 1041.0), ("change", 2087.0), ("source", 3179.0)] {
            XCTAssertEqual(store.browserReading.place(for: id).offset, CGPoint(x: 19, y: y))
        }
    }
}

@MainActor
final class ArtifactPageOffsetTests: XCTestCase {
    func testDOMGeometryWaitsForBothTheNewOffsetAndHeight() {
        let layout = ArtifactWebReadingGeometry(offset: .zero, atLoad: .zero, height: 1616, scale: 1, inset: .zero)
        XCTAssertFalse(layout.matchesNative(offset: CGPoint(x: 0, y: 500), height: 10016))
        XCTAssertFalse(layout.matchesNative(offset: .zero, height: 10016))
        XCTAssertFalse(layout.matchesNative(offset: CGPoint(x: 0, y: 500), height: 1616))
        XCTAssertTrue(layout.matchesNative(offset: .zero, height: 1616))
        // Equal-height reloads still have the previous document's offset.
        let tall = ArtifactWebReadingGeometry(offset: .zero, atLoad: .zero, height: 12016, scale: 1, inset: .zero)
        XCTAssertFalse(tall.matchesNative(offset: CGPoint(x: 0, y: 1731), height: 12016))
    }

    func testDOMGeometryUsesZoomAndInsetsToCompareNativePoints() {
        let layout = ArtifactWebReadingGeometry(offset: CGPoint(x: 10, y: 500), atLoad: CGPoint(x: 4, y: 100),
            height: 1616, scale: 2.5, inset: CGPoint(x: 5, y: 20))
        XCTAssertEqual(layout.offset, CGPoint(x: 20, y: 1230))
        XCTAssertEqual(layout.atLoad, CGPoint(x: 5, y: 230))
        XCTAssertEqual(layout.height, 4040)
        XCTAssertTrue(layout.matchesNative(offset: CGPoint(x: 20, y: 1230), height: 4040))
    }

    func testReloadCanLeaveBeforeItsNewLayoutAndResumeThePendingPlace() async throws {
        let url = URL(string: "reading-page://fixture/index.html")!
        let model = ArtifactWebViewModel(url: url, schemeRegistration: .init(scheme: "reading-page", handler: ReadingTallPageHandler()))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("document before leaving during reload", address: url, generation: 1)
        try await page.scroll(to: 1731)
        model.reload()
        model.setSurfaceActive(false)
        try await page.loaded("new document finished off surface", address: url, generation: 2)
        XCTAssertTrue(page.phase.hasPrefix("waiting"), page.phase)
        XCTAssertEqual(model.readingPlace.offset.y, 1731)
        model.setSurfaceActive(true)
        try await page.atOffset(1731, "returning applies the pending place to the new layout")
    }

    func testReloadAndRecreatedPageWaitForLoadThenRestoreOffset() async throws {
        let url = URL(string: "reading-page://fixture/index.html")!
        let handler = ReadingTallPageHandler()
        let registration = ArtifactWebSchemeRegistration(scheme: "reading-page", handler: handler)
        let model = ArtifactWebViewModel(url: url, schemeRegistration: registration)
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("first tall document", address: url, generation: 1)
        try await page.scroll(to: 1731)
        let initial = try await page.view().evaluateJavaScript("window.scrollY") as? Double
        XCTAssertEqual(initial, 1731)
        model.reload()
        try await page.loaded("reloaded tall document", address: url, generation: 2)
        try await page.atOffset(1731, "reload restored the live document")
        let place = model.readingPlace
        page.close()
        let replacement = ArtifactWebViewModel(url: url, schemeRegistration: registration)
        replacement.restoreReadingOffset(place.offset, address: place.address)
        let next = try ReadingPageWindow(replacement)
        defer { next.close() }
        try await next.loaded("recreated tall document", address: url, generation: 3)
        try await next.atOffset(1731, "eviction restored the live document")
    }
}

private final class ReadingTallPageHandler: NSObject, WKURLSchemeHandler {
    private var generation = 0
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        generation += 1
        let data = Data("<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:12000px'><div id='reading-fixture' data-load='\(generation)'>tall</div><input value='unsent'></body>".utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

@MainActor
final class ArtifactReadingSecondPassTests: XCTestCase {
    func testDocumentRefreshDispatchesWithoutAPageSession() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "live")
        let id = try XCTUnwrap(store.selectedTab?.id)
        XCTAssertNil(store.browserReading.page(for: id))
        ArtifactsBrowserView(store: store).refresh()
        XCTAssertEqual(store.refreshedTabIDs, [id])
    }

    func testInactiveAndBackgroundNeverHideTheMountedPageOrReleaseVisibility() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        store.noteVisible(tab.id)
        let model = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        let view = model.makeWebView(openExternalURL: { _ in })
        defer { model.discard() }
        store.browserReading.sceneChanged(.inactive)
        XCTAssertFalse(store.browserReading.backgrounded)
        store.browserReading.sceneChanged(.background)
        XCTAssertTrue(store.browserReading.backgrounded)
        store.browserReading.sceneChanged(.inactive)
        XCTAssertTrue(store.browserReading.backgrounded)
        XCTAssertEqual(store.visibleTabID, tab.id)
        XCTAssertFalse(view.isHidden)
        XCTAssertTrue(view.isUserInteractionEnabled)
        store.browserReading.sceneChanged(.active)
        XCTAssertTrue(store.browserReading.page(for: tab.id)?.session?.model === model)
        store.browserReading.hide()
        XCTAssertFalse(view.isHidden)
        XCTAssertTrue(view.isUserInteractionEnabled)
    }

    func testHiddenProcessDeathEvictsAndRestoresItsAddressAndOffset() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let old = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        let subpage = old.initialURL.deletingLastPathComponent().appendingPathComponent("next.html")
        old.restoreReadingOffset(CGPoint(x: 3, y: 1987), address: subpage)
        let native = old.makeWebView(openExternalURL: { _ in })
        store.browserReading.hide()
        old.webViewWebContentProcessDidTerminate(native)
        XCTAssertNil(store.browserReading.page(for: tab.id)?.session)
        XCTAssertTrue(old.discarded)
        store.browserReading.show(tab, store: store, visible: true)
        let restored = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        XCTAssertFalse(restored === old)
        XCTAssertEqual(restored.url, subpage)
        XCTAssertEqual(restored.readingOffset, CGPoint(x: 3, y: 1987))
        XCTAssertNil(restored.failure)
    }

    func testBackgroundProcessDeathReloadsTheShownTabOnReturn() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let old = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        old.restoreReadingOffset(CGPoint(x: 0, y: 2459))
        let native = old.makeWebView(openExternalURL: { _ in })
        store.browserReading.sceneChanged(.background)
        old.webViewWebContentProcessDidTerminate(native)
        XCTAssertNil(store.browserReading.page(for: tab.id)?.session)
        store.browserReading.sceneChanged(.inactive)
        XCTAssertNil(store.browserReading.page(for: tab.id)?.session)
        store.browserReading.sceneChanged(.active)
        let restored = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        XCTAssertFalse(restored === old)
        XCTAssertEqual(restored.readingOffset.y, 2459)
        XCTAssertNil(restored.failure)
    }

    func testShownProcessDeathKeepsTheCardAndReloadRestoresItsOffset() async throws {
        let url = URL(string: "reading-navigation://fixture/tall.html")!
        let model = ArtifactWebViewModel(url: url, schemeRegistration: .init(scheme: "reading-navigation", handler: ReadingNavigationHandler()))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("document before process death", address: url)
        try await page.scroll(to: 1981)
        model.webViewWebContentProcessDidTerminate(try page.view())
        XCTAssertNotNil(model.failure)
        XCTAssertNil(page.surface.webView)
        model.reload()
        try await page.loaded("replacement process document", address: url)
        try await page.atOffset(1981, "process recovery restored the live document")
        let y = try await page.view().evaluateJavaScript("window.scrollY") as? Double
        XCTAssertEqual(y, 1981)
        XCTAssertNil(model.failure)
    }

    func testFollowedSnapshotRestoresTheSubpageRatherThanItsRoot() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let old = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        let address = old.initialURL.deletingLastPathComponent().appendingPathComponent("next.html")
        old.restoreReadingOffset(CGPoint(x: 0, y: 2671), address: address)
        store.replacePageForReadingProbe(tab.id)
        store.browserReading.show(tab, store: store, visible: true)
        let replacement = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        XCTAssertEqual(replacement.url, address)
        XCTAssertEqual(replacement.readingOffset.y, 2671)
        XCTAssertTrue(old.discarded)
    }

    func testAPathRefusedByTheNewSourceStartsAtTheTabAddress() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let old = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        let address = try XCTUnwrap(URL(string: "tessera-artifact://report/%2e%2e/secret.html"))
        old.restoreReadingOffset(CGPoint(x: 0, y: 2593), address: address)
        store.replacePageForReadingProbe(tab.id)
        store.browserReading.show(tab, store: store, visible: true)
        let replacement = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        XCTAssertEqual(replacement.url, replacement.initialURL)
        XCTAssertEqual(replacement.readingOffset, .zero)
    }

    func testChangingDocumentTargetResetsItsPlaceButRefreshingKeepsIt() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "live")
        var tab = try XCTUnwrap(store.selectedTab)
        let old = store.browserReading.place(for: tab)
        old.offset = CGPoint(x: 11, y: 2341)
        store.refresh(tab.id)
        XCTAssertTrue(store.browserReading.place(for: tab) === old)
        XCTAssertEqual(store.browserReading.place(for: tab).offset.y, 2341)
        tab.target = .file(path: "/different-file.txt")
        XCTAssertFalse(store.browserReading.place(for: tab) === old)
        XCTAssertEqual(store.browserReading.place(for: tab).offset, .zero)
    }

    func testQuickLookAndWebPagesShareTheBoundAndPressureRelease() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let webTab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(webTab, store: store, visible: true)
        let web = try XCTUnwrap(store.browserReading.page(for: webTab.id)?.session?.model)
        defer { web.discard() }
        let ids = ["plan", "cached", "stale", "source"]
        var shown: [ArtifactTab] = []
        weak var hidden: UIViewController?
        weak var current: UIViewController?
        try autoreleasepool {
            for id in ids {
                let tab = try XCTUnwrap(store.tab(id))
                store.setContentForReadingProbe(id, .document(localURL: URL(fileURLWithPath: "/tmp/reading-\(id).pdf"), title: "\(id).pdf", reloadToken: 0, prepareImages: nil))
                store.browserReading.show(tab, store: store, visible: true)
                store.browserReading.place(for: tab).previewController = UIViewController()
                shown.append(tab)
            }
            XCTAssertTrue(web.discarded, "the fifth heavy tab must evict the oldest web page")
            hidden = store.browserReading.place(for: shown[0]).previewController
            current = store.browserReading.place(for: shown[3]).previewController
            XCTAssertNotNil(hidden)
            XCTAssertNotNil(current)
            store.browserReading.releaseHidden()
            XCTAssertNil(store.browserReading.place(for: shown[0]).previewController)
            XCTAssertTrue(store.browserReading.place(for: shown[3]).previewController === current)
        }
        // Drain getter/Objective-C temporaries before asserting ARC release.
        XCTAssertNil(hidden)
        XCTAssertNotNil(current)
        store.browserReading.show(shown[0], store: store, visible: true)
        XCTAssertNil(store.browserReading.place(for: shown[0]).previewController, "evicted Quick Look returns at its start")
    }

    func testForwardSourceBoundaryEvictsWhileServedLoadingKeepsItsPage() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "forwarded")
        let forwarded = try XCTUnwrap(store.selectedTab)
        let content = store.content(for: forwarded.id)
        store.browserReading.show(forwarded, store: store, visible: true)
        let old = try XCTUnwrap(store.browserReading.page(for: forwarded.id)?.session?.model)
        old.restoreReadingOffset(CGPoint(x: 0, y: 1873))
        store.setContentForReadingProbe(forwarded.id, .loading)
        XCTAssertTrue(old.discarded)
        store.setContentForReadingProbe(forwarded.id, content)
        store.browserReading.show(forwarded, store: store, visible: true)
        let next = try XCTUnwrap(store.browserReading.page(for: forwarded.id)?.session?.model)
        XCTAssertFalse(next === old)
        XCTAssertEqual(next.readingOffset.y, 1873)
        let served = try XCTUnwrap(store.tab("report"))
        let servedContent = store.content(for: served.id)
        store.browserReading.show(served, store: store, visible: true)
        let serving = try XCTUnwrap(store.browserReading.page(for: served.id)?.session?.model)
        store.setContentForReadingProbe(served.id, .loading)
        XCTAssertFalse(serving.discarded)
        store.setContentForReadingProbe(served.id, servedContent)
        store.replacePageForReadingProbe(served.id)
        XCTAssertTrue(serving.discarded)
    }

    func testMissingRememberedSubpageFallsBackToTheTabAtItsTop() async throws {
        let reader = ReadingServedReader()
        let handler = try ArtifactSchemeHandler(tabID: "reading-missing", pagePath: "/site/tall.html", reader: reader)
        let root = handler.pageURL
        let missing = root.deletingLastPathComponent().appendingPathComponent("missing.html")
        let model = ArtifactWebViewModel(url: root, schemeRegistration: .init(scheme: ArtifactSchemeHandler.scheme, handler: handler))
        model.restoreReadingOffset(CGPoint(x: 0, y: 2137), address: missing)
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("404 remembered subpage fell back to the tab", address: root)
        let paths = await reader.paths
        XCTAssertTrue(paths.contains("/site/missing.html"))
        XCTAssertTrue(paths.contains("/site/tall.html"))
        XCTAssertEqual(model.url, root)
        XCTAssertEqual(model.readingPlace.address, root)
        XCTAssertEqual(model.readingOffset.y, 0)
        try await page.atOffset(0, "fallback opens at the top")
        let y = try await page.view().evaluateJavaScript("window.scrollY") as? Double
        XCTAssertEqual(y, 0)
        XCTAssertNil(model.failure)
    }

    func testServed404FallbackDoesNotDependOnWebKitResponsePolicy() async throws {
        let reader = ReadingServedReader()
        let handler = try ArtifactSchemeHandler(tabID: "reading-status", pagePath: "/site/tall.html", reader: reader)
        let model = ArtifactWebViewModel(url: handler.pageURL, schemeRegistration: .init(scheme: ArtifactSchemeHandler.scheme, handler: handler))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("source response fixture", address: handler.pageURL)
        let missing = handler.pageURL.deletingLastPathComponent().appendingPathComponent("missing.html")
        let remembered = URL(string: missing.absoluteString + "#older-place")!
        model.restoreReadingOffset(CGPoint(x: 0, y: 2137), address: remembered)
        // No view means no owner's callback: retain the actual HTTP 404.
        let unowned = ReadingResponseTask(url: missing)
        await handler.start(unowned).value
        XCTAssertEqual((unowned.response as? HTTPURLResponse)?.statusCode, 404)
        XCTAssertNil(unowned.error)
        XCTAssertEqual(model.readingPlace.address, remembered)
        // A fake task never enters WebKit's response-policy callback. The real
        // source must still route its 404 to this view's remembered-address load.
        let task = ReadingResponseTask(url: missing)
        await handler.start(task, webView: try page.view()).value
        XCTAssertEqual((task.error as? URLError)?.code, .cancelled)
        try await page.loaded("source 404 independently loaded the root", address: handler.pageURL)
        XCTAssertEqual(model.readingPlace.address, handler.pageURL)
        try await page.atOffset(0, "source 404 resets the offset")
    }

    func testMissingRememberedSubpageFallsBackToTheEditedAddressNotTheFirst() async throws {
        let reader = ReadingServedReader()
        let handler = try ArtifactSchemeHandler(tabID: "reading-submitted", pagePath: "/site/tall.html", reader: reader)
        let model = ArtifactWebViewModel(url: handler.pageURL, schemeRegistration: .init(scheme: ArtifactSchemeHandler.scheme, handler: handler))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("the tab's first address", address: handler.pageURL)
        let folder = handler.pageURL.deletingLastPathComponent()
        let edited = folder.appendingPathComponent("other.html")
        model.load(edited)
        try await page.loaded("a same-origin edited address in the same view", address: edited)
        let missing = folder.appendingPathComponent("missing.html")
        model.restoreReadingOffset(CGPoint(x: 0, y: 2137), address: missing)
        let task = ReadingResponseTask(url: missing)
        await handler.start(task, webView: try page.view()).value
        XCTAssertEqual((task.error as? URLError)?.code, .cancelled)
        try await page.loaded("the missing subpage fell back to the edited address", address: edited)
        XCTAssertEqual(model.url, edited)
        XCTAssertEqual(model.readingPlace.address, edited)
        try await page.atOffset(0, "the fallback opens at the top")
        XCTAssertNil(model.failure)
    }

    func testOtherNavigationCancelsAStillWaitingOffset() async throws {
        let url = URL(string: "reading-navigation://fixture/short.html")!
        let model = ArtifactWebViewModel(url: url, schemeRegistration: .init(scheme: "reading-navigation", handler: ReadingNavigationHandler()))
        model.restoreReadingOffset(CGPoint(x: 0, y: 2137))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("short document with a waiting restore", address: url)
        XCTAssertEqual(model.readingOffset.y, 2137)
        XCTAssertTrue(page.phase.hasPrefix("waiting"), page.phase)
        let destination = url.deletingLastPathComponent().appendingPathComponent("tall.html")
        let literal = String(data: try JSONEncoder().encode(destination.absoluteString), encoding: .utf8)!
        _ = try await page.view().evaluateJavaScript("location.href=" + literal)
        try await page.loaded("ordinary main-frame navigation", address: destination)
        try await page.atOffset(0, "ordinary navigation never inherits the old document's offset")
        XCTAssertEqual(model.readingOffset.y, 0)
        XCTAssertEqual(page.phase, "none")
        _ = try await page.view().evaluateJavaScript("document.body.style.height='20000px'")
        try await page.frames()
        try await page.remains(at: 0, duration: .milliseconds(300), "the cancelled worker cannot scroll the later document")
        let y = try await page.view().evaluateJavaScript("window.scrollY") as? Double
        XCTAssertEqual(y, 0)
    }

    func testHiddenSameOriginRetargetStaysWithinBoundAndPressureTracking() async throws {
        for pressure in [false, true] {
            let store = ArtifactsBrowserPreviewStore(scene: "forwarded")
            let tab = try XCTUnwrap(store.selectedTab)
            store.browserReading.show(tab, store: store, visible: true)
            let reused = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
            store.browserReading.hide()
            _ = await store.quickOpen(":5173/another.html", currentHostID: tab.hostID, placement: .navigate(tabID: tab.id))
            store.browserReading.reconcile(store: store)
            XCTAssertTrue(store.browserReading.page(for: tab.id)?.session?.model === reused)
            if pressure {
                store.browserReading.releaseHidden()
                XCTAssertTrue(reused.discarded, "hidden retargeted page must stay tracked for pressure")
            } else {
                for id in ["plan", "cached", "stale", "source"] {
                    let heavy = try XCTUnwrap(store.tab(id))
                    store.setContentForReadingProbe(id, .document(localURL: URL(fileURLWithPath: "/tmp/\(id).pdf"), title: "\(id).pdf", reloadToken: 0, prepareImages: nil))
                    store.browserReading.show(heavy, store: store, visible: true)
                }
                XCTAssertTrue(reused.discarded, "four more heavy tabs must evict the reused page")
            }
        }
    }

    func testSurfaceActivationOnlyAppliesTransitionsAndANewNativeView() throws {
        let model = ArtifactWebViewModel(url: URL(string: "reading-navigation://fixture/tall.html")!,
            schemeRegistration: .init(scheme: "reading-navigation", handler: ReadingNavigationHandler()))
        model.setSurfaceActive(false)
        let native = model.makeWebView(openExternalURL: { _ in })
        XCTAssertEqual(model.surfaceActivationApplications, 1)
        XCTAssertEqual(model.mediaSuspensionApplications, 1)
        for _ in 0..<8 { model.setSurfaceActive(false) }
        XCTAssertEqual(model.surfaceActivationApplications, 1)
        XCTAssertEqual(model.mediaSuspensionApplications, 1)
        model.setSurfaceActive(true)
        for _ in 0..<8 { model.setSurfaceActive(true) }
        XCTAssertEqual(model.surfaceActivationApplications, 2)
        XCTAssertEqual(model.mediaSuspensionApplications, 2)
        model.webViewWebContentProcessDidTerminate(native)
        model.reload()
        let replacement = model.makeWebView(openExternalURL: { _ in })
        XCTAssertFalse(replacement === native)
        XCTAssertEqual(model.surfaceActivationApplications, 3)
        XCTAssertEqual(model.mediaSuspensionApplications, 3)
        model.setSurfaceActive(true)
        XCTAssertEqual(model.surfaceActivationApplications, 3)
        XCTAssertEqual(model.mediaSuspensionApplications, 3)
        model.discard()
    }

    func testPendingRestoreReportsTargetUntilAScriptScrollWinsAndReloadKeepsLivePlace() async throws {
        let model = pendingRestoreModel()
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("document waiting for enough height", address: model.initialURL)
        XCTAssertEqual(model.readingOffset.y, 3000)
        try await page.scroll(to: 500)
        // The page's DOM report, a few frames after the native offset moves,
        // is what cancels the pending restore: wait for it, never sample once.
        let deadline = ContinuousClock.now + .seconds(3)
        while abs(model.readingOffset.y - 500) >= 1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.readingOffset.y, 500, accuracy: 1)
        _ = try await page.view().evaluateJavaScript("document.body.style.height='10000px'")
        try await page.frames()
        try await page.atOffset(500, "later document growth respects the script's choice")
        model.reload()
        XCTAssertEqual(model.readingOffset.y, 500, accuracy: 1)
        try await page.loaded("reload after script scrolling", address: model.initialURL)
        try await page.atOffset(500, "reload restores the script-chosen place")
    }

    func testNativeZoomSettlingKeepsThePendingPlaceUntilTheSettledLayoutArrives() async throws {
        let (store, page, handler) = try await zoomReadingPage()
        defer { handler.forgetImages(); page.close() }
        let view = try page.view()
        // pageZoom drives the same effective-scale change without synthesizing
        // a pinch (which must cancel). CSS y stays 900; native points change.
        view.pageZoom = 1
        try await page.wait("zoom settled without moving the DOM's chosen loading baseline") {
            abs($0.x) < 1 && abs($0.y - 900) < 1 && abs($0.nativeY - 900) < 1
        }
        XCTAssertEqual(page.model.readingOffset.y, 3000,
                       "Native zoom settlement must invalidate the sampled baseline, not cancel the restore")
        XCTAssertNotEqual(page.phase, "none")
        _ = try await view.evaluateJavaScript("document.body.style.height='6000px'")
        try await page.atOffset(3000, "the settled document restores the remembered place")
        withExtendedLifetime(store) {}
    }

    func testTouchWhileNativeZoomSettlesStillCancelsThePendingPlace() async throws {
        let (store, page, handler) = try await zoomReadingPage()
        defer { handler.forgetImages(); page.close() }
        let view = try page.view()
        view.pageZoom = 1
        XCTAssertEqual(page.model.readingOffset.y, 3000)
        _ = try XCTUnwrap(page.phase != "none" ? true : nil, "Touch must start with a pending restore, not an unrelated cancellation")
        let touch = try XCTUnwrap(view.gestureRecognizers?.first { $0.name == "artifact-reading-touch" })
        touch.touchesBegan([], with: UIEvent())
        XCTAssertEqual(page.phase, "none", "Touch wins even when native zoom is settling")
        try await page.atOffset(900, "native layout settles at the reader's live place after touching")
        XCTAssertEqual(page.model.readingOffset.y, 900, accuracy: 1)
        _ = try await view.evaluateJavaScript("document.body.style.height='6000px'")
        try await page.frames()
        try await page.remains(at: 900, duration: .milliseconds(300), "growth cannot revive a touch-cancelled restore")
        withExtendedLifetime(store) {}
    }

    func testServedAnchorClickStaysInTheLiveDocumentAfterItsAddressChanges() async throws {
        let initial = URL(string: "tessera-artifact://fixture/wait.html")!
        let model = ArtifactWebViewModel(url: initial,
            schemeRegistration: .init(scheme: "tessera-artifact", handler: ReadingNavigationHandler()))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("served anchor fixture", address: initial)
        let view = try page.view()
        _ = try await view.evaluateJavaScript("""
            history.replaceState({}, '', '/renamed.html?q=%2F');
            window.anchorDocumentSentinel = true;
            document.body.insertAdjacentHTML('beforeend', '<a id="jump" href="#installation">installation</a><div id="installation" style="position:absolute;top:900px">installation</div>');
            """)
        try await page.loaded("live address changed before the anchor click", address: URL(string: "tessera-artifact://fixture/renamed.html?q=%2F")!)
        _ = try await view.evaluateJavaScript("document.getElementById('jump').click()")
        try await page.wait("anchor updated the current URL and scrolled in place") {
            $0.documentURL.hasSuffix("/renamed.html?q=%2F#installation") && $0.y > 500
        }
        XCTAssertTrue(try page.view() === view)
        let preserved = try await view.evaluateJavaScript("window.anchorDocumentSentinel === true") as? Bool
        XCTAssertEqual(preserved, true, "the anchor must preserve the live document")
    }

    func testSameDocumentURLChangeClearsPendingAndReportsLiveOffset() async throws {
        let model = pendingRestoreModel()
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("completed document with a pending restore", address: model.initialURL)
        XCTAssertEqual(model.readingOffset.y, 3000)
        _ = try await page.view().evaluateJavaScript("history.pushState({},'', '#chosen')")
        try await page.wait("same-document address change cleared pending restoration") {
            $0.documentURL.hasSuffix("#chosen") && $0.phase == "none"
        }
        XCTAssertEqual(model.readingOffset.y, 0, accuracy: 1)
        try await page.atOffset(0, "same-document URL change reports the live top")
    }

    func testShorterDocumentClampsPendingOffsetAtExpiry() async throws {
        let model = pendingRestoreModel()
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("shorter document before the three-second deadline", address: model.initialURL)
        try await page.wait("three-second restore deadline clamped to the document's maximum") {
            $0.phase == "none" && $0.maximum > 500 && abs($0.y - $0.maximum) < 1
                && abs($0.nativeY - $0.maximum) < 1
        }
        XCTAssertGreaterThan(model.readingOffset.y, 500)
    }

    func testTouchBeforeCompletionKeepsTheReadersPlaceWhenTheLoadFinishes() async throws {
        let fixture = try await slowReadingPage()
        let (store, page, handler) = fixture
        defer { handler.forgetImages(); page.close() }
        try await page.scroll(to: 500)
        XCTAssertTrue(page.phase.hasPrefix("committed"), page.phase)
        XCTAssertEqual(page.model.readingPlace.offset.y, 3000)
        let touch = try XCTUnwrap(try page.view().gestureRecognizers?.first { $0.name == "artifact-reading-touch" })
        touch.touchesBegan([], with: UIEvent())
        XCTAssertEqual(page.model.readingPlace.offset.y, 500, accuracy: 1)
        XCTAssertEqual(page.phase, "none")
        handler.finishImages()
        try await page.loaded("touch-chosen document completed", address: page.model.initialURL)
        try await page.atOffset(500, "completion respects the reader's touch")
        withExtendedLifetime(store) {}
    }

    func testPushStateBeforeCompletionEvictsTheLiveAddressAndOffsetTogether() async throws {
        let (store, page, handler) = try await slowReadingPage()
        defer { handler.forgetImages(); page.close() }
        try await page.scroll(to: 500)
        XCTAssertTrue(page.phase.hasPrefix("committed"), page.phase)
        let address = page.model.initialURL.deletingLastPathComponent().appendingPathComponent("chosen.html")
        let literal = String(data: try JSONEncoder().encode(address.absoluteString), encoding: .utf8)!
        _ = try await page.view().evaluateJavaScript("history.pushState({},''," + literal + ")")
        try await page.wait("pushState changed DOM, native and model addresses") {
            $0.documentURL == address.absoluteString && $0.address == address.absoluteString && $0.modelAddress == address.absoluteString
        }
        XCTAssertEqual(page.phase, "none")
        try await page.atOffset(500, "pushState left the actual reader at 500")
        store.browserReading.hide()
        store.browserReading.releaseHidden()
        XCTAssertTrue(page.model.discarded)
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let replacement = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        defer { replacement.discard() }
        XCTAssertEqual(replacement.readingPlace.address, address)
        XCTAssertEqual(replacement.readingPlace.offset.y, 500, accuracy: 1)
    }

    func testInitialFragmentMovementBeforeCompletionStillRestoresTheRememberedPlace() async throws {
        let (store, page, handler) = try await slowReadingPage(fragment: true)
        defer { handler.forgetImages(); page.close() }
        _ = try await page.view().evaluateJavaScript("document.getElementById('load-anchor').scrollIntoView()")
        try await page.atOffset(900, "the fragment actually moved the live document before completion")
        XCTAssertTrue(page.phase.hasPrefix("committed"), page.phase)
        XCTAssertEqual(page.model.readingPlace.offset.y, 3000)
        XCTAssertEqual(page.model.readingPlace.address.fragment, "load-anchor")
        handler.finishImages()
        try await page.loaded("fragment document completed", address: page.model.initialURL)
        try await page.atOffset(3000, "the remembered place wins over the initial anchor")
        withExtendedLifetime(store) {}
    }

    func testPreCommitAddressMismatchKeepsTheArmedAddressAndOffsetTogether() async throws {
        let root = URL(string: "reading-navigation://fixture/tall.html")!
        let model = ArtifactWebViewModel(url: root, schemeRegistration: .init(scheme: "reading-navigation", handler: ReadingNavigationHandler()))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("the previous document is real and complete", address: root)
        try await page.scroll(to: 611)
        let next = root.deletingLastPathComponent().appendingPathComponent("next.html")
        model.restoreReadingOffset(CGPoint(x: 7, y: 3000), address: next)
        XCTAssertTrue(page.phase.hasPrefix("armed"), page.phase)
        XCTAssertEqual(try page.view().url, root)
        try await page.atOffset(611, "the preceding document still has its own live place")
        XCTAssertEqual(model.readingPlace.address, next)
        XCTAssertEqual(model.readingPlace.offset, CGPoint(x: 7, y: 3000))
    }

    func testAddressSubmissionAfterProcessDeathRecreatesTheMountedWebView() async throws {
        let root = URL(string: "reading-navigation://fixture/tall.html")!
        let model = ArtifactWebViewModel(url: root, schemeRegistration: .init(scheme: "reading-navigation", handler: ReadingNavigationHandler()))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("original process document", address: root)
        let old = try page.view()
        model.webViewWebContentProcessDidTerminate(old)
        let next = root.deletingLastPathComponent().appendingPathComponent("next.html")
        model.load(next)
        let replacement = try page.view()
        XCTAssertFalse(replacement === old)
        XCTAssertTrue(replacement.isLoading)
        model.webViewWebContentProcessDidTerminate(old)
        XCTAssertTrue(page.surface.webView === replacement)
        try await page.loaded("address submission recreated the process", address: next)
        XCTAssertEqual(model.readingPlace.address, next)
        XCTAssertEqual(model.readingPlace.offset.y, 0)
        try await page.atOffset(0, "a submitted address starts at the top")
    }

    func testRecoveredPageKeepsItsStoreMembershipHandlerForASecondHiddenDeath() throws {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        store.browserReading.show(tab, store: store, visible: true)
        let model = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        let surface = ArtifactWebSurface.Coordinator(model: model).makeUIView(openExternalURL: { _ in })
        let old = try XCTUnwrap(surface.webView)
        model.restoreReadingOffset(CGPoint(x: 3, y: 2671))
        let address = model.readingPlace.address
        model.webViewWebContentProcessDidTerminate(old)
        model.reload() // No store.show: that would mask a lost callback.
        let replacement = try XCTUnwrap(surface.webView)
        XCTAssertFalse(replacement === old)
        store.browserReading.hide()
        model.webViewWebContentProcessDidTerminate(replacement)
        XCTAssertNil(store.browserReading.page(for: tab.id)?.session)
        XCTAssertTrue(model.discarded)
        store.browserReading.show(tab, store: store, visible: true)
        let restored = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        defer { restored.discard() }
        XCTAssertEqual(restored.readingPlace.address, address)
        XCTAssertEqual(restored.readingPlace.offset, CGPoint(x: 3, y: 2671))
    }

    private func slowReadingPage(fragment: Bool = false) async throws -> (ArtifactsBrowserPreviewStore, ReadingPageWindow, ReadingSlowPageHandler) {
        let store = ArtifactsBrowserPreviewStore(scene: "served")
        let tab = try XCTUnwrap(store.selectedTab)
        let handler = ReadingSlowPageHandler()
        let url = URL(string: "reading-slow://fixture/tall.html" + (fragment ? "#load-anchor" : ""))!
        store.setContentForReadingProbe(tab.id, .servedPage(url: url, registration: .init(scheme: "reading-slow", handler: handler)))
        store.browserReading.show(tab, store: store, visible: true)
        let model = try XCTUnwrap(store.browserReading.page(for: tab.id)?.session?.model)
        model.restoreReadingOffset(CGPoint(x: 0, y: 3000), address: url)
        let page = try ReadingPageWindow(model)
        do {
            try await page.wait("committed tall document with a deliberately unfinished image") {
                handler.holdsImage && $0.marker && $0.documentURL == url.absoluteString && $0.height > 3500
                    && $0.loading && $0.phase.hasPrefix("committed")
            }
            return (store, page, handler)
        } catch {
            handler.forgetImages()
            page.close()
            throw error
        }
    }

    private func zoomReadingPage() async throws -> (ArtifactsBrowserPreviewStore, ReadingPageWindow, ReadingSlowPageHandler) {
        let (store, page, handler) = try await slowReadingPage(fragment: true)
        do {
            let view = try page.view()
            _ = try await view.evaluateJavaScript("document.body.style.height='2400px'")
            view.pageZoom = 1.16
            _ = try await view.evaluateJavaScript("document.getElementById('load-anchor').scrollIntoView()")
            try await page.wait("initial anchor has real CSS and scaled native offsets before completion") {
                abs($0.x) < 1 && abs($0.y - 900) < 1 && abs($0.nativeY - 900 * Double(view.scrollView.zoomScale * view.pageZoom)) < 1
                    && $0.loading && $0.phase.hasPrefix("committed")
            }
            handler.finishImages()
            try await page.loaded("short document completed at its transient effective zoom", address: page.model.initialURL)
            try await page.wait("native layout sampled at the transient effective zoom") {
                abs($0.x) < 1 && abs($0.y - 900) < 1 && abs($0.nativeY - 1044) < 1
                    && $0.phase.contains("layoutReady=true") && abs(view.scrollView.zoomScale - 1) < 0.001
            }
            XCTAssertFalse(view.scrollView.isTracking)
            XCTAssertFalse(view.scrollView.isDragging)
            XCTAssertFalse(view.scrollView.isDecelerating)
            XCTAssertFalse(view.scrollView.isZooming)
            XCTAssertFalse(view.scrollView.isZoomBouncing)
            XCTAssertEqual(page.model.readingOffset.y, 3000)
            return (store, page, handler)
        } catch {
            handler.forgetImages()
            page.close()
            throw error
        }
    }

    private func pendingRestoreModel() -> ArtifactWebViewModel {
        let model = ArtifactWebViewModel(url: URL(string: "reading-navigation://fixture/wait.html")!,
            schemeRegistration: .init(scheme: "reading-navigation", handler: ReadingNavigationHandler()))
        model.restoreReadingOffset(CGPoint(x: 0, y: 3000))
        return model
    }
}

private final class ReadingNavigationHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let height = url.lastPathComponent == "short.html" ? 100 : (url.lastPathComponent == "wait.html" ? 1600 : 10000)
        let data = Data("<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:\(height)px'><div id='reading-fixture'>\(url.lastPathComponent)</div></body>".utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

private final class ReadingSlowPageHandler: NSObject, WKURLSchemeHandler {
    private var images: [any WKURLSchemeTask] = []
    var holdsImage: Bool { !images.isEmpty }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        if url.lastPathComponent == "slow.png" { images.append(task); return }
        let html = "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:6000px'><div id='reading-fixture'>slow page</div><div id='load-anchor' style='position:absolute;top:900px'>anchor</div><img src='slow.png'></body>"
        let data = Data(html.utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        images.removeAll { ($0 as AnyObject) === (task as AnyObject) }
    }
    func forgetImages() { images.removeAll() }
    func finishImages() {
        let pending = images
        images.removeAll()
        for task in pending {
            task.didReceive(URLResponse(url: task.request.url!, mimeType: "image/png", expectedContentLength: 0, textEncodingName: nil))
            task.didFinish()
        }
    }
}


@MainActor
private final class ReadingPageWindow {
    let model: ArtifactWebViewModel
    let surface: ArtifactWebSurfaceContainer
    private let coordinator: ArtifactWebSurface.Coordinator
    private let window: UIWindow
    private weak var previousKey: UIWindow?
    private var closed = false

    init(_ model: ArtifactWebViewModel) throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }, "reading fixture needs a foreground unit-host scene")
        let hostedWindow = UIWindow(windowScene: scene)
        hostedWindow.frame = scene.coordinateSpace.bounds
        let controller = UIViewController()
        let owner = ArtifactWebSurface.Coordinator(model: model)
        let mounted = owner.makeUIView(openExternalURL: { _ in })
        self.model = model
        previousKey = scene.windows.first { $0.isKeyWindow }
        window = hostedWindow
        coordinator = owner
        surface = mounted
        hostedWindow.rootViewController = controller
        controller.view.addSubview(mounted)
        hostedWindow.makeKeyAndVisible()
        hostedWindow.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        let safe = controller.view.safeAreaLayoutGuide.layoutFrame
        let available = safe.isEmpty ? hostedWindow.bounds : safe
        mounted.frame = CGRect(x: available.minX, y: available.minY,
                               width: min(640, available.width), height: min(480, available.height))
        mounted.layoutIfNeeded()
        configureNativeView()
    }

    private weak var configuredView: WKWebView?
    private func configureNativeView() {
        guard let view = surface.webView, configuredView !== view else { return }
        configuredView = view
        // The fixture compares CSS and native offsets in one coordinate space.
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.contentInset = .zero
    }

    var phase: String {
        #if DEBUG
        model.readingRestoreDiagnostics
        #else
        "release build"
        #endif
    }

    func view(file: StaticString = #filePath, line: UInt = #line) throws -> WKWebView {
        configureNativeView()
        return try XCTUnwrap(surface.webView, "reading fixture has no mounted native page; phase=\(phase)", file: file, line: line)
    }

    func close() {
        guard !closed else { return }
        closed = true
        ArtifactWebSurface.dismantleUIView(surface, coordinator: coordinator)
        model.discard()
        surface.removeFromSuperview()
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
    }

    func loaded(_ name: String, address: URL, generation: Int? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(name, file: file, line: line) {
            $0.inWindow && $0.marker && $0.documentURL == address.absoluteString && $0.address == address.absoluteString
                && $0.modelAddress == address.absoluteString && $0.ready == "complete"
                && !$0.loading && $0.progress == 1 && $0.viewport > 0 && (generation == nil || $0.generation == generation)
        }
    }

    func scroll(to y: Double, file: StaticString = #filePath, line: UInt = #line) async throws {
        _ = try await view(file: file, line: line).evaluateJavaScript("window.scrollTo(0,\(y))")
        try await atOffset(y, "the reader actually scrolled to \(y)", file: file, line: line)
    }

    func atOffset(_ y: Double, _ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(name, file: file, line: line) {
            $0.inWindow && abs($0.y - y) < 1 && abs($0.nativeY - y) < 1
        }
    }

    func remains(at y: Double, duration: Duration, _ name: String,
                 file: StaticString = #filePath, line: UInt = #line) async throws {
        // Observe six old 50 ms retry ticks instead of sleeping and sampling once.
        let deadline = ContinuousClock.now + duration
        while true {
            let state = await snapshot()
            let stable = state.inWindow && abs(state.y - y) < 1 && abs(state.nativeY - y) < 1 && state.phase == "none"
            _ = try XCTUnwrap(stable ? true : nil, "Observing \(name): \(state)", file: file, line: line)
            if ContinuousClock.now >= deadline { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func frames() async throws {
        _ = try await view().callAsyncJavaScript(
            "return await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve(true))))",
            arguments: [:], in: nil, contentWorld: .page)
    }

    // Success is event/DOM driven; the deadline bounds a broken fixture, not a
    // delay. A loaded host can starve WebContent's first load past 5 s.
    func wait(_ name: String, file: StaticString = #filePath, line: UInt = #line,
              _ predicate: (ReadingPageState) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        var state = await snapshot()
        while !predicate(state) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            state = await snapshot()
        }
        // XCTUnwrap records the diagnostic once and throws, stopping downstream
        // JavaScript/assertions against an unready document.
        _ = try XCTUnwrap(predicate(state) ? true : nil, "Waiting for \(name): \(state)", file: file, line: line)
    }

    private func snapshot() async -> ReadingPageState {
        configureNativeView()
        var values: [String: Any] = [:]
        var error = "none"
        if let view = surface.webView {
            do {
                values = try await view.evaluateJavaScript("""
                    ({url:document.URL,base:document.baseURI,ready:document.readyState,x:window.scrollX,y:window.scrollY,
                      viewport:window.innerHeight,height:Math.max(document.body?.scrollHeight||0,document.documentElement.scrollHeight),
                      marker:!!document.getElementById('reading-fixture'),load:Number(document.getElementById('reading-fixture')?.dataset.load||0)})
                    """) as? [String: Any] ?? [:]
            } catch let failure { error = String(describing: failure) }
        }
        let view = surface.webView
        return ReadingPageState(documentURL: values["url"] as? String ?? "none", base: values["base"] as? String ?? "none",
            ready: values["ready"] as? String ?? "none", x: values["x"] as? Double ?? .nan, y: values["y"] as? Double ?? .nan,
            height: values["height"] as? Double ?? 0, viewport: values["viewport"] as? Double ?? 0,
            marker: values["marker"] as? Bool ?? false, generation: values["load"] as? Int ?? 0, nativeY: Double(view?.scrollView.contentOffset.y ?? .nan),
            scale: Double((view?.scrollView.zoomScale ?? 0) * (view?.pageZoom ?? 0)),
            inWindow: view?.window != nil, address: view?.url?.absoluteString ?? "none",
            modelAddress: model.url?.absoluteString ?? "none", phase: phase, loading: model.isLoading, progress: model.progress,
            nativeLoading: view?.isLoading ?? false, nativeProgress: view?.estimatedProgress ?? 0,
            failure: model.failure ?? "none", scriptError: error)
    }
}

private struct ReadingPageState: CustomStringConvertible {
    let documentURL: String
    let base: String
    let ready: String
    let x: Double
    let y: Double
    let height: Double
    let viewport: Double
    let marker: Bool
    let generation: Int
    let nativeY: Double
    let scale: Double
    let inWindow: Bool
    let address: String
    let modelAddress: String
    let phase: String
    let loading: Bool
    let progress: Double
    let nativeLoading: Bool
    let nativeProgress: Double
    let failure: String
    let scriptError: String
    var maximum: Double { max(0, height - viewport) }
    var description: String {
        "address=\(address) model=\(modelAddress) document=\(documentURL) base=\(base) x=\(x) offset=\(y)/native=\(nativeY) scale=\(scale) "
            + "phase=\(phase) loading=\(loading)/native=\(nativeLoading) progress=\(progress)/native=\(nativeProgress) ready=\(ready) height=\(height) viewport=\(viewport) "
            + "window=\(inWindow) marker=\(marker) generation=\(generation) failure=\(failure) JavaScript=\(scriptError)"
    }
}

private actor ReadingServedReader: ArtifactRemoteReader {
    private(set) var paths: [String] = []
    func read(absolutePath: String, allowedRoot: String?, maxBytes: Int) async throws -> Data {
        paths.append(absolutePath)
        if absolutePath.hasSuffix("/missing.html") { throw ArtifactRemoteReadError.notFound }
        return Data("<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:10000px'><div id='reading-fixture'>served</div></body>".utf8)
    }
}

private final class ReadingResponseTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var error: Error?
    private(set) var response: URLResponse?
    init(url: URL) { request = URLRequest(url: url) }
    func didReceive(_ response: URLResponse) { self.response = response }
    func didReceive(_ data: Data) {}
    func didFinish() {}
    func didFailWithError(_ error: Error) { self.error = error }
}

@MainActor
final class HiddenStatusBarScrollToTopTests: XCTestCase {
    func testHostedScrollViewDisablesStatusBarScrollingForPad() async throws {
        let fixture = try HostedScroll(AnyView(ScrollView {
            Text(String(repeating: "reading line\n", count: 100))
                .preventHiddenStatusBarScrollToTop(idiom: .pad)
        }))
        defer { fixture.close() }
        let scroll = try await fixture.scrollView(scrollsToTop: false)
        XCTAssertFalse(scroll.scrollsToTop)
    }

    func testHostedScrollViewKeepsStatusBarScrollingForPhone() async throws {
        let fixture = try HostedScroll(AnyView(ScrollView {
            Text(String(repeating: "reading line\n", count: 100))
                .preventHiddenStatusBarScrollToTop(idiom: .phone)
        }))
        defer { fixture.close() }
        let scroll = try await fixture.scrollView(scrollsToTop: true)
        XCTAssertTrue(scroll.scrollsToTop)
    }

    func testDisabledModifierLeavesOtherSurfacesUnchanged() async throws {
        let fixture = try HostedScroll(AnyView(ScrollView {
            Text(String(repeating: "reading line\n", count: 100))
                .preventHiddenStatusBarScrollToTop(isEnabled: false, idiom: .pad)
        }))
        defer { fixture.close() }
        let scroll = try await fixture.scrollView(scrollsToTop: true)
        XCTAssertTrue(scroll.scrollsToTop)
    }

    func testListRowsReapplyAfterScrollingIntoTheMiddle() async throws {
        let fixture = try HostedScroll(AnyView(List(0..<100, id: \.self) { index in
            Text("reading row \(index)").frame(height: 40)
                .preventHiddenStatusBarScrollToTop(idiom: .pad)
        }))
        defer { fixture.close() }
        let scroll = try await fixture.scrollView(scrollsToTop: false)
        XCTAssertFalse(scroll.scrollsToTop)
        scroll.scrollsToTop = true
        scroll.setContentOffset(CGPoint(x: 0, y: 1200), animated: false)
        fixture.window.layoutIfNeeded()
        // New realized rows must configure too; a marker on row zero alone
        // is insufficient for a list restored into the middle.
        for _ in 0..<20 where scroll.scrollsToTop {
            try await Task.sleep(for: .milliseconds(10))
            fixture.window.layoutIfNeeded()
        }
        XCTAssertGreaterThan(scroll.contentOffset.y, 500)
        XCTAssertFalse(scroll.scrollsToTop)
    }

    func testMarkerReappliesOnReparentingAndDoesNotReachOtherPanes() throws {
        let fixture = try HostedScroll(AnyView(Color.clear))
        defer { fixture.close() }
        let outer = UIScrollView(frame: fixture.window.bounds)
        let first = UIScrollView(frame: outer.bounds)
        let second = UIScrollView(frame: outer.bounds)
        let nested = UITextView()
        first.addSubview(nested)
        outer.addSubview(first)
        outer.addSubview(second)
        fixture.controller.view.addSubview(outer)
        let marker = HiddenStatusBarScrollToTopProbe.MarkerView()
        marker.idiom = .pad
        first.addSubview(marker)
        XCTAssertFalse(first.scrollsToTop)
        XCTAssertFalse(nested.scrollsToTop)
        XCTAssertTrue(second.scrollsToTop)
        XCTAssertTrue(outer.scrollsToTop)
        second.addSubview(marker)
        XCTAssertFalse(second.scrollsToTop)
        // Layout rechecks the scroller it already walked.
        second.scrollsToTop = true
        marker.setNeedsLayout()
        marker.layoutIfNeeded()
        XCTAssertFalse(second.scrollsToTop)
    }

    func testPhonePolicyPreservesBothExistingValues() {
        let scroll = UIScrollView()
        HiddenStatusBarScrollToTopPolicy.apply(to: scroll, idiom: .phone)
        XCTAssertTrue(scroll.scrollsToTop)
        scroll.scrollsToTop = false
        HiddenStatusBarScrollToTopPolicy.apply(to: scroll, idiom: .phone)
        XCTAssertFalse(scroll.scrollsToTop)
    }

    func testWebModelDisablesStatusBarScrollingForPad() {
        let model = ArtifactWebViewModel(url: URL(string: "reading-page://fixture/index.html")!,
            schemeRegistration: .init(scheme: "reading-page", handler: ReadingTallPageHandler()), idiom: .pad)
        defer { model.discard() }
        let view = model.makeWebView(openExternalURL: { _ in })
        XCTAssertFalse(view.scrollView.scrollsToTop)
    }

    func testWebModelKeepsStatusBarScrollingForPhone() {
        let model = ArtifactWebViewModel(url: URL(string: "reading-page://fixture/index.html")!,
            schemeRegistration: .init(scheme: "reading-page", handler: ReadingTallPageHandler()), idiom: .phone)
        defer { model.discard() }
        let view = model.makeWebView(openExternalURL: { _ in })
        XCTAssertTrue(view.scrollView.scrollsToTop)
    }

    @MainActor
    private final class HostedScroll {
        let window: UIWindow
        let controller: UIHostingController<AnyView>
        private weak var previousKey: UIWindow?

        init(_ content: AnyView) throws {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive }
                ?? scenes.first { $0.activationState == .foregroundInactive }, "scroll fixture needs a foreground unit-host scene")
            let hostedWindow = UIWindow(windowScene: scene)
            let host = UIHostingController(rootView: content)
            window = hostedWindow
            controller = host
            previousKey = scene.windows.first { $0.isKeyWindow }
            hostedWindow.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            hostedWindow.rootViewController = host
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        func scrollView(scrollsToTop expected: Bool) async throws -> UIScrollView {
            for _ in 0..<50 {
                window.layoutIfNeeded()
                if let scroll = findScroll(in: controller.view), scroll.window != nil,
                   scroll.contentSize.height > scroll.bounds.height, scroll.scrollsToTop == expected { return scroll }
                try await Task.sleep(for: .milliseconds(10))
            }
            let scroll = try XCTUnwrap(findScroll(in: controller.view), "hosted SwiftUI content never mounted a UIScrollView")
            XCTAssertNotNil(scroll.window)
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
            return scroll
        }

        private func findScroll(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            for child in view.subviews { if let scroll = findScroll(in: child) { return scroll } }
            return nil
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKeyAndVisible()
        }
    }
}

@MainActor
final class ArtifactExternalWebTests: XCTestCase {
    #if DEBUG
    func testJavaScriptPanelsReplyToTheirOwnPageAndCancelOnDetach() async throws {
        let address = try XCTUnwrap(URL(string: "https://dialogs.example:8443/test"))
        let model = ArtifactWebViewModel(url: address, isExternal: true)
        model.externalPreviewHTML = "<div id='reading-fixture'>Dialogs</div>"
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("dialog fixture", address: address)
        let web = try page.view()
        let presenter = try XCTUnwrap(web.window?.rootViewController)
        func panel(_ message: String) async throws -> ArtifactJavaScriptPanel {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                if let panel = model.javaScriptPanel, let alert = panel.alert, alert.message == message,
                   presenter.presentedViewController === alert {
                    XCTAssertEqual(alert.title, "https://dialogs.example:8443")
                    return panel
                }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            return try XCTUnwrap(nil as ArtifactJavaScriptPanel?, "Missing JavaScript panel for \(message)")
        }

        let completed = expectation(description: "each WebKit dialog resumes its script")
        web.evaluateJavaScript("""
            JSON.stringify([confirm('Confirm'), prompt('Rename', 'old'), alert('Notice') === undefined, confirm('Dismiss'), prompt('Detach')])
            """) { value, error in
            XCTAssertNil(error)
            XCTAssertEqual(value as? String, #"[true,"new",true,false,null]"#)
            completed.fulfill()
        }
        let confirm = try await panel("Confirm")
        XCTAssertEqual(confirm.alert?.actions.count, 2)
        confirm.finish(accepting: true)
        let prompt = try await panel("Rename")
        confirm.finish(accepting: false) // Late action from the previous panel.
        let field = try XCTUnwrap(prompt.alert?.textFields?.first)
        XCTAssertEqual(field.text, "old")
        field.text = "new"
        prompt.finish(accepting: true)
        let notice = try await panel("Notice")
        XCTAssertEqual(notice.alert?.actions.count, 1)
        notice.finish(accepting: true)
        let dismissed = try await panel("Dismiss")
        let dismissedAlert = try XCTUnwrap(dismissed.alert)
        presenter.dismiss(animated: false)
        let detached = try await panel("Detach")
        XCTAssertFalse(dismissed.isPending)
        XCTAssertNil(dismissedAlert.presentingViewController)
        page.surface.removeFromSuperview()
        detached.finish(accepting: true)
        await fulfillment(of: [completed], timeout: 5)
    }
    #endif

    func testExternalNavigationStaysDeviceDirectAcrossRedirectsAndPrivateTargets() throws {
        let initial = URL(string: "https://example.com/")!
        for raw in ["http://example.org/next#part", "https://10.0.0.1/", "http://127.1/", "http://[::ffff:127.0.0.1]/"] {
            for trigger in [ArtifactWebNavigationPolicy.Trigger.linkActivated, .formSubmitted, .other] {
                XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: try XCTUnwrap(URL(string: raw)), trigger: trigger, targetsMainFrame: true, isExternal: true), .allow)
            }
        }
        for raw in ["mailto:p@example.com", "tel:123"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: url, trigger: .other, targetsMainFrame: true, isExternal: true), .cancel)
            XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: url, trigger: .linkActivated, targetsMainFrame: true, isExternal: true), .openExternal)
        }
        for raw in ["file:///secret", "custom://open", "https://user@example.com/"] {
            XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: try XCTUnwrap(URL(string: raw)), trigger: .linkActivated, targetsMainFrame: true, isExternal: true), .cancel)
        }
    }

    func testRealPost307RedirectIsInspectedBeforeAForeignDocumentCommits() async throws {
        let address = try XCTUnwrap(Self.deviceIPv4(), "the fixture needs a device IPv4 address")
        let foreign = try await LoopbackListener.start(bindHost: "0.0.0.0", response: { _ in
            let body = "<title>foreign</title><script>window.foreignDocumentCommitted=true</script>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { foreign.cancel() }
        let destination = try XCTUnwrap(URL(string: "http://\(address):\(foreign.port)/foreign"))
        let source = try await LoopbackListener.start(response: { request in
            if request.hasPrefix("POST /redirect ") {
                return "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(destination.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            let body = "<form method='post' action='/redirect'><input name='body' value='kept'></form><script>document.forms[0].submit()</script>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { source.cancel() }
        let initial = try XCTUnwrap(URL(string: "http://127.0.0.1:\(source.port)/form"))
        let model = ArtifactWebViewModel(url: initial)
        var opened: [URL] = []
        model.openArtifactURL = { opened.append($0) }
        let window = try ReadingPageWindow(model)
        defer { window.close() }
        let view = try window.view()
        let policy = ArtifactRedirectPolicyProbe(model: model)
        view.navigationDelegate = policy
        let deadline = ContinuousClock.now + .seconds(10)
        while model.failure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(source.paths.contains("/redirect"), "the source form never submitted")
        XCTAssertTrue(opened.isEmpty, "the redirect must not create a fresh GET")
        XCTAssertEqual(model.failure, String(localized: "This form cannot continue in a different tab."))
        XCTAssertTrue(policy.actions.contains(destination) || policy.responses.contains(destination), "WebKit must inspect the redirect before commit")
        XCTAssertFalse(policy.committed.contains(destination), "the public document committed in the artifact context")
        XCTAssertNotEqual(model.url, destination)

        _ = try? await view.evaluateJavaScript("location.assign('\(destination.absoluteString)')")
        let retryDeadline = ContinuousClock.now + .seconds(10)
        while opened.isEmpty, ContinuousClock.now < retryDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(opened, [destination], "a later script-initiated GET is a new navigation")
    }

    func testSameOriginGetPopupLoadsInsideTheSourceViewer() async throws {
        let server = try await LoopbackListener.start(response: { request in
            let body = request.hasPrefix("GET /next ")
                ? "<title>next</title><div id='reading-fixture'>next</div>"
                : "<div id='reading-fixture'><a id='popup' href='/next' target='_blank'>next</a></div>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { server.cancel() }
        let initial = URL(string: "http://127.0.0.1:\(server.port)/start")!
        let next = URL(string: "http://127.0.0.1:\(server.port)/next")!
        let model = ArtifactWebViewModel(url: initial)
        model.openArtifactURL = { _ in XCTFail("popup escaped the source viewer") }
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("popup source", address: initial)
        let view = try page.view()
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        _ = try await view.evaluateJavaScript("document.getElementById('popup').click()")
        try await page.loaded("popup destination", address: next)
        // WebKit can report the title after the load completes; a loaded
        // host once saw nil here.
        let deadline = ContinuousClock.now + .seconds(5)
        while model.title != "next", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.title, "next")
    }

    func testBlobDownloadRequiresItsCreatingOrigin() {
        let source = URL(string: "https://reports.example:8443/current")!
        for (raw, expected) in [
            ("blob:https://reports.example:8443/generated", true),
            ("blob:https://reports.example/generated", false),
            ("blob:https://another.example:8443/generated", false),
            ("blob:null/generated", false),
            ("https://reports.example:8443/generated", false),
        ] {
            XCTAssertEqual(ArtifactWebNavigationPolicy.canDownloadBlob(URL(string: raw)!, source: source), expected, raw)
        }
    }

    func testGeneratedBlobDownloadsThroughTheSourceWebView() async throws {
        let server = try await LoopbackListener.start(response: { _ in
            let body = "<div id='reading-fixture'>report</div>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { server.cancel() }
        let initial = URL(string: "http://127.0.0.1:\(server.port)/report")!
        let model = ArtifactWebViewModel(url: initial, isExternal: true)
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("download source", address: initial)
        _ = try await page.view().evaluateJavaScript("""
            const link = document.createElement('a');
            link.href = URL.createObjectURL(new Blob(['generated report'], { type: 'text/plain' }));
            link.download = 'report.txt';
            document.body.appendChild(link);
            link.click();
            """)
        let deadline = ContinuousClock.now + .seconds(10)
        while model.downloadedFile == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let file = try XCTUnwrap(model.downloadedFile?.fileURL, model.failure ?? "WebKit did not complete the download")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "generated report")
    }

    func testWebOriginAndShareFollowTheCommittedRedirect() {
        var tab = ArtifactTab(id: "web", hostID: "ssh", hostLabel: "build",
                              target: .web(url: "https://login.example/?token=old", throughHost: false),
                              title: "Untrusted title", openedAt: 1, viewedAt: 1)
        tab.currentURL = "https://reports.example:8443/latest?id=2#summary"
        XCTAssertEqual(ArtifactsBrowserPresentation.webOrigin(tab), "https://reports.example:8443")
        XCTAssertEqual(ArtifactsBrowserPresentation.webShareURL(tab)?.absoluteString, tab.currentURL)
        XCTAssertEqual(ArtifactsBrowserPresentation.copyValue(tab), tab.currentURL)
    }

    func testRealPostPopupIsVisiblyRefusedByNavigationPolicy() async throws {
        try await checkPostPopup(useCreationDelegate: false)
    }

    func testRealPostPopupIsVisiblyRefusedByCreationDelegate() async throws {
        try await checkPostPopup(useCreationDelegate: true)
    }

    private func checkPostPopup(useCreationDelegate: Bool) async throws {
        let server = try await LoopbackListener.start(response: { _ in
            let body = "<form method='post' target='_blank' action='/submit'><input name='body' value='kept'></form>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { server.cancel() }
        for external in [false, true] {
            let initial = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/form"))
            let model = ArtifactWebViewModel(url: initial, isExternal: external)
            var opened: [URL] = []
            model.openArtifactURL = { opened.append($0) }
            let window = try ReadingPageWindow(model)
            defer { window.close() }
            let view = try window.view()
            view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            let policy = ArtifactRedirectPolicyProbe(model: model, usePopupCreationDelegate: useCreationDelegate)
            view.navigationDelegate = policy
            view.uiDelegate = policy
            let loaded = ContinuousClock.now + .seconds(10)
            while view.isLoading || view.estimatedProgress < 1, ContinuousClock.now < loaded {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await view.evaluateJavaScript("document.forms[0].submit()")
            let deadline = ContinuousClock.now + .seconds(10)
            while model.failure == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(model.failure, String(localized: "This form opens a new window. Open this page in Safari to submit it."))
            XCTAssertEqual(policy.popupMethods, ["POST"], "a real form must reach the selected popup delegate")
            XCTAssertEqual(policy.popupCallbacks, [useCreationDelegate ? "creation" : "navigation"])
            XCTAssertTrue(opened.isEmpty, "the POST body must never be discarded to open a GET tab")
            XCTAssertFalse(server.paths.contains("/submit"), "the refused popup must send neither POST nor GET")
            XCTAssertEqual(model.url, initial)
        }
    }

    private static func deviceIPv4() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let socket = entry.pointee.ifa_addr, Int32(socket.pointee.sa_family) == AF_INET,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(socket, socklen_t(socket.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }

    func testArtifactPublicRedirectOpensAnotherTab() {
        XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: URL(string: "http://127.0.0.1:3000/")!, destination: URL(string: "https://example.com/login")!, trigger: .other, targetsMainFrame: true), .openExternal)
    }

    func testExternalNativeRestoreClampsAfterItsGrowthBudget() async throws {
        let server = try await LoopbackListener.start(response: { _ in
            let body = "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='margin:0'><div id='reading-fixture' style='height:2400px'>shorter external page</div></body>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { server.cancel() }
        let address = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/short"))
        let model = ArtifactWebViewModel(url: address, isExternal: true)
        model.restoreReadingOffset(CGPoint(x: 0, y: 8000))
        let page = try ReadingPageWindow(model)
        defer { page.close() }
        try await page.loaded("shorter external document", address: address)
        try await page.wait("native restore expired and clamped to the shorter document") {
            let maximum = max(0, $0.height - $0.viewport)
            return $0.phase == "none" && maximum > 0 && abs($0.y - maximum) < 1 && abs($0.nativeY - maximum) < 1
        }
        XCTAssertLessThan(model.readingOffset.y, 8000)
        XCTAssertTrue(try page.view().configuration.userContentController.userScripts.isEmpty)
    }

    func testFailedCrossOriginExternalRestoreKeepsTheCommittedAddress() throws {
        let initial = try XCTUnwrap(URL(string: "https://example.com/a"))
        let current = try XCTUnwrap(URL(string: "http://other.example/b#two"))
        let model = ArtifactWebViewModel(url: initial, isExternal: true)
        model.restoreReadingOffset(.zero, address: current)
        let unmounted = WKWebView(frame: .zero)
        defer { model.discard() }
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost,
                            userInfo: [NSURLErrorFailingURLErrorKey: current])
        model.webView(unmounted, didFailProvisionalNavigation: nil, withError: error)
        XCTAssertEqual(model.url, current, "a failed restore must not retry the tab's opening URL")
        XCTAssertTrue(model.networkFailure)
    }

    func testDedicatedPersistentStoreAndNoArtifactInjections() {
        let external = ArtifactWebViewModel.websiteDataStore(isExternal: true)
        XCTAssertTrue(external.isPersistent)
        XCTAssertEqual(external.identifier, ArtifactWebViewModel.externalDataStoreID)
        let artifact = ArtifactWebViewModel.websiteDataStore(isExternal: false)
        XCTAssertFalse(artifact.isPersistent)
        XCTAssertNil(artifact.identifier)
        #if DEBUG
        let model = ArtifactWebViewModel(url: URL(string: "https://example.test/")!, isExternal: true)
        model.externalPreviewHTML = "<html><body>external fixture</body></html>"
        let web = model.makeWebView(openExternalURL: { _ in XCTFail("no system navigation") })
        XCTAssertTrue(web.configuration.userContentController.userScripts.isEmpty)
        XCTAssertNil(web.configuration.urlSchemeHandler(forURLScheme: "tessera-artifact"))
        XCTAssertEqual(web.configuration.websiteDataStore.identifier, external.identifier)
        model.discard()
        #endif
    }

    func testTerminalAndAgentEntryPointsUseExternalTargetInHostGroup() throws {
        let host = UUID(), session = UUID()
        let request = try XCTUnwrap(ArtifactTerminalLinkRouting.request(for: "https://example.com/a", hostID: host, sessionID: session, canOpenArtifact: true))
        XCTAssertEqual(request.target, .web(url: "https://example.com/a"))
        XCTAssertEqual(request.hostID, host)
        XCTAssertEqual(request.sessionID, session)
        XCTAssertEqual(AgentTranscriptSelectionPolicy.kind(of: "https://example.com/a"), .link)
        for raw in ["https://user@example.com/", "https://例子.com/", "javascript:alert(1)"] {
            XCTAssertNil(ArtifactTerminalLinkRouting.request(for: raw, hostID: host, sessionID: session, canOpenArtifact: true))
        }
    }

    func testNativeDocumentLinksResolveFilesAndKeepOtherRoutesAndAnchors() throws {
        XCTAssertEqual(ArtifactDocumentLinkRouting.destination(URL(string: "setup.md")!, documentPath: "/docs/guide.md", home: nil), .artifact(.file(path: "/docs/setup.md")))
        for raw in ["#setup", "guide.md#setup", "file:///docs/guide.md#setup"] {
            XCTAssertEqual(ArtifactDocumentLinkRouting.destination(URL(string: raw)!, documentPath: "/docs/guide.md", home: nil), .ignored)
        }
        for raw in ["https://example.com/a", "http://box.internal/", "http://10.0.0.1/"] {
            XCTAssertEqual(ArtifactDocumentLinkRouting.destination(try XCTUnwrap(URL(string: raw)), documentPath: "/docs/guide.md", home: nil), .artifact(.web(url: raw)))
        }
        XCTAssertEqual(ArtifactDocumentLinkRouting.destination(URL(string: "http://localhost:3000/a")!, documentPath: "/docs/guide.md", home: nil), .artifact(.page(scheme: "http", port: 3000, path: "/a")))
        for raw in ["mailto:p@example.com", "tel:123"] {
            XCTAssertEqual(ArtifactDocumentLinkRouting.destination(URL(string: raw)!, documentPath: "/docs/guide.md", home: nil), .system)
        }
        XCTAssertEqual(ArtifactDocumentLinkRouting.destination(URL(string: "javascript:alert(1)")!, documentPath: "/docs/guide.md", home: nil), .refused)
    }

    func testPhoneAddressUsesRealCurrentAddressAndSecurityLabel() throws {
        let tab = ArtifactTab(id: "e", hostID: "h", hostLabel: "build", target: .web(url: "https://example.com/", throughHost: false), title: "long title", openedAt: 1, viewedAt: 1)
        let redirected = try XCTUnwrap(URL(string: "http://example.org/next?q=1#two"))
        XCTAssertEqual(ArtifactsBrowserPresentation.editableAddress(tab, webURL: redirected), redirected.absoluteString)
        XCTAssertEqual(ArtifactsBrowserPresentation.location(tab, webURL: redirected), redirected.absoluteString)
        XCTAssertEqual(ArtifactsBrowserPresentation.webLabel(tab, webURL: redirected), String(localized: "External · not secure"))
    }
}

@MainActor
final class ArtifactsExternalStoreTests: XCTestCase {
    func testDeviceTabsOpenAndRestoreWithoutAHostConnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = UUID()
        let file = ArtifactsStateFile(directory: directory)
        let store = ArtifactsStore(stateFile: file)
        store.syncHosts([.init(id: host, label: "build")])
        let result = await store.quickOpen("https://example.com/article#two", currentHostID: host.uuidString, placement: .newTab)
        guard case let .opened(id) = result else { return XCTFail("web address must open") }
        XCTAssertTrue(try XCTUnwrap(store.tab(id)).isExternal)
        guard case let .externalPage(url) = store.content(for: id) else { return XCTFail("device-direct content") }
        XCTAssertEqual(url.absoluteString, "https://example.com/article#two")
        XCTAssertNil(store.filesReconnect(for: id))
        XCTAssertTrue(store.presentation(for: id).canRefresh)
        store.loadThroughHost(id, url: URL(string: "https://box.internal/")!, networkFailure: true)
        XCTAssertTrue(try XCTUnwrap(store.tab(id)).isExternal, "an offline host cannot be selected for fallback")
        store.flush()
        let restored = ArtifactsStore(stateFile: ArtifactsStateFile(directory: directory))
        XCTAssertEqual(restored.state.tabs, store.state.tabs)
    }

    func testCrossOriginAddressSurvivesEvictionAndPersistsWithoutAWebView() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = UUID()
        let store = ArtifactsStore(stateFile: ArtifactsStateFile(directory: directory))
        store.syncHosts([.init(id: host, label: "build")])
        let server = try await LoopbackListener.start(response: { _ in
            let body = "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='margin:0'><div id='reading-fixture' style='height:12000px'>external reading</div></body>"
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        })
        defer { server.cancel() }
        let initial = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/a"))
        let current = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/b#two"))
        // Explicit device-direct target: this fixture never uses an SSH forward.
        let id = try XCTUnwrap(store.open(.init(hostID: host, target: .web(url: initial.absoluteString), origin: .quickOpen)))
        let tab = try XCTUnwrap(store.tab(id))
        let page = ArtifactPageSession(keepsPlace: true)
        page.updatePageSession(for: tab, store: store)
        let model = try XCTUnwrap(page.session?.model)
        let first = try ReadingPageWindow(model)
        defer { first.close() }
        try await first.loaded("initial external document", address: initial)
        model.load(current)
        try await first.loaded("cross-origin external document", address: current)
        try await first.scroll(to: 1731)
        XCTAssertTrue(try first.view().configuration.userContentController.userScripts.isEmpty)
        XCTAssertEqual(store.tab(id)?.currentURL, current.absoluteString)
        page.evict()
        first.close()
        page.updatePageSession(for: store.tab(id), store: store)
        let restoredModel = try XCTUnwrap(page.session?.model)
        XCTAssertFalse(restoredModel === model)
        let next = try ReadingPageWindow(restoredModel)
        defer { next.close(); page.end() }
        try await next.loaded("external document after eviction", address: current)
        try await next.atOffset(1731, "native external restoration applied the saved offset")
        try await next.remains(at: 1731, duration: .milliseconds(300), "native restore completed")
        XCTAssertTrue(try next.view().configuration.userContentController.userScripts.isEmpty)
        page.end()
        // A fresh native owner has no remembered URL to consult.
        let fresh = ArtifactPageSession(keepsPlace: true)
        fresh.updatePageSession(for: store.tab(id), store: store)
        XCTAssertEqual(fresh.session?.model.url, current)
        fresh.end()
        store.flush()
        let restored = ArtifactsStore(stateFile: ArtifactsStateFile(directory: directory))
        XCTAssertEqual(restored.tab(id)?.currentURL, current.absoluteString)
        XCTAssertEqual(restored.tab(id)?.target, tab.target)
        XCTAssertEqual(ArtifactsBrowserPresentation.location(try XCTUnwrap(restored.tab(id))), current.absoluteString)
    }

    func testPrivateForwardCanonicalizesShorthandIPv4AndULAPorts() throws {
        for (url, host, port) in [
            ("http://10.1:8080/a?q=1#two", "10.0.0.1", 8080),
            ("https://0x0a000001/", "10.0.0.1", 443),
            ("http://167772161/", "10.0.0.1", 80),
            ("https://[fd12::abc]:8443/", "fd12::abc", 8443),
            ("http://[fc00::1]/", "fc00::1", 80),
        ] {
            let tab = ArtifactTab(id: "p", hostID: "h", hostLabel: "build", target: .web(url: url, throughHost: true), title: "page", openedAt: 1, viewedAt: 1)
            let destination = try XCTUnwrap(ArtifactPageForwarder.destination(tab), url)
            XCTAssertEqual(destination.1, host, url)
            XCTAssertEqual(Int(destination.2), port, url)
        }
    }

    func testPrivateForwardNamesItsDestinationAndDisplaysItsRemoteAddress() throws {
        let target = ArtifactsTarget.web(url: "HTTPS://printer.internal:8443/a?q=1#part", throughHost: true)
        let tab = ArtifactTab(id: "p", hostID: "h", hostLabel: "build", target: target, title: "printer", openedAt: 1, viewedAt: 1)
        let destination = try XCTUnwrap(ArtifactPageForwarder.destination(tab))
        XCTAssertEqual(destination.0, "https")
        XCTAssertEqual(destination.1, "printer.internal")
        XCTAssertEqual(destination.2, 8443)
        XCTAssertNil(ArtifactPageForwarder.url(for: tab, localPort: 4567), "through-host web URLs are never rebased")
        XCTAssertEqual(ArtifactsBrowserPresentation.location(tab, webURL: URL(string: "https://printer.internal:8443/next?x=2")!), "https://printer.internal:8443/next?x=2")
        let foreign = URL(string: "https://127.0.0.1:4567/next?x=2")!
        // ArtifactTab.init normalizes the input target (including its scheme).
        // Fallbacks must return the address actually stored on the tab verbatim.
        XCTAssertEqual(ArtifactsBrowserPresentation.location(tab, webURL: foreign), tab.target.path)
        XCTAssertEqual(ArtifactsBrowserPresentation.copyValue(tab, webURL: foreign), tab.target.path)
        XCTAssertEqual(ArtifactsBrowserPresentation.editableAddress(tab, webURL: foreign), tab.target.path)
        var verbatim = tab
        verbatim.target = target
        XCTAssertEqual(ArtifactsBrowserPresentation.location(verbatim, webURL: foreign), target.path)
        XCTAssertEqual(ArtifactsBrowserPresentation.copyValue(verbatim, webURL: foreign), target.path)
        XCTAssertEqual(ArtifactsBrowserPresentation.editableAddress(verbatim, webURL: foreign), target.path)
        XCTAssertEqual(ArtifactsBrowserPresentation.webLabel(tab), String(localized: "Through \(tab.hostLabel)"))
        XCTAssertFalse(tab.isExternal)
    }
}

/// Observe real WebKit redirect callbacks while executing the production policy.
@MainActor
private final class ArtifactRedirectPolicyProbe: NSObject, WKNavigationDelegate, WKUIDelegate {
    let model: ArtifactWebViewModel
    var actions: [URL] = []
    var responses: [URL] = []
    var committed: [URL] = []
    let usePopupCreationDelegate: Bool
    var popupMethods: [String] = []
    var popupCallbacks: [String] = []
    init(model: ArtifactWebViewModel, usePopupCreationDelegate: Bool = false) {
        self.model = model
        self.usePopupCreationDelegate = usePopupCreationDelegate
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        popupMethods.append(action.request.httpMethod ?? "")
        popupCallbacks.append("creation")
        return model.webView(webView, createWebViewWith: configuration, for: action, windowFeatures: windowFeatures)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url { actions.append(url) }
        if action.targetFrame == nil {
            if usePopupCreationDelegate { decisionHandler(.allow); return }
            popupMethods.append(action.request.httpMethod ?? "")
            popupCallbacks.append("navigation")
        }
        model.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let url = response.response.url { responses.append(url) }
        model.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url { committed.append(url) }
        model.webView(webView, didCommit: navigation)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { model.webView(webView, didFinish: navigation) }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { model.webView(webView, didStartProvisionalNavigation: navigation) }
}

@MainActor
final class ArtifactWebCanvasTests: XCTestCase {
    func testBrowserCanvasIsOpaqueAndAppRenderedViewerIsTransparent() {
        XCTAssertTrue(ArtifactWebCanvas.browserPage.isOpaque)
        XCTAssertFalse(ArtifactWebCanvas.renderedViewer.isOpaque)
    }

    func testExternalForwardedAndRawHostHTMLKeepWebKitsDefaultCanvas() {
        let defaults = WKWebView()
        let servedURL = URL(string: "tessera-artifact://canvas/index.html")!
        // An unstarted proxy fails closed before loading. These wiring checks
        // must never ask the device or a loopback listener for a real page.
        let proxy = ArtifactThroughHostProxy(hostID: "canvas-\(UUID())") { _ in
            XCTFail("the canvas test must not open a tunnel")
            throw CancellationError()
        }
        let models = [
            ArtifactWebViewModel(url: URL(string: "https://example.test/")!, isExternal: true, throughHostProxy: proxy),
            ArtifactWebViewModel(url: URL(string: "http://127.0.0.1:5173/")!, throughHostProxy: proxy),
            ArtifactWebViewModel(url: servedURL,
                schemeRegistration: .init(scheme: "tessera-artifact", handler: PageHandler(images: [])))
        ]
        for model in models {
            let view = model.makeWebView(openExternalURL: { _ in XCTFail("unexpected navigation") })
            XCTAssertTrue(view.isOpaque)
            XCTAssertEqual(view.backgroundColor, defaults.backgroundColor)
            XCTAssertEqual(view.underPageBackgroundColor, defaults.underPageBackgroundColor)
            model.discard()
        }
    }
}
