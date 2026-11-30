import XCTest
import UserNotifications
import TesseraCore
@testable import Tessera

@MainActor
final class AgentNotificationPermissionTests: XCTestCase {
    func testKindPreferencesKeepExistingMasterAndPersistExplicitFalse() {
        let defaults = UserDefaults.standard
        let names = ["agentCenterNotificationsEnabled", "agentCenterNotifyInputEnabled", "agentCenterNotifyFinishedEnabled",
                     "agentCenterNotifyFailedEnabled", "agentCenterNotifyDetailsEnabled", "agentCenterBellCoordinationPerformed", "bellNotificationEnabled"]
        let keys = names.map { "tessera.pref." + $0 }
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        defaults.set(false, forKey: keys[0])
        let oldInstall = AppearancePreferences()
        XCTAssertFalse(oldInstall.agentCenterNotificationsEnabled)
        XCTAssertTrue(oldInstall.agentCenterNotifyInputEnabled)
        XCTAssertTrue(oldInstall.agentCenterNotifyFinishedEnabled)
        XCTAssertTrue(oldInstall.agentCenterNotifyFailedEnabled)
        XCTAssertTrue(oldInstall.agentCenterNotifyDetailsEnabled)
        oldInstall.agentCenterNotifyInputEnabled = false
        oldInstall.agentCenterNotifyFinishedEnabled = false
        oldInstall.agentCenterNotifyFailedEnabled = false
        oldInstall.agentCenterNotifyDetailsEnabled = false
        let restored = AppearancePreferences()
        XCTAssertFalse(restored.agentCenterNotificationsEnabled)
        XCTAssertFalse(restored.agentCenterNotifyInputEnabled)
        XCTAssertFalse(restored.agentCenterNotifyFinishedEnabled)
        XCTAssertFalse(restored.agentCenterNotifyFailedEnabled)
        XCTAssertFalse(restored.agentCenterNotifyDetailsEnabled)
        XCTAssertEqual(AppleAgentNotificationPreferences.load(), .init(enabled: false, input: false, finished: false, failed: false, details: false))
        for key in keys { defaults.removeObject(forKey: key) }
        XCTAssertEqual(AppleAgentNotificationPreferences.load(), .init())
    }

    func testDecisionRequiresEveryGateAndAnUndecidedPermission() {
        let statuses: [UNAuthorizationStatus] = [.notDetermined, .denied, .authorized, .provisional, .ephemeral]
        for mask in 0..<32 {
            for status in statuses {
                for trigger in AgentNotificationPermissionTrigger.allCases {
                    let actual = AgentNotificationPermissionPolicy.shouldAsk(
                        enabled: mask & 1 != 0,
                        notificationsEnabled: mask & 2 != 0,
                        permission: status,
                        alreadyAutoAsked: mask & 4 != 0,
                        appActive: mask & 8 != 0,
                        blockingUIVisible: mask & 16 != 0,
                        trigger: trigger
                    )
                    XCTAssertEqual(actual, mask == 11 && status == .notDetermined && trigger != .none,
                                   "mask=\(mask) permission=\(status) trigger=\(trigger)")
                }
            }
        }
    }

    func testAgentsTabAsksOnce() throws { try assertTriggerAsksOnce(.agentsTab) }
    func testFirstAgentAsksOnce() throws { try assertTriggerAsksOnce(.firstAgent) }

    private func assertTriggerAsksOnce(_ trigger: AgentNotificationPermissionTrigger) throws {
        let suite = "AgentNotificationPermissionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipt = AgentNotificationPermissionReceipt(defaults: defaults)
        XCTAssertTrue(shouldAsk(receipt, trigger: trigger))
        XCTAssertTrue(receipt.claim())
        // Even if the OS dismisses its prompt without deciding, do not nag.
        XCTAssertFalse(shouldAsk(receipt, trigger: trigger))
        XCTAssertFalse(receipt.claim())
    }

    func testReceiptPersistsAcrossStoreRecreation() throws {
        let suite = "AgentNotificationPermissionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(AgentNotificationPermissionReceipt(defaults: defaults).claim())
        let reloaded = AgentNotificationPermissionReceipt(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertTrue(reloaded.alreadyAutoAsked)
        XCTAssertFalse(reloaded.claim())
    }

    func testAppearanceReadsTheSameDeviceLocalReceipt() {
        let defaults = UserDefaults.standard
        let key = AgentNotificationPermissionReceipt.key
        let keys = [key, "tessera.pref.agentCenterBellCoordinationPerformed", "tessera.pref.bellNotificationEnabled"]
        let originals = keys.map { defaults.object(forKey: $0) }
        defer { for (key, original) in zip(keys, originals) { defaults.set(original, forKey: key) } }
        defaults.removeObject(forKey: key)
        let appearance = AppearancePreferences()
        XCTAssertFalse(appearance.agentNotificationPermissionAutoAsked)
        XCTAssertTrue(AgentNotificationPermissionReceipt().claim())
        XCTAssertTrue(appearance.agentNotificationPermissionAutoAsked)
    }

    func testStoredOffNeverAsksOrConsumesReceipt() throws {
        let suite = "AgentNotificationPermissionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "tessera.pref.agentCenterNotificationsEnabled")
        for trigger in [AgentNotificationPermissionTrigger.agentsTab, .firstAgent] {
            XCTAssertFalse(AgentNotificationPermissionPolicy.shouldAsk(
                enabled: true, notificationsEnabled: defaults.bool(forKey: "tessera.pref.agentCenterNotificationsEnabled"),
                permission: .notDetermined, alreadyAutoAsked: false, appActive: true,
                blockingUIVisible: false, trigger: trigger))
        }
        XCTAssertFalse(AgentNotificationPermissionReceipt(defaults: defaults).alreadyAutoAsked)
    }

    func testBackgroundAndModalDeferralLeaveTheReceiptAvailable() throws {
        let suite = "AgentNotificationPermissionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipt = AgentNotificationPermissionReceipt(defaults: defaults)
        for trigger in [AgentNotificationPermissionTrigger.agentsTab, .firstAgent] {
            XCTAssertFalse(shouldAsk(receipt, trigger: trigger, active: false))
            XCTAssertFalse(shouldAsk(receipt, trigger: trigger, blocked: true))
            XCTAssertFalse(receipt.alreadyAutoAsked)
            XCTAssertTrue(shouldAsk(receipt, trigger: trigger))
        }
    }

    func testCoordinatorRetainsDiscoveryAfterTheListIsCleared() async {
        await assertCoordinatorRetainsDiscovery(candidateOnly: false)
    }

    func testCoordinatorDiscoversTerminalCandidateWithoutAConversationAndRetainsItAfterClearing() async {
        await assertCoordinatorRetainsDiscovery(candidateOnly: true)
    }

    private func assertCoordinatorRetainsDiscovery(candidateOnly: Bool) async {
        for transport in ["ssh", "ssh+tmux", "mosh", "mosh+tmux"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-permission-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let coordinator = AgentCenterV2Coordinator(metadata: AppleAgentMetadataRepository(fileURL: directory.appendingPathComponent("metadata.json")))
            XCTAssertFalse(coordinator.hasDiscoveredAgent, transport)
            await coordinator.setExperimentEnabled(true)
            await coordinator.setApplicationActive(true)
            // Exercise the session discovery/bridge path used by the coordinator
            // fixtures, rather than registering an unlisted runtime summary.
            let sessionID = UUID(), hostID = UUID()
            let pane: Int? = transport.contains("tmux") ? 2 : nil
            let location = AgentLocation(sessionID: sessionID, hostName: "fixture", transportLabel: transport,
                tmuxSessionName: pane == nil ? nil : "fixture", windowID: pane == nil ? nil : 1,
                windowName: pane == nil ? nil : "agent", paneID: pane)
            let lifecycle = AgentLifecycleEvent(version: 9, provider: "codex",
                event: candidateOnly ? "SessionStart" : "Stop", state: .idle, reason: "",
                timestampNanoseconds: 100, providerSessionID: candidateOnly ? "" : "session",
                turnID: "", notificationType: "", permissionMode: "", agentPID: 42,
                transcriptRef: candidateOnly ? "" : "c2Vzc2lvbg")
            let target = AgentProbeTarget(location: location, processNames: ["codex"], processIDs: [42],
                visibleText: "OpenAI Codex\n› Implement {feature}", lifecycleEvent: pane == nil ? nil : lifecycle,
                bracketedPasteEnabled: false)
            let source = AgentSessionSource(registrationID: UUID(), sessionID: sessionID,
                discover: { .success([target]) }, observe: { _ in nil }, inspect: { _ in target },
                automaticallyProbeLifecycleIntegration: false, send: { _, _ in false }, jump: { _ in })
            coordinator.registerSessionSource(source, hostID: hostID, profiles: { [.builtInCodexCLI] })
            if pane == nil { coordinator.scheduleSessionRefresh(sessionID: sessionID, lifecycle: lifecycle) }
            let listed = await waitUntil {
                let list = coordinator.presentation.listSnapshot
                return candidateOnly ? list.candidates.count == 1 : list.threads.count == 1
            }
            XCTAssertTrue(listed, transport)
            let settled = await waitUntil { coordinator.sessionRefreshIsIdle(sessionID) }
            XCTAssertTrue(settled, transport)
            if candidateOnly {
                XCTAssertTrue(coordinator.presentation.listSnapshot.threads.isEmpty, transport)
            } else {
                XCTAssertTrue(coordinator.presentation.listSnapshot.candidates.isEmpty, transport)
                XCTAssertEqual(coordinator.presentation.listSnapshot.threads.first?.id.providerSessionID, "session", transport)
            }
            XCTAssertTrue(coordinator.hasDiscoveredAgent, transport)
            coordinator.unregisterSessionSource(sessionID: sessionID, registrationID: source.registrationID)
            await coordinator.setExperimentEnabled(false)
            // A finished conversation stays listed as history after its source goes
            // away; a terminal candidate does not. The candidate variant is the one
            // that proves the flag outlives an emptied list.
            if candidateOnly {
                XCTAssertTrue(coordinator.presentation.listSnapshot.threads.isEmpty, transport)
            }
            XCTAssertTrue(coordinator.presentation.listSnapshot.candidates.isEmpty, transport)
            XCTAssertTrue(coordinator.hasDiscoveredAgent, transport)
        }
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func shouldAsk(_ receipt: AgentNotificationPermissionReceipt,
                           trigger: AgentNotificationPermissionTrigger,
                           active: Bool = true, blocked: Bool = false) -> Bool {
        AgentNotificationPermissionPolicy.shouldAsk(
            enabled: true, notificationsEnabled: true, permission: .notDetermined,
            alreadyAutoAsked: receipt.alreadyAutoAsked, appActive: active,
            blockingUIVisible: blocked, trigger: trigger)
    }
}
