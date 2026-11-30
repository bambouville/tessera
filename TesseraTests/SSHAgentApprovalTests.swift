import Foundation
import TesseraCore
import XCTest
import LocalAuthentication
import NIOCore
import NIOEmbedded
import NIOSSH
import SwiftData
@testable import Tessera

@MainActor
final class SSHAgentApprovalTests: XCTestCase {
    func testAdmissionIsBoundedAndReleased() throws {
        let admission = SSHAgentAdmission()
        let owner = UUID()
        let tickets = try (0..<4).map { _ in try XCTUnwrap(admission.reserve(owner: owner)) }
        XCTAssertNil(admission.reserve(owner: owner))
        admission.cancel(owner: owner)
        XCTAssertTrue(tickets.allSatisfy { !$0.isValid })
        tickets.forEach { admission.release($0) }
        let next = try XCTUnwrap(admission.reserve(owner: owner))
        admission.release(next)
    }
    func testInactiveHostDisabledAndKeyNotAllowedNeverEvaluate() async throws {
        let calls = AgentEvaluationCounter()
        let gate = SSHAgentApprovalGate { _ in await calls.record(); return .userCancelled }
        let publicKey = Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32]) + Data(repeating: 7, count: 32)
        for denied in 0..<3 {
            var policy = SSHAgentPolicy(hostEnabled: true, supportsTransport: true, serverAccepted: true,
                appActive: true, deviceUnlocked: true, sessionVisible: true)
            var identity = SSHAgentIdentity(id: "fixture", publicKey: publicKey, name: "fixture", allowed: true)
            if denied == 0 { policy.appActive = false }
            if denied == 1 { policy.hostEnabled = false }
            if denied == 2 { identity.allowed = false }
            let frozenPolicy = policy
            let keys = [identity]
            let ticket = SSHAgentTicket(owner: UUID())
            let result = await gate.approve(ticket: ticket, reason: "fixture", stillAllowed: {
                frozenPolicy.signingRefusal(publicKey: publicKey, flags: 0, identities: keys, pendingSigns: 0) == nil
            })
            XCTAssertNil(result)
            ticket.finish()
        }
        let count = await calls.count
        XCTAssertEqual(count, 0)
    }
    func testDeclineAndCancelledTicketNeverReturnAuthorization() async {
        let gate = SSHAgentApprovalGate { _ in .userCancelled }
        let ticket = SSHAgentTicket(owner: UUID())
        let declined = await gate.approve(ticket: ticket, reason: "fixture", stillAllowed: { true })
        XCTAssertNil(declined)
        ticket.cancel()
        let cancelled = await gate.approve(ticket: ticket, reason: "fixture", stillAllowed: { true })
        XCTAssertNil(cancelled)
    }
    func testOnePromptAtATimeAndNoCachedApproval() async {
        let counter = AgentEvaluationCounter()
        let gate = SSHAgentApprovalGate { _ in
            await counter.begin()
            try? await Task.sleep(for: .milliseconds(20))
            await counter.end()
            return .authenticated(BiometricAuthorization(context: LAContext()))
        }
        let first = SSHAgentTicket(owner: UUID()), second = SSHAgentTicket(owner: UUID())
        async let a = gate.approve(ticket: first, reason: "one", stillAllowed: { true })
        async let b = gate.approve(ticket: second, reason: "two", stillAllowed: { true })
        let results = await (a,b)
        XCTAssertNotNil(results.0)
        XCTAssertNotNil(results.1)
        let maximum = await counter.maximum
        let count = await counter.count
        XCTAssertEqual(maximum, 1)
        XCTAssertEqual(count, 2)
        first.finish(); second.finish()
    }
}

private actor AgentEvaluationCounter {
    var count = 0
    var active = 0
    var maximum = 0
    func record() { count += 1 }
    func begin() { count += 1; active += 1; maximum = max(maximum, active) }
    func end() { active -= 1 }
}

extension SSHAgentApprovalTests {
    func testCancellationAndCompletionClaimAreMutuallyExclusive() throws {
        let admission = SSHAgentAdmission()
        let cancelled = try XCTUnwrap(admission.reserve(owner: UUID()))
        cancelled.cancel()
        XCTAssertFalse(admission.release(cancelled))
        let completed = try XCTUnwrap(admission.reserve(owner: UUID()))
        XCTAssertTrue(admission.release(completed))
        completed.cancel()
        XCTAssertFalse(completed.isValid)
    }
}

extension SSHAgentApprovalTests {
    func testInFlightCancellationReachesThePromptEvaluator() async {
        let started = AsyncStream<Void>.makeStream()
        let probe = AgentCancellationProbe()
        let gate = SSHAgentApprovalGate { _ in
            await withTaskCancellationHandler {
                started.continuation.yield(())
                try? await Task.sleep(for: .seconds(1))
                return .userCancelled
            } onCancel: { probe.mark() }
        }
        let ticket = SSHAgentTicket(owner: UUID())
        let evaluation = Task { await gate.approve(ticket: ticket, reason: "fixture", stillAllowed: { true }) }
        for await _ in started.stream { break }
        ticket.cancel()
        let result = await evaluation.value
        XCTAssertNil(result)
        XCTAssertTrue(probe.wasCancelled)
        ticket.finish()
    }
}

private final class AgentCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func mark() { lock.withLock { cancelled = true } }
}


extension SSHAgentApprovalTests {
    func testReplyAdmissionSurvivesCompletedWorkUntilWriteCompletion() throws {
        let admission = SSHAgentAdmission()
        let tickets = try (0..<4).map { _ in try XCTUnwrap(admission.reserve(owner: UUID())) }
        tickets.forEach { admission.workStarted($0); admission.workFinished($0) }
        XCTAssertNil(admission.reserve(owner: UUID()))
        admission.release(tickets[0])
        let next = try XCTUnwrap(admission.reserve(owner: UUID()))
        admission.release(next)
        tickets.dropFirst().forEach { admission.release($0) }
    }
}


extension SSHAgentApprovalTests {
    func testReadsNextAgentFrameWhileFirstRequestWaits() async throws {
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        let handler = SSHAgentChannelHandler(owner: UUID(), admission: SSHAgentAdmission()) {
            for await _ in hold.stream { break }
            return nil
        }
        let channel = await NIOAsyncTestingChannel(handler: handler)
        let probe = AgentReadProbe()
        try await channel.pipeline.addHandler(probe, position: .first).get()
        try await channel.connect(to: .init(unixDomainSocketPath: "/agent-pipeline")).get()
        await channel.testingEventLoop.run()
        try await channel.eventLoop.submit {
            probe.reads = 0
            channel.pipeline.fireChannelRead(NIOAny(SSHChannelData(type: .channel,
                data: .byteBuffer(ByteBuffer(bytes: [0,0,0,1,11])))))
        }.get()
        await channel.testingEventLoop.run()
        let reads = try await channel.eventLoop.submit { probe.reads }.get()
        XCTAssertGreaterThan(reads, 0)
        hold.continuation.finish()
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }

    func testRealHandlerHoldsAdmissionUntilReplyDrains() async throws {
        let admission = SSHAgentAdmission()
        let held = try (0..<3).map { _ in try XCTUnwrap(admission.reserve(owner: UUID())) }
        defer { held.forEach { admission.release($0) } }
        let handler = SSHAgentChannelHandler(owner: UUID(), admission: admission) { nil }
        let channel = await NIOAsyncTestingChannel(handler: handler)
        try await channel.connect(to: .init(unixDomainSocketPath: "/agent-admission")).get()
        do {
            try await channel.eventLoop.submit {
                channel.pipeline.fireChannelRead(NIOAny(SSHChannelData(type: .channel,
                    data: .byteBuffer(ByteBuffer(bytes: [0,0,0,1,27])))))
                channel.isWritable = false
            }.get()
            for _ in 0..<1000 {
                if try await channel.eventLoop.submit({ handler.hasPendingReply }).get() { break }
                await Task.yield()
            }
            let pending = try await channel.eventLoop.submit { handler.hasPendingReply }.get()
            XCTAssertTrue(pending)
            XCTAssertNil(admission.reserve(owner: UUID()))
            let undrained = try await channel.readOutbound(as: SSHChannelData.self)
            XCTAssertNil(undrained)
            let second = await NIOAsyncTestingChannel(handler: SSHAgentChannelHandler(owner: UUID(), admission: admission) { nil })
            try await second.connect(to: .init(unixDomainSocketPath: "/agent-overflow")).get()
            try await second.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: [0,0,0,1,27]))))
            XCTAssertFalse(second.isActive)
            _ = try await second.finish(acceptAlreadyClosed: true)
            channel.isWritable = true
            channel.pipeline.fireChannelWritabilityChanged()
            await channel.testingEventLoop.run()
            let response = try await channel.readOutbound(as: SSHChannelData.self)
            XCTAssertNotNil(response)
            XCTAssertTrue(channel.isActive)
            let next = try XCTUnwrap(admission.reserve(owner: UUID()))
            admission.release(next)
        } catch { _ = try? await channel.finish(acceptAlreadyClosed: true); throw error }
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }

    func testUnrelatedSavePreservesRealHandlerReplyAwaitingCredit() async throws {
        let container = try TesseraModelContainer.make(inMemory: true)
        let context = ModelContext(container)
        let store = SSHAgentDeviceStore()
        store.configure(context)
        let host = PersistedHost(name: "fixture", address: "fixture.invalid")
        context.insert(host)
        try HostAgentForwardingSettings.setEnabled(true, for: host.id, in: context)
        try context.save()
        let admission = SSHAgentAdmission.shared
        let policy = SSHAgentPolicy(hostEnabled: true, supportsTransport: true, serverAccepted: true,
            appActive: true, deviceUnlocked: true, sessionVisible: true)
        let frozen = SSHAgentSnapshot(hostID: host.id, authorityBinding: store.binding(for: host.id), policy: policy, hostName: host.name, address: host.address, keys: [])
        let handler = SSHAgentChannelHandler(owner: UUID(), admission: admission,
            trackAuthority: { ticket, snapshot, keyID, admission in store.track(ticket, snapshot: snapshot, keyID: keyID, admission: admission) }) { frozen }
        let channel = await NIOAsyncTestingChannel(handler: handler)
        try await channel.connect(to: .init(unixDomainSocketPath: "/agent-unrelated-save")).get()
        do {
            try await channel.eventLoop.submit {
                channel.pipeline.fireChannelRead(NIOAny(SSHChannelData(type: .channel,
                    data: .byteBuffer(ByteBuffer(bytes: [0,0,0,1,11])))))
                channel.isWritable = false
            }.get()
            for _ in 0..<1000 {
                if try await channel.eventLoop.submit({ handler.hasPendingReply }).get() { break }
                await Task.yield()
            }
            let pending = try await channel.eventLoop.submit { handler.hasPendingReply }.get()
            XCTAssertTrue(pending)
            host.osHint = "darwin"
            try context.save()
            SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
            await channel.testingEventLoop.run()
            XCTAssertTrue(channel.isActive)
            channel.isWritable = true
            channel.pipeline.fireChannelWritabilityChanged()
            await channel.testingEventLoop.run()
            let reply = try await channel.readOutbound(as: SSHChannelData.self)
            XCTAssertNotNil(reply)
            XCTAssertTrue(channel.isActive)
        } catch { _ = try? await channel.finish(acceptAlreadyClosed: true); throw error }
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }

    func testOnlyChangedSwiftDataAuthorityRevokesPendingTickets() async throws {
        let container = try TesseraModelContainer.make(inMemory: true)
        let context = ModelContext(container)
        let store = SSHAgentDeviceStore()
        store.configure(context)
        let publicKey = Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32]) + Data(repeating: 7, count: 32)
        let key = StoredKey(name: "fixture", authorizedKeysLine: "ssh-ed25519 \(publicKey.base64EncodedString())", agentForwarding: true)
        let first = PersistedHost(name: "first", address: "first.invalid")
        let other = PersistedHost(name: "other", address: "other.invalid")
        context.insert(key); context.insert(first); context.insert(other)
        try HostAgentForwardingSettings.setEnabled(true, for: first.id, in: context)
        try HostAgentForwardingSettings.setEnabled(true, for: other.id, in: context)
        try context.save()
        let admission = SSHAgentAdmission.shared
        let ticket = try XCTUnwrap(admission.reserve(owner: UUID()))
        defer { admission.release(ticket) }
        XCTAssertTrue(store.track(ticket, hostID: first.id, keyID: key.id, admission: admission))
        let started = AsyncStream<Void>.makeStream()
        let probe = AgentCancellationProbe()
        let gate = SSHAgentApprovalGate { _ in
            await withTaskCancellationHandler {
                started.continuation.yield(())
                try? await Task.sleep(for: .seconds(60))
                return .userCancelled
            } onCancel: { probe.mark() }
        }
        let approving = Task { await gate.approve(ticket: ticket, reason: "fixture", stillAllowed: { true }) }
        for await _ in started.stream { break }
        defer { approving.cancel(); started.continuation.finish() }
        // OS hints and notes do not change any authority projection.
        first.osHint = "darwin"
        try context.save()
        SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
        XCTAssertTrue(ticket.isValid)
        XCTAssertFalse(probe.wasCancelled)
        try HostAgentForwardingSettings.setEnabled(false, for: other.id, in: context)
        try context.save()
        SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
        XCTAssertTrue(ticket.isValid)
        try HostAgentForwardingSettings.setEnabled(false, for: first.id, in: context)
        try context.save()
        SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
        XCTAssertFalse(ticket.isValid)
        let denied = await approving.value
        XCTAssertNil(denied)
        XCTAssertTrue(probe.wasCancelled)
        try HostAgentForwardingSettings.setEnabled(true, for: first.id, in: context)
        try context.save()
        let deleting = try XCTUnwrap(admission.reserve(owner: UUID()))
        defer { admission.release(deleting) }
        XCTAssertTrue(store.track(deleting, hostID: first.id, keyID: key.id, admission: admission))
        context.delete(key)
        try context.save()
        SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
        XCTAssertFalse(deleting.isValid)
    }
}


extension SSHAgentApprovalTests {
    func testLateConnectionRetirementCannotConsumeReplacementCapability() {
        let first = UUID(), replacement = UUID()
        let firstCapability = NSObject(), replacementCapability = NSObject()
        var slot = SSHAgentCapabilitySlot<NSObject>()
        slot.install(owner: first, capability: firstCapability)
        XCTAssertTrue(slot.take(owner: first) === firstCapability)
        slot.install(owner: replacement, capability: replacementCapability)
        // A's suspended PTY cleanup arrives after disconnect and B's reconnect.
        XCTAssertNil(slot.take(owner: first))
        XCTAssertEqual(slot.current?.owner, replacement)
        XCTAssertTrue(slot.current?.capability === replacementCapability)
        XCTAssertTrue(slot.take(owner: replacement) === replacementCapability)
        XCTAssertNil(slot.current)
    }
}


extension SSHAgentApprovalTests {
    func testIdentitiesSnapshotRevokedBeforeTrackingNeverListsOldKey() async throws {
        try await assertSnapshotInterleaving(sign: false, replaceKey: false)
    }

    func testSignSnapshotSameIDReplacementBeforeTrackingIsRefused() async throws {
        try await assertSnapshotInterleaving(sign: true, replaceKey: true)
    }

    private func assertSnapshotInterleaving(sign: Bool, replaceKey: Bool) async throws {
        let container = try TesseraModelContainer.make(inMemory: true)
        let context = ModelContext(container)
        let store = SSHAgentDeviceStore()
        store.configure(context)
        let host = PersistedHost(name: "fixture", address: "fixture.invalid")
        let blob = Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32]) + Data(repeating: 7, count: 32)
        let key = StoredKey(name: "A", authorizedKeysLine: "ssh-ed25519 \(blob.base64EncodedString())", agentForwarding: true)
        context.insert(host); context.insert(key)
        try HostAgentForwardingSettings.setEnabled(true, for: host.id, in: context)
        try context.save()
        let descriptor = try XCTUnwrap(SSHAgentKeyDescriptor.from(key))
        let frozenKeyID = key.id
        let frozen = SSHAgentSnapshot(hostID: host.id, authorityBinding: store.binding(for: host.id),
            policy: SSHAgentPolicy(hostEnabled: true, supportsTransport: true, serverAccepted: true,
                appActive: true, deviceUnlocked: true, sessionVisible: true), hostName: host.name,
            address: host.address, keys: [descriptor])
        let admission = SSHAgentAdmission()
        let trackerCalled = AgentCancellationProbe()
        let trackerAccepted = AgentCancellationProbe()
        let handler = SSHAgentChannelHandler(owner: UUID(), admission: admission,
            trackAuthority: { ticket, snapshot, keyID, admission in
                trackerCalled.mark()
                let accepted = store.track(ticket, snapshot: snapshot, keyID: keyID, admission: admission)
                if accepted { trackerAccepted.mark() }
                return accepted
            }, snapshot: {
                // Return the old snapshot after another window has changed authority.
                let other = ModelContext(container)
                let id = frozenKeyID
                guard let changed = try? other.fetch(FetchDescriptor<StoredKey>(predicate: #Predicate { $0.id == id })).first else {
                    XCTFail("missing fixture key")
                    return nil
                }
                if replaceKey {
                    let replacement = Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32]) + Data(repeating: 8, count: 32)
                    changed.authorizedKeysLine = "ssh-ed25519 \(replacement.base64EncodedString())"
                } else { changed.agentForwarding = false }
                do { try other.save() } catch { XCTFail("fixture save failed: \(error)"); return nil }
                return frozen
            })
        let channel = await NIOAsyncTestingChannel(handler: handler)
        try await channel.connect(to: .init(unixDomainSocketPath: "/agent-snapshot-race")).get()
        var body = Data([11])
        if sign {
            body = Data([13])
            var length = UInt32(blob.count).bigEndian
            withUnsafeBytes(of: &length) { body.append(contentsOf: $0) }
            body.append(blob)
            body.append(contentsOf: [0,0,0,1,42,0,0,0,0])
        }
        do {
            try await channel.writeInbound(SSHChannelData(type: .channel,
                data: .byteBuffer(ByteBuffer(bytes: SSHAgentResponse.framed(body)))))
            var output: SSHChannelData?
            for _ in 0..<1000 {
                output = try await channel.readOutbound(as: SSHChannelData.self)
                if output != nil { break }
                await Task.yield()
            }
            XCTAssertTrue(trackerCalled.wasCancelled)
            XCTAssertFalse(trackerAccepted.wasCancelled, "old snapshot was rebased onto changed authority")
            guard case .byteBuffer(let bytes)? = output?.data else {
                _ = try? await channel.finish(acceptAlreadyClosed: true)
                return XCTFail("no refusal")
            }
            XCTAssertEqual(Array(bytes.readableBytesView), Array(SSHAgentResponse.failure))
        } catch { _ = try? await channel.finish(acceptAlreadyClosed: true); throw error }
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }
}

private final class AgentReadProbe: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = SSHChannelData
    var reads = 0
    func read(context: ChannelHandlerContext) {
        reads += 1
        context.read()
    }
}

@MainActor
private final class ForegroundProbe {
    var active = false
    var checks = 0
}

extension SSHAgentApprovalTests {
    func testForegroundReturnEndsWhenTheAppIsActiveAgain() async {
        let probe = ForegroundProbe()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            probe.active = true
        }
        // The limit is far beyond the flip, so returning with the app active
        // shows the wait ended on activation, however loaded the runner is.
        await SSHAgentForegroundReturn.wait(limit: .seconds(60), isActive: { probe.active })
        XCTAssertTrue(probe.active)
    }

    func testForegroundReturnGivesUpAtItsLimit() async {
        let started = ContinuousClock.now
        await SSHAgentForegroundReturn.wait(limit: .milliseconds(150), isActive: { false })
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(150))
    }

    func testForegroundReturnStopsWhenCancelledWhileWaiting() async {
        let probe = ForegroundProbe()
        let waiting = Task { @MainActor in
            await SSHAgentForegroundReturn.wait(limit: .seconds(600), isActive: { probe.checks += 1; return false })
        }
        // Cancel only once the wait is polling, then require it to finish
        // long before its limit.
        while probe.checks < 2 { await Task.yield() }
        let cancelled = ContinuousClock.now
        waiting.cancel()
        await waiting.value
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(60))
    }
}
