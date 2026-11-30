import Foundation

/// Identifies the authored line sent by Tessera's Send Review flow.
public enum AgentReviewPointer {
    public enum Kind: Equatable, Sendable {
        case changeset
        case document
    }

    public static func kind(of text: String) -> Kind? {
        let maximumBytes = 32 * 1024
        let prefix = "Review comments: "
        guard text.utf8.prefix(maximumBytes + 1).count <= maximumBytes else { return nil }

        // Unicode White_Space, also used by the Android parser.
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return nil }
        let message = String(scalars[first...last])
        guard message.hasPrefix(prefix) else { return nil }

        let changeset = " (tessera.changeset-review v1)."
        let document = " (tessera.document-review v1)."
        let kind: Kind
        let suffix: String
        if message.hasSuffix(changeset) {
            kind = .changeset
            suffix = changeset
        } else if message.hasSuffix(document) {
            kind = .document
            suffix = document
        } else {
            return nil
        }

        let literal = message.dropFirst(prefix.count).dropLast(suffix.count)
        guard literal.utf8.first == 0x22, literal.utf8.last == 0x22,
              !literal.utf8.contains(where: { $0 < 0x20 }),
              let path = try? JSONDecoder().decode(String.self, from: Data(literal.utf8)),
              path.utf8.first == 0x2f,
              !path.utf8.contains(where: { $0 == 0 || $0 == 0x0d || $0 == 0x0a }) else { return nil }
        return kind
    }
}
