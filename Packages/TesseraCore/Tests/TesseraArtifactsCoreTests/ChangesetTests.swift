import Foundation
import XCTest
@testable import TesseraArtifactsCore

final class ChangesetTests: XCTestCase {
    func testReviewPreviewEmptyNoteOnlyCommentsAndFailures() throws {
        var document = ChangesetReviewDocument(workingTree: ReviewBytes("/repo"), branch: "main", headCommit: nil,
            createdAt: "2026-11-16", comments: [])
        XCTAssertEqual(document.preview(overallNote: " \n").failure, .empty)
        document.overallComment = "[partial review disclaimer]\n"
        XCTAssertEqual(document.preview(overallNote: "").failure, .empty)
        document.overallComment = "please check this"
        let note = document.preview(overallNote: document.overallComment)
        XCTAssertNil(note.failure)
        let decoded = try JSONDecoder().decode(ChangesetReviewDocument.self, from: Data(try XCTUnwrap(note.text).utf8))
        XCTAssertTrue(decoded.comments.isEmpty)
        XCTAssertEqual(decoded.overallComment, "please check this")
        let anchor = ReviewAnchor(path: ReviewBytes("file"), startLine: 1, endLine: 1, quotedLines: [ReviewBytes("line")])
        document.comments = [.init(id: "one", anchor: anchor, text: "check line")]
        document.overallComment = ""
        XCTAssertNotNil(document.preview(overallNote: "").text)
        document.comments[0].anchor.startLine = 0
        XCTAssertEqual(document.preview(overallNote: "").failure, .invalid)
        document.comments = []
        document.version = 2
        XCTAssertEqual(document.preview(overallNote: "note").failure, .unsupportedVersion)
        document.version = 1
        document.overallComment = String(repeating: "x", count: ChangesetCommands.defaultMaximumBytes)
        XCTAssertEqual(document.preview(overallNote: document.overallComment).failure, .tooLarge)
        XCTAssertThrowsError(try document.json()) { XCTAssertTrue($0 is ChangesetReviewEncodingError) }
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: name, withExtension: nil))
        return try Data(contentsOf: url)
    }
    private func diff(_ text: String) -> ReviewDiff { ChangesetParsers.diff(Data(text.utf8)) }
    private var simple: ReviewDiff {
        diff("diff --git a/file b/file\n--- a/file\n+++ b/file\n@@ -2,2 +2,3 @@ function\n same\n-old\n+new\n+extra\n")
    }
    func testRealPorcelainV2AllKinds() throws {
        let parsed = ChangesetParsers.status(try fixture("status-v2.bin"))
        XCTAssertTrue(parsed.complete)
        XCTAssertEqual(parsed.headers["branch.head"], "feature")
        XCTAssertTrue(Set(parsed.entries.map(\.kind)).isSuperset(of: ["1", "2", "u", "?", "!"]))
        let rename = try XCTUnwrap(parsed.entries.first { $0.kind == "2" })
        XCTAssertEqual(rename.originalPath?.text, "rename old.txt")
        XCTAssertEqual(rename.path.text, "renamed\tnew.txt")
        let submodule = try XCTUnwrap(parsed.entries.first { $0.path.text == "submodule" })
        XCTAssertTrue(submodule.submodule.hasPrefix("S"))
        XCTAssertTrue(submodule.submodule.contains("M")); XCTAssertTrue(submodule.submodule.contains("U"))
    }
    func testPorcelainPathsAndCopyAreBytes() {
        var bytes = Data("2 C. N... 100644 100644 100644 a b C100 new\t\n".utf8)
        bytes.append(255); bytes.append(0); bytes.append(contentsOf: "old\npath".utf8); bytes.append(0)
        let parsed = ChangesetParsers.status(bytes)
        XCTAssertTrue(parsed.complete); XCTAssertEqual(parsed.entries.count, 1)
        XCTAssertEqual(parsed.entries[0].xy, "C.")
        XCTAssertFalse(parsed.entries[0].path.validUTF8)
        XCTAssertEqual(parsed.entries[0].originalPath?.bytes, Data("old\npath".utf8))
    }
    func testMalformedAndCappedStatusNeverClean() {
        XCTAssertFalse(ChangesetParsers.status(Data("? partial".utf8)).complete)
        XCTAssertFalse(ChangesetParsers.status(Data(), capped: true).complete)
        XCTAssertFalse(ChangesetParsers.status(Data("2 R. bad\0".utf8)).complete)
        XCTAssertFalse(ChangesetParsers.status(Data("unknown\0".utf8)).complete)
    }
    func testNumstatRealAndRenameBinaryFixtures() throws {
        let real = try ChangesetParsers.numstat(fixture("numstat.bin"))
        XCTAssertTrue(real.contains { $0.path.text == "binary.dat" && $0.binary && $0.additions == nil })
        let edge = try ChangesetParsers.numstat(fixture("rename-numstat.bin"))
        XCTAssertEqual(edge[0].originalPath?.text, "old\tname"); XCTAssertEqual(edge[0].path.text, "new\nname")
        XCTAssertEqual(edge[0].additions, 0); XCTAssertTrue(edge[1].binary)
        XCTAssertThrowsError(try ChangesetParsers.numstat(Data("1\t2\t\0old\0".utf8)))
        XCTAssertThrowsError(try ChangesetParsers.numstat(Data("-\t3\tbad\0".utf8)))
        XCTAssertThrowsError(try ChangesetParsers.numstat(Data("1\t2\tcut".utf8)))
    }
    func testWorktreeAndBranchLists() throws {
        let trees = try ChangesetParsers.worktrees(fixture("worktrees.bin"))
        XCTAssertEqual(trees.count, 2); XCTAssertEqual(trees[0].path.text, "/fixture/repo")
        XCTAssertTrue(trees.contains { $0.branch == "refs/heads/aux" })
        let branches = try ChangesetParsers.branches(fixture("branches.bin"))
        XCTAssertTrue(branches.contains { $0.ref == "refs/heads/main" })
        let states = try ChangesetParsers.worktrees(Data("worktree /a\nname\0HEAD abc\0detached\0locked reason\0prunable gone\0\0worktree /bare\0bare\0\0".utf8))
        XCTAssertTrue(states[0].detached); XCTAssertEqual(states[0].locked, "reason")
        XCTAssertEqual(states[0].path.text, "/a\nname"); XCTAssertTrue(states[1].bare)
        let symbolic = try ChangesetParsers.branches(Data("refs/remotes/origin/HEAD\0abc\0refs/remotes/origin/main\0\n".utf8))
        XCTAssertEqual(symbolic[0].symbolicTarget, "refs/remotes/origin/main")
        XCTAssertThrowsError(try ChangesetParsers.worktrees(Data("HEAD abc\0".utf8)))
        XCTAssertThrowsError(try ChangesetParsers.branches(Data("broken".utf8)))
    }
    func testRepositoryNulFormatAndUnborn() throws {
        let repo = try ChangesetParsers.repository(Data("/r\nname\0/r/.git\0/r/.git\0feature\0abc\0".utf8))
        XCTAssertEqual(repo.worktree.text, "/r\nname"); XCTAssertEqual(repo.head, "abc")
        XCTAssertNil(try ChangesetParsers.repository(Data("/r\0/r/.git\0/r/.git\0main\0\0".utf8)).head)
        XCTAssertThrowsError(try ChangesetParsers.repository(Data("bad".utf8)))
    }
    func testUnifiedRealMetadataAndLineNumbers() throws {
        let parsed = ChangesetParsers.diff(try fixture("changes.patch"))
        XCTAssertTrue(parsed.complete)
        XCTAssertTrue(parsed.files.contains { $0.binary })
        XCTAssertTrue(parsed.files.contains { $0.newPath == nil && $0.oldPath?.text == "delete.txt" })
        XCTAssertTrue(parsed.files.contains { $0.oldPath?.text == "rename old.txt" && $0.newPath?.text == "renamed\tnew.txt" })
        XCTAssertTrue(parsed.files.contains { $0.headers.contains { $0.text.hasPrefix("new mode ") } })
        let h = try XCTUnwrap(simple.files.first?.hunks.first)
        XCTAssertEqual(h.lines.map(\.oldLine), [2, 3, nil, nil])
        XCTAssertEqual(h.lines.map(\.newLine), [2, nil, 3, 4])
    }
    func testCRLFAndNoNewlineAreExactBytes() throws {
        let parsed = ChangesetParsers.diff(try fixture("content.patch"))
        let file = try XCTUnwrap(parsed.files.first)
        XCTAssertTrue(parsed.complete)
        XCTAssertTrue(file.hunks[0].lines.contains { $0.content.bytes.last == 13 })
        XCTAssertEqual(file.hunks[0].lines.last?.hasNewline, false)
        let full = try ChangesetPresentation.fullFile(file, old: fixture("content.base"), new: fixture("content.new"))
        XCTAssertTrue(full.complete); XCTAssertEqual(full.rows.compactMap(\.line).count, 4)
        let lines = ChangesetPresentation.contentLines(Data("a\r\nb\r\n".utf8))
        XCTAssertEqual(lines.count, 2); XCTAssertEqual(lines[0].bytes, Data("a\r".utf8))
    }
    func testInvalidUTF8AndLongLinePreserved() throws {
        let parsed = ChangesetParsers.diff(try fixture("bytes.patch"))
        XCTAssertTrue(parsed.complete)
        let lines = try XCTUnwrap(parsed.files.first?.hunks.first?.lines)
        XCTAssertFalse(lines[0].content.validUTF8); XCTAssertEqual(lines[1].content.bytes.count, 8192)
        let names = diff("diff --git \"a/bad\\377\" \"b/bad\\377\"\nold mode 100644\nnew mode 100755\n")
        XCTAssertEqual(names.files[0].path.bytes, Data([98,97,100,255]))
    }
    func testCopyRenameModeEmptyBinaryNewDeleted() throws {
        let copy = ChangesetParsers.diff(try fixture("copy.patch"))
        XCTAssertTrue(copy.complete); XCTAssertEqual(copy.files[0].oldPath?.text, "copy.txt")
        XCTAssertEqual(copy.files[0].newPath?.text, "copied.txt")
        let added = diff("diff --git a/empty b/empty\nnew file mode 100644\nindex 0000000..e69de29\n")
        XCTAssertNil(added.files[0].oldPath); XCTAssertEqual(added.files[0].newPath?.text, "empty")
        let deleted = diff("diff --git a/image b/image\ndeleted file mode 100644\nBinary files a/image and /dev/null differ\n")
        XCTAssertNil(deleted.files[0].newPath); XCTAssertTrue(deleted.files[0].binary)
        XCTAssertTrue(added.complete); XCTAssertTrue(deleted.complete)
    }
    func testTruncatedAndModelLimitedDiff() {
        let cut = diff("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n a\n")
        XCTAssertFalse(cut.complete)
        let text = "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,10000 @@\n" + String(repeating: "+x\n", count: 10000)
        let limited = diff(text)
        XCTAssertTrue(limited.capped); XCTAssertFalse(limited.complete)
        XCTAssertEqual(limited.files[0].hunks[0].lines.count, 1024)
        XCTAssertFalse(diff("unexpected output").complete)
    }
    func testSideBySidePairingAndStreams() throws {
        let file = try XCTUnwrap(simple.files.first), h = file.hunks[0]
        let paired = ChangesetPresentation.pairedRows(h)
        XCTAssertEqual(paired.count, 3)
        XCTAssertEqual(paired[1].old?.content.text, "old"); XCTAssertEqual(paired[1].new?.content.text, "new")
        XCTAssertNil(paired[2].old); XCTAssertEqual(paired[2].new?.content.text, "extra")
        XCTAssertEqual(ChangesetPresentation.changes(file).rows.compactMap(\.line), h.lines)
        let full = try ChangesetPresentation.fullFile(file, old: Data("top\nsame\nold\nbottom\n".utf8), new: Data("top\nsame\nnew\nextra\nbottom\n".utf8))
        XCTAssertTrue(full.complete)
        XCTAssertEqual(full.rows.compactMap(\.line).map(\.content.text), ["top", "same", "old", "new", "extra", "bottom"])
        XCTAssertThrowsError(try ChangesetPresentation.fullFile(file, old: Data(), new: Data()))
    }
    func testFullStreamAdditionDeletionAndRangeValidation() throws {
        let added = diff("diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1 @@\n+new\n").files[0]
        XCTAssertTrue(try ChangesetPresentation.fullFile(added, old: Data(), new: Data("new\n".utf8)).complete)
        let deleted = diff("diff --git a/f b/f\ndeleted file mode 100644\n--- a/f\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n").files[0]
        XCTAssertTrue(try ChangesetPresentation.fullFile(deleted, old: Data("old\n".utf8), new: Data()).complete)
        var bad = added; bad.hunks[0].newStart = Int.max; bad.hunks[0].newCount = 0
        XCTAssertThrowsError(try ChangesetPresentation.fullFile(bad, old: Data(), new: Data()))
    }
    func testNavigationAcrossFilesAndMetadata() throws {
        let files = simple.files + ChangesetParsers.diff(try fixture("copy.patch")).files
        let targets = ChangesetPresentation.changeIndex(files)
        XCTAssertEqual(targets.count, 2)
        XCTAssertEqual(ChangesetPresentation.step(targets, current: nil, fileIndex: 0, forward: true), targets[0])
        XCTAssertEqual(ChangesetPresentation.step(targets, current: targets[0], fileIndex: 0, forward: true), targets[1])
        XCTAssertEqual(ChangesetPresentation.step(targets, current: targets[1], fileIndex: 1, forward: true), targets[1])
        XCTAssertEqual(ChangesetPresentation.step(targets, current: targets[1], fileIndex: 1, forward: false), targets[0])
        XCTAssertNil(ChangesetPresentation.step([], current: nil, fileIndex: 0, forward: false))
        XCTAssertEqual(ChangesetPresentation.stepFile(count: 2, current: 0, forward: false), 1)
        XCTAssertEqual(ChangesetPresentation.stepFile(count: 2, current: 1, forward: true), 0)
        XCTAssertNil(ChangesetPresentation.stepFile(count: 0, current: 0, forward: true))
    }
    func testLineIdentitySurvivesUnrelatedHunkEdits() {
        let before = simple.files[0]
        var text = "diff --git a/file b/file\n--- a/file\n+++ b/file\n@@ -10,2 +10,3 @@ function\n same\n-old\n+newer\n+extra\n"
        let after = diff(text).files[0]
        XCTAssertEqual(before.id, after.id)
        XCTAssertEqual(before.hunks[0].id, after.hunks[0].id)
        XCTAssertEqual(before.hunks[0].lines[0].id, after.hunks[0].lines[0].id)
        XCTAssertEqual(before.hunks[0].lines[1].id, after.hunks[0].lines[1].id)
        text += "@@ -20 +21 @@ other\n-old\n+new\n"
        let ids = diff(text).files[0].hunks.flatMap(\.lines).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }
    func testCommentAndViewportReanchoringMovedMissingAndAmbiguous() {
        let anchor = ReviewAnchor(path: ReviewBytes("file"), side: .new, startLine: 2, endLine: 2, quotedLines: [ReviewBytes("same")], contextBefore: [ReviewBytes("before")])
        let moved = ReviewAnchoring.reanchor(anchor, path: ReviewBytes("renamed"), contents: Data("insert\nbefore\nsame\nafter\n".utf8))
        XCTAssertEqual(moved.state, "moved"); XCTAssertEqual(moved.anchor.startLine, 3)
        XCTAssertEqual(moved.anchor.path.text, "renamed")
        XCTAssertEqual(ReviewAnchoring.reanchor(anchor, path: anchor.path, contents: Data("removed\n".utf8)).state, "missing")
        let ambiguous = ReviewAnchor(path: anchor.path, startLine: 1, endLine: 1, quotedLines: [ReviewBytes("same")])
        XCTAssertEqual(ReviewAnchoring.reanchor(ambiguous, path: anchor.path, contents: Data("same\nsame\n".utf8)).state, "ambiguous")
        XCTAssertEqual(ReviewAnchoring.reanchor(anchor, path: anchor.path, contents: Data("before\nsame\n".utf8)).state, "anchored")
    }
    func testRefreshInitialProbeContentChangesRemovalAndScope() {
        let initial = ReviewRefreshPolicy.decide(state: ReviewRefreshState(), nowMillis: 0, visible: true)
        XCTAssertTrue(initial.probeMetadata); XCTAssertTrue(initial.probeContents)
        let a = ReviewFileFingerprint(path: ReviewBytes("a"), signature: "one"), b = ReviewFileFingerprint(path: ReviewBytes("b"), signature: "one")
        let first = ReviewFingerprint(scope: "tree:HEAD", metadata: "m", files: [a, b])
        let observed = ReviewRefreshPolicy.decide(state: initial.state, nowMillis: 1, visible: true, observed: first)
        XCTAssertEqual(observed.fetchPaths, [a.path, b.path])
        let same = ReviewRefreshPolicy.decide(state: observed.state, nowMillis: 2, visible: true, observed: first)
        XCTAssertTrue(same.fetchPaths.isEmpty)
        let changed = ReviewFingerprint(scope: "tree:HEAD", metadata: "m", files: [.init(path: a.path, signature: "two")])
        let update = ReviewRefreshPolicy.decide(state: same.state, nowMillis: 3, visible: true, observed: changed)
        XCTAssertEqual(update.fetchPaths, [a.path]); XCTAssertEqual(update.removedPaths, [b.path])
        var switched = changed; switched.scope = "compare:newbase"
        XCTAssertEqual(ReviewRefreshPolicy.decide(state: update.state, nowMillis: 4, visible: true, observed: switched).fetchPaths, [a.path])
    }
    func testRefreshBackoffHiddenResumeAndFailureOverflow() {
        let first = ReviewRefreshPolicy.decide(state: ReviewRefreshState(), nowMillis: 0, visible: true, failed: true)
        XCTAssertTrue(first.retry); XCTAssertEqual(first.delayMillis, 3000)
        XCTAssertFalse(ReviewRefreshPolicy.decide(state: first.state, nowMillis: 1, visible: true).probeMetadata)
        let hidden = ReviewRefreshPolicy.decide(state: first.state, nowMillis: 4000, visible: false)
        XCTAssertEqual(hidden.delayMillis, 30_000)
        XCTAssertTrue(ReviewRefreshPolicy.decide(state: hidden.state, nowMillis: 4001, visible: true).probeMetadata)
        var bad = hidden.state; bad.failures = Int.max
        XCTAssertEqual(ReviewRefreshPolicy.decide(state: bad, nowMillis: Int64.max, visible: true, failed: true).delayMillis, 60_000)
        let partial = ReviewFingerprint(scope: "s", metadata: "", files: [], complete: false)
        XCTAssertNil(ReviewRefreshPolicy.decide(state: first.state, nowMillis: 2, visible: true, observed: partial).state.fingerprint)
    }
    func testFingerprintIncludesSameSizeContentAndStatus() {
        let path = ReviewBytes("f")
        let a = ReviewRefreshPolicy.fileFingerprint(path: path, status: Data(), numstat: Data(), contentHash: Data("a".utf8))
        let b = ReviewRefreshPolicy.fileFingerprint(path: path, status: Data(), numstat: Data(), contentHash: Data("b".utf8))
        XCTAssertNotEqual(a.signature, b.signature)
        XCTAssertNotEqual(ReviewIdentity.key([Data("a".utf8), Data("bc".utf8)]), ReviewIdentity.key([Data("ab".utf8), Data("c".utf8)]))
    }
    func testAgentPickerHostBoundaryNestedTreesAndStableOrdering() {
        let agents = [ReviewAgent(id: "other", host: "h", cwd: ReviewBytes("/else")), .init(id: "nested", host: "h", cwd: ReviewBytes("/repo/nested/src")), .init(id: "current", host: "h", cwd: ReviewBytes("/repo/./src")), .init(id: "prefix", host: "h", cwd: ReviewBytes("/repo-other")), .init(id: "remote", host: "different", cwd: ReviewBytes("/repo")), .init(id: "unknown", host: "h", cwd: nil)]
        let groups = ReviewAgentPicker.groups(agents: agents, host: "h", workingTree: ReviewBytes("/repo/"), worktrees: [ReviewWorktree(path: ReviewBytes("/repo/nested"))])
        XCTAssertEqual(groups.workingTree.map(\.id), ["current"])
        XCTAssertEqual(groups.repository.map(\.id), ["nested"])
        XCTAssertEqual(groups.host.map(\.id), ["other", "prefix", "unknown"])
    }
    private var document: ChangesetReviewDocument {
        ChangesetReviewDocument(workingTree: ReviewBytes("/repo"), branch: "feature", headCommit: "abc", createdAt: "2026-11-15T00:00:00Z", comments: [ReviewComment(id: "c1", anchor: ReviewAnchor(path: ReviewBytes("f"), side: .old, startLine: 1, endLine: 1, quotedLines: [ReviewBytes("quote")]), text: "Please check 'this'\nline.")])
    }
    func testReviewDocumentAndWritePlanValidation() throws {
        let bytes = try document.json(), json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "tessera.changeset-review"); XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(try JSONDecoder().decode(ChangesetReviewDocument.self, from: bytes), document)
        let plan = try ReviewDelivery.write(document, timestamp: "20261115T000000Z", nonce: "unique")
        XCTAssertTrue(plan.shell.contains("${TMPDIR:-/tmp}")); XCTAssertTrue(plan.shell.contains("set -C"))
        XCTAssertTrue(plan.shell.contains("umask 077")); XCTAssertTrue(plan.filename.hasSuffix(".json"))
        XCTAssertTrue(try ReviewDelivery.pointer(path: "/tmp/it's a review.json").contains("\"/tmp/it's a review.json\""))
        XCTAssertFalse(try ReviewDelivery.pointer(path: "/tmp/bad\npath").contains("\n"))
        XCTAssertThrowsError(try ReviewDelivery.write(document, timestamp: "$(bad)", nonce: "x"))
        var bad = document; bad.version = 2; XCTAssertThrowsError(try bad.json())
        bad = document; bad.comments[0].anchor.endLine = 2; XCTAssertThrowsError(try bad.json())
    }
    func testCommandBuildersReadOnlyFlagsAndQuoting() throws {
        for op in ["locate", "worktrees", "status", "numstat", "diff", "untrackedDiff", "untrackedNumstat", "content", "branches", "defaultBranch", "mergeBase", "commitCount", "fingerprint"] {
            var r = ReviewCommandRequest(operation: op, directory: ReviewBytes("/a'\n$(touch nope)"))
            r.path = ReviewBytes("-odd\nname"); r.base = "refs/heads/main"
            let c = try ChangesetCommands.build(r)
            XCTAssertTrue(c.readOnly); XCTAssertTrue(c.shell.contains("GIT_OPTIONAL_LOCKS=0"), op)
            XCTAssertTrue(c.shell.contains("LC_ALL=C"), op); XCTAssertTrue(c.shell.contains("--literal-pathspecs"), op)
            XCTAssertTrue(c.shell.contains("head -c \(c.maximumWireBytes)"))
            XCTAssertFalse(c.shell.contains("$(touch nope)")) // raw path is octal printf data
            if ["diff", "numstat", "untrackedDiff", "untrackedNumstat"].contains(op) {
                XCTAssertTrue(c.shell.contains("--no-ext-diff")); XCTAssertTrue(c.shell.contains("--no-textconv"))
            }
        }
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes("/repo")); r.path = ReviewBytes("../escape")
        XCTAssertThrowsError(try ChangesetCommands.build(r))
        r.path = ReviewBytes("okay"); r.revision = "--output=/tmp/no"
        XCTAssertThrowsError(try ChangesetCommands.build(r))
        r.revision = nil; r.maximumBytes = Int.max; XCTAssertThrowsError(try ChangesetCommands.build(r))
        XCTAssertThrowsError(try ChangesetCommands.quote("nul\0"))
    }
    func testCappedOutputFailureAndFalseFooter() throws {
        let ok = try ChangesetCommands.decodeOutput(Data("bytes\nTESSERA_CHANGESET_EXIT:0\n".utf8), maximumBytes: 10)
        XCTAssertEqual(ok.bytes, Data("bytes".utf8)); XCTAssertTrue(ok.complete)
        let failure = try ChangesetCommands.decodeOutput(Data("\nTESSERA_CHANGESET_EXIT:128\n".utf8), maximumBytes: 10)
        XCTAssertFalse(failure.complete); XCTAssertEqual(failure.exitCode, 128); XCTAssertFalse(failure.capped)
        var exact = Data(repeating: 120, count: 74); let footer = Data("\nTESSERA_CHANGESET_EXIT:0\n".utf8)
        exact.replaceSubrange((74-footer.count)..<74, with: footer)
        let capped = try ChangesetCommands.decodeOutput(exact, maximumBytes: 10)
        XCTAssertTrue(capped.capped); XCTAssertNil(capped.exitCode)
        XCTAssertTrue(try ChangesetCommands.decodeOutput(Data("unframed".utf8), maximumBytes: 10).capped)
    }
}

extension ChangesetTests {
    /// Executes only locally generated commands against a disposable scratch
    /// repo. No SSH, app build, simulator, user repo mutation or host connection.
    /// A shell script runs as the apps send it (ChangesetRawExec.scriptWire,
    /// Android's ChangesetExecRegistry): `sh -s`, the script on stdin, then
    /// EOF. macOS's bash 3.2 crashed only that way (`-c` hid it).
    private func run(_ args: [String], directory: URL, shell: Bool = false, shellPath: String? = nil) throws -> (Int32, Data) {
        let process = Process(); process.executableURL = URL(fileURLWithPath: shell ? (shellPath ?? ProcessInfo.processInfo.environment["TESSERA_CHANGESET_SHELL"] ?? "/bin/sh") : "/usr/bin/git")
        process.arguments = shell ? ["-s"] : args; process.currentDirectoryURL = directory
        let script = Pipe()
        if shell { process.standardInput = script }
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys.filter({ $0.hasPrefix("GIT_") }) { environment.removeValue(forKey: key) }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"; environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["LC_ALL"] = "C"; environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"; process.environment = environment
        let stdout = Pipe(), stderr = Pipe(); process.standardOutput = stdout
        // Never merge diagnostics with raw stdout. Drain stderr concurrently:
        // under kernel pipe-memory pressure macOS shrinks pipe buffers to 512
        // bytes, and Git's ~600-byte embedded-repository hint then deadlocked
        // a sequential stdout-then-stderr read.
        process.standardError = stderr
        try process.run()
        if shell {
            let input = Data((args[0] + "\n").utf8)
            DispatchQueue.global().async {
                try? script.fileHandleForWriting.write(contentsOf: input)
                try? script.fileHandleForWriting.close()
            }
        }
        let drained = DispatchGroup(); drained.enter()
        DispatchQueue.global().async { _ = stderr.fileHandleForReading.readDataToEndOfFile(); drained.leave() }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        drained.wait(); process.waitUntilExit()
        return (process.terminationStatus, output)
    }
    private func scratch() throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { throw XCTSkip("local Git command fixtures require /usr/bin/git") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-changeset-\(UUID().uuidString)-'\n$")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertEqual(try run(["init", "-b", "main"], directory: directory).0, 0)
        _ = try run(["config", "user.name", "Fixture"], directory: directory)
        _ = try run(["config", "user.email", "fixture@example.invalid"], directory: directory)
        return directory
    }
    private func execute(_ request: ReviewCommandRequest, directory: URL) throws -> ReviewCommandOutput {
        let command = try ChangesetCommands.build(request)
        let result = try run([command.shell], directory: directory, shell: true)
        XCTAssertEqual(result.0, 0)
        return try ChangesetCommands.decodeOutput(result.1, maximumBytes: command.maximumBytes)
    }
    func testComparisonFileListNamesARenameSourceOnlyForRenames() throws {
        // A deleted file showed "Renamed from delete.txt": old ≠ new held because new was nil.
        let patch = """
        diff --git a/delete.txt b/delete.txt
        deleted file mode 100644
        index 1111111..0000000
        --- a/delete.txt
        +++ /dev/null
        @@ -1 +0,0 @@
        -gone
        diff --git a/added.txt b/added.txt
        new file mode 100644
        index 0000000..2222222
        --- /dev/null
        +++ b/added.txt
        @@ -0,0 +1 @@
        +new
        diff --git a/old.txt b/new.txt
        similarity index 100%
        rename from old.txt
        rename to new.txt

        """
        let list = ChangesetPresentation.fileList(status: nil, stats: [], diff: ChangesetParsers.diff(Data(patch.utf8)), hasHead: true)
        let byPath = Dictionary(uniqueKeysWithValues: list.files.map { ($0.path.text, $0) })
        XCTAssertEqual(byPath["delete.txt"]?.change, "deleted"); XCTAssertNil(byPath["delete.txt"]?.originalPath)
        XCTAssertEqual(byPath["added.txt"]?.change, "added"); XCTAssertNil(byPath["added.txt"]?.originalPath)
        XCTAssertEqual(byPath["new.txt"]?.change, "renamed"); XCTAssertEqual(byPath["new.txt"]?.originalPath, ReviewBytes("old.txt"))
    }
    func testNumstatFoldsRenameFromDevNullIntoPlainEntry() throws {
        // Untracked line counts arrive as a rename from /dev/null; a real rename keeps its source.
        let wire = Data("1\t0\t\0/dev/null\0a.txt\0-\t-\t\0/dev/null\0b.bin\03\t1\t\0old.txt\0new.txt\02\t2\tplain.txt\0".utf8)
        let stats = try ChangesetParsers.numstat(wire)
        XCTAssertEqual(stats.map(\.path), [ReviewBytes("a.txt"), ReviewBytes("b.bin"), ReviewBytes("new.txt"), ReviewBytes("plain.txt")])
        XCTAssertEqual(stats.map(\.originalPath), [nil, nil, ReviewBytes("old.txt"), nil])
        XCTAssertEqual(stats.map(\.binary), [false, true, false, false])
        XCTAssertEqual(stats[0].additions, 1)
    }
    func testLocalUntrackedNumstatsParseAsPlainEntries() throws {
        // D-18: real Git's untracked shape, which the hand-written fakes never produced.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("seed\n".utf8).write(to: directory.appendingPathComponent("seed.txt"))
        _ = try run(["add", "--all"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data("one\ntwo\n".utf8).write(to: directory.appendingPathComponent("new.txt"))
        try Data([0, 1, 2]).write(to: directory.appendingPathComponent("blob.bin"))
        var request = ReviewCommandRequest(operation: "untrackedNumstats", directory: ReviewBytes(directory.path))
        request.paths = [ReviewBytes("new.txt"), ReviewBytes("blob.bin")]
        let stats = try ChangesetParsers.numstat(try execute(request, directory: directory).bytes)
        XCTAssertEqual(stats.map(\.path), [ReviewBytes("new.txt"), ReviewBytes("blob.bin")])
        XCTAssertEqual(stats.map(\.originalPath), [nil, nil])
        XCTAssertEqual(stats[0].additions, 2); XCTAssertEqual(stats[0].deletions, 0)
        XCTAssertTrue(stats[1].binary)
    }
    func testLargeUntrackedTextListsAndPagesAsBinary() throws {
        // Device report 2026-11-29: an untracked 27 MB page of embedded base64
        // video drained its whole patch on every page and never seemed to load.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("seed\n".utf8).write(to: directory.appendingPathComponent("seed.txt"))
        _ = try run(["add", "--all"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        let line = Data((String(repeating: "QUJD", count: 4095) + "\n").utf8) // 16 KiB of base64 text
        let limit = ChangesetCommands.untrackedDiffBytes
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.appendingPathComponent("large.html").path, contents: nil))
        let handle = try FileHandle(forWritingTo: directory.appendingPathComponent("large.html"))
        for _ in 0..<(limit / line.count + 1) { handle.write(line) }
        try handle.close()
        // Under the limit, one 2 MiB line is still text (the page reader stops at it).
        try Data((String(repeating: "QUJD", count: limit / 8) + "\n").utf8).write(to: directory.appendingPathComponent("long-line.html"))
        var request = ReviewCommandRequest(operation: "untrackedNumstats", directory: ReviewBytes(directory.path))
        request.paths = [ReviewBytes("large.html"), ReviewBytes("long-line.html")]
        let stats = try ChangesetParsers.numstat(try execute(request, directory: directory).bytes)
        XCTAssertEqual(stats.map(\.path), [ReviewBytes("large.html"), ReviewBytes("long-line.html")])
        XCTAssertEqual(stats.map(\.binary), [true, false], "only the file over the limit is binary")
        XCTAssertEqual(stats[1].additions, 1)
        var single = ReviewCommandRequest(operation: "untrackedNumstat", directory: ReviewBytes(directory.path))
        single.path = ReviewBytes("large.html")
        XCTAssertTrue(try ChangesetParsers.numstat(try execute(single, directory: directory).bytes)[0].binary)
        var page = ReviewCommandRequest(operation: "untrackedDiff", directory: ReviewBytes(directory.path))
        page.path = ReviewBytes("large.html"); page.checked = true; page.offset = 0; page.maximumBytes = ChangesetCommands.maximumBytes
        let evidence = try checked(page, directory: directory)
        XCTAssertFalse(evidence.patchCapped, "the whole patch fits one page")
        let parsed = try ChangesetParsers.diffPage(evidence)
        XCTAssertNil(parsed.failure); XCTAssertNil(parsed.nextOffset)
        XCTAssertTrue(parsed.file.binary); XCTAssertTrue(parsed.file.hunks.isEmpty)
        XCTAssertEqual(parsed.file.path, ReviewBytes("large.html"))
    }
    func testLocalCommandsPreserveIndexDisableFiltersAndHandleUntracked() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("-file\n'$.txt")
        try Data("old\n".utf8).write(to: file)
        _ = try run(["add", "--all"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data("new\n".utf8).write(to: file)
        try Data("*.txt filter=trap\n".utf8).write(to: directory.appendingPathComponent(".gitattributes"))
        _ = try run(["config", "filter.trap.clean", "sh -c 'echo called > filter-ran; cat'"], directory: directory)
        _ = try run(["config", "filter.trap.required", "true"], directory: directory)
        _ = try run(["config", "filter.trap.process", "sh -c 'echo process > filter-ran; cat'"], directory: directory)
        let index = directory.appendingPathComponent(".git/index"), baseline = try Data(contentsOf: index)
        func request(_ operation: String) -> ReviewCommandRequest { ReviewCommandRequest(operation: operation, directory: ReviewBytes(directory.path)) }
        XCTAssertTrue(try execute(request("status"), directory: directory).complete)
        XCTAssertTrue(try execute(request("diff"), directory: directory).complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("filter-ran").path))
        var checkedRequest = request("diff"); checkedRequest.path = ReviewBytes(file.lastPathComponent); checkedRequest.checked = true
        _ = try checked(checkedRequest, directory: directory)
        checkedRequest.checked = false; checkedRequest.offset = 0
        _ = try checked(checkedRequest, directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("filter-ran").path))
        XCTAssertEqual(try Data(contentsOf: index), baseline)
        let location = try ChangesetParsers.repository(execute(request("locate"), directory: directory).bytes)
        // Git reports the realpath (/private/var on macOS); Foundation strips /private.
        XCTAssertEqual(URL(fileURLWithPath: location.worktree.text).resolvingSymlinksInPath().path, directory.resolvingSymlinksInPath().path); XCTAssertEqual(location.branch, "main")
        var content = request("content"); content.path = ReviewBytes(file.lastPathComponent)
        XCTAssertEqual(try execute(content, directory: directory).bytes, Data("new\n".utf8))
        content.side = .old; XCTAssertEqual(try execute(content, directory: directory).bytes, Data("old\n".utf8))
        var untracked = request("untrackedDiff"); untracked.path = ReviewBytes(".gitattributes")
        XCTAssertTrue(try execute(untracked, directory: directory).complete)
        untracked.checked = true
        _ = try checked(untracked, directory: directory)
        untracked.checked = false; untracked.offset = 0
        _ = try checked(untracked, directory: directory)
        untracked.offset = nil
        untracked.operation = "untrackedNumstat"
        XCTAssertEqual(try ChangesetParsers.numstat(execute(untracked, directory: directory).bytes).first?.additions, 1)
        var hash = request("fingerprint"); hash.path = ReviewBytes(file.lastPathComponent)
        let before = try execute(hash, directory: directory).bytes
        try Data("NEW\n".utf8).write(to: file)
        XCTAssertNotEqual(try execute(hash, directory: directory).bytes, before)
        var huge = request("content"); huge.path = ReviewBytes(file.lastPathComponent); huge.maximumBytes = 2
        XCTAssertTrue(try execute(huge, directory: directory).capped)
    }
    func testLocalUnbornLocateAndDiff() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let locate = ReviewCommandRequest(operation: "locate", directory: ReviewBytes(directory.path))
        let output = try execute(locate, directory: directory)
        XCTAssertTrue(output.complete)
        let repo = try ChangesetParsers.repository(output.bytes)
        XCTAssertEqual(repo.branch, "main"); XCTAssertNil(repo.head)
        try Data("added\n".utf8).write(to: directory.appendingPathComponent("new"))
        _ = try run(["add", "new"], directory: directory)
        let diff = try execute(ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)), directory: directory)
        XCTAssertTrue(diff.complete); XCTAssertEqual(ChangesetParsers.diff(diff.bytes).files.first?.newPath?.text, "new")
        var checkedRequest = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
        checkedRequest.path = ReviewBytes("new"); checkedRequest.checked = true
        let (_, status, expected) = try snapshot(directory, path: ReviewBytes("new"))
        let page = try checked(checkedRequest, directory: directory)
        XCTAssertNil(page.head); XCTAssertNil(page.headAfter)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: checkedRequest, acceptedHead: nil,
            acceptedStatus: status, expected: expected, stableInterpretation: true), .accepted)
    }
    func testLocalSymlinkContentsFingerprintAndMissingFile() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing\n\n")
        var content = ReviewCommandRequest(operation: "content", directory: ReviewBytes(directory.path)); content.path = ReviewBytes("-link")
        XCTAssertEqual(try execute(content, directory: directory).bytes, Data("missing\n\n".utf8))
        content.operation = "fingerprint"
        let before = try execute(content, directory: directory)
        XCTAssertTrue(before.complete)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "other")
        XCTAssertNotEqual(try execute(content, directory: directory).bytes, before.bytes)
        content.path = ReviewBytes("missing")
        XCTAssertTrue(try execute(content, directory: directory).complete)
        content.operation = "content"
        XCTAssertEqual(try execute(content, directory: directory).exitCode, 2)
    }
    func testCRLFNormalizedGitFullFileAndAnchoring() throws {
        let normalized = diff("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n same\n-old\n+new\n").files[0]
        XCTAssertTrue(try ChangesetPresentation.fullFile(normalized, old: Data("same\nold\n".utf8), new: Data("same\r\nnew\r\n".utf8)).complete)
        let anchor = ReviewAnchor(path: ReviewBytes("f"), side: .new, startLine: 2, endLine: 2, quotedLines: [ReviewBytes("new")])
        XCTAssertEqual(ReviewAnchoring.reanchor(anchor, path: anchor.path, contents: Data("same\r\nnew\r\n".utf8)).state, "anchored")
        let document = ReviewAnchor(resourceKind: "markdown", path: anchor.path, startLine: 2, endLine: 2, quotedLines: anchor.quotedLines)
        XCTAssertEqual(ReviewAnchoring.reanchor(document, path: anchor.path, contents: Data("same\r\nnew\r\n".utf8)).state, "missing")
    }
}

extension ChangesetTests {
    func testWorkingTreeTabKeyAndAtomicRefreshAcceptance() {
        XCTAssertEqual(ReviewIdentity.workingTreeKey(host: "h", path: ReviewBytes("/tree/")), ReviewIdentity.workingTreeKey(host: "h", path: ReviewBytes("/tree")))
        XCTAssertNotEqual(ReviewIdentity.workingTreeKey(host: "h", path: ReviewBytes("/tree")), ReviewIdentity.workingTreeKey(host: "h", path: ReviewBytes("/linked")))
        XCTAssertNotEqual(ReviewIdentity.workingTreeKey(host: "h", path: ReviewBytes("/tree")), ReviewIdentity.workingTreeKey(host: "other", path: ReviewBytes("/tree")))
        let before = ReviewFingerprint(scope: "tree:head", metadata: "m", files: [])
        XCTAssertTrue(ReviewRefreshPolicy.accepts(before: before, after: before))
        var changed = before; changed.metadata = "new"
        XCTAssertFalse(ReviewRefreshPolicy.accepts(before: before, after: changed))
        changed = before; changed.complete = false
        XCTAssertFalse(ReviewRefreshPolicy.accepts(before: changed, after: changed))
    }
    func testLocalCommitCompareExcludesWorkingTreeEditsAndDefaultBranch() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file")
        try Data("base\n".utf8).write(to: file); _ = try run(["add", "file"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        _ = try run(["switch", "-c", "feature"], directory: directory)
        try Data("committed\n".utf8).write(to: file); _ = try run(["commit", "-am", "feature"], directory: directory)
        try Data("uncommitted\n".utf8).write(to: file)
        func request(_ operation: String) -> ReviewCommandRequest { ReviewCommandRequest(operation: operation, directory: ReviewBytes(directory.path)) }
        var base = request("mergeBase"); base.base = "main"; base.revision = "feature"
        let mergeBase = String(decoding: try execute(base, directory: directory).bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
        var compare = request("diff"); compare.base = mergeBase; compare.revision = "feature"
        let diff = ChangesetParsers.diff(try execute(compare, directory: directory).bytes)
        XCTAssertEqual(diff.files[0].hunks[0].lines.last?.content.text, "committed")
        var count = request("commitCount"); count.base = mergeBase; count.revision = "feature"
        XCTAssertEqual(try execute(count, directory: directory).bytes, Data("1\n".utf8))
        var selected = request("branches"); selected.revision = "refs/heads/feature"
        XCTAssertEqual(try ChangesetParsers.branches(execute(selected, directory: directory).bytes).map(\.ref), ["refs/heads/feature"])
        var oldContent = request("comparisonContent"); oldContent.side = .old; oldContent.base = mergeBase
        oldContent.path = .init("file")
        XCTAssertEqual(try execute(oldContent, directory: directory).bytes, Data("base\n".utf8))
        oldContent.path = .init("absent")
        let absent = try execute(oldContent, directory: directory)
        XCTAssertTrue(absent.complete)
        XCTAssertTrue(absent.bytes.isEmpty)
        oldContent.base = String(repeating: "f", count: 40)
        XCTAssertFalse(try execute(oldContent, directory: directory).complete)
        XCTAssertEqual(try execute(request("defaultBranch"), directory: directory).bytes, Data("refs/heads/main\n".utf8))
        // No network: create a symbolic remote HEAD pointing at a local ref.
        _ = try run(["update-ref", "refs/remotes/origin/trunk", "HEAD"], directory: directory)
        _ = try run(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk"], directory: directory)
        XCTAssertEqual(try execute(request("defaultBranch"), directory: directory).bytes, Data("refs/remotes/origin/trunk\n".utf8))
    }
    func testLocalDeliveryWritesExactJsonWithoutOverwrite() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("tessera-review"), withDestinationURL: directory)
        let plan = try ReviewDelivery.write(document, timestamp: "20261115", nonce: "fixture")
        let shell = "TMPDIR=" + (try ChangesetCommands.quote(directory.path)) + "; export TMPDIR; " + plan.shell
        let output = try run([shell], directory: directory, shell: true)
        XCTAssertEqual(output.0, 0)
        let path = directory.appendingPathComponent("tessera-review-\(geteuid())").appendingPathComponent(plan.filename)
        XCTAssertEqual(try Data(contentsOf: path), try document.json())
        XCTAssertEqual(output.1, Data((path.path + "\0").utf8))
        let pointer = try ReviewDelivery.pointer(path: path.path)
        let quoted = pointer.dropFirst("Review comments: ".count).dropLast(" (tessera.changeset-review v1).".count)
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(quoted.utf8)), path.path)
        XCTAssertNotEqual(try run([shell], directory: directory, shell: true).0, 0)
        XCTAssertEqual(try Data(contentsOf: path), try document.json())
    }

    func testEmptyFirstPatchIsCompleteOnlyWhenUncapped() throws {
        let page = try ChangesetParsers.diffPage(Data())
        XCTAssertNil(page.failure)
        XCTAssertTrue(page.file.complete)
        XCTAssertTrue(page.file.hunks.isEmpty)
        XCTAssertNil(page.nextOffset)
        XCTAssertEqual(try ChangesetParsers.diffPage(Data(), capped: true).failure, .malformedOutput)
    }

    func testLargeDiscoverySkipsOnlyUnrepresentableRefs() throws {
        let worktrees = (0...128).map { "worktree /tree\($0)\0HEAD abc\0\0" }.joined()
        let trees = try ChangesetParsers.worktrees(Data(worktrees.utf8))
        XCTAssertEqual(trees.count, 129)
        XCTAssertEqual(trees.last?.path, .init("/tree128"))
        let invalid = Data("refs/heads/".utf8) + Data([255]) + Data("\0abc\0\0\n".utf8)
        let valid = (0...512).map { "refs/heads/ref\($0)\0abc\0\0\n" }.joined()
        let refs = try ChangesetParsers.branches(invalid + Data(valid.utf8))
        XCTAssertEqual(refs.count, 513)
        XCTAssertEqual(refs.last?.ref, "refs/heads/ref512")
    }
}

extension ChangesetTests {
    func testLocalSubmoduleCommitFingerprintAndChildFilterSuppression() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source"), child = directory.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        _ = try run(["init", "-b", "main"], directory: source)
        _ = try run(["config", "user.name", "Fixture"], directory: source)
        _ = try run(["config", "user.email", "fixture@example.invalid"], directory: source)
        try Data("base\n".utf8).write(to: source.appendingPathComponent("file.txt"))
        _ = try run(["add", "file.txt"], directory: source); _ = try run(["commit", "-m", "base"], directory: source)
        XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, "sub"], directory: directory).0, 0)
        _ = try run(["add", ".gitmodules", "sub"], directory: directory); _ = try run(["commit", "-m", "parent"], directory: directory)
        _ = try run(["config", "user.name", "Fixture"], directory: child)
        _ = try run(["config", "user.email", "fixture@example.invalid"], directory: child)
        var fingerprint = ReviewCommandRequest(operation: "fingerprint", directory: ReviewBytes(directory.path)); fingerprint.path = ReviewBytes("sub")
        try Data("one\n".utf8).write(to: child.appendingPathComponent("file.txt"))
        _ = try run(["commit", "-am", "one"], directory: child)
        let first = try execute(fingerprint, directory: directory)
        try Data("two\n".utf8).write(to: child.appendingPathComponent("file.txt"))
        _ = try run(["commit", "-am", "two"], directory: child)
        XCTAssertNotEqual(try execute(fingerprint, directory: directory).bytes, first.bytes)
        // More than 32 KiB of porcelain used to overflow even a singleton batch.
        for index in 0..<350 {
            let name = String(repeating: "x", count: 100) + String(index)
            try Data().write(to: child.appendingPathComponent(name))
        }
        var batch = ReviewCommandRequest(operation: "fingerprints", directory: fingerprint.directory)
        batch.paths = [.init(".gitmodules"), .init("sub")]
        let dirty = try execute(fingerprint, directory: directory)
        // The parent directory's own timestamps cannot vouch for a dirty child.
        XCTAssertFalse(try execute(.init(operation: "pollStamp", directory: fingerprint.directory), directory: directory).complete)
        XCTAssertTrue(dirty.complete)
        XCTAssertLessThan(dirty.bytes.count, 256)
        let batched = try execute(batch, directory: directory)
        XCTAssertTrue(batched.complete)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(batched.bytes, paths: batch.paths!).last?.bytes, dirty.bytes)
        try Data().write(to: child.appendingPathComponent("another"))
        XCTAssertNotEqual(try execute(fingerprint, directory: directory).bytes, dirty.bytes)
        let (bin, log) = try countingGit(directory)
        let wrapper = bin.appendingPathComponent("git")
        var shim = try String(contentsOf: wrapper, encoding: .utf8)
        shim = shim.replacingOccurrences(of: "exec /usr/bin/git", with: #"if [ "$review_command" = status ]; then printf 'partial'; exit 37; fi"# + "\nexec /usr/bin/git")
        try Data(shim.utf8).write(to: wrapper)
        XCTAssertEqual(try counted(fingerprint, directory: directory, bin: bin, log: log).0.exitCode, 37)
        XCTAssertEqual(try counted(batch, directory: directory, bin: bin, log: log).0.exitCode, 37)
        // Only the child config knows this filter; recursive parent status and
        // the child's own status in fingerprint must both suppress it.
        try Data("*.txt filter=childtrap\n".utf8).write(to: child.appendingPathComponent(".gitattributes"))
        try Data("dirty\n".utf8).write(to: child.appendingPathComponent("file.txt"))
        _ = try run(["config", "filter.childtrap.clean", "sh -c 'echo called > filter-ran; cat'"], directory: child)
        _ = try run(["config", "filter.childtrap.process", "sh -c 'echo process > filter-ran; cat'"], directory: child)
        _ = try run(["config", "filter.childtrap.required", "true"], directory: child)
        let before = try Data(contentsOf: directory.appendingPathComponent(".git/index"))
        XCTAssertTrue(try execute(ReviewCommandRequest(operation: "status", directory: ReviewBytes(directory.path)), directory: directory).complete)
        XCTAssertTrue(try execute(fingerprint, directory: directory).complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: child.appendingPathComponent("filter-ran").path))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(".git/index")), before)
        var checkedRequest = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
        checkedRequest.path = ReviewBytes("sub"); checkedRequest.checked = true
        let (acceptedHead, acceptedStatus, expected) = try snapshot(directory, path: ReviewBytes("sub"))
        let page = try checked(checkedRequest, directory: directory)
        XCTAssertEqual(page.before, expected); XCTAssertEqual(page.after, expected)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: checkedRequest, acceptedHead: acceptedHead,
            acceptedStatus: acceptedStatus, expected: expected, stableInterpretation: true), .unverifiable)
        checkedRequest.checked = false; checkedRequest.offset = 1
        _ = try checked(checkedRequest, directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: child.appendingPathComponent("filter-ran").path))
    }
    func testFullFileRowLimitIsExplicit() throws {
        let file = ReviewDiffFile(id: "f", oldPath: ReviewBytes("f"), newPath: ReviewBytes("f"), headers: [], hunks: [], binary: false, complete: true)
        let contents = Data(String(repeating: "same\n", count: 2000).utf8)
        let stream = try ChangesetPresentation.fullFile(file, old: contents, new: contents)
        XCTAssertTrue(stream.capped); XCTAssertFalse(stream.complete); XCTAssertEqual(stream.rows.count, 1536)
        var hugeID = file; hugeID.id = String(repeating: "x", count: 500_000)
        XCTAssertThrowsError(try ChangesetPresentation.fullFile(hugeID, old: contents, new: contents))
        XCTAssertEqual(ChangesetPresentation.contentLines(contents, maximumLines: 1537).count, 1537)
    }
}

extension ChangesetTests {
    func testSharedFileListCleanComparisonAndUntrackedConflictMerge() throws {
        let clean = ChangesetPresentation.fileList(status: ChangesetStatus(), stats: [], diff: nil, hasHead: true)
        XCTAssertTrue(clean.clean); XCTAssertTrue(clean.canCompare)
        XCTAssertFalse(ChangesetPresentation.fileList(status: ChangesetStatus(), stats: [], diff: nil, hasHead: false).canCompare)
        let status = ChangesetParsers.status(try fixture("status-v2.bin"))
        let list = ChangesetPresentation.fileList(status: status, stats: try ChangesetParsers.numstat(fixture("numstat.bin")), diff: ChangesetParsers.diff(try fixture("changes.patch")), hasHead: true)
        XCTAssertFalse(list.clean); XCTAssertTrue(list.canCompare)
        XCTAssertFalse(ChangesetPresentation.fileList(status: status, stats: [], diff: nil, hasHead: false).canCompare)
        XCTAssertTrue(list.files.contains { $0.change == "conflicted" })
        XCTAssertTrue(list.files.contains { $0.change == "untracked" })
        XCTAssertFalse(list.files.contains { $0.path.text == "ignored/" })
        XCTAssertTrue(list.files.contains { $0.change == "renamed" && $0.originalPath?.text == "rename old.txt" })
        XCTAssertTrue(list.files.contains { $0.path.text == "binary.dat" && $0.binary })
        let compare = ChangesetPresentation.fileList(status: nil, stats: [], diff: simple, hasHead: true)
        XCTAssertFalse(compare.canCompare); XCTAssertEqual(compare.files.count, 1)
        var incomplete = ChangesetStatus(); incomplete.complete = false
        XCTAssertFalse(ChangesetPresentation.fileList(status: incomplete, stats: [], diff: nil, hasHead: true).clean)
    }
}

extension ChangesetTests {
    func testEveryLocalOperationSuppressesConfiguredProgramsBeforeDiscovery() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let childSource = try scratch(); defer { try? FileManager.default.removeItem(at: childSource) }
        try Data("child\n".utf8).write(to: childSource.appendingPathComponent("file.txt"))
        _ = try run(["add", "file.txt"], directory: childSource)
        _ = try run(["commit", "-m", "child"], directory: childSource)
        XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", childSource.path, "sub"], directory: directory).0, 0)
        try Data("base\n\nlast\n".utf8).write(to: directory.appendingPathComponent("file.txt"))
        _ = try run(["add", "--all"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data("changed\n\nlast\n".utf8).write(to: directory.appendingPathComponent("file.txt"))
        try Data("untracked\n".utf8).write(to: directory.appendingPathComponent("untracked.txt"))
        let marker = directory.appendingPathComponent("helper-ran")
        let helper = directory.appendingPathComponent("helper.sh")
        try Data(("#!/bin/sh\nprintf called >> " + (try ChangesetCommands.quote(marker.path)) + "\nexit 0\n").utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let hooks = directory.appendingPathComponent("hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        for name in ["post-index-change", "post-checkout", "pre-auto-gc", "reference-transaction"] {
            try FileManager.default.copyItem(at: helper, to: hooks.appendingPathComponent(name))
        }
        for tree in [directory, directory.appendingPathComponent("sub")] {
            try Data("*.txt filter=trap diff=trap\n".utf8).write(to: tree.appendingPathComponent(".gitattributes"))
            let program = try ChangesetCommands.quote(helper.path)
            for (key, value) in [("filter.trap.clean", program), ("filter.trap.process", program), ("filter.trap.required", "true"),
                                 ("diff.trap.textconv", program), ("diff.trap.command", program), ("diff.external", program),
                                 ("core.hooksPath", hooks.path), ("core.fsmonitor", program), ("core.untrackedCache", "true"),
                                 ("core.sshCommand", program), ("credential.helper", "!" + program), ("uploadpack.packObjectsHook", program),
                                 ("gc.auto", "1"), ("maintenance.auto", "true"), ("submodule.recurse", "true")] {
                XCTAssertEqual(try run(["config", key, value], directory: tree).0, 0)
            }
        }
        try Data("dirty child\n".utf8).write(to: directory.appendingPathComponent("sub/file.txt"))
        try? FileManager.default.removeItem(at: marker)
        let index = directory.appendingPathComponent(".git/index"), baseline = try Data(contentsOf: index)
        let operations = ["locate", "worktrees", "status", "numstat", "diff", "untrackedDiff", "untrackedNumstat", "content", "branches", "defaultBranch", "mergeBase", "commitCount", "fingerprint"]
        for op in operations {
            var request = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
            request.path = ReviewBytes(op.hasPrefix("untracked") ? "untracked.txt" : "file.txt")
            if ["mergeBase", "commitCount"].contains(op) { request.base = "HEAD" }
            XCTAssertTrue(try execute(request, directory: directory).complete, op)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), op)
        }
        var child = ReviewCommandRequest(operation: "fingerprint", directory: ReviewBytes(directory.path)); child.path = ReviewBytes("sub")
        XCTAssertTrue(try execute(child, directory: directory).complete)
        var old = ReviewCommandRequest(operation: "content", directory: ReviewBytes(directory.path)); old.path = ReviewBytes("file.txt"); old.side = .old
        XCTAssertEqual(try execute(old, directory: directory).bytes, Data("base\n\nlast\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try Data(contentsOf: index), baseline)
    }
    func testConfiguredDiffBytesStillParseIncludingBlankContextAndSubmodule() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file")
        try Data("before\n\nafter\n".utf8).write(to: file)
        _ = try run(["add", "file"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        let base = try run(["rev-parse", "HEAD"], directory: directory).1
        let head = String(decoding: base, as: UTF8.self).trimmingCharacters(in: .newlines)
        try Data("[submodule \"sub\"]\n path = sub\n url = ./unused-local-fixture\n".utf8).write(to: directory.appendingPathComponent(".gitmodules"))
        _ = try run(["add", ".gitmodules"], directory: directory)
        _ = try run(["update-index", "--add", "--cacheinfo", "160000," + head + ",sub"], directory: directory)
        _ = try run(["commit", "-m", "gitlink"], directory: directory)
        for (key, value) in [("diff.suppressBlankEmpty", "true"), ("diff.submodule", "log"), ("diff.noprefix", "true"),
                             ("diff.relative", "true"), ("diff.renames", "false"), ("diff.mnemonicPrefix", "true"),
                             ("diff.outputIndicatorNew", ">"), ("diff.outputIndicatorOld", "<"), ("diff.outputIndicatorContext", "_"),
                             ("diff.interHunkContext", "100"), ("diff.wsErrorHighlight", "all"), ("color.diff", "always"),
                             ("status.relativePaths", "true"), ("status.renames", "false")] {
            XCTAssertEqual(try run(["config", key, value], directory: directory).0, 0)
        }
        try Data("changed\n\nafter\n".utf8).write(to: file)
        var request = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
        let working = try execute(request, directory: directory)
        XCTAssertTrue(working.complete)
        let parsed = ChangesetParsers.diff(working.bytes)
        XCTAssertTrue(parsed.complete)
        XCTAssertTrue(parsed.files.first?.hunks.first?.lines.contains { $0.kind == .context && $0.content.bytes.isEmpty } == true)
        request.base = head; request.revision = "HEAD"; request.path = ReviewBytes("sub")
        let committed = ChangesetParsers.diff(try execute(request, directory: directory).bytes)
        XCTAssertTrue(committed.complete); XCTAssertEqual(committed.files.first?.path.text, "sub")
        XCTAssertTrue(committed.files.first?.hunks.first?.lines.contains { $0.content.text.hasPrefix("Subproject commit ") } == true)
        request.operation = "numstat"
        XCTAssertEqual(try ChangesetParsers.numstat(execute(request, directory: directory).bytes).first?.path.text, "sub")
        let status = ChangesetParsers.status(try execute(ReviewCommandRequest(operation: "status", directory: ReviewBytes(directory.path)), directory: directory).bytes)
        XCTAssertTrue(status.complete); XCTAssertTrue(status.entries.contains { $0.path.text == "file" })
    }
    func testWorkingCopyRejectsSymlinkedAncestorsAfterListing() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let outside = try scratch(); defer { try? FileManager.default.removeItem(at: outside) }
        let ancestor = directory.appendingPathComponent("src\n'$")
        try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
        try Data("inside\n".utf8).write(to: ancestor.appendingPathComponent("file"))
        try Data("outside secret\n".utf8).write(to: outside.appendingPathComponent("file"))
        var request = ReviewCommandRequest(operation: "content", directory: ReviewBytes(directory.path)); request.path = ReviewBytes("src\n'$/file")
        XCTAssertEqual(try execute(request, directory: directory).bytes, Data("inside\n".utf8))
        _ = try execute(ReviewCommandRequest(operation: "status", directory: ReviewBytes(directory.path)), directory: directory)
        try FileManager.default.removeItem(at: ancestor)
        try FileManager.default.createSymbolicLink(at: ancestor, withDestinationURL: outside)
        for op in ["content", "fingerprint"] {
            request.operation = op
            let output = try execute(request, directory: directory)
            XCTAssertEqual(output.exitCode, 3); XCTAssertEqual(output.bytes, Data("symlink-ancestor\n".utf8)); XCTAssertFalse(output.complete)
        }
    }
    /// A tracked file whose directory was deleted (or replaced by a file)
    /// is missing, like a deleted file beside it: neither its fingerprint nor
    /// a batch holding it fails.
    func testAFileUnderADeletedDirectoryFingerprintsAsMissing() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = directory.appendingPathComponent("src/legacy")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("old\n".utf8).write(to: legacy.appendingPathComponent("a.c"))
        try Data("kept\n".utf8).write(to: directory.appendingPathComponent("gone"))
        try Data("kept\n".utf8).write(to: directory.appendingPathComponent("f"))
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("gone"))
        var leaf = ReviewCommandRequest(operation: "fingerprint", directory: ReviewBytes(directory.path)); leaf.path = ReviewBytes("gone")
        let missing = try execute(leaf, directory: directory)
        XCTAssertTrue(missing.complete)
        for replace in [false, true] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("src"))
            if replace { try Data("now a file\n".utf8).write(to: directory.appendingPathComponent("src")) }
            var single = ReviewCommandRequest(operation: "fingerprint", directory: ReviewBytes(directory.path)); single.path = ReviewBytes("src/legacy/a.c")
            let output = try execute(single, directory: directory)
            XCTAssertEqual(output.exitCode, 0, "replaced=\(replace)"); XCTAssertTrue(output.complete)
            XCTAssertEqual(output.bytes, missing.bytes, "replaced=\(replace)")
            var batch = ReviewCommandRequest(operation: "fingerprints", directory: ReviewBytes(directory.path))
            batch.paths = [ReviewBytes("f"), ReviewBytes("src/legacy/a.c"), ReviewBytes("gone")]
            let all = try execute(batch, directory: directory)
            XCTAssertTrue(all.complete, "replaced=\(replace)")
            let decoded = try ChangesetCommands.decodeFingerprints(all.bytes, paths: batch.paths!).map(\.bytes)
            XCTAssertEqual(Array(decoded.dropFirst()), [missing.bytes, missing.bytes], "replaced=\(replace)")
            var content = single; content.operation = "content"
            XCTAssertEqual(try execute(content, directory: directory).exitCode, 2, "a missing file still has no content")
        }
    }
    func testNormalizedContextOutranksUnrelatedExactQuoteAndTiesAreAmbiguous() {
        let anchor = ReviewAnchor(path: ReviewBytes("f"), startLine: 2, endLine: 2, quotedLines: [ReviewBytes("same")], contextBefore: [ReviewBytes("target")])
        let contents = Data("target\nsame\r\nother\nsame\n".utf8)
        XCTAssertEqual(ReviewAnchoring.reanchor(anchor, path: anchor.path, contents: contents).anchor.startLine, 2)
        let tied = ReviewAnchoring.reanchor(anchor, path: anchor.path, contents: Data("target\nsame\r\ntarget\nsame\n".utf8))
        XCTAssertEqual(tied.state, "ambiguous"); XCTAssertEqual(tied.anchor, anchor)
        var after = anchor; after.contextBefore = []; after.contextAfter = [ReviewBytes("target")]
        XCTAssertEqual(ReviewAnchoring.reanchor(after, path: after.path, contents: Data("same\r\ntarget\nsame\nother\n".utf8)).anchor.startLine, 1)
        var document = anchor; document.resourceKind = "markdown"
        XCTAssertEqual(ReviewAnchoring.reanchor(document, path: document.path, contents: contents).anchor.startLine, 4)
    }
}

extension ChangesetTests {
    private func countingGit(_ directory: URL, failScan: String? = nil, failIndex: String? = nil) throws -> (URL, URL) {
        let bin = directory.appendingPathComponent(".git/count-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = bin.appendingPathComponent("calls")
        let script = """
        #!/bin/sh
        review_command=
        review_scan=false
        for review_arg do
          case "$review_arg" in --get-regexp) review_scan=true;; esac
          if [ -z "$review_command" ]; then
            case "$review_arg" in config|submodule|rev-parse|symbolic-ref|worktree|for-each-ref|show-ref|merge-base|rev-list|hash-object|cat-file|show|ls-files|diff-index|status|diff) review_command=$review_arg;; esac
          fi
        done
        [ "$review_scan" = false ] || review_command=filter-scan
        printf '%s\\n' "$review_command" >> \(try ChangesetCommands.quote(log.path))
        \(failScan.map { "if [ \"$review_scan\" = true ]; then " + $0 + "; fi" } ?? "")
        \(failIndex.map { "if [ \"$review_command\" = ls-files ]; then " + $0 + "; fi" } ?? "")
        exec /usr/bin/git "$@"
        """
        let wrapper = bin.appendingPathComponent("git")
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        return (bin, log)
    }
    private func counted(_ request: ReviewCommandRequest, directory: URL, bin: URL, log: URL, legacy: Bool = false) throws -> (ReviewCommandOutput, [String]) {
        try Data().write(to: log)
        let command = try ChangesetCommands.build(request)
        // Frozen pre-optimization wrapper, used only by the opt-in benchmark.
        let legacyWrapper = #"review_legacy_git() { review_config_dir=$1; shift; { { command git -C "$review_config_dir" config --name-only --get-regexp '^filter\..*\.(clean|process|required)$'; review_config_code=$?; if [ "$review_config_code" -gt 1 ]; then printf 'tessera_config_error\n'; fi; command git -C "$review_config_dir" submodule foreach --quiet --recursive 'command git config --name-only --get-regexp "^filter\..*\.(clean|process|required)$"; review_code=$?; if [ "$review_code" -gt 1 ]; then exit "$review_code"; fi; :' || printf 'tessera_config_error\n'; printf 'tessera_config_end\n'; } < /dev/null 3<&- | ( review_original=$#; review_ended=false; while IFS= read -r review_key; do if [ "$review_ended" = true ]; then exit 2; fi; case "$review_key" in tessera_config_end) review_ended=true; continue;; filter.*.required) review_value=false;; filter.*.clean|filter.*.process) review_value=;; *) exit 2;; esac; set -- "$@" -c "$review_key=$review_value"; done; if [ "$review_ended" != true ]; then exit 2; fi; while [ "$review_original" -gt 0 ]; do review_arg=$1; shift; set -- "$@" "$review_arg"; review_original=$((review_original - 1)); done; review_no_index=false; for review_arg in "$@"; do if [ "$review_arg" = --no-index ]; then review_no_index=true; fi; done; command git "$@" <&3 3<&-; review_code=$?; if [ "$review_no_index" = true ] && [ "$review_code" -eq 1 ]; then exit 0; fi; exit "$review_code" ); } 3<&0; }; "#
        let body = legacy ? legacyWrapper + command.shell
            .replacingOccurrences(of: "command git --no-pager", with: "review_legacy_git \"$review_dir\" --no-pager")
            .replacingOccurrences(of: "review_filtered_git --no-pager", with: "review_legacy_git \"$review_dir\" --no-pager")
            .replacingOccurrences(of: "review_scan \"$review_dir\" && ", with: "") : command.shell
        // Git prepends its exec-path for recursive children, bypassing a PATH
        // wrapper. Trace2 start records count those Git processes as well.
        let trace = bin.appendingPathComponent("trace.json")
        try Data().write(to: trace)
        let shell = "export GIT_TRACE2_EVENT=" + (try ChangesetCommands.quote(trace.path)) + " PATH=" + (try ChangesetCommands.quote(bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin")) + "; " + body
        let wire = try run([shell], directory: directory, shell: true)
        XCTAssertEqual(wire.0, 0)
        let calls = try Data(contentsOf: trace).split(separator: 10).compactMap { line -> String? in
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  event["event"] as? String == "start", let args = event["argv"] as? [String] else { return nil }
            if args.contains("--get-regexp") { return "filter-scan" }
            return args.first { ["submodule", "rev-parse", "symbolic-ref", "worktree", "for-each-ref", "show-ref", "merge-base", "rev-list", "hash-object", "cat-file", "show", "ls-files", "diff-index", "status", "diff", "config"].contains($0) } ?? "git-helper"
        }
        return (try ChangesetCommands.decodeOutput(wire.1, maximumBytes: command.maximumBytes), calls)
    }
    func testIdleStampDetectsSameSizeEditsStageOnlyChangesAndRawNamesWithoutReadingBlobs() throws {
        let directory = try scratch().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("line\nbreak")
        let tracked = directory.appendingPathComponent("-tracked")
        try Data("old".utf8).write(to: tracked)
        try Data().write(to: directory.appendingPathComponent("always-clean"))
        XCTAssertEqual(try run(["add", "--", "-tracked", "always-clean"], directory: directory).0, 0)
        XCTAssertEqual(try run(["commit", "-m", "base"], directory: directory).0, 0)
        try Data("one".utf8).write(to: file)
        let (bin, log) = try countingGit(directory)
        for (name, body) in [("python3", "exit 127"), ("stat", """
            for arg do [ "$arg" != ./always-clean ] || exit 42; done
            exec /usr/bin/stat "$@"
            """)] {
            let tool = bin.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        let request = ReviewCommandRequest(operation: "pollStamp", directory: ReviewBytes(directory.path))
        func stamp() throws -> Data {
            let (result, calls) = try counted(request, directory: directory, bin: bin, log: log)
            XCTAssertTrue(result.complete)
            XCTAssertTrue([41, 65].contains(result.bytes.count))
            XCTAssertTrue(calls.contains("diff-index"))
            XCTAssertFalse(calls.contains { ["diff", "status", "cat-file"].contains($0) })
            return result.bytes
        }
        let first = try stamp()
        XCTAssertEqual(try stamp(), first)
        let mtime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try Data("two".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        XCTAssertNotEqual(try stamp(), first)
        let untrackedEdited = try stamp()
        try Data("new".utf8).write(to: tracked)
        let trackedEdited = try stamp()
        XCTAssertNotEqual(trackedEdited, untrackedEdited)
        let trackedMtime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: tracked.path)[.modificationDate] as? Date)
        try Data("two".utf8).write(to: tracked)
        try FileManager.default.setAttributes([.modificationDate: trackedMtime], ofItemAtPath: tracked.path)
        XCTAssertNotEqual(try stamp(), trackedEdited)
        let empty = directory.appendingPathComponent("empty")
        try Data().write(to: empty)
        XCTAssertEqual(try run(["add", "-N", "empty"], directory: directory).0, 0)
        let intent = try stamp()
        XCTAssertEqual(try run(["add", "empty"], directory: directory).0, 0)
        XCTAssertNotEqual(try stamp(), intent)

        // A producer can emit a valid path and still fail. Discard the partial stamp.
        let wrapper = bin.appendingPathComponent("git")
        let shim = try String(contentsOf: wrapper, encoding: .utf8).replacingOccurrences(of: "exec /usr/bin/git",
            with: #"if [ "$review_command" = diff-index ]; then printf 'partial\0'; exit 42; fi"# + "\nexec /usr/bin/git")
        try Data(shim.utf8).write(to: wrapper)
        XCTAssertFalse(try counted(request, directory: directory, bin: bin, log: log).0.complete)
    }

    func testRegularBatchLooksUpModesOnceInPathOrder() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ["z\nlast", "-first", "middle"].map(ReviewBytes.init)
        var batch = ReviewCommandRequest(operation: "fingerprints", directory: ReviewBytes(directory.path))
        batch.paths = paths
        let singles = try paths.enumerated().map { index, path -> Data in
            let file = directory.appendingPathComponent(path.text)
            try Data(path.text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600 + index], ofItemAtPath: file.path)
            var single = ReviewCommandRequest(operation: "fingerprint", directory: batch.directory)
            single.path = path
            return try execute(single, directory: directory).bytes
        }
        let (bin, log) = try countingGit(directory)
        let counter = bin.appendingPathComponent("ls-calls")
        let wrapper = bin.appendingPathComponent("ls")
        let script = "#!/bin/sh\necho mode >> " + (try ChangesetCommands.quote(counter.path)) + "\nexec /bin/ls \"$@\"\n"
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let result = try counted(batch, directory: directory, bin: bin, log: log).0
        XCTAssertTrue(result.complete)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(result.bytes, paths: paths).map(\.bytes), singles)
        XCTAssertEqual(try String(contentsOf: counter, encoding: .utf8), "mode\n")
        let limited = "#!/bin/sh\n[ \"$1\" != -fdlnq ] || exit 1\nexec /bin/ls \"$@\"\n"
        try Data(limited.utf8).write(to: wrapper)
        let (fallback, calls) = try counted(batch, directory: directory, bin: bin, log: log)
        XCTAssertTrue(fallback.complete)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(fallback.bytes, paths: paths).map(\.bytes), singles)
        XCTAssertEqual(calls.filter { $0 == "hash-object" }.count, 1)
    }

    func testBatchLimitsValidationAndStrictFingerprintDecoder() throws {
        let raw = ReviewBytes(Data([0xff, 10]))
        let decoded = try ChangesetCommands.decodeFingerprints(Data("000aff\n\n".utf8), paths: [raw, ReviewBytes("empty")])
        XCTAssertEqual(decoded, [ReviewPathFingerprint(path: raw, bytes: Data([0, 10, 255])), ReviewPathFingerprint(path: ReviewBytes("empty"), bytes: Data())])
        let hash = String(repeating: "a", count: 40)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(Data(("m-rw-r--r--:" + hash + "\n").utf8), paths: [raw]).first?.bytes, Data(("TESSERA_FP_V2\n-rw-r--r--\n" + hash + "\n").utf8))
        let sha256 = String(repeating: "f", count: 64)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(Data(("m-rw-r--r--:" + sha256 + "\n").utf8), paths: [raw]).first?.bytes, Data(("TESSERA_FP_V2\n-rw-r--r--\n" + sha256 + "\n").utf8))
        for malformed in ["00", "0\n", "gg\n", "00\n00\n", "\n\n", "hbad\n", "h" + String(repeating: "z", count: 40) + "\n"] {
            XCTAssertThrowsError(try ChangesetCommands.decodeFingerprints(Data(malformed.utf8), paths: [raw]))
        }
        XCTAssertThrowsError(try ChangesetCommands.decodeFingerprints(Data(), paths: []))
        for op in ["fingerprints", "untrackedNumstats", "diffs"] {
            var r = ReviewCommandRequest(operation: op, directory: ReviewBytes("/repo"))
            for paths in [[], Array(repeating: ReviewBytes("p"), count: ChangesetCommands.maximumPaths + 1), [ReviewBytes("../bad")], [ReviewBytes("/bad")], [ReviewBytes("nul\0")]] {
                r.paths = paths; XCTAssertThrowsError(try ChangesetCommands.build(r), op)
            }
            // The ABI contract (build(_:)) keeps maximumPaths; an opted-in
            // caller may reach batchLimit, never more.
            r.paths = Array(repeating: ReviewBytes("p"), count: ChangesetCommands.batchLimit(op) + 1)
            XCTAssertThrowsError(try ChangesetCommands.build(r, batchPaths: ChangesetCommands.maximumBatchPaths), op)
            r.paths = Array(repeating: ReviewBytes("p"), count: ChangesetCommands.batchLimit(op))
            XCTAssertNoThrow(try ChangesetCommands.build(r, batchPaths: ChangesetCommands.maximumBatchPaths), op)
            r.paths = [raw]; r.originalPaths = []
            XCTAssertThrowsError(try ChangesetCommands.build(r))
            r.originalPaths = nil
            let c = try ChangesetCommands.build(r)
            XCTAssertLessThan(c.shell.utf8.count, 1_000_000)
            XCTAssertFalse(c.shell.contains("eval "))
        }
        var r = ReviewCommandRequest(operation: "diffs", directory: ReviewBytes("/repo")); r.paths = [raw]
        r.originalPaths = [ReviewBytes("../bad")]; XCTAssertThrowsError(try ChangesetCommands.build(r))
        r.originalPaths = [ReviewBytes("ok")]; r.path = ReviewBytes("ambiguous"); XCTAssertThrowsError(try ChangesetCommands.build(r))
        r.path = nil; r.paths = Array(repeating: ReviewBytes(String(repeating: "p", count: 4096)), count: ChangesetCommands.maximumPaths / 8)
        r.originalPaths = nil
        XCTAssertLessThanOrEqual(try ChangesetCommands.build(r).shell.utf8.count, ChangesetCommands.maximumCommandBytes)
        r.originalPaths = r.paths?.map(Optional.some)
        XCTAssertThrowsError(try ChangesetCommands.build(r)) // encoded shell size budget, shrink batch
    }
    func testLocalScanCountsAndFailureBeforeConversion() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("base\n".utf8).write(to: directory.appendingPathComponent("f"))
        _ = try run(["add", "f"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data("new\n".utf8).write(to: directory.appendingPathComponent("f"))
        try Data("untracked\n".utf8).write(to: directory.appendingPathComponent("u"))
        let (bin, log) = try countingGit(directory)
        for op in ["locate", "worktrees", "branches", "defaultBranch", "mergeBase", "commitCount", "fingerprint", "fingerprints", "content", "status", "numstat", "diff", "diffs", "untrackedDiff", "untrackedNumstat", "untrackedNumstats"] {
            var r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
            if ["fingerprints", "diffs", "untrackedNumstats"].contains(op) {
                r.paths = [ReviewBytes(op == "untrackedNumstats" ? "u" : "f"), ReviewBytes(op == "untrackedNumstats" ? "u" : "f")]
            } else if ["fingerprint", "content", "untrackedDiff", "untrackedNumstat"].contains(op) {
                r.path = ReviewBytes(op.hasPrefix("untracked") ? "u" : "f")
            }
            if ["mergeBase", "commitCount"].contains(op) { r.base = "HEAD" }
            let (out, calls) = try counted(r, directory: directory, bin: bin, log: log)
            XCTAssertTrue(out.complete, op)
            let scanned = ["status", "numstat", "diff", "diffs", "untrackedDiff", "untrackedNumstat", "untrackedNumstats"].contains(op)
            XCTAssertEqual(calls.filter { $0 == "filter-scan" }.count, scanned ? 1 : 0, op)
            XCTAssertFalse(calls.contains("submodule"), op)
            if op == "locate" { XCTAssertEqual(calls.count, 5) }
            if op == "fingerprints" {
                XCTAssertEqual(calls.filter { $0 == "hash-object" }.count, 1)
                var single = r; single.operation = "fingerprint"; single.paths = nil; single.path = ReviewBytes("f")
                let expected = try execute(single, directory: directory).bytes
                XCTAssertEqual(try ChangesetCommands.decodeFingerprints(out.bytes, paths: r.paths!).map(\.bytes), [expected, expected])
            }
        }
        for failure in ["printf 'unexpected\\n'; exit 0", "printf 'filter.fake.clean\\n'; exit 2", "printf 'tessera_config_end\\n'; exit 0"] {
            _ = try countingGit(directory, failScan: failure)
            var r = ReviewCommandRequest(operation: "diffs", directory: ReviewBytes(directory.path)); r.paths = [ReviewBytes("f")]
            let (out, calls) = try counted(r, directory: directory, bin: bin, log: log)
            XCTAssertFalse(out.complete); XCTAssertFalse(calls.contains("diff"))
        }
    }
    func testLocalStreamingIndexFailureStopsBeforeSubmoduleOrConversion() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let (bin, log) = try countingGit(directory, failIndex: "printf '160000 fake 0\\tsub\\n'; exit 2")
        for op in ["status", "diff", "numstat"] {
            let r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
            let (out, calls) = try counted(r, directory: directory, bin: bin, log: log)
            XCTAssertEqual(out.exitCode, 2, op); XCTAssertFalse(out.complete, op)
            // The failing wrapper exits before exec, so Trace2 has no start
            // event for ls-files. Its own invocation log proves the gate ran.
            XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").contains("ls-files"))
            XCTAssertFalse(calls.contains("submodule")); XCTAssertFalse(calls.contains("diff")); XCTAssertFalse(calls.contains("status"))
        }
    }
    func testLocalFilteredGitRejectsPre231EvenWithoutConfiguredFilters() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let (bin, log) = try countingGit(directory)
        let wrapper = bin.appendingPathComponent("git")
        let rejected = bin.appendingPathComponent("rejected-config-env")
        let converted = bin.appendingPathComponent("conversion-ran")
        let fsmonitor = bin.appendingPathComponent("fsmonitor-ran")
        _ = try run(["config", "core.fsmonitor", "touch " + (try ChangesetCommands.quote(fsmonitor.path))], directory: directory)
        // Model old Git: it ignores config environment exports but rejects
        // --config-env before dispatch. No conversion may reach real Git.
        let script = """
        #!/bin/sh
        for arg do
          case "$arg" in --config-env=*) touch \(try ChangesetCommands.quote(rejected.path)); exit 129;; esac
        done
        for arg do
          case "$arg" in ls-files) touch \(try ChangesetCommands.quote(fsmonitor.path));; esac
          case "$arg" in status|diff) touch \(try ChangesetCommands.quote(converted.path));; esac
        done
        unset GIT_CONFIG_COUNT
        exec /usr/bin/git "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        let marker = directory.appendingPathComponent(".git/scan-marker")
        for configured in [false, true] {
            if configured { try installScanFilter(directory, marker: marker, name: "a=b=c") }
            for op in ["status", "numstat", "diff"] {
                try? FileManager.default.removeItem(at: rejected)
                let r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
                let (out, _) = try counted(r, directory: directory, bin: bin, log: log)
                XCTAssertNotEqual(out.exitCode, 0, op); XCTAssertFalse(out.complete, op)
                XCTAssertTrue(FileManager.default.fileExists(atPath: rejected.path), op)
                XCTAssertFalse(FileManager.default.fileExists(atPath: converted.path), op)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fsmonitor.path), op)
                XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), op)
            }
        }
    }
    func testLocalStreamingIndexGateRequiresTrailerAfterGrep() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let (bin, log) = try countingGit(directory)
        // Simulate a failed/truncated prefilter, draining its input but losing
        // the trailer. The final awk must fail even without shell pipefail.
        let grep = bin.appendingPathComponent("grep")
        try Data("#!/bin/sh\ncat > /dev/null\nexit 1\n".utf8).write(to: grep)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: grep.path)
        for op in ["status", "diff", "numstat"] {
            let r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
            let (out, calls) = try counted(r, directory: directory, bin: bin, log: log)
            XCTAssertEqual(out.exitCode, 2, op); XCTAssertFalse(out.complete, op)
            XCTAssertFalse(calls.contains("submodule")); XCTAssertFalse(calls.contains("diff")); XCTAssertFalse(calls.contains("status"))
        }
    }
    func testLocalBatchesEqualSinglesWithRawNamesRenamesAndSubmoduleFilters() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try scratch(); defer { try? FileManager.default.removeItem(at: source) }
        try Data("child\n".utf8).write(to: source.appendingPathComponent("f"))
        _ = try run(["add", "."], directory: source); _ = try run(["commit", "-m", "child"], directory: source)
        XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, "sub"], directory: directory).0, 0)
        for name in ["a", "b", "line\nname\n"] { try Data("same\n".utf8).write(to: directory.appendingPathComponent(name)) }
        let rawSupported = try run(["p=$(printf 'raw\\377\\n.' ); p=${p%.}; printf 'same\\n' > \"$p\""], directory: directory, shell: true).0 == 0
        if !rawSupported { try Data("same\n".utf8).write(to: directory.appendingPathComponent("raw")) }
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path, withDestinationPath: "a\n")
        _ = try run(["add", "--all"], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        for (old, new) in [("a", "c"), ("b", "d")] { try FileManager.default.moveItem(at: directory.appendingPathComponent(old), to: directory.appendingPathComponent(new)) }
        _ = try run(["add", "--all"], directory: directory)
        try Data("changed\n".utf8).write(to: directory.appendingPathComponent("line\nname\n"))
        if rawSupported {
            _ = try run(["p=$(printf 'raw\\377\\n.'); p=${p%.}; printf 'changed\\n' > \"$p\"; u=$(printf 'u\\377.'); u=${u%.}; printf 'new\\n' > \"$u\""], directory: directory, shell: true)
        } else {
            try Data("changed\n".utf8).write(to: directory.appendingPathComponent("raw"))
            try Data("new\n".utf8).write(to: directory.appendingPathComponent("u"))
        }
        try Data("new\n".utf8).write(to: directory.appendingPathComponent("untracked\n"))
        try Data("dirty\n".utf8).write(to: directory.appendingPathComponent("sub/f"))
        let marker = directory.appendingPathComponent(".git/filter-ran")
        let program = "echo ran >> " + (try ChangesetCommands.quote(marker.path)) + "; cat"
        for tree in [directory, directory.appendingPathComponent("sub")] {
            try Data("* filter=trap\n".utf8).write(to: tree.appendingPathComponent(".gitattributes"))
            for key in ["filter.trap.clean", "filter.trap.process"] { _ = try run(["config", key, program], directory: tree) }
            _ = try run(["config", "filter.trap.required", "true"], directory: tree)
        }
        let raw = rawSupported ? ReviewBytes(Data([114, 97, 119, 255, 10])) : ReviewBytes("raw")
        let paths = [ReviewBytes("c"), ReviewBytes("d"), raw, ReviewBytes("line\nname\n"), ReviewBytes("link"), ReviewBytes("sub")]
        let originals: [ReviewBytes?] = [ReviewBytes("b"), ReviewBytes("a"), nil, nil, nil, nil]
        func request(_ op: String) -> ReviewCommandRequest { ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path)) }
        var singles: [Data] = []
        for p in paths { var r = request("fingerprint"); r.path = p; let out = try execute(r, directory: directory); XCTAssertTrue(out.complete); singles.append(out.bytes) }
        var r = request("fingerprints"); r.paths = paths
        let (bin, log) = try countingGit(directory)
        let (out, calls) = try counted(r, directory: directory, bin: bin, log: log)
        XCTAssertTrue(out.complete)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(out.bytes, paths: paths).map(\.bytes), singles)
        XCTAssertEqual(calls.filter { $0 == "filter-scan" }.count, 1) // sub only, no root conversion
        XCTAssertFalse(calls.contains("submodule")) // child's index has no gitlinks
        var expected = Data()
        let untracked = [ReviewBytes("untracked\n"), rawSupported ? ReviewBytes(Data([117, 255])) : ReviewBytes("u")]
        for p in untracked { var s = request("untrackedNumstat"); s.path = p; let o = try execute(s, directory: directory); XCTAssertTrue(o.complete); expected.append(o.bytes) }
        r = request("untrackedNumstats"); r.paths = untracked
        let (stats, statsCalls) = try counted(r, directory: directory, bin: bin, log: log)
        XCTAssertTrue(stats.complete); XCTAssertEqual(stats.bytes, expected)
        XCTAssertEqual(statsCalls.filter { $0 == "submodule" }.count, 0)
        XCTAssertEqual(statsCalls.filter { $0 == "filter-scan" }.count, 2) // root + child, once each
        var expectedFiles: [ReviewDiffFile] = []
        for (i, p) in paths.enumerated() {
            var s = request("diff"); s.path = p; s.originalPath = originals[i]
            let o = try execute(s, directory: directory); XCTAssertTrue(o.complete)
            expectedFiles += ChangesetParsers.diff(o.bytes).files
        }
        r = request("diffs"); r.paths = paths; r.originalPaths = originals
        let patch = try execute(r, directory: directory); XCTAssertTrue(patch.complete)
        XCTAssertEqual(ChangesetParsers.diff(patch.bytes).files, expectedFiles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        r = request("fingerprints"); r.paths = [ReviewBytes("link/child")]
        XCTAssertFalse(try execute(r, directory: directory).complete)
        r.paths = [ReviewBytes("sub")]; r.maximumBytes = 1
        XCTAssertTrue(try execute(r, directory: directory).capped)
    }
    func testNestedRepositoryScanRecursesAndDeduplicatesDirectoryRoots() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try scratch(); defer { try? FileManager.default.removeItem(at: source) }
        try Data("base\n".utf8).write(to: source.appendingPathComponent("f"))
        _ = try run(["add", "."], directory: source); _ = try run(["commit", "-m", "base"], directory: source)
        XCTAssertEqual(try run(["clone", source.path, "nested"], directory: directory).0, 0)
        let nested = directory.appendingPathComponent("nested")
        XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, "child"], directory: nested).0, 0)
        let marker = directory.appendingPathComponent(".git/nested-filter-ran")
        let child = nested.appendingPathComponent("child")
        try Data("* filter=child\n".utf8).write(to: child.appendingPathComponent(".gitattributes"))
        for key in ["filter.child.clean", "filter.child.process"] {
            _ = try run(["config", key, "echo ran >> " + (try ChangesetCommands.quote(marker.path)) + "; cat"], directory: child)
        }
        try Data("dirty\n".utf8).write(to: child.appendingPathComponent("f"))
        let (bin, log) = try countingGit(directory)
        var r = ReviewCommandRequest(operation: "fingerprints", directory: ReviewBytes(directory.path))
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("ordinary"), withIntermediateDirectories: true)
        for names in [["nested", "nested/child", "nested"], ["nested/child", "nested", "nested"], ["nested/ordinary", "nested/child"]] {
            r.paths = names.map(ReviewBytes.init)
            let (out, calls) = try counted(r, directory: directory, bin: bin, log: log)
            XCTAssertTrue(out.complete)
            XCTAssertEqual(calls.filter { $0 == "filter-scan" }.count, 3) // explicit roots dedup; recursive child keys may repeat
            XCTAssertEqual(calls.filter { $0 == "submodule" }.count, 0)
            XCTAssertEqual(try ChangesetCommands.decodeFingerprints(out.bytes, paths: r.paths!).count, names.count)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testLocalInvalidUTF8BatchPathFilesystem() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let created = try run(["p=$(printf 'raw\\377\\n.'); p=${p%.}; printf 'raw\\n' > \"$p\""], directory: directory, shell: true)
        guard created.0 == 0 else { throw XCTSkip("filesystem refuses non-UTF-8 names (APFS on macOS); rerun on a filesystem supporting raw byte names") }
        let path = ReviewBytes(Data([114, 97, 119, 255, 10]))
        var r = ReviewCommandRequest(operation: "fingerprint", directory: ReviewBytes(directory.path)); r.path = path
        let single = try execute(r, directory: directory); XCTAssertTrue(single.complete)
        r.operation = "fingerprints"; r.path = nil; r.paths = [path]
        let batch = try execute(r, directory: directory); XCTAssertTrue(batch.complete)
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(batch.bytes, paths: [path]).first?.bytes, single.bytes)
    }
    func testChangesetBatchedProbeBenchmark() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_CHANGESET_BENCH"] == "1" else { throw XCTSkip("set TESSERA_CHANGESET_BENCH=1") }
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try scratch(); defer { try? FileManager.default.removeItem(at: source) }
        try Data("child\n".utf8).write(to: source.appendingPathComponent("f"))
        _ = try run(["add", "."], directory: source); _ = try run(["commit", "-m", "child"], directory: source)
        for name in ["sub1", "sub2"] { XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, name], directory: directory).0, 0) }
        for i in 0..<200 { try Data("before\n".utf8).write(to: directory.appendingPathComponent("f\(i)")) }
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        for i in 0..<200 { try Data("after\n".utf8).write(to: directory.appendingPathComponent("f\(i)")) }
        for i in 0..<20 { try Data("untracked\n".utf8).write(to: directory.appendingPathComponent("u\(i)")) }
        let (bin, log) = try countingGit(directory)
        func command(_ op: String, path: ReviewBytes? = nil, paths: [ReviewBytes]? = nil) -> ReviewCommandRequest {
            var r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path)); r.path = path; r.paths = paths; return r
        }
        let tracked = (0..<200).map { ReviewBytes("f\($0)") }, untracked = (0..<20).map { ReviewBytes("u\($0)") }
        func measure(_ batched: Bool) throws -> (Double, Int) {
            let start = Date(); var count = 0
            func executeProbe(_ r: ReviewCommandRequest) throws {
                let (o, calls) = try counted(r, directory: directory, bin: bin, log: log, legacy: !batched)
                XCTAssertTrue(o.complete); count += calls.count
            }
            for op in ["locate", "status", "numstat"] { try executeProbe(command(op)) }
            if batched {
                for (op, paths) in [("fingerprints", tracked + untracked), ("untrackedNumstats", untracked)] {
                    for i in stride(from: 0, to: paths.count, by: ChangesetCommands.maximumPaths) {
                        try executeProbe(command(op, paths: Array(paths[i..<min(i + ChangesetCommands.maximumPaths, paths.count)])))
                    }
                }
            } else {
                for p in tracked + untracked { try executeProbe(command("fingerprint", path: p)) }
                for p in untracked { try executeProbe(command("untrackedNumstat", path: p)) }
            }
            return (Date().timeIntervalSince(start), count)
        }
        let old = try measure(false), new = try measure(true)
        print("CHANGESET_BENCH legacy_single_ops seconds=\(old.0) git_processes=\(old.1)")
        print("CHANGESET_BENCH batched_scan_once seconds=\(new.0) git_processes=\(new.1)")
        XCTAssertLessThan(new.1, old.1)
    }
    private func checked(_ request: ReviewCommandRequest, directory: URL, bin: URL? = nil) throws -> ReviewCheckedDiff {
        let command = try ChangesetCommands.build(request)
        let shell = try bin.map { "export PATH=" + (try ChangesetCommands.quote($0.path + ":/usr/bin:/bin")) + "; " } ?? ""
        let result = try run([shell + command.shell], directory: directory, shell: true)
        XCTAssertEqual(result.0, 0)
        return try ChangesetCommands.decodeCheckedDiff(result.1, request: request)
    }
    private func snapshot(_ directory: URL, path: ReviewBytes) throws -> (String?, ChangesetStatus, Data) {
        var r = ReviewCommandRequest(operation: "locate", directory: ReviewBytes(directory.path))
        let head = try ChangesetParsers.repository(execute(r, directory: directory).bytes).head
        r.operation = "status"
        let status = ChangesetParsers.status(try execute(r, directory: directory).bytes)
        r.operation = "fingerprint"; r.path = path
        return (head, status, try execute(r, directory: directory).bytes)
    }
    func testCheckedLocalEvidenceModesIndexDeletionRenameSymlinkAndRawNames() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        // Git infers renames from contents, not `git mv`. Keep the deleted
        // blob distinct so it cannot be paired with the rename destination.
        for name in ["file", "old", "mode", "deleted", "line\nname\n"] {
            try Data((name == "deleted" ? "deleted contents\n" : "old\n").utf8).write(to: directory.appendingPathComponent(name))
        }
        let raw = ReviewBytes(Data([114, 97, 119, 255, 10]))
        let rawResult = try run(["p=$(printf 'raw\\377\\n.'); p=${p%.}; printf 'old\\n' > \"$p\""], directory: directory, shell: true)
        let rawSupported = rawResult.0 == 0
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path, withDestinationPath: "old")
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data("staged\n".utf8).write(to: directory.appendingPathComponent("file"))
        _ = try run(["add", "file"], directory: directory) // index-only change vs HEAD
        _ = try run(["mv", "old", "renamed"], directory: directory)
        _ = try run(["rm", "deleted"], directory: directory)
        try Data("untracked recreation\n".utf8).write(to: directory.appendingPathComponent("deleted"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.appendingPathComponent("mode").path)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("link"))
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path, withDestinationPath: "renamed\n")
        _ = try run(["p=$(printf 'raw\\377\\n.'); p=${p%.}; printf 'new\\n' > \"$p\""], directory: directory, shell: true)
        try Data("new\n".utf8).write(to: directory.appendingPathComponent("line\nname\n"))
        let paths = [ReviewBytes("file"), ReviewBytes("renamed"), ReviewBytes("deleted"), ReviewBytes("mode"), ReviewBytes("link"), ReviewBytes("line\nname\n")] + (rawSupported ? [raw] : [])
        for path in paths {
            var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = path
            if path.text == "renamed" { r.originalPath = ReviewBytes("old") }
            let (head, status, expected) = try snapshot(directory, path: path)
            var original: Data?
            if let old = r.originalPath {
                XCTAssertEqual(status.entries.first { $0.kind == "2" && $0.path == path }?.originalPath, old)
                var fp = ReviewCommandRequest(operation: "fingerprint", directory: r.directory); fp.path = old
                original = try execute(fp, directory: directory).bytes
            }
            let plain = try execute(r, directory: directory)
            r.checked = true
            let page = try checked(r, directory: directory)
            XCTAssertEqual(page.before, expected); XCTAssertEqual(page.after, expected)
            XCTAssertEqual(page.originalBefore, original); XCTAssertEqual(page.originalAfter, original)
            XCTAssertEqual(page.patch, plain.bytes); XCTAssertFalse(page.patchCapped)
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: r, acceptedHead: head, acceptedStatus: status, expected: expected, originalExpected: original), .unverifiable)
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: r, acceptedHead: head, acceptedStatus: status, expected: expected, originalExpected: original, stableInterpretation: true), .accepted, path.preview)
            if r.originalPath != nil {
                var missingSource = r; missingSource.originalPath = nil
                XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: missingSource, acceptedHead: head,
                    acceptedStatus: status, expected: expected, stableInterpretation: true), .unverifiable)
            }
            var moved = page; moved.headAfter = String(repeating: "f", count: 40)
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(moved, request: r, acceptedHead: head, acceptedStatus: status, expected: expected, originalExpected: original, stableInterpretation: true), .changed)
        }
        // A staged deletion is also verifiable when the worktree file stays
        // absent, rather than being recreated as in the case above.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("deleted"))
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
        r.path = ReviewBytes("deleted"); r.checked = true
        let (head, status, expected) = try snapshot(directory, path: r.path!)
        XCTAssertEqual(expected, Data("TESSERA_FP_V2\nmissing\nmissing-or-nonregular\n".utf8))
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(try checked(r, directory: directory), request: r,
            acceptedHead: head, acceptedStatus: status, expected: expected, stableInterpretation: true), .accepted)
    }
    func testCheckedUntrackedComparisonAndByteOffsets() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("f")
        try Data("old\n".utf8).write(to: url); _ = try run(["add", "."], directory: directory)
        _ = try run(["commit", "-m", "base"], directory: directory)
        let base = String(decoding: try run(["rev-parse", "HEAD"], directory: directory).1, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try Data("new\n".utf8).write(to: url); _ = try run(["commit", "-am", "tip"], directory: directory)
        let tip = String(decoding: try run(["rev-parse", "HEAD"], directory: directory).1, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = ReviewBytes("f")
        r.base = base; r.revision = tip
        let full = try execute(r, directory: directory).bytes
        try Data("unrelated worktree\n".utf8).write(to: url)
        r.checked = true
        var page = try checked(r, directory: directory)
        XCTAssertNil(page.head); XCTAssertNil(page.headAfter); XCTAssertEqual(page.patch, full)
        XCTAssertTrue(page.before.isEmpty); XCTAssertTrue(page.after.isEmpty)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: r, acceptedHead: nil, acceptedStatus: ChangesetStatus(), expected: Data(), stableInterpretation: true), .accepted)
        r.base = "main"; XCTAssertThrowsError(try ChangesetCommands.build(r)); r.base = base
        for check in [false, true] {
            r.checked = check; r.maximumBytes = 7
            for offset in stride(from: 0, through: full.count+1, by: 7) {
                r.offset = offset; page = try checked(r, directory: directory)
                XCTAssertEqual(page.patch, Data(full.dropFirst(offset).prefix(7)))
                XCTAssertEqual(page.patchCapped, full.count > offset+7)
            }
        }
        try Data("untracked\n".utf8).write(to: directory.appendingPathComponent("u\n"))
        r = ReviewCommandRequest(operation: "untrackedDiff", directory: r.directory); r.path = ReviewBytes("u\n"); r.checked = true
        let (head, status, fp) = try snapshot(directory, path: r.path!)
        page = try checked(r, directory: directory)
        XCTAssertEqual(page.before, fp); XCTAssertEqual(page.after, fp)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: r, acceptedHead: head, acceptedStatus: status, expected: fp, stableInterpretation: true), .accepted)
        r.maximumBytes = 1
        page = try checked(r, directory: directory)
        XCTAssertTrue(page.patchCapped); XCTAssertEqual(page.patch.count, 1)
        XCTAssertEqual(page.before, fp); XCTAssertEqual(page.after, fp) // evidence not byte-capped
        let command = try ChangesetCommands.build(r)
        let wire = try run([command.shell], directory: directory, shell: true).1
        XCTAssertThrowsError(try ChangesetCommands.decodeCheckedDiff(Data(wire.dropLast()), request: r))
        XCTAssertThrowsError(try ChangesetCommands.decodeCheckedDiff(wire + Data([10]), request: r))
        r.offset = -1; XCTAssertThrowsError(try ChangesetCommands.build(r))
    }
    func testCheckedMidCommandRewriteAndHeadMovementAreDetected() throws {
        for moveHead in [false, true] {
            let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
            try Data("old\n".utf8).write(to: directory.appendingPathComponent("f"))
            _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
            try Data("new\n".utf8).write(to: directory.appendingPathComponent("f"))
            let path = ReviewBytes("f"), (head, status, fp) = try snapshot(directory, path: path)
            let bin = directory.appendingPathComponent(".git/wrapper")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let mutation = moveHead ? "/usr/bin/git -C \(try ChangesetCommands.quote(directory.path)) -c core.hooksPath=/dev/null commit --allow-empty -m moved >/dev/null" : "printf 'raced\\n' > \(try ChangesetCommands.quote(directory.appendingPathComponent("f").path))"
            let wrapper = "#!/bin/sh\nfor a do if [ \"$a\" = diff ]; then \(mutation); break; fi; done\nexec /usr/bin/git \"$@\"\n"
            try Data(wrapper.utf8).write(to: bin.appendingPathComponent("git"))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.appendingPathComponent("git").path)
            var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = path; r.checked = true
            let page = try checked(r, directory: directory, bin: bin)
            if moveHead { XCTAssertNotEqual(page.head, page.headAfter) } else { XCTAssertNotEqual(page.before, page.after) }
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(page, request: r, acceptedHead: head, acceptedStatus: status, expected: fp, stableInterpretation: true), .changed)
        }
    }
    private func largePagedPatch(hunks: Int = 400, lines: Int = 50) -> Data {
        var patch = "diff --git a/f b/f\n--- a/f\n+++ b/f\n"
        for h in 0..<hunks {
            let start = h*(lines+10)+1
            patch += "@@ -\(start),\(lines) +\(start),\(lines) @@ function\n"
            for i in 0..<lines { patch += "-old \(h) \(i)\n" }
            for i in 0..<lines { patch += "+new \(h) \(i)\n" }
        }
        return Data(patch.utf8)
    }
    private func pagedHunks(_ patch: Data, cap: Int, randomWindows: Bool = false) throws -> [ReviewHunk] {
        var offset = 0, index = 0, metadata: ReviewDiffFile?, hunks: [ReviewHunk] = [], continuation: ReviewHunkContinuation?
        var seed: UInt64 = 12345
        while offset < patch.count {
            seed = seed &* 6364136223846793005 &+ 1
            let window = cap + (randomWindows ? Int(seed >> 32) % 1024 : 0)
            var bytes = Data(patch.dropFirst(offset).prefix(window)); let end = offset+bytes.count
            let tail = Data(patch.dropFirst(end))
            let following = tail.range(of: Data("\n@@ ".utf8)).map { end+$0.lowerBound+1 }
            let atEnd = tail.starts(with: Data("@@ ".utf8)) ? end : following
            var page = try ChangesetParsers.diffPage(bytes, capped: end < patch.count, offset: offset, file: metadata,
                firstHunkIndex: index, nextHunkOffset: atEnd, lookaheadComplete: true, continuation: continuation)
            if page.requiresLargerWindow {
                bytes = Data(patch.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
                page = try ChangesetParsers.diffPage(bytes, capped: offset+bytes.count < patch.count, offset: offset,
                    file: metadata, firstHunkIndex: index, continuation: continuation)
            }
            XCTAssertNil(page.failure)
            XCTAssertFalse(page.requiresLargerWindow); XCTAssertFalse(page.incompleteHunk)
            if page.continuesHunk {
                XCTAssertEqual(hunks.last?.id, page.file.hunks.first?.id)
                hunks[hunks.count-1].lines += page.file.hunks[0].lines
                hunks += page.file.hunks.dropFirst()
            } else { hunks += page.file.hunks }
            index = page.nextHunkIndex; continuation = page.continuation
            metadata = page.file; metadata?.hunks = []
            guard let next = page.nextOffset else { break }
            XCTAssertGreaterThan(next, offset); guard next > offset else { break }; offset = next
        }
        return hunks
    }
    func testFortyThousandLinePagingMatchesUncappedIncludingIDs() throws {
        let patch = largePagedPatch()
        let full = try ChangesetParsers.diffPage(patch, maximumLines: Int.max)
        XCTAssertTrue(full.file.complete); XCTAssertEqual(full.file.hunks.count, 400)
        XCTAssertEqual(full.file.hunks.flatMap(\.lines).count, 40_000)
        for cap in [2048, 8192, 65_536, 98_304] {
            let paged = try pagedHunks(patch, cap: cap)
            XCTAssertEqual(paged, full.file.hunks)
            assertIndependentDiff(paged, patch: patch)
            let ids = paged.flatMap { $0.lines.map(\.id) }
            XCTAssertEqual(Set(ids).count, ids.count)
        }
        // Sweep every split around small hunks, headers, CRLF and no-newline markers.
        let small = Data("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\r\n+b\r\n\\ No newline at end of file\n@@ -10 +10 @@\n-c\n+d\n".utf8)
        let expected = try ChangesetParsers.diffPage(small).file.hunks
        var splits = 0
        for cap in 32...small.count {
            let paged = try pagedHunks(small, cap: cap)
            XCTAssertEqual(paged, expected); assertIndependentDiff(paged, patch: small); splits += 1
        }
        XCTAssertGreaterThan(splits, 50)
    }
    func testSingleHunkAndMixedHugeHunksResumeWithoutOmissions() throws {
        let header = "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n"
        let added = "@@ -0,0 +1,40000 @@\n" + (0..<40_000).map { "+line \($0)\r\n" }.joined()
        let patch = Data((header+added).utf8)
        let full = try ChangesetParsers.diffPage(patch, maximumLines: Int.max)
        XCTAssertEqual(full.file.hunks[0].lines.count, 40_000)
        for cap in [2048, 98_304] {
            let paged = try pagedHunks(patch, cap: cap)
            XCTAssertEqual(paged, full.file.hunks); assertIndependentDiff(paged, patch: patch)
        }
        for patch in [largePagedPatch(hunks: 2, lines: 600),
            Data(("diff --git a/f b/f\nrename from old\nrename to f\n--- a/old\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n" +
                  "@@ -10,600 +10,600 @@\n" + String(repeating: "-a\n", count: 600) + String(repeating: "+b\n", count: 600) +
                  "@@ -2000 +2000 @@\n-c\n+d\n").utf8)] {
            XCTAssertEqual(try pagedHunks(patch, cap: 1024), try ChangesetParsers.diffPage(patch, maximumLines: Int.max).file.hunks)
        }
        var metadata = full.file; metadata.hunks = []
        XCTAssertEqual(try ChangesetParsers.diffPage(Data("+not a boundary\n".utf8), offset: 20, file: metadata).failure, .malformedOutput)
        let hugeLine = Data((header+"@@ -0,0 +1 @@\n+"+String(repeating: "x", count: 4096)+"\n").utf8)
        let first = try ChangesetParsers.diffPage(Data(hugeLine.prefix(1024)), capped: true)
        XCTAssertNotNil(first.nextOffset)
        let offset = try XCTUnwrap(first.nextOffset)
        let blocked = try ChangesetParsers.diffPage(Data(hugeLine.dropFirst(offset).prefix(1024)), capped: true,
            offset: offset, file: metadata, continuation: first.continuation)
        XCTAssertTrue(blocked.requiresLargerWindow); XCTAssertEqual(blocked.nextOffset, offset)
        let binary = Data("diff --git a/f b/f\nnew file mode 100644\nBinary files /dev/null and b/f differ\n".utf8)
        let page = try ChangesetParsers.diffPage(binary)
        XCTAssertTrue(page.file.binary); XCTAssertTrue(page.file.complete); XCTAssertNil(page.nextOffset)
        XCTAssertEqual(try ChangesetParsers.diffPage(binary+binary).failure, .malformedOutput)
        let modeOnly = Data("diff --git a/f b/f\nold mode 100644\nnew mode 100755\n".utf8)
        XCTAssertEqual(try ChangesetParsers.diffPage(modeOnly+modeOnly).failure, .malformedOutput)

    }
    func testRandomWindowsPreserveRawLinesMarkersAndHunkBoundaries() throws {
        var seed: UInt64 = 0x4242
        func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1; return Int(seed >> 32) % n }
        for _ in 0..<30 {
            var patch = Data("diff --git a/f b/f\n--- a/f\n+++ b/f\n".utf8)
            for h in 0..<(1+random(6)) {
                let count = 1+random(100)
                patch.append(Data("@@ -\(h*1000+1),\(count) +\(h*1000+1),\(count) @@ fn\n".utf8))
                for prefix in ["-", "+"] {
                    for i in 0..<count {
                        patch.append(Data((prefix+"\(i)"+String(repeating: "x", count: random(24))).utf8))
                        patch.append(contentsOf: [255, 13, 10])
                        if i == count-1 { patch.append(Data("\\ No newline at end of file\n".utf8)) }
                    }
                }
            }
            XCTAssertEqual(try pagedHunks(patch, cap: 128+random(1024), randomWindows: true),
                try ChangesetParsers.diffPage(patch, maximumLines: Int.max).file.hunks)
        }
        let markerBoundary = Data("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-old\r\n\\ No newline at end of file\n+new\r\n\\ No newline at end of file\n".utf8)
        for cap in 32...markerBoundary.count {
            XCTAssertEqual(try pagedHunks(markerBoundary, cap: cap), try ChangesetParsers.diffPage(markerBoundary).file.hunks)
        }
    }
    func testInterpretationChangesTrackOnlyAttributeSignaturesAndStatus() {
        let empty = ChangesetStatus()
        func fp(_ paths: [(String, String)]) -> ReviewFingerprint {
            ReviewFingerprint(scope: "s", metadata: "m", files: paths.map { ReviewFileFingerprint(path: ReviewBytes($0.0), signature: $0.1) })
        }
        let old = fp([("f", "1"), ("nested/.gitattributes", "a")])
        func changed(_ next: ReviewFingerprint, _ status: ChangesetStatus = ChangesetStatus()) -> Bool {
            ChangesetCommands.interpretationChanged(from: old, to: next, previousStatus: empty, currentStatus: status)
        }
        XCTAssertFalse(changed(fp([("nested/.gitattributes", "a"), ("f", "2")])))
        XCTAssertTrue(changed(fp([("nested/.gitattributes", "b")])))
        XCTAssertTrue(changed(fp([])))
        XCTAssertTrue(changed(fp([(".gitattributes", "a"), ("nested/.gitattributes", "a")])))
        XCTAssertFalse(changed(fp([("nested/.gitattributes", "a"), (".gitattributes-other", "a")])))
        XCTAssertTrue(changed(old, ChangesetParsers.status(Data("? nested/.gitattributes\0".utf8))))
        XCTAssertFalse(changed(old, ChangesetParsers.status(Data("? f\0".utf8))))
        XCTAssertTrue(ChangesetCommands.interpretationChanged(from: nil, to: old, previousStatus: nil, currentStatus: empty))
        var partial = old; partial.complete = false
        XCTAssertTrue(changed(partial))
        let raw = ReviewBytes(Data([255, 47])+Data(".gitattributes".utf8))
        var rawOld = old; rawOld.files.append(ReviewFileFingerprint(path: raw, signature: "a"))
        XCTAssertTrue(changed(rawOld))
        let renamed = ChangesetParsers.status(Data(("2 R. N... 100644 100644 100644 "+String(repeating: "a", count: 40)+" "+String(repeating: "a", count: 40)+" R100 ordinary\0nested/.gitattributes\0").utf8))
        XCTAssertTrue(changed(old, renamed))
    }
    func testChangesetPageParseBenchmark() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_CHANGESET_BENCH"] == "1" else { throw XCTSkip("set TESSERA_CHANGESET_BENCH=1; run debug and -c release") }
        let patch = Data(("diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,40000 @@\n" + (0..<40_000).map { "+line \($0)\n" }.joined()).utf8), count = 10
        var first = 0.0, full = 0.0
        for _ in 0..<count {
            var time = Date.timeIntervalSinceReferenceDate
            _ = try ChangesetParsers.diffPage(Data(patch.prefix(98_304)), capped: true)
            first += Date.timeIntervalSinceReferenceDate-time
            time = Date.timeIntervalSinceReferenceDate
            _ = try ChangesetParsers.diffPage(patch, maximumLines: Int.max)
            full += Date.timeIntervalSinceReferenceDate-time
        }
        print("CHANGESET_PAGE_BENCH bytes=\(patch.count) lines=40000 samples=\(count) page1_ms=\(first*1000/Double(count)) whole_ms=\(full*1000/Double(count))")
    }

    func testLocalPagedCommandLookaheadAndHunkRestart() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("f")
        let old = String(repeating: "old\n", count: 600) + String(repeating: "same\n", count: 20) + String(repeating: "old\n", count: 600)
        let new = String(repeating: "new\n", count: 600) + String(repeating: "same\n", count: 20) + String(repeating: "new\n", count: 600)
        try Data(old.utf8).write(to: url); _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data(new.utf8).write(to: url)
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = ReviewBytes("f")
        let full = try execute(r, directory: directory).bytes
        let first = try XCTUnwrap(full.range(of: Data("@@ ".utf8))).lowerBound
        let second = try XCTUnwrap(full.range(of: Data("\n@@ ".utf8), in: first..<full.count)).lowerBound+1
        for check in [false, true] {
            r.checked = check; r.offset = 0; r.maximumBytes = 512
            let output = try checked(r, directory: directory)
            XCTAssertEqual(output.patch, Data(full.prefix(512))); XCTAssertEqual(output.nextHunkOffset, second)
            var offset = 0, index = 0, metadata: ReviewDiffFile?, token: ReviewHunkContinuation?, assembled: [ReviewHunk] = []
            while offset < full.count {
                r.offset = offset
                let page = try ChangesetParsers.diffPage(checked(r, directory: directory), file: metadata,
                    firstHunkIndex: index, continuation: token)
                XCTAssertFalse(page.incompleteHunk); XCTAssertFalse(page.requiresLargerWindow)
                if page.continuesHunk {
                    assembled[assembled.count-1].lines += page.file.hunks[0].lines
                    assembled += page.file.hunks.dropFirst()
                } else { assembled += page.file.hunks }
                token = page.continuation; index = page.nextHunkIndex; metadata = page.file; metadata?.hunks = []
                guard let next = page.nextOffset else { break }
                XCTAssertGreaterThan(next, offset); offset = next
            }
            XCTAssertEqual(assembled, try ChangesetParsers.diffPage(full, maximumLines: Int.max).file.hunks)
        }
    }

    func testLocalFortyThousandLineAddsCheckedAndResumed() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("base\n".utf8).write(to: directory.appendingPathComponent("base"))
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        let content = Data((0..<40_000).map { "line \($0)\n" }.joined().utf8)
        for tracked in [true, false] {
            let path = ReviewBytes(tracked ? "added" : "untracked")
            try content.write(to: directory.appendingPathComponent(path.text))
            if tracked { _ = try run(["add", path.text], directory: directory) }
            var r = ReviewCommandRequest(operation: tracked ? "diff" : "untrackedDiff", directory: ReviewBytes(directory.path))
            r.path = path; r.checked = true; r.maximumBytes = 98_304
            let (head, status, expected) = try snapshot(directory, path: path)
            let full = try run(tracked ? ["diff", "HEAD", "--", path.text] : ["diff", "--no-index", "--", "/dev/null", path.text], directory: directory).1
            let whole = try ChangesetParsers.diffPage(full, maximumLines: Int.max)
            XCTAssertEqual(whole.file.hunks.first?.lines.count, 40_000)
            XCTAssertEqual(try pagedHunks(full, cap: 98_304), whole.file.hunks)
            // Execute the first and second actual checked byte windows, then
            // verify their bytes and evidence against the full local patch.
            let firstOutput = try checked(r, directory: directory)
            XCTAssertEqual(firstOutput.patch, Data(full.prefix(98_304)))
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(firstOutput, request: r, acceptedHead: head,
                acceptedStatus: status, expected: expected, stableInterpretation: true), .accepted)
            let first = try ChangesetParsers.diffPage(firstOutput)
            XCTAssertNotNil(first.continuation); XCTAssertFalse(first.incompleteHunk)
            r.offset = try XCTUnwrap(first.nextOffset)
            var metadata = first.file; metadata.hunks = []
            let secondOutput = try checked(r, directory: directory)
            XCTAssertEqual(secondOutput.patch, Data(full.dropFirst(r.offset!).prefix(98_304)))
            let second = try ChangesetParsers.diffPage(secondOutput, file: metadata,
                firstHunkIndex: first.nextHunkIndex, continuation: first.continuation)
            XCTAssertTrue(second.continuesHunk)
            XCTAssertEqual(second.file.hunks[0].lines[0].newLine, first.file.hunks[0].lines.last!.newLine!+1)
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(secondOutput, request: r, acceptedHead: head,
                acceptedStatus: status, expected: expected, stableInterpretation: true), .accepted)
        }
    }
    func testCheckedUntrackedModesAndMissingDirectoryEvidence() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let path = ReviewBytes("f"), url = directory.appendingPathComponent("f")
        try Data("same".utf8).write(to: url)
        let (head, status, fp) = try snapshot(directory, path: path)
        var initial = ReviewCommandRequest(operation: "untrackedDiff", directory: ReviewBytes(directory.path)); initial.path = path; initial.checked = true
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(try checked(initial, directory: directory), request: initial,
            acceptedHead: head, acceptedStatus: status, expected: fp, stableInterpretation: true), .accepted)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        var r = ReviewCommandRequest(operation: "untrackedDiff", directory: ReviewBytes(directory.path)); r.path = path; r.checked = true
        var output = try checked(r, directory: directory)
        XCTAssertNotEqual(output.before, fp); XCTAssertNotEqual(output.after, fp)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(output, request: r, acceptedHead: head, acceptedStatus: status, expected: fp, stableInterpretation: true), .changed)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "same")
        output = try checked(r, directory: directory)
        XCTAssertNotEqual(output.before, fp) // identical blob bytes, distinct type/mode
        let (linkHead, linkStatus, linkFP) = try snapshot(directory, path: path)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(output, request: r, acceptedHead: linkHead,
            acceptedStatus: linkStatus, expected: linkFP, stableInterpretation: true), .accepted)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(output, request: r, acceptedHead: head, acceptedStatus: status, expected: fp, stableInterpretation: true), .changed)
        // Even a bounded directory digest cannot substitute for a missing accepted fingerprint.
        let nested = try scratch(); defer { try? FileManager.default.removeItem(at: nested) }
        try Data("base".utf8).write(to: nested.appendingPathComponent("base"))
        _ = try run(["add", "."], directory: nested); _ = try run(["commit", "-m", "base"], directory: nested)
        for i in 0..<100 {
            try Data().write(to: nested.appendingPathComponent("u\(i)-" + String(repeating: "x", count: 100)))
        }
        // Use a nested repository under this root without staging/conversion.
        let child = directory.appendingPathComponent("nested")
        try FileManager.default.copyItem(at: nested, to: child)
        r.operation = "diff"; r.path = ReviewBytes("nested"); r.maximumBytes = 1
        // Parent needs HEAD for the tracked diff, while nested status is huge.
        try Data("parent".utf8).write(to: directory.appendingPathComponent("parent"))
        _ = try run(["add", "parent"], directory: directory); _ = try run(["commit", "-m", "parent"], directory: directory)
        let command = try ChangesetCommands.build(r)
        let result = try run([command.shell], directory: directory, shell: true)
        let checkedChild = try ChangesetCommands.decodeCheckedDiff(result.1, request: r)
        XCTAssertLessThan(checkedChild.before.count, 256)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(checkedChild, request: r, acceptedHead: nil,
            acceptedStatus: ChangesetStatus(), expected: Data(), stableInterpretation: true), .unverifiable)
    }

}

extension ChangesetTests {
    private func seedScanRepo(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertEqual(try run(["init", "-b", "main"], directory: directory).0, 0)
        _ = try run(["config", "user.name", "Fixture"], directory: directory)
        _ = try run(["config", "user.email", "fixture@example.invalid"], directory: directory)
        try Data("base\n".utf8).write(to: directory.appendingPathComponent("f"))
        _ = try run(["add", "f"], directory: directory)
        XCTAssertEqual(try run(["commit", "-m", "base"], directory: directory).0, 0)
    }
    private func installScanFilter(_ directory: URL, marker: URL, name: String = "trap", config: URL? = nil) throws {
        let program = "printf ran >> " + (try ChangesetCommands.quote(marker.path)) + "; cat"
        for (suffix, value) in [("clean", program), ("process", program), ("required", "true")] {
            var args = ["config"]
            if let config { args += ["--file", config.path] }
            args += ["filter.\(name).\(suffix)", value]
            XCTAssertEqual(try run(args, directory: directory).0, 0)
        }
        try Data(("* filter=" + name + "\n").utf8).write(to: directory.appendingPathComponent(".gitattributes"))
        try Data("edit\n".utf8).write(to: directory.appendingPathComponent("f"))
    }
    /// Exercise every content-converting route, including evidence in paged diffs.
    private func assertScanRoutes(_ directory: URL, marker: URL, directoryPath: String = ".", requireComplete: Bool = true,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        try Data("untracked\n".utf8).write(to: directory.appendingPathComponent("u"))
        for op in ["status", "numstat", "diff", "diffs", "fingerprint", "fingerprints", "untrackedDiff", "untrackedNumstat", "untrackedNumstats", "content"] {
            var r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
            if ["diffs", "fingerprints", "untrackedNumstats"].contains(op) {
                r.paths = (op == "untrackedNumstats" ? ["u"] : ["f", directoryPath, directoryPath]).map(ReviewBytes.init)
            } else if ["fingerprint", "untrackedDiff", "untrackedNumstat", "content"].contains(op) {
                r.path = ReviewBytes(op == "fingerprint" ? directoryPath : (op == "content" ? "f" : "u"))
            }
            let output = try execute(r, directory: directory)
            if requireComplete { XCTAssertTrue(output.complete, op, file: file, line: line) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), op, file: file, line: line)
        }
        for op in ["diff", "untrackedDiff"] {
            for check in [false, true] {
                var r = ReviewCommandRequest(operation: op, directory: ReviewBytes(directory.path))
                r.path = ReviewBytes(op == "diff" ? directoryPath : "u"); r.checked = check; r.offset = 0
                let c = try ChangesetCommands.build(r)
                let wire = try run([c.shell], directory: directory, shell: true).1
                if requireComplete { XCTAssertNoThrow(try ChangesetCommands.decodeCheckedDiff(wire, request: r), file: file, line: line) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), op, file: file, line: line)
            }
        }
    }
    func testLocalScanUsesOriginalGitDirectoryWithRedirectedWorktree() throws {
        // t1: n's config/index are distinct even though its worktree is the parent.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let nested = directory.appendingPathComponent("n")
        try seedScanRepo(nested)
        let marker = directory.appendingPathComponent(".git/scan-marker")
        try installScanFilter(nested, marker: marker)
        // info/attributes belongs to the original gitdir, unlike .gitattributes.
        try Data("* filter=trap\n".utf8).write(to: nested.appendingPathComponent(".git/info/attributes"))
        _ = try run(["config", "core.worktree", "../.."], directory: nested)
        // Align the index stat cache with the redirected worktree's inode;
        // otherwise Git can declare it dirty without hashing/filtering bytes.
        XCTAssertEqual(try run(["-c", "filter.trap.clean=", "-c", "filter.trap.process=", "-c", "filter.trap.required=false",
                                "add", "--", ":(top)f"], directory: nested).0, 0)
        try Data("edit\n".utf8).write(to: directory.appendingPathComponent("f"))
        _ = try run(["config", "--unset", "filter.trap.process"], directory: nested)
        _ = try run(["status", "--porcelain=v2"], directory: nested)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: marker)
        try installScanFilter(nested, marker: marker)
        // Include root+n in the same scan to catch dedup against the wrong root.
        try assertScanRoutes(directory, marker: marker, directoryPath: "n/")
        try assertScanRoutes(nested, marker: marker)
    }
    func testLocalWholeIndexGateFindsGitlinksOutsideRequestedSubdirectory() throws {
        // t2: ls-files from n omits ../s unless its pathspec is top-anchored.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let nested = directory.appendingPathComponent("n"), child = directory.appendingPathComponent("s")
        try seedScanRepo(nested); try seedScanRepo(child)
        let oid = String(decoding: try run(["rev-parse", "HEAD"], directory: child).1, as: UTF8.self).trimmingCharacters(in: .newlines)
        _ = try run(["update-index", "--add", "--cacheinfo", "160000,\(oid),s"], directory: nested)
        _ = try run(["config", "core.worktree", "../.."], directory: nested)
        try Data("[submodule \"s\"]\n\tpath = s\n\turl = ./s\n".utf8).write(to: directory.appendingPathComponent(".gitmodules"))
        _ = try run(["config", "submodule.s.url", "./s"], directory: nested)
        let marker = directory.appendingPathComponent(".git/scan-marker")
        try installScanFilter(child, marker: marker, name: "a=b")
        var r = ReviewCommandRequest(operation: "status", directory: ReviewBytes(nested.path))
        // A positive control uses the clean helper; a process helper would need
        // the filter protocol rather than this marker-writing cat program.
        _ = try run(["config", "--unset", "filter.a=b.process"], directory: child)
        _ = try run(["status", "--porcelain=v2", "--ignore-submodules=none"], directory: nested)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: marker)
        try installScanFilter(child, marker: marker, name: "a=b")
        XCTAssertTrue(try execute(r, directory: directory).complete)
        for flag in ["GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS"] {
            let c = try ChangesetCommands.build(r)
            let wire = try run(["export \(flag)=1; " + c.shell], directory: directory, shell: true).1
            XCTAssertTrue(try ChangesetCommands.decodeOutput(wire, maximumBytes: c.maximumBytes).complete, flag)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), flag)
        }
        r.operation = "fingerprint"; r.directory = ReviewBytes(directory.path); r.path = ReviewBytes("n/")
        XCTAssertTrue(try execute(r, directory: directory).complete)
        r.operation = "fingerprints"; r.path = nil; r.paths = [ReviewBytes("n/"), ReviewBytes("n/")]
        XCTAssertTrue(try execute(r, directory: directory).complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testLocalFilterEqualsAndConfigScopesStayDisabled() throws {
        // tA/tB/tI: local, unconditional include, gitdir includeIf, onbranch includeIf.
        for scope in ["local", "include", "gitdir", "onbranch"] {
            let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
            try seedScanRepo(directory)
            let marker = directory.appendingPathComponent(".git/scan-marker")
            let config = scope == "local" ? nil : directory.appendingPathComponent(".git/included")
            try installScanFilter(directory, marker: marker, name: "a=b", config: config)
            if let config {
                // Config keys cannot contain LF, while scratch paths do. Match
                // the unique UUID prefix with a gitdir glob for that suffix.
                let unique = directory.lastPathComponent.components(separatedBy: "-'").first!
                let key = scope == "include" ? "include.path" : (scope == "gitdir" ? "includeIf.gitdir:**/\(unique)*/.git.path" : "includeIf.onbranch:main.path")
                XCTAssertEqual(try run(["config", key, config.path], directory: directory).0, 0)
            }
            var removeProcess = ["config"]
            if let config { removeProcess += ["--file", config.path] }
            removeProcess += ["--unset", "filter.a=b.process"]
            _ = try run(removeProcess, directory: directory)
            _ = try run(["status", "--porcelain=v2"], directory: directory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), scope)
            try FileManager.default.removeItem(at: marker)
            try installScanFilter(directory, marker: marker, name: "a=b", config: config)
            try assertScanRoutes(directory, marker: marker)
        }
    }
    func testLocalLinkedWorktreeConfigScan() throws {
        // tC: extensions.worktreeConfig is evaluated for the exact linked root.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let linked = directory.appendingPathComponent("linked")
        XCTAssertEqual(try run(["worktree", "add", "-b", "linked", linked.path], directory: directory).0, 0)
        _ = try run(["config", "extensions.worktreeConfig", "true"], directory: directory)
        let marker = directory.appendingPathComponent(".git/scan-marker")
        let config = directory.appendingPathComponent(".git/worktrees/linked/config.worktree")
        try installScanFilter(linked, marker: marker, name: "work=tree", config: config)
        try assertScanRoutes(linked, marker: marker)
    }
    func testLocalNestedSubmoduleScopesMissingGitlinkAndUnregisteredChild() throws {
        // tD/tE/tF/tG: recursive, raw names, removed gitlink, unregistered module.
        for mode in ["recursive", "removed", "unregistered"] {
            let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
            let source = try scratch(); defer { try? FileManager.default.removeItem(at: source) }
            try seedScanRepo(directory); try seedScanRepo(source)
            XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, "sub"], directory: directory).0, 0)
            let child = directory.appendingPathComponent("sub"), inner = child.appendingPathComponent("inner")
            XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, "inner"], directory: child).0, 0)
            _ = try run(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-am", "inner"], directory: child)
            _ = try run(["commit", "-am", "sub"], directory: directory)
            let marker = directory.appendingPathComponent(".git/scan-marker")
            for repo in [child, inner] { try installScanFilter(repo, marker: marker, name: "nested=filter") }
            if mode == "removed" { _ = try run(["update-index", "--force-remove", "sub"], directory: directory) }
            if mode == "unregistered" { _ = try run(["config", "--remove-section", "submodule.sub"], directory: directory) }
            for name in ["-dash", "line\nname", ":(glob)*", "*"] {
                try Data("raw\n".utf8).write(to: directory.appendingPathComponent(name))
                var r = ReviewCommandRequest(operation: "untrackedDiff", directory: ReviewBytes(directory.path)); r.path = ReviewBytes(name)
                XCTAssertTrue(try execute(r, directory: directory).complete)
            }
            try assertScanRoutes(directory, marker: marker, directoryPath: "sub")
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), mode)
        }
    }
    func testLocalSymlinkedSubmoduleFailsWithoutHelpers() throws {
        // tH: a gitlink's directory replaced by a symlink to another repository.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try scratch(); defer { try? FileManager.default.removeItem(at: source) }
        try seedScanRepo(directory); try seedScanRepo(source)
        XCTAssertEqual(try run(["-c", "protocol.file.allow=always", "submodule", "add", source.path, "sub"], directory: directory).0, 0)
        _ = try run(["commit", "-am", "sub"], directory: directory)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("sub"))
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("sub").path, withDestinationPath: source.path)
        let marker = directory.appendingPathComponent(".git/scan-marker")
        try installScanFilter(source, marker: marker)
        try assertScanRoutes(directory, marker: marker, directoryPath: "sub", requireComplete: false)
    }
    func testLocalDiffAndPagerHelpersStayDisabled() throws {
        // tJ: metadata/content and patch routes cannot call configured programs.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let marker = directory.appendingPathComponent(".git/scan-marker")
        let program = "touch " + (try ChangesetCommands.quote(marker.path)) + "; cat"
        for key in ["core.pager", "core.fsmonitor", "diff.trap.textconv", "diff.trap.command", "diff.external"] {
            _ = try run(["config", key, program], directory: directory)
        }
        _ = try run(["config", "pager.show", "true"], directory: directory)
        try Data("* diff=trap\n".utf8).write(to: directory.appendingPathComponent(".gitattributes"))
        try Data("dirty\n".utf8).write(to: directory.appendingPathComponent("f"))
        try assertScanRoutes(directory, marker: marker)
    }
    func testLocalContentRefusesCommitObjectsWithoutRunningGPG() throws {
        // tK: both gitlink and malformed blob-mode entries can resolve to commits.
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let marker = directory.appendingPathComponent(".git/scan-marker"), gpg = directory.appendingPathComponent(".git/gpg")
        try Data(("#!/bin/sh\ntouch " + (try ChangesetCommands.quote(marker.path)) + "\nexit 1\n").utf8).write(to: gpg)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gpg.path)
        _ = try run(["config", "gpg.program", gpg.path], directory: directory)
        _ = try run(["config", "log.showSignature", "true"], directory: directory)
        let tree = String(decoding: try run(["rev-parse", "HEAD^{tree}"], directory: directory).1, as: UTF8.self).trimmingCharacters(in: .newlines)
        let raw = "tree \(tree)\nauthor Fixture <fixture@example.invalid> 1 +0000\ncommitter Fixture <fixture@example.invalid> 1 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n fixture\n -----END PGP SIGNATURE-----\n\nsigned fixture\n"
        let oid = String(decoding: try run(["printf %s " + (try ChangesetCommands.quote(raw)) + " | git hash-object -t commit -w --stdin"], directory: directory, shell: true).1, as: UTF8.self).trimmingCharacters(in: .newlines)
        for (mode, path) in [("160000", "gitlink"), ("100644", "blobmode")] {
            XCTAssertEqual(try run(["update-index", "--add", "--cacheinfo", "\(mode),\(oid),\(path)"], directory: directory).0, 0)
        }
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path, withDestinationPath: "target\n")
        _ = try run(["add", "link"], directory: directory)
        XCTAssertEqual(try run(["commit", "-m", "entries"], directory: directory).0, 0)
        _ = try run(["show", "HEAD:gitlink"], directory: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: marker)
        for path in ["gitlink", "blobmode", "f", "link"] {
            var r = ReviewCommandRequest(operation: "content", directory: ReviewBytes(directory.path)); r.path = ReviewBytes(path); r.revision = "HEAD"
            let output = try execute(r, directory: directory)
            if ["gitlink", "blobmode"].contains(path) { XCTAssertNotEqual(output.exitCode, 0) }
            else { XCTAssertTrue(output.complete); XCTAssertEqual(output.bytes, Data((path == "f" ? "base\n" : "target\n").utf8)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), path)
        }
    }
    func testEveryGeneratedCommandFitsSSHSingleArgumentBudget() throws {
        XCTAssertEqual(ChangesetCommands.maximumCommandBytes, 120 * 1024)
        let long = ReviewBytes(String(repeating: "p", count: 4096))
        for op in ["locate", "worktrees", "status", "numstat", "diff", "untrackedDiff", "untrackedNumstat", "content", "branches", "defaultBranch", "mergeBase", "commitCount", "fingerprint", "fingerprints", "untrackedNumstats", "diffs"] {
            var r = ReviewCommandRequest(operation: op, directory: ReviewBytes("/" + String(repeating: "d", count: 4095)))
            if ["mergeBase", "commitCount"].contains(op) { r.base = "HEAD" }
            if ["fingerprints", "untrackedNumstats", "diffs"].contains(op) {
                r.paths = Array(repeating: long, count: 32)
                if op == "diffs" { r.originalPaths = r.paths?.map(Optional.some) }
                XCTAssertThrowsError(try ChangesetCommands.build(r), op)
                // Readers already bisect invalidArgument batches. Exercise that
                // contract to ensure no oversized command can reach SSH.
                var accepted = 0
                func split(_ paths: [ReviewBytes]) throws {
                    var batch = r; batch.paths = paths
                    if op == "diffs" { batch.originalPaths = paths.map(Optional.some) }
                    do {
                        let command = try ChangesetCommands.build(batch)
                        XCTAssertLessThanOrEqual(command.shell.utf8.count, 120 * 1024, op)
                        accepted += paths.count
                    } catch ChangesetError.invalidArgument where paths.count > 1 {
                        let mid = paths.count / 2
                        try split(Array(paths[..<mid])); try split(Array(paths[mid...]))
                    }
                }
                try split(r.paths!); XCTAssertEqual(accepted, 32)
            } else {
                r.path = long
                if op == "diff" { r.originalPath = long }
                XCTAssertLessThanOrEqual(try ChangesetCommands.build(r).shell.utf8.count, 120 * 1024, op)
                if ["diff", "untrackedDiff"].contains(op) {
                    for check in [false, true] {
                        r.checked = check; r.offset = 0
                        XCTAssertLessThanOrEqual(try ChangesetCommands.build(r).shell.utf8.count, 120 * 1024, op)
                    }
                }
                // Even metadata/ref arguments are covered by the final cap.
                if ["content", "mergeBase", "commitCount", "numstat", "diff"].contains(op) {
                    r.checked = nil; r.offset = nil; r.revision = String(repeating: "a", count: 130_000)
                    if op == "mergeBase" || op == "commitCount" { r.base = r.revision }
                    XCTAssertThrowsError(try ChangesetCommands.build(r), op)
                }
            }
        }
    }
}


extension ChangesetTests {
    private func assertIndependentDiff(_ hunks: [ReviewHunk], patch: Data, file: StaticString = #filePath, line: UInt = #line) {
        let independent = ChangesetParsers.diff(patch, maximumBytes: patch.count, maximumLines: Int.max)
        XCTAssertTrue(independent.complete, file: file, line: line)
        func normalize(_ values: [ReviewHunk]) -> [ReviewHunk] {
            values.map { value in var h = value; h.id = ""; h.lines = h.lines.map { var l = $0; l.id = ""; return l }; return h }
        }
        XCTAssertEqual(normalize(hunks), normalize(independent.files.flatMap(\.hunks)), file: file, line: line)
    }
    func testScanEveryGitInvocationHasOverridesAndEmptyFsmonitor() throws {
        let request = ReviewCommandRequest(operation: "status", directory: ReviewBytes("/repo"))
        let shell = try ChangesetCommands.build(request).shell
        let calls = shell.components(separatedBy: "command git ").dropFirst()
        XCTAssertGreaterThanOrEqual(calls.count, 4)
        for call in calls { XCTAssertTrue(call.hasPrefix("--config-env=core.fsmonitor=GIT_CONFIG_VALUE_0 ")) }
        XCTAssertTrue(shell.contains("GIT_CONFIG_VALUE_0=''"))
        XCTAssertFalse(shell.contains("core.fsmonitor=false"))
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let marker = directory.appendingPathComponent("fsmonitor-ran")
        let falseHook = directory.appendingPathComponent("false")
        try Data(("#!/bin/sh\ntouch " + (try ChangesetCommands.quote(marker.path)) + "\n").utf8).write(to: falseHook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: falseHook.path)
        _ = try run(["config", "core.fsmonitor", "false"], directory: directory)
        var r = ReviewCommandRequest(operation: "status", directory: ReviewBytes(directory.path))
        // A fake 2.31-2.35 Git would run PATH/false if either override says false.
        let (bin, _) = try countingGit(directory)
        let wrapper = bin.appendingPathComponent("git")
        let script = """
        #!/bin/sh
        [ "$GIT_CONFIG_VALUE_0" = '' ] || { touch \(try ChangesetCommands.quote(marker.path)); exit 2; }
        for arg do case "$arg" in core.fsmonitor=false) touch \(try ChangesetCommands.quote(marker.path)); exit 2;; esac; done
        exec /usr/bin/git "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        for op in ["status", "numstat", "diff", "fingerprint"] {
            r.operation = op; r.path = op == "fingerprint" ? ReviewBytes("f") : nil
            let c = try ChangesetCommands.build(r)
            let wire = try run(["PATH=" + (try ChangesetCommands.quote(bin.path + ":.:/usr/bin:/bin")) + "; " + c.shell], directory: directory, shell: true)
            XCTAssertTrue(try ChangesetCommands.decodeOutput(wire.1, maximumBytes: c.maximumBytes).complete)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testStagedRenameUnstagedRewriteProducesOneFileAndBatchContinues() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data((0..<100).map { "old line \($0)\n" }.joined().utf8).write(to: directory.appendingPathComponent("a"))
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        _ = try run(["mv", "a", "b"], directory: directory)
        try Data((0..<100).map { "replacement \($0)\n" }.joined().utf8).write(to: directory.appendingPathComponent("b"))
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
        r.path = ReviewBytes("b"); r.originalPath = ReviewBytes("a"); r.checked = true
        let output = try checked(r, directory: directory)
        let page = try ChangesetParsers.diffPage(output)
        XCTAssertNil(page.failure); XCTAssertTrue(page.file.complete)
        XCTAssertEqual(page.file.newPath?.text, "b"); XCTAssertNil(page.file.oldPath)
        XCTAssertEqual(page.file.hunks.flatMap(\.lines).filter { $0.kind == .addition }.count, 100)
        r.checked = nil; r.operation = "diffs"; r.path = nil; r.originalPath = nil
        r.paths = [ReviewBytes("b")]; r.originalPaths = [ReviewBytes("a")]
        let batch = try execute(r, directory: directory)
        XCTAssertTrue(batch.complete); XCTAssertEqual(ChangesetParsers.diff(batch.bytes).files.count, 1)
        let bad = try ChangesetParsers.diffPage(Data("not a patch\n".utf8))
        XCTAssertEqual(bad.failure, .malformedOutput)
        XCTAssertNil(try ChangesetParsers.diffPage(output).failure)
    }
    func testTrackedFileReplacedByDirectoryAcceptsExactScopedStatus() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let foo = directory.appendingPathComponent("foo")
        try Data("tracked\n".utf8).write(to: foo)
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try FileManager.default.removeItem(at: foo)
        try FileManager.default.createDirectory(at: foo, withIntermediateDirectories: true)
        try Data("untracked\n".utf8).write(to: foo.appendingPathComponent("bar"))
        let path = ReviewBytes("foo"), (head, status, expected) = try snapshot(directory, path: ReviewBytes("foo"))
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = path; r.checked = true
        let output = try checked(r, directory: directory)
        XCTAssertTrue(ChangesetParsers.status(output.statusBefore).entries.contains { $0.path.text == "foo/bar" })
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(output, request: r, acceptedHead: head,
            acceptedStatus: status, expected: expected, stableInterpretation: true), .accepted)
    }
    func testAdjacentMinifiedLinesPageToEndAtMaximumWindow() throws {
        let patch = Data(("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-" + String(repeating: "a", count: 50_000) + "\n+" + String(repeating: "b", count: 50_000) + "\n").utf8)
        let hunks = try pagedHunks(patch, cap: ChangesetCommands.maximumBytes)
        XCTAssertEqual(hunks.flatMap(\.lines).map { $0.content.bytes.count }, [50_000, 50_000])
        assertIndependentDiff(hunks, patch: patch)
    }
    func testEmbeddedGitlinksWithoutGitmodulesRecursivelySuppressHelpers() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = try scratch(); defer { try? FileManager.default.removeItem(at: source) }
        try seedScanRepo(directory); try seedScanRepo(source)
        let name = "nested\tline\nrepo", nested = directory.appendingPathComponent(name)
        XCTAssertEqual(try run(["clone", source.path, name], directory: directory).0, 0)
        XCTAssertEqual(try run(["clone", source.path, "inner"], directory: nested).0, 0)
        _ = try run(["add", "inner"], directory: nested)
        _ = try run(["add", name], directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".gitmodules").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.appendingPathComponent(".gitmodules").path))
        let marker = directory.appendingPathComponent(".git/helper-ran")
        for repo in [nested, nested.appendingPathComponent("inner")] { try installScanFilter(repo, marker: marker) }
        try assertScanRoutes(directory, marker: marker, directoryPath: name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testCheckedPrefixBindingRejectsInterpretationChangesAtLineAndHunkBoundaries() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("f")
        try Data((0..<2500).map { "base \($0)\n" }.joined().utf8).write(to: file)
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data((0..<2500).map { "changed \($0)\n" }.joined().utf8).write(to: file)
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = ReviewBytes("f"); r.checked = true
        let (head, status, expected) = try snapshot(directory, path: ReviewBytes("f"))
        let firstOutput = try checked(r, directory: directory)
        let first = try ChangesetParsers.diffPage(firstOutput)
        r.offset = try XCTUnwrap(first.nextOffset)
        r.prefixChecksum = try XCTUnwrap(first.file.nextPrefixChecksum)
        XCTAssertEqual(first.continuation?.prefixChecksum, r.prefixChecksum)
        var metadata = first.file; metadata.hunks = []
        let same = try checked(r, directory: directory)
        XCTAssertEqual(same.prefixChecksum, r.prefixChecksum)
        XCTAssertNil(try ChangesetParsers.diffPage(same, file: metadata, firstHunkIndex: first.nextHunkIndex, continuation: first.continuation).failure)
        // Formatting config changes patch bytes without altering HEAD/status/hash.
        _ = try run(["config", "diff.algorithm", "minimal"], directory: directory)
        _ = try run(["config", "diff.context", "0"], directory: directory)
        var shifted = r; shifted.context = 0
        // A comparison switch also changes its prefix even with the same evidence.
        shifted.base = head; shifted.revision = head
        let changed = try checked(shifted, directory: directory)
        XCTAssertNotEqual(changed.prefixChecksum, r.prefixChecksum)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(changed, request: shifted, acceptedHead: head,
            acceptedStatus: status, expected: expected, stableInterpretation: true), .changed)
        XCTAssertEqual(try ChangesetParsers.diffPage(changed, file: metadata, firstHunkIndex: first.nextHunkIndex,
            continuation: first.continuation).failure, .changed)
        // Hunk-boundary resumes carry the same binding through file metadata.
        let patch = largePagedPatch(hunks: 3, lines: 3)
        let state: UInt32 = 1
        let page = try ChangesetParsers.diffPage(Data(patch.prefix(150)), capped: true, prefixChecksum: state)
        XCTAssertNil(page.continuation)
        var header = page.file; header.hunks = []
        let next = try XCTUnwrap(page.nextOffset)
        XCTAssertEqual(try ChangesetParsers.diffPage(Data(patch.dropFirst(next)), offset: next, file: header,
            firstHunkIndex: page.nextHunkIndex, prefixChecksum: 123).failure, .changed)
    }
}

extension ChangesetTests {
    func testPrefixRejectsInfoAttributesExternalAttributesDriverAndSkipWorktree() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("f")
        try Data((0..<1000).map { "base \($0)\n" }.joined().utf8).write(to: file)
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        try Data((0..<1000).map { "edit \($0)\n" }.joined().utf8).write(to: file)
        let (head, status, expected) = try snapshot(directory, path: ReviewBytes("f"))
        let info = directory.appendingPathComponent(".git/info/attributes")
        let external = directory.appendingPathComponent(".git/review-attributes")
        for mode in ["info", "external", "driver", "skip-worktree"] {
            try? FileManager.default.removeItem(at: info)
            _ = try run(["config", "--unset", "core.attributesFile"], directory: directory)
            _ = try run(["update-index", "--no-skip-worktree", "f"], directory: directory)
            var request = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
            request.path = ReviewBytes("f"); request.checked = true
            let first = try ChangesetParsers.diffPage(checked(request, directory: directory))
            request.offset = try XCTUnwrap(first.nextOffset)
            request.prefixChecksum = try XCTUnwrap(first.file.nextPrefixChecksum)
            var metadata = first.file; metadata.hunks = []
            switch mode {
            case "info": try Data("f -diff\n".utf8).write(to: info)
            case "external":
                try Data("f -diff\n".utf8).write(to: external)
                _ = try run(["config", "core.attributesFile", external.path], directory: directory)
            case "driver":
                try Data("f diff=review\n".utf8).write(to: info)
                _ = try run(["config", "diff.review.binary", "true"], directory: directory)
            default: _ = try run(["update-index", "--skip-worktree", "f"], directory: directory)
            }
            let changed = try checked(request, directory: directory)
            XCTAssertNotEqual(changed.prefixChecksum, request.prefixChecksum, mode)
            XCTAssertEqual(ChangesetCommands.validateCheckedDiff(changed, request: request, acceptedHead: head,
                acceptedStatus: status, expected: expected, stableInterpretation: true), .changed, mode)
            XCTAssertEqual(try ChangesetParsers.diffPage(changed, file: metadata, firstHunkIndex: first.nextHunkIndex,
                continuation: first.continuation).failure, .changed, mode)
        }
    }
}

extension ChangesetTests {
    func testRecursiveGitlinkAncestorCycleFailsClosedBeforeRepeatedConfig() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try seedScanRepo(directory)
        let child = directory.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data("gitdir: ../.git\n".utf8).write(to: child.appendingPathComponent(".git"))
        let oid = String(decoding: try run(["rev-parse", "HEAD"], directory: directory).1, as: UTF8.self).trimmingCharacters(in: .newlines)
        _ = try run(["update-index", "--add", "--cacheinfo", "160000,\(oid),child"], directory: directory)
        _ = try run(["config", "core.worktree", directory.path], directory: directory)
        let marker = directory.appendingPathComponent(".git/recursion-limit-hit")
        let count = directory.appendingPathComponent(".git/scan-count")
        let (bin, log) = try countingGit(directory, failScan: "n=0; [ ! -f " + (try ChangesetCommands.quote(count.path)) + " ] || n=$(cat " + (try ChangesetCommands.quote(count.path)) + "); n=$((n+1)); printf '%s' \"$n\" > " + (try ChangesetCommands.quote(count.path)) + "; if [ \"$n\" -gt 3 ]; then touch " + (try ChangesetCommands.quote(marker.path)) + "; exit 2; fi")
        // The fake-Git budget makes the pre-fix recursion terminate as a failure.
        // The ancestry gate must stop before that safety budget fires.
        let r = ReviewCommandRequest(operation: "status", directory: ReviewBytes(directory.path))
        let (output, calls) = try counted(r, directory: directory, bin: bin, log: log)
        XCTAssertEqual(output.exitCode, 2); XCTAssertFalse(output.complete)
        XCTAssertEqual(calls.filter { $0 == "filter-scan" }.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(calls.contains("status"))
    }
}


extension ChangesetTests {
    func testTypeChangeSectionsPageWithStablePositionalIDs() throws {
        for (oldMode, newMode) in [("120000", "100644"), ("100644", "120000"), ("100644", "160000"), ("160000", "100644")] {
            let patch = Data("diff --git a/f b/f\ndeleted file mode \(oldMode)\nindex 1111111..0000000\n--- a/f\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\ndiff --git a/f b/f\nnew file mode \(newMode)\nindex 0000000..2222222\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,2 @@\n+new\n+more\n".utf8)
            XCTAssertEqual(ChangesetParsers.diff(patch).files.count, 2)
            let full = try ChangesetParsers.diffPage(patch, maximumLines: Int.max)
            XCTAssertNil(full.failure); XCTAssertTrue(full.file.complete)
            XCTAssertEqual(full.file.hunks.count, 2)
            for cap in 64...patch.count { XCTAssertEqual(try pagedHunks(patch, cap: cap), full.file.hunks, "cap=\(cap)") }
            let alien = Data(String(decoding: patch, as: UTF8.self).replacingOccurrences(of: "diff --git a/f b/f\nnew", with: "diff --git a/g b/g\nnew").utf8)
            XCTAssertEqual(try ChangesetParsers.diffPage(alien).failure, .malformedOutput)
        }
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("f")
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "old")
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "link"], directory: directory)
        try FileManager.default.removeItem(at: file); try Data("new\nmore\n".utf8).write(to: file)
        for check in [false, true] {
            var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
            r.path = ReviewBytes("f"); r.checked = check; r.offset = 0
            let full = try checked(r, directory: directory)
            XCTAssertNil(try ChangesetParsers.diffPage(full).failure)
            XCTAssertEqual(try pagedHunks(full.patch, cap: 128), try ChangesetParsers.diffPage(full).file.hunks)
            let boundary = try XCTUnwrap(full.patch.range(of: Data("\ndiff --git ".utf8))).lowerBound+1
            r.maximumBytes = boundary+"diff --git a/f b/f\n".utf8.count
            let first = try ChangesetParsers.diffPage(checked(r, directory: directory))
            XCTAssertNil(first.failure); XCTAssertEqual(first.nextOffset, boundary)
            var metadata = first.file; metadata.hunks = []
            r.offset = boundary; r.prefixChecksum = metadata.nextPrefixChecksum
            let last = try ChangesetParsers.diffPage(checked(r, directory: directory), file: metadata, firstHunkIndex: first.nextHunkIndex)
            XCTAssertNil(last.failure); XCTAssertNil(last.nextOffset)
            XCTAssertEqual(first.file.hunks+last.file.hunks, try ChangesetParsers.diffPage(full).file.hunks)
        }
    }

    func testBoundedDirectoryEvidenceAndComparison() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("old\n".utf8).write(to: directory.appendingPathComponent("foo"))
        for i in 0..<120 { try Data("old\n".utf8).write(to: directory.appendingPathComponent("f\(i)")) }
        _ = try run(["add", "."], directory: directory); _ = try run(["commit", "-m", "base"], directory: directory)
        let head = String(decoding: try run(["rev-parse", "HEAD"], directory: directory).1, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        for i in 0..<120 { try Data("new\n".utf8).write(to: directory.appendingPathComponent("f\(i)")) }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("foo"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("foo"), withIntermediateDirectories: false)
        try Data("child\n".utf8).write(to: directory.appendingPathComponent("foo/bar"))
        let (acceptedHead, status, fp) = try snapshot(directory, path: ReviewBytes("foo"))
        XCTAssertLessThan(fp.count, 8192)
        var r = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); r.path = ReviewBytes("foo"); r.checked = true
        let scoped = try checked(r, directory: directory)
        XCTAssertEqual(scoped.before, fp)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(scoped, request: r, acceptedHead: acceptedHead, acceptedStatus: status, expected: fp, stableInterpretation: true), .accepted)
        let child = directory.appendingPathComponent("foo")
        _ = try run(["init", "-b", "main"], directory: child)
        _ = try run(["config", "user.name", "Fixture"], directory: child); _ = try run(["config", "user.email", "fixture@example.invalid"], directory: child)
        _ = try run(["add", "."], directory: child); _ = try run(["commit", "-m", "child"], directory: child)
        for i in 0..<100 { try Data().write(to: child.appendingPathComponent("u\(i)-" + String(repeating: "x", count: 100))) }
        let changed = try checked(r, directory: directory)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(changed, request: r, acceptedHead: acceptedHead, acceptedStatus: status, expected: fp, stableInterpretation: true), .changed)
        _ = try run(["add", "foo"], directory: directory); _ = try run(["commit", "-m", "embedded gitlink"], directory: directory)
        let (gitlinkHead, gitlinkStatus, gitlinkFP) = try snapshot(directory, path: ReviewBytes("foo"))
        XCTAssertLessThan(gitlinkFP.count, 256)
        XCTAssertTrue(gitlinkStatus.entries.contains { $0.path.text == "foo" && $0.fields.contains("160000") })
        let gitlink = try checked(r, directory: directory)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(gitlink, request: r, acceptedHead: gitlinkHead,
            acceptedStatus: gitlinkStatus, expected: gitlinkFP, stableInterpretation: true), .unverifiable)
        r.base = head; r.revision = head
        let comparison = try checked(r, directory: directory)
        XCTAssertTrue(comparison.before.isEmpty); XCTAssertTrue(comparison.after.isEmpty)
        XCTAssertEqual(ChangesetCommands.validateCheckedDiff(comparison, request: r, acceptedHead: nil, acceptedStatus: ChangesetStatus(), expected: Data(), stableInterpretation: true), .accepted)
    }

    func testChangesetCaptureLargePatchBenchmarkAndExactTrailer() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_CHANGESET_CAPTURE_BENCH"] == "1" else { throw XCTSkip("set TESSERA_CHANGESET_CAPTURE_BENCH=1") }
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let capture = try captureProgram(directory: directory)
        let line = "+0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRS\n"
        let single = Data(("@@ -0,0 +1,200000 @@\n" + String(repeating: line, count: 200_000)).utf8)
        let multi = Data((0..<200).map { "@@ -0,0 +\($0 * 1000 + 1),1000 @@\n" + String(repeating: line, count: 1000) }.joined().utf8)
        for (name, patch) in [("single", single), ("multi", multi)] {
            XCTAssertGreaterThanOrEqual(patch.count, 10_000_000)
            try patch.write(to: directory.appendingPathComponent("patch"))
            for skip in [0, patch.count / 2, patch.count - 98_304] {
                var outputs: [Data] = []
                for (algorithm, program) in [("before", previousCapture), ("after", capture)] {
                    let begin = Date()
                    let result = try run([program + "review_produce() { cat patch; }; review_capture \(skip) 98304 review_produce"], directory: directory, shell: true)
                    let elapsed = Date().timeIntervalSince(begin)
                    XCTAssertEqual(result.0, 0)
                    outputs.append(result.1)
                    print("CHANGESET_CAPTURE_BENCH shell=\(ProcessInfo.processInfo.environment["TESSERA_CHANGESET_SHELL"] ?? "/bin/sh") fixture=\(name) algorithm=\(algorithm) bytes=\(patch.count) skip=\(skip) seconds=\(elapsed)")
                }
                XCTAssertEqual(outputs[0], outputs[1])
                let records = outputs[1].split(separator: 10)
                let expected = patch.dropFirst(skip).prefix(98_304).map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(String(decoding: records[0], as: UTF8.self), expected)
                let trailer = String(decoding: records[1], as: UTF8.self).split(separator: " ")
                XCTAssertEqual(Int(trailer[0]), patch.count); XCTAssertEqual(trailer[1], "0")
                XCTAssertEqual(UInt32(trailer[3]), ChangesetParsers.prefixChecksumValue(Data(patch.prefix(skip))))
                let boundary = patch.range(of: Data("\n@@ ".utf8), options: [], in: min(patch.count, skip + 98_303)..<patch.count).map { $0.lowerBound + 1 }
                XCTAssertEqual(Int(trailer[2]), boundary ?? -1)
            }
        }
    }
}


extension ChangesetTests {

    // Frozen pre-screen implementation: an independent equivalence oracle for
    // window hex, lookahead, producer length/status and the Adler-32 prefix.
    private var previousCapture: String {
        #"review_capture() { review_skip=$1; review_limit=$2; shift 2; { "$@"; review_code=$?; printf '\000%03d' "$review_code"; } | od -An -v -tu1 | awk -v skip="$review_skip" -v limit="$review_limit" 'function byte(b) { if (n < skip) { s1+=b; s2+=s1 } if (n >= skip && n < skip+limit) printf "%02x", b; if (b==64 && a==10) candidate=n; if (b==32 && a==64 && z==64 && y==10 && candidate >= skip+limit && nextHunk<0) nextHunk=candidate; y=z; z=a; a=b; n++ } BEGIN { nextHunk=-1; a=10; s1=1; s2=0 } { if(n+NF<=skip) { for(i=1;i<=NF;i++) { if(k>=4) { b=q[k%4]; s1+=b; s2+=s1; n++ } q[k%4]=$i; k++ } } else if(n>=skip+limit && nextHunk>=0 && NF>=4) { n+=NF; k+=NF; q[k%4]=$(NF-3); q[(k+1)%4]=$(NF-2); q[(k+2)%4]=$(NF-1); q[(k+3)%4]=$NF } else { for(i=1;i<=NF;i++) { if(k>=4) byte(q[k%4]); q[k%4]=$i; k++ } } s1%=65521; s2%=65521 } END { if(k<4 || q[k%4]!=0) exit 2; code=q[(k+1)%4]*100+q[(k+2)%4]*10+q[(k+3)%4]-5328; printf "\n%d %d %d %.0f\n", n, code, nextHunk, s2*65536+s1 }'; }; "#
    }

    private func captureProgram(directory: URL) throws -> String {
        var request = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path))
        request.path = ReviewBytes("f"); request.offset = 0
        let shell = try ChangesetCommands.build(request).shell
        XCTAssertLessThanOrEqual(shell.utf8.count, ChangesetCommands.maximumCommandBytes)
        let start = try XCTUnwrap(shell.range(of: "review_capture()"))
        let end = try XCTUnwrap(shell.range(of: "review_fingerprint()", range: start.upperBound..<shell.endIndex))
        return String(shell[start.lowerBound..<end.lowerBound])
    }

    func testCaptureRowScreenMatchesPreviousAlgorithmUnderBothShells() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let screened = try captureProgram(directory: directory)
            .replacingOccurrences(of: "review_capture()", with: "review_screened()")
        let previous = previousCapture.replacingOccurrences(of: "review_capture()", with: "review_previous()")
        let single = Data(("@@ -0,0 +1,6000 @@\n" + String(repeating: "+0123456789abcdef\n", count: 6000)
            + "+@@ content, not a header\n+mail@example.test\n+embedded@@ space\n").utf8)
        var multi = single
        var boundaries: [Int] = []
        // Put the first @ in every od-row position, including every split of
        // newline/@@/space and every placement in the four-byte pending ring.
        // Long numeric ranges keep the closing @@ out of the following row:
        // processed @@ plus a pending space must not be screened away.
        for alignment in 0..<16 {
            multi.append(Data(String(repeating: "+ordinary content\n", count: 2).utf8))
            while (multi.count + 1) % 16 != alignment { multi.append(120) }
            multi.append(10); boundaries.append(multi.count)
            multi.append(Data("@@ -100000,200000 +300000,400000 @@\n-previous\n+next @ content\n".utf8))
        }
        for (name, patch) in [("single", single), ("multi", multi)] {
            try patch.write(to: directory.appendingPathComponent("patch"))
            var offsets = Set([0, 11, 12, 15, 16, 17, 31, 32, 33, patch.count / 2,
                               patch.count - 1, patch.count, patch.count + 5])
            if name == "multi" {
                for boundary in boundaries { offsets.formUnion([boundary - 17, boundary - 1, boundary, boundary + 1]) }
            }
            let limits = [1, 3, 16, 17, 4096, 98_304]
            let cases = offsets.sorted().flatMap { skip in limits.map { (skip, $0) } }
            // Batch processes, retaining each capture's two-line frame. The
            // test runner pins PATH to /usr/bin first (macOS BWK awk).
            var body = screened + previous + "review_produce() { cat patch; return \"$review_status\"; }; "
            for (index, (skip, limit)) in cases.enumerated() {
                body += "review_status=\([0, 7, 255][index % 3]); review_screened \(skip) \(limit) review_produce || exit 2; "
                body += "review_previous \(skip) \(limit) review_produce || exit 2; "
            }
            for shell in ["/bin/sh", "/bin/dash"] {
                guard FileManager.default.isExecutableFile(atPath: shell) else { throw XCTSkip("requires \(shell)") }
                let result = try run([body], directory: directory, shell: true, shellPath: shell)
                XCTAssertEqual(result.0, 0, "\(name) \(shell)")
                let frames = String(decoding: result.1, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
                XCTAssertEqual(frames.count, cases.count * 4 + 1)
                guard frames.count == cases.count * 4 + 1 else { continue }
                for (index, (skip, limit)) in cases.enumerated() {
                    let label = "\(name) \(shell) skip=\(skip) limit=\(limit)"
                    let frame = index * 4
                    XCTAssertEqual(frames[frame], frames[frame + 2], label)
                    XCTAssertEqual(frames[frame + 1], frames[frame + 3], label)
                    let expected = patch.dropFirst(skip).prefix(limit).map { String(format: "%02x", $0) }.joined()
                    XCTAssertEqual(String(frames[frame]), expected, label)
                    let next = patch.range(of: Data("\n@@ ".utf8), options: [],
                        in: min(patch.count, skip + limit - 1)..<patch.count).map { $0.lowerBound + 1 } ?? -1
                    let checksum = ChangesetParsers.prefixChecksumValue(Data(patch.prefix(skip)))
                    XCTAssertEqual(String(frames[frame + 1]), "\(patch.count) \([0, 7, 255][index % 3]) \(next) \(checksum)", label)
                }
            }
        }
    }

    func testCaptureFastDrainKeepsPartialRowsAndProducerFailureExact() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        var request = ReviewCommandRequest(operation: "diff", directory: ReviewBytes(directory.path)); request.path = ReviewBytes("f"); request.offset = 0
        let shell = try ChangesetCommands.build(request).shell
        let start = try XCTUnwrap(shell.range(of: "review_capture()")), end = try XCTUnwrap(shell.range(of: "review_fingerprint()", range: start.upperBound..<shell.endIndex))
        let capture = String(shell[start.lowerBound..<end.lowerBound])
        for tail in 0..<16 {
            var patch = Data((0..<4096+tail).map { UInt8($0 % 256) })
            patch.replaceSubrange(48..<52, with: Data("\n@@ ".utf8))
            try patch.write(to: directory.appendingPathComponent("patch"))
            for skip in [0, 17, 2047, patch.count+5] {
                let result = try run([capture + "review_produce() { cat patch; return 7; }; review_capture \(skip) 31 review_produce"], directory: directory, shell: true)
                XCTAssertEqual(result.0, 0) // capture preserves the producer status in its trailer
                let frames = String(decoding: result.1, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
                XCTAssertEqual(String(frames[0]), patch.dropFirst(skip).prefix(31).map { String(format: "%02x", $0) }.joined())
                let info = frames[1].split(separator: " ")
                XCTAssertEqual(Int(info[0]), patch.count); XCTAssertEqual(info[1], "7")
                XCTAssertEqual(UInt32(info[3]), ChangesetParsers.prefixChecksumValue(Data(patch.prefix(skip))))
                let boundary = patch.range(of: Data("\n@@ ".utf8), options: [], in: min(patch.count, skip+30)..<patch.count).map { $0.lowerBound+1 }
                XCTAssertEqual(Int(info[2]), boundary ?? -1)
            }
        }
    }
}


extension ChangesetTests {
    func testComparisonDirectionPinsBothObjectsAndDocumentRange() throws {
        let forward = ReviewComparisonRange(head: "current", chosen: "chosen", swapped: false)
        XCTAssertEqual(forward.base, "chosen"); XCTAssertEqual(forward.tip, "current")
        let reverse = ReviewComparisonRange(head: "current", chosen: "chosen", swapped: true)
        XCTAssertEqual(reverse.base, "current"); XCTAssertEqual(reverse.tip, "chosen")
        let document = ChangesetReviewDocument(workingTree: ReviewBytes("/repo"), branch: "main", headCommit: "current",
            compareBase: "ancestor", compareBranch: "refs/heads/feature", compareTip: reverse.tip, compareSwapped: true,
            createdAt: "now", comments: [], overallComment: "review")
        let json = try JSONSerialization.jsonObject(with: document.json()) as! [String: Any]
        XCTAssertEqual(json["compareBase"] as? String, "ancestor")
        XCTAssertEqual(json["compareTip"] as? String, "chosen")
        XCTAssertEqual(json["compareBranch"] as? String, "refs/heads/feature")
        XCTAssertEqual(json["compareSwapped"] as? Bool, true)
    }
}
