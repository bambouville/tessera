import Foundation

/// Bounded state for resuming at the next patch line. Contains no previous rows.
/// Keep this token paired with the accepted snapshot and file metadata; discard
/// it whenever that snapshot or interpretation changes.
public struct ReviewHunkContinuation: Codable, Equatable, Sendable {
    public var offset: Int
    public var hunkIndex: Int
    public var header: ReviewBytes
    public var oldLine: Int
    public var newLine: Int
    public var lineIndex: Int
    public var prefixChecksum: UInt32? = nil
}

/// A single file page. Pass metadata with hunks cleared, nextOffset,
/// nextHunkIndex and continuation to the next call. If continuesHunk is true,
/// append the first segment's lines to the previous hunk (IDs/header/ranges
/// agree). Other hunks start normally. Only the final page is file.complete.
public enum ReviewDiffPageFailure: String, Codable, Sendable { case changed, malformedOutput }

public struct ReviewDiffPage: Codable, Equatable, Sendable {
    public var file: ReviewDiffFile
    public var nextOffset: Int?
    public var nextHunkIndex: Int
    /// True only for an unrecoverable/truncated hunk, never a resumable segment.
    public var incompleteHunk: Bool
    /// No progress is possible at this window: a header/line (including its
    /// optional no-newline marker) needs a larger window. Never skip its bytes.
    public var requiresLargerWindow: Bool
    public var continuation: ReviewHunkContinuation? = nil
    public var continuesHunk: Bool = false
    /// A per-file failure; other files in a snapshot remain usable.
    public var failure: ReviewDiffPageFailure? = nil
}

public enum ChangesetParsers {
    private static func text(_ bytes: Data) -> String { String(decoding: bytes, as: UTF8.self) }
    /// Split only ASCII bytes, preserving CRLF and invalid UTF-8, not Characters.
    static func fields(_ bytes: Data, separator: UInt8, count: Int = Int.max) -> [Data] {
        var result: [Data] = [], start = bytes.startIndex
        for index in bytes.indices where bytes[index] == separator && result.count < count - 1 {
            result.append(Data(bytes[start..<index])); start = index + 1
        }
        result.append(Data(bytes[start..<bytes.endIndex])); return result
    }
    public static func status(_ bytes: Data, capped: Bool = false) -> ChangesetStatus {
        status(bytes, capped: capped, maximumEntries: 512, maximumBytes: ChangesetCommands.maximumBytes)
    }
    /// Native readers parse assembled list pages (ReviewListAssembly) with their
    /// own entry/byte budget; the ABI keeps the single-operation limits above.
    public static func status(_ bytes: Data, capped: Bool = false, maximumEntries: Int, maximumBytes: Int) -> ChangesetStatus {
        let bounded = Data(bytes.prefix(maximumBytes))
        let records = fields(bounded, separator: 0)
        var result = ChangesetStatus(), index = 0
        result.complete = !capped && bytes.count == bounded.count && (bytes.isEmpty || bytes.last == 0)
        while index < records.count {
            let record = records[index]; index += 1
            if record.isEmpty { continue }
            guard record.count >= 2 else { result.complete = false; continue }
            if record.first == 35 {
                let pieces = fields(Data(record.dropFirst(2)), separator: 32, count: 2)
                if pieces.count == 2 { result.headers[text(pieces[0])] = text(pieces[1]) }
                else { result.complete = false }
                continue
            }
            let kind = String(UnicodeScalar(record.first!))
            let count: Int
            switch kind { case "1": count = 9; case "2": count = 10; case "u": count = 11; case "?", "!": count = 2; default: result.complete = false; continue }
            let pieces = fields(record, separator: 32, count: count)
            guard pieces.count == count else { result.complete = false; continue }
            var original: ReviewBytes?
            if kind == "2" {
                guard index < records.count, !records[index].isEmpty else { result.complete = false; continue }
                original = ReviewBytes(records[index]); index += 1
            }
            guard !pieces.last!.isEmpty else { result.complete = false; continue }
            let rich = kind == "1" || kind == "2" || kind == "u"
            if result.entries.count >= maximumEntries { result.complete = false; break }
            result.entries.append(ChangesetStatusEntry(kind: kind, xy: rich ? text(pieces[1]) : kind,
                submodule: rich ? text(pieces[2]) : "N...", path: ReviewBytes(pieces.last!), originalPath: original,
                fields: pieces.dropLast().dropFirst().map(text)))
        }
        return result
    }
    public static func numstat(_ bytes: Data) throws -> [ChangesetNumstat] {
        try numstat(bytes, maximumEntries: 512, maximumBytes: ChangesetCommands.maximumBytes)
    }
    public static func numstat(_ bytes: Data, maximumEntries: Int, maximumBytes: Int) throws -> [ChangesetNumstat] {
        guard bytes.count <= maximumBytes, bytes.isEmpty || bytes.last == 0 else { throw ChangesetError.malformedOutput }
        let records = fields(bytes, separator: 0)
        var result: [ChangesetNumstat] = [], index = 0
        while index < records.count {
            let record = records[index]; index += 1
            if record.isEmpty { continue }
            let pieces = fields(record, separator: 9, count: 3)
            guard pieces.count == 3 else { throw ChangesetError.malformedOutput }
            let binary = pieces[0] == Data([45]) && pieces[1] == Data([45])
            let adds = Int(text(pieces[0])), deletes = Int(text(pieces[1]))
            guard binary || (adds != nil && deletes != nil && adds! >= 0 && deletes! >= 0) else { throw ChangesetError.malformedOutput }
            var name = pieces[2], old: ReviewBytes?
            if name.isEmpty {
                guard index + 1 < records.count, !records[index].isEmpty, !records[index + 1].isEmpty else { throw ChangesetError.malformedOutput }
                old = ReviewBytes(records[index]); name = records[index + 1]; index += 2
                // `diff --no-index --numstat -z /dev/null <path>` (untracked
                // line counts) reports a rename from /dev/null. A repository
                // path is relative, so this source is never a real file.
                if old?.bytes == Data("/dev/null".utf8) { old = nil }
            }
            guard result.count < maximumEntries else { throw ChangesetError.malformedOutput }
            result.append(ChangesetNumstat(path: ReviewBytes(name), originalPath: old, additions: adds, deletions: deletes, binary: binary))
        }
        return result
    }
    /// The whole NUL-terminated records at the start of a list page, ending
    /// after complete entries: a status rename ("2") keeps its source record,
    /// a numstat rename (empty third field) its two path records, and status
    /// "#" headers are consumed without counting. A non-final page's partial
    /// tail is left for the next page, which starts at `consumed`.
    public static func listRecords(_ bytes: Data, operation: String, maximumEntries: Int) -> (consumed: Int, entries: Int) {
        let raw = [UInt8](bytes)
        if operation == "worktrees" {
            var entries = 0, consumed = 0, previousWasNul = false
            for (index, byte) in raw.enumerated() {
                if byte == 0 && previousWasNul {
                    entries += 1; consumed = index + 1
                    if entries == maximumEntries { break }
                }
                previousWasNul = byte == 0
            }
            return (consumed, entries)
        }
        var position = 0, consumed = 0, entries = 0
        func end(from start: Int) -> Int? {
            var index = start
            while index < raw.count { if raw[index] == 0 { return index }; index += 1 }
            return nil
        }
        while entries < maximumEntries, let recordEnd = end(from: position) {
            var after = recordEnd + 1
            if recordEnd == position || (operation == "status" && raw[position] == 35) {
                position = after; consumed = after; continue
            }
            if operation == "status" {
                if raw[position] == 50 {
                    guard let original = end(from: after) else { break }
                    after = original + 1
                }
            } else {
                var tabs = 0, index = position
                while index < recordEnd && tabs < 2 { if raw[index] == 9 { tabs += 1 }; index += 1 }
                if tabs == 2 && index == recordEnd {
                    guard let old = end(from: after), let new = end(from: old + 1) else { break }
                    after = new + 1
                }
            }
            entries += 1; position = after; consumed = after
        }
        return (consumed, entries)
    }
    public static func worktrees(_ bytes: Data) throws -> [ReviewWorktree] {
        try worktrees(bytes, maximumBytes: ChangesetCommands.maximumBytes)
    }
    public static func worktrees(_ bytes: Data, maximumBytes: Int) throws -> [ReviewWorktree] {
        guard bytes.count <= maximumBytes, bytes.isEmpty || bytes.last == 0 else { throw ChangesetError.malformedOutput }
        var result: [ReviewWorktree] = [], current: ReviewWorktree?
        for record in fields(bytes, separator: 0) {
            if record.isEmpty { if let value = current { result.append(value); current = nil }; continue }
            let f = fields(record, separator: 32, count: 2), key = text(f[0]), value = f.count == 2 ? f[1] : Data()
            if key == "worktree" {
                guard !value.isEmpty else { throw ChangesetError.malformedOutput }
                if let value = current { result.append(value) }
                current = ReviewWorktree(path: ReviewBytes(value)); continue
            }
            guard current != nil else { throw ChangesetError.malformedOutput }
            switch key {
            case "HEAD": current!.head = text(value)
            case "branch": current!.branch = text(value)
            case "detached": current!.detached = true
            case "bare": current!.bare = true
            case "locked": current!.locked = text(value)
            case "prunable": current!.prunable = text(value)
            default: break // additive Git fields
            }
        }
        if let current { result.append(current) }
        return result
    }
    public static func branches(_ bytes: Data) throws -> [ReviewBranch] {
        guard bytes.count <= ChangesetCommands.maximumBytes else { throw ChangesetError.malformedOutput }
        let records = fields(bytes, separator: 0)
        var result: [ReviewBranch] = [], index = 0
        while index + 2 < records.count {
            var name = records[index]
            if name.first == 10 { name.removeFirst() } // for-each-ref terminates each format with LF
            let object = records[index + 1], symref = records[index + 2]
            index += 3
            guard !name.isEmpty, !object.isEmpty else { throw ChangesetError.malformedOutput }
            guard let ref = String(data: name, encoding: .utf8),
                  let target = String(data: symref, encoding: .utf8) else { continue }
            result.append(ReviewBranch(ref: ref, object: text(object), symbolicTarget: target.isEmpty ? nil : target))
        }
        let tail = records[index...]
        guard tail.isEmpty || tail == [Data([10])][...] || tail == [Data()][...] else { throw ChangesetError.malformedOutput }
        return result
    }
    public static func repository(_ bytes: Data) throws -> ReviewRepository {
        let f = fields(bytes, separator: 0)
        guard f.count == 6, f.last!.isEmpty, f.prefix(4).allSatisfy({ !$0.isEmpty }) else { throw ChangesetError.malformedOutput }
        return ReviewRepository(worktree: ReviewBytes(f[0]), gitDirectory: ReviewBytes(f[1]), commonDirectory: ReviewBytes(f[2]), branch: text(f[3]), head: f[4].isEmpty ? nil : text(f[4]))
    }
    /// Git C-style quoting, including octal escapes for non-UTF-8 filenames.
    static func unquote(_ input: Data) -> Data {
        guard input.first == 34, input.last == 34 else { return input }
        let b = Array(input.dropFirst().dropLast()); var out = Data(), i = 0
        let escapes: [UInt8: UInt8] = [97:7, 98:8, 116:9, 110:10, 118:11, 102:12, 114:13, 34:34, 92:92]
        while i < b.count {
            if b[i] != 92 { out.append(b[i]); i += 1; continue }
            i += 1; guard i < b.count else { out.append(92); break }
            if (48...55).contains(b[i]) {
                var value = 0, count = 0
                while i < b.count, count < 3, (48...55).contains(b[i]) { value = value * 8 + Int(b[i] - 48); i += 1; count += 1 }
                out.append(UInt8(truncatingIfNeeded: value))
            } else { out.append(escapes[b[i]] ?? b[i]); i += 1 }
        }
        return out
    }
    private static func patchPath(_ bytes: Data, stripPrefix: Bool) -> ReviewBytes? {
        var value = bytes
        // Non-quoted ---/+++ names end in TAB when Git needs disambiguation.
        if value.first != 34, let tab = value.firstIndex(of: 9) { value = Data(value[..<tab]) }
        value = unquote(value)
        if value == Data("/dev/null".utf8) { return nil }
        if stripPrefix && (value.starts(with: Data("a/".utf8)) || value.starts(with: Data("b/".utf8))) { value = Data(value.dropFirst(2)) }
        return ReviewBytes(value)
    }
    private static func hunkRange(_ value: Substring) -> (Int, Int)? {
        let pieces = value.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard pieces.count == 1 || pieces.count == 2, let start = Int(pieces[0]), start >= 0 else { return nil }
        let count = pieces.count == 2 ? Int(pieces[1]) : 1
        guard let count, count >= 0, start <= Int.max - count else { return nil }; return (start, count)
    }
    public static func diff(_ bytes: Data, capped: Bool = false) -> ReviewDiff {
        parseDiff(bytes, capped: capped, byteLimit: ChangesetCommands.maximumBytes, lineLimit: 1024)
    }
    /// Explicit local budgets for independent parsing of retained larger patches.
    /// The wire ABI continues using its fixed bounded defaults.
    public static func diff(_ bytes: Data, capped: Bool = false, maximumBytes: Int, maximumLines: Int) -> ReviewDiff {
        parseDiff(bytes, capped: capped, byteLimit: max(0, maximumBytes), lineLimit: max(0, maximumLines))
    }
    private static func parseDiff(_ bytes: Data, capped: Bool, byteLimit: Int, lineLimit: Int) -> ReviewDiff {
        let bounded = Data(bytes.prefix(byteLimit))
        var limited = capped || bounded.count != bytes.count
        var files: [ReviewDiffFile] = [], file: ReviewDiffFile?, hunk: ReviewHunk?
        var lineCount = 0, hunkCount = 0, headerCount = 0
        var old = 0, new = 0
        func finishHunk() {
            if let h = hunk {
                if old != h.oldStart + h.oldCount || new != h.newStart + h.newCount { file?.complete = false }
                file?.hunks.append(h)
            }
            hunk = nil
        }
        func finishFile() {
            finishHunk()
            if var value = file {
                value.id = ReviewIdentity.key([value.path.bytes])
                var seenHunks: [String: Int] = [:], seenLines: [String: Int] = [:]
                for i in value.hunks.indices {
                    let header = value.hunks[i].header.bytes
                    // Function suffix and context are stable when changed lines
                    // evolve; range numbers in @@ headers are deliberately absent.
                    let suffix = ChangesetParsers.text(header).components(separatedBy: "@@").dropFirst(2).joined(separator: "@@")
                    let contexts = value.hunks[i].lines.filter { $0.kind == .context }.map { $0.content.bytes }
                    let key = ReviewIdentity.key([Data(suffix.utf8)] + contexts)
                    let occurrence = seenHunks[key, default: 0]; seenHunks[key] = occurrence + 1
                    value.hunks[i].id = value.id + ":h:" + key + ":" + String(occurrence)
                    for j in value.hunks[i].lines.indices {
                        let line = value.hunks[i].lines[j]
                        let key = ReviewIdentity.key([Data(line.kind.rawValue.utf8), line.content.bytes])
                        let occurrence = seenLines[key, default: 0]; seenLines[key] = occurrence + 1
                        value.hunks[i].lines[j].id = value.id + ":l:" + key + ":" + String(occurrence)
                    }
                }
                files.append(value)
            }
            file = nil
        }
        var records = fields(bounded, separator: 10)
        if bounded.last == 10 { records.removeLast() }
        for line in records {
            if line.starts(with: Data("diff --git ".utf8)) {
                finishFile()
                if files.count >= 128 { limited = true; break }
                let names = Data(line.dropFirst(11))
                // Header is ambiguous for spaces; ---/+++ or rename metadata below
                // is authoritative. For mode/binary-only same-path changes find
                // the a/path b/path split whose two byte names agree.
                var oldName: ReviewBytes?, newName: ReviewBytes?
                if names.first == 34 {
                    let b = Array(names); var end = 1, escaped = false
                    while end < b.count { if b[end] == 34 && !escaped { break }; escaped = b[end] == 92 && !escaped; if b[end] != 92 { escaped = false }; end += 1 }
                    if end + 2 < b.count { oldName = patchPath(Data(b[0...end]), stripPrefix: true); newName = patchPath(Data(b[(end+2)...]), stripPrefix: true) }
                } else {
                    let b = Array(names)
                    if b.count >= 5 {
                        for i in 0..<(b.count - 2) where b[i] == 32 && b[i+1] == 98 && b[i+2] == 47 {
                            let a = Data(b[..<i]), n = Data(b[(i+1)...])
                            if Data(a.dropFirst(2)) == Data(n.dropFirst(2)) { oldName = patchPath(a, stripPrefix: true); newName = patchPath(n, stripPrefix: true); break }
                        }
                    }
                }
                file = ReviewDiffFile(id: "", oldPath: oldName, newPath: newName, headers: [ReviewBytes(line)], hunks: [], binary: false, complete: true)
                continue
            }
            guard file != nil else { continue }
            if line.starts(with: Data("@@ ".utf8)) {
                finishHunk()
                hunkCount += 1
                if hunkCount > 512 { limited = true; file?.complete = false; break }
                let parts = text(line).split(separator: " ", omittingEmptySubsequences: true)
                if parts.count >= 4, parts[0] == "@@", parts[3] == "@@", parts[1].first == "-", parts[2].first == "+",
                   let a = hunkRange(parts[1]), let b = hunkRange(parts[2]) {
                    old = a.0; new = b.0
                    hunk = ReviewHunk(id: "", header: ReviewBytes(line), oldStart: a.0, oldCount: a.1, newStart: b.0, newCount: b.1, lines: [])
                } else { file?.complete = false }
                continue
            }
            if line == Data("\\ No newline at end of file".utf8) {
                if let index = hunk?.lines.indices.last { hunk?.lines[index].hasNewline = false } else { file?.complete = false }
                continue
            }
            if hunk != nil {
                let kind: ReviewLineKind?
                switch line.first { case 32: kind = .context; case 43: kind = .addition; case 45: kind = .deletion; default: kind = nil }
                if let kind {
                    lineCount += 1
                    if lineCount > lineLimit { limited = true; file?.complete = false; break }
                    let oldLine = kind == .addition ? nil : old, newLine = kind == .deletion ? nil : new
                    hunk?.lines.append(ReviewDiffLine(id: "", kind: kind, oldLine: oldLine, newLine: newLine, content: ReviewBytes(Data(line.dropFirst())), hasNewline: true))
                    if oldLine != nil { if old < Int.max { old += 1 } else { file?.complete = false } }
                    if newLine != nil { if new < Int.max { new += 1 } else { file?.complete = false } }
                } else { file?.complete = false }
                continue
            }
            headerCount += 1
            if headerCount > 1024 { limited = true; file?.complete = false; break }
            file?.headers.append(ReviewBytes(line))
            if line.starts(with: Data("new file mode ".utf8)) { file?.oldPath = nil }
            if line.starts(with: Data("deleted file mode ".utf8)) { file?.newPath = nil }
            for (prefix, isOld, strip) in [("--- ", true, true), ("+++ ", false, true), ("rename from ", true, false), ("rename to ", false, false), ("copy from ", true, false), ("copy to ", false, false)] {
                if line.starts(with: Data(prefix.utf8)) {
                    let path = patchPath(Data(line.dropFirst(prefix.utf8.count)), stripPrefix: strip)
                    if isOld { file?.oldPath = path } else { file?.newPath = path }
                }
            }
            if line.starts(with: Data("Binary files ".utf8)) || line == Data("GIT binary patch".utf8) { file?.binary = true }
        }
        finishFile()
        if limited, !files.isEmpty { files[files.count - 1].complete = false }
        for i in files.indices where files[i].oldPath == nil && files[i].newPath == nil { files[i].complete = false }
        return ReviewDiff(files: files, complete: !limited && (bytes.isEmpty || !files.isEmpty) && files.allSatisfy(\.complete), capped: limited)
    }
    /// Producer lookahead remains accepted for existing callers. Resumption
    /// uses line offsets, so no next-hunk search or previous rows are needed.
    public static func diffPage(_ output: ReviewCheckedDiff, file metadata: ReviewDiffFile? = nil,
        firstHunkIndex: Int = 0, continuation: ReviewHunkContinuation? = nil) throws -> ReviewDiffPage {
        try diffPage(output.patch, capped: output.patchCapped, offset: output.offset, file: metadata,
            firstHunkIndex: firstHunkIndex, nextHunkOffset: output.nextHunkOffset, lookaheadComplete: true,
            continuation: continuation, prefixChecksum: output.prefixChecksum)
    }
    /// Positional IDs (:ph:<hunk>, :pl:<hunk>:<line>) match an uncapped
    /// diffPage parse byte for byte after segments are assembled. Prefer hunk
    /// boundaries when a page already contains a hunk; split the first oversized
    /// hunk at a line boundary. CR bytes and no-newline flags are preserved.
    /// maximumLines is a local row budget; ABI callers are limited to 512.
    public static func diffPage(_ bytes: Data, capped: Bool = false, offset: Int = 0,
        file metadata: ReviewDiffFile? = nil, firstHunkIndex: Int = 0,
        nextHunkOffset: Int? = nil, lookaheadComplete: Bool = false, maximumLines: Int = 512,
        continuation: ReviewHunkContinuation? = nil) throws -> ReviewDiffPage {
        try diffPage(bytes, capped: capped, offset: offset, file: metadata, firstHunkIndex: firstHunkIndex,
            nextHunkOffset: nextHunkOffset, lookaheadComplete: lookaheadComplete, maximumLines: maximumLines,
            continuation: continuation, prefixChecksum: nil)
    }
    /// For host pages, pass the captured checksum even on the first page (1).
    /// Resumed metadata binds every boundary, including boundaries between hunks.
    /// Missing/mismatched evidence yields .changed; malformed patches yield a
    /// per-file .malformedOutput without throwing away a containing snapshot.
    public static func diffPage(_ bytes: Data, capped: Bool = false, offset: Int = 0,
        file metadata: ReviewDiffFile? = nil, firstHunkIndex: Int = 0,
        nextHunkOffset: Int? = nil, lookaheadComplete: Bool = false, maximumLines: Int = 512,
        continuation: ReviewHunkContinuation? = nil, prefixChecksum: UInt32?) throws -> ReviewDiffPage {
        func failed(_ failure: ReviewDiffPageFailure) -> ReviewDiffPage {
            var file = metadata ?? ReviewDiffFile(id: "", oldPath: nil, newPath: nil, headers: [], hunks: [], binary: false, complete: false)
            file.hunks = []; file.complete = false; file.nextPrefixChecksum = nil
            return ReviewDiffPage(file: file, nextOffset: nil, nextHunkIndex: firstHunkIndex,
                incompleteHunk: false, requiresLargerWindow: false, failure: failure)
        }
        for expected in [metadata?.nextPrefixChecksum, continuation?.prefixChecksum].compactMap({ $0 }) {
            if prefixChecksum != expected { return failed(.changed) }
        }
        do {
            var page = try parseDiffPage(bytes, capped: capped, offset: offset, file: metadata,
                firstHunkIndex: firstHunkIndex, nextHunkOffset: nextHunkOffset, lookaheadComplete: lookaheadComplete,
                maximumLines: maximumLines, continuation: continuation)
            if let next = page.nextOffset, let state = prefixChecksum {
                let checksum = prefixChecksumValue(Data(bytes.prefix(next-offset)), startingAt: state)
                page.file.nextPrefixChecksum = checksum; page.continuation?.prefixChecksum = checksum
            } else { page.file.nextPrefixChecksum = nil }
            return page
        } catch ChangesetError.malformedOutput { return failed(.malformedOutput) }
    }
    /// Rolling Adler-32; identical integer arithmetic to the POSIX awk capture.
    public static func prefixChecksumValue(_ bytes: Data, startingAt state: UInt32 = 1) -> UInt32 {
        var a = state & 65535, b = state >> 16
        for byte in bytes { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        return b * 65536 + a
    }
    private static func parseDiffPage(_ bytes: Data, capped: Bool, offset: Int,
        file metadata: ReviewDiffFile?, firstHunkIndex: Int, nextHunkOffset: Int?, lookaheadComplete: Bool,
        maximumLines: Int, continuation: ReviewHunkContinuation?) throws -> ReviewDiffPage {
        guard offset >= 0, offset <= 1_000_000_000, firstHunkIndex >= 0, firstHunkIndex <= 1_000_000_000,
              maximumLines > 0, bytes.count <= 1_000_000_000-offset,
              nextHunkOffset.map({ $0 >= offset+bytes.count && $0 <= 1_000_000_000 }) ?? true,
              metadata == nil ? offset == 0 && firstHunkIndex == 0 && continuation == nil : metadata!.hunks.isEmpty else { throw ChangesetError.invalidArgument }
        if metadata == nil && bytes.isEmpty && !capped {
            let file = ReviewDiffFile(id: "", oldPath: nil, newPath: nil, headers: [], hunks: [], binary: false, complete: true)
            return ReviewDiffPage(file: file, nextOffset: nil, nextHunkIndex: 0,
                incompleteHunk: false, requiresLargerWindow: false)
        }
        let raw = Array(bytes)
        // Keep byte locations even for incomplete records. A capped final
        // record is never consumed; its exact bytes are fetched again.
        var records: [(start: Int, end: Int, line: Data)] = [], cursor = 0
        while cursor < raw.count {
            let end = raw[cursor...].firstIndex(of: 10) ?? raw.count
            if end == raw.count && capped { break }
            records.append((cursor, min(raw.count, end+1), Data(raw[cursor..<end])))
            cursor = min(raw.count, end+1)
        }
        let headerEnd = records.indices.first { records[$0].line.starts(with: Data("@@ ".utf8)) || ($0 > 0 && records[$0].line.starts(with: Data("diff --git ".utf8))) }
        var file: ReviewDiffFile
        var record = 0
        if let metadata {
            guard !metadata.path.bytes.isEmpty,
                  metadata.headers.first?.bytes.starts(with: Data("diff --git ".utf8)) == true else { throw ChangesetError.malformedOutput }
            file = metadata
            if continuation == nil && !raw.isEmpty && !raw.starts(with: Array("@@ ".utf8)) && !raw.starts(with: Array("diff --git ".utf8)) { throw ChangesetError.malformedOutput }
        } else {
            let end = headerEnd.map { records[$0].start } ?? cursor
            let header = Data(raw.prefix(end))
            guard let parsed = parseDiff(header, capped: false, byteLimit: header.count, lineLimit: maximumLines).files.first,
                  !parsed.path.bytes.isEmpty else { throw ChangesetError.malformedOutput }
            file = parsed; record = headerEnd ?? records.count
        }
        file.hunks = []; file.complete = false
        if metadata == nil && headerEnd == nil && capped {
            return ReviewDiffPage(file: file, nextOffset: offset, nextHunkIndex: firstHunkIndex,
                incompleteHunk: false, requiresLargerWindow: true)
        }
        var hunkIndex = firstHunkIndex, rows = 0, next: Int?, token: ReviewHunkContinuation?
        var incomplete = false, larger = false, resume = continuation
        let marker = Data("\\ No newline at end of file".utf8)
        func ranges(_ header: ReviewBytes) throws -> (Int, Int, Int, Int) {
            let parts = text(header.bytes).split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 4, parts[0] == "@@", parts[3] == "@@", parts[1].first == "-", parts[2].first == "+",
                  let a = hunkRange(parts[1]), let b = hunkRange(parts[2]) else { throw ChangesetError.malformedOutput }
            return (a.0, a.1, b.0, b.1)
        }
        while record < records.count || resume != nil {
            // Git represents a type change as delete/create sections for the
            // same path. Retain the first section's identity and number hunks
            // across both sections, including a retry at a split header.
            if resume == nil && record < records.count && records[record].line.starts(with: Data("diff --git ".utf8)) {
                let end = records[(record+1)...].firstIndex {
                    $0.line.starts(with: Data("@@ ".utf8)) || $0.line.starts(with: Data("diff --git ".utf8))
                } ?? records.count
                if end == records.count && capped {
                    next = offset+records[record].start; larger = next == offset; break
                }
                let header = Data(raw[records[record].start..<(end < records.count ? records[end].start : cursor)])
                guard file.newPath == nil,
                      file.headers.contains(where: { $0.bytes.starts(with: Data("deleted file mode ".utf8)) }),
                      let created = parseDiff(header, capped: false, byteLimit: header.count, lineLimit: maximumLines).files.first,
                      created.headers.first == file.headers.first, created.oldPath == nil, created.newPath == file.path,
                      created.headers.contains(where: { $0.bytes.starts(with: Data("new file mode ".utf8)) }) else { throw ChangesetError.malformedOutput }
                file.newPath = created.newPath; file.headers += created.headers; file.binary = file.binary || created.binary
                record = end
                continue
            }
            let boundary = record < records.count ? records[record].start : cursor
            let h: ReviewBytes
            var old: Int, new: Int, lineIndex: Int
            if let state = resume {
                guard state.offset == offset, state.hunkIndex == firstHunkIndex,
                      state.lineIndex > 0, state.lineIndex <= 1_000_000_000 else { throw ChangesetError.invalidArgument }
                h = state.header; old = state.oldLine; new = state.newLine; lineIndex = state.lineIndex
            } else {
                guard records[record].line.starts(with: Data("@@ ".utf8)) else { throw ChangesetError.malformedOutput }
                h = ReviewBytes(records[record].line)
                let r = try ranges(h); old = r.0; new = r.2; lineIndex = 0
                // Keep complete smaller hunks together. The first hunk may use
                // the whole row window, including a continuation segment.
                let end = records[(record+1)...].firstIndex { $0.line.starts(with: Data("@@ ".utf8)) || $0.line.starts(with: Data("diff --git ".utf8)) } ?? records.count
                let count = records[(record+1)..<end].filter { $0.line != marker }.count
                if !file.hunks.isEmpty && (count > maximumLines-rows || (end == records.count && capped)) {
                    next = offset+boundary; break
                }
                record += 1
            }
            let r = try ranges(h), oldEnd = r.0+r.1, newEnd = r.2+r.3
            guard r.1 <= 1_000_000_000, r.3 <= 1_000_000_000,
                  old >= r.0, old <= oldEnd, new >= r.2, new <= newEnd,
                  lineIndex <= r.1+r.3 else { throw ChangesetError.invalidArgument }
            var segment = ReviewHunk(id: file.id+":ph:"+String(hunkIndex), header: h,
                oldStart: r.0, oldCount: r.1, newStart: r.2, newCount: r.3, lines: [])
            resume = nil
            var stopped = false
            while record < records.count {
                let entry = records[record], line = entry.line
                if line.starts(with: Data("@@ ".utf8)) || line.starts(with: Data("diff --git ".utf8)) { break }
                let kind: ReviewLineKind
                switch line.first { case 32: kind = .context; case 43: kind = .addition; case 45: kind = .deletion
                default: throw ChangesetError.malformedOutput }
                // Defer the final line until we can see whether it carries a
                // no-newline marker. This avoids patching a previous page's row.
                if rows >= maximumLines || (capped && record+1 == records.count && (cursor == raw.count || raw[cursor] == 0x5C)) {
                    next = offset+entry.start; stopped = true; break
                }
                guard (kind == .addition || old < oldEnd), (kind == .deletion || new < newEnd) else { throw ChangesetError.malformedOutput }
                let noNewline = record+1 < records.count && records[record+1].line == marker
                segment.lines.append(ReviewDiffLine(id: file.id+":pl:"+String(hunkIndex)+":"+String(lineIndex), kind: kind,
                    oldLine: kind == .addition ? nil : old, newLine: kind == .deletion ? nil : new,
                    content: ReviewBytes(Data(line.dropFirst())), hasNewline: !noNewline))
                if kind != .addition { old += 1 }; if kind != .deletion { new += 1 }
                lineIndex += 1; rows += 1; record += noNewline ? 2 : 1
            }
            let complete = old == oldEnd && new == newEnd
            if !segment.lines.isEmpty || complete { file.hunks.append(segment) }
            if stopped || (record == records.count && capped) {
                next = next ?? offset+cursor
                if !complete {
                    // Zero-row pages retry the hunk header unless resuming.
                    if lineIndex == 0 { next = offset+boundary }
                    else { token = ReviewHunkContinuation(offset: next!, hunkIndex: hunkIndex, header: h,
                        oldLine: old, newLine: new, lineIndex: lineIndex) }
                } else { hunkIndex += 1 }
                larger = file.hunks.isEmpty && next == offset
                break
            }
            if !complete { incomplete = true }
            hunkIndex += 1
        }
        if next == nil && capped { next = offset+cursor; larger = next == offset }
        file.complete = next == nil && !incomplete && !larger
        return ReviewDiffPage(file: file, nextOffset: next, nextHunkIndex: hunkIndex,
            incompleteHunk: incomplete, requiresLargerWindow: larger, continuation: token,
            continuesHunk: continuation != nil && !file.hunks.isEmpty)
    }

}
