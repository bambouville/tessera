import XCTest
@testable import TesseraAgentCore

final class AgentTranscriptPositionTests: XCTestCase {
    private func page(_ start: Int, total: Int = 1000, source: String = "source") throws -> AgentIngestionSegment {
        try .init(id: "s\(start)", source: source, before: "b\(start)", after: "a\(start + 100)",
            hasOlder: start > 0, hasNewer: start + 100 < total,
            records: (start..<(start + 100)).map {
                .init(sequence: UInt64($0 * 100), recordID: "r\($0)", record: .object(["text": .string("row")]))!
            })
    }

    func testPositionsSurvivePrependTrimAndRollingHeadBridge() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(page(900))
        func check(_ expectedNewest: UInt64) {
            let positions = AgentIngestionWindowSnapshot(window, epoch: "epoch", liveCursor: nil).positions!
            XCTAssertEqual(window.presentedRecords.map { positions.records[$0.recordID]! }, window.presentedRecords.map(\.sequence))
            let ordered = window.presentedRecords.compactMap { positions.records[$0.recordID] }
            XCTAssertTrue(zip(ordered, ordered.dropFirst()).allSatisfy { $0 < $1 })
            XCTAssertEqual(positions.newest, expectedNewest)
            XCTAssertEqual(positions.oldest, window.hasOlder ? 0 : window.presentedRecords.first!.sequence)
        }
        for start in stride(from: 800, through: 0, by: -100) {
            try window.navigate(page(start), direction: .before, from: window.before!, expectedVersion: window.version,
                                pinnedRecordID: window.records.first?.recordID)
            check(99_900)
        }
        XCTAssertEqual(window.viewport.count, 4)
        XCTAssertFalse(window.hasOlder)

        // Retained history rejoins the head, which then rolls beyond its old
        // tail. Bridge records are presented and must keep their positions.
        try window.returnToHead()
        try window.navigate(page(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        try window.replaceHead(page(950, total: 1050), expectedVersion: window.version, pinnedRecordID: nil)
        try window.replaceHead(page(1000, total: 1100), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertTrue(window.bridgesToHead)
        check(109_900)
        XCTAssertEqual(AgentTranscriptRecordPositions(window)?.records["r999"], 99_900)
    }

    func testOldestUsesFirstOrderAndHeadlessWindowUsesViewportTail() throws {
        let record = AgentProjectionRecord(sequence: 42, recordID: "first", record: .object([:]))!
        let page = try AgentIngestionSegment(id: "first", source: "source", before: "before", after: "after",
            hasOlder: false, hasNewer: false, records: [record])
        var window = AgentIngestionWindow()
        XCTAssertEqual(AgentTranscriptRecordPositions(window)?.newest, 0)
        try window.bootstrap(page)
        XCTAssertEqual(AgentTranscriptRecordPositions(window)?.oldest, 42)
        XCTAssertEqual(AgentTranscriptRecordPositions(window)?.newest, 42)
    }

    func testNativeSourcePositionsRequireExhaustedHistory() throws {
        for source in ["codex-appserver:session", "opencode-sqlite:session"] {
            var window = AgentIngestionWindow()
            try window.bootstrap(page(100, total: 200, source: source))
            XCTAssertTrue(window.hasOlder)
            XCTAssertNil(AgentTranscriptRecordPositions(window), source)
            XCTAssertNil(AgentIngestionWindowSnapshot(window, epoch: "epoch", liveCursor: nil).positions, source)

            try window.navigate(page(0, total: 200, source: source), direction: .before,
                from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
            XCTAssertFalse(window.hasOlder)
            let positions = try XCTUnwrap(AgentTranscriptRecordPositions(window), source)
            XCTAssertEqual(positions.oldest, window.presentedRecords.first?.sequence)
            XCTAssertEqual(positions.newest, window.head?.records.last?.sequence)
            XCTAssertEqual(positions.records.count, window.presentedRecords.count)

            // A nonzero first order is the real lower bound once all history
            // is loaded, even for native readers' high, arbitrary seed.
            let first = UInt64(1) << 52
            let segment = try AgentIngestionSegment(id: "full", source: source, before: "before", after: "after",
                hasOlder: false, hasNewer: false, records: [
                    AgentProjectionRecord(sequence: first, recordID: "first", record: .object([:]))!])
            var complete = AgentIngestionWindow()
            try complete.bootstrap(segment)
            XCTAssertEqual(AgentTranscriptRecordPositions(complete)?.oldest, first)
            XCTAssertNotNil(AgentIngestionWindowSnapshot(complete, epoch: "epoch", liveCursor: nil).positions)
        }
    }

    func testZeroBasedSourcesKeepZeroLowerBoundWithOlderHistory() throws {
        for source in ["jsonl:file", "claude-chain:session", "pi-chain:session", "kimi-history:session", "codex-history:session",
                       "other:codex-appserver:session"] {
            var window = AgentIngestionWindow()
            try window.bootstrap(page(900, source: source))
            XCTAssertTrue(window.hasOlder)
            XCTAssertEqual(try XCTUnwrap(AgentTranscriptRecordPositions(window), source).oldest, 0)
        }
    }

    func testUnmappedRowsUseNearestNeighbourAndExpandedRowsShareRecordPosition() {
        let positions = AgentTranscriptRecordPositions(records: ["a": 10, "b": 50], oldest: 0, newest: 50)
        XCTAssertEqual(positions.resolving(["synthetic", "a", "a", nil, nil, "b", "live-prompt-token"]),
                       [10, 10, 10, 10, 50, 50, 50])
        XCTAssertEqual(positions.resolving([nil, "missing"]), [nil, nil])
        XCTAssertEqual(positions.resolving([]), [])
    }

    func testOlderSnapshotWithoutPositionsDecodes() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(page(900))
        let snapshot = AgentIngestionWindowSnapshot(window, epoch: "epoch", liveCursor: "live")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        json.removeValue(forKey: "positions")
        let decoded = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.positions)
        XCTAssertEqual(decoded.version, snapshot.version)
        XCTAssertEqual(decoded.viewportSegmentIDs, snapshot.viewportSegmentIDs)
    }

    func testPositionEncodingPreservesAll64BitsAndRejectsMalformedDecimal() throws {
        let positions = AgentTranscriptRecordPositions(records: ["large": UInt64.max - 1], oldest: 0, newest: .max)
        let data = try JSONEncoder().encode(positions)
        XCTAssertEqual(try JSONDecoder().decode(AgentTranscriptRecordPositions.self, from: data), positions)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["newest"] as? String, "18446744073709551615")
        for invalid in ["-1", "01", "1.5", "18446744073709551616"] {
            let json: [String: Any] = ["records": [], "oldest": "0", "newest": invalid]
            XCTAssertThrowsError(try JSONDecoder().decode(AgentTranscriptRecordPositions.self, from: JSONSerialization.data(withJSONObject: json)))
        }
    }

    func testPositionWireEntriesAreOrderedByPositionThenID() throws {
        let positions = AgentTranscriptRecordPositions(records: ["z": 42, "a": 42, "last": .max, "first": 0], oldest: 0, newest: .max)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(positions)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try XCTUnwrap(json["records"] as? [[String: String]])
        XCTAssertEqual(entries, [["id": "first", "position": "0"], ["id": "a", "position": "42"],
                                 ["id": "z", "position": "42"], ["id": "last", "position": "18446744073709551615"]])
        XCTAssertEqual(try JSONDecoder().decode(AgentTranscriptRecordPositions.self, from: data), positions)
        let reordered = AgentTranscriptRecordPositions(records: Dictionary(uniqueKeysWithValues:
            [("first", UInt64(0)), ("last", .max), ("a", 42), ("z", 42)]), oldest: 0, newest: .max)
        XCTAssertEqual(try encoder.encode(reordered), data)
    }

    func testPositionByteCountMatchesCompactWireEncoding() throws {
        let encoder = JSONEncoder()
        for records: [String: UInt64] in [[:], ["plain": 0, "café/\\\"\n\t\u{0}": .max, "🌿": 10]] {
            let positions = AgentTranscriptRecordPositions(records: records, oldest: 9, newest: .max)
            let encoded = try encoder.encode(positions)
            XCTAssertEqual(positions.encodedByteCount, encoded.count)
            XCTAssertEqual(try JSONDecoder().decode(AgentTranscriptRecordPositions.self, from: encoded).encodedByteCount, encoded.count)
        }
        var window = AgentIngestionWindow()
        try window.bootstrap(page(900))
        let positions = try XCTUnwrap(AgentTranscriptRecordPositions(window, presented: window.presentedRecords))
        XCTAssertEqual(positions.encodedByteCount, try encoder.encode(positions).count)
    }

    func testPositionWireRejectsDuplicateIDsAndMalformedEntryDecimals() throws {
        func assertCorrupted(_ entries: [[String: String]], file: StaticString = #filePath, line: UInt = #line) throws {
            let json: [String: Any] = ["records": entries, "oldest": "0", "newest": "42"]
            let data = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try JSONDecoder().decode(AgentTranscriptRecordPositions.self, from: data), file: file, line: line) {
                guard case DecodingError.dataCorrupted = $0 else {
                    return XCTFail("Expected dataCorrupted, got \($0)", file: file, line: line)
                }
            }
        }
        try assertCorrupted([["id": "same", "position": "0"], ["id": "same", "position": "1"]])
        for invalid in ["", "-1", "+1", "01", " 1", "1.5", "18446744073709551616"] {
            try assertCorrupted([["id": "record", "position": invalid]])
        }
    }

    func testInterpolationClampsHandlesDegenerateRangesAndPreservesLargeOrderDifferences() {
        func fraction(_ part: Double) -> Double {
            AgentTranscriptScrollPosition.fraction(position: 200, next: 400, rowFraction: part, oldest: 100, newest: 1100)
        }
        XCTAssertEqual(fraction(0), 0.1, accuracy: 1e-12)
        XCTAssertEqual(fraction(0.5), 0.2, accuracy: 1e-12)
        XCTAssertEqual(fraction(1), 0.3, accuracy: 1e-12)
        XCTAssertEqual(fraction(-10), fraction(0))
        XCTAssertEqual(fraction(10), fraction(1))
        XCTAssertEqual(fraction(.nan), fraction(0))
        XCTAssertEqual(AgentTranscriptScrollPosition.fraction(position: 42, next: nil, rowFraction: 0.5, oldest: 42, newest: 42), 0)
        XCTAssertEqual(AgentTranscriptScrollPosition.fraction(position: 42, next: nil, rowFraction: 0, oldest: 42, newest: 42, atLiveTail: true), 1)
        XCTAssertEqual(AgentTranscriptScrollPosition.fraction(position: .max - 8, next: .max - 4, rowFraction: 0.5, oldest: .max - 10, newest: .max), 0.4, accuracy: 1e-12)
        XCTAssertEqual(AgentTranscriptScrollPosition.fraction(position: 1, next: 0, rowFraction: 1, oldest: 2, newest: 10), 0)
    }

    func testPagingAroundTheSameReaderDoesNotChangePlacement() throws {
        // Positions come from the windows themselves, so this fails if they
        // were presentation indices: an older page shifts every index.
        var window = AgentIngestionWindow()
        try window.bootstrap(page(900))
        func place(_ part: Double) throws -> Double {
            let positions = try XCTUnwrap(AgentTranscriptRecordPositions(window))
            let ids = window.presentedRecords.map(\.recordID)
            let resolved = positions.resolving(ids)
            let reader = try XCTUnwrap(ids.firstIndex(of: "r950"))
            return AgentTranscriptScrollPosition.fraction(position: try XCTUnwrap(resolved[reader]), next: resolved[reader + 1],
                rowFraction: part, oldest: positions.oldest, newest: positions.newest)
        }
        let before = try stride(from: 0.0, through: 1.0, by: 0.25).map(place)
        try window.navigate(page(800), direction: .before, from: window.before!, expectedVersion: window.version,
                            pinnedRecordID: window.records.first?.recordID)
        XCTAssertEqual(window.presentedRecords.first?.recordID, "r800")
        XCTAssertEqual(try stride(from: 0.0, through: 1.0, by: 0.25).map(place), before)
        // r950 is order 95 000 of 0…99 900 (the first page has older history).
        XCTAssertEqual(before[0], 95_000.0 / 99_900.0, accuracy: 1e-12)
    }

    func testTailApproachIsContinuousAndUnchangedBeyondFinalViewport() {
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: 1000, viewportHeight: 500), 0.8)
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: 500, viewportHeight: 500), 0.8)
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: 250, viewportHeight: 500), 0.9)
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: 0, viewportHeight: 500), 1)
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: -20, viewportHeight: 500), 1)
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: 0, viewportHeight: 0), 0.8)
        XCTAssertEqual(AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: .nan, viewportHeight: 500), 0.8)
        let before = AgentTranscriptScrollPosition.includingTail(0.8, distanceToTail: 1, viewportHeight: 500)
        XCTAssertLessThan(1 - before, 0.001)
    }

    func testThumbNeverMovesAgainstTheReaderAndCatchesUpAtABoundedRate() {
        typealias P = AgentTranscriptScrollPosition
        // A reveal names the row above for two frames while the reader moves
        // toward older rows (direction -1): the dip is bounded, the return
        // against the motion is held, and the reader's motion then resumes it.
        var shown = 0.50
        let slope = 0.0001
        shown = P.follow(shown: shown, target: 0.45, direction: -1, motion: -10, slope: slope)
        XCTAssertEqual(shown, 0.50 - (10 * slope + 0.0015), accuracy: 1e-12)
        let dipped = shown
        shown = P.follow(shown: shown, target: 0.499, direction: -1, motion: -10, slope: slope)
        XCTAssertEqual(shown, dipped, "a target behind the reader's direction is held, not jumped back to")
        shown = P.follow(shown: shown, target: dipped - 0.0005, direction: -1, motion: -10, slope: slope)
        XCTAssertEqual(shown, dipped - 0.0005, accuracy: 1e-12, "within the motion's allowance the thumb follows exactly")
        // Toward newer rows the same rules mirror.
        XCTAssertEqual(P.follow(shown: 0.3, target: 0.29, direction: 1, motion: 5, slope: slope), 0.3)
        XCTAssertEqual(P.follow(shown: 0.3, target: 0.9, direction: 1, motion: 5, slope: slope), 0.3 + 5 * slope + 0.0015, accuracy: 1e-12)
        // Without a direction the thumb drifts by at most the catch-up.
        XCTAssertEqual(P.follow(shown: 0.3, target: 0.2, direction: 0, motion: 0, slope: slope), 0.3 - 0.0015, accuracy: 1e-12)
        XCTAssertEqual(P.follow(shown: 0.3, target: 0.3001, direction: 0, motion: 0, slope: slope), 0.3001, accuracy: 1e-12)
        // Degenerate inputs never produce a non-finite thumb.
        XCTAssertEqual(P.follow(shown: .nan, target: 0.4, direction: 1, motion: 3, slope: slope), 0.4)
        XCTAssertEqual(P.follow(shown: 0.4, target: .nan, direction: 1, motion: 3, slope: slope), 0.4)
        XCTAssertEqual(P.follow(shown: 0.4, target: 0.6, direction: 1, motion: 3, slope: .infinity), 0.4 + 0.0015, accuracy: 1e-12)
    }
}
