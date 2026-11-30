import XCTest
@testable import TesseraAgentCore

final class AgentQueuedCommandReceiptTests: XCTestCase {
    private struct Vector: Decodable {
        let initial: [AgentProjectionRecord]
        let sourceEnd: UInt64
        let received: [AgentProjectionRecord]
        let compacted: [AgentProjectionRecord]
    }
    private let text = "show me the fixture paths so I can open them n"

    private func vector() throws -> Vector {
        try JSONDecoder().decode(Vector.self, from: Data(contentsOf: XCTUnwrap(
            Bundle.module.url(forResource: "claude-queued-mid-turn-projection", withExtension: "json"))))
    }
    private func page(_ records: [AgentProjectionRecord], name: String, from: String? = nil, epoch: String = "epoch") -> AgentProjectionPage {
        .init(sourceIdentity: "claude-chain:fixture", from: from, records: records, cursor: nil, hasMore: false,
              ingestion: .init(epoch: epoch, requestID: name, operation: from == nil ? .bootstrap : .updates,
                               liveCursor: name, sourceEnd: 100_000))!
    }
    private func fixture(_ core: AgentCenterRuntime = .init(), loaded: Bool = true,
                         transport: AgentTransportKind = .sshTmux) async throws -> (AgentCenterRuntime, AgentThreadID, AgentTerminalBinding, Vector) {
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "queued-mid-turn")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("fixture")!, transport: transport,
            tmuxSession: "fixture", windowID: "@1", paneID: "%1", agentPID: 42, capabilities: [.observe, .send, .tmux])
        await core.register(.init(id: id, providerName: "Claude", availability: .init(content: true, status: true,
            actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let value = try vector()
        if loaded {
            let accepted = await core.apply(page: page(value.initial, name: "initial"), to: id)
            XCTAssertTrue(accepted.accepted)
        }
        return (core, id, binding, value)
    }
    private func send(_ core: AgentCenterRuntime, _ id: AgentThreadID, _ binding: AgentTerminalBinding,
                      _ value: Vector, unavailable: Bool, textOverride: String? = nil) async throws -> AgentActionLease {
        let lease = try await core.acquireLease(threadID: id, action: .send, binding: binding,
            textRequest: AgentTextSendRequest(threadID: id, binding: binding, text: textOverride ?? text, queueWhenWorking: false)!)
        try await core.armOutgoing(lease, frontier: unavailable ? .unavailable(for: lease) :
            AgentOutgoingFrontier(actionID: lease.token, serviceEpoch: "epoch", provider: .claude,
                providerSessionID: id.providerSessionID, sourceIdentity: "jsonl:fixture", sourceEnd: value.sourceEnd,
                consistency: .observedPrefix)!)
        try await core.markOutgoingDispatched(lease)
        return lease
    }

    private func status(_ value: AgentStatus, sequence: UInt64, core: AgentCenterRuntime,
                        id: AgentThreadID, binding: AgentTerminalBinding) async throws {
        let kind: AgentLifecycleEventKind = switch value {
        case .working: .userPromptSubmit
        case .idle: .notification
        case .waitingForInput: .permissionRequest
        case .finished: .stop
        case .unavailable: .sessionEnd
        }
        let envelope = try XCTUnwrap(AgentLifecycleEnvelope(version: 9, providerID: .claude,
            event: kind, status: value, providerSessionID: id.providerSessionID, agentPID: 42,
            transcriptRef: "fixture", eventSequence: sequence))
        let accepted = await core.applyLifecycle(envelope, proof: .init(hostID: id.hostID, binding: binding,
            sourceIdentity: "route", processIDs: [42]), expectedSourceIdentity: "route")
        XCTAssertEqual(accepted, .accepted(threadID: id))
    }

    func testSequencedReadsFollowCoreExecutionIncludingExpiryAndMissingThreads() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
            outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        let before = await core.sequencedSnapshot(for: id)
        let lineage = AgentThreadLineage(sourceTurnID: "new-lineage")
        await core.setLineage(lineage, for: id)
        let after = await core.sequencedSnapshot(for: id)
        XCTAssertGreaterThan(after.sequence, before.sequence)
        XCTAssertNil(before.snapshot?.lineage)
        XCTAssertEqual(after.snapshot?.lineage, lineage)
        let lease = try await send(core, id, binding, vector, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertTrue(expired)
        let expiryRead = await core.outgoingReceiptPresentationExpirySnapshot(lease)
        let expiry = try XCTUnwrap(expiryRead)
        XCTAssertGreaterThan(expiry.sequence, after.sequence)
        XCTAssertEqual(expiry.snapshot?.outgoingMessages, [])
        let missingID = AgentThreadID(hostID: id.hostID, providerID: .claude, providerSessionID: "missing")!
        let missing = await core.sequencedSnapshot(for: missingID)
        XCTAssertNil(missing.snapshot)
        XCTAssertGreaterThan(missing.sequence, expiry.sequence, "nil reads must still fence older results")
    }

    func testWorkingRouteReachesHardLimitWithoutAnEventAndStillClaimsLateReceipt() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
            outgoingReceiptPresentationLimit: .seconds(7_200), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        try await status(.working, sequence: 1, core: core, id: id, binding: binding)
        let first = try await send(core, id, binding, vector, unavailable: false)
        try await core.markOutgoingWillSubmit(first)
        await core.releaseLease(first, result: .verified)
        let grace = await core.awaitOutgoingReceiptPresentationExpiry(first)
        XCTAssertFalse(grace, "grace remains a prompt, nonblocking working-status check")
        let before = await core.snapshot(for: id)
        XCTAssertEqual(before?.outgoingMessages?.map(\.status), [.awaitingReceipt])
        let limitWait = Task { await core.awaitOutgoingReceiptPresentationLimit(first) }
        await clock.waitForSleeps(2)
        clock.advance(by: .seconds(7_200))
        let expired = await limitWait.value
        XCTAssertTrue(expired, "a live working process cannot keep the bubble beyond the hard limit")
        let after = await core.outgoingReceiptPresentationExpirySnapshot(first)
        XCTAssertEqual(after?.snapshot?.outgoingMessages, [])
        XCTAssertEqual(after?.snapshot?.summary.status, .working)
        XCTAssertEqual(after?.snapshot?.binding, binding)
        // Keep a competing identical send active while the late receipt lands.
        // The hidden first send still owns it, including after a source reset.
        let second = try await send(core, id, binding, vector, unavailable: false)
        try await core.markOutgoingWillSubmit(second)
        _ = await core.apply(page: page(Array(vector.received.dropFirst(vector.initial.count)), name: "late", from: "initial"), to: id)
        await core.releaseLease(second, result: .failed)
        _ = await core.apply(page: page(vector.compacted, name: "replay", epoch: "reset"), to: id)
        let late = await core.snapshot(for: id)
        XCTAssertEqual(late?.outgoingMessages?.map(\.status), [.unconfirmed], "late receipt must belong to the hidden send")
        let republish = await core.outgoingReceiptPresentationExpirySnapshot(first)
        XCTAssertNil(republish, "a now-matched hidden send has no expiry publication left")
    }

    func testUnprovableDeadWorkingRoutesStillReachHardLimit() async throws {
        for discoveryOnly in [true, false] {
            let clock = AgentReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
                outgoingReceiptPresentationLimit: .seconds(7_200), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let (_, id, binding, vector) = try await fixture(core)
            if discoveryOnly {
                await core.register(.init(id: id, providerName: "Claude", status: .working, availability: .init(content: true,
                    status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
            } else {
                try await status(.working, sequence: 1, core: core, id: id, binding: binding)
            }
            let lease = try await send(core, id, binding, vector, unavailable: true)
            await core.releaseLease(lease, result: .verified)
            if !discoveryOnly { await core.replaceBinding(nil, for: id) }
            // No live route survives discovery-only registration or detach, so
            // occupancy cannot prove retirement even though the process died.
            let retired = await core.reconcileOccupancy(.init(hostID: id.hostID, liveSessionID: binding.liveSessionID,
                carrierGeneration: binding.carrierGeneration, transport: binding.transport,
                tmuxSession: binding.tmuxSession, panes: [], allPaneIDs: []))
            XCTAssertEqual(retired, [])
            if !discoveryOnly { await core.replaceBinding(binding, for: id) }
            let grace = await core.awaitOutgoingReceiptPresentationExpiry(lease)
            XCTAssertFalse(grace)
            let before = await core.snapshot(for: id)
            XCTAssertEqual(before?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
            let limitWait = Task { await core.awaitOutgoingReceiptPresentationLimit(lease) }
            await clock.waitForSleeps(2)
            clock.advance(by: .seconds(7_200))
            let expired = await limitWait.value
            XCTAssertTrue(expired, "missing lifecycle and occupancy evidence must still be bounded")
            let after = await core.outgoingReceiptPresentationExpirySnapshot(lease)
            XCTAssertEqual(after?.snapshot?.outgoingMessages, [])
        }
    }

    func testHardLimitCannotPublishForDisabledSend() async throws {
        for purgeBeforeWait in [true, false] {
            let clock = AgentReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
                outgoingReceiptPresentationLimit: .seconds(7_200), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let (_, id, binding, vector) = try await fixture(core)
            try await status(.working, sequence: 1, core: core, id: id, binding: binding)
            let lease = try await send(core, id, binding, vector, unavailable: true)
            await core.releaseLease(lease, result: .verified)
            let waiter = Task { await core.awaitOutgoingReceiptPresentationLimit(lease) }
            await clock.waitForSleeps(1)
            if purgeBeforeWait {
                await core.setEnabled(false)
                await core.setEnabled(true)
            } else {
                // Memory pressure preserves acknowledged sends and their fence.
                await core.memoryWarning()
            }
            clock.advance(by: .seconds(7_200))
            let expired = await waiter.value
            XCTAssertEqual(expired, !purgeBeforeWait)
            if !purgeBeforeWait { await core.setEnabled(false); await core.setEnabled(true) }
            let stale = await core.outgoingReceiptPresentationExpirySnapshot(lease)
            XCTAssertNil(stale)
        }
        // Also cover removal after the timer has already returned true.
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero, outgoingReceiptPresentationLimit: .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        let lease = try await send(core, id, binding, vector, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        let expired = await core.awaitOutgoingReceiptPresentationLimit(lease)
        XCTAssertTrue(expired)
        await core.setEnabled(false)
        await core.setEnabled(true)
        let stale = await core.outgoingReceiptPresentationExpirySnapshot(lease)
        XCTAssertNil(stale, "publication must revalidate the exact retained send after a privacy purge")
    }

    func testProductionMarkerExcludesPromptObservedDuringFinalProof() async throws {
        for unavailable in [false, true] {
            let (core, id, binding, vector) = try await fixture()
            let lease = try await send(core, id, binding, vector, unavailable: unavailable)
            _ = await core.apply(page: page(Array(vector.received.dropFirst(vector.initial.count)), name: "before-key", from: "initial"), to: id)
            try await core.markOutgoingWillSubmit(lease)
            await core.releaseLease(lease, result: .verified)
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [unavailable ? .sentUnconfirmed : .awaitingReceipt],
                "a production marker must not claim an identical prompt already observed before Return")
        }
    }

    func testPreKeyMarkerCannotClaimAfterFailedKeyResult() async throws {
        for unavailable in [false, true] {
            let (core, id, binding, vector) = try await fixture()
            let lease = try await send(core, id, binding, vector, unavailable: unavailable)
            try await core.markOutgoingWillSubmit(lease)
            _ = await core.apply(page: page(Array(vector.received.dropFirst(vector.initial.count)), name: "after-marker", from: "initial"), to: id)
            await core.releaseLease(lease, result: .failed)
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.unconfirmed])
        }
    }

    func testPreKeyMarkerPreservesExistingClaudeImageDepartureClaim() async throws {
        for unavailable in [false, true] {
            let (core, id, binding, vector) = try await fixture()
            let lease = try await send(core, id, binding, vector, unavailable: unavailable, textOverride: "\"/tmp/a.png\"")
            let offset = vector.sourceEnd + 50
            let record = AgentProjectionRecord(sequence: (vector.initial.map(\.sequence).max() ?? 0) + 1, recordID: "image",
                record: .object(["type": .string("message"), "provider": .string("claude"), "role": .string("user"),
                    "blocks": .array([.object(["type": .string("text"), "text": .string("[Image #1]")]),
                        .object(["type": .string("attachment"), "name": .string("Image"), "mediaType": .string("image")])])]),
                sourceOffset: offset, receiptSourceIdentity: "jsonl:fixture", receiptSourceOffset: offset)!
            _ = await core.apply(page: page([record], name: "image", from: "initial"), to: id)
            try await core.markOutgoingWillSubmit(lease)
            await core.releaseLease(lease, result: .verified)
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.observed], "image departure keeps HEAD's earlier claim window")
        }
    }

    func testInternalSnapshotCannotSwallowExpiryPublication() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        let lease = try await send(core, id, binding, vector, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        let internalRead = await core.snapshot(for: id)
        XCTAssertEqual(internalRead?.outgoingMessages, [])
        let publishes = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertTrue(publishes, "the waiter must report expiry even when an internal reader latched it first")
    }

    func testRetiredWorkingRouteExpiresBeforeOrAfterDeadline() async throws {
        for retireBeforeDeadline in [false, true] {
            let clock = AgentReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: retireBeforeDeadline ? .seconds(300) : .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let (_, id, binding, vector) = try await fixture(core)
            try await status(.working, sequence: 1, core: core, id: id, binding: binding)
            let lease = try await send(core, id, binding, vector, unavailable: true)
            await core.releaseLease(lease, result: .verified)
            if !retireBeforeDeadline {
                let live = await core.awaitOutgoingReceiptPresentationExpiry(lease)
                XCTAssertFalse(live, "a live working route still blocks expiry")
            }
            let retired = await core.reconcileOccupancy(.init(hostID: id.hostID, liveSessionID: binding.liveSessionID,
                carrierGeneration: binding.carrierGeneration, transport: binding.transport,
                tmuxSession: binding.tmuxSession, panes: [], allPaneIDs: []))
            XCTAssertEqual(retired, [id])
            if retireBeforeDeadline {
                clock.advance(by: .seconds(300))
                let publishes = await core.awaitOutgoingReceiptPresentationExpiry(lease)
                XCTAssertTrue(publishes, "the deadline must publish after a working route retires")
            }
            let snapshot = await core.snapshot(for: id)
            XCTAssertNil(snapshot?.binding)
            XCTAssertEqual(snapshot?.summary.status, .working, "retained historical status is not live process evidence")
            XCTAssertEqual(snapshot?.outgoingMessages, [], "retained working must not strand a dead session's send")
        }
    }

    func testDiscoveryOnlyBoundWorkingRouteStillKeepsBubble() async throws {
        // A hookless route's status comes from discovery: it has a binding but
        // no lifecycle route identity, and its "working" is still current.
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        await core.register(.init(id: id, providerName: "Claude", status: .working, availability: .init(content: true,
            status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let lease = try await send(core, id, binding, vector, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertFalse(expired, "a bound discovery route reporting working must keep the sent text")
        let snapshot = await core.snapshot(for: id)
        XCTAssertNotNil(snapshot?.binding)
        XCTAssertEqual(snapshot?.summary.status, .working)
        XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
    }

    func testDetachedCarrierKeepsWorkingBubbleUntilTheAgentIsIdle() async throws {
        // Leaving the terminal unregisters the session source and clears the
        // binding, but the agent keeps working in tmux with the prompt queued.
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        try await status(.working, sequence: 1, core: core, id: id, binding: binding)
        let lease = try await send(core, id, binding, vector, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        await core.replaceBinding(nil, for: id)
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertFalse(expired, "a detached carrier proves nothing about the remote agent")
        let detached = await core.snapshot(for: id)
        XCTAssertNil(detached?.binding)
        XCTAssertEqual(detached?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
        // Reconnecting brings a new carrier generation; its idle frame settles it.
        let reattached = AgentTerminalBinding(liveSessionID: binding.liveSessionID, carrierGeneration: 2,
            incarnation: binding.incarnation, transport: binding.transport, tmuxSession: binding.tmuxSession,
            windowID: binding.windowID, paneID: binding.paneID, agentPID: binding.agentPID, capabilities: binding.capabilities)
        await core.replaceBinding(reattached, for: id)
        try await status(.idle, sequence: 2, core: core, id: id, binding: reattached)
        let idle = await core.snapshot(for: id)
        XCTAssertEqual(idle?.outgoingMessages, [], "reattached and idle, the bubble settles")
    }

    func testInventoryRebindAfterRetirementStillExpires() async throws {
        // Android inventory rebinds a stored conversation with an observe-only,
        // PID-less binding; that is not evidence of a running turn.
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, vector) = try await fixture(core)
        try await status(.working, sequence: 1, core: core, id: id, binding: binding)
        let lease = try await send(core, id, binding, vector, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        let retired = await core.reconcileOccupancy(.init(hostID: id.hostID, liveSessionID: binding.liveSessionID,
            carrierGeneration: binding.carrierGeneration, transport: binding.transport,
            tmuxSession: binding.tmuxSession, panes: [], allPaneIDs: []))
        XCTAssertEqual(retired, [id])
        let observation = AgentTerminalBinding(liveSessionID: binding.liveSessionID, carrierGeneration: binding.carrierGeneration,
            incarnation: AgentIncarnationToken("inventory")!, transport: binding.transport,
            tmuxSession: nil, windowID: nil, paneID: nil, agentPID: nil, capabilities: [.observe])
        await core.register(.init(id: id, providerName: "Claude", availability: .init(content: true, status: true,
            actions: false, spawn: false, fork: false, search: true)), binding: observation)
        clock.advance(by: .seconds(300))
        let publishes = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertTrue(publishes, "an inventory rebind must not revive a retired route's working status")
        let snapshot = await core.snapshot(for: id)
        XCTAssertNotNil(snapshot?.binding)
        XCTAssertEqual(snapshot?.summary.status, .working)
        XCTAssertEqual(snapshot?.outgoingMessages, [])
    }

    func testWorkingAtDeadlineKeepsBubbleAndIdleLaterHidesWithoutAnotherPage() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, value) = try await fixture(core)
        try await status(.working, sequence: 1, core: core, id: id, binding: binding)
        let lease = try await send(core, id, binding, value, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        clock.advance(by: .seconds(300))
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertFalse(expired, "working at the deadline must keep the sent text visible")
        let working = await core.snapshot(for: id)
        XCTAssertEqual(working?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
        try await status(.idle, sequence: 2, core: core, id: id, binding: binding)
        let idle = await core.snapshot(for: id)
        XCTAssertEqual(idle?.outgoingMessages, [], "the status snapshot must settle without another page")
    }

    func testIdleBeforeDeadlineWaitsForGraceAndTimerSettlesWithoutAnotherEvent() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, value) = try await fixture(core)
        let lease = try await send(core, id, binding, value, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        try await status(.idle, sequence: 1, core: core, id: id, binding: binding)
        let before = await core.snapshot(for: id)
        XCTAssertEqual(before?.outgoingMessages?.map(\.status), [.sentUnconfirmed], "idle alone cannot end the grace period")
        clock.advance(by: .seconds(300))
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertTrue(expired)
        let after = await core.snapshot(for: id)
        XCTAssertEqual(after?.outgoingMessages, [])
    }

    func testWorkingIdleWorkingBeforeDeadlineDoesNotLatchAnEarlySettlement() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, value) = try await fixture(core)
        try await status(.working, sequence: 1, core: core, id: id, binding: binding)
        let lease = try await send(core, id, binding, value, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        try await status(.idle, sequence: 2, core: core, id: id, binding: binding)
        let idle = await core.snapshot(for: id)
        XCTAssertEqual(idle?.outgoingMessages?.count, 1)
        try await status(.working, sequence: 3, core: core, id: id, binding: binding)
        clock.advance(by: .seconds(300))
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertFalse(expired, "an idle interval before grace ends cannot hide a later working send")
        let working = await core.snapshot(for: id)
        XCTAssertEqual(working?.outgoingMessages?.count, 1)
        try await status(.finished, sequence: 4, core: core, id: id, binding: binding)
        let completed = await core.snapshot(for: id)
        XCTAssertEqual(completed?.outgoingMessages, [], "a later completed turn settles through its status snapshot")
        try await status(.working, sequence: 5, core: core, id: id, binding: binding)
        let next = await core.snapshot(for: id)
        XCTAssertEqual(next?.outgoingMessages, [], "a settled old send must not reappear on the next turn")
    }

    func testOneSnapshotDecidesVisibilityFromOneInstant() async throws {
        // A snapshot that hid the bubble without latching it would let a
        // later working frame bring it back. Every policy read below moves the
        // clock 6 s, so two reads in one snapshot would straddle the 10 s grace.
        let clock = AgentSteppingReceiptClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(10),
            outgoingReceiptPresentationNow: { clock.next() })
        let (_, id, binding, value) = try await fixture(core)
        try await status(.idle, sequence: 1, core: core, id: id, binding: binding)
        let lease = try await send(core, id, binding, value, unavailable: true)
        await core.releaseLease(lease, result: .verified)
        clock.step = .seconds(6)
        let first = await core.snapshot(for: id)
        clock.step = .zero
        XCTAssertEqual(first?.outgoingMessages?.count, 1, "one instant before grace keeps the bubble")
        try await status(.working, sequence: 2, core: core, id: id, binding: binding)
        let second = await core.snapshot(for: id)
        XCTAssertEqual(second?.outgoingMessages?.count, 1, "an unlatched bubble stays visible while working")
    }

    func testExpiryStatusTableIncludesUnavailableWithoutAnyLifecycle() async throws {
        // One literal table in shared Core; no platform policy twin.
        for (value, hides) in [(AgentStatus.working, false), (.idle, true), (.waitingForInput, true),
                               (.finished, true), (.unavailable, true)] {
            let clock = AgentReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let (_, id, binding, vector) = try await fixture(core)
            let lease = try await send(core, id, binding, vector, unavailable: true)
            await core.releaseLease(lease, result: .verified)
            // Leave unavailable entirely hook-free: it is the default for a
            // registered thread whose lifecycle capability has no data.
            if value != .unavailable { try await status(value, sequence: 1, core: core, id: id, binding: binding) }
            let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
            XCTAssertEqual(expired, hides, "\(value)")
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.summary.status, value)
            XCTAssertEqual(snapshot?.outgoingMessages?.count, hides ? 0 : 1, "\(value)")
        }
    }

    func testQueuedHumanPromptReceivedBeforeFinalResultDoesNotRemainStuck() async throws {
        for unavailable in [false, true] {
            let (core, id, binding, value) = try await fixture()
            let lease = try await send(core, id, binding, value, unavailable: unavailable)
            try await core.markOutgoingWillSubmit(lease)
            let accepted = await core.apply(page: page(Array(value.received.dropFirst(value.initial.count)), name: "received", from: "initial"), to: id)
            XCTAssertTrue(accepted.accepted)
            await core.releaseLease(lease, result: .verified)
            let snapshot = await core.snapshot(for: id)
            XCTAssertTrue(snapshot?.messages.contains { $0.recordID == "df30dd35-be99-4bc0-b433-3ef7b5dc7f78" && $0.role == .user } == true)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.observed], "queued human prompt stays stuck (unavailable=\(unavailable))")
            _ = await core.apply(page: page(value.compacted, name: "compacted", epoch: "reset"), to: id)
            let reset = await core.snapshot(for: id)
            XCTAssertEqual(reset?.outgoingMessages?.map(\.status), [.observed], "sourceReset must preserve the receipt claim")
        }
    }

    func testDispatchWithoutSubmitAcknowledgmentStillCannotClaimAnEarlyPrompt() async throws {
        for unavailable in [false, true] {
            let (core, id, binding, value) = try await fixture()
            let lease = try await send(core, id, binding, value, unavailable: unavailable)
            _ = await core.apply(page: page(Array(value.received.dropFirst(value.initial.count)), name: "received", from: "initial"), to: id)
            await core.releaseLease(lease, result: .verified)
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [unavailable ? .sentUnconfirmed : .awaitingReceipt])
        }
    }

    func testExactQueuedRecordAfterAcknowledgmentSettlesAcrossEveryTransport() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for unavailable in [false, true] {
                let (core, id, binding, value) = try await fixture(transport: transport)
                let lease = try await send(core, id, binding, value, unavailable: unavailable)
                try await core.markOutgoingWillSubmit(lease)
                await core.releaseLease(lease, result: .verified)
                _ = await core.apply(page: page(Array(value.received.dropFirst(value.initial.count)), name: "received", from: "initial"), to: id)
                let snapshot = await core.snapshot(for: id)
                XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.observed], "\(transport) / \(unavailable)")
            }
        }
    }

    func testUnavailableFrontierCannotRematchAfterSourceResetButDoesExpire() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, value) = try await fixture(core)
        let lease = try await send(core, id, binding, value, unavailable: true)
        try await core.markOutgoingWillSubmit(lease)
        await core.releaseLease(lease, result: .verified)
        // The phone can return after absorption/compaction with a new reader
        // epoch. An unavailable frontier supplies no physical send boundary
        // with which to correlate this historical record safely.
        _ = await core.apply(page: page(value.compacted, name: "resumed", epoch: "reset"), to: id)
        let pending = await core.snapshot(for: id)
        XCTAssertEqual(pending?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
        clock.advance(by: .seconds(300))
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertTrue(expired)
        let settled = await core.snapshot(for: id)
        XCTAssertEqual(settled?.outgoingMessages, [], "expiry hides uncertainty without inventing a receipt")
    }

    func testOpeningQueuedPromptOfANewTranscriptCanArriveDuringSubmitAcknowledgment() async throws {
        let (core, id, binding, value) = try await fixture(loaded: false)
        let lease = try await send(core, id, binding, value, unavailable: true)
        let prompt = try XCTUnwrap(value.received.first { $0.recordID == "df30dd35-be99-4bc0-b433-3ef7b5dc7f78" })
        try await core.markOutgoingWillSubmit(lease)
        _ = await core.apply(page: page([prompt], name: "opening"), to: id)
        await core.releaseLease(lease, result: .verified)
        let snapshot = await core.snapshot(for: id)
        XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.observed])
    }

    func testSubmitAcknowledgmentCannotBorrowAQueuedPromptHeldBeforeDispatch() async throws {
        for unavailable in [false, true] {
            let (core, id, binding, value) = try await fixture()
            _ = await core.apply(page: page(value.received, name: "already-held", epoch: "epoch"), to: id)
            let lease = try await send(core, id, binding, value, unavailable: unavailable)
            try await core.markOutgoingWillSubmit(lease)
            await core.releaseLease(lease, result: .verified)
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [unavailable ? .sentUnconfirmed : .awaitingReceipt])
        }
    }

    func testOnlyAcknowledgedSendsExpireAndExpiryPublishesWithoutTranscriptProgress() async throws {
        // One case table, executed by the shared runtime used on both phones.
        for (result, expires, statuses) in [
            (AgentActionResultStatus.verified, true, [AgentOutgoingMessage.Status]()),
            (.failed, false, [.unconfirmed]),
            (.notSent, false, [])
        ] {
            let clock = AgentReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let (_, id, binding, value) = try await fixture(core)
            let lease = try await send(core, id, binding, value, unavailable: true)
            try await core.markOutgoingWillSubmit(lease)
            await core.releaseLease(lease, result: result)
            clock.advance(by: .seconds(300))
            let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
            XCTAssertEqual(expired, expires)
            let snapshot = await core.snapshot(for: id)
            XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), statuses)
        }
    }

    func testReceiptRemainsEligibleBeforeExpiryAndAClaimSurvivesItsHiddenPresentation() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300), outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, value) = try await fixture(core)
        let lease = try await send(core, id, binding, value, unavailable: false)
        try await core.markOutgoingWillSubmit(lease)
        await core.releaseLease(lease, result: .verified)
        let waiting = await core.snapshot(for: id)
        XCTAssertEqual(waiting?.outgoingMessages?.map(\.status), [.awaitingReceipt])
        _ = await core.apply(page: page(Array(value.received.dropFirst(value.initial.count)), name: "received", from: "initial"), to: id)
        let observed = await core.snapshot(for: id)
        XCTAssertEqual(observed?.outgoingMessages?.map(\.status), [.observed])
        clock.advance(by: .seconds(300))
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(lease)
        XCTAssertFalse(expired, "an observed prompt needs no expiry publication")
    }

    func testExpiryDoesNotBlockALatePhysicalReceiptOrReplayItsClaimToAnotherSend() async throws {
        let clock = AgentReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero, outgoingReceiptPresentationNow: { clock.now },
                outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (_, id, binding, value) = try await fixture(core)
        let first = try await send(core, id, binding, value, unavailable: false)
        try await core.markOutgoingWillSubmit(first)
        await core.releaseLease(first, result: .verified)
        let expired = await core.awaitOutgoingReceiptPresentationExpiry(first)
        XCTAssertTrue(expired)
        // A second identical action is still in flight when the first send's
        // delayed receipt arrives. Its claimed offset must stay reserved.
        let second = try await send(core, id, binding, value, unavailable: false)
        try await core.markOutgoingWillSubmit(second)
        _ = await core.apply(page: page(Array(value.received.dropFirst(value.initial.count)), name: "late", from: "initial"), to: id)
        await core.releaseLease(second, result: .failed)
        _ = await core.apply(page: page(value.compacted, name: "replay", epoch: "reset"), to: id)
        let snapshot = await core.snapshot(for: id)
        XCTAssertEqual(snapshot?.outgoingMessages?.map(\.status), [.unconfirmed])
    }
}

/// Frozen elapsed time with explicit sleep-registration/cancellation barriers.
/// XCTest timeouts are watchdogs only; elapsed policy time advances explicitly.
/// Each read advances by `step`, so a caller sampling it twice sees two instants.
private final class AgentSteppingReceiptClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var stepValue: Duration = .zero
    var step: Duration {
        get { lock.withLock { stepValue } }
        set { lock.withLock { stepValue = newValue } }
    }
    func next() -> ContinuousClock.Instant { lock.withLock { instant += stepValue; return instant } }
}

final class AgentReceiptTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var sleepers: [UUID: (ContinuousClock.Instant, CheckedContinuation<Void, Error>)] = [:]
    private var starts = 0
    private var cancellations = 0
    private var startObservers: [(Int, XCTestExpectation)] = []
    private var cancelObservers: [(Int, XCTestExpectation)] = []
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    var pendingSleeps: Int { lock.withLock { sleepers.count } }

    func advance(by duration: Duration) {
        let ready: [CheckedContinuation<Void, Error>] = lock.withLock {
            instant += duration
            let ids = sleepers.filter { $0.value.0 <= instant }.map(\.key)
            return ids.compactMap { sleepers.removeValue(forKey: $0)?.1 }
        }
        ready.forEach { $0.resume() }
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: Bool = lock.withLock {
                    let immediate = Task.isCancelled || deadline <= instant
                    if !immediate { sleepers[id] = (deadline, continuation) }
                    // Publish the phase only after committing the registration:
                    // a woken destroy test can now cancel a registered sleeper.
                    starts += 1
                    startObservers.filter { $0.0 <= starts }.forEach { $0.1.fulfill() }
                    startObservers.removeAll { $0.0 <= starts }
                    return immediate
                }
                if immediate {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume() }
                }
            }
        }, onCancel: {
            let continuation = self.lock.withLock {
                let removed = self.sleepers.removeValue(forKey: id)?.1
                if removed != nil {
                    self.cancellations += 1
                    self.cancelObservers.filter { $0.0 <= self.cancellations }.forEach { $0.1.fulfill() }
                    self.cancelObservers.removeAll { $0.0 <= self.cancellations }
                }
                return removed
            }
            continuation?.resume(throwing: CancellationError())
        })
        try Task.checkCancellation()
    }

    func waitForSleeps(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let expectation = XCTestExpectation(description: "sleep registration \(count)")
        lock.withLock {
            if starts >= count { expectation.fulfill() }
            else { startObservers.append((count, expectation)) }
        }
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
        XCTAssertEqual(result, .completed, file: file, line: line)
    }

    func waitForCancellations(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let expectation = XCTestExpectation(description: "sleep cancellation \(count)")
        lock.withLock {
            if cancellations >= count { expectation.fulfill() }
            else { cancelObservers.append((count, expectation)) }
        }
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
        XCTAssertEqual(result, .completed, file: file, line: line)
    }
}
