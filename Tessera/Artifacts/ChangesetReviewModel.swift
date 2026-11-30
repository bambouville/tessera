import Foundation
import Observation
import TesseraArtifactsCore
import UIKit

extension ArtifactsTarget {
    private static let reviewMarker = "tessera.changeset-review:"
    static func changeset(host: String, directory: ReviewBytes) -> Self {
        .change(path: directory.text, diff: reviewMarker + ReviewIdentity.workingTreeKey(host: host, path: directory),
                summary: reviewMarker + directory.bytes.base64EncodedString())
    }
    var changesetDirectory: ReviewBytes? {
        guard case let .change(_, _, summary) = self, summary.hasPrefix(Self.reviewMarker),
              let bytes = Data(base64Encoded: String(summary.dropFirst(Self.reviewMarker.count))),
              bytes.first == 47, bytes.count <= 4096, !bytes.contains(0) else { return nil }
        return ReviewBytes(bytes)
    }
}

enum ChangesetReviewKey: Equatable {
    case nextChange, previousChange, nextFile, previousFile, layout, fullFile, viewed, comment, escape, fileStart, fileEnd
    /// `command`: ⌘ with no other modifier. ⌘↑ and ⌘↓ go to the file's start
    /// and end, as in Safari; Home and End do too (peer D-11: nothing reached
    /// the end of a 40,000-line file that is one change).
    static func route(_ key: String, editing: Bool, modified: Bool, command: Bool = false, agentCenter: Bool) -> Self? {
        if command && !editing { return key == "up" ? .fileStart : key == "down" ? .fileEnd : nil }
        guard !modified else { return nil }
        if key == "escape" { return .escape }
        guard !editing else { return nil }
        switch key {
        case "j", "down": return .nextChange
        case "k", "up": return .previousChange
        case "]": return .nextFile
        case "[": return .previousFile
        case "u": return .layout
        case "f": return .fullFile
        case "v": return .viewed
        case "c": return agentCenter ? .comment : nil
        case "home": return .fileStart
        case "end": return .fileEnd
        default: return nil
        }
    }
}

enum ChangesetReviewRules {
    static func showsNavigation(agentCenter: Bool, hasComposer: Bool) -> Bool { !(agentCenter && hasComposer) }

    static func collapsed(_ file: ReviewFileSummary) -> Bool {
        let name = file.path.text.lowercased()
        return name.hasSuffix(".lock") || name.hasSuffix("-lock.json") || name.hasSuffix("-lock.yaml") ||
            name.hasSuffix(".min.js") || name.hasSuffix(".min.css") || name.hasSuffix(".generated.swift")
    }
    static func statusGlyph(_ change: String) -> String {
        switch change {
        case "added": return "A"
        case "deleted": return "D"
        case "renamed": return "R"
        case "copied": return "C"
        case "untracked": return "?"
        case "conflicted": return "!"
        default: return "M"
        }
    }
    /// The next row to bring on screen while walking a long list to `target`
    /// from the rows shown (their indices): a screenful past the nearest one,
    /// or nil once the target shows. With nothing shown, the target itself.
    static func listStep(shown: [Int], target: Int) -> (index: Int, forward: Bool)? {
        if shown.contains(target) { return nil }
        guard let nearest = shown.min(by: { abs($0 - target) < abs($1 - target) }) else { return (target, true) }
        let step = max(1, shown.count)
        return nearest < target ? (min(target, nearest + step), true) : (max(target, nearest - step), false)
    }
    /// A path as a list row shows it: Git allows tabs and newlines in names,
    /// and drawn raw they left a gap or cut the row short. Shown escaped, as
    /// `git status` quotes them; other control characters as their symbols.
    static func displayPath(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return text }
        var shown = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09: shown += "\\t"
            case 0x0A: shown += "\\n"
            case 0x0D: shown += "\\r"
            case 0x00..<0x20: shown.unicodeScalars.append(Unicode.Scalar(0x2400 + scalar.value)!)
            case 0x7F: shown += "\u{2421}"
            default: shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }
    static func isSubmodule(diff: ReviewDiffFile, summary: ReviewFileSummary) -> Bool {
        summary.submodule != nil || diff.headers.contains {
            let header = $0.text
            return header.hasSuffix(" 160000") && (header.hasPrefix("index ") || header.hasPrefix("old mode ") || header.hasPrefix("new mode ") || header.hasPrefix("new file mode ") || header.hasPrefix("deleted file mode "))
        }
    }
    static func canProbe(visible: Bool, foreground: Bool, inFlight: Bool, sending: Bool) -> Bool {
        visible && foreground && !inFlight && !sending
    }
    static func entryVisible(repository: ReviewRepository?, live: Bool) -> Bool { repository != nil && live }
    static func canSplit(width: CGFloat) -> Bool { width >= 680 }
    /// A file row's (or the list's) added or removed line count, or nil to
    /// hide it: mode, rename and submodule rows change no lines, and "+0 −0"
    /// read as noise. Uncounted files (nil) show nothing either.
    static func lineCount(_ value: Int?, removed: Bool) -> String? {
        guard let value, value > 0 else { return nil }
        return (removed ? "−" : "+") + String(value)
    }
    /// A comment card's heading: "plain.txt:2", a range "plain.txt:2–4", a
    /// removed-side range marked "(−)" as the composer marks it; a comment
    /// on the whole file is its path alone.
    /// One comment's text is capped at 16 KiB of UTF-8, as on Android.
    static func commentTooLong(_ text: String) -> Bool { text.utf8.count > 16_384 }
    static func commentLocation(_ anchor: ReviewAnchor) -> String {
        let path = displayPath(anchor.path.text)
        guard anchor.resourceKind != "git-file" else { return path }
        let lines = anchor.startLine == anchor.endLine ? "\(anchor.startLine)" : "\(anchor.startLine)–\(anchor.endLine)"
        return path + ":" + lines + (anchor.side == .old ? " (−)" : "")
    }
    /// Where the open file's comments end, by side, for the diff gutter's
    /// mark: each line maps to the first comment ending on it. File comments
    /// have no line, and outdated ones may point at lines that moved, so
    /// neither marks a line.
    static func commentMarks(_ drafts: [ChangesetDraft]) -> ChangesetCommentMarks {
        var marks = ChangesetCommentMarks()
        for draft in drafts where !draft.outdated && draft.comment.anchor.resourceKind != "git-file" {
            let anchor = draft.comment.anchor
            if anchor.side == .old {
                if marks.old[anchor.endLine] == nil { marks.old[anchor.endLine] = draft.id }
            } else if marks.new[anchor.endLine] == nil { marks.new[anchor.endLine] = draft.id }
        }
        return marks
    }
    /// The comment a line's gutter marks. A split cell reads its own side; the
    /// unified column shows a removed line by its old number, any other line
    /// by its new one, and a context line also carries a comment written on
    /// its old side in the split layout.
    static func commentMark(_ marks: ChangesetCommentMarks, kind: ReviewLineKind, oldLine: Int?, newLine: Int?, side: ReviewSide?) -> String? {
        let old = oldLine.flatMap { marks.old[$0] }, new = newLine.flatMap { marks.new[$0] }
        switch side {
        case .old?: return old
        case .new?: return new
        case nil: return kind == .deletion ? old : kind == .addition ? new : new ?? old
        }
    }
    /// An agent as the send sheet names it: "lead · Claude Code", or the
    /// title alone when its kind is unknown.
    static func agentLabel(title: String, detail: String) -> String {
        let kind = detail.trimmingCharacters(in: .whitespaces)
        return kind.isEmpty ? title : title + " · " + kind
    }
}

/// Line number → comment ID, per side; built once per render of the open file.
struct ChangesetCommentMarks: Equatable {
    var old: [Int: String] = [:]
    var new: [Int: String] = [:]
}

/// One payload drives presentation, so the first sheet render has its document.
struct ChangesetPreparedReview: Identifiable {
    let id = UUID()
    let document: ChangesetReviewDocument
    let fingerprint: ReviewFingerprint
    /// The document has no recipient, so the To field can change it alone,
    /// even while a background read refuses a fresh preparation.
    var recipientID: String?
    let overallDraft: String

    func document(overallNote: String) -> ChangesetReviewDocument {
        var result = document
        // Preserve the generated disclaimer, replacing only the user's note.
        result.overallComment = String(document.overallComment.dropLast(overallDraft.count)) + overallNote
        return result
    }
}

extension ChangesetReviewPreview.Failure {
    var message: String {
        switch self {
        case .empty: return String(localized: "Add a comment or note first")
        case .tooLarge: return String(localized: "This review is too large to send")
        case .invalid: return String(localized: "This review contains an invalid comment")
        case .unsupportedVersion: return String(localized: "This review version is not supported")
        }
    }
}

struct ChangesetDraft: Codable, Equatable, Identifiable, Sendable {
    var comment: ReviewComment
    var outdated = false
    var id: String { comment.id }
}

struct ChangesetPendingDelivery: Codable, Equatable, Sendable {
    var id = UUID()
    var recipientID: String
    var path: String
    var document: ChangesetReviewDocument
    var note: String
    var commentIDs: Set<String> { Set(document.comments.map(\.id)) }
}

struct ChangesetReaderState: Codable, Equatable, Sendable {
    var selectedFile: ReviewBytes?
    var viewport: ReviewAnchor?
    var viewportOutdated = false
    var drafts: [ChangesetDraft] = []
    var viewed: [String: String] = [:]
    var compare: String?
    var compareSwapped: Bool?
    var split = false
    var filesHidden = false
    var fullFile = false
    var wrap: Bool?
    var branch: String?
    var head: String?
    var composer: ReviewAnchor?
    var composerText = ""
    var composerOutdated = false
    var overallNote = ""
    /// Unfinished comments left on other files, oldest first. Optional so a
    /// review saved before it existed still decodes.
    var parked: [ChangesetParkedComposer]?
    var pendingDelivery: ChangesetPendingDelivery?
}

/// A comment someone was writing when they opened another file. It comes back,
/// text and all, when that file opens again (as on Android).
struct ChangesetParkedComposer: Codable, Equatable, Sendable {
    static let limit = 64
    /// The whole review saves as one file of at most 1 MiB; past that every
    /// save fails, drafts included. Parked comments keep within a quarter.
    static let byteBudget = 262_144
    var path: ReviewBytes
    var anchor: ReviewAnchor
    var text: String
    var outdated: Bool
    /// About what it adds to the saved review: quoted lines are stored twice
    /// (bytes and a preview), and base64 grows bytes by a third.
    var estimatedBytes: Int {
        let lines = anchor.quotedLines + anchor.contextBefore + anchor.contextAfter
        return text.utf8.count + lines.reduce(0) { $0 + $1.bytes.count * 3 } + 256
    }
    /// The newest last; the oldest go first past the count or the byte budget,
    /// never the one just parked.
    static func capped(_ parked: [Self]) -> [Self] {
        var parked = Array(parked.suffix(limit))
        var total = parked.reduce(0) { $0 + $1.estimatedBytes }
        while parked.count > 1, total > byteBudget { total -= parked.removeFirst().estimatedBytes }
        return parked
    }
}

/// Serialized independently beside the browser manifest: the shared tab schema
/// stays interoperable, while app drafts keep exact bytes and protected storage.
actor ChangesetDraftFile {
    let url: URL
    private var unavailable = false
    var restorePending: Bool { unavailable }
    private var savedRevision: UInt64 = 0
    init(url: URL) { self.url = url }
    func load() -> ChangesetReaderState? {
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 1_048_576 else { unavailable = true; return nil }
            let state = try JSONDecoder().decode(ChangesetReaderState.self, from: data)
            unavailable = false
            return state
        } catch {
            let e = error as NSError
            unavailable = !(e.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code))
            return nil
        }
    }
    func save(_ state: ChangesetReaderState, revision: UInt64 = 0) {
        guard !unavailable, !Task.isCancelled, revision >= savedRevision else { return }
        do { try saveDelivery(state, revision: revision) }
        catch { NSLog("Changes: could not save draft: %@", error.localizedDescription) }
    }
    func saveDelivery(_ state: ChangesetReaderState, revision: UInt64) throws {
        guard !unavailable, revision >= savedRevision else { throw DocumentReviewError.persistence }
        let data = try JSONEncoder().encode(state)
        guard data.count <= 1_048_576 else { throw DocumentReviewError.saveLimit }
        try ArtifactsStateFile.prepareDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try ArtifactsStateFile.protect(url)
        savedRevision = revision
    }
}

/// A depth-first projection of the loaded Git paths. Byte identities are
/// preserved even when two names have the same display text.
struct ChangesetFileTree {
    struct Row: Identifiable {
        enum Entry {
            case folder(ReviewBytes)
            case file(Int)
        }
        let id: String
        let entry: Entry
        let name: String
        let depth: Int
        let parent: Int?
    }

    /// A folder keeps its parent, not its path: a path per folder grew with
    /// the square of the depth, and only the rows shown need one.
    private struct Directory {
        let name: ReviewBytes
        let parent: Int?
        var children: [ReviewBytes: Int] = [:]
        var files: [(name: ReviewBytes, index: Int)] = []
    }

    private(set) var rows: [Row] = []
    private(set) var fileOrder: [ReviewBytes] = []
    private var fileRows: [ReviewBytes: Int] = [:]
    private var filePositions: [ReviewBytes: Int] = [:]
    private(set) var additions = 0
    private(set) var deletions = 0

    init(_ files: [ReviewFileSummary]) {
        let root = ReviewBytes("")
        var directories = [Directory(name: root, parent: nil)]
        for (index, file) in files.enumerated() {
            additions += file.additions ?? 0
            deletions += file.deletions ?? 0
            var segments = file.path.bytes.split(separator: 47)
            guard let basename = segments.popLast() else { continue }
            var directory = 0
            for segment in segments {
                let name = ReviewBytes(Data(segment))
                if let existing = directories[directory].children[name] {
                    directory = existing
                } else {
                    let child = directories.count
                    directories[directory].children[name] = child
                    directories.append(.init(name: name, parent: directory))
                    directory = child
                }
            }
            directories[directory].files.append((ReviewBytes(Data(basename)), index))
        }

        enum Entry { case directory(Int), file(ReviewBytes, Int) }
        var pending: [(entry: Entry, depth: Int, parent: Int?)] = [(.directory(0), 0, nil)]
        while let item = pending.popLast() {
            switch item.entry {
            case let .directory(index):
                var directory = directories[index]
                var depth = item.depth
                var parent = item.parent
                if index != 0 {
                    var name = directory.name.text
                    // Keep the first segment's identity if another page
                    // turns part of this compact chain into its own row.
                    let path = Self.path(of: index, in: directories)
                    while directory.files.isEmpty, directory.children.count == 1, let child = directory.children.values.first {
                        directory = directories[child]
                        name += "/" + directory.name.text
                    }
                    parent = rows.count
                    rows.append(.init(id: "folder:" + path.bytes.base64EncodedString(),
                                      entry: .folder(path), name: name, depth: depth, parent: item.parent))
                    depth += 1
                }
                for file in directory.files.sorted(by: { Self.less($0.name, $1.name) }).reversed() {
                    pending.append((.file(file.name, file.index), depth, parent))
                }
                for child in directory.children.sorted(by: { Self.less($0.key, $1.key) }).reversed() {
                    pending.append((.directory(child.value), depth, parent))
                }
            case let .file(name, index):
                let path = files[index].path
                fileRows[path] = rows.count
                filePositions[path] = fileOrder.count
                fileOrder.append(path)
                rows.append(.init(id: files[index].id, entry: .file(index), name: name.text, depth: item.depth, parent: item.parent))
            }
        }
    }

    private static func path(of index: Int, in directories: [Directory]) -> ReviewBytes {
        var names: [Data] = []
        var next: Int? = index
        while let current = next, current != 0 {
            names.append(directories[current].name.bytes)
            next = directories[current].parent
        }
        return ReviewBytes(Data(names.reversed().joined(separator: [47])))
    }

    private static func less(_ lhs: ReviewBytes, _ rhs: ReviewBytes) -> Bool {
        let folded = lhs.text.caseInsensitiveCompare(rhs.text)
        return folded == .orderedSame ? lhs.bytes.lexicographicallyPrecedes(rhs.bytes) : folded == .orderedAscending
    }

    func visibleRows(collapsed: Set<ReviewBytes>) -> [Row] {
        guard !collapsed.isEmpty else { return rows }
        var hiddenBelowDepth: Int?
        return rows.filter { row in
            if let depth = hiddenBelowDepth, row.depth > depth { return false }
            hiddenBelowDepth = nil
            if case let .folder(path) = row.entry, collapsed.contains(path) { hiddenBelowDepth = row.depth }
            return true
        }
    }

    func reveal(_ file: ReviewBytes, in collapsed: inout Set<ReviewBytes>) {
        guard let index = fileRows[file] else { return }
        var parent = rows[index].parent
        while let index = parent {
            let row = rows[index]
            if case let .folder(path) = row.entry { collapsed.remove(path) }
            parent = row.parent
        }
    }

    /// The next file in tree order without wrapping (a change step stops at the ends).
    func neighbour(of file: ReviewBytes?, forward: Bool) -> ReviewBytes? {
        guard let file, let current = filePositions[file] else { return nil }
        let next = current + (forward ? 1 : -1)
        return fileOrder.indices.contains(next) ? fileOrder[next] : nil
    }

    func step(from file: ReviewBytes?, forward: Bool) -> ReviewBytes? {
        guard let file, let current = filePositions[file],
              let index = ChangesetPresentation.stepFile(count: fileOrder.count, current: current, forward: forward) else { return nil }
        return fileOrder[index]
    }
}

@MainActor @Observable
final class ChangesetReviewModel {
    let hostID: String
    let directory: ReviewBytes
    let key: String
    var readerState = ChangesetReaderState() {
        didSet {
            persist()
            if oldValue.selectedFile != readerState.selectedFile, let path = readerState.selectedFile { revealFileInTree(path) }
            if oldValue.selectedFile != readerState.selectedFile || oldValue.fullFile != readerState.fullFile ||
                oldValue.drafts != readerState.drafts || oldValue.composer != readerState.composer ||
                oldValue.composerOutdated != readerState.composerOutdated ||
                oldValue.viewportOutdated != readerState.viewportOutdated { rebuildRows() }
            if !oldValue.fullFile && readerState.fullFile { openSelected(contents: true) }
        }
    }
    private(set) var snapshot: ChangesetReadResult? {
        didSet {
            if let probe = snapshot?.probe, !provisional {
                sourceDiscovery = (probe.worktrees, probe.defaultBranch)
            }
            if (oldValue?.probe.list.files ?? []) != files {
                let pendingSelection = readerState.selectedFile.flatMap { fileIndices[$0] == nil ? $0 : nil }
                fileIndices = Dictionary(files.enumerated().map { ($0.element.path, $0.offset) },
                    uniquingKeysWith: { first, _ in first })
                fileTree = ChangesetFileTree(files)
                viewedCountMemo = nil
                if let pendingSelection { fileTree.reveal(pendingSelection, in: &collapsedFolders) }
                updateVisibleFileTree()
            }
        }
    }
    @ObservationIgnored private var fileIndices: [ReviewBytes: Int] = [:]
    private(set) var fileTree = ChangesetFileTree([])
    private(set) var fileTreeRows: [ChangesetFileTree.Row] = []
    private(set) var collapsedFolders: Set<ReviewBytes> = []
    private(set) var failure: String?
    /// The host's display name for host-problem messages ("Git isn't installed on …").
    var hostName: String?
    private(set) var loading = false
    private var draftReconciliationPending = false
    var reviewSendReady: Bool { snapshot != nil && !loading && !draftReconciliationPending }
    private(set) var remainingTrees: [ReviewWorktree]?
    // A source change clears the diff snapshot while the new range loads.
    private var sourceDiscovery: (trees: [ReviewWorktree], defaultBranch: String?)?
    private(set) var sending = false
    var notice: String?
    var currentChange: ReviewChangeTarget?
    var scrollTarget: String?
    var showFile = false
    var showTrees = false
    var showBranches = false {
        didSet {
            if !showBranches { pickerLoadID = nil; pickerDiscovery = nil }
        }
    }
    @ObservationIgnored private var pickerLoadID: UUID?
    private var pickerDiscovery: [ReviewBranch]?
    var pickerBranches: [ReviewBranch] {
        let probed = snapshot?.probe.branches ?? []
        guard let pickerDiscovery else { return probed }
        // Keep the selected ref when it falls beyond the bounded discovery.
        guard let compare = readerState.compare,
              !pickerDiscovery.contains(where: { $0.ref.utf8.elementsEqual(compare.utf8) }),
              let selected = probed.first(where: { $0.ref.utf8.elementsEqual(compare.utf8) }) else { return pickerDiscovery }
        return pickerDiscovery + [selected]
    }
    var canCompare: Bool { readerState.compare == nil && snapshot?.probe.list.canCompare == true && snapshot?.probe.repository.branch != "HEAD" }
    var showComments = false
    var showSend = false
    var selectedAgent: String?
    var expandedGaps: Set<String> = [] { didSet { rebuildRows() } }
    var revealedFiles: Set<ReviewBytes> = []
    var visible = false
    var foreground = true
    var onOpenTree: ((ReviewBytes) -> Void)?
    @ObservationIgnored let reader: ChangesetReviewReader
    @ObservationIgnored private var draftFile: ChangesetDraftFile?
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var restoreAfter: Task<Void, Never>?
    @ObservationIgnored private var pendingOpenFile: ReviewBytes?
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var saveRevision: UInt64 = 0
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    private(set) var loadingMore = false
    private(set) var opening = false
    private var unifiedRows: [ChangesetDisplayRow] = []
    private var splitRows: [ChangesetDisplayRow] = []
    @ObservationIgnored private var unifiedRowIndices: [String: Int] = [:]
    @ObservationIgnored private var splitRowIndices: [String: Int] = [:]
    // Freeze the viewport protected by this presentation build, rather than
    // rebuilding full-file rows on every scroll-position notification.
    @ObservationIgnored private var protectedViewport: ReviewAnchor?
    @ObservationIgnored private var visibleRowIDs: [Bool: Set<String>] = [:]
    @ObservationIgnored private var pageFooterVisible = false
    @ObservationIgnored private var rowsKey: ChangesetRowsKey?
    @ObservationIgnored private var rowsTask: Task<Void, Never>?
    @ObservationIgnored private var closingOpenTask: Task<Void, Never>?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var openGeneration = UUID()
    @ObservationIgnored private var snapshotKnownStale = false
    @ObservationIgnored private var initialProbeOnly = false
    /// A file chosen while only the first status page is shown opens once the
    /// whole probe lands (the provisional list has no hashes to check against).
    @ObservationIgnored private var openAfterProvisional = false
    @ObservationIgnored private var idleStamp: Data?
    @ObservationIgnored private var retryStampAfter: Int64 = 0
    private static let stampLifetimeMillis: Int64 = 180_000
    @ObservationIgnored private var lastReadMillis: Int64 = 0
    @ObservationIgnored private var readStarted: Int64?
    @ObservationIgnored private var stepAfterPage = false
    /// End pressed before the file's last page loaded: page on, then go there.
    @ObservationIgnored private var edgeAfterPage = false
    /// Home/End pressed while Full File's rows were rebuilding off-main: go once they're built.
    @ObservationIgnored private var edgeAfterRows: Bool?
    /// Bumped to scroll the diff to the file's start or end. A token, not
    /// `scrollTarget`, so a second press after scrolling away still goes.
    struct EdgeScroll: Equatable { var serial = 0; var end = true }
    private(set) var edgeScroll = EdgeScroll()
    /// Bumped while End waits for pages: the diff goes to the end read so far, where
    /// "Reading changes" shows the wait, and follows each page there.
    private(set) var edgeFollow = 0
    @ObservationIgnored private var recoveryEpoch = UUID()
    @ObservationIgnored private var reloadPaths: Set<ReviewBytes> = []
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var refreshState = ReviewRefreshState()
    @ObservationIgnored private var pendingRefresh = false
    @ObservationIgnored private var rediscover = false
    @ObservationIgnored private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let automaticallyPoll: Bool

    init(hostID: String, directory: ReviewBytes, execute: @escaping ChangesetExecute, persistenceURL: URL? = nil, restoreAfter: Task<Void, Never>? = nil, automaticallyPoll: Bool = true) {
        self.hostID = hostID; self.directory = directory
        self.automaticallyPoll = automaticallyPoll
        key = ReviewIdentity.workingTreeKey(host: hostID, path: directory)
        reader = ChangesetReviewReader(execute: execute)
        draftFile = persistenceURL.map { ChangesetDraftFile(url: $0) }
        restored = persistenceURL == nil && restoreAfter == nil
        self.restoreAfter = restoreAfter
    }

    var files: [ReviewFileSummary] { snapshot?.probe.list.files ?? [] }
    /// Changed files past the listed-entry cap; the list says how many.
    var omittedFiles: Int { snapshot?.probe.omittedFiles ?? 0 }
    /// Before a file is chosen, the screen shows the one the first read loads:
    /// the tree's first on iPad, so a comment started then stays on that file.
    var selectedIndex: Int {
        readerState.selectedFile.flatMap { fileIndices[$0] } ??
            (stepsFollowTree ? fileTree.fileOrder.first.flatMap { fileIndices[$0] } : nil) ?? 0
    }
    var selectedFile: ReviewFileSummary? { files.indices.contains(selectedIndex) ? files[selectedIndex] : nil }
    var loadedFile: ChangesetLoadedFile? { selectedFile.flatMap { snapshot?.files[$0.path] } }
    var branch: String { snapshot?.probe.repository.branch ?? readerState.branch ?? "" }
    var displayBranch: String {
        branch == "HEAD" ? String(localized: "Detached at \(String((snapshot?.probe.repository.head ?? "").prefix(7)))") : branch
    }
    private var discoveredTrees: [ReviewWorktree] { remainingTrees ?? sourceDiscovery?.trees ?? [] }
    var availableTrees: [ReviewWorktree] { discoveredTrees.filter { $0.prunable == nil && !$0.bare } }
    var mainCheckoutPath: ReviewBytes? {
        if let path = discoveredTrees.first?.path { return path }
        guard let repository = snapshot?.probe.repository, repository.gitDirectory == repository.commonDirectory else { return nil }
        return repository.worktree
    }
    var defaultComparisonBranch: String? { sourceDiscovery?.defaultBranch }
    var canChooseComparison: Bool {
        guard remainingTrees == nil, branch != "HEAD" else { return false }
        if readerState.compare == nil { return canCompare }
        // A comparison probe has no working-tree status, and so its list
        // cannot supply canCompare. Keep the controls during a range reload.
        return snapshot.map { $0.probe.repository.head != nil } ?? true
    }
    var nestedTrees: [ReviewWorktree] {
        availableTrees.filter { $0.path != directory && $0.path.bytes.starts(with: directory.bytes + Data([47])) }
    }
    var selectedDrafts: [ChangesetDraft] {
        let path = selectedFile?.path, oldPath = loadedFile?.diff.oldPath
        return readerState.drafts.filter {
            $0.comment.anchor.path == path || ($0.comment.anchor.side == .old && $0.comment.anchor.path == oldPath)
        }
    }
    /// Each listed path's content signature, built once per fingerprint: the
    /// toolbar's count and every tree row ask on each pass, and a review lists
    /// up to 10,000 files (an unchanged array compares by identity).
    @ObservationIgnored private var signatureIndex: (files: [ReviewFileFingerprint], signatures: [ReviewBytes: String]) = ([], [:])
    private var signatures: [ReviewBytes: String] {
        let files = snapshot?.probe.fingerprint.files ?? []
        if files != signatureIndex.files {
            signatureIndex = (files, Dictionary(files.map { ($0.path, $0.signature) }, uniquingKeysWith: { first, _ in first }))
            viewedCountMemo = nil
        } else {
            // Equal values in a new array: keep it, so the next check is by identity.
            signatureIndex.files = files
        }
        return signatureIndex.signatures
    }
    /// The toolbar asks on every keystroke and scroll; the count is linear in
    /// the list (up to 10,000 files), so it's kept until marks or files change.
    @ObservationIgnored private var viewedCountMemo: (viewed: [String: String], count: Int)?
    var viewedCount: Int {
        let viewed = readerState.viewed
        guard !viewed.isEmpty else { return 0 }
        let signatures = signatures
        if let memo = viewedCountMemo, memo.viewed == viewed { return memo.count }
        let count = files.reduce(0) { count, file in viewed[file.id].map { $0 == signatures[file.path] } == true ? count + 1 : count }
        viewedCountMemo = (viewed, count)
        return count
    }
    func isViewed(_ file: ReviewFileSummary) -> Bool {
        guard let viewed = readerState.viewed[file.id], let signature = signatures[file.path] else { return false }
        return viewed == signature
    }
    func isCollapsed(_ file: ReviewFileSummary) -> Bool { ChangesetReviewRules.collapsed(file) }
    /// Toggles the open file's viewed mark, or `target`'s (a list row's own control).
    func markViewed(_ target: ReviewFileSummary? = nil) {
        guard let file = target ?? selectedFile, let signature = signatures[file.path] else { return }
        readerState.viewed[file.id] = isViewed(file) ? nil : signature
    }
    func select(_ path: ReviewBytes) {
        // Opening a file is a user action: its reads may open a Mosh route.
        onUserAction?()
        revealFileInTree(path)
        // Compact navigation can reveal the restored selection without changing it.
        if readerState.selectedFile == path {
            // A phone's Back to Files parked its comment: opening the file again brings it back.
            if readerState.composer == nil { parkComposer(leaving: nil, opening: path) }
            showFile = true
            return
        }
        openGeneration = UUID(); openTask?.cancel()
        if let task = openTask {
            let prior = closingOpenTask
            closingOpenTask = Task { await prior?.value; await task.value }
        }
        openTask = nil; opening = false; loadingMore = false
        visibleRowIDs = [:]; pageFooterVisible = false
        let from = readerState.selectedFile
        readerState.selectedFile = path
        readerState.viewport = nil; readerState.viewportOutdated = false
        parkComposer(leaving: from, opening: path)
        currentChange = nil; stepAfterPage = false; cancelEdgeJump(); expandedGaps = []; scrollTarget = nil; showFile = true
        openSelected()
    }
    func toggleFolder(_ path: ReviewBytes) {
        if collapsedFolders.remove(path) == nil { collapsedFolders.insert(path) }
        updateVisibleFileTree()
    }
    private func revealFileInTree(_ path: ReviewBytes) {
        guard !collapsedFolders.isEmpty else { return }
        var collapsed = collapsedFolders
        fileTree.reveal(path, in: &collapsed)
        guard collapsed != collapsedFolders else { return }
        collapsedFolders = collapsed
        updateVisibleFileTree()
    }
    private func updateVisibleFileTree() {
        fileTreeRows = fileTree.visibleRows(collapsed: collapsedFolders)
    }
    func reveal() {
        guard let file = selectedFile else { return }
        revealedFiles.insert(file.path); openSelected()
    }
    func loadPickerBranches() async {
        #if DEBUG
        if harnessFrozen { return }
        #endif
        // Working-tree probes already discover the bounded list.
        guard showBranches, pickerLoadID == nil, let compare = readerState.compare else { return }
        let id = UUID()
        pickerLoadID = id
        let root = snapshot?.probe.repository.worktree ?? directory
        guard let branches = await reader.listBranches(directory: root),
              !Task.isCancelled, pickerLoadID == id, readerState.compare == compare else { return }
        pickerDiscovery = branches
    }
    func compare(with branch: String?, swapped: Bool = false) {
        guard readerState.compare != branch || (readerState.compareSwapped == true) != swapped else { return }
        invalidate()
        readerState.compare = branch
        readerState.compareSwapped = branch == nil ? nil : swapped
        readerState.composerOutdated = readerState.composer != nil
        for i in readerState.drafts.indices { readerState.drafts[i].outdated = true }
        readerState.parked = readerState.parked?.map { var entry = $0; entry.outdated = true; return entry }
        #if DEBUG
        if harnessFrozen {
            harnessComparison?(branch, swapped)
            return
        }
        #endif
        snapshot = nil; currentChange = nil
        refreshState = .init(); refresh(force: true)
    }
    func openAt(file: ReviewBytes?, agent: String?) {
        if let agent { selectedAgent = agent }
        guard let file else { return }
        showFile = true
        if restored { applyOpenFile(file) }
        else { pendingOpenFile = file }
    }
    private func applyOpenFile(_ file: ReviewBytes) {
        if readerState.selectedFile != file {
            readerState.viewport = nil; readerState.viewportOutdated = false
            // A link to another file parks the open comment with its own file.
            parkComposer(leaving: readerState.selectedFile, opening: file)
        }
        readerState.selectedFile = file
        // A link to the file already open still opens its folders.
        revealFileInTree(file)
        currentChange = nil; stepAfterPage = false; cancelEdgeJump(); scrollTarget = nil
        if visible && foreground { openSelected() }
    }
    func setVisible(_ visible: Bool, foreground: Bool) {
        self.visible = visible; self.foreground = foreground
        if !visible || !foreground { invalidate(); persist(immediate: true); return }
        if !restored {
            guard restoreTask == nil else { return }
            restoreTask = Task { [weak self] in
                guard let self else { return }
                await restoreAfter?.value; restoreAfter = nil
                while true {
                    if let saved = await draftFile?.load() { readerState = saved }
                    if await draftFile?.restorePending != true { break }
                    // Protected storage can become readable later. Keep writes
                    // fenced and never publish empty state as a completed restore.
                    guard self.visible && self.foreground else { restoreTask = nil; return }
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { restoreTask = nil; return }
                }
                restored = true; restoreTask = nil
                if let file = pendingOpenFile { pendingOpenFile = nil; applyOpenFile(file) }
                if self.visible && self.foreground { refresh(force: true) }
            }
        } else { rebuildRows(); refresh(force: true); requestNextVisiblePage() }
    }
    func waitForCurrentRead() async {
        await restoreTask?.value
        // A checked failure can start a fresh poll; a finishing poll can start
        // the next forced pass. Drain both lanes for deterministic callers.
        repeat {
            while readTask != nil || openTask != nil {
                await openTask?.value; await readTask?.value
            }
            await closingOpenTask?.value
            await rowsTask?.value
            // A completed row build can publish a newly visible page edge.
        } while readTask != nil || openTask != nil
    }
    func flushDrafts() async { persist(immediate: true); await saveTask?.value }
    func finishClosing() async {
        await restoreAfter?.value
        await restoreTask?.value
        if sending { await withCheckedContinuation { sendWaiters.append($0) } }
        await flushDrafts()
        await readTask?.value
        await closingOpenTask?.value
    }

    private func invalidate() {
        generation = UUID(); stepAfterPage = false; edgeAfterPage = false; edgeAfterRows = nil; timer?.cancel(); timer = nil
        openGeneration = UUID(); openTask?.cancel()
        if let task = openTask {
            let prior = closingOpenTask
            closingOpenTask = Task { await prior?.value; await task.value }
        }
        openTask = nil
        opening = false; loadingMore = false
        rowsTask?.cancel(); rowsKey = nil
        readTask?.cancel() // leave the flight occupied until its channel closes
        refreshState.wasVisible = false
    }
    func refresh(force: Bool = false) {
        #if DEBUG
        if harnessFrozen { return }
        #endif
        guard restored, ChangesetReviewRules.canProbe(visible: visible, foreground: foreground, inFlight: loading || readTask != nil, sending: sending) else {
            if visible && foreground { pendingRefresh = true }
            // A forced refresh waits for the read in flight; say how old it is
            // when that read has run long (peer D-22: Refresh changed nothing).
            if force, let readStarted, Self.now - readStarted > 5_000 {
                DiagnosticLogStore.appendApp("changeset refresh waiting on a read ms=\(Self.now - readStarted)")
            }
            return
        }
        timer?.cancel(); timer = nil
        let due = ReviewRefreshPolicy.decide(state: refreshState, nowMillis: Self.now, visible: true)
        if !force && !due.probeMetadata { schedule(due.delayMillis); return }
        let token = generation
        loading = true; draftReconciliationPending = true; pendingRefresh = false
        let recovery = recoveryEpoch, invalidPaths = reloadPaths
        let retained = snapshot?.files ?? [:], requested = readerState.selectedFile, treeOrder = stepsFollowTree
        let retainedEmpty = snapshot?.emptyPaths ?? [], review = readerState
        let compare = review.compare, swapped = review.compareSwapped == true, state = refreshState, reveal = revealedFiles
        let contents = readerState.fullFile || !expandedGaps.isEmpty
        let previousProbe = snapshot?.probe, discover = rediscover
        if force { retryStampAfter = 0 }
        let idle = !force && !discover && Self.now >= retryStampAfter && compare == nil && previousProbe != nil && !initialProbeOnly &&
            !snapshotKnownStale && invalidPaths.isEmpty && failure == nil
        // Periodic exact reads cover external Git inputs and coarse timestamps.
        // Allow even a poll delayed by the two-minute list backoff to use its stamp.
        let recent = (0...Self.stampLifetimeMillis).contains(Self.now - state.nextPollMillis)
        let priorStamp = recent ? idleStamp : nil
        idleStamp = nil
        rediscover = false
        readStarted = Self.now
        readTask = Task { [weak self, reader, directory] in
            do {
                let stamp = idle ? await reader.pollStamp(directory) : nil
                if let stamp, stamp == priorStamp {
                    guard let self, token == generation, visible, foreground else { self?.finished(); return }
                    guard recovery == recoveryEpoch else { pendingRefresh = true; finished(); return }
                    idleStamp = stamp
                    draftReconciliationPending = false
                    finished(); return
                }
                if idle, stamp == nil, self?.generation == token {
                    self?.retryStampAfter = Self.now + Self.stampLifetimeMillis
                }
                let empty = invalidPaths.isEmpty ? retainedEmpty : retainedEmpty.subtracting(invalidPaths)
                let anchors = review.drafts.filter { !$0.outdated }.map { $0.comment.anchor } +
                    [review.composerOutdated ? nil : review.composer].compactMap { $0 } +
                    (review.parked ?? []).filter { !$0.outdated }.map(\.anchor)
                let previous = invalidPaths.isEmpty ? retained : retained.filter { !invalidPaths.contains($0.key) }
                let result = try await reader.read(directory: directory, compare: compare, swapped: swapped, state: state,
                                                   loaded: previous, requested: requested, reveal: reveal, emptyPaths: empty, contents: contents,
                                                   anchors: anchors, previousProbe: previousProbe, rediscover: discover, treeOrder: treeOrder,
                                                   onPreview: { [weak self] probe in
                    await self?.publishPreview(probe, token: token)
                }, onProbe: { [weak self] probe in
                    await self?.publishInitialProbe(probe, token: token)
                }, onChecked: { [weak self] probe, load in
                    await self?.publishChecked(load, probe: probe, token: token)
                }, onReady: { [weak self] probe in
                    await self?.publishReady(probe, token: token)
                })
                // Only an unchanged exact pass bracketed by equal stamps arms the shortcut.
                let settled = result.unchanged && stamp != nil ? await reader.pollStamp(directory) : nil
                guard let self, token == generation, visible, foreground else { self?.finished(); return }
                guard recovery == recoveryEpoch else { pendingRefresh = true; finished(); return }
                if result.unchanged {
                    idleStamp = settled == stamp ? stamp : nil
                    refreshState = result.refresh
                    draftReconciliationPending = false
                    snapshotKnownStale = false
                    failure = nil; remainingTrees = nil
                    finished(); return
                }
                let currentState = readerState
                // A provisional snapshot published during this read was never
                // reconciled against: it must not vouch for unchanged files, or
                // drafts restored from disk skip their quote check.
                let reconciled = !initialProbeOnly && snapshot?.probe.fingerprint == result.probe.fingerprint ? currentState : await reader.reconcile(currentState, result: result, previous: initialProbeOnly ? nil : snapshot?.probe.fingerprint)
                guard token == generation, visible, foreground else { finished(); return }
                guard recovery == recoveryEpoch else { pendingRefresh = true; finished(); return }
                // A user may edit a draft during actor reconciliation. Never
                // overwrite it with a stale copy; reconcile it on the next pass.
                if readerState == currentState {
                    refreshState = result.refresh
                    apply(result, reconciled: reconciled); initialProbeOnly = false
                    draftReconciliationPending = false
                }
                else { pendingRefresh = true }
                reloadPaths.subtract(invalidPaths)
                snapshotKnownStale = false
                failure = nil; remainingTrees = nil
            } catch {
                guard let self, token == generation, !Task.isCancelled else { self?.finished(); return }
                snapshotKnownStale = true
                // A file chosen during the provisional list must not open by
                // surprise on a later success.
                openAfterProvisional = false
                failure = ChangesetReadError.display(error, host: hostName)
                if let common = snapshot?.probe.repository.commonDirectory,
                   let output = try? await reader.command("worktrees", directory: common),
                   let trees = try? ChangesetParsers.worktrees(output.bytes),
                   !trees.contains(where: { $0.path == directory && $0.prunable == nil }) {
                    guard token == generation, visible, foreground else { finished(); return }
                    remainingTrees = trees
                    failure = ChangesetReadError.removed.localizedDescription
                }
                guard token == generation, visible, foreground, !Task.isCancelled else { finished(); return }
                refreshState = ReviewRefreshPolicy.decide(state: refreshState, nowMillis: Self.now, visible: true, failed: true).state
            }
            self?.finished()
        }
    }
    static let provisionalScope = "provisional"
    var provisional: Bool { snapshot?.probe.fingerprint.scope == Self.provisionalScope }
    /// First paint of a large list: the first status page (and the whole status
    /// list once paged), only while nothing better is on screen.
    private func publishPreview(_ probe: ChangesetProbe, token: UUID) {
        guard token == generation, visible, foreground, snapshot == nil || provisional else { return }
        snapshot = .init(probe: probe, files: [:], refresh: refreshState)
        initialProbeOnly = true
    }
    private func publishInitialProbe(_ probe: ChangesetProbe, token: UUID) {
        guard token == generation, visible, foreground else { return }
        let invalidatesInterpretation = ChangesetReviewReader.interpretationChanged(from: snapshot?.probe, to: probe)
        guard snapshot == nil || invalidatesInterpretation else { return }
        if invalidatesInterpretation {
            // Cancel readers using the old interpretation, including pages.
            openGeneration = UUID(); openTask?.cancel()
            if let task = openTask {
                let prior = closingOpenTask
                closingOpenTask = Task { await prior?.value; await task.value }
            }
            openTask = nil; opening = false; loadingMore = false
            rowsTask?.cancel(); rowsKey = nil; unifiedRows = []; splitRows = []
            unifiedRowIndices = [:]; splitRowIndices = [:]
        }
        snapshot = .init(probe: probe, files: [:], refresh: refreshState)
        initialProbeOnly = true
    }
    private func publishChecked(_ load: ChangesetCheckedLoad, probe: ChangesetProbe, token: UUID) {
        guard token == generation, visible, foreground, var latest = snapshot,
              latest.probe.fingerprint == probe.fingerprint,
              ChangesetReviewReader.validates(load, against: latest.probe), let path = load.request.path,
              selectedFile?.path == path else { return }
        // A simultaneous explicit open may already have published more pages.
        if let file = load.file, let current = latest.files[path], current.loadedDiffLines > file.loadedDiffLines { return }
        latest.store(load.file, path: path)
        apply(latest, reconciled: readerState, updatingPage: true)
        publishReady(probe, token: token)
    }
    private func publishReady(_ probe: ChangesetProbe, token: UUID) {
        guard token == generation, visible, foreground, snapshot?.probe.fingerprint == probe.fingerprint,
              let selected = selectedFile,
              loadedFile != nil || snapshot?.emptyPaths.contains(selected.path) == true || isCollapsed(selected) else { return }
        // The read task retains the poll lane through background prefetch and
        // its after-probe. Display readiness is independent of send readiness:
        // drafts remain fenced until the accepted result is reconciled.
        loading = false
    }
    private func finished() {
        loading = false; readTask = nil
        if let readStarted {
            lastReadMillis = max(0, Self.now - readStarted); self.readStarted = nil
            if lastReadMillis > 10_000 { DiagnosticLogStore.appendApp("changeset read slow ms=\(lastReadMillis)") }
        }
        if openAfterProvisional, snapshot != nil, !provisional { openAfterProvisional = false; openSelected() }
        if !pendingRefresh { requestOwedContents() }
        if pendingRefresh && visible && foreground { refresh(force: true) }
        // A large tree's probe costs seconds of host work; poll no more often
        // than three times its last duration, at most 30 s, or 120 s for a
        // list that needed several pages.
        else if visible && foreground { schedule(Self.pollDelay(nextPollMillis: refreshState.nextPollMillis - Self.now, lastReadMillis: lastReadMillis,
                                                                 listPages: snapshot?.probe.listPages ?? 1)) }
    }
    nonisolated static func pollDelay(nextPollMillis: Int64, lastReadMillis: Int64, listPages: Int) -> Int64 {
        max(1500, nextPollMillis, min(listPages > 1 ? 120_000 : 30_000, lastReadMillis * 3))
    }
    private func schedule(_ millis: Int64) {
        timer?.cancel()
        // Unit tests drive refreshes explicitly; elapsed wall time must never
        // insert metadata probes between their checked page requests.
        guard automaticallyPoll else { timer = nil; return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(millis)) } catch { return }
            self?.refresh()
        }
    }
    func agentTurnEnded() { refresh(force: true) }
    /// The host is reachable again (a reconnect, or a restored session after
    /// relaunch): go live and refresh now rather than after failure backoff.
    func routeReturned() {
        refreshState.failures = 0; refreshState.nextPollMillis = 0
        guard visible, foreground else { return }
        if failure != nil || snapshotKnownStale { recoveryEpoch = UUID(); rediscover = true }
        refresh(force: true)
    }

    func apply(_ result: ChangesetReadResult, reconciled: ChangesetReaderState? = nil, updatingPage: Bool = false) {
        var next = reconciled ?? readerState
        if reconciled == nil {
            next.branch = result.probe.repository.branch; next.head = result.probe.repository.head
        }
        if !updatingPage && !result.probe.list.files.contains(where: { $0.path == next.selectedFile }) {
            // The tree lists folders first: opening Git's first path put
            // the selection below hundreds of folder rows.
            next.selectedFile = stepsFollowTree ? ChangesetFileTree(result.probe.list.files).fileOrder.first
                : result.probe.list.files.first?.path
        }
        if next.viewportOutdated {
            scrollTarget = nil
            notice = String(localized: "The reading position changed; your quote was kept")
        }
        if !next.viewportOutdated, snapshot?.probe.fingerprint != result.probe.fingerprint, let anchor = next.viewport,
           let file = result.files[anchor.path] ?? result.probe.list.files.first(where: { $0.originalPath == anchor.path }).flatMap({ result.files[$0.path] }) {
            let rows = file.full ?? file.changes
            scrollTarget = rows.first { row in
                let line = anchor.side == .old ? row.old : row.new
                return (anchor.side == .old ? line?.oldLine : line?.newLine) == anchor.startLine
            }?.id
        }
        // No assignment to the observed snapshot when the probe is identical:
        // lazy rows retain their identity while the timer keeps following.
        let contentChanged = updatingPage || snapshot?.files.mapValues(\.revision) != result.files.mapValues(\.revision) ||
            snapshot?.probe.fingerprint != result.probe.fingerprint ||
            snapshot?.emptyPaths != result.emptyPaths
        if contentChanged {
            var merged = result
            // An older background pass must never erase interactive pages that
            // were published while its commands were running.
            if !updatingPage && snapshot?.probe.fingerprint == result.probe.fingerprint {
                for (path, file) in snapshot?.files ?? [:] {
                    guard !reloadPaths.contains(path) else { continue }
                    if let incoming = merged.files[path],
                       !incoming.stopped && (file.loadedDiffLines > incoming.loadedDiffLines || (file.full != nil && incoming.full == nil)) {
                        merged.files[path] = file
                    } else if merged.files[path] == nil { merged.files[path] = file }
                }
            }
            // Interactive pages and a finishing poll may each fit alone. Apply
            // the reader-wide limit again after merging both publications.
            let bytes = merged.retainedBytes
            if bytes > ChangesetReviewReader.maximumReaderBytes {
                var bounded: [ReviewBytes: ChangesetLoadedFile] = [:], retainedBytes = 0
                for (path, file) in merged.files.sorted(by: { $0.key.bytes.lexicographicallyPrecedes($1.key.bytes) }) {
                    ChangesetReviewReader.store(file, path: path, in: &bounded, retainedBytes: &retainedBytes)
                }
                merged.files = bounded
                merged.cachedRetainedBytes = retainedBytes
            } else { merged.cachedRetainedBytes = bytes }
            snapshot = merged
        }
        // Publications can carry an older snapshot.refresh (including the
        // initial probe's nil fingerprint). Only a completed poll advances
        // refreshState; pages and contents loads must never roll it back.
        if next != readerState { readerState = next }
        if contentChanged { rebuildRows() }
    }
    private func renamedPath(_ path: ReviewBytes, in result: ChangesetReadResult) -> ReviewBytes {
        result.probe.list.files.first { $0.originalPath == path && $0.change == "renamed" }?.path ?? path
    }
    private var currentRowsKey: ChangesetRowsKey? {
        guard let file = loadedFile else { return nil }
        let anchors = selectedDrafts.filter { !$0.outdated }.map { $0.comment.anchor } +
            [readerState.composerOutdated ? nil : readerState.composer].compactMap { $0 }
        return .init(revision: file.revision, fullFile: readerState.fullFile, gaps: expandedGaps, anchors: anchors, viewport: protectedViewport)
    }
    func rows(split: Bool) -> [ChangesetDisplayRow] {
        guard let file = loadedFile else { return [] }
        guard rowsKey == currentRowsKey else {
            if readerState.fullFile || protectedViewport != nil {
                // Keep the protected scroll ID present while its collapsed
                // presentation is being built off-main.
                return (split ? file.fullSplit : file.full) ?? (split ? file.split : file.changes)
            }
            return split ? file.split : file.changes
        }
        return split ? splitRows : unifiedRows
    }
    @ObservationIgnored private var composerRowCache: (anchor: ReviewAnchor, build: UUID, ready: Bool, split: Bool, index: Int?)?
    func composerRowIndex(split: Bool) -> Int? {
        guard let anchor = readerState.composer, anchor.resourceKind != "git-file",
              !readerState.composerOutdated, let file = loadedFile,
              anchor.path == file.diff.path || (anchor.side == .old && anchor.path == file.diff.oldPath) else { return nil }
        let ready = rowsKey == currentRowsKey
        if let cached = composerRowCache, cached.anchor == anchor, cached.build == rowsBuildToken,
           cached.ready == ready, cached.split == split { return cached.index }
        let index = rows(split: split).firstIndex { row in
            let line = anchor.side == .old ? row.old?.oldLine : row.new?.newLine
            return line == anchor.endLine
        }
        composerRowCache = (anchor, rowsBuildToken, ready, split, index)
        return index
    }
    @ObservationIgnored private var widestCache: (key: String, lines: [String])?
    /// The three longest unified lines by UTF-8 length (a wide character
    /// counts at least as much as it spans). An unwrapped reader lays them out
    /// hidden to size its sideways scroll (peer D-10).
    func widestLines() -> [String] {
        let rows = rows(split: false)
        // Expanded gaps are in the key: expanding a one-line gap keeps the row
        // count and the first and last rows.
        let key = "\(loadedFile?.revision.uuidString ?? "")|\(readerState.fullFile)|\(rows.count)|\(rows.first?.id ?? "")|\(rows.last?.id ?? "")|\(expandedGaps.count)|\(expandedGaps.hashValue)"
        if let widestCache, widestCache.key == key { return widestCache.lines }
        var top: [(count: Int, line: ReviewBytes)] = []
        for row in rows {
            guard let line = row.new ?? row.old else { continue }
            // A tab draws as several columns (28 pt stops, about 4 of the
            // code font's), so a tab-indented line outranks its byte count.
            let count = line.content.bytes.reduce(0) { $0 + ($1 == 9 ? 4 : 1) }
            guard top.count < 3 || count > top[top.count - 1].count else { continue }
            top.append((count, line.content)); top.sort { $0.count > $1.count }
            if top.count > 3 { top.removeLast() }
        }
        let lines = top.map(\.line.text)
        widestCache = (key, lines)
        return lines
    }
    func row(id: String, split: Bool) -> ChangesetDisplayRow? {
        guard let file = loadedFile else { return nil }
        guard rowsKey == currentRowsKey else {
            return file.row(id: id, split: split, fullFile: readerState.fullFile || protectedViewport != nil)
        }
        let indices = split ? splitRowIndices : unifiedRowIndices
        let rows = split ? splitRows : unifiedRows
        return indices[id].map { rows[$0] }
    }
    private func rebuildRows() {
        rowsTask?.cancel(); rowsKey = nil
        unifiedRows = []; splitRows = []
        unifiedRowIndices = [:]; splitRowIndices = [:]
        let token = UUID(); rowsBuildToken = token
        let viewport = readerState.viewport
        protectedViewport = !readerState.fullFile && !readerState.viewportOutdated &&
            (viewport?.path == selectedFile?.path || (viewport?.side == .old && viewport?.path == loadedFile?.diff.oldPath)) ? viewport : nil
        guard let file = loadedFile, let key = currentRowsKey else { return }
        if file.full == nil {
            // These caches were appended off-main with the checked page. Keep
            // their existing prefix instead of decorating every loaded row again.
            unifiedRows = file.changes; splitRows = file.split; rowsKey = key
            unifiedRowIndices = file.changesIndex; splitRowIndices = file.splitIndex
            return
        }
        rowsTask = Task { [weak self] in
            do {
                let built = try await ChangesetRowCache.detached {
                    try Task.checkCancellation()
                    let unified = ChangesetRowCache.build(file: file, split: false, fullFile: key.fullFile, gaps: key.gaps, anchors: key.anchors + [key.viewport].compactMap { $0 })
                    try Task.checkCancellation()
                    let split = ChangesetRowCache.build(file: file, split: true, fullFile: key.fullFile, gaps: key.gaps, anchors: key.anchors + [key.viewport].compactMap { $0 })
                    try Task.checkCancellation()
                    let unifiedIndex = ChangesetRowCache.index(unified), splitIndex = ChangesetRowCache.index(split)
                    try Task.checkCancellation()
                    return (unified, split, unifiedIndex, splitIndex)
                }
                guard !Task.isCancelled, let self, rowsBuildToken == token, currentRowsKey == key else { return }
                unifiedRows = built.0; splitRows = built.1; rowsKey = key
                unifiedRowIndices = built.2; splitRowIndices = built.3
                if let end = edgeAfterRows { jumpToEdge(end: end) }
                requestNextVisiblePage()
            } catch { /* Cancellation leaves the correctly keyed fallback rows. */ }
        }
    }
    @ObservationIgnored private var rowsBuildToken = UUID()

    // The explicit retry resets settled contents and limit attempts. Polls and
    // visibility resumes retain them for the accepted fingerprint.
    /// The store lets a user action (Retry, opening a file, Send) open a Mosh
    /// session's auxiliary route, with a prompt if its key needs one.
    @ObservationIgnored var onUserAction: (() -> Void)?
    func retry() {
        onUserAction?()
        if let path = selectedFile?.path { reloadPaths.insert(path) }
        recoveryEpoch = UUID(); rediscover = true
        refresh(force: true)
    }

    func expandGap(_ id: String) {
        cancelEdgeJump()
        expandedGaps.insert(id)
        if loadedFile?.full == nil { openSelected(contents: true) }
    }
    func toggleFullFile() { readerState.fullFile.toggle() }

    func loadMore() {
        guard !loadingMore, let file = loadedFile, file.nextOffset != nil else { return }
        #if DEBUG
        if harnessFrozen {
            guard !harnessPages.isEmpty else { return }
            let token = UUID(); openGeneration = token
            let release: AsyncStream<Void>?
            if harnessHoldsPages {
                let gate = AsyncStream<Void>.makeStream()
                release = gate.stream; harnessPageRelease = gate.continuation
            } else { release = nil }
            loadingMore = true
            openTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                // The UI probe may hold the delayed response until it has
                // observed the real loading row, independent of XCTest idling.
                if let release { for await _ in release {} }
                guard !Task.isCancelled, let self, token == openGeneration,
                      var next = snapshot, let path = selectedFile?.path else { return }
                harnessPageRelease = nil
                next.store(harnessPages.removeFirst(), path: path)
                apply(next, reconciled: readerState, updatingPage: true)
                loadingMore = false; openTask = nil
                continueAfterPage()
                requestNextVisiblePage()
            }
            return
        }
        #endif
        openSelected(page: true)
    }
    func rowAppeared(_ id: String, split: Bool) {
        visibleRowIDs[split, default: []].insert(id)
        requestNextVisiblePage()
    }
    func rowDisappeared(_ id: String, split: Bool) {
        visibleRowIDs[split]?.remove(id)
    }
    func pageFooterVisibilityChanged(_ visible: Bool) {
        pageFooterVisible = visible
        if visible { requestNextVisiblePage() }
    }
    private func requestNextVisiblePage() {
        guard visible, foreground, !opening, !loadingMore, loadedFile?.nextOffset != nil else { return }
        // Retained visibility is checked against the *new* loaded end after
        // every page, even when additions only fill existing split cells.
        let nearEnd = pageFooterVisible || visibleRowIDs.contains { split, ids in
            rows(split: split).suffix(100).contains { ids.contains($0.id) }
        }
        if nearEnd { loadMore() }
    }

    /// An open that wanted contents and was abandoned: a newer open or scope,
    /// or the review left the screen (peer D-22 r5 cold-open fallback).
    private func noteDeferredContents(_ reason: String) {
        DiagnosticLogStore.appendApp("changeset full-file open deferred \(reason)")
    }
    /// Full File asks for the selected file's contents once. A request lost on
    /// the way was never made again: an open cancelled by a newer open or by
    /// a poll's new interpretation, or a request a stale snapshot turned into
    /// a refresh that came back unchanged and applied nothing. The note then
    /// said "the full file is unavailable" for good (peer D-22, r5 and r6).
    /// Every finished read and open asks again while the contents are owed.
    private func requestOwedContents() {
        #if DEBUG
        // The behavior before the fix, so its tests can show what they guard.
        if ProcessInfo.processInfo.environment["TESSERA_CHANGESET_LEGACY_FULL_FILE"] == "1" { return }
        #endif
        guard readerState.fullFile, restored, visible, foreground, !sending, !opening, openTask == nil,
              !snapshotKnownStale, !provisional, let file = loadedFile, file.full == nil,
              !file.contentsAttempted, !file.stopped, !file.diff.binary,
              // Once per loaded copy: if an answer still doesn't stick, asking
              // again would only repeat it on every read.
              owedContentsAsked != file.revision else { return }
        owedContentsAsked = file.revision
        DiagnosticLogStore.appendApp("changeset full-file contents owed; asking again")
        openSelected(contents: true)
    }
    /// The loaded copy `requestOwedContents` last asked again for.
    private var owedContentsAsked: UUID?
    private func noteDroppedOpen(stage: String, current: Bool, scope: Bool) {
        DiagnosticLogStore.appendApp("changeset full-file open dropped stage=\(stage) current=\(current) scope=\(scope) visible=\(visible) foreground=\(foreground)")
    }
    private func openSelected(contents: Bool = false, page: Bool = false) {
        #if DEBUG
        if harnessFrozen { rebuildRows(); return }
        #endif
        guard restored, visible, foreground, !sending else {
            if contents { noteDeferredContents("restored=\(restored) visible=\(visible) foreground=\(foreground) sending=\(sending)") }
            return
        }
        guard let accepted = snapshot, let summary = selectedFile, !snapshotKnownStale else {
            // The refresh may come back unchanged and apply nothing; the
            // finished read asks for the contents again (requestOwedContents).
            if contents { noteDeferredContents("snapshot=\(snapshot != nil) selected=\(selectedFile != nil) stale=\(snapshotKnownStale)") }
            refresh(force: true); return
        }
        if provisional {
            if contents { noteDeferredContents("provisional=true") }
            openAfterProvisional = true; rebuildRows(); return
        }
        guard !isCollapsed(summary) || revealedFiles.contains(summary.path) else {
            if contents { noteDeferredContents("collapsed=true") }
            return
        }
        let previous = accepted.files[summary.path]
        let explicitContents = contents || readerState.fullFile || !expandedGaps.isEmpty
        let anchors = selectedDrafts.filter { !$0.outdated }.map { $0.comment.anchor }
        if !page, let previous, previous.stopped || (!explicitContents && anchors.isEmpty) || previous.contentsAttempted {
            if readerState.fullFile, previous.full == nil, !previous.diff.binary {
                // Peer D-22 r5: "the full file is unavailable" on a cold open. No paths.
                DiagnosticLogStore.appendApp("changeset full-file kept fallback stopped=\(previous.stopped) attempted=\(previous.contentsAttempted) old=\(previous.oldContent != nil) new=\(previous.newContent != nil)")
            }
            rebuildRows(); return
        }
        if !page, accepted.emptyPaths.contains(summary.path) {
            if contents { noteDeferredContents("empty=true") }
            return
        }
        if page && (previous?.nextOffset == nil || opening) { return }
        openTask?.cancel()
        let token = UUID(); openGeneration = token
        let scope = generation
        opening = true; loadingMore = page
        openTask = Task { [weak self, reader] in
            do {
                let quoteContents = await reader.needsContents(anchors: anchors, in: previous)
                let needsContents = explicitContents || quoteContents
                guard let self, token == openGeneration, scope == generation, visible, foreground else {
                    if explicitContents { self?.noteDroppedOpen(stage: "plan", current: token == self?.openGeneration, scope: scope == self?.generation) }
                    return
                }
                if !page, previous != nil, !needsContents {
                    opening = false; loadingMore = false; openTask = nil
                    rebuildRows(); return
                }
                let loadStarted = Self.now
                let load = try await reader.checkedLoad(probe: accepted.probe, summary: summary,
                    previous: page ? previous : nil, contents: needsContents && (!page || previous?.contentsAttempted != true),
                    retaining: !page && needsContents ? previous : nil)
                if needsContents {
                    DiagnosticLogStore.appendApp("changeset full-file open loaded ms=\(Self.now - loadStarted) page=\(page) full=\(load.file?.full != nil) old=\(load.old != nil) new=\(load.new != nil)")
                }
                guard token == openGeneration, scope == generation, visible, foreground,
                      var latest = snapshot else {
                    if needsContents { noteDroppedOpen(stage: "load", current: token == openGeneration, scope: scope == generation) }
                    return
                }
                // Validated once: it hashes the contents, and the log below reuses it.
                let stale = snapshotKnownStale
                let validated = !stale && ChangesetReviewReader.validates(load, against: latest.probe)
                guard validated,
                      page || !needsContents || previous == nil || latest.probe.fingerprint == accepted.probe.fingerprint,
                      !page || latest.files[summary.path]?.revision == previous?.revision else {
                    // No optimistic bytes escape on failure. Recovery starts
                    // with a fresh before-probe, without moving the poll timer.
                    if needsContents {
                        DiagnosticLogStore.appendApp("changeset full-file open rejected stale=\(stale) validates=\(stale ? "skipped" : String(validated)) sameProbe=\(latest.probe.fingerprint == accepted.probe.fingerprint)")
                    }
                    snapshotKnownStale = true; stepAfterPage = false; edgeAfterPage = false; edgeAfterRows = nil; recoveryEpoch = UUID(); reloadPaths.insert(summary.path)
                    opening = false; loadingMore = false; openTask = nil
                    refresh(force: true); return
                }
                latest.store(load.file, path: summary.path)
                latest.unchanged = false
                apply(latest, reconciled: initialProbeOnly ? readerState : nil, updatingPage: true)
                failure = nil
            } catch {
                guard let self, token == openGeneration, scope == generation, !Task.isCancelled else {
                    // A newer open, a poll's new interpretation or leaving the
                    // screen took over; the next finished read re-asks.
                    if explicitContents { self?.noteDroppedOpen(stage: "cancelled", current: token == self?.openGeneration, scope: scope == self?.generation) }
                    return
                }
                if explicitContents { DiagnosticLogStore.appendApp("changeset open failed page=\(page) errorType=\(type(of: error)) case=\(DiagnosticLogStore.caseName(of: error))") }
                snapshotKnownStale = true; stepAfterPage = false; edgeAfterPage = false; edgeAfterRows = nil; recoveryEpoch = UUID(); reloadPaths.insert(summary.path)
                opening = false; loadingMore = false; openTask = nil
                refresh(force: true); return
            }
            guard let self, token == openGeneration else { return }
            opening = false; loadingMore = false; openTask = nil
            continueAfterPage()
            requestOwedContents()
            requestNextVisiblePage()
        }
    }
    func viewportRowID(split: Bool) -> String? {
        guard !readerState.viewportOutdated, let anchor = readerState.viewport,
              anchor.path == selectedFile?.path || (anchor.side == .old && anchor.path == loadedFile?.diff.oldPath) else { return nil }
        return rows(split: split).first { row in
            let line = anchor.side == .old ? row.old : row.new
            let number = anchor.side == .old ? line?.oldLine : line?.newLine
            return number == anchor.startLine && line?.content == anchor.quotedLines.first
        }?.id
    }
    /// Set by the view: the wide layout lists files as a tree, and every file
    /// step (Next File, a change step past the file's last change) follows it.
    /// Starts from the idiom (an iPad review is usually wide) so a result
    /// applied before the view appears, a cached one or the harness's, already
    /// picks the tree's first file.
    @ObservationIgnored var stepsFollowTree = UIDevice.current.userInterfaceIdiom == .pad
    private func hasNeighbourFile(forward: Bool) -> Bool {
        if stepsFollowTree { return fileTree.neighbour(of: selectedFile?.path, forward: forward) != nil }
        return forward ? selectedIndex < files.count - 1 : selectedIndex > 0
    }
    func stepFile(forward: Bool) {
        if stepsFollowTree {
            if let path = fileTree.step(from: selectedFile?.path, forward: forward) { select(path) }
            return
        }
        guard let index = ChangesetPresentation.stepFile(count: files.count, current: selectedIndex, forward: forward) else { return }
        select(files[index].path)
    }
    /// Home/End: the file's first or last row. The end waits for the file's
    /// remaining pages, as Next Change does past the last loaded change.
    func jumpToEdge(end: Bool) {
        guard let file = loadedFile else { return }
        // The newest intent wins: a Next Change still waiting for its page must not run
        // after it and drop this Home or End.
        stepAfterPage = false
        // A long file reads page by page (40,000 lines took 20 s in peer r8 D-11). Rather
        // than sit at the top until the last page, go to the end read so far at once and
        // follow it as pages arrive; the final jump below lands on the last row.
        if end && file.nextOffset != nil { edgeAfterPage = true; edgeFollow &+= 1; loadMore(); return }
        edgeAfterPage = false
        if rowsKey != currentRowsKey { edgeAfterRows = end; return }
        edgeAfterRows = nil
        // Saved like a step's position, so a layout change or reopening keeps the edge.
        let edgeRows = rows(split: false)
        if let line = (end ? edgeRows.last(where: { $0.new ?? $0.old != nil }) : edgeRows.first(where: { $0.new ?? $0.old != nil }))
            .flatMap({ $0.new ?? $0.old }), let anchor = anchor(for: line) {
            readerState.viewport = anchor; readerState.viewportOutdated = false
        }
        edgeScroll = .init(serial: edgeScroll.serial &+ 1, end: end)
    }
    /// Any finished open continues a pending step or End: a page read asked for while
    /// another open ran was refused, so this is its next chance. The DEBUG harness's
    /// pages call it too (they skipped it, so End stopped after one page in the probe).
    private func continueAfterPage() {
        if stepAfterPage { stepAfterPage = false; stepChange(forward: true) }
        if edgeAfterPage { jumpToEdge(end: true) }
    }
    /// A step, or the user taking the scroll, drops an End still waiting for pages.
    func cancelEdgeJump() { edgeAfterPage = false; edgeAfterRows = nil; edgeScrollTaken = edgeScroll.serial }
    /// Whether End still waits for pages: a deferred follow stops once it doesn't.
    var endPending: Bool { edgeAfterPage }
    /// The edge jump the user (or a step) took the scroll from; its settling jumps stop.
    @ObservationIgnored private var edgeScrollTaken: Int?
    /// Whether `edge` is still the latest Home/End and nobody has scrolled since.
    func edgeScrollCurrent(_ edge: EdgeScroll) -> Bool { edge == edgeScroll && edgeScrollTaken != edge.serial }
    func stepChange(forward: Bool) {
        cancelEdgeJump()
        guard let file = loadedFile else {
            if let selectedFile, snapshot?.emptyPaths.contains(selectedFile.path) == true {
                if hasNeighbourFile(forward: forward) { stepFile(forward: forward) }
            }
            else { reveal() }; return
        }
        let targets = file.targets
        if let current = currentChange, let index = targets.firstIndex(of: current),
           (forward && index == targets.count - 1) || (!forward && index == 0) {
            if forward && file.nextOffset != nil { stepAfterPage = true; loadMore(); return }
            if hasNeighbourFile(forward: forward) { stepFile(forward: forward) }
            return
        }
        currentChange = ChangesetPresentation.step(targets, current: currentChange, fileIndex: 0, forward: forward)
        if let id = currentChange?.lineID, let line = file.diff.hunks.flatMap(\.lines).first(where: { $0.id == id }) {
            readerState.viewport = anchor(for: line); readerState.viewportOutdated = false
        }
        scrollTarget = currentChange?.lineID ?? currentChange?.hunkID
    }
    func anchor(for line: ReviewDiffLine, side: ReviewSide? = nil) -> ReviewAnchor? {
        guard let file = selectedFile else { return nil }
        let side = side ?? (line.kind == .deletion ? .old : .new)
        guard let n = side == .old ? line.oldLine : line.newLine else { return nil }
        let all = (side == .old ? loadedFile?.oldLines : loadedFile?.newLines) ?? []
        return ReviewAnchor(path: side == .old ? (loadedFile?.diff.oldPath ?? file.originalPath ?? file.path) : file.path, side: side, startLine: n, endLine: n, quotedLines: [line.content],
                            contextBefore: n > 1 && all.count >= n ? Array(all[max(0, n-3)..<(n-1)]) : [],
                            contextAfter: all.count > n ? Array(all[n..<min(all.count, n+2)]) : [])
    }
    /// The quoted lines of a range on one side: from the file's contents when
    /// they're loaded, otherwise from the diff when it shows every line of the
    /// range (as Android does). Changes Only skips contents while the drafts'
    /// quotes are all in the diff, and extending used to need them, so a tap on
    /// another line of the same hunk started a new comment there (peer C-02).
    static func rangeLines(_ range: ClosedRange<Int>, side: ReviewSide?, in file: ChangesetLoadedFile) -> [ReviewBytes]? {
        guard range.lowerBound >= 1 else { return nil }
        if (side == .old ? file.oldContent : file.newContent) != nil {
            let lines = side == .old ? file.oldLines : file.newLines
            return range.upperBound <= lines.count ? Array(lines[(range.lowerBound - 1)..<range.upperBound]) : nil
        }
        var quoted: [ReviewBytes] = []
        for hunk in file.diff.hunks {
            for line in hunk.lines {
                guard let n = side == .old ? line.oldLine : line.newLine, range.contains(n) else { continue }
                guard n == range.lowerBound + quoted.count else { return nil }
                quoted.append(line.content)
                if n == range.upperBound { return quoted }
            }
        }
        return nil
    }
    /// False when the line can't be chosen, or is too far from the open
    /// comment to extend its range: the comment stays where it was.
    @discardableResult
    func selectLine(_ line: ReviewDiffLine, side: ReviewSide? = nil) -> Bool {
        // Choosing a line (a tap, or c) takes the scroll from a pending End: its follow
        // would carry the selected row and the composer off screen.
        cancelEdgeJump()
        guard var anchor = anchor(for: line, side: side) else { return false }
        if !readerState.composerOutdated, let first = readerState.composer, first.path == anchor.path, first.side == anchor.side,
           let file = loadedFile {
            let range = min(first.startLine, anchor.startLine)...max(first.endLine, anchor.endLine)
            guard range.count <= 256 else { return false }
            if let quoted = Self.rangeLines(range, side: anchor.side, in: file) {
                anchor.startLine = range.lowerBound; anchor.endLine = range.upperBound
                anchor.quotedLines = quoted
                anchor.contextBefore = []; anchor.contextAfter = []
            }
        }
        readerState.composer = anchor
        readerState.composerOutdated = false
        readerState.viewport = anchor
        readerState.viewportOutdated = false
        scrollTarget = line.id
        return true
    }
    func commentCurrent() {
        let target = currentChange ?? loadedFile?.targets.first
        if let target { currentChange = target }
        if let id = target?.lineID, let line = loadedFile?.diff.hunks.flatMap(\.lines).first(where: { $0.id == id }) {
            selectLine(line)
        } else { commentFile() }
    }
    func commentFile() {
        guard let file = selectedFile else { return }
        readerState.composerOutdated = false
        readerState.composer = .init(resourceKind: "git-file", path: file.path, startLine: 1, endLine: 1,
                                     quotedLines: [ReviewBytes(file.path.bytes)])
    }
    func cancelComposer() { readerState.composer = nil; readerState.composerText = ""; readerState.composerOutdated = false }
    /// Opening another file parks an unfinished comment with its file and
    /// brings back the one parked on the file being opened.
    /// A phone's Back to Files (button or edge swipe): an unfinished comment
    /// waits with its file, as on iPad and Android, instead of being discarded.
    func parkOpenComposer() { parkComposer(leaving: readerState.selectedFile, opening: nil) }
    private func parkComposer(leaving from: ReviewBytes?, opening path: ReviewBytes?) {
        var parked = readerState.parked ?? []
        if let from, let anchor = readerState.composer,
           !readerState.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parked.removeAll { $0.path == from }
            parked.append(.init(path: from, anchor: anchor, text: readerState.composerText, outdated: readerState.composerOutdated))
            parked = ChangesetParkedComposer.capped(parked)
        }
        cancelComposer()
        if let path, let index = parked.firstIndex(where: { $0.path == path }) {
            let restored = parked.remove(at: index)
            readerState.composer = restored.anchor; readerState.composerText = restored.text
            readerState.composerOutdated = restored.outdated
        }
        readerState.parked = parked.isEmpty ? nil : parked
    }
    func addComment() {
        guard let anchor = readerState.composer, !readerState.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !ChangesetReviewRules.commentTooLong(readerState.composerText), readerState.drafts.count < 128 else { return }
        let draft = ChangesetDraft(comment: .init(id: UUID().uuidString, anchor: anchor, text: readerState.composerText), outdated: readerState.composerOutdated)
        do {
            let preview = try document(drafts: readerState.drafts + [draft]).preview(overallNote: readerState.overallNote)
            if let failure = preview.failure { notice = failure.message; return }
        } catch {
            notice = error.localizedDescription
            return
        }
        readerState.drafts.append(draft)
        cancelComposer()
    }
    nonisolated static let limitedReviewNote = "[partial review: this snapshot contains limited diffs; unseen changes are not covered]\n"

    func prepareReview(recipientID: String?) throws -> ChangesetPreparedReview {
        guard let snapshot else { throw ChangesetReadError.incomplete }
        guard readerState.pendingDelivery != nil || reviewSendReady else { throw ChangesetReadError.changed }
        let pending = readerState.pendingDelivery
        let document = try pending?.document ?? document()
        return .init(document: document, fingerprint: snapshot.probe.fingerprint,
                     recipientID: pending?.recipientID ?? recipientID, overallDraft: pending?.note ?? readerState.overallNote)
    }
    func document() throws -> ChangesetReviewDocument { try document(drafts: readerState.drafts) }
    private func document(drafts: [ChangesetDraft]) throws -> ChangesetReviewDocument {
        guard let snapshot else { throw ChangesetReadError.incomplete }
        return .init(workingTree: directory, branch: snapshot.probe.repository.branch, headCommit: snapshot.probe.repository.head,
                     compareBase: snapshot.probe.compareBase, compareBranch: readerState.compare,
                     compareTip: snapshot.probe.compareTip, compareSwapped: readerState.compare.map { _ in readerState.compareSwapped == true },
                     createdAt: ISO8601DateFormatter().string(from: Date()), comments: drafts.map {
                         var comment = $0.comment
                         if $0.outdated { comment.text = "[written against an earlier version]\n" + comment.text }
                         return comment
                     }, overallComment: (snapshot.files.values.contains { !$0.complete } ? Self.limitedReviewNote : "") + readerState.overallNote)
    }
    func send(document: ChangesetReviewDocument, expected: ReviewFingerprint, enqueue: @escaping @Sendable (String) async throws -> Void) async throws {
        try await send(document: document, expected: expected, recipientID: "") { pointer, _, _ in try await enqueue(pointer) }
    }
    func send(document: ChangesetReviewDocument, expected: ReviewFingerprint, recipientID: String,
              enqueue: @escaping @Sendable (String, UUID, Bool) async throws -> Void) async throws {
        let previous = readerState.pendingDelivery
        guard !sending, restored,
              previous.map({ $0.recipientID == recipientID }) ?? (reviewSendReady && !opening && expected == snapshot?.probe.fingerprint) else {
            throw ChangesetReadError.changed
        }
        onUserAction?()
        sending = true; timer?.cancel()
        defer {
            sending = false
            let waiters = sendWaiters; sendWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            refresh(force: true)
        }
        let pending: ChangesetPendingDelivery
        if let previous { pending = previous }
        else {
            let note = readerState.overallNote
            let path: String
            #if DEBUG
            if harnessFrozen { path = "/fixture/tmp/tessera-review-501/changeset-fixture.json" }
            else { path = try await writeReview(document, expected: expected) }
            #else
            path = try await writeReview(document, expected: expected)
            #endif
            pending = .init(recipientID: recipientID, path: path, document: document, note: note)
            var next = readerState
            next.pendingDelivery = pending
            try await saveDeliveryState(next)
        }
        do { try await enqueue(ReviewDelivery.pointer(path: pending.path), pending.id, previous != nil) }
        catch {
            if previous == nil, let error = error as? DocumentReviewError, error.isNotWritten {
                var next = readerState
                next.pendingDelivery = nil
                try await saveDeliveryState(next)
            }
            if error is CancellationError { throw error }
            throw ChangesetSendRefusal(reason: error, path: pending.path)
        }
        var next = readerState
        let ids = pending.commentIDs
        next.drafts.removeAll { ids.contains($0.id) }
        if next.overallNote == pending.note { next.overallNote = "" }
        next.pendingDelivery = nil
        try await saveDeliveryState(next)
        showSend = false
        notice = String(localized: "Review handed to the agent send queue")
    }
    private func writeReview(_ document: ChangesetReviewDocument, expected: ReviewFingerprint) async throws -> String {
        try await reader.writeReview(document: document, expected: expected,
            compare: readerState.compare, swapped: readerState.compareSwapped == true)
    }
    private func saveDeliveryState(_ state: ChangesetReaderState) async throws {
        let previous = readerState
        readerState = state
        saveTask?.cancel()
        saveRevision &+= 1
        do { try await draftFile?.saveDelivery(state, revision: saveRevision) }
        catch {
            if readerState == state { readerState = previous }
            else {
                readerState.pendingDelivery = previous.pendingDelivery
                let ids = Set(state.drafts.map(\.id)).union(readerState.drafts.map(\.id))
                readerState.drafts += previous.drafts.filter { !ids.contains($0.id) }
                if readerState.overallNote == state.overallNote { readerState.overallNote = previous.overallNote }
            }
            throw error
        }
    }
    func rememberViewport(_ line: ReviewDiffLine, userInitiated: Bool = false) {
        guard !readerState.viewportOutdated || userInitiated else { return }
        if let anchor = anchor(for: line), anchor != readerState.viewport || readerState.viewportOutdated {
            if readerState.viewportOutdated { notice = nil }
            readerState.viewport = anchor; readerState.viewportOutdated = false
        }
    }
    private func persist(immediate: Bool = false) {
        guard restored, let draftFile else { return }
        saveTask?.cancel()
        saveRevision &+= 1
        let revision = saveRevision, state = readerState
        saveTask = Task {
            if !immediate { do { try await Task.sleep(for: .milliseconds(750)) } catch { return } }
            guard !Task.isCancelled else { return }
            await draftFile.save(state, revision: revision)
        }
    }
    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    #if DEBUG
    var harnessRestorePending: Bool { get async { await draftFile?.restorePending == true } }
    var harnessPages: [ChangesetLoadedFile] = []
    var harnessHoldsPages = false
    @ObservationIgnored private var harnessPageRelease: AsyncStream<Void>.Continuation?
    func releaseHarnessPage() { harnessPageRelease?.finish(); harnessPageRelease = nil }
    var harnessFrozen = false
    var harnessComparison: ((String?, Bool) -> Void)?
    var harnessAgentCenter: Bool?
    var harnessAgents: [ChangesetAgentChoice]?
    func seed(_ result: ChangesetReadResult, state: ChangesetReaderState = .init()) {
        refreshState = result.refresh
        readerState = state; apply(result)
    }
    func seedFailure(_ message: String) { failure = message }
    /// The harness's stand-in for a background read: the review can't send
    /// for `seconds`, as during a poll or a page read.
    func harnessRead(for seconds: Double) async {
        // Only a frozen scene: a real read owns `loading` otherwise.
        guard harnessFrozen else { return }
        loading = true
        try? await Task.sleep(for: .seconds(seconds))
        loading = false
    }
    #endif
}

/// Value-only row construction; callers run this outside MainActor.
struct ChangesetRowsKey: Equatable, Sendable {
    var revision: UUID
    var fullFile: Bool
    var gaps: Set<String>
    var anchors: [ReviewAnchor]
    var viewport: ReviewAnchor? = nil
}

enum ChangesetRowCache {
    static func index(_ rows: [ChangesetDisplayRow]) -> [String: Int] {
        var result: [String: Int] = [:]
        result.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            if Task.isCancelled { return [:] }
            if result[row.id] == nil { result[row.id] = index }
        }
        return result
    }
    static func detached<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        // The worker starts inside the handler: created before it, a parent
        // cancelled while the worker already ran reached it only once the
        // handler was installed, after the worker's own checks had passed.
        let worker = ChangesetDetachedWorker<T>()
        return try await withTaskCancellationHandler {
            try await worker.start(operation).value
        } onCancel: {
            worker.cancel()
        }
    }
    static func build(file: ChangesetLoadedFile, split: Bool, fullFile: Bool,
                      gaps: Set<String>, anchors: [ReviewAnchor]) -> [ChangesetDisplayRow] {
        if fullFile { return (split ? file.fullSplit : file.full) ?? (split ? file.split : file.changes) }
        guard let full = split ? file.fullSplit : file.full else { return split ? file.split : file.changes }
        var output: [ChangesetDisplayRow] = [], gap: [ChangesetDisplayRow] = []
        func flush() {
            guard let first = gap.first else { return }
            let id = "gap:\(file.diff.id):\(first.old?.oldLine ?? 1):\(first.new?.newLine ?? 1)"
            let anchored = anchors.contains { anchor in
                gap.contains { row in
                    if Task.isCancelled { return false }
                    let line = anchor.side == .old ? row.old : row.new
                    let n = anchor.side == .old ? line?.oldLine : line?.newLine
                    return n.map { $0 >= anchor.startLine && $0 <= anchor.endLine } ?? false
                }
            }
            if gaps.contains(id) || anchored { output += gap }
            else { output.append(.init(id: id, unchanged: true, gapCount: gap.count)) }
            gap.removeAll(keepingCapacity: true)
        }
        for row in full {
            if Task.isCancelled { return [] }
            if row.unchanged { gap.append(row) }
            else { flush(); output.append(row) }
        }
        flush(); return output
    }

}

/// Cancels a detached worker however its parent's cancellation and its
/// creation interleave.
final class ChangesetDetachedWorker<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<T, Error>?
    private var cancelled = false

    /// Registered before it can run. Created first and stored after, a worker
    /// could run past its own cancellation checks while a cancel in between
    /// found no task to reach (1 run in ~130 of a stress loop; the e19/e26
    /// testCancellingRowRebuildCancelsItsDetachedWorker failures).
    func start(_ operation: @escaping @Sendable () async throws -> T) -> Task<T, Error> {
        lock.lock()
        let worker = Task.detached(priority: .userInitiated) { [self] in
            try checkStarted()
            return try await operation()
        }
        task = worker; let cancelled = cancelled
        lock.unlock()
        if cancelled { worker.cancel() }
        return worker
    }

    /// The worker's first step waits for `start` to register it.
    private func checkStarted() throws {
        lock.lock(); let cancelled = cancelled; lock.unlock()
        if cancelled { throw CancellationError() }
    }

    func cancel() {
        lock.lock(); cancelled = true; let worker = task; lock.unlock()
        worker?.cancel()
    }
}
