import XCTest
import TesseraAgentCore
@testable import TesseraCoreABI

final class AgentTranscriptPositionABITests: XCTestCase {
    func testThreadSnapshotABIContainsPresentedOrderKeysAsDecimalStrings() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "positions")!
        await runtime.register(.init(id: id, providerName: "Codex", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let order = UInt64.max - 100
        let record = AgentProjectionRecord(sequence: order, recordID: "answer", record: .object([
            "type": .string("assistant"), "text": .string("answer")]))!
        let window = try AgentIngestionWindowTransaction(lane: .bootstrap, version: 1,
            segmentID: "segment", before: "before", after: "after", hasOlder: true)
        let page = AgentProjectionPage(sourceIdentity: "jsonl:source", from: nil, records: [record], cursor: "before",
            hasMore: true, ingestion: .init(epoch: "epoch", requestID: "request", operation: .bootstrap,
                                          liveCursor: "live", window: window)!)!
        _ = await runtime.apply(page: page, to: id)
        let captured = await runtime.snapshot(for: id)
        let snapshot = try XCTUnwrap(captured)
        let repeated = await runtime.snapshot(for: id)
        XCTAssertEqual(snapshot.messages, repeated?.messages)
        XCTAssertEqual(snapshot.ingestionWindow?.positions, repeated?.ingestionWindow?.positions)
        XCTAssertEqual(snapshot.ingestionWindow?.positions?.records["answer"], order)
        let event = AgentABIEvent(kind: .threadSnapshot, generation: 1, thread: snapshot)
        let data = try event.encoded()
        XCTAssertEqual(try JSONDecoder().decode(AgentABIEvent.self, from: data), event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let thread = try XCTUnwrap(json["thread"] as? [String: Any])
        let encodedWindow = try XCTUnwrap(thread["ingestionWindow"] as? [String: Any])
        let positions = try XCTUnwrap(encodedWindow["positions"] as? [String: Any])
        XCTAssertEqual(positions["records"] as? [[String: String]], [["id": "answer", "position": String(order)]])
        XCTAssertEqual(positions["newest"] as? String, String(order))
        XCTAssertEqual(positions["oldest"] as? String, "0")
    }

    func testRecordPositionBytesParticipateInWindowAdmissionBeforeABIBounding() async throws {
        let runtime = AgentCenterRuntime(presentationLimitBytes: 100_000)
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "long-ids")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        func page(_ count: Int, source: String = "jsonl:source") throws -> AgentProjectionPage {
            let records = (0..<count).map { index in
                AgentProjectionRecord(sequence: UInt64(index), recordID: "\(index)-" + String(repeating: "r", count: 480),
                    record: .object(["type": .string("metadata")]))!
            }
            let window = try AgentIngestionWindowTransaction(lane: .bootstrap, version: 1,
                segmentID: "segment", before: "before", after: "after", hasOlder: true)
            return AgentProjectionPage(sourceIdentity: source, from: nil, records: records, cursor: "before", hasMore: true,
                ingestion: .init(epoch: "epoch", requestID: "request\(count)", operation: .bootstrap,
                                  liveCursor: "live", window: window)!)!
        }
        let tooLarge = await runtime.apply(page: try page(100), to: id)
        XCTAssertEqual(tooLarge, .capacityExceeded, "metadata-only records still carry the position map in the ABI")
        let admitted = await runtime.apply(page: try page(10), to: id)
        XCTAssertTrue(admitted.accepted)
        let snapshot = await runtime.snapshot(for: id)
        let event = AgentABIEvent(kind: .threadSnapshot, generation: 1, thread: snapshot)
        let bounded = event.boundedEncodedForABI()
        let data = try XCTUnwrap(bounded.data)
        func checkObjectKeys(_ value: Any) {
            if let object = value as? [String: Any] {
                for (key, child) in object {
                    // Android's SharedAgentEventDecoder refuses object keys
                    // over 256 characters, even though record IDs allow 512 bytes.
                    XCTAssertLessThanOrEqual(key.count, 256)
                    checkObjectKeys(child)
                }
            } else if let array = value as? [Any] {
                array.forEach(checkObjectKeys)
            }
        }
        checkObjectKeys(try JSONSerialization.jsonObject(with: data))
        // Bounding drops `turns` by design (Android groups messages itself);
        // the window and its positions must cross unchanged.
        XCTAssertEqual(bounded.event.thread?.ingestionWindow, snapshot?.ingestionWindow)
        XCTAssertEqual(bounded.event.thread?.messages, snapshot?.messages)
        XCTAssertEqual(snapshot?.ingestionWindow?.positions?.records.count, 10)

        // Without a native history lower bound, no position payload is charged
        // or published: the same long-ID page fits this presentation budget.
        for source in ["codex-appserver:session", "opencode-sqlite:session"] {
            let native = AgentCenterRuntime(presentationLimitBytes: 100_000)
            await native.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
                status: true, actions: false, spawn: false, fork: false, search: false)))
            let applied = await native.apply(page: try page(100, source: source), to: id)
            XCTAssertTrue(applied.accepted, source)
            let nativeSnapshot = await native.snapshot(for: id)
            let nativeWindow = try XCTUnwrap(nativeSnapshot?.ingestionWindow)
            XCTAssertTrue(nativeWindow.hasOlder)
            XCTAssertNil(nativeWindow.positions)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(nativeWindow)) as? [String: Any])
            XCTAssertNil(json["positions"])
        }
    }
}
