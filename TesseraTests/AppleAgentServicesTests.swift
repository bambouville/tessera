import XCTest
import UserNotifications
import os
import TesseraCore
import TmuxControl
import SwiftTerm
@testable import Tessera

final class AppleAgentServicesTests: XCTestCase {
    func testNotificationPresentationMapsOnlyTrustedTitleProvenance() {
        let cases: [(AgentTitleProvenance, Bool)] = [
            (.placeholder, false), (.prompt, false), (.generated, true), (.native, true), (.pinned, true),
        ]
        for (provenance, usesTitle) in cases {
            let summary = AgentThreadSummary(id: makeThreadID(), title: "Notification title",
                titleProvenance: provenance, titleSeed: "DISTINCTIVE PRIVATE TITLE SEED", providerName: "Claude",
                hostDisplayLabel: "mac mini", preview: "DISTINCTIVE PRIVATE PREVIEW",
                availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true))
            let expectedSession = usesTitle ? summary.title : nil
            for details in [true, false] {
                let presentation = AppleAgentNotificationPresentation(summary: summary, detailsEnabled: details)
                XCTAssertEqual(presentation.providerName, "Claude")
                XCTAssertEqual(presentation.hostDisplayLabel, "mac mini")
                XCTAssertEqual(presentation.sessionName, expectedSession, "\(provenance)")
                XCTAssertEqual(presentation.detailsEnabled, details)
                for (reason, ending) in [(AgentAttentionReason.input, "needs attention"), (.finished, "just finished"), (.failed, "failed")] {
                    let event = AgentAttentionEvent(threadID: summary.id, routeToken: .init(), attention: .needsYou,
                        deliveryGeneration: 1, reason: reason)
                    let content = AppleAgentNotificationPolicy.content(for: event, presentation: presentation)
                    let session = expectedSession.map { " “\($0)”" } ?? ""
                    XCTAssertEqual(content.body, details ? "Claude session\(session) on mac mini \(ending)" : "Open Tessera to continue.")
                    XCTAssertFalse(content.body.contains("DISTINCTIVE PRIVATE PREVIEW"))
                    XCTAssertFalse(content.body.contains("DISTINCTIVE PRIVATE TITLE SEED"))
                }
            }
        }
    }

    func testPromptAndPlaceholderNotificationTitlesAreOmittedEndToEnd() {
        let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .needsYou,
            deliveryGeneration: 1, reason: .input)
        for (provenance, title) in [(AgentTitleProvenance.prompt, "PRIVATE OPENING PROMPT"),
                                    (.placeholder, "Untitled"), (.placeholder, "Claude Code")] {
            let summary = AgentThreadSummary(id: event.threadID, title: title, titleProvenance: provenance,
                providerName: "Claude", hostDisplayLabel: "mac mini",
                availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true))
            let content = AppleAgentNotificationPolicy.content(for: event,
                presentation: .init(summary: summary, detailsEnabled: true))
            XCTAssertEqual(content.body, "Claude session on mac mini needs attention")
        }
    }

    func testMissingNotificationSummaryUsesGenericCopy() {
        for details in [true, false] {
            let presentation = AppleAgentNotificationPresentation(summary: nil, detailsEnabled: details)
            XCTAssertNil(presentation.providerName)
            XCTAssertNil(presentation.sessionName)
            XCTAssertNil(presentation.hostDisplayLabel)
            for (reason, title) in [(AgentAttentionReason.input, "Agent Needs Input"), (.finished, "Agent Finished"), (.failed, "Agent Failed")] {
                let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .needsYou,
                    deliveryGeneration: 1, reason: reason)
                let content = AppleAgentNotificationPolicy.content(for: event, presentation: presentation)
                XCTAssertEqual(content.title, title)
                XCTAssertEqual(content.body, "Open Tessera to continue.")
            }
        }
    }

    func testNotificationKindPolicyAndContentTitles() {
        let titles: [AgentAttentionReason: String] = [.input: "Agent Needs Input", .finished: "Agent Finished", .failed: "Agent Failed"]
        for mask in 0..<16 {
            let preferences = AppleAgentNotificationPreferences(enabled: mask & 1 != 0,
                input: mask & 2 != 0, finished: mask & 4 != 0, failed: mask & 8 != 0)
            for (reason, bit) in [(AgentAttentionReason.input, 2), (.finished, 4), (.failed, 8)] {
                let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(),
                    attention: reason == .input ? .needsYou : .unreadCompletion,
                    deliveryGeneration: 1, reason: reason)
                XCTAssertEqual(AppleAgentNotificationPolicy.shouldDeliver(event, preferences: preferences),
                    mask & 1 != 0 && mask & bit != 0)
                let content = AppleAgentNotificationPolicy.content(for: event, presentation: .init(providerName: "Claude", detailsEnabled: false))
                XCTAssertEqual(content.title, titles[reason])
                XCTAssertEqual(content.body, "Open Tessera to continue.")
            }
            let none = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .none,
                deliveryGeneration: 1)
            XCTAssertFalse(AppleAgentNotificationPolicy.shouldDeliver(none, preferences: preferences))
        }
    }

    func testDetailedNotificationsUseAllTwelveCompleteSentencesAndOpaqueRoutes() {
        for (reason, ending) in [(AgentAttentionReason.input, "needs attention"), (.finished, "just finished"), (.failed, "failed")] {
            let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(),
                attention: reason == .input ? .needsYou : .unreadCompletion,
                deliveryGeneration: 7, reason: reason)
            let variants: [(String?, String?, String)] = [
                ("Helper", "wsl", "Codex session “Helper” on wsl \(ending)"),
                (nil, "wsl", "Codex session on wsl \(ending)"),
                ("Helper", nil, "Codex session “Helper” \(ending)"),
                (nil, nil, "Codex session \(ending)"),
            ]
            for (session, host, expected) in variants {
                let content = AppleAgentNotificationPolicy.content(for: event,
                    presentation: .init(providerName: "Codex", sessionName: session, hostDisplayLabel: host))
                XCTAssertEqual(content.title, "")
                XCTAssertEqual(content.body, expected)
                XCTAssertEqual(content.userInfo, [AppleAgentNotificationPolicy.kindKey: AppleAgentNotificationPolicy.kind,
                    AppleAgentNotificationPolicy.routeTokenKey: event.routeToken.rawValue.uuidString,
                    AppleAgentNotificationPolicy.generationKey: "7",
                    AppleAgentNotificationPolicy.attentionKey: event.attention.rawValue])
            }
        }
    }

    func testNotificationLabelsAreSanitizedBoundedAndEmptyCountsAsMissing() {
        XCTAssertEqual(AppleAgentNotificationPolicy.boundedPreview("  one\n\t\u{202E}two\u{0000}\u{0085}\u{2066}  ", maximumCharacters: 60), "one two")
        XCTAssertEqual(AppleAgentNotificationPolicy.boundedPreview(String(repeating: "a", count: 200), maximumCharacters: 60),
                       String(repeating: "a", count: 59) + "…")
        XCTAssertEqual(AppleAgentNotificationPolicy.boundedPreview(String(repeating: "👩🏽‍💻", count: 61), maximumCharacters: 60),
                       String(repeating: "👩🏽‍💻", count: 59) + "…")
        let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .unreadCompletion,
            deliveryGeneration: 1, reason: .finished)
        let clean = AppleAgentNotificationPolicy.content(for: event,
            presentation: .init(providerName: "Claude", sessionName: "Helper\n\t\u{202E}title\0", hostDisplayLabel: " mac\tmini "))
        XCTAssertEqual(clean.body, "Claude session “Helper title” on mac mini just finished")
        let long = AppleAgentNotificationPolicy.content(for: event,
            presentation: .init(providerName: "Claude", sessionName: String(repeating: "a", count: 200), hostDisplayLabel: String(repeating: "h", count: 200)))
        XCTAssertEqual(long.body, "Claude session “" + String(repeating: "a", count: 59) + "…” on " + String(repeating: "h", count: 59) + "… just finished")
        let empty = AppleAgentNotificationPolicy.content(for: event,
            presentation: .init(providerName: "Claude", sessionName: " \n\t", hostDisplayLabel: "\u{202E}\0"))
        XCTAssertEqual(empty.body, "Claude session just finished")
    }

    func testHiddenNotificationPreviewsStayGenericForEveryKind() {
        let categories = AppleAgentNotificationPolicy.categories()
        XCTAssertEqual(categories.count, 3)
        for (reason, expected) in [(AgentAttentionReason.input, "Agent needs input"), (.finished, "Agent finished"), (.failed, "Agent failed")] {
            let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .needsYou,
                deliveryGeneration: 1, reason: reason)
            for details in [true, false] {
                let content = AppleAgentNotificationPolicy.content(for: event,
                    presentation: .init(providerName: "Claude", sessionName: "Helper", hostDisplayLabel: "mac mini", detailsEnabled: details))
                XCTAssertEqual(content.hiddenPreviewsBodyPlaceholder, expected)
                let category = categories.first { $0.identifier == content.categoryIdentifier }
                XCTAssertEqual(category?.hiddenPreviewsBodyPlaceholder, expected)
                XCTAssertFalse(category!.options.contains(.hiddenPreviewsShowTitle))
                XCTAssertFalse(category!.options.contains(.hiddenPreviewsShowSubtitle))
                if !details {
                    XCTAssertEqual(content.title, expected.capitalized)
                    XCTAssertEqual(content.body, "Open Tessera to continue.")
                }
            }
        }
    }

    func testNotificationDetailsPreferenceDefaultsOnAndLoadsStoredFalse() {
        let name = "notify-details-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(AppleAgentNotificationPreferences.load(defaults: defaults).details)
        defaults.set(false, forKey: "tessera.pref.agentCenterNotifyDetailsEnabled")
        XCTAssertFalse(AppleAgentNotificationPreferences.load(defaults: UserDefaults(suiteName: name)!).details)
    }

    @MainActor
    func testNotificationCategoryRegistrationMergesExistingCategoriesAndAssignsKind() async {
        let bell = UNNotificationCategory(identifier: "terminal-bell", actions: [], intentIdentifiers: [], options: [])
        var categories: Set<UNNotificationCategory> = [bell]
        var requests: [UNNotificationRequest] = []
        let adapter = AppleAgentNotificationAdapter(operations: .init(
            authorizationStatus: { .authorized }, add: { requests.append($0) }, remove: { _ in },
            getCategories: { categories }, setCategories: { categories = $0 }))
        let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .needsYou,
            deliveryGeneration: 1, reason: .input)
        let result = await adapter.schedule(event,
            presentation: .init(providerName: "Claude", sessionName: "Helper"), sceneAllowsDelivery: true)
        XCTAssertEqual(result, .scheduled)
        XCTAssertEqual(Set(categories.map(\.identifier)), Set(["terminal-bell", "tessera.agent-v2.input", "tessera.agent-v2.finished", "tessera.agent-v2.failed"]))
        XCTAssertTrue(categories.contains(bell))
        XCTAssertEqual(requests.first?.content.categoryIdentifier, "tessera.agent-v2.input")
        XCTAssertEqual(requests.first?.content.title, "")
        XCTAssertEqual(requests.first?.content.body, "Claude session “Helper” needs attention")
    }

    @MainActor
    func testNotificationResolvesLatestDetailsAfterAuthorizationAndCategoryAwaits() async {
        for pauseInCategories in [false, true] {
            let gate = AppleReceiptExpiryGate()
            var presentation = AppleAgentNotificationPresentation(providerName: "Claude", sessionName: "old title")
            var requests: [UNNotificationRequest] = []
            let adapter = AppleAgentNotificationAdapter(operations: .init(
                authorizationStatus: { if !pauseInCategories { await gate.hold() }; return .authorized },
                add: { requests.append($0) }, remove: { _ in },
                getCategories: { if pauseInCategories { await gate.hold() }; return [] }))
            let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(), attention: .needsYou,
                deliveryGeneration: 1, reason: .input)
            let task = Task { await adapter.schedule(event, sceneAllowsDelivery: true, presentationProvider: { presentation }) }
            await gate.waitUntilHeld()
            presentation.sessionName = "new title"
            presentation.detailsEnabled = false
            await gate.release()
            let result = await task.value
            XCTAssertEqual(result, .scheduled)
            XCTAssertEqual(requests.first?.content.title, "Agent Needs Input")
            XCTAssertEqual(requests.first?.content.body, "Open Tessera to continue.")
        }
    }

    @MainActor
    func testNotificationSuppressionLeavesEpochAvailable() async {
        var posted: [String] = []
        var withdrawn: [String] = []
        let adapter = AppleAgentNotificationAdapter(operations: .init(
            authorizationStatus: { .authorized },
            add: { posted.append($0.identifier) },
            remove: { withdrawn.append(contentsOf: $0) }
        ))
        let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(),
            attention: .unreadCompletion, deliveryGeneration: 4, attentionEpoch: 2, reason: .failed)
        var preferences = AppleAgentNotificationPreferences(failed: false)
        XCTAssertFalse(AppleAgentNotificationPolicy.shouldDeliver(event, preferences: preferences))
        adapter.suppress(event)
        XCTAssertTrue(posted.isEmpty)
        XCTAssertEqual(withdrawn, [AppleAgentNotificationPolicy.identifier(for: event.routeToken)])
        XCTAssertTrue(adapter.needsAlert(event))
        let older = AgentAttentionEvent(threadID: event.threadID, routeToken: event.routeToken,
            attention: .needsYou, deliveryGeneration: 3, attentionEpoch: 1)
        let stale = await adapter.schedule(older, sceneAllowsDelivery: true)
        XCTAssertEqual(stale, .stale)
        preferences.failed = true
        XCTAssertTrue(AppleAgentNotificationPolicy.shouldDeliver(event, preferences: preferences))
        let result = await adapter.schedule(event, sceneAllowsDelivery: true)
        XCTAssertEqual(result, .scheduled, "re-enabling delivers the identical generation and epoch")
        XCTAssertEqual(posted, [AppleAgentNotificationPolicy.identifier(for: event.routeToken)])
        XCTAssertFalse(adapter.needsAlert(event), "only successful delivery consumes the epoch")
    }

    @MainActor
    func testNotificationSuppressionDuringDeliveryWithdrawsAndAllowsSameEpochRetry() async {
        for suspendInAdd in [false, true] {
            let gate = AppleReceiptExpiryGate()
            var delivered = Set<String>()
            var addCount = 0
            let adapter = AppleAgentNotificationAdapter(operations: .init(
                authorizationStatus: {
                    if !suspendInAdd { await gate.hold() }
                    return .authorized
                },
                add: { request in
                    addCount += 1
                    if suspendInAdd { await gate.hold() }
                    delivered.insert(request.identifier)
                },
                remove: { for id in $0 { delivered.remove(id) } }
            ))
            let event = AgentAttentionEvent(threadID: makeThreadID(), routeToken: .init(),
                attention: .unreadCompletion, deliveryGeneration: 4, attentionEpoch: 2, reason: .failed)
            let task = Task { await adapter.schedule(event, sceneAllowsDelivery: true) }
            await gate.waitUntilHeld()
            adapter.suppress(event)
            await gate.release()
            let result = await task.value
            XCTAssertEqual(result, .stale)
            XCTAssertTrue(delivered.isEmpty, "an add finishing after suppression is withdrawn")
            XCTAssertEqual(addCount, suspendInAdd ? 1 : 0)
            XCTAssertTrue(adapter.needsAlert(event))
            let retried = await adapter.schedule(event, sceneAllowsDelivery: true)
            XCTAssertEqual(retried, .scheduled)
            XCTAssertEqual(delivered, [AppleAgentNotificationPolicy.identifier(for: event.routeToken)])
            XCTAssertFalse(adapter.needsAlert(event))
        }
    }

    @MainActor
    func testCoreExecutionSequenceWinsWhenBridgeReadsCompleteOutOfOrder() async throws {
        for fresherCoreReadStartsFirst in [true, false] {
            let (core, thread, _) = await sequencedReadFixture()
            let older = await core.sequencedSnapshot(for: thread)
            let lineage = AgentThreadLineage(sourceTurnID: "new-lineage")
            if fresherCoreReadStartsFirst { await core.setLineage(lineage, for: thread) }
            let gate = AppleReceiptExpiryGate(), counter = AppleSnapshotReadCounter()
            let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil, snapshotReader: { id in
                if await counter.next() == 1 {
                    let result = await core.sequencedSnapshot(for: id)
                    await gate.hold()
                    return result
                }
                // Simulate Core executing this later-started job before the
                // first: its actual sequenced result predates the mutation.
                return fresherCoreReadStartsFirst ? older : await core.sequencedSnapshot(for: id)
            })
            let first = Task { await bridge.refresh(thread, refreshList: false) }
            await gate.waitUntilHeld()
            if !fresherCoreReadStartsFirst { await core.setLineage(lineage, for: thread) }
            await bridge.refresh(thread, refreshList: false)
            XCTAssertEqual(bridge.threadSnapshots[thread]?.lineage, fresherCoreReadStartsFirst ? nil : lineage)
            await gate.release()
            await first.value
            XCTAssertEqual(bridge.threadSnapshots[thread]?.lineage, lineage,
                "Core execution order must win over both MainActor start order and callback completion order")
        }
    }

    @MainActor
    func testSequencedNilReadKeepsRemovalSuccessorAndDroppedReadListRefresh() async throws {
        let (core, thread, binding) = await sequencedReadFixture()
        let proof = AgentLifecycleBindingProof(hostID: thread.hostID, binding: binding, sourceIdentity: "route", processIDs: [42])
        _ = await core.applyLifecycle(AgentLifecycleEnvelope(version: 9, providerID: .claude, event: .stop,
            status: .finished, providerSessionID: thread.providerSessionID, agentPID: 42, transcriptRef: "fixture",
            eventSequence: 1, sourceTimestampNanoseconds: 1_000)!, proof: proof, expectedSourceIdentity: "route")
        let gate = AppleReceiptExpiryGate(), counter = AppleSnapshotReadCounter()
        let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil, snapshotReader: { id in
            let result = await core.sequencedSnapshot(for: id)
            if await counter.next() == 2 { await gate.hold() }
            return result
        })
        await bridge.refresh(thread)
        let stale = Task { await bridge.refresh(thread) }
        await gate.waitUntilHeld()
        let successor = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "successor")!
        _ = await core.applyLifecycle(AgentLifecycleEnvelope(version: 9, providerID: .claude, event: .sessionStart,
            status: .idle, providerSessionID: successor.providerSessionID, agentPID: 42, transcriptRef: "next",
            eventSequence: 2, sourceTimestampNanoseconds: 2_000)!, proof: proof, expectedSourceIdentity: "route")
        await bridge.refresh(thread, refreshList: false)
        XCTAssertNil(bridge.threadSnapshots[thread])
        let removals = bridge.takePresentationRemovals()
        XCTAssertTrue(removals.removed.contains(thread))
        XCTAssertEqual(removals.successors[thread], successor)
        await gate.release()
        await stale.value
        XCTAssertNil(bridge.threadSnapshots[thread], "the older non-nil result must not resurrect a removed conversation")
        XCTAssertTrue(bridge.listSnapshot.threads.contains { $0.id == successor },
            "dropping a thread read must still refresh the independent list")
    }

    @MainActor
    private func sequencedReadFixture() async -> (AgentCenterRuntime, AgentThreadID, AgentTerminalBinding) {
        let core = AgentCenterRuntime()
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "sequenced")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("sequenced")!, transport: .sshTmux, tmuxSession: "rig", windowID: "@1",
            paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true,
            status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        return (core, thread, binding)
    }

    @MainActor
    func testExpiryCapturedBeforePurgeCannotPublishDuringDisableWindow() async throws {
        let clock = AppleReceiptTestClock(), receiptGate = AppleReceiptExpiryGate(), disableGate = AppleReceiptExpiryGate()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
            outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil, outgoingPresentationSnapshot: { lease in
            let result = await core.outgoingReceiptPresentationExpirySnapshot(lease)
            await receiptGate.hold()
            return result
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("disable-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(runtime: core,
            metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")), bridge: bridge,
            afterRuntimeDisable: { await disableGate.hold() })
        await coordinator.setExperimentEnabled(true)
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "disable-window")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("disable-window")!, transport: .ssh, agentPID: 42, capabilities: [.observe, .send])
        await core.register(.init(id: thread, providerName: "Claude", status: .working, availability: .init(content: true,
            status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let record = AgentProjectionRecord(sequence: 1, recordID: "private-content",
            record: .object(["type": .string("assistant"), "text": .string("purged transcript")]))!
        _ = await bridge.apply(page: AgentProjectionPage(sourceIdentity: "fixture", records: [record], cursor: nil, hasMore: false)!, to: thread)
        let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "no receipt",
            queueWhenWorking: false, composerVerification: .userOverride)!
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in .init(observation: .init(binding: binding, liveTail: "unknown composer")) },
            sendText: { _, _, _, _ in true }, sendKey: { _, _, _ in true }, verifySubmission: { _, _, _ in true },
            openExactBinding: { _ in .staleBinding }))
        let result = await bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
            try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
        })
        if case .failure(let error) = result { XCTFail("\(error)") }
        await clock.waitForSleeps(2)
        clock.advance(by: .seconds(7_200))
        await receiptGate.waitUntilHeld()
        XCTAssertFalse(bridge.threadSnapshots[thread]?.messages.isEmpty ?? true)
        // Keep the UI empty as a publication sentinel: bridge content has not
        // yet been offered to the coordinator presentation.
        XCTAssertNil(coordinator.presentation.threadSnapshots[thread])
        let queuedCallback = bridge.onOutgoingPresentationExpired
        let disabling = Task { await coordinator.setExperimentEnabled(false) }
        await disableGate.waitUntilHeld()
        let purged = await core.snapshot(for: thread)
        XCTAssertEqual(purged?.messages, [])
        await receiptGate.release()
        await queuedCallback?() // also simulate a callback already queued at disable start
        XCTAssertNil(coordinator.presentation.threadSnapshots[thread], "no purged content may publish before bridge reload")
        await disableGate.release()
        await disabling.value
        XCTAssertEqual(bridge.threadSnapshots[thread]?.messages, [])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, [])
        // An aborted disable must not latch a permanent rejection of new reads.
        await coordinator.setExperimentEnabled(true)
        let lineage = AgentThreadLineage(sourceTurnID: "after-reenable")
        await core.setLineage(lineage, for: thread)
        await bridge.refresh(thread)
        XCTAssertEqual(bridge.threadSnapshots[thread]?.lineage, lineage)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testAbortedDisableStillAcceptsFreshSequencedReads() async throws {
        let gate = AppleReceiptExpiryGate()
        let (core, thread, binding) = await sequencedReadFixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aborted-disable-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(runtime: core,
            metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")),
            afterRuntimeDisable: { await gate.hold() })
        await coordinator.setExperimentEnabled(true)
        let disabling = Task { await coordinator.setExperimentEnabled(false) }
        await gate.waitUntilHeld()
        await coordinator.setExperimentEnabled(true)
        await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true,
            status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let lineage = AgentThreadLineage(sourceTurnID: "aborted-disable")
        await core.setLineage(lineage, for: thread)
        await coordinator.bridge.refresh(thread)
        await gate.release()
        await disabling.value
        XCTAssertTrue(coordinator.isEnabled)
        XCTAssertEqual(coordinator.bridge.threadSnapshots[thread]?.lineage, lineage)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testDisableCancelsReceiptSleeperAndReenableCanScheduleAnother() async throws {
        let clock = AppleReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300),
            outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (coordinator, thread, binding, request, adapter) = await outgoingPresentationFixture(core)
        for attempt in 1...2 {
            await core.register(.init(id: thread, providerName: "Claude", status: .working, availability: .init(content: true,
                status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
            let result = await coordinator.bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
            })
            if case .failure(let error) = result { XCTFail("\(error)") }
            await clock.waitForSleeps(attempt)
            XCTAssertEqual(clock.pendingSleeps, 1)
            await coordinator.setExperimentEnabled(false)
            await clock.waitForCancellations(attempt)
            XCTAssertEqual(clock.pendingSleeps, 0, "disable must release the owned sleeper without advancing two hours")
            if attempt == 1 { await coordinator.setExperimentEnabled(true) }
        }
    }

    @MainActor
    func testBeforeKeyReceiptHookRechecksCancellationAndCarrier() async throws {
        for cancelled in [false, true] {
            let gate = AppleReceiptExpiryGate()
            let session = UUID(), incarnation = AgentIncarnationToken("pre-key-fence")!
            let binding = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 1,
                incarnation: incarnation, transport: .ssh, agentPID: 42, capabilities: [.observe, .send])
            let next = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 2,
                incarnation: incarnation, transport: .ssh, agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "pre-key-fence")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello",
                queueWhenWorking: false, composerVerification: .userOverride)!
            var keys = 0
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in .init(observation: .init(binding: binding, liveTail: "unknown composer")) },
                sendText: { _, _, _, _ in true }, sendKey: { _, _, _ in keys += 1; return true },
                verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }))
            try await adapter.sendText(request)
            let attempt = Task { () -> Bool in
                do {
                    try await adapter.sendReturn(binding: binding, beforeWrite: { await gate.hold() })
                    return true
                } catch { return false }
            }
            // The checks under test follow the hook, so the attempt must be
            // inside it before cancellation or rebinding.
            await gate.waitUntilHeld()
            if cancelled { attempt.cancel() } else { await adapter.replaceBinding(next) }
            await gate.release()
            let succeeded = await attempt.value
            XCTAssertFalse(succeeded)
            XCTAssertEqual(keys, 0, "the optional actor hop must not bypass cancellation or carrier fencing")
        }
    }

    @MainActor
    func testReceiptHookPrecedesTheFinalComposerProof() async throws {
        // Even a fast hook must precede the final proof: a permission prompt
        // raised during it never receives Return. An unchanged composer still
        // gets exactly one key.
        for promptRaised in [true, false] {
            let gate = AppleReceiptExpiryGate()
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("slow-hook")!, transport: .sshTmux, tmuxSession: "rig", windowID: "@1",
                paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "slow-hook")!
            let text = "run the migration tests"
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: text,
                queueWhenWorking: false, composerVerification: .required)!
            var inserted = false, keys = 0, hookFinished = false, proofsBeforeHook = 0
            let prompt = PromptFlag()
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(inspect: { _ in
                if inserted, !hookFinished { proofsBeforeHook += 1 }
                if prompt.raised {
                    let screen = "Do you want to proceed?\n❯ 1. Yes\n  2. No"
                    return .init(observation: .init(binding: binding, liveTail: screen))
                }
                let line = "❯ " + (inserted ? text : "")
                return .init(observation: .init(binding: binding, liveTail: line + "\n────\nctx:6%  Fable 5.1"),
                    composerText: line, composerRow: 0, composerCursorVisible: true)
            }, sendText: { _, _, _, _ in inserted = true; return true }, sendKey: { _, _, _ in keys += 1; return true },
                verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }),
                readinessWindow: .milliseconds(400), readinessInterval: .milliseconds(20))
            try await adapter.sendText(request)
            let attempt = Task { () -> Bool in
                do {
                    try await adapter.sendReturn(binding: binding, beforeWrite: {
                        await gate.hold()
                        await MainActor.run { hookFinished = true }
                    })
                    return true
                } catch { return false }
            }
            for _ in 0..<200 {
                if await gate.waiting { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(keys, 0)
            prompt.raised = promptRaised
            await gate.release()
            let succeeded = await attempt.value
            XCTAssertEqual(proofsBeforeHook, 0, "the final proof must follow the hook, regardless of hop latency")
            XCTAssertEqual(succeeded, !promptRaised)
            XCTAssertEqual(keys, promptRaised ? 0 : 1, "the hook must precede the final composer proof")
        }
    }

    @MainActor
    func testPreKeyMarkerExcludesPromptReceivedDuringFinalComposerProof() async throws {
        for unavailable in [false, true] {
            for verification in [AgentComposerVerification.required, .userOverride] {
                let core = AgentCenterRuntime()
                let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil)
                let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "pre-key")!
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("pre-key")!, transport: .sshTmux, tmuxSession: "rig", windowID: "@1",
                    paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true,
                    status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
                let text = "show me the fixture paths so I can open them n"
                var inserted = false, ingested = false, dispatched = false
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: text,
                    queueWhenWorking: false, composerVerification: verification)!
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(inspect: { _ in
                    if dispatched, !inserted, !ingested {
                        ingested = true
                        let record = AgentProjectionRecord(sequence: 1, recordID: "other-writer",
                            record: .object(["type": .string("user"), "text": .string(text)]),
                            receiptSourceIdentity: "jsonl:fixture", receiptSourceOffset: 150)!
                        _ = await core.apply(page: AgentProjectionPage(sourceIdentity: "claude-chain:fixture", records: [record],
                            cursor: nil, hasMore: false, ingestion: .init(epoch: "epoch", requestID: "before-key", operation: .bootstrap,
                                liveCursor: "before-key", sourceEnd: 200))!, to: thread)
                    }
                    let line = "❯ " + (inserted ? text : "")
                    return .init(observation: .init(binding: binding, liveTail: line + "\n────\nctx:6%  Fable 5.1"),
                        composerText: line, composerRow: 0, composerCursorVisible: true)
                }, sendText: { _, _, _, _ in inserted = true; return true }, sendKey: { _, _, _ in true },
                    verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }))
                let lease = try await core.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
                try await core.armOutgoing(lease, frontier: unavailable ? .unavailable(for: lease) :
                    AgentOutgoingFrontier(actionID: lease.token, serviceEpoch: "epoch", provider: .claude,
                        providerSessionID: thread.providerSessionID, sourceIdentity: "jsonl:fixture", sourceEnd: 100,
                        consistency: .observedPrefix)!)
                try await adapter.sendText(request, beforeWrite: {
                    try await core.markOutgoingDispatched(lease)
                    await MainActor.run { dispatched = true }
                    // Exercise the existing slow dispatch hop's text re-proof.
                    try await Task.sleep(for: .milliseconds(180))
                })
                try await adapter.sendReturn(binding: binding, beforeWrite: { try? await core.markOutgoingWillSubmit(lease) })
                try await adapter.verifySubmission(threadID: thread, binding: binding)
                await core.releaseLease(lease, result: .verified)
                await bridge.refresh(thread)
                XCTAssertTrue(ingested)
                XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages?.map(\.status),
                    [unavailable ? .sentUnconfirmed : .awaitingReceipt])
            }
        }
    }

    @MainActor
    func testWorkingOutgoingHardLimitPublishesToCoordinatorWithoutAnotherEvent() async throws {
        let clock = AppleReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
            outgoingReceiptPresentationLimit: .seconds(7_200),
                outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let (coordinator, thread, binding, request, adapter) = await outgoingPresentationFixture(core)
        let envelope = try XCTUnwrap(AgentLifecycleEnvelope(version: 9, providerID: .claude, event: .userPromptSubmit,
            status: .working, providerSessionID: thread.providerSessionID, agentPID: 42, transcriptRef: "fixture", eventSequence: 1))
        _ = await core.applyLifecycle(envelope, proof: .init(hostID: thread.hostID, binding: binding,
            sourceIdentity: "route", processIDs: [42]), expectedSourceIdentity: "route")
        let result = await coordinator.bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
            try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
        })
        if case .failure(let error) = result { XCTFail("\(error)") }
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
        let callback = coordinator.bridge.onOutgoingPresentationExpired
        let published = XCTestExpectation(description: "hard limit coordinator publication")
        coordinator.bridge.onOutgoingPresentationExpired = { await callback?(); published.fulfill() }
        await clock.waitForSleeps(2)
        clock.advance(by: .seconds(7_200))
        await fulfillment(of: [published], timeout: 5)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.summary.status, .working)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages, [],
            "the hard-limit waiter must reach the UI store while the live route is still working")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testHardLimitPublicationRetriesAWinningRefreshAndCannotRestoreDisabledContent() async throws {
        for disable in [false, true] {
            let gate = AppleReceiptExpiryGate()
            let clock = AppleReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .zero,
                outgoingReceiptPresentationLimit: .seconds(7_200),
                outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil,
                outgoingPresentationSnapshot: { lease in
                    let snapshot = await core.outgoingReceiptPresentationExpirySnapshot(lease)
                    // Hold the actor-return-to-cache-write gap, after validation.
                    await gate.hold()
                    return snapshot
                })
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "publication-race")!
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("publication-race")!, transport: .ssh,
                agentPID: 42, capabilities: [.observe, .send])
            await core.register(.init(id: thread, providerName: "Claude", status: .working, availability: .init(content: true,
                status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "no receipt",
                queueWhenWorking: false, composerVerification: .userOverride)!
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in .init(observation: .init(binding: binding, liveTail: "unknown composer")) },
                sendText: { _, _, _, _ in true }, sendKey: { _, _, _ in true },
                verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }))
            var publications = 0
            let published = XCTestExpectation(description: "expiry publication")
            published.isInverted = disable
            bridge.onOutgoingPresentationExpired = { publications += 1; published.fulfill() }
            let result = await bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
            })
            if case .failure(let error) = result { XCTFail("\(error)") }
            await clock.waitForSleeps(2)
            clock.advance(by: .seconds(7_200))
            await gate.waitUntilHeld()
            let waiting = await gate.waiting
            XCTAssertTrue(waiting)
            if disable {
                await core.setEnabled(false)
                await bridge.reloadSnapshotsAfterDisable()
                await core.setEnabled(true)
            } else {
                // This is the background-reader path: it updates the cache but
                // owes no coordinator publish. The timer must still call back.
                await core.setLineage(AgentThreadLineage(sourceTurnID: "newer-than-expiry"), for: thread)
                await bridge.refresh(thread, refreshList: false)
            }
            await gate.release()
            await fulfillment(of: [published], timeout: 5)
            XCTAssertEqual(publications, disable ? 0 : 1)
            if !disable {
                XCTAssertEqual(bridge.threadSnapshots[thread]?.lineage?.sourceTurnID, "newer-than-expiry",
                    "an older expiry result must publish the newer cache without overwriting it")
            }
            XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages, [],
                "a stale timer result must neither restore content nor swallow its publication")
            await core.setEnabled(false)
        }
    }

    @MainActor
    func testInternalSnapshotStillPublishesExpiryToCoordinator() async throws {
        let gate = AppleReceiptExpiryGate()
        let clock = AppleReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300),
            outgoingReceiptPresentationNow: { clock.now },
            outgoingReceiptPresentationWait: { deadline in
                try await clock.sleep(until: deadline)
                await gate.hold()
            })
        defer { Task { await gate.release() } }
        let (coordinator, thread, _, request, adapter) = await outgoingPresentationFixture(core)
        let callback = coordinator.bridge.onOutgoingPresentationExpired
        let published = XCTestExpectation(description: "coordinator expiry publication")
        coordinator.bridge.onOutgoingPresentationExpired = { await callback?(); published.fulfill() }
        let result = await coordinator.bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
            try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
        })
        if case .failure(let error) = result { XCTFail("\(error)") }
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        await clock.waitForSleeps(1)
        clock.advance(by: .seconds(300))
        await gate.waitUntilHeld()
        let internalRead = await core.snapshot(for: thread)
        XCTAssertEqual(internalRead?.outgoingMessages, [])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages?.count, 1)
        await gate.release()
        await fulfillment(of: [published], timeout: 5)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages, [],
            "the waiter must publish even when the prompt watch's internal read won")
    }

    @MainActor
    func testIdleAndRetirementAfterDeadlineReachCoordinatorPresentation() async throws {
        // Idle and a proved-absent process both settle the bubble on screen; a
        // detached carrier (binding cleared, agent maybe still working) keeps it.
        for transition in ["idle", "detach", "retire"] {
            let clock = AppleReceiptTestClock()
            let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300),
                outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
            let (coordinator, thread, binding, request, adapter) = await outgoingPresentationFixture(core)
            let proof = AgentLifecycleBindingProof(hostID: thread.hostID, binding: binding, sourceIdentity: "route", processIDs: [42])
            _ = await coordinator.bridge.applyLifecycle(AgentLifecycleEnvelope(version: 9, providerID: .claude,
                event: .userPromptSubmit, status: .working, providerSessionID: thread.providerSessionID,
                agentPID: 42, transcriptRef: "fixture", eventSequence: 1)!, proof: proof, expectedSourceIdentity: "route")
            var sent: AgentActionLease?
            let result = await coordinator.bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                sent = lease
                try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
            })
            if case .failure(let error) = result { XCTFail("\(error)") }
            await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
            clock.advance(by: .seconds(300))
            let expiresWhileLive = await core.awaitOutgoingReceiptPresentationExpiry(try XCTUnwrap(sent))
            XCTAssertFalse(expiresWhileLive)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages?.count, 1)
            switch transition {
            case "idle":
                _ = await coordinator.bridge.applyLifecycle(AgentLifecycleEnvelope(version: 9, providerID: .claude,
                    event: .notification, status: .idle, providerSessionID: thread.providerSessionID,
                    agentPID: 42, transcriptRef: "fixture", eventSequence: 2)!, proof: proof, expectedSourceIdentity: "route")
                await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
            case "retire":
                // Occupancy proves the process gone; the platform then clears its route.
                let retired = await core.reconcileOccupancy(.init(hostID: thread.hostID, liveSessionID: binding.liveSessionID,
                    carrierGeneration: binding.carrierGeneration, transport: binding.transport,
                    tmuxSession: binding.tmuxSession, panes: [], allPaneIDs: []))
                XCTAssertEqual(retired, [thread])
                await coordinator.replaceBinding(nil, terminal: nil, for: thread)
            default:
                await coordinator.replaceBinding(nil, terminal: nil, for: thread)
            }
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages?.count,
                transition == "detach" ? 1 : 0, transition)
        }
    }

    @MainActor
    private func outgoingPresentationFixture(_ core: AgentCenterRuntime) async ->
        (AgentCenterV2Coordinator, AgentThreadID, AgentTerminalBinding, AgentTextSendRequest, AppleAgentTerminalAdapter) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-third-pass-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(runtime: core,
            metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        addTeardownBlock { await coordinator.setExperimentEnabled(false) }
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "presentation")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("presentation")!, transport: .sshTmux, tmuxSession: "rig", windowID: "@1",
            paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true,
            status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "receipt unavailable",
            queueWhenWorking: false, composerVerification: .userOverride)!
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in .init(observation: .init(binding: binding, liveTail: "❯ \n────\nctx:6%  Fable 5.1"),
                composerText: "❯ ", composerRow: 0, composerCursorVisible: true) },
            sendText: { _, _, _, _ in true }, sendKey: { _, _, _ in true },
            verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }))
        coordinator.presentation.selectedThreadID = thread
        return (coordinator, thread, binding, request, adapter)
    }

    @MainActor
    func testWillSubmitMarkFailureDoesNotFailPlainImageOrSendAnyway() async throws {
        for verification in [AgentComposerVerification.required, .userOverride] {
            for image in [false, true] {
                let core = AgentCenterRuntime()
                var markerRejections = 0
                let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil, outgoingWillSubmit: { lease in
                    do { try await core.markOutgoingWillSubmit(lease) }
                    catch { await MainActor.run { markerRejections += 1 }; throw error }
                })
                let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "submitted-refused")!
                let session = UUID(), incarnation = AgentIncarnationToken("submitted-refused")!
                let binding = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 1,
                    incarnation: incarnation, transport: .sshTmux, tmuxSession: "rig", windowID: "@1", paneID: "%2",
                    agentPID: 42, capabilities: [.observe, .send])
                let next = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 2,
                    incarnation: incarnation, transport: .sshTmux, tmuxSession: "rig", windowID: "@1", paneID: "%2",
                    agentPID: 42, capabilities: [.observe, .send])
                let summary = AgentThreadSummary(id: thread, providerName: "Claude", availability: .init(content: true,
                    status: true, actions: true, spawn: false, fork: false, search: true))
                await core.register(summary, binding: binding)
                let text = image ? "\"/tmp/receipt-image.png\"" : "already delivered"
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: text,
                    queueWhenWorking: false, composerVerification: verification)!
                var writes = 0, keys = 0, verified = 0, returnedDrafts = 0
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        let line = "❯ " + (writes == 0 ? "" : image ? "[Image #1]" : text)
                        return .init(observation: .init(binding: binding, liveTail: line + "\n────\nctx:6%  Fable 5.1"),
                            composerText: line, composerRow: 0, composerCursorVisible: true)
                    }, sendText: { _, _, _, _ in
                        writes += 1
                        // The text was admitted, but Core's route changed before
                        // the optional marker, for every image/override case.
                        await core.register(summary, binding: next)
                        return true
                    }, sendKey: { _, _, _ in
                        keys += 1
                        return true
                    }, verifySubmission: { _, _, _ in verified += 1; return true }, openExactBinding: { _ in .staleBinding }))
                let result = await bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                    try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
                }, onNotSent: { _ in returnedDrafts += 1 })
                if case .failure(let error) = result { XCTFail("a failed receipt mark failed a delivered send: \(error)") }
                XCTAssertEqual(markerRejections, 1, "this permutation must actually reject the optional marker")
                XCTAssertNil(bridge.lastActionError)
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(keys, 1)
                XCTAssertEqual(returnedDrafts, 0)
                XCTAssertEqual(verified, image && verification == .required ? 1 : 0,
                    "the optional mark must not bypass or fail the existing image departure check")
            }
        }
    }

    @MainActor
    func testSubmitAcknowledgmentClaimsPromptReceivedDuringKeyWrite() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for verification in [AgentComposerVerification.required, .userOverride] {
                let core = AgentCenterRuntime()
                let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil)
                let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "queued-receipt")!
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("queued-receipt")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true,
                    status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
                let text = "show me the fixture paths so I can open them n"
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: text,
                    queueWhenWorking: false, composerVerification: verification)!
                var inserted = false
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        let line = "❯ " + (inserted ? text : "")
                        return .init(observation: .init(binding: binding, liveTail: line + "\n────\nctx:6%  Fable 5.1"),
                            composerText: line, composerRow: 0, composerCursorVisible: true)
                    }, sendText: { _, _, _, _ in inserted = true; return true }, sendKey: { _, _, _ in
                        // The terminal admits the key and the reader delivers
                        // its queued human record before the send call returns.
                        let record = AgentProjectionRecord(sequence: 1, recordID: "queued-human",
                            record: .object(["type": .string("message"), "provider": .string("claude"), "role": .string("user"),
                                "blocks": .array([.object(["type": .string("text"), "text": .string(text)])])]),
                            receiptSourceIdentity: "jsonl:fixture", receiptSourceOffset: 150)!
                        _ = await core.apply(page: AgentProjectionPage(sourceIdentity: "claude-chain:fixture", records: [record],
                            cursor: nil, hasMore: false, ingestion: .init(epoch: "epoch", requestID: "received", operation: .bootstrap,
                                liveCursor: "received", sourceEnd: 200))!, to: thread)
                        return true
                    }, verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }))
                let result = await bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                    try await core.armOutgoing(lease, frontier: AgentOutgoingFrontier(actionID: lease.token, serviceEpoch: "epoch",
                        provider: .claude, providerSessionID: thread.providerSessionID, sourceIdentity: "jsonl:fixture",
                        sourceEnd: 100, consistency: .observedPrefix)!)
                })
                if case .failure(let error) = result { XCTFail("\(transport) / \(verification): \(error)") }
                XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [.observed])
            }
        }
    }

    @MainActor
    func testOutgoingExpiryPublishesToCoordinatorWithoutAnotherEvent() async throws {
        let clock = AppleReceiptTestClock()
        let core = AgentCenterRuntime(outgoingReceiptPresentationWindow: .seconds(300),
                outgoingReceiptPresentationNow: { clock.now }, outgoingReceiptPresentationWait: { try await clock.sleep(until: $0) })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-expiry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(runtime: core,
            metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "expiry")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("expiry")!, transport: .ssh,
            agentPID: 42, capabilities: [.observe, .send])
        await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true,
            status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "receipt unavailable",
            queueWhenWorking: false, composerVerification: .userOverride)!
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in .init(observation: .init(binding: binding, liveTail: "❯ \n────\nctx:6%  Fable 5.1"),
                composerText: "❯ ", composerRow: 0, composerCursorVisible: true) },
            sendText: { _, _, _, _ in true }, sendKey: { _, _, _ in true },
            verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }))
        let callback = coordinator.bridge.onOutgoingPresentationExpired
        let published = XCTestExpectation(description: "coordinator expiry publication")
        coordinator.bridge.onOutgoingPresentationExpired = { await callback?(); published.fulfill() }
        let result = await coordinator.bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
            try await core.armOutgoing(lease, frontier: .unavailable(for: lease))
        })
        if case .failure(let error) = result { XCTFail("\(error)") }
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [.sentUnconfirmed])
        await clock.waitForSleeps(1)
        clock.advance(by: .seconds(300))
        await fulfillment(of: [published], timeout: 5)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.outgoingMessages, [],
            "the expiry callback must reach the UI store without a transcript, host or lifecycle event")
    }

    func testSendAnywayEligibilityExcludesIdentityAndAmbiguousFailures() {
        let reasons = ["capture-unavailable", "composer-occupied", "composer-unrecognized",
                       "composer-blocked", "cursor-hidden", "prompt-visible"]
        for reason in reasons {
            XCTAssertTrue(AppleAgentSendNotWritten(error: .inputNotReady, reason: reason, attempts: 1, shape: nil).allowsSendAnyway)
        }
        for reason in ["receipt", "route", "conversation-ended", "inspect", "fence", "dispatch", "cancelled",
                       "queue-unsupported", "target-unproven", "input-policy", "transport-not-admitted"] {
            XCTAssertFalse(AppleAgentSendNotWritten(error: .inputNotReady, reason: reason, attempts: 1, shape: nil).allowsSendAnyway, reason)
        }
        for error in [AgentActionError.staleBinding, .cancelled, .unavailable, .verificationFailed] {
            XCTAssertFalse(AppleAgentSendNotWritten(error: error, reason: "composer-unrecognized", attempts: 1, shape: nil).allowsSendAnyway)
        }
    }

    @MainActor
    func testSendAnywayBypassesComposerChecksAndSubmitsOneSemanticKeyOnEveryTransport() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for provider in [AgentProviderID.codex, .claude] {
                for queue in [false, true] {
                    let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                        incarnation: AgentIncarnationToken("override")!, transport: transport,
                        tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                    let thread = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "override")!
                    let normal = AgentTextSendRequest(threadID: thread, binding: binding, text: "first\nsecond", queueWhenWorking: queue)!
                    let override = AgentTextSendRequest(threadID: thread, binding: binding, text: normal.text,
                        queueWhenWorking: queue, composerVerification: .userOverride)!
                    var writes: [Data] = [], keys: [AppleAgentTerminalKey] = []
                    var inspections = 0, dispatched = 0
                    let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                        inspect: { _ in
                            inspections += 1
                            // Identity is authoritative while the UI is a
                            // future, unrecognized provider composer.
                            return .init(observation: .init(binding: binding, liveTail: "future composer"), queueSupported: true,
                                composerRow: 0, composerColumn: 0, composerCursorVisible: false, bracketedPasteEnabled: true)
                        }, sendText: { bytes, purpose, expected, inspection in
                            XCTAssertEqual(expected, binding)
                            XCTAssertNotNil(AppleAgentTerminalInputPolicy.bytes(bytes, purpose: purpose,
                                provider: provider.rawValue, bracketedPasteEnabled: inspection.bracketedPasteEnabled))
                            writes.append(bytes); return true
                        }, sendKey: { key, expected, _ in
                            XCTAssertEqual(expected, binding); keys.append(key); return true
                        }, verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }
                    ), readinessWindow: .zero)
                    do { try await adapter.sendText(normal); XCTFail("normal send bypassed composer checks") }
                    catch { XCTAssertTrue(try XCTUnwrap(error as? AppleAgentSendNotWritten).allowsSendAnyway) }
                    XCTAssertTrue(writes.isEmpty)
                    try await adapter.sendText(override, beforeWrite: { await MainActor.run { dispatched += 1 } })
                    try await adapter.sendReturn(binding: binding)
                    do { try await adapter.sendReturn(binding: binding); XCTFail("the submission key was repeated") }
                    catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                    try await adapter.verifySubmission(threadID: thread, binding: binding)
                    XCTAssertEqual(writes, [Data(normal.text.utf8)])
                    XCTAssertEqual(keys, [provider == .codex && queue ? .tab : .return])
                    XCTAssertEqual(dispatched, 1)
                    XCTAssertGreaterThanOrEqual(inspections, 3, "ordinary refusal, override text proof, override key proof")
                }
            }
        }
    }

    @MainActor
    func testSendAnywayStillWaitsForClaudeToAttachAnImage() async throws {
        for attaches in [true, false] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("override-image")!, transport: .moshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "override-image")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "\"/tmp/a.png\"\nReply with one word: ok",
                queueWhenWorking: false, composerVerification: .userOverride)!
            var writes = 0, afterCaptures = 0
            var capturesAtKey: Int?
            let footer = "\n──────────────────────────────\n? for shortcuts"
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    if writes > 0 {
                        afterCaptures += 1
                        // A slow link: every check would add up to seconds.
                        if !attaches { try await Task.sleep(for: .milliseconds(150)) }
                    }
                    let rows = writes == 0 ? ["❯ "]
                        : [attaches && afterCaptures > 3 ? "❯ [Image #1]" : "❯ \"/tmp/a.png\"", "  Reply with one word: ok"]
                    let visible = rows.joined(separator: "\n") + footer
                    return .init(observation: .init(binding: binding, liveTail: visible), composerText: rows.last,
                        composerRow: rows.count - 1, composerVisibleText: visible, composerCursorVisible: true)
                }, sendText: { _, _, _, _ in writes += 1; return true },
                sendKey: { _, _, _ in capturesAtKey = afterCaptures; return true },
                verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }
            ), readinessWindow: .zero)
            let started = ContinuousClock.now
            try await adapter.sendText(request)
            try await adapter.sendReturn(binding: binding)
            let captures = try XCTUnwrap(capturesAtKey, "an approved send still submits")
            // Return waits for the marker, or for a bounded moment when the
            // composer never reads as attached, not for all 40 checks.
            if attaches {
                XCTAssertGreaterThan(captures, 3)
            } else {
                XCTAssertGreaterThan(captures, 5)
                XCTAssertLessThan(captures, 25)
                XCTAssertLessThan(started.duration(to: .now), AppleAgentTerminalAdapter.overrideImageWait + .seconds(1))
            }
            XCTAssertEqual(writes, 1)
        }
    }

    @MainActor
    func testSendAnywayStillRefusesStaleIdentityAndCancelledDispatch() async throws {
        for stale in [false, true] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("override-fence")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "override-fence")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello", queueWhenWorking: false,
                composerVerification: .userOverride)!
            var writes = 0
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    if stale { throw AgentActionError.staleBinding }
                    return .init(observation: .init(binding: binding, liveTail: "unknown composer"))
                }, sendText: { _, _, _, _ in writes += 1; return true }, sendKey: { _, _, _ in true },
                verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }
            ), readinessWindow: .zero)
            do {
                try await adapter.sendText(request, beforeWrite: { throw CancellationError() })
                XCTFail("override ignored identity or cancellation")
            } catch {
                let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten)
                XCTAssertEqual(refusal.error, stale ? .staleBinding : .cancelled)
                XCTAssertFalse(refusal.allowsSendAnyway)
            }
            XCTAssertEqual(writes, 0)
        }
    }

    @MainActor
    func testConcurrentSendAnywaySubmissionConsumesTheKeyBeforeInspection() async throws {
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("override-once")!, transport: .sshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "override-once")!
        let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello", queueWhenWorking: false,
            composerVerification: .userOverride)!
        var keys: [AppleAgentTerminalKey] = []
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in await Task.yield(); return .init(observation: .init(binding: binding, liveTail: "unknown composer")) },
            sendText: { _, _, _, _ in true }, sendKey: { key, _, _ in keys.append(key); return true },
            verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }
        ), readinessWindow: .zero)
        try await adapter.sendText(request)
        let first = Task { () -> Bool in do { try await adapter.sendReturn(binding: binding); return true } catch { return false } }
        let second = Task { () -> Bool in do { try await adapter.sendReturn(binding: binding); return true } catch { return false } }
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        XCTAssertEqual(keys, [.return])
    }

    func testProjectionFailureReasonNamesTheHostCodeWithoutContent() {
        // A failed native read used to log only "transport"; the host's
        // allowlisted classifier token is the diagnosable part.
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(AgentIngestionError.remote("codexOrdinalDiscontinuity")),
                       "ingestion/remote/codexOrdinalDiscontinuity")
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(AgentIngestionError.capacityExceeded), "ingestion/capacityExceeded")
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(AgentProjectionError.sourceChanged), "sourceChanged")
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(AgentActionError.staleBinding), "action/staleBinding")
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(CancellationError()), "transport")
        // An old host without read statuses sends its raw error text as the code.
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(AgentIngestionError.remote("open /home/x/.codex: denied")),
                       "ingestion/remote/unclassified")
        XCTAssertEqual(AgentCenterV2Coordinator.projectionFailureReason(AgentIngestionError.remote("")), "ingestion/remote/unclassified")
        // Eight host codes are exactly 22 characters, the mosh key width the
        // diagnostics sanitizer redacts; the slash-joined tokens survive it.
        for line in ["v2-read-status provider=codex status=failed/source/manual/subscriptionAckExpired",
                     "v2-project result=failed provider=codex older=false reason=ingestion/remote/codexMissingLiveAnchor",
                     "v2-summary provider=codex metadata=issue/codexTitleUnavailable",
                     "v2-summary provider=codex metadata=issue/codexTitleUnavailable/opencodeDatabaseUnavailable"] {
            XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(line), line)
        }
        XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting("code=subscriptionAckExpired"), "code=<redacted-key>")
        // A joined token that lands on exactly 22 characters is padded past
        // the sanitizer; the real formatter is what the log line carries.
        let padded = AgentCenterV2Coordinator.diagnosticToken(["issue", "titleUnavailable"])
        XCTAssertEqual(padded, "issue/titleUnavailable/padded")
        let summaryLine = "v2-summary provider=codex metadata=\(padded)"
        XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(summaryLine), summaryLine)
        XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting("metadata=issue/titleUnavailable"), "metadata=<redacted-key>")
        XCTAssertEqual(AgentCenterV2Coordinator.diagnosticToken(["failed", "host", "manual", "abc"]), "failed/host/manual/abc/padded")
        XCTAssertEqual(AgentCenterV2Coordinator.diagnosticToken(["ingestion", "capacityExceeded"]), "ingestion/capacityExceeded")
        for reason in ["staleBinding", "cancelled", "remote", "timeout", "other", "unsupported"] {
            let line = "v2-prompts result=stopped provider=claude found=0 reason=\(reason)"
            XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(line), line)
        }
        let retry = "v2-prompts result=retry provider=claude attempt=2 delayMs=3000"
        XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(retry), retry)
    }

    /// An unproven live Codex terminal used to be titled with the composer's
    /// placeholder. Only typed input names the row or previews a thread;
    /// otherwise the provider does and the preview stays empty.
    func testCandidateTitleIgnoresComposerPlaceholders() throws {
        let codex = try XCTUnwrap(AgentProviderRegistry.builtIn.manifest(for: .codex))
        let claude = try XCTUnwrap(AgentProviderRegistry.builtIn.manifest(for: .claude))
        let location = AgentLocation(sessionID: UUID(), hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
        func target(_ line: String?, visibleText: String? = nil, cursorRow: Int? = nil) -> AgentProbeTarget {
            AgentProbeTarget(location: location, processNames: ["codex"], processIDs: [42], visibleText: visibleText,
                currentInputLine: line, cursorRow: cursorRow, bracketedPasteEnabled: false)
        }
        for line in ["› Ask Codex to do anything", "› ", nil, ""] as [String?] {
            XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target(line), provider: codex), "Codex", line ?? "nil")
            XCTAssertNil(AgentCenterV2Coordinator.rowPreview(for: target(line), provider: codex), line ?? "nil")
        }
        for line in ["› Ask Codex to do anything now", "› fix the flaky test"] {
            XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target(line), provider: codex), line)
            XCTAssertEqual(AgentCenterV2Coordinator.rowPreview(for: target(line), provider: codex), line)
        }
        XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target("❯"), provider: claude), claude.displayName)
        XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target("❯ Try \"fix the bug\""), provider: claude), "❯ Try \"fix the bug\"")
        // A tmux capture keeps SGR, so a renamed DIM placeholder is recognized from its own row.
        let dim = "banner\n› \u{1b}[2mImplement {feature}\u{1b}[0m"
        XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target("› Implement {feature}", visibleText: dim, cursorRow: 1), provider: codex), "Codex")
        XCTAssertNil(AgentCenterV2Coordinator.rowPreview(for: target("› Implement {feature}", visibleText: dim, cursorRow: 1), provider: codex))
        XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target("› Implement {feature}", visibleText: "banner\n› Implement {feature}", cursorRow: 1), provider: codex), "› Implement {feature}")
        let long = String(repeating: "x", count: 600)
        XCTAssertEqual(AgentCenterV2Coordinator.candidateTitle(for: target(long), provider: codex).count, 512)
        XCTAssertEqual(AgentCenterV2Coordinator.rowPreview(for: target(long), provider: codex)?.count, 600)
    }

    @MainActor
    func testNativeReadCompletionClearsOnlyCurrentProgressAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let (coordinator, thread, binding, _) = try await makeInitialPrefetchFixture(transport: transport)
            let host = try XCTUnwrap(coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)])
            let connection = try XCTUnwrap(host.connection)
            let progress = try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string("preparing"),
                "domain": .string("host"), "recovery": .string("continue"), "code": .string("fixtureProgress")]))
            let failure = try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string("resourceLimited"),
                "domain": .string("host"), "recovery": .string("manual"), "code": .string("fixtureFailure")]))
            coordinator.ingestionReadFailureCounts[thread] = 4
            await connection.onReadStatus?("thread", progress)
            await connection.onReadComplete?("unrelated-thread")
            XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread], progress)
            await connection.onReadComplete?("thread")
            XCTAssertNil(coordinator.presentation.ingestionReadStatuses[thread], "An unchanged completed read must clear Preparing")
            XCTAssertEqual(coordinator.ingestionReadFailureCounts[thread], 4, "Completion alone cannot reset retry backoff")
            await connection.onReadStatus?("thread", progress)
            await connection.onReadStatus?("thread", failure)
            await connection.onReadComplete?("thread")
            XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread], failure, "Late completion cannot erase a newer manual failure")
            XCTAssertTrue(coordinator.ingestionManualReadThreads.contains(thread))
            XCTAssertEqual(coordinator.ingestionReadFailureCounts[thread], 4)
            coordinator.presentation.ingestionReadStatuses[thread] = progress
            host.connection = nil
            await connection.onReadComplete?("thread")
            XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread], progress, "A retired connection cannot clear current progress")
            host.connection = connection
            coordinator.sessionRoutes.removeValue(forKey: binding.liveSessionID)
            await connection.onReadComplete?("thread")
            XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread], progress, "A retired registration cannot clear current progress")
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testNativeReadStatusKeepsContentAndUsesClassifiedRecoveryAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: transport)
            let firstHost = try XCTUnwrap(coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)])
            let failedInitial = try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string("unsupported"),
                "domain": .string("provider"), "recovery": .string("manual"), "code": .string("fixtureInitialFailure")]))
            coordinator.handleNativeReadStatus(failedInitial, threadID: thread, host: firstHost)
            XCTAssertNil(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow)
            coordinator.requestNewerPage(thread, latest: true)
            let initialRetried = await waitForInitialPrefetch {
                coordinator.projectionTasks[thread] == nil && coordinator.presentation.threadSnapshots[thread]?.messages.count == 1
            }
            XCTAssertTrue(initialRetried, "Explicit Retry must work before any window exists")
            coordinator.refreshVisibleTranscript(thread)
            let waiting = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
            XCTAssertTrue(waiting)
            await coordinator.cancelInitialPrefetch(thread)?.value
            let host = try XCTUnwrap(coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)])
            func status(_ state: String, _ recovery: String) throws -> AgentIngestionReadStatus {
                try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string(state),
                    "domain": .string("host"), "recovery": .string(recovery), "code": .string("fixtureStatus")]))
            }
            coordinator.handleNativeReadStatus(try status("preparing", "continue"), threadID: thread, host: host)
            XCTAssertTrue(host.bootstrapped.contains(thread), "Preparing is not a resync")
            XCTAssertNil(coordinator.ingestionReadRetryTasks[thread])
            XCTAssertFalse(coordinator.presentation.ingestionCapacityThreads.contains(thread))
            coordinator.handleNativeReadStatus(try status("retryable", "retryRead"), threadID: thread, host: host)
            coordinator.handleNativeReadStatus(try status("retryable", "retryRead"), threadID: thread, host: host)
            XCTAssertNotNil(coordinator.ingestionReadRetryTasks[thread])
            XCTAssertEqual(coordinator.ingestionReadFailureCounts[thread], 1, "Duplicate failure events share one retry timer")
            coordinator.handleNativeReadStatus(try status("resourceLimited", "manual"), threadID: thread, host: host)
            XCTAssertNil(coordinator.ingestionReadRetryTasks[thread])
            XCTAssertTrue(coordinator.ingestionManualReadThreads.contains(thread))
            coordinator.refreshVisibleTranscript(thread)
            XCTAssertNil(coordinator.projectionTasks[thread], "Manual recovery suppresses automatic refresh loops")
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
            coordinator.requestNewerPage(thread, latest: true)
            let refreshed = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
            XCTAssertTrue(refreshed)
            XCTAssertNil(coordinator.presentation.ingestionReadStatuses[thread], "A successful explicit read clears status")
            XCTAssertFalse(coordinator.ingestionManualReadThreads.contains(thread))
            coordinator.handleNativeReadStatus(try status("retryable", "renewConnection"), threadID: thread, host: host)
            XCTAssertFalse(coordinator.ingestionHosts.values.contains { $0 === host })
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testInitialDetailPublishesNewestBeforeTwoCancelableOlderPagesAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
          for selectedBeforeBootstrap in [true, false] {
            let fixture = try await makeInitialPrefetchFixture(transport: transport)
            let (coordinator, thread, _, handle) = fixture
            if !selectedBeforeBootstrap {
                coordinator.presentation.selectedThreadID = nil
                coordinator.ingestionOpenDetails.remove(thread)
                let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
                let connection = try XCTUnwrap(host.connection)
                let reply = try await connection.request(["kind": .string("window.read"), "operation": .string("bootstrap"),
                    "thread": .string("thread"), "windowVersion": .number(0)])
                let page = try XCTUnwrap(reply.page)
                let applied = await coordinator.apply(page: page, to: thread)
                XCTAssertTrue(applied.accepted)
                let snapshot = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
                try await connection.acknowledgeWindow(page, thread: "thread", snapshot: XCTUnwrap(snapshot))
                host.bootstrapped.insert(thread)
                host.handleLocators[thread] = "fixture"
                coordinator.committedWindowPeers[thread] = ObjectIdentifier(connection)
                XCTAssertNil(coordinator.initialPrefetchTasks[thread], "A hidden row needs no optional transcript history")
                coordinator.presentation.selectedThreadID = thread
                coordinator.ingestionOpenDetails.insert(thread)
            }
            coordinator.refreshVisibleTranscript(thread)
            let firstOlder = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
            XCTAssertTrue(firstOlder, transport.rawValue)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
            XCTAssertNil(coordinator.projectionTasks[thread], "Optional history cannot own the foreground read gate")
            XCTAssertFalse(coordinator.presentation.loadingTranscriptThreads.contains(thread))
            for _ in 0..<10 { coordinator.refreshVisibleTranscript(thread) }
            XCTAssertFalse(coordinator.initialPrefetchTasks[thread]?.isCancelled ?? true, "Ordinary refreshes cannot starve optional older pages")
            let initialAcks = await handle.acknowledgedVersions
            XCTAssertEqual(initialAcks, [1], "Newest must be acknowledged before requesting older history")
            try await handle.releaseHistory()
            let secondOlder = await waitForInitialPrefetch { await handle.historyRequests == 2 }
            XCTAssertTrue(secondOlder)
            try await handle.releaseHistory()
            let finished = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
            XCTAssertTrue(finished)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
            let operations = await handle.operations
            XCTAssertEqual(operations, ["bootstrap", "before", "before"], "Initial load stays at three ordinary bounded pages")
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow?.viewportSegmentIDs.count, 3)
            await coordinator.setExperimentEnabled(false)
          }
        }
    }

    @MainActor
    func testInitialHistoryYieldsToReceiptAndRejectsLatePageAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: transport)
            coordinator.refreshVisibleTranscript(thread)
            let waiting = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
            XCTAssertTrue(waiting)
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "send now", queueWhenWorking: false)!
            let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
            try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(2)) {
                try await coordinator.prepareOutgoingReceipt(lease)
            }
            // Send never joins the prefetch's cleanup, so the cancelled task
            // may still be unwinding when the receipt is armed. It must then
            // finish while its history reply is still unanswered.
            XCTAssertTrue(coordinator.initialPrefetchTasks[thread]?.isCancelled ?? true, "Receipt cancels optional history")
            let unwound = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
            XCTAssertTrue(unwound, "Receipt cancels optional history without waiting for its reply (\(transport.rawValue))")
            let stillHeld = await handle.heldHistoryCount
            XCTAssertEqual(stillHeld, 1, "the history reply was never answered")
            let beforeLate = coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID)
            try await handle.releaseHistory()
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), beforeLate)
            let operations = await handle.operations
            XCTAssertEqual(operations, ["bootstrap", "before"])
            await coordinator.runtime.releaseLease(lease)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testInitialHistoryCancellationBoundariesKeepNewestAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for boundary in ["background", "surface", "manual", "selection", "capacity", "epoch"] {
                let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: transport)
                coordinator.refreshVisibleTranscript(thread)
                let waiting = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
                XCTAssertTrue(waiting)
                switch boundary {
                case "background": await coordinator.setApplicationActive(false)
                case "surface": coordinator.setSurfaceDemand(false)
                case "manual": coordinator.requestOlderPage(thread)
                case "capacity":
                    let host = coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)]
                    await host?.connection?.onCapacity?("thread")
                case "epoch":
                    let host = coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)]
                    await host?.connection?.close()
                default:
                    coordinator.presentation.selectedThreadID = nil
                    coordinator.cancelInitialPrefetches()
                }
                let stopped = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
                XCTAssertTrue(stopped, "\(transport.rawValue) \(boundary)")
                XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
                if boundary == "capacity" {
                    XCTAssertTrue(coordinator.presentation.ingestionCapacityThreads.contains(thread), "Optional reads cannot clear durable capacity")
                }
                if boundary == "manual" {
                    let manualStarted = await waitForInitialPrefetch { await handle.historyRequests == 2 }
                    XCTAssertTrue(manualStarted, "Explicit navigation replaces the optional request")
                    try await handle.releaseHistory()
                    try await handle.releaseHistory()
                }
                await coordinator.setExperimentEnabled(false)
            }
        }
    }

    // O2: a live identity can precede the first transcript; only its lifecycle
    // frames renew an exhausted first-read budget.
    @MainActor
    func testMissingFirstTranscriptPresentationRequiresAnEmptyLiveThread() async throws {
        let (coordinator, thread, binding, _) = try await makeInitialPrefetchFixture(transport: .moshTmux, initialResolveFailures: 1)
        let summary = AgentThreadSummary(id: thread, providerName: "Claude",
            availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true))
        let missing = try AgentIngestionReadStatus.decode(.object([
            "v": .number(1), "state": .string("failed"), "domain": .string("source"),
            "recovery": .string("manual"), "code": .string("sourceMissing")]))
        coordinator.presentation.ingestionReadStatuses[thread] = missing
        let live = AgentThreadSnapshot(summary: summary, messages: [], cursor: nil, hasMore: false, binding: binding)
        XCTAssertNil(coordinator.presentation.visibleReadStatus(for: live))
        let historical = AgentThreadSnapshot(summary: summary, messages: [], cursor: nil, hasMore: false, binding: nil)
        XCTAssertEqual(coordinator.presentation.visibleReadStatus(for: historical), missing)
        let loaded = AgentThreadSnapshot(summary: summary,
            messages: [.init(recordID: "empty-blocks", role: .assistant, displayTime: nil, blocks: [])],
            cursor: nil, hasMore: false, binding: binding)
        XCTAssertEqual(coordinator.presentation.visibleReadStatus(for: loaded), missing)
        let ended = AgentThreadSnapshot(summary: summary, messages: [], cursor: nil, hasMore: false, binding: binding, conversationEnded: true)
        XCTAssertEqual(coordinator.presentation.visibleReadStatus(for: ended), missing)
        let other = try AgentIngestionReadStatus.decode(.object([
            "v": .number(1), "state": .string("failed"), "domain": .string("source"),
            "recovery": .string("manual"), "code": .string("sourceNotAuthorized")]))
        coordinator.presentation.ingestionReadStatuses[thread] = other
        XCTAssertEqual(coordinator.presentation.visibleReadStatus(for: live), other)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testMissingFirstTranscriptLifecycleRestartsPendingAndExhaustedLadders() async throws {
        for exhausted in [false, true] {
            // Fail the renewed immediate attempt too: recovery must start a
            // fresh bounded ladder, rather than merely bypass the manual flag.
            let failures = exhausted ? 7 : 2
            let (coordinator, thread, handle) = try await makeMissingTranscriptLifecycleFixture(resolveFailures: failures)
            let waiting = await waitForInitialPrefetch(attempts: 4_000) {
                exhausted ? coordinator.ingestionManualReadThreads.contains(thread) && coordinator.projectionTasks[thread] == nil
                    : coordinator.ingestionReadRetryTasks[thread] != nil && coordinator.projectionTasks[thread] == nil
            }
            XCTAssertTrue(waiting, "exhausted=\(exhausted)")
            let bindingBefore = coordinator.threadRoutes[thread]?.binding
            let sourceBefore = coordinator.initialProjectionRoutes[thread]?.transcriptRef
            if exhausted { XCTAssertEqual(coordinator.ingestionReadFailureCounts[thread], 5) }
            coordinator.scheduleSessionRefresh(sessionID: try XCTUnwrap(bindingBefore).liveSessionID, paneID: 2,
                lifecycle: missingTranscriptLifecycleEvent("UserPromptSubmit", timestamp: 2_000_000_000))
            let recovered = await waitForInitialPrefetch(attempts: 1_000) {
                coordinator.presentation.threadSnapshots[thread]?.messages.count == 1 && coordinator.projectionTasks[thread] == nil
            }
            XCTAssertTrue(recovered, "exhausted=\(exhausted)")
            XCTAssertEqual(coordinator.threadRoutes[thread]?.binding, bindingBefore)
            XCTAssertEqual(coordinator.projectionRoutes[thread]?.transcriptRef, sourceBefore)
            let resolves = await handle.resolveRequests
            XCTAssertEqual(resolves, failures + 1)
            XCTAssertNil(coordinator.presentation.ingestionReadStatuses[thread])
            XCTAssertNil(coordinator.ingestionReadFailureCounts[thread])
            XCTAssertFalse(coordinator.ingestionManualReadThreads.contains(thread))
            XCTAssertNil(coordinator.ingestionReadRetryTasks[thread])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testFirstTranscriptLifecyclePreservesOtherManualFailures() async throws {
        let (coordinator, thread, handle) = try await makeMissingTranscriptLifecycleFixture(resolveFailures: 1,
            resolveFailure: ("sourceNotAuthorized", "failed", "manual"))
        let failed = await waitForInitialPrefetch { coordinator.ingestionManualReadThreads.contains(thread) && coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(failed)
        let status = coordinator.presentation.ingestionReadStatuses[thread]
        let binding = try XCTUnwrap(coordinator.threadRoutes[thread]?.binding)
        coordinator.scheduleSessionRefresh(sessionID: binding.liveSessionID, paneID: 2,
            lifecycle: missingTranscriptLifecycleEvent("UserPromptSubmit", timestamp: 2_000_000_000))
        let applied = await waitForInitialPrefetch {
            coordinator.threadRoutes[thread]?.lifecycleEvent?.event == "UserPromptSubmit" && coordinator.sessionRefreshIsIdle(binding.liveSessionID)
        }
        XCTAssertTrue(applied)
        XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread], status)
        XCTAssertEqual(status?.code, "sourceNotAuthorized")
        XCTAssertTrue(coordinator.ingestionManualReadThreads.contains(thread))
        let resolves = await handle.resolveRequests
        XCTAssertEqual(resolves, 1)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    private func missingTranscriptLifecycleEvent(_ event: String, timestamp: UInt64) -> AgentLifecycleEvent {
        .init(version: 9, provider: "claude", event: event, state: event == "UserPromptSubmit" ? .working : .idle,
            reason: "fixture", timestampNanoseconds: timestamp, providerSessionID: "initial-prefetch", turnID: "turn",
            notificationType: "", permissionMode: "", agentPID: 42, transcriptRef: "c2Vzc2lvbg", agentID: nil, rootAgentID: nil)
    }

    @MainActor
    private func makeMissingTranscriptLifecycleFixture(resolveFailures: Int,
        resolveFailure: (code: String, state: String, recovery: String) = ("sourceMissing", "failed", "manual")) async throws
        -> (AgentCenterV2Coordinator, AgentThreadID, AppleInitialPrefetchTestHandle) {
        let (coordinator, thread, carrier, handle) = try await makeInitialPrefetchFixture(transport: .moshTmux,
            initialResolveFailures: resolveFailures, resolveFailure: resolveFailure)
        let original = try XCTUnwrap(coordinator.sessionRoutes[carrier.liveSessionID])
        let location = AgentLocation(sessionID: carrier.liveSessionID, hostName: "fixture", transportLabel: "mosh",
            tmuxSessionName: "rig", windowID: 1, windowName: "rig", paneID: 2)
        let target = AgentProbeTarget(location: location, processNames: ["claude"], processIDs: [42], visibleText: "❯ ", bracketedPasteEnabled: false)
        let source = AgentSessionSource(registrationID: original.source.registrationID, sessionID: carrier.liveSessionID,
            discover: { .success([target]) }, observe: { _ in nil }, inspect: { _ in target },
            send: { _, _ in false }, jump: { _ in },
            // The fixture's one scripted stream is already open. A further
            // connection (the session inventory's default scope) gets its own
            // silent stream, as a separate remote exec would, rather than
            // racing the first connection's reader on the shared one.
            projectorExecAvailability: { _, _ in .available(.init { _ in AppleSilentTestHandle() }) }, readCarrier: { carrier })
        coordinator.sessionRoutes[carrier.liveSessionID] = .init(hostID: thread.hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [.builtInClaudeCode] }, carrierGeneration: carrier.carrierGeneration)
        // Reuse the fixture's already-open synthetic connection under the
        // lifecycle-derived process context, rather than opening its stream twice.
        let liveBinding = AgentTerminalBinding(liveSessionID: carrier.liveSessionID, carrierGeneration: carrier.carrierGeneration,
            incarnation: AgentIncarnationToken("\(source.registrationID.uuidString):claude:agent-42")!, transport: .moshTmux,
            tmuxSession: "rig", windowID: "1", paneID: "2", agentPID: 42, capabilities: [.observe, .send, .interrupt, .promptAnswer, .tmux])
        let host = try XCTUnwrap(coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: carrier.liveSessionID, binding: carrier)])
        coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: carrier.liveSessionID, binding: liveBinding)] = host
        coordinator.initialProjectionRoutes.removeValue(forKey: thread)
        await coordinator.runtime.replaceBinding(nil, for: thread)
        coordinator.scheduleSessionRefresh(sessionID: carrier.liveSessionID, paneID: 2,
            lifecycle: missingTranscriptLifecycleEvent("SessionStart", timestamp: 1_000_000_000))
        return (coordinator, thread, handle)
    }

    @MainActor
    func testFirstResolveSourceMissingRetriesSelectedAndUnselectedThreads() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for selected in [true, false] {
                let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: transport, initialResolveFailures: 1)
                if !selected {
                    coordinator.presentation.selectedThreadID = nil
                    coordinator.ingestionOpenDetails.remove(thread)
                }
                coordinator.requestNewerPage(thread, latest: true)
                let failed = await waitForInitialPrefetch {
                    coordinator.presentation.ingestionReadStatuses[thread]?.code == "sourceMissing"
                }
                XCTAssertTrue(failed, "\(transport) selected=\(selected)")
                XCTAssertNil(coordinator.projectionRoutes[thread])
                XCTAssertNotNil(coordinator.ingestionReadRetryTasks[thread])
                let recovered = await waitForInitialPrefetch(attempts: 1_000) {
                    coordinator.presentation.threadSnapshots[thread]?.messages.count == 1 && coordinator.projectionTasks[thread] == nil
                }
                XCTAssertTrue(recovered, "\(transport) selected=\(selected)")
                let resolves = await handle.resolveRequests
                XCTAssertEqual(resolves, 2)
                XCTAssertNotNil(coordinator.projectionRoutes[thread])
                XCTAssertNil(coordinator.initialProjectionRoutes[thread])
                XCTAssertNil(coordinator.presentation.ingestionReadStatuses[thread])
                await coordinator.setExperimentEnabled(false)
            }
        }
    }

    /// A first resolve that raced an atomic transcript replacement reports a
    /// typed recovery, not `sourceMissing`; it still retries before a handle exists.
    @MainActor
    func testFirstResolveWithTypedRecoveryRetriesBeforeAThreadHandleExists() async throws {
        for (code, state, recovery) in [("sourceChanged", "sourceChanged", "rebootstrap"), ("readInterrupted", "retryable", "retryRead")] {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux, initialResolveFailures: 1,
                resolveFailure: (code, state, recovery))
            coordinator.presentation.selectedThreadID = nil
            coordinator.ingestionOpenDetails.remove(thread)
            coordinator.requestNewerPage(thread, latest: true)
            let recovered = await waitForInitialPrefetch(attempts: 1_000) {
                coordinator.presentation.threadSnapshots[thread]?.messages.count == 1 && coordinator.projectionTasks[thread] == nil
            }
            XCTAssertTrue(recovered, code)
            let resolves = await handle.resolveRequests
            XCTAssertEqual(resolves, 2, code)
            XCTAssertNotNil(coordinator.projectionRoutes[thread], code)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testFirstResolveRetryExhaustionKeepsFailureAndAllowsExplicitRetry() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux, initialResolveFailures: 6)
        coordinator.requestNewerPage(thread, latest: true)
        let exhausted = await waitForInitialPrefetch(attempts: 4_000) {
            coordinator.ingestionManualReadThreads.contains(thread) && coordinator.projectionTasks[thread] == nil
        }
        XCTAssertTrue(exhausted)
        let resolves = await handle.resolveRequests
        XCTAssertEqual(resolves, 6, "One attempt and five bounded retries")
        XCTAssertEqual(coordinator.ingestionReadFailureCounts[thread], 5)
        XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread]?.code, "sourceMissing")
        XCTAssertNil(coordinator.ingestionReadRetryTasks[thread])
        XCTAssertNotNil(coordinator.initialProjectionRoutes[thread])
        coordinator.refreshVisibleTranscript(thread)
        XCTAssertNil(coordinator.projectionTasks[thread], "Automatic refresh cannot restart an exhausted retry window")
        coordinator.requestNewerPage(thread, latest: true)
        let recovered = await waitForInitialPrefetch {
            coordinator.presentation.threadSnapshots[thread]?.messages.count == 1 && coordinator.projectionTasks[thread] == nil
        }
        XCTAssertTrue(recovered)
        XCTAssertNil(coordinator.presentation.ingestionReadStatuses[thread])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testFirstResolveRetryStopsWhenItsRouteChanges() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux, initialResolveFailures: 1)
        coordinator.requestNewerPage(thread, latest: true)
        let failed = await waitForInitialPrefetch { coordinator.ingestionReadRetryTasks[thread] != nil }
        XCTAssertTrue(failed)
        let route = try XCTUnwrap(coordinator.initialProjectionRoutes[thread])
        coordinator.initialProjectionRoutes[thread] = .init(transcriptRef: "replacement", providerID: route.providerID,
            binding: route.binding, source: route.source)
        try await Task.sleep(for: .milliseconds(700))
        let resolves = await handle.resolveRequests
        XCTAssertEqual(resolves, 1)
        XCTAssertNil(coordinator.ingestionReadRetryTasks[thread])
        XCTAssertNil(coordinator.projectionRoutes[thread])
        await coordinator.setExperimentEnabled(false)
    }

    /// A search result opens at its match: a record not loaded is read
    /// around from the live cursor, apart from the head; a refused seek, or
    /// one already on screen, reads nothing more and keeps the newest page.
    @MainActor
    func testASearchResultOpensAtItsMatch() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        let presentation = coordinator.presentation
        coordinator.requestNewerPage(thread, latest: true)
        let opened = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-10"]
        }
        XCTAssertTrue(opened)

        // Already loaded: the detail lands without a read.
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-10", excerpt: "Page 10", sequence: 10, sourceOffset: nil))
        XCTAssertEqual(presentation.searchLanding?.recordID, "message-10")
        try await Task.sleep(for: .milliseconds(100))
        var seeks = await handle.seekRequests
        XCTAssertTrue(seeks.isEmpty)
        XCTAssertEqual(presentation.searchLanding?.recordID, "message-10", "the landing waits for the detail to reach its row")

        // Refused (the record moved): no read status, the newest page stays.
        await handle.refuseSeeks("seekRecordMoved")
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3, sourceOffset: nil))
        let abandoned = await waitForInitialPrefetch(attempts: 1_000) { presentation.searchLanding == nil && coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(abandoned)
        seeks = await handle.seekRequests
        XCTAssertEqual(seeks.count, 1)
        XCTAssertNil(presentation.ingestionReadStatuses[thread])
        XCTAssertFalse(coordinator.ingestionManualReadThreads.contains(thread))
        XCTAssertEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, true)
        XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])

        // Read around the match from the live cursor; the landing waits for
        // the detail to reach its row.
        await handle.refuseSeeks(nil)
        let before = try XCTUnwrap(presentation.threadSnapshots[thread]?.ingestionWindow)
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3, sourceOffset: 4096,
                                           seekToken: "0123456789abcdef:u-3"))
        let landed = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-3"]
        }
        XCTAssertTrue(landed)
        seeks = await handle.seekRequests
        XCTAssertEqual(seeks.count, 2)
        let seek = try XCTUnwrap(seeks.last)
        XCTAssertEqual(seek["cursor"]?.stringValue, "live-1")
        XCTAssertEqual(seek["order"]?.numberValue, 3)
        XCTAssertEqual(seek["recordID"]?.stringValue, "message-3")
        XCTAssertEqual(seek["sourceOffset"]?.numberValue, 4096)
        XCTAssertEqual(seek["seekToken"]?.stringValue, "0123456789abcdef:u-3")
        XCTAssertEqual(seek["windowVersion"]?.numberValue, Decimal(before.version))
        let window = try XCTUnwrap(presentation.threadSnapshots[thread]?.ingestionWindow)
        XCTAssertEqual(window.transition, .seek)
        XCTAssertFalse(window.atLiveHead)
        XCTAssertEqual(window.liveCursor, "live-1", "the head stays apart")
        let acknowledged = await handle.acknowledgedVersions
        XCTAssertEqual(acknowledged.last, Int(window.version))
        XCTAssertEqual(presentation.searchLanding?.recordID, "message-3")

        presentation.finishSearchLanding(try XCTUnwrap(presentation.searchLanding))
        XCTAssertNil(presentation.searchLanding)

        // An index the host rebuilt since the search names the match anew:
        // the landing follows the record at the match's order.
        coordinator.openSearchResult(.init(threadID: thread, recordID: "rebuilt:7", excerpt: "Page 7", sequence: 7, sourceOffset: 4096))
        let retargeted = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-7"]
        }
        XCTAssertTrue(retargeted)
        seeks = await handle.seekRequests
        XCTAssertEqual(seeks.last?["recordID"]?.stringValue, "rebuilt:7")
        XCTAssertNil(seeks.last?["seekToken"], "a result without a token sends none")
        XCTAssertEqual(presentation.searchLanding?.recordID, "message-7")
        presentation.finishSearchLanding(try XCTUnwrap(presentation.searchLanding))

        // Refused from another match's page: the thread opens at its newest page.
        await handle.refuseSeeks("seekRecordMoved")
        coordinator.openSearchResult(.init(threadID: thread, recordID: "moved:2", excerpt: "Page 2", sequence: 2, sourceOffset: nil))
        let returned = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.searchLanding == nil &&
                presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == true
        }
        XCTAssertTrue(returned)
        seeks = await handle.seekRequests
        XCTAssertEqual(seeks.last?["recordID"]?.stringValue, "moved:2")
        XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await handle.refuseSeeks(nil)

        // Another thread's selection drops a landing still waiting.
        coordinator.openSearchResult(.init(threadID: thread, recordID: "elsewhere", excerpt: "x", sequence: 5, sourceOffset: nil))
        presentation.select(AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other")!)
        XCTAssertNil(presentation.searchLanding)
        await coordinator.setExperimentEnabled(false)
    }

    /// A host from before seeks reads no page around a match: the result
    /// opens at the newest page without reopening the thread for a seek.
    @MainActor
    func testASearchResultOnAHostThatCannotSeekOpensAtTheNewestPage() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux, seeks: false)
        let presentation = coordinator.presentation
        coordinator.requestNewerPage(thread, latest: true)
        let opened = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-10"]
        }
        XCTAssertTrue(opened)
        // A prefetch unsubscribe already in flight completes on cancellation.
        // Quiesce it before attributing any later control to this search.
        let prefetch = coordinator.cancelInitialPrefetch(thread)
        await prefetch?.value
        // Joining projection work does not join its watch reconciliation.
        for host in coordinator.ingestionHosts.values { await host.interestTask?.value }
        let operations = await handle.operations, unsubscribes = await handle.unsubscribes
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3, sourceOffset: 4096,
                                           seekToken: "0123456789abcdef:u-3"))
        let abandoned = await waitForInitialPrefetch(attempts: 1_000) { presentation.searchLanding == nil && coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(abandoned)
        let seeks = await handle.seekRequests, after = await handle.operations, unsubscribed = await handle.unsubscribes
        XCTAssertTrue(seeks.isEmpty)
        XCTAssertEqual(after.dropFirst(operations.count).filter { $0 != "before" }, [], "no read for the match (older-page prefetch aside)")
        let cancels = await handle.windowCancels
        XCTAssertEqual(unsubscribed, unsubscribes, "the open thread is not reopened (reads since: \(Array(after.dropFirst(operations.count))), "
            + "window cancels: \(cancels), prefetching: \(coordinator.initialPrefetchTasks[thread] != nil), "
            + "hold: \(coordinator.presentationHolds[thread] != nil))")
        XCTAssertEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, true)
        XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        XCTAssertNil(presentation.ingestionReadStatuses[thread])
        await coordinator.setExperimentEnabled(false)
    }

    /// A reader in history who reads another thread keeps their row there.
    /// Leaving the detail releases the thread's window, and Core's anchor
    /// with it: the release keeps the place, selecting another thread keeps
    /// it, and the read that opens the thread again seeks the reader's row.
    @MainActor
    func testAReaderInHistoryKeepsTheirPlaceAfterReadingAnotherThread() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        let presentation = coordinator.presentation
        let messages = { presentation.threadSnapshots[thread]?.messages.map(\.recordID) }
        coordinator.requestNewerPage(thread, latest: true)
        let firstOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(firstOlder)
        try await handle.releaseHistory()
        let secondOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == 2 }
        XCTAssertTrue(secondOlder)
        try await handle.releaseHistory()
        let paged = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.initialPrefetchTasks[thread] == nil && messages() == ["message-8", "message-9", "message-10"]
        }
        XCTAssertTrue(paged)
        // The detail reports the row its viewport starts at.
        presentation.onAction?(.viewportAnchor(threadID: thread, recordID: "message-9"))
        let anchored = await waitForInitialPrefetch(attempts: 1_000) {
            await coordinator.runtime.ingestionReaderPlace(for: thread)?.recordID == "message-9"
        }
        XCTAssertTrue(anchored)

        let route = try XCTUnwrap(coordinator.projectionRoutes[thread])
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        let other = try XCTUnwrap(AgentThreadID(hostID: thread.hostID, providerID: thread.providerID, providerSessionID: "other-thread"))
        host.threads[other] = "other"
        coordinator.historicalRoutes[other] = .init(transcriptRef: "/fixture/other", providerID: other.providerID,
            binding: route.binding, source: route.source)
        await coordinator.bridge.register(.init(id: other, providerName: "Claude",
            availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)))
        presentation.select(other)
        presentation.onAction?(.detailVisibility(thread, false))
        presentation.onAction?(.detailVisibility(other, true))
        let otherOpened = await waitForInitialPrefetch { host.bootstrapped.contains(other) }
        XCTAssertTrue(otherOpened)
        XCTAssertFalse(coordinator.isDisplayingThread(thread))
        let place = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertEqual(place?.recordID, "message-9")
        let sibling = try XCTUnwrap(AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "visible-card"))
        host.threads[sibling] = "visible-card"
        coordinator.ingestionVisibleCards.insert(sibling)
        coordinator.scheduleNativeInterests()
        let watching = await waitForInitialPrefetch { host.interests[sibling] == false }
        XCTAssertTrue(watching)
        await handle.hold("unsubscribe", thread: "visible-card")
        presentation.select(thread)
        presentation.onAction?(.detailVisibility(other, false))
        presentation.onAction?(.detailVisibility(thread, true))
        coordinator.refreshVisibleTranscript(thread)
        let restored = await waitForInitialPrefetch { host.interests[thread] == true && coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(restored)
        let unrelatedDrains = await handle.heldCount("unsubscribe")
        XCTAssertEqual(unrelatedDrains, 0)
        XCTAssertEqual(host.interests[sibling], false)
        try await handle.release("unsubscribe")
        let operations = await handle.operations, seeks = await handle.seekRequests, releases = await handle.releasedHandles
        XCTAssertEqual(operations.filter { $0 == "bootstrap" }.count, 2)
        XCTAssertTrue(seeks.isEmpty)
        XCTAssertTrue(releases.isEmpty)
        let remounted = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertEqual(remounted?.recordID, "message-9")
        XCTAssertEqual(messages(), ["message-8", "message-9", "message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    /// A reader who comes back while their window's release is still in
    /// flight reads their place as soon as the release ends, not on the
    /// detail's next poll.
    @MainActor
    func testAReaderBackBeforeTheReleaseEndsReadsTheirPlaceOnceItEnds() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        let presentation = coordinator.presentation
        coordinator.requestNewerPage(thread, latest: true)
        let firstOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(firstOlder)
        try await handle.releaseHistory()
        let secondOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == 2 }
        XCTAssertTrue(secondOlder)
        try await handle.releaseHistory()
        let paged = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.initialPrefetchTasks[thread] == nil &&
                presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-8", "message-9", "message-10"]
        }
        XCTAssertTrue(paged)
        presentation.onAction?(.viewportAnchor(threadID: thread, recordID: "message-9"))
        let anchored = await waitForInitialPrefetch(attempts: 1_000) {
            await coordinator.runtime.ingestionReaderPlace(for: thread)?.recordID == "message-9"
        }
        XCTAssertTrue(anchored)

        await handle.hold("window.release")
        let other = try XCTUnwrap(AgentThreadID(hostID: thread.hostID, providerID: thread.providerID, providerSessionID: "other-thread"))
        presentation.selectedThreadID = other
        presentation.onAction?(.select(other))
        presentation.onAction?(.detailVisibility(thread, false))
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        let connection = try XCTUnwrap(host.connection)
        let left = await waitForInitialPrefetch { !coordinator.isDisplayingThread(thread) }
        XCTAssertTrue(left)
        let eviction = Task { try await coordinator.reclaimNativeWindow(on: host, connection: connection, except: other) }
        let releasing = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldCount("window.release") == 1 }
        XCTAssertTrue(releasing)

        // Back before the release ends: the old window still shows.
        presentation.selectedThreadID = thread
        presentation.onAction?(.select(thread))
        presentation.onAction?(.detailVisibility(thread, true))
        try await Task.sleep(for: .milliseconds(100))
        let ended = Date()
        try await handle.release("window.release")
        let evicted = try await eviction.value
        XCTAssertTrue(evicted)
        let restored = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.ingestionWindow?.transition == .seek
        }
        XCTAssertTrue(restored)
        XCTAssertLessThan(Date().timeIntervalSince(ended), 2, "read when the release ended, not on the next poll")
        let seeks = await handle.seekRequests
        XCTAssertEqual(seeks.last?["recordID"]?.stringValue, "message-9")
        XCTAssertEqual(coordinator.readerPlaces[thread]?.recordID, "message-9")
        await coordinator.setExperimentEnabled(false)
    }

    /// A reader in history keeps their place across a new connection (the
    /// app came back, the connection dropped): the read seeks their row
    /// rather than leaving them at the newest page, lands there unmarked, and
    /// the detail shows none of the newest page read on the way. Older pages
    /// read into the window that holds the head are history too. A seek cut
    /// off with its connection keeps the place, and the rows before, for the
    /// next connection. A refused place opens at the newest page and pages
    /// older from it; a reader following the newest page reads only it.
    @MainActor
    func testAReaderInHistoryKeepsTheirPlaceAcrossANewConnection() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        let presentation = coordinator.presentation
        let token = { (number: Int) in String(format: "%016lx:u-%ld", number, number) }
        let messages = { presentation.threadSnapshots[thread]?.messages.map(\.recordID) }
        coordinator.requestNewerPage(thread, latest: true)
        let firstOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(firstOlder)
        try await handle.releaseHistory()
        let secondOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == 2 }
        XCTAssertTrue(secondOlder)
        try await handle.releaseHistory()
        let paged = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.initialPrefetchTasks[thread] == nil && messages() == ["message-8", "message-9", "message-10"]
        }
        XCTAssertTrue(paged)
        XCTAssertEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, true, "older pages join the head's window")
        // The detail reports the row its viewport starts at.
        await coordinator.runtime.setIngestionViewportAnchor("message-9", for: thread)

        // The connection is gone; the next one opens the thread at the reader's row.
        let second = try AppleInitialPrefetchTestHandle(epoch: "second-epoch")
        await handle.reconnect(to: second)
        await second.hold("seek")
        coordinator.closeIngestionHosts()
        coordinator.refreshVisibleTranscript(thread)
        let seeking = await waitForInitialPrefetch(attempts: 1_000) { await second.heldCount("seek") == 1 }
        XCTAssertTrue(seeking)
        var operations = await second.operations
        XCTAssertEqual(operations, ["bootstrap"], "the seek is held")
        XCTAssertEqual(messages(), ["message-8", "message-9", "message-10"], "the newest page read on the way is not shown")
        XCTAssertEqual(presentation.searchLanding?.recordID, "message-9")
        XCTAssertEqual(presentation.searchLanding?.marked, false, "the reader's own place is not marked")
        XCTAssertTrue(presentation.loadingTranscriptThreads.contains(thread))
        XCTAssertEqual(coordinator.readerPlaces[thread]?.recordID, "message-9")

        // That connection drops too, before the seek lands: the place and the
        // rows before wait for the next one, with no landing left behind.
        coordinator.closeIngestionHosts()
        let cut = await waitForInitialPrefetch(attempts: 1_000) { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(cut)
        XCTAssertEqual(messages(), ["message-8", "message-9", "message-10"])
        XCTAssertNil(presentation.searchLanding)
        XCTAssertFalse(presentation.loadingTranscriptThreads.contains(thread))
        XCTAssertTrue(coordinator.presentationHolds.isEmpty)
        XCTAssertEqual(coordinator.readerPlaces[thread]?.seekToken, token(9))

        // Core's window holds the newest page by now; the kept place opens.
        let third = try AppleInitialPrefetchTestHandle(epoch: "third-epoch")
        await second.reconnect(to: third)
        coordinator.refreshVisibleTranscript(thread)
        let restored = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.ingestionWindow?.transition == .seek
        }
        XCTAssertTrue(restored)
        let seeks = await third.seekRequests
        XCTAssertEqual(seeks.count, 1)
        let seek = try XCTUnwrap(seeks.last)
        XCTAssertEqual(seek["cursor"]?.stringValue, "live-1")
        XCTAssertEqual(seek["order"]?.numberValue, 9)
        XCTAssertEqual(seek["recordID"]?.stringValue, "message-9")
        XCTAssertEqual(seek["seekToken"]?.stringValue, token(9))
        XCTAssertEqual(messages(), ["message-9"])
        XCTAssertEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, false)
        XCTAssertEqual(presentation.searchLanding?.recordID, "message-9", "the landing waits for the detail to reach its row")
        XCTAssertEqual(presentation.searchLanding?.marked, false)
        XCTAssertTrue(coordinator.presentationHolds.isEmpty)
        XCTAssertEqual(coordinator.readerPlaces[thread]?.seekToken, token(9))
        try await Task.sleep(for: .milliseconds(100))
        operations = await third.operations
        XCTAssertEqual(operations, ["bootstrap", "seek"], "no older-page prefetch from the reader's place")
        presentation.finishSearchLanding(try XCTUnwrap(presentation.searchLanding))

        // Refused (the record moved): the newest page, which pages older as
        // any newly opened thread does.
        let fourth = try AppleInitialPrefetchTestHandle(epoch: "fourth-epoch")
        await third.reconnect(to: fourth)
        await fourth.refuseSeeks("seekRecordMoved")
        coordinator.closeIngestionHosts()
        coordinator.refreshVisibleTranscript(thread)
        let refused = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.searchLanding == nil &&
                presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == true
        }
        XCTAssertTrue(refused)
        XCTAssertEqual(messages(), ["message-10"])
        XCTAssertTrue(coordinator.presentationHolds.isEmpty)
        XCTAssertNil(coordinator.readerPlaces[thread])
        let prefetching = await waitForInitialPrefetch(attempts: 1_000) { await fourth.heldHistoryCount == 1 }
        XCTAssertTrue(prefetching, "the refused place's newest page pages older")
        operations = await fourth.operations
        XCTAssertEqual(operations, ["bootstrap", "seek", "before"])

        // A reader following the newest page reads only it.
        let fifth = try AppleInitialPrefetchTestHandle(epoch: "fifth-epoch")
        await fourth.reconnect(to: fifth)
        // The dropped connection ends the older-page read it was answering.
        coordinator.closeIngestionHosts()
        let dropped = await waitForInitialPrefetch(attempts: 1_000) { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(dropped)
        coordinator.refreshVisibleTranscript(thread)
        let latest = await waitForInitialPrefetch(attempts: 1_000) { await fifth.operations.first == "bootstrap" && coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(latest)
        operations = await fifth.operations
        XCTAssertFalse(operations.contains("seek"))
        XCTAssertNil(presentation.searchLanding)
        await coordinator.setExperimentEnabled(false)
    }

    /// A notification opens its conversation at the newest reply rather than
    /// wait on a read of the reader's place. A place still shown on a live
    /// connection stays; one being read gives way to the newest page that
    /// read started from; one no read has reached yet is never read, even
    /// when the detail reports its old row again. The next opening read ends
    /// that: a place the reader takes later is read as before.
    @MainActor
    func testANotificationOpensTheNewestReplyRatherThanReadTheReadersPlace() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        let presentation = coordinator.presentation
        let messages = { presentation.threadSnapshots[thread]?.messages.map(\.recordID) }
        coordinator.requestNewerPage(thread, latest: true)
        let firstOlder = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(firstOlder)
        try await handle.releaseHistory()
        let paged = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == 2 && messages() == ["message-9", "message-10"] }
        XCTAssertTrue(paged)
        await coordinator.runtime.setIngestionViewportAnchor("message-9", for: thread)

        // Still shown on a live connection: the place stays, unread.
        let shown = await handle.operations
        await coordinator.openNotificationThread(thread)
        try await Task.sleep(for: .milliseconds(100))
        var operations = await handle.operations
        XCTAssertEqual(operations, shown)
        let kept = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertEqual(kept?.recordID, "message-9")
        XCTAssertNil(presentation.latestOpening)

        // Opened while the new connection reads the place: the newest page it
        // read first shows at once, and the seek's reply is dropped.
        let second = try AppleInitialPrefetchTestHandle(epoch: "second-epoch")
        await handle.reconnect(to: second)
        await second.hold("seek")
        coordinator.closeIngestionHosts()
        let closed = await waitForInitialPrefetch(attempts: 1_000) { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(closed)
        coordinator.refreshVisibleTranscript(thread)
        let seeking = await waitForInitialPrefetch(attempts: 1_000) { await second.heldCount("seek") == 1 }
        XCTAssertTrue(seeking)
        XCTAssertEqual(messages(), ["message-9", "message-10"], "the read holds the rows before")
        await coordinator.openNotificationThread(thread)
        XCTAssertEqual(messages(), ["message-10"], "the newest page, not the place")
        XCTAssertEqual(presentation.latestOpening, thread, "the detail follows the newest page")
        XCTAssertFalse(presentation.loadingTranscriptThreads.contains(thread), "the dropped seek is not waited on")
        XCTAssertNil(presentation.searchLanding)
        XCTAssertNil(coordinator.readerPlaces[thread])
        XCTAssertTrue(coordinator.presentationHolds.isEmpty)
        try await second.release("seek")
        let dropped = await waitForInitialPrefetch(attempts: 1_000) { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(dropped)
        XCTAssertEqual(messages(), ["message-10"])
        XCTAssertEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, true)
        XCTAssertNil(presentation.searchLanding)
        XCTAssertNil(coordinator.readerPlaces[thread])

        // Opened before the new connection reads anything: only the newest
        // page is read.
        await coordinator.runtime.setIngestionViewportAnchor("message-10", for: thread)
        let place = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertEqual(place?.recordID, "message-10", "a place the next connection would read")
        let third = try AppleInitialPrefetchTestHandle(epoch: "third-epoch")
        await second.reconnect(to: third)
        coordinator.closeIngestionHosts()
        let ended = await waitForInitialPrefetch(attempts: 1_000) { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(ended)
        await coordinator.openNotificationThread(thread)
        XCTAssertEqual(presentation.latestOpening, thread)
        // A detail mounting with its kept state reports the old row again.
        presentation.onAction?(.viewportAnchor(threadID: thread, recordID: "message-10"))
        let reported = await waitForInitialPrefetch(attempts: 1_000) {
            await coordinator.runtime.ingestionReaderPlace(for: thread)?.recordID == "message-10"
        }
        XCTAssertTrue(reported)
        coordinator.refreshVisibleTranscript(thread)
        let latest = await waitForInitialPrefetch(attempts: 1_000) { await third.operations.first == "bootstrap" && coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(latest)
        operations = await third.operations
        XCTAssertFalse(operations.contains("seek"))
        XCTAssertNil(presentation.searchLanding)
        XCTAssertTrue(coordinator.readerPlacesGivenUp.isEmpty, "the opening read ended the give-up")

        // A place the reader takes later is read as before.
        await coordinator.runtime.setIngestionViewportAnchor("message-10", for: thread)
        let fourth = try AppleInitialPrefetchTestHandle(epoch: "fourth-epoch")
        await third.reconnect(to: fourth)
        coordinator.closeIngestionHosts()
        let gone = await waitForInitialPrefetch(attempts: 1_000) { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(gone)
        coordinator.refreshVisibleTranscript(thread)
        let sought = await waitForInitialPrefetch(attempts: 1_000) { await fourth.operations.contains("seek") }
        XCTAssertTrue(sought)
        let reread = await waitForInitialPrefetch(attempts: 1_000) { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(reread)
        await coordinator.setExperimentEnabled(false)
    }

    /// A match opened while a read is in flight waits for that read, which
    /// may move the window, and is checked again when it ends. A reader who
    /// leaves the match (another thread, the newest page) or a reset ends it.
    @MainActor
    func testASearchResultWaitsForTheReadInFlightAndYieldsToTheReader() async throws {
        let match = { (thread: AgentThreadID, record: String, sequence: UInt64?) in
            AgentSearchResult(threadID: thread, recordID: record, excerpt: "x", sequence: sequence, sourceOffset: nil)
        }
        let settled = { (coordinator: AgentCenterV2Coordinator, thread: AgentThreadID) in
            await self.waitForInitialPrefetch(attempts: 1_000) {
                coordinator.projectionTasks[thread] == nil && coordinator.pendingSeekRequests[thread] == nil
            }
        }

        // Behind a read, a match it does not load is read around.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            coordinator.requestNewerPage(thread, latest: true)
            coordinator.openSearchResult(match(thread, "message-3", 3))
            XCTAssertEqual(coordinator.pendingSeekRequests[thread]?.recordID, "message-3")
            let seeksWhileReading = await handle.seekRequests
            XCTAssertTrue(seeksWhileReading.isEmpty)
            let landed = await settled(coordinator, thread)
            XCTAssertTrue(landed)
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-3"])
            let seeks = await handle.seekRequests
            XCTAssertEqual(seeks.count, 1)
            XCTAssertEqual(presentation.searchLanding?.recordID, "message-3")

            // A reset ends a landing still waiting.
            await coordinator.setExperimentEnabled(false)
            XCTAssertNil(presentation.searchLanding)
        }

        // A loaded match still waits for the read in flight, then needs none.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .moshTmux)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            coordinator.requestNewerPage(thread, latest: true)
            coordinator.openSearchResult(match(thread, "message-10", 10))
            XCTAssertEqual(coordinator.pendingSeekRequests[thread]?.recordID, "message-10")
            XCTAssertTrue(presentation.loadingTranscriptThreads.contains(thread), "the detail waits for the read in flight")
            let ended = await settled(coordinator, thread)
            XCTAssertTrue(ended)
            XCTAssertFalse(presentation.loadingTranscriptThreads.contains(thread))
            let seeks = await handle.seekRequests
            XCTAssertTrue(seeks.isEmpty)
            XCTAssertEqual(presentation.searchLanding?.recordID, "message-10")

            // The newest page, chosen over a match still waiting, ends it.
            coordinator.requestNewerPage(thread, latest: true)
            coordinator.openSearchResult(match(thread, "message-3", 3))
            presentation.onAction?(.returnToLatest(thread))
            let returned = await waitForInitialPrefetch(attempts: 1_000) {
                presentation.searchLanding == nil && coordinator.projectionTasks[thread] == nil
                    && coordinator.pendingSeekRequests[thread] == nil && coordinator.pendingLatestRequests.isEmpty
            }
            XCTAssertTrue(returned)
            let seeksAfterReturn = await handle.seekRequests
            XCTAssertTrue(seeksAfterReturn.isEmpty)
            XCTAssertEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, true)
            await coordinator.setExperimentEnabled(false)
        }

        // Another thread's selection drops a match queued behind a read.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .ssh)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            coordinator.openSearchResult(match(thread, "message-3", 3))
            presentation.select(AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other")!)
            XCTAssertNil(presentation.searchLanding)
            let ended = await settled(coordinator, thread)
            XCTAssertTrue(ended)
            let seeks = await handle.seekRequests
            XCTAssertTrue(seeks.isEmpty)
            await coordinator.setExperimentEnabled(false)
        }

        // A match that cannot be sought opens an empty thread at its newest
        // page, which holds it or not.
        for (record, lands) in [("message-10", true), ("message-3", false)] {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .mosh)
            let presentation = coordinator.presentation
            // A search result's thread is listed, though nothing of it is read.
            let unread = await coordinator.runtime.snapshot(for: thread)
            presentation.apply(thread: try XCTUnwrap(unread, record))
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.isEmpty, true, record)
            coordinator.openSearchResult(match(thread, record, nil))
            XCTAssertNotNil(coordinator.projectionTasks[thread], record)
            let ended = await settled(coordinator, thread)
            XCTAssertTrue(ended, record)
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"], record)
            XCTAssertEqual(presentation.searchLanding?.recordID, lands ? record : nil, record)
            let seeks = await handle.seekRequests
            XCTAssertTrue(seeks.isEmpty, record)
            await coordinator.setExperimentEnabled(false)
        }
    }

    /// A match among rows no host holds open is read again; a match the
    /// reader leaves mid-read keeps the window they chose; navigation queued
    /// after a match that needs no read still runs; and a match queued
    /// behind a receipt gets the read it never had.
    @MainActor
    func testASearchResultReadsPastStaleRowsAndYieldsMidRead() async throws {
        let match = { (thread: AgentThreadID, record: String, sequence: UInt64?) in
            AgentSearchResult(threadID: thread, recordID: record, excerpt: "x", sequence: sequence, sourceOffset: nil)
        }
        let settled = { (coordinator: AgentCenterV2Coordinator, thread: AgentThreadID) in
            await self.waitForInitialPrefetch(attempts: 1_000) {
                coordinator.projectionTasks[thread] == nil && coordinator.pendingSeekRequests[thread] == nil
                    && coordinator.pendingLatestRequests.isEmpty && coordinator.pendingHistoryRequests.isEmpty
            }
        }
        let other = { (thread: AgentThreadID) in AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other")! }

        // Rows from a window the host closed: the match is read again.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            for host in coordinator.ingestionHosts.values { host.bootstrapped.remove(thread) }
            let earlier = await handle.operations.count
            coordinator.openSearchResult(match(thread, "message-10", 10))
            XCTAssertNotNil(coordinator.projectionTasks[thread])
            XCTAssertTrue(presentation.loadingTranscriptThreads.contains(thread), "the detail cannot land on the stale row")
            let landed = await settled(coordinator, thread)
            XCTAssertTrue(landed)
            let operations = await handle.operations.dropFirst(earlier).filter { $0 != "before" }
            // The match is read again: the newest page first. This host
            // refuses a seek to its newest record, so the newest page holds
            // the match, and pages older as any newest page does. The
            // older-page prefetch can still be reading when the rows go
            // stale, and once under load the newest page was read again
            // before the match asked; the match was there and needed no seek.
            XCTAssertEqual(operations.first, "bootstrap", "older-page prefetch aside")
            XCTAssertTrue(operations == ["bootstrap", "seek"] || operations == ["bootstrap"], "\(operations)")
            XCTAssertEqual(presentation.searchLanding?.recordID, "message-10")
            await coordinator.setExperimentEnabled(false)
        }

        // A refresh reading a closed window again shows no spinner; a loaded
        // match there waits for it, then needs no read.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .mosh)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            coordinator.cancelInitialPrefetch(thread)
            for host in coordinator.ingestionHosts.values { host.bootstrapped.remove(thread) }
            coordinator.refreshVisibleTranscript(thread)
            XCTAssertNotNil(coordinator.projectionTasks[thread])
            XCTAssertFalse(presentation.loadingTranscriptThreads.contains(thread))
            coordinator.openSearchResult(match(thread, "message-10", 10))
            XCTAssertTrue(presentation.loadingTranscriptThreads.contains(thread), "the detail waits for the read in flight")
            let landed = await settled(coordinator, thread)
            XCTAssertTrue(landed)
            let seeks = await handle.seekRequests
            XCTAssertTrue(seeks.isEmpty)
            XCTAssertFalse(presentation.loadingTranscriptThreads.contains(thread))
            XCTAssertEqual(presentation.searchLanding?.recordID, "message-10")
            await coordinator.setExperimentEnabled(false)
        }

        // A tap that cancels the older-page prefetch while its unsubscribe
        // is unanswered keeps the connection, and the match is read.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
            let presentation = coordinator.presentation
            await handle.hold("unsubscribe", skipping: 1)
            coordinator.requestNewerPage(thread, latest: true)
            let prefetching = await waitForInitialPrefetch(attempts: 1_000) {
                await handle.heldCount("unsubscribe") == 1 && coordinator.projectionTasks[thread] == nil
            }
            XCTAssertTrue(prefetching)
            XCTAssertNotNil(coordinator.initialPrefetchTasks[thread])
            let connection = try XCTUnwrap(coordinator.ingestionHosts.values.first?.connection)
            coordinator.openSearchResult(match(thread, "message-3", 3))
            try await handle.release("unsubscribe")
            let landed = await settled(coordinator, thread)
            XCTAssertTrue(landed)
            XCTAssertFalse(connection.isClosed)
            XCTAssertTrue(coordinator.ingestionHosts.values.contains { $0.connection === connection })
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-3"])
            let seeks = await handle.seekRequests
            XCTAssertEqual(seeks.count, 1)
            await coordinator.setExperimentEnabled(false)
        }

        // The newest page, chosen while the match is read, keeps the head.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .moshTmux)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            await handle.hold("seek")
            coordinator.openSearchResult(match(thread, "message-3", 3))
            let reading = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldCount("seek") == 1 }
            XCTAssertTrue(reading)
            presentation.onAction?(.returnToLatest(thread))
            let left = await waitForInitialPrefetch(attempts: 1_000) { presentation.searchLanding == nil }
            XCTAssertTrue(left)
            try await handle.release("seek")
            let returned = await settled(coordinator, thread)
            XCTAssertTrue(returned)
            let cancels = await handle.windowCancels
            let seek = await handle.seekRequests.last?["id"]?.stringValue
            XCTAssertTrue(cancels.contains(try XCTUnwrap(seek)), "the match's page is given back unapplied")
            let window = try XCTUnwrap(presentation.threadSnapshots[thread]?.ingestionWindow)
            XCTAssertNotEqual(window.transition, .seek)
            XCTAssertTrue(window.atLiveHead)
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
            await coordinator.setExperimentEnabled(false)
        }

        // Another thread, chosen while the match is read: returning finds
        // the window where it was.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .ssh)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            await handle.hold("seek")
            coordinator.openSearchResult(match(thread, "message-3", 3))
            let reading = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldCount("seek") == 1 }
            XCTAssertTrue(reading)
            presentation.select(other(thread))
            XCTAssertNil(presentation.searchLanding)
            try await handle.release("seek")
            let ended = await settled(coordinator, thread)
            XCTAssertTrue(ended)
            let cancels = await handle.windowCancels
            let seek = await handle.seekRequests.last?["id"]?.stringValue
            XCTAssertTrue(cancels.contains(try XCTUnwrap(seek)))
            XCTAssertNotEqual(presentation.threadSnapshots[thread]?.ingestionWindow?.transition, .seek)
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
            await coordinator.setExperimentEnabled(false)
        }

        // Older paging asked for after a loaded match still runs.
        do {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .mosh)
            let presentation = coordinator.presentation
            coordinator.requestNewerPage(thread, latest: true)
            let opened = await settled(coordinator, thread)
            XCTAssertTrue(opened)
            // The opening's older-page prefetch would read history too.
            coordinator.cancelInitialPrefetch(thread)
            let quiet = await waitForInitialPrefetch(attempts: 1_000) { coordinator.initialPrefetchTasks[thread] == nil }
            XCTAssertTrue(quiet)
            let base = await handle.historyRequests
            coordinator.requestNewerPage(thread, latest: true)
            coordinator.openSearchResult(match(thread, "message-10", 10))
            coordinator.requestOlderPage(thread)
            XCTAssertTrue(coordinator.pendingHistoryRequests.contains(thread))
            let paging = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == base + 1 }
            XCTAssertTrue(paging, "the older page queued after the match is read")
            while await handle.heldHistoryCount > 0 { try await handle.releaseHistory() }
            let ended = await settled(coordinator, thread)
            XCTAssertTrue(ended)
            let seeks = await handle.seekRequests
            XCTAssertTrue(seeks.isEmpty)
            XCTAssertEqual(presentation.searchLanding?.recordID, "message-10")
            await coordinator.setExperimentEnabled(false)
        }

        // A match that cannot be sought, queued behind a receipt, opens the
        // empty thread at its newest page once the receipt ends.
        do {
            let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
            let presentation = coordinator.presentation
            let unread = await coordinator.runtime.snapshot(for: thread)
            presentation.apply(thread: try XCTUnwrap(unread))
            await handle.hold("receipt.frontier")
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "send before the match", queueWhenWorking: false)!
            let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
            let receipt = Task { @MainActor in try await coordinator.prepareOutgoingReceipt(lease) }
            let waiting = await waitForInitialPrefetch(attempts: 1_000) { await handle.heldCount("receipt.frontier") == 1 }
            XCTAssertTrue(waiting)
            coordinator.openSearchResult(match(thread, "message-10", nil))
            XCTAssertEqual(coordinator.pendingSeekRequests[thread]?.recordID, "message-10")
            try await handle.release("receipt.frontier")
            try await receipt.value
            let landed = await settled(coordinator, thread)
            XCTAssertTrue(landed)
            XCTAssertEqual(presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
            XCTAssertEqual(presentation.searchLanding?.recordID, "message-10")
            await coordinator.runtime.releaseLease(lease, result: .verified)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    private func waitForInitialPrefetch(attempts: Int = 200, _ predicate: @MainActor () async -> Bool) async -> Bool {
        // At least `attempts` polls, and never less than ten seconds. A count
        // alone is about a second on an idle machine and no time at all on a
        // starved one, where the work being waited for slows as much as the
        // sleeps do: with two builds running beside the tests, the second
        // history request arrived after 200 polls had already gone by.
        let deadline = ContinuousClock.now + .seconds(10)
        var remaining = attempts
        while true {
            if await predicate() { return true }
            remaining -= 1
            if remaining <= 0, ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    func testSameConversationResyncKeepsFollowingRowsUntilRefillAndIgnoresLateStatus() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch { await handle.historyRequests == count }
            XCTAssertTrue(waiting)
            try await handle.releaseHistory()
        }
        let loaded = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(loaded)
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        XCTAssertEqual(old.map(\.recordID), ["message-8", "message-9", "message-10"])
        coordinator.visibleTranscriptBounds[thread] = ("message-8", "message-10")
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        let connection = try XCTUnwrap(host.connection)
        await connection.onResync?("thread")
        let refilling = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(refilling)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        XCTAssertNotNil(coordinator.presentationHolds[thread])
        // A watch's old classifier can arrive after replacement has begun.
        for recovery in ["rebootstrap"] {
            let status = try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string("failed"),
                "domain": .string("source"), "recovery": .string(recovery), "code": .string("sourceChanged")]))
            coordinator.handleNativeReadStatus(status, threadID: thread, host: host)
            XCTAssertFalse(coordinator.initialPrefetchTasks[thread]?.isCancelled ?? true)
        }
        try await handle.releaseHistory()
        let more = await waitForInitialPrefetch { await handle.historyRequests == 4 }
        XCTAssertTrue(more)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old, "one replacement page cannot shrink the view")
        try await handle.releaseHistory()
        let replaced = await waitForInitialPrefetch { coordinator.presentationHolds[thread] == nil && coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(replaced)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSecondResyncRetiresGatedBootstrapBeforeRemovingItsHold() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await handle.hold("bootstrap")
        await host.connection?.onResync?("thread")
        let gated = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
        XCTAssertTrue(gated)
        let retired = coordinator.projectionTaskIDs[thread]
        await host.connection?.onResync?("thread")
        XCTAssertNotEqual(coordinator.projectionTaskIDs[thread], retired)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        try await handle.release("bootstrap")
        for count in 3...4 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
                return await handle.historyRequests == count
            }
            XCTAssertTrue(waiting)
            XCTAssertNotNil(coordinator.presentationHolds[thread]?.replacement)
            try await handle.releaseHistory()
        }
        let done = await waitForInitialPrefetch {
            XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
            return coordinator.initialPrefetchTasks[thread] == nil && coordinator.projectionTasks[thread] == nil
        }
        XCTAssertTrue(done)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReturnToLatestAtHeadPublishesReplacementAndStopsRefill() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let staged = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(staged)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, true)
        let before = await handle.operations
        coordinator.requestOlderPage(thread)
        coordinator.requestOlderPage(thread, fill: true)
        coordinator.presentation.onAction?(.returnToLatest(thread))
        let ended = await waitForInitialPrefetch { coordinator.presentationHolds[thread] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        try await handle.releaseHistory()
        let idle = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(idle)
        coordinator.refreshVisibleTranscript(thread)
        let refreshed = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(refreshed)
        let after = await handle.operations
        XCTAssertEqual(after, before, "latest publishes the staged head without another read or coverage page")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReturnToLatestAtHeadWithoutHoldOnlyScrollsLocally() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let before = await handle.operations
        coordinator.presentation.onAction?(.returnToLatest(thread))
        // Actions run in their own main-actor task.
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(coordinator.projectionTasks[thread])
        let after = await handle.operations
        XCTAssertEqual(after, before)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSurfaceHideKeepsRowsAndReturnHoldsTheNextBootstrap() async throws {
        let (coordinator, thread, binding, handle) = try await makeLoadedReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let staged = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(staged)
        let firstToken = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        coordinator.setSurfaceDemand(false)
        await coordinator.initialPrefetchTasks[thread]?.value
        try await handle.releaseHistory() // The retired refill's exact transaction was cancelled.
        XCTAssertFalse(host.connection?.isClosed ?? true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, firstToken)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        coordinator.presentation.onAction?(.detailVisibility(thread, false))
        for _ in 0..<20 { await Task.yield() }
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 8)
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-10"), 10)
        XCTAssertEqual(coordinator.bridge.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await handle.hold("bootstrap")
        coordinator.setSurfaceDemand(true)
        coordinator.refreshVisibleTranscript(thread)
        let returning = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
        XCTAssertTrue(returning)
        XCTAssertNotEqual(coordinator.presentationHolds[thread]?.token, firstToken)
        XCTAssertNotNil(coordinator.presentationHolds[thread]?.replacement)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        try await handle.release("bootstrap")
        for count in 4...5 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
                return await handle.historyRequests == count
            }
            XCTAssertTrue(waiting)
            try await handle.releaseHistory()
        }
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    private func refreshHiddenLifecycle(_ coordinator: AgentCenterV2Coordinator, thread: AgentThreadID,
                                        binding: AgentTerminalBinding, sequence: UInt64 = 1) async throws {
        let envelope = try XCTUnwrap(AgentLifecycleEnvelope(version: 9, providerID: .claude,
            event: .userPromptSubmit, status: .working, providerSessionID: thread.providerSessionID,
            agentPID: 42, transcriptRef: "ref", eventSequence: sequence, sourceTimestampNanoseconds: sequence * 1_000_000_000))
        let accepted = await coordinator.runtime.applyLifecycle(envelope,
            proof: .init(hostID: thread.hostID, binding: binding, sourceIdentity: "fixture-route", processIDs: [42]),
            expectedSourceIdentity: "fixture-route")
        XCTAssertEqual(accepted, .accepted(threadID: thread))
        // The lifecycle worker refreshes this same Core snapshot before its
        // surface-demand guard. It contains the staged single newest page.
        await coordinator.bridge.refresh(thread)
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        XCTAssertEqual(coordinator.bridge.threadSnapshots[thread]?.summary.status, .working)
    }

    @MainActor
    func testHiddenPeerHeartbeatsRestoresSelectedFirstAndRecoversAnExpiredWindow() async throws {
        let clock = AppleSearchTestGate()
        let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux, heartbeatSleep: { interval in
            XCTAssertEqual(interval, .seconds(10))
            await clock.wait()
        })
        let key = AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)
        let host = try XCTUnwrap(coordinator.ingestionHosts[key])
        let connection = try XCTUnwrap(host.connection)
        coordinator.nativeInventoryWorked[binding.liveSessionID] = true
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let reading = await waitForInitialPrefetch { await handle.historyRequests == count }
            XCTAssertTrue(reading)
            try await handle.releaseHistory()
        }
        let ready = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil && host.interests[thread] == true }
        XCTAssertTrue(ready)
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "", sequence: 3))
        let detached = await waitForInitialPrefetch {
            coordinator.projectionTasks[thread] == nil && coordinator.presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == false
        }
        XCTAssertTrue(detached)
        coordinator.presentation.finishSearchLanding(try XCTUnwrap(coordinator.presentation.searchLanding))
        let window = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow)
        let card = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "card")!
        host.threads[card] = "card"
        coordinator.ingestionVisibleCards.insert(card)
        coordinator.scheduleNativeInterests()
        await host.interestTask?.value
        let operations = await handle.operations
        for round in 0..<2 {
            let initialSubscriptions = await handle.subscriptions.count
            if round == 1 { await handle.appendOnNextFastSubscription() }
            coordinator.setSurfaceDemand(false)
            XCTAssertFalse(coordinator.isDisplayingThread(thread))
            XCTAssertNil(coordinator.presentationHolds[thread])
            if round == 0 {
                await host.interestTask?.value
                XCTAssertTrue(host.interests.isEmpty)
                for tick in 1...4 {
                    let sleeping = await waitForInitialPrefetch { await clock.isWaiting }
                    XCTAssertTrue(sleeping)
                    await clock.release()
                    let beat = await waitForInitialPrefetch { await handle.heartbeats == tick }
                    XCTAssertTrue(beat)
                }
                let parked = await handle.subscriptions.count
                XCTAssertEqual(parked, initialSubscriptions)
                XCTAssertTrue(coordinator.inventoryTasks.isEmpty)
                coordinator.heartbeatSleep = { try await Task.sleep(for: $0) }
            }
            coordinator.setSurfaceDemand(true, restoring: thread)
            coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: UUID()))
            let restored = await waitForInitialPrefetch { host.interests[thread] == true && host.interests[card] == false && host.interestTask == nil }
            XCTAssertTrue(restored)
            XCTAssertTrue(coordinator.ingestionHosts[key]?.connection === connection)
            let requests = Array((await handle.subscriptions).dropFirst(initialSubscriptions))
            XCTAssertEqual(requests.compactMap { $0["thread"]?.stringValue }, ["thread", "card"])
            XCTAssertEqual(requests.compactMap { $0["interest"]?.stringValue }, ["fast", "slow"])
            XCTAssertEqual(requests.first?["liveCursor"]?.stringValue, window.liveCursor)
            XCTAssertEqual(requests.first?["windowVersion"]?.numberValue, Decimal(window.version))
            if round == 1 {
                let caughtUp = await waitForInitialPrefetch {
                    let now = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
                    return now?.version == window.version + 1 && connection.ownsWindow("thread", snapshot: now)
                }
                XCTAssertTrue(caughtUp)
            }
            let now = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
            let place = await coordinator.runtime.ingestionReaderPlace(for: thread)
            let reads = await handle.operations
            if round == 0 { XCTAssertEqual(now, window) }
            else {
                XCTAssertEqual(now?.headSegmentID, "head-11")
                XCTAssertEqual(now?.viewportSegmentIDs, window.viewportSegmentIDs)
                XCTAssertEqual(now?.atLiveHead, false)
                let acks = await handle.acknowledgedVersions
                XCTAssertEqual(acks.filter { $0 == Int(window.version + 1) }.count, 1)
            }
            XCTAssertEqual(place?.recordID, "message-3")
            XCTAssertEqual(reads, operations)
        }
        coordinator.setSurfaceDemand(false)
        await host.interestTask?.value
        await handle.expireOnNextFastSubscription()
        coordinator.setSurfaceDemand(true, restoring: thread)
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: UUID()))
        let recovered = await waitForInitialPrefetch {
            let reads = await handle.operations
            return Array(reads.dropFirst(operations.count)) == ["bootstrap", "seek"] &&
                coordinator.projectionTasks[thread] == nil && host.interests[thread] == true && host.interests[card] == false
        }
        XCTAssertTrue(recovered)
        XCTAssertTrue(coordinator.ingestionHosts[key]?.connection === connection)
        let recoveredPlace = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertEqual(recoveredPlace?.recordID, "message-3")
        let openedHandles = await handle.bootstrapHandles
        XCTAssertEqual(openedHandles, ["thread", "thread"])
        await coordinator.setApplicationActive(false)
        let closed = await waitForInitialPrefetch { connection.isClosed }
        XCTAssertTrue(closed)
        XCTAssertTrue(coordinator.ingestionHosts.isEmpty)
        await clock.release()
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testListReturnAndRetiredDetailCannotGateAnotherHostsCards() async throws {
        let (coordinator, selected, binding, relay) = try await makeLoadedReplacementFixture()
        let (_, sibling, otherBinding, _) = try await makeInitialPrefetchFixture(transport: .ssh, coordinator: coordinator)
        let selectedHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: binding.liveSessionID, binding: binding)])
        let siblingHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: otherBinding.liveSessionID, binding: otherBinding)])
        coordinator.presentation.selectedThreadID = selected
        coordinator.ingestionOpenDetails.remove(sibling)
        coordinator.ingestionVisibleCards.insert(sibling)
        coordinator.setSurfaceDemand(false)
        await selectedHost.interestTask?.value
        await siblingHost.interestTask?.value
        let fastBefore = await relay.subscriptions.filter { $0["interest"] == .string("fast") }.count
        coordinator.setSurfaceDemand(true) // Compact list or palette, with a cached selection.
        let listed = await waitForInitialPrefetch { siblingHost.interests[sibling] == false }
        XCTAssertTrue(listed)
        XCTAssertNil(coordinator.pendingSelectedWatch)
        let fastAfter = await relay.subscriptions.filter { $0["interest"] == .string("fast") }.count
        XCTAssertEqual(fastAfter, fastBefore)

        let oldCard = AgentThreadID(hostID: selected.hostID, providerID: .claude, providerSessionID: "old-card")!
        selectedHost.threads[oldCard] = "old-card"
        coordinator.ingestionVisibleCards.insert(oldCard)
        coordinator.scheduleNativeInterests()
        await selectedHost.interestTask?.value
        XCTAssertEqual(selectedHost.interests[oldCard], false)
        await relay.hold("unsubscribe", thread: "old-card")
        coordinator.setSurfaceDemand(false)
        await siblingHost.interestTask?.value
        let draining = await waitForInitialPrefetch { await relay.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(draining)
        await relay.hold("subscribe", thread: "thread")
        coordinator.setSurfaceDemand(true, restoring: selected)
        let owner = try XCTUnwrap(coordinator.pendingSelectedWatch)
        try await relay.failHeld("unsubscribe", code: "unavailable")
        let restoring = await waitForInitialPrefetch { await relay.heldCount("subscribe") == 1 }
        XCTAssertTrue(restoring)
        XCTAssertEqual(coordinator.pendingSelectedWatch, owner, "the failed card drain belongs to another handle")
        XCTAssertNil(siblingHost.interests[sibling])
        coordinator.unregisterSessionSource(sessionID: binding.liveSessionID, registrationID: selectedHost.registrationID)
        let resumed = await waitForInitialPrefetch { siblingHost.interests[sibling] == false }
        XCTAssertTrue(resumed)
        XCTAssertNil(coordinator.pendingSelectedWatch)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testManualResyncAfterFastAckReleasesOtherHostsCards() async throws {
        let (coordinator, selected, binding, relay) = try await makeLoadedReplacementFixture()
        let (_, sibling, other, _) = try await makeInitialPrefetchFixture(transport: .ssh, coordinator: coordinator)
        let host = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: binding.liveSessionID, binding: binding)])
        let peer = try XCTUnwrap(host.connection)
        let siblingHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: other.liveSessionID, binding: other)])
        coordinator.presentation.selectedThreadID = selected
        coordinator.ingestionOpenDetails.remove(sibling)
        coordinator.ingestionVisibleCards.insert(sibling)
        coordinator.setSurfaceDemand(false)
        await host.interestTask?.value
        await siblingHost.interestTask?.value
        await relay.hold("subscribe", thread: "thread")
        coordinator.setSurfaceDemand(true, restoring: selected)
        let subscribing = await waitForInitialPrefetch { await relay.heldCount("subscribe") == 1 }
        XCTAssertTrue(subscribing)
        let receive = peer.onReadStatus
        var manualArrivedBeforeCompletion = false
        peer.onReadStatus = { handle, status in
            if status.recovery == .manual {
                manualArrivedBeforeCompletion = coordinator.pendingSelectedWatch?.thread == selected &&
                    host.interests[selected] == nil && !peer.isSubscribed(handle)
            }
            await receive?(handle, status)
        }
        await relay.failNextFastSubscriptionAfterAck()
        try await relay.release("subscribe")
        let recovered = await waitForInitialPrefetch {
            coordinator.ingestionManualReadThreads.contains(selected) && coordinator.pendingSelectedWatch == nil &&
                siblingHost.interests[sibling] == false && host.interestTask == nil
        }
        XCTAssertTrue(manualArrivedBeforeCompletion)
        XCTAssertTrue(recovered)
        XCTAssertNil(host.interests[selected])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testHiddenCardWaitsForConflictingControlAndFinishesDrain() async throws {
        let (coordinator, thread, binding, relay) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        let host = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: binding.liveSessionID, binding: binding)])
        let peer = try XCTUnwrap(host.connection)
        coordinator.ingestionOpenDetails.remove(thread)
        coordinator.ingestionVisibleCards.insert(thread)
        coordinator.scheduleNativeInterests()
        await host.interestTask?.value
        XCTAssertTrue(peer.isSubscribed("thread"))
        await relay.hold("subscribe", thread: "thread")
        let conflict = Task { try await peer.request(["kind": .string("subscribe"), "thread": .string("thread"), "interest": .string("slow")]) }
        let held = await waitForInitialPrefetch { await relay.heldCount("subscribe") == 1 }
        XCTAssertTrue(held)
        coordinator.setSurfaceDemand(false)
        let pending = await waitForInitialPrefetch { coordinator.nativeInterestPasses[ObjectIdentifier(host)]?.thread == thread }
        XCTAssertTrue(pending)
        XCTAssertTrue(peer.isSubscribed("thread"))
        await relay.hold("unsubscribe", thread: "thread")
        try await relay.release("subscribe")
        _ = try await conflict.value
        let draining = await waitForInitialPrefetch { await relay.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(draining)
        try await relay.failHeld("unsubscribe", code: "unavailable")
        let drained = await waitForInitialPrefetch { host.interestTask == nil && host.interests[thread] == nil && !peer.isSubscribed("thread") }
        XCTAssertTrue(drained)
        XCTAssertFalse(peer.isClosed)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRegistrationRetirementEndsSelectedPriorityDuringReplacementHello() async throws {
        let (coordinator, thread, binding, relay) = try await makeLoadedReplacementFixture()
        let key = AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)
        let old = try XCTUnwrap(coordinator.ingestionHosts[key]?.connection)
        let source = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID]?.source)
        let next = try AppleInitialPrefetchTestHandle(holdHello: true)
        await relay.reconnect(to: next)
        coordinator.setSurfaceDemand(false)
        await old.close()
        coordinator.setSurfaceDemand(true, restoring: thread)
        let waiting = await waitForInitialPrefetch { await next.waitingForFrame }
        XCTAssertTrue(waiting)
        let owner = try XCTUnwrap(coordinator.pendingSelectedWatch)
        XCTAssertEqual(owner.thread, thread)
        XCTAssertNil(owner.peer)
        let read = try XCTUnwrap(coordinator.projectionTasks[thread])
        coordinator.unregisterSessionSource(sessionID: binding.liveSessionID, registrationID: source.registrationID)
        XCTAssertNil(coordinator.pendingSelectedWatch)
        await read.value
        XCTAssertNil(coordinator.projectionRoutes[thread])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testOffscreenNotificationOpensDetachedWindowAtLatest() async throws {
        let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture()
        let model = coordinator.presentation
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "", sequence: 3))
        let detached = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil &&
            model.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == false }
        XCTAssertTrue(detached)
        model.finishSearchLanding(try XCTUnwrap(model.searchLanding))
        coordinator.setSurfaceDemand(false)
        model.selectedThreadID = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other")
        let reads = await relay.operations
        await coordinator.openNotificationThread(thread)
        XCTAssertEqual(model.latestOpening, thread)
        model.selectedThreadID = thread
        await relay.rejectBusyBootstraps(AppleAgentIngestionConnection.busyRetries + 1)
        coordinator.setSurfaceDemand(true, restoring: thread)
        let rejected = try XCTUnwrap(coordinator.projectionTasks[thread])
        await rejected.value
        XCTAssertTrue(coordinator.readerPlacesGivenUp.contains(thread))
        let oldWindow = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
        XCTAssertEqual(oldWindow?.atLiveHead, false)
        XCTAssertTrue(coordinator.ingestionHosts.values.contains { $0.connection?.ownsWindow("thread", snapshot: oldWindow) == true })
        model.onAction?(.detailVisibility(thread, true, mount: UUID()))
        coordinator.refreshVisibleTranscript(thread)
        let arrived = await waitForInitialPrefetch {
            model.threadSnapshots[thread]?.messages.last?.recordID == "message-10" &&
                model.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == true && coordinator.projectionTasks[thread] == nil
        }
        XCTAssertTrue(arrived)
        let returned = Array((await relay.operations).dropFirst(reads.count))
        XCTAssertEqual(returned.filter { $0 == "bootstrap" }.count, AppleAgentIngestionConnection.busyRetries + 2)
        XCTAssertFalse(returned.contains("seek"))
        XCTAssertFalse(coordinator.readerPlacesGivenUp.contains(thread))
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.readerPlaces[thread])
        let place = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertNil(place)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testFifthWindowCountsBootstrapReservationsAndEvictsOnlyEligibleLRU() async throws {
        let (coordinator, displayed, binding, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        let source = try XCTUnwrap(coordinator.projectionRoutes[displayed]?.source)
        var threads: [AgentThreadID] = []
        for index in 1...4 {
            let name = "card-\(index)"
            let thread = AgentThreadID(hostID: displayed.hostID, providerID: .claude, providerSessionID: name)!
            host.threads[thread] = name
            coordinator.historicalRoutes[thread] = .init(transcriptRef: name, providerID: .claude, binding: binding, source: source)
            await coordinator.bridge.register(.init(id: thread, providerName: "Claude",
                availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)))
            threads.append(thread)
        }
        for thread in threads.prefix(2) {
            coordinator.projectHistoricalIfNeeded(thread)
            await coordinator.projectionTasks[thread]?.value
            coordinator.noteWindowSelection(thread)
        }
        await handle.hold("bootstrap", thread: "card-3")
        coordinator.projectHistoricalIfNeeded(threads[2])
        let fourthPending = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
        XCTAssertTrue(fourthPending)
        XCTAssertEqual(host.windowReservations, [threads[2]])
        let fifth = threads[3]
        let beforeDiscovery = host.windowOrder
        coordinator.presentation.selectedThreadID = fifth // A selection retained behind the compact list.
        coordinator.projectDiscoveredTranscript(fifth, route: try XCTUnwrap(coordinator.historicalRoutes[fifth]))
        await coordinator.projectionTasks[fifth]?.value
        coordinator.presentation.selectedThreadID = displayed
        let discoveryReleases = await handle.releasedHandles
        XCTAssertTrue(discoveryReleases.isEmpty)
        XCTAssertEqual(host.windowOrder, beforeDiscovery)
        XCTAssertFalse(host.bootstrapped.contains(fifth))
        coordinator.projectHistoricalIfNeeded(threads[3])
        await coordinator.projectionTasks[threads[3]]?.value
        try await handle.release("bootstrap")
        await coordinator.projectionTasks[threads[2]]?.value
        let releases = await handle.releasedHandles
        XCTAssertEqual(releases, ["card-1"])
        XCTAssertEqual(host.bootstrapped, Set([displayed, threads[1], threads[2], threads[3]]))
        let cleared = await coordinator.runtime.ingestionWindowSnapshot(for: threads[0])
        XCTAssertNil(cleared)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[displayed]?.messages.count, 3)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testServiceWindowCapacityReclaimsOnceThenPreservesTypedRecovery() async throws {
        for failures in [1, 2] {
            let (coordinator, displayed, binding, handle) = try await makeLoadedReplacementFixture()
            let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
            let source = try XCTUnwrap(coordinator.projectionRoutes[displayed]?.source)
            for name in ["old", "new"] {
                let id = AgentThreadID(hostID: displayed.hostID, providerID: .claude, providerSessionID: name)!
                await coordinator.bridge.register(.init(id: id, providerName: "Claude",
                    availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)))
                host.threads[id] = name
                coordinator.historicalRoutes[id] = .init(transcriptRef: name, providerID: .claude, binding: binding, source: source)
                if name == "new" {
                    await handle.refuseNextBootstraps(1)
                    coordinator.projectDiscoveredTranscript(id, route: try XCTUnwrap(coordinator.historicalRoutes[id]))
                    await coordinator.projectionTasks[id]?.value
                    let released = await handle.releasedHandles
                    XCTAssertTrue(released.isEmpty, "an automatic read at service capacity preserves user windows")
                    XCTAssertFalse(coordinator.ingestionManualReadThreads.contains(id))
                    let before = await handle.operations, drains = await handle.unsubscribes
                    coordinator.projectDiscoveredTranscript(id, route: try XCTUnwrap(coordinator.historicalRoutes[id]))
                    await coordinator.projectionTasks[id]?.value
                    let repeated = await handle.operations, laterDrains = await handle.unsubscribes
                    XCTAssertEqual(repeated, before)
                    XCTAssertEqual(laterDrains, drains)
                    await handle.refuseNextBootstraps(failures)
                }
                coordinator.projectHistoricalIfNeeded(id)
                await coordinator.projectionTasks[id]?.value
                if name == "new" {
                    XCTAssertEqual(host.bootstrapped.contains(id), failures == 1)
                    XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[id]?.code, failures == 2 ? "windowCapacity" : nil)
                }
            }
            let reads = await handle.operations, released = await handle.releasedHandles
            XCTAssertEqual(reads.filter { $0 == "bootstrap" }.count, 5, "two loaded, one discovery refusal, two user attempts")
            XCTAssertEqual(released, ["old"])
            XCTAssertTrue(host.bootstrapped.contains(displayed))
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testHideDrainsAcceptedAckAndMemoryPressureFencesLateReply() async throws {
        for pressure in [false, true] {
            let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .mosh)
            let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
            let connection = try XCTUnwrap(host.connection)
            await handle.hold("window.ack")
            coordinator.refreshVisibleTranscript(thread)
            let read = try XCTUnwrap(coordinator.projectionTasks[thread])
            let waiting = await waitForInitialPrefetch { await handle.heldCount("window.ack") == 1 }
            XCTAssertTrue(waiting)
            let staged = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
            XCTAssertNotNil(staged)
            XCTAssertFalse(connection.ownsWindow("thread", snapshot: staged))
            coordinator.setSurfaceDemand(false)
            if pressure { await coordinator.handleMemoryWarning() }
            try await handle.release("window.ack")
            await read.value
            let after = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
            XCTAssertEqual(host.bootstrapped.contains(thread), !pressure)
            if pressure {
                XCTAssertTrue(coordinator.ingestionHosts.isEmpty)
                XCTAssertNil(after)
            } else {
                XCTAssertEqual(after, staged)
                XCTAssertTrue(connection.ownsWindow("thread", snapshot: after))
                XCTAssertTrue(host.interests.isEmpty)
            }
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testNewPeerWithSameEpochReopensOnlySelectedThread() async throws {
        let (coordinator, thread, binding, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        let old = try XCTUnwrap(host.connection)
        let other = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "sibling")!
        host.threads[other] = "sibling"
        let source = try XCTUnwrap(coordinator.projectionRoutes[thread]?.source)
        coordinator.historicalRoutes[other] = .init(transcriptRef: "/fixture/sibling", providerID: other.providerID,
            binding: binding, source: source)
        await coordinator.bridge.register(.init(id: other, providerName: "Claude",
            availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)))
        coordinator.projectHistoricalIfNeeded(other)
        await coordinator.projectionTasks[other]?.value
        let siblingWindow = await coordinator.runtime.ingestionWindowSnapshot(for: other)
        XCTAssertNotNil(siblingWindow)
        let next = try AppleInitialPrefetchTestHandle(epoch: try XCTUnwrap(old.epoch))
        await handle.reconnect(to: next)
        coordinator.nativeInventoryWorked[binding.liveSessionID] = true
        coordinator.setSurfaceDemand(false)
        await old.close()
        coordinator.setSurfaceDemand(true, restoring: thread)
        coordinator.presentation.onAction?(.detailVisibility(thread, true))
        for count in 1...2 {
            let reading = await waitForInitialPrefetch { await next.historyRequests == count }
            XCTAssertTrue(reading)
            try await next.releaseHistory()
        }
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        let operations = await next.operations
        XCTAssertEqual(operations, ["bootstrap", "before", "before"])
        let retained = await coordinator.runtime.ingestionWindowSnapshot(for: other)
        XCTAssertEqual(retained, siblingWindow)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testLateWindowAckCannotPublishRetiredLocatorOrReadOwner() async throws {
        for changesLocator in [true, false] {
            let (coordinator, thread, binding, relay) = try await makeInitialPrefetchFixture(transport: .mosh)
            let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
            let route = try XCTUnwrap(coordinator.projectionRoutes[thread])
            await relay.hold("window.ack")
            coordinator.refreshVisibleTranscript(thread)
            let read = try XCTUnwrap(coordinator.projectionTasks[thread])
            let waiting = await waitForInitialPrefetch { await relay.heldCount("window.ack") == 1 }
            XCTAssertTrue(waiting)
            coordinator.setSurfaceDemand(false)
            coordinator.projectionRoutes.removeValue(forKey: thread)
            let locator = changesLocator ? "/fixture/replacement" : route.transcriptRef
            if changesLocator {
                coordinator.threadRoutes[thread]?.lifecycleEvent = .init(version: 9, provider: "claude", event: "Stop",
                    state: .idle, reason: "", timestampNanoseconds: 1, providerSessionID: thread.providerSessionID,
                    turnID: "", notificationType: "", permissionMode: "", agentPID: binding.agentPID, transcriptRef: locator)
            } else { coordinator.projectionTaskIDs.removeValue(forKey: thread) }
            coordinator.projectDiscoveredTranscript(thread, route: .init(transcriptRef: locator, providerID: .claude,
                binding: binding, source: route.source))
            try await relay.release("window.ack")
            await read.value
            let acked = await relay.acknowledgedVersions
            XCTAssertEqual(acked, [1])
            XCTAssertTrue(host.connection?.hasAcknowledgedWindow("thread") == true)
            XCTAssertFalse(host.bootstrapped.contains(thread))
            XCTAssertNil(coordinator.committedWindowPeers[thread])
            XCTAssertNil(coordinator.projectionRoutes[thread])
            XCTAssertEqual(coordinator.initialProjectionRoutes[thread]?.transcriptRef, locator)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testRouteRetirementBetweenCoreCommitAndFirstWireAck() async throws {
        let core = AgentCenterRuntime(), gate = AppleReceiptExpiryGate()
        let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil, snapshotReader: { thread in
            let read = await core.sequencedSnapshot(for: thread)
            if read.snapshot?.ingestionWindow != nil { await gate.hold() }
            return read
        })
        let coordinator = AgentCenterV2Coordinator(runtime: core, metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("before-ack-\(UUID()).json")), bridge: bridge)
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let (_, thread, _, relay) = try await makeInitialPrefetchFixture(transport: .sshTmux, coordinator: coordinator)
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        coordinator.refreshVisibleTranscript(thread)
        let read = try XCTUnwrap(coordinator.projectionTasks[thread])
        await gate.waitUntilHeld()
        let committed = await core.ingestionWindowSnapshot(for: thread)
        let early = await relay.acknowledgedVersions
        XCTAssertEqual(committed?.version, 1)
        XCTAssertTrue(early.isEmpty)
        coordinator.threadRoutes.removeValue(forKey: thread)
        coordinator.projectionRoutes.removeValue(forKey: thread)
        coordinator.projectionTaskIDs.removeValue(forKey: thread)
        read.cancel()
        coordinator.ingestionManualReadThreads.insert(thread)
        await core.releaseIngestionWindow(for: thread)
        await gate.release()
        await read.value
        let acks = await relay.acknowledgedVersions, cancels = await relay.windowCancels
        XCTAssertEqual(acks, [1])
        XCTAssertTrue(cancels.isEmpty)
        XCTAssertTrue(host.connection?.ownsWindow("thread", snapshot: committed) == true)
        XCTAssertTrue(coordinator.ingestionManualReadThreads.contains(thread))
        XCTAssertNil(coordinator.projectionRoutes[thread])
        XCTAssertFalse(host.bootstrapped.contains(thread))
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testCarrierLossKeepsSuspendedReplacementUntilSuccessorRefill() async throws {
        for returnedBeforeLoss in [false, true] {
            let (coordinator, thread, binding, relay) = try await makeBackgroundReplacementFixture()
            let route = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID])
            let before = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
            coordinator.setSurfaceDemand(false)
            if returnedBeforeLoss { coordinator.setSurfaceDemand(true) }
            let hold = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
            coordinator.agentCarrierChanged(sessionID: binding.liveSessionID, registrationID: route.source.registrationID, connected: false)
            try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
            XCTAssertEqual(coordinator.presentationHolds[thread]?.token, hold)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, before)
            let next = try AppleInitialPrefetchTestHandle(epoch: "successor")
            await relay.reconnect(to: next)
            coordinator.agentCarrierChanged(sessionID: binding.liveSessionID, registrationID: route.source.registrationID, connected: true)
            coordinator.setSurfaceDemand(true, restoring: thread)
            coordinator.refreshVisibleTranscript(thread)
            for count in 1...2 {
                let filling = await waitForInitialPrefetch { await next.historyRequests == count }
                XCTAssertTrue(filling)
                XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, before)
                try await next.releaseHistory()
            }
            let settled = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
            XCTAssertTrue(settled)
            XCTAssertNil(coordinator.presentationHolds[thread])
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, before)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testLosingCarrierDuringSuccessorHistoryRetainsRowsAndDeadline() async throws {
        let (coordinator, thread, binding, first) = try await makeBackgroundReplacementFixture()
        let registration = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID]?.source.registrationID)
        let rows = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        coordinator.setSurfaceDemand(false)
        let second = try AppleInitialPrefetchTestHandle(epoch: "second")
        await first.reconnect(to: second)
        coordinator.agentCarrierChanged(sessionID: binding.liveSessionID, registrationID: registration, connected: false)
        coordinator.agentCarrierChanged(sessionID: binding.liveSessionID, registrationID: registration, connected: true)
        coordinator.setSurfaceDemand(true, restoring: thread)
        coordinator.refreshVisibleTranscript(thread)
        let filling = await waitForInitialPrefetch { await second.heldHistoryCount == 1 }
        XCTAssertTrue(filling)
        let due = try XCTUnwrap(coordinator.presentationHoldDeadlineDueTimes[thread])
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, false)
        let staged = await coordinator.runtime.snapshot(for: thread)
        XCTAssertEqual(staged?.messages.map(\.recordID), ["message-10"])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, rows)
        coordinator.agentCarrierChanged(sessionID: binding.liveSessionID, registrationID: registration, connected: false)
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.protectingDiscardedProjection, true)
        XCTAssertEqual(coordinator.presentationHoldDeadlineDueTimes[thread], due)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, rows)
        let third = try AppleInitialPrefetchTestHandle(epoch: "third")
        await second.reconnect(to: third)
        coordinator.agentCarrierChanged(sessionID: binding.liveSessionID, registrationID: registration, connected: true)
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let filling = await waitForInitialPrefetch { await third.historyRequests == count }
            XCTAssertTrue(filling)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, rows)
            try await third.releaseHistory()
        }
        let settled = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(settled)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, rows)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRelocationJoinsEvictionBeforeWindowReleased() async throws {
        for overlaps in [false, true] {
            let (coordinator, thread, binding, relay) = try await makeLoadedReplacementFixture()
            let session = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID])
            let route = try XCTUnwrap(coordinator.projectionRoutes[thread])
            coordinator.threadRoutes.removeValue(forKey: thread)
            coordinator.historicalRoutes[thread] = route
            let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
            coordinator.ingestionOpenDetails.remove(thread)
            coordinator.presentation.selectedThreadID = nil
            let peer = try XCTUnwrap(host.connection)
            await relay.hold("window.release")
            let eviction = Task { try await coordinator.releaseNativeWindow(thread, host: host, connection: peer, evicted: false) }
            let onWire = await waitForInitialPrefetch { await relay.heldCount("window.release") == 1 }
            XCTAssertTrue(onWire)
            XCTAssertEqual(host.handleLocators[thread], route.transcriptRef)
            if !overlaps {
                try await relay.release("window.release")
                let released = try await eviction.value
                XCTAssertTrue(released)
            }
            await relay.resolveTo("relocated")
            let applied = try await coordinator.applyNativeInventoryPage([["provider": .string("claude"),
                "sessionID": .string(thread.providerSessionID), "thread": .string("relocated"),
                "transcriptRef": .string("/fixture/relocated")]], host: host, session: session, isCurrent: { true })
            XCTAssertTrue(applied)
            coordinator.presentation.selectedThreadID = thread
            coordinator.refreshVisibleTranscript(thread)
            if overlaps {
                let joined = await waitForInitialPrefetch { coordinator.projectionStages[thread] == "release" }
                XCTAssertTrue(joined)
                XCTAssertEqual(host.threads[thread], "thread")
                try await relay.release("window.release")
                let released = try await eviction.value
                XCTAssertTrue(released)
            }
            await coordinator.projectionTasks[thread]?.value
            let handles = await relay.bootstrapHandles
            XCTAssertEqual(handles, ["thread", "relocated"])
            XCTAssertEqual(coordinator.projectionRoutes[thread]?.transcriptRef, coordinator.historicalRoutes[thread]?.transcriptRef)
            XCTAssertEqual(host.threads[thread], "relocated")
            let releases = await relay.releasedHandles
            if overlaps { XCTAssertEqual(releases, ["thread"]) }
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testHistoricalReaderReturnsThroughReplacementRegistration() async throws {
        let (coordinator, thread, binding, _) = try await makeLoadedReplacementFixture()
        coordinator.threadRoutes.removeValue(forKey: thread)
        coordinator.historicalRoutes[thread] = coordinator.projectionRoutes[thread]
        coordinator.setSurfaceDemand(false)
        let relay = try AppleInitialPrefetchTestHandle()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await relay.open($0) }) }, readCarrier: { binding })
        coordinator.registerSessionSource(source, hostID: thread.hostID, profiles: { [] })
        XCTAssertNil(coordinator.projectionRoutes[thread])
        XCTAssertNil(coordinator.historicalRoutes[thread])
        coordinator.setSurfaceDemand(true)
        let (host, _) = try await coordinator.nativeHost(source: source, context: binding)
        let session = try XCTUnwrap(coordinator.sessionRoutes[source.sessionID])
        let applied = try await coordinator.applyNativeInventoryPage([["provider": .string("claude"),
            "sessionID": .string(thread.providerSessionID), "thread": .string("successor"),
            "transcriptRef": .string("/fixture/new")]], host: host, session: session, isCurrent: { true })
        XCTAssertTrue(applied)
        coordinator.refreshVisibleTranscript(thread)
        await coordinator.projectionTasks[thread]?.value
        let handles = await relay.bootstrapHandles
        XCTAssertEqual(handles, ["successor"])
        XCTAssertEqual(coordinator.projectionRoutes[thread]?.source.registrationID, source.registrationID)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testLivePaneInAnotherTabTakesOverHistoricalReadAndWatch() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("historical-resume-\(UUID()).json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "initial-prefetch"))
        let oldBinding = makeBinding(), oldRelay = try AppleInitialPrefetchTestHandle(holdHistory: false)
        let tab = AgentSessionSource(registrationID: UUID(), sessionID: oldBinding.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil }, automaticallyProbeLifecycleIntegration: false,
            send: { _, _ in false }, jump: { _ in }, projectorExecAvailability: { _, _ in .available(.init { _ in oldRelay }) },
            readCarrier: { oldBinding })
        let listing = AppleAgentSessionRoute(hostID: thread.hostID, hostDisplayLabel: "fixture", source: tab, profiles: { [] }, carrierGeneration: 4)
        coordinator.sessionRoutes[tab.sessionID] = listing
        let (oldHost, oldPeer) = try await coordinator.nativeHost(source: tab)
        let listed = try await coordinator.applyNativeInventoryPage([["provider": .string("claude"), "thread": .string("thread"),
            "sessionID": .string(thread.providerSessionID), "transcriptRef": .string("/fixture/old")]], host: oldHost,
            session: listing, isCurrent: { true })
        XCTAssertTrue(listed)
        coordinator.presentation.select(thread)
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: UUID()))
        let watched = await waitForInitialPrefetch {
            coordinator.isDisplayingThread(thread) && coordinator.projectionTasks[thread] == nil &&
                coordinator.initialPrefetchTasks[thread] == nil &&
                oldHost.interests[thread] == true && oldPeer.isSubscribed("thread")
        }
        XCTAssertTrue(watched, "Tab A must finish its initial reads and acknowledge the historical detail's fast watch")
        XCTAssertEqual(coordinator.projectionRoutes[thread]?.source.registrationID, tab.registrationID)
        let oldWindow = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow)
        let receiveOldPage = try XCTUnwrap(oldPeer.onWindowPage)
        await oldRelay.hold("unsubscribe", thread: "thread")

        let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
            incarnation: AgentIncarnationToken("second-tab")!, transport: .sshTmux, capabilities: [.observe])
        let location = AgentLocation(sessionID: carrier.liveSessionID, hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: "rig", windowID: 1, windowName: "rig", paneID: 2)
        let target = AgentProbeTarget(location: location, processNames: ["claude"], processIDs: [42],
            visibleText: "❯ ", bracketedPasteEnabled: false)
        let relay = try AppleInitialPrefetchTestHandle(scope: "0000000000000002", holdHistory: false)
        await relay.resolveTo("resumed")
        await relay.hold("resolve")
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([target]) }, observe: { _ in nil }, inspect: { _ in target },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await relay.open($0) }) }, readCarrier: { carrier })
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: thread.hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [.builtInClaudeCode] }, carrierGeneration: 4)
        let event = missingTranscriptLifecycleEvent("SessionStart", timestamp: 1_000_000_000)
        coordinator.scheduleSessionRefresh(sessionID: source.sessionID, paneID: 2, lifecycle: event)
        let resolving = await waitForInitialPrefetch { await relay.heldCount("resolve") == 1 }
        XCTAssertTrue(resolving, "Tab B must resolve the live pane's locator")
        let draining = await waitForInitialPrefetch { await oldRelay.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(draining, "Tab A must drain its watch while tab B's resolve is held")
        XCTAssertEqual(coordinator.threadRoutes[thread]?.registrationID, source.registrationID)
        XCTAssertNil(coordinator.projectionRoutes[thread])
        XCTAssertTrue(oldPeer.isSubscribed("thread"))
        let late = AgentProjectionPage(sourceIdentity: "initial-fixture", from: oldWindow.liveCursor, records: [], cursor: nil,
            hasMore: false, ingestion: .init(epoch: try XCTUnwrap(oldPeer.epoch), requestID: "watch_old", operation: .updates,
                liveCursor: "old-tab-cursor", window: try .init(lane: .revisions, version: oldWindow.version + 1))!)!
        let refused = await receiveOldPage("thread", late)
        XCTAssertNil(refused)
        let afterLatePage = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
        XCTAssertEqual(afterLatePage?.version, oldWindow.version)
        XCTAssertEqual(afterLatePage?.liveCursor, oldWindow.liveCursor)
        try await oldRelay.release("unsubscribe")
        try await relay.release("resolve")
        await coordinator.projectionTasks[thread]?.value
        let bootstraps = await relay.bootstrapHandles, locators = await relay.resolvedLocators
        XCTAssertEqual(bootstraps, ["resumed"])
        XCTAssertEqual(locators, [try XCTUnwrap(event.transcriptRef)])
        let liveRoute = try XCTUnwrap(coordinator.projectionRoutes[thread])
        XCTAssertEqual(liveRoute.source.registrationID, source.registrationID)
        let liveHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: source.sessionID, binding: liveRoute.binding)])
        let watchingLive = await waitForInitialPrefetch {
            coordinator.initialPrefetchTasks[thread] == nil && liveHost.interests[thread] == true &&
                liveHost.connection?.isSubscribed("resumed") == true
        }
        XCTAssertTrue(watchingLive, "Tab B must acknowledge the fast watch on the resumed handle")
        let drained = await waitForInitialPrefetch { oldHost.interests[thread] == nil && !oldPeer.isSubscribed("thread") }
        XCTAssertTrue(drained, "Tab A must acknowledge the unsubscribe")
        XCTAssertFalse(oldPeer.isClosed)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    private func registerResumeTab(_ coordinator: AgentCenterV2Coordinator, hostID: UUID,
                                   claudeIsRunning: @escaping @MainActor () -> Bool = { true },
                                   factory: AppleAgentStreamingExecFactory) -> AgentSessionSource {
        let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4, incarnation: makeBinding().incarnation,
            transport: .sshTmux, capabilities: [.observe])
        let location = AgentLocation(sessionID: carrier.liveSessionID, hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: "rig", windowID: 1, windowName: "rig", paneID: 2)
        let target = AgentProbeTarget(location: location, processNames: ["claude"], processIDs: [42],
            visibleText: "❯ ", bracketedPasteEnabled: false)
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success(claudeIsRunning() ? [target] : []) },
            observeOccupancy: { _ in
                .init(panes: [.init(paneID: "2", exists: true, complete: true,
                    processes: claudeIsRunning() ? [.init(pid: 42, providerID: .claude)] : [])])
            }, observe: { _ in nil }, inspect: { _ in claudeIsRunning() ? target : nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(factory) }, readCarrier: { carrier })
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [.builtInClaudeCode] }, carrierGeneration: carrier.carrierGeneration)
        return source
    }

    @MainActor
    func testLiveTabTakesOverAnInventoryOnlyClaim() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("inventory-only-resume-\(UUID()).json")))
        addTeardownBlock { await coordinator.setExperimentEnabled(false) }
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "initial-prefetch"))
        let catalogue = try AppleInitialPrefetchTestHandle(sessions: [thread.providerSessionID])
        let first = registerResumeTab(coordinator, hostID: thread.hostID, factory: .init { _ in catalogue })
        let inventoryKey = "\(first.sessionID.uuidString):native"
        coordinator.startInventory(sessionID: first.sessionID)
        await coordinator.inventoryTasks[inventoryKey]?.value
        let oldHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: first.sessionID)])
        let oldPeer = try XCTUnwrap(oldHost.connection)
        XCTAssertTrue(oldHost.claimedThreads.contains(thread))
        XCTAssertEqual(coordinator.historicalRoutes[thread]?.source.registrationID, first.registrationID)
        XCTAssertNil(coordinator.initialProjectionRoutes[thread])
        XCTAssertNil(coordinator.projectionRoutes[thread])
        let historicalReads = await catalogue.operations
        XCTAssertTrue(historicalReads.isEmpty)

        let relay = try AppleInitialPrefetchTestHandle(scope: "0000000000000002", holdHistory: false)
        await relay.resolveTo("resumed")
        await relay.hold("resolve")
        let second = registerResumeTab(coordinator, hostID: thread.hostID, factory: .init { try await relay.open($0) })
        let event = missingTranscriptLifecycleEvent("SessionStart", timestamp: 1_000_000_000)
        coordinator.scheduleSessionRefresh(sessionID: second.sessionID, paneID: 2, lifecycle: event)
        let resolving = await waitForInitialPrefetch { await relay.heldCount("resolve") == 1 }
        XCTAssertTrue(resolving)
        let live = try XCTUnwrap(coordinator.threadRoutes[thread])
        XCTAssertEqual(live.registrationID, second.registrationID)
        let newHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: second.sessionID, binding: live.binding)])
        XCTAssertNotEqual(oldPeer.contextScope, newHost.connection?.contextScope)
        XCTAssertFalse(oldHost.claimedThreads.contains(thread), "accepting the live binding transfers the inventory claim")
        coordinator.inventoryRetryAfter[inventoryKey] = .distantPast
        coordinator.startInventory(sessionID: first.sessionID)
        await coordinator.inventoryTasks[inventoryKey]?.value
        XCTAssertFalse(oldHost.claimedThreads.contains(thread))
        coordinator.presentation.select(thread)
        coordinator.refreshVisibleTranscript(thread)
        try await relay.release("resolve")
        await coordinator.projectionTasks[thread]?.value
        let bootstraps = await relay.bootstrapHandles
        XCTAssertEqual(bootstraps, ["resumed"])
        XCTAssertTrue(newHost.claimedThreads.contains(thread))
        XCTAssertEqual(coordinator.projectionRoutes[thread]?.binding, live.binding)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.last?.recordID, "message-10")
        XCTAssertFalse(oldPeer.isClosed)
    }

    @MainActor
    func testInventoryListsNewThreadAfterResumedClaudeExitsInAnotherTab() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("inventory-after-claude-exit-\(UUID()).json")))
        addTeardownBlock { await coordinator.setExperimentEnabled(false) }
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)

        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "initial-prefetch"))
        let catalogue = try AppleInitialPrefetchTestHandle(sessions: [thread.providerSessionID])
        let first = registerResumeTab(coordinator, hostID: thread.hostID, claudeIsRunning: { false },
            factory: .init { _ in catalogue })
        let inventoryKey = "\(first.sessionID.uuidString):native"
        coordinator.startInventory(sessionID: first.sessionID)
        await coordinator.inventoryTasks[inventoryKey]?.value
        let listing = try XCTUnwrap(coordinator.historicalRoutes[thread])
        let firstHost = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: first.sessionID)])
        let firstPeer = try XCTUnwrap(firstHost.connection)
        XCTAssertTrue(firstHost.claimedThreads.contains(thread))
        let firstReads = await catalogue.operations
        XCTAssertTrue(firstReads.isEmpty, "A listed the thread without opening it")

        var claudeIsRunning = true
        let relay = try AppleInitialPrefetchTestHandle(scope: "0000000000000002", sessions: [thread.providerSessionID],
            holdHistory: false)
        let second = registerResumeTab(coordinator, hostID: thread.hostID, claudeIsRunning: { claudeIsRunning },
            factory: .init { try await relay.open($0) })
        let event = AgentLifecycleEvent(version: 9, provider: "claude", event: "SessionStart", state: .idle, reason: "",
            timestampNanoseconds: 1_000_000_000, providerSessionID: thread.providerSessionID, turnID: "turn",
            notificationType: "", permissionMode: "", agentPID: 42, transcriptRef: listing.transcriptRef)
        await relay.hold("resolve")
        coordinator.scheduleSessionRefresh(sessionID: second.sessionID, paneID: 2, lifecycle: event)
        let resolving = await waitForInitialPrefetch { await relay.heldCount("resolve") == 1 }
        XCTAssertTrue(resolving)
        coordinator.presentation.select(thread)
        coordinator.refreshVisibleTranscript(thread)
        try await relay.release("resolve")
        await coordinator.projectionTasks[thread]?.value
        let live = try XCTUnwrap(coordinator.threadRoutes[thread])
        let secondKey = AppleAgentIngestionHostKey(sessionID: second.sessionID, binding: live.binding)
        let secondHost = try XCTUnwrap(coordinator.ingestionHosts[secondKey])
        let secondPeer = try XCTUnwrap(secondHost.connection)
        XCTAssertEqual(live.registrationID, second.registrationID)
        XCTAssertNotEqual(firstPeer.contextScope, secondPeer.contextScope)
        XCTAssertTrue(secondHost.bootstrapped.contains(thread))
        XCTAssertFalse(firstHost.claimedThreads.contains(thread))

        claudeIsRunning = false
        coordinator.scheduleLivenessSweep(sessionID: second.sessionID)
        let retired = await waitForInitialPrefetch {
            coordinator.threadRoutes[thread] == nil && coordinator.sessionRefreshIsIdle(second.sessionID)
        }
        XCTAssertTrue(retired, "Claude exited while its SSH tab stayed connected")
        XCTAssertTrue(coordinator.ingestionHosts[secondKey] === secondHost)
        XCTAssertTrue(secondHost.claimedThreads.contains(thread))

        let newThread = try XCTUnwrap(AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "new-after-exit"))
        XCTAssertNil(coordinator.historicalRoutes[newThread])
        await catalogue.addInventorySession(newThread.providerSessionID)
        coordinator.inventoryRetryAfter[inventoryKey] = .distantPast
        coordinator.startInventory(sessionID: first.sessionID)
        let refresh = try XCTUnwrap(coordinator.inventoryTasks[inventoryKey])
        await refresh.value
        XCTAssertEqual(coordinator.nativeInventoryWorked[first.sessionID], true)
        XCTAssertEqual(coordinator.historicalRoutes[newThread]?.source.registrationID, first.registrationID)
        let registered = await coordinator.runtime.snapshot(for: newThread)
        XCTAssertEqual(registered?.summary.id, newThread)
        XCTAssertFalse(firstHost.claimedThreads.contains(thread))
        XCTAssertTrue(secondHost.claimedThreads.contains(thread))
        XCTAssertFalse(firstPeer.isClosed)
        XCTAssertFalse(secondPeer.isClosed)
    }

    @MainActor
    func testHistoricalWindowReusedByLivePanePublishesSearchAndPromptRoute() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("same-peer-resume-\(UUID()).json")))
        addTeardownBlock { await coordinator.setExperimentEnabled(false) }
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "initial-prefetch"))
        let relay = try AppleInitialPrefetchTestHandle(prompts: true, search: true, sessions: [thread.providerSessionID], holdHistory: false)
        let tab = registerResumeTab(coordinator, hostID: thread.hostID, factory: .init { request in
            let hello = try XCTUnwrap(JSONDecoder().decode(AgentJSONValue.self, from: request.stdin.dropFirst(4)).objectValue)
            // The PID-specific hello authenticates the same scope as the catalogue on a separate exec.
            if hello["contextPID"] != nil { return try AppleInitialPrefetchTestHandle() }
            return relay
        })
        coordinator.startInventory(sessionID: tab.sessionID)
        await coordinator.inventoryTasks["\(tab.sessionID.uuidString):native"]?.value
        let catalogue = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: tab.sessionID)])
        let peer = try XCTUnwrap(catalogue.connection)
        let listing = try XCTUnwrap(coordinator.historicalRoutes[thread])
        coordinator.presentation.select(thread)
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: UUID()))
        let opened = await waitForInitialPrefetch {
            coordinator.projectionRoutes[thread]?.binding == listing.binding && peer.isSubscribed(thread.providerSessionID) &&
                coordinator.projectionTasks[thread] == nil && coordinator.initialPrefetchTasks[thread] == nil &&
                coordinator.promptScanTasks[thread] == nil
        }
        XCTAssertTrue(opened)
        let window = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow)
        XCTAssertTrue(peer.ownsWindow(thread.providerSessionID, snapshot: window))
        let reads = await relay.operations
        XCTAssertEqual(reads.filter { $0 == "bootstrap" }.count, 1)

        let event = AgentLifecycleEvent(version: 9, provider: "claude", event: "SessionStart", state: .idle, reason: "",
            timestampNanoseconds: 1_000_000_000, providerSessionID: thread.providerSessionID, turnID: "turn",
            notificationType: "", permissionMode: "", agentPID: 42, transcriptRef: listing.transcriptRef)
        coordinator.scheduleSessionRefresh(sessionID: tab.sessionID, paneID: 2, lifecycle: event)
        let resumed = await waitForInitialPrefetch {
            coordinator.threadRoutes[thread]?.binding.agentPID == 42 && coordinator.sessionRefreshIsIdle(tab.sessionID) &&
                coordinator.projectionTasks[thread] == nil
        }
        XCTAssertTrue(resumed)
        let live = try XCTUnwrap(coordinator.threadRoutes[thread])
        XCTAssertEqual(live.binding.agentPID, 42)
        XCTAssertTrue(coordinator.ingestionHosts[.init(sessionID: tab.sessionID, binding: live.binding)] === catalogue)
        XCTAssertNil(coordinator.historicalRoutes[thread])
        XCTAssertEqual(coordinator.projectionRoutes[thread]?.binding, live.binding)
        XCTAssertNil(coordinator.initialProjectionRoutes[thread])
        let reused = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
        XCTAssertEqual(reused?.version, window.version)
        XCTAssertTrue(peer.ownsWindow(thread.providerSessionID, snapshot: reused))

        await coordinator.searchConnectedSources(query: "Prompt 1", generation: coordinator.searchGeneration)
        XCTAssertEqual(coordinator.presentation.searchSnapshot.results.filter { $0.threadID == thread }.map(\.recordID), ["prompt-1"])
        coordinator.scanUserPrompts(thread)
        await coordinator.promptScanTasks[thread]?.task.value
        XCTAssertEqual(coordinator.presentation.promptScanMarks[thread]?.binding, live.binding)
        XCTAssertEqual(Set(coordinator.presentation.promptIndexes[thread]?.scanned.map(\.recordID) ?? []), ["prompt-1", "prompt-2"])
        let finalReads = await relay.operations
        XCTAssertEqual(finalReads, reads, "the retained window must serve both routes without another page commit")
    }

    @MainActor
    func testLateClosedHostPageCannotAdvanceOrReleaseSuspendedHold() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let pages = coordinator.presentationHolds[thread]?.replacement?.pages
        let gate = AppleSearchTestGate()
        let page = AgentProjectionPage(sourceIdentity: "initial-fixture", records: [
            AgentProjectionRecord(sequence: 1, recordID: "late-closed-row", record: .object([
                "type": .string("assistant"), "text": .string("late closed host")]))!
        ], cursor: nil, hasMore: false, ingestion: .init(epoch: "initial-epoch", requestID: "late-closed",
            operation: .bootstrap, liveCursor: "late-live", window: try .init(lane: .bootstrap, version: 1,
                segmentID: "late-closed", before: "late-before", after: "late-after"))!)!
        let late = Task { @MainActor in
            await gate.wait()
            return await coordinator.apply(page: page, to: thread, owningHold: token)
        }
        let gated = await waitForInitialPrefetch { await gate.isWaiting }
        XCTAssertTrue(gated)
        coordinator.setSurfaceDemand(false)
        await gate.release()
        let result = await late.value
        XCTAssertTrue(result.accepted, "even a page Core accepts cannot drive suspended presentation")
        coordinator.endReplacementHold(thread, token: token, shows: false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.replacement?.pages, pages)
        XCTAssertNil(coordinator.presentationHolds[thread]?.positions.position(of: "late-closed-row"))
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSelectingAnotherThreadAfterReturnEndsSuspendedHold() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        coordinator.setSurfaceDemand(false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        coordinator.setSurfaceDemand(true)
        let other = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other")!
        await coordinator.runtime.register(.init(id: other, providerName: "Claude",
            availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: false)))
        coordinator.presentation.onAction?(.select(other))
        let ended = await waitForInitialPrefetch { coordinator.presentationHolds[thread] == nil }
        XCTAssertTrue(ended)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await coordinator.bridge.refresh(thread)
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        XCTAssertNil(coordinator.presentationHolds[thread])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testManualResolveFailureAfterReturnEndsSuspendedHoldWithoutBootstrap() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        let next = try AppleInitialPrefetchTestHandle(resolveFailures: 1,
            resolveFailure: ("fixtureManual", "failed", "manual"), epoch: "manual-return")
        await handle.reconnect(to: next)
        coordinator.setSurfaceDemand(false)
        await host.connection?.close()
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        coordinator.setSurfaceDemand(true)
        coordinator.refreshVisibleTranscript(thread)
        let ended = await waitForInitialPrefetch {
            coordinator.presentationHolds[thread] == nil && coordinator.projectionTasks[thread] == nil
                && coordinator.presentation.ingestionReadStatuses[thread]?.recovery == .manual
        }
        let oldOperations = await handle.operations
        let nextOperations = await next.operations
        let nextResolves = await next.resolveRequests
        XCTAssertTrue(ended, "return stalled: selected=\(coordinator.presentation.selectedThreadID == thread) "
            + "projection=\(coordinator.projectionTasks[thread] != nil) stage=\(coordinator.projectionStages[thread] ?? "nil") "
            + "prefetch=\(coordinator.initialPrefetchTasks[thread] != nil) retry=\(coordinator.ingestionReadRetryTasks[thread] != nil) "
            + "manual=\(coordinator.ingestionManualReadThreads.contains(thread)) openDetail=\(coordinator.ingestionOpenDetails.contains(thread)) "
            + "hold=\(coordinator.presentationHolds[thread].map { "suspended=\($0.suspended) replacement=\($0.replacement != nil)" } ?? "nil") "
            + "deadline=\(coordinator.presentationHoldDeadlines[thread] != nil) hosts=\(coordinator.ingestionHosts.count) "
            + "openConnections=\(coordinator.ingestionHosts.values.map { $0.connection.map { !$0.isClosed } ?? false }) "
            + "status=\(String(describing: coordinator.presentation.ingestionReadStatuses[thread])) "
            + "surface=\(coordinator.hasSurfaceDemand) active=\(coordinator.applicationActive) old=\(oldOperations) next=\(nextOperations) resolves=\(nextResolves)")
        XCTAssertEqual(nextResolves, 1, "the successor must actually refuse the return resolve")
        let operations = await next.operations
        XCTAssertTrue(operations.isEmpty, "manual resolve failure precedes bootstrap")
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReturnWithoutBootstrapHasAFreshSuspendedHoldDeadline() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        coordinator.setSurfaceDemand(false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        coordinator.presentation.onAction?(.detailVisibility(thread, false))
        coordinator.setSurfaceDemand(true)
        coordinator.presentation.onAction?(.detailVisibility(thread, true))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(coordinator.ingestionOpenDetails.contains(thread), "a queued hide belongs to the old surface")
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNotNil(coordinator.presentationHoldDeadlines[thread])
        let ended = await waitForInitialPrefetch(attempts: 2_000) { coordinator.presentationHolds[thread] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRepeatedSurfaceHideRetiresReturnBootstrapAndKeepsOneHold() async throws {
        let (coordinator, thread, binding, handle) = try await makeLoadedReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        let middle = try AppleInitialPrefetchTestHandle(epoch: "peek-middle")
        await handle.reconnect(to: middle)
        coordinator.setSurfaceDemand(false)
        await host.connection?.close()
        await middle.hold("bootstrap")
        coordinator.setSurfaceDemand(true)
        coordinator.refreshVisibleTranscript(thread)
        let gated = await waitForInitialPrefetch { await middle.heldCount("bootstrap") == 1 }
        XCTAssertTrue(gated)
        let middleToken = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let last = try AppleInitialPrefetchTestHandle(epoch: "peek-last")
        await middle.reconnect(to: last)
        coordinator.setSurfaceDemand(false)
        for peer in coordinator.ingestionHosts.values where peer.connection?.epoch == "peek-middle" { await peer.connection?.close() }
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, middleToken)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        try await middle.release("bootstrap")
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        coordinator.setSurfaceDemand(true)
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
                return await last.historyRequests == count
            }
            XCTAssertTrue(waiting)
            XCTAssertEqual(coordinator.presentationHolds.count, 1)
            try await last.releaseHistory()
        }
        let ended = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        XCTAssertTrue(coordinator.presentationHolds.isEmpty)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    private func makeBackgroundReplacementFixture() async throws
        -> (AgentCenterV2Coordinator, AgentThreadID, AgentTerminalBinding, AppleInitialPrefetchTestHandle) {
        let fixture = try await makeLoadedReplacementFixture()
        let (coordinator, thread, _, handle) = fixture
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let staged = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(staged)
        return fixture
    }

    @MainActor
    func testBackgroundMidHoldFiltersLifecycleUntilActivationRefills() async throws {
        let (coordinator, thread, binding, handle) = try await makeBackgroundReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let next = try AppleInitialPrefetchTestHandle(epoch: "active-return")
        await handle.reconnect(to: next)
        await coordinator.setApplicationActive(false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await next.hold("bootstrap")
        await coordinator.setApplicationActive(true)
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding, sequence: 2)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        // Activation's lifecycle work may precede the root's periodic refresh.
        coordinator.presentation.onAction?(.refreshTranscript(thread))
        let bootstrap = await waitForInitialPrefetch { await next.heldCount("bootstrap") == 1 }
        XCTAssertTrue(bootstrap)
        XCTAssertNotEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentationHolds.count, 1)
        try await next.release("bootstrap")
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
                return await next.historyRequests == count
            }
            XCTAssertTrue(waiting)
            XCTAssertEqual(coordinator.presentationHolds.count, 1)
            try await next.releaseHistory()
        }
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testLateBackgroundHostPageCannotAdvanceOrEndSuspendedHold() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let pages = coordinator.presentationHolds[thread]?.replacement?.pages
        let gate = AppleSearchTestGate()
        let page = AgentProjectionPage(sourceIdentity: "initial-fixture", records: [
            AgentProjectionRecord(sequence: 1, recordID: "late-background", record: .object([
                "type": .string("assistant"), "text": .string("late background host")]))!
        ], cursor: nil, hasMore: false, ingestion: .init(epoch: "initial-epoch", requestID: "late-background",
            operation: .bootstrap, liveCursor: "late-live", window: try .init(lane: .bootstrap, version: 1,
                segmentID: "late-background", before: "late-before", after: "late-after"))!)!
        let late = Task { @MainActor in
            await gate.wait()
            return await coordinator.apply(page: page, to: thread, owningHold: token)
        }
        let gated = await waitForInitialPrefetch { await gate.isWaiting }
        XCTAssertTrue(gated)
        await coordinator.setApplicationActive(false)
        await gate.release()
        let result = await late.value
        XCTAssertTrue(result.accepted)
        coordinator.endReplacementHold(thread, token: token, shows: false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.replacement?.pages, pages)
        XCTAssertNil(coordinator.presentationHolds[thread]?.positions.position(of: "late-background"))
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 8)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testActivationWithoutBootstrapArmsFreshDeadline() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        let oldDue = try XCTUnwrap(coordinator.presentationHoldDeadlineDueTimes[thread])
        try await Task.sleep(for: .seconds(1))
        await coordinator.setApplicationActive(false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        XCTAssertNil(coordinator.presentationHoldDeadlineDueTimes[thread])
        let activated = ContinuousClock.now
        await coordinator.setApplicationActive(true)
        let freshDue = try XCTUnwrap(coordinator.presentationHoldDeadlineDueTimes[thread])
        XCTAssertGreaterThan(freshDue, oldDue)
        XCTAssertGreaterThanOrEqual(freshDue, activated.advanced(by: .milliseconds(AgentTranscriptReplacement.deadlineMilliseconds)))
        XCTAssertNotNil(coordinator.presentationHoldDeadlines[thread])
        let ended = await waitForInitialPrefetch(attempts: 2_000) { coordinator.presentationHolds[thread] == nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        XCTAssertNil(coordinator.presentationHoldDeadlineDueTimes[thread])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSuspendedDeadlineRequiresBothActiveAppAndDemandedSurface() async throws {
        let (coordinator, thread, binding, _) = try await makeBackgroundReplacementFixture()
        let old = coordinator.presentation.threadSnapshots[thread]?.messages
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        coordinator.setSurfaceDemand(false)
        await coordinator.setApplicationActive(false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        coordinator.setSurfaceDemand(true)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread], "returning a surface while inactive cannot arm a timer")
        coordinator.finishReplacementHold(thread, shows: true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        coordinator.setSurfaceDemand(false)
        await coordinator.setApplicationActive(true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread], "activation while hidden cannot arm a timer")
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        coordinator.setSurfaceDemand(true)
        XCTAssertEqual(coordinator.presentationHoldDeadlines.count, 1)
        await coordinator.setApplicationActive(true)
        XCTAssertEqual(coordinator.presentationHoldDeadlines.count, 1)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testBackgroundWithoutInFlightHoldProtectsActivationOrdering() async throws {
        let (coordinator, thread, binding, handle) = try await makeBackgroundReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let retired = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        // Model an interrupted no-publish read: Core and presentation can
        // already differ even though no replacement is currently in flight.
        coordinator.endReplacementHold(thread, token: retired, shows: false)
        XCTAssertNil(coordinator.presentationHolds[thread])
        let next = try AppleInitialPrefetchTestHandle(epoch: "ordering-return")
        await handle.reconnect(to: next)
        await coordinator.setApplicationActive(false)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertNotEqual(coordinator.presentationHolds[thread]?.token, retired)
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        await coordinator.setApplicationActive(true)
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding, sequence: 2)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
                return await next.historyRequests == count
            }
            XCTAssertTrue(waiting)
            try await next.releaseHistory()
        }
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSurfaceReplacementRetiresDisplayDemandAndOwnsEachMountHide() async throws {
        let (coordinator, thread, binding, handle) = try await makeBackgroundReplacementFixture()
        let other = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other-mounted-thread")!
        await coordinator.runtime.register(.init(id: other, providerName: "Claude",
            availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: true)))
        await coordinator.bridge.refresh(other, refreshList: false)
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        let oldMount = UUID(), nextMount = UUID(), returnedMount = UUID()
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: oldMount))
        let mounted = await waitForInitialPrefetch { coordinator.detailMounts[thread]?.contains(oldMount) == true }
        XCTAssertTrue(mounted)
        // A display-only watcher has no lifecycle reason to survive its mount.
        let watch = Task<Void, Never> { @MainActor in try? await Task.sleep(for: .seconds(30)) }
        coordinator.livePromptWatchTasks[thread] = (UUID(), watch)
        coordinator.setSurfaceDemand(false)
        XCTAssertTrue(watch.isCancelled)
        XCTAssertFalse(coordinator.ingestionOpenDetails.contains(thread))
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true, "rows survive independently of display membership")
        coordinator.presentation.selectedThreadID = other // notification navigation
        coordinator.setSurfaceDemand(true)
        coordinator.presentation.onAction?(.detailVisibility(other, true, mount: nextMount))
        coordinator.presentation.onAction?(.detailVisibility(thread, false, mount: oldMount))
        coordinator.presentation.onAction?(.refreshTranscript(thread)) // a retired poll
        let replaced = await waitForInitialPrefetch { coordinator.ingestionOpenDetails.contains(other) && coordinator.presentationHolds[thread] == nil }
        XCTAssertTrue(replaced)
        XCTAssertEqual(coordinator.presentation.selectedThreadID, other)
        XCTAssertFalse(coordinator.ingestionOpenDetails.contains(thread))
        XCTAssertFalse(coordinator.isDisplayingThread(thread))
        XCTAssertNil(coordinator.livePromptWatchTasks[thread])
        XCTAssertNil(coordinator.detailMounts[thread])
        XCTAssertNil(coordinator.projectionTasks[thread])
        let reads = await handle.operations
        XCTAssertEqual(reads, ["bootstrap", "before", "before", "bootstrap", "before"])
        coordinator.setSurfaceDemand(false)
        XCTAssertNil(coordinator.presentationHolds[thread], "discarded A cannot acquire a protective hold while B leaves")
        coordinator.presentation.selectedThreadID = thread
        coordinator.setSurfaceDemand(true)
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: returnedMount))
        let returned = await waitForInitialPrefetch { coordinator.detailMounts[thread]?.contains(returnedMount) == true }
        XCTAssertTrue(returned)
        coordinator.presentation.onAction?(.detailVisibility(thread, false, mount: oldMount))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(coordinator.isDisplayingThread(thread), "an old task cannot remove a fresh mount of A")
        XCTAssertEqual(coordinator.detailMounts[thread], Set([returnedMount]))
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertTrue(coordinator.ingestionOpenDetails.contains(thread))
        let overlappingMount = UUID()
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: overlappingMount))
        let overlapping = await waitForInitialPrefetch { coordinator.detailMounts[thread]?.count == 2 }
        XCTAssertTrue(overlapping)
        coordinator.presentation.onAction?(.detailVisibility(thread, false, mount: returnedMount))
        let relinquished = await waitForInitialPrefetch { coordinator.detailMounts[thread] == Set([overlappingMount]) }
        XCTAssertTrue(relinquished)
        XCTAssertTrue(coordinator.isDisplayingThread(thread), "one mounted copy cannot hide another")
        coordinator.presentation.onAction?(.detailVisibility(thread, false, mount: overlappingMount))
        let hidden = await waitForInitialPrefetch { !coordinator.ingestionOpenDetails.contains(thread) }
        XCTAssertTrue(hidden)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testMountedDetailCanReallyHideAfterBackgroundAndActivation() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        // RootView's task captures this stamp for its deferred visibility end.
        let surface = coordinator.presentation.surfaceGeneration
        await coordinator.setApplicationActive(false)
        coordinator.ingestionOpenDetails.remove(thread)
        coordinator.presentation.onAction?(.detailVisibility(thread, true))
        coordinator.presentation.onAction?(.detailVisibility(thread, false))
        await coordinator.setApplicationActive(true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(coordinator.presentation.surfaceGeneration, surface, "activity does not replace a mounted surface")
        XCTAssertTrue(coordinator.ingestionOpenDetails.contains(thread), "a mount survives activation but its queued pre-activation hide is stale")
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        // A still-mounted task's later real hide must remain effective.
        coordinator.presentation.onAction?(.detailVisibility(thread, false))
        let hidden = await waitForInitialPrefetch { !coordinator.ingestionOpenDetails.contains(thread) }
        XCTAssertTrue(hidden)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    private func transitionAsContentView(_ coordinator: AgentCenterV2Coordinator, active: Bool) async {
        await coordinator.configureNotificationDelivery(enabled: true, applicationActive: active)
        await coordinator.setApplicationActive(active)
    }

    @MainActor
    func testProductionNotificationOrderCannotPublishQueuedHideOnActivation() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        let old = coordinator.presentation.threadSnapshots[thread]?.messages
        await transitionAsContentView(coordinator, active: false)
        let token = coordinator.presentationHolds[thread]?.token
        coordinator.presentation.onAction?(.detailVisibility(thread, false))
        await transitionAsContentView(coordinator, active: true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(coordinator.applicationActive)
        XCTAssertTrue(coordinator.ingestionOpenDetails.contains(thread))
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testNotificationOnlyConfigurationCannotActivateOrResumeHiddenHold() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        coordinator.setSurfaceDemand(false)
        await transitionAsContentView(coordinator, active: false)
        let token = coordinator.presentationHolds[thread]?.token
        // Preference refreshes can observe the new phase before its lifecycle callback.
        await coordinator.configureNotificationDelivery(enabled: true, applicationActive: true)
        XCTAssertFalse(coordinator.applicationActive)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        await transitionAsContentView(coordinator, active: true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread], "activation while hidden cannot arm a timer")
        await coordinator.configureNotificationDelivery(enabled: false, applicationActive: true)
        XCTAssertTrue(coordinator.applicationActive)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testClosedOrCancelledResyncHandoverKeepsRowsPastItsDeadline() async throws {
        for cancelled in [false, true] {
            let (coordinator, thread, binding, handle) = try await makeBackgroundReplacementFixture()
            let host = try XCTUnwrap(coordinator.ingestionHosts.values.first { $0.threads[thread] != nil })
            let connection = try XCTUnwrap(host.connection)
            let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
            let due = try XCTUnwrap(coordinator.presentationHoldDeadlineDueTimes[thread])
            let retiredDeadline = try XCTUnwrap(coordinator.presentationHoldDeadlines[thread])
            let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
            await handle.hold("unsubscribe")
            await connection.onResync?("thread")
            let gated = await waitForInitialPrefetch { await handle.heldCount("unsubscribe") == 1 }
            XCTAssertTrue(gated)
            XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
            let read = try XCTUnwrap(coordinator.projectionTasks[thread])
            if cancelled {
                read.cancel()
                try await handle.release("unsubscribe")
            } else {
                await handle.cancel() // relay EOF, not a typed source refusal
            }
            await read.value
            let protection = try XCTUnwrap(coordinator.presentationHolds[thread])
            XCTAssertNotEqual(protection.token, token, "the interrupted read owns no remaining gate")
            XCTAssertNil(protection.ownerTaskID)
            XCTAssertTrue(protection.suspended && protection.protectingDiscardedProjection)
            XCTAssertTrue(retiredDeadline.isCancelled)
            XCTAssertNotNil(coordinator.presentationHoldDeadlines[thread])
            XCTAssertEqual(coordinator.presentationHoldDeadlineDueTimes[thread], due, "protection cannot extend the wait")
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
            try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old, "lifecycle cannot publish discarded staging")
            let next = try AppleInitialPrefetchTestHandle(epoch: "after-interruption-\(cancelled)")
            await handle.reconnect(to: next)
            coordinator.closeIngestionHosts()
            coordinator.refreshVisibleTranscript(thread)
            for count in 1...2 {
                let filling = await waitForInitialPrefetch {
                    XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
                    return await next.historyRequests == count
                }
                XCTAssertTrue(filling)
                try await next.releaseHistory()
            }
            let healed = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil && coordinator.presentationHolds[thread] == nil }
            XCTAssertTrue(healed)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
            try await ContinuousClock().sleep(until: due.advanced(by: .seconds(1)))
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old, "no retired timer may publish later")
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testInterruptedProjectionProtectionPublishesByInheritedDeadline() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let due = try XCTUnwrap(coordinator.presentationHoldDeadlineDueTimes[thread])
        coordinator.protectInterruptedReplacement(thread, token: token)
        coordinator.cancelInitialPrefetch(thread)
        XCTAssertFalse(coordinator.ingestionHosts.values.contains { $0.bootstrapped.contains(thread) })
        XCTAssertEqual(coordinator.presentationHoldDeadlineDueTimes[thread], due)
        try await ContinuousClock().sleep(until: due.advanced(by: .seconds(1)))
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.presentationHoldDeadlineDueTimes[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRetainedResyncPublishesByItsOriginalDeadline() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first { $0.threads[thread] != nil })
        await host.connection?.onResync?("thread")
        let staged = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(staged)
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let due = try XCTUnwrap(coordinator.presentationHoldDeadlineDueTimes[thread])
        let clock = ContinuousClock()
        try await clock.sleep(until: due.advanced(by: .seconds(-1)))
        await handle.hold("unsubscribe")
        await host.connection?.onResync?("thread")
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        let gated = await waitForInitialPrefetch { await handle.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(gated)
        await handle.hold("bootstrap")
        try await handle.release("unsubscribe")
        let successor = await waitForInitialPrefetch {
            guard let next = coordinator.presentationHolds[thread]?.token, next != token else { return false }
            return await handle.heldCount("bootstrap") == 1
        }
        XCTAssertTrue(successor, "the successor must replace the suspended token before the deadline")
        XCTAssertEqual(coordinator.presentationHoldDeadlineDueTimes[thread], due, "a new token inherits the running deadline")
        try await clock.sleep(until: due.advanced(by: .seconds(1)))
        XCTAssertNil(coordinator.presentationHolds[thread], "resync at seven seconds cannot postpone the original eight-second deadline")
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        XCTAssertNil(coordinator.presentationHoldDeadlineDueTimes[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        try await handle.release("bootstrap")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSecondResyncProtectsStagedCoreUntilSuccessorUnsubscribeReplies() async throws {
        let (coordinator, thread, binding, handle) = try await makeBackgroundReplacementFixture()
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await handle.hold("unsubscribe")
        await host.connection?.onResync?("thread")
        let gated = await waitForInitialPrefetch { await handle.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(gated)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.bridge.threadSnapshots[thread]?.messages.count, 1)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        try await handle.releaseHistory() // the retired, unanswered before
        try await handle.release("unsubscribe")
        for count in 4...5 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertGreaterThanOrEqual(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? 0, old.count)
                return await handle.historyRequests == count
            }
            XCTAssertTrue(waiting)
            XCTAssertNotEqual(coordinator.presentationHolds[thread]?.token, token)
            try await handle.releaseHistory()
        }
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testResyncSuccessorRefusalEndsItsCapturedHandoverProtection() async throws {
        let (coordinator, thread, _, handle) = try await makeBackgroundReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await handle.hold("unsubscribe")
        await host.connection?.onResync?("thread")
        let gated = await waitForInitialPrefetch { await handle.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(gated)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        coordinator.presentationHoldDeadlines.removeValue(forKey: thread)?.cancel()
        coordinator.presentationHoldDeadlineDueTimes.removeValue(forKey: thread)
        try await handle.failHeld("unsubscribe", code: "fixtureRefused")
        let done = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(done)
        XCTAssertNil(coordinator.presentationHolds[thread], "failure cleanup, not the cancelled deadline, releases the captured token")
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    private func replacementEvictionPage(_ number: Int, version: UInt64, bootstrap: Bool, order: UInt64? = nil) throws -> AgentProjectionPage {
        let transaction = try AgentIngestionWindowTransaction(lane: bootstrap ? .bootstrap : .before, version: version,
            segmentID: "eviction-\(number)", before: "before-\(number)", after: "after-\(number)", hasOlder: true, hasNewer: !bootstrap)
        return AgentProjectionPage(sourceIdentity: "initial-fixture", from: bootstrap ? nil : "before-\(number + 1)",
            records: [AgentProjectionRecord(sequence: order ?? UInt64(number), recordID: "message-\(number)",
                record: .object(["type": .string("assistant"), "text": .string("Page \(number)")]))!],
            cursor: "before-\(number)", hasMore: true,
            ingestion: .init(epoch: "eviction-return", requestID: UUID().uuidString, operation: bootstrap ? .bootstrap : .history,
                liveCursor: bootstrap ? "live-1" : nil, window: transaction)!)!
    }

    @MainActor
    func testRebasedBootstrapTranslatesHeldCoverageBeforePositionsAreReplaced() async throws {
        let (coordinator, thread, _, _) = try await makeLoadedReplacementFixture()
        let old = coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID)
        let token = try XCTUnwrap(coordinator.beginReplacementHold(thread))
        for (number, order) in [(10, 3), (9, 2), (8, 1)] {
            let page = try replacementEvictionPage(number, version: UInt64(11 - number), bootstrap: number == 10, order: UInt64(order))
            let result = await coordinator.apply(page: page, to: thread, owningHold: token)
            XCTAssertTrue(result.accepted)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), old)
            if number > 8 {
                XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token, "a smaller rebased page cannot satisfy old numeric bounds")
                XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 8)
            }
        }
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 1)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testQueuedEvictionCannotRetireFreshReturnWindowOrItsHold() async throws {
        let (coordinator, thread, _, _) = try await makeBackgroundReplacementFixture()
        let old = coordinator.presentation.threadSnapshots[thread]?.messages
        await transitionAsContentView(coordinator, active: false)
        // Force Core's same eviction queue without invoking platform OS teardown.
        await coordinator.runtime.memoryWarning()
        await transitionAsContentView(coordinator, active: true)
        let token = try XCTUnwrap(coordinator.beginReplacementHold(thread))
        let page = try replacementEvictionPage(10, version: 1, bootstrap: true)
        let accepted = await coordinator.runtime.apply(page: page, to: thread)
        XCTAssertTrue(accepted.accepted, "the old eviction now predates a restored Core window")
        let duplicate = await coordinator.apply(page: page, to: thread, owningHold: token)
        XCTAssertTrue(duplicate.accepted)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 8)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        for number in [9, 8] {
            let result = await coordinator.apply(page: try replacementEvictionPage(number, version: UInt64(11 - number), bootstrap: false),
                to: thread, owningHold: token)
            XCTAssertTrue(result.accepted)
        }
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testForegroundCacheEvictionKeepsReplacementAndPresentedPositions() async throws {
        let (coordinator, thread, _, handle) = try await makeBackgroundReplacementFixture()
        let old = coordinator.presentation.threadSnapshots[thread]?.messages
        let token = coordinator.presentationHolds[thread]?.token
        await coordinator.runtime.memoryWarning()
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        let remaining = await coordinator.runtime.takeIngestionEvictions()
        XCTAssertTrue(remaining.isEmpty, "lifecycle/common refresh consumes evictions without waiting for a page")
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 8)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        try await handle.releaseHistory() // rejected against the evicted Core window
        for count in 4...5 {
            let waiting = await waitForInitialPrefetch {
                XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
                return await handle.historyRequests == count
            }
            XCTAssertTrue(waiting, "cache rejection must bootstrap and refill without input")
            try await handle.releaseHistory()
        }
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testOrdinaryClosedHostDisposalCannotRetireHiddenSuspension() async throws {
        let (coordinator, thread, binding, _) = try await makeBackgroundReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)])
        let connection = try XCTUnwrap(host.connection)
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        coordinator.setSurfaceDemand(false)
        let token = try XCTUnwrap(coordinator.presentationHolds[thread]?.token)
        await connection.close()
        // A delayed transport borrower can still dispose its old registered alias.
        coordinator.ingestionHosts[AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)] = host
        let source = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID]?.source)
        do {
            _ = try await coordinator.nativeHost(source: source, context: binding)
            XCTFail("A hidden surface cannot open a replacement host")
        } catch {
            XCTAssertEqual(error as? AgentActionError, .unavailable, "The stale alias is discarded before hidden-surface admission is refused: \(error)")
        }
        XCTAssertFalse(coordinator.ingestionHosts.values.contains { $0 === host })
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        try await refreshHiddenLifecycle(coordinator, thread: thread, binding: binding)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.suspended, true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertEqual(coordinator.presentedTranscriptPositions[thread]?.position(of: "message-8"), 8)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testNonSeekingSearchKeepsAnUnchangedSubscribeAcknowledgment() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux, seeks: false)
        coordinator.requestNewerPage(thread, latest: true)
        let opened = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil && coordinator.presentation.threadSnapshots[thread]?.messages.count == 1 }
        XCTAssertTrue(opened)
        await coordinator.cancelInitialPrefetch(thread)?.value
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.interestTask?.value
        await handle.hold("subscribe")
        host.interests.removeValue(forKey: thread)
        coordinator.scheduleNativeInterests()
        let subscribed = await waitForInitialPrefetch { await handle.heldCount("subscribe") == 1 }
        XCTAssertTrue(subscribed)
        let reads = await handle.operations, unsubscribes = await handle.unsubscribes
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3))
        let abandoned = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil && coordinator.presentation.searchLanding == nil }
        XCTAssertTrue(abandoned)
        let beforeAck = await handle.operations
        XCTAssertEqual(beforeAck, reads, "no projection request can precede the held subscribe ACK")
        try await handle.release("subscribe")
        await host.interestTask?.value
        let after = await handle.operations, controls = await handle.unsubscribes
        XCTAssertEqual(after, reads, "the non-seeking search did not reopen the window")
        XCTAssertEqual(controls, unsubscribes, "the cached read still wants the watch whose ACK was held")
        XCTAssertEqual(host.interests[thread], true)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testNativePlaceResyncKeepsHEADLandingAndReadCount() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch { await handle.historyRequests == count }
            XCTAssertTrue(waiting)
            try await handle.releaseHistory()
        }
        let loaded = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(loaded)
        await coordinator.runtime.setIngestionViewportAnchor("message-9", for: thread)
        coordinator.visibleTranscriptBounds[thread] = ("message-8", "message-10")
        let old = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]).messages
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await handle.hold("seek")
        await host.connection?.onResync?("thread")
        let seeking = await waitForInitialPrefetch { await handle.heldCount("seek") == 1 }
        XCTAssertTrue(seeking)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, old)
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement, "native places retain HEAD's hold")
        try await handle.release("seek")
        let restored = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(restored)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-9"])
        XCTAssertEqual(coordinator.presentation.searchLanding?.recordID, "message-9")
        XCTAssertEqual(coordinator.presentation.searchLanding?.marked, false)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead, false)
        let operations = await handle.operations
        XCTAssertEqual(Array(operations.suffix(2)), ["bootstrap", "seek"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testKeptPlaceOnAConnectionWithoutSeekUsesFollowerReplacement() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        await coordinator.runtime.setIngestionViewportAnchor("message-9", for: thread)
        let second = try AppleInitialPrefetchTestHandle(epoch: "place-interrupted")
        await handle.reconnect(to: second)
        await second.hold("seek")
        coordinator.closeIngestionHosts()
        coordinator.refreshVisibleTranscript(thread)
        let seeking = await waitForInitialPrefetch { await second.heldCount("seek") == 1 }
        XCTAssertTrue(seeking)
        coordinator.closeIngestionHosts()
        let closed = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(coordinator.readerPlaces[thread]?.recordID, "message-9")
        let third = try AppleInitialPrefetchTestHandle(seeks: false, epoch: "no-seek")
        await second.reconnect(to: third)
        coordinator.refreshVisibleTranscript(thread)
        let refilling = await waitForInitialPrefetch { await third.historyRequests == 1 }
        XCTAssertTrue(refilling)
        XCTAssertNotNil(coordinator.presentationHolds[thread]?.replacement, "local place is nil even though a saved place exists")
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
        try await third.releaseHistory()
        let more = await waitForInitialPrefetch { await third.historyRequests == 2 }
        XCTAssertTrue(more)
        try await third.releaseHistory()
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        let operations = await third.operations
        XCTAssertEqual(operations, ["bootstrap", "before", "before"])
        XCTAssertNil(coordinator.presentation.searchLanding)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRetryableReplacementReadEndsHoldAndExistingFillCanContinue() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        coordinator.refreshVisibleTranscript(thread)
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch { await handle.historyRequests == count }
            XCTAssertTrue(waiting)
            try await handle.releaseHistory()
        }
        let loaded = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(loaded)
        coordinator.visibleTranscriptBounds[thread] = ("message-8", "message-10")
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let started = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(started)
        try await handle.failHistoryForRetry()
        let retried = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == 4 }
        XCTAssertTrue(retried)
        XCTAssertNil(coordinator.presentationHolds[thread], "failure ends stale presentation")
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement, "no target survives its hold")
        try await handle.releaseHistory()
        let retryFinished = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(retryFinished)
        coordinator.requestOlderPage(thread, fill: true)
        let continuing = await waitForInitialPrefetch(attempts: 1_000) { await handle.historyRequests == 5 }
        XCTAssertTrue(continuing, "the existing view fill path can continue after Retry")
        try await handle.releaseHistory()
        // The view's fill is an ordinary projection read, not the initial prefetch.
        let settled = await waitForInitialPrefetch {
            coordinator.projectionTasks[thread] == nil && coordinator.initialPrefetchTasks[thread] == nil
                && coordinator.presentationHolds[thread] == nil
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRetryActionAtLiveHeadClearsManualFailureAndReadsNewest() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first { $0.threads[thread] != nil })
        let status = try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string("failed"),
            "domain": .string("source"), "recovery": .string("manual"), "code": .string("sourceMissing")]))
        coordinator.handleNativeReadStatus(status, threadID: thread, host: host)
        XCTAssertTrue(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == true)
        XCTAssertEqual(coordinator.presentation.ingestionReadStatuses[thread]?.recovery, .manual)
        await handle.hold("bootstrap")
        coordinator.presentation.onAction?(.returnToLatest(thread))
        let reading = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
        XCTAssertTrue(reading, "Retry at the live head must issue a newest read")
        XCTAssertNil(coordinator.presentation.ingestionReadStatuses[thread])
        try await handle.release("bootstrap")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReplacementHoldEndsOnManualFailureAndDeselect() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        coordinator.refreshVisibleTranscript(thread)
        let waiting = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(waiting)
        coordinator.beginReplacementHold(thread)
        XCTAssertNotNil(coordinator.presentationHolds[thread])
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        let status = try AgentIngestionReadStatus.decode(.object(["v": .number(1), "state": .string("failed"),
            "domain": .string("source"), "recovery": .string("manual"), "code": .string("sourceMissing")]))
        coordinator.handleNativeReadStatus(status, threadID: thread, host: host)
        XCTAssertNil(coordinator.presentationHolds[thread])
        coordinator.beginReplacementHold(thread)
        let other = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "other-selection")!
        await coordinator.runtime.register(.init(id: other, providerName: "Claude", availability: .init(content: false,
            status: true, actions: false, spawn: false, fork: false, search: false)))
        coordinator.presentation.onAction?(.select(other))
        let deselected = await waitForInitialPrefetch { coordinator.presentationHolds.isEmpty }
        XCTAssertTrue(deselected)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReplacementPresentationDeadlineDropsItsTarget() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        coordinator.refreshVisibleTranscript(thread)
        let waiting = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(waiting)
        coordinator.visibleTranscriptBounds[thread] = ("message-10", "message-10")
        coordinator.beginReplacementHold(thread)
        XCTAssertNotNil(coordinator.presentationHolds[thread])
        let expired = await waitForInitialPrefetch(attempts: 2_000) { coordinator.presentationHolds[thread] == nil }
        XCTAssertTrue(expired)
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement, "the deadline drops the target with its hold")
        XCTAssertNil(coordinator.presentationHoldDeadlines[thread])
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first { $0.threads[thread] != nil })
        XCTAssertTrue(host.initialPrefetchStarted.contains(thread), "the surviving owner still owns this bootstrap's budget")
        try await handle.releaseHistory()
        let second = await waitForInitialPrefetch { await handle.historyRequests == 2 }
        XCTAssertTrue(second)
        try await handle.releaseHistory()
        let completed = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(completed)
        XCTAssertNil(coordinator.initialPrefetchTaskIDs[thread])
        XCTAssertTrue(host.initialPrefetchStarted.contains(thread), "finishing the budget keeps it spent after its owner exits")
        for _ in 0..<2 {
            coordinator.refreshVisibleTranscript(thread)
            let refreshed = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
            XCTAssertTrue(refreshed)
            XCTAssertNil(coordinator.initialPrefetchTasks[thread], "a refresh cannot grant another ordinary budget")
            let reads = await handle.operations
            XCTAssertEqual(reads, ["bootstrap", "before", "before"])
        }
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testDifferentConversationBootstrapCannotRemainBehindReplacementHold() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        coordinator.refreshVisibleTranscript(thread)
        let waiting = await waitForInitialPrefetch { await handle.heldHistoryCount == 1 }
        XCTAssertTrue(waiting)
        let owner = coordinator.beginReplacementHold(thread)
        let transaction = try AgentIngestionWindowTransaction(lane: .bootstrap, version: 1, segmentID: "other", before: "other-before", after: "other-after")
        let page = AgentProjectionPage(sourceIdentity: "different-conversation", records: [
            AgentProjectionRecord(sequence: 0, recordID: "other", record: .object(["type": .string("assistant"), "text": .string("other")]))!
        ], cursor: nil, hasMore: false, ingestion: .init(epoch: "initial-epoch", requestID: "other-bootstrap", operation: .bootstrap,
            liveCursor: "other-live", window: transaction)!)!
        let applied = await coordinator.apply(page: page, to: thread, owningHold: owner)
        XCTAssertTrue(applied.accepted)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["other"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    private func makeLoadedReplacementFixture(prompts: Bool = false, provider: AgentProviderID = .claude,
                                              sourceIdentity: String = "initial-fixture") async throws
        -> (AgentCenterV2Coordinator, AgentThreadID, AgentTerminalBinding, AppleInitialPrefetchTestHandle) {
        let fixture = try await makeInitialPrefetchFixture(transport: .sshTmux, prompts: prompts, provider: provider)
        let (coordinator, thread, _, handle) = fixture
        await handle.setWindowSourceIdentity(sourceIdentity)
        coordinator.refreshVisibleTranscript(thread)
        let started = ContinuousClock.now
        for count in 1...2 {
            let waiting = await waitForInitialPrefetch { await handle.historyRequests == count }
            if !waiting {
                let operations = await handle.operations, held = await handle.heldHistoryCount
                XCTFail("history request \(count) never came, \(started.duration(to: .now)) in: operations=\(operations) held=\(held) "
                    + "openConnections=\(coordinator.ingestionHosts.values.map { $0.connection.map { !$0.isClosed } ?? false }) "
                    + "prefetching=\(coordinator.initialPrefetchTasks[thread] != nil) rows=\(coordinator.presentation.threadSnapshots[thread]?.messages.count ?? -1)")
            }
            XCTAssertTrue(waiting)
            try await handle.releaseHistory()
        }
        let loaded = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(loaded)
        coordinator.visibleTranscriptBounds[thread] = ("message-8", "message-10")
        return fixture
    }

    @MainActor
    func testPromptScanRecoversOnFreshTranscriptPageWithoutWaitingForBackoff() async throws {
        for partial in [false, true] {
            let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture(prompts: true)
            let delays = ApplePromptRetryTestDelays()
            coordinator.promptScanRetrySleep = { try await delays.sleep($0, held: true) }
            if partial { await relay.rejectPromptContinuations(["staleBinding"]) }
            else { await relay.rejectPromptRequests(["staleBinding"]) }

            coordinator.scanUserPrompts(thread)
            let waiting = await waitForInitialPrefetch { await delays.values.count == 1 }
            XCTAssertTrue(waiting)
            let firstScan = await relay.promptCursors
            XCTAssertEqual(firstScan.count, partial ? 2 : 1)
            XCTAssertEqual(coordinator.presentation.promptIndexes[thread]?.scanned.map(\.recordID) ?? [],
                           partial ? ["prompt-2"] : [])
            XCTAssertNotEqual(coordinator.presentation.promptIndexes[thread]?.scanComplete, true)

            let fresh = try AppleInitialPrefetchTestHandle(prompts: true, epoch: "prompt-reconnect", holdHistory: false)
            await relay.reconnect(to: fresh)
            let old = try XCTUnwrap(coordinator.ingestionHosts.values.first { $0.threads[thread] != nil }?.connection)
            await old.close(error: AppleAgentPlatformError.staleBinding)
            coordinator.refreshVisibleTranscript(thread)
            let recovered = await waitForInitialPrefetch {
                coordinator.presentation.promptIndexes[thread]?.scanComplete == true &&
                    coordinator.promptScanTasks[thread] == nil
            }
            XCTAssertTrue(recovered)
            XCTAssertEqual(coordinator.presentation.promptIndexes[thread]?.scanned.map(\.recordID), ["prompt-2", "prompt-1"])
            let freshCursors = await fresh.promptCursors
            XCTAssertEqual(freshCursors, [nil, "next_thread"])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testPromptListRescansOnTheConnectionAfterTheBackground() async throws {
        let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture(prompts: true)
        coordinator.scanUserPrompts(thread)
        let scanned = await waitForInitialPrefetch {
            coordinator.presentation.promptIndexes[thread]?.scanComplete == true && coordinator.promptScanTasks[thread] == nil
        }
        XCTAssertTrue(scanned)
        XCTAssertEqual(coordinator.presentation.promptIndexes[thread]?.scanned.map(\.recordID), ["prompt-2", "prompt-1"])

        // Away, the person prompts the agent from another device. The host
        // service they share outlives this connection and keeps its epoch.
        let fresh = try AppleInitialPrefetchTestHandle(prompts: true, holdHistory: false)
        await fresh.sendNewerPrompt()
        await relay.reconnect(to: fresh)
        await coordinator.setApplicationActive(false)
        await coordinator.setApplicationActive(true)
        coordinator.presentation.onAction?(.refreshTranscript(thread))
        let reopened = await waitForInitialPrefetch {
            await fresh.operations.contains("bootstrap") && coordinator.initialPrefetchTasks[thread] == nil
        }
        XCTAssertTrue(reopened)
        // Opening the list asks again.
        coordinator.scanUserPrompts(thread, requested: true)
        let rescanned = await waitForInitialPrefetch {
            coordinator.presentation.promptIndexes[thread]?.scanned.first?.recordID == "prompt-3" &&
                coordinator.promptScanTasks[thread] == nil
        }
        let freshCursors = await fresh.promptCursors
        XCTAssertTrue(rescanned, "the list kept its scan from before the background; fresh cursors \(freshCursors)")
        XCTAssertEqual(coordinator.presentation.promptIndexes[thread]?.scanned.map(\.recordID), ["prompt-3", "prompt-2", "prompt-1"])
        // One scan on the new connection; a later request on it keeps that list.
        coordinator.scanUserPrompts(thread, requested: true)
        let settled = await waitForInitialPrefetch { coordinator.promptScanTasks[thread] == nil }
        XCTAssertTrue(settled)
        let cursors = await fresh.promptCursors
        XCTAssertEqual(cursors, [nil, "next_thread"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testFirstForegroundPromptScanFailureRecoversOnFreshPage() async throws {
        let (coordinator, thread, _, old) = try await makeLoadedReplacementFixture(prompts: true)
        let delays = ApplePromptRetryTestDelays()
        coordinator.promptScanRetrySleep = { try await delays.sleep($0, held: true) }
        let next = try AppleInitialPrefetchTestHandle(prompts: true, epoch: "prompt-foreground", holdHistory: false)
        await next.rejectPromptRequests(["staleBinding"])
        await old.reconnect(to: next)

        await coordinator.setApplicationActive(false)
        XCTAssertTrue(coordinator.ingestionOpenDetails.contains(thread))
        await coordinator.setApplicationActive(true)
        let waiting = await waitForInitialPrefetch { await delays.values == [.seconds(1)] }
        XCTAssertTrue(waiting)
        let failed = await next.promptCursors
        XCTAssertEqual(failed, [nil])
        XCTAssertNotEqual(coordinator.presentation.promptIndexes[thread]?.scanComplete, true)
        coordinator.refreshVisibleTranscript(thread)
        let recovered = await waitForInitialPrefetch { coordinator.presentation.promptIndexes[thread]?.scanComplete == true }
        XCTAssertTrue(recovered)
        let cursors = await next.promptCursors
        XCTAssertEqual(cursors, [nil, nil, "next_thread"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testPromptScanWaitsForSeekAndWatchAcksOnRetainedRelay() async throws {
        for seek in [false, true] {
            let (coordinator, thread, binding, relay) = try await makeLoadedReplacementFixture(prompts: true)
            let delays = ApplePromptRetryTestDelays()
            coordinator.promptScanRetrySleep = { try await delays.sleep($0, held: true) }
            let host = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: binding.liveSessionID, binding: binding)])
            let peer = try XCTUnwrap(host.connection)
            let subscribed = await waitForInitialPrefetch { peer.isSubscribed("thread") }
            XCTAssertTrue(subscribed)
            await relay.rejectPromptRequests(["staleBinding"])
            coordinator.scanUserPrompts(thread)
            let waiting = await waitForInitialPrefetch { await delays.values.count == 1 }
            XCTAssertTrue(waiting)

            await relay.hold("window.ack")
            if seek {
                coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3))
            } else {
                let window = try XCTUnwrap(coordinator.presentation.threadSnapshots[thread]?.ingestionWindow)
                let cursor = try XCTUnwrap(window.liveCursor)
                try await relay.appendWatch(handle: "thread", windowVersion: Decimal(window.version), cursor: cursor)
            }
            let needsAck = await waitForInitialPrefetch { await relay.heldCount("window.ack") == 1 }
            XCTAssertTrue(needsAck)
            let before = await relay.promptCursors
            XCTAssertEqual(before, [nil])
            try await relay.release("window.ack")
            let recovered = await waitForInitialPrefetch { coordinator.presentation.promptIndexes[thread]?.scanComplete == true }
            XCTAssertTrue(recovered)
            let cursors = await relay.promptCursors
            XCTAssertEqual(cursors, [nil, nil, "next_thread"])
            XCTAssertTrue(host.connection === peer)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testBusyPromptContinuationKeepsTheCursor() async throws {
        let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture(prompts: true)
        let delays = ApplePromptRetryTestDelays()
        coordinator.promptScanRetrySleep = { try await delays.sleep($0, held: true) }
        await relay.rejectPromptContinuations(["busy"])
        coordinator.scanUserPrompts(thread)
        let recovered = await waitForInitialPrefetch { coordinator.presentation.promptIndexes[thread]?.scanComplete == true }
        XCTAssertTrue(recovered)
        let cursors = await relay.promptCursors, fallback = await delays.values
        XCTAssertEqual(cursors, [nil, "next_thread", "next_thread"])
        XCTAssertTrue(fallback.isEmpty)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testPromptScanCloseAndUnsupportedStopRecovery() async throws {
        for unsupported in [false, true] {
            let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture(prompts: true)
            let delays = ApplePromptRetryTestDelays()
            coordinator.promptScanRetrySleep = { try await delays.sleep($0, held: true) }
            await relay.rejectPromptRequests([unsupported ? "searchUnsupported" : "staleBinding"])
            coordinator.scanUserPrompts(thread)
            if !unsupported {
                let waiting = await waitForInitialPrefetch { await delays.values.count == 1 }
                XCTAssertTrue(waiting)
                coordinator.presentation.onAction?(.detailVisibility(thread, false, mount: nil))
            }
            let stopped = await waitForInitialPrefetch { coordinator.promptScanTasks[thread] == nil }
            XCTAssertTrue(stopped)
            XCTAssertNil(coordinator.promptScanRecoveries[thread])
            let requests = await relay.promptCursors
            XCTAssertEqual(requests, [nil])
            let fallback = await delays.values
            XCTAssertEqual(fallback, unsupported ? [] : [.seconds(1)])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testSourcePromptRefusalCanBeRecheckedByCanonicalHistoryOrListOpen() async throws {
        for requested in [false, true] {
            let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture(
                prompts: true, provider: .codex, sourceIdentity: "codex-appserver:fixture")
            await relay.rejectPromptRequests(["searchUnsupported"])
            coordinator.scanUserPrompts(thread)
            let stopped = await waitForInitialPrefetch {
                coordinator.promptScanRefusals[thread]?.sourceLevel == true && coordinator.promptScanTasks[thread] == nil
            }
            XCTAssertTrue(stopped)
            if requested {
                coordinator.presentation.onAction?(.scanPrompts(thread))
            } else {
                await relay.setWindowSourceIdentity("codex-history:fixture")
                coordinator.requestNewerPage(thread, latest: true)
            }
            let recovered = await waitForInitialPrefetch { coordinator.presentation.promptIndexes[thread]?.scanComplete == true }
            XCTAssertTrue(recovered)
            let cursors = await relay.promptCursors
            XCTAssertEqual(cursors, [nil, nil, "next_thread"])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testPromptScanFallbackIsBoundedAndLeavesOneLatePageRetry() async throws {
        let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture(prompts: true)
        let delays = ApplePromptRetryTestDelays()
        coordinator.promptScanRetrySleep = { try await delays.sleep($0, held: false) }
        await relay.rejectPromptRequests(Array(repeating: "staleBinding", count: 6))
        coordinator.scanUserPrompts(thread)
        let exhausted = await waitForInitialPrefetch {
            await relay.promptCursors.count == 5 && !coordinator.presentation.scanningPromptThreads.contains(thread)
        }
        XCTAssertTrue(exhausted)
        let fallback = await delays.values
        XCTAssertEqual(fallback, [.seconds(1), .seconds(3), .seconds(10), .seconds(30)])
        let recovery = try XCTUnwrap(coordinator.promptScanRecoveries[thread])
        recovery.pageSucceeded()
        recovery.pageSucceeded()
        let lateFailed = await waitForInitialPrefetch {
            await relay.promptCursors.count == 6 && !coordinator.presentation.scanningPromptThreads.contains(thread)
        }
        XCTAssertTrue(lateFailed)
        coordinator.presentation.onAction?(.scanPrompts(thread))
        let finished = await waitForInitialPrefetch { coordinator.presentation.promptIndexes[thread]?.scanComplete == true }
        XCTAssertTrue(finished)
        let requests = await relay.promptCursors
        XCTAssertEqual(requests, Array(repeating: nil, count: 7) + ["next_thread"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSameSourceRewindEndsHoldWithinBudgetAndRestoresLiveInterest() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await handle.rewind(to: 9)
        await host.connection?.onResync?("thread")
        for count in 3...4 {
            let waiting = await waitForInitialPrefetch { await handle.historyRequests == count }
            XCTAssertTrue(waiting)
            try await handle.releaseHistory()
        }
        let settled = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil && host.interests[thread] == true }
        XCTAssertTrue(settled)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement)
        let operations = await handle.operations
        XCTAssertLessThanOrEqual(operations.count - 3, 4, "replacement plus ordinary prefetch stays bounded")
        try await Task.sleep(for: .milliseconds(100))
        let after = await handle.operations
        XCTAssertEqual(after, operations, "a removed tail cannot cause alternating reads")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSendEndsReplacementHoldWithoutWaitingForRefill() async throws {
        let (coordinator, thread, binding, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let waiting = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(waiting)
        let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "send now", queueWhenWorking: false)!
        let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
        try await coordinator.prepareOutgoingReceipt(lease)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"])
        await coordinator.runtime.releaseLease(lease, result: .failed)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSendAlreadyPendingWhenBootstrapFinishesCannotStrandAHold() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await handle.hold("bootstrap")
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
        XCTAssertTrue(reading)
        XCTAssertNotNil(coordinator.presentationHolds[thread])
        coordinator.presentation.pendingSends[thread] = UUID()
        try await handle.release("bootstrap")
        let released = await waitForInitialPrefetch {
            coordinator.projectionTasks[thread] == nil && coordinator.initialPrefetchTasks[thread] == nil && host.interests[thread] == true
        }
        XCTAssertTrue(released)
        XCTAssertNil(coordinator.initialPrefetchTaskIDs[thread])
        XCTAssertFalse(host.initialPrefetchStarted.contains(thread), "the retiring owner returns its unused ordinary budget")
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement)
        coordinator.presentation.pendingSends.removeValue(forKey: thread)
        coordinator.refreshVisibleTranscript(thread)
        let ordinary = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(ordinary, "ordinary initial prefetch remains armed")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRefusedReaderPlaceIsClearedRegardlessOfHoldKind() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        await coordinator.runtime.setIngestionViewportAnchor("message-9", for: thread)
        await handle.refuseSeeks("seekRecordMoved")
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let settled = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil && coordinator.readerPlaces[thread] == nil }
        XCTAssertTrue(settled)
        let seeks = await handle.seekRequests
        XCTAssertEqual(seeks.count, 1)
        XCTAssertNil(coordinator.readerPlaces[thread])
        XCTAssertNil(coordinator.presentation.searchLanding)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRetiredReplacementOwnerCannotReleaseNewerHold() async throws {
        let (coordinator, thread, _, _) = try await makeLoadedReplacementFixture()
        let oldToken = coordinator.beginReplacementHold(thread)
        let old = try XCTUnwrap(oldToken)
        coordinator.endReplacementHold(thread, token: old, shows: false)
        let newToken = coordinator.beginReplacementHold(thread)
        let newer = try XCTUnwrap(newToken)
        let rows = coordinator.presentation.threadSnapshots[thread]?.messages
        coordinator.endReplacementHold(thread, token: old, shows: true)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, newer)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, rows)
        coordinator.endReplacementHold(thread, token: newer, shows: false)
        XCTAssertNil(coordinator.presentationHolds[thread])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testGatedOldPageCannotDriveANewerReplacementHold() async throws {
        let (coordinator, thread, _, _) = try await makeLoadedReplacementFixture()
        let old = try XCTUnwrap(coordinator.beginReplacementHold(thread))
        let gate = AppleSearchTestGate()
        let transaction = try AgentIngestionWindowTransaction(lane: .bootstrap, version: 1, segmentID: "old-read",
            before: "old-before", after: "old-after")
        let page = AgentProjectionPage(sourceIdentity: "initial-fixture", records: [
            AgentProjectionRecord(sequence: 1, recordID: "stale-read-row", record: .object([
                "type": .string("assistant"), "text": .string("old read")]))!
        ], cursor: nil, hasMore: false, ingestion: .init(epoch: "initial-epoch", requestID: "gated-old-read", operation: .bootstrap,
            liveCursor: "old-live", window: transaction)!)!
        let oldRead = Task { @MainActor in
            await gate.wait()
            return await coordinator.apply(page: page, to: thread, owningHold: old)
        }
        let waiting = await waitForInitialPrefetch { await gate.isWaiting }
        XCTAssertTrue(waiting)
        coordinator.endReplacementHold(thread, token: old, shows: false)
        let newer = try XCTUnwrap(coordinator.beginReplacementHold(thread))
        let before = coordinator.presentation.threadSnapshots[thread]?.messages
        await gate.release()
        let result = await oldRead.value
        XCTAssertTrue(result.accepted, "Core may accept the retired read's bootstrap")
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, newer)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.replacement?.pages, 0)
        XCTAssertNil(coordinator.presentationHolds[thread]?.positions.position(of: "stale-read-row"))
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, before)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSendActionPublishesBeforeCancellingReplacementPrefetch() async throws {
        let (coordinator, thread, binding, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        let request = AgentCenterV2PresentationModel.ComposerSend(id: UUID(), threadID: thread, binding: binding,
            text: "send now", queueWhenWorking: false, composerVerification: .required,
            draftToReplace: "send now", replacementDraft: "", sendAnywayGeneration: 0)
        coordinator.presentation.pendingSends[thread] = request.id
        coordinator.presentation.onAction?(.send(request))
        let finished = await waitForInitialPrefetch { coordinator.presentation.pendingSends[thread] == nil }
        XCTAssertTrue(finished)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"],
            "the send action publishes before cancellation even when its terminal adapter is unavailable")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testNewerPullDuringReplacementIsIgnored() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let reading = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(reading)
        let owner = coordinator.presentationHolds[thread]?.token
        coordinator.requestNewerPage(thread)
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, owner)
        XCTAssertFalse(coordinator.initialPrefetchTasks[thread]?.isCancelled ?? true)
        try await handle.releaseHistory()
        let covering = await waitForInitialPrefetch { await handle.historyRequests == 4 }
        XCTAssertTrue(covering)
        try await handle.releaseHistory()
        let done = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] == nil }
        XCTAssertTrue(done)
        let operations = await handle.operations
        XCTAssertEqual(Array(operations.suffix(3)), ["bootstrap", "before", "before"])
        XCTAssertFalse(operations.contains("after"))
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testPullOlderDuringReplacementWaitsForCoverage() async throws {
        let (coordinator, thread, _, handle) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.connection?.onResync?("thread")
        let waiting = await waitForInitialPrefetch { await handle.historyRequests == 3 }
        XCTAssertTrue(waiting)
        let token = coordinator.presentationHolds[thread]?.token
        coordinator.requestOlderPage(thread)
        XCTAssertTrue(coordinator.pendingHistoryRequests.contains(thread))
        XCTAssertEqual(coordinator.presentationHolds[thread]?.token, token)
        XCTAssertFalse(coordinator.initialPrefetchTasks[thread]?.isCancelled ?? true)
        try await handle.releaseHistory()
        let covering = await waitForInitialPrefetch { await handle.historyRequests == 4 }
        XCTAssertTrue(covering)
        try await handle.releaseHistory()
        let pulled = await waitForInitialPrefetch { await handle.historyRequests == 5 }
        XCTAssertTrue(pulled)
        XCTAssertNil(coordinator.presentationHolds[thread])
        XCTAssertFalse(coordinator.pendingHistoryRequests.contains(thread))
        try await handle.releaseHistory()
        let settled = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(settled)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.first?.recordID, "message-7")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testLegacySearchSeekHoldKeepsHEADCloseBehavior() async throws {
        let (coordinator, thread, _, handle) = try await makeInitialPrefetchFixture(transport: .sshTmux)
        await coordinator.bridge.refresh(thread)
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        await handle.hold("seek")
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3))
        let seeking = await waitForInitialPrefetch { await handle.heldCount("seek") == 1 }
        XCTAssertTrue(seeking)
        XCTAssertNotNil(coordinator.presentationHolds[thread])
        XCTAssertNil(coordinator.presentationHolds[thread]?.replacement)
        let before = coordinator.presentation.threadSnapshots[thread]?.messages
        coordinator.closeIngestionHosts()
        XCTAssertNotNil(coordinator.presentationHolds[thread], "only the legacy seek task owns its release")
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages, before)
        let closed = await waitForInitialPrefetch { coordinator.projectionTasks[thread] == nil }
        XCTAssertTrue(closed)
        XCTAssertTrue(coordinator.presentationHolds.isEmpty)
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-10"], "HEAD publishes the bootstrap when an explicit search seek is interrupted")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testPrefetchFixtureInventoryOwnsASeparateExecFromDetail() async throws {
        let (coordinator, thread, binding, _) = try await makeLoadedReplacementFixture()
        let source = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID]?.source)
        let (inventoryHost, inventory) = try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(2)) {
            try await coordinator.nativeHost(source: source)
        }
        let (detailHost, detail) = try await coordinator.nativeHost(source: source, context: binding)
        XCTAssertFalse(inventoryHost === detailHost)
        XCTAssertEqual(inventory.contextScope, "0000000000000002")
        XCTAssertEqual(detail.contextScope, "0000000000000001")
        let listed = try await inventory.request(["kind": .string("inventory"), "limit": .number(500)])
        XCTAssertTrue(listed.inventory.isEmpty)
        await inventory.close()
        XCTAssertFalse(detail.isClosed, "cancelling inventory cannot close the detail exec")
        let heartbeat = try await detail.request(["kind": .string("heartbeat")])
        XCTAssertEqual(heartbeat.object["kind"]?.stringValue, "ack")
        XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testPaneThreadReturnsFromDetachedHistoryToTheNewestPage() async throws {
        let (coordinator, thread, binding, _) = try await makeInitialPrefetchFixture(transport: .ssh)
        let presentation = coordinator.presentation
        coordinator.requestNewerPage(thread, latest: true)
        let loaded = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-10"]
        }
        XCTAssertTrue(loaded)
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "Page 3", sequence: 3, sourceOffset: 4096))
        let detached = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == false
        }
        XCTAssertTrue(detached)
        let source = try XCTUnwrap(coordinator.sessionRoutes[binding.liveSessionID]?.source)
        coordinator.threadRoutes[thread] = .init(registrationID: source.registrationID,
            location: .init(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: "ssh",
                tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil),
            profile: .builtInClaudeCode, binding: binding, sourceIdentity: "fixture")
        XCTAssertTrue(coordinator.openPaneThread(sessionID: binding.liveSessionID, paneID: nil))
        let newest = await waitForInitialPrefetch(attempts: 1_000) {
            coordinator.projectionTasks[thread] == nil && presentation.threadSnapshots[thread]?.ingestionWindow?.atLiveHead == true
                && presentation.threadSnapshots[thread]?.messages.map(\.recordID) == ["message-10"]
        }
        XCTAssertTrue(newest)
        XCTAssertNil(presentation.searchLanding)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testInterestChangesAreRelayLocalAndSubscribeDetailsBeforeCards() async throws {
        let (coordinator, detail, binding, handle) = try await makeInitialPrefetchFixture(transport: .ssh)
        let route = try XCTUnwrap(coordinator.projectionRoutes[detail])
        let (host, _) = try await coordinator.nativeHost(source: route.source, context: binding)
        let (other, _) = try await coordinator.nativeHost(source: route.source)
        XCTAssertFalse(host === other)
        func card(_ id: String) -> AgentThreadID {
            AgentThreadID(hostID: detail.hostID, providerID: .claude, providerSessionID: id)!
        }
        host.threads[card("a")] = "a"
        host.threads[card("b")] = "b"
        other.threads[card("c")] = "c"
        coordinator.ingestionVisibleCards.insert(card("a"))
        await handle.hold("subscribe")
        coordinator.scheduleNativeInterests()
        let held = await waitForInitialPrefetch { await handle.heldCount("subscribe") == 1 }
        XCTAssertTrue(held)
        let revision = host.interestRevision
        coordinator.ingestionVisibleCards.insert(card("c"))
        coordinator.scheduleNativeInterests()
        await other.interestTask?.value
        XCTAssertEqual(other.interests[card("c")], false)
        XCTAssertEqual(host.interestRevision, revision)

        coordinator.ingestionVisibleCards.insert(card("b"))
        coordinator.scheduleNativeInterests()
        XCTAssertGreaterThan(host.interestRevision, revision)
        try await handle.release("subscribe")
        await host.interestTask?.value
        let subscriptions = await handle.subscribedHandles, unsubscribes = await handle.unsubscribes
        XCTAssertEqual(subscriptions, ["thread", "a", "b"])
        XCTAssertEqual(unsubscribes, 0, "the detail still wanted its in-flight subscription")
        coordinator.scheduleNativeInterests()
        XCTAssertNil(host.interestTask)
        XCTAssertNil(other.interestTask)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReadJoinsOnlyItsOwnInterestControlAndRestoresItsFastWatchOnce() async throws {
        for sameHandle in [true, false] {
            let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: .ssh)
            let route = try XCTUnwrap(coordinator.projectionRoutes[thread])
            let (host, _) = try await coordinator.nativeHost(source: route.source, context: binding)
            if !sameHandle {
                coordinator.ingestionOpenDetails.remove(thread)
                let card = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "card")!
                host.threads[card] = "card"
                coordinator.ingestionVisibleCards.insert(card)
            }
            await handle.hold("subscribe")
            coordinator.scheduleNativeInterests()
            let subscribing = await waitForInitialPrefetch { await handle.heldCount("subscribe") == 1 }
            XCTAssertTrue(subscribing)
            coordinator.ingestionOpenDetails.insert(thread)
            await handle.hold("bootstrap")
            coordinator.refreshVisibleTranscript(thread)
            if sameHandle {
                let joining = await waitForInitialPrefetch { coordinator.projectionStages[thread] == "interest" }
                XCTAssertTrue(joining)
                let pending = await handle.heldCount("bootstrap")
                XCTAssertEqual(pending, 0)
            } else {
                let reading = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
                XCTAssertTrue(reading, "a held sibling control must allow the bootstrap through")
            }
            try await handle.release("subscribe")
            await host.interestTask?.value
            let reading = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
            XCTAssertTrue(reading)
            let drained = await handle.unsubscribes
            XCTAssertEqual(drained, 1, "the read owns one exact-handle drain")
            let revision = host.interestRevision
            host.initialPrefetchStarted.insert(thread) // Isolate the foreground read's reconciliation.
            try await handle.release("bootstrap")
            await coordinator.projectionTasks[thread]?.value
            await host.interestTask?.value
            XCTAssertEqual(host.interestRevision, revision + 1)
            XCTAssertEqual(host.interests[thread], true)
            let subscriptions = await handle.subscribedHandles
            XCTAssertEqual(subscriptions, [sameHandle ? "thread" : "card", "thread"])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testCoreBudgetEvictionKeepsReaderPlaceAndRetriesRemoteRelease() async throws {
        let (coordinator, thread, _, relay) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts.values.first)
        await host.interestTask?.value
        let mount = UUID()
        coordinator.presentation.onAction?(.detailVisibility(thread, true, mount: mount))
        let mounted = await waitForInitialPrefetch { coordinator.detailMounts[thread]?.contains(mount) == true }
        XCTAssertTrue(mounted)
        coordinator.openSearchResult(.init(threadID: thread, recordID: "message-3", excerpt: "", sequence: 3))
        await coordinator.projectionTasks[thread]?.value
        let landed = await coordinator.runtime.ingestionReaderPlace(for: thread)
        XCTAssertEqual(landed?.recordID, "message-3")
        coordinator.setSurfaceDemand(false)
        coordinator.presentation.onAction?(.detailVisibility(thread, false, mount: mount))
        coordinator.outgoingReceiptLeases[thread] = UUID()
        let text = String(repeating: "x", count: 12_000)
        let records = (1...8).map { AgentProjectionRecord(sequence: UInt64($0), recordID: "row-\($0)",
            record: .object(["type": .string("message"), "role": .string("assistant"),
                             "blocks": .array([.object(["type": .string("text"), "text": .string(text)])])]))! }
        let window = try AgentIngestionWindowTransaction(lane: .bootstrap, version: 1, segmentID: "head",
            before: "before", after: "after", hasOlder: false, hasNewer: false)
        let page = AgentProjectionPage(sourceIdentity: "pressure", from: nil, records: records, cursor: nil, hasMore: false,
            ingestion: .init(epoch: "pressure", requestID: "pressure", operation: .bootstrap, liveCursor: "live", window: window)!)!
        for index in 0..<4 {
            let other = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "pressure-\(index)")!
            await coordinator.runtime.register(.init(id: other, providerName: "Claude", availability: .init(content: true,
                status: true, actions: false, spawn: false, fork: false, search: false)))
            await coordinator.bridge.select(threadID: other)
            let applied = await coordinator.runtime.apply(page: page, to: other)
            XCTAssertTrue(applied.accepted)
        }
        await coordinator.runtime.configure(budget: .init(perThreadBytes: 1 << 20, globalBytes: 1 << 20))
        await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
        let missing = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
        XCTAssertNil(missing)
        XCTAssertTrue(host.evictedWindows.contains(thread), "the receipt still owns this handle")
        await relay.hold("window.release")
        coordinator.outgoingReceiptLeases.removeValue(forKey: thread)
        coordinator.scheduleNativeInterests()
        let releasing = await waitForInitialPrefetch { await relay.heldCount("window.release") == 1 }
        XCTAssertTrue(releasing)
        XCTAssertTrue(host.evictedWindows.contains(thread))
        try await relay.failHeld("window.release", code: "windowBusy")
        let finished = await waitForInitialPrefetch { !host.evictedWindows.contains(thread) }
        XCTAssertTrue(finished)
        let releases = await relay.releasedHandles
        XCTAssertEqual(releases, ["thread"])
        coordinator.presentation.selectedThreadID = thread
        coordinator.setSurfaceDemand(true, restoring: thread)
        coordinator.refreshVisibleTranscript(thread)
        await coordinator.projectionTasks[thread]?.value
        let seeks = await relay.seekRequests
        XCTAssertEqual(seeks.map { $0["recordID"] }, [.string("message-3"), .string("message-3")])
        XCTAssertEqual(seeks.last?["seekToken"]?.stringValue, landed?.seekToken)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testReceiptArmedDuringWatchDrainRetainsTheWindow() async throws {
        let (coordinator, thread, binding, handle) = try await makeLoadedReplacementFixture()
        let key = AppleAgentIngestionHostKey(sessionID: binding.liveSessionID, binding: binding)
        let host = try XCTUnwrap(coordinator.ingestionHosts[key])
        await host.interestTask?.value
        await handle.hold("unsubscribe")
        coordinator.ingestionOpenDetails.remove(thread)
        let peer = try XCTUnwrap(host.connection)
        let reclaim = Task { try await coordinator.releaseNativeWindow(thread, host: host, connection: peer, evicted: false) }
        let draining = await waitForInitialPrefetch { await handle.heldCount("unsubscribe") == 1 }
        XCTAssertTrue(draining)
        let request = try XCTUnwrap(AgentTextSendRequest(threadID: thread, binding: binding, text: "send", queueWhenWorking: false))
        let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
        try await coordinator.prepareOutgoingReceipt(lease)
        try await handle.release("unsubscribe")
        let released = try await reclaim.value
        XCTAssertFalse(released)
        await host.interestTask?.value
        let window = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
        XCTAssertEqual(window?.retainsOutgoing, true)
        XCTAssertTrue(host.bootstrapped.contains(thread), "the remote window still belongs to the pending receipt")
        await coordinator.runtime.releaseLease(lease)
        await coordinator.setExperimentEnabled(false)
    }

    /// A search result opening in a thread the reader already has open: until
    /// the landing's page is accepted, the same connection's optional work
    /// (another open thread's older pages, its Codex title and its prompt-list
    /// continuation) waits, and then resumes. Another connection never waits.
    @MainActor
    func testOptionalReadsWaitForALandingOnTheirOwnRelay() async throws {
        for expireCursor in [false, true] {
            let (coordinator, foreground, binding, handle) = try await makeInitialPrefetchFixture(transport: .ssh, prompts: true)
            let (_, independent, _, otherHandle) = try await makeInitialPrefetchFixture(transport: .ssh, coordinator: coordinator)
            coordinator.presentation.selectedThreadID = foreground
            coordinator.requestNewerPage(foreground, latest: true)
            for count in 1...2 {
                let paged = await waitForInitialPrefetch { await handle.historyRequests == count }
                XCTAssertTrue(paged)
                try await handle.releaseHistory()
            }
            let opened = await waitForInitialPrefetch {
                coordinator.initialPrefetchTasks[foreground] == nil && coordinator.projectionTasks[foreground] == nil
            }
            XCTAssertTrue(opened)

            let source = try XCTUnwrap(coordinator.projectionRoutes[foreground]?.source)
            let (host, _) = try await coordinator.nativeHost(source: source, context: binding)
            let codex = AgentThreadID(hostID: foreground.hostID, providerID: .codex, providerSessionID: "sibling")!
            host.threads[codex] = "sibling"
            coordinator.historicalRoutes[codex] = .init(transcriptRef: "sibling", providerID: .codex, binding: binding, source: source)
            await coordinator.bridge.register(.init(id: codex, providerName: "Codex",
                availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)))
            await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
            coordinator.presentation.selectedThreadID = foreground
            coordinator.ingestionOpenDetails.insert(codex)

            await handle.hold("search")
            coordinator.scanUserPrompts(codex)
            let scanning = await waitForInitialPrefetch { await handle.heldCount("search") == 1 }
            XCTAssertTrue(scanning)
            await handle.hold("seek")
            coordinator.openSearchResult(.init(threadID: foreground, recordID: "message-3", excerpt: "Page 3", sequence: 3))
            let seeking = await waitForInitialPrefetch { await handle.heldCount("seek") == 1 }
            XCTAssertTrue(seeking)

            coordinator.projectHistoricalIfNeeded(codex)
            if expireCursor { await handle.rejectPromptContinuations(["busy", "cursorExpired"]) }
            try await handle.release("search")
            let optionalPending = await waitForInitialPrefetch {
                coordinator.initialPrefetchTasks[codex] != nil && host.metadataTasks[codex] != nil &&
                    coordinator.presentation.promptIndexes[codex]?.scanned.map(\.recordID) == ["prompt-2"]
            }
            XCTAssertTrue(optionalPending)
            coordinator.requestNewerPage(independent, latest: true)
            for count in 1...2 {
                let paged = await waitForInitialPrefetch { await otherHandle.historyRequests == count }
                XCTAssertTrue(paged, "the other connection can complete its ordinary prefetch")
                try await otherHandle.releaseHistory()
            }
            let history = await handle.historyRequests, summaries = await handle.summaries, cursors = await handle.promptCursors
            XCTAssertEqual(history, 2, "only the reader's own earlier pages")
            XCTAssertTrue(summaries.isEmpty)
            XCTAssertEqual(cursors, [nil])
            XCTAssertEqual(coordinator.presentation.searchLanding?.recordID, "message-3")

            try await handle.release("seek")
            let landed = await waitForInitialPrefetch { coordinator.projectionTasks[foreground] == nil }
            XCTAssertTrue(landed)
            XCTAssertEqual(coordinator.presentation.threadSnapshots[foreground]?.messages.map(\.recordID), ["message-3"])
            for count in 3...4 {
                let resumed = await waitForInitialPrefetch { await handle.historyRequests == count }
                XCTAssertTrue(resumed)
                try await handle.releaseHistory()
            }
            let finished = await waitForInitialPrefetch {
                coordinator.initialPrefetchTasks[codex] == nil && host.metadataTasks[codex] == nil &&
                    coordinator.presentation.promptIndexes[codex]?.scanComplete == true
            }
            XCTAssertTrue(finished)
            let resumedSummaries = await handle.summaries, resumedCursors = await handle.promptCursors
            XCTAssertEqual(resumedSummaries, ["sibling"])
            XCTAssertEqual(resumedCursors, expireCursor ? [nil, "next_sibling", "next_sibling", nil, "next_sibling"] : [nil, "next_sibling"])
            XCTAssertEqual(coordinator.presentation.promptIndexes[codex]?.scanned.map(\.recordID), ["prompt-2", "prompt-1"])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testDeferredPrefetchResumesWhenSiblingBootstrapFailsOrIsCancelled() async throws {
        for cancel in [false, true] {
            let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: .ssh)
            let route = try XCTUnwrap(coordinator.projectionRoutes[thread])
            let (host, _) = try await coordinator.nativeHost(source: route.source, context: binding)
            let sibling = AgentThreadID(hostID: thread.hostID, providerID: .claude, providerSessionID: "blocked")!
            coordinator.historicalRoutes[sibling] = .init(transcriptRef: "blocked", providerID: .claude,
                                                         binding: binding, source: route.source)
            host.threads[sibling] = "blocked"
            // A second open detail (another iPad window): a card's discovery
            // read would not hold optional work back.
            coordinator.ingestionOpenDetails.insert(sibling)
            await handle.hold("bootstrap", thread: "blocked")
            coordinator.projectHistoricalIfNeeded(sibling)
            let blocked = await waitForInitialPrefetch { await handle.heldCount("bootstrap") == 1 }
            XCTAssertTrue(blocked)
            coordinator.refreshVisibleTranscript(thread)
            let pending = await waitForInitialPrefetch { coordinator.initialPrefetchTasks[thread] != nil }
            XCTAssertTrue(pending)
            // Long enough for an undeferred prefetch to reach the host.
            try await Task.sleep(for: .milliseconds(300))
            let before = await handle.historyRequests
            XCTAssertEqual(before, 0)
            if cancel {
                let owner = try XCTUnwrap(coordinator.projectionTasks[sibling])
                owner.cancel()
                await owner.value
                try await handle.release("bootstrap")
            } else {
                try await handle.failHeld("bootstrap", code: "unavailable")
            }
            for count in 1...2 {
                let resumed = await waitForInitialPrefetch { await handle.historyRequests == count }
                XCTAssertTrue(resumed)
                try await handle.releaseHistory()
            }
            await coordinator.initialPrefetchTasks[thread]?.value
            XCTAssertEqual(coordinator.presentation.threadSnapshots[thread]?.messages.map(\.recordID), ["message-8", "message-9", "message-10"])
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    private func makeInitialPrefetchFixture(transport: AgentTransportKind, initialResolveFailures: Int? = nil,
                                            resolveFailure: (code: String, state: String, recovery: String) = ("sourceMissing", "failed", "manual"),
                                            seeks: Bool = true, prompts: Bool = false, provider: AgentProviderID = .claude,
                                            heartbeatSleep: (@Sendable (Duration) async throws -> Void)? = nil,
                                            coordinator existing: AgentCenterV2Coordinator? = nil) async throws
        -> (AgentCenterV2Coordinator, AgentThreadID, AgentTerminalBinding, AppleInitialPrefetchTestHandle) {
        let metadata = AppleAgentMetadataRepository(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-initial-prefetch-\(UUID()).json"))
        let coordinator = existing ?? AgentCenterV2Coordinator(metadata: metadata)
        if let heartbeatSleep { coordinator.heartbeatSleep = heartbeatSleep }
        if existing == nil {
            await coordinator.setExperimentEnabled(true)
            coordinator.setSurfaceDemand(true)
        }
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
            incarnation: AgentIncarnationToken("initial-prefetch")!, transport: transport, agentPID: 42, capabilities: [.observe, .send])
        let thread = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "initial-prefetch")!
        let handle = try AppleInitialPrefetchTestHandle(resolveFailures: initialResolveFailures ?? 0, resolveFailure: resolveFailure,
                                                       seeks: seeks, prompts: prompts)
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { request in try await handle.open(request) }) }, readCarrier: { binding })
        coordinator.sessionRoutes[binding.liveSessionID] = .init(hostID: thread.hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [] }, carrierGeneration: 4)
        // The thread's live route: a send's receipt needs it as well as the
        // transcript route (b916d2993), as on a terminal that runs the agent.
        coordinator.threadRoutes[thread] = .init(registrationID: source.registrationID,
            location: .init(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: "\(transport)",
                tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil),
            profile: provider == .codex ? .builtInCodexCLI : .builtInClaudeCode, binding: binding, sourceIdentity: "fixture")
        let route = AppleAgentProjectionRoute(transcriptRef: "fixture", providerID: provider, binding: binding, source: source)
        if initialResolveFailures == nil { coordinator.projectionRoutes[thread] = route }
        else { coordinator.initialProjectionRoutes[thread] = route }
        await coordinator.runtime.register(.init(id: thread, providerName: provider == .codex ? "Codex" : "Claude",
            availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        coordinator.presentation.selectedThreadID = thread
        coordinator.ingestionOpenDetails.insert(thread)
        let (host, _) = try await coordinator.nativeHost(source: source, context: binding)
        if initialResolveFailures == nil { host.threads[thread] = "thread" }
        return (coordinator, thread, binding, handle)
    }

    @MainActor
    func testHiddenFrontierFollowsTheLiveActionAndLocator() async throws {
        for replaceLocator in [false, true] {
            let (coordinator, thread, binding, relay) = try await makeInitialPrefetchFixture(transport: .sshTmux)
            await relay.hold("receipt.frontier")
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "delayed receipt", queueWhenWorking: false)!
            let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
            let prepare = Task { try await coordinator.prepareOutgoingReceipt(lease) }
            let waiting = await waitForInitialPrefetch { await relay.heldCount("receipt.frontier") == 1 }
            XCTAssertTrue(waiting)
            coordinator.setSurfaceDemand(false)
            if replaceLocator {
                let route = try XCTUnwrap(coordinator.projectionRoutes[thread])
                coordinator.projectionRoutes[thread] = .init(transcriptRef: "moved", providerID: .claude, binding: binding, source: route.source)
            }
            try await relay.release("receipt.frontier")
            try await prepare.value
            try await coordinator.runtime.markOutgoingDispatched(lease)
            await coordinator.runtime.releaseLease(lease, result: .verified)
            let outgoing = await coordinator.runtime.snapshot(for: thread)?.outgoingMessages
            XCTAssertEqual(outgoing?.first?.status, replaceLocator ? .sentUnconfirmed : .awaitingReceipt)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testSendAfterLocatorChangeUsesNewFrontierBeforeProjection() async throws {
        let (coordinator, thread, binding, relay) = try await makeLoadedReplacementFixture()
        let host = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: binding.liveSessionID, binding: binding)])
        let previous = try XCTUnwrap(host.handleLocators[thread])
        coordinator.threadRoutes[thread]?.lifecycleEvent = .init(version: 9, provider: "claude", event: "Stop", state: .idle,
            reason: "", timestampNanoseconds: 2, providerSessionID: thread.providerSessionID, turnID: "", notificationType: "",
            permissionMode: "", agentPID: binding.agentPID, transcriptRef: "/fixture/moved")
        coordinator.projectionRoutes.removeValue(forKey: thread)
        let reads = await relay.operations
        await relay.resolveTo("moved")
        let send = try XCTUnwrap(AgentTextSendRequest(threadID: thread, binding: binding, text: "after move", queueWhenWorking: false))
        let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: send)
        try await coordinator.prepareOutgoingReceipt(lease)
        let locators = await relay.resolvedLocators, handles = await relay.frontierHandles, after = await relay.operations
        XCTAssertEqual(locators.last, "/fixture/moved")
        XCTAssertEqual(handles, ["moved"])
        XCTAssertEqual(after, reads)
        XCTAssertEqual(host.threads[thread], "thread")
        XCTAssertEqual(host.handleLocators[thread], previous)
        try await coordinator.runtime.markOutgoingDispatched(lease)
        await coordinator.runtime.releaseLease(lease, result: .verified)
        let sent = await coordinator.runtime.snapshot(for: thread)?.outgoingMessages
        XCTAssertEqual(sent?.first?.status, .awaitingReceipt)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testNativeReceiptDoesNotWaitForProjectionAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let (coordinator, thread, binding, handle) = try await makeInitialPrefetchFixture(transport: transport)
            let gate = AppleSearchTestGate()
            let projection = Task { await gate.wait() }
            coordinator.projectionTasks[thread] = projection
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "send during initial indexing", queueWhenWorking: false)!
            let lease = try await coordinator.runtime.acquireLease(threadID: thread, action: .send, binding: binding, textRequest: request)
            try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(1)) {
                try await coordinator.prepareOutgoingReceipt(lease)
            }
            let operations = await handle.operations
            XCTAssertTrue(operations.isEmpty, "Receipt must not bootstrap or navigate any window")
            let window = await coordinator.runtime.ingestionWindowSnapshot(for: thread)
            XCTAssertNil(window, "A first Send needs no projected transcript")
            try await coordinator.runtime.markOutgoingDispatched(lease)
            await coordinator.runtime.releaseLease(lease, result: .verified)
            let sent = await coordinator.runtime.snapshot(for: thread)
            XCTAssertEqual(sent?.outgoingMessages?.first?.status, .awaitingReceipt)
            await gate.release()
            await projection.value
            coordinator.projectionTasks.removeValue(forKey: thread)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testSendUsesOneFreshInspectionPerWriteAcrossTransports() async throws {
        // These are deterministic delayed-carrier measurements, not VPS or
        // physical-device measurements. The legacy fixture adds the redundant
        // source inspection formerly performed by each write closure.
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            var latencies: [Int] = []
            for legacyDuplicate in [true, false] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-send-latency-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                let runtime = AgentCenterRuntime()
                let coordinator = AgentCenterV2Coordinator(runtime: runtime,
                    metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
                await coordinator.setExperimentEnabled(true)
                let tmux = transport == .sshTmux || transport == .moshTmux
                let hostID = UUID(), registrationID = UUID()
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("latency-fixture")!, transport: transport,
                    tmuxSession: tmux ? "rig" : nil, windowID: tmux ? "1" : nil, paneID: tmux ? "2" : nil,
                    agentPID: 42, capabilities: [.observe, .send])
                let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "latency-fixture")!
                let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: transport.rawValue,
                    tmuxSessionName: tmux ? "rig" : nil, windowID: tmux ? 1 : nil, windowName: tmux ? "rig" : nil,
                    paneID: tmux ? 2 : nil)
                var inspections = 0, inserted = false, writes = 0, keys = 0, directoryReads = 0
                var dispatchPreparations = 0, inspectionsBeforeDispatch = 0, dispatchRechecks = 0, writing = false
                var firstWriteAt: ContinuousClock.Instant?
                let delayedInspect: @MainActor (AgentLocation) async -> AgentProbeTarget? = { _ in
                    if dispatchPreparations == 0 { inspectionsBeforeDispatch += 1 }
                    if dispatchPreparations == 1, !writing { dispatchRechecks += 1 }
                    inspections += 1
                    try? await Task.sleep(for: .milliseconds(100))
                    let line = inserted ? "› hello" : "› "
                    return AgentProbeTarget(location: location, processNames: ["codex"], processIDs: [42],
                        visibleText: line + "\n\ngpt-5.4 default · /tmp", currentInputLine: line,
                        cursorRow: 0, cursorColumn: inserted ? 7 : 2, cursorVisible: true, bracketedPasteEnabled: true)
                }
                let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
                    discover: { .success([]) }, observe: { _ in nil }, inspect: delayedInspect,
                    send: { target, bytes in
                        writing = true
                        if legacyDuplicate { _ = await delayedInspect(target) }
                        XCTAssertEqual(dispatchPreparations, 1, "Receipt bookkeeping precedes the write")
                        firstWriteAt = .now; writes += 1; inserted = true
                        XCTAssertEqual(Data(bytes), AgentTextInsertion.bytes(provider: "codex", text: "hello", bracketedPasteEnabled: true))
                        return true
                    }, sendKey: { target, _ in
                        if legacyDuplicate { _ = await delayedInspect(target) }
                        keys += 1; return true
                    }, jump: { _ in },
                    validatedRemoteDirectories: { _ in directoryReads += 1; return ["/tmp"] },
                    supportsTmuxLaunch: { tmux }, launchAgent: { _ in throw AgentActionError.unavailable })
                let session = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture", source: source,
                    profiles: { [.builtInCodexCLI] }, carrierGeneration: 1)
                let thread = AppleAgentThreadRoute(registrationID: registrationID, location: location,
                    profile: .builtInCodexCLI, binding: binding, sourceIdentity: "fixture")
                coordinator.sessionRoutes[binding.liveSessionID] = session
                coordinator.threadRoutes[threadID] = thread
                let adapter = coordinator.makeTerminalAdapter(threadID: threadID, session: session, thread: thread)
                let request = AgentTextSendRequest(threadID: threadID, binding: binding, text: "hello", queueWhenWorking: false)!
                let requestedAt = ContinuousClock.now
                await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
                let hop = DispatchHop()
                try await adapter.sendText(request, beforeWrite: {
                    let started = ContinuousClock.now
                    await MainActor.run { dispatchPreparations += 1 }
                    hop.duration = started.duration(to: .now)
                })
                try await adapter.sendReturn(binding: binding)
                try await adapter.verifySubmission(threadID: threadID, binding: binding)
                XCTAssertEqual(inspectionsBeforeDispatch, 1, "Dispatch is marked once the composer is ready, not before the readiness wait")
                // A loaded machine can make the dispatch hop itself age the
                // composer proof (150 ms); only then is one recheck earned.
                XCTAssertLessThanOrEqual(dispatchRechecks, hop.duration >= .milliseconds(140) ? 1 : 0,
                                         "hop \(hop.duration) earned no fresh composer check")
                XCTAssertEqual(directoryReads, 0, "Optimistic send publication cannot issue unrelated launch suggestions")
                XCTAssertEqual(inspections, (legacyDuplicate ? 4 : 2) + dispatchRechecks, "Text and Enter each need one separate fresh inspection")
                XCTAssertEqual(writes, 1); XCTAssertEqual(keys, 1)
                let elapsed = requestedAt.duration(to: try XCTUnwrap(firstWriteAt)).components
                latencies.append(Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
                // Retiring the carrier must reject the retained adapter even
                // though its immediately preceding action was successful.
                coordinator.threadRoutes.removeValue(forKey: threadID)
                do { try await adapter.sendText(request); XCTFail("Retired carrier wrote text") }
                catch {
                    let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten, "a retired carrier is refused before any write")
                    XCTAssertEqual(refusal.error, .staleBinding)
                    XCTAssertEqual(refusal.attempts, 1, "a changed binding is final, not retried")
                }
                XCTAssertEqual(writes, 1)
                await coordinator.setExperimentEnabled(false)
            }
            NSLog("AGENT_SEND_LATENCY synthetic transport=%@ inspectDelayMs=100 legacyFirstWriteMs=%d currentFirstWriteMs=%d", transport.rawValue, latencies[0], latencies[1])
        }
    }

    /// G-02: a thread's Files open at the agent's cwd, which the launch
    /// refresh reads from its pane. A refresh asked for inside the refresh's
    /// throttle still runs once it may, though nothing publishes again.
    @MainActor
    func testALaunchDirectoryRefreshAskedForInsideTheThrottleStillRuns() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-directories-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let hostID = UUID(), registrationID = UUID()
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("directory-fixture")!, transport: .sshTmux,
            tmuxSession: "rig", windowID: "1", paneID: "2", agentPID: 42, capabilities: [.observe, .send, .tmux])
        let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "directory-fixture")!
        let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: "ssh+tmux",
            tmuxSessionName: "rig", windowID: 1, windowName: "rig", paneID: 2)
        var reads = 0
        let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            send: { _, _ in false }, jump: { _ in },
            validatedRemoteDirectories: { _ in reads += 1; return ["/srv/agent"] },
            supportsTmuxLaunch: { true }, launchAgent: { _ in throw AgentActionError.unavailable })
        coordinator.sessionRoutes[binding.liveSessionID] = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [.builtInCodexCLI] }, carrierGeneration: 1)
        // The first refresh finds no thread in the pane and starts the throttle.
        await coordinator.synchronizePresentation()
        coordinator.threadRoutes[threadID] = AppleAgentThreadRoute(registrationID: registrationID, location: location,
            profile: .builtInCodexCLI, binding: binding, sourceIdentity: "fixture")
        await coordinator.synchronizePresentation()
        XCTAssertEqual(reads, 0)
        XCTAssertNil(coordinator.presentation.threadFilesDirectories[threadID])
        let deadline = Date().addingTimeInterval(AgentCenterV2Coordinator.launchTargetsRefreshInterval + 5)
        while coordinator.presentation.threadFilesDirectories[threadID] == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(coordinator.presentation.threadFilesDirectories[threadID]?.path, "/srv/agent")
        XCTAssertEqual(reads, 1)
        await coordinator.setExperimentEnabled(false)
    }

    /// A directory probe still out when Agent Center is disabled publishes
    /// nothing once it returns, and the refresh it owed never runs.
    @MainActor
    func testALaunchDirectoryProbeOutAtDisablePublishesNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-directories-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let hostID = UUID(), registrationID = UUID()
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("directory-fixture")!, transport: .sshTmux,
            tmuxSession: "rig", windowID: "1", paneID: "2", agentPID: 42, capabilities: [.observe, .send, .tmux])
        let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "directory-fixture")!
        let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: "ssh+tmux",
            tmuxSessionName: "rig", windowID: 1, windowName: "rig", paneID: 2)
        final class HeldProbe { var release: CheckedContinuation<[String], Never>? }
        let held = HeldProbe()
        var reads = 0
        let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            send: { _, _ in false }, jump: { _ in },
            validatedRemoteDirectories: { _ in
                reads += 1
                return await withCheckedContinuation { held.release = $0 }
            },
            supportsTmuxLaunch: { true }, launchAgent: { _ in throw AgentActionError.unavailable })
        coordinator.sessionRoutes[binding.liveSessionID] = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [.builtInCodexCLI] }, carrierGeneration: 1)
        coordinator.threadRoutes[threadID] = AppleAgentThreadRoute(registrationID: registrationID, location: location,
            profile: .builtInCodexCLI, binding: binding, sourceIdentity: "fixture")
        let refresh = Task { await coordinator.synchronizePresentation() }
        let deadline = Date().addingTimeInterval(5)
        while held.release == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let probe = try XCTUnwrap(held.release, "the refresh probes the pane")
        // Asked for while the probe is out: owed for later.
        await coordinator.synchronizePresentation()
        await coordinator.setExperimentEnabled(false)
        probe.resume(returning: ["/srv/agent"])
        await refresh.value
        try await Task.sleep(for: .seconds(AgentCenterV2Coordinator.launchTargetsRefreshInterval + 0.5))
        XCTAssertNil(coordinator.presentation.threadFilesDirectories[threadID], "a probe returning after disable publishes nothing")
        XCTAssertEqual(coordinator.presentation.launchTargets, [])
        XCTAssertEqual(reads, 1, "the owed refresh died with the experiment")
    }

    @MainActor
    func testNativeInventoryResumesImmediatelyAfterForegroundAndSurfaceReturnAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-resume-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            coordinator.setSurfaceDemand(true)
            let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("inventory-recovery")!, transport: transport, capabilities: [.observe])
            let factory = AppleInventoryRecoveryTestFactory()
            let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
            coordinator.sessionRoutes[source.sessionID] = .init(hostID: UUID(), hostDisplayLabel: "fixture",
                source: source, profiles: { [] }, carrierGeneration: 4)
            coordinator.startInventory(sessionID: source.sessionID)
            try await waitForInventory(factory, count: 1, coordinator: coordinator)
            XCTAssertGreaterThan(coordinator.inventoryRetryAfter["\(source.sessionID.uuidString):native"] ?? .distantPast, Date())
            await coordinator.setApplicationActive(false)
            XCTAssertTrue(coordinator.inventoryRetryTasks.isEmpty)
            // Production updates notification policy immediately before the
            // lifecycle entry point; this must not hide the foreground edge.
            await coordinator.configureNotificationDelivery(enabled: false, applicationActive: true)
            await coordinator.setApplicationActive(true)
            try await waitForInventory(factory, count: 2, coordinator: coordinator)
            coordinator.setSurfaceDemand(false)
            await factory.catalog.add("created-while-hidden")
            coordinator.setSurfaceDemand(true)
            let refreshed = await waitForInitialPrefetch { await factory.inventoryRequests == 3 && coordinator.inventoryTasks.isEmpty }
            XCTAssertTrue(refreshed)
            let passes = await factory.inventoryRequests
            XCTAssertEqual(passes, 3)
            let card = try XCTUnwrap(coordinator.historicalRoutes.keys.first { $0.providerSessionID == "created-while-hidden" })
            let key = AppleAgentIngestionHostKey(sessionID: source.sessionID)
            let oldPeer = try XCTUnwrap(coordinator.ingestionHosts[key]?.connection)
            coordinator.ingestionVisibleCards.insert(card)
            coordinator.setSurfaceDemand(false)
            await oldPeer.close()
            coordinator.setSurfaceDemand(true)
            let restored = await waitForInitialPrefetch {
                coordinator.ingestionHosts[key]?.interests[card] == false && coordinator.inventoryTasks.isEmpty
            }
            XCTAssertTrue(restored)
            XCTAssertFalse(coordinator.ingestionHosts[key]?.connection === oldPeer)
            let restoredPasses = await factory.inventoryRequests
            XCTAssertEqual(restoredPasses, 4)
            await coordinator.setExperimentEnabled(false)
            XCTAssertTrue(coordinator.inventoryRetryTasks.isEmpty)
        }
    }

    // Every hook of a working agent asked for another pass, so the host's whole
    // catalog was walked and resent every 10 s while any agent worked.
    @MainActor
    func testOnlyAConversationTheInventoryHasNotListedAsksForAnotherPass() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-trigger-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.setSurfaceDemand(true)
        let sessionID = UUID(), hostID = UUID()
        let carrier = AgentTerminalBinding(liveSessionID: sessionID, carrierGeneration: 4,
            incarnation: AgentIncarnationToken("inventory-trigger")!, transport: .ssh, capabilities: [.observe])
        let location = AgentLocation(sessionID: sessionID, hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
        let target = AgentProbeTarget(location: location, processNames: ["codex"], processIDs: [42],
            visibleText: "completed", lifecycleEvent: nil, bracketedPasteEnabled: false)
        let factory = AppleInventoryRecoveryTestFactory()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: sessionID,
            discover: { .success([target]) }, observe: { _ in nil }, inspect: { _ in target },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        coordinator.registerSessionSource(source, hostID: hostID, profiles: { [.builtInCodexCLI] })
        let key = "\(sessionID.uuidString):native"
        func lifecycle(_ turn: String, _ timestamp: UInt64, session: String = "session", event: String = "Stop",
                       state: Tessera.AgentStatus = .idle) -> AgentLifecycleEvent {
            .init(version: 9, provider: "codex", event: event, state: state, reason: "turn-stopped",
                timestampNanoseconds: timestamp, providerSessionID: session, turnID: turn, notificationType: "",
                permissionMode: "", agentPID: 42,
                transcriptRef: Data(session.utf8).base64EncodedString().replacingOccurrences(of: "=", with: ""))
        }
        func settle(requests: Int, _ step: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                if await factory.inventoryRequests >= requests, coordinator.inventoryTasks.isEmpty,
                   coordinator.sessionRefreshIsIdle(sessionID) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(300))
            let sent = await factory.inventoryRequests
            XCTAssertEqual(sent, requests, step)
        }
        // Registration lists the host once.
        try await settle(requests: 1, "registration")
        // A conversation the inventory has not listed may be a new transcript.
        let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "session")!
        coordinator.inventoryRetryAfter[key] = .distantPast
        coordinator.scheduleSessionRefresh(sessionID: sessionID, lifecycle: lifecycle("first", 100))
        try await settle(requests: 2, "unlisted conversation")
        XCTAssertNotNil(coordinator.threadRoutes[threadID])
        // Once listed, its hooks ask for nothing.
        coordinator.historicalRoutes[threadID] = AppleAgentProjectionRoute(transcriptRef: "c2Vzc2lvbg",
            providerID: .codex, binding: carrier, source: source)
        coordinator.inventoryRetryAfter[key] = .distantPast
        coordinator.scheduleSessionRefresh(sessionID: sessionID, lifecycle: lifecycle("second", 200))
        try await settle(requests: 2, "listed conversation")
        XCTAssertNil(coordinator.inventoryRetryTasks[sessionID])
        // `/clear` retires the live conversation, which the bind unlisted:
        // only a pass lists it as history. Its successor is listed already.
        await factory.catalog.add("session")
        let successor = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "successor")!
        coordinator.historicalRoutes[successor] = AppleAgentProjectionRoute(transcriptRef: "c3VjY2Vzc29y",
            providerID: .codex, binding: carrier, source: source)
        coordinator.inventoryRetryAfter[key] = .distantPast
        coordinator.scheduleSessionRefresh(sessionID: sessionID,
            lifecycle: lifecycle("end", 300, event: "SessionEnd", state: .unavailable))
        try await settle(requests: 2, "ended conversation")
        coordinator.scheduleSessionRefresh(sessionID: sessionID,
            lifecycle: lifecycle("start", 301, session: "successor", event: "SessionStart"))
        try await settle(requests: 3, "replaced conversation")
        XCTAssertNil(coordinator.threadRoutes[threadID])
        XCTAssertNotNil(coordinator.threadRoutes[successor])
        XCTAssertEqual(coordinator.historicalRoutes[threadID]?.transcriptRef, "L2ZpeHR1cmUvc2Vzc2lvbg",
                       "the retired conversation is listed as readable history")
        // Within a pass's interval a request waits for it, once.
        coordinator.inventoryRetryAfter[key] = Date().addingTimeInterval(2)
        coordinator.scheduleSessionRefresh(sessionID: sessionID,
            lifecycle: lifecycle("start", 400, session: "fresh", event: "SessionStart"))
        let waitingBy = ContinuousClock.now.advanced(by: .seconds(2))
        while coordinator.inventoryRetryTasks[sessionID] == nil, ContinuousClock.now < waitingBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(coordinator.inventoryRetryTasks[sessionID])
        let early = await factory.inventoryRequests
        XCTAssertEqual(early, 3, "inside the interval")
        try await settle(requests: 4, "after the interval")
        // A request while a pass runs may come after the pass listed past
        // it, so one more pass follows.
        await factory.catalog.hold()
        coordinator.inventoryRetryAfter[key] = .distantPast
        coordinator.scheduleSessionRefresh(sessionID: sessionID,
            lifecycle: lifecycle("start", 500, session: "held", event: "SessionStart"))
        let parkedBy = ContinuousClock.now.advanced(by: .seconds(5))
        while await !factory.catalog.isParked, ContinuousClock.now < parkedBy { try await Task.sleep(for: .milliseconds(10)) }
        let parked = await factory.catalog.isParked
        XCTAssertTrue(parked, "a pass is running")
        coordinator.scheduleSessionRefresh(sessionID: sessionID,
            lifecycle: lifecycle("start", 501, session: "late", event: "SessionStart"))
        // Every ask the hook makes lands while the pass is parked.
        let askedBy = ContinuousClock.now.advanced(by: .seconds(5))
        while !coordinator.inventoryRerunRequests.contains(sessionID) || !coordinator.sessionRefreshIsIdle(sessionID),
              ContinuousClock.now < askedBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coordinator.inventoryRerunRequests.contains(sessionID))
        XCTAssertTrue(coordinator.sessionRefreshIsIdle(sessionID))
        let duringPass = await factory.inventoryRequests
        XCTAssertEqual(duringPass, 5, "the parked pass is the only one")
        coordinator.inventoryRetryAfter[key] = .distantPast
        await factory.catalog.release()
        try await settle(requests: 6, "a request during a pass")
        await coordinator.setExperimentEnabled(false)
    }

    // A hook Core cannot take (here an event it does not know) leaves its
    // conversation unlisted and repeats with every tool call, each asking for
    // a pass. It asks once, and once more at its first Stop.
    @MainActor
    func testAnUnlistedConversationAsksAtItsFirstHookAndItsFirstStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-ask-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.setSurfaceDemand(true)
        let sessionID = UUID()
        let carrier = AgentTerminalBinding(liveSessionID: sessionID, carrierGeneration: 4,
            incarnation: AgentIncarnationToken("inventory-ask")!, transport: .ssh, capabilities: [.observe])
        let location = AgentLocation(sessionID: sessionID, hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
        let target = AgentProbeTarget(location: location, processNames: ["codex"], processIDs: [42],
            visibleText: "completed", lifecycleEvent: nil, bracketedPasteEnabled: false)
        let factory = AppleInventoryRecoveryTestFactory()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: sessionID,
            discover: { .success([target]) }, observe: { _ in nil }, inspect: { _ in target },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        let hostID = UUID()
        coordinator.registerSessionSource(source, hostID: hostID, profiles: { [.builtInCodexCLI] })
        let key = "\(sessionID.uuidString):native"
        func settle(requests: Int, _ step: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                if await factory.inventoryRequests >= requests, coordinator.inventoryTasks.isEmpty,
                   coordinator.sessionRefreshIsIdle(sessionID) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(300))
            let sent = await factory.inventoryRequests
            XCTAssertEqual(sent, requests, step)
        }
        try await settle(requests: 1, "registration")
        // A conversation listed as history asks for nothing; any end of its
        // first turn asks once more.
        let listed = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "listed")!
        coordinator.historicalRoutes[listed] = AppleAgentProjectionRoute(transcriptRef: "bGlzdGVk",
            providerID: .codex, binding: carrier, source: source)
        // A second conversation bound on this pane would retire the first,
        // which asks too: one conversation binds, last.
        let steps = [("quiet", "FixtureEvent", 2), ("quiet", "FixtureEvent", 2), ("listed", "FixtureEvent", 2),
                     ("quiet", "StopFailure", 3), ("quiet", "Stop", 3)]
        for (index, (session, event, passes)) in steps.enumerated() {
            coordinator.inventoryRetryAfter[key] = .distantPast
            coordinator.scheduleSessionRefresh(sessionID: sessionID, lifecycle: .init(version: 9, provider: "codex",
                event: event, state: .idle, reason: "", timestampNanoseconds: 100 + UInt64(index),
                providerSessionID: session, turnID: "turn-\(index)", notificationType: "", permissionMode: "", agentPID: 42,
                transcriptRef: Data(session.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")))
            try await settle(requests: passes, "\(session) \(event) \(index)")
        }
        await coordinator.setExperimentEnabled(false)
    }

    // The host skips a transcript still being written and says so. A pass
    // that ended there asked nothing more, so the conversation stayed
    // missing until an agent on the host hooked. One the host can never read
    // while its agent keeps writing ends every pass incomplete: one retry.
    @MainActor
    func testAnIncompleteInventoryListsOnceMore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-incomplete-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.setSurfaceDemand(true)
        let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
            incarnation: AgentIncarnationToken("inventory-incomplete")!, transport: .ssh, capabilities: [.observe])
        let factory = AppleInventoryRecoveryTestFactory()
        await factory.catalog.add("session")
        await factory.catalog.reportIncomplete(100)
        await factory.catalog.hold()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        coordinator.registerSessionSource(source, hostID: UUID(), profiles: { [.builtInCodexCLI] })
        let parkedBy = ContinuousClock.now.advanced(by: .seconds(5))
        while await !factory.catalog.isParked, ContinuousClock.now < parkedBy { try await Task.sleep(for: .milliseconds(10)) }
        let parked = await factory.catalog.isParked
        XCTAssertTrue(parked, "the first pass is running")
        // The retry keeps a pass's interval; shorten it to the test's.
        coordinator.inventoryRetryAfter["\(carrier.liveSessionID.uuidString):native"] = Date().addingTimeInterval(0.3)
        await factory.catalog.release()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await factory.inventoryRequests < 2 || !coordinator.inventoryTasks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(500))
        let passes = await factory.inventoryRequests
        XCTAssertEqual(passes, 2, "one more pass, and a complete one asks nothing")
        XCTAssertNil(coordinator.inventoryRetryTasks[carrier.liveSessionID])
        await coordinator.setExperimentEnabled(false)
    }

    // A session ID no thread can carry (a control character in a file name),
    // or a second row for one thread, failed the whole page: nothing past it
    // was listed, and the pass retried every interval for good.
    @MainActor
    func testAnInventoryRowNoThreadCanCarryListsTheRest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.setSurfaceDemand(true)
        let hostID = UUID()
        let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
            incarnation: AgentIncarnationToken("inventory-invalid")!, transport: .ssh, capabilities: [.observe])
        let factory = AppleInventoryRecoveryTestFactory()
        for session in ["before", "bad\u{7}", " before", "after"] { await factory.catalog.add(session) }
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        coordinator.registerSessionSource(source, hostID: hostID, profiles: { [.builtInCodexCLI] })
        let after = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "after")!
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while coordinator.historicalRoutes[after] == nil || !coordinator.inventoryTasks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(coordinator.historicalRoutes[AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "before")!])
        XCTAssertNotNil(coordinator.historicalRoutes[after], "the row past it is listed")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(coordinator.inventoryRetryTasks[carrier.liveSessionID], "the pass completed")
        let passes = await factory.inventoryRequests
        XCTAssertEqual(passes, 1)
        await coordinator.setExperimentEnabled(false)
    }

    // Any one session's pass lists its whole host. Opening the surface ran
    // one for every session on it. A session that never finished a pass
    // still runs its own, which proves its Tier-C providers, and a lister
    // whose carrier dropped hands the host to a session that works.
    @MainActor
    func testOpeningTheSurfaceListsEachHostOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-surface-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        let hostID = UUID()
        var factories: [AppleInventoryRecoveryTestFactory] = []
        var sessionIDs: [UUID] = []
        for _ in 0..<2 {
            let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("inventory-surface")!, transport: .ssh, capabilities: [.observe])
            let factory = AppleInventoryRecoveryTestFactory()
            let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
            coordinator.registerSessionSource(source, hostID: hostID, profiles: { [.builtInCodexCLI] })
            factories.append(factory)
            sessionIDs.append(carrier.liveSessionID)
        }
        func passes() async -> Int {
            var count = 0
            for factory in factories { count += await factory.inventoryRequests }
            return count
        }
        func settle(_ expected: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while await passes() < expected || !coordinator.inventoryTasks.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        func reopen() {
            coordinator.setSurfaceDemand(false)
            coordinator.setSurfaceDemand(true)
        }
        // Registered with the surface closed: each runs its first pass.
        coordinator.setSurfaceDemand(true)
        try await settle(2)
        let first = await passes()
        XCTAssertEqual(first, 2, "each session's first pass")
        reopen()
        try await settle(3)
        let opened = await passes()
        XCTAssertEqual(opened, 3, "one session lists the host")
        let lister = sessionIDs.sorted { $0.uuidString < $1.uuidString }[0]
        let listerIndex = sessionIDs.firstIndex(of: lister)!, otherIndex = 1 - listerIndex
        await factories[listerIndex].catalog.fail(1)
        reopen()
        try await settle(4)
        XCTAssertEqual(coordinator.nativeInventoryWorked[lister], false, "the lister's pass failed")
        let listerPasses = await factories[listerIndex].inventoryRequests
        let otherPasses = await factories[otherIndex].inventoryRequests
        reopen()
        try await settle(5)
        let listerAfter = await factories[listerIndex].inventoryRequests
        let otherAfter = await factories[otherIndex].inventoryRequests
        XCTAssertEqual(listerAfter, listerPasses, "a failing session is not the lister")
        XCTAssertEqual(otherAfter, otherPasses + 1, "the session that works lists the host")
        await coordinator.setExperimentEnabled(false)
    }

    // A closed tab's listings read through it. Every other tab on the host
    // listed the whole host again; one is enough.
    @MainActor
    func testClosingASessionListsItsHostAgainThroughOneOtherSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-unregister-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.setSurfaceDemand(true)
        let hostID = UUID()
        var sessions: [(source: AgentSessionSource, factory: AppleInventoryRecoveryTestFactory)] = []
        for _ in 0..<3 {
            let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("inventory-unregister")!, transport: .ssh, capabilities: [.observe])
            let factory = AppleInventoryRecoveryTestFactory()
            let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
            coordinator.registerSessionSource(source, hostID: hostID, profiles: { [.builtInCodexCLI] })
            sessions.append((source, factory))
        }
        func passes() async -> Int {
            var count = 0
            for session in sessions.dropFirst() { count += await session.factory.inventoryRequests }
            return count
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await passes() < 2 || !coordinator.inventoryTasks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let registered = await passes()
        XCTAssertEqual(registered, 2, "each registration lists the host")
        // The first of the rest has a dropped carrier: its last pass failed.
        let rest = sessions.dropFirst().sorted { $0.source.sessionID.uuidString < $1.source.sessionID.uuidString }
        coordinator.nativeInventoryWorked[rest[0].source.sessionID] = false
        let failingBefore = await rest[0].factory.inventoryRequests
        coordinator.inventoryRetryAfter.removeAll()
        coordinator.unregisterSessionSource(sessionID: sessions[0].source.sessionID,
            registrationID: sessions[0].source.registrationID)
        let relisted = ContinuousClock.now.advanced(by: .seconds(5))
        while await passes() < 3 || !coordinator.inventoryTasks.isEmpty, ContinuousClock.now < relisted {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(500))
        let after = await passes()
        XCTAssertEqual(after, 3, "one other session lists the host again")
        let failingAfter = await rest[0].factory.inventoryRequests
        XCTAssertEqual(failingAfter, failingBefore, "a session whose pass works lists it")
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testQuietFailedInventoryRetriesWithoutTerminalOutputAndCancelsOnBackground() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let carrier = makeBinding()
        let factory = AppleInventoryRecoveryTestFactory(failures: 1)
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: UUID(), hostDisplayLabel: "fixture",
            source: source, profiles: { [] }, carrierGeneration: 4)
        coordinator.startInventory(sessionID: source.sessionID)
        for _ in 0..<200 {
            if coordinator.inventoryRetryTasks[source.sessionID] != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(coordinator.inventoryRetryTasks[source.sessionID], "failed inventory needs its own retry even when discovery finds no running agent")
        try await waitForInventory(factory, count: 2, coordinator: coordinator, timeout: .seconds(12))
        XCTAssertNil(coordinator.inventoryRetryTasks[source.sessionID], "a successful quiet inventory must not poll indefinitely")
        // A suppressed request owns a scheduled retry, never a silent return.
        coordinator.startInventory(sessionID: source.sessionID)
        XCTAssertNotNil(coordinator.inventoryRetryTasks[source.sessionID])
        await coordinator.setApplicationActive(false)
        XCTAssertTrue(coordinator.inventoryRetryTasks.isEmpty)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testIngestionOpeningDeadlineAndCancellationCloseLateHandles() async throws {
        for cancel in [false, true] {
            let gate = AppleSearchTestGate()
            let handle = try AppleWindowTestHandle()
            let binding = makeBinding()
            let started = ContinuousClock.now
            let opening = Task {
                try await AppleAgentIngestionConnection.open(factory: .init { _ in
                    await gate.wait() // deliberately ignores cancellation
                    return handle
                }, binding: binding, openingDeadline: cancel ? .seconds(10) : .milliseconds(30))
            }
            for _ in 0..<100 {
                if await gate.isWaiting { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            if cancel { opening.cancel() }
            do { _ = try await opening.value; XCTFail("stalled opening unexpectedly completed") }
            catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? AgentIngestionError, .remote("deadlineExceeded")) }
            }
            XCTAssertLessThan(started.duration(to: .now), .seconds(2))
            await gate.release()
            for _ in 0..<100 {
                if await handle.isClosed { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let closed = await handle.isClosed
            XCTAssertTrue(closed, "a factory that returns after ownership ends must not leak its SSH exec")
        }
    }

    /// Polls for up to two seconds.
    @MainActor
    private func pollUntil(_ condition: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @MainActor
    func testSearchRowsShowAsTheHostFindsThemAndANewQueryClearsThem() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-progressive-search-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let carrier = makeBinding()
        let gate = AppleSearchTestGate()
        let handle = try AppleWindowTestHandle(search: true, searchSecondReplyGate: gate)
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { _ in handle }) }, readCarrier: { carrier })
        let hostID = UUID()
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [] }, carrierGeneration: 4)
        let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "progressive")!
        await coordinator.register(summary: .init(id: thread, providerName: "Claude",
            availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)), binding: nil)
        let (host, _) = try await coordinator.nativeHost(source: source)
        host.threads[thread] = "t1"
        coordinator.historicalRoutes[thread] = .init(transcriptRef: "/fixture/session.jsonl", providerID: .claude,
            binding: carrier, source: source)
        let presentation = coordinator.presentation

        coordinator.scheduleSearch(query: "needle")
        XCTAssertTrue(presentation.isSearching)
        let interim = await pollUntil { presentation.searchSnapshot.results.map(\.recordID) == ["jsonl:1:2:0"] }
        XCTAssertTrue(interim, "the first reply's row shows while the host reads on")
        XCTAssertTrue(presentation.isSearching, "the spinner stays until the search ends")
        // The host writes the first reply and then waits at the gate, on its
        // own actor: the row can show before it has got there.
        let held = await pollUntil { await gate.isWaiting }
        XCTAssertTrue(held, "precondition: the second reply is still held")
        await gate.release()
        let ended = await pollUntil { !presentation.isSearching }
        XCTAssertTrue(ended)
        XCTAssertEqual(presentation.searchSnapshot.results.map(\.recordID), ["jsonl:1:2:0", "jsonl:1:2:9"],
                       "the end keeps the shown row first")
        XCTAssertEqual(presentation.searchSnapshot.results.map(\.excerpt), ["first needle", "second needle"])

        // The same query again keeps its rows while it runs.
        coordinator.scheduleSearch(query: "needle ")
        let rerunHeld = await pollUntil { await gate.isWaiting }
        XCTAssertTrue(rerunHeld)
        XCTAssertEqual(presentation.searchSnapshot.results.count, 2, "a rerun never blanks what it showed")
        await gate.release()
        _ = await pollUntil { !presentation.isSearching }

        // A new query shows none of the last one's rows, even before hosts answer.
        coordinator.scheduleSearch(query: "zzz-unmatched")
        let cleared = await pollUntil { presentation.searchSnapshot.results.isEmpty }
        XCTAssertTrue(cleared, "a new query replaces the last one's rows at once")
        XCTAssertTrue(presentation.isSearching)
        let newHeld = await pollUntil { await gate.isWaiting }
        XCTAssertTrue(newHeld)
        await gate.release()
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testRetiredIngestionHostCannotPublishBootstrapAfterDelayedAcknowledgment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-ack-owner-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let carrier = makeBinding()
        let gate = AppleSearchTestGate()
        let handle = try AppleWindowTestHandle(windowAckGate: gate, autoBootstrap: true)
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { _ in handle }) }, readCarrier: { carrier })
        let hostID = UUID()
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [] }, carrierGeneration: 4)
        let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "delayed-ack")!
        await coordinator.register(summary: .init(id: thread, providerName: "Claude",
            availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: true)), binding: nil)
        let (host, _) = try await coordinator.nativeHost(source: source)
        host.threads[thread] = "thread"
        coordinator.historicalRoutes[thread] = .init(transcriptRef: "/fixture/session.jsonl", providerID: .claude,
            binding: carrier, source: source)
        coordinator.projectHistoricalIfNeeded(thread)
        for _ in 0..<200 {
            if await gate.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await gate.isWaiting
        XCTAssertTrue(waiting, "bootstrap must reach its wire acknowledgment")
        // Helper replacement retires the pooled host while SSH write
        // completion is delayed; this task itself may not yet be cancelled.
        coordinator.closeIngestionHosts()
        await gate.release()
        await coordinator.projectionTasks[thread]?.value
        XCTAssertNil(coordinator.projectionRoutes[thread], "old helper completion must not become the new read route")
        XCTAssertFalse(host.bootstrapped.contains(thread))
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testNativeContextPressureReclaimsRetiredIncarnationsAndPreservesReferencedScopes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-context-pressure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let original = makeBinding()
        func context(_ pid: Int?) -> AgentTerminalBinding {
            .init(liveSessionID: original.liveSessionID, carrierGeneration: 4,
                  incarnation: AgentIncarnationToken("context-\(pid ?? 0)")!, transport: .ssh,
                  agentPID: pid, capabilities: [.observe])
        }
        let carrier = context(nil)
        let factory = AppleContextTestFactory()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        let hostID = UUID()
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
            source: source, profiles: { [] }, carrierGeneration: 4)
        let (host, connection) = try await coordinator.nativeHost(source: source)
        for pid in 2...128 {
            let key = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: context(pid))
            coordinator.ingestionHosts[key] = host
            coordinator.ingestionScopes[key] = "0000000000000001"
        }
        let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "retained")!
        coordinator.projectionRoutes[thread] = .init(transcriptRef: "/fixture/retained.jsonl", providerID: .claude,
            binding: context(2), source: source)
        let replacement = try await coordinator.nativeHost(source: source, context: context(300))
        XCTAssertFalse(replacement.0 === host)
        XCTAssertNotNil(coordinator.ingestionScopes[AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: context(2))])
        XCTAssertNil(coordinator.ingestionScopes[AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: context(3))])
        XCTAssertFalse(connection.isClosed, "retiring an alias must not close its retained sibling scope")
        XCTAssertLessThan(coordinator.ingestionHosts.count, 128)
        coordinator.unregisterSessionSource(sessionID: source.sessionID, registrationID: source.registrationID)
        XCTAssertTrue(coordinator.ingestionScopes.isEmpty)
        coordinator.ingestionScopes[AppleAgentIngestionHostKey(sessionID: source.sessionID)] = "0000000000000001"
        await coordinator.setExperimentEnabled(false)
        XCTAssertTrue(coordinator.ingestionScopes.isEmpty)
    }

    @MainActor
    private func waitForInventory(_ factory: AppleInventoryRecoveryTestFactory, count: Int,
                                  coordinator: AgentCenterV2Coordinator, timeout: Duration = .seconds(2)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await factory.attempts >= count, coordinator.inventoryTasks.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let attempts = await factory.attempts
        XCTAssertEqual(attempts, count)
        XCTAssertTrue(coordinator.inventoryTasks.isEmpty)
        let delivered = await factory.inventoryDelivered
        XCTAssertTrue(delivered, "quiet source must complete an inventory without terminal output")
    }

    @MainActor
    func testDeferredAnswerRetriesBusyCapturesAndShowsTheQuestionAcrossTransports() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("deferred-answer")!, transport: transport,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .promptAnswer])
            let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "deferred")!
            let deferred = AgentPromptObservationResult(signature: "1 waiting", options: [], kind: .deferred,
                identity: "waiting", isBlocking: false, controls: [.init(kind: .open, label: "Answer")], pendingCount: 1)!
            let question = AgentPromptObservationResult(signature: "Which database?", options: [
                .init(id: "1", label: "Postgres", responseMacro: "1", isDefault: true)!,
                .init(id: "2", label: "SQLite", responseMacro: "2", isDefault: false)!
            ], kind: .question, identity: "database", question: "Which database?")!
            var captures = 0, written: [String] = [], lastKind: AgentPromptKind?
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    captures += 1
                    if captures <= 2 { throw AppleAgentInspectionUnavailable.capture }
                    let screen = written.isEmpty ? deferred : question
                    lastKind = screen.kind
                    return .init(observation: .init(binding: binding, liveTail: "Question"), promptScreen: screen)
                }, sendText: { data, purpose, target, inspection in
                    XCTAssertEqual(purpose, .promptAnswer)
                    XCTAssertEqual(target, binding)
                    XCTAssertEqual(inspection.promptScreen, deferred)
                    written.append(String(decoding: data, as: UTF8.self))
                    return true
                }, sendKey: { _, _, _ in false }, verifySubmission: { _, _, _ in false }, openExactBinding: { _ in .staleBinding }))
            let request = AgentPromptAnswerRequest(threadID: thread, binding: binding,
                actionToken: AgentPromptGrammar.actionToken(for: deferred.signature), expectedSignature: deferred.signature,
                optionID: "open", control: .open)!
            try await adapter.answer(request, freshObservation: .init(binding: binding, liveTail: "Question"))
            XCTAssertEqual(written, ["\u{1b}[1;2D"], transport.rawValue)
            XCTAssertEqual(captures, 4, transport.rawValue)
            XCTAssertEqual(lastKind, .question)
        }
    }

    @MainActor
    func testPlannerAnswersUseExactBytesAndFreshScreens() async throws {
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("planner-answer")!, transport: .sshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42,
            capabilities: [.observe, .promptAnswer])
        let claude = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "ask")!
        let codex = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "async")!
        let choices = [
            AgentPromptMacroOption(id: "1", label: "Postgres", responseMacro: "1", isDefault: true)!,
            AgentPromptMacroOption(id: "2", label: "SQLite", responseMacro: "2", isDefault: false)!,
            AgentPromptMacroOption(id: "4", label: "Type something.", responseMacro: "4", isDefault: false,
                role: .freeform, acceptsText: true)!
        ]
        func question(entry: AgentPromptEntry? = nil) -> AgentPromptObservationResult {
            AgentPromptObservationResult(signature: "Which database?", options: choices, kind: .question,
                identity: "database", question: "Which database?", entry: entry, textFocus: .optionKey)!
        }
        func adapter(screen: @escaping (Int) -> AgentPromptObservationResult?,
                     writes: @escaping (String) -> Void, count: @escaping () -> Int) -> AppleAgentTerminalAdapter {
            AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    let prompt = screen(count())
                    return .init(observation: .init(binding: binding, liveTail: prompt == nil ? "› " : "Question"),
                        promptScreen: prompt)
                },
                sendText: { data, purpose, _, _ in
                    XCTAssertEqual(purpose, .promptAnswer)
                    writes(String(decoding: data, as: UTF8.self))
                    return true
                },
                sendKey: { _, _, _ in false }, verifySubmission: { _, _, _ in false },
                openExactBinding: { _ in .staleBinding }))
        }
        let fresh = AgentTerminalObservation(binding: binding, liveTail: "Question")

        do {
            var written: [String] = []
            let terminal = adapter(screen: { $0 == 0 ? question() : nil },
                writes: { written.append($0) }, count: { written.count })
            let request = AgentPromptAnswerRequest(threadID: claude, binding: binding,
                actionToken: AgentPromptGrammar.actionToken(for: "Which database?"),
                expectedSignature: "Which database?", optionID: "2")!
            try await terminal.answer(request, freshObservation: fresh)
            XCTAssertEqual(written, ["2"])
        }
        do {
            var written: [String] = []
            let terminal = adapter(screen: { step in
                switch step {
                case 0: question()
                case 1: question(entry: .init(optionID: "4", text: ""))
                case 2: question(entry: .init(optionID: "4", text: "abc"))
                default: nil
                }
            }, writes: { written.append($0) }, count: { written.count })
            let request = AgentPromptAnswerRequest(threadID: claude, binding: binding,
                actionToken: AgentPromptGrammar.actionToken(for: "Which database?"),
                expectedSignature: "Which database?", optionID: "4", text: "abc")!
            try await terminal.answer(request, freshObservation: fresh)
            XCTAssertEqual(written, ["4", "abc", "\r"])
        }
        do {
            var written: [String] = []
            let deferred = AgentPromptObservationResult(signature: "2 waiting", options: [], kind: .deferred,
                identity: "waiting", isBlocking: false, controls: [.init(kind: .open, label: "Answer")],
                pendingCount: 2)!
            let terminal = adapter(screen: { $0 == 0 ? deferred : nil },
                writes: { written.append($0) }, count: { written.count })
            let request = AgentPromptAnswerRequest(threadID: codex, binding: binding,
                actionToken: AgentPromptGrammar.actionToken(for: deferred.signature),
                expectedSignature: deferred.signature, optionID: "open", control: .open)!
            try await terminal.answer(request, freshObservation: fresh)
            XCTAssertEqual(written, ["\u{1b}[1;2D"])
        }
        do {
            var written: [String] = []
            let terminal = adapter(screen: { _ in question() },
                writes: { written.append($0) }, count: { written.count })
            let request = AgentPromptAnswerRequest(threadID: claude, binding: binding,
                actionToken: AgentPromptGrammar.actionToken(for: "old prompt"),
                expectedSignature: "Which database?", optionID: "2")!
            do { try await terminal.answer(request, freshObservation: fresh); XCTFail("accepted stale token") }
            catch { XCTAssertEqual(error as? AgentActionError, .stalePrompt) }
            XCTAssertTrue(written.isEmpty)
        }
        do {
            var written: [String] = []
            let terminal = adapter(screen: { _ in question(entry: .init(optionID: "4", text: "occupied")) },
                writes: { written.append($0) }, count: { written.count })
            let request = AgentPromptAnswerRequest(threadID: claude, binding: binding,
                actionToken: AgentPromptGrammar.actionToken(for: "Which database?"),
                expectedSignature: "Which database?", optionID: "4", text: "abc")!
            do { try await terminal.answer(request, freshObservation: fresh); XCTFail("typed into occupied field") }
            catch { XCTAssertEqual(error as? AgentActionError, .terminalDraft) }
            XCTAssertTrue(written.isEmpty)
        }
    }

    func testPromptCaptureKeepsBottomWholeUTF8Rows() {
        let rows = Array(repeating: "界" + String(repeating: "x", count: 1000), count: 20).joined(separator: "\n")
        let clipped = AppleAgentPromptCapture.bottomWholeRows(rows)
        XCTAssertEqual(clipped, Array(repeating: "界" + String(repeating: "x", count: 1000), count: 16).joined(separator: "\n"))
        XCTAssertLessThanOrEqual(clipped.utf8.count, 16_384)
        XCTAssertEqual(AppleAgentPromptCapture.utf8Prefix("ééé", limit: 5), "éé")
        // A tmux capture keeps its styles (`-e -N`); the bound counts cells.
        let cells = (1...40).map { "  \($0). " + String(repeating: "option", count: 12) }
        let styled = cells.map { $0.map { "\u{1B}[38;5;246m\($0)" }.joined() + "\u{1B}[39m" }.joined(separator: "\n")
        XCTAssertGreaterThan(styled.utf8.count, 16_384)
        XCTAssertEqual(AppleAgentPromptCapture.bottomWholeRows(styled), cells.joined(separator: "\n"))

        // A local grid brings its own styled text; a tmux capture's is its text.
        let location = AgentLocation(sessionID: UUID(), hostName: "rig", transportLabel: "SSH", tmuxSessionName: nil,
                                     windowID: nil, windowName: nil, paneID: nil)
        let grid = "← \u{1B}[0;48;5;153m ☐ Database \u{1B}[0m ☐ Features  ✔ Submit  →"
        let local = AgentProbeTarget(location: location, processNames: ["claude"], visibleText: "←  ☐ Database  ☐ Features  ✔ Submit  →",
                                     currentInputLine: "é" + String(repeating: "x", count: 3_000), promptText: grid, bracketedPasteEnabled: false)
        XCTAssertEqual(AppleAgentPromptCapture.request(.claude, local)?.visibleText, grid)
        XCTAssertEqual(AppleAgentPromptCapture.request(.claude, local)?.currentCursorLine?.utf8.count, 2_048)
        let tmux = AgentProbeTarget(location: location, processNames: ["claude"], visibleText: styled, bracketedPasteEnabled: false)
        XCTAssertEqual(AppleAgentPromptCapture.request(.claude, tmux)?.visibleText, cells.joined(separator: "\n"))
        XCTAssertNil(AppleAgentPromptCapture.request(.claude, AgentProbeTarget(location: location, processNames: [],
            visibleText: nil, promptText: grid, bracketedPasteEnabled: false)), "no screen, no request")
    }

    /// Interrupt and open need only the pane's identity; a capture that raced
    /// a redraw is retried instead of reporting "the terminal changed".
    @MainActor
    func testObservationAndFirstAnswerCaptureExhaustionKeepAnHonestPreWriteOutcome() async throws {
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "capture-timeout")!
        let screen = AgentPromptObservationResult(signature: "Question", options: [
            .init(id: "1", label: "Yes", responseMacro: "1", isDefault: true)!
        ], kind: .question, identity: "question", question: "Continue?")!
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for throwsCapture in [false, true] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("capture-timeout")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .promptAnswer])
                var captures = 0, writes = 0
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        captures += 1
                        if throwsCapture { throw AppleAgentInspectionUnavailable.capture }
                        return .init(observation: .init(binding: binding, liveTail: " \n"))
                    }, sendText: { _, _, _, _ in writes += 1; return true }, sendKey: { _, _, _ in writes += 1; return true },
                    verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .opened }),
                    readinessWindow: .milliseconds(50), readinessInterval: .milliseconds(10))
                let request = AgentPromptAnswerRequest(threadID: thread, binding: binding,
                    actionToken: AgentPromptGrammar.actionToken(for: screen.signature), expectedSignature: screen.signature,
                    optionID: "1")!
                for answer in [false, true] {
                    captures = 0
                    do {
                        if answer { try await adapter.answer(request, freshObservation: .init(binding: binding, liveTail: "Question")) }
                        else { _ = try await adapter.observe(binding: binding) }
                        XCTFail("an unsettled capture authorized an action")
                    } catch { XCTAssertEqual(error as? AgentActionError, .inputNotReady, transport.rawValue) }
                    XCTAssertGreaterThan(captures, 1)
                    XCTAssertEqual(writes, 0)
                }
            }
        }
        let presentation = AgentCenterV2PresentationModel()
        presentation.reportActionError(.inputNotReady)
        XCTAssertEqual(presentation.capabilityNotice, "The agent's input wasn't ready, so nothing was typed into the terminal.")
    }

    @MainActor
    func testObservationStillRejectsARealBindingMismatchWithoutRetrying() async throws {
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("binding-mismatch")!, transport: .sshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe])
        let replacement = AgentTerminalBinding(liveSessionID: binding.liveSessionID, carrierGeneration: 2,
            incarnation: binding.incarnation, transport: binding.transport,
            tmuxSession: binding.tmuxSession, windowID: binding.windowID, paneID: binding.paneID,
            agentPID: 42, capabilities: binding.capabilities)
        var captures = 0
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in captures += 1; return .init(observation: .init(binding: replacement, liveTail: "Question")) },
            sendText: { _, _, _, _ in false }, sendKey: { _, _, _ in false },
            verifySubmission: { _, _, _ in false }, openExactBinding: { _ in .staleBinding }))
        do { _ = try await adapter.observe(binding: binding); XCTFail("a replaced binding was observed") }
        catch { XCTAssertEqual(error as? AgentActionError, .staleBinding) }
        XCTAssertEqual(captures, 1)
    }

    @MainActor
    func testInterruptAndOpenRetryAnUnsettledCaptureAcrossTransports() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("unsettled-interrupt")!, transport: transport,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .interrupt])
            for settlesAfter in [nil, 2] as [Int?] {
                var captures = 0, keys = 0, opened = 0
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        captures += 1
                        guard let settlesAfter, captures > settlesAfter else { throw AppleAgentInspectionUnavailable.capture }
                        return .init(observation: .init(binding: binding, liveTail: "working", prompt: nil))
                    },
                    sendText: { _, _, _, _ in false }, sendKey: { _, _, _ in keys += 1; return true },
                    verifySubmission: { _, _, _ in false },
                    openExactBinding: { _ in opened += 1; return .opened }),
                    readinessWindow: .milliseconds(400), readinessInterval: .milliseconds(50))
                for open in [false, true] {
                    captures = 0
                    do {
                        if open { try await adapter.openTerminal(binding: binding) } else { try await adapter.interrupt(binding: binding) }
                        XCTAssertNotNil(settlesAfter, "\(transport): an unsettled capture proved the pane")
                    } catch {
                        XCTAssertNil(settlesAfter, "\(transport): \(error)")
                        XCTAssertEqual(error as? AgentActionError, .inputNotReady, transport.rawValue)
                    }
                    XCTAssertGreaterThan(captures, 1, "\(transport): the capture is retried")
                }
                XCTAssertEqual(keys, settlesAfter == nil ? 0 : 1, transport.rawValue)
                XCTAssertEqual(opened, settlesAfter == nil ? 0 : 1, transport.rawValue)
            }
        }
    }

    @MainActor
    func testNativeInventoryPageFailureAndOwnershipLossDoNotSuppressRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-inventory-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        await coordinator.setApplicationActive(true)
        coordinator.setSurfaceDemand(true)
        defer { coordinator.closeIngestionHosts() }
        let carrier = makeBinding()
        let factory = AppleContextTestFactory()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) },
            readCarrier: { carrier })
        let session = AppleAgentSessionRoute(hostID: UUID(), hostDisplayLabel: "fixture", source: source,
            profiles: { [] }, carrierGeneration: carrier.carrierGeneration)
        coordinator.sessionRoutes[carrier.liveSessionID] = session
        let (host, _) = try await coordinator.nativeHost(source: source)
        func row(_ id: String) -> [String: AgentJSONValue] {
            ["provider": .string("claude"), "sessionID": .string(id), "thread": .string("handle_" + id),
             "transcriptRef": .string("/fixture/" + id + ".jsonl")]
        }
        let first = try XCTUnwrap(AgentThreadID(hostID: session.hostID, providerID: .claude, providerSessionID: "first"))
        let second = try XCTUnwrap(AgentThreadID(hostID: session.hostID, providerID: .claude, providerSessionID: "second"))
        // A second row for one thread is skipped, not invalid
        // (testAnInventoryRowNoThreadCanCarryListsTheRest).
        for invalid in [[row("first"), [:]], Array(repeating: row("first"), count: 501)] {
            do {
                _ = try await coordinator.applyNativeInventoryPage(invalid, host: host, session: session, isCurrent: { true })
                XCTFail("invalid page accepted")
            } catch { XCTAssertTrue(error is AgentIngestionError) }
            XCTAssertTrue(host.threads.isEmpty)
            XCTAssertTrue(host.claimedThreads.isEmpty)
            XCTAssertTrue(coordinator.historicalRoutes.isEmpty)
            XCTAssertNil(coordinator.bridge.threadSnapshots[first])
        }
        var alias = row("second")
        alias["thread"] = .string("handle_first")
        do {
            _ = try await coordinator.applyNativeInventoryPage([row("first"), alias], host: host, session: session, isCurrent: { true })
            XCTFail("duplicate routing handle accepted")
        } catch { XCTAssertTrue(error is AgentIngestionError) }
        XCTAssertTrue(host.threads.isEmpty)
        var checks = 0
        let stale = try await coordinator.applyNativeInventoryPage([row("first"), row("second")], host: host, session: session) {
            checks += 1; return checks == 1
        }
        XCTAssertFalse(stale)
        XCTAssertTrue(host.threads.isEmpty)
        XCTAssertTrue(coordinator.historicalRoutes.isEmpty, "a stale completion cannot install the retry-success marker")
        let repaired = try await coordinator.applyNativeInventoryPage([row("first"), row("second")], host: host, session: session, isCurrent: { true })
        XCTAssertTrue(repaired)
        for thread in [first, second] {
            XCTAssertNotNil(coordinator.bridge.threadSnapshots[thread])
            XCTAssertNotNil(coordinator.historicalRoutes[thread])
            XCTAssertNotNil(host.threads[thread])
        }
        let largePage = (0..<500).map { row("large-\($0)") }
        var largeChecks = 0
        let partial = try await coordinator.applyNativeInventoryPage(largePage, host: host, session: session) {
            largeChecks += 1; return largeChecks == 1
        }
        XCTAssertFalse(partial)
        XCTAssertEqual(host.threads.count, 2)
        XCTAssertEqual(coordinator.historicalRoutes.count, 2)
        XCTAssertEqual(coordinator.bridge.threadSnapshots.count, 102, "only the first bounded Core chunk was accepted")
        let largeApplied = try await coordinator.applyNativeInventoryPage(largePage, host: host, session: session, isCurrent: { true })
        XCTAssertTrue(largeApplied)
        XCTAssertEqual(host.threads.count, 502)
        XCTAssertEqual(coordinator.bridge.threadSnapshots.count, 502)
        XCTAssertTrue(coordinator.bridge.listSnapshot.threads.isEmpty)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testPublishTakesOnlySnapshotsThatChangedSinceTheLastPublish() async throws {
        // Inventory keeps a snapshot per stored session; a main-actor publish
        // several times a second must not compare every one of them.
        let bridge = AppleAgentCenterRuntimeBridge(runtime: .init(), titleGenerator: nil)
        let host = UUID()
        let availability = AgentAvailability(content: true, status: true, actions: false, spawn: false, fork: false, search: false)
        let threads = try (0..<3).map { try XCTUnwrap(AgentThreadID(hostID: host, providerID: .claude, providerSessionID: "take-\($0)")) }
        for thread in threads { await bridge.register(AgentThreadSummary(id: thread, providerName: "Claude", availability: availability)) }
        XCTAssertEqual(Set(bridge.takePresentationChanges().map(\.summary.id)), Set(threads), "the first publish applies everything")
        XCTAssertTrue(bridge.takePresentationChanges().isEmpty, "an unchanged publish applies nothing")
        await bridge.register(AgentThreadSummary(id: threads[1], providerName: "Claude", status: .working, availability: availability))
        await bridge.refresh(threads[2])
        XCTAssertEqual(bridge.takePresentationChanges().map(\.summary.id), [threads[1]], "an unchanged re-read is not a change")
        bridge.invalidatePresentation()
        XCTAssertEqual(bridge.takePresentationChanges().count, 3, "a cleared presentation takes every snapshot again")
    }

    @MainActor
    func testNativeInventoryRegistrationCostAndHistoricalVisibility() async throws {
        let host = UUID()
        let summaries = try (0..<1239).map { index in
            let thread = try XCTUnwrap(AgentThreadID(hostID: host, providerID: .claude,
                providerSessionID: "inventory-cost-\(index)"))
            return AgentThreadSummary(id: thread, providerName: "Claude",
                availability: .init(content: true, status: false, actions: false,
                    spawn: false, fork: false, search: false))
        }
        var baseline: [AgentThreadID: AgentThreadSnapshot] = [:]
        for mode in ["per-row", "per-page"] {
            let bridge = AppleAgentCenterRuntimeBridge(runtime: .init(), titleGenerator: nil)
            let started = ContinuousClock.now
            if mode == "per-row" {
                for summary in summaries { await bridge.register(summary) }
            } else {
                for offset in stride(from: 0, to: summaries.count, by: 100) {
                    try await bridge.registerInventoryPage(Array(summaries[offset..<min(offset + 100, summaries.count)]))
                }
            }
            let elapsed = started.duration(to: .now).components
            NSLog("[AgentInventoryCost] mode=%@ rows=1239 wallMS=%.3f", mode,
                Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
            XCTAssertEqual(bridge.threadSnapshots.count, 1239)
            XCTAssertTrue(bridge.listSnapshot.threads.isEmpty, "historical inventory must not appear as live agents")
            if mode == "per-row" { baseline = bridge.threadSnapshots }
            else { XCTAssertEqual(bridge.threadSnapshots, baseline) }
        }
    }

    @MainActor
    func testInstallerRemoteFailureCodeSurvivesChannelTeardownWithoutLeakingTraceback() {
        let output = Data("Traceback: private fixture path\nRuntimeError: versionStorageBudget\n".utf8)
        let error = AppleAgentInstallationExec.classifiedFailure(CancellationError(), output: output)
        guard case AgentLifecycleIntegrationInstallError.verificationFailed(let reason) = error else {
            return XCTFail("known remote installation error was hidden by channel teardown")
        }
        XCTAssertEqual(reason, "artifact: versionStorageBudget")
        for text in ["RuntimeError: private unknown detail\n", "prefix RuntimeError: versionStorageBudget\n",
                     "RuntimeError: versionStorageBudget\ntrailing private output\n"] {
            XCTAssertTrue(AppleAgentInstallationExec.classifiedFailure(CancellationError(), output: Data(text.utf8)) is CancellationError)
        }
    }

    @MainActor
    func testInstallerCallerCancellationWinsQueuedSuccessAndRemoteFailure() async {
        let remote = AppleAgentInstallationExec.classifiedFailure(CancellationError(),
            output: Data("RuntimeError: versionStorageBudget\n".utf8))
        let results: [Result<String, Error>] = [.success("ready"), .failure(remote)]
        for result in results {
            let task = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                return try AppleAgentInstallationExec.completeForCaller(result)
            }
            do { _ = try await task.value; XCTFail("queued completion hid caller cancellation") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
        XCTAssertEqual(try? AppleAgentInstallationExec.completeForCaller(.success("ready")), "ready")
    }

    @MainActor
    func testIntegrationReadDeadlineAndCancellationCloseChildAndRejectLateOutput() async throws {
        for cancel in [false, true] {
            for opensLate in [false, true] {
                let gate = AppleSearchTestGate()
                let closed = expectation(description: "owned child closed")
                closed.assertForOverFulfill = true
                let drained = expectation(description: "late producer drained")
                let read = Task {
                    try await AppleAgentBoundedCommandExec.run(timeout: cancel ? .seconds(10) : .milliseconds(30)) { operation in
                        if !opensLate {
                            let accepted = await operation.accept(close: { closed.fulfill() })
                            XCTAssertTrue(accepted)
                        }
                        await gate.wait() // deliberately ignores cancellation
                        if opensLate {
                            let accepted = await operation.accept(close: { closed.fulfill() })
                            XCTAssertFalse(accepted)
                        }
                        do { try await operation.append(Data("late frame".utf8)); XCTFail("late output accepted") }
                        catch { XCTAssertTrue(error is CancellationError) }
                        drained.fulfill()
                    }
                }
                for _ in 0..<100 {
                    if await gate.isWaiting { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                // The 10 s deadline also ends a cancelled read as CancellationError,
                // so only promptness shows that cancellation itself closed it.
                let cancelledAt = ContinuousClock.now
                if cancel { read.cancel() }
                do { _ = try await read.value; XCTFail("stalled probe completed") }
                catch {
                    if cancel {
                        XCTAssertTrue(error is CancellationError)
                        XCTAssertLessThan(ContinuousClock.now - cancelledAt, .seconds(3))
                    }
                    else { XCTAssertEqual(error as? AgentProjectionError, .channelUnavailable) }
                }
                await gate.release()
                await fulfillment(of: [closed, drained], timeout: 2)
            }
        }
    }

    @MainActor
    func testIntegrationReadOutputBudgetAndSuccessfulCompletionCloseOnlyTheirChild() async throws {
        for overflow in [false, true] {
            let closed = expectation(description: "completed child closed")
            do {
                let output = try await AppleAgentBoundedCommandExec.run(timeout: .seconds(1)) { operation in
                    _ = await operation.accept(close: { closed.fulfill() })
                    try await operation.append(overflow ? Data(repeating: 65, count: 128 * 1024 + 1) : Data("ready".utf8))
                }
                XCTAssertFalse(overflow)
                XCTAssertEqual(output, "ready")
            } catch { XCTAssertEqual(error as? AppleAgentPlatformError, .boundedPayloadExceeded) }
            await fulfillment(of: [closed], timeout: 2)
        }
    }

    func testNativeHistoryPanAccumulatesSmallWheelMotionAndRearmsDirection() {
        var demand = AgentTranscriptPanDemand()
        XCTAssertNil(demand.update(state: .began, translation: 0))
        XCTAssertNil(demand.update(state: .changed, translation: 1))
        XCTAssertNil(demand.update(state: .changed, translation: 2))
        let older = demand.update(state: .changed, translation: 3)
        XCTAssertEqual(older?.direction, "before"); XCTAssertEqual(older?.began, true)
        let reversed = demand.update(state: .changed, translation: -1)
        XCTAssertEqual(reversed?.direction, "after"); XCTAssertEqual(reversed?.began, false)
        XCTAssertNil(demand.update(state: .cancelled, translation: -1))
        let next = demand.update(state: .began, translation: -3)
        XCTAssertEqual(next?.direction, "after"); XCTAssertEqual(next?.began, true)
        XCTAssertNil(demand.update(state: .ended, translation: -3))
        XCTAssertNil(demand.update(state: .possible, translation: 200))
    }

    func testTerminalInputPolicyPreservesPromptMacrosAndRejectsComposerControls() {
        for pasteEnabled in [false, true] {
            let macro = Data([0x31, 0x0D, 0x09, 0x1B])
            XCTAssertEqual(AppleAgentTerminalInputPolicy.bytes(macro, purpose: .promptAnswer,
                provider: "codex", bracketedPasteEnabled: pasteEnabled), macro)
            XCTAssertNil(AppleAgentTerminalInputPolicy.bytes(macro, purpose: .composer,
                provider: "codex", bracketedPasteEnabled: pasteEnabled))
            let text = Data("first\nsecond\n".utf8)
            XCTAssertEqual(AppleAgentTerminalInputPolicy.bytes(text, purpose: .composer,
                provider: "codex", bracketedPasteEnabled: pasteEnabled),
                AgentTextInsertion.bytes(provider: "codex", text: "first\nsecond\n", bracketedPasteEnabled: pasteEnabled))
        }
    }

    @MainActor
    func testCodexImagesWaitForCompleteDraftAndRecheckBeforeSubmissionOnEveryTransport() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for scenario in ["attached", "unreadable", "changed-before-submit"] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("image-test")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "image-test")!
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "Describe\n\"/tmp/a.png\"", queueWhenWorking: false)!
                var writes = 0
                var afterCaptures = 0
                var submitting = false
                var keys: [AppleAgentTerminalKey] = []
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        if writes > 0 { afterCaptures += 1 }
                        let ready = writes > 0 && afterCaptures > 1 && scenario != "unreadable" && !(submitting && scenario == "changed-before-submit")
                        let rows = writes == 0 ? ["› "] : ["› Describe", ready ? "  [Image #1] " : "  \"/tmp/a.png\""]
                        let visible = rows.joined(separator: "\n") + "\n\ngpt-5.4 default · /tmp"
                        return .init(observation: .init(binding: binding, liveTail: visible), composerText: rows.last,
                            composerRow: rows.count - 1, composerVisibleText: visible, composerCursorVisible: true)
                    }, sendText: { bytes, purpose, _, _ in
                        writes += 1
                        XCTAssertEqual(AppleAgentTerminalInputPolicy.bytes(bytes, purpose: purpose, provider: "codex", bracketedPasteEnabled: false),
                            Data("\u{1b}[200~Describe\n\u{1b}[201~\u{1b}[200~'/tmp/a.png'\u{1b}[201~".utf8))
                        return true
                    }, sendKey: { key, _, _ in keys.append(key); return true },
                    verifySubmission: { _, _, _ in true },
                    openExactBinding: { _ in .staleBinding }
                ), readinessWindow: .milliseconds(200), readinessInterval: .milliseconds(20))
                if scenario == "unreadable" {
                    do { try await adapter.sendText(request); XCTFail("image path submitted as prose") }
                    catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                } else {
                    try await adapter.sendText(request)
                    XCTAssertGreaterThanOrEqual(afterCaptures, 2)
                    submitting = true
                }
                if scenario == "attached" {
                    try await adapter.sendReturn(binding: binding)
                    XCTAssertEqual(keys, [.return])
                } else {
                    do { try await adapter.sendReturn(binding: binding); XCTFail("unverified image received Return") }
                    catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                    XCTAssertTrue(keys.isEmpty)
                }
                XCTAssertEqual(writes, 1, "an image paste must never be replayed")
            }
        }
    }

    @MainActor
    func testClaudeImageReturnAcknowledgmentOutlivesAnInconclusiveDepartureCheck() async throws {
        for (recordsReceipt, retained, rebind) in [(true, false, false), (false, false, false), (false, true, false), (false, false, true)] {
            let core = AgentCenterRuntime()
            let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil)
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "inline-image-ack")!
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("inline-image-ack")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let summary = AgentThreadSummary(id: thread, providerName: "Claude", availability: .init(content: true,
                status: true, actions: true, spawn: false, fork: false, search: true))
            await core.register(summary, binding: binding)
            let request = try XCTUnwrap(AgentTextSendRequest(threadID: thread, binding: binding,
                text: "\"/tmp/shot.png\" Caption.", queueWhenWorking: false))
            let rule = String(repeating: "─", count: 36)
            var keys: [AppleAgentTerminalKey] = []
            var writes = 0
            var checkedDeparture = false
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    if !keys.isEmpty {
                        if !checkedDeparture, rebind {
                            let replacement = AgentTerminalBinding(liveSessionID: binding.liveSessionID, carrierGeneration: 2,
                                incarnation: binding.incarnation, transport: .sshTmux, tmuxSession: "rig", windowID: "@1",
                                paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                            await core.register(summary, binding: replacement)
                        }
                        if !checkedDeparture, recordsReceipt {
                            let record = AgentProjectionRecord(sequence: 1, recordID: "inline-image",
                                record: .object(["type": .string("message"), "provider": .string("claude"), "role": .string("user"),
                                    "blocks": .array([
                                        .object(["type": .string("text"), "text": .string("Caption.[Image #1]")]),
                                        .object(["type": .string("attachment"), "name": .string("Image"), "mediaType": .string("image")])
                                    ])]),
                                receiptSourceIdentity: "jsonl:fixture", receiptSourceOffset: 100)!
                            _ = await core.apply(page: AgentProjectionPage(sourceIdentity: "claude-chain:fixture", records: [record],
                                cursor: nil, hasMore: false, ingestion: .init(epoch: "epoch", requestID: "received", operation: .bootstrap,
                                    liveCursor: "received", sourceEnd: 200))!, to: thread)
                        }
                        let firstDepartureRead = !checkedDeparture
                        checkedDeparture = true
                        guard retained, firstDepartureRead else { throw AppleAgentInspectionUnavailable.capture }
                    }
                    let line = writes == 0 ? "❯ " : "❯ Caption.[Image #1]"
                    let visible = [rule, line, rule, "  ⏸ manual mode on"].joined(separator: "\n")
                    return .init(observation: .init(binding: binding, liveTail: visible), composerText: line,
                        composerRow: 1, composerVisibleText: visible, composerCursorVisible: true)
                }, sendText: { _, _, _, _ in writes += 1; return true },
                sendKey: { key, _, _ in keys.append(key); return true },
                verifySubmission: { _, _, _ in false }, openExactBinding: { _ in .staleBinding }),
                readinessInterval: .milliseconds(10), submissionVerificationWindow: .milliseconds(300))
            let result = await bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                try await core.armOutgoing(lease, frontier: AgentOutgoingFrontier(actionID: lease.token, serviceEpoch: "epoch",
                    provider: .claude, providerSessionID: thread.providerSessionID, sourceIdentity: "jsonl:fixture",
                    sourceEnd: 100, consistency: .observedPrefix)!)
            })
            if retained || rebind {
                let expected: AgentActionError = retained ? .verificationFailed : .staleBinding
                if case .failure(let error) = result { XCTAssertEqual(error, expected) }
                else { XCTFail("Retained or revoked submission reported success") }
                XCTAssertEqual(bridge.lastActionError, expected)
            } else {
                try result.get()
                XCTAssertNil(bridge.lastActionError)
            }
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(keys, [.return])
            XCTAssertTrue(checkedDeparture)
            XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [recordsReceipt ? .observed : .unconfirmed])
        }
    }

    @MainActor
    func testClaudeTextThenImageSubmitsWithCustomStatusLine() async throws {
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("image-test")!, transport: .sshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "image-test")!
        let request = try XCTUnwrap(AgentTextSendRequest(threadID: thread, binding: binding,
            text: "Inspect the pixel\n\"/tmp/shot.png\"", queueWhenWorking: false))
        let rule = String(repeating: "─", count: 56)
        let footer = [rule, "  Fixture status", "  ⏸ manual mode on"]
        var writes = 0
        var keys: [AppleAgentTerminalKey] = []
        var verifications = 0
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in
                let rows = writes == 0 ? [rule, "❯ "] : [rule, "❯\u{a0}Inspect the pixel", "  [Image #1]"]
                let visible = (rows + footer).joined(separator: "\n")
                return .init(observation: .init(binding: binding, liveTail: visible), composerText: rows.last,
                    composerRow: rows.count - 1, composerVisibleText: visible, composerCursorVisible: true)
            }, sendText: { bytes, purpose, _, _ in
                writes += 1
                XCTAssertEqual(AppleAgentTerminalInputPolicy.bytes(bytes, purpose: purpose, provider: "claude", bracketedPasteEnabled: false),
                    Data("\u{1b}[200~Inspect the pixel\n\u{1b}[201~\u{1b}[200~\"/tmp/shot.png\"\u{1b}[201~".utf8))
                return true
            }, sendKey: { key, _, _ in keys.append(key); return true },
            verifySubmission: { _, text, _ in
                verifications += 1
                let visible = ([rule, "❯ "] + footer).joined(separator: "\n") + " · ← for agents"
                return AgentComposerEvidence.presence(provider: "claude", visibleText: visible,
                    cursorLine: "❯ ", text: text, cursorRow: 1) == .absent
            }, openExactBinding: { _ in .staleBinding }))
        try await adapter.sendText(request)
        try await adapter.sendReturn(binding: binding)
        try await adapter.verifySubmission(threadID: thread, binding: binding)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(keys, [.return])
        XCTAssertEqual(verifications, 1)
    }

    @MainActor
    func testClaudeImagesWaitForCompleteDraftAndRecheckBeforeSubmissionOnEveryTransport() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for scenario in ["attached", "slow-attached", "unreadable", "literal", "literal-changed-before-submit", "changed-before-submit", "swallowed-return"] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("claude-image-test")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "image-test")!
                let text = "\"/tmp/a.png\"\n\"/tmp/b.png\"\nReply with one word: ok"
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: text, queueWhenWorking: false)!
                var writes = 0
                var afterCaptures = 0
                var submitting = false
                var verifications = 0
                var keys: [AppleAgentTerminalKey] = []
                let footer = "\n──────────────────────────────\n? for shortcuts"
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        if writes > 0 { afterCaptures += 1 }
                        let ready = writes > 0 && afterCaptures > (scenario == "slow-attached" ? 24 : 1) && scenario != "unreadable" && !(submitting && scenario == "changed-before-submit")
                        var rows = writes == 0 ? ["❯ "] : ["❯ [Image #4]", ready ? "  [Image #5]" : "  \"/tmp/b.png\"", "  Reply with one word: ok"]
                        if writes > 0 && scenario.hasPrefix("literal") {
                            rows = ["❯ \"/tmp/a.png\"", "  \"/tmp/b.png\"", "  Reply with one word: ok"]
                            if submitting && scenario == "literal-changed-before-submit" { rows[0] = "❯ [Image #4]" }
                        }
                        let visible = rows.joined(separator: "\n") + footer
                        return .init(observation: .init(binding: binding, liveTail: visible), composerText: rows.last,
                            composerRow: rows.count - 1, composerVisibleText: visible, composerCursorVisible: true)
                    }, sendText: { bytes, purpose, _, _ in
                        writes += 1
                        XCTAssertEqual(AppleAgentTerminalInputPolicy.bytes(bytes, purpose: purpose, provider: "claude", bracketedPasteEnabled: false),
                            Data("\u{1b}[200~\"/tmp/a.png\"\u{1b}[201~\u{1b}[200~\n\u{1b}[201~\u{1b}[200~\"/tmp/b.png\"\u{1b}[201~\u{1b}[200~\n\u{1b}[201~\u{1b}[200~Reply with one word: ok\u{1b}[201~".utf8))
                        return true
                    }, sendKey: { key, _, _ in keys.append(key); return true },
                    verifySubmission: { _, submitted, _ in
                        verifications += 1
                        let rows = scenario == "swallowed-return" ? ["❯ [Image #4]", "  [Image #5]", "  Reply with one word: ok"] : ["❯ "]
                        return AgentComposerEvidence.presence(provider: "claude", visibleText: rows.joined(separator: "\n") + footer,
                            cursorLine: rows.last, text: submitted, cursorRow: rows.count - 1) == .absent
                    }, openExactBinding: { _ in .staleBinding }
                ), readinessWindow: .milliseconds(200), readinessInterval: .milliseconds(20))
                if scenario == "unreadable" {
                    do { try await adapter.sendText(request); XCTFail("incomplete image draft submitted") }
                    catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                } else {
                    try await adapter.sendText(request)
                    XCTAssertGreaterThanOrEqual(afterCaptures, 2)
                    submitting = true
                }
                if ["attached", "slow-attached", "literal", "swallowed-return"].contains(scenario) {
                    try await adapter.sendReturn(binding: binding)
                    XCTAssertEqual(keys, [.return])
                    if scenario == "swallowed-return" {
                        do { try await adapter.verifySubmission(threadID: thread, binding: binding); XCTFail("retained markers counted as submitted") }
                        catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                    } else {
                        try await adapter.verifySubmission(threadID: thread, binding: binding)
                    }
                    if scenario == "literal" { XCTAssertEqual(verifications, 0) }
                    else { XCTAssertGreaterThan(verifications, 0) }
                } else {
                    do { try await adapter.sendReturn(binding: binding); XCTFail("unverified image received Return") }
                    catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                    XCTAssertTrue(keys.isEmpty)
                }
                XCTAssertEqual(writes, 1, "an image paste must never be replayed")
            }
        }
    }

    @MainActor
    func testClaudeSubmissionVerificationBudgetBoundsSlowAndUncooperativeCaptures() async throws {
        for stalled in [false, true] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("verification-budget")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "budget-test")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "\"/tmp/a.png\"", queueWhenWorking: false)!
            var written = false
            var reads = 0
            var release: CheckedContinuation<Bool, Never>?
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    let row = written ? "❯ [Image #4]" : "❯ "
                    let visible = row + "\n────\n? for shortcuts"
                    return .init(observation: .init(binding: binding, liveTail: visible), composerText: row,
                        composerRow: 0, composerVisibleText: visible, composerCursorVisible: true)
                }, sendText: { _, _, _, _ in written = true; return true }, sendKey: { _, _, _ in true },
                verifySubmission: { _, _, _ in
                    reads += 1
                    if stalled { return await withCheckedContinuation { release = $0 } }
                    try await Task.sleep(for: .milliseconds(15))
                    return false
                }, openExactBinding: { _ in .staleBinding }
            ), submissionVerificationWindow: .milliseconds(90))
            try await adapter.sendText(request)
            try await adapter.sendReturn(binding: binding)
            let started = ContinuousClock.now
            do {
                try await adapter.verifySubmission(threadID: thread, binding: binding)
                XCTFail("Retained or stalled capture confirmed departure")
            } catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
            let elapsed = started.duration(to: .now)
            XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(80))
            XCTAssertLessThan(elapsed, .seconds(1))
            XCTAssertGreaterThan(reads, 0)
            XCTAssertLessThan(reads, 40)
            if stalled {
                XCTAssertEqual(reads, 1)
                release?.resume(returning: true)
                try await Task.sleep(for: .milliseconds(30))
                XCTAssertEqual(reads, 1)
            }
        }
    }

    @MainActor
    func testPaneCaptureUsesOneBodyAndRejectsCursorMovement() async throws {
        for finalCursor in ["1:6:1", "0:6:1", "1:2:1", "1:6:0"] {
            var calls: [String] = []
            let capture = await AgentSessionSourceFactory.capturePane(paneID: PaneId(2)) { command in
                calls.append(command)
                if command.hasPrefix("capture-pane") { return .success(["› first", "second", "", "95% context left"]) }
                XCTAssertTrue(command.contains("#{cursor_x}"))
                return .success([calls.count == 3 ? finalCursor : "1:6:1"])
            }
            XCTAssertEqual(calls.count, 3)
            if finalCursor != "1:6:1" { XCTAssertNil(capture) }
            else {
                XCTAssertEqual(capture?.cursorRow, 1)
                XCTAssertEqual(capture?.cursorColumn, 6)
                XCTAssertEqual(capture?.cursorVisible, true)
                XCTAssertEqual(capture?.currentInputLine, "second")
                XCTAssertEqual(capture?.text, "› first\nsecond\n\n95% context left")
            }
        }
    }

    @MainActor
    func testRawFactoryReportsDisconnectedAdmissionForTextAndKeys() async {
        let session = SSHSession(host: Host(id: UUID(), transport: .ssh))
        let tmux = TmuxController(controlPath: .inline)
        var legacyWrites = 0
        let source = AgentSessionSourceFactory.make(sessionID: session.host.id, hostName: "fixture", baseTransportLabel: "ssh",
            tmux: tmux, terminalBox: TerminalBox(traceLabel: "raw-admission"), tmuxSessionName: { nil }, profiles: { [] },
            rawProcessProvider: { nil }, sessionCommands: AppleSessionCommandFacade(session: session, tmux: tmux),
            rawSend: { _ in legacyWrites += 1 })
        let location = AgentLocation(sessionID: session.host.id, hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
        let admitted = await source.send(location, Array("hello".utf8))
        let keyAdmitted = await source.sendKey?(location, .enter)
        XCTAssertFalse(admitted)
        XCTAssertEqual(keyAdmitted, false)
        XCTAssertEqual(legacyWrites, 0)
    }

    @MainActor
    func testRawNonAdmissionIsNotWrittenWhileAmbiguousFailuresStayDistinct() async throws {
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "raw-admission")!
        for transport in [AgentTransportKind.ssh, .mosh, .sshTmux, .moshTmux] {
            for ambiguous in [false, true] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("raw-admission")!, transport: transport,
                    tmuxSession: nil, windowID: nil, paneID: nil, agentPID: 42, capabilities: [.observe, .send])
                let visible = "❯ \n────\nctx:6%  Fable 5.1"
                var writes = 0
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in .init(observation: .init(binding: binding, liveTail: visible), composerText: "❯ ",
                        composerRow: 0, composerColumn: 2, composerVisibleText: visible, composerCursorVisible: true) },
                    sendText: { _, _, _, _ in
                        writes += 1
                        if ambiguous { throw AgentActionError.unavailable }
                        return false
                    }, sendKey: { _, _, _ in XCTFail("a refused insertion must not send K"); return false },
                    verifySubmission: { _, _, _ in false }, openExactBinding: { _ in .staleBinding }))
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello", queueWhenWorking: false)!
                do { try await adapter.sendText(request); XCTFail("a refused write succeeded") }
                catch {
                    if !ambiguous && (transport == .ssh || transport == .mosh) {
                        let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten)
                        XCTAssertEqual(refusal.error, .inputNotReady)
                        XCTAssertEqual(refusal.reason, "transport-not-admitted")
                    } else {
                        XCTAssertNil(error as? AppleAgentSendNotWritten)
                        XCTAssertEqual(error as? AgentActionError, .unavailable)
                    }
                }
                XCTAssertEqual(writes, 1)
            }
        }
    }

    @MainActor
    func testRawPromptAndInterruptRefusalsDoNotClaimAWriteWhileLaterFailuresStayAmbiguous() async throws {
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "raw-key-refusal")!
        for transport in [AgentTransportKind.ssh, .mosh] {
            for admitsFirstStep in [false, true] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("raw-key-refusal")!, transport: transport, agentPID: 42,
                    capabilities: [.observe, .promptAnswer, .interrupt])
                var writes = 0
                func screen(selected: Bool) -> AgentPromptObservationResult {
                    .init(signature: "Question", options: [
                        .init(id: "1", label: "Keep it", responseMacro: "1", isDefault: true, isChecked: false)!
                    ], kind: .multiSelect, identity: "question", question: "Continue?",
                        controls: [.init(kind: .next, label: "Next", isSelected: selected)])!
                }
                let initial = screen(selected: false)
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in .init(observation: .init(binding: binding, liveTail: "Question"), promptScreen: screen(selected: writes > 0)) },
                    sendText: { _, _, _, _ in writes += 1; return admitsFirstStep && writes == 1 },
                    sendKey: { _, _, _ in false }, verifySubmission: { _, _, _ in false }, openExactBinding: { _ in .staleBinding }))
                let request = AgentPromptAnswerRequest(threadID: thread, binding: binding,
                    actionToken: AgentPromptGrammar.actionToken(for: initial.signature), expectedSignature: initial.signature,
                    optionID: "next", control: .next)!
                do { try await adapter.answer(request, freshObservation: .init(binding: binding, liveTail: "Question")); XCTFail("a refused step succeeded") }
                catch { XCTAssertEqual(error as? AgentActionError, admitsFirstStep ? .unavailable : .inputNotReady) }
                XCTAssertEqual(writes, admitsFirstStep ? 2 : 1)
                do { try await adapter.interrupt(binding: binding); XCTFail("a refused interrupt succeeded") }
                catch { XCTAssertEqual(error as? AgentActionError, .inputNotReady) }
            }
        }
    }

    @MainActor
    func testOccupancySnapshotKeepsSuspendedAndEditorProcessesWithExactProviders() {
        let snapshot = SwipePadPlainSSHProcessProbe.snapshot(from: """
        100 1 Ss pts/1 zsh zsh
        42 100 T pts/1 claude /bin/claude
        77 100 S pts/1 node /bin/node /usr/bin/codex
        80 42 S+ pts/1 vim vim
        81 100 S pts/1 codex codex fix claude hooks
        82 100 S pts/1 less less claude.md codex
        83 100 S pts/1 2.0.14 /home/u/.local/share/claude/versions/2.0.14
        99 1 S ? claude claude
        """)
        XCTAssertEqual(snapshot.processIDs, [80], "SwipePad still follows the foreground editor")
        XCTAssertEqual(snapshot.processNames, ["vim"])
        XCTAssertEqual(Set(snapshot.attachedProcesses.map(\.pid)), [100, 42, 77, 80, 81, 82, 83])
        let pane = AgentSessionSourceFactory.occupancyPane(paneID: "75", snapshot: snapshot)
        // A prompt or file argument naming another agent names no executable.
        XCTAssertEqual(pane.processes, [.init(pid: 42, providerID: .claude), .init(pid: 77, providerID: .codex),
                                        .init(pid: 81, providerID: .codex)])
        // A versioned native binary names no provider but is still present.
        XCTAssertEqual(pane.unclassifiedPIDs, [80, 82, 83, 100])
        XCTAssertTrue(pane.complete)
    }

    @MainActor
    func testOccupancySnapshotMarksCappedAndMalformedReadsIncomplete() {
        let limit = AgentProcessSnapshotCommand.outputLineLimit
        for count in [limit - 1, limit, limit + 1] {
            let text = (0..<count).map { "\(100 + $0) 1 S+ pts/1 zsh zsh" }.joined(separator: "\n")
            let snapshot = SwipePadPlainSSHProcessProbe.snapshot(from: text)
            XCTAssertEqual(snapshot.truncated, count >= limit)
            XCTAssertEqual(snapshot.complete, count < limit)
            XCTAssertEqual(AgentSessionSourceFactory.occupancyPane(paneID: "75", snapshot: snapshot).complete, count < limit)
        }
        for text in ["", "42 1 S+ pts/1 claude claude\npartial"] {
            XCTAssertFalse(SwipePadPlainSSHProcessProbe.snapshot(from: text).complete)
        }
    }

    @MainActor
    func testOccupancyPaneListCompletenessRejectsMalformedAndCappedReplies() throws {
        let listed = try XCTUnwrap(AgentSessionSourceFactory.parseOccupancyPanes(["%75 100", "%76 200"]))
        XCTAssertEqual(listed.roots, [75: 100, 76: 200])
        XCTAssertTrue(listed.complete)
        // A view session grouped with its owner lists every shared pane again.
        let grouped = try XCTUnwrap(AgentSessionSourceFactory.parseOccupancyPanes(["%75 100", "%76 200", "%75 100", "%76 200"]))
        XCTAssertEqual(grouped.roots, [75: 100, 76: 200])
        XCTAssertTrue(grouped.complete)
        let limit = AgentSessionSourceFactory.occupancyPaneLimit
        let full = try XCTUnwrap(AgentSessionSourceFactory.parseOccupancyPanes(
            (0..<limit).map { "%\($0) \(100 + $0)" } + (0..<limit).map { "%\($0) \(100 + $0)" }))
        XCTAssertTrue(full.complete)
        XCTAssertEqual(full.roots.count, limit)
        let capped = try XCTUnwrap(AgentSessionSourceFactory.parseOccupancyPanes((0...limit).map { "%\($0) \(100 + $0)" }))
        XCTAssertFalse(capped.complete)
        XCTAssertEqual(capped.roots.count, limit)
        for lines in [[], ["%75 100", "partial"], ["%75 100", "%75 200"], ["75 100"], ["%75 0"]] {
            XCTAssertNil(AgentSessionSourceFactory.parseOccupancyPanes(lines))
        }
    }

    @MainActor
    func testTmuxOccupancyUsesOnePaneListAndIndependentProcessReadsWithoutCaptures() async throws {
        let session = SSHSession(host: Host(id: UUID(), transport: .ssh))
        let tmux = TmuxController(controlPath: .sideChannel)
        tmux.feedTerminal = { _ in }
        tmux.sendBytes = { _ in }
        var entry = [UInt8](arrayLiteral: 0x1B, 0x50, 0x31, 0x30, 0x30, 0x30, 0x70)
        entry.append(contentsOf: Array("%begin 0 1 0\r\n%end 0 1 0\r\n".utf8))
        tmux.ingest(entry)
        for number in 2...20 {
            tmux.ingest(Array("%begin 0 \(number) 1\r\n%end 0 \(number) 1\r\n".utf8))
        }
        var wire: [String] = [], reads: [(Int, Int?)] = []
        tmux.sendBytes = { wire.append(String(decoding: $0, as: UTF8.self)) }
        let source = AgentSessionSourceFactory.make(sessionID: session.host.id, hostName: "fixture", baseTransportLabel: "ssh",
            tmux: tmux, terminalBox: TerminalBox(traceLabel: "occupancy"), tmuxSessionName: { "rig" }, profiles: { [] },
            rawProcessProvider: { nil }, paneProcessProvider: { root, expected in
                reads.append((root, expected))
                guard root == 100 else { return nil }
                return SwipePadPlainSSHProcessProbe.snapshot(from: "100 1 Ss pts/1 zsh zsh\n42 100 T pts/1 claude claude\n80 42 S+ pts/1 vim vim")
            }, sessionCommands: AppleSessionCommandFacade(session: session, tmux: tmux), rawSend: { _ in })
        let observe = try XCTUnwrap(source.observeOccupancy)
        let bindings = [75, 76, 78].map { pane in
            AgentTerminalBinding(liveSessionID: session.host.id, carrierGeneration: 1,
                incarnation: AgentIncarnationToken("occupancy-\(pane)")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "1", paneID: String(pane), agentPID: pane == 75 ? 42 : 43, capabilities: [.observe])
        }
        let observing = Task { await observe(bindings) }
        for _ in 0..<100 where wire.isEmpty { await Task.yield() }
        XCTAssertEqual(wire, ["list-panes -a -F '#{pane_id} #{pane_pid}'\n"])
        tmux.ingest(Array("%begin 0 30 1\r\n%75 100\r\n%76 200\r\n%end 0 30 1\r\n".utf8))
        let result = await observing.value
        let observed = try XCTUnwrap(result)
        XCTAssertEqual(reads.map { $0.0 }, [100, 200])
        XCTAssertEqual(reads.map { $0.1 }, [42, 43])
        XCTAssertEqual(observed.allPaneIDs, ["75", "76"])
        XCTAssertEqual(observed.panes, [
            .init(paneID: "75", exists: true, complete: true, processes: [.init(pid: 42, providerID: .claude)],
                  unclassifiedPIDs: [80, 100]),
            .init(paneID: "78", exists: false, complete: true, processes: [])
        ])
        XCTAssertFalse(wire.contains { $0.contains("capture-pane") })
    }

    @MainActor
    func testRawOccupancyUsesOneBoundProcessSnapshotWithoutTerminalCapture() async throws {
        for transport in ["ssh", "mosh"] {
            let session = SSHSession(host: Host(id: UUID(), transport: .ssh))
            let tmux = TmuxController(controlPath: .sideChannel)
            var expectedPIDs: [Int?] = []
            let source = AgentSessionSourceFactory.make(sessionID: session.host.id, hostName: "fixture", baseTransportLabel: transport,
                tmux: tmux, terminalBox: TerminalBox(traceLabel: "raw-occupancy"), tmuxSessionName: { nil }, profiles: { [] },
                rawProcessProvider: { XCTFail("occupancy must preserve the bound PID in its read"); return nil },
                rawProcessProofProvider: { expected in
                    expectedPIDs.append(expected)
                    return SwipePadPlainSSHProcessProbe.snapshot(from: "100 1 Ss pts/1 zsh zsh\n42 100 T pts/1 claude claude\n80 42 S+ pts/1 vim vim")
                }, sessionCommands: AppleSessionCommandFacade(session: session, tmux: tmux), rawSend: { _ in })
            let binding = AgentTerminalBinding(liveSessionID: session.host.id, carrierGeneration: 1,
                incarnation: AgentIncarnationToken("raw-occupancy")!, transport: transport == "ssh" ? .ssh : .mosh,
                agentPID: 42, capabilities: [.observe])
            let observe = try XCTUnwrap(source.observeOccupancy)
            let result = await observe([binding])
            let observed = try XCTUnwrap(result)
            XCTAssertEqual(expectedPIDs, [42], transport)
            XCTAssertNil(observed.allPaneIDs)
            XCTAssertEqual(observed.panes, [.init(paneID: nil, exists: true, complete: true,
                processes: [.init(pid: 42, providerID: .claude)], unclassifiedPIDs: [80, 100])])
        }
    }

    @MainActor
    func testRawCaptureReprovesAfterFrameWaitAndCancellationProducesNoTarget() async throws {
        for transport in ["ssh", "mosh"] {
            for cancelled in [false, true] {
                let view = TesseraResponderAwareTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
                let box = TerminalBox(traceLabel: "capture-proof-fixture")
                box.view = view
                view.getTerminal().feed(text: "\u{1b}[?2026h\u{1b}[H› ")
                let host = Host(name: "fixture", address: "192.0.2.1", port: 22, user: "fixture")
                let session = SSHSession(host: host) // never connected
                let id = UUID()
                var proofs = 0
                var writes = 0
                let profile = SwipePadProfile(id: UUID(), name: "Codex", matchProcess: "codex", bindings: [:], isBuiltIn: false)
                let source = AgentSessionSourceFactory.make(sessionID: id, hostName: "fixture", baseTransportLabel: transport,
                    tmux: TmuxController(controlPath: .sideChannel), terminalBox: box,
                    tmuxSessionName: { nil }, profiles: { [profile] }, rawProcessProvider: {
                        proofs += 1
                        return .init(processNames: ["codex"], processIDs: [proofs == 1 ? 42 : 43])
                    }, sessionCommands: AppleSessionCommandFacade(session: session), rawSend: { _ in writes += 1 })
                let location = AgentLocation(sessionID: id, hostName: "fixture", transportLabel: transport,
                    tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
                let task = Task { @MainActor in await source.inspect(location) }
                for _ in 0..<100 where proofs == 0 { await Task.yield() }
                XCTAssertEqual(proofs, 1)
                if cancelled { task.cancel() }
                else { view.getTerminal().feed(text: "\u{1b}[?2026l") }
                let observed = await task.value
                if cancelled { XCTAssertNil(observed); XCTAssertEqual(proofs, 1) }
                else {
                    XCTAssertEqual(proofs, 2)
                    XCTAssertEqual(observed?.processIDs, [43], "The PID proved before waiting must never survive")
                    XCTAssertNotNil(observed?.screenEvidence)
                }
                XCTAssertEqual(writes, 0)
                withExtendedLifetime(view) {}
            }
        }
    }

    @MainActor
    func testRawComposerCapturePreservesStyleCursorAndPhysicalRowsWhileScrolledBack() throws {
        let delegate = AgentComposerTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 40, rows: 4, scrollback: 100))
        terminal.feed(text: String(repeating: "old output\r\n", count: 12))
        terminal.feed(text: "\u{1b}[2J\u{1b}[Habove\r\n❯\u{00a0}\u{1b}[2;38;5;244msuggestion\u{1b}[0m\r\n────────\r\nctx: 5%\u{1b}[2;3H")
        terminal.buffer.yDisp = 0 // user reading history must not change the live input evidence
        let capture = try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal))
        XCTAssertEqual(capture.cursorRow, 1)
        XCTAssertEqual(capture.cursorColumn, 2)
        XCTAssertEqual(capture.currentInputLine, "❯\u{00a0}suggestion")
        XCTAssertEqual(capture.text.components(separatedBy: "\n").count, 4)
        XCTAssertEqual(capture.screenEvidence?.cells[1][2].style, 32)
        XCTAssertFalse(capture.text.contains("\u{1b}"))
        XCTAssertEqual(AgentTerminalText.normalized(capture.text.components(separatedBy: "\n")[0]), "above")
        XCTAssertEqual(AgentTerminalText.normalized(capture.text.components(separatedBy: "\n")[3]), "ctx: 5%")
        // Claude's focused software cursor inverts the first suggestion
        // glyph, while the remaining placeholder is DIM.
        terminal.feed(text: "\u{1b}[2;1H\u{1b}[2K❯\u{00a0}\u{1b}[7ms\u{1b}[0;2muggestion\u{1b}[0m\u{1b}[2;3H")
        let focused = try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal))
        XCTAssertEqual(focused.cursorColumn, 2)
        XCTAssertEqual(focused.screenEvidence?.cells[1][2].style, 8)
        XCTAssertEqual(focused.screenEvidence?.cells[1][3].style, 32)
        XCTAssertEqual(AgentComposerEvidence.safety(provider: "claude", visibleText: focused.text,
            cursorRow: focused.cursorRow, cursorColumn: focused.cursorColumn, cursorVisible: focused.cursorVisible,
            requireEmpty: true, queueWhenWorking: false, screen: focused.screenEvidence), .readyReturn)
        terminal.feed(text: "\u{1b}[2;1H\u{1b}[2K❯\u{00a0}typed")
        let typed = try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal))
        XCTAssertEqual(typed.cursorColumn, 7)
        XCTAssertEqual(typed.currentInputLine, "❯\u{00a0}typed")
        XCTAssertEqual(typed.screenEvidence?.cells[1][2].style, 0)
        XCTAssertEqual(AgentComposerEvidence.safety(provider: "claude", visibleText: typed.text,
            cursorRow: typed.cursorRow, cursorColumn: typed.cursorColumn, cursorVisible: typed.cursorVisible,
            requireEmpty: true, queueWhenWorking: false, screen: typed.screenEvidence), .occupied)
        terminal.feed(text: "\u{1b}[?2026hpartial")
        XCTAssertNil(AgentSessionSourceFactory.terminalCapture(terminal))
        terminal.feed(text: "\u{1b}[?2026l\u{1b}[?1049hother\u{1b}[?25l")
        let alternate = try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal))
        XCTAssertEqual(alternate.screenEvidence?.isAlternate, true)
        XCTAssertEqual(alternate.cursorVisible, false)
    }

    /// Claude marks its current question tab only by its background. The
    /// local grid's text loses it; the prompt text an action inspection
    /// reads keeps it, as a tmux capture's SGR does, so a terminal moving to
    /// an alike question's tab shows another prompt.
    @MainActor
    func testTheLocalGridsPromptTextKeepsClaudesHighlightedTab() throws {
        let rule = String(repeating: "─", count: 60)
        func dialog(_ bar: String) -> String {
            [rule, bar, "", "Which database should the service use?", "", "❯ 1. Postgres", "     Transactional.",
             "  2. SQLite", "     Embedded.", "  3. Type something.", rule, "  4. Chat about this", "",
             "Enter to select · Tab/Arrow keys to navigate · Esc to cancel"].joined(separator: "\r\n")
        }
        func capture(_ bar: String) throws -> AgentSessionSourceFactory.PaneCapture {
            let terminal = Terminal(delegate: AgentComposerTerminalDelegate(), options: TerminalOptions(cols: 60, rows: 14, scrollback: 10))
            terminal.feed(text: "\u{1b}[2J\u{1b}[H" + dialog(bar))
            XCTAssertNil(try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal)).promptText, "only actions read it")
            return try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal, styled: true))
        }
        func observe(_ text: String) throws -> AgentPromptObservationResult {
            try XCTUnwrap(AgentPromptGrammar.observe(try XCTUnwrap(
                AgentPromptObservationRequest(providerID: .claude, visibleText: text, currentCursorLine: nil))))
        }
        let shown = try capture("← \u{1b}[38;5;16m\u{1b}[48;5;153m ☐ Database \u{1b}[39m\u{1b}[49m ☐ Features  ✔ Submit  →")
        let moved = try capture("←  ☐ Database \u{1b}[38;5;16m\u{1b}[48;5;153m ☐ Features \u{1b}[39m\u{1b}[49m ✔ Submit  →")
        XCTAssertEqual(shown.text, moved.text, "the plain grid reads both alike")
        let first = try observe(try XCTUnwrap(shown.promptText)), second = try observe(try XCTUnwrap(moved.promptText))
        XCTAssertEqual(first.identity, try observe(shown.text).identity, "the styled text reads the same rows")
        XCTAssertEqual(first.signature, try observe(shown.text).signature)
        XCTAssertTrue(first.isSameQuestion(identity: first.identity, placement: first.placement))
        XCTAssertFalse(second.isSameQuestion(identity: first.identity, placement: first.placement),
                       "another terminal moved to the alike question's tab")
        XCTAssertTrue(try XCTUnwrap(first.placement).contains("tab=1"))
        XCTAssertTrue(try XCTUnwrap(second.placement).contains("tab=2"))

        let terminal = Terminal(delegate: AgentComposerTerminalDelegate(), options: TerminalOptions(cols: 20, rows: 2, scrollback: 10))
        terminal.feed(text: "\u{1b}[41ma\u{1b}[101mb\u{1b}[48;2;1;2;3mc\u{1b}[7md\u{1b}[0me\r\n\u{1b}[48;5;200m界x")
        XCTAssertEqual(try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(terminal, styled: true)).promptText,
                       "\u{1b}[0;41ma\u{1b}[0;101mb\u{1b}[0;48;2;1;2;3mc\u{1b}[0;7;48;2;1;2;3md\u{1b}[0me"
                       + String(repeating: " ", count: 15) + "\n\u{1b}[0;48;5;200m界x\u{1b}[0m" + String(repeating: " ", count: 17),
                       "16 colours as written; a wide glyph's continuation holds no cell")

        // A grid whose backgrounds change at every cell keeps its bottom
        // whole rows within the 16 KiB bound.
        let busy = Terminal(delegate: AgentComposerTerminalDelegate(), options: TerminalOptions(cols: 200, rows: 50, scrollback: 10))
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        busy.feed(text: (0..<50).map { row in
            (0..<200).map { "\u{1b}[\($0 % 2 == 0 ? 41 : 42)m\($0 == 0 ? letters[row % 26] : "x")" }.joined()
        }.joined(separator: "\r\n"))
        let bounded = try XCTUnwrap(AgentSessionSourceFactory.terminalCapture(busy, styled: true)?.promptText)
        let kept = bounded.components(separatedBy: "\n")
        XCTAssertEqual(kept.count, 10, "each row takes 1,604 bytes")
        XCTAssertEqual(bounded.utf8.count, 10 * 1_604 + 9)
        XCTAssertTrue(kept.first?.hasPrefix("\u{1b}[0;41mO\u{1b}[0;42mx") == true, "row 40 is the oldest kept")
        XCTAssertTrue(kept.last?.hasPrefix("\u{1b}[0;41mX") == true)
        XCTAssertTrue(kept.allSatisfy { $0.hasSuffix("\u{1b}[0;42mx\u{1b}[0m") })
    }

    /// A source reads a local grid's backgrounds for its prompt inspection
    /// only, raw and in inline tmux's rendered pane, and the endpoint asks
    /// for that one only for Claude, the one provider that reads them.
    @MainActor
    func testOnlyClaudesPromptInspectionReadsTheLocalGridsBackgrounds() async throws {
        let rule = String(repeating: "─", count: 60)
        let dialog = [rule, "← \u{1b}[48;5;153m ☐ Database \u{1b}[49m ☐ Features  ✔ Submit  →", "",
            "Which database should the service use?", "", "❯ 1. Postgres", "     Transactional.", "  2. SQLite",
            "     Embedded.", "  3. Type something.", rule, "  4. Chat about this", "",
            "Enter to select · Tab/Arrow keys to navigate · Esc to cancel"].joined(separator: "\r\n")
        let profile = SwipePadProfile(id: UUID(), name: "Claude", matchProcess: "claude", bindings: [:], isBuiltIn: false)
        let session = SSHSession(host: Host(name: "fixture", address: "192.0.2.1", port: 22, user: "fixture")) // never connected
        for inline in [false, true] {
            let view = TesseraResponderAwareTerminalView(frame: CGRect(x: 0, y: 0, width: 1_200, height: 800))
            let box = TerminalBox(traceLabel: "prompt-grid")
            box.view = view
            let terminal = view.getTerminal()
            XCTAssertGreaterThanOrEqual(terminal.cols, 60)
            terminal.feed(text: "\u{1b}[2J\u{1b}[\(terminal.rows - 13);1H" + dialog)
            let tmux = TmuxController(controlPath: inline ? .inline : .sideChannel)
            var wire: [String] = []
            if inline {
                tmux.feedTerminal = { _ in }
                tmux.sendBytes = { wire.append(String(decoding: $0, as: UTF8.self)) }
                var replies = 1
                // Answer, empty, each reply the controller owes.
                func answerOwed() {
                    for _ in 0..<20 where tmux._debugPendingCommandCount > 0 {
                        replies += 1
                        tmux.ingest(Array("%begin 0 \(replies) 1\r\n%end 0 \(replies) 1\r\n".utf8))
                    }
                }
                tmux.ingest(Array("\u{1B}P1000p%begin 0 1 0\r\n%end 0 1 0\r\n".utf8))
                answerOwed()
                tmux.ingest(Array("%window-add @1\r\n".utf8))
                answerOwed()
                tmux.ingest(Array("%output %10 boot\r\n".utf8))
                // The rendered pane subscribes to its metadata on a later
                // turn; answer that too, so the inspection's query is the
                // next one answered.
                for _ in 0..<500 where !tmux._debugPendingCommands.contains(where: { $0.hasPrefix("refresh-client -B") }) {
                    await Task.yield()
                }
                XCTAssertTrue(tmux._debugPendingCommands.contains { $0.hasPrefix("refresh-client -B") }, "\(wire)")
                answerOwed()
                XCTAssertEqual(tmux._debugPendingCommands, [])
                XCTAssertEqual(tmux.renderedPaneId, PaneId(10))
            }
            let id = UUID()
            let source = AgentSessionSourceFactory.make(sessionID: id, hostName: "fixture", baseTransportLabel: "ssh",
                tmux: tmux, terminalBox: box, tmuxSessionName: { inline ? "rig" : nil }, profiles: { [profile] },
                rawProcessProvider: { .init(processNames: ["claude"], processIDs: [42]) },
                sessionCommands: AppleSessionCommandFacade(session: session, tmux: tmux), rawSend: { _ in })
            let location = AgentLocation(sessionID: id, hostName: "fixture", transportLabel: "ssh",
                tmuxSessionName: inline ? "rig" : nil, windowID: inline ? 1 : nil, windowName: nil, paneID: inline ? 10 : nil)
            func inspect(_ provider: AgentProviderID) async throws -> AgentProbeTarget {
                let sent = wire.count
                let task = Task { @MainActor in await AppleAgentPromptCapture.inspection(provider, source)(location, nil) }
                if inline {
                    for _ in 0..<500 where !wire.dropFirst(sent).contains(where: { $0.hasPrefix("display-message") }) {
                        await Task.yield()
                    }
                    XCTAssertEqual(wire.dropFirst(sent).filter { $0.hasPrefix("display-message") }.count, 1, "\(wire)")
                    XCTAssertEqual(tmux._debugPendingCommands.map { $0.hasPrefix("display-message") }, [true], "\(wire)")
                    tmux.ingest(Array("%begin 0 \(60 + sent) 1\r\n@1\t100\tclaude\t\tmain\r\n%end 0 \(60 + sent) 1\r\n".utf8))
                }
                let target = await task.value
                return try XCTUnwrap(target, "inline=\(inline) \(provider)")
            }
            let claude = try await inspect(.claude), codex = try await inspect(.codex)
            XCTAssertNil(codex.promptText, "inline=\(inline)")
            XCTAssertFalse(try XCTUnwrap(claude.visibleText).contains("\u{1b}"))
            let request = try XCTUnwrap(AppleAgentPromptCapture.request(.claude, claude))
            XCTAssertTrue(request.visibleText.contains("← \u{1b}[0;48;5;153m ☐ Database \u{1b}[0m ☐ Features"), "inline=\(inline)")
            let observed = try XCTUnwrap(AgentPromptGrammar.observe(request), "inline=\(inline)")
            XCTAssertTrue(try XCTUnwrap(observed.placement).contains("tab=1"), "inline=\(inline)")
            withExtendedLifetime(view) {}
        }
    }

    /// The endpoint reads a Claude thread's screen through its source's
    /// prompt inspection, for an action and for the live watch alike, and
    /// another provider's through the plain one.
    @MainActor
    func testTheEndpointReadsOnlyClaudesScreensThroughThePromptInspection() async throws {
        let rule = String(repeating: "─", count: 60)
        func dialog(_ bar: String) -> String {
            [rule, bar, "", "Which database should the service use?", "", "❯ 1. Postgres", "     Transactional.",
             "  2. SQLite", "     Embedded.", "  3. Type something.", rule, "  4. Chat about this", "",
             "Enter to select · Tab/Arrow keys to navigate · Esc to cancel"].joined(separator: "\n")
        }
        let plain = dialog("←  ☐ Database  ☐ Features  ✔ Submit  →")
        let styled = dialog("← \u{1b}[0;48;5;153m ☐ Database \u{1b}[0m ☐ Features  ✔ Submit  →")
        for (provider, profile, process) in [(AgentProviderID.claude, SwipePadProfile.builtInClaudeCode, "claude"),
                                             (.codex, .builtInCodexCLI, "codex")] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-prompt-inspection-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(runtime: AgentCenterRuntime(),
                metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            let hostID = UUID(), registrationID = UUID()
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("inspection-fixture")!, transport: .ssh,
                tmuxSession: nil, windowID: nil, paneID: nil, agentPID: 42, capabilities: [.observe, .promptAnswer])
            let threadID = AgentThreadID(hostID: hostID, providerID: provider, providerSessionID: "inspection-fixture")!
            let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: "ssh",
                tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
            var reads: [String] = []
            func target(_ promptText: String?) -> AgentProbeTarget {
                AgentProbeTarget(location: location, processNames: [process], processIDs: [42], visibleText: plain,
                    promptText: promptText, bracketedPasteEnabled: false)
            }
            let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                inspectInputTarget: { _, _ in reads.append("plain"); return target(nil) },
                inspectPromptTarget: { _, _ in reads.append("styled"); return target(styled) },
                send: { _, _ in false }, jump: { _ in })
            let session = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture", source: source,
                profiles: { [profile] }, carrierGeneration: 1)
            let thread = AppleAgentThreadRoute(registrationID: registrationID, location: location,
                profile: profile, binding: binding, sourceIdentity: "fixture")
            coordinator.sessionRoutes[binding.liveSessionID] = session
            coordinator.threadRoutes[threadID] = thread
            let expected = provider == .claude ? "styled" : "plain"

            let adapter = coordinator.makeTerminalAdapter(threadID: threadID, session: session, thread: thread)
            let inspection = try await adapter.inspect(binding: binding)
            XCTAssertEqual(Set(reads), [expected], "\(provider)")
            let visible = try XCTUnwrap(inspection.promptRequest?.visibleText, "\(provider)")
            XCTAssertEqual(visible.contains("\u{1b}[0;48;5;153m ☐ Database \u{1b}[0m"), provider == .claude, "\(provider)")
            if provider == .claude {
                XCTAssertTrue(try XCTUnwrap(inspection.promptScreen?.placement).contains("tab=1"))
            }

            reads = []
            coordinator.livePromptLifecycleSequences[threadID] = 1
            coordinator.livePromptFrameTimes[threadID] = .now
            coordinator.startLivePromptWatch(threadID)
            for _ in 0..<200 where reads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            coordinator.cancelLivePromptWatch(threadID)
            XCTAssertFalse(reads.isEmpty, "the watch read the screen")
            XCTAssertEqual(Set(reads), [expected], "\(provider)'s watch")
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testMultilineSendWaitsForPhysicalCursorThroughEveryTransport() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for provider in [AgentProviderID.codex, .claude] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("multiline-test")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                let thread = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "multiline-test")!
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "first\n\nsecond\n", queueWhenWorking: false)!
                let marker = provider == .claude ? "❯\u{00a0}" : "› "
                let footer = provider == .claude ? "────\nctx:6%" : "\n95% context left"
                var sent: [Data] = []
                var keys: [AppleAgentTerminalKey] = []
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        let text = sent.isEmpty ? marker : marker + request.text
                        let visible = text + "\n" + footer
                        return .init(observation: .init(binding: binding, liveTail: visible),
                            composerText: sent.isEmpty ? marker : "", composerRow: sent.isEmpty ? 0 : 3, composerVisibleText: visible, composerCursorVisible: true)
                    }, sendText: { bytes, _, _, _ in sent.append(bytes); return true },
                    sendKey: { key, _, _ in keys.append(key); return true },
                    verifySubmission: { _, text, _ in
                        AgentComposerEvidence.presence(provider: provider.rawValue, visibleText: marker + "\n" + footer,
                            cursorLine: marker, text: text, cursorRow: 0) == .absent
                    }, openExactBinding: { _ in .staleBinding }
                ))
                try await adapter.sendText(request)
                try await adapter.sendReturn(binding: binding)
                try await adapter.verifySubmission(threadID: thread, binding: binding)
                XCTAssertEqual(sent, [Data(request.text.utf8)])
                XCTAssertEqual(keys, [.return])
            }
        }
    }

    @MainActor
    func testBridgePublishesPendingBeforePreparationAndDoesNotWriteOnPreparationFailure() async throws {
        for scenario in ["success", "failure", "cancelled"] {
            let core = AgentCenterRuntime()
            let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil)
            let thread = makeThreadID()
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("pending")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello pending", queueWhenWorking: false)!
            var accepted = false
            var prepared = false
            var writes = 0
            var notSent: [AgentActionError] = []
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    XCTAssertTrue(prepared)
                    let line = "❯ " + (writes > 0 ? request.text : "")
                    return .init(observation: .init(binding: binding, liveTail: line + "\n────\nctx:6%  Fable 5.1"), composerText: line, composerRow: 0, composerCursorVisible: true)
                }, sendText: { _, _, _, _ in writes += 1; return true }, sendKey: { _, _, _ in true },
                verifySubmission: { _, _, _ in true },
                openExactBinding: { _ in .staleBinding }
            ))
            let result = await bridge.submit(request, terminal: adapter, prepareReceipt: { lease in
                XCTAssertTrue(accepted)
                XCTAssertEqual(writes, 0)
                if scenario == "failure" { throw AgentActionError.unavailable }
                if scenario == "cancelled" { throw CancellationError() }
                prepared = true
                try await core.armOutgoing(lease, freshPage: AgentProjectionPage(sourceIdentity: "1:2:0:1", records: [], cursor: nil, hasMore: false)!)
            }, onAccepted: {
                accepted = true
                XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [.sending])
                XCTAssertEqual(writes, 0)
            }, onNotSent: { notSent.append($0.error) })
            XCTAssertTrue(accepted)
            if scenario == "success" {
                if case .failure(let error) = result { XCTFail("send failed: \(error)") }
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [.awaitingReceipt])
            } else {
                if case .success = result { XCTFail("unprepared send succeeded") }
                XCTAssertEqual(writes, 0)
                XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages ?? [], [],
                    "nothing was written, so no bubble waits for a receipt")
                XCTAssertEqual(notSent, [scenario == "failure" ? .unavailable : .cancelled])
            }
        }
    }

    @MainActor
    func testBothProvidersSubmitDraftMarginsThroughEveryTransportAdapter() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for provider in [AgentProviderID.codex, .claude] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("margin-test")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                let thread = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "margin-test")!
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "  hello world  ", queueWhenWorking: false)!
                let marker = provider == .claude ? "❯\u{00a0}" : "› "
                let footer = provider == .claude ? "────\nctx:6%  Fable 5.1\n⏵⏵ auto mode on (shift+tab to cycle)" : "\ngpt-6-astra high · /repo"
                var inserted = false
                var departed = false
                var checks = 0
                var sent: [Data] = []
                var keys: [AppleAgentTerminalKey] = []
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        let line = marker + (inserted && !departed ? request.text : "")
                        return .init(observation: .init(binding: binding, liveTail: line + "\n" + footer), composerText: line, composerRow: 0, composerCursorVisible: true)
                    },
                    sendText: { bytes, _, _, _ in sent.append(bytes); inserted = true; return true },
                    sendKey: { key, _, _ in keys.append(key); return true },
                    verifySubmission: { _, text, _ in
                        checks += 1
                        departed = checks >= 3
                        let line = marker + (departed ? "" : request.text)
                        return AgentComposerEvidence.presence(provider: provider.rawValue,
                            visibleText: line + "\n" + footer, cursorLine: line, text: text) == .absent
                    },
                    openExactBinding: { _ in .staleBinding }
                ))
                try await adapter.sendText(request)
                try await adapter.sendReturn(binding: binding)
                try await adapter.verifySubmission(threadID: thread, binding: binding)
                XCTAssertEqual(sent, [Data(request.text.utf8)], "comparison must not rewrite submitted text")
                XCTAssertEqual(keys, [.return])
                XCTAssertEqual(checks, 0, "delivery must not wait for rendered draft departure")
            }
        }
    }

    @MainActor
    func testBusySubmissionUsesSharedQueueKeyAndRechecksComposerBeforeSending() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for queue in [false, true] {
            for scenario in ["busy", "became-idle", "menu-opened"] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("queue-test")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "queue-test")!
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello world", queueWhenWorking: queue)!
                var inserted = false
                let submissionPhase = OSAllocatedUnfairLock(initialState: false)
                var keys: [AppleAgentTerminalKey] = []
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        let draft = !inserted ? "" : "hello world"
                        let submitting = submissionPhase.withLock { $0 }
                        let footer = submitting && scenario == "became-idle" ? "gpt-5.6 low · /repo" : "tab to queue message 97% context left"
                        return .init(observation: .init(binding: binding, liveTail: "› \(draft)\n\n\(footer)"), composerText: "› \(draft)", queueSupported: true, composerRow: 0, composerCursorVisible: !(submitting && scenario == "menu-opened"))
                    },
                    sendText: { _, _, _, _ in inserted = true; return true },
                    sendKey: { key, _, _ in keys.append(key); return true },
                    verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }
                ), readinessWindow: .milliseconds(200), readinessInterval: .milliseconds(20))
                try await adapter.sendText(request)
                submissionPhase.withLock { $0 = true }
                if scenario == "menu-opened" {
                    do { try await adapter.sendReturn(binding: binding); XCTFail("menu received submit key") }
                    catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                    XCTAssertTrue(keys.isEmpty)
                } else {
                    try await adapter.sendReturn(binding: binding)
                    XCTAssertEqual(keys, [queue ? .tab : .return], "normal Send must steer; only explicit queue uses Tab")
                    try await adapter.verifySubmission(threadID: thread, binding: binding)
                }
            }
            }
        }
    }

    /// A `!` send leaves Codex (0.169) in shell mode: no `›` glyph, only the
    /// command. Send presses Return there; Queue is refused before typing,
    /// since no key queues a shell command.
    @MainActor
    func testBangSendReturnsInShellModeAndQueueIsRefusedBeforeTyping() async throws {
        for queue in [false, true] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("bang-test")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "bang-test")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "!echo hi", queueWhenWorking: queue)!
            var inserted = false
            var writes = 0
            var keys: [AppleAgentTerminalKey] = []
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    let screen = inserted ? "! echo hi\n\n  gpt-6-sol default · /repo\n                 Shell mode" : "› \n\ngpt-6-sol default · /repo"
                    return .init(observation: .init(binding: binding, liveTail: screen), composerText: inserted ? "! echo hi" : "› ",
                                 queueSupported: true, composerRow: 0, composerCursorVisible: true)
                },
                sendText: { _, _, _, _ in writes += 1; inserted = true; return true },
                sendKey: { key, _, _ in keys.append(key); return true },
                verifySubmission: { _, _, _ in true }, openExactBinding: { _ in .staleBinding }
            ), readinessWindow: .milliseconds(200), readinessInterval: .milliseconds(20))
            if queue {
                do { try await adapter.sendText(request); XCTFail("a queued shell command was typed") }
                catch {
                    let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten)
                    XCTAssertEqual(refusal.reason, "input-policy")
                    XCTAssertFalse(refusal.allowsSendAnyway)
                }
                XCTAssertEqual(writes, 0)
            } else {
                try await adapter.sendText(request)
                try await adapter.sendReturn(binding: binding)
                XCTAssertEqual(writes, 1)
            }
            XCTAssertEqual(keys, queue ? [] : [.return])
        }
    }

    @MainActor
    func testTerminalSendUsesFreshInputGuardWithoutWaitingForDraftRendering() async throws {
        for scenario in ["already-present", "unchanged", "wrapped"] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("composer-test")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "composer-test")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello world", queueWhenWorking: false)!
            var inserted = false
            var writes = 0
            var returns = 0
            var completionChecks = 0
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    let rendered = scenario == "already-present" || (scenario == "wrapped" && inserted)
                    let screen = rendered ? "› hello\n  world\n\ngpt-5.6 low · /repo" : "› \n\ngpt-5.6 low · /repo"
                    return .init(observation: .init(binding: binding, liveTail: screen), composerText: rendered ? "world" : "› ", composerRow: rendered ? 1 : 0, composerCursorVisible: true)
                },
                sendText: { _, _, _, _ in writes += 1; inserted = true; return true },
                sendKey: { _, _, _ in returns += 1; return true },
                verifySubmission: { _, _, _ in completionChecks += 1; return completionChecks >= 3 },
                openExactBinding: { _ in .staleBinding }
            ), readinessWindow: .milliseconds(200), readinessInterval: .milliseconds(20))
            if scenario != "already-present" {
                try await adapter.sendText(request)
                try await adapter.sendReturn(binding: binding)
                try await adapter.verifySubmission(threadID: thread, binding: binding)
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(returns, 1)
                XCTAssertEqual(completionChecks, 0)
            } else {
                do { try await adapter.sendText(request); XCTFail("stale composer accepted") }
                catch {
                    XCTAssertEqual((error as? AppleAgentSendNotWritten)?.error, .terminalDraft)
                    XCTAssertEqual((error as? AppleAgentSendNotWritten)?.reason, "composer-occupied")
                }
                do { try await adapter.sendReturn(binding: binding); XCTFail("unverified Return accepted") }
                catch { XCTAssertEqual(error as? AgentActionError, .verificationFailed) }
                XCTAssertEqual(writes, 0)
                XCTAssertEqual(returns, 0)
            }
        }
    }

    @MainActor
    func testSendWaitsOutAnUnsettledComposerThenWritesExactlyOnce() async throws {
        // A working Claude redraws its composer and tmux discards captures
        // whose cursor moved; neither may fail a send that is about to be ready.
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            for provider in [AgentProviderID.claude, .codex] {
                let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                    incarnation: AgentIncarnationToken("settle-test")!, transport: transport,
                    tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
                let thread = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "settle-test")!
                let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "ok close it?", queueWhenWorking: false)!
                let marker = provider == .claude ? "❯\u{00a0}" : "› "
                let footer = provider == .claude ? "────\nctx:6%  Fable 5.1" : "\ngpt-6-astra high · /repo"
                var inspections = 0, writes = 0
                var keys: [AppleAgentTerminalKey] = []
                let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                    inspect: { _ in
                        inspections += 1
                        // 1: capture discarded, 2: cursor hidden mid-redraw,
                        // 3: a blank capture as the endpoint builds it, then the
                        // settled empty composer.
                        if writes == 0 && inspections == 1 { throw AppleAgentInspectionUnavailable.capture }
                        let line = marker + (writes > 0 ? request.text : "")
                        let visible = line + "\n" + footer
                        if writes == 0 && inspections == 3 {
                            return .init(observation: .init(binding: binding, liveTail: "\n\n"), composerVisibleText: "\n\n", composerCursorVisible: true)
                        }
                        return .init(observation: .init(binding: binding, liveTail: visible), composerText: line, composerRow: 0,
                            composerColumn: 2, composerVisibleText: visible, composerCursorVisible: !(writes == 0 && inspections == 2))
                    }, sendText: { _, _, _, _ in writes += 1; return true },
                    sendKey: { key, _, _ in keys.append(key); return true },
                    verifySubmission: { _, _, _ in true },
                    openExactBinding: { _ in .staleBinding }
                ), readinessWindow: .seconds(2), readinessInterval: .milliseconds(10))
                try await adapter.sendText(request)
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(inspections, 4, "three unsettled frames, then one ready frame")
                try await adapter.sendReturn(binding: binding)
                try await adapter.verifySubmission(threadID: thread, binding: binding)
                XCTAssertEqual(writes, 1, "retries re-inspect; they never replay the text")
                XCTAssertEqual(keys, [.return])
            }
        }
    }

    @MainActor
    func testPersistentlyUnreadyComposerIsRefusedWithoutAnyWrite() async throws {
        for scenario in ["cursor-hidden", "capture-unavailable", "prompt-visible", "composer-occupied"] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("refuse-test")!, transport: .moshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "refuse-test")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello", queueWhenWorking: false)!
            var inspections = 0, writes = 0
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    inspections += 1
                    if scenario == "capture-unavailable" { throw AppleAgentInspectionUnavailable.capture }
                    let line = scenario == "composer-occupied" ? "❯ typed in the terminal" : "❯ "
                    let visible = line + "\n────\nctx:6%  Fable 5.1"
                    let prompt = scenario == "prompt-visible"
                        ? AgentAuthoritativePrompt(signature: "sig", options: [], cursorOwned: true, visiblyBlocking: true) : nil
                    return .init(observation: .init(binding: binding, liveTail: visible, prompt: prompt), composerText: line,
                        composerRow: 0, composerColumn: 2, composerVisibleText: visible, composerCursorVisible: scenario != "cursor-hidden")
                }, sendText: { _, _, _, _ in writes += 1; return true },
                sendKey: { _, _, _ in true }, verifySubmission: { _, _, _ in true },
                openExactBinding: { _ in .staleBinding }
            ), readinessWindow: .milliseconds(300), readinessInterval: .milliseconds(50))
            let started = ContinuousClock.now
            do { try await adapter.sendText(request); XCTFail("\(scenario) was written") }
            catch {
                let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten, "\(scenario) must be reported as not written")
                XCTAssertEqual(refusal.reason, scenario == "capture-unavailable" ? "target-unproven" : scenario)
                if scenario == "capture-unavailable" { XCTAssertFalse(refusal.allowsSendAnyway) }
                XCTAssertEqual(refusal.error, scenario == "composer-occupied" ? .terminalDraft : .inputNotReady)
                XCTAssertEqual(refusal.attempts, inspections)
                XCTAssertGreaterThan(refusal.attempts, 1, "an unready surface is re-inspected before giving up")
                if let shape = refusal.shape { XCTAssertFalse(shape.contains("typed"), "diagnostics never carry cell text") }
            }
            XCTAssertLessThan(started.duration(to: .now), .seconds(2), "the window is bounded")
            XCTAssertEqual(writes, 0)
        }
    }

    func testBindingReplacedJustBeforeTheWriteIsReportedAsATerminalChange() async throws {
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("fence-test")!, transport: .moshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        let replacement = AgentTerminalBinding(liveSessionID: binding.liveSessionID, carrierGeneration: 2,
            incarnation: AgentIncarnationToken("fence-test")!, transport: .moshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "fence-test")!
        let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello", queueWhenWorking: false)!
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in
                let visible = "❯ \n────\nctx:6%  Fable 5.1"
                return .init(observation: .init(binding: binding, liveTail: visible), composerText: "❯ ",
                    composerRow: 0, composerColumn: 2, composerVisibleText: visible, composerCursorVisible: true)
            }, sendText: { _, _, _, _ in writes.withLock { $0 += 1 }; return true },
            sendKey: { _, _, _ in true }, verifySubmission: { _, _, _ in true },
            openExactBinding: { _ in .staleBinding }
        ), readinessWindow: .milliseconds(300), readinessInterval: .milliseconds(50))
        do {
            try await adapter.sendText(request, beforeWrite: { await adapter.replaceBinding(replacement) })
            XCTFail("a send whose terminal was replaced was written")
        } catch {
            let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten, "refused before any byte, so not ambiguous")
            XCTAssertEqual(refusal.reason, "fence")
            XCTAssertEqual(refusal.error, .staleBinding, "a replaced terminal reads as changed, not as unable to take input")
        }
        XCTAssertEqual(writes.withLock { $0 }, 0)
    }

    @MainActor
    func testSlowDispatchBookkeepingEarnsOneFreshComposerCheck() async throws {
        for slow in [false, true] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("dispatch-test")!, transport: .sshTmux,
                tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
            let thread = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "dispatch-test")!
            let request = AgentTextSendRequest(threadID: thread, binding: binding, text: "hello", queueWhenWorking: false)!
            var inspections = 0, writes = 0, typedInTerminal = false
            let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
                inspect: { _ in
                    inspections += 1
                    let line = typedInTerminal ? "❯ typed in the terminal" : "❯ "
                    let visible = line + "\n────\nctx:6%  Fable 5.1"
                    return .init(observation: .init(binding: binding, liveTail: visible), composerText: line,
                        composerRow: 0, composerColumn: 2, composerVisibleText: visible, composerCursorVisible: true)
                }, sendText: { _, _, _, _ in writes += 1; return true },
                sendKey: { _, _, _ in true }, verifySubmission: { _, _, _ in true },
                openExactBinding: { _ in .staleBinding }
            ), readinessWindow: .seconds(1), readinessInterval: .milliseconds(250))
            do {
                try await adapter.sendText(request, beforeWrite: {
                    guard slow else { return }
                    // A busy runtime actor (longer than one readiness interval);
                    // the user types in the terminal meanwhile.
                    try await Task.sleep(for: .milliseconds(400))
                    await MainActor.run { typedInTerminal = true }
                })
                XCTAssertFalse(slow, "a composer that changed during a slow dispatch was written")
                XCTAssertEqual(inspections, 1, "a prompt dispatch reuses the readiness proof")
                XCTAssertEqual(writes, 1)
            } catch {
                XCTAssertTrue(slow, "a prompt dispatch was refused: \(error)")
                let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten)
                XCTAssertEqual(refusal.reason, "composer-occupied")
                XCTAssertEqual(refusal.attempts, inspections - 1, "only the fresh check after dispatch refused")
                XCTAssertGreaterThan(refusal.attempts, 1, "one redraw frame after a slow dispatch is re-inspected")
                XCTAssertEqual(writes, 0)
            }
        }
    }

    @MainActor
    func testEndpointRefusesTextItCannotEncodeBeforeAnyWrite() async throws {
        // A binding without an agent process fails the route check; one with
        // it reaches the input policy.
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] { for agentPID: Int? in [42, nil] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-send-policy-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(runtime: AgentCenterRuntime(),
                metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            let tmux = transport == .sshTmux || transport == .moshTmux
            let hostID = UUID(), registrationID = UUID()
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("policy-fixture")!, transport: transport,
                tmuxSession: tmux ? "rig" : nil, windowID: tmux ? "1" : nil, paneID: tmux ? "2" : nil,
                agentPID: agentPID, capabilities: [.observe, .send])
            let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "policy-fixture")!
            let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: transport.rawValue,
                tmuxSessionName: tmux ? "rig" : nil, windowID: tmux ? 1 : nil, windowName: tmux ? "rig" : nil,
                paneID: tmux ? 2 : nil)
            var writes = 0
            let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in
                    AgentProbeTarget(location: location, processNames: ["codex"], processIDs: [42],
                        visibleText: "› \n\ngpt-5.4 default · /tmp", currentInputLine: "› ",
                        cursorRow: 0, cursorColumn: 2, cursorVisible: true, bracketedPasteEnabled: true)
                }, send: { _, _ in writes += 1; return true }, sendKey: { _, _ in true }, jump: { _ in },
                validatedRemoteDirectories: { _ in [] }, supportsTmuxLaunch: { tmux }, launchAgent: { _ in throw AgentActionError.unavailable })
            let session = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture", source: source,
                profiles: { [.builtInCodexCLI] }, carrierGeneration: 1)
            let thread = AppleAgentThreadRoute(registrationID: registrationID, location: location,
                profile: .builtInCodexCLI, binding: binding, sourceIdentity: "fixture")
            coordinator.sessionRoutes[binding.liveSessionID] = session
            coordinator.threadRoutes[threadID] = thread
            let adapter = coordinator.makeTerminalAdapter(threadID: threadID, session: session, thread: thread)
            // Codex takes an image path as one paste event, capped at 1,000 scalars.
            let longImage = "\"/tmp/" + String(repeating: "a", count: 1_100) + ".png\""
            let request = AgentTextSendRequest(threadID: threadID, binding: binding, text: longImage, queueWhenWorking: false)!
            do { try await adapter.sendText(request); XCTFail("\(transport.rawValue): unencodable text was written") }
            catch {
                let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten, "\(transport.rawValue): refused before any byte, so not ambiguous")
                XCTAssertEqual(refusal.reason, agentPID == nil ? "route" : "input-policy", transport.rawValue)
                XCTAssertEqual(refusal.error, agentPID == nil ? .staleBinding : .unavailable, transport.rawValue)
            }
            XCTAssertEqual(writes, 0)
            await coordinator.setExperimentEnabled(false)
        } }
    }

    /// An answer's permit is committed inside the endpoint's own send, its
    /// last step before the bytes go: one Core revoked since the answer's
    /// check stops them there, and a current one lets the same step write.
    @MainActor
    func testEndpointCommitsAnAnswersPermitBeforeItsBytes() async throws {
        let dialog = #"""
        ──────────────────────────────────────────────────────────────────────────────────────────────────────────────
         ☐ Database

        Which database should the service use for the new ledger?

        ❯ 1. Postgres (Recommended)
             Mature, transactional, already deployed.
          2. SQLite
             Embedded file, zero operations.
          3. DynamoDB
             Managed key-value store.
          4. Type something.
        ──────────────────────────────────────────────────────────────────────────────────────────────────────────────
          5. Chat about this

        Enter to select · ↑/↓ to navigate · Esc to cancel
        """#
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-answer-permit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AgentCenterV2Coordinator(runtime: AgentCenterRuntime(),
            metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
        await coordinator.setExperimentEnabled(true)
        let hostID = UUID(), registrationID = UUID()
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("permit-fixture")!, transport: .ssh,
            tmuxSession: nil, windowID: nil, paneID: nil, agentPID: 42, capabilities: [.observe, .promptAnswer])
        let threadID = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "permit-fixture")!
        let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: "ssh",
            tmuxSessionName: nil, windowID: nil, windowName: nil, paneID: nil)
        var writes: [String] = []
        let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in
                // The digit answers at once: the dialog is gone after it.
                AgentProbeTarget(location: location, processNames: ["claude"], processIDs: [42],
                    visibleText: writes.isEmpty ? dialog : "❯ ", bracketedPasteEnabled: false)
            }, send: { _, bytes in writes.append(String(decoding: bytes, as: UTF8.self)); return true },
            sendRefusal: { _, _ in nil }, sendKey: { _, _ in true }, jump: { _ in },
            validatedRemoteDirectories: { _ in [] }, supportsTmuxLaunch: { false }, launchAgent: { _ in throw AgentActionError.unavailable })
        let session = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture", source: source,
            profiles: { [.builtInClaudeCode] }, carrierGeneration: 1)
        let thread = AppleAgentThreadRoute(registrationID: registrationID, location: location,
            profile: .builtInClaudeCode, binding: binding, sourceIdentity: "fixture")
        coordinator.sessionRoutes[binding.liveSessionID] = session
        coordinator.threadRoutes[threadID] = thread
        let adapter = coordinator.makeTerminalAdapter(threadID: threadID, session: session, thread: thread)
        let screen = try XCTUnwrap(AgentPromptGrammar.observe(
            try XCTUnwrap(AgentPromptObservationRequest(providerID: .claude, visibleText: dialog, currentCursorLine: nil))))
        let request = try XCTUnwrap(AgentPromptAnswerRequest(threadID: threadID, binding: binding,
            actionToken: AgentPromptGrammar.actionToken(for: screen.signature), expectedSignature: screen.signature, optionID: "2"))
        let fresh = AgentTerminalObservation(binding: binding, liveTail: "Question")
        do {
            try await adapter.answer(request, freshObservation: fresh, screen: { $0.promptScreen }, commitWrite: { false })
            XCTFail("a revoked permit wrote")
        } catch {
            let refusal = try XCTUnwrap(error as? AppleAgentSendNotWritten, "\(error)")
            XCTAssertEqual(refusal.error, .stalePrompt)
            XCTAssertEqual(refusal.reason, "prompt-changed")
        }
        XCTAssertEqual(writes, [])
        try await adapter.answer(request, freshObservation: fresh, screen: { $0.promptScreen }, commitWrite: { true })
        XCTAssertEqual(writes, ["2"])
        await coordinator.setExperimentEnabled(false)
    }

    /// A source that refuses before its first byte (tmux left control mode)
    /// is not an unacknowledged write; open re-captures past a raced frame.
    @MainActor
    func testEndpointReportsTransportRefusalsAndRetriesOpenCaptures() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-send-transport-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(runtime: AgentCenterRuntime(),
                metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            let tmux = transport == .sshTmux || transport == .moshTmux
            let hostID = UUID(), registrationID = UUID()
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
                incarnation: AgentIncarnationToken("transport-fixture")!, transport: transport,
                tmuxSession: tmux ? "rig" : nil, windowID: tmux ? "1" : nil, paneID: tmux ? "2" : nil,
                agentPID: 42, capabilities: [.observe, .send])
            let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "transport-fixture")!
            let location = AgentLocation(sessionID: binding.liveSessionID, hostName: "fixture", transportLabel: transport.rawValue,
                tmuxSessionName: tmux ? "rig" : nil, windowID: tmux ? 1 : nil, windowName: tmux ? "rig" : nil,
                paneID: tmux ? 2 : nil)
            var writes = 0, captures = 0, jumps = 0
            var unsettled: Set<Int> = []
            var mismatchedSecondInspection = false
            let refusal: String? = tmux ? "not-in-tmux" : transport == .mosh ? "empty" : "tmux-location-mismatch"
            let source = AgentSessionSource(registrationID: registrationID, sessionID: binding.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in
                    captures += 1
                    if unsettled.contains(captures) { return nil }
                    return AgentProbeTarget(location: location, processNames: ["codex"],
                        processIDs: mismatchedSecondInspection && captures > 1 ? [77] : [42],
                        visibleText: "› \n\ngpt-5.4 default · /tmp", currentInputLine: "› ",
                        cursorRow: 0, cursorColumn: 2, cursorVisible: true, bracketedPasteEnabled: true)
                }, send: { _, _ in writes += 1; return refusal == nil }, sendRefusal: { _, _ in refusal },
                sendKey: { _, _ in true }, jump: { _ in jumps += 1 },
                validatedRemoteDirectories: { _ in [] }, supportsTmuxLaunch: { tmux }, launchAgent: { _ in throw AgentActionError.unavailable })
            let session = AppleAgentSessionRoute(hostID: hostID, hostDisplayLabel: "fixture", source: source,
                profiles: { [.builtInCodexCLI] }, carrierGeneration: 1)
            let thread = AppleAgentThreadRoute(registrationID: registrationID, location: location,
                profile: .builtInCodexCLI, binding: binding, sourceIdentity: "fixture")
            coordinator.sessionRoutes[binding.liveSessionID] = session
            coordinator.threadRoutes[threadID] = thread
            let adapter = coordinator.makeTerminalAdapter(threadID: threadID, session: session, thread: thread)
            let request = AgentTextSendRequest(threadID: threadID, binding: binding, text: "hello", queueWhenWorking: false)!
            do { try await adapter.sendText(request); XCTFail("\(transport.rawValue): a refused transport reported a write") }
            catch {
                let notWritten = try XCTUnwrap(error as? AppleAgentSendNotWritten, "\(transport.rawValue): refused before any byte, so not ambiguous")
                XCTAssertEqual(notWritten.reason, "transport-\(refusal!)", transport.rawValue)
                XCTAssertEqual(notWritten.error, refusal == "empty" ? .unavailable : .staleBinding, transport.rawValue)
            }
            XCTAssertEqual(writes, 0, transport.rawValue)
            // Open: the adapter's own capture (1) settles, then the
            // endpoint's re-capture races a redraw twice (2, 3) before it
            // settles.
            captures = 0
            unsettled = [2, 3]
            do { try await adapter.openTerminal(binding: binding) }
            catch { XCTFail("\(transport.rawValue): open refused a pane whose capture only raced a redraw: \(error)") }
            XCTAssertEqual(jumps, 1, "\(transport.rawValue): a raced capture must not read as a changed pane")
            XCTAssertEqual(captures, 4, transport.rawValue)
            captures = 0
            unsettled = [2, 3, 4]
            do { try await adapter.openTerminal(binding: binding); XCTFail("an unavailable second inspection opened the pane") }
            catch { XCTAssertEqual(error as? AgentActionError, .inputNotReady, transport.rawValue) }
            XCTAssertEqual(captures, 4, transport.rawValue)
            XCTAssertEqual(jumps, 1, transport.rawValue)
            captures = 0
            unsettled = []
            mismatchedSecondInspection = true
            do { try await adapter.openTerminal(binding: binding); XCTFail("a mismatched second inspection opened the pane") }
            catch { XCTAssertEqual(error as? AgentActionError, .staleBinding, transport.rawValue) }
            XCTAssertEqual(captures, 2, transport.rawValue)
            XCTAssertEqual(jumps, 1, transport.rawValue)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testBridgeWithdrawsTheBubbleOfASendRefusedBeforeItsFirstByte() async throws {
        let core = AgentCenterRuntime()
        let bridge = AppleAgentCenterRuntimeBridge(runtime: core, titleGenerator: nil)
        let thread = makeThreadID()
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("withdraw")!, transport: .moshTmux,
            tmuxSession: "rig", windowID: "@1", paneID: "%2", agentPID: 42, capabilities: [.observe, .send])
        await core.register(.init(id: thread, providerName: "Claude", availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let hidden = OSAllocatedUnfairLock(initialState: true)
        var writes = 0
        var notSent: [AgentActionError] = []
        let adapter = AppleAgentTerminalAdapter(binding: binding, operations: .init(
            inspect: { _ in
                let line = "❯ " + (writes > 0 ? "second try" : "")
                return .init(observation: .init(binding: binding, liveTail: line + "\n────\nctx:6%  Fable 5.1"), composerText: line,
                    composerRow: 0, composerCursorVisible: !hidden.withLock { $0 })
            }, sendText: { _, _, _, _ in writes += 1; return true }, sendKey: { _, _, _ in true },
            verifySubmission: { _, _, _ in true },
            openExactBinding: { _ in .staleBinding }
        ), readinessWindow: .milliseconds(200), readinessInterval: .milliseconds(20))
        let arm: (AgentActionLease) async throws -> Void = { lease in
            try await core.armOutgoing(lease, freshPage: AgentProjectionPage(sourceIdentity: "1:2:0:1", records: [], cursor: nil, hasMore: false)!)
        }
        let first = AgentTextSendRequest(threadID: thread, binding: binding, text: "first try", queueWhenWorking: false)!
        let refused = await bridge.submit(first, terminal: adapter, prepareReceipt: arm, onNotSent: { notSent.append($0.error) })
        guard case .failure(.inputNotReady) = refused else { return XCTFail("expected a not-ready refusal, got \(refused)") }
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(notSent, [.inputNotReady])
        XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages ?? [], [], "no receipt-unconfirmed bubble for an unsent message")
        // The lease is free again and the next send goes through normally.
        hidden.withLock { $0 = false }
        let second = AgentTextSendRequest(threadID: thread, binding: binding, text: "second try", queueWhenWorking: false)!
        let accepted = await bridge.submit(second, terminal: adapter, prepareReceipt: arm, onNotSent: { notSent.append($0.error) })
        if case .failure(let error) = accepted { XCTFail("retry failed: \(error)") }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(notSent, [.inputNotReady])
        XCTAssertEqual(bridge.threadSnapshots[thread]?.outgoingMessages?.map(\.status), [.awaitingReceipt])
    }

    @MainActor
    func testPresentationReturnsANotSentMessageWithoutLosingNewerText() {
        let model = AgentCenterV2PresentationModel()
        let thread = makeThreadID()
        XCTAssertEqual(model.returnUnsentText("first", for: thread), .restored)
        XCTAssertEqual(model.draftBinding(for: thread), "first")
        model.reportNotSent(.inputNotReady, reason: "cursor-hidden", providerName: "Claude", draft: .restored)
        XCTAssertEqual(model.capabilityNotice, "Not sent — Claude's input wasn't ready. Nothing was typed; your message is back in the box.")
        // The box already holds exactly the message: nothing is duplicated.
        XCTAssertEqual(model.returnUnsentText("first", for: thread), .restored)
        XCTAssertEqual(model.draftBinding(for: thread), "first")

        // Typed (or an attachment path appended) during the readiness wait.
        // A substring is not the message: "ok" inside newer text still returns.
        model.setDraft("looking good", for: thread)
        XCTAssertEqual(model.returnUnsentText("ok", for: thread), .merged)
        XCTAssertEqual(model.draftBinding(for: thread), "ok\n\nlooking good", "the unsent message returns above the newer text")
        model.reportNotSent(.terminalDraft, reason: "composer-occupied", providerName: nil, draft: .merged)
        XCTAssertEqual(model.capabilityNotice, "Not sent — the terminal already has unsent text in the agent's prompt. Nothing was typed; your message is back in the box above what you typed since.")

        // Whitespace alone is not a draft worth keeping.
        model.setDraft("  \n", for: thread)
        XCTAssertEqual(model.returnUnsentText("second", for: thread), .restored)
        XCTAssertEqual(model.draftBinding(for: thread), "second")

        // The send never cleared the box: typing that continued keeps the
        // message at its start, so nothing is duplicated; a box emptied or
        // replaced since still gets the message back.
        model.setDraft("second and more", for: thread)
        XCTAssertEqual(model.returnUnsentText("second", for: thread, boxWasCleared: false), .restored)
        XCTAssertEqual(model.draftBinding(for: thread), "second and more")
        model.setDraft("", for: thread)
        XCTAssertEqual(model.returnUnsentText("second", for: thread, boxWasCleared: false), .restored)
        XCTAssertEqual(model.draftBinding(for: thread), "second")
        model.setDraft("something else", for: thread)
        XCTAssertEqual(model.returnUnsentText("second", for: thread, boxWasCleared: false), .merged)
        XCTAssertEqual(model.draftBinding(for: thread), "second\n\nsomething else")

        // Wording shared with Android's agentNotSentNotice.
        model.reportNotSent(.unavailable, reason: "input-policy", providerName: "Codex", draft: .restored)
        XCTAssertEqual(model.capabilityNotice, "Not sent — this message can't be typed into Codex's prompt from here. Nothing was typed; your message is back in the box.")
        model.reportNotSent(.verificationFailed, reason: "receipt", providerName: "Claude", draft: .restored)
        XCTAssertEqual(model.capabilityNotice, "Not sent — delivery tracking couldn't start. Nothing was typed; your message is back in the box.")
        model.reportNotSent(.cancelled, reason: "receipt", providerName: "Claude", draft: .restored)
        XCTAssertEqual(model.capabilityNotice, "Not sent — the send was cancelled. Nothing was typed; your message is back in the box.")
        model.reportNotSent(.staleBinding, reason: "route", providerName: "Claude", draft: .restored)
        XCTAssertEqual(model.capabilityNotice, "Not sent — the terminal changed. Nothing was typed; your message is back in the box.")
    }

    func testGenericNotificationCarriesOnlyOpaqueRouteData() {
        let event = AgentAttentionEvent(
            threadID: makeThreadID(),
            routeToken: AgentRouteToken(rawValue: UUID(uuidString: "A11CE000-0000-4000-8000-000000000010")!),
            attention: .needsYou,
            deliveryGeneration: 7
        )

        let content = AppleAgentNotificationPolicy.content(for: event, presentation: .init())

        XCTAssertEqual(content.title, "Agent Needs Input")
        XCTAssertEqual(content.body, "Open Tessera to continue.")
        XCTAssertEqual(content.userInfo[AppleAgentNotificationPolicy.kindKey], AppleAgentNotificationPolicy.kind)
        XCTAssertEqual(content.userInfo[AppleAgentNotificationPolicy.routeTokenKey], event.routeToken.rawValue.uuidString)
        XCTAssertNil(content.userInfo["transcript"])
        XCTAssertFalse(content.userInfo.values.joined().contains(event.threadID.providerSessionID))
        let payload = content.userInfo.reduce(into: [AnyHashable: Any]()) { values, pair in
            values[AnyHashable(pair.key)] = pair.value
        }
        let route = AppleAgentNotificationPolicy.route(from: payload)
        XCTAssertEqual(route?.token, event.routeToken)
        XCTAssertEqual(route?.generation, event.deliveryGeneration)
    }

    func testBoundedPreviewStripsControlsBidiAndCapsLength() {
        let preview = AppleAgentNotificationPolicy.boundedPreview(
            "one\n\u{202E}two\u{0000} three four five",
            maximumCharacters: 12
        )

        XCTAssertEqual(preview, "one two thr…")
        XCTAssertLessThanOrEqual(preview.count, 12)
        XCTAssertFalse(preview.unicodeScalars.contains { $0.value < 0x20 })
        XCTAssertFalse(preview.unicodeScalars.contains { (0x202A...0x202E).contains($0.value) })
    }

    func testRouteParserRejectsLegacyAndRawThreadPayloads() {
        XCTAssertNil(AppleAgentNotificationPolicy.route(from: [
            "tessera.kind": "agent-needs-input",
            "tessera.session-id": UUID().uuidString,
        ]))
        XCTAssertNil(AppleAgentNotificationPolicy.route(from: [
            AppleAgentNotificationPolicy.kindKey: AppleAgentNotificationPolicy.kind,
            AppleAgentNotificationPolicy.routeTokenKey: "not-a-uuid",
        ]))
        XCTAssertNil(AppleAgentNotificationPolicy.route(from: [
            AppleAgentNotificationPolicy.kindKey: AppleAgentNotificationPolicy.kind,
            AppleAgentNotificationPolicy.routeTokenKey: UUID().uuidString,
        ]))
    }

    @MainActor
    func testColdStartInboxRetainsOnlyBoundedOpaqueRoutes() {
        let inbox = AppleAgentNotificationInbox.shared
        _ = inbox.consumeAll()
        let token = AgentRouteToken(rawValue: UUID())
        inbox.enqueue(.init(token: token, generation: 1))
        inbox.enqueue(.init(token: token, generation: 2))
        for generation in 3...12 {
            inbox.enqueue(.init(token: AgentRouteToken(rawValue: UUID()), generation: UInt64(generation)))
        }

        let routes = inbox.consumeAll()

        XCTAssertEqual(routes.count, 8)
        XCTAssertFalse(routes.contains { $0.token == token && $0.generation == 1 })
        XCTAssertTrue(routes.allSatisfy { $0.token.rawValue.uuidString.count == 36 })
    }

    func testMetadataSchemaRejectsTranscriptLikeFieldsAndRoundTripsOnlyAllowedFields() throws {
        let threadID = makeThreadID()
        let record = AppleAgentThreadMetadataRecord(
            threadID: threadID,
            lastReadRecordID: "record-9",
            routeToken: UUID(),
            pinnedTitle: "my review",
            lineage: .init(parentThreadID: makeThreadID(session: "parent"))
        )
        let data = try JSONEncoder().encode(AppleAgentMetadataRepository.Document(records: [record]))

        XCTAssertTrue(AppleAgentMetadataPersistencePolicy.allows(record))
        XCTAssertTrue(AppleAgentMetadataPersistencePolicy.encodedSchemaIsMetadataOnly(data))
        XCTAssertFalse(AppleAgentMetadataPersistencePolicy.encodedSchemaIsMetadataOnly(Data(#"{"transcriptPath":"/private/session.jsonl"}"#.utf8)))
    }

    func testMetadataRepositoryKeepsLineageAcrossReadAndRouteUpdates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppleAgentServicesTests.\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("metadata.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = AppleAgentMetadataRepository(fileURL: fileURL)
        let threadID = makeThreadID()
        let lineage = AgentThreadLineage(parentThreadID: makeThreadID(session: "parent"))

        try await repository.saveLineage(lineage, for: threadID)
        let routeToken = try await repository.routeToken(for: threadID)
        try await repository.save(.init(threadID: threadID, lastReadRecordID: "record-22", routeToken: routeToken.rawValue, pinnedTitle: "Pinned title"))

        let storedLineage = await repository.lineage(for: threadID)
        let resolvedThread = await repository.resolve(routeToken)
        XCTAssertEqual(storedLineage, lineage)
        XCTAssertEqual(resolvedThread, threadID)
        let metadata = await repository.metadata(for: threadID)
        XCTAssertEqual(metadata?.lastReadRecordID, "record-22")
        XCTAssertEqual(metadata?.pinnedTitle, "Pinned title")
        let stored = try Data(contentsOf: fileURL)
        XCTAssertTrue(AppleAgentMetadataPersistencePolicy.encodedSchemaIsMetadataOnly(stored))
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let protection = attributes[.protectionKey] as? FileProtectionType
        #if targetEnvironment(simulator)
        // CoreSimulator accepts the protection attribute but its host-backed
        // temporary filesystem does not consistently report it back.
        XCTAssertTrue(protection == nil || protection == .completeUntilFirstUserAuthentication)
        #else
        XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        #endif
    }

    func testMetadataPersistsOnlyContentFreeViewStateAndNotificationFence() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppleAgentViewMetadataTests.\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("metadata.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = AppleAgentMetadataRepository(fileURL: fileURL)
        let threadID = makeThreadID()

        try await repository.saveNotificationGeneration(42, for: threadID)
        try await repository.saveViewMetadata(.init(
            grouping: .host,
            providerIDs: [.claude],
            lastSelectedThreadID: threadID,
            showSystemEvents: true
        ))

        let generation = await repository.notificationGeneration(for: threadID)
        let view = await repository.viewMetadata()
        XCTAssertEqual(generation, 42)
        XCTAssertEqual(view, .init(
            grouping: .host,
            providerIDs: [.claude],
            lastSelectedThreadID: threadID,
            showSystemEvents: true
        ))
        let stored = try Data(contentsOf: fileURL)
        XCTAssertTrue(AppleAgentMetadataPersistencePolicy.encodedSchemaIsMetadataOnly(stored))
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).localizedCaseInsensitiveContains("query"))
    }

    func testMetadataCompletionKeysSurviveOtherSavesAndLegacyDocumentsDecode() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppleAgentCompletionMetadataTests.\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent("metadata.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = AppleAgentMetadataRepository(fileURL: fileURL)
        let threadID = makeThreadID()

        try await repository.saveCompletion(unread: "c1:18d2c0189ee74548:2a", acknowledged: nil, for: threadID)
        try await repository.saveNotificationGeneration(3, for: threadID)
        _ = try await repository.routeToken(for: threadID)
        try await repository.saveLineage(.init(parentThreadID: makeThreadID(session: "parent")), for: threadID)
        // A read-modify-write of metadata loaded before the completion moved.
        try await repository.save(.init(threadID: threadID, lastReadRecordID: "record-1"))
        var metadata = await repository.metadata(for: threadID)
        XCTAssertEqual(metadata?.unreadCompletionKey, "c1:18d2c0189ee74548:2a")
        XCTAssertNil(metadata?.acknowledgedCompletionKey)
        XCTAssertEqual(metadata?.lastReadRecordID, "record-1")

        try await repository.saveCompletion(unread: nil, acknowledged: "c1:18d2c0189ee74548:2a", for: threadID)
        metadata = await repository.metadata(for: threadID)
        XCTAssertNil(metadata?.unreadCompletionKey)
        XCTAssertEqual(metadata?.acknowledgedCompletionKey, "c1:18d2c0189ee74548:2a")
        let stored = try Data(contentsOf: fileURL)
        XCTAssertTrue(AppleAgentMetadataPersistencePolicy.encodedSchemaIsMetadataOnly(stored))
        let document = try JSONDecoder().decode(AppleAgentMetadataRepository.Document.self, from: stored)
        XCTAssertEqual(document.schemaVersion, 3, "additive optional fields need no schema bump")

        // A document written before the fields existed decodes with none.
        let legacy = AppleAgentThreadMetadataRecord(threadID: threadID, lastReadRecordID: "record-1")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        XCTAssertNil(object["unreadCompletionKey"])
        object.removeValue(forKey: "acknowledgedCompletionKey")
        let decoded = try JSONDecoder().decode(AppleAgentThreadMetadataRecord.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded, legacy)
    }

    func testViewMetadataDefaultsSystemEventVisibilityForLegacyDocuments() throws {
        let legacyView = #"{"grouping":"attention","providerIDs":[],"lastSelectedThreadID":null}"#

        let view = try JSONDecoder().decode(AppleAgentViewMetadata.self, from: Data(legacyView.utf8))

        XCTAssertFalse(view.showSystemEvents)
    }

    func testViewMetadataRetiredProjectGroupingFallsBackToAttention() throws {
        let threadID = makeThreadID()
        let saved = AppleAgentViewMetadata(grouping: .host, providerIDs: [.claude], lastSelectedThreadID: threadID)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        object["grouping"] = "project"

        let view = try JSONDecoder().decode(AppleAgentViewMetadata.self,
            from: JSONSerialization.data(withJSONObject: object))

        XCTAssertEqual(view.grouping, .attention)
        XCTAssertEqual(view.providerIDs, [.claude])
        XCTAssertEqual(view.lastSelectedThreadID, threadID)
    }

    func testProjectorDecoderFramesSplitNDJSONAndPreservesBounds() async throws {
        let binding = makeBinding()
        let output = """
        {"v":1,"kind":"page","sourceIdentity":"dev:inode","from":null,"to":null}
        {"v":1,"kind":"record","sequence":1,"recordID":"r1","record":{"type":"assistant","text":"hello"}}
        {"v":1,"kind":"end","cursor":"cursor-1","hasMore":false,"warnings":[]}

        """.data(using: .utf8)!
        let split = output.count / 2
        let stream = AppleAgentTestExecStream(frames: [
            AgentExecFrame(carrierGeneration: 4, kind: .stdout(output.prefix(split)))!,
            AgentExecFrame(carrierGeneration: 4, kind: .stdout(output.suffix(from: split)))!,
            AgentExecFrame(carrierGeneration: 4, kind: .exit(status: 0))!,
        ])
        let endpoint = AppleAgentProjectionEndpoint.projector(
            exec: AppleAgentTestExecPort(stream: stream)
        )
        let request = AgentProjectionRequest(
            kind: .project,
            providerID: .claude,
            transcriptRef: "b3BhcXVl"
        )!

        let pages = try await endpoint.project(request, binding)
        var collected: [AgentProjectionPage] = []
        for try await page in pages { collected.append(page) }

        XCTAssertEqual(collected.count, 1)
        XCTAssertEqual(collected.first?.sourceIdentity, "dev:inode")
        XCTAssertEqual(collected.first?.records.first?.recordID, "r1")
        XCTAssertEqual(collected.first?.cursor, "cursor-1")
    }

    func testProjectorDecoderRejectsIncompleteAndDuplicateTerminalFrames() async throws {
        let binding = makeBinding()
        let request = AgentProjectionRequest(
            kind: .project,
            providerID: .claude,
            transcriptRef: "b3BhcXVl"
        )!
        for output in [
            """
            {"v":1,"kind":"page","sourceIdentity":"dev:inode","from":null,"to":null}
            {"v":1,"kind":"record","sequence":1,"recordID":"r1","record":{"type":"assistant"}}
            """,
            """
            {"v":1,"kind":"page","sourceIdentity":"dev:inode","from":null,"to":null}
            {"v":1,"kind":"end","cursor":null,"hasMore":false,"warnings":[]}
            {"v":1,"kind":"end","cursor":null,"hasMore":false,"warnings":[]}
            """,
        ] {
            let data = Data((output + "\n").utf8)
            let stream = AppleAgentTestExecStream(frames: [
                AgentExecFrame(carrierGeneration: 4, kind: .stdout(data))!,
                AgentExecFrame(carrierGeneration: 4, kind: .exit(status: 0))!,
            ])
            let endpoint = AppleAgentProjectionEndpoint.projector(
                exec: AppleAgentTestExecPort(stream: stream)
            )
            do {
                _ = try await endpoint.project(request, binding)
                XCTFail("Incomplete or duplicate terminal frames must fail closed")
            } catch let error as AppleAgentPlatformError {
                XCTAssertEqual(error, .malformedStreamFrame)
            }
        }
    }

    func testProjectorDecoderRejectsInventoryForDifferentProvider() async throws {
        let binding = makeBinding()
        let output = """
        {"v":1,"kind":"inventory","sequence":1,"provider":"pi","providerSessionID":"session-1","transcriptRef":"b3BhcXVl","lastActivityNs":1,"size":1}
        {"v":1,"kind":"end","cursor":null,"hasMore":false,"warnings":[]}

        """.data(using: .utf8)!
        let stream = AppleAgentTestExecStream(frames: [
            AgentExecFrame(carrierGeneration: 4, kind: .stdout(output))!,
            AgentExecFrame(carrierGeneration: 4, kind: .exit(status: 0))!,
        ])
        let endpoint = AppleAgentProjectionEndpoint.projector(
            exec: AppleAgentTestExecPort(stream: stream)
        )
        let request = AgentProjectionRequest(kind: .inventory, providerID: .opencode)!

        do {
            _ = try await endpoint.inventory(request, binding)
            XCTFail("Inventory frames must be bound to the requested provider")
        } catch let error as AppleAgentPlatformError {
            XCTAssertEqual(error, .malformedStreamFrame)
        }
    }

    @MainActor
    func testTmuxCurrentDirectoryRequiresExactBindingAndSafePath() {
        XCTAssertEqual(
            AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
                "@12\t%34\t/Users/agent/work/tessera",
                expectedWindowID: "12",
                expectedPaneID: "34"
            ),
            "/Users/agent/work/tessera"
        )
        XCTAssertEqual(
            AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
                "@12\t%34\t~/work/tessera",
                expectedWindowID: "@12",
                expectedPaneID: "%34"
            ),
            "~/work/tessera"
        )
        XCTAssertNil(AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
            "@12\t%35\t/Users/agent/work/tessera",
            expectedWindowID: "12",
            expectedPaneID: "34"
        ))
        XCTAssertNil(AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
            "@12\t%34\trelative/path",
            expectedWindowID: "12",
            expectedPaneID: "34"
        ))
        XCTAssertNil(AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
            "@12\t%34\t/Users/agent/../secret",
            expectedWindowID: "12",
            expectedPaneID: "34"
        ))
        XCTAssertNil(AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
            "@12\t%34\t/Users/agent\u{0007}",
            expectedWindowID: "12",
            expectedPaneID: "34"
        ))
        XCTAssertNil(AgentSessionSourceFactory.validatedTmuxCurrentDirectory(
            "@12\t%34\t/" + String(repeating: "a", count: 2_048),
            expectedWindowID: "12",
            expectedPaneID: "34"
        ))
    }

    private func makeThreadID(session: String = "thread") -> AgentThreadID {
        AgentThreadID(
            hostID: UUID(uuidString: "A11CE000-0000-4000-8000-000000000001")!,
            providerID: .claude,
            providerSessionID: session
        )!
    }

    func testHelloWindowCapacityGrowsOnlyForAWellFormedAdvertisement() {
        func segments(_ capabilities: [String], _ advertised: AgentJSONValue?) -> Int {
            var hello: [String: AgentJSONValue] = ["capabilities": .array(capabilities.map(AgentJSONValue.string))]
            hello["maxWindowSegments"] = advertised
            return AppleAgentIngestionConnection.helloMaxWindowSegments(hello)
        }
        let capacity = ["bounded.windows", "window.partitions", "window.capacity.v1"]
        XCTAssertEqual(segments(capacity, .number(64)), 64)
        XCTAssertEqual(segments(capacity, .number(32)), 32)
        XCTAssertEqual(segments(capacity, .number(4_096)), 64)
        XCTAssertEqual(segments(capacity, .number(Decimal(string: "1e30")!)), 64)
        XCTAssertEqual(segments(capacity, .number(1)), 4)
        XCTAssertEqual(segments(capacity, .number(-8)), 4)
        XCTAssertEqual(segments(capacity, .number(Decimal(string: "63.5")!)), 4, "a fraction reads as legacy")
        XCTAssertEqual(segments(capacity, .string("64")), 4)
        XCTAssertEqual(segments(capacity, nil), 4)
        XCTAssertEqual(segments(Array(capacity.dropLast()), .number(64)), 4, "no capability, no growth")
    }

    @MainActor
    func testReadProgressRenewsOnlyItsReadIdleDeadlineAcrossAllTransports() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("progress")!, transport: transport, capabilities: [.observe])
            let handle = try AppleWindowTestHandle(readProgress: true, holdSummaries: true)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
            var statuses = 0
            connection.onReadStatus = { thread, status in
                XCTAssertEqual(thread, "thread"); XCTAssertTrue(status.isProgress); statuses += 1
            }
            // Three progress gaps of 0.6 s outlast the 1.5 s idle deadline only if
            // each progress renews it; each gap tolerates 0.9 s of scheduling delay.
            // (The old 0.4 s deadline with 0.2 s gaps expired on a loaded simulator
            // running a UI lane beside it, gate33.)
            let deadline = Duration.milliseconds(1500), gap = Duration.milliseconds(600)
            let started = ContinuousClock.now
            let request = Task { try await connection.request(["kind": .string("summary"), "thread": .string("thread")], deadline: deadline) }
            for _ in 0..<200 {
                if await handle.summaryRequestID != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let sentRequest = await handle.lastRequest("summary")
            let sent = try XCTUnwrap(sentRequest)
            XCTAssertEqual(sent["readProgress"], .bool(true))
            for index in 1...3 {
                try await Task.sleep(for: gap)
                try await handle.readProgress(id: sent["id"]!, sequence: String(UInt64.max - UInt64(3 - index)), bytes: String(UInt64.max - UInt64(3 - index)))
                for _ in 0..<200 {
                    if statuses >= index { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertEqual(statuses, index, "\(transport)")
            }
            XCTAssertGreaterThan(ContinuousClock.now - started, deadline, "the reply must come after the first deadline would have expired")
            try await handle.replyHeldSummary()
            // XCTest's "caught error" can name an error a later try? swallowed;
            // report the one that escaped, with its transport.
            do { _ = try await request.value } catch { XCTFail("\(transport): the renewed request failed: \(error)") }
            XCTAssertEqual(statuses, 3)
            XCTAssertFalse(connection.isClosed)
            await connection.close()
        }
    }

    @MainActor
    func testDuplicateForeignAndControlProgressCannotRenewDeadline() async throws {
        for scenario in ["duplicate", "sameBytes", "sameSequence", "foreignThread", "foreignID", "heartbeat", "legacy", "cancelled"] {
            let handle = try AppleWindowTestHandle(readProgress: scenario != "legacy", holdSummaries: true,
                heldRequestKinds: scenario == "heartbeat" ? ["heartbeat"] : [])
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
            let kind = scenario == "heartbeat" ? "heartbeat" : "summary"
            var statuses = 0
            connection.onReadStatus = { _, _ in statuses += 1 }
            let request = Task { try await connection.request(["kind": .string(kind), "thread": .string("thread")], deadline: .milliseconds(200)) }
            for _ in 0..<200 {
                if await handle.lastRequest(kind) != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let sentRequest = await handle.lastRequest(kind)
            let sent = try XCTUnwrap(sentRequest)
            if scenario == "cancelled" {
                request.cancel(); _ = await request.result
                try await handle.readProgress(id: sent["id"]!, sequence: "1", bytes: "100")
                try await handle.replyHeldSummary()
                _ = try await connection.request(["kind": .string("heartbeat")])
                XCTAssertEqual(statuses, 0); XCTAssertFalse(connection.isClosed)
                await connection.close()
                continue
            }
            if scenario == "legacy" {
                XCTAssertNil(sent["readProgress"])
            } else {
                for index in 1...4 {
                    try await Task.sleep(for: .milliseconds(80))
                    try await handle.readProgress(id: scenario == "foreignID" ? .string("other_request") : sent["id"]!,
                        thread: scenario == "foreignThread" ? "otherThread" : "thread",
                        sequence: scenario == "sameBytes" ? String(index) : "1",
                        bytes: scenario == "sameSequence" ? String(index * 100) : "100")
                    if ["duplicate", "sameBytes", "sameSequence"].contains(scenario) && index == 1 {
                        for _ in 0..<200 {
                            if statuses > 0 { break }
                            try await Task.sleep(for: .milliseconds(5))
                        }
                    }
                }
            }
            do { _ = try await request.value; XCTFail("unrelated or replayed progress kept \(scenario) alive") }
            catch { XCTAssertEqual(error as? AgentIngestionError, .remote("deadlineExceeded")) }
            XCTAssertEqual(statuses, ["duplicate", "sameBytes", "sameSequence"].contains(scenario) ? 1 : 0)
            XCTAssertFalse(connection.isClosed)
            await connection.close()
        }
    }

    @MainActor
    func testHostReadStatusNeverUsesLocalRetentionCapacityCallback() async throws {
        let handle = try AppleWindowTestHandle()
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
        var codes: [String] = []
        var resets = 0
        connection.onCapacity = { _ in XCTFail("host failure is not local retained-memory pressure") }
        connection.onReadStatus = { _, status in codes.append(status.code) }
        connection.onResync = { _ in resets += 1 }
        try await handle.inject(["kind": .string("resyncRequired"), "thread": .string("thread"),
            "reason": .string("capacityExceeded"), "status": .object(["v": .number(1), "state": .string("resourceLimited"),
                "domain": .string("host"), "recovery": .string("manual"), "code": .string("codexIndexCapacity")])])
        try await handle.inject(["kind": .string("resyncRequired"), "thread": .string("thread"), "reason": .string("capacityExceeded")])
        _ = try await connection.request(["kind": .string("heartbeat")])
        XCTAssertEqual(codes, ["codexIndexCapacity"]); XCTAssertEqual(resets, 1)
        await connection.close()
    }

    @MainActor
    func testInventoryWireRowLimitDoesNotRaiseReceiveByteBudget() async throws {
        for (rows, padding, accepted) in [(500, 0, true), (501, 0, false), (500, 1000, false)] {
            let handle = try AppleWindowTestHandle(inventoryRows: rows, inventoryPadding: padding)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
            do {
                let reply = try await connection.request(["kind": .string("inventory"), "limit": .number(500)])
                XCTAssertTrue(accepted, "row or byte overflow accepted")
                XCTAssertEqual(reply.inventory.count, rows)
            } catch { XCTAssertFalse(accepted, "valid bounded inventory rejected: \(type(of: error))") }
            await connection.close()
        }
        for (begins, endKind) in [(0, "inventory.end"), (2, "inventory.end"), (1, "inventory.unknown"), (1, "page.end")] {
            let handle = try AppleWindowTestHandle(inventoryRows: 2, inventoryBegins: begins, inventoryEndKind: endKind)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
            do {
                _ = try await connection.request(["kind": .string("inventory"), "limit": .number(500)])
                XCTFail("malformed inventory transaction accepted")
            } catch { }
            await connection.close()
        }
    }

    @MainActor
    func testHostSearchReplyCarriesEveryFrameAndOnlyForAHostThatSearches() async throws {
        let handle = try AppleWindowTestHandle(search: true)
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
        XCTAssertTrue(connection.supportsSearch)
        let reply = try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(2)) {
            try await connection.request(["kind": .string("search"), "query": .string("needle"),
                                          "threads": .array([.string("t1"), .string("t2")]), "limit": .number(100)])
        }
        XCTAssertEqual(reply.search.compactMap { $0["kind"]?.stringValue }, ["search.begin", "search.record", "search.skipped", "search.end"])
        let epoch = try XCTUnwrap(connection.epoch), id = try XCTUnwrap(reply.object["id"]?.stringValue)
        let parsed = try AgentHostSearchReply(frames: reply.search, epoch: epoch, requestID: id)
        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "s1"))
        XCTAssertEqual(parsed.matches(threads: ["t1": thread], query: "needle").map(\.recordID), ["jsonl:1:2:0"])
        XCTAssertEqual(parsed.skipped.map(\.code), ["searchUnsupported"])
        XCTAssertEqual(parsed.cursor, "next_1")
        XCTAssertFalse(connection.isClosed)
        await connection.close()

        let plain = try await AppleAgentIngestionConnection.open(factory: .init { _ in try AppleWindowTestHandle() }, binding: makeBinding())
        XCTAssertFalse(plain.supportsSearch)
        await plain.close()
    }

    @MainActor
    func testExplicitNativeSummaryCompletesAndUpdatesMetadataAcrossAllTransports() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("summary-test")!, transport: transport, capabilities: [.observe])
            let handle = try AppleWindowTestHandle()
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
            var titles: [String] = []
            connection.onSummary = { thread, summary in
                XCTAssertEqual(thread, "thread")
                titles.append(summary.records[0].objectValue?["title"]?.stringValue ?? "")
                return true
            }
            let reply = try await AppleAgentIngestionConnection.withSearchDeadline(.seconds(2)) {
                try await connection.request(["kind": .string("summary"), "thread": .string("thread")])
            }
            XCTAssertEqual(reply.object["kind"]?.stringValue, "summary")
            XCTAssertEqual(titles, ["External Codex title"])
            XCTAssertFalse(connection.isClosed)
            await connection.close()
        }
    }

    @MainActor
    func testCancelledSummaryReplyIsDiscardedWithoutClosingSiblingRequests() async throws {
        let handle = try AppleWindowTestHandle(holdSummaries: true)
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
        connection.onSummary = { _, _ in XCTFail("cancelled metadata was applied"); return true }
        for _ in 0..<130 {
            let request = Task { try await connection.request(["kind": .string("summary"), "thread": .string("thread")]) }
            while await handle.summaryRequestID == nil { await Task.yield() }
            request.cancel(); _ = await request.result
            try await handle.replyHeldSummary()
            _ = try await connection.request(["kind": .string("heartbeat")])
            XCTAssertFalse(connection.isClosed)
        }
        await connection.close()
    }

    @MainActor
    func testUnselectedVisibleCardResyncRenewsSummaryInterestWithoutTerminalOutputAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-card-resync-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            coordinator.setSurfaceDemand(true)
            let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("card-resync")!, transport: transport, capabilities: [.observe])
            let handle = try AppleWindowTestHandle()
            let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                projectorExecAvailability: { _, _ in .available(.init { _ in handle }) }, readCarrier: { carrier })
            let hostID = UUID()
            coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
                source: source, profiles: { [] }, carrierGeneration: 4)
            let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "quiet-card")!
            let (host, connection) = try await coordinator.nativeHost(source: source)
            host.threads[thread] = "thread"
            coordinator.ingestionVisibleCards.insert(thread)
            XCTAssertNil(coordinator.presentation.selectedThreadID)
            coordinator.scheduleNativeInterests()
            await host.interestTask?.value
            let initialInterests = await handle.subscribeInterests
            XCTAssertEqual(initialInterests, ["slow"])
            try await handle.inject(["kind": .string("resyncRequired"), "thread": .string("thread"),
                "reason": .string("sourceChanged")])
            // No output packet, selection change, or explicit scheduler call:
            // the resync callback itself must restore this visible card.
            for _ in 0..<200 {
                if await handle.subscribeInterests.count == 2, host.interests[thread] == false { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let restoredInterests = await handle.subscribeInterests
            XCTAssertEqual(restoredInterests, ["slow", "slow"], "unselected card lost updates after resync on \(transport)")
            XCTAssertEqual(host.interests[thread], false)
            let startedTranscript = await handle.didRead
            XCTAssertFalse(startedTranscript, "summary-only card resync must not bootstrap an unopened transcript")
            XCTAssertFalse(connection.isClosed)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testVisibleCardResyncDuringSubscribeAcknowledgmentRenewsInterestAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-card-resync-ack-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            coordinator.setSurfaceDemand(true)
            let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("card-resync-ack")!, transport: transport, capabilities: [.observe])
            let handle = try AppleWindowTestHandle(holdSubscribeAcknowledgments: true)
            let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                projectorExecAvailability: { _, _ in .available(.init { _ in handle }) }, readCarrier: { carrier })
            let hostID = UUID()
            coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
                source: source, profiles: { [] }, carrierGeneration: 4)
            let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "quiet-card")!
            let (host, _) = try await coordinator.nativeHost(source: source)
            host.threads[thread] = "thread"
            coordinator.ingestionVisibleCards.insert(thread)
            coordinator.scheduleNativeInterests()
            for _ in 0..<200 {
                if await handle.subscribeInterests.count == 1 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let revision = host.interestRevision
            try await handle.inject(["kind": .string("resyncRequired"), "thread": .string("thread"),
                "reason": .string("sourceChanged")])
            for _ in 0..<200 {
                if host.interestRevision > revision { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertGreaterThan(host.interestRevision, revision)
            try await handle.replyHeldSubscription()
            for _ in 0..<200 {
                if await handle.subscribeInterests.count == 2 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let interests = await handle.subscribeInterests
            XCTAssertEqual(interests, ["slow", "slow"], "pre-resync ACK suppressed renewal on \(transport)")
            try await handle.replyHeldSubscription()
            await host.interestTask?.value
            XCTAssertEqual(host.interests[thread], false)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testSubscribeAcknowledgmentAfterHidingOrCapacityUnsubscribesAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for capacityPause in [false, true] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-card-hide-ack-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
                await coordinator.setExperimentEnabled(true)
                coordinator.setSurfaceDemand(true)
                let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                    incarnation: AgentIncarnationToken("card-hide-ack")!, transport: transport, capabilities: [.observe])
                let handle = try AppleWindowTestHandle(holdSubscribeAcknowledgments: true)
                let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                    discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                    automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                    projectorExecAvailability: { _, _ in .available(.init { _ in handle }) }, readCarrier: { carrier })
                let hostID = UUID()
                coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
                    source: source, profiles: { [] }, carrierGeneration: 4)
                let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "quiet-card")!
                let (host, _) = try await coordinator.nativeHost(source: source)
                host.threads[thread] = "thread"
                coordinator.ingestionVisibleCards.insert(thread)
                coordinator.scheduleNativeInterests()
                for _ in 0..<200 {
                    if await handle.subscribeInterests.count == 1 { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                let revision = host.interestRevision
                if capacityPause {
                    // This tests local Core retention pressure, not a host
                    // resource failure delivered through resyncRequired.
                    await host.connection?.onCapacity?("thread")
                    for _ in 0..<200 {
                        if host.pausedThreads.contains(thread) { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                } else {
                    coordinator.ingestionVisibleCards.remove(thread)
                    coordinator.scheduleNativeInterests()
                }
                XCTAssertGreaterThan(host.interestRevision, revision)
                try await handle.replyHeldSubscription()
                await host.interestTask?.value
                let kinds = await handle.sentKinds
                XCTAssertEqual(kinds.filter { $0 == "subscribe" }.count, 1)
                XCTAssertEqual(kinds.filter { $0 == "unsubscribe" }.count, 1,
                    "a successful obsolete subscribe must be torn down on \(transport)")
                XCTAssertNil(host.interests[thread])
                XCTAssertEqual(host.pausedThreads.contains(thread), capacityPause)
                XCTAssertEqual(coordinator.presentation.ingestionCapacityThreads.contains(thread), capacityPause)
                if capacityPause {
                    // Completing a scoped read releases its transient pause;
                    // it must not undo a capacity event that arrived meanwhile.
                    host.pausedThreads.remove(thread)
                    coordinator.scheduleNativeInterests()
                    await host.interestTask?.value
                    let interestsAfterReadCleanup = await handle.subscribeInterests
                    XCTAssertEqual(interestsAfterReadCleanup, ["slow"])
                    XCTAssertNil(host.interests[thread])
                    XCTAssertTrue(coordinator.presentation.ingestionCapacityThreads.contains(thread))
                }
                await coordinator.setExperimentEnabled(false)
            }
        }
    }

    @MainActor
    func testReleaseAcknowledgmentReconcilesCapacityPauseAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for capacityArrivesDuringRelease in [false, true] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-release-ack-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                let core = AgentCenterRuntime()
                let coordinator = AgentCenterV2Coordinator(runtime: core,
                    metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
                await coordinator.setExperimentEnabled(true)
                coordinator.setSurfaceDemand(true)
                let carrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                    incarnation: AgentIncarnationToken("release-ack")!, transport: transport, capabilities: [.observe])
                let handle = try AppleWindowTestHandle(autoBootstrap: true, holdWindowReleases: true)
                let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                    discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                    automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                    projectorExecAvailability: { _, _ in .available(.init { _ in handle }) }, readCarrier: { carrier })
                let hostID = UUID()
                coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "fixture",
                    source: source, profiles: { [] }, carrierGeneration: 4)
                let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "quiet-card")!
                await core.register(.init(id: thread, providerName: "Claude",
                    availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: false)), binding: carrier)
                let (host, connection) = try await coordinator.nativeHost(source: source)
                host.threads[thread] = "thread"
                let boot = try await connection.request(["kind": .string("window.read"), "operation": .string("bootstrap"),
                    "thread": .string("thread"), "windowVersion": .number(0)])
                let applied = await core.apply(page: try XCTUnwrap(boot.page), to: thread)
                XCTAssertTrue(applied.accepted)
                host.bootstrapped.insert(thread)
                coordinator.ingestionVisibleCards.insert(thread)
                coordinator.committedWindowPeers[thread] = ObjectIdentifier(connection)
                if !capacityArrivesDuringRelease {
                    host.pausedThreads.insert(thread)
                    coordinator.presentation.ingestionCapacityThreads.insert(thread)
                }
                let release = Task { try await coordinator.releaseNativeWindow(thread, host: host, connection: connection, evicted: false) }
                for _ in 0..<200 {
                    if await handle.sentKinds.contains("window.release") { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                if capacityArrivesDuringRelease {
                    await connection.onCapacity?("thread")
                    for _ in 0..<200 {
                        if host.pausedThreads.contains(thread) { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    XCTAssertTrue(host.capacityDuringRelease.contains(thread))
                } else {
                    // A sibling arriving during the ACK does not renew this window's old pause.
                    let sibling = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "sibling")!
                    host.threads[sibling] = "sibling"
                    coordinator.ingestionVisibleCards.insert(sibling)
                    coordinator.scheduleNativeInterests()
                }
                try await handle.replyHeldWindowRelease()
                let released = try await release.value
                XCTAssertTrue(released)
                await host.interestTask?.value
                XCTAssertEqual(host.pausedThreads.contains(thread), capacityArrivesDuringRelease,
                    "release must clear only the pause it began with on \(transport)")
                XCTAssertEqual(coordinator.presentation.ingestionCapacityThreads.contains(thread), capacityArrivesDuringRelease)
                XCTAssertFalse(host.bootstrapped.contains(thread), "confirmed remote release still retires its old window")
                let interests = await handle.subscribeInterests
                XCTAssertEqual(interests, capacityArrivesDuringRelease ? [] : ["slow", "slow"],
                    "visible card must resume only after its own old capacity pause is released")
                XCTAssertEqual(host.interests[thread], capacityArrivesDuringRelease ? nil : false)
                let window = await core.ingestionWindowSnapshot(for: thread)
                XCTAssertNil(window)
                await coordinator.setExperimentEnabled(false)
            }
        }
    }

    @MainActor
    func testLegacyHostCapacityResyncDoesNotClaimLocalRetentionPressure() async throws {
        let handle = try AppleWindowTestHandle()
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
        let paused = expectation(description: "legacy host status requests resync")
        connection.onResync = { thread in XCTAssertEqual(thread, "thread"); paused.fulfill() }
        connection.onCapacity = { _ in XCTFail("host status must not become local retention pressure") }
        try await handle.inject(["kind": .string("resyncRequired"), "thread": .string("thread"),
            "reason": .string("capacityExceeded"), "code": .string("windowCapacity")])
        await fulfillment(of: [paused], timeout: 2)
        let heartbeat = try await connection.request(["kind": .string("heartbeat")])
        XCTAssertEqual(heartbeat.object["kind"]?.stringValue, "ack")
        XCTAssertFalse(connection.isClosed)
        await connection.close()
    }

    @MainActor
    func testOlderWatchCompletionCannotDrainANewerTransaction() async throws {
        let relay = try AppleWindowTestHandle(heldRequestKinds: ["window.ack"])
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in relay }, binding: makeBinding())
        let snapshot = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"{"version":1,"epoch":"fixture","viewportSegmentIDs":["head"],"headSegmentID":"head","hasOlder":false,"hasNewer":false,"atLiveHead":true,"liveCursor":"live","transition":"bootstrap","retainsOutgoing":false}"#.utf8))
        let newer = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"{"version":2,"epoch":"fixture","viewportSegmentIDs":["head"],"headSegmentID":"head","hasOlder":false,"hasNewer":false,"atLiveHead":true,"liveCursor":"live-2","transition":"revisions","retainsOutgoing":false}"#.utf8))
        connection.onWindowPage = { _, page in .init(snapshot: page.ingestion?.window?.version == 2 ? newer : snapshot, accepted: true) }
        for (index, transaction) in ["watch_first", "watch_next"].enumerated() {
            try await relay.watchWindow(transaction, version: index + 1)
            let committing = await waitForInitialPrefetch { await relay.sentRequestIDs("window.ack").count == index + 1 }
            XCTAssertTrue(committing)
        }
        let stop = Task { try await connection.request(["kind": .string("unsubscribe"), "thread": .string("thread")]) }
        let acks = await relay.sentRequestIDs("window.ack")
        let response: (String, Int) -> [String: AgentJSONValue] = { id, version in
            ["kind": .string("window.acked"), "id": .string(id), "thread": .string("thread"),
             "windowVersion": .number(Decimal(version)), "liveCursor": .string(version == 1 ? "live" : "live-2")]
        }
        try await relay.inject(response(try XCTUnwrap(acks.first), 1))
        let finishedFirst = await waitForInitialPrefetch { connection.hasAcknowledgedWindow("thread") }
        XCTAssertTrue(finishedFirst)
        _ = try await connection.request(["kind": .string("heartbeat")])
        let early = await relay.sentRequestIDs("unsubscribe")
        XCTAssertTrue(early.isEmpty)
        XCTAssertTrue(connection.isCommittingWatch("thread"))
        try await relay.inject(response(try XCTUnwrap(acks.last), 2))
        _ = try await stop.value
        XCTAssertFalse(connection.isCommittingWatch("thread"))
        XCTAssertTrue(connection.ownsWindow("thread", snapshot: newer))
        await connection.close()
    }

    @MainActor
    func testUnsubscribeWaitsForCommittedWatchAcknowledgmentAcrossTransports() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("window-test")!, transport: transport, capabilities: [.observe])
            let handle = try AppleWindowTestHandle()
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
            let entered = expectation(description: "Core commit suspended")
            var release: CheckedContinuation<Void, Never>?
            let snapshot = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"{"version":1,"epoch":"fixture","viewportSegmentIDs":["head"],"headSegmentID":"head","hasOlder":false,"hasNewer":false,"atLiveHead":true,"liveCursor":"live","transition":"bootstrap","retainsOutgoing":false}"#.utf8))
            connection.onWindowPage = { _, _ in
                await withCheckedContinuation { release = $0; entered.fulfill() }
                return .init(snapshot: snapshot, accepted: true)
            }
            try await handle.watchWindow("watch_first")
            await fulfillment(of: [entered], timeout: 2)
            let stop = Task { try await connection.request(["kind": .string("unsubscribe"), "thread": .string("thread")]) }
            try await Task.sleep(for: .milliseconds(100))
            let premature = await handle.sentKinds.contains("unsubscribe")
            XCTAssertFalse(premature, "Unsubscribe overtook Core commit's ACK")
            do {
                _ = try await connection.request(["kind": .string("subscribe"), "thread": .string("thread")])
                XCTFail("Subscribe must not overtake pending unsubscribe")
            } catch { XCTAssertEqual(error as? AgentIngestionError, .remote("controlBusy")) }
            release?.resume(); release = nil
            _ = try await stop.value
            let kinds = await handle.sentKinds
            XCTAssertLessThan(try XCTUnwrap(kinds.firstIndex(of: "window.ack")), try XCTUnwrap(kinds.firstIndex(of: "unsubscribe")))
            connection.onWindowPage = { _, _ in XCTFail("Paused watch must not commit"); return nil }
            try await handle.watchWindow("watch_late")
            _ = try await connection.request(["kind": .string("heartbeat")])
            XCTAssertFalse(connection.isClosed)
            _ = try await connection.request(["kind": .string("subscribe"), "thread": .string("thread")])
            // Six refusals outlast the old four retries: a cold index slice can
            // hold both host slots for over a second.
            await handle.rejectReads(6)
            _ = try await connection.request(["kind": .string("summary"), "thread": .string("thread")])
            await handle.rejectReads(AppleAgentIngestionConnection.busyRetries + 2)
            do {
                _ = try await connection.request(["kind": .string("summary"), "thread": .string("thread")])
                XCTFail("Busy retries must remain bounded")
            } catch { XCTAssertEqual(error as? AgentIngestionError, .remote("busy")) }
            let remaining = await handle.busyReads
            XCTAssertEqual(remaining, 1)
            await connection.close()
        }
    }

    @MainActor
    func testWarmRequiresCurrentInstallationAndExistingCarrierAndRanksTwoScopedTargets() async throws {
        for capability in [false, true] {
            let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
            await coordinator.setExperimentEnabled(true)
            let binding = makeBinding()
            let hostID = UUID(), registration = UUID()
            let relay = try AppleWindowTestHandle(contextScope: "0000000000000001", extraCapabilities: capability ? ["warm.v1"] : [])
            var ready = false, opens = 0
            let source = AgentSessionSource(registrationID: registration, sessionID: binding.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                send: { _, _ in XCTFail("speculation wrote terminal input"); return false }, jump: { _ in },
                projectorExecAvailability: { _, _ in XCTFail("speculation requested the renewable factory"); return .unavailable(.staleCarrier) },
                readCarrier: { binding })
            let key = AppleAgentIngestionHostKey(sessionID: source.sessionID)
            func recent(_ name: String, provider: AgentProviderID = .claude, scope: String = "0000000000000001") -> AppleAgentWarmTarget {
                .init(thread: AgentThreadID(hostID: hostID, providerID: provider, providerSessionID: name)!,
                      locator: "/fixture/" + name, scope: scope, registrationID: registration, key: key,
                      installationKey: source.lifecycleIntegrationCacheKey)
            }
            coordinator.recentWarmTargets = [recent("codex", provider: .codex), recent("foreign", scope: "0000000000000002"),
                recent("new", provider: .pi), recent("selected"), recent("older")]
            let selected = recent("selected").thread
            await coordinator.bridge.register(.init(id: selected, providerName: "Claude",
                availability: .init(content: true, status: false, actions: false, spawn: false, fork: false, search: false)))
            await coordinator.synchronizePresentation(refreshLaunchSuggestions: false)
            coordinator.presentation.selectedThreadID = selected
            coordinator.registerSessionSource(source, hostID: hostID, existingExec: { _, current in
                guard ready, current(binding) else { return .unavailable(.sideChannelUnavailable) }
                return .available(.init { _ in await MainActor.run { opens += 1 }; return relay })
            }, profiles: { [] })
            coordinator.noteWarmInstallation(.current, source: source)
            XCTAssertTrue(coordinator.warmAttempts.isEmpty)
            coordinator.noteWarmInstallation(.outdated(version: 37), source: source)
            ready = true
            coordinator.agentCarrierChanged(sessionID: source.sessionID, registrationID: registration, connected: true)
            XCTAssertTrue(coordinator.warmAttempts.isEmpty)
            coordinator.noteWarmInstallation(.current, source: source)
            let attempt = try XCTUnwrap(coordinator.warmAttempts[hostID])
            await attempt.task?.value
            let hint = await relay.lastRequest("warm")
            if capability {
                let targets = try XCTUnwrap(hint?["targets"]?.arrayValue)
                XCTAssertEqual(targets.compactMap { $0.objectValue?["sessionID"]?.stringValue }, ["selected", "new"])
                XCTAssertEqual(targets.compactMap { $0.objectValue?["provider"]?.stringValue }, ["claude", "pi"])
                XCTAssertEqual(hint?["recent"], .number(0))
            } else { XCTAssertNil(hint) }
            coordinator.agentCarrierChanged(sessionID: source.sessionID, registrationID: registration, connected: true)
            await attempt.task?.value
            let secondCarrier = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: binding.incarnation, transport: .ssh, capabilities: [.observe])
            let second = AgentSessionSource(registrationID: UUID(), sessionID: secondCarrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                send: { _, _ in false }, jump: { _ in }, readCarrier: { secondCarrier })
            coordinator.registerSessionSource(second, hostID: hostID, existingExec: { _, _ in
                XCTFail("a second session on the host tried to open a speculative channel")
                return .unavailable(.sideChannelUnavailable)
            }, profiles: { [] })
            coordinator.noteWarmInstallation(.current, source: second)
            XCTAssertTrue(coordinator.warmAttempts[hostID] === attempt)
            let traffic = await relay.sentKinds
            XCTAssertEqual(traffic.filter { $0 != "heartbeat" }, capability ? ["warm"] : [])
            XCTAssertEqual(opens, 1)
            XCTAssertFalse(coordinator.hasSurfaceDemand)
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testQueuedWarmYieldsAtWriteToForegroundReadThenUsesRecentFallback() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let binding = makeBinding(), hostID = UUID(), gate = AppleSearchTestGate()
        let relay = try AppleWindowTestHandle(contextScope: "0000000000000001", extraCapabilities: ["warm.v1"], heartbeatGate: gate)
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { _ in relay }) }, readCarrier: { binding })
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "", source: source, profiles: { [] },
            carrierGeneration: 4, existingExec: { _, _ in .available(.init { _ in XCTFail("existing relay should be reused"); return relay }) })
        let (_, connection) = try await coordinator.nativeHost(source: source)
        let blocker = Task { try await connection.request(["kind": .string("heartbeat")]) }
        let writing = await waitForInitialPrefetch { await gate.isWaiting }
        XCTAssertTrue(writing)
        coordinator.noteWarmInstallation(.current, source: source)
        let attempt = try XCTUnwrap(coordinator.warmAttempts[hostID])
        let borrowed = await waitForInitialPrefetch { connection.warmWaitingToWrite }
        XCTAssertTrue(borrowed)
        let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "foreground")!
        let owner = UUID()
        coordinator.projectionTaskIDs[thread] = owner
        coordinator.projectionTasks[thread] = Task {}
        coordinator.waitingProjectionReads[owner] = (AppleAgentIngestionHostKey(sessionID: source.sessionID), connection)
        await gate.release()
        _ = try await blocker.value
        await attempt.task?.value
        var hints = await relay.sentRequestIDs("warm")
        XCTAssertTrue(hints.isEmpty)
        coordinator.projectionTaskIDs.removeValue(forKey: thread)
        coordinator.projectionTasks.removeValue(forKey: thread)
        coordinator.waitingProjectionReads.removeValue(forKey: owner)
        coordinator.scheduleWarm(sessionID: source.sessionID)
        await attempt.task?.value
        let sent = await relay.lastRequest("warm")
        hints = await relay.sentRequestIDs("warm")
        XCTAssertEqual(hints.count, 1)
        XCTAssertEqual(sent?["targets"], .array([]))
        XCTAssertEqual(sent?["recent"], .number(1))
        let key = AppleAgentIngestionHostKey(sessionID: source.sessionID)
        let discovered = AppleAgentWarmTarget(thread: thread, locator: "/fixture/known", scope: connection.contextScope,
            registrationID: source.registrationID, key: key, installationKey: source.lifecycleIntegrationCacheKey)
        coordinator.recentWarmTargets = [discovered]
        coordinator.scheduleWarm(sessionID: source.sessionID)
        await attempt.task?.value
        let refinement = await relay.lastRequest("warm")
        XCTAssertEqual(refinement?["targets"], .array([discovered.wire]))
        XCTAssertEqual(refinement?["recent"], .number(1))
        coordinator.recentWarmTargets.removeAll()
        coordinator.scheduleWarm(sessionID: source.sessionID)
        await attempt.task?.value
        let refined = await relay.sentRequestIDs("warm")
        XCTAssertEqual(refined.count, 2)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testSpeculativeMoshHelloRecordsCapabilitiesWithoutStartingDiscovery() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        await coordinator.setExperimentEnabled(true)
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
            incarnation: AgentIncarnationToken("warm-test")!, transport: .mosh, capabilities: [.observe])
        let relay = try AppleWindowTestHandle(piSessions: true, openCodeSessions: true, kimiSessions: true, extraCapabilities: ["warm.v1"])
        var discoveries = 0
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID, discover: { discoveries += 1; return .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in XCTFail("requested a renewable carrier"); return .unavailable(.staleCarrier) },
            readCarrier: { binding })
        let hostID = UUID()
        coordinator.sessionRoutes[source.sessionID] = .init(hostID: hostID, hostDisplayLabel: "", source: source, profiles: { [] },
            carrierGeneration: 4, existingExec: { _, _ in .available(.init { _ in relay }) })
        coordinator.sessionReadCarriers[source.sessionID] = binding
        coordinator.noteWarmInstallation(.current, source: source)
        let attempt = try XCTUnwrap(coordinator.warmAttempts[hostID])
        await attempt.task?.value
        let peer = try XCTUnwrap(attempt.host?.connection)
        XCTAssertTrue(peer.supportsPiSessions && peer.supportsOpenCodeSessions && peer.supportsKimiSessions)
        XCTAssertNil(coordinator.sessionRefreshTasks[source.sessionID])
        XCTAssertEqual(discoveries, 0)
        XCTAssertNil(coordinator.sessionConformingProviders[source.sessionID])
        let hints = await relay.sentRequestIDs("warm")
        XCTAssertEqual(hints.count, 1)
        _ = try await coordinator.nativeHost(source: source)
        XCTAssertTrue(coordinator.sessionConformingProviders[source.sessionID]?.contains(.pi) == true)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testWaitingForegroundReadPreventsSpeculativeExecReservation() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        await coordinator.setExperimentEnabled(true)
        let binding = makeBinding(), hostID = UUID(), relay = try AppleWindowTestHandle(extraCapabilities: ["warm.v1"])
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, send: { _, _ in false }, jump: { _ in }, readCarrier: { binding })
        var opens = 0
        coordinator.registerSessionSource(source, hostID: hostID, existingExec: { _, _ in
            .available(.init { _ in await MainActor.run { opens += 1 }; return relay })
        }, profiles: { [] })
        let thread = AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: "waiting")!
        let owner = UUID()
        coordinator.projectionTaskIDs[thread] = owner
        coordinator.projectionTasks[thread] = Task {}
        coordinator.waitingProjectionReads[owner] = (AppleAgentIngestionHostKey(sessionID: binding.liveSessionID), nil)
        coordinator.noteWarmInstallation(.current, source: source)
        await coordinator.warmAttempts[hostID]?.task?.value
        XCTAssertTrue(coordinator.ingestionHosts.isEmpty)
        XCTAssertEqual(opens, 0)
        coordinator.projectionTaskIDs.removeValue(forKey: thread)
        coordinator.projectionTasks.removeValue(forKey: thread)
        coordinator.waitingProjectionReads.removeValue(forKey: owner)
        coordinator.scheduleWarm(sessionID: source.sessionID)
        await coordinator.warmAttempts[hostID]?.task?.value
        XCTAssertEqual(opens, 1)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testCurrentInstallationQualifiesWarmBeforePaneInspectionAndRetiresWithRegistration() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        await coordinator.setExperimentEnabled(true)
        let binding = makeBinding(), hostID = UUID()
        var inspect: CheckedContinuation<AgentCurrentIntegrationTarget?, Never>?
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID,
            discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
            automaticallyProbeLifecycleIntegration: true, probeLifecycleIntegration: { .current },
            inspectCurrentIntegration: { await withCheckedContinuation { inspect = $0 } },
            send: { _, _ in false }, jump: { _ in }, readCarrier: { binding })
        let old = try AppleWindowTestHandle(extraCapabilities: ["warm.v1"], holdHello: true)
        coordinator.registerSessionSource(source, hostID: hostID, existingExec: { _, _ in .available(.init { _ in old }) }, profiles: { [] })
        let opening = await waitForInitialPrefetch {
            let hello = await old.waitingForHello
            return inspect != nil && hello
        }
        XCTAssertTrue(opening)
        let oldTask = try XCTUnwrap(coordinator.warmAttempts[hostID]?.task)
        XCTAssertEqual(coordinator.warmInstallations[source.sessionID], source.registrationID)
        let nextRelay = try AppleWindowTestHandle(extraCapabilities: ["warm.v1"])
        let next = AgentSessionSource(registrationID: UUID(), sessionID: source.sessionID, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, automaticallyProbeLifecycleIntegration: false,
            send: { _, _ in false }, jump: { _ in }, readCarrier: { binding })
        coordinator.registerSessionSource(next, hostID: hostID, existingExec: { _, _ in .available(.init { _ in nextRelay }) }, profiles: { [] })
        inspect?.resume(returning: nil)
        await oldTask.value
        coordinator.noteWarmInstallation(.current, source: source)
        XCTAssertNil(coordinator.warmInstallations[source.sessionID])
        XCTAssertNil(coordinator.warmAttempts[hostID])
        let retiredClosed = await old.isClosed, retiredHints = await old.sentRequestIDs("warm")
        XCTAssertTrue(retiredClosed)
        XCTAssertTrue(retiredHints.isEmpty)
        coordinator.noteWarmInstallation(.current, source: next)
        await coordinator.warmAttempts[hostID]?.task?.value
        let hints = await nextRelay.sentRequestIDs("warm")
        XCTAssertEqual(hints.count, 1)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testDisableDuringWarmHelloRetiresOnlyThatOpening() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        await coordinator.setExperimentEnabled(true)
        let relay = try AppleWindowTestHandle(holdHello: true)
        let binding = makeBinding(), hostID = UUID()
        let source = AgentSessionSource(registrationID: UUID(), sessionID: binding.liveSessionID, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, send: { _, _ in false }, jump: { _ in }, readCarrier: { binding })
        coordinator.registerSessionSource(source, hostID: hostID, existingExec: { _, _ in .available(.init { _ in relay }) }, profiles: { [] })
        coordinator.noteWarmInstallation(.current, source: source)
        let opening = try XCTUnwrap(coordinator.warmAttempts[hostID]?.task)
        let hello = await waitForInitialPrefetch { await relay.waitingForHello }
        XCTAssertTrue(hello)
        await coordinator.setExperimentEnabled(false)
        await opening.value
        let closed = await relay.isClosed, traffic = await relay.sentKinds
        XCTAssertTrue(closed)
        XCTAssertTrue(traffic.isEmpty)
        XCTAssertTrue(coordinator.ingestionHosts.isEmpty)
        XCTAssertTrue(coordinator.warmAttempts.isEmpty)
    }

    @MainActor
    func testReadTimingNegotiationAndOptionalIntegerFields() async throws {
        let fixture = AgentJSONValue.object(["queueMs": .number(0), "runMs": .number(17), "slices": .number(2), "indexMs": .string("invalid")])
        for advertised in [false, true] {
            let relay = try AppleWindowTestHandle(autoBootstrap: true,
                extraCapabilities: advertised ? ["read.timing.v1"] : [], pageTiming: fixture)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in relay }, binding: makeBinding())
            let reply = try await connection.request(["kind": .string("window.read"), "thread": .string("thread"),
                "operation": .string("bootstrap"), "windowVersion": .number(0), "readTiming": .bool(true)])
            let request = await relay.lastRequest("window.read")
            XCTAssertEqual(request?["readTiming"], advertised ? .bool(true) : nil)
            var timing = AgentOpenTiming()
            timing.note(reply.timing, records: 0, bytesRead: nil)
            timing.note(reply.timing, records: 0, bytesRead: nil)
            let fields = timing.line(provider: "claude", direction: "latest", result: "ok")
            XCTAssertTrue(fields.contains(advertised ? "hostQueueMs=0 hostRunMs=34 hostSlices=4 hostIndexMs=-"
                                                     : "hostQueueMs=- hostRunMs=- hostSlices=- hostIndexMs=-"))
            await connection.close()
        }
        let malformed = AppleAgentIngestionConnection.HostTiming(.object(["slices": .number(1.5), "runMs": .number(-1)]))
        XCTAssertNil(malformed.slices)
        XCTAssertNil(malformed.runMs)
    }

    /// The open-timing line adds up the host's costs per page and names stages
    /// in first-entry order. It carries only fixed tokens and numbers, never
    /// titles, paths, prompts or host names.
    func testOpenTimingLineIsContentFreeAndAddsUpHostCosts() {
        var timing = AgentOpenTiming()
        timing.initial = true; timing.concurrent = 3; timing.retry = 1
        timing.enter("connection"); timing.enter("resolve"); timing.enter("read"); timing.enter("connection")
        timing.note(AppleAgentIngestionConnection.ReadTiming(busyRetries: 2, queued: .milliseconds(150),
            hostWait: .milliseconds(1600), stream: .milliseconds(4), frameBytes: 1234), records: 100, bytesRead: 131_116_768)
        timing.note(AppleAgentIngestionConnection.ReadTiming(busyRetries: 1, queued: .milliseconds(50),
            hostWait: .milliseconds(400), stream: .milliseconds(6), frameBytes: 766), records: 50, bytesRead: nil)
        let line = timing.line(provider: "claude", direction: "latest", result: "ok")
        XCTAssertTrue(line.hasPrefix("v2-open-timing provider=claude direction=latest initial=true result=ok totalMs="), line)
        for field in ["concurrent=3", "retry=1", "pages=2", "busy=3", "queuedMs=200", "hostWaitMs=2000", "streamMs=10",
                      "hostReadBytes=131116768", "records=150", "frameBytes=2000"] {
            XCTAssertTrue(line.split(separator: " ").contains(Substring(field)), "\(field) missing: \(line)")
        }
        let stages = line.split(separator: " ").first { $0.hasPrefix("stages=") }.map(String.init) ?? ""
        XCTAssertEqual(stages.dropFirst("stages=".count).split(separator: ",").map { $0.split(separator: ":")[0] },
                       ["queued", "connection", "resolve", "read"])
        XCTAssertNil(line.range(of: #"[^A-Za-z0-9=:,. _-]"#, options: .regularExpression), line)
    }

    /// Several threads opened at once on one host: the host admits two reads
    /// per client, so a third waits for a permit instead of spending its busy
    /// retries and failing into the read-retry ladder. A cancelled waiter
    /// gives its turn back, and closing fails the rest.
    @MainActor
    func testReadsBeyondTwoWaitForAPermitInsteadOfFailingBusy() async throws {
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
            incarnation: AgentIncarnationToken("window-test")!, transport: .ssh, capabilities: [.observe])
        let handle = try AppleWindowTestHandle(heldRequestKinds: ["resolve"])
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
        /// nil once answered; "cancelled" or the ingestion code otherwise.
        func resolve(_ n: Int) -> Task<String?, Never> {
            Task { @MainActor in
                do {
                    _ = try await connection.request(["kind": .string("resolve"), "provider": .string("claude"),
                                                      "transcriptRef": .string("t\(n)")])
                    return nil
                } catch is CancellationError { return "cancelled" }
                catch AgentIngestionError.remote(let code) { return code }
                catch { return "other" }
            }
        }
        func admitted(_ count: Int) async -> [String] {
            for _ in 0..<200 {
                let refs = await handle.sentResolves().map(\.ref)
                if refs.count >= count { return refs }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return await handle.sentResolves().map(\.ref)
        }
        let first = resolve(1), second = resolve(2)
        let firstTwo = await admitted(2)
        XCTAssertEqual(Set(firstTwo), ["t1", "t2"])
        let third = resolve(3)
        try await Task.sleep(for: .milliseconds(100))
        let whileFull = await handle.sentResolves().map(\.ref)
        XCTAssertEqual(whileFull.count, 2, "A third read must wait for a permit, not race the host's admission")
        third.cancel()
        let cancelled = await third.value
        XCTAssertEqual(cancelled, "cancelled")
        let fourth = resolve(4)
        try await Task.sleep(for: .milliseconds(50))
        let fifth = resolve(5)
        try await Task.sleep(for: .milliseconds(50))
        let resolves = await handle.sentResolves()
        let firstID = try XCTUnwrap(resolves.first { $0.ref == "t1" }?.id)
        try await handle.inject(["kind": .string("error"), "code": .string("sourceMissing"), "id": .string(firstID)])
        let firstResult = await first.value
        XCTAssertEqual(firstResult, "sourceMissing")
        let afterRelease = await admitted(3)
        XCTAssertEqual(afterRelease.count, 3, "The released permit goes to one waiter; a cancelled one took none")
        XCTAssertEqual(afterRelease.last, "t4", "Waiters are served in order")
        try await Task.sleep(for: .milliseconds(100))
        let stillThree = await handle.sentResolves().count
        XCTAssertEqual(stillThree, 3)
        await connection.close(error: AgentIngestionError.remote("disconnected"))
        for task in [second, fourth, fifth] {
            let result = await task.value
            XCTAssertEqual(result, "disconnected")
        }
    }

    @MainActor
    func testWindowUnsubscribeDrainCompletesWaiterAcrossAllTransports() async throws {
        for transport in [AgentTransportKind.ssh, .sshTmux, .mosh, .moshTmux] {
            let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                incarnation: AgentIncarnationToken("window-test")!, transport: transport, capabilities: [.observe])
            let handle = try AppleWindowTestHandle()
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
            let finished = expectation(description: "unsubscribe drains one window")
            let request = Task {
                do {
                    let reply = try await connection.request(["kind": .string("unsubscribe"), "thread": .string("thread")])
                    XCTAssertEqual(reply.object["kind"]?.stringValue, "window.cancelled")
                } catch { XCTFail("Unsubscribe failed: \(error)") }
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertFalse(connection.isClosed)
            await connection.close(); _ = await request.result
        }
    }

    @MainActor
    func testAmbiguousSentControlsCloseOnlyIngestionChildWhileReadAbandonmentPreservesItAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for kind in ["subscribe", "unsubscribe", "window.release", "window.read", "summary"] {
                for cancel in [false, true] {
                    let handle = try AppleWindowTestHandle(heldRequestKinds: [kind])
                    let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                        incarnation: AgentIncarnationToken("ambiguous-control")!, transport: transport, capabilities: [.observe])
                    let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
                    let siblingHandle = try AppleWindowTestHandle()
                    let siblingConnection = try await AppleAgentIngestionConnection.open(factory: .init { _ in siblingHandle }, binding: binding)
                    let request = Task {
                        try await connection.request(["kind": .string(kind), "thread": .string("thread"),
                            "interest": .string("slow"), "operation": .string("bootstrap"), "windowVersion": .number(0)],
                            deadline: cancel ? .seconds(2) : .milliseconds(40))
                    }
                    for _ in 0..<200 {
                        if await handle.sentKinds.contains(kind) { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let reachedWire = await handle.sentKinds.contains(kind)
                    XCTAssertTrue(reachedWire)
                    if cancel { request.cancel() }
                    do { _ = try await request.value; XCTFail("unanswered request succeeded") }
                    catch {
                        if cancel { XCTAssertTrue(error is CancellationError) }
                        else { XCTAssertEqual(error as? AgentIngestionError, .remote("deadlineExceeded")) }
                    }
                    let control = ["subscribe", "unsubscribe", "window.release"].contains(kind)
                    XCTAssertEqual(connection.isClosed, control, "ambiguous \(kind) must retire only its ingestion relay")
                    if control {
                        for _ in 0..<200 {
                            if await handle.isClosed { break }
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        let childClosed = await handle.isClosed
                        XCTAssertTrue(childClosed)
                    } else {
                        let sibling = try await connection.request(["kind": .string("heartbeat")])
                        XCTAssertEqual(sibling.object["kind"]?.stringValue, "ack")
                        XCTAssertFalse(connection.isClosed)
                        await connection.close()
                    }
                    let otherChild = try await siblingConnection.request(["kind": .string("heartbeat")])
                    XCTAssertEqual(otherChild.object["kind"]?.stringValue, "ack", "closing one relay must preserve its sibling on the same carrier")
                    XCTAssertFalse(siblingConnection.isClosed)
                    await siblingConnection.close()
                }
            }
        }
    }

    @MainActor
    func testExplicitControlRejectionsPreserveSiblingRequestsAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for kind in ["subscribe", "unsubscribe", "window.release"] {
                for code in ["busy", "unknownThread"] {
                    let handle = try AppleWindowTestHandle(requestRejections: [kind: code])
                    let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                        incarnation: AgentIncarnationToken("rejected-control")!, transport: transport, capabilities: [.observe])
                    let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
                    do {
                        _ = try await connection.request(["kind": .string(kind), "thread": .string("thread"), "interest": .string("slow")])
                        XCTFail("remote rejection was discarded")
                    } catch { XCTAssertEqual(error as? AgentIngestionError, .remote(code)) }
                    XCTAssertFalse(connection.isClosed)
                    let sibling = try await connection.request(["kind": .string("heartbeat")])
                    XCTAssertEqual(sibling.object["kind"]?.stringValue, "ack")
                    let kinds = await handle.sentKinds
                    XCTAssertEqual(kinds.filter { $0 == kind }.count, 1, "controls are never replayed")
                    await connection.close()
                }
            }
        }
    }

    @MainActor
    func testUnsentControlAbandonmentDropsQueuedWritesAndRestoresWatchGateAcrossTransports() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            for kind in ["subscribe", "unsubscribe", "window.release"] {
                for cancel in [false, true] {
                    let gate = AppleSearchTestGate()
                    let handle = try AppleWindowTestHandle(windowAckGate: gate)
                    let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 4,
                        incarnation: AgentIncarnationToken("queued-control")!, transport: transport, capabilities: [.observe])
                    let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: binding)
                    let snapshot = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"{"version":1,"epoch":"fixture","viewportSegmentIDs":["head"],"headSegmentID":"head","hasOlder":false,"hasNewer":false,"atLiveHead":true,"liveCursor":"live","transition":"bootstrap","retainsOutgoing":false}"#.utf8))
                    var delivered = 0
                    connection.onWindowPage = { _, _ in delivered += 1; return .init(snapshot: snapshot, accepted: true) }
                    try await handle.watchWindow("watch_queued_control")
                    for _ in 0..<200 {
                        if await gate.isWaiting { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let blocked = await gate.isWaiting
                    XCTAssertTrue(blocked)
                    // Subscribe queues behind the blocked writer; teardown of
                    // this same thread waits for its committed watch to drain.
                    let request = Task {
                        try await connection.request(["kind": .string(kind),
                            "thread": .string(kind == "subscribe" ? "sibling" : "thread"), "interest": .string("slow")],
                            deadline: cancel ? .seconds(2) : .milliseconds(30))
                    }
                    if cancel { try await Task.sleep(for: .milliseconds(20)); request.cancel() }
                    do { _ = try await request.value; XCTFail("blocked control unexpectedly completed") }
                    catch {
                        if cancel { XCTAssertTrue(error is CancellationError) }
                        else { XCTAssertEqual(error as? AgentIngestionError, .remote("deadlineExceeded")) }
                    }
                    XCTAssertFalse(connection.isClosed, "known-unsent control can safely preserve siblings")
                    await gate.release()
                    _ = try await connection.request(["kind": .string("heartbeat")])
                    let sent = await handle.sentKinds
                    XCTAssertFalse(sent.contains(kind), "abandoned \(kind) escaped its writer/drain queue")
                    try await handle.watchWindow("watch_after_abandonment")
                    for _ in 0..<200 {
                        if delivered == 2, await gate.isWaiting { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    XCTAssertEqual(delivered, 2, "unsent teardown must restore the previous watch gate")
                    await gate.release()
                    _ = try await connection.request(["kind": .string("heartbeat")])
                    await connection.close()
                }
            }
        }
    }

    @MainActor
    func testWindowCancellationDoesNotCloseSiblingRequests() async throws {
        let handle = try AppleWindowTestHandle()
        let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
        let request = Task { try await connection.request(["kind": .string("window.read"), "thread": .string("thread"),
            "operation": .string("bootstrap"), "windowVersion": .number(0)]) }
        for _ in 0..<100 {
            if await handle.didRead { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let read = await handle.didRead
        XCTAssertTrue(read)
        request.cancel(); _ = await request.result
        let heartbeat = try await connection.request(["kind": .string("heartbeat")])
        XCTAssertEqual(heartbeat.object["kind"]?.stringValue, "ack")
        for _ in 0..<100 {
            if await handle.didCancel { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let cancelled = await handle.didCancel
        XCTAssertTrue(cancelled)
        XCTAssertFalse(connection.isClosed)
        await connection.close()
    }

    @MainActor
    func testWindowHandshakeRejectsOldVersionAndMissingPartitionCapability() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await AppleAgentIngestionConnection.withSearchDeadline(.milliseconds(20)) {
                try await Task.sleep(for: .seconds(5))
                return true
            }
            XCTFail("search deadline was ignored")
        } catch { XCTAssertLessThan(started.duration(to: .now), .seconds(1)) }
        let gate = AppleSearchTestGate()
        let blocked = ContinuousClock.now
        do {
            _ = try await AppleAgentIngestionConnection.withSearchDeadline(.milliseconds(20)) {
                await gate.wait(); return true
            }
            XCTFail("shared opening blocked search timeout")
        } catch { XCTAssertLessThan(blocked.duration(to: .now), .seconds(1)) }
        await gate.release()
        for piSessions in [false, true] {
            let handle = try AppleWindowTestHandle(piSessions: piSessions)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
            XCTAssertEqual(connection.supportsPiSessions, piSessions)
            await connection.close()
        }
        for openCodeSessions in [false, true] {
            let handle = try AppleWindowTestHandle(openCodeSessions: openCodeSessions)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
            XCTAssertEqual(connection.supportsOpenCodeSessions, openCodeSessions)
            XCTAssertFalse(connection.supportsPiSessions)
            await connection.close()
        }
        for kimiSessions in [false, true] {
            let handle = try AppleWindowTestHandle(kimiSessions: kimiSessions)
            let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
            XCTAssertEqual(connection.supportsKimiSessions, kimiSessions)
            XCTAssertFalse(connection.supportsPiSessions)
            XCTAssertFalse(connection.supportsOpenCodeSessions)
            await connection.close()
        }
        for (version, partitions) in [(2, true), (3, false)] {
            let handle = try AppleWindowTestHandle(version: version, partitions: partitions)
            do {
                let connection = try await AppleAgentIngestionConnection.open(factory: .init { _ in handle }, binding: makeBinding())
                await connection.close()
                XCTFail("Incompatible window protocol was accepted")
            } catch {
                let closed = await handle.isClosed
                XCTAssertTrue(closed)
            }
        }
    }

    private func makeBinding() -> AgentTerminalBinding {
        AgentTerminalBinding(
            liveSessionID: UUID(uuidString: "A11CE000-0000-4000-8000-000000000004")!,
            carrierGeneration: 4,
            incarnation: AgentIncarnationToken("test-incarnation")!,
            transport: .ssh,
            capabilities: [.observe]
        )
    }

    @MainActor
    private func scopedPaneFixture(_ scopes: [Int: Int], holdHistory: Bool = true) async throws
        -> (AgentCenterV2Coordinator, AgentSessionSource, [(id: AgentThreadID, route: AppleAgentProjectionRoute)], AppleScopedReaderTestFactory) {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-scopes-\(UUID()).json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let session = UUID(), host = UUID(), factory = AppleScopedReaderTestFactory(scopes, holdHistory: holdHistory)
        let token = try XCTUnwrap(AgentIncarnationToken("fixture-carrier"))
        let carrier = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 4, incarnation: token,
                                          transport: .sshTmux, capabilities: [.observe])
        let source = AgentSessionSource(registrationID: UUID(), sessionID: session, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, automaticallyProbeLifecycleIntegration: false,
            send: { _, _ in false }, jump: { _ in },
            projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) }, readCarrier: { carrier })
        coordinator.sessionRoutes[session] = .init(hostID: host, hostDisplayLabel: "fixture",
            source: source, profiles: { [] }, carrierGeneration: 4)
        var panes: [(id: AgentThreadID, route: AppleAgentProjectionRoute)] = []
        for pid in scopes.keys.sorted() {
            let id = try XCTUnwrap(AgentThreadID(hostID: host, providerID: .claude, providerSessionID: "pane-\(pid)"))
            let binding = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 4, incarnation: token,
                transport: .sshTmux, tmuxSession: "rig", windowID: "1", paneID: "\(pid)", agentPID: pid, capabilities: [.observe, .send])
            let location = AgentLocation(sessionID: session, hostName: "fixture", transportLabel: "ssh",
                tmuxSessionName: "rig", windowID: 1, windowName: "rig", paneID: pid)
            let locator = Data(("/" + id.providerSessionID).utf8).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
            let route = AppleAgentProjectionRoute(transcriptRef: locator, providerID: .claude, binding: binding, source: source)
            coordinator.threadRoutes[id] = .init(registrationID: source.registrationID, location: location, profile: .builtInClaudeCode,
                binding: binding, sourceIdentity: "fixture", lifecycleEvent: .init(version: 9, provider: "claude", event: "Stop",
                    state: .idle, reason: "", timestampNanoseconds: 1, providerSessionID: id.providerSessionID,
                    turnID: "", notificationType: "", permissionMode: "", agentPID: pid, transcriptRef: locator))
            await coordinator.runtime.register(.init(id: id, providerName: "Claude", availability: .init(content: true, status: true,
                actions: true, spawn: false, fork: false, search: true)), binding: binding)
            panes.append((id, route))
        }
        return (coordinator, source, panes, factory)
    }

    @MainActor
    func testPlainMoshLeaseCallbackPreservesTheOpeningThatRenewsSSH() async throws {
        let coordinator = AgentCenterV2Coordinator(metadata: .init(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("mosh-renewal-\(UUID()).json")))
        await coordinator.setExperimentEnabled(true)
        coordinator.setSurfaceDemand(true)
        let leases = MoshAgentReadCarrier<Int>(close: { _ in })
        leases.replace(with: 1)
        let registration = UUID(), session = UUID()
        let carrier = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 4, incarnation: makeBinding().incarnation,
            transport: .mosh, capabilities: [.observe])
        let process = AgentTerminalBinding(liveSessionID: session, carrierGeneration: 4, incarnation: carrier.incarnation,
            transport: .mosh, agentPID: 42, capabilities: [.observe])
        var events: [Bool] = []
        leases.onChange = { ready in
            events.append(ready)
            coordinator.agentCarrierChanged(sessionID: session, registrationID: registration, connected: ready, transport: .mosh)
        }
        let source = AgentSessionSource(registrationID: registration, sessionID: session, discover: { .success([]) },
            observe: { _ in nil }, inspect: { _ in nil }, automaticallyProbeLifecycleIntegration: false,
            send: { _, _ in false }, jump: { _ in }, projectorExecAvailability: { _, _ in .available(.init { request in
                let hello = try XCTUnwrap(JSONDecoder().decode(AgentJSONValue.self, from: request.stdin.dropFirst(4)).objectValue)
                let renew = hello["contextPID"] != nil
                let lease = try await leases.acquire(isUsable: { $0 == 2 || !renew }, open: { 2 })
                return try AppleWindowTestHandle(epoch: "lease-\(lease.value)", contextScope: String(format: "%016x", lease.value))
            }) }, readCarrier: { carrier })
        coordinator.sessionRoutes[session] = .init(hostID: UUID(), hostDisplayLabel: "fixture", source: source,
                                                  profiles: { [] }, carrierGeneration: 4)
        let (_, old) = try await coordinator.nativeHost(source: source)
        let (host, next) = try await coordinator.nativeHost(source: source, context: process)
        let closed = await waitForInitialPrefetch { old.isClosed }
        XCTAssertTrue(closed)
        XCTAssertEqual(events, [false, true])
        XCTAssertEqual(next.epoch, "lease-2")
        XCTAssertTrue(coordinator.ingestionHosts[.init(sessionID: session, binding: process)] === host)
        _ = try await next.request(["kind": .string("heartbeat")])
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testFourthSelectedScopeRetiresIdleLRUAndReopensItsReaderPlace() async throws {
        let (coordinator, source, panes, factory) = try await scopedPaneFixture([41: 2, 42: 3, 43: 4])
        let catalog = try await coordinator.nativeHost(source: source)
        let oldest = panes[0], recent = panes[1], selected = panes[2]
        for pane in [oldest, recent] {
            coordinator.projectDiscoveredTranscript(pane.id, route: pane.route)
            await coordinator.projectionTasks[pane.id]?.value
        }
        let oldestKey = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: oldest.route.binding)
        let old = try XCTUnwrap(coordinator.ingestionHosts[oldestKey]?.connection)
        coordinator.presentation.selectedThreadID = oldest.id
        coordinator.openSearchResult(.init(threadID: oldest.id, recordID: "message-3", excerpt: "", sequence: 3))
        await coordinator.projectionTasks[oldest.id]?.value
        coordinator.presentation.finishSearchLanding(try XCTUnwrap(coordinator.presentation.searchLanding))
        coordinator.readerPlaces.removeValue(forKey: oldest.id) // The detached place is still in Core.
        coordinator.noteWindowSelection(recent.id)
        _ = try await coordinator.nativeHost(source: source)
        let catalogRelay = try await factory.relay(1)
        try await catalogRelay.injectFrame([["kind": .string("page.begin"), "id": .string("watch_catalog"),
            "thread": .string("catalog-1"), "sourceIdentity": .string("initial-fixture"), "operation": .string("bootstrap")]])
        _ = try await catalog.1.request(["kind": .string("heartbeat")])
        XCTAssertTrue(catalog.1.hasPendingTransaction)
        coordinator.ingestionOpenDetails.insert(oldest.id)
        let send = try XCTUnwrap(AgentTextSendRequest(threadID: recent.id, binding: recent.route.binding, text: "fixture", queueWhenWorking: false))
        let lease = try await coordinator.runtime.acquireLease(threadID: recent.id, action: .send, binding: recent.route.binding, textRequest: send)
        let protected = await coordinator.runtime.ingestionWindowSnapshot(for: recent.id)
        XCTAssertEqual(protected?.retainsOutgoing, true)
        coordinator.presentation.selectedThreadID = selected.id
        coordinator.refreshVisibleTranscript(selected.id)
        await coordinator.projectionTasks[selected.id]?.value
        let stillOccupied = await factory.opened
        XCTAssertEqual(stillOccupied, [1, 2, 3], "a displayed reader, an unresolved send and a partial watch page own the relays")
        try await catalogRelay.injectFrame([["kind": .string("page.end"), "id": .string("watch_catalog"),
            "thread": .string("catalog-1"), "records": .number(0), "hasNewer": .bool(false), "hasOlder": .bool(false),
            "liveCursor": .string("live"), "window": .object(["lane": .string("bootstrap"), "version": .number(1),
                "segmentID": .string("head"), "before": .string("b"), "after": .string("a"),
                "hasOlder": .bool(false), "hasNewer": .bool(false)])]])
        let idle = await waitForInitialPrefetch { !catalog.1.hasPendingTransaction }
        XCTAssertTrue(idle)
        await coordinator.runtime.releaseLease(lease)
        coordinator.ingestionOpenDetails.remove(oldest.id)
        coordinator.presentation.selectedThreadID = selected.id
        coordinator.ingestionOpenDetails.insert(selected.id)
        coordinator.refreshVisibleTranscript(selected.id)
        await coordinator.projectionTasks[selected.id]?.value
        let admissions = await factory.opened
        XCTAssertEqual(admissions, [1, 2, 3, 4])
        XCTAssertTrue(old.isClosed)
        XCTAssertEqual(Set(coordinator.ingestionHosts.values.map(ObjectIdentifier.init)).count, 3)
        XCTAssertEqual(coordinator.readerPlaces[oldest.id]?.recordID, "message-3")
        XCTAssertEqual(coordinator.projectionRoutes[oldest.id]?.transcriptRef, oldest.route.transcriptRef)
        XCTAssertEqual(coordinator.ingestionScopes[oldestKey], "0000000000000002")
        XCTAssertEqual(coordinator.presentation.threadSnapshots[selected.id]?.messages.last?.recordID, "message-10")
        coordinator.ingestionOpenDetails.remove(selected.id)
        coordinator.cancelInitialPrefetch(selected.id)
        coordinator.presentation.selectedThreadID = oldest.id
        coordinator.ingestionOpenDetails.insert(oldest.id)
        coordinator.refreshVisibleTranscript(oldest.id)
        await coordinator.projectionTasks[oldest.id]?.value
        let reopened = try await factory.relay(2)
        let seeks = await reopened.seekRequests
        XCTAssertEqual(seeks.last?["recordID"], .string("message-3"))
        XCTAssertFalse(coordinator.ingestionHosts[oldestKey]?.connection === old)
        await coordinator.setExperimentEnabled(false)
    }

    @MainActor
    func testVisibleInventoryReclaimsOneIdleRelayAfterSelectedWork() async throws {
        let (coordinator, source, panes, factory) = try await scopedPaneFixture([41: 2, 42: 3, 43: 4], holdHistory: false)
        addTeardownBlock { await coordinator.setExperimentEnabled(false) }
        coordinator.heartbeatSleep = { _ in try await Task.sleep(for: .seconds(60)) }
        let key = AppleAgentIngestionHostKey(sessionID: source.sessionID)
        let inventoryKey = "\(source.sessionID.uuidString):native"
        @MainActor func refreshInventory() async {
            coordinator.inventoryRetryAfter[inventoryKey] = .distantPast
            coordinator.startInventory(sessionID: source.sessionID)
            await coordinator.inventoryTasks[inventoryKey]?.value
        }
        await refreshInventory()
        let catalogue = try XCTUnwrap(coordinator.ingestionHosts[key]?.connection)
        let listed = try XCTUnwrap(AgentThreadID(hostID: panes[0].id.hostID, providerID: .claude, providerSessionID: "catalog-1"))
        XCTAssertNotNil(coordinator.historicalRoutes[listed])
        var peers: [AppleAgentIngestionConnection] = []
        coordinator.presentation.setThreadDetailVisible(true)
        for pane in panes {
            coordinator.presentation.selectedThreadID = pane.id
            coordinator.ingestionOpenDetails = [pane.id]
            coordinator.refreshVisibleTranscript(pane.id)
            await coordinator.projectionTasks[pane.id]?.value
            await coordinator.initialPrefetchTasks[pane.id]?.value
            let host = try XCTUnwrap(coordinator.ingestionHosts[.init(sessionID: source.sessionID, binding: pane.route.binding)])
            await host.interestTask?.value
            XCTAssertTrue(host.bootstrapped.contains(pane.id))
            peers.append(try XCTUnwrap(host.connection))
        }
        let opened = await factory.opened
        XCTAssertEqual(opened, [1, 2, 3, 4])
        XCTAssertTrue(catalogue.isClosed)
        XCTAssertNil(coordinator.ingestionHosts[key])

        let selected = panes[2]
        let relay = try await factory.relay(4)
        await relay.hold("window.ack")
        coordinator.requestOlderPage(selected.id)
        let ackPending = await waitForInitialPrefetch { await relay.heldCount("window.ack") == 1 }
        XCTAssertTrue(ackPending)
        coordinator.presentation.setThreadDetailVisible(false)
        coordinator.presentation.onAction?(.detailVisibility(selected.id, false, mount: nil))
        let onList = await waitForInitialPrefetch { !coordinator.isDisplayingThread(selected.id) }
        XCTAssertTrue(onList)
        let siblingsIdle = await waitForInitialPrefetch {
            panes.prefix(2).allSatisfy { pane in
                guard let host = coordinator.ingestionHosts[.init(sessionID: source.sessionID, binding: pane.route.binding)] else { return false }
                return host.interestTask == nil && host.connection?.hasPendingTransaction == false
            }
        }
        XCTAssertTrue(siblingsIdle)
        await refreshInventory()
        XCTAssertNil(coordinator.ingestionHosts[key], "a visible list yields until the selected page's ACK finishes")
        try await relay.release("window.ack")
        await coordinator.projectionTasks[selected.id]?.value

        let send = try XCTUnwrap(AgentTextSendRequest(threadID: selected.id, binding: selected.route.binding, text: "fixture", queueWhenWorking: false))
        let lease = try await coordinator.runtime.acquireLease(threadID: selected.id, action: .send, binding: selected.route.binding, textRequest: send)
        coordinator.presentation.pendingSends[selected.id] = lease.token
        await refreshInventory()
        XCTAssertNil(coordinator.ingestionHosts[key], "a send on this endpoint has priority even when two other scopes are idle")
        let retry = try XCTUnwrap(coordinator.inventoryRetryTasks[source.sessionID])
        await coordinator.runtime.releaseLease(lease)
        coordinator.presentation.pendingSends.removeValue(forKey: selected.id)

        await retry.value
        await coordinator.inventoryTasks[inventoryKey]?.value
        let restored = try XCTUnwrap(coordinator.ingestionHosts[key])
        let admissions = await factory.opened
        XCTAssertEqual(admissions, [1, 2, 3, 4, 1])
        XCTAssertEqual(restored.threads[listed], "catalog-1")
        XCTAssertEqual(coordinator.nativeInventoryWorked[source.sessionID], true)
        XCTAssertTrue(peers[0].isClosed)
        XCTAssertFalse(peers[1].isClosed)
        XCTAssertFalse(peers[2].isClosed)
        XCTAssertEqual(Set(coordinator.ingestionHosts.values.map(ObjectIdentifier.init)).count, 3)
    }

    @MainActor
    func testReturnInventoryRestoresBothLivePIDWatchesOnSuccessorPeer() async throws {
        for scope in [1, 2] {
            let (coordinator, source, panes, _) = try await scopedPaneFixture([41: scope, 42: scope])
            let selected = panes[0], sibling = panes[1]
            let catalog = try await coordinator.nativeHost(source: source)
            let original = try await coordinator.nativeHost(source: source, context: selected.route.binding)
            for pane in panes {
                coordinator.projectDiscoveredTranscript(pane.id, route: pane.route)
                await coordinator.projectionTasks[pane.id]?.value
            }
            let siblingKey = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: sibling.route.binding)
            XCTAssertTrue(coordinator.ingestionHosts[siblingKey] === original.0)
            coordinator.presentation.selectedThreadID = selected.id
            coordinator.ingestionOpenDetails.insert(selected.id)
            coordinator.ingestionVisibleCards.insert(sibling.id)
            coordinator.scheduleNativeInterests()
            await original.0.interestTask?.value
            XCTAssertEqual(original.0.interests[sibling.id], false)
            coordinator.setSurfaceDemand(false)
            await original.0.interestTask?.value
            await original.1.close()
            if catalog.0 !== original.0 { await catalog.1.close() }
            coordinator.setSurfaceDemand(true, restoring: selected.id)
            let restored = await waitForInitialPrefetch {
                guard let host = coordinator.ingestionHosts[siblingKey] else { return false }
                return host !== original.0 && host.interests[selected.id] == true && host.interests[sibling.id] == false &&
                    coordinator.nativeInventoryWorked[source.sessionID] == true && coordinator.inventoryTasks.isEmpty
            }
            XCTAssertTrue(restored)
            let host = try XCTUnwrap(coordinator.ingestionHosts[siblingKey])
            let peer = try XCTUnwrap(host.connection)
            XCTAssertTrue(peer.isSubscribed(sibling.id.providerSessionID))
            XCTAssertFalse(host.bootstrapped.contains(sibling.id))
            await coordinator.setExperimentEnabled(false)
        }
    }

    @MainActor
    func testProcessContextsShareOnlyAdmittedServiceAndKeepSiblingWaiters() async throws {
        for transport: AgentTransportKind in [.ssh, .sshTmux, .mosh, .moshTmux] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-context-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            await coordinator.setExperimentEnabled(true)
            await coordinator.setApplicationActive(true)
            coordinator.setSurfaceDemand(true)
            let original = makeBinding()
            func context(_ pid: Int?) -> AgentTerminalBinding {
                AgentTerminalBinding(liveSessionID: original.liveSessionID, carrierGeneration: 4,
                    incarnation: AgentIncarnationToken("context-\(pid ?? 0)")!, transport: transport,
                    agentPID: pid, capabilities: [.observe])
            }
            let carrier = context(nil)
            let factory = AppleContextTestFactory()
            let source = AgentSessionSource(registrationID: UUID(), sessionID: carrier.liveSessionID,
                discover: { .success([]) }, observe: { _ in nil }, inspect: { _ in nil },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in },
                projectorExecAvailability: { _, _ in .available(.init { try await factory.open($0) }) },
                readCarrier: { carrier })
            coordinator.sessionRoutes[carrier.liveSessionID] = AppleAgentSessionRoute(hostID: UUID(), hostDisplayLabel: "fixture",
                source: source, profiles: { [] }, carrierGeneration: 4)
            let baseline = try await coordinator.nativeHost(source: source)
            let pinned = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "pinned")!
            _ = try await coordinator.nativeHost(source: source, context: context(99))
            coordinator.historicalRoutes[pinned] = .init(transcriptRef: "/fixture/pinned", providerID: .claude,
                binding: context(99), source: source)
            let first = Task { try await coordinator.nativeHost(source: source, context: context(42)) }
            let second = Task { try await coordinator.nativeHost(source: source, context: context(42)) }
            let cancelled = Task { try await coordinator.nativeHost(source: source, context: context(42)) }
            for _ in 0..<100 { if await factory.pending { break }; try await Task.sleep(for: .milliseconds(10)) }
            let pending = await factory.pending; XCTAssertTrue(pending)
            do {
                _ = try await coordinator.nativeHost(source: source, context: context(100))
                XCTFail("the held hello and two established relays already occupy three channels")
            } catch { XCTAssertEqual(error as? AgentIngestionError, .capacityExceeded) }
            let occupied = await factory.contexts
            XCTAssertEqual(occupied, [0, 99, 42])
            cancelled.cancel(); await factory.release()
            let a = try await first.value, b = try await second.value
            XCTAssertTrue(a.0 === baseline.0 && b.0 === baseline.0)
            do { _ = try await cancelled.value; XCTFail("Cancelled borrower succeeded") } catch { }
            let reused = try await coordinator.nativeHost(source: source, context: context(42))
            XCTAssertTrue(reused.0 === baseline.0)
            let other = try await coordinator.nativeHost(source: source, context: context(99))
            XCTAssertFalse(other.0 === baseline.0)
            let lateOpen = Task { try await coordinator.nativeHost(source: source, context: context(43)) }
            let opening = await waitForInitialPrefetch { await factory.pending }
            XCTAssertTrue(opening)
            lateOpen.cancel()
            _ = await lateOpen.result
            do {
                _ = try await coordinator.nativeHost(source: source, context: context(100),
                    existingExec: (carrier, .init { try await factory.open($0) }))
                XCTFail("a cancelled factory still owns its channel reservation until it returns")
            } catch { XCTAssertEqual(error as? AgentIngestionError, .capacityExceeded) }
            await factory.release()
            let borrowedAgain = try await coordinator.nativeHost(source: source)
            XCTAssertTrue(borrowedAgain.0 === baseline.0, "An admitted connection must not be replaced by a new alias")
            let thread = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "collision")!
            try coordinator.claimNativeThread(thread, host: baseline.0)
            XCTAssertThrowsError(try coordinator.claimNativeThread(thread, host: other.0))
            let otherSession = AppleAgentIngestionHostKey(sessionID: UUID())
            // Core thread identity spans terminal sessions; a separate session
            // must not bypass the cross-scope conflict fence.
            coordinator.ingestionHosts = coordinator.ingestionHosts.filter { $0.value !== other.0 }
            coordinator.ingestionHosts[otherSession] = other.0
            XCTAssertThrowsError(try coordinator.claimNativeThread(thread, host: other.0))
            _ = try await baseline.1.request(["kind": .string("heartbeat")])
            let requests = await factory.contexts
            XCTAssertEqual(requests, [0, 99, 42, 43], "only new contexts open channels")
            let abandoned = Task { try await coordinator.nativeHost(source: source, context: context(200)) }
            for _ in 0..<100 { if await factory.contexts.contains(200) { break }; try await Task.sleep(for: .milliseconds(10)) }
            abandoned.cancel()
            let abandonedKey = AppleAgentIngestionHostKey(sessionID: source.sessionID, binding: context(200))
            for _ in 0..<100 { if coordinator.ingestionHosts[abandonedKey] == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(coordinator.ingestionHosts[abandonedKey], "Sole cancellation must retire a still-suspended opening")
            do { _ = try await abandoned.value; XCTFail("Abandoned opening succeeded") } catch { }
            coordinator.closeIngestionHosts()
            // Simulate background/foreground after the provider exited. The
            // fixture refuses any further PID-based bootstrap after this point.
            await factory.exited()
            let resumed = try await coordinator.nativeHost(source: source, context: context(42))
            XCTAssertEqual(resumed.1.contextScope, "0000000000000001")
            let reconnects = await factory.scopeRequests
            XCTAssertEqual(reconnects, ["0000000000000001"])
            // Foreground helper upgrade: EOF retires the old pooled host;
            // concurrent borrowers admit one new epoch in the retained scope.
            await factory.upgrade()
            for _ in 0..<100 { if resumed.1.isClosed { break }; try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(resumed.1.isClosed)
            let reconnectA = Task { try await coordinator.nativeHost(source: source, context: context(42)) }
            let reconnectB = Task { try await coordinator.nativeHost(source: source, context: context(42)) }
            let upgraded = try await reconnectA.value
            let upgradedSibling = try await reconnectB.value
            XCTAssertTrue(upgraded.0 === upgradedSibling.0)
            XCTAssertFalse(upgraded.0 === resumed.0)
            XCTAssertEqual(upgraded.1.epoch, "fixture_1")
            XCTAssertEqual(upgraded.1.contextScope, "0000000000000001")
            _ = try await upgraded.1.request(["kind": .string("heartbeat")])
            coordinator.closeIngestionHosts()
            await factory.allowProcesses()
            for pid in 100..<103 {
                _ = try await coordinator.nativeHost(source: source, context: context(pid))
            }
            for host in coordinator.ingestionHosts.values { if let connection = host.connection { await connection.close() } }
            let next = try await coordinator.nativeHost(source: source, context: context(103))
            XCTAssertFalse(next.1.isClosed, "closed scopes release their channel")
            coordinator.closeIngestionHosts()
            await coordinator.setExperimentEnabled(false)
            for _ in 0..<100 { if await factory.allClosed { break }; try await Task.sleep(for: .milliseconds(10)) }
            let closed = await factory.allClosed; XCTAssertTrue(closed)
        }
    }
}

/// Each exec opens a fresh peer. Only its hello identifies which PID roots coincide.
private actor AppleScopedReaderTestFactory {
    let scopes: [Int: Int]
    let holdHistory: Bool
    private(set) var opened: [Int] = []
    private var latest: [Int: AppleInitialPrefetchTestHandle] = [:]
    init(_ scopes: [Int: Int], holdHistory: Bool) {
        self.scopes = scopes
        self.holdHistory = holdHistory
    }

    func open(_ request: AgentExecRequest) throws -> AppleInitialPrefetchTestHandle {
        let hello = try XCTUnwrap(JSONDecoder().decode(AgentJSONValue.self, from: request.stdin.dropFirst(4)).objectValue)
        let scope: Int
        if let known = hello["contextScope"]?.stringValue { scope = try XCTUnwrap(Int(known, radix: 16)) }
        else if let pid = hello["contextPID"]?.numberValue { scope = try XCTUnwrap(scopes[NSDecimalNumber(decimal: pid).intValue]) }
        else { scope = 1 }
        let sessions = scopes.filter { $0.value == scope }.keys.map { "pane-\($0)" }
        let peer = try AppleInitialPrefetchTestHandle(epoch: "scope-\(scope)", scope: String(format: "%016x", scope),
                                                      sessions: sessions + ["catalog-\(scope)"], holdHistory: holdHistory)
        opened.append(scope)
        latest[scope] = peer
        return peer
    }

    func relay(_ scope: Int) throws -> AppleInitialPrefetchTestHandle { try XCTUnwrap(latest[scope]) }
}

private actor AppleContextTestFactory {
    private(set) var contexts: [Int] = []
    private var handles: [AppleWindowTestHandle] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var processExited = false
    private var serviceGeneration = 0
    private(set) var scopeRequests: [String] = []
    var pending: Bool { gate != nil }
    var allClosed: Bool { get async {
        for handle in handles { if !(await handle.isClosed) { return false } }
        return true
    } }
    func open(_ request: AgentExecRequest) async throws -> AppleWindowTestHandle {
        let hello = try JSONDecoder().decode(AgentJSONValue.self, from: request.stdin.dropFirst(4)).objectValue!
        let pid = hello["contextPID"]?.numberValue.map { NSDecimalNumber(decimal: $0).intValue } ?? 0
        if let scope = hello["contextScope"]?.stringValue {
            scopeRequests.append(scope)
        } else if processExited { throw AgentIngestionError.remote("contextProcessUnavailable") }
        contexts.append(pid)
        if pid == 200 { try await Task.sleep(for: .seconds(30)) }
        if pid == 42 || pid == 43 { await withCheckedContinuation { gate = $0 } }
        let epoch = pid >= 99 ? "scope_\(pid)" : "fixture"
        let handle = try AppleWindowTestHandle(epoch: serviceGeneration == 0 ? epoch : "\(epoch)_\(serviceGeneration)",
            contextScope: pid >= 99 ? String(format: "%016x", pid) : "0000000000000001")
        handles.append(handle); return handle
    }
    func release() { gate?.resume(); gate = nil }
    func exited() { processExited = true }
    func allowProcesses() { processExited = false }
    func upgrade() async {
        serviceGeneration += 1
        for handle in handles { await handle.cancel() }
    }
}

/// The Codex conversations a test host lists, read at each inventory
/// request; a held catalog parks the pass that reads it.
private actor AppleInventoryTestCatalog {
    private(set) var sessions: [String] = []
    private var holding = false
    private var incompletePasses = 0
    private var parked: CheckedContinuation<Void, Never>?
    var isParked: Bool { parked != nil }
    func add(_ session: String) { sessions.append(session) }
    func hold() { holding = true }
    func release() { holding = false; parked?.resume(); parked = nil }
    func reportIncomplete(_ passes: Int) { incompletePasses = passes }
    private var failures = 0
    func fail(_ passes: Int) { failures = passes }
    /// Whether this pass fails, as one on a dropped carrier does.
    func takeFailure() -> Bool {
        guard failures > 0 else { return false }
        failures -= 1
        return true
    }
    /// Whether this pass ends reporting a source skipped mid-write.
    func takeIncomplete() -> Bool {
        guard incompletePasses > 0 else { return false }
        incompletePasses -= 1
        return true
    }
    func listed() async -> [String] {
        if holding { await withCheckedContinuation { parked = $0 } }
        return sessions
    }
}

private actor AppleInventoryRecoveryTestFactory {
    private var failures: Int
    private var handles: [AppleWindowTestHandle] = []
    private(set) var attempts = 0
    let catalog = AppleInventoryTestCatalog()
    init(failures: Int = 0) { self.failures = failures }
    func open(_ request: AgentExecRequest) async throws -> any AppleAgentStreamingExecHandle {
        attempts += 1
        if failures > 0 { failures -= 1; throw AgentIngestionError.remote("disconnected") }
        let handle = try AppleWindowTestHandle(catalog: catalog)
        handles.append(handle)
        return handle
    }
    var inventoryDelivered: Bool {
        get async { guard let handle = handles.last else { return false }; return await handle.sentKinds.contains("inventory") }
    }
    var inventoryRequests: Int {
        get async {
            var count = 0
            for handle in handles { count += await handle.sentKinds.filter { $0 == "inventory" }.count }
            return count
        }
    }
}

private actor AppleSearchTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor AppleWindowTestHandle: AppleAgentStreamingExecHandle {
    private let epoch: String
    private let inventoryRows: Int
    private let inventoryPadding: Int
    private let inventoryBegins: Int
    private let inventoryEndKind: String
    private let holdSummaries: Bool
    private let holdSubscribeAcknowledgments: Bool
    private var pendingSubscriptionIDs: [AgentJSONValue] = []
    private let holdWindowReleases: Bool
    private var pendingWindowReleaseIDs: [AgentJSONValue] = []
    private let heldRequestKinds: Set<String>
    private let requestRejections: [String: String]
    private let windowAckGate: AppleSearchTestGate?
    private let heartbeatGate: AppleSearchTestGate?
    /// Answers a search in two replies, the second only once released.
    private let searchSecondReplyGate: AppleSearchTestGate?
    private let catalog: AppleInventoryTestCatalog?
    private let autoBootstrap: Bool
    private let pageTiming: AgentJSONValue?
    private(set) var summaryRequestID: AgentJSONValue?
    private var frames: [AgentExecFrame]
    private var waiter: CheckedContinuation<AgentExecFrame?, Error>?
    private var closed = false
    private(set) var didRead = false
    private(set) var didCancel = false
    private(set) var sentKinds: [String] = []
    private var sentRequests: [[String: AgentJSONValue]] = []
    func lastRequest(_ kind: String) -> [String: AgentJSONValue]? { sentRequests.last { $0["kind"]?.stringValue == kind } }
    func sentRequestIDs(_ kind: String) -> [String] {
        sentRequests.filter { $0["kind"]?.stringValue == kind }.compactMap { $0["id"]?.stringValue }
    }
    /// `transcriptRef` → request ID of each admitted resolve, in admission order.
    func sentResolves() -> [(ref: String, id: String)] {
        sentRequests.filter { $0["kind"]?.stringValue == "resolve" }.compactMap { request in
            guard let ref = request["transcriptRef"]?.stringValue, let id = request["id"]?.stringValue else { return nil }
            return (ref, id)
        }
    }
    private(set) var subscribeInterests: [String] = []
    private(set) var busyReads = 0
    func rejectReads(_ count: Int) { busyReads = count }

    var isClosed: Bool { closed }

    init(version: Int = 3, partitions: Bool = true, piSessions: Bool = false, openCodeSessions: Bool = false, kimiSessions: Bool = false, readProgress: Bool = false, search: Bool = false, epoch: String = "fixture", contextScope: String = "",
         inventoryRows: Int = 0, inventoryPadding: Int = 0, inventoryBegins: Int = 1,
         inventoryEndKind: String = "inventory.end", holdSummaries: Bool = false,
         windowAckGate: AppleSearchTestGate? = nil, searchSecondReplyGate: AppleSearchTestGate? = nil, autoBootstrap: Bool = false,
         holdSubscribeAcknowledgments: Bool = false, holdWindowReleases: Bool = false,
         heldRequestKinds: Set<String> = [], requestRejections: [String: String] = [:],
         catalog: AppleInventoryTestCatalog? = nil, extraCapabilities: [String] = [], pageTiming: AgentJSONValue? = nil,
         holdHello: Bool = false, heartbeatGate: AppleSearchTestGate? = nil) throws {
        self.epoch = epoch
        self.inventoryRows = inventoryRows
        self.inventoryPadding = inventoryPadding
        self.inventoryBegins = inventoryBegins
        self.inventoryEndKind = inventoryEndKind
        self.holdSummaries = holdSummaries
        self.holdSubscribeAcknowledgments = holdSubscribeAcknowledgments
        self.holdWindowReleases = holdWindowReleases
        self.heldRequestKinds = heldRequestKinds
        self.requestRejections = requestRejections
        self.windowAckGate = windowAckGate
        self.heartbeatGate = heartbeatGate
        self.searchSecondReplyGate = searchSecondReplyGate
        self.catalog = catalog
        self.autoBootstrap = autoBootstrap
        self.pageTiming = pageTiming
        var capabilities: [AgentJSONValue] = [.string("bounded.windows")]
        if partitions { capabilities.append(.string("window.partitions")) }
        if piSessions { capabilities.append(.string("pi.sessions.v1-v3")) }
        if openCodeSessions { capabilities.append(.string("opencode.sqlite.v1-v2")) }
        if kimiSessions { capabilities.append(.string("kimi.wire.v1.4-v1.5")) }
        if readProgress { capabilities.append(.string("read.progress.v1")) }
        if search { capabilities.append(.string("search.v1")) }
        capabilities.append(contentsOf: extraCapabilities.map(AgentJSONValue.string))
        let hello = try AgentIngestionFramer.encode(.object(["kind": .string("hello"), "id": .string("hello"),
            "serviceEpoch": .string(epoch), "contextScope": .string(contextScope), "v": .number(Decimal(version)),
            "capabilities": .array(capabilities)]))
        frames = holdHello ? [] : [AgentExecFrame(carrierGeneration: 4, kind: .stdout(hello))!]
    }

    var waitingForHello: Bool { waiter != nil }

    func nextFrame() async throws -> AgentExecFrame? {
        if !frames.isEmpty { return frames.removeFirst() }
        if closed { return nil }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func send(_ bytes: Data) async throws {
        let value = try JSONDecoder().decode(AgentJSONValue.self, from: bytes.dropFirst(4)).objectValue!
        let kind = value["kind"]!.stringValue!
        sentKinds.append(kind)
        sentRequests.append(value)
        if kind == "heartbeat", let heartbeatGate { await heartbeatGate.wait() }
        if let code = requestRejections[kind] {
            try inject(["kind": .string("error"), "id": value["id"]!, "code": .string(code)])
            return
        }
        if heldRequestKinds.contains(kind) { return }
        if kind == "subscribe", let interest = value["interest"]?.stringValue { subscribeInterests.append(interest) }
        if kind == "subscribe", holdSubscribeAcknowledgments {
            pendingSubscriptionIDs.append(value["id"]!)
            return
        }
        if kind == "window.release", holdWindowReleases {
            pendingWindowReleaseIDs.append(value["id"]!)
            return
        }
        if kind == "summary", busyReads > 0 {
            busyReads -= 1
            try inject(["kind": .string("error"), "code": .string("busy"), "id": value["id"]!])
            return
        }
        if kind == "search", let gate = searchSecondReplyGate {
            let id = value["id"]!
            let first = value["cursor"] == nil
            if !first { await gate.wait() }
            try inject(["kind": .string("search.begin"), "id": id])
            try inject(["kind": .string("search.record"), "id": id, "thread": .string("t1"),
                "recordID": .string(first ? "jsonl:1:2:0" : "jsonl:1:2:9"), "sourceIdentity": .string("jsonl:1:2"),
                "order": .number(first ? 0 : 9), "revision": .number(1),
                "record": .object(["type": .string("message"), "role": .string("user"),
                    "blocks": .array([.object(["type": .string("text"), "text": .string(first ? "first needle" : "second needle")])])])])
            var end: [String: AgentJSONValue] = ["kind": .string("search.end"), "id": id, "records": .number(1),
                                                 "threadsLeft": .number(first ? 1 : 0)]
            if first { end["cursor"] = .string("next_1") }
            try inject(end)
            return
        }
        if kind == "search" {
            // One candidate, one skipped thread, and a cursor to continue.
            let id = value["id"]!
            try inject(["kind": .string("search.begin"), "id": id])
            try inject(["kind": .string("search.record"), "id": id, "thread": .string("t1"), "recordID": .string("jsonl:1:2:0"),
                "sourceIdentity": .string("jsonl:1:2"), "order": .number(0), "revision": .number(1),
                "record": .object(["type": .string("message"), "role": .string("user"),
                    "blocks": .array([.object(["type": .string("text"), "text": .string("found needle")])])])])
            try inject(["kind": .string("search.skipped"), "id": id, "thread": .string("t2"), "code": .string("searchUnsupported")])
            try inject(["kind": .string("search.end"), "id": id, "records": .number(1), "threadsLeft": .number(1), "cursor": .string("next_1")])
            return
        }
        if kind == "inventory" {
            for _ in 0..<inventoryBegins { try inject(["kind": .string("inventory.begin"), "id": value["id"]!]) }
            for index in 0..<inventoryRows {
                try inject(["kind": .string("inventory.thread"), "id": value["id"]!,
                    "thread": .string("inventory_\(index)"), "padding": .string(String(repeating: "x", count: inventoryPadding))])
            }
            if await catalog?.takeFailure() == true {
                try inject(["kind": .string("error"), "code": .string("unavailable"), "id": value["id"]!])
                return
            }
            for session in await catalog?.listed() ?? [] {
                // A host's handles are identifiers whatever the session ID.
                let handle = "handle_" + session.unicodeScalars.map {
                    CharacterSet.alphanumerics.contains($0) && $0.isASCII ? String($0) : "x" }.joined()
                try inject(["kind": .string("inventory.thread"), "id": value["id"]!, "provider": .string("codex"),
                    "sessionID": .string(session), "thread": .string(handle),
                    "transcriptRef": .string("/fixture/\(session)"), "modified": .number(1)])
            }
            var end: [String: AgentJSONValue] = ["kind": .string(inventoryEndKind), "id": value["id"]!, "hasMore": .bool(false)]
            if await catalog?.takeIncomplete() == true { end["incomplete"] = .bool(true) }
            try inject(end)
            return
        }
        if kind == "window.read" {
            didRead = true
            if autoBootstrap {
                if value["operation"]?.stringValue == "head" {
                    let version = value["windowVersion"]?.numberValue ?? 0
                    try inject(["kind": .string("page.begin"), "id": value["id"]!, "thread": .string("thread"),
                        "sourceIdentity": .string("fixture"), "operation": .string("updates"), "from": value["cursor"]!])
                    try inject(["kind": .string("page.end"), "id": value["id"]!, "thread": .string("thread"),
                        "records": .number(0), "hasNewer": .bool(false), "liveCursor": .string("receipt-live"),
                        "window": .object(["lane": .string("revisions"), "version": .number(version + 1)])])
                } else { try watchWindow(value["id"]!.stringValue!) }
            }
            return
        }
        if kind == "window.ack" {
            if let windowAckGate { await windowAckGate.wait() }
            let cursor = value["windowVersion"]?.numberValue == 1 ? "live" : "receipt-live"
            try inject(["kind": .string("window.acked"), "id": value["id"]!, "thread": value["thread"]!,
                        "windowVersion": value["windowVersion"]!, "liveCursor": .string(cursor)])
            return
        }
        if kind == "summary" {
            if holdSummaries { summaryRequestID = value["id"]; return }
            try inject(["kind": .string("summary"), "id": value["id"]!, "thread": .string("thread"),
                "revision": .string("metadata"), "modified": .number(1),
                "records": .array([.object(["type": .string("session-title"), "title": .string("External Codex title")])])])
            return
        }
        if kind == "window.release" {
            try inject(["kind": .string("window.released"), "id": value["id"]!, "thread": value["thread"]!])
            return
        }
        if kind == "window.cancel" { didCancel = true }
        var reply: [String: AgentJSONValue] = ["serviceEpoch": .string(epoch), "id": value["id"]!, "kind": .string("ack")]
        if kind == "unsubscribe" || kind == "window.cancel" {
            reply["kind"] = .string("window.cancelled"); reply["transaction"] = value["transaction"] ?? .string("watch_fixture")
        }
        let frame = AgentExecFrame(carrierGeneration: 4, kind: .stdout(try AgentIngestionFramer.encode(.object(reply))))!
        if let pending = waiter { waiter = nil; pending.resume(returning: frame) } else { frames.append(frame) }
    }

    func cancel() { closed = true; waiter?.resume(returning: nil); waiter = nil }

    func watchWindow(_ id: String, version: Int = 1) throws {
        if version > 1 {
            try inject(["kind": .string("page.begin"), "id": .string(id), "thread": .string("thread"),
                        "sourceIdentity": .string("fixture"), "operation": .string("updates"), "from": .string("live")])
            try inject(["kind": .string("page.end"), "id": .string(id), "thread": .string("thread"), "records": .number(0),
                        "hasNewer": .bool(false), "liveCursor": .string("live-2"),
                        "window": .object(["lane": .string("revisions"), "version": .number(Decimal(version))])])
            return
        }
        try inject(["kind": .string("page.begin"), "id": .string(id), "thread": .string("thread"),
            "sourceIdentity": .string("fixture"), "operation": .string("bootstrap")])
        var end: [String: AgentJSONValue] = ["kind": .string("page.end"), "id": .string(id), "thread": .string("thread"),
            "records": .number(0), "historyCursor": .null, "hasOlder": .bool(false), "hasNewer": .bool(false),
            "liveCursor": .string("live"), "window": .object([
                "lane": .string("bootstrap"), "version": .number(1), "segmentID": .string("head"),
                "before": .string("begin"), "after": .string("end"), "hasOlder": .bool(false), "hasNewer": .bool(false)])]
        end["timing"] = pageTiming
        try inject(end)
    }

    func replyHeldSubscription() throws {
        guard !pendingSubscriptionIDs.isEmpty else { return }
        try inject(["kind": .string("ack"), "id": pendingSubscriptionIDs.removeFirst()])
    }

    func replyHeldWindowRelease() throws {
        guard !pendingWindowReleaseIDs.isEmpty else { return }
        try inject(["kind": .string("window.released"), "id": pendingWindowReleaseIDs.removeFirst(), "thread": .string("thread")])
    }

    func replyHeldSummary() throws {
        guard let id = summaryRequestID else { return }
        summaryRequestID = nil
        try inject(["kind": .string("summary"), "id": id, "thread": .string("thread"),
            "revision": .string("metadata"), "modified": .number(1), "records": .array([])])
    }

    func readProgress(id: AgentJSONValue, thread: String = "thread", sequence: String, bytes: String) throws {
        try inject(["kind": .string("read.progress"), "id": id, "thread": .string(thread),
            "sequence": .string(sequence), "bytesRead": .string(bytes),
            "status": .object(["v": .number(1), "state": .string("preparing"), "domain": .string("source"),
                "recovery": .string("continue"), "code": .string("readPending")])])
    }

    func inject(_ fields: [String: AgentJSONValue]) throws {
        var value = fields; value["serviceEpoch"] = .string(epoch)
        let frame = AgentExecFrame(carrierGeneration: 4, kind: .stdout(try AgentIngestionFramer.encode(.object(value))))!
        if let pending = waiter { waiter = nil; pending.resume(returning: frame) } else { frames.append(frame) }
    }
}

private actor AppleAgentTestExecStream: AgentExecStream {
    private let frames: [AgentExecFrame]
    private var index = 0

    init(frames: [AgentExecFrame]) { self.frames = frames }

    func nextFrame() -> AgentExecFrame? {
        guard index < frames.count else { return nil }
        defer { index += 1 }
        return frames[index]
    }

    func cancel() {}
}

private actor AppleAgentTestExecPort: AgentRemoteExecPort {
    private let stream: AppleAgentTestExecStream
    init(stream: AppleAgentTestExecStream) { self.stream = stream }
    func execute(_ request: AgentExecRequest) -> AgentExecStream { stream }
}

private final class AgentComposerTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

/// Holds only history responses, never the duplex writer. Receipt and cancel
/// frames can therefore prove they bypass an unanswered optional page.
/// A remote exec that never answers: its connection waits out its own opening deadline.
private actor AppleSilentTestHandle: AppleAgentStreamingExecHandle {
    private var waiter: CheckedContinuation<AgentExecFrame?, Error>?
    private var closed = false

    func nextFrame() async throws -> AgentExecFrame? {
        if closed { return nil }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func send(_ bytes: Data) throws {}

    func cancel() { closed = true; waiter?.resume(returning: nil); waiter = nil }
}

private actor ApplePromptRetryTestDelays {
    private(set) var values: [Duration] = []

    func sleep(_ duration: Duration, held: Bool) async throws {
        values.append(duration)
        if held { try await Task.sleep(for: .seconds(3_600)) }
    }
}

private actor AppleInitialPrefetchTestHandle: AppleAgentStreamingExecHandle {
    private var frames: [AgentExecFrame] = []
    private var waiter: CheckedContinuation<AgentExecFrame?, Error>?
    private let holdHistory: Bool
    private var heldHistory: [[String: AgentJSONValue]] = []
    private var historyCancellations: [String: AgentJSONValue] = [:]
    private var closed = false
    private var resolveFailures: Int
    private(set) var resolveRequests = 0
    private(set) var resolvedLocators: [String] = []
    private(set) var frontierHandles: [String] = []
    private(set) var operations: [String] = []
    private(set) var acknowledgedVersions: [Int] = []
    private(set) var unsubscribes = 0
    private(set) var subscribedHandles: [String] = []
    private(set) var subscriptions: [[String: AgentJSONValue]] = []
    private(set) var releasedHandles: [String] = []
    private(set) var heartbeats = 0
    private var liveCursors: [String: String] = [:]
    private var pendingAppend = false
    private var bootstrapRefusals = 0
    private var busyBootstraps = 0
    func rejectBusyBootstraps(_ count: Int) { busyBootstraps = count }
    private var expireNextFastWindow = false
    private var manualAfterFastAck = false
    func failNextFastSubscriptionAfterAck() { manualAfterFastAck = true }
    private var resolvedHandle = "thread"
    private(set) var bootstrapHandles: [String] = []
    func resolveTo(_ handle: String) { resolvedHandle = handle }
    func expireOnNextFastSubscription() { expireNextFastWindow = true }
    func appendOnNextFastSubscription() { pendingAppend = true }
    func refuseNextBootstraps(_ count: Int) { bootstrapRefusals = count }
    private(set) var summaries: [String] = []
    private(set) var promptCursors: [String?] = []
    /// A prompt sent from another device: the newest a scan finds.
    private var newerPrompt = false
    func sendNewerPrompt() { newerPrompt = true }
    private var promptRequestErrors: [String] = []
    func rejectPromptRequests(_ codes: [String]) { promptRequestErrors = codes }
    private var promptErrors: [String] = []
    func rejectPromptContinuations(_ codes: [String]) { promptErrors = codes }
    /// Each `window.read` seek, as sent.
    private(set) var seekRequests: [[String: AgentJSONValue]] = []
    /// A seek the host refuses with this status-less code.
    private var seekRefusal: String?
    func refuseSeeks(_ code: String?) { seekRefusal = code }
    /// Requests (by read operation or kind) held unanswered until released,
    /// after the first `skipping` of them pass.
    private var holding: [String: (skip: Int, thread: String?)] = [:]
    private var held: [[String: AgentJSONValue]] = []
    private(set) var windowCancels: [String] = []
    func hold(_ kind: String, skipping: Int = 0, thread: String? = nil) { holding[kind] = (skipping, thread) }
    func heldCount(_ kind: String) -> Int { held.filter { ($0["operation"] ?? $0["kind"])?.stringValue == kind }.count }
    func release(_ kind: String) throws {
        holding.removeValue(forKey: kind)
        let requests = held.filter { ($0["operation"] ?? $0["kind"])?.stringValue == kind }
        held.removeAll { ($0["operation"] ?? $0["kind"])?.stringValue == kind }
        for request in requests { try send(try AgentIngestionFramer.encode(.object(request))) }
    }
    func failHeld(_ kind: String, code: String) throws {
        holding.removeValue(forKey: kind)
        let requests = held.filter { ($0["operation"] ?? $0["kind"])?.stringValue == kind }
        held.removeAll { ($0["operation"] ?? $0["kind"])?.stringValue == kind }
        for request in requests {
            try inject(["kind": .string("error"), "id": request["id"]!, "thread": request["thread"] ?? .string("thread"), "code": .string(code)])
        }
    }
    var historyRequests: Int { operations.filter { $0 == "before" }.count }
    var heldHistoryCount: Int { heldHistory.count }

    private let resolveFailure: (code: String, state: String, recovery: String)
    private var sessions: [String]
    func addInventorySession(_ session: String) { sessions.append(session) }
    private var newestNumber = 10
    func rewind(to number: Int) { newestNumber = number }
    private var windowSourceIdentity = "initial-fixture"
    func setWindowSourceIdentity(_ identity: String) { windowSourceIdentity = identity }
    private let epoch: String
    /// The handle the next connection opens: this one, until a test hands
    /// the fixture another (a reconnect).
    private var successor: AppleInitialPrefetchTestHandle?
    private var detailOpened = false
    var waitingForFrame: Bool { waiter != nil }
    func reconnect(to next: AppleInitialPrefetchTestHandle) { successor = next }

    func open(_ request: AgentExecRequest) async throws -> any AppleAgentStreamingExecHandle {
        guard case .ingestionHost = request.program else { throw AppleAgentPlatformError.streamingExecUnavailable }
        let hello = try JSONDecoder().decode(AgentJSONValue.self, from: request.stdin.dropFirst(4)).objectValue!
        if hello["contextPID"]?.numberValue == 42 || hello["contextScope"]?.stringValue == "0000000000000001" {
            return try await opened()
        }
        // Return inventory runs beside the detail. Give it a dedicated stream
        // and scope so pooling cannot move the scripted detail onto its relay.
        return try AppleWindowTestHandle(epoch: "inventory-\(UUID())", contextScope: "0000000000000002")
    }

    private func opened() async throws -> AppleInitialPrefetchTestHandle {
        if let successor { return try await successor.opened() }
        guard !detailOpened else { throw AppleAgentPlatformError.streamingExecUnavailable }
        detailOpened = true
        return self
    }

    init(resolveFailures: Int = 0,
         resolveFailure: (code: String, state: String, recovery: String) = ("sourceMissing", "failed", "manual"),
         seeks: Bool = true, prompts: Bool = false, search: Bool = false, epoch: String = "initial-epoch", holdHello: Bool = false,
         scope: String = "0000000000000001", sessions: [String] = [], holdHistory: Bool = true) throws {
        self.resolveFailures = resolveFailures
        self.sessions = sessions
        self.holdHistory = holdHistory
        self.resolveFailure = resolveFailure
        self.epoch = epoch
        var capabilities: [AgentJSONValue] = [.string("bounded.windows"), .string("window.partitions")]
        if seeks { capabilities.append(.string("window.seek.v1")) }
        if prompts { capabilities.append(.string("prompts.v1")) }
        if search { capabilities.append(.string("search.v1")) }
        let hello = try AgentIngestionFramer.encode(.object(["kind": .string("hello"), "id": .string("hello"),
            "serviceEpoch": .string(epoch), "contextScope": .string(scope), "v": .number(3),
            "capabilities": .array(capabilities)]))
        if !holdHello { frames.append(AgentExecFrame(carrierGeneration: 4, kind: .stdout(hello))!) }
    }

    func nextFrame() async throws -> AgentExecFrame? {
        if !frames.isEmpty { return frames.removeFirst() }
        if closed { return nil }
        guard waiter == nil else { throw AppleAgentPlatformError.malformedStreamFrame }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func send(_ bytes: Data) throws {
        let value = try JSONDecoder().decode(AgentJSONValue.self, from: bytes.dropFirst(4)).objectValue!
        if let kind = (value["operation"] ?? value["kind"])?.stringValue, let gate = holding[kind],
           gate.thread == nil || gate.thread == value["thread"]?.stringValue {
            if gate.skip > 0 { holding[kind]?.skip -= 1 } else {
                held.append(value)
                return
            }
        }
        switch value["kind"]?.stringValue {
        case "inventory" where !sessions.isEmpty:
            try inject(["kind": .string("inventory.begin"), "id": value["id"]!])
            for session in sessions {
                try inject(["kind": .string("inventory.thread"), "id": value["id"]!, "provider": .string("claude"),
                            "sessionID": .string(session), "thread": .string(session), "transcriptRef": .string("/" + session)])
            }
            try inject(["kind": .string("inventory.end"), "id": value["id"]!, "hasMore": .bool(false)])
        case "resolve":
            resolveRequests += 1
            if let locator = value["transcriptRef"]?.stringValue { resolvedLocators.append(locator) }
            if resolveFailures > 0 {
                resolveFailures -= 1
                try inject(["kind": .string("error"), "id": value["id"]!, "code": .string(resolveFailure.code),
                    "status": .object(["v": .number(1), "state": .string(resolveFailure.state), "domain": .string("source"),
                        "recovery": .string(resolveFailure.recovery), "code": .string(resolveFailure.code)])])
            } else if !sessions.isEmpty {
                let session = try XCTUnwrap(sessions.first { session in
                    let locator = Data(("/" + session).utf8).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
                    return value["transcriptRef"] == .string(locator)
                })
                try inject(["kind": .string("resolved"), "id": value["id"]!, "thread": .string(session),
                            "provider": .string("claude"), "sessionID": .string(session)])
            } else {
                try inject(["kind": .string("resolved"), "id": value["id"]!, "thread": .string(resolvedHandle),
                            "provider": value["provider"]!, "sessionID": .string("initial-prefetch")])
            }
        case "receipt.frontier":
            frontierHandles.append(try XCTUnwrap(value["thread"]?.stringValue))
            try inject(["kind": .string("receipt.frontier"), "id": value["id"]!, "frontier": .object([
                "version": .number(1), "actionID": value["actionID"]!, "serviceEpoch": .string(epoch),
                "provider": .string("claude"), "providerSessionID": .string("initial-prefetch"),
                "sourceIdentity": .string("jsonl:1:2"), "sourceEnd": .string("123"), "consistency": .string("observedPrefix")])])
        case "window.read":
            let operation = value["operation"]!.stringValue!
            operations.append(operation)
            if operation == "bootstrap" { bootstrapHandles.append(value["thread"]!.stringValue!) }
            if operation == "bootstrap", busyBootstraps > 0 {
                busyBootstraps -= 1
                try inject(["kind": .string("error"), "id": value["id"]!, "code": .string("busy")])
                return
            }
            if operation == "bootstrap", bootstrapRefusals > 0 {
                bootstrapRefusals -= 1
                try inject(["kind": .string("error"), "id": value["id"]!, "thread": value["thread"]!, "code": .string("windowCapacity"),
                    "status": .object(["v": .number(1), "state": .string("resourceLimited"), "domain": .string("host"),
                        "recovery": .string("manual"), "code": .string("windowCapacity")])])
                return
            }
            if operation == "seek" {
                seekRequests.append(value)
                if let seekRefusal {
                    try inject(["kind": .string("error"), "id": value["id"]!, "thread": .string("thread"), "code": .string(seekRefusal)])
                    return
                }
            }
            if operation == "before", holdHistory { heldHistory.append(value) }
            else { try page(value) }
        case "window.ack":
            try inject(["kind": .string("window.acked"), "id": value["id"]!, "thread": value["thread"]!,
                        "windowVersion": value["windowVersion"]!, "liveCursor": .string(liveCursors[value["thread"]!.stringValue!] ?? "live-1")])
            acknowledgedVersions.append(NSDecimalNumber(decimal: value["windowVersion"]!.numberValue!).intValue)
        case "window.release":
            releasedHandles.append(value["thread"]!.stringValue!)
            try inject(["kind": .string("window.released"), "id": value["id"]!, "thread": value["thread"]!])
        case "heartbeat":
            heartbeats += 1
            try inject(["kind": .string("ack"), "id": value["id"]!])
        case "window.cancel":
            windowCancels.append(value["transaction"]!.stringValue!)
            historyCancellations[value["transaction"]!.stringValue!] = value["id"]!
        case "subscribe":
            subscriptions.append(value)
            subscribedHandles.append(value["thread"]!.stringValue!)
            if manualAfterFastAck, value["interest"] == .string("fast") {
                manualAfterFastAck = false
                try injectFrame([["kind": .string("ack"), "id": value["id"]!],
                    ["kind": .string("resyncRequired"), "thread": value["thread"]!,
                     "status": .object(["v": .number(1), "state": .string("failed"), "domain": .string("source"),
                                        "recovery": .string("manual"), "code": .string("sourceMissing")])]])
                return
            }
            try inject(["kind": .string("ack"), "id": value["id"]!])
            if expireNextFastWindow, value["interest"] == .string("fast") {
                expireNextFastWindow = false
                liveCursors.removeValue(forKey: value["thread"]!.stringValue!)
                try inject(["kind": .string("resyncRequired"), "thread": value["thread"]!, "reason": .string("windowMissing")])
                return
            }
            if pendingAppend, value["interest"] == .string("fast") {
                pendingAppend = false
                try appendWatch(handle: value["thread"]!.stringValue!, windowVersion: value["windowVersion"]!.numberValue!,
                    cursor: value["liveCursor"]!.stringValue!)
            }
        case "summary":
            summaries.append(value["thread"]!.stringValue!)
            try inject(["kind": .string("summary"), "id": value["id"]!, "thread": value["thread"]!,
                "revision": .string("metadata"), "modified": .number(1), "records": .array([])])
        case "search":
            let cursor = value["cursor"]?.stringValue
            promptCursors.append(cursor)
            if !promptRequestErrors.isEmpty {
                let code = promptRequestErrors.removeFirst()
                if code == "searchUnsupported", let thread = value["threads"]?.arrayValue?.first {
                    let id = value["id"]!
                    try inject(["kind": .string("search.begin"), "id": id])
                    try inject(["kind": .string("search.skipped"), "id": id, "thread": thread, "code": .string(code)])
                    try inject(["kind": .string("search.end"), "id": id, "records": .number(0)])
                } else {
                    try inject(["kind": .string("error"), "id": value["id"]!, "code": .string(code)])
                }
                return
            }
            if cursor != nil, !promptErrors.isEmpty {
                try inject(["kind": .string("error"), "id": value["id"]!, "code": .string(promptErrors.removeFirst())])
                return
            }
            let thread = try XCTUnwrap(value["threads"]?.arrayValue?.first?.stringValue ?? cursor.map { String($0.dropFirst("next_".count)) })
            let orders = cursor != nil ? [1] : newerPrompt ? [3, 2] : [2]
            try inject(["kind": .string("search.begin"), "id": value["id"]!])
            for order in orders {
                try inject(["kind": .string("search.record"), "id": value["id"]!, "thread": .string(thread),
                    "recordID": .string("prompt-\(order)"), "order": .number(Decimal(order)), "revision": .number(1),
                    "record": .object(["type": .string("message"), "role": .string("user"),
                        "blocks": .array([.object(["type": .string("text"), "text": .string("Prompt \(order)")])])])])
            }
            var end: [String: AgentJSONValue] = ["kind": .string("search.end"), "id": value["id"]!,
                                                 "records": .number(Decimal(orders.count))]
            if cursor == nil { end["cursor"] = .string("next_" + thread) }
            try inject(end)
        case "unsubscribe":
            unsubscribes += 1
            try inject(["kind": .string("ack"), "id": value["id"]!])
        default:
            try inject(["kind": .string("ack"), "id": value["id"]!])
        }
    }

    func failHistoryForRetry() throws {
        guard !heldHistory.isEmpty else { return }
        let request = heldHistory.removeFirst()
        try inject(["kind": .string("error"), "id": request["id"]!, "thread": .string("thread"), "code": .string("windowCapacity"),
            "status": .object(["v": .number(1), "state": .string("retryable"), "domain": .string("host"),
                "recovery": .string("retryRead"), "code": .string("windowCapacity")])])
    }

    func releaseHistory() throws {
        guard !heldHistory.isEmpty else { return }
        let request = heldHistory.removeFirst()
        try page(request)
        if let transaction = request["id"]?.stringValue, let id = historyCancellations.removeValue(forKey: transaction) {
            try inject(["kind": .string("window.cancelled"), "id": id, "transaction": .string(transaction)])
        }
    }

    func appendWatch(handle: String, windowVersion: Decimal, cursor: String) throws {
        let thread = AgentJSONValue.string(handle), id = AgentJSONValue.string("watch_append")
        let version = windowVersion + 1
        try inject(["kind": .string("page.begin"), "id": id, "thread": thread, "sourceIdentity": .string(windowSourceIdentity),
                    "operation": .string("updates"), "from": .string(cursor)])
        try inject(["kind": .string("page.record"), "id": id, "thread": thread, "recordID": .string("message-11"),
            "order": .number(11), "revision": .number(1), "record": .object(["type": .string("message"), "role": .string("assistant"),
                "blocks": .array([.object(["type": .string("text"), "text": .string("Page 11")])])])])
        liveCursors[thread.stringValue!] = "appended"
        try inject(["kind": .string("page.end"), "id": id, "thread": thread, "records": .number(1), "hasNewer": .bool(false),
            "liveCursor": .string("appended"), "window": .object(["lane": .string("head"), "version": .number(version),
                "segmentID": .string("head-11"), "before": .string("before-11"), "after": .string("after-11"),
                "hasOlder": .bool(true), "hasNewer": .bool(false)])])
    }

    private func page(_ request: [String: AgentJSONValue]) throws {
        let operation = request["operation"]!.stringValue!
        let thread = request["thread"]!
        let version = (request["windowVersion"]?.numberValue ?? 0) + 1
        var begin: [String: AgentJSONValue] = ["kind": .string("page.begin"), "id": request["id"]!,
            "thread": thread, "sourceIdentity": .string(windowSourceIdentity),
            "operation": .string(operation == "bootstrap" ? "bootstrap" : operation == "head" ? "updates" : "history")]
        if let cursor = request["cursor"] { begin["from"] = cursor }
        try inject(begin)
        if operation == "head" {
            liveCursors[thread.stringValue!] = "live-\(version)"
            try inject(["kind": .string("page.end"), "id": request["id"]!, "thread": thread,
                "records": .number(0), "hasNewer": .bool(false), "liveCursor": .string("live-\(version)"),
                "window": .object(["lane": .string("revisions"), "version": .number(version)])])
            return
        }
        let number = operation == "bootstrap" ? newestNumber
            : operation == "seek" ? NSDecimalNumber(decimal: request["order"]!.numberValue!).intValue
            : operation == "after" ? Int(request["cursor"]!.stringValue!.dropFirst(6))! + 1
            : Int(request["cursor"]!.stringValue!.dropFirst(7))! - 1
        var row: [String: AgentJSONValue] = ["kind": .string("page.record"), "id": request["id"]!, "thread": thread,
            "recordID": .string("message-\(number)"), "order": .number(Decimal(number)), "revision": .number(1),
            "seekToken": .string(String(format: "%016lx:u-%ld", number, number)),
            "record": .object(["type": .string("message"), "role": .string("assistant"),
                "blocks": .array([.object(["type": .string("text"), "text": .string("Page \(number)")])])])]
        if windowSourceIdentity.hasPrefix("codex-history:") { row["sourceOffset"] = .number(Decimal(number)) }
        try inject(row)
        var end: [String: AgentJSONValue] = ["kind": .string("page.end"), "id": request["id"]!, "thread": thread,
            "records": .number(1), "historyCursor": .string("before-\(number)"), "hasOlder": .bool(true),
            "window": .object(["lane": .string(operation == "bootstrap" ? "bootstrap" : operation == "seek" ? "seek" : operation == "after" ? "after" : "before"), "version": .number(version),
                "segmentID": .string("segment-\(number)"), "before": .string("before-\(number)"), "after": .string("after-\(number)"),
                "hasOlder": .bool(true), "hasNewer": .bool(operation != "bootstrap" && number < newestNumber)])]
        if operation == "bootstrap" { liveCursors[thread.stringValue!] = "live-1"; end["hasNewer"] = .bool(false); end["liveCursor"] = .string("live-1") }
        try inject(end)
    }

    private func inject(_ fields: [String: AgentJSONValue]) throws {
        try injectFrame([fields])
    }

    func injectFrame(_ objects: [[String: AgentJSONValue]]) throws {
        var bytes = Data()
        for var value in objects {
            value["serviceEpoch"] = .string(epoch)
            bytes.append(try AgentIngestionFramer.encode(.object(value)))
        }
        let frame = AgentExecFrame(carrierGeneration: 4, kind: .stdout(bytes))!
        if let pending = waiter { waiter = nil; pending.resume(returning: frame) } else { frames.append(frame) }
    }

    func cancel() { closed = true; waiter?.resume(returning: nil); waiter = nil }
}

/// The dispatch hook runs off the main actor; the test reads this after the
/// awaited send returns.
private final class DispatchHop: @unchecked Sendable {
    var duration: Duration = .zero
}

/// Raised by the test while the receipt hook is held; read by the fake terminal.
private final class PromptFlag: @unchecked Sendable {
    var raised = false
}

private actor AppleReceiptExpiryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private let entered = XCTestExpectation(description: "gate entered")
    var waiting: Bool { continuation != nil }
    func hold() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0; entered.fulfill() }
    }
    func waitUntilHeld() async {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(result, .completed)
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

/// Frozen elapsed time with explicit sleep-registration/cancellation barriers.
/// XCTest timeouts are watchdogs only; elapsed policy time advances explicitly.
private final class AppleReceiptTestClock: @unchecked Sendable {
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

private actor AppleSnapshotReadCounter {
    private var count = 0
    func next() -> Int { count += 1; return count }
}
