import Foundation

/// Device-local release education. The card describes 0.4.2 specifically;
/// later releases need their own copy and an explicit policy update.
enum WhatsNewPolicy {
    static let version = "0.4.2"

    static func shouldShowWhatsNew(
        currentVersion: String,
        lastSeen: String,
        hasSeenWelcome: Bool,
        hostCount: Int
    ) -> Bool {
        currentVersion == version
            && (lastSeen.isEmpty || lastSeen.compare(version, options: .numeric) == .orderedAscending)
            && (hasSeenWelcome || hostCount > 0)
    }

}
