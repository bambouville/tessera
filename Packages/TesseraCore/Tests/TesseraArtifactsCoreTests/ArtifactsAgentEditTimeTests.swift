import XCTest
@testable import TesseraArtifactsCore

final class ArtifactsAgentEditTimeTests: XCTestCase {
    private func state() -> ArtifactsState {
        ArtifactsState(tabs: [
            .init(id: "fresh", hostID: "h", hostLabel: "dev", target: .file(path: "/a.md"), title: "a", openedAt: 1, viewedAt: 1, cache: .init(fetchedAt: 200, size: 3)),
            .init(id: "old", hostID: "h", hostLabel: "dev", target: .file(path: "/a.md"), title: "a", openedAt: 1, viewedAt: 1, cache: .init(fetchedAt: 50, size: 3)),
            .init(id: "uncached", hostID: "h", hostLabel: "dev", target: .file(path: "/a.md"), title: "a", openedAt: 1, viewedAt: 1),
        ])
    }

    func testOlderAndEqualEditsLeaveFetchedTabsUntouched() {
        for time: Int64 in [100, 200] {
            let original = state()
            let next = ArtifactsReducer.reduce(original, .agentEditObserved(hostID: "h", path: "/a.md", nowMillis: 999, editedAtMillis: time)).state
            XCTAssertEqual(next.tabs[0], original.tabs[0])
        }
    }

    func testNewerEditMarksOnlyTabsWhoseBytesPredateIt() {
        let original = state()
        let next = ArtifactsReducer.reduce(original, .agentEditObserved(hostID: "h", path: "/a.md", nowMillis: 999, editedAtMillis: 100)).state
        XCTAssertEqual(next.tabs[0], original.tabs[0])
        for tab in next.tabs.dropFirst() {
            XCTAssertTrue(tab.unseenChange)
            XCTAssertEqual(tab.agentEditedAt, 100)
            if let cache = tab.cache { XCTAssertTrue(cache.isStale) }
        }
    }

    func testUnknownTimeKeepsLegacyObservationTimeBehavior() {
        let next = ArtifactsReducer.reduce(state(), .agentEditObserved(hostID: "h", path: "/a.md", nowMillis: 999)).state
        for tab in next.tabs {
            XCTAssertTrue(tab.unseenChange)
            XCTAssertEqual(tab.agentEditedAt, 999)
            if let cache = tab.cache { XCTAssertTrue(cache.isStale) }
        }
    }

    func testActionWireRoundTripsOptionalTimeAndDecodesLegacy() throws {
        for time: Int64? in [nil, 100] {
            let action = ArtifactsAction.agentEditObserved(hostID: "h", path: "/a.md", nowMillis: 999, editedAtMillis: time)
            let data = try JSONEncoder().encode(action)
            XCTAssertEqual(try JSONDecoder().decode(ArtifactsAction.self, from: data), action)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["editedAtMillis"] as? Int64, time)
            XCTAssertEqual(json["editedAtMillis"] == nil, time == nil)
        }
        let legacy = Data(#"{"type":"agentEditObserved","hostID":"h","path":"/a.md","nowMillis":999}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ArtifactsAction.self, from: legacy), .agentEditObserved(hostID: "h", path: "/a.md", nowMillis: 999))
    }
}
