import Foundation
import TesseraArtifactsCore

/// v1 stateless request/response codec. Raw Git fields use Codable Data/base64;
/// never pass decoded remote text across JNI as a filename. Unknown operations,
/// unsupported versions, malformed input and undersized output return -1.
private struct ChangesetABIRequest: Decodable {
    var version: Int
    var operation: String
    var checkedDiff: ReviewCheckedDiff?
    var acceptedHead: String?
    var expected: Data?
    var originalExpected: Data?
    var stableInterpretation: Bool?
    var offset: Int?
    var prefixChecksum: UInt32?
    var firstHunkIndex: Int?
    var nextHunkOffset: Int?
    var continuation: ReviewHunkContinuation?
    var previousStatus: ChangesetStatus?
    var lookaheadComplete: Bool?
    var command: ReviewCommandRequest?
    var status: ChangesetStatus?
    var stats: [ChangesetNumstat]?
    var diff: ReviewDiff?
    var hasHead: Bool?
    var head: String?
    var chosen: String?
    var swapped: Bool?
    var bytes: Data?
    var capped: Bool?
    var maximumBytes: Int?
    var file: ReviewDiffFile?
    var files: [ReviewDiffFile]?
    var hunk: ReviewHunk?
    var oldContents: Data?
    var newContents: Data?
    var anchor: ReviewAnchor?
    var paths: [ReviewBytes]?
    var path: ReviewBytes?
    var overallNote: String?
    var document: ChangesetReviewDocument?
    var timestamp: String?
    var nonce: String?
    var pointerPath: String?
    var agents: [ReviewAgent]?
    var host: String?
    var workingTree: ReviewBytes?
    var worktrees: [ReviewWorktree]?
    var refreshState: ReviewRefreshState?
    var nowMillis: Int64?
    var visible: Bool?
    var fingerprint: ReviewFingerprint?
    var failed: Bool?
    var targets: [ReviewChangeTarget]?
    var current: ReviewChangeTarget?
    var fileIndex: Int?
    var fileCount: Int?
    var forward: Bool?
    var scope: String?
    var statusBytes: Data?
    var numstatBytes: Data?
    var contentHash: Data?
    var fingerprints: [ReviewFileFingerprint]?
    var complete: Bool?
    var afterFingerprint: ReviewFingerprint?
    /// status/numstat parse budget for assembled list pages (absent: the v1
    /// single-shot limits of 512 entries / 96 KiB).
    var maximumEntries: Int?
    var listPage: ReviewListPage?
    /// Assembly state without its accumulated bytes; the caller keeps those.
    var assembly: ReviewListAssembly?
    var exitCode: Int?
    var stderr: Data?
    var timedOut: Bool?
    /// command: opt into fingerprint/untracked-numstat batches up to batchLimit.
    var batchPaths: Int?
    /// decodeFingerprints: the batch bound the command was built with.
    var maximumPaths: Int?
    var fileInputs: [ChangesetABIFileFingerprintInput]?
}
/// One fileFingerprint input; a batch computes each independently.
private struct ChangesetABIFileFingerprintInput: Decodable {
    var path: ReviewBytes
    var statusBytes: Data
    var numstatBytes: Data
    var contentHash: Data
}
private struct ChangesetABIResponse: Encodable {
    var version = 1
    var command: ReviewHostCommand?
    var checkedDiff: ReviewCheckedDiff?
    var validation: ReviewCheckedValidation?
    var page: ReviewDiffPage?
    var output: ReviewCommandOutput?
    var status: ChangesetStatus?
    var stats: [ChangesetNumstat]?
    var diff: ReviewDiff?
    var repository: ReviewRepository?
    var worktrees: [ReviewWorktree]?
    var branches: [ReviewBranch]?
    var rows: [ReviewPairedRow]?
    var stream: ReviewLineStream?
    var targets: [ReviewChangeTarget]?
    var target: ReviewChangeTarget?
    var fileIndex: Int?
    var anchor: ReviewAnchorResult?
    var groups: ReviewAgentGroups?
    var refresh: ReviewRefreshDecision?
    var preview: ChangesetReviewPreview?
    var documentBytes: Data?
    var write: ReviewWritePlan?
    var message: String?
    var fingerprint: ReviewFingerprint?
    var pathFingerprints: [ReviewPathFingerprint]?
    var fileFingerprint: ReviewFileFingerprint?
    var fileList: ReviewFileList?
    var comparisonRange: ReviewComparisonRange?
    var scopeKey: String?
    var accepted: Bool?
    var interpretationChanged: Bool?
    var listPage: ReviewListPage?
    /// listPage: the producer's status when the host printed no frame.
    var exitCode: Int?
    /// listAssemblyAppend: `bytes` holds only the whole records this page added.
    var assembly: ReviewListAssembly?
    var step: ReviewListAssembly.Step?
    var omittedEntries: Int?
    var hostProblem: ReviewHostProblem?
    var gitVersion: String?
    var gitTooOld: Bool?
    var fileFingerprints: [ReviewFileFingerprint]?
}
/// Validate the bounded JSON tree before typed decoding. This also checks
/// ignored/unknown fields, so no operation can bypass string/collection limits.
enum ChangesetABIBounds {
    static let payload = 1_048_576
    /// Operations whose inputs carry a whole change-set list: up to
    /// ChangesetCommands.maximumListedEntries status entries, their numstats
    /// and the untracked counts a reader adds (fileList, fingerprints, refresh
    /// decisions and the snapshot checks). Only these, and the outputs of
    /// status/numstat parses of assembled list pages, get the list budget;
    /// every other operation keeps the 1 MiB / 1536-element / 20,000-node bounds.
    static let listOperations: Set<String> = ["fileList", "fingerprint", "refresh", "acceptRefresh", "interpretationChanged", "validateCheckedDiff"]
    static let listPayload = 16 * 1_048_576
    static let listElements = ChangesetCommands.maximumListedEntries + 1_024
    static let listNodes = 400_000
    /// Assembled status/numstat bytes given to `fingerprint`.
    static let listRawBytes = 8 * 1_048_576
    /// A list page's hex wire (2 * cap + 256 bytes) must fit one 98,368-byte
    /// `bytes` field, so ABI callers page with at most this many bytes.
    static let maximumListPageBytes = 32_000
    /// ReviewHostProblem.classify reads at most this much stderr.
    static let maximumStderrBytes = 16_384
    /// The operations Core pages by offset (ChangesetCommands.listPage).
    static let listPagedOperations: Set<String> = ["status", "numstat", "worktrees"]
    static func listPageRequest(_ request: ReviewCommandRequest) -> Bool {
        listPagedOperations.contains(request.operation) && request.offset != nil
            && request.maximumBytes.map { (1...maximumListPageBytes).contains($0) } == true
    }
    /// Decoding bypasses the assembly's initializer: bound every counter so
    /// append can neither trap on overflow nor carry accumulated bytes.
    static func valid(_ assembly: ReviewListAssembly) -> Bool {
        listPagedOperations.contains(assembly.operation) && assembly.bytes.isEmpty
            && (1...ChangesetCommands.maximumListedEntries).contains(assembly.maximumEntries)
            && (0...assembly.maximumEntries).contains(assembly.entries)
            && (0...1_000_000_000).contains(assembly.totalEntries) && (0...1_000_000_000).contains(assembly.nextOffset)
            && (0...64).contains(assembly.restarts)
    }
    static func valid(_ page: ReviewListPage) -> Bool {
        listPagedOperations.contains(page.operation) && (0...1_000_000_000).contains(page.offset)
            && (0...1_000_000_000).contains(page.totalBytes) && (page.totalEntries.map { (0...1_000_000_000).contains($0) } ?? true)
            && page.bytes.count <= ChangesetCommands.maximumBytes
    }
    static func input(_ data: Data) -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let operation = (json as? [String: Any])?["operation"] as? String
        let list = operation.map(listOperations.contains) ?? false
        guard data.count <= (list ? listPayload : payload) else { return nil }
        var nodes = 0
        func check(_ value: Any, key: String = "", parent: String = "", depth: Int = 0) -> Bool {
            nodes += 1
            guard nodes <= (list ? listNodes : 20_000), depth <= 32 else { return false }
            if let object = value as? [String: Any] {
                return object.allSatisfy { $0.key.utf8.count <= 128 && check($0.value, key: $0.key, parent: key, depth: depth + 1) }
            }
            if let array = value as? [Any] {
                return array.count <= (list ? listElements : 1536) && array.allSatisfy { check($0, key: key, parent: parent, depth: depth + 1) }
            }
            guard let string = value as? String else { return true }
            if key == "bytes" || ["oldContents", "newContents", "statusBytes", "numstatBytes", "contentHash", "before", "after", "originalBefore", "originalAfter", "statusBefore", "statusAfter", "patch", "expected", "originalExpected", "stderr"].contains(key) {
                let paths = ["path", "oldPath", "newPath", "originalPath", "paths", "originalPaths", "directory", "workingTree", "cwd", "gitDirectory", "commonDirectory"]
                let rawLimit = paths.contains(parent) ? 4096
                    : (["quotedLines", "contextBefore", "contextAfter"].contains(parent) ? 16_384
                       : (key == "stderr" ? maximumStderrBytes
                          : (list && parent == "" && ["statusBytes", "numstatBytes"].contains(key) ? listRawBytes
                             : (key == "bytes" && parent == "" && operation == "decodeCheckedDiff" ? 327_936 : 98_368))))
                guard string.utf8.count <= 4 * ((rawLimit + 2) / 3),
                      let decoded = Data(base64Encoded: string), decoded.count <= rawLimit else { return false }
                return true
            }
            let fileID = key == "fileID" || (key == "id" && ["file", "files"].contains(parent))
            let limit = fileID ? 128 : (["id", "hunkID", "lineID"].contains(key) ? 256
                : (["text", "overallComment", "overallNote"].contains(key) ? 16_384 : 4096))
            return string.utf8.count <= limit
        }
        // Decode precisely the object that passed validation. Foundation's two
        // JSON implementations need not choose the same duplicate-key value.
        guard check(json), let canonical = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes]),
              canonical.count <= (list ? listPayload : payload) else { return nil }
        return canonical
    }
    /// Conservative encoded-size budget, traversed without building JSON or
    /// replicated prefixes. All response types use synthesized Codable except
    /// ReviewBytes, whose computed preview is explicitly accounted for here.
    static func outputFits<T>(_ value: T, maximum: Int = payload) -> Bool {
        var remaining = maximum
        func spend(_ count: Int) -> Bool {
            guard count <= remaining else { return false }; remaining -= count; return true
        }
        func visit(_ value: Any, depth: Int = 0) -> Bool {
            guard depth <= 32 else { return false }
            if let bytes = value as? ReviewBytes {
                return spend(32 + 4 * ((bytes.bytes.count + 2) / 3)) && visit(bytes.preview, depth: depth + 1)
            }
            if let bytes = value as? Data { return spend(2 + 4 * ((bytes.count + 2) / 3)) }
            if let text = value as? String {
                var count = 2
                for byte in text.utf8 {
                    count += byte < 32 ? 6 : ((byte == 34 || byte == 92) ? 2 : 1)
                    if count > remaining { return false }
                }
                return spend(count)
            }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                return mirror.children.first.map { visit($0.value, depth: depth + 1) } ?? spend(4)
            }
            // Primitive and raw-enum JSON representations fit in 32 bytes.
            if mirror.children.isEmpty { return spend(32) }
            guard spend(2) else { return false }
            for child in mirror.children {
                guard spend(5 + (child.label?.utf8.count ?? 0)), visit(child.value, depth: depth + 1) else { return false }
            }
            return true
        }
        return visit(value)
    }
}

@_cdecl("tessera_changeset_review_v1")
public func tesseraChangesetReviewV1(
    requestBytes: UnsafePointer<UInt8>?, requestCount: Int,
    outputBytes: UnsafeMutablePointer<UInt8>?, outputCapacity: Int
) -> Int32 {
    // input() keeps every operation outside listOperations at 1 MiB.
    guard let raw = SharedABI.requiredData(requestBytes, requestCount, maximum: ChangesetABIBounds.listPayload), let data = ChangesetABIBounds.input(raw),
          let r = try? JSONDecoder().decode(ChangesetABIRequest.self, from: data), r.version == 1 else { return -1 }
    var result = ChangesetABIResponse()
    // Parsing one assembled page can describe up to its byte cap in entries.
    let listOutput = ChangesetABIBounds.listOperations.contains(r.operation)
        || (["status", "numstat"].contains(r.operation) && r.maximumEntries != nil)
    let outputLimit = listOutput ? ChangesetABIBounds.listPayload : ChangesetABIBounds.payload
    do {
        switch r.operation {
        case "comparisonRange":
            guard let head = r.head, let chosen = r.chosen, let swapped = r.swapped else { return -1 }
            result.comparisonRange = ReviewComparisonRange(head: head, chosen: chosen, swapped: swapped)
        case "fileList":
            guard let stats = r.stats, let hasHead = r.hasHead else { return -1 }
            result.fileList = ChangesetPresentation.fileList(status: r.status, stats: stats, diff: r.diff, hasHead: hasHead)
        case "scopeKey":
            guard let host = r.host, let path = r.workingTree else { return -1 }
            result.scopeKey = ReviewIdentity.workingTreeKey(host: host, path: path)
        case "acceptRefresh":
            guard let before = r.fingerprint, let after = r.afterFingerprint else { return -1 }
            result.accepted = ReviewRefreshPolicy.accepts(before: before, after: after)
        case "interpretationChanged":
            guard let current = r.afterFingerprint, let status = r.status else { return -1 }
            result.interpretationChanged = ChangesetCommands.interpretationChanged(from: r.fingerprint, to: current,
                previousStatus: r.previousStatus, currentStatus: status)
        case "command":
            guard let command = r.command else { return -1 }
            // A status/numstat page must decode through listPage; refuse caps
            // whose wire could not cross back in one bounded request.
            if command.offset != nil && ChangesetABIBounds.listPagedOperations.contains(command.operation) {
                guard ChangesetABIBounds.listPageRequest(command) else { return -1 }
            }
            if let batch = r.batchPaths {
                guard (1...ChangesetCommands.maximumBatchPaths).contains(batch) else { return -1 }
                result.command = try ChangesetCommands.build(command, batchPaths: batch)
            } else { result.command = try ChangesetCommands.build(command) }
        case "listPage":
            // A failed producer prints its status instead of a frame.
            guard let bytes = r.bytes, let command = r.command, ChangesetABIBounds.listPageRequest(command) else { return -1 }
            if let code = ChangesetCommands.listPageExitCode(bytes) { result.exitCode = code }
            else { result.listPage = try ChangesetCommands.decodeListPage(bytes, request: command) }
        case "listAssemblyAppend":
            guard var assembly = r.assembly, let page = r.listPage,
                  ChangesetABIBounds.valid(assembly), ChangesetABIBounds.valid(page) else { return -1 }
            result.step = try assembly.append(page)
            result.omittedEntries = assembly.omittedEntries
            result.assembly = assembly
        case "classifyHostProblem":
            result.hostProblem = ReviewHostProblem.classify(exitCode: r.exitCode, stderr: r.stderr ?? Data(), timedOut: r.timedOut ?? false)
        case "gitVersion":
            guard let bytes = r.bytes else { return -1 }
            result.gitVersion = ReviewHostProblem.gitVersion(bytes)
            result.gitTooOld = result.gitVersion.map(ReviewHostProblem.isTooOld)
        case "fileFingerprints":
            guard let inputs = r.fileInputs else { return -1 }
            result.fileFingerprints = inputs.map {
                ReviewRefreshPolicy.fileFingerprint(path: $0.path, status: $0.statusBytes, numstat: $0.numstatBytes, contentHash: $0.contentHash)
            }
        case "decodeCheckedDiff":
            guard let bytes = r.bytes, let command = r.command else { return -1 }
            result.checkedDiff = try ChangesetCommands.decodeCheckedDiff(bytes, request: command)
        case "validateCheckedDiff":
            guard let value = r.checkedDiff, let command = r.command, let status = r.status, let expected = r.expected else { return -1 }
            result.validation = ChangesetCommands.validateCheckedDiff(value, request: command, acceptedHead: r.acceptedHead,
                acceptedStatus: status, expected: expected, originalExpected: r.originalExpected, stableInterpretation: r.stableInterpretation ?? false)
        case "diffPage":
            guard let bytes = r.bytes, bytes.count <= ChangesetCommands.maximumBytes,
                  r.file?.hunks.isEmpty ?? true else { return -1 }
            result.page = try ChangesetParsers.diffPage(bytes, capped: r.capped ?? false, offset: r.offset ?? 0,
                file: r.file, firstHunkIndex: r.firstHunkIndex ?? 0, nextHunkOffset: r.nextHunkOffset, lookaheadComplete: r.lookaheadComplete ?? false, continuation: r.continuation, prefixChecksum: r.prefixChecksum)
        case "decodeOutput":
            guard let bytes = r.bytes, let cap = r.maximumBytes else { return -1 }; result.output = try ChangesetCommands.decodeOutput(bytes, maximumBytes: cap)
        case "decodeFingerprints":
            guard let bytes = r.bytes, let paths = r.paths else { return -1 }
            if let limit = r.maximumPaths {
                guard (1...ChangesetCommands.maximumBatchPaths).contains(limit) else { return -1 }
                result.pathFingerprints = try ChangesetCommands.decodeFingerprints(bytes, paths: paths, maximumPaths: limit)
            } else { result.pathFingerprints = try ChangesetCommands.decodeFingerprints(bytes, paths: paths) }
        case "status":
            guard let bytes = r.bytes else { return -1 }
            if let entries = r.maximumEntries {
                // Whole records of assembled list pages, parsed page by page.
                let cap = r.maximumBytes ?? ChangesetCommands.maximumBytes
                guard (1...ChangesetCommands.maximumListedEntries).contains(entries), (1...ChangesetCommands.maximumBytes).contains(cap) else { return -1 }
                result.status = ChangesetParsers.status(bytes, capped: r.capped ?? false, maximumEntries: entries, maximumBytes: cap)
            } else { result.status = ChangesetParsers.status(bytes, capped: r.capped ?? false) }
        case "numstat":
            guard let bytes = r.bytes, r.capped != true else { return -1 }
            if let entries = r.maximumEntries {
                let cap = r.maximumBytes ?? ChangesetCommands.maximumBytes
                guard (1...ChangesetCommands.maximumListedEntries).contains(entries), (1...ChangesetCommands.maximumBytes).contains(cap) else { return -1 }
                result.stats = try ChangesetParsers.numstat(bytes, maximumEntries: entries, maximumBytes: cap)
            } else { result.stats = try ChangesetParsers.numstat(bytes) }
        case "diff":
            guard let bytes = r.bytes else { return -1 }; result.diff = ChangesetParsers.diff(bytes, capped: r.capped ?? false)
        case "repository":
            guard let bytes = r.bytes, r.capped != true else { return -1 }; result.repository = try ChangesetParsers.repository(bytes)
        case "worktrees":
            guard let bytes = r.bytes, r.capped != true else { return -1 }; result.worktrees = try ChangesetParsers.worktrees(bytes)
        case "branches":
            guard let bytes = r.bytes, r.capped != true else { return -1 }; result.branches = try ChangesetParsers.branches(bytes)
        case "pairedRows":
            guard let hunk = r.hunk else { return -1 }; result.rows = ChangesetPresentation.pairedRows(hunk)
        case "changes":
            guard let file = r.file else { return -1 }; result.stream = ChangesetPresentation.changes(file)
        case "fullFile":
            guard let file = r.file, let old = r.oldContents, let new = r.newContents, r.capped != true else { return -1 }
            result.stream = try ChangesetPresentation.fullFile(file, old: old, new: new)
        case "changeIndex":
            guard let files = r.files else { return -1 }; result.targets = ChangesetPresentation.changeIndex(files)
        case "step":
            guard let targets = r.targets, let index = r.fileIndex, let forward = r.forward else { return -1 }
            result.target = ChangesetPresentation.step(targets, current: r.current, fileIndex: index, forward: forward)
        case "stepFile":
            guard let count = r.fileCount, let index = r.fileIndex, let forward = r.forward else { return -1 }
            result.fileIndex = ChangesetPresentation.stepFile(count: count, current: index, forward: forward)
        case "reanchor":
            guard let anchor = r.anchor, let path = r.path, let contents = r.bytes else { return -1 }
            result.anchor = ReviewAnchoring.reanchor(anchor, path: path, contents: contents)
        case "preview":
            guard let document = r.document, let note = r.overallNote else { return -1 }
            result.preview = document.preview(overallNote: note)
        case "document":
            guard let document = r.document, ChangesetABIBounds.outputFits(document, maximum: ChangesetCommands.defaultMaximumBytes) else { return -1 }; result.documentBytes = try document.json()
        case "write":
            guard let document = r.document, ChangesetABIBounds.outputFits(document, maximum: ChangesetCommands.defaultMaximumBytes), let timestamp = r.timestamp, let nonce = r.nonce else { return -1 }
            result.write = try ReviewDelivery.write(document, timestamp: timestamp, nonce: nonce)
        case "pointer":
            guard let path = r.pointerPath else { return -1 }; result.message = try ReviewDelivery.pointer(path: path)
        case "agents":
            guard let agents = r.agents, let host = r.host, let workingTree = r.workingTree, let worktrees = r.worktrees else { return -1 }
            result.groups = ReviewAgentPicker.groups(agents: agents, host: host, workingTree: workingTree, worktrees: worktrees)
        case "refresh":
            guard let state = r.refreshState, let now = r.nowMillis, let visible = r.visible else { return -1 }
            result.refresh = ReviewRefreshPolicy.decide(state: state, nowMillis: now, visible: visible, observed: r.fingerprint, failed: r.failed ?? false)
        case "fingerprint":
            guard let scope = r.scope, let status = r.statusBytes, let stats = r.numstatBytes, let files = r.fingerprints, let complete = r.complete else { return -1 }
            result.fingerprint = ReviewRefreshPolicy.fingerprint(scope: scope, status: status, numstat: stats, files: files, complete: complete)
        case "fileFingerprint":
            guard let path = r.path, let status = r.statusBytes, let stats = r.numstatBytes, let hash = r.contentHash else { return -1 }
            result.fileFingerprint = ReviewRefreshPolicy.fileFingerprint(path: path, status: status, numstat: stats, contentHash: hash)
        default: return -1
        }
    } catch { return -1 }
    guard ChangesetABIBounds.outputFits(result, maximum: outputLimit), let encoded = try? SharedABI.encoder.encode(result),
          encoded.count <= outputLimit else { return -1 }
    return SharedABI.copyOut([UInt8](encoded), outputBytes, outputCapacity)
}
