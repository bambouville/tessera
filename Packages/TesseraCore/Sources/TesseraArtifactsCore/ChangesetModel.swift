import Foundation

/// Git names and file contents are bytes. `text` is display-only; never use it to
/// address a path or anchor a comment. Codable carries the exact bytes as base64.
public struct ReviewBytes: Codable, Hashable, Sendable {
    public var bytes: Data
    public init(_ bytes: Data) { self.bytes = bytes }
    public init(_ text: String) { bytes = Data(text.utf8) }
    public var text: String { String(decoding: bytes, as: UTF8.self) }
    public var validUTF8: Bool { String(data: bytes, encoding: .utf8) != nil }
    /// A readable JSON preview for agents; bytes remain authoritative. Bounded
    /// previews prevent control-byte/long-line expansion from exhausting JNI.
    public var preview: String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(1024).map {
            $0.value < 32 && ![9, 10, 13].contains($0.value) ? UnicodeScalar(0xfffd)! : $0
        }))
    }
    private enum CodingKeys: String, CodingKey { case bytes, preview }
    public init(from decoder: Decoder) throws {
        bytes = try decoder.container(keyedBy: CodingKeys.self).decode(Data.self, forKey: .bytes)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bytes, forKey: .bytes); try c.encode(preview, forKey: .preview)
    }
}

public enum ChangesetError: Error { case invalidArgument, malformedOutput, unsupportedVersion }

public struct ChangesetStatusEntry: Codable, Equatable, Sendable {
    public var kind: String
    public var xy: String
    public var submodule: String
    public var path: ReviewBytes
    public var originalPath: ReviewBytes?
    public var fields: [String]
}
public struct ChangesetStatus: Codable, Equatable, Sendable {
    public var headers: [String: String] = [:]
    public var entries: [ChangesetStatusEntry] = []
    public var complete = true
}
public struct ChangesetNumstat: Codable, Equatable, Sendable {
    public var path: ReviewBytes
    public var originalPath: ReviewBytes?
    public var additions: Int?
    public var deletions: Int?
    public var binary: Bool
}
public struct ReviewWorktree: Codable, Equatable, Sendable {
    public var path: ReviewBytes
    public var head: String?
    public var branch: String?
    public var detached = false
    public var bare = false
    public var locked: String?
    public var prunable: String?
    public init(path: ReviewBytes) { self.path = path }
}
public struct ReviewBranch: Codable, Equatable, Sendable {
    public var ref: String
    public var object: String
    public var symbolicTarget: String?
}
public struct ReviewRepository: Codable, Equatable, Sendable {
    public var worktree: ReviewBytes
    public var gitDirectory: ReviewBytes
    public var commonDirectory: ReviewBytes
    public var branch: String
    public var head: String?
}
public enum ReviewLineKind: String, Codable, Sendable { case context, addition, deletion }
public enum ReviewSide: String, Codable, Sendable { case old, new }
public struct ReviewDiffLine: Codable, Equatable, Sendable {
    public var id: String
    public var kind: ReviewLineKind
    public var oldLine: Int?
    public var newLine: Int?
    /// Excludes LF but preserves CR. No-newline markers modify this flag.
    public var content: ReviewBytes
    public var hasNewline: Bool
}
public struct ReviewHunk: Codable, Equatable, Sendable {
    public var id: String
    public var header: ReviewBytes
    public var oldStart: Int
    public var oldCount: Int
    public var newStart: Int
    public var newCount: Int
    public var lines: [ReviewDiffLine]
}
public struct ReviewDiffFile: Codable, Equatable, Sendable {
    public var id: String
    public var oldPath: ReviewBytes?
    public var newPath: ReviewBytes?
    public var headers: [ReviewBytes]
    public var hunks: [ReviewHunk]
    public var binary: Bool
    public var complete: Bool
    /// Checksum expected at the next page offset. Retain with hunks-cleared metadata.
    public var nextPrefixChecksum: UInt32? = nil
    public var path: ReviewBytes { newPath ?? oldPath ?? ReviewBytes("") }
}
public struct ReviewDiff: Codable, Equatable, Sendable {
    public var files: [ReviewDiffFile]
    public var complete: Bool
    public var capped: Bool
}

/// Deterministic identity, independent of Swift's process-randomized Hasher.
/// Content identities are hints; anchors always verify exact bytes and uniqueness.
public enum ReviewIdentity {
    /// One tab per host/worktree. File/hunk/line IDs are local to this key;
    /// comparison mode/target changes the refresh scope, not the tab identity.
    public static func workingTreeKey(host: String, path: ReviewBytes) -> String {
        var normalized = path.bytes
        while normalized.count > 1 && normalized.last == 47 { normalized.removeLast() }
        return key([Data(host.utf8), normalized])
    }
    public static func digest(_ data: Data) -> String {
        var value: UInt64 = 14695981039346656037
        for byte in data { value = (value ^ UInt64(byte)) &* 1099511628211 }
        return String(value, radix: 16)
    }
    public static func key(_ parts: [Data]) -> String {
        var bytes = Data()
        for part in parts { bytes.append(contentsOf: String(part.count).utf8); bytes.append(58); bytes.append(part) }
        return digest(bytes)
    }
}
