import SwiftUI
import AVFoundation
import AudioToolbox
@preconcurrency import UserNotifications

/// What one permission request found.
struct NotificationPermissionOutcome: Equatable {
    let status: UNAuthorizationStatus
    /// Whether iOS showed its prompt for this request.
    let prompted: Bool

    /// A denial worth explaining: one already in place, which only Settings
    /// can lift. A "don't allow" the user just chose in the system prompt is
    /// their answer, and a sheet over it would argue with them.
    var deniedBeforeAsking: Bool { status == .denied && !prompted }
}

public enum BellSource: Equatable, Hashable {
    case session(UUID)
    case tmuxWindow(sessionID: UUID, windowID: Int)
}

@MainActor
@Observable
final class BellController {
    private(set) var lastBellAt: Date?
    private(set) var lastBellSource: BellSource?
    private let appearance: AppearancePreferences
    private let appPhase: AppPhase
    private let limiter = BellRateLimiter()
    private var permissionRequest: Task<NotificationPermissionOutcome, Never>?
    init(appearance: AppearancePreferences, appPhase: AppPhase) {
        self.appearance = appearance
        self.appPhase = appPhase

        // Activation can block for seconds while the simulator loads host audio plug-ins.
        // Launch must not wait for audio that only the first bell needs.
        AudioSessionQueue.shared.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.ambient, options: [.mixWithOthers])
            try? session.setActive(true)
        }
    }

    public func ring(source: BellSource, isOriginOnScreen: Bool, hostDisplayName: String, paneTitle: String?) {
        Task {
            await ringAsync(
                source: source,
                isOriginOnScreen: isOriginOnScreen,
                hostDisplayName: hostDisplayName,
                paneTitle: paneTitle
            )
        }
    }

    public func shouldGlow(forWindowID windowID: Int?, sessionID: UUID) -> Bool {
        guard let lastBellAt, Date.now.timeIntervalSince(lastBellAt) <= 0.6 else {
            return false
        }

        switch lastBellSource {
        case .session(let sourceSessionID):
            return sourceSessionID == sessionID && windowID == nil
        case .tmuxWindow(let sourceSessionID, let sourceWindowID):
            return sourceSessionID == sessionID && sourceWindowID == windowID
        case .none:
            return false
        }
    }

    public func requestPermissionIfNeeded() async -> UNAuthorizationStatus {
        await requestPermission().status
    }

    func requestPermission(beforeAsking: (() -> Bool)? = nil) async -> NotificationPermissionOutcome {
        if let permissionRequest { return await permissionRequest.value }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()

        guard settings.authorizationStatus == .notDetermined else {
            return NotificationPermissionOutcome(status: settings.authorizationStatus, prompted: false)
        }

        // Recheck after the settings read: explicit Settings/bootstrap requests
        // and the automatic request may have arrived during that suspension.
        if let permissionRequest { return await permissionRequest.value }
        guard beforeAsking?() ?? true else {
            return NotificationPermissionOutcome(status: settings.authorizationStatus, prompted: false)
        }
        let request = Task {
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
            return NotificationPermissionOutcome(status: (await center.notificationSettings()).authorizationStatus, prompted: true)
        }
        permissionRequest = request
        defer { permissionRequest = nil }
        return await request.value
    }

    private func ringAsync(source: BellSource, isOriginOnScreen: Bool, hostDisplayName: String, paneTitle: String?) async {
        let key: String
        switch source {
        case .session(let sessionID):
            key = "session:\(sessionID)"
        case .tmuxWindow(let sessionID, let windowID):
            key = "tmux:\(sessionID):\(windowID)"
        }

        guard await limiter.admit(key: key) else { return }

        let foreground = appPhase.isActive
        let onScreen = isOriginOnScreen
        let shouldSound = appearance.bellSoundEnabled && (!onScreen || !foreground)
        let shouldGlow = appearance.bellVisualEnabled && foreground && !onScreen
        let shouldNotify = appearance.bellNotificationEnabled && !foreground

        if shouldSound {
            AudioServicesPlaySystemSound(SystemSoundID(1057))
        }

        if shouldGlow {
            lastBellSource = source
            lastBellAt = .now
        }

        if shouldNotify {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized || status == .provisional || status == .ephemeral else {
                return
            }

            let content = UNMutableNotificationContent()
            content.title = paneTitle.map { "\(hostDisplayName) · \($0)" } ?? hostDisplayName
            content.body = String(localized: "Rang a bell that needs attention")
            content.sound = nil

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
            let request = UNNotificationRequest(
                identifier: "bell-\(UUID().uuidString)",
                content: content,
                trigger: trigger
            )

            try? await UNUserNotificationCenter.current().add(request)
        }
    }
}

extension Notification.Name {
    static let tesseraAgentV2NotificationTapped = Notification.Name(
        "Tessera.AgentV2NotificationTapped"
    )
}

final class TesseraNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TesseraNotificationDelegate()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Agent events are scheduled only in the background. If the app wins
        // the race back to foreground, its exact-pane banner owns presentation.
        completionHandler([])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        let info = response.notification.request.content.userInfo
        if let route = AppleAgentNotificationPolicy.route(from: info) {
            Task { @MainActor in
                AppleAgentNotificationInbox.shared.enqueue(route)
                NotificationCenter.default.post(
                    name: .tesseraAgentV2NotificationTapped,
                    object: info
                )
            }
            return
        }
    }
}
