import XCTest
@testable import TesseraArtifactsCore

final class ArtifactWebReadingRestoreTests: XCTestCase {
    // Literal twin: Android ArtifactWebReadingRestoreTest.decisionVectors.
    func testDecisionVectors() {
        // remembered, current, atLoad, maximum, touch, matches, attempts, committed, completed, horizontal movement
        let vectors: [(Double, Double, Double, Double, Bool, Bool, Int, Bool, Bool, Bool, ArtifactWebReadingRestore.Decision)] = [
            (3000, 0, 0, 2500, false, true, 60, true, true, false, .wait),
            (3000, 0, 0, 3500, false, true, 60, true, true, false, .restore),
            (3000, 500, 0, 2500, false, true, 60, true, true, false, .cancel),
            (3000, 0.25, 0, 2500, false, true, 60, true, true, false, .cancel),
            (3000, 0, 0, 2500, true, true, 60, true, true, false, .cancel),
            (3000, 0, 0, 2500, false, false, 60, true, true, false, .cancel),
            (3000, 0, 0, 2500, false, true, 0, true, true, false, .clamp),
            (3000, 500, 0, 3500, false, true, 0, true, true, false, .cancel),
            (3000, 0, 0, 3500, false, false, 0, true, true, false, .cancel),
            (3000, 500, 0, 3500, true, false, 60, false, false, false, .cancel),
            (3000, 500, 0, 3500, true, true, 60, true, false, false, .cancel),
            (3000, 500, 0, 3500, false, false, 60, true, false, false, .cancel),
            (3000, 900, 0, 3500, false, true, 60, true, false, false, .wait),
            (3000, 500, 0, 3500, false, false, 60, false, false, false, .wait),
            (3000, 0, 0, 3500, false, true, 60, true, false, true, .wait),
            (3000, 0, 0, 3500, false, true, 60, true, true, true, .cancel),
        ]
        for (remembered, current, atLoad, maximum, tracking, matches, remaining, committed, completed, horizontal, expected) in vectors {
            XCTAssertEqual(ArtifactWebReadingRestore.decide(remembered: remembered, current: current,
                atLoad: atLoad, maximum: maximum, tracking: tracking, addressMatches: matches,
                remaining: remaining, committed: committed, completed: completed, horizontalMoved: horizontal), expected)
        }
    }
}
