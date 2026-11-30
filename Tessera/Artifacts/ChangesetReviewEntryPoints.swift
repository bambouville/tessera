import SwiftUI
import TesseraCore

#if DEBUG
private struct ChangesetFixtureEntriesKey: EnvironmentKey {
    static let defaultValue: [String: ChangesetFolderEntry]? = nil
}
extension EnvironmentValues {
    var changesetFixtureEntries: [String: ChangesetFolderEntry]? {
        get { self[ChangesetFixtureEntriesKey.self] }
        set { self[ChangesetFixtureEntriesKey.self] = newValue }
    }
}
#endif

struct ChangesetFolderEntry: Sendable {
    var repository: ReviewRepository
    var count: Int
    var additions: Int? = nil
    var deletions: Int? = nil
}

struct ChangesetLookupRoute: Equatable {
    let host: String
    let revision: Int
    let route: String
    let foreground: Bool
}

@MainActor
final class ChangesetDirectoryCache {
    private let limit: Int
    private var route: ChangesetLookupRoute?
    private var repositories: [String: ReviewRepository] = [:]

    init(limit: Int = .max) { self.limit = limit }

    func worktree(directory: String, route: ChangesetLookupRoute) -> ReviewBytes? {
        self.route == route ? repositories[directory]?.worktree : nil
    }

    func retain(_ directories: [String: Set<String>]) {
        repositories = repositories.filter { directories[$0.key] != nil }
    }

    func repository(directory: String, route: ChangesetLookupRoute, reader: ChangesetReviewReader) async throws -> ReviewRepository {
        if self.route != route {
            self.route = route
            repositories.removeAll()
        }
        if let repository = repositories[directory] { return repository }
        let repository = try await reader.locate(ReviewBytes(directory))
        try Task.checkCancellation()
        guard self.route == route else { throw CancellationError() }
        if repositories.count >= limit, let first = repositories.keys.first { repositories.removeValue(forKey: first) }
        repositories[directory] = repository
        return repository
    }
}

extension ChangesetReviewReader {
    /// Retain command order, including failures, so concurrent completion does
    /// not change which command or parser error the serial entry path reported.
    private func entryCommands(_ requests: [ReviewCommandRequest]) async -> [Result<ReviewCommandOutput, Error>] {
        await withTaskGroup(of: (Int, Result<ReviewCommandOutput, Error>).self) { group in
            var outputs = Array(repeating: Result<ReviewCommandOutput, Error>.failure(CancellationError()), count: requests.count)
            func submit(_ index: Int) {
                let request = requests[index]
                group.addTask {
                    do {
                        let output = try await self.command(request.operation, directory: request.directory, path: request.path)
                        return (index, .success(output))
                    } catch { return (index, .failure(error)) }
                }
            }
            var next = min(3, requests.count)
            for index in 0..<next { submit(index) }
            while let (index, output) = await group.next() {
                outputs[index] = output
                if next < requests.count { submit(next); next += 1 }
            }
            return outputs
        }
    }

    func entry(directory: ReviewBytes, includeCounts: Bool = false) async throws -> ChangesetFolderEntry {
        try await entry(repository: locate(directory), includeCounts: includeCounts)
    }

    /// Entries read page 0 only: one `git status` per lookup however large
    /// the tree (page 0 counts the whole list on the host).
    private func entryList(_ operation: String, directory: ReviewBytes, include: Bool = true) async throws -> ReviewListAssembly? {
        guard include else { return nil }
        return try await list(ReviewCommandRequest(operation: operation, directory: directory), firstPageOnly: true)
    }
    /// Files an entry counts. When only page 0 was read, the whole list's
    /// record count less what page 0 shows is ignored or nested (approximate).
    nonisolated static func entryCount(counted: Int, seen: Int, list: ReviewListAssembly?) -> Int {
        guard let list else { return counted }
        if list.complete { return counted + list.omittedEntries }
        return max(counted, list.totalEntries - (seen - counted))
    }

    func entry(repository: ReviewRepository, includeCounts: Bool = false) async throws -> ChangesetFolderEntry {
        // Status and numstat read their first page only, so a large tree (an
        // unignored node_modules) still shows its entry and count cheaply.
        async let statusList = entryList("status", directory: repository.worktree)
        async let statsList = entryList("numstat", directory: repository.worktree, include: includeCounts)
        let outputs = await entryCommands([ReviewCommandRequest(operation: "worktrees", directory: repository.worktree)])
        let listed = try await statusList
        let status = try entryParse("status") {
            let value = ChangesetReviewReader.parsedStatus(listed?.bytes ?? Data())
            guard listed != nil, value.complete else { throw ChangesetReadError.incomplete }
            return value
        }
        let treeBytes = try outputs[0].get().bytes
        let trees = try entryParse("worktrees") { try ChangesetParsers.worktrees(treeBytes) }
        let nested = trees.filter { $0.path != repository.worktree && $0.path.bytes.starts(with: repository.worktree.bytes + Data([47])) }
        let counted = status.entries.filter { entry in
            let path = repository.worktree.bytes + Data([47]) + entry.path.bytes
            return entry.kind != "!" && !nested.contains { path == $0.path.bytes || path.starts(with: $0.path.bytes + Data([47])) }
        }.count
        var updated = repository
        if let branch = status.headers["branch.head"] { updated.branch = branch == "(detached)" ? "HEAD" : branch }
        if let head = status.headers["branch.oid"] { updated.head = head == "(initial)" ? nil : head }
        var entry = ChangesetFolderEntry(repository: updated, count: Self.entryCount(counted: counted, seen: status.entries.count, list: listed))
        if includeCounts {
            let statsAssembly = try await statsList
            // Line counts from part of a list would mislead: show none.
            guard listed?.complete != false, statsAssembly?.complete != false else { return entry }
            var stats = ChangesetReviewReader.listed(try ChangesetReviewReader.parsedNumstat(statsAssembly?.bytes ?? Data()),
                                                     in: status, omitted: listed?.omittedEntries ?? 0)
            let untracked = status.entries.filter { file in
                let absolute = repository.worktree.bytes + Data([47]) + file.path.bytes
                return file.kind == "?" && !nested.contains { absolute == $0.path.bytes || absolute.starts(with: $0.path.bytes + Data([47])) }
            }.map(\.path)
            if untracked.count <= ChangesetReviewReader.untrackedNumstatLimit {
                stats += try ChangesetReviewReader.parsedNumstat(await batch("untrackedNumstats", directory: repository.worktree, paths: untracked))
            }
            stats.removeAll { stat in
                let absolute = repository.worktree.bytes + Data([47]) + stat.path.bytes
                return nested.contains { absolute == $0.path.bytes || absolute.starts(with: $0.path.bytes + Data([47])) }
            }
            entry.additions = stats.reduce(0) { $0 + ($1.additions ?? 0) }
            entry.deletions = stats.reduce(0) { $0 + ($1.deletions ?? 0) }
        }
        return entry
    }
}

/// Process-session de-duplication shared by Files and thread entry points.
@MainActor
final class ChangesetEntryDiagnostics {
    static let shared = ChangesetEntryDiagnostics()
    private var seen = Set<[String]>()
    private let record: (String) -> Void
    init(record: @escaping (String) -> Void = { DiagnosticLogStore.appendApp($0) }) { self.record = record }
    static let maximumSeen = 256
    func append(host: String, directory: String, stage: String, reason: String, route: String, elapsed: Int, stderr: Data = Data()) {
        // A folder outside any repository is the ordinary answer, not a
        // failure (git runs with LC_ALL=C, so its message is stable).
        if stage == "locate", String(decoding: stderr, as: UTF8.self).contains("not a git repository") { return }
        // Bounded: browsing many folders must not grow memory without end.
        if seen.count >= Self.maximumSeen { seen.removeAll() }
        guard seen.insert([host, directory, reason]).inserted else { return }
        // The diagnostic sink redacts secrets/endpoints and path= fields, not
        // arbitrary paths embedded in stderr. Scrub those before truncation.
        let redacted = SensitiveDataRedaction.redact(String(decoding: stderr, as: UTF8.self))
            .replacingOccurrences(of: #"/[^\r\n]*"#, with: "<path>", options: .regularExpression)
        var bytes = Data(Data(redacted.utf8).prefix(120))
        while String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        let prefix = String(decoding: bytes, as: UTF8.self)
        record("changeset-entry stage=\(stage) reason=\(reason) route=\(route) elapsed-ms=\(elapsed) stderr='\(prefix)'")
    }
}

@MainActor
func lookupChangesetEntry(host: String, directory: String, foreground: Bool, route: String,
                          execute: @escaping ChangesetExecute,
                          diagnostics: ChangesetEntryDiagnostics = .shared,
                          locate: ((ChangesetReviewReader) async throws -> ReviewRepository)? = nil,
                          summarize: Bool = true,
                          publish: (ChangesetFolderEntry) -> Void) async {
    let start = ContinuousClock.now
    var stage = "route"
    func record(_ reason: String, stderr: Data = Data()) {
        let ms = start.duration(to: .now).components
        diagnostics.append(host: host, directory: directory, stage: stage, reason: reason, route: route,
                           elapsed: Int(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000), stderr: stderr)
    }
    guard foreground else { record("not-foreground"); return }
    guard route != "none" else { record("no-route"); return }
    // A Mosh route that would need a prompt (or is in its failed-dial backoff)
    // waits for a user action; a lookup never dials it.
    guard route != "session-aux-tap" else { record("needs-tap"); return }
    do {
        let reader = ChangesetReviewReader(execute: execute, entryEvidence: true)
        stage = "locate"
        let repository: ReviewRepository
        if let locate { repository = try await locate(reader) }
        else { repository = try await reader.locate(ReviewBytes(directory)) }
        try Task.checkCancellation()
        publish(ChangesetFolderEntry(repository: repository, count: -1))
        record("success")
        guard summarize else { return }
        stage = "summary"
        let entry = try await reader.entry(repository: repository)
        try Task.checkCancellation()
        publish(entry)
    } catch is CancellationError { return }
    catch {
        let failure = error as? ChangesetEntryFailure
        let reason: String
        if case ChangesetReadError.incomplete = error { reason = "decode" }
        else if error is ChangesetError { reason = "decode" }
        else { reason = failure?.reason ?? String(describing: type(of: error)) }
        record(reason, stderr: failure?.stderr ?? Data())
    }
}

@MainActor
struct ChangesetFolderEntryView: View {
    enum Style { case folder, allChanges }
    let hostID: UUID
    let directory: String
    var file: String? = nil
    var sessionID: UUID? = nil
    var style: Style = .folder
    @Environment(ArtifactsStore.self) private var store: ArtifactsStore?
    @Environment(\.openArtifact) private var openArtifact
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.designTokens) private var T
    @State private var entry: ChangesetFolderEntry?
    #if DEBUG
    @Environment(\.changesetFixtureEntries) private var fixtureEntries
    #endif

    var body: some View {
        // A stack, not a Group: a Group hands its modifiers to its children,
        // so with no entry yet the loading task below would never run.
        ZStack {
            if let entry, canOpen(entry) {
                Button {
                    var relative: ReviewBytes?
                    if let file, Data(file.utf8).starts(with: entry.repository.worktree.bytes + Data([47])) {
                        relative = ReviewBytes(Data(Data(file.utf8).dropFirst(entry.repository.worktree.bytes.count + 1)))
                    }
                    openArtifact?(.init(hostID: hostID, target: .changes(directory: entry.repository.worktree, file: relative, agent: nil),
                                        origin: .files, sessionID: sessionID))
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.forwardslash.minus")
                        if style == .allChanges { Text("All Changes") }
                        else {
                            if entry.count < 0 { Text("Changes in This Folder") } else { Text("\(entry.count) changes") }
                            Spacer(); Text(verbatim: entry.repository.branch).lineLimit(1)
                        }
                        Image(systemName: "chevron.right").font(.system(size: 10))
                    }
                    .font(Typography.ui(size: 11).monospacedDigit())
                    .foregroundStyle(T.fgMuted).padding(.horizontal, 12).frame(minHeight: 44)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).background(T.inputBg)
                .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 0.5) }
                .accessibilityIdentifier("changeset-folder-entry")
            }
        }
        .task(id: hostID.uuidString + directory + String(store?.changesetSourceRevision ?? 0) + String(scenePhase == .active)) {
            entry = nil
            #if DEBUG
            if let fixtureEntries { entry = scenePhase == .active ? fixtureEntries[directory] : nil; return }
            #endif
            guard directory.hasPrefix("/"), let store else { return }
            await lookupChangesetEntry(host: hostID.uuidString, directory: directory, foreground: scenePhase == .active,
                route: store.changesetEntryRoute(hostID: hostID.uuidString), execute: store.changesetExecutor(hostID: hostID.uuidString)) { entry = $0 }
        }
        .stackBoundary()
    }
    private func canOpen(_ entry: ChangesetFolderEntry) -> Bool {
        #if DEBUG
        if fixtureEntries != nil { return true }
        #endif
        return ChangesetReviewRules.entryVisible(repository: entry.repository, live: store?.changesetRouteAvailable(hostID: hostID.uuidString) == true)
    }

}

@MainActor
struct ChangesetThreadEntryView: View {
    enum Style { case rows, glyph }
    let thread: AgentThreadSnapshot
    var cwd: String?
    var style: Style = .rows
    var editedPaths: Set<String>? = nil
    @Environment(ArtifactsStore.self) private var store: ArtifactsStore?
    @Environment(\.openArtifact) private var openArtifact
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.designTokens) private var T
    @State private var entries: [ChangesetFolderEntry] = []
    @State private var resolvedScope: LookupScope?
    @State private var directoryCache = ChangesetDirectoryCache()
    @State private var completedDirectories: [String: Set<String>] = [:]
    @State private var projection: DirectoryProjection?
    #if DEBUG
    @Environment(\.changesetFixtureEntries) private var fixtureEntries
    #endif
    private struct EditInput: Equatable, Sendable {
        let threadID: AgentThreadID
        let cwd: String?
        let projected: Set<String>?
        let edits: [AgentEditRecord]
        let messages: [AgentMessage]
    }

    private struct DirectoryProjection: Equatable {
        let threadID: AgentThreadID
        let directories: [String: Set<String>]
    }

    private struct LookupScope: Equatable {
        let threadID: AgentThreadID
        let route: ChangesetLookupRoute
    }

    private struct ResolutionKey: Equatable {
        let scope: LookupScope
        let directories: [String: Set<String>]
    }

    static func directories(edits: [String], cwd: String?) -> [String] {
        Set(edits.compactMap { directory(for: $0, cwd: cwd) }).sorted()
    }

    private nonisolated static func directory(for path: String, cwd: String?) -> String? {
        guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("~") else { return nil }
        let absolute: String
        if path.hasPrefix("/") { absolute = path }
        else if let cwd, cwd.hasPrefix("/"), !cwd.contains("\0") {
            absolute = (cwd as NSString).appendingPathComponent(path)
        } else { return nil }
        return ((absolute as NSString).standardizingPath as NSString).deletingLastPathComponent
    }

    private nonisolated static func project(_ input: EditInput) async -> [String: Set<String>] {
        // Older snapshots and fixtures carry edits only in their records.
        var paths = input.projected ?? Set(input.edits.compactMap(\.path))
        for message in input.messages {
            if Task.isCancelled { return [:] }
            for case .edit(let path?, _) in message.blocks { paths.insert(path) }
        }
        var directories: [String: Set<String>] = [:]
        for path in paths {
            if let directory = directory(for: path, cwd: input.cwd) { directories[directory, default: []].insert(path) }
        }
        return directories
    }

    var body: some View {
        let threadID = thread.summary.id
        let host = threadID.hostID.uuidString
        let live = store?.changesetRouteAvailable(hostID: host) == true
        let scope = LookupScope(threadID: threadID, route: .init(host: host, revision: store?.changesetLookupRevision ?? 0,
            route: live ? store?.changesetEntryRoute(hostID: host) ?? "none" : "none", foreground: scenePhase == .active))
        let input = EditInput(threadID: threadID, cwd: cwd, projected: editedPaths,
            edits: editedPaths == nil ? thread.changes.edits : [], messages: editedPaths == nil ? thread.messages : [])
        let directories = projection?.threadID == threadID ? projection?.directories ?? [:] : [:]
        let key = ResolutionKey(scope: scope, directories: directories)
        // The stable container runs resolution even when there is no glyph yet.
        return ZStack {
            if resolvedScope == scope, !directories.isEmpty, !entries.isEmpty {
                if style == .glyph {
                    if entries.count == 1, let entry = entries.first {
                        Button { open(entry) } label: { glyph }
                            .accessibilityIdentifier("agent-center-v2-changes")
                            .accessibilityLabel("Changes")
                            .accessibilityValue(entryCountDescription)
                    } else {
                        Menu {
                            ForEach(entries, id: \.repository.worktree) { entry in
                                Button { open(entry) } label: { Text(verbatim: rowTitle(entry)) }
                            }
                        } label: { glyph }
                        .menuOrder(.fixed)
                        .accessibilityIdentifier("agent-center-v2-changes")
                        .accessibilityLabel("Changes")
                        .accessibilityValue(entryCountDescription)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entries, id: \.repository.worktree) { entry in
                            Button { open(entry) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Typography.uiText(rowTitle(entry), size: 11, codeTokens: [(entry.repository.worktree.text as NSString).lastPathComponent])
                                    Text(verbatim: entry.repository.worktree.text)
                                        .font(Typography.code(size: 11))
                                        .foregroundStyle(T.fgDim).textSelection(.enabled)
                                }
                                    .font(Typography.ui(size: 11)).foregroundStyle(T.fgMuted)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("changeset-thread-entry")
                }
            }
        }
        .buttonStyle(.plain)
        .task(id: input) {
            let next = DirectoryProjection(threadID: threadID, directories: await Self.project(input))
            if !Task.isCancelled, projection != next { projection = next }
        }
        .task(id: key) { await resolve(key) }
        .stackBoundary()
    }

    private func resolve(_ key: ResolutionKey) async {
        let route = key.scope.route
        let paths = key.directories.keys.sorted()
        guard !Task.isCancelled else { return }
        if resolvedScope != key.scope {
            entries = []; completedDirectories = [:]; resolvedScope = key.scope
        }
        #if DEBUG
        if let fixtureEntries {
            var roots = Set<ReviewBytes>()
            entries = route.foreground ? paths.compactMap { fixtureEntries[$0] }.filter { roots.insert($0.repository.worktree).inserted } : []
            return
        }
        #endif
        guard let store, route.foreground, route.route != "none" else { return }
        var changed = Set(completedDirectories.keys.compactMap { path in
            key.directories[path] == nil ? directoryCache.worktree(directory: path, route: route) : nil
        })
        directoryCache.retain(key.directories)
        let execute = store.changesetExecutor(hostID: route.host)
        let existing = Dictionary(uniqueKeysWithValues: entries.map { ($0.repository.worktree, $0) })
        var roots: [ReviewBytes: String] = [:]
        var found: [ChangesetFolderEntry] = []
        for path in paths {
            await lookupChangesetEntry(host: route.host, directory: path, foreground: route.foreground,
                route: route.route, execute: execute, locate: { reader in
                    try await directoryCache.repository(directory: path, route: route, reader: reader)
                }, summarize: false) { entry in
                    let root = entry.repository.worktree
                    if completedDirectories[path] != key.directories[path] { changed.insert(root) }
                    if roots[root] == nil {
                        roots[root] = path
                        found.append(existing[root] ?? entry)
                    }
                }
            guard !Task.isCancelled else { return }
        }
        entries = found
        for index in found.indices where found[index].count < 0 || changed.contains(found[index].repository.worktree) {
            let repository = found[index].repository
            guard let directory = roots[repository.worktree] else { continue }
            await lookupChangesetEntry(host: route.host, directory: directory, foreground: route.foreground,
                route: route.route, execute: execute, locate: { _ in repository }) { summary in
                    if summary.count >= 0 { entries[index] = summary }
                }
            guard !Task.isCancelled else { return }
        }
        completedDirectories = key.directories
    }
    private var entryCountDescription: String {
        entries.contains { $0.count < 0 } ? String(localized: "Changes") : String(entries.reduce(0) { $0 + $1.count })
    }
    private var glyph: some View {
        Image(systemName: "plus.forwardslash.minus").font(ChromeStrip.glyphFont)
            .foregroundStyle(T.fgMuted).frame(width: 44, height: 44).contentShape(Rectangle())
    }
    private func rowTitle(_ entry: ChangesetFolderEntry) -> String {
        let label = entry.count < 0 ? String(localized: "Changes in This Folder") : "± \(entry.count)"
        return "\((entry.repository.worktree.text as NSString).lastPathComponent) · \(entry.repository.branch) · \(label)"
    }
    private func open(_ entry: ChangesetFolderEntry) {
        openArtifact?(.init(hostID: thread.summary.id.hostID,
            target: .changes(directory: entry.repository.worktree, file: nil, agent: ChangesetAgentChoice.identity(thread.summary.id)),
            origin: .agentEdit, sessionID: thread.binding?.liveSessionID))
    }
}

struct ChangesetAgentChoice: Identifiable {
    var id: String
    var title: String
    var detail: String
    var cwd: ReviewBytes?
    var enqueue: @Sendable (String) async throws -> Void
    static func identity(_ id: AgentThreadID) -> String {
        ReviewIdentity.key([Data(id.hostID.uuidString.utf8), Data(id.providerID.rawValue.utf8), Data(id.providerSessionID.utf8)])
    }
}
