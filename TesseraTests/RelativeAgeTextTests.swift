import XCTest
@testable import Tessera

/// `RelativeAgeText` stands in for `Text(date, style: .relative)` on a
/// one-second clock (the style itself re-dirties its layout every frame).
@MainActor
final class RelativeAgeTextTests: XCTestCase {
    func testAgesReadAsTheRelativeStyleDoesInBothDirections() throws {
        try XCTSkipUnless(Locale.current.language.languageCode?.identifier == "en", "English strings")
        let clock = RelativeAgeClock()
        let now = clock.now
        XCTAssertEqual(clock.parts(for: now.addingTimeInterval(-65)).short, "1 min, 5 sec")
        XCTAssertEqual(clock.parts(for: now.addingTimeInterval(-65)).spoken, "1 minute, 5 seconds")
        XCTAssertEqual(clock.parts(for: now.addingTimeInterval(65)).short, "1 min, 5 sec", "a date ahead reads as the same span")
        XCTAssertEqual(clock.parts(for: now).short, "0 sec")
        XCTAssertEqual(clock.parts(for: now.addingTimeInterval(-0.9)).short, "0 sec", "partial seconds round down")
        let long = now.addingTimeInterval(-(3 * 86_400 + 5 * 3_600 + 7))
        XCTAssertEqual(clock.parts(for: long).short, "3 days, 5 hr", "two units at most")
        XCTAssertEqual(clock.parts(for: long).spoken, "3 days, 5 hours")
    }

    func testTheClockTicksWhileAnAgeShowsAndRestartsAfterTheLastOneLeaves() async throws {
        let clock = RelativeAgeClock()
        let start = clock.now
        clock.attach()
        clock.attach()
        try await Task.sleep(for: .milliseconds(1_400))
        XCTAssertGreaterThan(clock.now, start, "ticks while an age shows")

        clock.detach()
        let oneLeft = clock.now
        try await Task.sleep(for: .milliseconds(1_400))
        XCTAssertGreaterThan(clock.now, oneLeft, "one of two leaving keeps it ticking")

        clock.detach()
        let stopped = clock.now
        try await Task.sleep(for: .milliseconds(1_400))
        XCTAssertEqual(clock.now, stopped, "stops once no age shows")
        clock.detach()
        clock.attach()
        XCTAssertGreaterThan(clock.now, stopped, "showing an age again reads the time at once")
        let restarted = clock.now
        try await Task.sleep(for: .milliseconds(1_400))
        XCTAssertGreaterThan(clock.now, restarted, "ticks again after a restart")
        clock.detach()
    }
}
