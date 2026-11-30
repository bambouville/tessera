import Foundation
import XCTest
@testable import TesseraAgentCore

final class AgentIngestionWindowTests: XCTestCase {
    private func titleRuntime(_ provider: AgentProviderID = .codex) async -> (AgentCenterRuntime, AgentThreadID) {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "window-title")!
        await runtime.register(.init(id: id, providerName: "Agent", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        return (runtime, id)
    }

    private func titleSegment(_ sequence: UInt64, text: String, source: String = "source",
                              older: Bool = true, role: String = "user") throws -> AgentIngestionSegment {
        try AgentIngestionSegment(id: "segment-\(sequence)", source: source, before: "before-\(sequence)",
            after: "after-\(sequence)", hasOlder: older, hasNewer: false, records: [
                AgentProjectionRecord(sequence: sequence, recordID: "record-\(sequence)",
                    record: .object(["type": .string(role), "text": .string(text)]))!
            ])
    }

    func testSameSourceBootstrapPreservesSummaryUntilMetadataArrives() async throws {
        let (runtime, id) = await titleRuntime()
        let metadata: [[String: AgentJSONValue]] = [
            ["type": .string("metadata"), "model": .string("model-a"), "project": .string("project-a"),
             "branch": .string("main"), "permissionMode": .string("plan"), "used_tokens": .number(123), "max_tokens": .number(1000)],
            ["type": .string("cost-state"), "cost": .number(1.25)],
            ["type": .string("queue-operation"), "pending": .number(2)],
            ["type": .string("assistant"), "text": .string("retained preview")],
        ]
        let records = metadata.enumerated().map { index, value in
            AgentProjectionRecord(sequence: UInt64(index), recordID: "meta-\(index)", record: .object(value))!
        }
        let seeded = try AgentIngestionSegment(id: "seed", source: "source", before: "seed-before", after: "seed-after",
            hasOlder: true, hasNewer: false, records: records)
        _ = await runtime.apply(page: try projection(seeded, lane: .bootstrap, version: 1), to: id)
        // Discovery can supply activity without a lifecycle frame. No new
        // frame is required to keep the row's age through rebootstrap.
        var summary = await runtime.snapshot(for: id)!.summary
        summary.lastActivity = Date(timeIntervalSince1970: 1_000)
        await runtime.register(summary)
        let before = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(before.model, "model-a")
        XCTAssertEqual(before.projectBasename, "project-a")
        XCTAssertEqual(before.branch, "main")
        XCTAssertEqual(before.permissionMode, .plan)
        XCTAssertEqual(before.cost.totalCost, 1.25)
        XCTAssertEqual(before.queuedMessageCount, 2)
        XCTAssertEqual(before.preview, "retained preview")
        XCTAssertEqual(before.context.usedTokens, 123)
        XCTAssertEqual(before.context.maximumTokens, 1000)
        let empty = try AgentIngestionSegment(id: "empty", source: "source", before: "empty-before", after: "empty-after",
            hasOlder: true, hasNewer: false, records: [])
        _ = await runtime.apply(page: try projection(empty, lane: .bootstrap, version: 1, requestID: "restart"), to: id)
        let kept = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(kept.lastActivity, before.lastActivity)
        XCTAssertEqual(kept.lastActivitySequence, before.lastActivitySequence)
        XCTAssertEqual(kept.model, before.model)
        XCTAssertEqual(kept.projectBasename, before.projectBasename)
        XCTAssertEqual(kept.branch, before.branch)
        XCTAssertEqual(kept.preview, before.preview)
        XCTAssertEqual(kept.cost, before.cost)
        XCTAssertEqual(kept.context, before.context)
        XCTAssertEqual(kept.permissionMode, before.permissionMode)
        XCTAssertEqual(kept.queuedMessageCount, before.queuedMessageCount)
        let updates: [[String: AgentJSONValue]] = [
            ["type": .string("metadata"), "model": .string("model-b"), "project": .string("project-b"),
             "branch": .string("next"), "permissionMode": .string("auto"), "used_tokens": .number(0), "max_tokens": .number(1000)],
            ["type": .string("cost-state"), "cost": .number(0)],
            ["type": .string("queue-operation"), "pending": .number(0)],
        ]
        let supplied = try AgentIngestionSegment(id: "supplied", source: "source", before: "supplied-before", after: "supplied-after",
            hasOlder: true, hasNewer: false, records: updates.enumerated().map { index, value in
                AgentProjectionRecord(sequence: UInt64(index), recordID: "new-meta-\(index)", record: .object(value))!
            })
        _ = await runtime.apply(page: try projection(supplied, lane: .bootstrap, version: 1, requestID: "supplied"), to: id)
        let refreshed = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(refreshed.model, "model-b")
        XCTAssertEqual(refreshed.projectBasename, "project-b")
        XCTAssertEqual(refreshed.branch, "next")
        XCTAssertEqual(refreshed.permissionMode, .auto)
        XCTAssertEqual(refreshed.cost.totalCost, 0)
        XCTAssertEqual(refreshed.queuedMessageCount, 0)
        XCTAssertEqual(refreshed.context.usedTokens, 0)
        let other = try AgentIngestionSegment(id: "other", source: "other-source", before: "other-before", after: "other-after",
            hasOlder: true, hasNewer: false, records: [])
        _ = await runtime.apply(page: try projection(other, lane: .bootstrap, version: 1, requestID: "replacement"), to: id)
        let cleared = await runtime.snapshot(for: id)!.summary
        XCTAssertNil(cleared.lastActivity)
        XCTAssertNil(cleared.model)
        XCTAssertNil(cleared.projectBasename)
        XCTAssertNil(cleared.branch)
        XCTAssertNil(cleared.preview)
        XCTAssertEqual(cleared.cost, .init())
        XCTAssertEqual(cleared.context, .init())
        XCTAssertEqual(cleared.permissionMode, .unavailable)
        XCTAssertEqual(cleared.queuedMessageCount, 0)
    }

    func testSameSourceBootstrapKeepsMetadataOrderAcrossBackwardSeek() async throws {
        let (runtime, id) = await titleRuntime()
        func metadata(_ name: String, at sequence: UInt64, source: String = "source", historical: Bool = false, newer: Bool = false) throws -> AgentIngestionSegment {
            let records: [[String: AgentJSONValue]] = [
                ["type": .string("metadata"), "model": .string(historical ? "old-model" : "current-model"),
                 "project": .string(historical ? "old-project" : "current-project"), "branch": .string(historical ? "old-branch" : "main"),
                 "permissionMode": .string(historical ? "auto" : "plan"), "used_tokens": .number(historical ? 10 : 500), "max_tokens": .number(1000)],
                ["type": .string("cost-state"), "cost": .number(historical ? 0.5 : 5)],
                ["type": .string("queue-operation"), "pending": .number(historical ? 1 : 7)],
            ]
            return try .init(id: name, source: source, before: "before-\(name)", after: "after-\(name)",
                hasOlder: true, hasNewer: newer, records: records.enumerated().map { offset, record in
                    AgentProjectionRecord(sequence: sequence + UInt64(offset), recordID: "\(name)-\(offset)", record: .object(record))!
                })
        }
        let seed = await runtime.apply(page: try projection(metadata("current", at: 500), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let head = try AgentIngestionSegment(id: "head", source: "source", before: "head-before", after: "head-after",
            hasOlder: true, hasNewer: false, records: (900..<1000).map {
                AgentProjectionRecord(sequence: UInt64($0), recordID: "head-\($0)",
                    record: .object(["type": .string("assistant"), "text": .string("head \($0)")]))!
            })
        // A shared record proves that this reconnect kept its order space.
        let liveHead = await runtime.apply(page: try projection(head, lane: .head, version: 2, from: "live"), to: id)
        XCTAssertTrue(liveHead.accepted)
        let restarted = await runtime.apply(page: try projection(head, lane: .bootstrap, version: 1, requestID: "reconnect"), to: id)
        XCTAssertTrue(restarted.accepted)
        let current = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(current.model, "current-model")
        XCTAssertEqual(current.cost.totalCost, 5)
        XCTAssertEqual(current.context.usedTokens, 500)
        let sought = await runtime.apply(page: try projection(metadata("history", at: 100, historical: true, newer: true),
            lane: .seek, version: 2, from: "live"), to: id)
        XCTAssertTrue(sought.accepted)
        let after = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(after.model, current.model)
        XCTAssertEqual(after.projectBasename, current.projectBasename)
        XCTAssertEqual(after.branch, current.branch)
        XCTAssertEqual(after.permissionMode, current.permissionMode)
        XCTAssertEqual(after.cost, current.cost)
        XCTAssertEqual(after.context, current.context)
        XCTAssertEqual(after.queuedMessageCount, current.queuedMessageCount)
        XCTAssertEqual(after.preview, current.preview)
        let changed = await runtime.apply(page: try projection(metadata("replacement", at: 100, source: "other-source", historical: true),
            lane: .bootstrap, version: 1, requestID: "replacement"), to: id)
        XCTAssertTrue(changed.accepted)
        let replaced = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(replaced.model, "old-model")
        XCTAssertEqual(replaced.projectBasename, "old-project")
        XCTAssertEqual(replaced.branch, "old-branch")
        XCTAssertEqual(replaced.cost.totalCost, 0.5)
        XCTAssertEqual(replaced.context.usedTokens, 10)
        XCTAssertEqual(replaced.permissionMode, .auto)
        XCTAssertEqual(replaced.queuedMessageCount, 1)
    }

    private func metadataSegment(_ name: String, at sequence: UInt64, model: String, usage: Int,
                                 cost: Decimal, permission: String = "plan", newer: Bool = false) throws -> AgentIngestionSegment {
        let values: [[String: AgentJSONValue]] = [
            ["type": .string("metadata"), "model": .string(model), "project": .string(model + "-project"),
             "branch": .string(model + "-branch"), "permissionMode": .string(permission),
             "used_tokens": .number(Decimal(usage)), "max_tokens": .number(1000)],
            ["type": .string("cost-state"), "cost": .number(cost)],
            ["type": .string("queue-operation"), "pending": .number(Decimal(usage))],
        ]
        return try .init(id: name, source: "source", before: "before-\(name)", after: "after-\(name)",
            hasOlder: true, hasNewer: newer, records: values.enumerated().map { offset, value in
                .init(sequence: sequence + UInt64(offset), recordID: "\(name)-\(offset)", record: .object(value))!
            })
    }

    func testSameSourceBootstrapAcceptsMetadataAfterOrderRewind() async throws {
        for windowed in [false, true] {
            let (runtime, id) = await titleRuntime()
            func page(_ segment: AgentIngestionSegment, epoch: String) throws -> AgentProjectionPage {
                if windowed { return try projection(segment, lane: .bootstrap, version: 1, requestID: epoch, epoch: epoch) }
                return AgentProjectionPage(sourceIdentity: segment.source, records: Array(segment.records.reversed()),
                    cursor: segment.before, hasMore: true,
                    ingestion: .init(epoch: epoch, requestID: epoch, operation: .bootstrap, liveCursor: "live")!)!
            }
            let seed = await runtime.apply(page: try page(metadataSegment("seed", at: 500, model: "old", usage: 500, cost: 5), epoch: "before"), to: id)
            XCTAssertTrue(seed.accepted)
            let reset = await runtime.apply(page: try page(metadataSegment("reset", at: 0, model: "fresh", usage: 12, cost: 1.2, permission: "auto"), epoch: "after"), to: id)
            XCTAssertTrue(reset.accepted)
            let summary = await runtime.snapshot(for: id)!.summary
            XCTAssertEqual(summary.model, "fresh", "windowed=\(windowed)")
            XCTAssertEqual(summary.projectBasename, "fresh-project")
            XCTAssertEqual(summary.branch, "fresh-branch")
            XCTAssertEqual(summary.cost.totalCost, 1.2)
            XCTAssertEqual(summary.context.usedTokens, 12)
            XCTAssertEqual(summary.permissionMode, .auto)
            XCTAssertEqual(summary.queuedMessageCount, 12)
        }
    }

    func testCodexBootstrapAcceptsMetadataAfterLiveOrderRebase() async throws {
        let (runtime, id) = await titleRuntime(.codex)
        let base = UInt64(1) << 52
        let seed = await runtime.apply(page: try projection(metadataSegment("seed", at: base - 2, model: "seed", usage: 1, cost: 1),
            lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let live = await runtime.apply(page: try projection(metadataSegment("live", at: base + 500, model: "appended", usage: 888, cost: 8),
            lane: .head, version: 2, from: "live"), to: id)
        XCTAssertTrue(live.accepted)
        let before = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(before.model, "appended")
        let reset = await runtime.apply(page: try projection(metadataSegment("rebased", at: base - 2, model: "rebased", usage: 23, cost: 2.3, permission: "auto"),
            lane: .bootstrap, version: 1, requestID: "rebase", epoch: "new-epoch"), to: id)
        XCTAssertTrue(reset.accepted)
        let summary = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(summary.model, "rebased")
        XCTAssertEqual(summary.projectBasename, "rebased-project")
        XCTAssertEqual(summary.branch, "rebased-branch")
        XCTAssertEqual(summary.cost.totalCost, 2.3)
        XCTAssertEqual(summary.context.usedTokens, 23)
        XCTAssertEqual(summary.permissionMode, .auto)
        XCTAssertEqual(summary.queuedMessageCount, 23)
    }

    func testComparableSeekMetadataNewerThanRetainedValueIsAcceptedBelowBootstrap() async throws {
        let (runtime, id) = await titleRuntime()
        let seed = await runtime.apply(page: try projection(metadataSegment("seed", at: 500, model: "old", usage: 5, cost: 5), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let head = try titleSegment(900, text: "new head")
        let liveHead = await runtime.apply(page: try projection(head, lane: .head, version: 2, from: "live"), to: id)
        XCTAssertTrue(liveHead.accepted)
        let reset = await runtime.apply(page: try projection(head, lane: .bootstrap, version: 1, requestID: "same-source-reset"), to: id)
        XCTAssertTrue(reset.accepted)
        let sought = await runtime.apply(page: try projection(metadataSegment("newer", at: 750, model: "newer", usage: 75, cost: 7.5, newer: true),
            lane: .seek, version: 2, from: "live"), to: id)
        XCTAssertTrue(sought.accepted)
        let summary = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(summary.model, "newer")
        XCTAssertEqual(summary.projectBasename, "newer-project")
        XCTAssertEqual(summary.branch, "newer-branch")
        XCTAssertEqual(summary.cost.totalCost, 7.5)
        XCTAssertEqual(summary.context.usedTokens, 75)
        XCTAssertEqual(summary.queuedMessageCount, 75)
    }

    func testRebasedHistorySuppliesMetadataAbsentFromBootstrap() async throws {
        for overlap in [false, true] {
            let (runtime, id) = await titleRuntime(.codex)
            let base = UInt64(1) << 52
            let seed = await runtime.apply(page: try projection(metadataSegment("seed", at: base + 300, model: "old", usage: 500, cost: 5),
                lane: .bootstrap, version: 1), to: id)
            XCTAssertTrue(seed.accepted)
            func head(_ name: String, start: UInt64, idsAt: UInt64) throws -> AgentIngestionSegment {
                try .init(id: name, source: "source", before: "before-\(name)", after: "after-\(name)",
                    hasOlder: true, hasNewer: false, records: (0..<100).map {
                        .init(sequence: start + UInt64($0), recordID: "head-\(idsAt + UInt64($0))", record: .object(["type": .string("assistant")]))!
                    })
            }
            let oldHead = try head("old-head", start: base + 400, idsAt: base + 400)
            let appended = await runtime.apply(page: try projection(oldHead, lane: .head, version: 2, from: "live"), to: id)
            XCTAssertTrue(appended.accepted)
            let newHead = try head("new-head", start: base - 99, idsAt: overlap ? base + 400 : 0)
            let bootstrapped = await runtime.apply(page: try projection(newHead, lane: .bootstrap, version: 1, requestID: "rebase", epoch: "after"), to: id)
            XCTAssertTrue(bootstrapped.accepted)
            let retained = await runtime.snapshot(for: id)!.summary
            XCTAssertEqual(retained.model, "old", "missing metadata keeps its value")
            let history = try metadataSegment("new-metadata", at: base - 150, model: "fresh", usage: 23, cost: 2.3)
            let applied = await runtime.apply(page: try projection(history, lane: .before, version: 2, from: newHead.before, epoch: "after"), to: id)
            XCTAssertTrue(applied.accepted)
            let summary = await runtime.snapshot(for: id)!.summary
            XCTAssertEqual(summary.model, "fresh", "overlap=\(overlap)")
            XCTAssertEqual(summary.context.usedTokens, 23)
            XCTAssertEqual(summary.cost.totalCost, 2.3)
            XCTAssertEqual(summary.queuedMessageCount, 23)
            let older = try metadataSegment("old-metadata", at: base - 250, model: "historical", usage: 1, cost: 0.1)
            let sought = await runtime.apply(page: try projection(older, lane: .seek, version: 3, from: "live", epoch: "after"), to: id)
            XCTAssertTrue(sought.accepted)
            let afterSeek = await runtime.snapshot(for: id)!.summary
            XCTAssertEqual(afterSeek.model, "fresh")
            XCTAssertEqual(afterSeek.context.usedTokens, 23)
        }
    }

    func testUnknownOrderSpaceSeekCannotEstablishRetainedMetadata() async throws {
        let (runtime, id) = await titleRuntime()
        let seed = await runtime.apply(page: try projection(metadataSegment("current", at: 500, model: "current", usage: 500, cost: 5),
            lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let head = try titleSegment(900, text: "new head without metadata")
        let restarted = await runtime.apply(page: try projection(head, lane: .bootstrap, version: 1, requestID: "unknown-space"), to: id)
        XCTAssertTrue(restarted.accepted)
        let history = try metadataSegment("history", at: 100, model: "historical", usage: 10, cost: 0.1, newer: true)
        let sought = await runtime.apply(page: try projection(history, lane: .seek, version: 2, from: "live"), to: id)
        XCTAssertTrue(sought.accepted)
        func check(_ summary: AgentThreadSummary, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(summary.model, "current", file: file, line: line)
            XCTAssertEqual(summary.context.usedTokens, 500, file: file, line: line)
            XCTAssertEqual(summary.cost.totalCost, 5, file: file, line: line)
            XCTAssertEqual(summary.queuedMessageCount, 500, file: file, line: line)
        }
        check(await runtime.snapshot(for: id)!.summary)
        let older = try metadataSegment("older", at: 50, model: "even older", usage: 5, cost: 0.05, newer: true)
        let before = await runtime.apply(page: try projection(older, lane: .before, version: 3, from: history.before), to: id)
        XCTAssertTrue(before.accepted)
        check(await runtime.snapshot(for: id)!.summary)
        // Rebuilding a head page must not grant trust to metadata previously
        // introduced by a disconnected seek or its own older-page chain.
        let live = await runtime.apply(page: try projection(titleSegment(1100, text: "later head without metadata"),
            lane: .head, version: 4, from: "live"), to: id)
        XCTAssertTrue(live.accepted)
        check(await runtime.snapshot(for: id)!.summary)
    }

    func testUnknownOrderSpaceAlsoProtectsRetainedCardMetadata() async throws {
        let (runtime, id) = await titleRuntime()
        let seed = await runtime.apply(page: try projection(titleSegment(500, text: "initial head"), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let card = try metadataSegment("card", at: 0, model: "current", usage: 500, cost: 5)
        let supplied = await runtime.apply(summary: .init(epoch: "card", requestID: "card", thread: "thread", revision: "1",
            modified: Date(), records: card.records.map(\.record)), to: id)
        XCTAssertTrue(supplied)
        let restarted = await runtime.apply(page: try projection(titleSegment(900, text: "new head"), lane: .bootstrap,
            version: 1, requestID: "unknown-card"), to: id)
        XCTAssertTrue(restarted.accepted)
        let sought = await runtime.apply(page: try projection(metadataSegment("history", at: 100, model: "historical", usage: 10, cost: 0.1, newer: true),
            lane: .seek, version: 2, from: "live"), to: id)
        XCTAssertTrue(sought.accepted)
        let summary = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(summary.model, "current")
        XCTAssertEqual(summary.context.usedTokens, 500)
        XCTAssertEqual(summary.cost.totalCost, 5)
    }

    func testUnknownOrderSpacePreservesExplicitEmptyCardContext() async throws {
        let (runtime, id) = await titleRuntime(.claude)
        let seed = await runtime.apply(page: try projection(titleSegment(500, text: "initial head"), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let reset = await runtime.apply(summary: .init(epoch: "card", requestID: "compact-card", thread: "thread", revision: "1",
            modified: Date(), records: [.object(["type": .string("system"), "subtype": .string("compact_boundary")])]), to: id)
        XCTAssertTrue(reset)
        let restarted = await runtime.apply(page: try projection(titleSegment(900, text: "new head"), lane: .bootstrap,
            version: 1, requestID: "unknown-compact"), to: id)
        XCTAssertTrue(restarted.accepted)
        let sought = await runtime.apply(page: try projection(metadataSegment("history", at: 100, model: "historical", usage: 10, cost: 0.1, newer: true),
            lane: .seek, version: 2, from: "live"), to: id)
        XCTAssertTrue(sought.accepted)
        let summary = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(summary.context, .init(), "an explicit card reset is retained metadata too")
    }

    func testUnknownMetadataCanFollowAContiguousRolledHead() async throws {
        let (runtime, id) = await titleRuntime()
        let seed = await runtime.apply(page: try projection(metadataSegment("current", at: 500, model: "current", usage: 500, cost: 5),
            lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(seed.accepted)
        let restarted = await runtime.apply(page: try projection(titleSegment(900, text: "head without metadata"),
            lane: .bootstrap, version: 1, requestID: "unknown-space"), to: id)
        XCTAssertTrue(restarted.accepted)
        let head = try titleSegment(1100, text: "rolled head without metadata")
        let rolled = await runtime.apply(page: try projection(head, lane: .head, version: 2, from: "live"), to: id)
        XCTAssertTrue(rolled.accepted)
        let history = await runtime.apply(page: try projection(metadataSegment("fresh", at: 1050, model: "fresh", usage: 23, cost: 2.3),
            lane: .before, version: 3, from: head.before), to: id)
        XCTAssertTrue(history.accepted)
        let summary = await runtime.snapshot(for: id)!.summary
        XCTAssertEqual(summary.model, "fresh")
        XCTAssertEqual(summary.context.usedTokens, 23)
        XCTAssertEqual(summary.cost.totalCost, 2.3)
    }

    func testEmptySameSourceBootstrapAcceptsFirstMetadataInNewOrderSpace() async throws {
        for windowed in [false, true] {
            let (runtime, id) = await titleRuntime()
            func page(_ segment: AgentIngestionSegment, operation: AgentIngestionRange.Operation, version: UInt64, epoch: String) throws -> AgentProjectionPage {
                if windowed { return try projection(segment, lane: operation == .bootstrap ? .bootstrap : .head, version: version,
                    from: operation == .bootstrap ? nil : "live", epoch: epoch) }
                return AgentProjectionPage(sourceIdentity: segment.source, from: operation == .bootstrap ? nil : "live", records: segment.records,
                    cursor: nil, hasMore: false, ingestion: .init(epoch: epoch, requestID: "\(epoch)-\(version)", operation: operation, liveCursor: "live")!)!
            }
            let seed = await runtime.apply(page: try page(metadataSegment("seed", at: 500, model: "old", usage: 500, cost: 5),
                operation: .bootstrap, version: 1, epoch: "old"), to: id)
            XCTAssertTrue(seed.accepted)
            let empty = try AgentIngestionSegment(id: "empty", source: "source", before: "before-empty", after: "after-empty",
                hasOlder: true, hasNewer: false, records: [])
            let restarted = await runtime.apply(page: try page(empty, operation: .bootstrap, version: 1, epoch: "new"), to: id)
            XCTAssertTrue(restarted.accepted)
            let kept = await runtime.snapshot(for: id)!.summary
            XCTAssertEqual(kept.model, "old")
            let appended = await runtime.apply(page: try page(metadataSegment("new", at: 0, model: "fresh", usage: 23, cost: 2.3),
                operation: .updates, version: 2, epoch: "new"), to: id)
            XCTAssertTrue(appended.accepted)
            let summary = await runtime.snapshot(for: id)!.summary
            XCTAssertEqual(summary.model, "fresh", "windowed=\(windowed)")
            XCTAssertEqual(summary.context.usedTokens, 23)
            XCTAssertEqual(summary.cost.totalCost, 2.3)
        }
    }

    func testMidThreadWindowDoesNotSeedFromLatePrompt() async throws {
        let (runtime, id) = await titleRuntime()
        let late = try titleSegment(900, text: "one more pass over the retry path…")
        let result = await runtime.apply(page: try projection(late, lane: .bootstrap, version: 1), to: id)
        XCTAssertEqual(result, .sourceReset)
        let snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, snapshot.summary.providerName)
        XCTAssertEqual(snapshot.summary.titleProvenance, .placeholder)
        XCTAssertNil(snapshot.summary.titleSeed)
        let pending = await runtime.threadsAwaitingGeneratedTitle()
        XCTAssertTrue(pending.isEmpty)
    }

    func testWindowNativeTitleIsVisibleOnFirstApplyAndAcrossSourceReplacement() async throws {
        let (runtime, id) = await titleRuntime()
        let late = try titleSegment(900, text: "one more pass over the retry path…")
        let named: AgentJSONValue = .object(["nativeTitle": .string("Survey the build cache layout")])
        _ = await runtime.apply(page: try projection(late, lane: .bootstrap, version: 1, summary: named), to: id)
        var snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, "Survey the build cache layout")
        XCTAssertEqual(snapshot.summary.titleProvenance, .native)
        XCTAssertNil(snapshot.summary.titleSeed)

        _ = await runtime.apply(page: try projection(late, lane: .bootstrap, version: 1,
            requestID: "same-source-rebootstrap"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, "Survey the build cache layout")

        let replacement = try titleSegment(900, text: "unrelated late request", source: "new-source")
        _ = await runtime.apply(page: try projection(replacement, lane: .bootstrap, version: 1,
            summary: .object(["nativeTitle": .string("A new native title")]),
            requestID: "source-replacement"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, "A new native title")
        XCTAssertEqual(snapshot.summary.titleProvenance, .native)
        XCTAssertNil(snapshot.summary.titleSeed)
    }

    func testWindowOpeningPromptSeedsGenerationAndSurvivesSameSourceBootstrap() async throws {
        let (runtime, id) = await titleRuntime()
        await runtime.setTitleCharacterBudget(28)
        let late = try titleSegment(900, text: "late request")
        let opening = "  Explain   the cache eviction\npolicy for large builds  "
        _ = await runtime.apply(page: try projection(late, lane: .bootstrap, version: 1,
            summary: .object(["openingPrompt": .string(opening)])), to: id)
        var snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.titleSeed, "Explain the cache eviction policy for large builds")
        XCTAssertEqual(snapshot.summary.titleProvenance, .prompt)
        XCTAssertTrue(snapshot.summary.title.hasSuffix("…"))
        XCTAssertLessThan(snapshot.summary.title.count, snapshot.summary.titleSeed!.count)
        let pending = await runtime.threadsAwaitingGeneratedTitle()
        XCTAssertEqual(pending.map(\.seed), [snapshot.summary.titleSeed!])

        _ = await runtime.apply(page: try projection(late, lane: .bootstrap, version: 1,
            requestID: "same-source-rebootstrap"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.titleSeed, "Explain the cache eviction policy for large builds")
        XCTAssertEqual(snapshot.summary.titleProvenance, .prompt)

        let replacement = try titleSegment(900, text: "different late request", source: "new-source")
        _ = await runtime.apply(page: try projection(replacement, lane: .bootstrap, version: 1,
            requestID: "source-replacement"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertNil(snapshot.summary.titleSeed)
        XCTAssertEqual(snapshot.summary.titleProvenance, .placeholder)
    }

    func testTerminalOlderPageFindsOpeningPromptAndHeadDoesNotReseed() async throws {
        let (runtime, id) = await titleRuntime()
        let late = try titleSegment(900, text: "late request")
        _ = await runtime.apply(page: try projection(late, lane: .bootstrap, version: 1), to: id)
        let middle = try titleSegment(500, text: "middle request")
        _ = await runtime.apply(page: try projection(middle, lane: .before, version: 2, from: "before-900"), to: id)
        var snapshot = await runtime.snapshot(for: id)!
        XCTAssertNil(snapshot.summary.titleSeed)
        let first = try titleSegment(0, text: "true opening request", older: false)
        _ = await runtime.apply(page: try projection(first, lane: .before, version: 3, from: "before-500"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.titleSeed, "true opening request")

        let head = try titleSegment(901, text: "even later request")
        _ = await runtime.apply(page: try projection(head, lane: .head, version: 4, from: "live", live: "live2"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertFalse(snapshot.messages.contains { $0.recordID == "record-0" }, "the terminal page was evicted")
        XCTAssertTrue(snapshot.ingestionWindow!.hasOlder)
        XCTAssertEqual(snapshot.summary.titleSeed, "true opening request")
    }

    func testWindowHeadRenameMissingMetadataAndPinnedTitle() async throws {
        let (runtime, id) = await titleRuntime()
        let first = try titleSegment(900, text: "late request")
        _ = await runtime.apply(page: try projection(first, lane: .bootstrap, version: 1,
            summary: .object(["nativeTitle": .string("Original")])) , to: id)
        let head = try titleSegment(901, text: "later request")
        _ = await runtime.apply(page: try projection(head, lane: .head, version: 2, from: "live", live: "live2",
            summary: .object(["nativeTitle": .string("Renamed")])) , to: id)
        var snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, "Renamed")
        let next = try titleSegment(902, text: "latest request")
        _ = await runtime.apply(page: try projection(next, lane: .head, version: 3, from: "live2", live: "live3"), to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, "Renamed")
        await runtime.configure(metadata: [.init(threadID: id, pinnedTitle: "My title")])
        let last = try titleSegment(903, text: "newest request")
        _ = await runtime.apply(page: try projection(last, lane: .head, version: 4, from: "live3", live: "live4",
            summary: .object(["nativeTitle": .string("Host rename")])) , to: id)
        snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.summary.title, "My title")
        XCTAssertEqual(snapshot.summary.titleProvenance, .pinned)
    }

    func testTerminalWindowSeedsAllProvidersWhileRecordTitlesWin() async throws {
        for provider: AgentProviderID in [.claude, .codex, .pi, .kimi, .opencode] {
            let (runtime, id) = await titleRuntime(provider)
            let opening = AgentProjectionRecord(sequence: 1, recordID: "opening",
                record: .object(["type": .string("user"), "text": .string("First request")]))!
            let titled = AgentProjectionRecord(sequence: 2, recordID: "provider-title",
                record: .object(["type": .string(provider == .claude ? "ai-title" : "session-title"),
                                 "title": .string("Provider title")]))!
            let segment = try AgentIngestionSegment(id: "complete", source: "source", before: "start", after: "end",
                hasOlder: false, hasNewer: false, records: [opening, titled])
            _ = await runtime.apply(page: try projection(segment, lane: .bootstrap, version: 1), to: id)
            let snapshot = await runtime.snapshot(for: id)!
            XCTAssertEqual(snapshot.summary.titleSeed, "First request", "\(provider.rawValue)")
            XCTAssertEqual(snapshot.summary.title, "Provider title", "\(provider.rawValue)")
            XCTAssertEqual(snapshot.summary.titleProvenance, .native, "\(provider.rawValue)")
        }
    }

    func testFirstBootstrapPreservesNativeTitleAlreadyVisibleInDetectedRow() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "first-title-window")!
        await runtime.register(.init(id: id, providerName: "Codex", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let summary = try AgentIngestionSummary.decode(JSONSerialization.data(withJSONObject: [
            "kind": "summary", "id": "metadata", "thread": "thread", "serviceEpoch": "epoch",
            "revision": "title", "modified": 1_000,
            "records": [["type": "session-title", "title": "Stable provider title"]]
        ]), epoch: "epoch", thread: "thread")
        _ = await runtime.apply(summary: summary, to: id)
        await runtime.select(threadID: id)
        let latest = try AgentIngestionSegment(id: "first", source: "source", before: "begin", after: "end",
            hasOlder: true, hasNewer: false, records: [.init(sequence: 900, recordID: "latest-prompt",
                record: .object(["type": .string("user"), "text": .string("yes")]))!])
        _ = await runtime.apply(page: try projection(latest, lane: .bootstrap, version: 1), to: id)
        let opened = await runtime.snapshot(for: id)!
        XCTAssertEqual(opened.summary.title, "Stable provider title")
        XCTAssertEqual(opened.summary.titleProvenance, .native)
        XCTAssertTrue(opened.messages.contains { $0.role == .user })
    }

    func testReopeningSameSourceNeverPublishesPromptBetweenNativeTitleReplies() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "title-window")!
        await runtime.register(.init(id: id, providerName: "Codex", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let initial = try projection(segment(900), lane: .bootstrap, version: 1)
        _ = await runtime.apply(page: initial, to: id)
        let summary = try AgentIngestionSummary.decode(JSONSerialization.data(withJSONObject: [
            "kind": "summary", "id": "metadata", "thread": "thread", "serviceEpoch": "epoch",
            "revision": "title", "modified": 1_000,
            "records": [["type": "session-title", "title": "Stable provider title"]]
        ]), epoch: "epoch", thread: "thread")
        _ = await runtime.apply(summary: summary, to: id)
        await runtime.select(threadID: id)
        for _ in 0..<3 {
            await runtime.releaseIngestionWindow(for: id)
            let result = await runtime.apply(page: initial, to: id)
            XCTAssertEqual(result, .sourceReset)
            // Assert BEFORE the delayed summary response, not only afterwards.
            let reopened = await runtime.snapshot(for: id)!
            XCTAssertEqual(reopened.summary.title, "Stable provider title")
            XCTAssertEqual(reopened.summary.titleProvenance, .native)
            _ = await runtime.apply(summary: summary, to: id)
        }
        let replaced = try AgentIngestionSegment(id: "replacement", source: "different-source",
            before: "begin", after: "end", hasOlder: false, hasNewer: false, records: [])
        await runtime.releaseIngestionWindow(for: id)
        _ = await runtime.apply(page: try projection(replaced, lane: .bootstrap, version: 1), to: id)
        let changed = await runtime.snapshot(for: id)!
        XCTAssertEqual(changed.summary.titleProvenance, .placeholder)
    }

    private func segment(_ start: Int, count: Int = 100, total: Int = 1000, suffix: String = "", text: String = "hello") throws -> AgentIngestionSegment {
        try .init(id: "s\(start)\(suffix)", source: "source", before: "b\(start)", after: "a\(start + count)",
            hasOlder: start > 0, hasNewer: start + count < total,
            records: (start..<(start + count)).map { .init(sequence: UInt64($0), recordID: "r\($0)",
                record: .object(["type": .string("assistant"), "text": .string(text)]))! })
    }

    func testTraversesThousandRecordsInBothDirectionsWithoutLosingRecoveryBoundaries() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        var seen = Set(window.records.map(\.recordID))
        for start in stride(from: 800, through: 0, by: -100) {
            try window.navigate(segment(start), direction: .before, from: window.before!, expectedVersion: window.version,
                pinnedRecordID: window.records.first?.recordID)
            seen.formUnion(window.records.map(\.recordID))
            XCTAssertLessThanOrEqual(window.viewport.count, 4)
            XCTAssertLessThanOrEqual(window.records.count, 400)
            XCTAssertLessThanOrEqual(window.encodedBytes, 1_310_720)
            XCTAssertEqual(window.records.first?.recordID, "r\(start)")
        }
        XCTAssertEqual(seen.count, 1000)
        XCTAssertFalse(window.hasOlder)
        XCTAssertEqual(window.after, "a400")
        seen = Set(window.records.map(\.recordID))
        for start in stride(from: 400, through: 900, by: 100) {
            try window.navigate(segment(start, suffix: "reloaded"), direction: .after, from: window.after!, expectedVersion: window.version,
                pinnedRecordID: window.records.last?.recordID)
            seen.formUnion(window.records.map(\.recordID))
            XCTAssertLessThanOrEqual(window.viewport.count, 4)
            XCTAssertEqual(window.records.last?.recordID, "r\(start + 99)")
        }
        XCTAssertEqual(seen.count, 1000)
        XCTAssertTrue(window.atLiveHead)
    }

    func testPinnedVictimCannotAdvanceEitherCursorOrDropIncomingHistory() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        for start in [800, 700, 600] {
            try window.navigate(segment(start), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        }
        let previous = window
        XCTAssertThrowsError(try window.navigate(segment(500), direction: .before, from: window.before!,
            expectedVersion: window.version, pinnedRecordID: "r950"))
        XCTAssertEqual(window, previous)
    }

    func testLiveBurstDoesNotBridgeHistoricalGapOrMovePinnedReader() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        try window.navigate(segment(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: "r920")
        let previous = window.viewport
        try window.replaceHead(segment(1900, total: 2000), expectedVersion: window.version, pinnedRecordID: "r850")
        XCTAssertEqual(window.viewport, previous)
        XCTAssertEqual(window.head?.records.last?.recordID, "r1999")
        XCTAssertFalse(window.atLiveHead)
        XCTAssertEqual(window.retainedIDs.count, 3)
    }

    func testRevisionsCoverDeepRetainedWindowAndHeadAtomically() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        for start in [800, 700, 600, 500, 400, 300] {
            try window.navigate(segment(start), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        }
        let patches = [350, 999].map { AgentProjectionRecord(sequence: UInt64($0), recordID: "r\($0)",
            record: .object(["text": .string("revised")]), revision: 2)! }
        try window.revise(patches, expectedVersion: window.version)
        XCTAssertEqual(window.records.first(where: { $0.recordID == "r350" })?.revision, 2)
        XCTAssertEqual(window.head?.records.last?.revision, 2)
        let previous = window
        let unknown = AgentProjectionRecord(sequence: 750, recordID: "r750", record: .object([:]), revision: 2)!
        XCTAssertThrowsError(try window.revise([unknown], expectedVersion: window.version))
        XCTAssertEqual(window, previous)
    }

    func testOnlyNewerCodexFileRevisionsMayAdvancePhysicalOffset() throws {
        func row(_ offset: UInt64?, _ revision: UInt64) -> AgentProjectionRecord {
            .init(sequence: 0, recordID: "item", record: .object(["text": .string("revision \(revision)")]), sourceOffset: offset, revision: revision)!
        }
        for source in ["codex-history:fixture", "claude-chain:fixture", "codex-appserver:fixture"] {
            var window = AgentIngestionWindow()
            try window.bootstrap(.init(id: "segment", source: source, before: "before", after: "after", hasOlder: false, hasNewer: false, records: [row(100, 1)]))
            let original = window
            for invalid in [row(99, 2), row(nil, 2), row(200, 1)] {
                XCTAssertThrowsError(try window.revise([invalid], expectedVersion: window.version))
                XCTAssertEqual(window, original)
            }
            if source.hasPrefix("codex-history:") {
                try window.revise([row(200, 2)], expectedVersion: window.version)
                XCTAssertEqual(window.records.first?.sourceOffset, 200)
                XCTAssertEqual(window.head?.records.first?.revision, 2)
            } else {
                XCTAssertThrowsError(try window.revise([row(200, 2)], expectedVersion: window.version))
                XCTAssertEqual(window, original)
            }
        }
    }

    func testPromptProjectionRefreshesSeekMetadataOnSameTextRevision() async throws {
        let (runtime, id) = await titleRuntime()
        let source = "codex-history:fixture"
        func revised(_ revision: UInt64, offset: UInt64) throws -> AgentIngestionSegment {
            let record = try XCTUnwrap(AgentProjectionRecord(sequence: 20, recordID: source + ":20",
                record: .object(["type": .string("user"), "text": .string("Same prompt")]),
                sourceOffset: offset, revision: revision, seekToken: "token-\(revision)"))
            return try .init(id: "segment", source: source, before: "before", after: "after",
                             hasOlder: false, hasNewer: false, records: [record])
        }
        let boot = await runtime.apply(page: try projection(revised(1, offset: 100), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(boot.accepted)
        let before = await runtime.snapshotWithPrompts(for: id)
        XCTAssertEqual(before?.prompts.first?.sourceOffset, 100)
        let transaction = try AgentIngestionWindowTransaction(lane: .revisions, version: 2)
        let page = try XCTUnwrap(AgentProjectionPage(sourceIdentity: source, from: "live",
            records: revised(2, offset: 200).records, cursor: nil, hasMore: false,
            ingestion: .init(epoch: "epoch", requestID: "revision", operation: .updates, liveCursor: "live2", window: transaction)))
        let revision = await runtime.apply(page: page, to: id)
        XCTAssertTrue(revision.accepted)
        let after = await runtime.snapshotWithPrompts(for: id)
        XCTAssertEqual(after?.thread.messages, before?.thread.messages)
        XCTAssertEqual(after?.prompts.first?.sourceOffset, 200)
        XCTAssertEqual(after?.prompts.first?.seekToken, "token-2")
        XCTAssertEqual(after?.prompts.first?.positionSource, source)
    }

    private func split(_ segment: AgentIngestionSegment) throws -> [AgentIngestionPartition] {
        try [AgentIngestionPartition(original: segment.id, id: segment.id + "left", before: segment.before,
                after: segment.id + "leftafter", offset: 0, count: 50, hasOlder: segment.hasOlder, hasNewer: true),
             AgentIngestionPartition(original: segment.id, id: segment.id + "right", before: segment.id + "rightbefore",
                after: segment.after, offset: 50, count: 50, hasOlder: true, hasNewer: segment.hasNewer)]
    }

    func testGrowingRevisionsSplitOlderAndHeadPagesAndKeepMiddlePin() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900, text: String(repeating: "a", count: 1800)))
        for start in [800, 700, 600] {
            try window.navigate(segment(start, text: String(repeating: "a", count: 1800)), direction: .before,
                from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        }
        let old = window
        let patches = ([800, 900].flatMap { Array($0..<($0 + 7)) }).map {
            AgentProjectionRecord(sequence: UInt64($0), recordID: "r\($0)", record: .object([
                "type": .string("assistant"), "text": .string(String(repeating: "z", count: 15000))]), revision: 2)!
        }
        XCTAssertThrowsError(try window.revise(patches, expectedVersion: window.version))
        XCTAssertEqual(window, old)
        let parts = try split(window.viewport[2]) + split(window.head!)
        try window.revise(patches, expectedVersion: window.version, partitions: parts, pinnedRecordID: "r850")
        XCTAssertEqual(window.version, old.version + 1)
        XCTAssertEqual(window.viewport.count, 4)
        XCTAssertTrue(window.records.contains { $0.recordID == "r850" })
        XCTAssertEqual(window.head?.id, "s900right")
        XCTAssertEqual(window.head?.after, old.head?.after)
        XCTAssertLessThanOrEqual(window.encodedBytes, 1_310_720)
        XCTAssertTrue(window.viewport.allSatisfy { $0.encodedBytes <= 262_144 })
        XCTAssertTrue(zip(window.records, window.records.dropFirst()).allSatisfy { $0.sequence + 1 == $1.sequence })
        XCTAssertEqual(window.records.first { $0.recordID == "r800" }?.revision, 2)
    }

    func testDetachedHeadSplitDoesNotMoveHistoricalViewport() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900, text: String(repeating: "a", count: 1800)))
        for start in [800, 700, 600, 500, 400] {
            try window.navigate(segment(start), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        }
        let oldViewport = window.viewport
        let patch = AgentProjectionRecord(sequence: 900, recordID: "r900", record: .object(["text": .string("updated")]), revision: 2)!
        try window.revise([patch], expectedVersion: window.version, partitions: split(window.head!), pinnedRecordID: "r450")
        XCTAssertEqual(window.viewport, oldViewport)
        XCTAssertEqual(window.head?.id, "s900right")
        XCTAssertEqual(window.head?.after, "a1000")
        XCTAssertFalse(window.atLiveHead)
    }

    func testMalformedRevisionPartitionsCannotChangeWindow() throws {
        var window = AgentIngestionWindow(); try window.bootstrap(segment(900))
        let old = window
        let patch = AgentProjectionRecord(sequence: 900, recordID: "r900", record: .object(["text": .string("updated")]), revision: 2)!
        let parts = try split(window.head!)
        let malformed = [Array(parts.prefix(1)), parts.reversed().map { $0 }, [parts[0], parts[0]],
            [try AgentIngestionPartition(original: "foreign", id: "foreignleft", before: "b900", after: "other",
                offset: 0, count: 50, hasOlder: true, hasNewer: true), parts[1]],
            [parts[0], try AgentIngestionPartition(original: "s900", id: "badend", before: "middle", after: "wrong",
                offset: 50, count: 50, hasOlder: true, hasNewer: false)]]
        for partitions in malformed {
            XCTAssertThrowsError(try window.revise([patch], expectedVersion: window.version, partitions: partitions, pinnedRecordID: "r950"))
            XCTAssertEqual(window, old)
        }
        XCTAssertThrowsError(try AgentIngestionPartition(original: "s900", id: "huge", before: "b", after: "a",
            offset: Int.max, count: Int.max, hasOlder: true, hasNewer: true))
    }

    func testNavigationValidatesDetachedHeadProvenanceAtomically() throws {
        func row(_ sequence: UInt64, _ offset: UInt64, _ revision: UInt64, _ id: String, _ text: String = "fixture") -> AgentProjectionRecord {
            .init(sequence: sequence, recordID: id, record: .object(["text": .string(text)]), sourceOffset: offset, revision: revision)!
        }
        func page(_ id: String, _ records: [AgentProjectionRecord]) throws -> AgentIngestionSegment {
            try .init(id: id, source: "codex-history:fixture", before: id + "before", after: id + "after",
                hasOlder: true, hasNewer: false, records: records)
        }
        var window = AgentIngestionWindow()
        try window.bootstrap(page("initial", [row(10, 200, 1, "anchor")]))
        try window.navigate(page("old", [row(1, 10, 1, "olditem")]), direction: .before,
            from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        let live = row(11, 310, 2, "newitem")
        try window.replaceHead(page("live", [live]), expectedVersion: window.version, pinnedRecordID: "olditem")
        let original = window
        for invalid in [row(12, 310, 2, "newitem"), row(11, 100, 1, "newitem"),
                        row(11, 100, 3, "newitem"), row(11, 310, 2, "newitem", "changed")] {
            window = original
            XCTAssertThrowsError(try window.navigate(page("next", [invalid]), direction: .after,
                from: window.after!, expectedVersion: window.version, pinnedRecordID: "olditem"))
            XCTAssertEqual(window, original)
        }
        window = original
        try window.navigate(page("next", [live]), direction: .after,
            from: window.after!, expectedVersion: window.version, pinnedRecordID: "olditem")
        XCTAssertTrue(window.atLiveHead)
    }

    func testRollingHeadNeverLeavesGapAfterHistoricalPrefix() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        try window.navigate(segment(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        try window.replaceHead(segment(910, total: 1010), expectedVersion: window.version, pinnedRecordID: "r990")
        // The rolled head still holds r999: history stays, the head detaches.
        XCTAssertEqual(window.viewport.map(\.id), ["s800", "s900"])
        XCTAssertEqual(window.head?.id, "s910")
        XCTAssertTrue(window.atLiveHead)
        XCTAssertFalse(window.hasNewer)
        XCTAssertEqual(window.before, "b800")
        XCTAssertEqual(window.retainedIDs, ["s800", "s900", "s910"])
        // Once the head no longer holds the viewport's newest record, the
        // old head still proves nothing lies between them: history stays.
        try window.replaceHead(segment(1000, total: 1100), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertEqual(window.viewport.map(\.id), ["s800", "s900"])
        XCTAssertFalse(window.atLiveHead)
        XCTAssertTrue(window.bridgesToHead)
        XCTAssertEqual(window.presentedRecords.map(\.recordID), (800..<1100).map { "r\($0)" })
        // A head that jumps past everything shown leaves a real gap: a
        // follower collapses to it rather than showing one.
        try window.replaceHead(segment(1300, total: 1400), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertEqual(window.viewport.map(\.id), ["s1300"])
        XCTAssertTrue(window.atLiveHead)
        XCTAssertFalse(window.bridgesToHead)
        XCTAssertEqual(window.before, "b1300")
    }

    func testFollowerKeepsHistoryWhileTheFullHeadPageRolls() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        for start in [800, 700] {
            try window.navigate(segment(start), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        }
        // A working agent appends three records per refresh to a full page.
        for start in stride(from: 903, through: 999, by: 3) {
            try window.replaceHead(segment(start, total: start + 100), expectedVersion: window.version, pinnedRecordID: nil)
            XCTAssertEqual(window.viewport.map(\.id), ["s700", "s800", "s900"], "rolled to \(start)")
            XCTAssertTrue(window.atLiveHead)
            XCTAssertEqual(window.head?.records.last?.recordID, "r\(start + 99)")
            let union = Set(window.records.map(\.recordID)).union(window.head!.records.map(\.recordID))
            XCTAssertEqual(union.count, start + 100 - 700, "contiguous r700 through the newest record")
        }
    }

    func testOlderPageFitsUntilAnotherPageWouldEvictTheNewest() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        for start in [800, 700, 600] {
            XCTAssertTrue(window.olderPageFits, "room for s\(start)")
            try window.navigate(segment(start), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        }
        XCTAssertEqual(window.viewport.count, 4)
        XCTAssertFalse(window.olderPageFits, "segments")

        var records = AgentIngestionWindow(capacity: .init(segments: 8, records: 250, bytes: 8_000_000))
        try records.bootstrap(segment(900))
        XCTAssertTrue(records.olderPageFits)
        try records.navigate(segment(800), direction: .before, from: records.before!, expectedVersion: records.version, pinnedRecordID: nil)
        XCTAssertFalse(records.olderPageFits, "records")

        // An older page may be as large as the page limit.
        let wide = String(repeating: "x", count: 1_400)
        var bytes = AgentIngestionWindow(capacity: .init(segments: 8, records: 800, bytes: 600_000))
        try bytes.bootstrap(segment(900, text: wide))
        try bytes.navigate(segment(800, text: wide), direction: .before, from: bytes.before!, expectedVersion: bytes.version, pinnedRecordID: nil)
        XCTAssertLessThanOrEqual(bytes.encodedBytes + 262_144, 600_000)
        XCTAssertTrue(bytes.olderPageFits)
        try bytes.navigate(segment(700, text: wide), direction: .before, from: bytes.before!, expectedVersion: bytes.version, pinnedRecordID: nil)
        XCTAssertEqual(bytes.viewport.count, 3)
        XCTAssertGreaterThan(bytes.encodedBytes + 262_144, 600_000)
        XCTAssertFalse(bytes.olderPageFits, "bytes")
    }

    func testFollowerSnapshotShowsHistoryThroughTheRolledHeadsNewestRecord() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "rolling")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        _ = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        var snapshot = await runtime.snapshot(for: id)!
        _ = await runtime.apply(page: try projection(segment(800), lane: .before, version: 2, from: snapshot.ingestionWindow?.before), to: id)
        var live = "live"
        for (offset, start) in [903, 950, 1000].enumerated() {
            let next = "live\(offset)"
            let result = await runtime.apply(page: try projection(segment(start, total: start + 100), lane: .head,
                version: UInt64(offset + 3), from: live, live: next), to: id)
            XCTAssertTrue(result.accepted)
            live = next
            snapshot = await runtime.snapshot(for: id)!
            XCTAssertTrue(snapshot.ingestionWindow!.atLiveHead)
            XCTAssertEqual(snapshot.messages.last?.recordID, "r\(start + 99)", "the rolled head's newest record is shown")
            // Past the viewport's newest record the rows between stay
            // bridged from the old head, so history survives that roll too.
            XCTAssertEqual(snapshot.messages.first?.recordID, "r800", "history survives the roll")
            XCTAssertEqual(snapshot.messages.count, start + 100 - 800)
            XCTAssertEqual(snapshot.ingestionWindow?.viewportSegmentIDs, ["s800", "s900"])
            XCTAssertEqual(snapshot.ingestionWindow?.headSegmentID, "s\(start)")
            XCTAssertEqual(snapshot.ingestionWindow?.bridgesToHead, start == 1000)
            XCTAssertEqual(snapshot.ingestionWindow?.hasNewer, false)
        }
    }

    func testRevisionSplitOfAKeptHeadKeepsItsRowsShownUntilANewerPageRetainsThem() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        try window.navigate(segment(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        try window.replaceHead(segment(960, total: 1060), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertTrue(window.atLiveHead)
        // The host acknowledges only the head's last part beside the
        // unchanged viewport, so r1000..r1009 leave the retained window.
        let patch = AgentProjectionRecord(sequence: 1_000, recordID: "r1000", record: .object(["text": .string("updated")]), revision: 2)!
        try window.revise([patch], expectedVersion: window.version, partitions: split(window.head!), pinnedRecordID: nil)
        XCTAssertEqual(window.viewport.map(\.id), ["s800", "s900"])
        XCTAssertEqual(window.head?.id, "s960right")
        XCTAssertEqual(window.retainedIDs, ["s800", "s900", "s960right"])
        XCTAssertFalse(window.atLiveHead)
        XCTAssertTrue(window.bridgesToHead)
        XCTAssertFalse(window.hasNewer)
        // Nothing the reader saw leaves the transcript, revised in place.
        XCTAssertEqual(window.presentedRecords.map(\.recordID), (800..<1060).map { "r\($0)" })
        XCTAssertEqual(window.bridge.first?.revision, 2)
        let bridged = window

        // A newer page that stops inside the bridge retains its first rows.
        var partial = try segment(1000, count: 5, total: 1060)
        XCTAssertThrowsError(try window.navigate(partial, direction: .after, from: window.after!,
            expectedVersion: window.version, pinnedRecordID: nil), "history must not rewind the bridge's revised body")
        XCTAssertEqual(window, bridged)
        try partial.revise([patch.recordID: patch])
        try window.navigate(partial, direction: .after, from: window.after!,
            expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertTrue(window.bridgesToHead)
        XCTAssertEqual(window.bridge.map(\.recordID), (1005..<1010).map { "r\($0)" })
        XCTAssertEqual(window.presentedRecords.map(\.recordID), (800..<1060).map { "r\($0)" })
        XCTAssertEqual(window.presentedRecords.first { $0.recordID == patch.recordID }, patch)
        // One that reaches the head joins them again.
        window = bridged
        var joined = try segment(1000, count: 30, total: 1060)
        try joined.revise([patch.recordID: patch])
        try window.navigate(joined, direction: .after, from: window.after!,
            expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertTrue(window.atLiveHead)
        XCTAssertFalse(window.bridgesToHead)
        XCTAssertTrue(window.bridge.isEmpty)
        XCTAssertEqual(window.presentedRecords.map(\.recordID), (800..<1060).map { "r\($0)" })
        // Losing the viewport's newest record ends the bridge.
        window = bridged
        _ = window.collapseToLiveHead(pinnedRecordID: nil)
        XCTAssertEqual(window.viewport.map(\.id), ["s960right"])
        XCTAssertTrue(window.bridge.isEmpty)
    }

    func testRollingHeadExtendsTheBridgeUntilItWouldOutgrowAPage() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        try window.navigate(segment(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        try window.replaceHead(segment(950, total: 1050), expectedVersion: window.version, pinnedRecordID: nil)
        try window.replaceHead(segment(1010, total: 1110), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertEqual(window.bridge.map(\.recordID), (1000..<1010).map { "r\($0)" })
        // A reader pinned in history keeps it past a head that jumps beyond
        // the bridge, but nothing bridges that gap.
        var pinned = window
        try pinned.replaceHead(segment(1500, total: 1600), expectedVersion: pinned.version, pinnedRecordID: "r850")
        XCTAssertEqual(pinned.viewport.map(\.id), ["s800", "s900"])
        XCTAssertFalse(pinned.bridgesToHead)
        XCTAssertFalse(pinned.atLiveHead)
        XCTAssertEqual(pinned.presentedRecords.last?.recordID, "r999")
        try window.replaceHead(segment(1100, total: 1200), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertEqual(window.viewport.map(\.id), ["s800", "s900"])
        XCTAssertEqual(window.bridge.count, 100)
        XCTAssertEqual(window.presentedRecords.map(\.recordID), (800..<1200).map { "r\($0)" })
        // More than a page of unretained rows falls back to the head.
        try window.replaceHead(segment(1105, total: 1205), expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertEqual(window.viewport.map(\.id), ["s1105"])
        XCTAssertTrue(window.bridge.isEmpty)
        XCTAssertTrue(window.atLiveHead)
    }

    func testOlderPageNeverEvictsAFollowersLiveHead() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        try window.navigate(segment(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        XCTAssertFalse(window.evictOffscreen(opposite: .before, pinnedRecordID: nil, protectedSegmentID: "s800"))
        XCTAssertEqual(window.viewport.map(\.id), ["s800", "s900"])
        // Head updates still shed the oldest history, and a reader who
        // scrolled into history may trade the newest page for more of it.
        var head = window
        XCTAssertTrue(head.evictOffscreen(opposite: .after, pinnedRecordID: nil, protectedSegmentID: nil))
        XCTAssertEqual(head.viewport.map(\.id), ["s900"])
        XCTAssertTrue(window.evictOffscreen(opposite: .before, pinnedRecordID: "r850", protectedSegmentID: "s800"))
        XCTAssertEqual(window.viewport.map(\.id), ["s800"])
        XCTAssertFalse(window.atLiveHead)
    }

    func testKeptHistoryGivesWayToTheHeadWhenThePresentationCannotHoldBoth() async throws {
        let text = String(repeating: "w", count: 2_000)
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "bounded")!
        func run(limit: Int?) async throws -> AgentThreadSnapshot {
            let runtime = AgentCenterRuntime(presentationLimitBytes: limit)
            await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
                status: true, actions: false, spawn: false, fork: false, search: false)))
            let opened = await runtime.apply(page: try projection(segment(900, text: text), lane: .bootstrap, version: 1), to: id)
            XCTAssertTrue(opened.accepted)
            let rolled = await runtime.apply(page: try projection(segment(940, total: 1040, text: text), lane: .head,
                version: 2, from: "live", live: "live2"), to: id)
            XCTAssertTrue(rolled.accepted, "limit \(String(describing: limit))")
            return await runtime.snapshot(for: id)!
        }
        let unbounded = try await run(limit: nil)
        XCTAssertEqual(unbounded.ingestionWindow?.viewportSegmentIDs, ["s900"])
        XCTAssertEqual(unbounded.ingestionWindow?.headSegmentID, "s940")
        XCTAssertEqual(unbounded.messages.count, 140)
        // One page fits the presentation frame, a page and a half does not.
        let bounded = try await run(limit: 320_000)
        XCTAssertEqual(bounded.ingestionWindow?.viewportSegmentIDs, ["s940"])
        XCTAssertTrue(bounded.ingestionWindow!.atLiveHead)
        XCTAssertEqual(bounded.messages.first?.recordID, "r940")
        XCTAssertEqual(bounded.messages.last?.recordID, "r1039")
        // Nor would an older page: filling it would evict the newest.
        XCTAssertEqual(bounded.ingestionWindow?.olderPageFits, false)
        XCTAssertEqual(unbounded.ingestionWindow?.olderPageFits, true)
    }

    func testReaderOnARowTheRolledHeadAddedKeepsItThroughTheNextRoll() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "reader")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        _ = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        _ = await runtime.apply(page: try projection(segment(800), lane: .before, version: 2, from: "b900"), to: id)
        await runtime.setIngestionViewportAnchor("r850", for: id)
        _ = await runtime.apply(page: try projection(segment(950, total: 1050), lane: .head, version: 3, from: "live", live: "live2"), to: id)
        // The reader moves down onto a row only the rolled head holds.
        await runtime.setIngestionViewportAnchor("r1020", for: id)
        let rolled = await runtime.apply(page: try projection(segment(1010, total: 1110), lane: .head, version: 4,
            from: "live2", live: "live3"), to: id)
        XCTAssertTrue(rolled.accepted)
        let snapshot = await runtime.snapshot(for: id)!
        XCTAssertTrue(snapshot.messages.contains { $0.recordID == "r1020" }, "the reader's row is still shown")
        XCTAssertTrue(snapshot.ingestionWindow!.atLiveHead)
        XCTAssertEqual(snapshot.ingestionWindow?.bridgesToHead, true)
        XCTAssertEqual(snapshot.ingestionWindow?.viewportSegmentIDs, ["s800", "s900"])
        XCTAssertEqual(snapshot.messages.map(\.recordID), (800..<1110).map { "r\($0)" })
        // Bridged rows are not retained history either.
        await runtime.setIngestionViewportAnchor("r1005", for: id)
        let collapsed = await runtime.apply(page: try projection(segment(1300, total: 1400), lane: .head, version: 5,
            from: "live3", live: "live4"), to: id)
        XCTAssertTrue(collapsed.accepted)
        let latest = await runtime.snapshot(for: id)!
        XCTAssertEqual(latest.ingestionWindow?.viewportSegmentIDs, ["s1300"])
    }

    func testFollowerRefusesAnOlderPageTheBudgetCannotHoldBesideTheLiveHead() async throws {
        let text = String(repeating: "q", count: 900)
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "budget")!
        let runtime = AgentCenterRuntime()
        await runtime.configure(budget: .init(perThreadBytes: 1 << 20, globalBytes: 4 << 20))
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let opened = await runtime.apply(page: try projection(segment(900, text: text), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(opened.accepted)
        // Two such pages exceed the retained budget. The older one would
        // evict the newest segment: a follower refuses it and stops asking.
        let refused = await runtime.apply(page: try projection(segment(800, text: text), lane: .before, version: 2, from: "b900"), to: id)
        XCTAssertEqual(refused, .capacityExceeded)
        let followed = await runtime.snapshot(for: id)!
        XCTAssertEqual(followed.ingestionWindow?.viewportSegmentIDs, ["s900"])
        XCTAssertEqual(followed.ingestionWindow?.atLiveHead, true)
        XCTAssertEqual(followed.ingestionWindow?.olderPageFits, false)
        // A smaller page that fits is still admitted.
        let smaller = await runtime.apply(page: try projection(segment(890, count: 10, text: text), lane: .before, version: 2, from: "b900"), to: id)
        XCTAssertTrue(smaller.accepted)
        let filled = await runtime.snapshot(for: id)!
        XCTAssertEqual(filled.ingestionWindow?.viewportSegmentIDs, ["s890", "s900"])
        XCTAssertEqual(filled.ingestionWindow?.olderPageFits, false)
    }

    func testDetachedWindowNeverReportsRoomToFill() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "detached")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        _ = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        let opened = await runtime.snapshot(for: id)
        XCTAssertEqual(opened?.ingestionWindow?.olderPageFits, true)
        await runtime.setIngestionViewportAnchor("r950", for: id)
        _ = await runtime.apply(page: try projection(segment(1900, total: 2000), lane: .head, version: 2, from: "live", live: "live2"), to: id)
        let snapshot = await runtime.snapshot(for: id)!
        XCTAssertFalse(snapshot.ingestionWindow!.atLiveHead)
        XCTAssertEqual(snapshot.ingestionWindow?.olderPageFits, false)
    }

    func testOverlappingHeadAllowsForwardRecoveryFromPreviouslyTerminalWindow() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(0, total: 100))
        try window.replaceHead(segment(50, total: 150), expectedVersion: window.version, pinnedRecordID: "r0")
        // The overlapping head continues the viewport: live, nothing newer.
        XCTAssertEqual(window.viewport.map(\.id), ["s0"])
        XCTAssertFalse(window.hasNewer)
        XCTAssertTrue(window.atLiveHead)
        try window.navigate(segment(100, count: 50, total: 150), direction: .after, from: window.after!,
            expectedVersion: window.version, pinnedRecordID: "r99")
        XCTAssertTrue(window.atLiveHead)
        XCTAssertFalse(window.hasNewer)
    }

    func testStaleShrinkingAndCollidingHeadsCannotCommit() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(100, total: 200))
        try window.navigate(segment(0, total: 200), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: nil)
        let previous = window
        XCTAssertThrowsError(try window.replaceHead(segment(150, total: 250), expectedVersion: window.version - 1, pinnedRecordID: "r190"))
        XCTAssertThrowsError(try window.replaceHead(segment(100, count: 50, total: 150, suffix: "shrink"), expectedVersion: window.version, pinnedRecordID: "r190"))
        XCTAssertThrowsError(try window.replaceHead(segment(0, total: 100), expectedVersion: window.version, pinnedRecordID: nil))
        XCTAssertEqual(window, previous)
    }

    func testMalformedAndOversizedSegmentCannotEnterWindow() throws {
        XCTAssertThrowsError(try segment(0, count: 101))
        XCTAssertThrowsError(try segment(0, text: String(repeating: "a", count: 3000)))
        let valid = try segment(0)
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as! [String: Any]
        object["before"] = "../../not-a-cursor"
        XCTAssertThrowsError(try JSONDecoder().decode(AgentIngestionSegment.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    private func projection(_ segment: AgentIngestionSegment, lane: AgentIngestionWindowTransaction.Lane,
                            version: UInt64, from: String? = nil, live: String? = "live",
                            summary: AgentJSONValue? = nil, requestID: String? = nil, epoch: String = "epoch") throws -> AgentProjectionPage {
        let operation: AgentIngestionRange.Operation = lane == .bootstrap ? .bootstrap : [.before, .after, .seek].contains(lane) ? .history : .updates
        let window = try AgentIngestionWindowTransaction(lane: lane, version: version, segmentID: segment.id,
            before: segment.before, after: segment.after, hasOlder: segment.hasOlder, hasNewer: segment.hasNewer)
        return AgentProjectionPage(sourceIdentity: segment.source, from: from, records: segment.records,
            cursor: operation == .updates || !segment.hasOlder ? nil : segment.before,
            hasMore: operation != .updates && segment.hasOlder, summary: summary,
            ingestion: .init(epoch: epoch, requestID: requestID ?? "tx\(version)", operation: operation,
                liveCursor: operation == .history ? nil : live, window: window)!)!
    }

    /// A match among loaded rows opens where its record is: it carries the
    /// position and token of the copy the detail shows, the newest revision.
    func testALoadedMatchCarriesThePositionOfTheCopyShown() async throws {
        func placed(_ start: Int, count: Int = 100, suffix: String = "", revision: UInt64, tag: String) throws -> AgentIngestionSegment {
            try .init(id: "s\(start)\(suffix)", source: "source", before: "b\(start)", after: "a\(start + count)",
                hasOlder: start > 0, hasNewer: start + count < 1000,
                records: (start..<(start + count)).map { .init(sequence: UInt64($0), recordID: "r\($0)",
                    record: .object(["type": .string("assistant"), "text": .string("hello \($0)")]), sourceOffset: UInt64($0 * 10),
                    revision: revision, seekToken: "0123456789abcdef:\(tag)-\($0)")! })
        }
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "loaded")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let bootstrapped = await runtime.apply(page: try projection(placed(900, revision: 1, tag: "head"), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(bootstrapped.accepted)
        var found = await runtime.loadedMatches(query: "hello 937").results
        XCTAssertEqual(found.map(\.sequence), [937])
        XCTAssertEqual(found.map(\.sourceOffset), [9_370])
        XCTAssertEqual(found.map(\.seekToken), ["0123456789abcdef:head-937"])
        // A match's page overlapping the head with a newer revision of the
        // rows both hold: the newer copy is shown, and the match is its.
        let newer = await runtime.apply(page: try projection(placed(850, suffix: "seek", revision: 2, tag: "newer"), lane: .seek,
                                                              version: 2, from: "live"), to: id)
        XCTAssertTrue(newer.accepted)
        for (query, token) in [("hello 860", "newer-860"), ("hello 937", "newer-937"), ("hello 990", "head-990")] {
            found = await runtime.loadedMatches(query: query).results
            XCTAssertEqual(found.map(\.seekToken), ["0123456789abcdef:" + token], query)
        }
    }

    /// A reader in history is read again where they stand, at the anchor row
    /// they name, in the copy shown: in older pages read into the window
    /// that still holds the head, in the newest page, or in a seek's window.
    /// A reader following the newest page has no place to seek, nor does a
    /// window opened again on another connection.
    func testAReaderInHistoryHasAPlaceToSeekAndOneFollowingTheHeadHasNone() async throws {
        func placed(_ start: Int, suffix: String = "", revision: UInt64, tag: String) throws -> AgentIngestionSegment {
            try .init(id: "s\(start)\(suffix)", source: "source", before: "b\(start)", after: "a\(start + 100)",
                hasOlder: start > 0, hasNewer: start + 100 < 1000,
                records: (start..<(start + 100)).map { .init(sequence: UInt64($0), recordID: "r\($0)",
                    record: .object(["type": .string("assistant"), "text": .string("hello \($0)")]), sourceOffset: UInt64($0 * 10),
                    revision: revision, seekToken: "0123456789abcdef:\(tag)-\($0)")! })
        }
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "place")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        var applied = await runtime.apply(page: try projection(placed(900, revision: 1, tag: "head"), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(applied.accepted)
        var place = await runtime.ingestionReaderPlace(for: id)
        XCTAssertNil(place, "a reader following the newest page names no anchor")
        applied = await runtime.apply(page: try projection(placed(800, revision: 1, tag: "head"), lane: .before, version: 2, from: "b900"), to: id)
        XCTAssertTrue(applied.accepted)
        let atHead = await runtime.ingestionWindowSnapshot(for: id)?.atLiveHead
        XCTAssertEqual(atHead, true, "the older page joins the window that holds the head")
        await runtime.setIngestionViewportAnchor("r850", for: id)
        place = await runtime.ingestionReaderPlace(for: id)
        XCTAssertEqual(place?.recordID, "r850", "older pages read up from the head are history too")
        XCTAssertEqual(place?.seekToken, "0123456789abcdef:head-850")
        await runtime.setIngestionViewportAnchor("r950", for: id)
        place = await runtime.ingestionReaderPlace(for: id)
        XCTAssertEqual(place?.recordID, "r950", "so is a row of the newest page the reader does not follow")
        await runtime.setIngestionViewportAnchor(nil, for: id)
        place = await runtime.ingestionReaderPlace(for: id)
        XCTAssertNil(place, "following again")
        applied = await runtime.apply(page: try projection(placed(400, suffix: "seek", revision: 2, tag: "seek"), lane: .seek,
                                                            version: 3, from: "live"), to: id)
        XCTAssertTrue(applied.accepted)
        await runtime.setIngestionViewportAnchor("r437", for: id)
        place = await runtime.ingestionReaderPlace(for: id)
        XCTAssertEqual(place?.threadID, id)
        XCTAssertEqual(place?.recordID, "r437")
        XCTAssertEqual(place?.sequence, 437)
        XCTAssertEqual(place?.sourceOffset, 4_370)
        XCTAssertEqual(place?.seekToken, "0123456789abcdef:seek-437")
        applied = await runtime.apply(page: try projection(placed(900, revision: 1, tag: "head"), lane: .bootstrap, version: 1,
                                                            requestID: "reconnect"), to: id)
        XCTAssertTrue(applied.accepted)
        place = await runtime.ingestionReaderPlace(for: id)
        XCTAssertNil(place, "a window opened again starts at the head")
    }

    func testRuntimeCommitsViewportSeparatelyFromHeadAndRejectsUncommittedCursorAdvance() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "window")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let result = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(result.accepted)
        var snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.ingestionWindow?.version, 1)
        for (offset, start) in [800, 700, 600, 500, 400, 300].enumerated() {
            let page = try projection(segment(start), lane: .before, version: UInt64(offset + 2), from: snapshot.ingestionWindow?.before)
            let result = await runtime.apply(page: page, to: id)
            XCTAssertTrue(result.accepted)
            snapshot = await runtime.snapshot(for: id)!
            XCTAssertEqual(snapshot.messages.first?.recordID, "r\(start)")
            XCTAssertLessThanOrEqual(snapshot.messages.count, 400)
            XCTAssertEqual(snapshot.ingestionWindow?.liveCursor, "live")
        }
        XCTAssertFalse(snapshot.ingestionWindow!.atLiveHead)
        await runtime.setIngestionViewportAnchor("r350", for: id)
        let head = try projection(segment(1900, total: 2000), lane: .head, version: 8, from: "live", live: "live2")
        let updated = await runtime.apply(page: head, to: id)
        XCTAssertTrue(updated.accepted)
        let detached = await runtime.snapshot(for: id)!
        XCTAssertEqual(detached.messages, snapshot.messages)
        XCTAssertEqual(detached.ingestionWindow?.liveCursor, "live2")
        XCTAssertTrue(detached.ingestionWindow!.hasNewer)
        let boundary = try await runtime.nativeReceiptBoundary(for: id, after: head)
        XCTAssertEqual(boundary.records.last?.recordID, "r1999")
        let wrong = try projection(segment(200), lane: .before, version: 9, from: "foreign")
        let rejected = await runtime.apply(page: wrong, to: id)
        XCTAssertFalse(rejected.accepted)
        let unchanged = await runtime.snapshot(for: id)!
        XCTAssertEqual(unchanged.ingestionWindow, detached.ingestionWindow)
        XCTAssertEqual(unchanged.messages, detached.messages)
    }

    func testSeekReplacesTheViewportKeepsTheHeadAndPagesNewerToIt() throws {
        var window = AgentIngestionWindow()
        try window.bootstrap(segment(900))
        try window.navigate(segment(800), direction: .before, from: window.before!, expectedVersion: window.version, pinnedRecordID: "r850")
        let before = window
        // Refused seeks leave the window as it was.
        XCTAssertThrowsError(try window.seek(segment(300, suffix: "seek"), expectedVersion: window.version + 1))
        XCTAssertThrowsError(try window.seek(segment(900), expectedVersion: window.version))
        XCTAssertThrowsError(try window.seek(.init(id: "other", source: "other-source", before: "b300", after: "a400",
            hasOlder: true, hasNewer: true, records: segment(300).records), expectedVersion: window.version))
        let moved = try AgentIngestionSegment(id: "moved", source: "source", before: "b950", after: "a999", hasOlder: true, hasNewer: false,
            records: [.init(sequence: 951, recordID: "r950", record: .object(["type": .string("assistant")]))!])
        XCTAssertThrowsError(try window.seek(moved, expectedVersion: window.version))
        XCTAssertEqual(window, before)

        try window.seek(segment(300, suffix: "seek"), expectedVersion: window.version)
        XCTAssertEqual(window.version, before.version + 1)
        XCTAssertEqual(window.viewport.map(\.id), ["s300seek"])
        XCTAssertEqual(window.head?.id, "s900")
        XCTAssertEqual(window.retainedIDs, ["s300seek", "s900"])
        XCTAssertFalse(window.atLiveHead)
        XCTAssertTrue(window.hasOlder && window.hasNewer)
        XCTAssertEqual(window.presentedRecords.map(\.recordID), (300..<400).map { "r\($0)" })
        // Paging newer reaches the head, which then reads as one transcript.
        for start in stride(from: 400, through: 900, by: 100) {
            try window.navigate(segment(start, suffix: "newer"), direction: .after, from: window.after!,
                expectedVersion: window.version, pinnedRecordID: nil)
        }
        XCTAssertTrue(window.atLiveHead)
        XCTAssertEqual(window.records.last?.recordID, "r999")
        XCTAssertEqual(window.head?.id, "s900")

        // A seek into the head's own rows is at the live head at once.
        var tail = AgentIngestionWindow()
        try tail.bootstrap(segment(900))
        try tail.seek(segment(950, count: 50, suffix: "seek"), expectedVersion: tail.version)
        XCTAssertTrue(tail.atLiveHead)
        XCTAssertEqual(tail.presentedRecords.last?.recordID, "r999")
    }

    func testSeekPageTravelsAsHistoryOnly() throws {
        let window = try AgentIngestionWindowTransaction(lane: .seek, version: 2, segmentID: "s", before: "b", after: "a",
            hasOlder: true, hasNewer: true)
        XCTAssertNotNil(AgentIngestionRange(epoch: "epoch", requestID: "seek", operation: .history, liveCursor: nil, window: window))
        XCTAssertNil(AgentIngestionRange(epoch: "epoch", requestID: "seek", operation: .updates, liveCursor: "live", window: window))
        XCTAssertThrowsError(try AgentIngestionWindowTransaction(lane: .seek, version: 2))
    }

    func testRuntimeSeeksFromTheLiveCursorAndKeepsTheHeadApart() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "seek")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        _ = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        await runtime.setIngestionViewportAnchor("r950", for: id)
        // Read from anything but the live cursor, a seek is refused.
        let foreign = await runtime.apply(page: try projection(segment(300, suffix: "seek"), lane: .seek, version: 2, from: "b900"), to: id)
        XCTAssertFalse(foreign.accepted)
        let result = await runtime.apply(page: try projection(segment(300, suffix: "seek"), lane: .seek, version: 2, from: "live"), to: id)
        XCTAssertTrue(result.accepted)
        let snapshot = await runtime.snapshot(for: id)!
        XCTAssertEqual(snapshot.messages.first?.recordID, "r300")
        // The transcript shows the match's page; the head stays apart for receipts.
        XCTAssertEqual(snapshot.messages.map(\.recordID), (300..<400).map { "r\($0)" })
        XCTAssertEqual(snapshot.ingestionWindow?.viewportSegmentIDs, ["s300seek"])
        XCTAssertEqual(snapshot.ingestionWindow?.headSegmentID, "s900")
        XCTAssertEqual(snapshot.ingestionWindow?.liveCursor, "live")
        XCTAssertEqual(snapshot.ingestionWindow?.transition, .seek)
        XCTAssertFalse(snapshot.ingestionWindow!.atLiveHead)
        XCTAssertTrue(snapshot.ingestionWindow!.hasNewer)
        // The reader lands on the match and keeps it while the head rolls.
        await runtime.setIngestionViewportAnchor("r337", for: id)
        let head = try projection(segment(1900, total: 2000), lane: .head, version: 3, from: "live", live: "live2")
        let rolled = await runtime.apply(page: head, to: id)
        XCTAssertTrue(rolled.accepted)
        let kept = await runtime.snapshot(for: id)!
        XCTAssertEqual(kept.ingestionWindow?.viewportSegmentIDs, ["s300seek"])
        XCTAssertEqual(kept.ingestionWindow?.liveCursor, "live2")
        let newer = await runtime.apply(page: try projection(segment(400), lane: .after, version: 4, from: "a400"), to: id)
        XCTAssertTrue(newer.accepted)
        let paged = await runtime.snapshot(for: id)!
        XCTAssertEqual(paged.ingestionWindow?.viewportSegmentIDs, ["s300seek", "s400"])
    }

    func testChangedReplayCannotAcknowledgeOrReplaceCommittedWindow() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "replay")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let page = try projection(segment(900), lane: .bootstrap, version: 1)
        let first = await runtime.apply(page: page, to: id)
        XCTAssertTrue(first.accepted)
        let replay = await runtime.apply(page: page, to: id)
        XCTAssertEqual(replay, .duplicate)
        let modified = try projection(segment(900, text: "changed replay"), lane: .bootstrap, version: 1)
        let rejected = await runtime.apply(page: modified, to: id)
        XCTAssertEqual(rejected, .resyncRequired)
        let current = await runtime.snapshot(for: id)!
        XCTAssertEqual(current.ingestionWindow?.version, 1)
        XCTAssertEqual(current.messages.count, 100)
    }

    func testMemoryWarningReleasesWindowAndPublishesEvictionOnce() async throws {
        let runtime = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "memory")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        _ = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        await runtime.memoryWarning()
        let snapshot = await runtime.snapshot(for: id)!
        XCTAssertNil(snapshot.ingestionWindow)
        XCTAssertTrue(snapshot.messages.isEmpty)
        let first = await runtime.takeIngestionEvictions()
        let second = await runtime.takeIngestionEvictions()
        XCTAssertEqual(first, [id]); XCTAssertTrue(second.isEmpty)
    }

    func testCapacityRejectIsAtomicAndSmallerPageKeepsHistoryBoundary() async throws {
        // The smallest budget leaves 512 KiB of retained content once the
        // per-thread reserve is set aside; the pinned bootstrap cannot be evicted.
        let runtime = AgentCenterRuntime()
        await runtime.configure(budget: .init(perThreadBytes: 1 << 20, globalBytes: 1 << 20))
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "capacity")!
        await runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        let initial = await runtime.apply(page: try projection(segment(900), lane: .bootstrap, version: 1), to: id)
        XCTAssertTrue(initial.accepted)
        await runtime.setIngestionViewportAnchor("r900", for: id)
        let previous = await runtime.snapshot(for: id)!
        let large = try projection(segment(870, count: 30, text: String(repeating: "x", count: 8192)), lane: .before, version: 2, from: "b900")
        let rejected = await runtime.apply(page: large, to: id)
        XCTAssertEqual(rejected, .capacityExceeded)
        let unchanged = await runtime.snapshot(for: id)!
        XCTAssertEqual(unchanged.ingestionWindow, previous.ingestionWindow)
        XCTAssertEqual(unchanged.messages, previous.messages)
        let smaller = try projection(segment(885, count: 15, text: String(repeating: "x", count: 8192)), lane: .before, version: 2, from: "b900")
        let accepted = await runtime.apply(page: smaller, to: id)
        XCTAssertTrue(accepted.accepted)
        let current = await runtime.snapshot(for: id)!
        XCTAssertEqual(current.ingestionWindow?.before, "b885")
        XCTAssertTrue(current.messages.contains { $0.recordID == "r900" })
        await runtime.releaseIngestionWindow(for: id)
        let released = await runtime.snapshot(for: id)!
        XCTAssertNil(released.ingestionWindow)
        XCTAssertTrue(released.messages.isEmpty)
    }
}
