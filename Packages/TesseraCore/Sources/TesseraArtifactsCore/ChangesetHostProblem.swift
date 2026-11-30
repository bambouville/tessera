import Foundation

/// Host conditions that make every change-set read fail the same way. Both
/// apps classify a failed review command here and word the message
/// themselves (with the host's name); anything unclassified stays a generic
/// read failure.
public enum ReviewHostProblem: String, Codable, Equatable, Sendable {
    /// `git` is not installed, or not on the PATH of a non-interactive SSH shell.
    case gitMissing
    /// Git older than ChangesetCommands.minimumGitVersion.
    case gitTooOld
    /// The per-command deadline passed (30 s on both apps).
    case timedOut

    /// `exitCode` is the remote command's status (nil when unknown or when the
    /// command was cut off); `stderr` is its standard error, read as bytes.
    public static func classify(exitCode: Int?, stderr: Data, timedOut: Bool = false) -> ReviewHostProblem? {
        if timedOut { return .timedOut }
        let text = String(decoding: stderr.prefix(16_384), as: UTF8.self).lowercased()
        // POSIX shells exit 127 when a command is missing; the wording varies
        // ("git: command not found", "git: not found", "exec: git: not found").
        let missing = text.contains("git: command not found") || text.contains("git: not found")
            || text.contains("exec: git:") || (text.contains("command not found") && text.contains("git"))
        if exitCode == 127 || missing { return .gitMissing }
        // Git < 2.31 rejects --config-env (top-level option) and prints usage,
        // exit 129; older rev-parse rejects --path-format.
        let unknown = text.contains("unknown option") || text.contains("unrecognized option") || text.contains("usage: git")
        if unknown && (text.contains("config-env") || text.contains("path-format")) { return .gitTooOld }
        if exitCode == 129 && text.contains("usage: git") { return .gitTooOld }
        return nil
    }

    /// "git version 2.25.1" or "git version 2.39.3 (Apple Git-146)" → "2.25.1".
    public static func gitVersion(_ output: Data) -> String? {
        let text = String(decoding: output.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("git version ") else { return nil }
        let version = text.dropFirst("git version ".count).prefix { !$0.isWhitespace }
        guard !version.isEmpty, version.count <= 32, version.first?.isNumber == true,
              version.allSatisfy({ $0.isNumber || $0 == "." || $0.isLetter || $0 == "-" }) else { return nil }
        return String(version)
    }

    /// True when a parsed version is older than the minimum.
    public static func isTooOld(_ version: String) -> Bool {
        let parts = version.split(separator: ".").prefix(2).map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let major = parts.first ?? 0, minor = parts.count > 1 ? parts[1] : 0
        return (major, minor) < (ChangesetCommands.minimumGitVersion.major, ChangesetCommands.minimumGitVersion.minor)
    }
}

extension ChangesetCommands {
    /// NUL-delimited worktree enumeration arrived in Git 2.36.
    public static let minimumGitVersion = (major: 2, minor: 36)
}
