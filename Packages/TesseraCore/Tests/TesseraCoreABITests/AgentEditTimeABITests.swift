import XCTest
import TesseraAgentCore
@testable import TesseraCoreABI

final class AgentEditTimeABITests: XCTestCase {
    func testChangeListTimeUsesTheSameReferenceDateEncodingAsMessages() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000.125)
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "edits")!
        let snapshot = AgentThreadSnapshot(
            summary: .init(id: id, providerName: "Claude", availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: true)),
            messages: [.init(recordID: "edit", role: .assistant, displayTime: date, blocks: [.edit(path: "/a", diff: "+new")])],
            changes: .init(edits: [.init(id: "edit", path: "/a", diff: "+new", editedAt: date), .init(id: "legacy", path: "/b")]),
            cursor: nil, hasMore: false, binding: nil
        )
        let event = AgentABIEvent(kind: .threadSnapshot, generation: 1, thread: snapshot)
        let data = try event.encoded()
        XCTAssertEqual(try JSONDecoder().decode(AgentABIEvent.self, from: data), event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let thread = try XCTUnwrap(json["thread"] as? [String: Any])
        let messages = try XCTUnwrap(thread["messages"] as? [[String: Any]])
        let changes = try XCTUnwrap(thread["changes"] as? [String: Any])
        let edits = try XCTUnwrap(changes["edits"] as? [[String: Any]])
        XCTAssertEqual(edits[0]["editedAt"] as? Double, date.timeIntervalSinceReferenceDate)
        XCTAssertEqual(edits[0]["editedAt"] as? Double, messages[0]["displayTime"] as? Double)
        XCTAssertNil(edits[1]["editedAt"])
    }
}
