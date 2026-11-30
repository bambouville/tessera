import XCTest
@testable import TesseraArtifactsCore

final class ArtifactReadingRetentionTests: XCTestCase {
    func testHideOverviewAndReturnNeverEvictAndOnlyShowUpdatesRecency() {
        var state = ArtifactReadingRetention()
        XCTAssertEqual(state.show("alpha"), [])
        XCTAssertEqual(state.show(nil), [])
        XCTAssertNil(state.visible)
        XCTAssertEqual(state.recent, ["alpha"])
        XCTAssertEqual(state.show("beta"), [])
        XCTAssertEqual(state.show("alpha"), [])
        XCTAssertEqual(state.recent, ["beta", "alpha"])
    }

    func testFifthPageEvictsLeastRecentlyShown() {
        var state = ArtifactReadingRetention()
        for id in ["a", "b", "c", "d", "b"] { XCTAssertEqual(state.show(id), []) }
        XCTAssertEqual(state.show("e"), ["a"])
        XCTAssertEqual(state.recent, ["c", "d", "b", "e"])
        XCTAssertEqual(state.releaseHidden(), ["c", "d", "b"])
        XCTAssertEqual(state.recent, ["e"])
        state.show(nil)
        XCTAssertEqual(state.releaseHidden(), ["e"])
    }

    func testCloseRemovesAdmissionAndVisibility() {
        var state = ArtifactReadingRetention()
        state.show("closed")
        state.remove("closed")
        XCTAssertEqual(state.recent, [])
        XCTAssertNil(state.visible)
    }
}
