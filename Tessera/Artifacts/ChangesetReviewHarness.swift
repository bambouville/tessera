#if DEBUG
import SwiftUI
import TesseraCore

/// Host-free entry through the real Artifacts browser, reducer and tab content.
/// Fixtures are copied byte-for-byte from the core's committed offline captures.
@MainActor
struct ChangesetReviewHarnessView: View {
    static var isEnabled: Bool { ProcessInfo.processInfo.environment["TESSERA_CHANGESET_HARNESS"] == "1" }
    @State private var artifactOpener = StableOpenArtifactAction()
    @State private var store: ArtifactsBrowserPreviewStore
    private let scene: String
    private let reviewModel: ChangesetReviewModel
    private let entry: ChangesetFolderEntry
    private let thread: AgentThreadSnapshot
    init() {
        let scene = ProcessInfo.processInfo.environment["TESSERA_CHANGESET_SCENE"] ?? "unified"
        self.scene = scene
        let store = ArtifactsBrowserPreviewStore(scene: "empty")
        let model = ChangesetReviewHarness.make(scene: scene)
        reviewModel = model
        entry = .init(repository: model.snapshot!.probe.repository, count: scene == "entry-points" ? 0 : model.files.count)
        let threadID = AgentThreadID(hostID: UUID(uuidString: model.hostID)!, providerID: .claude, providerSessionID: "fixture")!
        thread = AgentThreadSnapshot(summary: .init(id: threadID, title: "fixture agent", providerName: "claude",
            availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: false)),
            messages: [], changes: .init(edits: [.init(id: "fixture", path: "/fixture/repo/plain.txt")]), cursor: nil, hasMore: false, binding: nil)
        store.seedChangeset(model)
        model.onOpenTree = { directory in
            let other = ChangesetReviewHarness.make(scene: "clean", directory: directory)
            store.seedChangeset(other)
        }
        _store = State(initialValue: store)
    }
    var body: some View {
        VStack(spacing: 0) {
            if scene == "entry-points" {
                ChangesetFolderEntryView(hostID: UUID(uuidString: entryHost)!, directory: "/fixture/repo")
                ChangesetFolderEntryView(hostID: UUID(uuidString: entryHost)!, directory: "/fixture/repo", file: "/fixture/repo/plain.txt", style: .allChanges)
                // The thread bar's glyph and the thread list's rows.
                ChangesetThreadEntryView(thread: thread, style: .glyph)
                ChangesetThreadEntryView(thread: thread, style: .rows)
            }
            if scene == "no-repository" {
                Text(verbatim: "/fixture/notes")
                ChangesetFolderEntryView(hostID: UUID(uuidString: entryHost)!, directory: "/fixture/notes")
                Spacer()
            } else { ArtifactsBrowserView(store: store) }
        }
        // As ArtifactsBrowserHarnessView: the app's "artifacts-page" identifier
        // on this harness must not replace its controls' own identifiers.
        .accessibilityElement(children: .contain)
        // Model an embedded desk container without involving sessions or hosts.
        .ignoresSafeArea(.keyboard, edges: ProcessInfo.processInfo.environment["TESSERA_CHANGESET_IGNORE_KEYBOARD"] == "1" ? .bottom : [])
        .environment(\.changesetFixtureEntries, scene == "no-repository" ? [:] : ["/fixture/repo": entry])
        .environment(\.openArtifact, artifactOpener.update { [store] request in store.open(request) })
        .task {
            // Send pressed in the open sheet while this read runs must wait for it (peer S-09, r7).
            // The read starts once the sheet is up: preparing a review refuses mid-read.
            if scene == "send-while-reading" {
                for _ in 0..<150 where !reviewModel.showSend {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                // No sheet, no read: the probe then fails on the missing Send.
                guard reviewModel.showSend else { return }
                await reviewModel.harnessRead(for: 8)
                return
            }
            guard scene == "live" else { return }
            for revision in 1...3 {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await ChangesetReviewHarness.advance(reviewModel, revision: revision)
            }
        }
    }
    private var entryHost: String { "D0C5A11E-0000-4000-8000-00000000D0C5" }

}

@MainActor
enum ChangesetReviewHarness {
    static func make(scene: String, directory: ReviewBytes = ReviewBytes("/fixture/repo")) -> ChangesetReviewModel {
        let host = "D0C5A11E-0000-4000-8000-00000000D0C5"
        let model = ChangesetReviewModel(hostID: host, directory: directory, execute: { _, _ in
            // This fixture is intentionally incapable of opening a connection.
            throw FileBridgeError.remoteOperationFailed("host-free fixture")
        })
        model.harnessFrozen = true
        // The preview store does not drive tab visibility as ArtifactsStore does;
        // without this, visible-row paging requests are dropped by the model.
        model.visible = true
        model.harnessHoldsPages = ProcessInfo.processInfo.environment["TESSERA_CHANGESET_HOLD_PAGES"] == "1"
        model.harnessAgentCenter = !["agent-off", "agent-off-composer"].contains(scene)
        model.harnessAgents = scene == "no-agent" || scene == "agent-off" || scene == "agent-off-composer" ? [] : [
            .init(id: "fixture-agent", title: "fixture agent", detail: "claude · working", cwd: directory, enqueue: { _ in
                // The agent's prompt holds unsent text: the refusal must say so.
                if scene == "send-refused" { throw DocumentReviewError.notSent(.terminalDraft) }
            })
        ]
        var status = ChangesetParsers.status(statusBytes)
        status.entries.removeAll { $0.kind == "!" || $0.path.text == "linked/" || $0.path.text == "sub-source/" }
        var stats = try! ChangesetParsers.numstat(numstatBytes)
        let diff = ChangesetParsers.diff(patchBytes)
        let repository = try! ChangesetParsers.repository(Data((directory.text + "\0" + directory.text + "/.git\0" + "/fixture/repo/.git\0feature\0" + "c4c16edbccd4bd91d3f24778d1a58fa2cdf0c07e\0").utf8))
        let trees = try! ChangesetParsers.worktrees(worktreeBytes)
        let branches = try! ChangesetParsers.branches(branchBytes)
        var loaded: [ReviewBytes: ChangesetLoadedFile] = [:]
        for file in diff.files {
            let old: Data?, new: Data?
            switch file.path.text {
            case "crlf.txt": old = oldBytes; new = newBytes
            case "plain.txt": old = Data("one\ntwo\nthree\nfour\n".utf8); new = Data("one\nTWO\nthree\nmore\nfour\n".utf8)
            case "delete.txt": old = Data("delete me\n".utf8); new = Data()
            case "mode.sh": old = Data("#!/bin/sh\n".utf8); new = old
            case "renamed\tnew.txt": old = Data("rename\n".utf8); new = old
            default: old = nil; new = nil
            }
            loaded[file.path] = .make(file, old: old, new: new)
        }
        let byteDiff = ChangesetParsers.diff(longBytes)
        for file in byteDiff.files { loaded[file.path] = .make(file, old: nil, new: nil, oversized: true) }
        // Additional app-only presentation fixtures use core parsers too.
        status.entries += ChangesetParsers.status(Data("? pnpm-lock.yaml\0".utf8)).entries
        stats += try! ChangesetParsers.numstat(Data("212\t4\tpnpm-lock.yaml\0".utf8))
        let lock = ChangesetParsers.diff(Data("diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml\n--- a/pnpm-lock.yaml\n+++ b/pnpm-lock.yaml\n@@ -1 +1 @@\n-old\n+new\n".utf8)).files[0]
        loaded[lock.path] = .make(lock, old: Data("old\n".utf8), new: Data("new\n".utf8))
        var combined = diff
        combined.files += byteDiff.files + [lock]
        if ["gap", "gap-comment", "full", "split"].contains(scene) {
            let head = repository.head!
            status.entries += ChangesetParsers.status(Data("1 .M N... 100644 100644 100644 \(head) \(head) gap.txt\0".utf8)).entries
            stats += try! ChangesetParsers.numstat(Data("2\t2\tgap.txt\0".utf8))
            let patch = "diff --git a/gap.txt b/gap.txt\n--- a/gap.txt\n+++ b/gap.txt\n@@ -6,3 +6,3 @@\n line 6\n-line 7\n+changed 7\n line 8\n@@ -17,3 +17,3 @@\n line 17\n-line 18\n+changed 18\n line 19\n"
            let file = ChangesetParsers.diff(Data(patch.utf8)).files[0]
            let old = (1...24).map { "line \($0)\n" }.joined()
            let new = old.replacingOccurrences(of: "line 7\n", with: "changed 7\n").replacingOccurrences(of: "line 18\n", with: "changed 18\n")
            loaded[file.path] = .make(file, old: Data(old.utf8), new: Data(new.utf8))
            combined.files.append(file)
        }
        if scene == "long-line" {
            // Peer D-10 (unicode-long): one line of about 22,000 characters
            // with a changed segment deep inside, as the live fixture has.
            let head = repository.head!
            status.entries += ChangesetParsers.status(Data("1 .M N... 100644 100644 100644 \(head) \(head) long.txt\0".utf8)).entries
            stats += try! ChangesetParsers.numstat(Data("1\t1\tlong.txt\0".utf8))
            let segments = (1...1_600).map { "segment-" + String(format: "%05d", $0) }
            let oldLine = segments.joined(separator: " ")
            let newLine = segments.enumerated().map { $0.offset == 1_200 ? "SEGMENT-CHANGED" : $0.element }.joined(separator: " ")
            let tail = (2...40).map { "short line \($0)\n" }.joined()
            let patch = "diff --git a/long.txt b/long.txt\n--- a/long.txt\n+++ b/long.txt\n@@ -1,4 +1,4 @@\n-\(oldLine)\n+\(newLine)\n short line 2\n short line 3\n short line 4\n"
            let file = ChangesetParsers.diff(Data(patch.utf8)).files[0]
            loaded[file.path] = .make(file, old: Data((oldLine + "\n" + tail).utf8), new: Data((newLine + "\n" + tail).utf8))
            combined.files.append(file)
        }
        if ["large-diff", "large-diff-split", "replacement-diff-split"].contains(scene) {
            let replacement = scene == "replacement-diff-split"
            let patch = replacement ? Data(("diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n@@ -1,20000 +1,20000 @@\n" +
                (1...20_000).map { "-old line \($0)\n" }.joined() +
                (1...20_000).map { "+new line \($0)\n" }.joined()).utf8) : Data(("diff --git a/large.txt b/large.txt\nnew file mode 100644\n--- /dev/null\n+++ b/large.txt\n@@ -0,0 +1,40000 @@\n" +
                (1...40_000).map { "+added line \($0)\n" }.joined()).utf8)
            var offset = 0, previous: ChangesetLoadedFile?
            repeat {
                let bytes = Data(patch.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
                var metadata = previous?.diff; metadata?.hunks = []
                // Simulate the host's checksum of all bytes before this window.
                let page = try! {
                    let page = try ChangesetParsers.diffPage(bytes, capped: offset + bytes.count < patch.count,
                        offset: offset, file: metadata, firstHunkIndex: previous?.nextHunkIndex ?? 0,
                        maximumLines: 200_000, continuation: previous?.continuation,
                        prefixChecksum: ChangesetParsers.prefixChecksumValue(Data(patch.prefix(offset))))
                    switch page.failure {
                    case .changed: throw ChangesetReadError.changed
                    case .malformedOutput: throw ChangesetError.malformedOutput
                    case nil: return page
                    }
                }()
                var file = previous.map { try! $0.appending(page.file, continuesHunk: page.continuesHunk) } ??
                    .make(page.file, old: nil, new: nil)
                file.nextOffset = page.nextOffset; file.nextHunkIndex = page.nextHunkIndex
                file.continuation = page.continuation
                if previous == nil { loaded[file.diff.path] = file }
                else { model.harnessPages.append(file) }
                previous = file
                guard let next = page.nextOffset else { break }
                precondition(next > offset); offset = next
            } while offset < patch.count
            combined.files.append(loaded[.init("large.txt")]!.diff)
            stats += try! ChangesetParsers.numstat(Data((replacement ? "20000\t20000\tlarge.txt\0" : "40000\t0\tlarge.txt\0").utf8))
        }
        // Large change sets (an unignored build tree): half tracked edits with
        // counts, half untracked files; "list-capped" fills the listed-entry
        // cap and reports the rest as omitted, as a paged read does.
        // "list-600-selected" restores a selection past the generated rows.
        let generated = ["list-600": 600, "list-600-selected": 600, "list-5000": 5_000,
                         "list-capped": ChangesetCommands.maximumListedEntries][scene]
        if let generated, let head = repository.head {
            var statusData = Data(), statData = Data()
            for i in 1...generated {
                let name = "generated/module-" + String(format: "%05d", i) + ".swift"
                if i % 2 == 0 {
                    statusData += Data("1 .M N... 100644 100644 100644 \(head) \(head) \(name)\0".utf8)
                    statData += Data("3\t1\t\(name)\0".utf8)
                } else { statusData += Data("? \(name)\0".utf8) }
            }
            status.entries += ChangesetParsers.status(statusData, maximumEntries: generated, maximumBytes: .max).entries
            stats += try! ChangesetParsers.numstat(statData, maximumEntries: generated, maximumBytes: .max)
        }
        var list = ChangesetPresentation.fileList(status: status, stats: stats, diff: combined, hasHead: true)
        list.files.sort { $0.path.bytes.lexicographicallyPrecedes($1.path.bytes) }
        let signatures = list.files.map { ReviewFileFingerprint(path: $0.path, signature: "fixture-" + $0.id) }
        let fingerprint = ReviewFingerprint(scope: "fixture", metadata: "fixture", files: signatures)
        var probe = ChangesetProbe(repository: repository, worktrees: trees, status: status, stats: stats,
            list: list, fingerprint: fingerprint, branches: branches, defaultBranch: "refs/heads/main")
        if scene == "list-capped" { probe.omittedFiles = 1_234 }
        var state = ChangesetReaderState()
        let path: String
        switch scene {
        case "binary", "metadata": path = "binary.dat"
        case "rename": path = "renamed\tnew.txt"
        case "delete", "removed-comment": path = "delete.txt"
        case "mode": path = "mode.sh"
        case "submodule": path = "submodule"
        case "lockfile": path = "pnpm-lock.yaml"
        case "large-diff", "large-diff-split", "replacement-diff-split": path = "large.txt"
        case "large", "capped", "bytes", "oversized": path = "invalid-content.txt"
        case "gap", "gap-comment", "full", "split": path = "gap.txt"
        case "crlf": path = "crlf.txt"
        case "long-line": path = "long.txt"
        default: path = "plain.txt"
        }
        // A large set opens fresh, at the top of its list.
        state.selectedFile = generated == nil || scene == "list-600-selected" ? ReviewBytes(path) : nil
        state.split = scene == "split" || scene == "split-composer" || scene == "large-diff-split" || scene == "replacement-diff-split"
        state.filesHidden = state.split
        state.fullFile = scene == "full" || scene == "split"
        state.wrap = ProcessInfo.processInfo.environment["TESSERA_CHANGESET_WRAP"].map { $0 == "1" }
        model.showFile = scene != "phone-list" && scene != "restored-composer" && generated == nil
        if scene == "clean" { probe.status = ChangesetParsers.status(Data()); probe.stats = []; probe.list = ChangesetPresentation.fileList(status: probe.status, stats: [], diff: nil, hasHead: true); loaded = [:] }
        if scene == "compare" { state.compare = "refs/heads/main"; probe.compareBase = branches.first { $0.ref == "refs/heads/main" }?.object; probe.compareTip = repository.head; probe.commitCount = "3" }
        if scene == "detached" { probe.repository.branch = "HEAD" }
        if ["composer", "restored-composer", "agent-off-composer", "removed-comment", "outdated", "send", "send-refused", "send-while-reading", "unified", "split"].contains(scene),
           let file = loaded[state.selectedFile!], let line = file.diff.hunks.flatMap(\.lines).first(where: { scene == "removed-comment" ? $0.kind == .deletion : $0.kind == .addition }) {
            let side: ReviewSide = line.kind == .deletion ? .old : .new
            let n = (side == .old ? line.oldLine : line.newLine)!
            let anchor = ReviewAnchor(path: file.diff.path, side: side, startLine: n, endLine: n, quotedLines: [line.content])
            if scene == "composer" || scene == "removed-comment" || scene == "restored-composer" || scene == "agent-off-composer" {
                state.composer = anchor; state.composerText = "Keep this change scoped to the first request."
            } else {
                state.drafts = [.init(comment: .init(id: "fixture-comment", anchor: anchor, text: "Keep the first request's start time."), outdated: scene == "outdated")]
            }
        }
        if scene == "split-composer", let file = loaded[state.selectedFile!],
           let removed = file.diff.hunks.flatMap(\.lines).first(where: { $0.kind == .deletion }), let n = removed.oldLine {
            let quote = file.diff.hunks.flatMap(\.lines).filter { ($0.oldLine ?? 0) >= n && ($0.oldLine ?? 0) <= n + 1 && $0.kind != .addition }
            state.composer = .init(path: file.diff.oldPath ?? file.diff.path, side: .old,
                startLine: n, endLine: n + 1, quotedLines: quote.map(\.content))
            state.composerText = "Keep both original lines."
        }
        if scene == "capped", let file = loaded[state.selectedFile!] {
            var limited = file; limited.complete = false; loaded[state.selectedFile!] = limited
        }
        if scene == "gap-comment" {
            state.drafts = [.init(comment: .init(id: "gap-comment", anchor: .init(path: .init("gap.txt"), side: .old,
                startLine: 10, endLine: 10, quotedLines: [.init("line 10")]), text: "Keep this unchanged line."))]
        }
        let workingProbe = probe, workingFiles = loaded
        model.harnessComparison = { [weak model] branch, swapped in
            guard let model else { return }
            var result = ChangesetReadResult(probe: workingProbe, files: workingFiles, refresh: .init())
            if let branch {
                let range = ReviewComparisonRange(head: repository.head!, chosen: branches.first { $0.ref == branch }!.object, swapped: swapped)
                // "behind": main is strictly ahead of the checked-out branch, so
                // main...feature has no commits; only feature...main has any.
                let empty = scene == "behind" && branch == "refs/heads/main" && !swapped
                result.probe.compareBase = range.base; result.probe.compareTip = range.tip
                result.probe.commitCount = empty ? "0" : swapped ? "2" : "3"
                result.probe.status = nil
                let name: String? = empty ? nil : swapped ? "crlf.txt" : "plain.txt"
                result.files = workingFiles.filter { $0.key.text == name }
                var comparison = ChangesetParsers.diff(Data())
                comparison.files = result.files.values.map(\.diff)
                result.probe.list = ChangesetPresentation.fileList(status: nil, stats: workingProbe.stats.filter { $0.path.text == name }, diff: comparison, hasHead: true)
                result.probe.fingerprint.scope = "fixture-\(branch)-\(swapped)"
            }
            model.seed(result, state: model.readerState)
            model.showFile = false
        }
        model.seed(.init(probe: probe, files: loaded, refresh: .init()), state: state)
        if scene == "large" || scene == "capped" || scene == "bytes" { model.revealedFiles.insert(ReviewBytes(path)) }
        if scene == "failed" { model.seedFailure("could not read changes\npermission denied; retry") }
        if scene == "removed-tree" { model.seedFailure("this working tree was removed") }
        if scene == "live" { model.notice = "live · files just changed; your place and drafts hold" }
        return model
    }
    static func advance(_ model: ChangesetReviewModel, revision: Int) async {
        guard var result = model.snapshot, let previous = result.files[.init("plain.txt")] else { return }
        let next = revision % 2 == 1 ? "Two" : "TWO"
        let patch = String(decoding: patchBytes, as: UTF8.self).replacingOccurrences(of: "+TWO\n", with: "+" + next + "\n")
        guard let diff = ChangesetParsers.diff(Data(patch.utf8)).files.first(where: { $0.path == ReviewBytes("plain.txt") }) else { return }
        result.files[diff.path] = .make(diff, old: previous.oldContent, new: Data(("one\n" + next + "\nthree\nmore\nfour\n").utf8))
        for i in result.probe.fingerprint.files.indices where result.probe.fingerprint.files[i].path == diff.path {
            result.probe.fingerprint.files[i].signature = "live-" + String(revision)
        }
        result.refresh = ReviewRefreshPolicy.decide(state: result.refresh, nowMillis: Int64(revision * 3000), visible: true, observed: result.probe.fingerprint).state
        let saved = model.readerState
        let state = await model.reader.reconcile(saved, result: result)
        guard !Task.isCancelled, model.readerState == saved else { return }
        model.apply(result, reconciled: state)
        model.notice = "live · same-size edit " + String(revision)
    }
    private static let statusBytes = Data(base64Encoded: "IyBicmFuY2gub2lkIGM0YzE2ZWRiY2NkNGJkOTFkM2YyNDc3OGQxYTU4ZmEyY2RmMGMwN2UAIyBicmFuY2guaGVhZCBmZWF0dXJlADEgLk0gTi4uLiAxMDA2NDQgMTAwNjQ0IDEwMDY0NCBiY2M1YzBjZWY4YTY3YzJhYjllMDk2NmM3NjQ2MDc0N2JmZjUwNjAwIGJjYzVjMGNlZjhhNjdjMmFiOWUwOTY2Yzc2NDYwNzQ3YmZmNTA2MDAgYmluYXJ5LmRhdAAxIC5NIE4uLi4gMTAwNjQ0IDEwMDY0NCAxMDA2NDQgMjNmZWU1Y2FlYThiYjkwYWE3YzYwYzQ1ZmEzMGI0ZTU2MzUyN2M2ZSAyM2ZlZTVjYWVhOGJiOTBhYTdjNjBjNDVmYTMwYjRlNTYzNTI3YzZlIGNybGYudHh0ADEgLkQgTi4uLiAxMDA2NDQgMTAwNjQ0IDAwMDAwMCAyZDAzMGQ3YmMxYmJmYmRlZTMzMmFhZjY5MTQ0N2IzMGNkZWEzNzViIDJkMDMwZDdiYzFiYmZiZGVlMzMyYWFmNjkxNDQ3YjMwY2RlYTM3NWIgZGVsZXRlLnR4dAAxIC5NIE4uLi4gMTAwNjQ0IDEwMDY0NCAxMDA3NTUgMWEyNDg1MjUxYzMzYTcwNDMyMzk0YzkzZmI4OTMzMGVmMjE0YmZjOSAxYTI0ODUyNTFjMzNhNzA0MzIzOTRjOTNmYjg5MzMwZWYyMTRiZmM5IG1vZGUuc2gAMSAuTSBOLi4uIDEwMDY0NCAxMDA2NDQgMTAwNjQ0IGYzODQ1NDljYmViNDgxZTQzNzA5MTMyMGRlNmQxZjJlMTVlMTFiNGEgZjM4NDU0OWNiZWI0ODFlNDM3MDkxMzIwZGU2ZDFmMmUxNWUxMWI0YSBwbGFpbi50eHQAMiBSLiBOLi4uIDEwMDY0NCAxMDA2NDQgMTAwNjQ0IGE0ZWM5OGYyZTI4MGY1MzJmYjc2NTMzN2RiMDg3NmJkNmQxNDU4NmMgYTRlYzk4ZjJlMjgwZjUzMmZiNzY1MzM3ZGIwODc2YmQ2ZDE0NTg2YyBSMTAwIHJlbmFtZWQJbmV3LnR4dAByZW5hbWUgb2xkLnR4dAAxIC5NIFMuTVUgMTYwMDAwIDE2MDAwMCAxNjAwMDAgNzNhZTVhOTJhOWEwNjA2MDQyZGUyYTQ5N2NlZWMxZTViZjMzZjQ1ZiA3M2FlNWE5MmE5YTA2MDYwNDJkZTJhNDk3Y2VlYzFlNWJmMzNmNDVmIHN1Ym1vZHVsZQB1IFVVIE4uLi4gMTAwNjQ0IDEwMDY0NCAxMDA2NDQgMTAwNjQ0IGRmOTY3Yjk2YTU3OWU0NWExOGI4MjUxNzMyZDE2ODA0YjJlNTZhNTUgYTc0NTNmMDc1MDVjNDJlYThkNmZkZGE3NWZhOTE3MTBjODFjNTNkNiBlNDVjOWMyNjY2ZDQ0ZTAzMjdjMWY5YzIzOWE3NGM1MDgzMzYwNTNlIGNvbmZsaWN0LnR4dAA/IGludmFsaWQtY29udGVudC50eHQAPyBsaW5rZWQvAD8gc3ViLXNvdXJjZS8APyB1bnRyYWNrZWQKcXVvdGUiLnR4dAAhIGlnbm9yZWQvAA==")!
    private static let numstatBytes = Data(base64Encoded: "LQktCWJpbmFyeS5kYXQANAkwCWNvbmZsaWN0LnR4dAAxCTEJY3JsZi50eHQAMAkxCWRlbGV0ZS50eHQAMAkwCW1vZGUuc2gAMgkxCXBsYWluLnR4dAAwCTAJAHJlbmFtZSBvbGQudHh0AHJlbmFtZWQJbmV3LnR4dAAwCTAJc3VibW9kdWxlAA==")!
    private static let patchBytes = Data(base64Encoded: "ZGlmZiAtLWdpdCBhL2JpbmFyeS5kYXQgYi9iaW5hcnkuZGF0CmluZGV4IGJjYzVjMGMuLjIxZWU2ZDYgMTAwNjQ0CkJpbmFyeSBmaWxlcyBhL2JpbmFyeS5kYXQgYW5kIGIvYmluYXJ5LmRhdCBkaWZmZXIKZGlmZiAtLWdpdCBhL2NvbmZsaWN0LnR4dCBiL2NvbmZsaWN0LnR4dAppbmRleCBhNzQ1M2YwLi5hMjEwYjU4IDEwMDY0NAotLS0gYS9jb25mbGljdC50eHQKKysrIGIvY29uZmxpY3QudHh0CkBAIC0xICsxLDUgQEAKKzw8PDw8PDwgSEVBRAogZmVhdHVyZQorPT09PT09PQorb3RoZXIKKz4+Pj4+Pj4gb3RoZXIKZGlmZiAtLWdpdCBhL2NybGYudHh0IGIvY3JsZi50eHQKaW5kZXggMjNmZWU1Yy4uNGFhNDlmZSAxMDA2NDQKLS0tIGEvY3JsZi50eHQKKysrIGIvY3JsZi50eHQKQEAgLTEsMyArMSwzIEBACiBhbHBoYQ0KLWJldGENCitCRVRBDQogdGFpbApcIE5vIG5ld2xpbmUgYXQgZW5kIG9mIGZpbGUKZGlmZiAtLWdpdCBhL2RlbGV0ZS50eHQgYi9kZWxldGUudHh0CmRlbGV0ZWQgZmlsZSBtb2RlIDEwMDY0NAppbmRleCAyZDAzMGQ3Li4wMDAwMDAwCi0tLSBhL2RlbGV0ZS50eHQKKysrIC9kZXYvbnVsbApAQCAtMSArMCwwIEBACi1kZWxldGUgbWUKZGlmZiAtLWdpdCBhL21vZGUuc2ggYi9tb2RlLnNoCm9sZCBtb2RlIDEwMDY0NApuZXcgbW9kZSAxMDA3NTUKZGlmZiAtLWdpdCBhL3BsYWluLnR4dCBiL3BsYWluLnR4dAppbmRleCBmMzg0NTQ5Li4xYTFjYmI5IDEwMDY0NAotLS0gYS9wbGFpbi50eHQKKysrIGIvcGxhaW4udHh0CkBAIC0xLDQgKzEsNSBAQAogb25lCi10d28KK1RXTwogdGhyZWUKK21vcmUKIGZvdXIKZGlmZiAtLWdpdCBhL3JlbmFtZSBvbGQudHh0ICJiL3JlbmFtZWRcdG5ldy50eHQiCnNpbWlsYXJpdHkgaW5kZXggMTAwJQpyZW5hbWUgZnJvbSByZW5hbWUgb2xkLnR4dApyZW5hbWUgdG8gInJlbmFtZWRcdG5ldy50eHQiCmRpZmYgLS1naXQgYS9zdWJtb2R1bGUgYi9zdWJtb2R1bGUKLS0tIGEvc3VibW9kdWxlCisrKyBiL3N1Ym1vZHVsZQpAQCAtMSArMSBAQAotU3VicHJvamVjdCBjb21taXQgNzNhZTVhOTJhOWEwNjA2MDQyZGUyYTQ5N2NlZWMxZTViZjMzZjQ1ZgorU3VicHJvamVjdCBjb21taXQgNzNhZTVhOTJhOWEwNjA2MDQyZGUyYTQ5N2NlZWMxZTViZjMzZjQ1Zi1kaXJ0eQo=")!
    private static let oldBytes = Data(base64Encoded: "YWxwaGENCmJldGENCnRhaWw=")!
    private static let newBytes = Data(base64Encoded: "YWxwaGENCkJFVEENCnRhaWw=")!
    private static let worktreeBytes = Data(base64Encoded: "d29ya3RyZWUgL2ZpeHR1cmUvcmVwbwBIRUFEIGM0YzE2ZWRiY2NkNGJkOTFkM2YyNDc3OGQxYTU4ZmEyY2RmMGMwN2UAYnJhbmNoIHJlZnMvaGVhZHMvZmVhdHVyZQAAd29ya3RyZWUgL2ZpeHR1cmUvcmVwby9saW5rZWQASEVBRCBjNGMxNmVkYmNjZDRiZDkxZDNmMjQ3NzhkMWE1OGZhMmNkZjBjMDdlAGJyYW5jaCByZWZzL2hlYWRzL2F1eAAA")!
    private static let branchBytes = Data(base64Encoded: "cmVmcy9oZWFkcy9hdXgAYzRjMTZlZGJjY2Q0YmQ5MWQzZjI0Nzc4ZDFhNThmYTJjZGYwYzA3ZQAACnJlZnMvaGVhZHMvZmVhdHVyZQBjNGMxNmVkYmNjZDRiZDkxZDNmMjQ3NzhkMWE1OGZhMmNkZjBjMDdlAAAKcmVmcy9oZWFkcy9tYWluADk2NjVmMGNlYmI3YjFlM2M4ZDRjYzlmZTA2Y2YyYmVlMjU1YmZlYmYAAApyZWZzL2hlYWRzL290aGVyADNjZDE1NzE1MGY0YTY4OGIzMjFjYzk0MzAyNzkxNDMwZmQwOTFhOGQAAAo=")!
    private static let longBytes = Data(base64Encoded: "ZGlmZiAtLWdpdCBhL2ludmFsaWQtY29udGVudC50eHQgYi9pbnZhbGlkLWNvbnRlbnQudHh0Cm5ldyBmaWxlIG1vZGUgMTAwNjQ0CmluZGV4IDAwMDAwMDAuLjAxMzlhN2IKLS0tIC9kZXYvbnVsbAorKysgYi9pbnZhbGlkLWNvbnRlbnQudHh0CkBAIC0wLDAgKzEsMiBAQAoraW52YWxpZCBjb250ZW50OiD/DQoreHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHgK")!
}
#endif
