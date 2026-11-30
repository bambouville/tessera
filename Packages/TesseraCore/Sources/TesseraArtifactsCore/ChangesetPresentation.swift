import Foundation

public struct ReviewPairedRow: Codable, Equatable, Sendable {
    public var old: ReviewDiffLine?
    public var new: ReviewDiffLine?
}
public struct ReviewStreamRow: Codable, Equatable, Sendable {
    public var hunkID: String?
    public var header: ReviewBytes?
    public var line: ReviewDiffLine?
}
public struct ReviewLineStream: Codable, Equatable, Sendable {
    public var rows: [ReviewStreamRow]
    public var complete: Bool
    public var capped: Bool
}
public struct ReviewChangeTarget: Codable, Equatable, Sendable {
    public var fileID: String
    public var hunkID: String?
    public var lineID: String?
    public var fileIndex: Int
    public var changeIndex: Int
}
public enum ChangesetPresentation {
    public static let maximumRows = 1536
    private enum ConstructionLimit: Error { case rows }
    public static func pairedRows(_ hunk: ReviewHunk) -> [ReviewPairedRow] {
        var rows: [ReviewPairedRow] = [], index = 0
        while index < hunk.lines.count, rows.count < maximumRows {
            let line = hunk.lines[index]
            if line.kind == .context { rows.append(ReviewPairedRow(old: line, new: line)); index += 1; continue }
            var removed: [ReviewDiffLine] = [], added: [ReviewDiffLine] = []
            while index < min(hunk.lines.count, maximumRows * 2), hunk.lines[index].kind != .context {
                let l = hunk.lines[index]
                if l.kind == .deletion { removed.append(l) } else { added.append(l) }
                index += 1
            }
            for i in 0..<min(max(removed.count, added.count), maximumRows - rows.count) {
                rows.append(ReviewPairedRow(old: i < removed.count ? removed[i] : nil, new: i < added.count ? added[i] : nil))
            }
        }
        return rows
    }
    public static func changes(_ file: ReviewDiffFile) -> ReviewLineStream {
        var rows: [ReviewStreamRow] = []
        for h in file.hunks {
            guard rows.count < maximumRows else { return ReviewLineStream(rows: rows, complete: false, capped: true) }
            rows.append(ReviewStreamRow(hunkID: h.id, header: h.header, line: nil))
            for line in h.lines {
                guard rows.count < maximumRows else { return ReviewLineStream(rows: rows, complete: false, capped: true) }
                rows.append(ReviewStreamRow(hunkID: h.id, header: nil, line: line))
            }
        }
        return ReviewLineStream(rows: rows, complete: file.complete, capped: false)
    }
    /// Unified full-file stream, including removed old-side lines. Apps fetch
    /// the pinned base + new contents; missing/binary/capped contents must keep
    /// the changes stream and its incomplete banner instead of fabricating rows.
    public static func fullFile(_ file: ReviewDiffFile, old: Data, new: Data) throws -> ReviewLineStream {
        guard file.id.utf8.count <= 128, file.complete, !file.binary, old.count <= ChangesetCommands.maximumBytes, new.count <= ChangesetCommands.maximumBytes else { throw ChangesetError.malformedOutput }
        let before = contentLines(old, maximumLines: maximumRows + 1), after = contentLines(new, maximumLines: maximumRows + 1)
        // Git's built-in text/eol conversion may normalize CRLF even with
        // external filters disabled. Match scalars/bytes, allowing just that
        // trailing CR conversion; never trim whitespace or repair UTF-8.
        func equivalent(_ raw: Data, _ patch: Data) -> Bool {
            raw == patch || (raw.last == 13 && Data(raw.dropLast()) == patch)
        }
        var rows: [ReviewStreamRow] = [], oldCursor = 1, newCursor = 1
        var capped = false
        func requireRoom() throws { if rows.count >= maximumRows { throw ConstructionLimit.rows } }
        func unchanged(until end: Int) throws {
            guard end >= newCursor, end <= after.count + 1 else { throw ChangesetError.malformedOutput }
            while newCursor < end {
                try requireRoom()
                guard oldCursor <= before.count, equivalent(after[newCursor-1].bytes, before[oldCursor-1].bytes), before[oldCursor-1].hasNewline == after[newCursor-1].hasNewline else { throw ChangesetError.malformedOutput }
                let part = after[newCursor-1]
                let line = ReviewDiffLine(id: file.id + ":full:" + String(newCursor) + ":" + ReviewIdentity.digest(part.bytes), kind: .context,
                    oldLine: oldCursor, newLine: newCursor, content: ReviewBytes(part.bytes), hasNewline: part.hasNewline)
                rows.append(ReviewStreamRow(hunkID: nil, header: nil, line: line)); newCursor += 1; oldCursor += 1
            }
        }
        do {
            for h in file.hunks {
                try requireRoom()
                guard h.oldStart >= 0, h.oldStart <= before.count, h.newStart >= 0, h.newStart <= after.count,
                      h.oldCount >= 0, h.oldCount <= before.count, h.newCount >= 0, h.newCount <= after.count else { throw ChangesetError.malformedOutput }
                let start = h.newCount == 0 ? h.newStart + 1 : h.newStart
                try unchanged(until: start)
                guard oldCursor == (h.oldCount == 0 ? h.oldStart + 1 : h.oldStart) else { throw ChangesetError.malformedOutput }
                try requireRoom()
                rows.append(ReviewStreamRow(hunkID: h.id, header: h.header, line: nil))
                for line in h.lines {
                    try requireRoom()
                    if line.kind != .addition {
                        guard oldCursor <= before.count, equivalent(before[oldCursor-1].bytes, line.content.bytes),
                              before[oldCursor-1].hasNewline == line.hasNewline else { throw ChangesetError.malformedOutput }
                        oldCursor += 1
                    }
                    if line.kind != .deletion {
                        guard newCursor <= after.count, equivalent(after[newCursor-1].bytes, line.content.bytes),
                              after[newCursor-1].hasNewline == line.hasNewline else { throw ChangesetError.malformedOutput }
                        newCursor += 1
                    }
                    rows.append(ReviewStreamRow(hunkID: h.id, header: nil, line: line))
                }
            }
            try unchanged(until: after.count + 1)
            guard oldCursor == before.count + 1 else { throw ChangesetError.malformedOutput }
        } catch ConstructionLimit.rows { capped = true }
        // Align content IDs between full and changes views; unique line content
        // stays stable when rows above move. Ambiguous repeats use ReviewAnchor.
        var seen: [String: Int] = [:]
        for i in rows.indices {
            guard let line = rows[i].line else { continue }
            let key = ReviewIdentity.key([Data(line.kind.rawValue.utf8), line.content.bytes])
            let n = seen[key, default: 0]; seen[key] = n + 1
            rows[i].line?.id = file.id + ":l:" + key + ":" + String(n)
        }
        return ReviewLineStream(rows: rows, complete: !capped, capped: capped)
    }
    public struct ContentLine: Equatable, Sendable { public var bytes: Data; public var hasNewline: Bool }
    public static func contentLines(_ bytes: Data, maximumLines: Int = Int.max) -> [ContentLine] {
        var lines: [ContentLine] = [], start = bytes.startIndex
        for index in bytes.indices where bytes[index] == 10 {
            guard lines.count < maximumLines else { return lines }
            lines.append(ContentLine(bytes: Data(bytes[start..<index]), hasNewline: true))
            start = index + 1
            if lines.count == maximumLines { return lines }
        }
        if start < bytes.endIndex, lines.count < maximumLines {
            lines.append(ContentLine(bytes: Data(bytes[start...]), hasNewline: false))
        }
        return lines
    }
    public static func changeIndex(_ files: [ReviewDiffFile]) -> [ReviewChangeTarget] {
        var targets: [ReviewChangeTarget] = []
        for (fi, file) in files.enumerated() {
            var ci = 0
            for h in file.hunks {
                var inChange = false
                for line in h.lines {
                    if line.kind == .context { inChange = false; continue }
                    if !inChange { guard targets.count < maximumRows else { return targets }; targets.append(ReviewChangeTarget(fileID: file.id, hunkID: h.id, lineID: line.id, fileIndex: fi, changeIndex: ci)); ci += 1 }
                    inChange = true
                }
            }
            // Binary, mode-only and rename-only changes are navigable too.
            if ci == 0 { guard targets.count < maximumRows else { return targets }; targets.append(ReviewChangeTarget(fileID: file.id, hunkID: nil, lineID: nil, fileIndex: fi, changeIndex: 0)) }
        }
        return targets
    }
    /// j/k do not wrap at the end. With no selection, start in the selected file.
    public static func step(_ targets: [ReviewChangeTarget], current: ReviewChangeTarget?, fileIndex: Int, forward: Bool) -> ReviewChangeTarget? {
        if let current, let index = targets.firstIndex(of: current) {
            let next = index + (forward ? 1 : -1)
            return targets.indices.contains(next) ? targets[next] : current
        }
        return forward ? targets.first(where: { $0.fileIndex >= fileIndex }) : targets.last(where: { $0.fileIndex <= fileIndex })
    }
    /// ]/[ wrap over the file list, as in the design.
    public static func stepFile(count: Int, current: Int, forward: Bool) -> Int? {
        guard count > 0, (0..<count).contains(current) else { return nil }
        return forward ? (current + 1) % count : (current == 0 ? count - 1 : current - 1)
    }
}

public struct ReviewFileSummary: Codable, Equatable, Sendable {
    public var id: String
    public var path: ReviewBytes
    public var originalPath: ReviewBytes?
    /// added, modified, deleted, renamed, copied, untracked, conflicted
    public var change: String
    public var submodule: String?
    public var additions: Int?
    public var deletions: Int?
    public var binary: Bool
}
public struct ReviewFileList: Codable, Equatable, Sendable {
    public var files: [ReviewFileSummary]
    public var clean: Bool
    public var complete: Bool
    public var canCompare: Bool
}
/// Pinned inputs to merge-base discovery; the tip also binds all later reads.
public struct ReviewComparisonRange: Codable, Equatable, Sendable {
    public var base: String
    public var tip: String
    public init(head: String, chosen: String, swapped: Bool) {
        base = swapped ? head : chosen
        tip = swapped ? chosen : head
    }
}
extension ChangesetPresentation {
    /// nil status means a committed comparison; working-tree entries (including
    /// untracked/conflicts) remain visible even before their per-file diff loads.
    /// Caller supplies untracked numstats alongside tracked numstats.
    public static func fileList(status: ChangesetStatus?, stats: [ChangesetNumstat], diff: ReviewDiff?, hasHead: Bool) -> ReviewFileList {
        var result: [ReviewFileSummary] = [], positions: [ReviewBytes: Int] = [:]
        func insert(path: ReviewBytes, original: ReviewBytes?, change: String, submodule: String?) {
            if let i = positions[path] {
                if result[i].originalPath == nil { result[i].originalPath = original }; return
            }
            positions[path] = result.count
            result.append(ReviewFileSummary(id: ReviewIdentity.key([path.bytes]), path: path, originalPath: original, change: change,
                                            submodule: submodule, additions: nil, deletions: nil, binary: false))
        }
        for entry in status?.entries ?? [] where entry.kind != "!" {
            let change: String
            if entry.kind == "u" { change = "conflicted" }
            else if entry.kind == "?" { change = "untracked" }
            else if entry.xy.contains("R") { change = "renamed" }
            else if entry.xy.contains("C") { change = "copied" }
            else if entry.xy.contains("D") { change = "deleted" }
            else if entry.xy.contains("A") { change = "added" }
            else { change = "modified" }
            insert(path: entry.path, original: entry.originalPath, change: change, submodule: entry.submodule.hasPrefix("S") ? entry.submodule : nil)
        }
        for file in diff?.files ?? [] {
            let change = file.headers.contains { $0.bytes.starts(with: Data("copy from ".utf8)) } ? "copied"
                : (file.oldPath == nil ? "added" : (file.newPath == nil ? "deleted" : (file.oldPath != file.newPath ? "renamed" : "modified")))
            // Only a rename or copy has a source: an added or deleted file has
            // one side missing, which is not a different name.
            let original = file.oldPath != nil && file.newPath != nil && file.oldPath != file.newPath ? file.oldPath : nil
            insert(path: file.path, original: original, change: change, submodule: nil)
            if let i = positions[file.path] { result[i].binary = file.binary }
        }
        for stat in stats {
            insert(path: stat.path, original: stat.originalPath, change: stat.originalPath == nil ? "modified" : "renamed", submodule: nil)
            if let i = positions[stat.path] { result[i].additions = stat.additions; result[i].deletions = stat.deletions; result[i].binary = result[i].binary || stat.binary }
        }
        let complete = (status?.complete ?? true) && (diff?.complete ?? true) && (status != nil || diff != nil)
        let clean = complete && result.isEmpty
        return ReviewFileList(files: result, clean: clean, complete: complete, canCompare: status != nil && hasHead)
    }
}
