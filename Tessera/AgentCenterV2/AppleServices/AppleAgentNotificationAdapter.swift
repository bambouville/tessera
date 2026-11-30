import Foundation
@preconcurrency import UserNotifications
import TesseraCore

/// Only list display metadata belongs here. Never pass preview, prompt or terminal text.
struct AppleAgentNotificationPresentation: Equatable, Sendable {
    var providerName: String? = nil
    var sessionName: String? = nil
    var hostDisplayLabel: String? = nil
    var detailsEnabled = true
}

extension AppleAgentNotificationPresentation {
    init(summary: AgentThreadSummary?, detailsEnabled: Bool) {
        self.init(providerName: summary?.providerName,
                  sessionName: summary.flatMap { $0.titleProvenance >= .generated ? $0.title : nil },
                  hostDisplayLabel: summary?.hostDisplayLabel,
                  detailsEnabled: detailsEnabled)
    }
}

struct AppleAgentNotificationContent: Equatable, Sendable {
    let title: String
    let body: String
    let categoryIdentifier: String
    let hiddenPreviewsBodyPlaceholder: String
    let userInfo: [String: String]
}

struct AppleAgentNotificationPreferences: Equatable, Sendable {
    var enabled = true
    var input = true
    var finished = true
    var failed = true
    var details = true

    static func load(defaults: UserDefaults = .standard) -> Self {
        func value(_ key: String) -> Bool {
            defaults.object(forKey: "tessera.pref." + key) == nil || defaults.bool(forKey: "tessera.pref." + key)
        }
        return .init(enabled: value("agentCenterNotificationsEnabled"),
                     input: value("agentCenterNotifyInputEnabled"),
                     finished: value("agentCenterNotifyFinishedEnabled"),
                     failed: value("agentCenterNotifyFailedEnabled"),
                     details: value("agentCenterNotifyDetailsEnabled"))
    }
}

enum AppleAgentNotificationPolicy {
    static func shouldDeliver(_ event: AgentAttentionEvent, preferences: AppleAgentNotificationPreferences) -> Bool {
        guard preferences.enabled, event.attention != .none else { return false }
        switch event.reason {
        case .input: return preferences.input
        case .finished: return preferences.finished
        case .failed: return preferences.failed
        }
    }

    static let kindKey = "tessera.agent-v2.kind"
    static let routeTokenKey = "tessera.agent-v2.route-token"
    static let generationKey = "tessera.agent-v2.generation"
    static let attentionKey = "tessera.agent-v2.attention"
    static let kind = "agent-center-v2"

    static func content(
        for event: AgentAttentionEvent,
        presentation: AppleAgentNotificationPresentation
    ) -> AppleAgentNotificationContent {
        let title: String
        switch event.reason {
        case .input: title = String(localized: "Agent Needs Input")
        case .finished: title = String(localized: "Agent Finished")
        case .failed: title = String(localized: "Agent Failed")
        }
        let provider = boundedPreview(presentation.providerName ?? "", maximumCharacters: 60)
        let detailed = presentation.detailsEnabled && !provider.isEmpty
        let body = detailed ? sentence(reason: event.reason, provider: provider,
            session: boundedPreview(presentation.sessionName ?? "", maximumCharacters: 60),
            host: boundedPreview(presentation.hostDisplayLabel ?? "", maximumCharacters: 60))
            : String(localized: "Open Tessera to continue.")
        return AppleAgentNotificationContent(
            title: detailed ? "" : title,
            body: body,
            categoryIdentifier: categoryIdentifier(for: event.reason),
            hiddenPreviewsBodyPlaceholder: hiddenPreviewsPlaceholder(for: event.reason),
            userInfo: [
                kindKey: kind,
                routeTokenKey: event.routeToken.rawValue.uuidString,
                generationKey: String(event.deliveryGeneration),
                attentionKey: event.attention.rawValue,
            ]
        )
    }

    /// What a locked screen shows in place of the body when previews are hidden.
    /// It stands in for body text, so it is sentence case, unlike the title.
    static func hiddenPreviewsPlaceholder(for reason: AgentAttentionReason) -> String {
        switch reason {
        case .input: String(localized: "Agent needs input")
        case .finished: String(localized: "Agent finished")
        case .failed: String(localized: "Agent failed")
        }
    }

    static func categoryIdentifier(for reason: AgentAttentionReason) -> String {
        "tessera.agent-v2." + reason.rawValue
    }

    static func categories() -> Set<UNNotificationCategory> {
        Set([AgentAttentionReason.input, .finished, .failed].map { reason in
            UNNotificationCategory(identifier: categoryIdentifier(for: reason), actions: [],
                intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: hiddenPreviewsPlaceholder(for: reason),
                categorySummaryFormat: nil, options: [])
        })
    }

    private static func sentence(reason: AgentAttentionReason, provider: String, session: String, host: String) -> String {
        switch (reason, session.isEmpty, host.isEmpty) {
        case (.input, false, false):
            return String(format: String(localized: "%1$@ session “%2$@” on %3$@ needs attention"), provider, session, host)
        case (.input, false, true):
            return String(format: String(localized: "%1$@ session “%2$@” needs attention"), provider, session)
        case (.input, true, false):
            return String(format: String(localized: "%1$@ session on %2$@ needs attention"), provider, host)
        case (.input, true, true):
            return String(format: String(localized: "%1$@ session needs attention"), provider)
        case (.finished, false, false):
            return String(format: String(localized: "%1$@ session “%2$@” on %3$@ just finished"), provider, session, host)
        case (.finished, false, true):
            return String(format: String(localized: "%1$@ session “%2$@” just finished"), provider, session)
        case (.finished, true, false):
            return String(format: String(localized: "%1$@ session on %2$@ just finished"), provider, host)
        case (.finished, true, true):
            return String(format: String(localized: "%1$@ session just finished"), provider)
        case (.failed, false, false):
            return String(format: String(localized: "%1$@ session “%2$@” on %3$@ failed"), provider, session, host)
        case (.failed, false, true):
            return String(format: String(localized: "%1$@ session “%2$@” failed"), provider, session)
        case (.failed, true, false):
            return String(format: String(localized: "%1$@ session on %2$@ failed"), provider, host)
        case (.failed, true, true):
            return String(format: String(localized: "%1$@ session failed"), provider)
        }
    }

    static func route(from userInfo: [AnyHashable: Any]) -> AppleAgentNotificationRoute? {
        guard userInfo[kindKey] as? String == kind,
              let rawToken = userInfo[routeTokenKey] as? String,
              let token = UUID(uuidString: rawToken),
              let rawGeneration = userInfo[generationKey] as? String,
              let generation = UInt64(rawGeneration)
        else { return nil }
        return .init(token: AgentRouteToken(rawValue: token), generation: generation)
    }

    static func identifier(for token: AgentRouteToken) -> String {
        "agent-v2-\(token.rawValue.uuidString.lowercased())"
    }

    static func boundedPreview(_ value: String, maximumCharacters: Int) -> String {
        let maximum = min(max(1, maximumCharacters), 180)
        let scalars = value.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { return " " }
            guard scalar.value >= 0x20,
                  !(0x7F...0x9F).contains(scalar.value),
                  ![0x061C, 0x200E, 0x200F].contains(scalar.value),
                  !(0x202A...0x202E).contains(scalar.value),
                  !(0x2066...0x2069).contains(scalar.value)
            else { return nil }
            return scalar
        }
        let normalized = String(String.UnicodeScalarView(scalars))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > maximum else { return normalized }
        return String(normalized.prefix(maximum - 1)) + "…"
    }
}

/// Process-local cold-start handoff. It is bounded and holds only opaque
/// route material; no notification text, host identity, or transcript data.
struct AppleAgentNotificationRoute: Equatable, Sendable {
    let token: AgentRouteToken
    let generation: UInt64
}

@MainActor
final class AppleAgentNotificationInbox {
    static let shared = AppleAgentNotificationInbox()
    private var routes: [AppleAgentNotificationRoute] = []

    func enqueue(_ route: AppleAgentNotificationRoute) {
        routes.removeAll { $0.token == route.token && $0.generation <= route.generation }
        routes.append(route)
        if routes.count > 8 { routes.removeFirst(routes.count - 8) }
    }

    func consumeAll() -> [AppleAgentNotificationRoute] {
        defer { routes.removeAll() }
        return routes
    }
}

/// Platform-owned notification delivery. Every scheduled request is fenced by
/// both the runtime event generation and this adapter's disable generation.
@MainActor
final class AppleAgentNotificationAdapter {
    enum ScheduleResult: Equatable {
        case scheduled
        case suppressed
        case stale
        case unauthorized
        case failed
    }

    /// Keeps authorization and delivery awaits controllable in unit tests.
    struct Operations {
        var authorizationStatus: @MainActor () async -> UNAuthorizationStatus
        var add: @MainActor (UNNotificationRequest) async throws -> Void
        var remove: @MainActor ([String]) -> Void
        var getCategories: @MainActor () async -> Set<UNNotificationCategory> = { [] }
        var setCategories: @MainActor (Set<UNNotificationCategory>) -> Void = { _ in }
    }

    private let operations: Operations
    private var disableGeneration: UInt64 = 0
    private var withdrawalRevisions: [AgentRouteToken: UInt64] = [:]
    private var observedGenerations: [AgentRouteToken: UInt64] = [:]
    private var routeGenerations: [AgentRouteToken: UInt64] = [:]
    /// The attention epoch each route last alerted for. The generation moves
    /// on every frame; the epoch moves only on entering attention, so one
    /// finish or one request for input alerts once.
    private var alertedEpochs: [AgentRouteToken: UInt64] = [:]

    init(center: UNUserNotificationCenter = .current()) {
        operations = .init(
            authorizationStatus: { (await center.notificationSettings()).authorizationStatus },
            add: { try await center.add($0) },
            remove: {
                // Each call is a synchronous XPC round trip on the main
                // thread. Launch withdraws every saved route, often none;
                // on a just-booted simulator that empty call hung for minutes.
                guard !$0.isEmpty else { return }
                center.removePendingNotificationRequests(withIdentifiers: $0)
                center.removeDeliveredNotifications(withIdentifiers: $0)
            },
            getCategories: { await center.notificationCategories() },
            setCategories: { center.setNotificationCategories($0) }
        )
    }

    init(operations: Operations) {
        self.operations = operations
    }

    func schedule(
        _ event: AgentAttentionEvent,
        presentation: AppleAgentNotificationPresentation = .init(),
        sceneAllowsDelivery: Bool,
        presentationProvider: (@MainActor () -> AppleAgentNotificationPresentation)? = nil
    ) async -> ScheduleResult {
        guard sceneAllowsDelivery, event.attention != .none else { return .suppressed }
        let routeToken = event.routeToken
        guard observe(event) else { return .stale }
        if let previous = routeGenerations[routeToken], previous >= event.deliveryGeneration {
            return .stale
        }
        routeGenerations[routeToken] = event.deliveryGeneration
        let capturedDisableGeneration = disableGeneration
        let capturedWithdrawalRevision = withdrawalRevisions[routeToken, default: 0]
        // Delivery can run in the background. The foreground shell owns the
        // automatic permission request and its durable once-only receipt.
        let status = await operations.authorizationStatus()
        guard isAuthorized(status) else { return .unauthorized }
        // Preserve terminal-bell and other app categories. Install all three together.
        let existing = await operations.getCategories()
        let agentCategories = AppleAgentNotificationPolicy.categories()
        let identifiers = Set(agentCategories.map(\.identifier))
        operations.setCategories(Set(existing.filter { !identifiers.contains($0.identifier) }).union(agentCategories))
        guard observedGenerations[routeToken] == event.deliveryGeneration,
              withdrawalRevisions[routeToken, default: 0] == capturedWithdrawalRevision,
              disableGeneration == capturedDisableGeneration,
              routeGenerations[routeToken] == event.deliveryGeneration
        else { return .stale }

        let resolved = AppleAgentNotificationPolicy.content(for: event, presentation: presentationProvider?() ?? presentation)
        let content = UNMutableNotificationContent()
        content.title = resolved.title
        content.body = resolved.body
        content.categoryIdentifier = resolved.categoryIdentifier
        content.sound = nil
        content.userInfo = resolved.userInfo.reduce(into: [AnyHashable: Any]()) {
            $0[AnyHashable($1.key)] = $1.value
        }
        let identifier = AppleAgentNotificationPolicy.identifier(for: routeToken)
        operations.remove([identifier])
        do {
            try await operations.add(.init(identifier: identifier, content: content, trigger: nil))
        } catch {
            return .failed
        }
        guard observedGenerations[routeToken] == event.deliveryGeneration,
              withdrawalRevisions[routeToken, default: 0] == capturedWithdrawalRevision,
              disableGeneration == capturedDisableGeneration,
              routeGenerations[routeToken] == event.deliveryGeneration
        else {
            operations.remove([identifier])
            return .stale
        }
        alertedEpochs[routeToken] = event.attentionEpoch
        return .scheduled
    }

    /// False once this event's attention epoch has alerted. Checked before
    /// the caller commits a new tap fence, so a repeat of the same attention
    /// leaves the delivered notification's fence valid.
    func needsAlert(_ event: AgentAttentionEvent) -> Bool {
        event.attentionEpoch == 0 || alertedEpochs[event.routeToken] != event.attentionEpoch
    }

    func invalidate(_ event: AgentAttentionEvent) {
        let routeToken = event.routeToken
        routeGenerations[routeToken] = max(
            routeGenerations[routeToken] ?? 0,
            event.deliveryGeneration &+ 1
        )
        withdrawRequests(routeTokens: [routeToken])
    }

    func disable(routeTokens: [AgentRouteToken]) {
        disableGeneration &+= 1
        routeGenerations.removeAll()
        alertedEpochs.removeAll()
        withdrawRequests(routeTokens: routeTokens)
    }

    /// Observation ordering is separate from delivery fencing: suppression
    /// records no delivered generation or alerted epoch.
    @discardableResult
    func observe(_ event: AgentAttentionEvent) -> Bool {
        let newest = max(observedGenerations[event.routeToken] ?? 0, event.deliveryGeneration)
        observedGenerations[event.routeToken] = newest
        return newest == event.deliveryGeneration
    }

    func suppress(_ event: AgentAttentionEvent) {
        // A delayed observation cannot remove a newer alert for this route.
        guard observe(event) else { return }
        // An attempt suspended in authorization/add must not consume the
        // generation: re-enabling this kind can deliver the same epoch.
        routeGenerations[event.routeToken] = nil
        withdraw(routeTokens: [event.routeToken])
    }

    func withdraw(routeTokens: [AgentRouteToken]) {
        for token in routeTokens { withdrawalRevisions[token, default: 0] &+= 1 }
        withdrawRequests(routeTokens: routeTokens)
    }

    private func withdrawRequests(routeTokens: [AgentRouteToken]) {
        let identifiers = routeTokens.map(AppleAgentNotificationPolicy.identifier(for:))
        operations.remove(identifiers)
    }

    private func isAuthorized(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional || status == .ephemeral
    }
}

/// V2 notification taps carry only an opaque token. The app resolves the
/// stable thread via `AppleAgentMetadataRepository`, then asks the runtime to
/// obtain a fresh live binding after foregrounding.
@MainActor
final class AppleAgentNotificationRouter {
    var pendingRoute: AppleAgentNotificationRoute?
    var onRoute: ((AppleAgentNotificationRoute) -> Void)?

    func receive(userInfo: [AnyHashable: Any]) {
        guard let route = AppleAgentNotificationPolicy.route(from: userInfo) else { return }
        if let onRoute { onRoute(route) } else { pendingRoute = route }
    }

    func consume() -> AppleAgentNotificationRoute? {
        defer { pendingRoute = nil }
        return pendingRoute
    }
}

/// One explicit cutover operation for the Agent Center toggle. The caller is
/// still responsible for cancelling runtime data tasks and clearing runtime
/// memory; this service clears only durable metadata and OS notifications.
@MainActor
struct AppleAgentExperimentDisableCleanup {
    let metadata: AppleAgentMetadataRepository
    let notifications: AppleAgentNotificationAdapter

    func perform() async {
        let tokens = await metadata.allRouteTokens()
        notifications.disable(routeTokens: tokens)
        await metadata.removeAll()
    }
}
