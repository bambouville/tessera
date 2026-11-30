import Foundation

/// Reusable for Markdown/HTML document review: resourceKind + path identify the
/// resource; side/hunkHeader are optional. quotedLines are exact byte lines,
/// never replacement-decoded. Document selection details carry rendered quotes.
public struct ReviewAnchor: Codable, Equatable, Sendable {
    public var resourceKind: String
    public var path: ReviewBytes
    public var side: ReviewSide?
    public var startLine: Int
    public var endLine: Int
    public var quotedLines: [ReviewBytes]
    public var hunkHeader: ReviewBytes?
    public var contextBefore: [ReviewBytes]
    public var contextAfter: [ReviewBytes]
    /// Absent for change-set v1: synthesized Codable omits this key.
    public var document: DocumentAnchorDetails?
    public init(resourceKind: String = "git", path: ReviewBytes, side: ReviewSide? = nil, startLine: Int,
                endLine: Int, quotedLines: [ReviewBytes], hunkHeader: ReviewBytes? = nil,
                contextBefore: [ReviewBytes] = [], contextAfter: [ReviewBytes] = [], document: DocumentAnchorDetails? = nil) {
        self.resourceKind = resourceKind; self.path = path; self.side = side; self.startLine = startLine
        self.endLine = endLine; self.quotedLines = quotedLines; self.hunkHeader = hunkHeader
        self.contextBefore = contextBefore; self.contextAfter = contextAfter; self.document = document
    }
}
public struct ReviewComment: Codable, Equatable, Sendable {
    public var id: String
    public var anchor: ReviewAnchor
    public var text: String
    public var sentAt: String?
    /// nil/onPage or noLongerOnPage; document review only.
    public var placement: String?
    /// Document review only: original host save time and original agent recipient.
    public var firstSavedAt: String?
    public var recipient: String?
    public init(id: String, anchor: ReviewAnchor, text: String, sentAt: String? = nil, placement: String? = nil, firstSavedAt: String? = nil, recipient: String? = nil) {
        self.id = id; self.anchor = anchor; self.text = text; self.sentAt = sentAt; self.placement = placement; self.firstSavedAt = firstSavedAt; self.recipient = recipient
    }
}
public struct ReviewAnchorResult: Codable, Equatable, Sendable {
    /// anchored, moved, missing, ambiguous. Missing/ambiguous comments stay in
    /// the draft with their original quote; they must never silently disappear.
    public var state: String
    public var anchor: ReviewAnchor
}
public enum ReviewAnchoring {
    public static func reanchor(_ anchor: ReviewAnchor, path: ReviewBytes, contents: Data) -> ReviewAnchorResult {
        var lines = ChangesetPresentation.contentLines(contents).map { ReviewBytes($0.bytes) }
        let quote = anchor.quotedLines
        guard !quote.isEmpty, quote.count <= lines.count else { return ReviewAnchorResult(state: "missing", anchor: anchor) }
        // Linear sequence matching avoids quadratic work for long selections
        // in generated files containing thousands of identical lines.
        func occurrences(_ pattern: [ReviewBytes], in input: [ReviewBytes]) -> [Int] {
            guard !pattern.isEmpty, pattern.count <= input.count else { return [] }
            var prefix = [Int](repeating: 0, count: pattern.count), length = 0
            if pattern.count > 1 {
                for i in 1..<pattern.count {
                    while length > 0 && pattern[i] != pattern[length] { length = prefix[length - 1] }
                    if pattern[i] == pattern[length] { length += 1 }
                    prefix[i] = length
                }
            }
            var result: [Int] = []; length = 0
            for i in input.indices {
                while length > 0 && input[i] != pattern[length] { length = prefix[length - 1] }
                if input[i] == pattern[length] { length += 1 }
                if length == pattern.count { result.append(i - pattern.count + 1); length = prefix[length - 1] }
            }
            return result
        }
        let candidates = occurrences(quote, in: lines)
        let context = anchor.contextBefore + quote + anchor.contextAfter
        var contextual = occurrences(context, in: lines).map { $0 + anchor.contextBefore.count }
        var normalizedCandidates: [Int] = []
        // Context agreement outranks quote line-ending exactness. Combine both
        // contextual passes before deciding uniqueness; never prefer a nearby
        // exact quote over a CRLF match whose surrounding context still agrees.
        if anchor.resourceKind == "git", !quote.contains(where: { $0.bytes.last == 13 }) {
            func normalize(_ line: ReviewBytes) -> ReviewBytes {
                line.bytes.last == 13 ? ReviewBytes(Data(line.bytes.dropLast())) : line
            }
            lines = lines.map(normalize)
            normalizedCandidates = occurrences(quote, in: lines)
            contextual += occurrences(context.map(normalize), in: lines).map { $0 + anchor.contextBefore.count }
        }
        let hasContext = !anchor.contextBefore.isEmpty || !anchor.contextAfter.isEmpty
        let matches = hasContext && !contextual.isEmpty ? Array(Set(contextual))
            : (candidates.isEmpty ? normalizedCandidates : candidates)
        guard matches.count == 1 else { return ReviewAnchorResult(state: matches.isEmpty ? "missing" : "ambiguous", anchor: anchor) }
        var updated = anchor; updated.path = path; updated.startLine = matches[0] + 1; updated.endLine = updated.startLine + quote.count - 1
        return ReviewAnchorResult(state: updated == anchor ? "anchored" : "moved", anchor: updated)
    }
}
/// The preview is also the admission decision for Copy/Send on both platforms.
public struct ChangesetReviewPreview: Codable, Equatable, Sendable {
    public enum Failure: String, Codable, Sendable { case empty, tooLarge, invalid, unsupportedVersion }
    public var text: String?
    public var failure: Failure?
}

public enum ChangesetReviewEncodingError: Error { case tooLarge }

public struct ChangesetReviewDocument: Codable, Equatable, Sendable {
    public var kind = "tessera.changeset-review"
    public var version = 1
    public var workingTree: ReviewBytes
    public var branch: String
    public var headCommit: String?
    public var compareBase: String?
    public var compareBranch: String?
    /// Exact new-side object; compareBase is the common ancestor, in either direction.
    public var compareTip: String?
    public var compareSwapped: Bool?
    public var createdAt: String
    public var comments: [ReviewComment]
    public var overallComment: String
    public init(workingTree: ReviewBytes, branch: String, headCommit: String?, compareBase: String? = nil,
                compareBranch: String? = nil, compareTip: String? = nil, compareSwapped: Bool? = nil, createdAt: String, comments: [ReviewComment], overallComment: String = "") {
        self.workingTree = workingTree; self.branch = branch; self.headCommit = headCommit; self.compareBase = compareBase
        self.compareTip = compareTip; self.compareSwapped = compareSwapped
        self.compareBranch = compareBranch; self.createdAt = createdAt; self.comments = comments; self.overallComment = overallComment
    }
    public func json() throws -> Data {
        guard kind == "tessera.changeset-review", version == 1 else { throw ChangesetError.unsupportedVersion }
        for c in comments {
            let a = c.anchor
            guard c.sentAt == nil, c.placement == nil, c.firstSavedAt == nil, c.recipient == nil, a.document == nil,
                  !c.id.isEmpty, a.startLine > 0, a.endLine >= a.startLine,
                  a.endLine - a.startLine < ChangesetCommands.maximumBytes,
                  a.quotedLines.count == a.endLine - a.startLine + 1 else { throw ChangesetError.invalidArgument }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
        guard bytes.count <= ChangesetCommands.defaultMaximumBytes else { throw ChangesetReviewEncodingError.tooLarge }; return bytes
    }
    /// User-authored note is separate from any generated partial-review disclaimer.
    public func preview(overallNote: String) -> ChangesetReviewPreview {
        do {
            let bytes = try json()
            guard !comments.isEmpty || !overallNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .init(failure: .empty)
            }
            return .init(text: String(decoding: bytes, as: UTF8.self))
        } catch ChangesetReviewEncodingError.tooLarge { return .init(failure: .tooLarge) }
          catch ChangesetError.unsupportedVersion { return .init(failure: .unsupportedVersion) }
          catch { return .init(failure: .invalid) }
    }

}
public struct ReviewWritePlan: Codable, Equatable, Sendable {
    public var shell: String
    public var filename: String
    /// This template uses the actual path printed by the successful write. Build
    /// the final message with pointer(path:); do not guess the remote TMPDIR.
    public var pointerPrefix: String
    /// Optional stdin bytes. Document review streams its base64 records here
    /// to stay below Linux's shell -c per-argument limit. Nil for change-set v1.
    public var stdin: Data?
    public init(shell: String, filename: String, pointerPrefix: String, stdin: Data? = nil) {
        self.shell = shell; self.filename = filename; self.pointerPrefix = pointerPrefix; self.stdin = stdin
    }
}
public enum ReviewDelivery {
    static let userShell = #"review_uid=$(id -u) || exit; case "$review_uid" in ''|*[!0-9]*) exit 2;; esac"#
    static let privateDirectoryShell = """
    review_root_ready() {
      [ ! -L "$1" ] || return 2
      if [ ! -d "$1" ]; then mkdir -m 700 -- "$1" 2>/dev/null || [ -d "$1" ] || return 2; fi
      [ ! -L "$1" ] && [ -d "$1" ] && [ -O "$1" ] || return 2
      chmod 700 "$1"
    }
    """

    public static func write(_ document: ChangesetReviewDocument, timestamp: String, nonce: String) throws -> ReviewWritePlan {
        func safe(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 80 && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 } }
        guard safe(timestamp), safe(nonce) else { throw ChangesetError.invalidArgument }
        let bytes = try document.json(), filename = "changeset-\(timestamp)-\(nonce).json"
        let base64 = bytes.base64EncodedString()
        // review_dir is always absolute, so chmod needs no `--` (BSD chmod rejects it).
        // noclobber avoids overwriting an existing file or symlink; successful
        // stdout is exactly one absolute path. A failed write must not send.
        let shell = "(umask 077; \(Self.userShell); review_tmp=${TMPDIR:-/tmp}; case \"$review_tmp\" in /*) ;; *) review_tmp=/tmp;; esac\n\(Self.privateDirectoryShell)\nreview_dir=\"${review_tmp%/}/tessera-review-$review_uid\"; review_root_ready \"$review_dir\" || exit; review_path=\"$review_dir/\(filename)\"; set -C; printf '%s' '\(base64)' | base64 -d > \"$review_path\" || exit; printf '%s\\0' \"$review_path\")"
        return ReviewWritePlan(shell: shell, filename: filename, pointerPrefix: "Review comments: ")
    }
    public static func pointer(path: String, kind: String = "tessera.changeset-review") throws -> String {
        guard ["tessera.changeset-review", "tessera.document-review"].contains(kind), path.hasPrefix("/"), !path.utf8.contains(0) else { throw ChangesetError.invalidArgument }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let quoted = String(decoding: try encoder.encode(path), as: UTF8.self)
        return "Review comments: " + quoted + " (" + kind + " v1)."
    }
}

public struct ReviewAgent: Codable, Equatable, Sendable {
    public var id: String
    public var host: String
    public var cwd: ReviewBytes?
    public init(id: String, host: String, cwd: ReviewBytes?) { self.id = id; self.host = host; self.cwd = cwd }
}
public struct ReviewAgentGroups: Codable, Equatable, Sendable {
    public var workingTree: [ReviewAgent] = []
    public var repository: [ReviewAgent] = []
    public var host: [ReviewAgent] = []
}
public enum ReviewAgentPicker {
    /// Stable input order within each group. Match whole path components and
    /// choose the longest worktree root, so nested worktrees don't leak groups.
    public static func groups(agents: [ReviewAgent], host: String, workingTree: ReviewBytes, worktrees: [ReviewWorktree]) -> ReviewAgentGroups {
        func normalize(_ data: Data) -> Data {
            var stack: [Data] = []
            for part in data.split(separator: 47) {
                let p = Data(part)
                if p == Data(".".utf8) { continue }
                if p == Data("..".utf8) { if !stack.isEmpty { stack.removeLast() } } else { stack.append(p) }
            }
            var out = Data([47]); for (i, part) in stack.enumerated() { if i > 0 { out.append(47) }; out.append(part) }; return out
        }
        let current = normalize(workingTree.bytes)
        let roots = Set(worktrees.map { normalize($0.path.bytes) } + [current]).sorted { $0.count > $1.count }
        func contains(_ root: Data, _ cwd: Data) -> Bool { root == cwd || (cwd.starts(with: root) && (root == Data([47]) || cwd.dropFirst(root.count).first == 47)) }
        var result = ReviewAgentGroups()
        for agent in agents where agent.host == host {
            guard let path = agent.cwd, path.bytes.first == 47 else { result.host.append(agent); continue }
            let cwd = normalize(path.bytes)
            let root = roots.first { contains($0, cwd) }
            if root == current { result.workingTree.append(agent) }
            else if root != nil { result.repository.append(agent) }
            else { result.host.append(agent) }
        }
        return result
    }
}
