import XCTest
@testable import TesseraSessionCore

final class SessionBarFitTests: XCTestCase {
    private let controls: [SessionBarFit.Control] = [
        .init("back", width: 44, pinned: true), .init("session", width: 160, pinned: true),
        .init("new", width: 44), .init("find", width: 44),
        .init("files", width: 44, pinned: true), .init("agent", width: 44, pinned: true),
        .init("tunnels", width: 44), .init("continue", width: 44), .init("disconnect", width: 44)
    ]
    func testExactFitHasNoMoreButton() {
        let result = fit(512)
        XCTAssertEqual(result.bar, controls.map(\.id)); XCTAssertTrue(result.overflow.isEmpty)
    }
    func testPortraitPinnedBudgetAndZeroWidthKeepOnlyEssentials() {
        for width in [0.0, 336] {
            XCTAssertEqual(fit(width).bar, ["back", "session", "files", "agent"])
            XCTAssertEqual(fit(width).overflow, ["new", "find", "tunnels", "continue", "disconnect"])
        }
    }
    func testPartialFitReservesMoreAndPreservesOrder() {
        XCTAssertEqual(fit(424).bar, ["back", "session", "new", "find", "files", "agent"])
        XCTAssertEqual(fit(424).overflow, ["tunnels", "continue", "disconnect"])
        XCTAssertEqual(fit(511).overflow, ["continue", "disconnect"])
    }
    func testOptionalVisibilityAndDifferentWidths() {
        let items: [SessionBarFit.Control] = [.init("session", width: 100, pinned: true),
            .init("wide", width: 90), .init("small", width: 44)]
        let result = SessionBarFit.project(.init(availableWidth: 188, controls: items, moreWidth: 44))
        XCTAssertEqual(result.bar, ["session", "small"]); XCTAssertEqual(result.overflow, ["wide"])
        XCTAssertEqual(SessionBarFit.project(.init(availableWidth: 0, controls: [], moreWidth: 44)).bar, [])
    }
    private func fit(_ width: Double) -> SessionBarFit.Result {
        SessionBarFit.project(.init(availableWidth: width, controls: controls, moreWidth: 44))
    }
}
