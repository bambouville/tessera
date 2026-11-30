import XCTest
@testable import TesseraAgentCore

final class AgentTranscriptReplacementTests: XCTestCase {
    // Literal twin: android/feature-agent-center/src/test/kotlin/com/bambouville/tessera/feature/agentcenter/AgentTranscriptReplacementTest.kt.
    // name|old lower|old upper|budget|old:new overlap orders|lane,first,last,older,newer,head,step;...
    private let cases = """
    bottom_removed|20|39|3|30:30|bootstrap,30,35,true,false,true,before;before,20,29,true,true,true,release
    top_removed|20|39|3|39:39|bootstrap,30,39,true,false,true,before;before,21,29,true,true,true,before;before,10,19,true,true,true,release
    both_removed|20|39|3|30:30|bootstrap,30,35,true,false,true,before;before,21,29,true,true,true,before;before,10,19,true,true,true,release
    range_larger_than_window|0|99|2|99:99|bootstrap,90,99,true,false,true,before;before,80,89,true,true,true,release
    single_segment_budget|0|99|1|99:99|bootstrap,90,99,true,false,true,release
    conversation_shorter|20|39|3|none|bootstrap,0,9,false,false,true,release
    missing_first_is_bounded|0|99|2|99:99|bootstrap,90,99,true,false,true,before;before,81,89,true,true,true,release
    rebased_with_overlap|1200|1499|4|1499:1000|bootstrap,901,1000,true,false,true,before;before,801,900,true,true,true,before;before,701,800,true,true,true,release
    rebased_without_overlap|1200|1499|3|none|bootstrap,901,1000,true,false,true,before;before,801,900,true,true,true,before;before,701,800,true,true,true,release
    rewind|500|599|3|none|bootstrap,90,99,true,false,true,before;before,80,89,true,true,true,before;before,70,79,true,true,true,release
    stable|200|499|4|499:499|bootstrap,400,499,true,false,true,before;before,300,399,true,true,true,before;before,200,299,true,true,true,release
    unknown_identity|20|49|4|none|bootstrap,40,49,true,false,true,before;before,30,39,true,true,true,before;before,20,29,true,true,true,release
    empty_rebased|500|599|2|none|bootstrap,-,-,true,false,true,before;before,70,79,true,true,true,release
    """

    func testLiteralPolicyTableAgainstRealBoundedWindow() throws {
        for line in cases.split(separator: "\n") {
            let fields = line.split(separator: "|").map(String.init)
            let name = fields[0], budget = Int(fields[3])!
            var policy = AgentTranscriptReplacement(source: "same", first: UInt64(fields[1])!, last: UInt64(fields[2])!,
                pageBudget: budget, firstRecordID: "old-first")
            let overlap = fields[4].split(separator: ":").compactMap { UInt64($0) }
            let previous = overlap.count == 2 ? ["anchor": overlap[0]] : [:]
            var window = AgentIngestionWindow(capacity: .init(segments: budget, records: budget * 100, bytes: budget * 262_144))
            for (index, raw) in fields[5].split(separator: ";").enumerated() {
                let input = raw.split(separator: ",").map(String.init)
                let lane = AgentIngestionWindowTransaction.Lane(rawValue: input[0])!
                let first = UInt64(input[1]), last = UInt64(input[2])
                let orders: [UInt64] = first.flatMap { first in last.map { Array(first...$0) } } ?? []
                let id = "s\(index)"
                let segment = try AgentIngestionSegment(id: id, source: "same", before: "b\(index)", after: "a\(index)",
                    hasOlder: input[3] == "true", hasNewer: lane == .bootstrap ? false : input[4] == "true",
                    records: orders.map { .init(sequence: $0,
                        recordID: overlap.count == 2 && $0 == overlap[1] ? "anchor" : $0 == policy.first ? "old-first" : "new-\($0)",
                        record: .object(["type": .string("assistant")]))! })
                switch lane {
                case .bootstrap: try window.bootstrap(segment)
                case .before:
                    try window.navigate(segment, direction: .before,
                        from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
                default: XCTFail(name)
                }
                let snapshot = AgentIngestionWindowSnapshot(window, epoch: "epoch", liveCursor: "live", transition: lane)
                XCTAssertEqual(snapshot.hasOlder, input[3] == "true", name)
                XCTAssertEqual(snapshot.atLiveHead, input[5] == "true", name)
                XCTAssertEqual(snapshot.hasNewer, input[5] != "true" && input[4] == "true", name)
                policy.observe(source: "same", lane: lane.rawValue, segment: id, first: first, last: last,
                    retained: snapshot.viewportSegmentIDs, hasOlder: snapshot.hasOlder, hasNewer: snapshot.hasNewer, atLiveHead: snapshot.atLiveHead,
                    orderSpace: .between(previous: previous, incoming: segment.records), recordIDs: segment.records.map(\.recordID))
                XCTAssertEqual(policy.step.rawValue, input[6], name)
                XCTAssertLessThanOrEqual(policy.pages, budget, name)
            }
            XCTAssertEqual(policy.step, .release, name)
            // An ended owner cannot start reading again.
            policy.observe(source: "same", lane: "before", segment: "late", first: 0, last: 1,
                retained: ["late"], hasOlder: false, hasNewer: true, atLiveHead: false)
            XCTAssertEqual(policy.step, .release, name)
        }
    }

    private func segment(_ start: Int, id: String) throws -> AgentIngestionSegment {
        try .init(id: id, source: "same", before: "b-\(id)", after: "a-\(id)", hasOlder: start > 0,
            hasNewer: false, records: (start..<(start + 10)).map {
                .init(sequence: UInt64($0), recordID: "r\($0)", record: .object(["type": .string("assistant")]))!
            })
    }

    private func page(_ segment: AgentIngestionSegment, lane: AgentIngestionWindowTransaction.Lane,
                      window: AgentIngestionWindow) throws -> AgentProjectionPage {
        let transaction = try AgentIngestionWindowTransaction(lane: lane, version: window.version, segmentID: segment.id,
            before: segment.before, after: segment.after, hasOlder: segment.hasOlder, hasNewer: segment.hasNewer)
        return AgentProjectionPage(sourceIdentity: "same", records: segment.records, cursor: segment.before,
            hasMore: segment.hasOlder, ingestion: .init(epoch: "epoch", requestID: "tx\(window.version)",
                operation: lane == .bootstrap ? .bootstrap : lane == .before ? .history : .updates,
                liveCursor: lane == .before ? nil : "live", window: transaction)!)!
    }

    func testInterruptedBootstrapKeepsPositionsWithRowsBefore() throws {
        var window = AgentIngestionWindow()
        let old = try segment(10, id: "old")
        try window.bootstrap(old)
        var presented = AgentTranscriptPositions()
        presented.observe(try page(old, lane: .bootstrap, window: window), window: .init(window, epoch: "epoch", liveCursor: "live"))
        var staged = presented
        let next = try segment(30, id: "next")
        window = AgentIngestionWindow()
        try window.bootstrap(next)
        staged.observe(try page(next, lane: .bootstrap, window: window), window: .init(window, epoch: "epoch", liveCursor: "live"))
        XCTAssertEqual(presented.position(of: "r10"), 10)
        XCTAssertEqual(presented.position(of: "r19"), 19)
        XCTAssertNil(staged.position(of: "r10"))
        XCTAssertEqual(staged.position(of: "r39"), 39)
    }

    func testPositionIndexKeepsPresentedBridgeAfterHeadRoll() throws {
        var window = AgentIngestionWindow()
        var positions = AgentTranscriptPositions()
        let head = try segment(10, id: "head")
        try window.bootstrap(head)
        positions.observe(try page(head, lane: .bootstrap, window: window), window: .init(window, epoch: "epoch", liveCursor: "live"))
        let older = try segment(0, id: "older")
        try window.navigate(older, direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        positions.observe(try page(older, lane: .before, window: window), window: .init(window, epoch: "epoch", liveCursor: "live"))
        for start in [15, 21] {
            let next = try segment(start, id: "head-\(start)")
            try window.replaceHead(next, expectedVersion: window.version, pinnedRecordID: nil)
            positions.observe(try page(next, lane: .head, window: window), window: .init(window, epoch: "epoch", liveCursor: "live"))
        }
        XCTAssertTrue(window.bridgesToHead)
        XCTAssertEqual(window.bridge.map(\.sequence), [20])
        XCTAssertEqual(positions.position(of: "r20"), 20)
        XCTAssertEqual(positions.position(of: "r30"), 30)
    }

    func testOrderSpaceUsesAllOverlapsAndCheckedArithmetic() {
        func records(_ values: [(String, UInt64)]) -> [AgentProjectionRecord] {
            values.map { .init(sequence: $0.1, recordID: $0.0, record: .object(["type": .string("assistant")]))! }
        }
        XCTAssertEqual(AgentTranscriptOrderSpace.between(previous: ["a": 500, "b": 600],
            incoming: records([("a", 1), ("b", 2)])), .unknown)
        let down = AgentTranscriptOrderSpace.between(previous: ["a": UInt64.max], incoming: records([("a", 0)]))
        XCTAssertEqual(down.translate(UInt64.max), 0)
        XCTAssertNil(down.translate(UInt64.max - 1))
        let up = AgentTranscriptOrderSpace.between(previous: ["a": 0], incoming: records([("a", UInt64.max)]))
        XCTAssertEqual(up.translate(0), UInt64.max)
        XCTAssertNil(up.translate(1))
        XCTAssertEqual(AgentTranscriptOrderSpace.between(previous: ["a": 1], incoming: []), .unknown)
    }

    func testSourceChangeReleases() throws {
        var policy = AgentTranscriptReplacement(source: "old", first: 1, last: 2, pageBudget: 2)
        policy.observe(source: "new", lane: "bootstrap", segment: "s", first: 1, last: 2,
            retained: ["s"], hasOlder: true, hasNewer: false, atLiveHead: true)
        XCTAssertEqual(policy.step, .release)
        XCTAssertEqual(AgentTranscriptReplacement.deadlineMilliseconds, 8_000)
    }
}
