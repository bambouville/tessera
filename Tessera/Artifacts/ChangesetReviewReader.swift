import Foundation
import CryptoKit
@preconcurrency import NIOSSH
import TesseraArtifactsCore

/// Structured entry evidence; never use localized exception text as a diagnostic reason.
struct ChangesetEntryFailure: LocalizedError {
    var reason: String
    var stderr = Data()
    var errorDescription: String? { ChangesetReadError.incomplete.errorDescription }
}

enum ChangesetReadError: LocalizedError {
    case incomplete, changed, remote(String), removed
    /// Git missing or too old, or the per-command deadline. The model words it
    /// with the host's name (`message(host:)`); the core classifies it.
    case host(ReviewHostProblem, version: String?)
    var errorDescription: String? { message(host: nil) }
    func message(host: String?) -> String {
        switch self {
        case .incomplete: return String(localized: "This read is incomplete; retry to see the rest")
        case .changed: return String(localized: "Files changed while reading; trying again")
        case .remote(let detail): return String(localized: "Could not read changes") + "\n" + detail
        case .removed: return String(localized: "This working tree was removed")
        case let .host(problem, version): return Self.message(problem, host: host, version: version)
        }
    }
    static func message(_ problem: ReviewHostProblem, host: String?, version: String?) -> String {
        let name = host.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "this host")
        switch problem {
        case .gitMissing: return String(localized: "Git isn't installed on \(name), or isn't on the PATH for non-interactive SSH")
        case .gitTooOld:
            if let version { return String(localized: "Change review needs Git 2.36 or later on \(name) (installed version \(version))") }
            return String(localized: "Change review needs Git 2.36 or later on \(name)")
        case .timedOut: return String(localized: "Reading changes timed out on \(name)")
        }
    }
    /// The words a change-set view shows for any read failure; never a raw core error.
    static func display(_ error: Error, host: String?) -> String {
        if let error = error as? ChangesetReadError { return error.message(host: host) }
        if error is ChangesetError { return ChangesetReadError.remote(String(localized: "The host's answer could not be read; retry")).message(host: host) }
        return error.localizedDescription
    }
}

/// The agent's terminal did not take the review pointer; the review file is
/// already written on the host.
struct ChangesetSendRefusal: LocalizedError {
    var reason: Error
    var path: String
    var errorDescription: String? {
        DocumentReviewError.message(for: reason) + "\n" + String(localized: "Review file: \(path)")
    }
}

struct ChangesetDisplayRow: Identifiable, Equatable, Sendable {
    var id: String
    var header: String?
    var old: ReviewDiffLine?
    var new: ReviewDiffLine?
    var unchanged = false
    var gapCount = 0
}

struct ChangesetLoadedFile: Sendable {
    var revision = UUID()
    /// How much of the diff is loaded, in diff lines. Merges compare pages
    /// with this, not with `changes`: a changes-only copy adds a row per gap
    /// between hunks and a full-file copy adds none, so a full file always
    /// looked like fewer pages and was thrown away (peer D-22).
    var loadedDiffLines: Int {
        #if DEBUG
        if Self.legacyMerge { return changes.count }
        #endif
        return diff.hunks.reduce(0) { $0 + $1.lines.count }
    }
    #if DEBUG
    /// The merge before the D-22 fix, so its tests can show what they guard.
    static let legacyMerge = ProcessInfo.processInfo.environment["TESSERA_CHANGESET_LEGACY_FULL_FILE"] == "1"
    #endif
    var nextOffset: Int? = nil
    var nextHunkIndex = 0
    var continuation: ReviewHunkContinuation? = nil
    // The open split change run survives page boundaries.
    private var splitRunStart = 0
    private var splitOldCount = 0
    private var splitNewCount = 0
    var stopped = false
    var contentsAttempted = false
    enum StopReason: Equatable, Sendable { case pageLimit, unsupportedEvidence, retainedByteLimit, malformedOutput }
    var stopReason: StopReason? = nil
    var showsStoppedRow: Bool { !complete && nextOffset == nil }

    // Conservative payload accounting: count each retained representation even
    // where Swift currently shares its storage. Include room for both row caches.
    private var retainedByteEstimate: Int? = nil
    var retainedBytes: Int { retainedByteEstimate ?? measureRetainedBytes }
    private var measureRetainedBytes: Int {
        func line(_ value: ReviewDiffLine?) -> Int {
            guard let value else { return 0 }
            return 96 + value.id.utf8.count + value.content.bytes.count
        }
        func rows(_ values: [ChangesetDisplayRow]) -> Int {
            values.reduce(0) { $0 + 96 + $1.id.utf8.count + ($1.header?.utf8.count ?? 0) + line($1.old) + line($1.new) }
        }
        let patch = diff.hunks.reduce(0) { total, hunk in
            total + 128 + hunk.id.utf8.count + hunk.header.bytes.count + hunk.lines.reduce(0) { $0 + line($1) }
        }
        let displays = rows(changes) + rows(split) + rows(full ?? []) + rows(fullSplit ?? [])
        let metadataBytes = 512 + diff.path.bytes.count + (diff.oldPath?.bytes.count ?? 0) + (diff.newPath?.bytes.count ?? 0)
        let headerBytes = diff.headers.reduce(0) { $0 + 32 + $1.bytes.count }
        let contentBytes = (oldContent?.count ?? 0) + (newContent?.count ?? 0)
        let oldBytes = oldLines.reduce(0) { $0 + 32 + $1.bytes.count }
        let newBytes = newLines.reduce(0) { $0 + 32 + $1.bytes.count }
        let targetBytes = targets.reduce(0) { $0 + 96 + $1.fileID.utf8.count + ($1.hunkID?.utf8.count ?? 0) + ($1.lineID?.utf8.count ?? 0) }
        func indexBytes(_ index: [String: Int]) -> Int {
            index.keys.reduce(0) { $0 + 96 + $1.utf8.count }
        }
        let nativeIndices = [changesIndex, splitIndex, fullIndex, fullSplitIndex].reduce(0) { $0 + indexBytes($1) }
        // Changes-only publication shares the immutable native maps. Full-file
        // decoration builds two additional maps, including collapsed gap IDs.
        let decoratedIndices = full == nil ? 0 : indexBytes(fullIndex) + indexBytes(fullSplitIndex) + (diff.hunks.count + 1) * 320
        return metadataBytes + headerBytes + patch + displays * 2 + contentBytes + oldBytes + newBytes + targetBytes + nativeIndices + decoratedIndices
    }

    mutating func cacheRetainedBytes() { retainedByteEstimate = measureRetainedBytes }

    func stopping(_ reason: StopReason) -> Self {
        var result = self
        result.revision = UUID(); result.stopped = true; result.complete = false
        result.nextOffset = nil; result.continuation = nil; result.stopReason = reason
        return result
    }
    var diff: ReviewDiffFile { didSet { retainedByteEstimate = nil } }
    var targets: [ReviewChangeTarget] { didSet { retainedByteEstimate = nil } }
    var changes: [ChangesetDisplayRow] { didSet { retainedByteEstimate = nil } }
    var split: [ChangesetDisplayRow] { didSet { retainedByteEstimate = nil } }
    var full: [ChangesetDisplayRow]? { didSet { retainedByteEstimate = nil } }
    var fullSplit: [ChangesetDisplayRow]? { didSet { retainedByteEstimate = nil } }
    var oldContent: Data? { didSet { retainedByteEstimate = nil } }
    var newContent: Data? { didSet { retainedByteEstimate = nil } }
    var complete: Bool
    var oversized: Bool
    var oldLines: [ReviewBytes] { didSet { retainedByteEstimate = nil } }
    var newLines: [ReviewBytes] { didSet { retainedByteEstimate = nil } }
    // Built with the rows on the reader executor, and copied with their revision.
    // The UI must never index a 40k-row file during a scroll notification.
    private(set) var changesIndex: [String: Int] = [:]
    private(set) var splitIndex: [String: Int] = [:]
    private(set) var fullIndex: [String: Int] = [:]
    private(set) var fullSplitIndex: [String: Int] = [:]

    func row(id: String, split: Bool, fullFile: Bool) -> ChangesetDisplayRow? {
        let rows = fullFile ? ((split ? fullSplit : full) ?? (split ? self.split : changes)) : (split ? self.split : changes)
        let index = fullFile && (split ? fullSplit : full) != nil
            ? (split ? fullSplitIndex : fullIndex) : (split ? splitIndex : changesIndex)
        return index[id].map { rows[$0] }
    }

    static func make(_ diff: ReviewDiffFile, old: Data?, new: Data?, oversized: Bool = false) -> Self {
        // The shared presentation stream is deliberately ABI-bounded. Native
        // pages retain every loaded row, with a separate 200k viewer budget.
        var changes = diff.hunks.flatMap { hunk in
            [ChangesetDisplayRow(id: hunk.id, header: hunk.header.text)] + hunk.lines.map {
                ChangesetDisplayRow(id: $0.id, old: $0.kind == .addition ? nil : $0,
                    new: $0.kind == .deletion ? nil : $0)
            }
        }
        var fullResult: ReviewLineStream?, fullFailure: String?
        if let old, let new {
            do { fullResult = try ChangesetPresentation.fullFile(diff, old: old, new: new) }
            catch { fullFailure = DiagnosticLogStore.caseName(of: error) }
        }
        var full = fullResult.flatMap { $0.complete && !$0.capped ? $0 : nil }
        if old != nil, new != nil, full == nil {
            // Fetched contents that still give no full file (peer D-22 r5:
            // "the full file is unavailable" on a cold open). No paths.
            DiagnosticLogStore.appendApp("changeset full-file unavailable diffComplete=\(diff.complete) binary=\(diff.binary) reason=\(fullFailure ?? (fullResult?.capped == true ? "capped" : "incomplete"))")
        }
        var lineIDs: [String: String] = [:]
        for hunk in diff.hunks {
            for line in hunk.lines { lineIDs["\(line.kind.rawValue):\(line.oldLine ?? -1):\(line.newLine ?? -1)"] = line.id }
        }
        if full != nil {
            for index in full!.rows.indices {
                if let line = full!.rows[index].line,
                   let id = lineIDs["\(line.kind.rawValue):\(line.oldLine ?? -1):\(line.newLine ?? -1)"] {
                    full!.rows[index].line?.id = id
                }
            }
        }
        func unified(_ stream: ReviewLineStream) -> [ChangesetDisplayRow] {
            stream.rows.enumerated().map { i, row in
                .init(id: row.line?.id ?? (row.hunkID ?? "header-\(i)"), header: row.header?.text,
                      old: row.line?.kind == .addition ? nil : row.line,
                      new: row.line?.kind == .deletion ? nil : row.line,
                      unchanged: row.hunkID == nil && row.line?.kind == .context)
            }
        }
        var pairs: [String: [ChangesetDisplayRow]] = [:]
        for hunk in diff.hunks {
            pairs[hunk.id] = [.init(id: hunk.id, header: hunk.header.text)] +
                pairedRows(hunk).map {
                    .init(id: "split:" + ($0.old?.id ?? $0.new!.id), old: $0.old, new: $0.new)
                }
        }
        var fullPairs: [ChangesetDisplayRow] = []
        var seen = Set<String>()
        for row in full?.rows ?? [] {
            if let hunk = row.hunkID {
                if seen.insert(hunk).inserted { fullPairs += pairs[hunk] ?? [] }
            } else if let line = row.line {
                fullPairs.append(.init(id: line.id, old: line, new: line, unchanged: true))
            }
        }
        var split = diff.hunks.flatMap { pairs[$0.id] ?? [] }
        if full == nil {
            func withGaps(_ rows: [ChangesetDisplayRow]) -> [ChangesetDisplayRow] {
                var gaps: [String: ChangesetDisplayRow] = [:], old = 1, new = 1
                for hunk in diff.hunks {
                    let count = max(0, min((hunk.oldCount == 0 ? hunk.oldStart + 1 : hunk.oldStart) - old,
                        (hunk.newCount == 0 ? hunk.newStart + 1 : hunk.newStart) - new))
                    if count > 0 { gaps[hunk.id] = .init(id: "gap:\(diff.id):\(old):\(new)", unchanged: true, gapCount: count) }
                    old = hunk.oldStart + hunk.oldCount; new = hunk.newStart + hunk.newCount
                }
                return rows.flatMap { row in gaps[row.id].map { [$0, row] } ?? [row] }
            }
            changes = withGaps(changes); split = withGaps(split)
        }
        var result = Self(diff: diff, targets: targets(diff), changes: changes, split: split,
                     full: full.map(unified), fullSplit: full == nil ? nil : fullPairs,
                     oldContent: old, newContent: new, complete: diff.complete, oversized: oversized,
                     oldLines: old.map { ChangesetPresentation.contentLines($0).map { ReviewBytes($0.bytes) } } ?? [],
                     newLines: new.map { ChangesetPresentation.contentLines($0).map { ReviewBytes($0.bytes) } } ?? [])
        // Charge the rows once during off-main materialization. Publication
        // and reader-wide admission then inspect a constant-time cached value.
        let tail = (diff.hunks.last?.lines ?? []).reversed().prefix { $0.kind != .context }
        result.splitOldCount = tail.filter { $0.kind == .deletion }.count
        result.splitNewCount = tail.filter { $0.kind == .addition }.count
        result.splitRunStart = result.split.count - max(result.splitOldCount, result.splitNewCount)
        result.changesIndex = ChangesetRowCache.index(result.changes)
        result.splitIndex = ChangesetRowCache.index(result.split)
        result.fullIndex = ChangesetRowCache.index(result.full ?? [])
        result.fullSplitIndex = ChangesetRowCache.index(result.fullSplit ?? [])
        result.retainedByteEstimate = result.measureRetainedBytes
        return result
    }
    /// Append only new rows. A continued hunk keeps its header, line IDs and
    /// split pairing state; additions can fill pending deletion cells in place.
    func appending(_ page: ReviewDiffFile, continuesHunk: Bool) throws -> Self {
        var result = self
        result.revision = UUID()
        for (index, hunk) in page.hunks.enumerated() {
            let continued = index == 0 && continuesHunk
            if continued {
                guard let last = result.diff.hunks.last, last.id == hunk.id,
                      last.header == hunk.header else { throw ChangesetReadError.changed }
                result.diff.hunks[result.diff.hunks.count - 1].lines += hunk.lines
            } else {
                let previous = result.diff.hunks.last
                let old = previous.map { $0.oldStart + $0.oldCount } ?? 1
                let new = previous.map { $0.newStart + $0.newCount } ?? 1
                let count = max(0, min((hunk.oldCount == 0 ? hunk.oldStart + 1 : hunk.oldStart) - old,
                    (hunk.newCount == 0 ? hunk.newStart + 1 : hunk.newStart) - new))
                if count > 0 {
                    let gap = ChangesetDisplayRow(id: "gap:\(diff.id):\(old):\(new)", unchanged: true, gapCount: count)
                    result.changes.append(gap); result.split.append(gap)
                }
                let header = ChangesetDisplayRow(id: hunk.id, header: hunk.header.text)
                result.changes.append(header); result.split.append(header)
                result.splitRunStart = result.split.count
                result.splitOldCount = 0; result.splitNewCount = 0
                result.diff.hunks.append(hunk)
            }
            var inChange = continued && diff.hunks.last?.lines.last.map { $0.kind != .context } == true
            for line in hunk.lines {
                let row = ChangesetDisplayRow(id: line.id, old: line.kind == .addition ? nil : line,
                    new: line.kind == .deletion ? nil : line)
                result.changes.append(row)
                if line.kind == .context {
                    var paired = row; paired.id = "split:" + row.id
                    result.split.append(paired)
                    result.splitRunStart = result.split.count
                    result.splitOldCount = 0; result.splitNewCount = 0
                    inChange = false
                } else {
                    let deletion = line.kind == .deletion
                    let own = deletion ? result.splitOldCount : result.splitNewCount
                    let other = deletion ? result.splitNewCount : result.splitOldCount
                    if own < other {
                        let i = result.splitRunStart + own
                        if deletion { result.split[i].old = line } else { result.split[i].new = line }
                    } else { var paired = row; paired.id = "split:" + row.id; result.split.append(paired) }
                    if deletion { result.splitOldCount += 1 } else { result.splitNewCount += 1 }
                    if !inChange, var target = result.targets.first {
                        if result.targets.count == 1 && target.lineID == nil { result.targets.removeAll() }
                        target.hunkID = hunk.id; target.lineID = line.id; target.changeIndex = result.targets.count
                        result.targets.append(target)
                    }
                    inChange = true
                }
            }
        }
        result.diff.nextPrefixChecksum = page.nextPrefixChecksum
        result.diff.complete = page.complete; result.complete = page.complete
        // Full-file contents, when available, use the existing bounded builder.
        if oldContent != nil && newContent != nil {
            return Self.make(result.diff, old: oldContent, new: newContent)
        }
        // Existing split cells may acquire their other side but keep their ID.
        // Only appended rows need new entries; retain the accepted prefix map.
        for i in changes.count..<result.changes.count { result.changesIndex[result.changes[i].id] = i }
        for i in split.count..<result.split.count { result.splitIndex[result.split[i].id] = i }
        result.retainedByteEstimate = result.measureRetainedBytes
        return result
    }

    private static func pairedRows(_ hunk: ReviewHunk) -> [(old: ReviewDiffLine?, new: ReviewDiffLine?)] {
        var result: [(old: ReviewDiffLine?, new: ReviewDiffLine?)] = [], index = 0
        while index < hunk.lines.count {
            let line = hunk.lines[index]
            if line.kind == .context { result.append((line, line)); index += 1; continue }
            var old: [ReviewDiffLine] = [], new: [ReviewDiffLine] = []
            while index < hunk.lines.count, hunk.lines[index].kind != .context {
                let line = hunk.lines[index]
                if line.kind == .deletion { old.append(line) } else { new.append(line) }
                index += 1
            }
            for i in 0..<max(old.count, new.count) {
                result.append((i < old.count ? old[i] : nil, i < new.count ? new[i] : nil))
            }
        }
        return result
    }
    private static func targets(_ diff: ReviewDiffFile) -> [ReviewChangeTarget] {
        guard let template = ChangesetPresentation.changeIndex([diff]).first else { return [] }
        var targets: [ReviewChangeTarget] = []
        for hunk in diff.hunks {
            var inChange = false
            for line in hunk.lines {
                if line.kind == .context { inChange = false; continue }
                if !inChange {
                    var target = template
                    target.hunkID = hunk.id; target.lineID = line.id; target.changeIndex = targets.count
                    targets.append(target)
                }
                inChange = true
            }
        }
        return targets.isEmpty ? [template] : targets
    }

}

struct ChangesetProbe: Sendable {
    /// Status entries past ChangesetCommands.maximumListedEntries (not listed).
    var omittedFiles = 0
    /// The most pages a status or numstat list needed (polls back off more).
    var listPages = 1
    var hashes: [ReviewBytes: Data] = [:]
    var repository: ReviewRepository
    var worktrees: [ReviewWorktree]
    var status: ChangesetStatus?
    var stats: [ChangesetNumstat]
    var list: ReviewFileList
    var fingerprint: ReviewFingerprint
    var branches: [ReviewBranch]
    var defaultBranch: String?
    var compareBase: String?
    var compareTip: String?
    var commitCount: String?
}

struct ChangesetReadResult: Sendable {
    var probe: ChangesetProbe
    var files: [ReviewBytes: ChangesetLoadedFile] { didSet { cachedRetainedBytes = nil } }
    var refresh: ReviewRefreshState
    var emptyPaths: Set<ReviewBytes> = []
    var unchanged = false
    var cachedRetainedBytes: Int?
    var retainedBytes: Int { cachedRetainedBytes ?? files.values.reduce(0) { $0 + $1.retainedBytes } }

    mutating func store(_ file: ChangesetLoadedFile?, path: ReviewBytes) {
        var bytes = retainedBytes
        if let file {
            ChangesetReviewReader.store(file, path: path, in: &files, retainedBytes: &bytes)
            emptyPaths.remove(path)
        } else {
            bytes -= files.removeValue(forKey: path)?.retainedBytes ?? 0
            emptyPaths.insert(path)
        }
        cachedRetainedBytes = bytes
    }
}

struct ChangesetCheckedLoad: Sendable {
    var request: ReviewCommandRequest
    var evidence: ReviewCheckedDiff
    var file: ChangesetLoadedFile?
    var old: Data?
    var new: Data?
}

/// Actor isolation keeps Git parsing, pairing, fingerprinting and full-file
/// validation away from the UI executor. Transport alone hops to the session.
actor ChangesetReviewReader {
    private let entryEvidence: Bool
    private var entryStderr: [String: Data] = [:]
    func entryParse<T>(_ operation: String, _ parse: () throws -> T) throws -> T {
        do { return try parse() }
        catch {
            if entryEvidence { throw ChangesetEntryFailure(reason: "decode", stderr: entryStderr[operation] ?? Data()) }
            throw error
        }
    }
    let execute: ChangesetExecute
    private var activeCommands = 0
    private var activeBackgroundCommands = 0
    private var acceptedProbe: ChangesetProbe?
    private var discovery: ChangesetProbe?
    private var commandWaiters: [(id: UUID, priority: Bool, continuation: CheckedContinuation<Void, Error>)] = []
    #if DEBUG
    var queuedCommandCount: Int { commandWaiters.count }
    #endif
    private var probeConcurrency: Int
    init(execute: @escaping ChangesetExecute, probeConcurrency: Int = 3, entryEvidence: Bool = false) {
        self.entryEvidence = entryEvidence
        self.execute = execute
        self.probeConcurrency = min(3, max(1, probeConcurrency))
    }

    // Every path (poll, prefetch, checked open, contents and entry discovery)
    // shares admission. Interactive requests jump queued background commands.
    private func canAdmit(priority: Bool) -> Bool {
        activeCommands < probeConcurrency && (priority || activeBackgroundCommands < max(1, probeConcurrency - 1))
    }
    private func acquire(priority: Bool) async throws {
        try Task.checkCancellation()
        if canAdmit(priority: priority) {
            activeCommands += 1
            if !priority { activeBackgroundCommands += 1 }
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    // Cancellation can precede registration while its actor hop
                    // is still queued. Never leave that continuation suspended.
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { commandWaiters.append((id, priority, continuation)) }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }
        // release() transferred a slot before resuming us. If cancellation
        // raced that transfer, return it here; cancelWaiter no longer owns it.
        if Task.isCancelled { release(priority: priority); throw CancellationError() }
    }
    private func cancelWaiter(_ id: UUID) {
        guard let index = commandWaiters.firstIndex(where: { $0.id == id }) else { return }
        commandWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    private func release(priority: Bool) {
        activeCommands -= 1
        if !priority { activeBackgroundCommands -= 1 }
        while let index = commandWaiters.firstIndex(where: { $0.priority && canAdmit(priority: true) }) ??
            commandWaiters.firstIndex(where: { canAdmit(priority: $0.priority) }) {
            let waiter = commandWaiters.remove(at: index)
            activeCommands += 1
            if !waiter.priority { activeBackgroundCommands += 1 }
            waiter.continuation.resume()
        }
    }
    /// The app chunks fingerprint and untracked-count batches up to
    /// batchLimit (the ABI keeps maximumPaths for Android's reader).
    static func build(_ request: ReviewCommandRequest) throws -> ReviewHostCommand {
        try ChangesetCommands.build(request, batchPaths: ChangesetCommands.batchLimit(request.operation))
    }
    private func executeRequest(_ request: ReviewCommandRequest, priority: Bool = false) async throws -> ChangesetExecOutput {
        let built = try Self.build(request)
        func run(retry: Bool) async throws -> ChangesetExecOutput {
            try await acquire(priority: priority)
            defer { release(priority: priority) }
            do { return try await execute(built.shell, built.maximumWireBytes) }
            catch let error as NIOSSHError where retry && error.type == .channelSetupRejected {
                // OpenSSH can report MaxSessions as an administrative
                // refusal. Drain existing children before retrying this read.
                probeConcurrency = 1
                throw error
            }
        }
        let retry = probeConcurrency > 1
        do { return try await run(retry: retry) }
        catch let error as NIOSSHError where retry && error.type == .channelSetupRejected {
            return try await run(retry: false)
        }
    }
    func command(_ request: ReviewCommandRequest, allowCapped: Bool = false, priority: Bool = false) async throws -> ReviewCommandOutput {
        let built = try Self.build(request)
        let raw = try await executeRequest(request, priority: priority)
        if entryEvidence { entryStderr[request.operation] = raw.stderr }
        if entryEvidence && raw.exitCode != 0 { throw ChangesetEntryFailure(reason: "exit-\(raw.exitCode)", stderr: raw.stderr) }
        let result: ReviewCommandOutput
        do { result = try ChangesetCommands.decodeOutput(raw.stdout, maximumBytes: built.maximumBytes) }
        catch {
            if entryEvidence { throw ChangesetEntryFailure(reason: "decode", stderr: raw.stderr) }
            throw error
        }
        if entryEvidence && !result.complete {
            let reason = result.capped ? "capped" : result.exitCode.map { "exit-\($0)" } ?? "decode"
            throw ChangesetEntryFailure(reason: reason, stderr: raw.stderr)
        }
        guard result.complete || (allowCapped && result.capped) else {
            if result.capped { throw ChangesetReadError.incomplete }
            if let problem = ReviewHostProblem.classify(exitCode: result.exitCode, stderr: raw.stderr) {
                throw await hostError(problem, directory: request.directory)
            }
            throw ChangesetReadError.remote(String(decoding: raw.stderr, as: UTF8.self))
        }
        return result
    }
    private func hostError(_ problem: ReviewHostProblem, directory: ReviewBytes) async -> ChangesetReadError {
        guard problem == .gitTooOld else { return .host(problem, version: nil) }
        let version = await gitVersion(directory)
        return .host(problem, version: version)
    }
    /// Only after a "too old" failure; `git --version` works on every Git.
    private func gitVersion(_ directory: ReviewBytes) async -> String? {
        guard let built = try? ChangesetCommands.build(ReviewCommandRequest(operation: "gitVersion", directory: directory)),
              let raw = try? await executeRequest(ReviewCommandRequest(operation: "gitVersion", directory: directory)),
              let output = try? ChangesetCommands.decodeOutput(raw.stdout, maximumBytes: built.maximumBytes), output.complete else { return nil }
        return ReviewHostProblem.gitVersion(output.bytes)
    }

    /// Status and numstat lists page within the per-operation byte cap, on whole
    /// records, up to ChangesetCommands.maximumListedEntries. A page that shows an
    /// earlier page changed restarts the list; `firstPage` sees the first page
    /// of a list that needs more than one.
    func list(_ base: ReviewCommandRequest, priority: Bool = false, firstPageOnly: Bool = false,
              firstPage: (@Sendable (ReviewListAssembly) async -> Void)? = nil) async throws -> ReviewListAssembly {
        try await pagedList(base, priority: priority, firstPageOnly: firstPageOnly, firstPage: firstPage).0
    }
    /// `firstPageOnly`: stop after page 0 (its `totalEntries` counts the whole
    /// list); the assembly is then incomplete when the list needed more pages.
    func pagedList(_ base: ReviewCommandRequest, priority: Bool = false, firstPageOnly: Bool = false,
                   firstPage: (@Sendable (ReviewListAssembly) async -> Void)? = nil) async throws -> (ReviewListAssembly, Int) {
        var assembly = try ReviewListAssembly(operation: base.operation, maximumEntries: ChangesetCommands.maximumListedEntries)
        var reported = false
        var pages = 0
        while !assembly.complete {
            try Task.checkCancellation()
            var request = base
            request.offset = assembly.nextOffset; request.maximumBytes = ChangesetCommands.maximumBytes
            let raw = try await executeRequest(request, priority: priority)
            if entryEvidence { entryStderr[request.operation] = raw.stderr }
            let page: ReviewListPage
            do { page = try ChangesetCommands.decodeListPage(raw.stdout, request: request) }
            catch {
                let code = ChangesetCommands.listPageExitCode(raw.stdout) ?? (raw.exitCode == 0 ? nil : raw.exitCode)
                if entryEvidence { throw ChangesetEntryFailure(reason: code.map { "exit-\($0)" } ?? "decode", stderr: raw.stderr) }
                if let problem = ReviewHostProblem.classify(exitCode: code, stderr: raw.stderr) {
                    throw await hostError(problem, directory: request.directory)
                }
                if code == nil { throw ChangesetReadError.incomplete }
                throw ChangesetReadError.remote(String(decoding: raw.stderr, as: UTF8.self))
            }
            pages += 1
            switch try assembly.append(page) {
            case .restarted:
                // Busy trees (a build writing files) can keep changing; stop rather than loop.
                guard assembly.restarts <= 3 else { throw ChangesetReadError.changed }
                reported = false
            case .next:
                if firstPageOnly { return (assembly, pages) }
                if !reported { reported = true; await firstPage?(assembly) }
            case .done: break
            }
        }
        // A list that needed several pages is reported again once whole.
        if reported { await firstPage?(assembly) }
        return (assembly, pages)
    }
    /// Plain `added\tdeleted\tpath\0` records (`-\t-\t` for binary), for the
    /// raw fingerprint of untracked line counts.
    static func encodedNumstat(_ stats: [ChangesetNumstat]) -> Data {
        stats.reduce(into: Data()) { data, stat in
            let counts = stat.binary ? "-\t-\t" : "\(stat.additions ?? 0)\t\(stat.deletions ?? 0)\t"
            data.append(Data(counts.utf8)); data.append(stat.path.bytes); data.append(0)
        }
    }
    static func parsedNumstat(_ bytes: Data) throws -> [ChangesetNumstat] {
        try ChangesetParsers.numstat(bytes, maximumEntries: ChangesetCommands.maximumListedEntries + untrackedNumstatLimit, maximumBytes: .max)
    }
    /// Untracked files cost one Git process each for line counts. Larger sets
    /// list without counts (they still diff when opened).
    static let untrackedNumstatLimit = 512

    /// Shrink capped batches in path order, preserving the exact single-path
    /// fingerprint bytes. One capped path fails closed rather than disappearing.
    func batch(_ operation: String, directory: ReviewBytes, paths: [ReviewBytes]) async throws -> Data {
        guard !paths.isEmpty else { return Data() }
        let limit = ChangesetCommands.batchLimit(operation)
        if paths.count > limit {
            let chunks = stride(from: 0, to: paths.count, by: limit).map {
                Array(paths[$0..<min($0 + limit, paths.count)])
            }
            return try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                var outputs = Array(repeating: Data(), count: chunks.count), next = 0
                func submit(_ index: Int) {
                    group.addTask { (index, try await self.batch(operation, directory: directory, paths: chunks[index])) }
                }
                while next < min(max(1, probeConcurrency - 1), chunks.count) { submit(next); next += 1 }
                while let (index, bytes) = try await group.next() {
                    outputs[index] = bytes
                    if next < chunks.count { submit(next); next += 1 }
                }
                return outputs.reduce(into: Data()) { $0.append($1) }
            }
        }
        var request = ReviewCommandRequest(operation: operation, directory: directory); request.paths = paths
        let output: ReviewCommandOutput
        do { output = try await command(request, allowCapped: true) }
        catch ChangesetError.invalidArgument where paths.count > 1 {
            let middle = paths.count / 2
            async let left = batch(operation, directory: directory, paths: Array(paths[..<middle]))
            async let right = batch(operation, directory: directory, paths: Array(paths[middle...]))
            return try await left + right
        }
        if !output.capped { return output.bytes }
        guard paths.count > 1 else { throw ChangesetReadError.incomplete }
        let middle = paths.count / 2
        async let left = batch(operation, directory: directory, paths: Array(paths[..<middle]))
        async let right = batch(operation, directory: directory, paths: Array(paths[middle...]))
        return try await left + right
    }

    private struct ProbeOutput: Sendable {
        var bytes = Data()
        var available = false
        var failure: (any Error)?
        var omitted = 0
        var pages = 1
    }

    /// Children only execute commands. Parsing and ordered assembly stay on this
    /// actor, regardless of the order in which SSH channels finish.
    private func probeCommands(_ requests: [ReviewCommandRequest],
                               statusPreview: (@Sendable (ReviewListAssembly) async -> Void)? = nil,
                               following: ((Int, ProbeOutput) throws -> [ReviewCommandRequest])? = nil) async throws -> [ProbeOutput] {
        try await withThrowingTaskGroup(of: (Int, ProbeOutput).self) { group in
            var pending = requests
            var outputs = Array(repeating: ProbeOutput(), count: pending.count)
            var queued = Array(pending.indices)
            var inFlight = 0
            let slots = max(1, probeConcurrency - 1)
            func submit(_ index: Int) {
                let request = pending[index]
                inFlight += 1
                group.addTask {
                    do {
                        if ["fingerprints", "untrackedNumstats"].contains(request.operation) {
                            let bytes = try await self.batch(request.operation, directory: request.directory, paths: request.paths ?? [])
                            return (index, ProbeOutput(bytes: bytes, available: true))
                        }
                        if ["status", "numstat", "worktrees"].contains(request.operation) {
                            let (list, pages) = try await self.pagedList(request, firstPage: request.operation == "status" ? statusPreview : nil)
                            return (index, ProbeOutput(bytes: list.bytes, available: true, omitted: list.omittedEntries, pages: pages))
                        }
                        let output = try await self.command(request, allowCapped: request.operation == "branches")
                        // for-each-ref emits one LF-terminated record per ref.
                        // An SSH cap can cut through the last record.
                        let bytes = output.capped
                            ? output.bytes.lastIndex(of: 10).map { Data(output.bytes[...$0]) } ?? Data()
                            : output.bytes
                        return (index, ProbeOutput(bytes: bytes, available: true))
                    } catch {
                        // These two metadata lookups have always been best effort.
                        // Cancellation must still stop the whole probe.
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        if ["fingerprints", "untrackedNumstats"].contains(request.operation) {
                            return (index, ProbeOutput(failure: error))
                        }
                        guard ["branches", "defaultBranch"].contains(request.operation) else { throw error }
                        return (index, ProbeOutput())
                    }
                }
            }
            while !queued.isEmpty && inFlight < slots { submit(queued.removeFirst()) }
            while let (index, output) = try await group.next() {
                try Task.checkCancellation()
                inFlight -= 1
                outputs[index] = output
                // Dependencies join the same queue and share its three slots;
                // a slow unrelated command never stalls a comparison chain.
                let added = try following?(index, output) ?? []
                // Ready dependencies precede unrelated discovery still queued.
                queued.insert(contentsOf: pending.count..<(pending.count + added.count), at: 0)
                pending += added
                outputs += Array(repeating: ProbeOutput(), count: added.count)
                while !queued.isEmpty && inFlight < slots { submit(queued.removeFirst()) }
            }
            try Task.checkCancellation()
            return outputs
        }
    }

    func command(_ operation: String, directory: ReviewBytes, path: ReviewBytes? = nil,
                 original: ReviewBytes? = nil, base: String? = nil, revision: String? = nil,
                 side: ReviewSide? = nil, allowCapped: Bool = false) async throws -> ReviewCommandOutput {
        try Task.checkCancellation()
        var request = ReviewCommandRequest(operation: operation, directory: directory)
        request.path = path; request.originalPath = original; request.base = base; request.revision = revision; request.side = side
        return try await command(request, allowCapped: allowCapped)
    }

    func pollStamp(_ directory: ReviewBytes) async -> Data? {
        var request = ReviewCommandRequest(operation: "pollStamp", directory: directory)
        request.maximumBytes = 65
        guard let value = try? await command(request).bytes, [41, 65].contains(value.count), value.last == 10,
              value.dropLast().allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    func locate(_ directory: ReviewBytes) async throws -> ReviewRepository {
        let bytes = try await command("locate", directory: directory).bytes
        return try entryParse("locate") { try ChangesetParsers.repository(bytes) }
    }

    func listBranches(directory: ReviewBytes) async -> [ReviewBranch]? {
        let request = ReviewCommandRequest(operation: "branches", directory: directory)
        guard let output = try? await probeCommands([request]).first, output.available else { return nil }
        return try? ChangesetParsers.branches(output.bytes)
    }

    static func parsedStatus(_ bytes: Data) -> ChangesetStatus {
        ChangesetParsers.status(bytes, maximumEntries: ChangesetCommands.maximumListedEntries, maximumBytes: .max)
    }
    /// Past the listed-entry cap, numstat may name files status did not list.
    static func listed(_ stats: [ChangesetNumstat], in status: ChangesetStatus, omitted: Int) -> [ChangesetNumstat] {
        guard omitted > 0 else { return stats }
        let paths = Set(status.entries.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) })
        return stats.filter { paths.contains($0.path) }
    }

    /// `onPreview` receives a provisional probe (status only, no counts or
    /// signatures, incomplete fingerprint) after the first and the last page of
    /// a status list that needs several pages, so a large list paints early.
    func probe(directory: ReviewBytes, compare: String?, swapped: Bool = false, reuseDiscovery: Bool = false,
               onPreview: (@Sendable (ChangesetProbe) async -> Void)? = nil) async throws -> ChangesetProbe {
        let repository = try await locate(directory)
        let root = repository.worktree
        let cached = reuseDiscovery && compare == nil && discovery?.repository == repository ? discovery : nil
        var operations = ["worktrees", "branches", "defaultBranch"]
        if compare == nil { operations = ["status", "numstat", "worktrees", "branches", "defaultBranch"] }
        if cached != nil { operations = ["status", "numstat", "worktrees"] }
        var base: String?, tip: String?
        var statusBytes: Data?, statBytes: Data?, statusOmitted = 0, fingerprintPaths: [ReviewBytes] = []
        var preview: (@Sendable (ReviewListAssembly) async -> Void)?
        if let onPreview, compare == nil {
            let hasHead = repository.head != nil && repository.branch != "HEAD"
            let branches = cached?.branches ?? [], defaultBranch = cached?.defaultBranch
            preview = { list in
                let status = ChangesetReviewReader.parsedStatus(list.bytes)
                var files = ChangesetPresentation.fileList(status: status, stats: [], diff: nil, hasHead: hasHead)
                files.files.sort { $0.path.bytes.lexicographicallyPrecedes($1.path.bytes) }
                await onPreview(ChangesetProbe(omittedFiles: list.complete ? list.omittedEntries : 0, repository: repository, worktrees: [],
                    status: status, stats: [], list: files,
                    fingerprint: ReviewFingerprint(scope: "provisional", metadata: "", files: [], complete: false),
                    branches: branches, defaultBranch: defaultBranch))
            }
        }
        let requests = operations.map { operation in
            var request = ReviewCommandRequest(operation: operation, directory: root)
            // A saved comparison may live beyond the bounded branch menu.
            if operation == "branches" { request.revision = compare }
            return request
        }
        let metadata = try await probeCommands(requests, statusPreview: preview) { index, output in
            let bytes = output.bytes
            guard let compare else {
                if index == 0 { statusBytes = bytes; statusOmitted = output.omitted }
                if index == 1 { statBytes = bytes }
                guard index < 2, let statusBytes, let statBytes else { return [] }
                let status = Self.parsedStatus(statusBytes)
                guard status.complete else { throw ChangesetReadError.incomplete }
                let stats = Self.listed(try Self.parsedNumstat(statBytes), in: status, omitted: statusOmitted)
                // Discovery may still be in flight. Discard nested-tree paths
                // when assembling the final list, after fingerprints complete.
                fingerprintPaths = Array(Set(status.entries.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) } + stats.map(\.path)))
                    .sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
                var hashes = ReviewCommandRequest(operation: "fingerprints", directory: root)
                hashes.paths = fingerprintPaths
                var extras = ReviewCommandRequest(operation: "untrackedNumstats", directory: root)
                let untracked = status.entries.filter { $0.kind == "?" }.map(\.path)
                extras.paths = untracked.count <= Self.untrackedNumstatLimit ? untracked : []
                return [hashes, extras]
            }
            if index == 1 { // branches unlock the pinned comparison chain
                let branches = (try? ChangesetParsers.branches(bytes)) ?? []
                guard let target = branches.first(where: { $0.ref.utf8.elementsEqual(compare.utf8) }), let head = repository.head else {
                    throw ChangesetReadError.remote(String(localized: "The comparison branch is unavailable"))
                }
                let range = ReviewComparisonRange(head: head, chosen: target.object, swapped: swapped)
                tip = range.tip
                var request = ReviewCommandRequest(operation: "mergeBase", directory: root)
                request.base = range.base; request.revision = range.tip
                return [request]
            }
            if index == 3 { // mergeBase unlocks two independent commands
                base = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
                return ["commitCount", "numstat"].map {
                    var request = ReviewCommandRequest(operation: $0, directory: root)
                    request.base = base; request.revision = tip
                    return request
                }
            }
            return []
        }
        var trees = try ChangesetParsers.worktrees(metadata[compare == nil ? 2 : 0].bytes, maximumBytes: .max)
        if !trees.contains(where: { $0.path == root }) {
            var current = ReviewWorktree(path: root)
            current.head = repository.head
            current.detached = repository.branch == "HEAD"
            current.branch = current.detached ? nil : "refs/heads/" + repository.branch
            trees.append(current)
        }
        let nested = trees.filter { $0.path != root && $0.path.bytes.starts(with: root.bytes + Data([47])) }
        func insideNested(_ relative: ReviewBytes) -> Bool {
            let absolute = root.bytes + Data([47]) + relative.bytes
            return nested.contains { absolute == $0.path.bytes || absolute.starts(with: $0.path.bytes + Data([47])) }
        }
        let parsedBranches = (try? ChangesetParsers.branches(metadata[compare == nil ? 3 : 1].bytes)) ?? []
        var branches = cached?.branches ?? parsedBranches
        if compare != nil, let discovery, discovery.repository.worktree == root {
            let updated = Set(parsedBranches.map { Data($0.ref.utf8) })
            branches = discovery.branches.filter { !updated.contains(Data($0.ref.utf8)) } + parsedBranches
        }
        let defaultBranch: String?
        if let cached { defaultBranch = cached.defaultBranch }
        else { defaultBranch = metadata[compare == nil ? 4 : 2].available ? String(decoding: metadata[compare == nil ? 4 : 2].bytes, as: UTF8.self).trimmingCharacters(in: .newlines) : nil }
        let count = compare == nil ? nil : String(decoding: metadata[4].bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
        var rawStats = metadata[compare == nil ? 1 : 5].bytes
        let rawStatus = compare == nil ? metadata[0].bytes : Data()
        let omitted = metadata[compare == nil ? 0 : 5].omitted
        var status = compare == nil ? Self.parsedStatus(rawStatus) : nil
        guard status?.complete != false else { throw ChangesetReadError.incomplete }
        var stats = try Self.parsedNumstat(rawStats)
        if let status { stats = Self.listed(stats, in: status, omitted: omitted) }
        status?.entries.removeAll { insideNested($0.path) }
        stats.removeAll { insideNested($0.path) }
        var paths = fingerprintPaths
        var extras = compare == nil ? metadata[operations.count + 1].bytes : Data()
        var hashBytes = compare == nil ? metadata[operations.count].bytes : Data()
        if compare == nil {
            // Speculative dependency work can include a newly discovered nested
            // tree. A failure confined to excluded paths must not fail the
            // parent repository's probe; retry only the filtered batch.
            if let error = metadata[operations.count].failure {
                let filtered = paths.filter { !insideNested($0) }
                guard filtered != paths else { throw error }
                paths = filtered
                hashBytes = try await batch("fingerprints", directory: root, paths: paths)
            }
            if let error = metadata[operations.count + 1].failure {
                let untracked = Self.parsedStatus(rawStatus).entries.filter { $0.kind == "?" }.map(\.path)
                let all = untracked.count <= Self.untrackedNumstatLimit ? untracked : []
                let filtered = all.filter { !insideNested($0) }
                guard filtered != all else { throw error }
                extras = try await batch("untrackedNumstats", directory: root, paths: filtered)
            }
        }
        // Git reports each untracked file as a rename from /dev/null
        // (`1\t0\t\0/dev/null\0path\0`); the parser folds that into a plain
        // entry. Splitting the raw bytes on NUL instead read the empty name as
        // a broken record, so any untracked file failed the whole read. Keep
        // excluded trees out of both the visible stats and raw fingerprint.
        let parentStats = try Self.parsedNumstat(extras).filter { !insideNested($0.path) }
        stats += parentStats; rawStats.append(Self.encodedNumstat(parentStats))
        // Each batch is independently decoded because its frame limit is 32.
        var hashes: [ReviewBytes: Data] = [:]
        if compare == nil && !paths.isEmpty {
            let frames = hashBytes.split(separator: 10, omittingEmptySubsequences: false)
            guard frames.count == paths.count + 1 else { throw ChangesetReadError.incomplete }
            for (i, path) in paths.enumerated() where !insideNested(path) {
                hashes[path] = try ChangesetCommands.decodeFingerprints(Data(frames[i]) + Data([10]), paths: [path])[0].bytes
            }
        }
        // Numstat includes mode-only and rename records, without transferring
        // an aggregate patch that can exceed the whole-tree wire budget.
        // Per-file patches refine add/delete/rename metadata when opened.
        var list = ChangesetPresentation.fileList(status: status, stats: stats,
            diff: compare == nil ? nil : ChangesetParsers.diff(Data()), hasHead: repository.head != nil && repository.branch != "HEAD")
        list.files.sort { $0.path.bytes.lexicographicallyPrecedes($1.path.bytes) }
        guard list.complete else { throw ChangesetReadError.incomplete }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var signatures: [ReviewFileFingerprint] = []
        // Grouping keeps each path's records in order (as the per-file filters
        // did) without a quadratic scan of large lists.
        let entriesByPath = Dictionary(grouping: status?.entries ?? [], by: \.path)
        let statsByPath = Dictionary(grouping: stats, by: \.path)
        for file in list.files {
            let fields = try encoder.encode(entriesByPath[file.path] ?? [])
            let stat = try encoder.encode(statsByPath[file.path] ?? [])
            let hash = compare == nil ? (hashes[file.path] ?? Data()) : Data((base ?? "").utf8) + Data((tip ?? "").utf8)
            signatures.append(ReviewRefreshPolicy.fileFingerprint(path: file.path, status: fields, numstat: stat, contentHash: hash))
        }
        let scope = ReviewIdentity.key([root.bytes, Data((compare ?? "working").utf8), Data((repository.head ?? "unborn").utf8),
                                       Data(repository.branch.utf8), Data((compare != nil && swapped ? "swapped" : "forward").utf8), Data((base ?? "").utf8), Data((tip ?? "").utf8)])
        var result = ChangesetProbe(omittedFiles: omitted, hashes: hashes, repository: repository, worktrees: trees, status: status, stats: stats, list: list,
                     fingerprint: ReviewRefreshPolicy.fingerprint(scope: scope, status: rawStatus, numstat: rawStats, files: signatures, complete: true),
                     branches: branches, defaultBranch: defaultBranch, compareBase: base, compareTip: tip, commitCount: count)
        result.listPages = metadata.map(\.pages).max() ?? 1
        if compare == nil { discovery = result }
        return result
    }

    private struct QuoteLookup {
        var revision: UUID
        var anchor: ReviewAnchor
        var found: Bool
    }
    private var quoteLookups: [QuoteLookup] = []
    #if DEBUG
    private(set) var quoteLookupEvaluations = 0
    #endif
    func needsContents(anchors: [ReviewAnchor], in file: ChangesetLoadedFile?) -> Bool {
        guard let file else { return !anchors.isEmpty }
        for anchor in anchors {
            if let cached = quoteLookups.first(where: { $0.revision == file.revision && $0.anchor == anchor }) {
                if !cached.found { return true }
                continue
            }
            #if DEBUG
            quoteLookupEvaluations += 1
            #endif
            let found = Self.containsQuote(anchor, in: file)
            if quoteLookups.count == 256 { quoteLookups.removeFirst() }
            quoteLookups.append(.init(revision: file.revision, anchor: anchor, found: found))
            if !found { return true }
        }
        return false
    }
    static func containsQuote(_ anchor: ReviewAnchor, in file: ChangesetLoadedFile?) -> Bool {
        guard let file, !anchor.quotedLines.isEmpty else { return false }
        if anchor.resourceKind == "git-file" { return true }
        // Lazy traversal exits at an early quote without flattening the loaded
        // file. Callers doing routing use the reader actor's revision cache.
        let lines = file.diff.hunks.lazy.flatMap(\.lines).filter { anchor.side == .old ? $0.oldLine != nil : $0.newLine != nil }
        var window: [ReviewDiffLine] = []
        for line in lines {
            window.append(line)
            if window.count > anchor.quotedLines.count { window.removeFirst() }
            guard window.count == anchor.quotedLines.count,
                  window.map(\.content) == anchor.quotedLines else { continue }
            let numbers = window.compactMap { anchor.side == .old ? $0.oldLine : $0.newLine }
            if let first = numbers.first, numbers == Array(first..<(first + window.count)) { return true }
        }
        return false
    }

    static let maximumLoadedRows = 200_000
    static let maximumFileBytes = 64 * 1024 * 1024
    static let maximumReaderBytes = 192 * 1024 * 1024

    static func interpretationChanged(from previous: ChangesetProbe?, to current: ChangesetProbe) -> Bool {
        // Commit comparisons intentionally have no worktree status.
        let empty = ChangesetParsers.status(Data())
        return ChangesetCommands.interpretationChanged(from: previous?.fingerprint, to: current.fingerprint,
            previousStatus: previous.map { $0.status ?? empty }, currentStatus: current.status ?? empty)
    }

    static func retaining(_ incoming: ChangesetLoadedFile, previous: ChangesetLoadedFile?,
                          otherBytes: Int = 0, fileLimit: Int = maximumFileBytes,
                          readerLimit: Int = maximumReaderBytes) -> ChangesetLoadedFile {
        let allowance = max(0, min(fileLimit, readerLimit - min(otherBytes, readerLimit)))
        if incoming.retainedBytes <= allowance { return incoming }
        if let previous, previous.retainedBytes <= allowance { return previous.stopping(.retainedByteLimit) }
        // Keep only bounded metadata when even the first page cannot fit. This
        // explicit state stays settled until a change or an explicit retry.
        var metadata = incoming.diff; metadata.hunks = []; metadata.headers = []; metadata.complete = false
        return ChangesetLoadedFile.make(metadata, old: nil, new: nil).stopping(.retainedByteLimit)
    }

    static func store(_ incoming: ChangesetLoadedFile, path: ReviewBytes,
                      in files: inout [ReviewBytes: ChangesetLoadedFile], retainedBytes: inout Int,
                      fileLimit: Int = maximumFileBytes, readerLimit: Int = maximumReaderBytes) {
        var otherBytes = retainedBytes - (files[path]?.retainedBytes ?? 0)
        let bounded = retaining(incoming, previous: files[path], otherBytes: otherBytes,
                                fileLimit: fileLimit, readerLimit: readerLimit)
        // Reserve space for the stopped-state metadata as well. Evict payload
        // from the largest cached files if that tiny record itself cannot fit.
        let victims = otherBytes + bounded.retainedBytes > readerLimit
            ? files.sorted(by: { $0.value.retainedBytes > $1.value.retainedBytes }) : []
        for (victim, file) in victims
            where victim != path && otherBytes + bounded.retainedBytes > readerLimit {
            let metadata = retaining(file, previous: nil, fileLimit: 0)
            files[victim] = metadata
            otherBytes -= file.retainedBytes - metadata.retainedBytes
        }
        files[path] = bounded
        retainedBytes = otherBytes + bounded.retainedBytes
    }

    /// This is the single publication gate for every interactive patch/page and
    /// contents read. It is also rerun against a newer poll snapshot at publish.
    static func validates(_ load: ChangesetCheckedLoad, against probe: ChangesetProbe, fallbackBefore: ChangesetProbe? = nil) -> Bool {
        guard load.request.directory == probe.repository.worktree,
              load.request.base == probe.compareBase, load.request.revision == probe.compareTip,
              let path = load.request.path,
              probe.list.files.contains(where: { $0.path == path }) else { return false }
        let status = probe.status ?? ChangesetParsers.status(Data())
        let validation = ChangesetCommands.validateCheckedDiff(load.evidence, request: load.request,
            acceptedHead: probe.repository.head, acceptedStatus: status,
            expected: probe.hashes[path] ?? Data(),
            originalExpected: load.request.originalPath.flatMap { probe.hashes[$0] },
            stableInterpretation: true)
        if validation != .accepted {
            guard validation == .unverifiable, let before = fallbackBefore,
                  ReviewRefreshPolicy.accepts(before: before.fingerprint, after: probe.fingerprint),
                  !interpretationChanged(from: before, to: probe) else { return false }
        }
        // Contents run alongside the checked command. Their completion need not
        // fall inside its signature bracket, so verify working bytes themselves.
        if probe.compareBase == nil, let bytes = load.new, load.file?.diff.newPath != nil {
            guard let expected = probe.hashes[path] else { return false }
            // V2 fingerprints add type/permissions ahead of the blob digest.
            let digestBytes = expected.starts(with: Data("TESSERA_FP_V2\n".utf8))
                ? Data(expected.split(separator: 10).last ?? Data.SubSequence()) + Data([10]) : expected
            let blob = Data("blob \(bytes.count)\0".utf8) + bytes
            let digest = digestBytes.count == 65 ? SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
                : Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            guard Data((digest + "\n").utf8) == digestBytes else { return false }
        }
        return true
    }

    func checkedLoad(probe: ChangesetProbe, summary: ReviewFileSummary,
                     previous: ChangesetLoadedFile? = nil, contents: Bool = false,
                     retaining: ChangesetLoadedFile? = nil, priority: Bool = true) async throws -> ChangesetCheckedLoad {
        var request = ReviewCommandRequest(operation: summary.change == "untracked" ? "untrackedDiff" : "diff",
            directory: probe.repository.worktree)
        request.path = summary.path; request.originalPath = summary.originalPath
        request.base = probe.compareBase; request.revision = probe.compareTip
        request.checked = true; request.offset = previous?.nextOffset ?? 0
        if (request.offset ?? 0) > 0 { request.prefixChecksum = previous?.diff.nextPrefixChecksum }
        request.maximumBytes = ChangesetCommands.maximumBytes
        let loadRequest = request
        let needsText = contents && !summary.binary && summary.submodule == nil
        // Comparison numstat does not say which side exists. The content
        // command checks the pinned tree entry before trying to read its blob.
        let compare = probe.compareBase != nil
        async let wire = executeRequest(loadRequest, priority: priority)
        async let oldRead: Data? = needsText
            ? (summary.change == "added" || summary.change == "untracked" ? Data() : try await content(
                directory: loadRequest.directory, path: summary.originalPath ?? summary.path,
                base: probe.compareBase ?? probe.repository.head, side: .old, priority: priority, ifPresent: compare)) : nil
        async let newRead: Data? = needsText
            ? (summary.change == "deleted" ? Data() : try await content(directory: loadRequest.directory,
                path: summary.path, revision: probe.compareTip, priority: priority, ifPresent: compare)) : nil
        let (raw, old, new) = try await (wire, oldRead, newRead)
        let evidence = try ChangesetCommands.decodeCheckedDiff(raw.stdout, request: loadRequest)
        var file = try Self.materialize(evidence, previous: previous, old: old, new: new,
            summary: summary, retaining: retaining)
        if let retaining, let first = file, first.stopReason != .malformedOutput, retaining.loadedDiffLines > first.loadedDiffLines {
            var enriched = ChangesetLoadedFile.make(retaining.diff, old: old, new: new)
            enriched.nextOffset = retaining.nextOffset; enriched.nextHunkIndex = retaining.nextHunkIndex
            enriched.continuation = retaining.continuation
            enriched.stopped = retaining.stopped; enriched.complete = retaining.complete
            enriched.stopReason = retaining.stopReason
            file = Self.retaining(enriched, previous: retaining)
        }
        file?.contentsAttempted = contents || previous?.contentsAttempted == true || retaining?.contentsAttempted == true
        return .init(request: request, evidence: evidence, file: file, old: old, new: new)
    }

    private static func malformedFile(_ summary: ReviewFileSummary, metadata: ReviewDiffFile,
                                      previous: ChangesetLoadedFile? = nil) -> ChangesetLoadedFile {
        if let previous { return previous.stopping(.malformedOutput) }
        var diff = metadata
        diff.id = summary.id
        diff.oldPath = summary.change == "added" || summary.change == "untracked" ? nil : summary.originalPath ?? summary.path
        diff.newPath = summary.change == "deleted" ? nil : summary.path
        diff.headers = []; diff.hunks = []; diff.binary = summary.binary; diff.complete = false
        diff.nextPrefixChecksum = nil
        return ChangesetLoadedFile.make(diff, old: nil, new: nil).stopping(.malformedOutput)
    }

    /// Kept value-only so debug tests can time bytes -> ready-to-publish rows
    /// independently of latency, framing and SSH admission.
    static func materialize(_ evidence: ReviewCheckedDiff, previous: ChangesetLoadedFile? = nil,
                            old: Data? = nil, new: Data? = nil, fileLimit: Int = maximumFileBytes,
                            summary: ReviewFileSummary? = nil, retaining: ChangesetLoadedFile? = nil) throws -> ChangesetLoadedFile? {
        if evidence.patch.isEmpty && !evidence.patchCapped && previous == nil { return nil }
        var metadata = previous?.diff; metadata?.hunks = []
        let remaining = Self.maximumLoadedRows - (previous?.changes.count ?? 0)
        let page = try ChangesetParsers.diffPage(evidence.patch, capped: evidence.patchCapped,
            offset: evidence.offset, file: metadata, firstHunkIndex: previous?.nextHunkIndex ?? 0,
            nextHunkOffset: evidence.nextHunkOffset, lookaheadComplete: true, maximumLines: max(1, remaining),
            continuation: previous?.continuation, prefixChecksum: evidence.prefixChecksum)
        switch page.failure {
        case .changed: throw ChangesetReadError.changed
        case .malformedOutput:
            guard let summary else { throw ChangesetError.malformedOutput }
            return malformedFile(summary, metadata: page.file, previous: previous ?? retaining)
        case nil: break
        }
        var diff = page.file
        if let previous {
            if page.continuesHunk, let first = diff.hunks.first {
                guard previous.diff.hunks.last?.id == first.id else { throw ChangesetReadError.changed }
                var hunks = previous.diff.hunks
                hunks[hunks.count - 1].lines += first.lines
                diff.hunks = hunks + diff.hunks.dropFirst()
            } else { diff.hunks = previous.diff.hunks + diff.hunks }
        }
        diff.complete = page.nextOffset == nil && !page.incompleteHunk && previous?.stopped != true
        // Reserve headers and lightweight gap rows too. Never retain invisible
        // targets beyond the display-row ceiling.
        var room = Self.maximumLoadedRows, truncated = false, oldCursor = 1, newCursor = 1
        for i in diff.hunks.indices {
            let hunk = diff.hunks[i]
            let gap = min((hunk.oldCount == 0 ? hunk.oldStart + 1 : hunk.oldStart) - oldCursor,
                (hunk.newCount == 0 ? hunk.newStart + 1 : hunk.newStart) - newCursor) > 0 ? 1 : 0
            let count = 1 + gap + hunk.lines.count
            if count > room {
                let keep = max(0, room - 1 - gap)
                diff.hunks[i].lines = Array(hunk.lines.prefix(keep))
                diff.hunks = Array(diff.hunks.prefix(keep > 0 ? i + 1 : i))
                truncated = true; break
            }
            room -= count; oldCursor = hunk.oldStart + hunk.oldCount; newCursor = hunk.newStart + hunk.newCount
        }
        if truncated { diff.complete = false }
        var file: ChangesetLoadedFile
        if let previous, !truncated, old == nil, new == nil {
            file = try previous.appending(page.file, continuesHunk: page.continuesHunk)
            file.diff.complete = diff.complete; file.complete = diff.complete
        } else { file = ChangesetLoadedFile.make(diff, old: old ?? previous?.oldContent, new: new ?? previous?.newContent) }
        file.nextHunkIndex = page.nextHunkIndex
        file.continuation = page.continuation
        file.contentsAttempted = previous?.contentsAttempted == true
        file.stopped = previous?.stopped == true || page.requiresLargerWindow || truncated ||
            (file.changes.count >= Self.maximumLoadedRows && page.nextOffset != nil)
        file.nextOffset = file.stopped ? nil : page.nextOffset
        if file.stopped { file.complete = false; file.continuation = nil; file.stopReason = .pageLimit }
        file.cacheRetainedBytes()
        return Self.retaining(file, previous: previous, fileLimit: fileLimit, readerLimit: max(maximumReaderBytes, fileLimit))
    }

    /// Prefetch is covered by fresh probes on both sides. Never substitute a
    /// previously accepted snapshot for the before-probe of these unchecked bytes.
    private func prefetch(_ summaries: [ReviewFileSummary], probe: ChangesetProbe,
                          budget: inout Int, empty: inout Set<ReviewBytes>) async throws -> [ReviewBytes: ChangesetLoadedFile] {
        guard !summaries.isEmpty, budget > 0 else { return [:] }
        if summaries.count > ChangesetCommands.maximumPaths {
            var result: [ReviewBytes: ChangesetLoadedFile] = [:]
            for start in stride(from: 0, to: summaries.count, by: ChangesetCommands.maximumPaths) {
                result.merge(try await prefetch(Array(summaries[start..<min(start + ChangesetCommands.maximumPaths, summaries.count)]),
                    probe: probe, budget: &budget, empty: &empty)) { _, new in new }
            }
            return result
        }
        var request = ReviewCommandRequest(operation: "diffs", directory: probe.repository.worktree)
        request.paths = summaries.map(\.path); request.originalPaths = summaries.map(\.originalPath)
        request.base = probe.compareBase; request.revision = probe.compareTip
        request.maximumBytes = min(ChangesetCommands.maximumBytes, budget)
        let output: ReviewCommandOutput
        do { output = try await command(request, allowCapped: true) }
        catch ChangesetError.invalidArgument where summaries.count > 1 {
            let middle = summaries.count / 2
            var result = try await prefetch(Array(summaries[..<middle]), probe: probe, budget: &budget, empty: &empty)
            result.merge(try await prefetch(Array(summaries[middle...]), probe: probe, budget: &budget, empty: &empty)) { _, new in new }
            return result
        }
        budget -= output.bytes.count
        if output.capped {
            guard summaries.count > 1 else { return [:] }
            let middle = summaries.count / 2
            var result = try await prefetch(Array(summaries[..<middle]), probe: probe, budget: &budget, empty: &empty)
            result.merge(try await prefetch(Array(summaries[middle...]), probe: probe, budget: &budget, empty: &empty)) { _, new in new }
            return result
        }
        var starts: [Data.Index] = []
        var cursor = output.bytes.startIndex
        var header: Data?
        while cursor < output.bytes.endIndex {
            let end = output.bytes[cursor...].firstIndex(of: 10) ?? output.bytes.endIndex
            let line = output.bytes[cursor..<end]
            if line.starts(with: Data("diff --git ".utf8)) {
                // A type change is a deleted and a created section under one
                // header line: one file, which the parser reads whole.
                if line != header { starts.append(cursor) }
                header = Data(line)
            }
            cursor = end + 1
        }
        var result: [ReviewBytes: ChangesetLoadedFile] = [:]
        var retainedBytes = 0
        var needsCheckedBinding = !output.bytes.isEmpty && starts.isEmpty
        sections: for (i, start) in starts.enumerated() {
            let end = i + 1 < starts.count ? starts[i + 1] : output.bytes.endIndex
            let bytes = Data(output.bytes[start..<end])
            let page = try ChangesetParsers.diffPage(bytes, maximumLines: Self.maximumLoadedRows)
            switch page.failure {
            case .changed: throw ChangesetReadError.changed
            case .malformedOutput:
                // The typed failure deliberately has no parsed payload. Use
                // only the section's path metadata to settle its file; never
                // publish the tolerant parser's partial hunks as valid rows.
                let path = ChangesetParsers.diff(bytes).files.first?.path
                if let summary = summaries.first(where: { $0.path == path }) {
                    Self.store(Self.malformedFile(summary, metadata: page.file), path: summary.path,
                        in: &result, retainedBytes: &retainedBytes)
                    continue
                }
                needsCheckedBinding = true
                break sections
            case nil: break
            }
            guard page.file.complete, summaries.contains(where: { $0.path == page.file.path }) else { throw ChangesetReadError.incomplete }
            var file = ChangesetLoadedFile.make(page.file, old: nil, new: nil)
            file.nextHunkIndex = page.nextHunkIndex
            Self.store(file, path: page.file.path, in: &result, retainedBytes: &retainedBytes)
        }
        if needsCheckedBinding {
            // With no usable file name, bind each result to its checked request
            // instead of treating malformed bytes as an empty net change.
            result.removeAll()
            retainedBytes = 0
            for summary in summaries {
                guard budget >= ChangesetCommands.maximumBytes else { break }
                let load = try await checkedLoad(probe: probe, summary: summary, priority: false)
                budget -= load.evidence.patch.count
                guard Self.validates(load, against: probe) else { throw ChangesetReadError.changed }
                if let file = load.file { Self.store(file, path: summary.path, in: &result, retainedBytes: &retainedBytes) }
                else { empty.insert(summary.path) }
            }
            return result // budget-deferred files remain unloaded, never "empty"
        }
        empty.formUnion(Set(summaries.map(\.path)).subtracting(result.keys))
        return result
    }

    func read(directory: ReviewBytes, compare: String?, swapped: Bool = false, state: ReviewRefreshState,
              loaded: [ReviewBytes: ChangesetLoadedFile], requested: ReviewBytes?, reveal: Set<ReviewBytes>,
              anchorPaths: Set<ReviewBytes> = [], emptyPaths: Set<ReviewBytes> = [],
              contents: Bool = false, anchors: [ReviewAnchor] = [], previousProbe: ChangesetProbe? = nil, rediscover: Bool = false,
              treeOrder: Bool = false,
              onPreview: (@Sendable (ChangesetProbe) async -> Void)? = nil,
              onProbe: (@Sendable (ChangesetProbe) async -> Void)? = nil,
              onChecked: (@Sendable (ChangesetProbe, ChangesetCheckedLoad) async -> Void)? = nil,
              onReady: (@Sendable (ChangesetProbe) async -> Void)? = nil) async throws -> ChangesetReadResult {
        let before = try await probe(directory: directory, compare: compare, swapped: swapped, reuseDiscovery: !rediscover, onPreview: onPreview)
        let decision = ReviewRefreshPolicy.decide(state: state, nowMillis: Int64(Date().timeIntervalSince1970 * 1000), visible: true, observed: before.fingerprint)
        let priorProbe = previousProbe ?? acceptedProbe
        let interpretationInvalidated = Self.interpretationChanged(from: priorProbe, to: before)
        var files = loaded, noNet = emptyPaths
        if state.fingerprint?.scope != before.fingerprint.scope || interpretationInvalidated {
            files.removeAll(); noNet.removeAll()
        }
        for path in decision.removedPaths { files[path] = nil; noNet.remove(path) }
        for path in decision.fetchPaths { files[path] = nil; noNet.remove(path) }
        var retainedBytes = files.values.reduce(0) { $0 + $1.retainedBytes }
        func retain(_ file: ChangesetLoadedFile?, path: ReviewBytes) {
            if let file {
                Self.store(file, path: path, in: &files, retainedBytes: &retainedBytes)
                noNet.remove(path)
            } else {
                retainedBytes -= files.removeValue(forKey: path)?.retainedBytes ?? 0
                noNet.insert(path)
            }
        }
        await onProbe?(before)
        // With nothing requested, the file the screen opens on: the tree's
        // first on iPad (folders first), Git's first on phones.
        let selected = before.list.files.first { $0.path == requested || $0.originalPath == requested }?.path ??
            (treeOrder ? ChangesetFileTree(before.list.files).fileOrder.first : nil) ?? before.list.files.first?.path
        var budget = 512 * 1024, didLoad = false
        var checked: [ChangesetCheckedLoad] = []
        let required = Set((selected.map { [$0] } ?? []) + Array(anchorPaths) + anchors.map(\.path))
        // The selected file runs before any prefetch, through interactive
        // admission. Publish its validated load without waiting for the pass.
        let ordered = required.sorted {
            if $0 == selected { return $1 != selected }
            if $1 == selected { return false }
            return $0.bytes.lexicographicallyPrecedes($1.bytes)
        }
        func fileNeedsContents(_ path: ReviewBytes, _ summary: ReviewFileSummary) -> Bool {
            anchorPaths.contains(path) || (contents && summary.path == selected) ||
                needsContents(anchors: anchors.filter { $0.path == path }, in: files[summary.path])
        }
        for path in ordered {
            guard let summary = before.list.files.first(where: { $0.path == path || $0.originalPath == path }),
                  !ChangesetReviewRules.collapsed(summary) || reveal.contains(summary.path) else { continue }
            let needContents = fileNeedsContents(path, summary)
            if let file = files[summary.path], file.stopped || !needContents || file.contentsAttempted { continue }
            if noNet.contains(summary.path) { continue }
            if summary.change == "untracked", path != selected, budget < ChangesetCommands.maximumBytes { continue }
            let load = try await checkedLoad(probe: before, summary: summary, contents: needContents,
                retaining: files[summary.path], priority: path == selected || needContents)
            if summary.change == "untracked" { budget -= load.evidence.patch.count }
            checked.append(load); didLoad = true
            if Self.validates(load, against: before) {
                retain(load.file, path: summary.path)
                if path == selected { await onChecked?(before, load) }
            }
        }
        await onReady?(before)
        let fetchPaths = Set(decision.fetchPaths)
        let candidates = before.list.files.filter {
            !ChangesetReviewRules.collapsed($0) && !$0.binary && $0.submodule == nil &&
            $0.additions != nil && $0.deletions != nil && ($0.additions ?? 0) + ($0.deletions ?? 0) <= 400 &&
            files[$0.path] == nil && !noNet.contains($0.path) &&
            (state.fingerprint == nil || interpretationInvalidated || fetchPaths.contains($0.path))
        }
        // Untracked files need checked individual reads, but are still just
        // background prefetch. Bound tasks and reserve each worst-case window
        // before dispatch; admission keeps the third slot for open/page reads.
        let untracked = candidates.filter { $0.change == "untracked" && !required.contains($0.path) }
        try await withThrowingTaskGroup(of: (ReviewFileSummary, ChangesetCheckedLoad).self) { group in
            var next = 0, inFlight = 0
            let slots = max(1, probeConcurrency - 1)
            func submit() {
                while next < untracked.count && inFlight < slots &&
                    budget - inFlight * ChangesetCommands.maximumBytes >= ChangesetCommands.maximumBytes {
                    let summary = untracked[next]
                    next += 1; inFlight += 1
                    group.addTask {
                        (summary, try await self.checkedLoad(probe: before, summary: summary, priority: false))
                    }
                }
            }
            submit()
            while let (summary, load) = try await group.next() {
                inFlight -= 1; budget -= load.evidence.patch.count
                checked.append(load); didLoad = true
                if Self.validates(load, against: before) {
                    retain(load.file, path: summary.path)
                }
                submit()
            }
        }
        let prefetched = try await prefetch(candidates.filter {
            $0.change != "untracked" && !required.contains($0.path)
        }, probe: before, budget: &budget, empty: &noNet)
        for (path, file) in prefetched.sorted(by: { $0.key.bytes.lexicographicallyPrecedes($1.key.bytes) }) {
            Self.store(file, path: path, in: &files, retainedBytes: &retainedBytes)
        }
        didLoad = didLoad || !candidates.isEmpty
        if !didLoad && before.fingerprint == state.fingerprint && !interpretationInvalidated {
            acceptedProbe = before
            return .init(probe: before, files: files, refresh: decision.state, emptyPaths: noNet,
                unchanged: true, cachedRetainedBytes: retainedBytes)
        }
        var after = try await probe(directory: directory, compare: compare, swapped: swapped, reuseDiscovery: true)
        guard ReviewRefreshPolicy.accepts(before: before.fingerprint, after: after.fingerprint),
              !Self.interpretationChanged(from: before, to: after) else { throw ChangesetReadError.changed }
        for load in checked {
            // Includes the independently read contents digest, on every path.
            guard Self.validates(load, against: after, fallbackBefore: before), let path = load.request.path else {
                throw ChangesetReadError.changed
            }
            if let file = load.file {
                let publishable = Self.validates(load, against: after) ? file : file.stopping(.unsupportedEvidence)
                retain(publishable, path: path)
            } else { retain(nil, path: path) }
        }
        var metadata = ChangesetParsers.diff(Data())
        metadata.files = files.values.map(\.diff).sorted { $0.path.bytes.lexicographicallyPrecedes($1.path.bytes) }
        after.list = ChangesetPresentation.fileList(status: after.status, stats: after.stats, diff: metadata, hasHead: after.repository.head != nil && after.repository.branch != "HEAD")
        for i in after.list.files.indices {
            let summary = after.list.files[i]
            if let file = files[summary.path], ChangesetReviewRules.isSubmodule(diff: file.diff, summary: summary) { after.list.files[i].submodule = "S..." }
        }
        after.list.files.sort { $0.path.bytes.lexicographicallyPrecedes($1.path.bytes) }
        acceptedProbe = after
        return .init(probe: after, files: files, refresh: decision.state, emptyPaths: noNet, cachedRetainedBytes: retainedBytes)
    }

    private func content(directory: ReviewBytes, path: ReviewBytes?, base: String? = nil, revision: String? = nil,
                         side: ReviewSide? = nil, priority: Bool = false, ifPresent: Bool = false) async throws -> Data? {
        var request = ReviewCommandRequest(operation: ifPresent ? "comparisonContent" : "content", directory: directory)
        request.path = path; request.base = base; request.revision = revision; request.side = side
        let output = try await command(request, allowCapped: true, priority: priority)
        // Only a size cap disables full-file mode. Permission, missing-file
        // and symlink-ancestor failures invalidate the whole observation.
        if output.capped { DiagnosticLogStore.appendApp("changeset content capped side=\(side == .old ? "old" : "new") bytes=\(output.bytes.count)") }
        return output.capped ? nil : output.bytes
    }

    func reconcile(_ saved: ChangesetReaderState, result: ChangesetReadResult, previous: ReviewFingerprint? = nil) -> ChangesetReaderState {
        var next = saved
        let scopeChanged = saved.branch != nil && (saved.branch != result.probe.repository.branch || saved.head != result.probe.repository.head)
        func pathFor(_ path: ReviewBytes) -> ReviewBytes {
            result.probe.list.files.first { $0.originalPath == path && $0.change == "renamed" }?.path ?? path
        }
        func move(_ anchor: ReviewAnchor) -> (ReviewAnchor, Bool) {
            let path = pathFor(anchor.path)
            if anchor.resourceKind == "git-file" {
                var updated = anchor; updated.path = path
                return (updated, !result.probe.list.files.contains { $0.path == path })
            }
            if !scopeChanged, path == anchor.path,
               let signature = previous?.files.first(where: { $0.path == path })?.signature,
               result.probe.fingerprint.files.first(where: { $0.path == path })?.signature == signature {
                return (anchor, false)
            }
            guard let file = result.files[path] else { return (anchor, true) }
            guard let content = anchor.side == .old ? file.oldContent : file.newContent else {
                // Deferred full contents are not evidence that a loaded quote
                // disappeared. Match all quoted lines uniquely in parsed hunks.
                let candidates = file.diff.hunks.flatMap(\.lines).filter { anchor.side == .old ? $0.oldLine != nil : $0.newLine != nil }
                var matches: [Int] = []
                let count = anchor.quotedLines.count
                if count > 0, candidates.count >= count {
                    for i in 0...(candidates.count - count) {
                        let lines = Array(candidates[i..<(i + count)])
                        let numbers = lines.compactMap { anchor.side == .old ? $0.oldLine : $0.newLine }
                        if lines.map(\.content) == anchor.quotedLines, let first = numbers.first,
                           numbers == Array(first..<(first + count)) { matches.append(first) }
                    }
                }
                guard matches.count == 1, let start = matches.first else { return (anchor, true) }
                var moved = anchor; moved.path = anchor.side == .old ? (file.diff.oldPath ?? path) : path
                moved.startLine = start; moved.endLine = start + count - 1
                return (moved, false)
            }
            let anchorPath = anchor.side == .old ? (file.diff.oldPath ?? path) : path
            let moved = ReviewAnchoring.reanchor(anchor, path: anchorPath, contents: content)
            return (moved.anchor, moved.state != "anchored" && moved.state != "moved")
        }
        for i in next.drafts.indices {
            if scopeChanged { next.drafts[i].outdated = true; continue }
            let moved = move(next.drafts[i].comment.anchor)
            next.drafts[i].comment.anchor = moved.0
            next.drafts[i].outdated = next.drafts[i].outdated || moved.1
        }
        if let anchor = next.composer {
            let moved = move(anchor)
            if !scopeChanged && !moved.1 { next.composer = moved.0 }
            next.composerOutdated = next.composerOutdated || scopeChanged || moved.1
        }
        if let anchor = next.viewport {
            let moved = move(anchor)
            if !moved.1 { next.viewport = moved.0 }
            next.viewportOutdated = moved.1
        }
        // An unfinished comment parked on another file moves with its lines as
        // the open one does; it comes back marked outdated when they changed
        // (review finding: it came back on whatever line 40 had become).
        next.parked = next.parked?.map { entry in
            var entry = entry
            let moved = move(entry.anchor)
            if !scopeChanged && !moved.1 { entry.anchor = moved.0 }
            entry.outdated = entry.outdated || scopeChanged || moved.1
            entry.path = pathFor(entry.path)
            return entry
        }
        // A file that left the change set clears the selection; the model's
        // apply() picks the default (the tree's first file on wide layouts).
        next.selectedFile = next.selectedFile.map(pathFor).flatMap { path in
            result.probe.list.files.contains { $0.path == path } ? path : nil
        }
        next.branch = result.probe.repository.branch; next.head = result.probe.repository.head
        return next
    }

    func writeReview(document: ChangesetReviewDocument, expected: ReviewFingerprint, compare: String?, swapped: Bool = false) async throws -> String {
        let current = try await probe(directory: document.workingTree, compare: compare, swapped: swapped)
        guard ReviewRefreshPolicy.accepts(before: expected, after: current.fingerprint) else { throw ChangesetReadError.changed }
        let plan = try ReviewDelivery.write(document, timestamp: String(Int(Date().timeIntervalSince1970)), nonce: UUID().uuidString)
        try await acquire(priority: true)
        let result: ChangesetExecOutput
        do { result = try await execute(plan.shell, 8192); release(priority: true) }
        catch { release(priority: true); throw error }
        guard result.exitCode == 0, result.stdout.last == 0, result.stdout.dropLast().allSatisfy({ $0 != 0 }),
              let path = String(data: result.stdout.dropLast(), encoding: .utf8), path.hasPrefix("/") else {
            throw ChangesetReadError.remote(String(decoding: result.stderr, as: UTF8.self))
        }
        return path
    }
}
