import XCTest
@testable import TesseraAgentCore

final class AgentEditRecordTimeTests: XCTestCase {
    func testCodableRoundTripAndLegacyDecode() throws {
        let edit = AgentEditRecord(id: "edit", path: "/a", diff: "+new", editedAt: Date(timeIntervalSince1970: 1_700_000_000.125))
        XCTAssertEqual(try JSONDecoder().decode(AgentEditRecord.self, from: JSONEncoder().encode(edit)), edit)
        let legacy = try JSONDecoder().decode(AgentEditRecord.self, from: Data(#"{"id":"edit","path":"/a","diff":"+new"}"#.utf8))
        XCTAssertNil(legacy.editedAt)
        XCTAssertEqual(legacy, AgentEditRecord(id: "edit", path: "/a", diff: "+new"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        XCTAssertNil(json["editedAt"])
    }

    func testProviderEditsRetainSourceTimeInBothTranscriptAndChangeList() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000.125)
        let records: [(AgentProviderID, [String: AgentJSONValue])] = [
            (.codex, ["type": .string("edit"), "path": .string("/a"), "diff": .string("+new")]),
            (.claude, ["type": .string("assistant"), "blocks": .array([
                .object(["type": .string("tool_call"), "name": .string("Write"), "preview": .string(#"{"file_path":"/a","content":"new"}"#)]),
            ])]),
        ]
        for (provider, var object) in records {
            object["timestamp"] = .string("2023-11-14T22:13:20.125Z")
            let id = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "edits")!
            let runtime = AgentCenterRuntime()
            await runtime.register(.init(id: id, providerName: "Agent", availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: true)))
            _ = await runtime.apply(page: AgentProjectionPage(sourceIdentity: "fixture", records: [.init(sequence: 1, recordID: "edit", record: .object(object))!], cursor: nil, hasMore: false)!, to: id)
            let snapshot = await runtime.snapshot(for: id)
            XCTAssertEqual(snapshot?.changes.edits.first?.editedAt, date, provider.rawValue)
            XCTAssertEqual(snapshot?.messages.first?.displayTime, date, provider.rawValue)
        }
    }
}
