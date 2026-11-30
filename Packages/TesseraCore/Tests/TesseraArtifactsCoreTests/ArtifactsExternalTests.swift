import XCTest
@testable import TesseraArtifactsCore

final class ArtifactsExternalTests: XCTestCase {
    func testBrowserMenuLoopbackRuleAndNearMisses() {
        for host in ["localhost", "LOCALHOST.", "preview.localhost", "deep.preview.localhost", "127.0.0.1", "127.255.2.3", "127.1", "0.0.0.0", "[::1]", "::1", "[::]", "::", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.2]", "[::ffff:7fff:ffff]"] {
            XCTAssertTrue(ArtifactsWebPolicy.isLoopback("http://\(host)/a?q=1#two"), host)
        }
        for host in ["localhost.example.com", "127.example", "[::2]", "10.0.0.1", "128.0.0.1", "[::ffff:10.0.0.1]", "example.com"] {
            XCTAssertFalse(ArtifactsWebPolicy.isLoopback("https://\(host)/"), host)
        }
        XCTAssertTrue(ArtifactsWebPolicy.isLoopback("http://user@localhost:3000/"))
        XCTAssertFalse(ArtifactsWebPolicy.isLoopback("not a link"))
    }

    func testLoopbackSpellingsKeepTheirForwardedMeaning() {
        for host in ["localhost", "LOCALHOST.", "app.localhost", "127.1", "127.255.2.1", "0x7f000001", "2130706433", "0177.0.0.1", "0.0.0.0", "[::]", "[::1]", "[::ffff:127.0.0.1]", "[::ffff:7f00:1]"] {
            let url = "http://\(host)/x?q=1#two"
            XCTAssertTrue(ArtifactsWebPolicy.valid(url), url)
            guard case .remoteLoopback = ArtifactsLinkClassifier.classify(url) else { XCTFail(url); continue }
            XCTAssertFalse(ArtifactsWebPolicy.isPrivate(url), url)
        }
    }

    func testPrivateDeviceFirstDestinationsAndRangeEdges() {
        for host in ["10.0.0.1", "10.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "100.64.0.1", "100.127.255.255", "[fc00::1]", "[fdff::1]", "[::ffff:192.168.0.1]", "box.ts.net", "BOX.TS.NET.", "svc.internal", "printer.local", "box.lan", "router.home.arpa", "build-box"] {
            let url = "https://\(host)/a"
            XCTAssertEqual(ArtifactsLinkClassifier.classify(url), .external, url)
            XCTAssertTrue(ArtifactsWebPolicy.isPrivate(url), url)
        }
        for host in ["172.15.0.1", "172.32.0.1", "192.169.0.1", "100.63.255.255", "100.128.0.1", "[fbff::1]", "[fe00::1]", "example.com", "example.com.", "10.0.0.1.example.com", "100.64.0.1.example.com", "notinternal.example", "ts.net.example"] {
            XCTAssertFalse(ArtifactsWebPolicy.isPrivate("http://\(host)/"), host)
        }
    }

    func testRefusedEntryFormsNeverAcquireWebPrivileges() {
        for url in ["http://user@10.0.0.1/", "https://good.example@evil.example/", "https://例子.com/", "https://éxample.com/", "http://%31%32%37.0.0.1/", "http://example.com:0/", "http://example.com:65536/", "http://example.com/a b", "http://example.com\\@10.0.0.1/", "file:///secret", "javascript:alert(1)", "mailto:p@example.com"] {
            XCTAssertFalse(ArtifactsWebPolicy.valid(url), url)
            XCTAssertFalse(ArtifactsWebPolicy.canLoadThroughHost(url, networkFailure: true, liveConnection: true), url)
        }
    }

    func testFallbackRequiresPrivateAddressNetworkFailureAndLiveHostTogether() {
        for failed in [false, true] { for live in [false, true] {
            XCTAssertEqual(ArtifactsWebPolicy.canLoadThroughHost("https://svc.internal/", networkFailure: failed, liveConnection: live), failed && live)
            XCTAssertFalse(ArtifactsWebPolicy.canLoadThroughHost("https://example.com/", networkFailure: failed, liveConnection: live))
            XCTAssertFalse(ArtifactsWebPolicy.canLoadThroughHost("http://localhost/", networkFailure: failed, liveConnection: live))
            for url in ["http://xn--9ca.internal/", "http://nas_server.internal/"] {
                XCTAssertFalse(ArtifactsWebPolicy.canLoadThroughHost(url, networkFailure: failed, liveConnection: live), url)
            }
        } }
    }

    func testExternalTabsRoundTripAndThroughHostTabsRestoreDeviceFirstWithoutChangingOldTabs() {
        let targets: [ArtifactsTarget] = [.file(path: "/README.md"), .page(scheme: "http", port: 3000, path: "/"),
            .web(url: "https://example.com/a#two", throughHost: false), .web(url: "https://box.internal/a", throughHost: true)]
        let tabs = targets.enumerated().map { index, target in
            ArtifactTab(id: "t\(index)", hostID: "h", hostLabel: "build", target: target, title: "tab", openedAt: 1, viewedAt: 2)
        }
        let state = ArtifactsState(tabs: tabs, selectedID: "t2")
        var restored = state
        restored.tabs[3].target = .web(url: "https://box.internal/a", throughHost: false)
        restored.tabs[3].currentURL = "https://box.internal/a"
        XCTAssertEqual(ArtifactsPersistence.decode(ArtifactsPersistence.encode(state)), restored)
        let files = ArtifactsPersistence.split(state)
        XCTAssertEqual(ArtifactsPersistence.join(Data(files.stateJSON.utf8), blobs: files.blobs), restored)
        XCTAssertTrue(tabs[2].isExternal)
        XCTAssertFalse(tabs[0].isExternal)
        XCTAssertFalse(tabs[3].isExternal)
        let legacy = ArtifactsState(tabs: Array(tabs.prefix(2)), selectedID: "t1")
        XCTAssertEqual(ArtifactsPersistence.decode(ArtifactsPersistence.encode(legacy)), legacy)
    }

    func testRestoredWebTargetsDefaultToExternalAndRejectPublicHostForwarding() throws {
        let external = try JSONDecoder().decode(ArtifactsTarget.self, from: Data(#"{"type":"web","path":"https://example.com/"}"#.utf8))
        XCTAssertEqual(external, .web(url: "https://example.com/", throughHost: false))
        XCTAssertThrowsError(try JSONDecoder().decode(ArtifactsTarget.self, from: Data(#"{"type":"web","path":"https://example.com/","throughHost":true}"#.utf8)))
    }

    func testWebTabsDoNotReuseArtifactContextsAndFragmentOpensNavigate() {
        func open(_ state: ArtifactsState, id: String, target: ArtifactsTarget) -> ArtifactsReduction {
            ArtifactsReducer.reduce(state, .open(.init(id: id, hostID: "h", hostLabel: "host", target: target, title: "tab"), nowMillis: 1))
        }
        let artifact = open(.init(), id: "artifact", target: .page(scheme: "http", port: 3000, path: "/")).state
        let direct = open(artifact, id: "direct", target: .web(url: "http://localhost:3000/#one", throughHost: false)).state
        XCTAssertEqual(direct.tabs.count, 2)
        let second = open(direct, id: "ignored", target: .web(url: "http://localhost:3000/#two", throughHost: false))
        XCTAssertEqual(second.focusedTabID, "direct")
        XCTAssertEqual(second.navigatedPath, "http://localhost:3000/#two")
        XCTAssertEqual(second.state.tabs.last?.target.path, "http://localhost:3000/#two")
    }

    func testWebCommittedLocationsAndFragmentsRespectTheThroughHostChoice() {
        for through in [false, true] {
            let target = ArtifactsTarget.web(url: "http://box.internal:8001/a", throughHost: through)
            let original = ArtifactsReducer.reduce(.init(), .open(.init(id: "a", hostID: "h", hostLabel: "host", target: target, title: "page"), nowMillis: 1)).state
            let moved = ArtifactsReducer.reduce(original, .webNavigationCommitted(tabID: "a", url: "http://box.internal:8001/b#one", nowMillis: 2)).state
            func request(_ id: String, _ path: String, _ choice: Bool) -> ArtifactsOpenRequest {
                .init(id: id, hostID: "h", hostLabel: "host", target: .web(url: "http://box.internal:8001" + path, throughHost: choice), title: "page")
            }
            let same = ArtifactsReducer.reduce(moved, .open(request("ignored", "/b#one", through), nowMillis: 3))
            XCTAssertEqual(same.focusedTabID, "a")
            XCTAssertNil(same.navigatedPath)
            let fragment = ArtifactsReducer.reduce(same.state, .open(request("ignored", "/b#two", through), nowMillis: 4))
            XCTAssertEqual(fragment.focusedTabID, "a")
            XCTAssertEqual(fragment.navigatedPath, "http://box.internal:8001/b#two")
            XCTAssertEqual(ArtifactsReducer.reduce(moved, .open(request("old", "/a", through), nowMillis: 5)).state.tabs.count, 2)
            XCTAssertEqual(ArtifactsReducer.reduce(moved, .open(request("otherChoice", "/b#one", !through), nowMillis: 5)).state.tabs.count, 2)
        }
    }

    func testCanonicalForwardDestinationsNeverSubstituteLoopback() throws {
        for (raw, host, port) in [
            ("http://10.1:8080/a?q=1#two", "10.0.0.1", 8080),
            ("https://0x0a000001/a", "10.0.0.1", 443),
            ("http://167772161/", "10.0.0.1", 80),
            ("https://[fd12::abc]:8443/a", "fd12::abc", 8443),
            ("http://[fc00::1]/", "fc00::1", 80),
        ] {
            let value = try XCTUnwrap(ArtifactsWebPolicy.destination(raw), raw)
            XCTAssertEqual(value.host, host, raw)
            XCTAssertEqual(Int(value.port), port, raw)
            XCTAssertTrue(ArtifactsWebPolicy.isPrivate(raw), raw)
        }
        for raw in ["http://10.1:0/", "http://10.1:bad/", "http://u@10.1/", "http://[fc00:::1]/"] {
            XCTAssertNil(ArtifactsWebPolicy.destination(raw), raw)
        }
    }

    func testAcceptedBrowserPathsHaveDestinations() throws {
        for raw in ["https://example.com/{id}", "https://example.com/a[b]"] {
            XCTAssertTrue(ArtifactsWebPolicy.valid(raw), raw)
            XCTAssertEqual(try XCTUnwrap(ArtifactsWebPolicy.destination(raw)).host, "example.com")
        }
    }

    func testCommittedExternalAddressSurvivesPersistenceAndDoesNotRetargetTheView() throws {
        let target = ArtifactsTarget.web(url: "https://example.com/a", throughHost: false)
        let tab = ArtifactTab(id: "e", hostID: "h", hostLabel: "host", target: target, title: "page", openedAt: 1, viewedAt: 1)
        let original = ArtifactsState(tabs: [tab], selectedID: "e")
        let action = ArtifactsAction.webNavigationCommitted(tabID: "e", url: "http://other.example/b#two", nowMillis: 2)
        XCTAssertEqual(try JSONDecoder().decode(ArtifactsAction.self, from: JSONEncoder().encode(action)), action)
        let committed = ArtifactsReducer.reduce(original, action)
        XCTAssertNil(committed.navigatedPath, "a commit must not send another navigation to the native view")
        XCTAssertEqual(committed.state.tabs[0].target, target)
        XCTAssertEqual(committed.state.tabs[0].currentURL, "http://other.example/b#two")
        XCTAssertEqual(ArtifactsPersistence.decode(ArtifactsPersistence.encode(committed.state)), committed.state)
        let files = ArtifactsPersistence.split(committed.state)
        XCTAssertEqual(ArtifactsPersistence.join(Data(files.stateJSON.utf8), blobs: files.blobs), committed.state)
        XCTAssertEqual(ArtifactsReducer.reduce(committed.state, .webNavigationCommitted(tabID: "e", url: "file:///secret", nowMillis: 3)).state, committed.state)
        let submitted = ArtifactsReducer.reduce(committed.state, .navigate(tabID: "e", target: target, title: "page", nowMillis: 4))
        XCTAssertNil(submitted.state.tabs[0].currentURL, "explicitly submitting the old address resets the committed address")
        var artifact = original
        artifact.tabs[0].target = .page(scheme: "http", port: 3000, path: "/")
        XCTAssertNil(ArtifactsReducer.reduce(artifact, action).state.tabs[0].currentURL)
    }
}
