import Foundation
import UserNotifications

enum AgentNotificationPermissionTrigger: CaseIterable {
    case none, firstAgent, agentsTab
}

enum AgentNotificationPermissionPolicy {
    static func shouldAsk(
        enabled: Bool,
        notificationsEnabled: Bool,
        permission: UNAuthorizationStatus,
        alreadyAutoAsked: Bool,
        appActive: Bool,
        blockingUIVisible: Bool,
        trigger: AgentNotificationPermissionTrigger
    ) -> Bool {
        enabled && notificationsEnabled && permission == .notDetermined
            && !alreadyAutoAsked && appActive && !blockingUIVisible && trigger != .none
    }
}

/// Device-local receipt, deliberately excluded from setup export. Read the
/// defaults each time so two scenes cannot both claim the automatic request.
@MainActor
struct AgentNotificationPermissionReceipt {
    static let key = "tessera.pref.agentNotificationPermissionAutoAsked"
    var defaults: UserDefaults = .standard

    var alreadyAutoAsked: Bool { defaults.bool(forKey: Self.key) }

    func claim() -> Bool {
        guard !alreadyAutoAsked else { return false }
        defaults.set(true, forKey: Self.key)
        return true
    }
}
