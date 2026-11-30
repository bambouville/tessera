import Foundation
import XCTest
@testable import TesseraCoreABI
@testable import TesseraAgentCore

/// Android reaches the attention pipeline only through this ABI, so its exact
/// command sequences are exercised here.
final class AgentAttentionABITests: XCTestCase {
    private let hostID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func thread() -> AgentThreadID {
        AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "provider-session")!
    }

    private func binding(generation: UInt64) -> AgentTerminalBinding {
        AgentTerminalBinding(liveSessionID: sessionID, carrierGeneration: generation,
            incarnation: AgentIncarnationToken("incarnation-\(generation)")!, transport: .sshTmux, tmuxSession: "work",
            windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send, .tmux])
    }

    private func token(_ runtime: AgentABIRuntime, _ id: AgentThreadID, _ binding: AgentTerminalBinding) -> UUID {
        runtime.registerPlatformBinding(threadID: id, hostID: hostID, binding: binding,
            sourceIdentity: "android:\(binding.carrierGeneration):%2", processIDs: [42])!
    }

    private func retainedStop(_ id: AgentThreadID) -> AgentLifecycleEnvelope {
        // Android stamps each delivered frame with a new arrival sequence;
        // the retained hook payload keeps its own source time.
        AgentLifecycleEnvelope(version: 9, providerID: .codex, event: .stop, status: .finished,
            providerSessionID: id.providerSessionID, agentPID: 42, transcriptRef: "b3BhcXVl",
            eventSequence: UInt64.random(in: 1...1_000_000), sourceTimestampNanoseconds: 1_788_703_213_997_213_000)!
    }

    /// `teardownEndpointOwners` unbinds; the reconnected endpoint replays the
    /// pane's retained Stop through a fresh bind.
    func testUnbindThenReplayedStopRelistsTheThreadAndCompletionReadNeedsNoRecord() async throws {
        let capture = AttentionEventCapture()
        let runtime = AgentABIRuntime { capture.receive($0) }
        let id = thread()
        let first = token(runtime, id, binding(generation: 1))
        runtime.submit(try AgentABICommand(kind: .bind, threadID: id, bindingToken: first).encoded())
        runtime.submit(try AgentABICommand(kind: .lifecycle, threadID: id, bindingToken: first, lifecycle: retainedStop(id)).encoded())
        try await capture.wait(until: { $0.contains { $0.kind == .lifecycleAccepted } })
        runtime.submit(try AgentABICommand(kind: .unbind, threadID: id).encoded())
        try await capture.wait(until: { $0.last?.kind == .listSnapshot && $0.last?.list?.threads.isEmpty == true })
        let second = token(runtime, id, binding(generation: 2))
        runtime.submit(try AgentABICommand(kind: .bind, threadID: id, bindingToken: second).encoded())
        runtime.submit(try AgentABICommand(kind: .lifecycle, threadID: id, bindingToken: second, lifecycle: retainedStop(id)).encoded())
        try await capture.wait(until: { $0.filter { $0.kind == .lifecycleAccepted }.count == 2 })

        let relisted = try XCTUnwrap(capture.events.last { $0.kind == .listSnapshot }?.list)
        XCTAssertEqual(relisted.threads.map(\.id), [id], "the reconnected agent is listed again")
        XCTAssertEqual(relisted.threads.first?.attention, .unreadCompletion)
        let finished = try XCTUnwrap(capture.events.last { $0.kind == .lifecycleAccepted }?.thread)
        XCTAssertTrue(finished.messages.isEmpty)
        let epoch = try XCTUnwrap(finished.attentionEpoch)
        XCTAssertEqual(epoch, 1, "a replayed finish is not a new alert")
        XCTAssertNotNil(finished.unreadCompletionKey)

        let before = capture.events.count
        runtime.submit(try AgentABICommand(kind: .acknowledgeCompletion, threadID: id, attentionEpoch: epoch + 1).encoded())
        runtime.submit(try AgentABICommand(kind: .acknowledgeCompletion, threadID: id, attentionEpoch: epoch).encoded())
        try await capture.wait(until: { $0.count >= before + 2 })
        let read = try XCTUnwrap(capture.events[before...].first { $0.kind == .threadSnapshot }?.thread)
        XCTAssertEqual(read.summary.attention, AgentAttention.none)
        XCTAssertEqual(read.summary.status, .idle)
        XCTAssertNil(read.unreadCompletionKey)
        XCTAssertEqual(read.acknowledgedCompletionKey, finished.unreadCompletionKey)
        XCTAssertEqual(capture.events[before...].map(\.kind), [.threadSnapshot, .listSnapshot],
                       "a stale epoch emits nothing; the read emits one snapshot and the list")
        runtime.destroy()
    }

    /// The stored read state Android forwards in `configure` keeps a
    /// relaunched runtime from resurrecting the retained Stop.
    func testConfiguredAcknowledgementKeepsAReplayedStopRead() async throws {
        let capture = AttentionEventCapture()
        let runtime = AgentABIRuntime { capture.receive($0) }
        let id = thread()
        let key = AgentCenterRuntime.completionKey(retainedStop(id))
        let metadata = AgentThreadMetadata(threadID: id, lastReadRecordID: nil, acknowledgedCompletionKey: key)
        runtime.submit(try AgentABICommand(kind: .configure, metadata: [metadata]).encoded())
        let bound = token(runtime, id, binding(generation: 1))
        runtime.submit(try AgentABICommand(kind: .bind, threadID: id, bindingToken: bound).encoded())
        runtime.submit(try AgentABICommand(kind: .lifecycle, threadID: id, bindingToken: bound, lifecycle: retainedStop(id)).encoded())
        try await capture.wait(until: { $0.contains { $0.kind == .lifecycleAccepted } })
        let replayed = try XCTUnwrap(capture.events.last { $0.kind == .lifecycleAccepted }?.thread)
        XCTAssertEqual(replayed.summary.attention, AgentAttention.none)
        XCTAssertEqual(replayed.summary.status, .idle)
        runtime.destroy()
    }

    func testReasonSurvivesBoundedABIEncodingAndLegacySnapshot() throws {
        let fixtureURL = try XCTUnwrap(Bundle.module.url(forResource: "agent-attention-reasons-v1", withExtension: "json"))
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [[String: Any]])
        for entry in cases {
            let data = try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["event"]))
            let attention = try JSONDecoder().decode(AgentAttentionEvent.self, from: data)
            XCTAssertEqual(attention.reason.rawValue, entry["expectedReason"] as? String)
            XCTAssertEqual(try JSONDecoder().decode(AgentAttentionEvent.self, from: JSONEncoder().encode(attention)), attention)
        }
        let id = thread()
        for reason in AgentAttentionReason.allCases {
            let snapshot = AgentThreadSnapshot(summary: .init(id: id, providerName: "Codex",
                availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: false)), messages: [],
                cursor: nil, hasMore: false, binding: nil, attentionReason: reason)
            let event = AgentABIEvent(kind: .threadSnapshot, generation: 1, thread: snapshot)
            let bytes = try XCTUnwrap(event.boundedEncodedForABI().data)
            XCTAssertEqual(try JSONDecoder().decode(AgentABIEvent.self, from: bytes).thread?.attentionReason, reason)
            var old = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var thread = try XCTUnwrap(old["thread"] as? [String: Any])
            thread.removeValue(forKey: "attentionReason")
            old["thread"] = thread
            XCTAssertNil(try JSONDecoder().decode(AgentABIEvent.self,
                from: JSONSerialization.data(withJSONObject: old)).thread?.attentionReason)
        }
    }

    func testAcknowledgeCompletionCommandShape() throws {
        let id = thread()
        let valid = AgentABICommand(kind: .acknowledgeCompletion, threadID: id, attentionEpoch: 3)
        XCTAssertEqual(try AgentABICommand.decode(valid.encoded()).attentionEpoch, 3)
        let lifecycle = AgentABICommand(kind: .lifecycle, threadID: id, bindingToken: UUID(), lifecycle: retainedStop(id))
        XCTAssertEqual(try AgentABICommand.decode(lifecycle.encoded()).lifecycle?.sourceTimestampNanoseconds,
                       1_788_703_213_997_213_000, "a Swift round trip keeps the retained-hook identity")
        for invalid in [
            AgentABICommand(kind: .acknowledgeCompletion, threadID: id),
            AgentABICommand(kind: .acknowledgeCompletion, attentionEpoch: 3),
            AgentABICommand(kind: .acknowledgeCompletion, threadID: id, recordID: "r", attentionEpoch: 3),
            AgentABICommand(kind: .acknowledge, threadID: id, recordID: "r", attentionEpoch: 3),
        ] {
            XCTAssertThrowsError(try invalid.encoded(), "\(invalid.kind)")
        }
        // Android spells the command as raw JSON.
        let raw = #"{"v":1,"kind":"acknowledgeCompletion","threadID":{"hostID":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","providerID":{"rawValue":"codex"},"providerSessionID":"provider-session"},"attentionEpoch":2}"#
        XCTAssertEqual(try AgentABICommand.decode(Data(raw.utf8)).attentionEpoch, 2)
    }
}

private final class AttentionEventCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AgentABIEvent] = []

    var events: [AgentABIEvent] { lock.withLock { storage } }

    func receive(_ data: Data) {
        guard let event = try? JSONDecoder().decode(AgentABIEvent.self, from: data) else { return }
        lock.withLock { storage.append(event) }
    }

    func wait(until predicate: ([AgentABIEvent]) -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(events) {
            guard Date() < deadline else {
                XCTFail("timed out; events: \(events.map(\.kind)) codes: \(events.compactMap(\.code))")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}


final class PaneThreadChipABITests: XCTestCase {
    func testGoldenJSONIncludesUrgencyColourAndOrderedStaticStatusMarks() throws {
        let states: [(String?, String, String?, String?)] = [
            ("working", "UserPromptSubmit", "working", "green"),
            ("finished", "Stop", "finished", "green"), ("idle", "SessionStart", "idle", "neutral"),
            ("waitingForInput", "PermissionRequest", "needsYou", "amber"),
            ("unavailable", "StopFailure", "failed", "red"), (nil, "", nil, nil)
        ]
        for (status, event, expectedState, ownTone) in states {
            for (waiting, failed, finished) in [(1, 2, 3), (0, 2, 3), (0, 0, 3), (0, 0, 0)] {
                for reduced in [false, true] {
                    let input = PaneThreadChip.Input(status: status, lifecycleEvents: [event],
                        waiting: waiting, failed: failed, finished: finished, reduceMotion: reduced)
                    let bytes = [UInt8](try JSONEncoder().encode(input))
                    let output = bytes.withUnsafeBufferPointer { buffer -> [UInt8] in
                        let size = tesseraPaneThreadChipProject(inputBytes: buffer.baseAddress, inputCount: buffer.count,
                            outputBytes: nil, outputCapacity: 0)
                        XCTAssertGreaterThan(size, 0)
                        var result = [UInt8](repeating: 0, count: max(0, Int(size)))
                        result.withUnsafeMutableBufferPointer {
                            XCTAssertEqual(tesseraPaneThreadChipProject(inputBytes: buffer.baseAddress, inputCount: buffer.count,
                                outputBytes: $0.baseAddress, outputCapacity: $0.count), size)
                        }
                        return result
                    }
                    let expectedTone = waiting > 0 || ownTone == "amber" ? "amber"
                        : failed > 0 || ownTone == "red" ? "red" : finished > 0 ? "green" : ownTone
                    let counts: [[String: Any]] = [("waiting", waiting, "amber"), ("failed", failed, "red"), ("finished", finished, "green")]
                        .filter { $0.1 > 0 }.map { ["kind": $0.0, "count": $0.1, "tone": $0.2] }
                    var expected: [String: Any] = ["waiting": waiting, "failed": failed, "finished": finished,
                        "route": counts.isEmpty ? expectedState == nil ? "none" : "thread" : "list",
                        "breathes": expectedState == "working" && !reduced,
                        "workingMark": expectedState == "working" && reduced, "countGlyphs": counts]
                    if let expectedState { expected["state"] = expectedState }
                    if let expectedTone { expected["glyphTone"] = expectedTone }
                    XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(output)) as? NSDictionary, expected as NSDictionary)
                }
            }
        }
    }

    func testPaneChipJSONFixturesMatchCoreAndRejectBadBuffers() throws {
        let retainedResults = ["Stop", "StopFailure"].flatMap { event in
            ["blocked", "working", nil].map { program in
                PaneThreadChip.Input(status: event == "Stop" ? "idle" : "unavailable",
                    lifecycleEvents: [event], programState: program,
                    ownTone: program == "blocked" ? "waiting" : nil, waiting: 2, failed: 2, finished: 2)
            }
        }
        for input in retainedResults + [PaneThreadChip.Input(), .init(status: "working"),
                      .init(status: "idle", lifecycleEvents: ["Stop"]),
                      .init(status: "unavailable", lifecycleEvents: ["StopFailure"]),
                      .init(status: "working", waiting: 1, reduceMotion: true),
                      .init(status: "working", agentWaiting: 0, waiting: 1),
                      .init(status: "working", failed: 1), .init(status: "finished", failed: 1),
                      .init(failed: 1), .init(finished: 1), .init(status: "working", finished: 1),
                      .init(status: "working", ownTone: "waiting", agentWaiting: 1, waiting: 2),
                      .init(status: "working", ownTone: "waiting", agentWaiting: 1, waiting: 2, compact: true),
                      .init(status: "idle", attention: "unreadCompletion", ownTone: "finished", finished: 1),
                      .init(status: "idle", programState: "error", compact: true)] {
            let bytes = [UInt8](try JSONEncoder().encode(input))
            try bytes.withUnsafeBufferPointer { buffer in
                let count = tesseraPaneThreadChipProject(inputBytes: buffer.baseAddress, inputCount: buffer.count,
                    outputBytes: nil, outputCapacity: 0)
                XCTAssertGreaterThan(count, 0)
                var result = [UInt8](repeating: 0, count: Int(count))
                let copied = result.withUnsafeMutableBufferPointer {
                    tesseraPaneThreadChipProject(inputBytes: buffer.baseAddress, inputCount: buffer.count,
                        outputBytes: $0.baseAddress, outputCapacity: $0.count)
                }
                XCTAssertEqual(copied, count)
                XCTAssertEqual(try JSONDecoder().decode(PaneThreadChip.Presentation.self, from: Data(result)), PaneThreadChip.project(input))
                XCTAssertEqual(result.withUnsafeMutableBufferPointer {
                    tesseraPaneThreadChipProject(inputBytes: buffer.baseAddress, inputCount: buffer.count,
                        outputBytes: $0.baseAddress, outputCapacity: 1)
                }, -1)
            }
        }
        XCTAssertEqual(tesseraPaneThreadChipProject(inputBytes: nil, inputCount: 1, outputBytes: nil, outputCapacity: 0), -1)
        let malformed = Array("{}".utf8)
        XCTAssertEqual(malformed.withUnsafeBufferPointer {
            tesseraPaneThreadChipProject(inputBytes: $0.baseAddress, inputCount: $0.count, outputBytes: nil, outputCapacity: 0)
        }, -1)
    }
}
