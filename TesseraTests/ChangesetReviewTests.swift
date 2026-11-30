import Foundation
import CryptoKit
import TesseraCore
import XCTest
@testable import Tessera

@MainActor
final class ChangesetReviewTests: XCTestCase {
    func testUncommittedSourceNamesTheCheckoutAndBranch() {
        XCTAssertEqual(ChangesetSourceLabel.make(treePath: "/repo", isMainCheckout: true, branch: "main").description,
                       "Main checkout · main — Uncommitted changes")
        XCTAssertEqual(ChangesetSourceLabel.make(treePath: "/worktrees/image-enter/", isMainCheckout: false,
                                               branch: "refs/heads/feature/image-enter").description,
                       "image-enter · feature/image-enter — Uncommitted changes")
        XCTAssertEqual(ChangesetSourceLabel.make(treePath: "/worktrees/image-enter", isMainCheckout: false, branch: nil).description,
                       "image-enter · HEAD — Uncommitted changes")
    }

    func testComparisonSourceNamesBaseAndTipInBothDirections() {
        let ref = "refs/remotes/origin/main"
        XCTAssertEqual(ChangesetSourceLabel.make(treePath: "/repo", isMainCheckout: true, branch: "feature", compare: ref,
                                               commitCount: 3).description, "origin/main ← feature — 3 commits")
        XCTAssertEqual(ChangesetSourceLabel.make(treePath: "/repo", isMainCheckout: true, branch: "feature", compare: ref,
                                               swapped: true, commitCount: 1).description, "feature ← origin/main — 1 commit")
        XCTAssertEqual(ChangesetSourceLabel.make(treePath: "/repo", isMainCheckout: true, branch: "feature", compare: ref).description,
                       "origin/main ← feature — … commits")
    }

    func testEntryShellWireUsesPosixStdinAndByteBoundForBothRoutes() throws {
        // SSHSession and FileBridge both call ChangesetRawExec.run.
        let script = "printf '%s' 'branch/界'\nexit 0"
        let wire = try ChangesetRawExec.scriptWire(script)
        XCTAssertEqual(wire.command, "/bin/sh -s")
        XCTAssertEqual(wire.stdin, Data((script + "\n").utf8))
        let maximum = try ChangesetRawExec.scriptWire(String(repeating: "x", count: ChangesetCommands.maximumCommandBytes))
        XCTAssertEqual(maximum.stdin.count, ChangesetCommands.maximumCommandBytes + 1)
        XCTAssertThrowsError(try ChangesetRawExec.scriptWire(String(repeating: "界", count: ChangesetCommands.maximumCommandBytes / 3 + 1)))
    }

    func testReviewCommandRouteChoosesSessionMoshAuxFilesChannelOrNone() {
        // The terminal's SSH session always wins.
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: true, moshAux: false, moshAuxReachable: false, filesChannel: true), "session")
        // A connected Mosh session's auxiliary route needs no Files panel.
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: false, moshAux: true, moshAuxReachable: true, filesChannel: false), "session-aux")
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: false, moshAux: true, moshAuxReachable: true, filesChannel: true), "session-aux")
        // A quiet read may not dial with a prompt; an open Files channel serves it.
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: false, moshAux: true, moshAuxReachable: false, filesChannel: true), "files-channel")
        // Without Files the Mosh route still exists, but opening it waits for a tap.
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: false, moshAux: true, moshAuxReachable: false, filesChannel: false), "session-aux-tap")
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: false, moshAux: false, moshAuxReachable: false, filesChannel: true), "files-channel")
        XCTAssertEqual(ArtifactsStore.reviewRoute(ssh: false, moshAux: false, moshAuxReachable: true, filesChannel: false), "none")
        // Live only when a read can run without a user action.
        XCTAssertEqual(["session", "session-aux", "files-channel", "session-aux-tap", "none"].map(ArtifactsStore.reviewRouteRunsQuietly),
                       [true, true, true, false, false])
    }

    func testMoshReviewDialsQuietlyOnlyWithoutPromptsAndOutsideTheBackoff() {
        let now = Date()
        // An open route is reused at either level: no dial.
        XCTAssertEqual(ReviewDialDecision.decide(.quiet, routeOpen: true, promptFree: false, lastFailure: now, now: now), .reuse)
        XCTAssertEqual(ReviewDialDecision.decide(.interactive, routeOpen: true, promptFree: true, lastFailure: nil, now: now), .reuse)
        // A user action may dial with a prompt, and ignores the backoff.
        XCTAssertEqual(ReviewDialDecision.decide(.interactive, routeOpen: false, promptFree: false, lastFailure: now, now: now), .dialInteractive)
        // Quiet reads (entry lookups, chrome checks, polls, loads) never prompt…
        XCTAssertEqual(ReviewDialDecision.decide(.quiet, routeOpen: false, promptFree: false, lastFailure: nil, now: now), .needsPrompt)
        // …and wait a minute after a failed dial (an unreachable port 22 costs a 12 s dial).
        XCTAssertEqual(ReviewDialDecision.decide(.quiet, routeOpen: false, promptFree: true, lastFailure: now.addingTimeInterval(-59), now: now), .backingOff)
        XCTAssertEqual(ReviewDialDecision.decide(.quiet, routeOpen: false, promptFree: true, lastFailure: now.addingTimeInterval(-61), now: now), .dialQuiet)
        XCTAssertEqual(ReviewDialDecision.decide(.quiet, routeOpen: false, promptFree: true, lastFailure: nil, now: now), .dialQuiet)
        XCTAssertEqual([ReviewDialDecision.reuse, .dialInteractive, .dialQuiet, .needsPrompt, .backingOff].map(\.runs), [true, true, true, false, false])
        // Conservative: any biometric, owner-presence or Secure Enclave key, or a jump host, may prompt.
        XCTAssertTrue(ReviewDialDecision.promptFree(requireBiometric: false, isSecureEnclave: false, jumpHosts: 0))
        XCTAssertFalse(ReviewDialDecision.promptFree(requireBiometric: true, isSecureEnclave: false, jumpHosts: 0))
        XCTAssertFalse(ReviewDialDecision.promptFree(requireBiometric: false, isSecureEnclave: true, jumpHosts: 0))
        XCTAssertFalse(ReviewDialDecision.promptFree(requireBiometric: false, isSecureEnclave: false, ownerPresence: true, jumpHosts: 0))
        XCTAssertFalse(ReviewDialDecision.promptFree(requireBiometric: false, isSecureEnclave: false, jumpHosts: 1))
        // Diagnostics labels survive redaction (no "@").
        XCTAssertTrue([ReviewDialDecision.dialQuiet, .dialInteractive, .needsPrompt, .backingOff].allSatisfy { !$0.rawValue.contains("@") })
    }

    func testPollsOfMultiPageListsBackOffFurther() {
        // Three times the last read, at most 30 s; a list that needed several
        // pages re-reads them all on every poll, so it may wait up to 120 s.
        XCTAssertEqual(ChangesetReviewModel.pollDelay(nextPollMillis: 0, lastReadMillis: 200, listPages: 1), 1_500)
        XCTAssertEqual(ChangesetReviewModel.pollDelay(nextPollMillis: 0, lastReadMillis: 4_000, listPages: 1), 12_000)
        XCTAssertEqual(ChangesetReviewModel.pollDelay(nextPollMillis: 0, lastReadMillis: 25_000, listPages: 1), 30_000)
        XCTAssertEqual(ChangesetReviewModel.pollDelay(nextPollMillis: 0, lastReadMillis: 25_000, listPages: 6), 75_000)
        XCTAssertEqual(ChangesetReviewModel.pollDelay(nextPollMillis: 0, lastReadMillis: 90_000, listPages: 6), 120_000)
        XCTAssertEqual(ChangesetReviewModel.pollDelay(nextPollMillis: 45_000, lastReadMillis: 100, listPages: 1), 45_000)
    }

    func testEntryLookupsCountLargeTreesFromTheFirstPageOnly() async throws {
        // 1,000 untracked files with long names: more than one 98,304-byte page.
        let status = Data((1...1_000).map { "? generated/a-" + String(format: "%04d", $0) + "-" + String(repeating: "x", count: 120) + ".js\0" }.joined().utf8)
        XCTAssertGreaterThan(status.count, ChangesetCommands.maximumBytes)
        let host = ChangesetListPageHost(first: status, later: status)
        let reader = ChangesetReviewReader(execute: { script, limit in
            if script.contains("review_list_capture") { return try await host.answer(script, limit: limit) }
            // worktrees: none besides the repository itself.
            return .init(stdout: Data("\nTESSERA_CHANGESET_EXIT:0\n".utf8))
        })
        let repository = try ChangesetParsers.repository(Data("/repo\0/repo/.git\0/repo/.git\0main\0\0".utf8))
        let entry = try await reader.entry(repository: repository)
        XCTAssertEqual(entry.count, 1_000, "page 0 counts the whole list on the host")
        let pages = await host.calls
        XCTAssertEqual(pages, 1, "an entry lookup runs one status page, not every page")
        // Exact when the list fits; approximate past page 0 (ignored/nested seen there are subtracted).
        var small = try ReviewListAssembly(operation: "status", maximumEntries: 10)
        _ = try small.append(.init(operation: "status", offset: 0, totalBytes: 4, totalEntries: 1, prefixChecksum: 1, bytes: Data("? a\0".utf8)))
        XCTAssertEqual(ChangesetReviewReader.entryCount(counted: 1, seen: 1, list: small), 1)
        XCTAssertEqual(ChangesetReviewReader.entryCount(counted: 7, seen: 9, list: nil), 7)
    }

    func testHostProblemsAndDeadlinesNameTheHostNeverARawCoreError() async throws {
        XCTAssertEqual(ChangesetRawExec.Operation.commandTimeout, .seconds(30))
        let operation = ChangesetRawExec.Operation(maximumBytes: 10, entryEvidence: true, timeout: .milliseconds(20))
        do { _ = try await operation.run { try await Task.sleep(for: .seconds(5)) }; XCTFail("the deadline did not fire") }
        catch { XCTAssertEqual(ChangesetReadError.display(error, host: "devbox"), "Reading changes timed out on devbox") }
        XCTAssertEqual(ChangesetReadError.message(.gitMissing, host: "devbox", version: nil),
                       "Git isn't installed on devbox, or isn't on the PATH for non-interactive SSH")
        XCTAssertEqual(ChangesetReadError.message(.gitTooOld, host: "devbox", version: "2.25.1"),
                       "Change review needs Git 2.36 or later on devbox (installed version 2.25.1)")
        XCTAssertEqual(ChangesetReadError.message(.gitTooOld, host: nil, version: nil), "Change review needs Git 2.36 or later on this host")
        XCTAssertFalse(ChangesetReadError.display(ChangesetError.malformedOutput, host: "devbox").contains("ChangesetError"))

        // The reader classifies a locate failure; "too old" asks Git its version once.
        let missing = ChangesetReviewReader(execute: { _, _ in
            .init(stdout: Data("\nTESSERA_CHANGESET_EXIT:127\n".utf8), stderr: Data("sh: 1: git: not found\n".utf8))
        })
        do { _ = try await missing.probe(directory: .init("/repo"), compare: nil); XCTFail("missing Git probed") }
        catch ChangesetReadError.host(.gitMissing, _) {} catch { XCTFail("unexpected error: \(error)") }
        let old = ChangesetReviewReader(execute: { script, _ in
            if script.contains("git --version") { return .init(stdout: Data("git version 2.25.1\n\nTESSERA_CHANGESET_EXIT:0\n".utf8)) }
            return .init(stdout: Data("\nTESSERA_CHANGESET_EXIT:129\n".utf8), stderr: Data("unknown option: --config-env=core.fsmonitor=GIT_CONFIG_VALUE_0\nusage: git [--version]\n".utf8))
        })
        do { _ = try await old.probe(directory: .init("/repo"), compare: nil); XCTFail("old Git probed") }
        catch let error as ChangesetReadError {
            guard case .host(.gitTooOld, let version) = error else { return XCTFail("unexpected error: \(error)") }
            XCTAssertEqual(version, "2.25.1")
        }
    }

    func testReaderPagesLargeStatusListsAndRestartsWhenAnEarlierPageChanges() async throws {
        // 1,000 untracked files with long names: more than one 98,304-byte page.
        func status(_ marker: String) -> Data {
            Data((1...1_000).map { "? generated/\(marker)-" + String(format: "%04d", $0) + "-" + String(repeating: "x", count: 120) + ".js\0" }.joined().utf8)
        }
        let first = status("a"), changed = status("b")
        XCTAssertGreaterThan(first.count, ChangesetCommands.maximumBytes)
        let host = ChangesetListPageHost(first: first, later: changed)
        let reader = ChangesetReviewReader(execute: { script, limit in try await host.answer(script, limit: limit) })
        let previews = ChangesetListPageHost(first: Data(), later: Data())
        let list = try await reader.list(.init(operation: "status", directory: .init("/repo")), firstPage: { _ in await previews.count() })
        XCTAssertTrue(list.complete)
        XCTAssertEqual(list.entries, 1_000)
        XCTAssertEqual(list.omittedEntries, 0)
        XCTAssertEqual(list.restarts, 1, "the second page showed the first page changed")
        let entries = ChangesetReviewReader.parsedStatus(list.bytes).entries
        XCTAssertEqual(entries.count, 1_000)
        XCTAssertTrue(entries.allSatisfy { $0.path.text.hasPrefix("generated/b-") }, "no page of the old list survives a restart")
        // First page (twice: before and after the restart) and the whole list.
        let reported = await previews.counted
        XCTAssertEqual(reported, 3)
    }

    func testEntryPublishesMembershipBeforeDelayedSummaryAndKeepsCleanZero() async throws {
        let host = ChangesetTestHost(paths: ["tracked", "untracked"], untracked: ["untracked"], delay: .milliseconds(30))
        let publication = ChangesetEntryPublication()
        let diagnostics = ChangesetEntryDiagnostics(record: { publication.lines.append($0) })
        await lookupChangesetEntry(host: "host", directory: "/repo", foreground: true, route: "session",
            execute: { script, limit in
                if script.contains("status --porcelain") || script.contains("worktree list") {
                    await MainActor.run { XCTAssertEqual(publication.counts.first, -1) }
                }
                return try await host.execute(script, limit: limit)
            }, diagnostics: diagnostics) { publication.counts.append($0.count) }
        XCTAssertEqual(publication.counts, [-1, 2])
        let recording = await host.recording()
        XCTAssertEqual(Set(recording.operations), ["locate", "status", "worktrees"])
        let clean = ChangesetTestHost(paths: [])
        publication.counts = []
        await lookupChangesetEntry(host: "host", directory: "/repo", foreground: true, route: "files-channel",
            execute: { try await clean.execute($0, limit: $1) }, diagnostics: diagnostics) { publication.counts.append($0.count) }
        XCTAssertEqual(publication.counts, [-1, 0])
    }

    func testDirectoryLookupCachesMembershipUntilRouteRevisionChanges() async throws {
        let host = ChangesetTestHost()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let cache = ChangesetDirectoryCache()
        let original = ChangesetLookupRoute(host: "host", revision: 1, route: "session", foreground: true)
        let reconnected = ChangesetLookupRoute(host: "host", revision: 2, route: "session", foreground: true)
        for route in [original, original, reconnected] {
            let repository = try await cache.repository(directory: "/repo", route: route, reader: reader)
            XCTAssertEqual(repository.worktree, ReviewBytes("/repo"))
        }
        let operations = await host.recording().operations
        XCTAssertEqual(operations, ["locate", "locate"])
    }

    func testEntrySummaryFailureKeepsLocatedRowAndDeduplicatesSuccessAndFailure() async {
        let host = ChangesetTestHost()
        await host.failOperation("status")
        let publication = ChangesetEntryPublication()
        let diagnostics = ChangesetEntryDiagnostics(record: { publication.lines.append($0) })
        for _ in 0..<3 {
            publication.counts = []
            await lookupChangesetEntry(host: "host", directory: "/repo", foreground: true, route: "session",
                execute: { try await host.execute($0, limit: $1) }, diagnostics: diagnostics) { publication.counts.append($0.count) }
            XCTAssertEqual(publication.counts, [-1])
        }
        XCTAssertEqual(publication.lines.count, 2)
        XCTAssertTrue(publication.lines[0].contains("stage=locate reason=success"))
        XCTAssertTrue(publication.lines[1].contains("stage=summary"))
    }

    func testEntryFailureReasonsAndRouteGatingAreObservableOnce() async {
        let publication = ChangesetEntryPublication()
        let diagnostics = ChangesetEntryDiagnostics(record: { publication.lines.append($0) })
        let failures: [(String, ChangesetExecute)] = [
            ("exit-7", { _, _ in .init(stderr: Data("failure /private/repository/file".utf8), exitCode: 7) }),
            ("exit-128", { _, _ in .init(stdout: Data("\nTESSERA_CHANGESET_EXIT:128\n".utf8)) }),
            ("capped", { _, limit in .init(stdout: Data(repeating: 120, count: limit), stderr: Data("bounded error".utf8)) }),
            ("decode", { _, limit in .init(stdout: Data(repeating: 120, count: limit + 1)) }),
            ("ChangesetEntryFixtureError", { _, _ in throw ChangesetEntryFixtureError() }),
        ]
        for _ in 0..<3 {
            await lookupChangesetEntry(host: "host", directory: "/private/repo", foreground: false, route: "none",
                execute: { _, _ in XCTFail("background lookup executed"); return .init() }, diagnostics: diagnostics) { _ in XCTFail("published") }
            await lookupChangesetEntry(host: "host", directory: "/private/repo", foreground: true, route: "none",
                execute: { _, _ in XCTFail("route-less lookup executed"); return .init() }, diagnostics: diagnostics) { _ in XCTFail("published") }
            for (_, execute) in failures {
                await lookupChangesetEntry(host: "host", directory: "/private/repo", foreground: true, route: "session",
                    execute: execute, diagnostics: diagnostics) { _ in XCTFail("failed locate published") }
            }
        }
        XCTAssertEqual(publication.lines.count, 7)
        for reason in ["not-foreground", "no-route"] + failures.map(\.0) {
            XCTAssertEqual(publication.lines.filter { $0.contains("reason=\(reason) ") }.count, 1)
        }
        XCTAssertTrue(publication.lines.allSatisfy { $0.contains("elapsed-ms=") && !$0.contains("/private/") })
    }

    func testEntryMalformedPayloadRetainsMatchingCommandStderr() async throws {
        for operation in ["locate", "status", "worktrees"] {
            let host = ChangesetTestHost()
            var request = ReviewCommandRequest(operation: operation, directory: .init("/repo"))
            // Entry lookups page the status list like the review does.
            if operation == "status" { request.offset = 0; request.maximumBytes = ChangesetCommands.maximumBytes }
            let script = try ChangesetCommands.build(request).shell
            let publication = ChangesetEntryPublication()
            let diagnostics = ChangesetEntryDiagnostics(record: { publication.lines.append($0) })
            await lookupChangesetEntry(host: "host", directory: "/repo", foreground: true, route: "session",
                execute: { command, limit in
                    if command == script {
                        return .init(stdout: Data("invalid\nTESSERA_CHANGESET_EXIT:0\n".utf8), stderr: Data("\(operation) detail".utf8))
                    }
                    return try await host.execute(command, limit: limit)
                }, diagnostics: diagnostics) { publication.counts.append($0.count) }
            XCTAssertEqual(publication.counts, operation == "locate" ? [] : [-1])
            let failure = try XCTUnwrap(publication.lines.last)
            XCTAssertTrue(failure.contains("reason=decode"))
            XCTAssertTrue(failure.contains("stderr='\(operation) detail'"))
        }
    }

    func testEntryTransportCapRetainsStderrAndDocumentOverflowContract() throws {
        let entry = ChangesetRawExec.Operation(maximumBytes: 1, entryEvidence: true)
        try entry.append(Data("detail".utf8), error: true)
        XCTAssertThrowsError(try entry.append(Data([1, 2]), error: false)) { error in
            XCTAssertEqual((error as? ChangesetEntryFailure)?.reason, "capped")
            XCTAssertEqual((error as? ChangesetEntryFailure)?.stderr, Data("detail".utf8))
        }
        let stderrCap = ChangesetRawExec.Operation(maximumBytes: 1, entryEvidence: true)
        XCTAssertThrowsError(try stderrCap.append(Data(repeating: 120, count: 16_385), error: true)) { error in
            XCTAssertEqual((error as? ChangesetEntryFailure)?.stderr.count, 16_384)
        }
        let document = ChangesetRawExec.Operation(maximumBytes: 1)
        XCTAssertThrowsError(try document.append(Data([1, 2]), error: false)) { error in
            guard case ChangesetReadError.incomplete = error else { XCTFail("document overflow contract changed"); return }
        }
    }

    func testCancelledEntryLookupDoesNotExecutePublishOrLogFailure() async {
        var lines: [String] = []
        let diagnostics = ChangesetEntryDiagnostics(record: { lines.append($0) })
        let task = Task {
            await lookupChangesetEntry(host: "host", directory: "/repo", foreground: true, route: "session",
                execute: { _, _ in XCTFail("cancelled lookup executed"); return .init() }, diagnostics: diagnostics) { _ in XCTFail("cancelled lookup published") }
        }
        task.cancel()
        await task.value
        XCTAssertTrue(lines.isEmpty)
    }

    func testEntryDiagnosticsKeysAndUtf8StderrBound() {
        var lines: [String] = []
        let diagnostics = ChangesetEntryDiagnostics(record: { lines.append($0) })
        for (host, directory) in [("h1", "/one"), ("h1", "/two"), ("h2", "/one")] {
            for _ in 0..<3 {
                diagnostics.append(host: host, directory: directory, stage: "summary", reason: "decode", route: "files-channel", elapsed: 9,
                    stderr: Data(("password=private /full/path with spaces\n" + String(repeating: "界", count: 150)).utf8))
            }
        }
        XCTAssertEqual(lines.count, 3)
        for line in lines {
            XCTAssertFalse(line.contains("private")); XCTAssertFalse(line.contains("/full/"))
            let excerpt = line.components(separatedBy: "stderr='").last!.dropLast()
            XCTAssertLessThanOrEqual(excerpt.utf8.count, 120)
        }
    }

    func testEntryDiagnosticsSkipOrdinaryFoldersOutsideRepositoriesAndStayBounded() {
        var lines: [String] = []
        let diagnostics = ChangesetEntryDiagnostics(record: { lines.append($0) })
        diagnostics.append(host: "h", directory: "/tmp", stage: "locate", reason: "exit-128", route: "session", elapsed: 3,
            stderr: Data("fatal: not a git repository (or any of the parent directories): .git".utf8))
        XCTAssertTrue(lines.isEmpty)
        // Other locate failures (dubious ownership also exits 128) still record.
        diagnostics.append(host: "h", directory: "/srv", stage: "locate", reason: "exit-128", route: "session", elapsed: 3,
            stderr: Data("fatal: detected dubious ownership".utf8))
        XCTAssertEqual(lines.count, 1)
        for index in 0..<(ChangesetEntryDiagnostics.maximumSeen * 3) {
            diagnostics.append(host: "h", directory: "/d\(index)", stage: "summary", reason: "capped", route: "session", elapsed: 1)
        }
        XCTAssertEqual(lines.count, 1 + ChangesetEntryDiagnostics.maximumSeen * 3)
        // The newest keys stay de-duplicated after the set was trimmed.
        diagnostics.append(host: "h", directory: "/d\(ChangesetEntryDiagnostics.maximumSeen * 3 - 1)", stage: "summary", reason: "capped", route: "session", elapsed: 1)
        XCTAssertEqual(lines.count, 1 + ChangesetEntryDiagnostics.maximumSeen * 3)
    }

    func testComparisonSwapPinsDocumentAndInvalidatesDraftsAndLegacyStateLoads() throws {
        let model = ChangesetReviewHarness.make(scene: "unified")
        XCTAssertTrue(model.canCompare)
        model.compare(with: "refs/heads/main")
        model.readerState.drafts[0].outdated = false
        model.readerState.composer = model.readerState.drafts[0].comment.anchor
        model.readerState.composerText = "keep my quote"
        model.compare(with: "refs/heads/main", swapped: true)
        XCTAssertTrue(model.readerState.drafts.allSatisfy(\.outdated))
        XCTAssertTrue(model.readerState.composerOutdated)
        XCTAssertEqual(model.readerState.composerText, "keep my quote")
        let document = try model.document()
        XCTAssertEqual(document.compareBranch, "refs/heads/main")
        XCTAssertEqual(document.compareTip, model.snapshot?.probe.compareTip)
        XCTAssertEqual(document.compareSwapped, true)
        XCTAssertNotEqual(document.compareTip, document.headCommit)
        let encoded = try JSONEncoder().encode(model.readerState)
        XCTAssertEqual(try JSONDecoder().decode(ChangesetReaderState.self, from: encoded).compareSwapped, true)
        var legacy = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        legacy.removeValue(forKey: "compareSwapped")
        XCTAssertNil(try JSONDecoder().decode(ChangesetReaderState.self, from: JSONSerialization.data(withJSONObject: legacy)).compareSwapped)
        model.compare(with: nil)
        XCTAssertNil(model.readerState.compareSwapped)
        XCTAssertTrue(model.canCompare)
        XCTAssertFalse(ChangesetReviewHarness.make(scene: "detached").canCompare)
    }

    func testThreadBarDirectoriesKeepWorktreesSeparateAndResolveRelativeEdits() {
        XCTAssertEqual(ChangesetThreadEntryView.directories(edits: [
            "/repo/one/a.swift", "/repo/two/b.swift", "/repo/one/c.swift", "src/d.swift"
        ], cwd: "/repo/one"), ["/repo/one", "/repo/one/src", "/repo/two"])
        XCTAssertEqual(ChangesetThreadEntryView.directories(edits: ["a.swift"], cwd: "/repo"), ["/repo"])
    }

    func testThreadBarDirectoriesRejectUnprovenRelativeAndInvalidPaths() {
        XCTAssertEqual(ChangesetThreadEntryView.directories(edits: ["", "~user/x", "src/a", "/bad\0/path"], cwd: nil), [])
        XCTAssertEqual(ChangesetThreadEntryView.directories(edits: ["a"], cwd: "relative"), [])
    }

    func testNavigationIsHiddenOnlyForAVisibleComposer() {
        for agentCenter in [false, true] {
            for hasComposer in [false, true] {
                XCTAssertEqual(ChangesetReviewRules.showsNavigation(agentCenter: agentCenter, hasComposer: hasComposer),
                               !(agentCenter && hasComposer))
            }
        }
    }

    /// Mode, rename and submodule rows change no lines: no "+0 −0".
    func testFileRowCountsHideZeroAndUncountedLines() {
        XCTAssertNil(ChangesetReviewRules.lineCount(0, removed: false))
        XCTAssertNil(ChangesetReviewRules.lineCount(0, removed: true))
        XCTAssertNil(ChangesetReviewRules.lineCount(nil, removed: false))
        XCTAssertNil(ChangesetReviewRules.lineCount(nil, removed: true))
        XCTAssertEqual(ChangesetReviewRules.lineCount(5, removed: false), "+5")
        XCTAssertEqual(ChangesetReviewRules.lineCount(3, removed: true), "−3")
    }

    func testCommentCardHeadingNamesPathLinesAndSide() {
        XCTAssertEqual(ChangesetReviewRules.commentLocation(.init(path: .init("plain.txt"), side: .new, startLine: 2, endLine: 2,
            quotedLines: [.init("two")])), "plain.txt:2")
        XCTAssertEqual(ChangesetReviewRules.commentLocation(.init(path: .init("src/rateLimit.ts"), side: .new, startLine: 54, endLine: 56,
            quotedLines: [.init("a"), .init("b"), .init("c")])), "src/rateLimit.ts:54–56")
        XCTAssertEqual(ChangesetReviewRules.commentLocation(.init(path: .init("a.txt"), side: .old, startLine: 4, endLine: 4,
            quotedLines: [.init("gone")])), "a.txt:4 (−)")
        // A comment on the whole file (binary, mode-only) has no line.
        XCTAssertEqual(ChangesetReviewRules.commentLocation(.init(resourceKind: "git-file", path: .init("logo.png"), startLine: 1, endLine: 1,
            quotedLines: [.init("logo.png")])), "logo.png")
        // Control characters show escaped, as the file list shows them.
        XCTAssertEqual(ChangesetReviewRules.commentLocation(.init(path: .init("a\tb.txt"), side: .new, startLine: 1, endLine: 1,
            quotedLines: [.init("x")])), "a\\tb.txt:1")
    }

    func testGutterMarksFollowTheCommentedSideAndSkipFileAndOutdatedComments() {
        func draft(_ id: String, _ side: ReviewSide?, _ start: Int, _ end: Int, kind: String = "git", outdated: Bool = false) -> ChangesetDraft {
            .init(comment: .init(id: id, anchor: .init(resourceKind: kind, path: .init("f.txt"), side: side, startLine: start, endLine: end,
                quotedLines: [.init("x")]), text: "c"), outdated: outdated)
        }
        let marks = ChangesetReviewRules.commentMarks([draft("range", .new, 2, 3), draft("later", .new, 3, 3), draft("removed", .old, 4, 4),
            draft("file", nil, 1, 1, kind: "git-file"), draft("stale", .new, 7, 7, outdated: true)])
        // The first comment ending on a line marks it; a range marks its last line.
        XCTAssertEqual(marks.new, [3: "range"])
        XCTAssertEqual(marks.old, [4: "removed"])
        func mark(_ kind: ReviewLineKind, old: Int?, new: Int?, side: ReviewSide?) -> String? {
            ChangesetReviewRules.commentMark(marks, kind: kind, oldLine: old, newLine: new, side: side)
        }
        // Unified: a removed line by its old number, an added line by its new one.
        XCTAssertEqual(mark(.deletion, old: 4, new: nil, side: nil), "removed")
        XCTAssertEqual(mark(.addition, old: nil, new: 3, side: nil), "range")
        XCTAssertNil(mark(.addition, old: nil, new: 2, side: nil), "only the range's last line")
        XCTAssertNil(mark(.addition, old: nil, new: 1, side: nil), "a file comment marks no line")
        XCTAssertNil(mark(.addition, old: nil, new: 7, side: nil), "an outdated comment's lines may have moved")
        XCTAssertNil(mark(.deletion, old: 3, new: nil, side: nil), "a removed line never shows a new-side comment")
        // A context line shows a comment from either side in the unified column.
        XCTAssertEqual(mark(.context, old: 4, new: 6, side: nil), "removed")
        XCTAssertEqual(mark(.context, old: 2, new: 3, side: nil), "range")
        // Split cells read only their own side.
        XCTAssertNil(mark(.context, old: 4, new: 6, side: .new))
        XCTAssertEqual(mark(.context, old: 4, new: 6, side: .old), "removed")
        XCTAssertEqual(mark(.context, old: 2, new: 3, side: .new), "range")
        XCTAssertNil(mark(.context, old: 2, new: 3, side: .old))
        XCTAssertEqual(ChangesetReviewRules.commentMarks([]), ChangesetCommentMarks())
    }

    func testSendSheetNamesTheAgentWithItsKindWhenKnown() {
        XCTAssertEqual(ChangesetReviewRules.agentLabel(title: "lead", detail: "Claude Code"), "lead · Claude Code")
        XCTAssertEqual(ChangesetReviewRules.agentLabel(title: "lead", detail: ""), "lead")
        XCTAssertEqual(ChangesetReviewRules.agentLabel(title: "lead", detail: "  "), "lead")
    }

    /// The list row's own viewed control marks that file, not the open one,
    /// and leaves the selection where it was.
    func testListViewedControlMarksItsOwnFileAndKeepsTheSelection() async throws {
        let host = ChangesetTestHost(paths: ["a.txt", "b.txt"])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        let result = try await model.reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [], contents: true)
        model.apply(result)
        let selected = try XCTUnwrap(model.selectedFile)
        let other = try XCTUnwrap(model.files.first { $0.id != selected.id })
        model.markViewed(other)
        XCTAssertTrue(model.isViewed(other))
        XCTAssertFalse(model.isViewed(selected))
        XCTAssertEqual(model.selectedFile?.id, selected.id)
        XCTAssertEqual(model.viewedCount, 1)
        model.markViewed(other)
        XCTAssertFalse(model.isViewed(other))
        XCTAssertEqual(model.viewedCount, 0)
        // Without a file, the open one.
        model.markViewed()
        XCTAssertTrue(model.isViewed(selected))
    }

    /// Peer C-02 (r3–r5, live SSH): with the composer on line 5, a tap on
    /// line 8 of the same hunk started a new comment on line 8. Changes Only
    /// hadn't loaded the file's contents, and extending needed them. The diff
    /// shows every line of 5–8, so the range comes from it; a range across
    /// lines the diff doesn't show still starts over at the tapped line.
    func testRangeExtendsFromTheDiffWhenContentsArentLoaded() async throws {
        let patch = Data(("diff --git a/app.txt b/app.txt\n--- a/app.txt\n+++ b/app.txt\n@@ -2,7 +2,7 @@ app line 1\n" +
            " app line 2\n app line 3\n app line 4\n-app line 5\n+app line 5 changed\n app line 6\n app line 7\n app line 8\n" +
            "@@ -12,3 +12,3 @@ app line 11\n app line 12\n-app line 13\n+app line 13 changed\n app line 14\n").utf8)
        let host = ChangesetTestHost(paths: ["app.txt"], patches: ["app.txt": patch])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        let result = try await model.reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [], contents: false)
        model.apply(result)
        let file = try XCTUnwrap(model.loadedFile)
        XCTAssertNil(file.newContent, "the case under test: Changes Only without contents")
        let lines = file.diff.hunks.flatMap(\.lines)
        func line(new n: Int) throws -> ReviewDiffLine { try XCTUnwrap(lines.first { $0.newLine == n }) }
        XCTAssertTrue(model.selectLine(try line(new: 5)))
        model.selectLine(try line(new: 8))
        let range = try XCTUnwrap(model.readerState.composer)
        XCTAssertEqual(range.startLine, 5)
        XCTAssertEqual(range.endLine, 8)
        XCTAssertEqual(range.quotedLines.map { String(decoding: $0.bytes, as: UTF8.self) },
                       ["app line 5 changed", "app line 6", "app line 7", "app line 8"])
        // Backwards from the end of the range, and the old side keeps its own numbers.
        model.selectLine(try line(new: 3))
        XCTAssertEqual(model.readerState.composer?.startLine, 3)
        XCTAssertEqual(model.readerState.composer?.endLine, 8)
        // Lines 9–11 aren't in the diff: line 12 starts a new comment there.
        model.selectLine(try line(new: 12))
        XCTAssertEqual(model.readerState.composer?.startLine, 12)
        XCTAssertEqual(model.readerState.composer?.endLine, 12)
        let removed = try XCTUnwrap(lines.first { $0.kind == .deletion && $0.oldLine == 5 })
        model.selectLine(removed, side: .old)
        model.selectLine(try XCTUnwrap(lines.first { $0.oldLine == 7 }), side: .old)
        XCTAssertEqual(model.readerState.composer?.side, .old)
        XCTAssertEqual(model.readerState.composer?.quotedLines.map { String(decoding: $0.bytes, as: UTF8.self) },
                       ["app line 5", "app line 6", "app line 7"])
    }

    func testFirstPreparedNoAgentReviewAcceptsNoteOnlyAndRetainsFingerprint() throws {
        let model = ChangesetReviewHarness.make(scene: "no-agent")
        model.readerState.drafts = []
        model.readerState.overallNote = ""
        let prepared = try model.prepareReview(recipientID: nil)
        XCTAssertNil(prepared.recipientID)
        XCTAssertEqual(prepared.fingerprint, model.snapshot?.probe.fingerprint)
        XCTAssertEqual(prepared.document(overallNote: "").preview(overallNote: "").failure, .empty)
        let note = "please check this"
        let document = prepared.document(overallNote: note)
        XCTAssertTrue(document.comments.isEmpty)
        XCTAssertTrue(document.overallComment.hasSuffix(note))
        XCTAssertNotNil(document.preview(overallNote: note).text)
        XCTAssertEqual(prepared.document(overallNote: " \n").preview(overallNote: " \n").failure, .empty)
        model.readerState.overallNote = "old note 👋"
        let withNote = try model.prepareReview(recipientID: "agent")
        XCTAssertFalse(withNote.document(overallNote: "new note").overallComment.contains("old note"))
        XCTAssertTrue(withNote.document(overallNote: "new note").overallComment.hasSuffix("new note"))
    }

    func testInvalidRestoredCommentIsNotReportedAsOversizedDuringAdmission() throws {
        let model = ChangesetReviewHarness.make(scene: "no-agent")
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first { $0.kind == .addition })
        model.selectLine(line)
        var invalid = try XCTUnwrap(model.readerState.composer)
        invalid.startLine = 0
        model.readerState.drafts = [.init(comment: .init(id: "restored", anchor: invalid, text: "old"))]
        model.readerState.composerText = "new comment"
        model.addComment()
        XCTAssertEqual(model.notice, String(localized: "This review contains an invalid comment"))
        XCTAssertEqual(model.readerState.drafts.count, 1)
        XCTAssertNotNil(model.readerState.composer)
    }

    func testPreviewFailureMessagesDistinguishEmptyInvalidVersionAndSize() {
        XCTAssertEqual(ChangesetReviewPreview.Failure.empty.message, String(localized: "Add a comment or note first"))
        XCTAssertEqual(ChangesetReviewPreview.Failure.invalid.message, String(localized: "This review contains an invalid comment"))
        XCTAssertEqual(ChangesetReviewPreview.Failure.unsupportedVersion.message, String(localized: "This review version is not supported"))
        XCTAssertEqual(ChangesetReviewPreview.Failure.tooLarge.message, String(localized: "This review is too large to send"))
    }

    func testKeyboardOverlapReservesOnlySpaceNotAlreadyAvoidedByTheContainer() {
        XCTAssertEqual(ReviewKeyboardLayout.overlap(bottom: 800, keyboardTop: 500, safeBottom: 20), 280)
        XCTAssertEqual(ReviewKeyboardLayout.overlap(bottom: 500, keyboardTop: 500, safeBottom: 0), 0)
        XCTAssertEqual(ReviewKeyboardLayout.overlap(bottom: 800, keyboardTop: 780, safeBottom: 20), 0)
        XCTAssertEqual(ReviewKeyboardLayout.overlap(bottom: 400, keyboardTop: 500, safeBottom: 0), 0)
    }

    func testChangesTabsRoundTripExactRootsAndReuseOnlyTheirHostAndTree() throws {
        let root = ReviewBytes(Data([47, 114, 101, 112, 111, 255, 10]))
        let target = ArtifactsTarget.changeset(host: "host-a", directory: root)
        let decoded = try JSONDecoder().decode(ArtifactsTarget.self, from: JSONEncoder().encode(target))
        XCTAssertEqual(decoded.changesetDirectory, root)
        var state = ArtifactsState()
        for id in ["first", "second"] {
            state = ArtifactsReducer.reduce(state, .open(.init(id: id, hostID: "host-a", hostLabel: "a", target: target,
                title: "repo", newTab: false), nowMillis: 1)).state
        }
        XCTAssertEqual(state.tabs.count, 1)
        state = ArtifactsReducer.reduce(state, .open(.init(id: "other", hostID: "host-b", hostLabel: "b",
            target: .changeset(host: "host-b", directory: root), title: "repo", newTab: false), nowMillis: 2)).state
        XCTAssertEqual(state.tabs.count, 2)
        XCTAssertNil(ArtifactsTarget.change(path: "/file", diff: "patch", summary: "+1").changesetDirectory)
    }

    func testKeyRoutingRespectsTextEntrySystemChordsAndReadOnlyMode() {
        let keys: [(String, ChangesetReviewKey)] = [("j", .nextChange), ("down", .nextChange), ("k", .previousChange), ("up", .previousChange),
            ("]", .nextFile), ("[", .previousFile), ("u", .layout), ("f", .fullFile), ("v", .viewed), ("c", .comment),
            ("home", .fileStart), ("end", .fileEnd)]
        for (key, expected) in keys {
            XCTAssertEqual(ChangesetReviewKey.route(key, editing: false, modified: false, agentCenter: true), expected)
            XCTAssertNil(ChangesetReviewKey.route(key, editing: true, modified: false, agentCenter: true))
            XCTAssertNil(ChangesetReviewKey.route(key, editing: false, modified: true, agentCenter: true))
        }
        XCTAssertNil(ChangesetReviewKey.route("c", editing: false, modified: false, agentCenter: false))
        XCTAssertEqual(ChangesetReviewKey.route("escape", editing: true, modified: false, agentCenter: false), .escape)
        // ⌘↓ and ⌘↑ go to the file's end and start (peer D-11), never while typing.
        XCTAssertEqual(ChangesetReviewKey.route("down", editing: false, modified: true, command: true, agentCenter: true), .fileEnd)
        XCTAssertEqual(ChangesetReviewKey.route("up", editing: false, modified: true, command: true, agentCenter: true), .fileStart)
        XCTAssertNil(ChangesetReviewKey.route("down", editing: true, modified: true, command: true, agentCenter: true))
        XCTAssertNil(ChangesetReviewKey.route("j", editing: false, modified: true, command: true, agentCenter: true))
        XCTAssertNil(ChangesetReviewKey.route("down", editing: false, modified: true, command: false, agentCenter: true), "⌥↓ and ⌃↓ stay the system's")
    }

    func testSchedulingDoesNoWorkHiddenBackgroundedInFlightOrSending() {
        XCTAssertTrue(ChangesetReviewRules.canProbe(visible: true, foreground: true, inFlight: false, sending: false))
        XCTAssertFalse(ChangesetReviewRules.canProbe(visible: false, foreground: true, inFlight: false, sending: false))
        XCTAssertFalse(ChangesetReviewRules.canProbe(visible: true, foreground: false, inFlight: false, sending: false))
        XCTAssertFalse(ChangesetReviewRules.canProbe(visible: true, foreground: true, inFlight: true, sending: false))
        XCTAssertFalse(ChangesetReviewRules.canProbe(visible: true, foreground: true, inFlight: false, sending: true))
        var state = ReviewRefreshPolicy.decide(state: .init(), nowMillis: 0, visible: true).state
        XCTAssertFalse(ReviewRefreshPolicy.decide(state: state, nowMillis: 1, visible: true).probeMetadata)
        state.wasVisible = false
        XCTAssertTrue(ReviewRefreshPolicy.decide(state: state, nowMillis: 1, visible: true).probeMetadata)
        XCTAssertGreaterThan(ReviewRefreshPolicy.decide(state: state, nowMillis: 1, visible: true, failed: true).delayMillis, 1500)
    }

    func testEntryPointsRequireBothRepositoryAndLiveRoute() async throws {
        let host = ChangesetTestHost(), reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let entry = try await reader.entry(directory: .init("/repo"))
        XCTAssertEqual(entry.count, 1)
        XCTAssertTrue(ChangesetReviewRules.entryVisible(repository: entry.repository, live: true))
        XCTAssertFalse(ChangesetReviewRules.entryVisible(repository: nil, live: true))
        XCTAssertFalse(ChangesetReviewRules.entryVisible(repository: entry.repository, live: false))
    }

    func testSameSizeContentReplacementRefreshesButIdenticalProbeDoesNotRefetchRows() async throws {
        let host = ChangesetTestHost(), reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let first = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [])
        let initialDiffs = await host.diffReads
        let unchanged = try await reader.read(directory: .init("/repo"), compare: nil, state: first.refresh, loaded: first.files, requested: nil, reveal: [])
        let repeatedDiffs = await host.diffReads
        XCTAssertEqual(initialDiffs, repeatedDiffs)
        XCTAssertEqual(first.probe.fingerprint, unchanged.probe.fingerprint)
        await host.replace("NEW")
        let second = try await reader.read(directory: .init("/repo"), compare: nil, state: unchanged.refresh, loaded: unchanged.files, requested: nil, reveal: [])
        XCTAssertNotEqual(first.probe.fingerprint, second.probe.fingerprint)
        XCTAssertEqual(second.files[.init("file.txt")]?.diff.hunks.first?.lines.last?.content, ReviewBytes("NEW"))
        let reads = await host.diffReads
        XCTAssertGreaterThan(reads, repeatedDiffs)
    }

    func testViewedMarkClearsAndSelectionFallsBackWhenFileDisappears() async throws {
        let (model, _, result) = try await fixture()
        model.apply(result)
        model.markViewed()
        XCTAssertEqual(model.viewedCount, 1)
        var changed = result
        changed.probe.fingerprint.files[0].signature += "changed"
        model.apply(changed)
        XCTAssertEqual(model.viewedCount, 0)
        var removed = changed
        removed.probe.list.files = []
        removed.probe.fingerprint.files = []
        removed.files = [:]
        model.apply(removed)
        XCTAssertNil(model.readerState.selectedFile)
    }

    func testDraftAndComposerMoveWithQuotesAndRetainOutdatedQuotes() async throws {
        let (model, _, result) = try await fixture()
        model.apply(result)
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first { $0.kind == .addition })
        model.selectLine(line)
        model.readerState.composerText = "keep this"
        model.addComment()
        model.selectLine(line)
        let original = model.readerState.drafts[0].comment.anchor
        model.readerState.viewport = original
        var moved = result
        var file = try XCTUnwrap(result.files[.init("file.txt")])
        file.newContent = Data("prefix\nnew\n".utf8)
        moved.files[.init("file.txt")] = file
        let state = await model.reader.reconcile(model.readerState, result: moved)
        XCTAssertEqual(state.drafts[0].comment.anchor.startLine, 2)
        XCTAssertEqual(state.composer?.startLine, 2)
        file.newContent = Data("replaced\n".utf8); moved.files[.init("file.txt")] = file
        let outdated = await model.reader.reconcile(model.readerState, result: moved)
        XCTAssertTrue(outdated.drafts[0].outdated)
        XCTAssertTrue(outdated.composerOutdated)
        XCTAssertTrue(outdated.viewportOutdated)
        model.apply(moved, reconciled: outdated)
        XCTAssertNil(model.scrollTarget, "missing quotes must not guess a line-number landing")
        XCTAssertEqual(outdated.drafts[0].comment.anchor.quotedLines, original.quotedLines)
    }

    func testSendUsesActualNulTerminatedPathAndOneCorePointer() async throws {
        let (model, host, result) = try await fixture()
        model.apply(result)
        model.readerState.overallNote = "overall"
        let document = try model.document()
        let messages = ChangesetTestMessages()
        try await model.send(document: document, expected: result.probe.fingerprint) { await messages.append($0) }
        let sent = await messages.messages
        XCTAssertEqual(sent, [try ReviewDelivery.pointer(path: "/tmp/review folder/quoted\nname.json")])
        let writes = await host.writeCountValue()
        XCTAssertEqual(writes, 1)
    }

    func testUncertainDeliveryKeepsOneWriteAndOneRecipientAcrossRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-uncertain-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json"), host = ChangesetTestHost()
        let model = makeModel(hostID: "host", directory: .init("/repo"),
            execute: { try await host.execute($0, limit: $1) }, persistenceURL: url)
        model.setVisible(true, foreground: true)
        await model.waitForCurrentRead()
        model.setVisible(false, foreground: true)
        let expected = try XCTUnwrap(model.snapshot?.probe.fingerprint)
        model.readerState.overallNote = "original"
        let document = try model.document()
        do {
            try await model.send(document: document, expected: expected, recipientID: "agent-a") { _, id, reconcile in
                XCTAssertFalse(reconcile)
                let persisted = await ChangesetDraftFile(url: url).load()
                XCTAssertEqual(persisted?.pendingDelivery?.id, id)
                throw DocumentReviewError.uncertainDelivery
            }
            XCTFail("uncertain delivery was cleared")
        } catch is ChangesetSendRefusal {}
        let pending = try XCTUnwrap(model.readerState.pendingDelivery)
        let decoded = try JSONDecoder().decode(ChangesetReaderState.self, from: JSONEncoder().encode(model.readerState))
        XCTAssertEqual(decoded.pendingDelivery, pending)
        XCTAssertEqual(try model.prepareReview(recipientID: "agent-b").recipientID, "agent-a")
        do {
            try await model.send(document: document, expected: expected, recipientID: "agent-b") { _, _, _ in
                XCTFail("retry changed recipients")
            }
            XCTFail("retry changed recipients")
        } catch ChangesetReadError.changed {}
        model.readerState.overallNote = "later draft"
        let pointer = try ReviewDelivery.pointer(path: pending.path)
        try await model.send(document: document, expected: expected, recipientID: "agent-a") { text, id, reconcile in
            XCTAssertEqual(text, pointer)
            XCTAssertEqual(id, pending.id)
            XCTAssertTrue(reconcile)
        }
        XCTAssertNil(model.readerState.pendingDelivery)
        XCTAssertEqual(model.readerState.overallNote, "later draft")
        await model.flushDrafts()
        let persisted = await ChangesetDraftFile(url: url).load()
        XCTAssertNil(persisted?.pendingDelivery)
        let writes = await host.writeCountValue()
        XCTAssertEqual(writes, 1)
    }

    func testCommentOnFileKeepsFileScopeWithChangedLinesLoaded() async throws {
        let (model, _, result) = try await fixture()
        model.apply(result)
        XCTAssertFalse(try XCTUnwrap(model.loadedFile).targets.isEmpty)
        model.commentFile()
        model.readerState.composerText = "file note"
        model.addComment()
        let anchor = try XCTUnwrap(model.document().comments.first?.anchor)
        XCTAssertEqual(anchor.resourceKind, "git-file")
        XCTAssertNil(anchor.side)
        model.commentCurrent()
        XCTAssertNotNil(model.readerState.composer?.side)
    }

    func testFailedWriteNeverEnqueuesAndKeepsDrafts() async throws {
        let (model, host, result) = try await fixture()
        model.apply(result)
        model.readerState.drafts = [.init(comment: .init(id: "a", anchor: .init(path: .init("file.txt"), side: .new,
            startLine: 1, endLine: 1, quotedLines: [.init("new")]), text: "keep"))]
        await host.failWrites()
        let messages = ChangesetTestMessages()
        do {
            try await model.send(document: model.document(), expected: result.probe.fingerprint) { await messages.append($0) }
            XCTFail("failed write was sent")
        } catch {}
        XCTAssertEqual(model.readerState.drafts.count, 1)
        let noMessages = await messages.isEmpty()
        XCTAssertTrue(noMessages)
    }

    func testPreviewFingerprintRejectsEditsBeforeWritingOrSending() async throws {
        let (model, host, result) = try await fixture()
        model.apply(result)
        let document = try model.document()
        await host.replace("NEW")
        let messages = ChangesetTestMessages()
        do {
            try await model.send(document: document, expected: result.probe.fingerprint) { await messages.append($0) }
            XCTFail("a stale review was sent")
        } catch {}
        let writes = await host.writeCountValue()
        XCTAssertEqual(writes, 0)
        let noMessages = await messages.isEmpty()
        XCTAssertTrue(noMessages)
    }

    func testAgentHandoffWaitsForAcceptanceAndPreservesExistingComposer() async throws {
        let presentation = AgentCenterV2Fixture.makeModel(scene: .outgoing)
        let thread = try XCTUnwrap(presentation.selectedThread)
        presentation.setDraft("other text", for: thread.summary.id)
        var dispatched: AgentCenterV2PresentationModel.ComposerSend?
        presentation.onAction = { action in
            guard case .send(let send) = action else { return }
            dispatched = send
            XCTAssertTrue(presentation.isChangesetSend(send))
            XCTAssertTrue(send.queueWhenWorking)
            presentation.completeChangesetSend(send, result: .success(()))
            presentation.finishSend(send)
        }
        try await presentation.submitChangesetReview("Review comments: pointer", to: thread.summary.id)
        XCTAssertEqual(dispatched?.text, "Review comments: pointer")
        XCTAssertEqual(presentation.draftBinding(for: thread.summary.id), "other text")
    }

    func testAgentRefusalReturnsFailureInsteadOfClearingReview() async throws {
        let presentation = AgentCenterV2Fixture.makeModel(scene: .outgoing)
        let thread = try XCTUnwrap(presentation.selectedThread)
        presentation.onAction = { if case .send(let send) = $0 { presentation.finishSend(send) } }
        do { try await presentation.submitChangesetReview("Review comments: pointer", to: thread.summary.id); XCTFail("refused handoff succeeded") }
        catch {}
        XCTAssertNil(presentation.pendingSends[thread.summary.id])
    }

    func testDraftPersistenceKeepsRemovedSideQuotesAndLayout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = ChangesetDraftFile(url: root.appendingPathComponent("state.json"))
        _ = await file.load()
        var state = ChangesetReaderState(); state.split = true; state.wrap = false
        state.drafts = [.init(comment: .init(id: "removed", anchor: .init(path: .init("a"), side: .old, startLine: 4,
            endLine: 4, quotedLines: [.init(Data([255, 13]))]), text: "quote"), outdated: true)]
        await file.save(state)
        let restored = await file.load()
        XCTAssertEqual(restored, state)
    }

    func testRevealingRestoredSelectedFileKeepsComposerAndReadingAnchor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-reveal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let quote = ReviewAnchor(path: .init("file.txt"), side: .old, startLine: 1, endLine: 1, quotedLines: [.init("old")])
        var state = ChangesetReaderState()
        state.selectedFile = .init("file.txt"); state.composer = quote; state.composerText = "unfinished"
        state.composerOutdated = true; state.viewport = quote
        let file = ChangesetDraftFile(url: url)
        await file.save(state)
        let host = ChangesetTestHost()
        let model = makeModel(hostID: "host", directory: .init("/repo"),
            execute: { try await host.execute($0, limit: $1) }, persistenceURL: url)
        model.setVisible(true, foreground: true)
        await model.waitForCurrentRead()
        model.setVisible(false, foreground: true)
        XCTAssertFalse(model.showFile, "compact starts at the restored file list")
        let restored = model.readerState
        model.select(.init("file.txt"))
        XCTAssertTrue(model.showFile)
        XCTAssertEqual(model.readerState, restored)
        XCTAssertEqual(model.readerState.composerText, "unfinished")
        XCTAssertEqual(model.readerState.viewport, quote)
        model.select(.init("other.txt"))
        XCTAssertNil(model.readerState.composer); XCTAssertNil(model.readerState.viewport)
        XCTAssertEqual(model.readerState.composerText, "")
        // The unfinished comment waits with its file (iPad: a file row behind
        // the popover takes the tap) and comes back, text and all, as on Android.
        XCTAssertEqual(model.readerState.parked?.map(\.path), [.init("file.txt")])
        model.select(.init("file.txt"))
        XCTAssertEqual(model.readerState.composer, quote)
        XCTAssertEqual(model.readerState.composerText, "unfinished")
        XCTAssertTrue(model.readerState.composerOutdated)
        XCTAssertNil(model.readerState.parked)
        // An empty composer isn't parked.
        model.readerState.composerText = "  "
        model.select(.init("other.txt"))
        XCTAssertNil(model.readerState.composer); XCTAssertNil(model.readerState.parked)
        // A phone's Back to Files parks the open comment; the same file brings it back.
        model.select(.init("file.txt")); model.readerState.composer = quote; model.readerState.composerText = "phone note"
        model.readerState.composerOutdated = false
        model.parkOpenComposer()
        XCTAssertNil(model.readerState.composer); XCTAssertEqual(model.readerState.parked?.map(\.text), ["phone note"])
        model.select(.init("file.txt"))
        XCTAssertEqual(model.readerState.composerText, "phone note"); XCTAssertNil(model.readerState.parked)
        // A new comparison base outdates parked comments as it does drafts.
        model.select(.init("other.txt"))
        model.compare(with: "main")
        XCTAssertEqual(model.readerState.parked?.map(\.outdated), [true])
        await model.flushDrafts()
    }

    /// Parked comments keep the whole review under its 1 MiB save limit: the
    /// oldest go first, by count or by size, never the one just parked.
    func testParkedCommentsAreCappedByCountAndSize() {
        func entry(_ i: Int, text: Int = 10) -> ChangesetParkedComposer {
            .init(path: .init("f\(i).txt"), anchor: .init(path: .init("f\(i).txt"), startLine: 1, endLine: 1, quotedLines: [.init("x")]),
                  text: String(repeating: "a", count: text), outdated: false)
        }
        let many = (0..<80).map { entry($0) }
        XCTAssertEqual(ChangesetParkedComposer.capped(many).map(\.path), many.suffix(64).map(\.path))
        let big = (0..<6).map { entry($0, text: 60_000) }
        let kept = ChangesetParkedComposer.capped(big)
        XCTAssertEqual(kept.map(\.path), big.suffix(4).map(\.path))
        XCTAssertLessThanOrEqual(kept.reduce(0) { $0 + $1.estimatedBytes }, ChangesetParkedComposer.byteBudget)
        let huge = [entry(0), entry(1, text: 400_000)]
        XCTAssertEqual(ChangesetParkedComposer.capped(huge).map(\.path), [.init("f1.txt")], "the newest stays even alone over budget")
    }

    /// A review saved before parked comments existed still decodes.
    func testReaderStateWithoutParkedCommentsStillDecodes() throws {
        var state = ChangesetReaderState(); state.composerText = "kept"
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        object.removeValue(forKey: "parked")
        let decoded = try JSONDecoder().decode(ChangesetReaderState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.composerText, "kept"); XCTAssertNil(decoded.parked)
    }

    func testUnreadableDraftFileFencesWritesAndSuccessfulRestoreReleasesFence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-unreadable-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let sentinel = url.appendingPathComponent("keep")
        try Data("protected".utf8).write(to: sentinel)
        let file = ChangesetDraftFile(url: url)
        let unavailable = await file.load()
        XCTAssertNil(unavailable)
        let pending = await file.restorePending
        XCTAssertTrue(pending)
        await file.save(.init(), revision: 20)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("protected".utf8))
        try FileManager.default.removeItem(at: url)
        var saved = ChangesetReaderState(); saved.composerText = "restored text"
        try JSONEncoder().encode(saved).write(to: url)
        let restored = await file.load()
        XCTAssertEqual(restored, saved)
        let recovered = await file.restorePending
        XCTAssertFalse(recovered)
        saved.composerText = "new edit"
        await file.save(saved, revision: 21)
        let edited = await file.load()
        XCTAssertEqual(edited, saved)
    }

    func testModelRetriesUnreadableDraftsBeforePublishingOrSavingEmptyState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-retry-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let host = ChangesetTestHost()
        let model = makeModel(hostID: "host", directory: .init("/repo"),
            execute: { try await host.execute($0, limit: $1) }, persistenceURL: url)
        model.setVisible(true, foreground: true)
        // Observe the actual failed read before releasing storage; elapsed time
        // alone must not let this test bypass its restore-failure scenario.
        let deadline = Date().addingTimeInterval(2)
        var pending = await model.harnessRestorePending
        while !pending && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            pending = await model.harnessRestorePending
        }
        XCTAssertTrue(pending)
        XCTAssertNil(model.snapshot)
        await model.flushDrafts()
        var directory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &directory))
        XCTAssertTrue(directory.boolValue)
        try FileManager.default.removeItem(at: url)
        var saved = ChangesetReaderState(); saved.composerText = "recover me"
        try JSONEncoder().encode(saved).write(to: url)
        await model.waitForCurrentRead()
        XCTAssertEqual(model.readerState.composerText, "recover me")
        XCTAssertNotNil(model.snapshot)
        model.setVisible(false, foreground: true)
        await model.flushDrafts()
    }

    func testGeneratedFilesLayoutWidthsAndStatusLabels() throws {
        let model = ChangesetReviewHarness.make(scene: "lockfile")
        XCTAssertTrue(ChangesetReviewRules.collapsed(try XCTUnwrap(model.selectedFile)))
        let large = ChangesetReviewHarness.make(scene: "oversized")
        XCTAssertFalse(large.isCollapsed(try XCTUnwrap(large.selectedFile)), "size and missing full contents never collapse an ordinary file")
        XCTAssertFalse(ChangesetReviewRules.canSplit(width: 390))
        XCTAssertTrue(ChangesetReviewRules.canSplit(width: 844))
        for (change, glyph) in [("added", "A"), ("deleted", "D"), ("renamed", "R"), ("copied", "C"), ("untracked", "?"), ("conflicted", "!"), ("modified", "M")] {
            XCTAssertEqual(ChangesetReviewRules.statusGlyph(change), glyph)
        }
    }

    /// Walking a long list to a row steps a screenful from the rows shown.
    func testLongListStepsFromShownRowsTowardTheTarget() {
        func step(_ shown: [Int], _ target: Int) -> String? {
            ChangesetReviewRules.listStep(shown: shown, target: target).map { "\($0.index) \($0.forward)" }
        }
        XCTAssertNil(step([600, 601, 602], 601))
        XCTAssertEqual(step([], 42), "42 true")
        XCTAssertEqual(step(Array(557...566), 605), "576 true")
        XCTAssertEqual(step(Array(590...599), 605), "605 true")
        XCTAssertEqual(step(Array(40...49), 5), "30 false")
        XCTAssertEqual(step(Array(10...19), 5), "5 false")
    }

    func testFileTreeCompactsSingleDirectoryChainsAndSortsDirectoriesBeforeFiles() {
        let paths = ["A.txt", "Zeta/b.swift", "apps/main/src/d.swift", "Zeta/A.swift", "apps/main/src/b.swift"]
        let tree = ChangesetFileTree(treeFiles(paths))
        XCTAssertEqual(tree.rows.map(\.name), ["apps/main/src", "b.swift", "d.swift", "Zeta", "A.swift", "b.swift", "A.txt"])
        XCTAssertEqual(tree.rows.map(\.depth), [0, 1, 1, 0, 1, 1, 0])
        XCTAssertEqual(tree.fileOrder.map(\.text), ["apps/main/src/b.swift", "apps/main/src/d.swift", "Zeta/A.swift", "Zeta/b.swift", "A.txt"])
    }

    func testFileTreeStepsThroughCollapsedFoldersAndRevealsAllAncestors() throws {
        let tree = ChangesetFileTree(treeFiles(["z.txt", "a/child/x.txt", "a/local.txt"]))
        var collapsed: Set<ReviewBytes> = [.init("a"), .init("a/child")]
        XCTAssertEqual(tree.visibleRows(collapsed: collapsed).map(\.name), ["a", "z.txt"])
        let next = try XCTUnwrap(tree.step(from: .init("z.txt"), forward: true))
        XCTAssertEqual(next.text, "a/child/x.txt")
        XCTAssertEqual(tree.step(from: next, forward: false)?.text, "z.txt")
        XCTAssertEqual(tree.step(from: next, forward: true)?.text, "a/local.txt")
        // Change steps cross files in the same order but stop at the ends.
        XCTAssertNil(tree.neighbour(of: .init("z.txt"), forward: true))
        XCTAssertNil(tree.neighbour(of: next, forward: false))
        XCTAssertEqual(tree.neighbour(of: next, forward: true)?.text, "a/local.txt")
        XCTAssertEqual(tree.neighbour(of: .init("z.txt"), forward: false)?.text, "a/local.txt")
        tree.reveal(next, in: &collapsed)
        XCTAssertTrue(collapsed.isEmpty)
        XCTAssertEqual(tree.visibleRows(collapsed: collapsed).map(\.name), ["a", "child", "x.txt", "local.txt", "z.txt"])
    }

    func testFileTreeAppendedPageSplitsCompactedChainAndPreservesFolderIdentity() {
        let first = ["src/main/nested/z.txt", "readme"]
        let provisional = ChangesetFileTree(treeFiles(first))
        let appended = ChangesetFileTree(treeFiles(first + ["src/main/nested/A.txt", "src/README", "src/extra/b.txt"]))
        XCTAssertEqual(provisional.rows.first?.name, "src/main/nested")
        XCTAssertEqual(appended.rows.first?.name, "src")
        XCTAssertEqual(appended.rows.first?.id, provisional.rows.first?.id)
        XCTAssertEqual(appended.fileOrder.map(\.text),
                       ["src/extra/b.txt", "src/main/nested/A.txt", "src/main/nested/z.txt", "src/README", "readme"])
        XCTAssertEqual(appended.visibleRows(collapsed: [.init("src")]).map(\.name), ["src", "readme"])
    }

    private func treeFiles(_ paths: [String]) -> [ReviewFileSummary] {
        let status = ChangesetParsers.status(Data(paths.map { "? " + $0 + "\0" }.joined().utf8))
        return ChangesetPresentation.fileList(status: status, stats: [], diff: nil, hasHead: true).files
    }

    func testDenseDiffFoldsOnlyGapsImmediatelyBeforeHunksAndInsertsCardWithStableIdentity() {
        let rows = [
            ChangesetDisplayRow(id: "leading-gap", gapCount: 10),
            ChangesetDisplayRow(id: "hunk", header: "@@ -11 +11 @@"),
            ChangesetDisplayRow(id: "line"),
            ChangesetDisplayRow(id: "trailing-gap", gapCount: 5)
        ]
        let compact = ChangesetDiffItems(rows: rows, dense: false, cardIndex: nil)
        guard case let .row(compactGap, _) = compact[0].content else { return XCTFail("compact gap was folded") }
        XCTAssertEqual(compactGap.gapCount, 10)
        let dense = ChangesetDiffItems(rows: rows, dense: true, cardIndex: 3)
        XCTAssertEqual(dense.map(\.id), ["leading-gap", "hunk", "line", ChangesetDiffItems.cardID, "trailing-gap"])
        guard case .foldedGap = dense[0].content else { return XCTFail("leading gap should fold into the hunk") }
        guard case let .row(hunk, leadingGap) = dense[1].content else { return XCTFail("missing hunk") }
        XCTAssertEqual(hunk.header, "@@ -11 +11 @@")
        XCTAssertEqual(leadingGap?.id, "leading-gap")
        guard case .card = dense[3].content else { return XCTFail("card should follow the selected line") }
        guard case let .row(trailingGap, _) = dense[4].content else { return XCTFail("trailing gap should stand alone") }
        XCTAssertEqual(trailingGap.gapCount, 5)
        let moved = ChangesetDiffItems(rows: rows, dense: true, cardIndex: 0)
        XCTAssertEqual(moved[0].id, dense[3].id)
    }

    /// Tabs and newlines in names are drawn escaped, not as a gap or a cut row.
    func testFileRowsShowControlCharactersInPathsEscaped() {
        XCTAssertEqual(ChangesetReviewRules.displayPath("src/plain.txt"), "src/plain.txt")
        XCTAssertEqual(ChangesetReviewRules.displayPath("renamed\tnew.txt"), "renamed\\tnew.txt")
        XCTAssertEqual(ChangesetReviewRules.displayPath("a\nb\rc"), "a\\nb\\rc")
        XCTAssertEqual(ChangesetReviewRules.displayPath("bell\u{07}"), "bell\u{2407}")
        XCTAssertEqual(ChangesetReviewRules.displayPath("del\u{7F}"), "del\u{2421}")
        XCTAssertEqual(ChangesetReviewRules.displayPath("café/ünï"), "café/ünï")
    }

    func testComparisonGitlinksStayMetadataOnlyWithoutStatus() throws {
        let patch = Data("diff --git a/sub b/sub\nindex aaaaaaa..bbbbbbb 160000\n--- a/sub\n+++ b/sub\n@@ -1 +1 @@\n-Subproject commit aaaaaaa\n+Subproject commit bbbbbbb\n".utf8)
        let diff = ChangesetParsers.diff(patch)
        let file = try XCTUnwrap(diff.files.first)
        let list = ChangesetPresentation.fileList(status: nil, stats: [], diff: diff, hasHead: true)
        XCTAssertTrue(ChangesetReviewRules.isSubmodule(diff: file, summary: try XCTUnwrap(list.files.first)))
    }

    func testUnchangedLineDraftKeepsItsGapOpenAcrossLayouts() async throws {
        let model = ChangesetReviewHarness.make(scene: "gap")
        await model.waitForCurrentRead()
        XCTAssertTrue(model.rows(split: false).contains { $0.gapCount > 0 })
        let line = try XCTUnwrap(model.loadedFile?.full?.first { $0.old?.oldLine == 10 }?.old)
        model.selectLine(line, side: .old)
        model.readerState.composerText = "keep this context"
        model.addComment()
        model.expandedGaps = []
        await model.waitForCurrentRead()
        XCTAssertTrue(model.rows(split: true).contains { $0.old?.oldLine == 10 })
        XCTAssertTrue(model.rows(split: false).contains { $0.old?.oldLine == 10 && $0.new?.newLine == 10 })
    }

    func testExplicitOpenFileWinsOverSavedSelectionAfterRestoration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-open-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let file = ChangesetDraftFile(url: url)
        _ = await file.load()
        var state = ChangesetReaderState(); state.selectedFile = .init("saved.txt")
        await file.save(state)
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { _, _ in throw FileBridgeError.notConnected }, persistenceURL: url)
        model.openAt(file: .init("wanted.txt"), agent: "origin")
        model.setVisible(true, foreground: true)
        await model.waitForCurrentRead()
        XCTAssertEqual(model.readerState.selectedFile, .init("wanted.txt"))
        XCTAssertEqual(model.selectedAgent, "origin")
        model.setVisible(false, foreground: true)
        await model.flushDrafts()
    }

    func testOneReadInFlightAndHidingCancelsPublication() async throws {
        let gate = ChangesetTestGate()
        let host = ChangesetTestHost()
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { command, limit in
            await gate.enter()
            return try await host.execute(command, limit: limit)
        })
        model.setVisible(true, foreground: true)
        await gate.waitUntilEntered()
        model.refresh(force: true)
        model.refresh(force: true)
        model.setVisible(false, foreground: true)
        await gate.release()
        await model.waitForCurrentRead()
        XCTAssertNil(model.snapshot)
        let calls = await gate.calls
        XCTAssertEqual(calls, 1, "hidden pending refreshes must not start a second read")
        XCTAssertFalse(model.loading)
    }

    /// Peer C-14: a 17 KB comment kept Add enabled and did nothing. The cap is
    /// on UTF-8 bytes; over it the composer says why and Add stays off.
    func testCommentOverTheSizeCapIsRefusedAndKeptInTheComposer() async throws {
        XCTAssertFalse(ChangesetReviewRules.commentTooLong(String(repeating: "x", count: 16_384)))
        XCTAssertTrue(ChangesetReviewRules.commentTooLong(String(repeating: "x", count: 16_385)))
        XCTAssertTrue(ChangesetReviewRules.commentTooLong(String(repeating: "é", count: 8_193)))
        let (model, _, result) = try await fixture()
        model.apply(result)
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first { $0.kind == .addition })
        model.selectLine(line)
        model.readerState.composerText = String(repeating: "y", count: 17_410)
        model.addComment()
        XCTAssertTrue(model.readerState.drafts.isEmpty)
        XCTAssertNotNil(model.readerState.composer)
        XCTAssertEqual(model.readerState.composerText.utf8.count, 17_410)
    }

    func testCommentAdmissionChecksWholeEncodedDocumentAndKeepsOverflowComposer() async throws {
        let (model, _, result) = try await fixture()
        model.apply(result)
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first { $0.kind == .addition })
        for _ in 0..<3 {
            model.selectLine(line)
            model.readerState.composerText = String(repeating: "x", count: 16_384)
            model.addComment()
        }
        XCTAssertEqual(model.readerState.drafts.count, 3)
        model.selectLine(line)
        model.readerState.composerText = String(repeating: "x", count: 16_384)
        let anchor = model.readerState.composer
        model.addComment()
        XCTAssertEqual(model.readerState.drafts.count, 3)
        XCTAssertEqual(model.readerState.composer, anchor)
        XCTAssertEqual(model.readerState.composerText.utf8.count, 16_384)
        XCTAssertEqual(model.notice, String(localized: "This review is too large to send"))
        XCTAssertNoThrow(try model.document().json())
        // JSON escaping and the overall note participate in the same budget.
        model.readerState.overallNote = String(repeating: "\n", count: 32_768)
        model.readerState.composerText = "small comment"
        model.addComment()
        XCTAssertEqual(model.readerState.drafts.count, 3)
        XCTAssertEqual(model.readerState.composerText, "small comment")
    }

    func testRawExecCancellationWaitsForCloseAndWorkerExit() async throws {
        let operation = ChangesetRawExec.Operation(maximumBytes: 10)
        let closing = ChangesetTestGate(), worker = ChangesetTestGate()
        var returned = false
        let caller = Task {
            defer { returned = true }
            return try await operation.run {
                _ = await operation.accept(close: { await closing.enter() })
                await worker.enter()
            }
        }
        await worker.waitUntilEntered()
        operation.finish(.failure(CancellationError()))
        await closing.waitUntilEntered()
        XCTAssertFalse(returned)
        await closing.release()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(returned, "channel close alone must not release admission before the worker exits")
        await worker.release()
        do { _ = try await caller.value; XCTFail("cancelled operation succeeded") } catch {}
        XCTAssertTrue(returned)
    }

    func testRawExecHungCleanupReleasesAdmissionAtBoundedDeadline() async throws {
        let operation = ChangesetRawExec.Operation(maximumBytes: 10, cleanupTimeout: .milliseconds(10))
        let closing = ChangesetTestGate(), worker = ChangesetTestGate()
        let caller = Task {
            try await operation.run {
                _ = await operation.accept(close: { await closing.enter() })
                await worker.enter()
            }
        }
        await worker.waitUntilEntered()
        operation.finish(.failure(CancellationError()))
        await closing.waitUntilEntered()
        do { _ = try await caller.value; XCTFail("cancelled operation succeeded") } catch {}
        await closing.release(); await worker.release()
    }

    func testClosingReviewEvictsSnapshotAndReopeningWaitsForDraftFlush() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-close-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtifactsStore(stateFile: ArtifactsStateFile(directory: root))
        let hostID = UUID()
        store.syncHosts([ArtifactsHostDirectoryEntry(id: hostID, label: "host")])
        let request = ArtifactOpenRequest(hostID: hostID, target: .changes(directory: .init("/repo"), file: nil, agent: nil), origin: .files)
        let firstID = try XCTUnwrap(store.open(request))
        let first = try XCTUnwrap(store.changesetReview(firstID))
        first.setVisible(true, foreground: true)
        await first.waitForCurrentRead()
        first.readerState.composerText = "unsubmitted text"
        first.readerState.composer = .init(path: .init("file.txt"), side: .old, startLine: 1, endLine: 1, quotedLines: [.init("old")])
        first.readerState.composerOutdated = true
        store.close(firstID)
        let secondID = try XCTUnwrap(store.open(request))
        let second = try XCTUnwrap(store.changesetReview(secondID))
        XCTAssertFalse(first === second)
        second.setVisible(true, foreground: true)
        await second.waitForCurrentRead()
        XCTAssertEqual(second.readerState.composerText, "unsubmitted text")
        XCTAssertEqual(second.readerState.composer, first.readerState.composer)
        XCTAssertTrue(second.readerState.composerOutdated)
        store.closeAll(hostID: hostID.uuidString)
        let thirdID = try XCTUnwrap(store.open(request))
        let third = try XCTUnwrap(store.changesetReview(thirdID))
        XCTAssertFalse(second === third)
        third.setVisible(true, foreground: true)
        await third.waitForCurrentRead()
        XCTAssertEqual(third.readerState.composerText, "unsubmitted text")
        third.setVisible(false, foreground: true)
        await third.flushDrafts()
    }

    func testOldSideRenamedCommentUsesOldPathThroughReconciliation() async throws {
        let (model, _, initial) = try await fixture()
        var result = initial
        var file = try XCTUnwrap(result.files.removeValue(forKey: .init("file.txt")))
        file.diff.oldPath = .init("before.txt"); file.diff.newPath = .init("after.txt")
        result.files[.init("after.txt")] = file
        result.probe.list.files[0].path = .init("after.txt")
        result.probe.list.files[0].originalPath = .init("before.txt")
        result.probe.list.files[0].change = "renamed"
        model.apply(result)
        let removed = try XCTUnwrap(file.diff.hunks.first?.lines.first { $0.kind == .deletion })
        model.selectLine(removed, side: .old)
        XCTAssertEqual(model.readerState.composer?.path, .init("before.txt"))
        XCTAssertEqual(model.readerState.composer?.startLine, removed.oldLine)
        model.readerState.composerText = "old path comment"
        model.addComment()
        let reconciled = await model.reader.reconcile(model.readerState, result: result)
        XCTAssertEqual(reconciled.drafts[0].comment.anchor.path, .init("before.txt"))
        XCTAssertFalse(reconciled.drafts[0].outdated)
        model.apply(result, reconciled: reconciled)
        XCTAssertEqual(model.selectedDrafts.count, 1)
        let added = try XCTUnwrap(file.diff.hunks.first?.lines.first { $0.kind == .addition })
        model.selectLine(added, side: .new)
        XCTAssertEqual(model.readerState.composer?.path, .init("after.txt"))
    }

    /// Peer r22: a live review (reconciled against saved state) opened on Git's
    /// first path, below every folder in the wide tree. Wide layouts open the
    /// tree's first file; phones keep Git's order.
    func testReconciledReviewOpensOnTheTreesFirstFileWhenStepsFollowTheTree() async throws {
        let (model, _, initial) = try await fixture()
        var result = initial
        var first = result.probe.list.files[0], nested = first
        first.path = .init("A.txt"); nested.path = .init("z/B.txt")
        result.probe.list.files = [first, nested]
        for followsTree in [true, false] {
            model.stepsFollowTree = followsTree
            model.readerState.selectedFile = nil
            // While the first read is still loading nothing is chosen yet; the
            // screen already shows the file the read will settle on, so a
            // comment started then can't move to another file.
            model.apply(result, reconciled: model.readerState, updatingPage: true)
            XCTAssertNil(model.readerState.selectedFile)
            XCTAssertEqual(model.selectedFile?.path, .init(followsTree ? "z/B.txt" : "A.txt"))
            let reconciled = await model.reader.reconcile(model.readerState, result: result)
            model.apply(result, reconciled: reconciled)
            XCTAssertEqual(model.readerState.selectedFile, .init(followsTree ? "z/B.txt" : "A.txt"))
        }
        // A file that is still in the change set stays selected.
        model.stepsFollowTree = true
        model.readerState.selectedFile = .init("A.txt")
        model.apply(result, reconciled: await model.reader.reconcile(model.readerState, result: result))
        XCTAssertEqual(model.readerState.selectedFile, .init("A.txt"))
    }

    func testLayoutRestoresOldSideViewportByContentAnchor() async throws {
        let (model, _, result) = try await fixture()
        model.apply(result)
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first { $0.kind == .deletion })
        model.selectLine(line, side: .old)
        let unified = try XCTUnwrap(model.viewportRowID(split: false))
        let split = try XCTUnwrap(model.viewportRowID(split: true))
        XCTAssertNotEqual(unified, split, "paired replacements use a different destination row identity")
        XCTAssertEqual(model.rows(split: true).first { $0.id == split }?.old?.content, line.content)
        XCTAssertEqual(model.viewportRowID(split: false), unified)
        model.readerState.viewport?.quotedLines = [.init("missing quote")]
        XCTAssertNil(model.viewportRowID(split: true), "never guess a row from stale numeric coordinates")
        model.readerState.viewportOutdated = true
        XCTAssertNil(model.viewportRowID(split: false))
    }

    func testClosingUnopenedSuccessorKeepsThePriorFlushFence() async throws {
        let gate = ChangesetTestGate()
        let previousClose = Task { await gate.enter() }
        await gate.waitUntilEntered()
        // A hidden reopened tab has not started restoreTask yet. Its close must
        // still preserve the previous owner's pending persistence/read barrier.
        let successor = makeModel(hostID: "host", directory: .init("/repo"),
            execute: { _, _ in throw FileBridgeError.notConnected }, restoreAfter: previousClose)
        var returned = false
        let close = Task { await successor.finishClosing(); returned = true }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(returned)
        await gate.release()
        await close.value
        XCTAssertTrue(returned)
    }

    func testClosingDuringSendFlushesOnlyAfterDeliverySettles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-send-close-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let host = ChangesetTestHost(), delivery = ChangesetTestGate()
        let model = makeModel(hostID: "host", directory: .init("/repo"),
            execute: { try await host.execute($0, limit: $1) }, persistenceURL: url)
        model.setVisible(true, foreground: true)
        await model.waitForCurrentRead()
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first { $0.kind == .addition })
        model.selectLine(line); model.readerState.composerText = "delivered comment"; model.addComment()
        let expected = try XCTUnwrap(model.snapshot?.probe.fingerprint)
        let document = try model.document()
        let send = Task { try await model.send(document: document, expected: expected) { _ in await delivery.enter() } }
        await delivery.waitUntilEntered()
        model.setVisible(false, foreground: true)
        var closed = false
        let close = Task { await model.finishClosing(); closed = true }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(closed)
        await delivery.release()
        try await send.value
        await close.value
        let saved = await ChangesetDraftFile(url: url).load()
        XCTAssertEqual(saved?.drafts.count, 0, "reopening must not restore drafts from a successful in-flight Send")
    }

    func testProbeBoundsConcurrencyAndMatchesSerialFingerprint() async throws {
        // Multiple untracked files exercise ordered raw-numstat concatenation too.
        let host = ChangesetTestHost(paths: ["z.txt", "file.txt", "b.txt", "a.txt", "u.txt", "v.txt"],
                                     untracked: ["u.txt", "v.txt"], delay: .milliseconds(30))
        let concurrent = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let parallel = try await concurrent.probe(directory: .init("/repo"), compare: nil)
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.count, 8)
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 1)
        XCTAssertEqual(recording.operations.filter { $0 == "untrackedNumstats" }.count, 1)
        XCTAssertEqual(recording.operations.filter { $0 == "fingerprints" }.count, 1)
        XCTAssertTrue((2...3).contains(recording.peak))
        await host.resetRecording()
        let serial = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) }, probeConcurrency: 1)
        let baseline = try await serial.probe(directory: .init("/repo"), compare: nil)
        let serialRecording = await host.recording()
        XCTAssertEqual(serialRecording.peak, 1)
        XCTAssertEqual(parallel.fingerprint, baseline.fingerprint)
        XCTAssertEqual(parallel.stats, baseline.stats)
        XCTAssertEqual(parallel.list.files.map(\.path), baseline.list.files.map(\.path))
    }

    func testCappedProbeBatchesShrinkWithoutChangingFingerprint() async throws {
        let host = ChangesetTestHost(paths: ["a.txt", "b.txt", "u.txt"], untracked: ["u.txt"], delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let expected = try await reader.probe(directory: .init("/repo"), compare: nil)
        await host.resetRecording(); await host.capBatchesAbove(1)
        let actual = try await reader.probe(directory: .init("/repo"), compare: nil)
        let recording = await host.recording()
        XCTAssertEqual(actual.fingerprint, expected.fingerprint)
        XCTAssertEqual(actual.stats, expected.stats)
        XCTAssertGreaterThan(recording.operations.filter { $0 == "fingerprints" }.count, 1)
        XCTAssertLessThanOrEqual(recording.peak, 3)
    }

    func testEntryCountsOverlapCommandsWithThreeCommandLimitAndExcludeNestedWorktrees() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "u.txt", "v.txt", "w.txt", "z.txt", "nested/tracked.txt", "nested/untracked.txt"],
                                     untracked: ["u.txt", "v.txt", "w.txt", "z.txt", "nested/untracked.txt"],
                                     delay: .milliseconds(30), nestedWorktrees: ["/repo/nested"])
        await host.overrideOutput("untrackedNumstat:z.txt", Data("-\t-\tz.txt\0".utf8))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let entry = try await reader.entry(directory: .init("/repo"), includeCounts: true)
        let recording = await host.recording()
        XCTAssertEqual(entry.repository.worktree, .init("/repo"))
        XCTAssertEqual(entry.count, 5)
        XCTAssertEqual(entry.additions, 4)
        XCTAssertEqual(entry.deletions, 1)
        XCTAssertEqual(recording.operations.count, 5)
        XCTAssertEqual(recording.operations.filter { $0 == "untrackedNumstats" }.count, 1)
        XCTAssertEqual(recording.peak, 2)
        XCTAssertEqual(recording.active, 0)
        let worktreesEnd = try XCTUnwrap(recording.events.firstIndex(of: "end:worktrees"))
        XCTAssertLessThan(try XCTUnwrap(recording.events.firstIndex(of: "start:status")), worktreesEnd)
        XCTAssertLessThan(try XCTUnwrap(recording.events.firstIndex(of: "start:numstat")), worktreesEnd)
        XCTAssertEqual(recording.operations.filter { $0 == "untrackedNumstats" }.count, 1)
    }

    func testEntryWithoutCountsOverlapsStatusAndWorktreesOnly() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "u.txt"], untracked: ["u.txt"], delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let entry = try await reader.entry(directory: .init("/repo"))
        let recording = await host.recording()
        XCTAssertEqual(entry.count, 2)
        XCTAssertNil(entry.additions)
        XCTAssertNil(entry.deletions)
        XCTAssertEqual(recording.operations.count, 3)
        XCTAssertEqual(Set(recording.operations), ["locate", "status", "worktrees"])
        XCTAssertEqual(recording.peak, 2)
    }

    func testEntryConcurrentFailuresKeepSerialErrorPrecedence() async throws {
        let host = ChangesetTestHost(delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        await host.overrideOutput("status", Data("invalid".utf8))
        await host.failOperation("worktrees")
        do {
            _ = try await reader.entry(directory: .init("/repo"), includeCounts: true)
            XCTFail("malformed status succeeded")
        } catch ChangesetReadError.incomplete {} catch { XCTFail("unexpected error: \(error)") }
        await host.overrideOutput("status", nil)
        await host.overrideOutput("worktrees", Data("invalid".utf8))
        await host.failOperation("numstat")
        do {
            _ = try await reader.entry(directory: .init("/repo"), includeCounts: true)
            XCTFail("malformed worktrees succeeded")
        } catch ChangesetError.malformedOutput {} catch { XCTFail("unexpected error: \(error)") }
        let recording = await host.recording()
        XCTAssertEqual(recording.active, 0)
        XCTAssertLessThanOrEqual(recording.peak, 3)
    }

    func testEntryUntrackedFailuresKeepStatusOrderDespiteCompletionOrder() async throws {
        let host = ChangesetTestHost(paths: ["u.txt", "v.txt"], untracked: ["u.txt", "v.txt"], delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        await host.overrideOutput("untrackedNumstat:u.txt", Data("invalid".utf8))
        // Parsing precedence is now a batch contract; malformed batch fails closed.
        do {
            _ = try await reader.entry(directory: .init("/repo"), includeCounts: true)
            XCTFail("malformed first untracked stat succeeded")
        } catch ChangesetError.malformedOutput {} catch { XCTFail("unexpected error: \(error)") }
        let recording = await host.recording()
        XCTAssertEqual(recording.active, 0)
        XCTAssertLessThanOrEqual(recording.peak, 3)
    }

    func testEntryCancellationDrainsCommandsAndSkipsQueuedUntrackedStats() async throws {
        let host = ChangesetTestHost(paths: ["u.txt", "v.txt", "w.txt", "z.txt"],
                                     untracked: ["u.txt", "v.txt", "w.txt", "z.txt"], delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        await host.holdUntrackedStatsUntilCancellation()
        let task = Task { try await reader.entry(directory: .init("/repo"), includeCounts: true) }
        let entered = await host.waitForCommands(5) // locate, three metadata commands, one batched untracked stat
        XCTAssertTrue(entered)
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled entry succeeded") }
        catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        let recording = await host.recording()
        XCTAssertEqual(recording.active, 0)
        XCTAssertEqual(recording.peak, 2)
        XCTAssertEqual(recording.operations.filter { $0 == "untrackedNumstats" }.count, 1)
    }

    func testOldAndNewContentReadsStartInOneWaveWithCheckedDiff() async throws {
        let host = ChangesetTestHost(delay: .milliseconds(30))
        await host.holdContentReadsUntilBothStart()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let result = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [], contents: true)
        let recording = await host.recording()
        let firstContentEnd = try XCTUnwrap(recording.events.firstIndex(of: "end:content"))
        XCTAssertEqual(recording.events[..<firstContentEnd].filter { $0 == "start:content" }.count, 2)
        let end = try XCTUnwrap(recording.events.firstIndex(of: "end:checkedDiff"))
        XCTAssertLessThan(try XCTUnwrap(recording.events.firstIndex(of: "start:content")), end)
        XCTAssertLessThanOrEqual(recording.peak, 3)
        XCTAssertEqual(result.files[.init("file.txt")]?.oldContent, Data("old\n".utf8))
        XCTAssertEqual(result.files[.init("file.txt")]?.newContent, Data("new\n".utf8))
        XCTAssertNotNil(result.files[.init("file.txt")]?.full)
    }

    func testFullFileFetchesOnlyExistingSidesForComparisonAddsAndDeletes() async throws {
        let added = Data("diff --git a/added b/added\nnew file mode 100644\n--- /dev/null\n+++ b/added\n@@ -0,0 +1 @@\n+new\n".utf8)
        let deleted = Data("diff --git a/deleted b/deleted\ndeleted file mode 100644\n--- a/deleted\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n".utf8)
        let host = ChangesetTestHost(paths: ["added", "deleted"], patches: ["added": added, "deleted": deleted],
            comparisonContents: true)
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: "refs/heads/main")
        XCTAssertEqual(probe.list.files.map(\.change), ["modified", "modified"])
        let addedFile = try await reader.checkedLoad(probe: probe, summary: probe.list.files[0], contents: true)
        XCTAssertEqual(addedFile.old, Data())
        XCTAssertEqual(addedFile.new, Data("new\n".utf8))
        let deletedFile = try await reader.checkedLoad(probe: probe, summary: probe.list.files[1], contents: true)
        XCTAssertEqual(deletedFile.old, Data("old\n".utf8))
        XCTAssertEqual(deletedFile.new, Data())
    }

    func testRefreshReloadsLargeFileWithParkedComment() async throws {
        let large = Data(("diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n@@ -1 +1,402 @@\n-old\n+new\n" +
            String(repeating: "+another line\n", count: 401)).utf8)
        let host = ChangesetTestHost(paths: ["large.txt", "small.txt"], patches: ["large.txt": large])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.openAt(file: .init("small.txt"), agent: nil)
        model.readerState.parked = [.init(path: .init("large.txt"),
            anchor: .init(path: .init("large.txt"), side: .new, startLine: 5, endLine: 5, quotedLines: [.init("new")]),
            text: "moved comment", outdated: false)]
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.readerState.parked?.first?.anchor.startLine, 1)
        XCTAssertEqual(model.readerState.parked?.first?.outdated, false)
    }

    func testComparisonChainRunsAlongsideWorktreesAndMatchesSerialProbe() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt", "third.txt"], delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        await host.holdWorktreesUntilMergeBase()
        let parallel = try await reader.probe(directory: .init("/repo"), compare: "refs/heads/main")
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.count, 7)
        XCTAssertTrue((2...3).contains(recording.peak))
        XCTAssertLessThan(try XCTUnwrap(recording.events.firstIndex(of: "start:mergeBase")),
                          try XCTUnwrap(recording.events.firstIndex(of: "end:worktrees")))
        XCTAssertFalse(recording.operations.contains("status"))
        XCTAssertFalse(recording.operations.contains("fingerprint"))
        let serial = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) }, probeConcurrency: 1)
        let baseline = try await serial.probe(directory: .init("/repo"), compare: "refs/heads/main")
        XCTAssertEqual(parallel.fingerprint, baseline.fingerprint)
        XCTAssertEqual(parallel.compareBase, baseline.compareBase)
        XCTAssertEqual(parallel.compareTip, baseline.compareTip)
        XCTAssertEqual(parallel.commitCount, baseline.commitCount)
    }

    func testUnchangedRefreshRunsOneProbeAndPublishesNoSnapshot() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt", "third.txt", "four.txt", "five.txt", "untracked.txt"],
                                     untracked: ["untracked.txt"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNotNil(model.snapshot)
        let initial = await host.recording()
        XCTAssertEqual(initial.operations.count, 17, "eight-command probe, selected checked open, tracked batch, untracked page, six-command after-probe")
        XCTAssertEqual(initial.operations.filter { $0 == "diffs" }.count, 1)
        XCTAssertFalse(initial.operations.contains("content"))
        let accepted = try XCTUnwrap(model.snapshot)
        await host.resetRecording()
        model.refresh(force: true)
        await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.count, 6)
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 1)
        XCTAssertFalse(recording.operations.contains("diff"))
        XCTAssertFalse(recording.operations.contains("content"))
        // The accepted snapshot stays stable while private poll state advances.
        XCTAssertEqual(model.snapshot?.refresh, accepted.refresh)
        XCTAssertNil(model.failure)
    }

    func testSettledTimerUsesOneStampAndTurnEndStillReadsExactEvidence() async throws {
        let host = ChangesetTestHost()
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        func tick() async throws -> [String] {
            try await Task.sleep(for: .milliseconds(1550))
            await host.resetRecording()
            model.refresh()
            await model.waitForCurrentRead()
            return await host.recording().operations
        }
        let baseline = try await tick()
        XCTAssertEqual(baseline.first, "pollStamp")
        XCTAssertTrue(baseline.contains("fingerprints"))
        XCTAssertEqual(baseline.last, "pollStamp")
        let idle = try await tick()
        XCTAssertEqual(idle, ["pollStamp"])
        let accepted = try XCTUnwrap(model.snapshot).probe.fingerprint
        await host.replace("NEW")
        let changed = try await tick()
        XCTAssertTrue(changed.contains("checkedDiff"))
        XCTAssertNotEqual(model.snapshot?.probe.fingerprint, accepted)
        await host.resetRecording()
        model.agentTurnEnded()
        await model.waitForCurrentRead()
        let forced = await host.recording().operations
        XCTAssertTrue(forced.contains("fingerprints"))
        XCTAssertFalse(forced.contains("pollStamp"))
        await host.failOperation("pollStamp")
        let fallback = try await tick()
        XCTAssertTrue(fallback.contains("pollStamp"))
        XCTAssertTrue(fallback.contains("fingerprints"))
        let retry = try await tick()
        XCTAssertFalse(retry.contains("pollStamp"))
        XCTAssertTrue(retry.contains("fingerprints"))
        XCTAssertNil(model.failure)
    }

    func testOpeningPrefetchedFilePublishesRowsInSameTurnWithNoCommands() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        await host.resetRecording()
        model.select(.init("other.txt"))
        XCTAssertFalse(model.rows(split: false).isEmpty)
        XCTAssertEqual(model.loadedFile?.diff.path, .init("other.txt"))
        await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertTrue(recording.operations.isEmpty)
    }

    func testCheckedOpenStartsWhilePollIsPausedAndUsesOnlyOneCommand() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "package.lock"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        let gate = ChangesetTestGate()
        await host.pauseNextLocate(gate)
        await host.resetRecording()
        model.refresh(force: true)
        await gate.waitUntilEntered()
        model.select(.init("package.lock")); model.reveal()
        let started = await host.waitForCommands(2)
        XCTAssertTrue(started)
        // Observe publication before releasing the ordinary poll's locate.
        for _ in 0..<200 where model.loadedFile == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.loadedFile)
        let during = await host.recording()
        XCTAssertEqual(during.operations, ["locate", "checkedDiff"])
        XCTAssertLessThanOrEqual(during.peak, 3)
        await gate.release()
        await model.waitForCurrentRead()
        XCTAssertNotNil(model.loadedFile, "the finishing poll cannot erase the checked publication")
    }

    /// Peer D-22 (r5, r6): after a failed poll the snapshot is stale, so Full
    /// File became a refresh. That refresh came back unchanged and applied
    /// nothing, and the contents were never asked for again: "the full file is
    /// unavailable" until the mode was toggled.
    /// Peer D-22, the cause: a changes-only copy carries a row for each gap
    /// between hunks and a full-file copy carries none, so the merge took the
    /// full file for fewer pages and kept the changes-only copy. A file whose
    /// first change isn't on line 1 always has a gap.
    func testAFullFileCopyReplacesItsChangesOnlyCopyWhenTheFileHasGaps() async throws {
        let patch = Data(("diff --git a/app.txt b/app.txt\n--- a/app.txt\n+++ b/app.txt\n@@ -2,7 +2,7 @@ app line 1\n" +
            " app line 2\n app line 3\n app line 4\n-app line 5\n+app line 5 changed\n app line 6\n app line 7\n app line 8\n" +
            "@@ -12,3 +12,3 @@ app line 11\n app line 12\n-app line 13\n+app line 13 changed\n app line 14\n").utf8)
        let host = ChangesetTestHost(paths: ["app.txt"], patches: ["app.txt": patch])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        let result = try await model.reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [], contents: false)
        model.apply(result)
        let changesOnly = try XCTUnwrap(model.loadedFile)
        XCTAssertTrue(changesOnly.changes.contains { $0.gapCount > 0 }, "the case under test: the changes-only copy has gap rows")
        let old = (1...14).map { "app line \($0)" }
        var new = old; new[4] = "app line 5 changed"; new[12] = "app line 13 changed"
        let full = ChangesetLoadedFile.make(changesOnly.diff, old: Data((old.joined(separator: "\n") + "\n").utf8),
                                            new: Data((new.joined(separator: "\n") + "\n").utf8))
        XCTAssertNotNil(full.full, "the fixture's contents match its diff")
        XCTAssertEqual(full.loadedDiffLines, changesOnly.loadedDiffLines)
        var withContents = result
        withContents.files[.init("app.txt")] = full
        model.apply(withContents)
        XCTAssertNotNil(model.loadedFile?.full, "the full-file copy replaces the changes-only one")
    }

    func testFullFileAskedForOverAStaleSnapshotStillLoadsTheContents() async throws {
        let host = ChangesetTestHost(delay: .milliseconds(5))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNotNil(model.loadedFile)
        XCTAssertNil(model.loadedFile?.full)
        await host.failOperation("status")
        model.refresh(force: true); await model.waitForCurrentRead()
        XCTAssertNotNil(model.failure, "the poll failed, leaving the snapshot stale")
        await host.failOperation(nil)
        model.toggleFullFile(); await model.waitForCurrentRead()
        XCTAssertTrue(model.readerState.fullFile)
        XCTAssertNotNil(model.loadedFile?.full, "the full file arrives without another toggle")
        XCTAssertEqual(model.loadedFile?.contentsAttempted, true)
    }

    /// Peer D-22: Full File chosen while a poll is in flight, at each of its
    /// probe steps, still shows the full file once both settle.
    func testFullFileChosenDuringAPollStillLoadsTheContents() async throws {
        // A poll's probe runs locate, then status, then the batched
        // "fingerprints". The app never sends a single-file "fingerprint", so
        // pausing that hung gate35 for the whole 7 min allowance.
        for step in ["locate", "status", "fingerprints"] {
            let host = ChangesetTestHost(delay: .milliseconds(5))
            let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
            model.setVisible(true, foreground: true)
            await model.waitForCurrentRead()
            XCTAssertNil(model.loadedFile?.full, step)
            let gate = ChangesetTestGate()
            if step == "locate" { await host.pauseNextLocate(gate) } else { await host.pauseOperation(step, gate: gate) }
            model.refresh(force: true)
            // gate35 hung here for the whole 7 min allowance: a stuck wait now
            // fails at once and says whether the poll stalled or kept reading.
            guard await finishes("\(step): the poll reaches its paused step", host: host, { await gate.waitUntilEntered() }) else {
                model.setVisible(false, foreground: true); continue
            }
            model.toggleFullFile()
            await gate.release()
            guard await finishes("\(step): the read after Full File settles", host: host, { await model.waitForCurrentRead() }) else {
                model.setVisible(false, foreground: true); continue
            }
            XCTAssertTrue(model.readerState.fullFile, step)
            XCTAssertNotNil(model.loadedFile?.full, "Full File chosen during the poll's \(step) shows the full file")
            model.setVisible(false, foreground: true)
        }
    }

    /// Runs `body`, failing (and naming the host's recent operations) instead
    /// of hanging when it doesn't finish in time. The stuck task is left behind.
    private func finishes(_ label: String, seconds: TimeInterval = 15, host: ChangesetTestHost,
                          file: StaticString = #filePath, line: UInt = #line,
                          _ body: @escaping @MainActor () async -> Void) async -> Bool {
        let done = XCTestExpectation(description: label)
        let task = Task { @MainActor in await body(); done.fulfill() }
        let result = await XCTWaiter().fulfillment(of: [done], timeout: seconds)
        guard result != .completed else { return true }
        task.cancel()
        let recording = await host.recording()
        XCTFail("\(label) did not finish within \(Int(seconds)) s; \(recording.operations.count) operations, active \(recording.active), last: \(recording.operations.suffix(24).joined(separator: " "))",
                file: file, line: line)
        return false
    }

    func testFullModeFetchesOnlyCheckedDiffAndBothContentsInOneWave() async throws {
        let host = ChangesetTestHost(delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNil(model.loadedFile?.oldContent)
        await host.resetRecording()
        await host.holdContentReadsUntilBothStart()
        model.toggleFullFile(); await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.count, 3)
        XCTAssertEqual(Set(recording.operations), ["checkedDiff", "content"])
        XCTAssertEqual(recording.peak, 3)
        let firstEnd = try XCTUnwrap(recording.events.firstIndex { $0.hasPrefix("end:") })
        XCTAssertEqual(recording.events[..<firstEnd].filter { $0.hasPrefix("start:") }.count, 3)
        XCTAssertNotNil(model.loadedFile?.full)
        XCTAssertTrue(model.readerState.fullFile)
    }

    func testAcceptedAToBThenRevertedACannotPublishBFromConcurrentContents() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "package.lock"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        let accepted = try XCTUnwrap(model.snapshot?.probe.fingerprint)
        model.select(.init("package.lock"))
        model.readerState.fullFile = true
        await host.replace("B")
        await host.replaceAfterNextNewContent("new", path: "package.lock")
        await host.resetRecording()
        model.reveal(); await model.waitForCurrentRead()
        XCTAssertEqual(model.snapshot?.probe.fingerprint, accepted)
        XCTAssertEqual(model.loadedFile?.newContent, Data("new\n".utf8))
        XCTAssertEqual(model.loadedFile?.diff.hunks.first?.lines.last?.content, .init("new"))
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2)
        XCTAssertNil(model.failure)
    }

    func testReadWithUnloadedFileAlwaysStartsWithFreshProbe() async throws {
        let host = ChangesetTestHost(delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let accepted = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [])
        await host.resetRecording()
        _ = try await reader.read(directory: .init("/repo"), compare: nil, state: accepted.refresh,
                                  loaded: [:], requested: nil, reveal: [])
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.first, "locate")
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2)
    }

    func testRevealingCollapsedFileUsesExactlyOneCheckedCommand() async throws {
        let host = ChangesetTestHost(paths: ["package.lock"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNil(model.loadedFile)
        await host.resetRecording()
        model.reveal()
        await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertEqual(recording.operations, ["checkedDiff"])
        XCTAssertNotNil(model.loadedFile)
    }

    func testCollapsedSelectionStillProbesOnForcedRefresh() async throws {
        let host = ChangesetTestHost(paths: ["package.lock"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        let accepted = model.snapshot?.probe.fingerprint
        await host.replace("NEW")
        await host.resetRecording()
        model.refresh(force: true)
        await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2,
                       "changed metadata still needs before/after validation even without a load")
        XCTAssertNotEqual(model.snapshot?.probe.fingerprint, accepted)
        XCTAssertNil(model.loadedFile)
    }

    func testStaleCheckedEvidenceFallsBackToFreshProbesAndPublishesNewTree() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "package.lock"], delay: .milliseconds(30))
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        let accepted = try XCTUnwrap(model.snapshot?.probe.fingerprint)
        await host.resetRecording()
        await host.replaceOnNextDiff("NEW")
        model.select(.init("package.lock")); model.reveal()
        await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.first, "checkedDiff")
        XCTAssertEqual(recording.operations.dropFirst().first, "locate")
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2)
        XCTAssertEqual(model.loadedFile?.diff.hunks.first?.lines.last?.content, .init("NEW"))
        XCTAssertNotEqual(model.snapshot?.probe.fingerprint, accepted)
        XCTAssertNil(model.failure)
    }

    func testCheckedValidationRejectsHeadAndBothSignatureMismatches() async throws {
        let host = ChangesetTestHost(delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        let summary = try XCTUnwrap(probe.list.files.first)
        let load = try await reader.checkedLoad(probe: probe, summary: summary)
        XCTAssertTrue(ChangesetReviewReader.validates(load, against: probe))
        var bad = load; bad.evidence.headAfter = String(repeating: "b", count: 40)
        XCTAssertFalse(ChangesetReviewReader.validates(bad, against: probe))
        bad = load; bad.evidence.after = Data("B".utf8)
        XCTAssertFalse(ChangesetReviewReader.validates(bad, against: probe))
        bad = load; bad.evidence.before = Data("B".utf8)
        XCTAssertFalse(ChangesetReviewReader.validates(bad, against: probe))
        var newer = probe; newer.hashes[summary.path] = Data("different accepted signature".utf8)
        XCTAssertFalse(ChangesetReviewReader.validates(load, against: newer))
        bad = load; bad.new = Data("B\n".utf8)
        XCTAssertFalse(ChangesetReviewReader.validates(bad, against: probe), "independently completed contents must match accepted bytes")
    }

    func testProbeFailureAndCancellationDrainAllCommands() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt", "third.txt"], delay: .milliseconds(30))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        await host.failOperation("status")
        do {
            _ = try await reader.probe(directory: .init("/repo"), compare: nil)
            XCTFail("failed probe succeeded")
        } catch {}
        var recording = await host.recording()
        XCTAssertEqual(recording.active, 0)
        XCTAssertLessThanOrEqual(recording.peak, 3)
        XCTAssertFalse(recording.operations.contains("fingerprint"))
        await host.failOperation(nil)
        await host.resetRecording()
        let task = Task { try await reader.probe(directory: .init("/repo"), compare: nil) }
        let entered = await host.waitForCommands(4) // locate and the initial metadata batch
        XCTAssertTrue(entered)
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled probe succeeded") } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        recording = await host.recording()
        XCTAssertEqual(recording.active, 0)
        XCTAssertLessThanOrEqual(recording.peak, 3)
    }

    private func fortyThousandLinePatch() -> Data {
        var patch = "diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n"
        for h in 0..<400 {
            let start = h * 60 + 1
            patch += "@@ -\(start),50 +\(start),50 @@ function\n"
            for i in 0..<50 { patch += "-old \(h) \(i)\n" }
            for i in 0..<50 { patch += "+new \(h) \(i)\n" }
        }
        return Data(patch.utf8)
    }

    private func singleHunkPatch() -> Data {
        Data(("diff --git a/large.txt b/large.txt\nnew file mode 100644\n--- /dev/null\n+++ b/large.txt\n@@ -0,0 +1,40000 @@\n" +
            (1...40_000).map { "+added line \($0)\n" }.joined()).utf8)
    }

    func testCheckedResumeBindsPrefixAcrossHunksAndRetainedContents() async throws {
        for patch in [singleHunkPatch(), fortyThousandLinePatch()] {
            let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": patch])
            let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
            let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
            let summary = try XCTUnwrap(probe.list.files.first)
            var load = try await reader.checkedLoad(probe: probe, summary: summary)
            XCTAssertNil(load.request.prefixChecksum)
            XCTAssertEqual(load.evidence.prefixChecksum, 1)
            var file = try XCTUnwrap(load.file)
            for _ in 0..<2 {
                let previous = file
                let offset = try XCTUnwrap(previous.nextOffset)
                let checksum = ChangesetParsers.prefixChecksumValue(Data(patch.prefix(offset)))
                XCTAssertEqual(previous.diff.nextPrefixChecksum, checksum)
                if let continuation = previous.continuation { XCTAssertEqual(continuation.prefixChecksum, checksum) }
                load = try await reader.checkedLoad(probe: probe, summary: summary, previous: previous)
                XCTAssertEqual(load.request.prefixChecksum, checksum)
                XCTAssertEqual(load.evidence.prefixChecksum, checksum)
                XCTAssertTrue(ChangesetReviewReader.validates(load, against: probe))
                file = try XCTUnwrap(load.file)
                XCTAssertGreaterThan(file.changes.count, previous.changes.count)
                XCTAssertEqual(file.changes.prefix(previous.changes.count).map(\.id), previous.changes.map(\.id))
            }
            let next = try XCTUnwrap(file.nextOffset)
            XCTAssertEqual(file.diff.nextPrefixChecksum, ChangesetParsers.prefixChecksumValue(Data(patch.prefix(next))))
            let enrichedLoad = try await reader.checkedLoad(probe: probe, summary: summary, contents: true, retaining: file)
            let enriched = try XCTUnwrap(enrichedLoad.file)
            XCTAssertNil(enrichedLoad.request.prefixChecksum, "contents enrichment rereads the first page")
            XCTAssertEqual(enriched.changes.map(\.id), file.changes.map(\.id))
            XCTAssertEqual(enriched.diff.nextPrefixChecksum, file.diff.nextPrefixChecksum)
            XCTAssertEqual(enriched.continuation, file.continuation)
            XCTAssertEqual(enriched.nextOffset, file.nextOffset)
            let resumed = try await reader.checkedLoad(probe: probe, summary: summary, previous: enriched)
            XCTAssertEqual(resumed.request.prefixChecksum, enriched.diff.nextPrefixChecksum)
            XCTAssertGreaterThan(try XCTUnwrap(resumed.file).changes.count, enriched.changes.count)
        }
    }

    func testMismatchedPrefixRejectsPageBeforeAppendingRows() async throws {
        let patch = singleHunkPatch()
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": patch])
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        let summary = try XCTUnwrap(probe.list.files.first)
        let first = try await reader.checkedLoad(probe: probe, summary: summary)
        let previous = try XCTUnwrap(first.file)
        let matching = try await reader.checkedLoad(probe: probe, summary: summary, previous: previous)
        let expected = try XCTUnwrap(previous.diff.nextPrefixChecksum)
        for checksum in [Optional(expected ^ 1), nil] {
            var bad = matching
            bad.evidence.prefixChecksum = checksum
            XCTAssertFalse(ChangesetReviewReader.validates(bad, against: probe))
            var published = previous
            do {
                // Not XCTUnwrap: it records a failure for the expected throw.
                if let appended = try ChangesetReviewReader.materialize(bad.evidence, previous: previous) {
                    published = appended
                }
                XCTFail("stale prefix was appended")
            } catch ChangesetReadError.changed {} catch { XCTFail("unexpected error: \(error)") }
            XCTAssertEqual(published.revision, previous.revision)
            XCTAssertEqual(published.changes, previous.changes)
            XCTAssertEqual(published.continuation, previous.continuation)
        }
    }

    func testMismatchedPrefixReloadDiscardsStaleContinuation() async throws {
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        let first = try XCTUnwrap(model.loadedFile)
        model.loadMore(); await model.waitForCurrentRead()
        let stale = try XCTUnwrap(model.loadedFile)
        XCTAssertGreaterThan(stale.changes.count, first.changes.count)
        await host.overrideNextPrefixChecksum(try XCTUnwrap(stale.diff.nextPrefixChecksum) ^ 1)
        await host.resetRecording()
        model.loadMore(); await model.waitForCurrentRead()
        let fresh = try XCTUnwrap(model.loadedFile)
        XCTAssertEqual(fresh.changes, first.changes, "the failed page must not append any rows")
        XCTAssertEqual(fresh.nextOffset, first.nextOffset)
        XCTAssertEqual(fresh.continuation, first.continuation, "reload must replace the stale continuation")
        XCTAssertNotEqual(fresh.continuation, stale.continuation)
        XCTAssertNil(model.failure)
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.first, "checkedDiff")
        XCTAssertEqual(recording.operations.dropFirst().first, "locate")
        XCTAssertEqual(recording.operations.filter { $0 == "checkedDiff" }.count, 2)
    }

    func testMalformedCheckedPageLeavesOtherFileUsable() async throws {
        let malformed = Data("diff --git a/bad.txt b/bad.txt\n--- a/bad.txt\n+++ b/bad.txt\n@@ broken @@\n+bad\n".utf8)
        let host = ChangesetTestHost(paths: ["file.txt", "bad.txt"], patches: ["bad.txt": malformed])
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        let goodSummary = try XCTUnwrap(probe.list.files.first { $0.path == .init("file.txt") })
        let good = try await reader.checkedLoad(probe: probe, summary: goodSummary)
        let kept = try XCTUnwrap(good.file)
        let bad = try await reader.checkedLoad(probe: probe,
            summary: XCTUnwrap(probe.list.files.first { $0.path == .init("bad.txt") }))
        XCTAssertTrue(bad.file?.stopped == true)
        XCTAssertTrue(bad.file?.changes.isEmpty == true)
        XCTAssertFalse(bad.file?.complete ?? true)
        XCTAssertTrue(ChangesetReviewReader.validates(bad, against: probe))
        XCTAssertEqual(good.file?.revision, kept.revision)
        XCTAssertEqual(good.file?.changes, kept.changes)
        XCTAssertTrue(ChangesetReviewReader.validates(good, against: probe))
        let retried = try await reader.checkedLoad(probe: probe, summary: goodSummary)
        XCTAssertEqual(retried.file?.changes, kept.changes)
    }

    func testMalformedPrefetchSettlesOnlyItsFileAndHealthySelectionCanPage() async throws {
        for untracked in [false, true] {
            let host = ChangesetTestHost(paths: ["large.txt", "bad.txt", "healthy.txt"],
                untracked: untracked ? ["bad.txt"] : [], patches: ["large.txt": singleHunkPatch()])
            let malformed = Data("diff --git a/bad.txt b/bad.txt\n--- a/bad.txt\n+++ b/bad.txt\n@@ broken @@\n+bad\n".utf8)
            if untracked { await host.overrideOutput("checkedDiff:bad.txt", malformed) }
            else {
                let healthy = Data("diff --git a/healthy.txt b/healthy.txt\n--- a/healthy.txt\n+++ b/healthy.txt\n@@ -1 +1 @@\n-old\n+new\n".utf8)
                await host.overrideOutput("diffs", malformed + healthy)
            }
            let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
            model.openAt(file: .init("large.txt"), agent: nil)
            model.setVisible(true, foreground: true)
            defer { model.setVisible(false, foreground: true) }
            await model.waitForCurrentRead()
            XCTAssertNil(model.failure, "a malformed sibling must not stale the healthy snapshot")
            let bad = try XCTUnwrap(model.snapshot?.files[.init("bad.txt")])
            XCTAssertTrue(bad.stopped); XCTAssertFalse(bad.complete)
            XCTAssertEqual(bad.stopReason, .malformedOutput)
            XCTAssertTrue(bad.changes.isEmpty)
            XCTAssertFalse(model.snapshot?.emptyPaths.contains(.init("bad.txt")) ?? true)
            XCTAssertNotNil(model.snapshot?.files[.init("healthy.txt")])
            let first = try XCTUnwrap(model.loadedFile)
            XCTAssertNotNil(first.nextOffset)
            await host.resetRecording()
            model.loadMore(); await model.waitForCurrentRead()
            let recording = await host.recording()
            XCTAssertEqual(recording.operations, ["checkedDiff"], "page two must not retry the failed refresh")
            XCTAssertGreaterThan(model.loadedFile?.changes.count ?? 0, first.changes.count)
            model.refresh(force: true); await model.waitForCurrentRead()
            XCTAssertEqual(model.snapshot?.files[.init("bad.txt")]?.revision, bad.revision, "settled until retry or fingerprint change")
            model.setVisible(false, foreground: true)
        }
    }

    /// Git writes a file that became a symlink as a deleted and a created
    /// section under one header line. The prefetch keeps both halves, as an
    /// open of the file alone does.
    func testPrefetchKeepsBothHalvesOfATypeChange() async throws {
        let host = ChangesetTestHost(paths: ["large.txt", "link", "healthy.txt"], patches: ["large.txt": singleHunkPatch()])
        let typeChange = Data("""
            diff --git a/link b/link
            deleted file mode 100644
            index 3367afd..0000000
            --- a/link
            +++ /dev/null
            @@ -1 +0,0 @@
            -old text
            diff --git a/link b/link
            new file mode 120000
            index 0000000..1de5659
            --- /dev/null
            +++ b/link
            @@ -0,0 +1 @@
            +target
            \\ No newline at end of file

            """.utf8)
        let healthy = Data("diff --git a/healthy.txt b/healthy.txt\n--- a/healthy.txt\n+++ b/healthy.txt\n@@ -1 +1 @@\n-old\n+new\n".utf8)
        await host.overrideOutput("diffs", typeChange + healthy)
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.openAt(file: .init("large.txt"), agent: nil)
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNil(model.failure)
        let link = try XCTUnwrap(model.snapshot?.files[.init("link")])
        XCTAssertTrue(link.complete)
        XCTAssertTrue(link.changes.contains { $0.old?.content.text == "old text" }, "the deleted half was dropped")
        XCTAssertTrue(link.changes.contains { $0.new?.content.text == "target" }, "the created half was dropped")
        XCTAssertNotNil(model.snapshot?.files[.init("healthy.txt")])
    }

    func testMalformedPrefetchWithoutAPathFallsBackToCheckedFileBinding() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "bad.txt"])
        await host.overrideOutput("diffs", Data("malformed patch without a file header\n".utf8))
        await host.overrideOutput("checkedDiff:bad.txt", Data("malformed patch without a file header\n".utf8))
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let result = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(),
            loaded: [:], requested: .init("file.txt"), reveal: [])
        XCTAssertTrue(result.files[.init("bad.txt")]?.stopped == true)
        XCTAssertFalse(result.emptyPaths.contains(.init("bad.txt")))
        XCTAssertTrue(result.files[.init("file.txt")]?.complete == true)
    }

    func testMalformedContinuationSettlesFileWithoutDroppingAcceptedPrefix() async throws {
        let host = ChangesetTestHost(paths: ["large.txt", "file.txt"], patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.openAt(file: .init("large.txt"), agent: nil)
        model.setVisible(true, foreground: true); await model.waitForCurrentRead()
        defer { model.setVisible(false, foreground: true) }
        let first = try XCTUnwrap(model.loadedFile)
        await host.overrideOutput("checkedDiff:large.txt", Data("invalid continuation\n".utf8))
        await host.resetRecording()
        model.loadMore(); await model.waitForCurrentRead()
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.loadedFile?.changes, first.changes)
        XCTAssertTrue(model.loadedFile?.stopped == true)
        XCTAssertNil(model.loadedFile?.nextOffset)
        let recording = await host.recording()
        XCTAssertEqual(recording.operations, ["checkedDiff"])
        model.select(.init("file.txt"))
        XCTAssertTrue(model.loadedFile?.complete == true)
    }

    func testFortyThousandLineDiffLoadsCheckedPagesInOrderWithoutMovingAnchor() async throws {
        let patch = singleHunkPatch()
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": patch])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNil(model.snapshot?.files[.init("large.txt")])
        await host.resetRecording()
        model.select(.init("large.txt"))
        await model.waitForCurrentRead()
        let first = await host.recording()
        XCTAssertEqual(first.operations, ["checkedDiff"])
        let firstFile = try XCTUnwrap(model.loadedFile)
        XCTAssertNotNil(firstFile.nextOffset)
        let line = try XCTUnwrap(firstFile.diff.hunks.first?.lines.first)
        model.rememberViewport(line, userInitiated: true)
        let anchor = model.readerState.viewport, target = model.scrollTarget
        var offsets: [Int] = [], oldIDs = firstFile.changes.map(\.id)
        while let offset = model.loadedFile?.nextOffset {
            offsets.append(offset)
            model.rowAppeared(try XCTUnwrap(model.rows(split: false).last?.id), split: false)
            await model.waitForCurrentRead()
            let current = try XCTUnwrap(model.loadedFile)
            XCTAssertEqual(Array(current.changes.prefix(oldIDs.count)).map(\.id), oldIDs)
            XCTAssertEqual(model.readerState.viewport, anchor)
            XCTAssertEqual(model.scrollTarget, target)
            XCTAssertEqual(current.diff.hunks.count, 1, "continuations never duplicate the header")
            XCTAssertEqual(current.split.map(\.id), ChangesetLoadedFile.make(current.diff, old: nil, new: nil).split.map(\.id))
            oldIDs = current.changes.map(\.id)
            XCTAssertLessThan(offsets.count, 100)
        }
        XCTAssertEqual(offsets, offsets.sorted())
        XCTAssertEqual(Set(offsets).count, offsets.count)
        let final = try XCTUnwrap(model.loadedFile)
        let expected = try ChangesetParsers.diffPage(patch, maximumLines: 200_000)
        XCTAssertEqual(final.diff.hunks, expected.file.hunks)
        XCTAssertEqual(final.diff.hunks.flatMap(\.lines).count, 40_000)
        XCTAssertEqual(final.changes.count, ChangesetLoadedFile.make(expected.file, old: nil, new: nil).changes.count)
        XCTAssertEqual(Set(final.changes.map(\.id)).count, final.changes.count)
        XCTAssertTrue(final.complete)
        XCTAssertNil(final.continuation)
        XCTAssertEqual(final.diff.hunks.last?.lines.last?.newLine, 40_000)
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.count, 8, "eight 96 KiB checked pages including first open")
        XCTAssertEqual(recording.operations.count, offsets.count + 1)
        XCTAssertEqual(Set(recording.operations), ["checkedDiff"])
        XCTAssertLessThanOrEqual(recording.peak, 3)
        await host.resetRecording()
        model.refresh(force: true); await model.waitForCurrentRead()
        let poll = await host.recording()
        XCTAssertEqual(poll.operations.count, 5)
        XCTAssertFalse(poll.operations.contains("checkedDiff"))
        XCTAssertFalse(poll.operations.contains("diffs"))
        XCTAssertEqual(model.loadedFile?.revision, final.revision)
    }

    func testNextChangeBeyondLoadedTargetsLoadsThenAdvances() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": fortyThousandLinePatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        let first = try XCTUnwrap(model.loadedFile)
        model.currentChange = first.targets.last
        model.stepChange(forward: true); await model.waitForCurrentRead()
        XCTAssertGreaterThan(try XCTUnwrap(model.loadedFile?.targets.count), first.targets.count)
        XCTAssertEqual(model.currentChange, model.loadedFile?.targets[first.targets.count])
        XCTAssertEqual(model.scrollTarget, model.currentChange?.lineID)
    }

    /// Peer D-11: a 40,000-line added file is one change, so Next Change moves
    /// on to the next file and nothing reached the end. End reads the
    /// remaining pages, then scrolls once; Home and a second End scroll
    /// without reading.
    func testChoosingALineDuringEndStopsTheFollow() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": fortyThousandLinePatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        let line = try XCTUnwrap(model.loadedFile?.diff.hunks.first?.lines.first)
        let before = model.edgeScroll, follow = model.edgeFollow
        model.jumpToEdge(end: true)
        XCTAssertTrue(model.endPending)
        // A tap on a row (or c) while End reads: the follow must not carry the row away.
        model.selectLine(line)
        XCTAssertFalse(model.endPending)
        for _ in 0..<200 { await model.waitForCurrentRead(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.edgeScroll, before, "no jump to the end after a line was chosen")
        XCTAssertEqual(model.edgeFollow, follow + 1, "and no following later pages")
        XCTAssertNotNil(model.readerState.composer, "the chosen line keeps its composer")
    }
    func testHomeOrEndWinsOverANextChangeWaitingForItsPage() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": fortyThousandLinePatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        let file = try XCTUnwrap(model.loadedFile)
        let pending = try XCTUnwrap(file.nextOffset, "the fixture has pages left to read")
        let last = try XCTUnwrap(file.targets.last)
        for _ in 0..<(file.targets.count + 1) where model.currentChange != last { model.stepChange(forward: true) }
        XCTAssertEqual(model.currentChange, last)
        // Next Change on the last change read so far waits for the next page...
        model.stepChange(forward: true)
        // ...and Home pressed before it arrives must win.
        model.jumpToEdge(end: false)
        let deadline = Date().addingTimeInterval(10)
        while model.loadedFile?.nextOffset == pending, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotEqual(model.loadedFile?.nextOffset, pending, "the page arrived")
        for _ in 0..<20 { await model.waitForCurrentRead(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.currentChange, last, "the waiting Next Change did not run after Home")
    }
    func testEndReadsTheRestOfTheFileThenGoesToItsLastRow() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": fortyThousandLinePatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        XCTAssertNotNil(model.loadedFile?.nextOffset, "the fixture has pages left to read")
        let before = model.edgeScroll, follow = model.edgeFollow
        model.jumpToEdge(end: true)
        XCTAssertEqual(model.edgeFollow, follow + 1, "End goes to the end read so far at once (peer r8 D-11)")
        let deadline = Date().addingTimeInterval(20)
        while model.edgeScroll == before, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(model.loadedFile?.nextOffset, "End read every page")
        XCTAssertEqual(model.edgeScroll, .init(serial: before.serial + 1, end: true))
        let followed = model.edgeFollow
        await model.waitForCurrentRead()
        await host.resetRecording()
        model.jumpToEdge(end: false)
        XCTAssertEqual(model.edgeScroll, .init(serial: before.serial + 2, end: false))
        model.jumpToEdge(end: true)
        XCTAssertEqual(model.edgeScroll, .init(serial: before.serial + 3, end: true), "a second End scrolls again")
        XCTAssertEqual(model.edgeFollow, followed, "with every page read, End goes straight to the last row")
        let recording = await host.recording()
        XCTAssertFalse(recording.operations.contains("checkedDiff"), "with every page read, Home and End read nothing")
    }

    /// End pressed while the Full File read runs: the page read it asks for is
    /// refused, and that read's completion carries End on (review finding).
    func testEndDuringAFullFileReadStillReachesTheEnd() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": fortyThousandLinePatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        XCTAssertNotNil(model.loadedFile?.nextOffset)
        let before = model.edgeScroll
        model.toggleFullFile()
        model.jumpToEdge(end: true)
        let deadline = Date().addingTimeInterval(30)
        while model.edgeScroll == before, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.edgeScroll.serial, before.serial + 1, "End went on after the Full File read")
        XCTAssertNil(model.loadedFile?.nextOffset, "and read every page first")
        XCTAssertNotNil(model.readerState.viewport, "End saves its place like a step")
    }

    /// The user moving on (a step or a drag calls cancelEdgeJump) drops an End still waiting for pages.
    func testCancellingAPendingEndStopsItsJump() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": fortyThousandLinePatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        let before = model.edgeScroll, follow = model.edgeFollow
        model.jumpToEdge(end: true)
        model.cancelEdgeJump()
        for _ in 0..<200 { await model.waitForCurrentRead(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.edgeScroll, before, "no jump after the user moved on")
        XCTAssertEqual(model.edgeFollow, follow + 1, "and no following the pages read after it")
    }

    func testPageValidationFailureReloadsPageOneEvenWhenTreeReverted() async throws {
        let patch = fortyThousandLinePatch()
        let host = ChangesetTestHost(paths: ["file.txt", "large.txt"], delay: .milliseconds(30), patches: ["large.txt": patch])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        model.loadMore(); await model.waitForCurrentRead()
        let advanced = try XCTUnwrap(model.loadedFile?.nextOffset)
        await host.resetRecording()
        // Invalid framed evidence fails closed without changing the tree.
        await host.overrideOutput("checkedDiff", Data())
        model.loadMore(); await model.waitForCurrentRead()
        XCTAssertLessThan(try XCTUnwrap(model.loadedFile?.nextOffset), advanced)
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2)
        XCTAssertNil(model.failure)
    }

    func testOrdinaryFifteenHundredLineFileDoesNotCollapseButLockFileDoes() throws {
        var summary = try XCTUnwrap(ChangesetPresentation.fileList(status: ChangesetParsers.status(
            Data("? ordinary.txt\0".utf8)), stats: ChangesetParsers.numstat(Data("1500\t0\tordinary.txt\0".utf8)),
            diff: nil, hasHead: true).files.first)
        XCTAssertFalse(ChangesetReviewRules.collapsed(summary))
        summary.path = .init("package-lock.json")
        XCTAssertTrue(ChangesetReviewRules.collapsed(summary))
    }

    func testQuoteRoutingUsesLoadedPatchAndDefersOnlyMissingRegions() async throws {
        let (_, _, result) = try await fixture()
        let file = try XCTUnwrap(result.files[.init("file.txt")])
        let line = try XCTUnwrap(file.diff.hunks.first?.lines.first { $0.kind == .addition })
        var anchor = ReviewAnchor(path: file.diff.path, side: .new, startLine: 1, endLine: 1, quotedLines: [line.content])
        XCTAssertTrue(ChangesetReviewReader.containsQuote(anchor, in: file))
        anchor.quotedLines = [.init("unchanged region outside the loaded hunks")]
        XCTAssertFalse(ChangesetReviewReader.containsQuote(anchor, in: file))
        XCTAssertFalse(ChangesetReviewReader.containsQuote(anchor, in: nil))
    }

    func testDebugPageBytesToPublishedRowsMeasurements() async throws {
        let host = ChangesetTestHost()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        let load = try await reader.checkedLoad(probe: probe, summary: XCTUnwrap(probe.list.files.first))
        let patch = fortyThousandLinePatch()
        for size in [98_304, patch.count] {
            var evidence = load.evidence
            evidence.patch = Data(patch.prefix(size)); evidence.patchCapped = size < patch.count
            let tail = Data(patch.dropFirst(size))
            evidence.nextHunkOffset = tail.range(of: Data("\n@@ ".utf8)).map { size + $0.lowerBound + 1 }
            let start = ContinuousClock.now
            let file = try XCTUnwrap(ChangesetReviewReader.materialize(evidence))
            let elapsed = start.duration(to: .now)
            print("CHANGESET_IOS_DEBUG bytes=\(size) rows=\(file.changes.count) bytes_to_ready_rows=\(elapsed)")
            XCTAssertFalse(file.changes.isEmpty)
        }
    }

    func testPollCheckedLoadRejectsIndependentlyReadContentsEvenWhenBothProbesMatch() async throws {
        let host = ChangesetTestHost()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        // The patch and both probes see A. Only the independently captured
        // contents see B, which the old read() path published under A.
        await host.overrideOutput("content:file.txt", Data("B\n".utf8))
        do {
            _ = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:],
                                      requested: nil, reveal: [], contents: true)
            XCTFail("unchecked contents escaped the poll publication gate")
        } catch ChangesetReadError.changed {} catch { XCTFail("unexpected error: \(error)") }
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2)
        XCTAssertEqual(recording.operations.filter { $0 == "checkedDiff" }.count, 1)
    }

    func testInterpretationComparisonIncludesNestedSignaturesStatusRemovalAndRenameSources() async throws {
        let (_, _, result) = try await fixture()
        let base = result.probe
        XCTAssertFalse(ChangesetReviewReader.interpretationChanged(from: base, to: base))
        XCTAssertTrue(ChangesetReviewReader.interpretationChanged(from: nil, to: base))
        for name in [".gitattributes", "dir/.gitattributes"] {
            var before = base
            before.fingerprint.files.append(.init(path: .init(name), signature: "A"))
            var after = before
            after.fingerprint.files[after.fingerprint.files.count - 1].signature = "B"
            XCTAssertTrue(ChangesetReviewReader.interpretationChanged(from: before, to: after))
            XCTAssertTrue(ChangesetReviewReader.interpretationChanged(from: before, to: base), "removal")
            XCTAssertTrue(ChangesetReviewReader.interpretationChanged(from: base, to: before), "addition")
            after = before
            after.status?.entries += ChangesetParsers.status(Data("? \(name)\0".utf8)).entries
            XCTAssertTrue(ChangesetReviewReader.interpretationChanged(from: before, to: after), "status-only")
        }
        var unrelated = base
        unrelated.fingerprint.files.append(.init(path: .init(".gitattributes.backup"), signature: "changed"))
        XCTAssertFalse(ChangesetReviewReader.interpretationChanged(from: base, to: unrelated))
        var renamed = base
        var entry = try XCTUnwrap(base.status?.entries.first)
        entry.path = .init("renamed.txt"); entry.originalPath = .init("sub/.gitattributes")
        renamed.status?.entries.append(entry)
        XCTAssertTrue(ChangesetReviewReader.interpretationChanged(from: base, to: renamed))
    }

    func testAttributesChangeClearsAllPagesPrefetchAndRowsBeforeReloading() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt", "sub/.gitattributes", "large.txt"],
                                     patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.select(.init("large.txt")); await model.waitForCurrentRead()
        model.loadMore(); await model.waitForCurrentRead()
        let before = try XCTUnwrap(model.snapshot)
        let advanced = try XCTUnwrap(model.loadedFile?.nextOffset)
        let gate = ChangesetTestGate()
        await host.replace("attributes changed", path: "sub/.gitattributes")
        await host.pauseOperation("checkedDiff", gate: gate)
        model.refresh(force: true)
        await gate.waitUntilEntered()
        XCTAssertTrue(model.snapshot?.files.isEmpty == true)
        XCTAssertTrue(model.rows(split: false).isEmpty)
        await gate.release()
        await model.waitForCurrentRead()
        XCTAssertLessThan(try XCTUnwrap(model.loadedFile?.nextOffset), advanced)
        for path in before.files.keys {
            XCTAssertNotEqual(model.snapshot?.files[path]?.revision, before.files[path]?.revision, "discard all cached files")
        }
        XCTAssertEqual(model.snapshot?.probe.fingerprint.files.first { $0.path == .init("file.txt") },
                       before.probe.fingerprint.files.first { $0.path == .init("file.txt") }, "unrelated bytes stayed unchanged")
    }

    func testScrollRowLookupFollowsFortyThousandRowsPagesRevisionsAndLayoutCaches() async throws {
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true); await model.waitForCurrentRead()
        while model.loadedFile?.nextOffset != nil {
            let prefixID = try XCTUnwrap(model.rows(split: false).last?.id)
            model.loadMore(); await model.waitForCurrentRead()
            XCTAssertNotNil(model.row(id: prefixID, split: false))
        }
        XCTAssertEqual(model.loadedFile?.changes.count, 40_001)
        for split in [false, true] {
            let rows = model.rows(split: split)
            for row in rows { XCTAssertEqual(model.row(id: row.id, split: split), row) }
            XCTAssertNil(model.row(id: "missing", split: split))
        }
        let oldID = try XCTUnwrap(model.rows(split: false).last?.id)
        await host.replacePatch(Data("diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n@@ -1 +1 @@\n-old\n+replacement\n".utf8), path: "large.txt", fingerprintText: "replacement")
        model.refresh(force: true); await model.waitForCurrentRead()
        XCTAssertNil(model.row(id: oldID, split: false), "an old revision cannot address a replacement row")
        model.setVisible(false, foreground: true)

        let gapModel = ChangesetReviewHarness.make(scene: "gap")
        gapModel.setVisible(true, foreground: true)
        for fullFile in [false, true, false] {
            if gapModel.readerState.fullFile != fullFile { gapModel.toggleFullFile() }
            // Check fallback indices immediately as well as the detached decorated caches.
            for split in [false, true] {
                for row in gapModel.rows(split: split) { XCTAssertEqual(gapModel.row(id: row.id, split: split), row) }
            }
            await gapModel.waitForCurrentRead()
            for split in [false, true] {
                for row in gapModel.rows(split: split) { XCTAssertEqual(gapModel.row(id: row.id, split: split), row) }
            }
        }
        let gap = try XCTUnwrap(gapModel.rows(split: false).first { $0.gapCount > 0 })
        gapModel.expandGap(gap.id); await gapModel.waitForCurrentRead()
        XCTAssertNil(gapModel.row(id: gap.id, split: false), "a collapsed-gap ID cannot address an expanded row")
        for split in [false, true] {
            for row in gapModel.rows(split: split) { XCTAssertEqual(gapModel.row(id: row.id, split: split), row) }
        }
        gapModel.setVisible(false, foreground: true)
    }

    func testRowsKeyIncludesModeGapsAndAnchors() {
        let revision = UUID()
        let key = ChangesetRowsKey(revision: revision, fullFile: false, gaps: [], anchors: [])
        var other = key; other.revision = UUID(); XCTAssertNotEqual(key, other)
        other = key; other.fullFile = true; XCTAssertNotEqual(key, other)
        other = key; other.gaps = ["gap"]; XCTAssertNotEqual(key, other)
        other = key; other.viewport = .init(path: .init("file"), side: .new, startLine: 1, endLine: 1, quotedLines: [.init("line")])
        XCTAssertNotEqual(key, other)
        other = key; other.anchors = [.init(path: .init("file"), side: .new, startLine: 1, endLine: 1, quotedLines: [.init("line")])]
        XCTAssertNotEqual(key, other)
    }

    func testFullModeImmediatelyInvalidatesRowsAndRebuildsAfterVisibilityResumes() async throws {
        let model = ChangesetReviewHarness.make(scene: "gap")
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        let full = try XCTUnwrap(model.loadedFile?.full)
        XCTAssertLessThan(model.rows(split: false).count, full.count)
        model.toggleFullFile()
        XCTAssertEqual(model.rows(split: false), full, "old changes-only cache must stop matching immediately")
        model.setVisible(false, foreground: false)
        model.setVisible(true, foreground: true)
        await model.waitForCurrentRead()
        XCTAssertEqual(model.rows(split: false), full)
        model.toggleFullFile(); await model.waitForCurrentRead()
        let gap = try XCTUnwrap(model.rows(split: false).first { $0.gapCount > 0 })
        model.expandGap(gap.id); await model.waitForCurrentRead()
        XCTAssertFalse(model.rows(split: false).contains { $0.id == gap.id && $0.gapCount > 0 })
    }

    func testCancellingRowRebuildCancelsItsDetachedWorker() async throws {
        let gate = ChangesetTestGate()
        let task = Task {
            try await ChangesetRowCache.detached {
                await gate.enter()
                try Task.checkCancellation()
                return true
            }
        }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("detached row worker ignored parent cancellation") }
        catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
    }

    func testCappedContentsStaySettledAcrossPollsAndTogglesUntilRetryOrChange() async throws {
        let host = ChangesetTestHost()
        await host.capContents(true)
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.readerState.fullFile = true
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertTrue(model.loadedFile?.contentsAttempted == true)
        XCTAssertNil(model.loadedFile?.full)
        await host.resetRecording()
        model.refresh(force: true); await model.waitForCurrentRead()
        model.toggleFullFile(); model.toggleFullFile(); await model.waitForCurrentRead()
        var recording = await host.recording()
        XCTAssertFalse(recording.operations.contains("content"))
        XCTAssertFalse(recording.operations.contains("checkedDiff"))
        await host.resetRecording()
        model.retry(); await model.waitForCurrentRead()
        recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "content" }.count, 2)
        XCTAssertEqual(recording.operations.filter { $0 == "checkedDiff" }.count, 1)
        await host.resetRecording(); await host.replace("NEW")
        model.refresh(force: true); await model.waitForCurrentRead()
        recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "content" }.count, 2)
    }

    func testRetainedByteLimitsStopWithoutDiscardingPreviouslyAcceptedPages() async throws {
        let (_, _, result) = try await fixture()
        let previous = try XCTUnwrap(result.files[.init("file.txt")])
        var diff = previous.diff
        diff.hunks[0].lines[0].content = .init(Data(repeating: 120, count: 8_192))
        let incoming = ChangesetLoadedFile.make(diff, old: nil, new: nil)
        XCTAssertGreaterThan(incoming.retainedBytes, previous.retainedBytes)
        let limited = ChangesetReviewReader.retaining(incoming, previous: previous, fileLimit: previous.retainedBytes)
        XCTAssertEqual(limited.diff.hunks, previous.diff.hunks)
        XCTAssertEqual(limited.stopReason, .retainedByteLimit)
        XCTAssertTrue(limited.stopped); XCTAssertFalse(limited.complete); XCTAssertNil(limited.nextOffset)
        XCTAssertLessThanOrEqual(limited.retainedBytes, previous.retainedBytes)
        XCTAssertEqual(ChangesetReviewReader.maximumFileBytes, 64 * 1024 * 1024)
        XCTAssertEqual(ChangesetReviewReader.maximumReaderBytes, 192 * 1024 * 1024)
    }

    func testReaderWideByteBudgetIncludesCachedFilesAndStoppedMetadata() async throws {
        let (_, _, result) = try await fixture()
        let file = try XCTUnwrap(result.files[.init("file.txt")])
        var files: [ReviewBytes: ChangesetLoadedFile] = [.init("a"): file, .init("b"): file]
        var retainedBytes = file.retainedBytes * 2
        let limit = file.retainedBytes * 2 + 100
        ChangesetReviewReader.store(file, path: .init("c"), in: &files, retainedBytes: &retainedBytes, fileLimit: limit, readerLimit: limit)
        XCTAssertEqual(files[.init("c")]?.stopReason, .retainedByteLimit)
        XCTAssertEqual(retainedBytes, files.values.reduce(0) { $0 + $1.retainedBytes })
        XCTAssertLessThanOrEqual(retainedBytes, limit)
        XCTAssertTrue(files.values.contains { $0.stopped })
    }

    func testUntrackedSingleHunkPagesToLastLineThroughCheckedGate() async throws {
        let host = ChangesetTestHost(paths: ["large.txt"], untracked: ["large.txt"], patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertNotNil(model.loadedFile?.continuation)
        XCTAssertFalse(model.loadedFile?.stopped == true)
        let cold = await host.recording()
        XCTAssertEqual(cold.operations.count, 15, "eight-command probe, first checked page, six-command after-probe")
        await host.resetRecording()
        var pages = 1
        while model.loadedFile?.nextOffset != nil {
            let ids = try XCTUnwrap(model.loadedFile).changes.map(\.id)
            model.rowAppeared(try XCTUnwrap(model.rows(split: true).last?.id), split: true)
            XCTAssertTrue(model.loadingMore)
            await model.waitForCurrentRead()
            XCTAssertEqual(model.loadedFile?.changes.prefix(ids.count).map(\.id), ids)
            pages += 1
            XCTAssertLessThan(pages, 20)
        }
        let file = try XCTUnwrap(model.loadedFile)
        XCTAssertTrue(file.complete); XCTAssertFalse(file.stopped)
        XCTAssertNil(file.stopReason); XCTAssertNil(file.continuation)
        XCTAssertEqual(file.diff.hunks.count, 1)
        XCTAssertEqual(file.diff.hunks.first?.lines.count, 40_000)
        XCTAssertEqual(file.diff.hunks.last?.lines.last?.content, .init("added line 40000"))
        XCTAssertEqual(file.diff.hunks, try ChangesetParsers.diffPage(singleHunkPatch(), maximumLines: 200_000).file.hunks)
        let recording = await host.recording()
        XCTAssertEqual(pages, 8)
        XCTAssertEqual(recording.operations, Array(repeating: "checkedDiff", count: 7))
        await host.resetRecording()
        model.refresh(force: true); await model.waitForCurrentRead()
        let poll = await host.recording()
        XCTAssertEqual(poll.operations.count, 6, "untracked metadata adds one numstat batch")
        XCTAssertFalse(poll.operations.contains("checkedDiff"))
        XCTAssertEqual(model.loadedFile?.revision, file.revision)
    }

    func testSingleLineBeyondWindowKeepsExplicitStoppedState() async throws {
        let host = ChangesetTestHost()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        var load = try await reader.checkedLoad(probe: probe, summary: XCTUnwrap(probe.list.files.first))
        let patch = Data(("diff --git a/file.txt b/file.txt\n--- a/file.txt\n+++ b/file.txt\n@@ -0,0 +1 @@\n+" +
            String(repeating: "x", count: ChangesetCommands.maximumBytes * 2) + "\n").utf8)
        load.evidence.patch = Data(patch.prefix(ChangesetCommands.maximumBytes))
        load.evidence.patchCapped = true; load.evidence.nextHunkOffset = nil
        var file = try XCTUnwrap(ChangesetReviewReader.materialize(load.evidence))
        // A header-only page can advance to the hunk once. The line itself
        // cannot advance within the byte window and must settle explicitly.
        if let offset = file.nextOffset {
            load.evidence.offset = offset
            load.evidence.prefixChecksum = ChangesetParsers.prefixChecksumValue(Data(patch.prefix(offset)))
            load.evidence.patch = Data(patch.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
            file = try XCTUnwrap(ChangesetReviewReader.materialize(load.evidence, previous: file))
        }
        XCTAssertTrue(file.stopped); XCTAssertFalse(file.complete); XCTAssertNil(file.nextOffset)
        XCTAssertEqual(file.stopReason, .pageLimit)
    }

    func testHugeHunkThenSmallHunksRemainReachableWithIncrementalSplitPairing() async throws {
        var patch = "diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n@@ -1,20002 +1,20002 @@\n context start\n"
        patch += (1...20_000).map { "-old \($0)\n" }.joined()
        patch += (1...20_000).map { "+new \($0)\n" }.joined()
        patch += " context end\n@@ -20010,3 +20010,3 @@\n context before\n-old tail\n+new tail\n context after\n@@ -20020 +20020 @@\n-last old\n+last new\n"
        let bytes = Data(patch.utf8)
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": bytes])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        var pages = 1
        while model.loadedFile?.nextOffset != nil {
            model.rowAppeared(try XCTUnwrap(model.rows(split: true).last?.id), split: true)
            await model.waitForCurrentRead()
            pages += 1; XCTAssertLessThan(pages, 20)
            let file = try XCTUnwrap(model.loadedFile)
            XCTAssertEqual(file.split, ChangesetLoadedFile.make(file.diff, old: nil, new: nil).split)
        }
        let file = try XCTUnwrap(model.loadedFile)
        XCTAssertTrue(file.complete); XCTAssertFalse(file.stopped)
        XCTAssertEqual(file.diff.hunks.count, 3)
        XCTAssertEqual(file.diff.hunks.last?.lines.last?.content, .init("last new"))
        XCTAssertEqual(file.diff.hunks, try ChangesetParsers.diffPage(bytes, maximumLines: 200_000).file.hunks)
    }

    func testHeaderOnlyFirstPageReplacesFileTargetWhenLinesArrive() async throws {
        let header = "diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n"
        // The line fits in a fresh window, but not behind the hunk header in
        // page one. The parser advances to the header without any rows first.
        let bytes = Data((header + "@@ -0,0 +1 @@\n+" + String(repeating: "x", count: 98_270) + "\n").utf8)
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": bytes])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        XCTAssertTrue(model.loadedFile?.changes.isEmpty == true)
        XCTAssertNotNil(model.loadedFile?.nextOffset)
        model.loadMore(); await model.waitForCurrentRead()
        let file = try XCTUnwrap(model.loadedFile)
        XCTAssertTrue(file.complete); XCTAssertFalse(file.stopped)
        XCTAssertEqual(file.targets.count, 1)
        XCTAssertNotNil(file.targets.first?.lineID)
        XCTAssertEqual(file.targets.first?.changeIndex, 0)
        XCTAssertEqual(file.targets, ChangesetLoadedFile.make(file.diff, old: nil, new: nil).targets)
    }

    func testContinuationSurvivesUnchangedPoll() async throws {
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        model.loadMore(); await model.waitForCurrentRead()
        // Repeated poll/page cycles also prove an unchanged poll's newer
        // private refresh state cannot be rolled back by the next append.
        for _ in 0..<2 {
            let before = try XCTUnwrap(model.loadedFile)
            XCTAssertNotNil(before.continuation)
            await host.resetRecording()
            model.refresh(force: true); await model.waitForCurrentRead()
            XCTAssertEqual(model.loadedFile?.revision, before.revision)
            XCTAssertEqual(model.loadedFile?.continuation, before.continuation)
            XCTAssertEqual(model.loadedFile?.nextOffset, before.nextOffset)
            XCTAssertEqual(model.loadedFile?.nextHunkIndex, before.nextHunkIndex)
            let poll = await host.recording()
            XCTAssertEqual(poll.operations.count, 5)
            XCTAssertFalse(poll.operations.contains("checkedDiff"))
            await host.resetRecording()
            model.loadMore(); await model.waitForCurrentRead()
            XCTAssertGreaterThan(try XCTUnwrap(model.loadedFile?.nextOffset), try XCTUnwrap(before.nextOffset))
            XCTAssertEqual(model.loadedFile?.changes.prefix(before.changes.count).map(\.id), before.changes.map(\.id))
            let page = await host.recording()
            XCTAssertEqual(page.operations, ["checkedDiff"])
        }
    }

    func testChangedFileRejectsContinuationAndRereadsFreshPageWithoutMixing() async throws {
        for untracked in [false, true] {
            let host = ChangesetTestHost(paths: ["large.txt"], untracked: untracked ? ["large.txt"] : [],
                                         patches: ["large.txt": singleHunkPatch()])
            let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
            model.setVisible(true, foreground: true)
            defer { model.setVisible(false, foreground: true) }
            await model.waitForCurrentRead()
            model.loadMore(); await model.waitForCurrentRead()
            let old = try XCTUnwrap(model.loadedFile)
            let changed = Data(String(decoding: singleHunkPatch(), as: UTF8.self).replacingOccurrences(of: "added line", with: "newer line").utf8)
            await host.replacePatch(changed, path: "large.txt", fingerprintText: "changed")
            await host.resetRecording()
            model.loadMore(); await model.waitForCurrentRead()
            let fresh = try XCTUnwrap(model.loadedFile)
            XCTAssertLessThan(try XCTUnwrap(fresh.nextOffset), try XCTUnwrap(old.nextOffset))
            XCTAssertEqual(fresh.diff.hunks.first?.lines.first?.content, .init("newer line 1"))
            XCTAssertTrue(fresh.diff.hunks.flatMap(\.lines).allSatisfy { $0.content.text.hasPrefix("newer line") })
            XCTAssertNil(model.failure)
            let recording = await host.recording()
            XCTAssertEqual(recording.operations.first, "checkedDiff")
            XCTAssertEqual(recording.operations.dropFirst().first, "locate")
            XCTAssertEqual(recording.operations.filter { $0 == "checkedDiff" }.count, 2)
            XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 2)
        }
    }

    func testRestoredDraftMustReconcileBeforePrepareOrSendWhileSelectedFileIsReady() async throws {
        for headChanged in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-reconcile-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("state.json")
            var saved = ChangesetReaderState()
            saved.selectedFile = .init("file.txt")
            saved.branch = "feature"
            saved.head = String(repeating: headChanged ? "b" : "a", count: 40)
            saved.drafts = [.init(comment: .init(id: "saved", anchor: .init(path: .init("file.txt"), side: .new,
                startLine: 1, endLine: 1, quotedLines: [.init("new")]), text: "keep this quote"))]
            await ChangesetDraftFile(url: url).save(saved)
            let host = ChangesetTestHost(paths: ["file.txt", "other.txt"])
            await host.replace("NEW")
            let gate = ChangesetTestGate()
            await host.pauseOperation("diffs", gate: gate)
            let model = makeModel(hostID: "host", directory: .init("/repo"),
                execute: { try await host.execute($0, limit: $1) }, persistenceURL: url)
            model.setVisible(true, foreground: true)
            defer { if model.visible { model.setVisible(false, foreground: true) } }
            await gate.waitUntilEntered()
            XCTAssertNotNil(model.loadedFile)
            XCTAssertFalse(model.rows(split: false).isEmpty)
            XCTAssertFalse(model.loading, "selected-file display must not wait for draft reconciliation")
            XCTAssertEqual(model.readerState.drafts, saved.drafts, "the gate holds the unreconciled saved quote")
            XCTAssertThrowsError(try model.prepareReview(recipientID: "agent"))
            let messages = ChangesetTestMessages()
            if let fingerprint = model.snapshot?.probe.fingerprint {
                do {
                    try await model.send(document: model.document(), expected: fingerprint) {
                        await messages.append($0)
                    }
                    XCTFail("an unreconciled draft must not be sent under the published fingerprint")
                } catch {}
            } else { XCTFail("selected-file publication must include its fingerprint") }
            let writes = await host.writeCountValue(), sent = await messages.recorded()
            XCTAssertEqual(writes, 0)
            XCTAssertTrue(sent.isEmpty)
            await gate.release(); await model.waitForCurrentRead()
            XCTAssertNil(model.failure)
            XCTAssertEqual(model.readerState.drafts.first?.outdated, true)
            let prepared = try model.prepareReview(recipientID: "agent")
            XCTAssertEqual(prepared.document.comments.first?.anchor.quotedLines, [.init("new")])
            XCTAssertEqual(prepared.document.comments.first?.text, "[written against an earlier version]\nkeep this quote")
            try await model.send(document: prepared.document, expected: prepared.fingerprint) { await messages.append($0) }
            let reconciledWrites = await host.writeCountValue(), reconciledSent = await messages.recorded()
            XCTAssertEqual(reconciledWrites, 1, "sending becomes available after reconciliation")
            XCTAssertEqual(reconciledSent.count, 1)
            model.setVisible(false, foreground: true)
            await model.finishClosing()
        }
    }

    func testSelectedCheckedLoadPublishesBeforeBlockedPrefetchAndAfterProbe() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt"])
        let gate = ChangesetTestGate()
        await host.pauseOperation("diffs", gate: gate)
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await gate.waitUntilEntered()
        XCTAssertEqual(model.loadedFile?.diff.path, .init("file.txt"))
        XCTAssertFalse(model.rows(split: false).isEmpty)
        XCTAssertFalse(model.loading, "background prefetch must not keep the selected file loading")
        model.refresh(force: true) // must queue a pass, never overlap the occupied read lane
        let recording = await host.recording()
        XCTAssertLessThan(try XCTUnwrap(recording.operations.firstIndex(of: "checkedDiff")),
                          try XCTUnwrap(recording.operations.firstIndex(of: "diffs")))
        XCTAssertEqual(recording.operations.filter { $0 == "locate" }.count, 1)
        await gate.release(); await model.waitForCurrentRead()
    }

    func testUntrackedPrefetchOverlapsWithinAdmissionWithoutHoldingSelectedLoading() async throws {
        let names = (0..<6).map { "u\($0).txt" }
        let host = ChangesetTestHost(paths: ["file.txt"] + names, untracked: Set(names))
        let first = ChangesetTestGate(), second = ChangesetTestGate()
        await host.pauseOperation("checkedDiff:u0.txt", gate: first)
        await host.pauseOperation("checkedDiff:u1.txt", gate: second)
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        await first.waitUntilEntered()
        for _ in 0..<200 {
            if await second.calls > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let starts = await second.calls
        XCTAssertEqual(starts, 1, "a second untracked prefetch must start before the first completes")
        XCTAssertNotNil(model.loadedFile)
        XCTAssertFalse(model.loading)
        model.refresh(force: true)
        let during = await host.recording()
        XCTAssertEqual(during.operations.filter { $0 == "locate" }.count, 1, "background work still occupies the poll lane")
        XCTAssertLessThanOrEqual(during.peak, 3)
        await first.release(); await second.release()
        await model.waitForCurrentRead()
        for name in names { XCTAssertNotNil(model.snapshot?.files[.init(name)]) }
        let final = await host.recording()
        XCTAssertLessThanOrEqual(final.peak, 3)
        model.setVisible(false, foreground: true)
    }

    func testCancelledQueuedOpenAndPageFinishBeforeOccupiedCommandsRelease() async throws {
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": singleHunkPatch()])
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        let summary = try XCTUnwrap(probe.list.files.first)
        let initial = try await reader.checkedLoad(probe: probe, summary: summary)
        let page = try XCTUnwrap(initial.file)
        let gates = [ChangesetTestGate(), ChangesetTestGate(), ChangesetTestGate()]
        let operations = ["worktrees", "status", "branches"]
        var occupied: [Task<ReviewCommandOutput, Error>] = []
        for (operation, gate) in zip(operations, gates) {
            await host.pauseOperation(operation, gate: gate)
            occupied.append(Task { try await reader.command(.init(operation: operation, directory: .init("/repo")), priority: true) })
            await gate.waitUntilEntered()
        }
        let completions = ChangesetTestMessages()
        let queued = [nil, page].map { previous in
            Task {
                do {
                    _ = try await reader.checkedLoad(probe: probe, summary: summary, previous: previous)
                    await completions.append("unexpected success")
                } catch is CancellationError { await completions.append("cancelled") }
                catch { await completions.append("unexpected error") }
            }
        }
        for _ in 0..<200 {
            if await reader.queuedCommandCount == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await reader.queuedCommandCount
        XCTAssertEqual(waiting, 2)
        for task in queued { task.cancel() }
        for _ in 0..<200 {
            if await completions.recorded().count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let cancelled = await completions.recorded()
        XCTAssertEqual(cancelled, ["cancelled", "cancelled"], "cancellation must finish while all three unrelated commands remain held")
        let remaining = await reader.queuedCommandCount
        XCTAssertEqual(remaining, 0)
        for gate in gates { await gate.release() }
        for task in occupied { _ = try await task.value }
        for task in queued { await task.value }
        // Race queued cancellation with the transfer of the only slot.
        let serial = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) }, probeConcurrency: 1)
        for _ in 0..<20 {
            let gate = ChangesetTestGate()
            await host.pauseOperation("status", gate: gate)
            let blocker = Task { try await serial.command(.init(operation: "status", directory: .init("/repo")), priority: true) }
            await gate.waitUntilEntered()
            let task = Task { try await serial.command(.init(operation: "branches", directory: .init("/repo")), priority: true) }
            for _ in 0..<200 {
                if await serial.queuedCommandCount == 1 { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            let queuedCount = await serial.queuedCommandCount
            XCTAssertEqual(queuedCount, 1)
            task.cancel()
            await gate.release()
            _ = try await blocker.value
            do { _ = try await task.value; XCTFail("cancelled waiter executed") } catch is CancellationError {}
            _ = try await serial.command(.init(operation: "branches", directory: .init("/repo")), priority: true)
        }
        let next = try await reader.checkedLoad(probe: probe, summary: summary, previous: page)
        XCTAssertGreaterThan(next.file?.changes.count ?? 0, page.changes.count)
        let end = await host.recording()
        XCTAssertEqual(end.active, 0); XCTAssertLessThanOrEqual(end.peak, 3)
    }

    func testBackgroundAdmissionReservesThirdSlotForInteractiveCheckedRead() async throws {
        let host = ChangesetTestHost()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let probe = try await reader.probe(directory: .init("/repo"), compare: nil)
        let worktrees = ChangesetTestGate(), status = ChangesetTestGate(), branches = ChangesetTestGate()
        await host.resetRecording()
        await host.pauseOperation("worktrees", gate: worktrees)
        await host.pauseOperation("status", gate: status)
        await host.pauseOperation("branches", gate: branches)
        let first = Task { try await reader.command("worktrees", directory: .init("/repo")) }
        let second = Task { try await reader.command("status", directory: .init("/repo")) }
        await worktrees.waitUntilEntered(); await status.waitUntilEntered()
        let third = Task { try await reader.command("branches", directory: .init("/repo")) }
        for _ in 0..<20 { await Task.yield() }
        let summary = try XCTUnwrap(probe.list.files.first)
        let interactive = Task { try await reader.checkedLoad(probe: probe, summary: summary) }
        for _ in 0..<100 {
            if await host.recording().operations.contains("checkedDiff") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let during = await host.recording()
        XCTAssertTrue(during.operations.contains("checkedDiff"), "two blocked background reads must leave an interactive slot")
        XCTAssertFalse(during.operations.contains("branches"), "third background read stays queued")
        XCTAssertEqual(during.peak, 3)
        await worktrees.release(); await status.release(); await branches.release()
        _ = try await first.value; _ = try await second.value; _ = try await third.value
        let load = try await interactive.value
        XCTAssertTrue(ChangesetReviewReader.validates(load, against: probe))
    }

    func testUnchangedPollDefersDiscoveryButKeepsEveryChangeDetectionCommand() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt"])
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let first = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [])
        await host.resetRecording()
        let unchanged = try await reader.read(directory: .init("/repo"), compare: nil, state: first.refresh,
                                              loaded: first.files, requested: nil, reveal: [])
        let recording = await host.recording()
        XCTAssertTrue(unchanged.unchanged)
        XCTAssertEqual(recording.operations.count, 5)
        XCTAssertEqual(Set(recording.operations), ["locate", "worktrees", "status", "numstat", "fingerprints"])
        XCTAssertEqual(unchanged.probe.fingerprint, first.probe.fingerprint)
        XCTAssertEqual(unchanged.probe.branches, first.probe.branches)
        XCTAssertEqual(unchanged.probe.defaultBranch, first.probe.defaultBranch)
    }

    func testFirstListAndSelectedOpenPublishAtTheirCommandBoundaries() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt"])
        let milestones = ChangesetTestMessages()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        _ = try await reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [],
            onProbe: { _ in
                let recording = await host.recording()
                await milestones.append("list:\(recording.operations.count)")
            }, onChecked: { probe, load in
                let recording = await host.recording()
                await milestones.append("open:\(recording.operations.count):\(ChangesetReviewReader.validates(load, against: probe))")
            })
        let marks = await milestones.recorded()
        XCTAssertEqual(marks, ["list:7", "open:8:true"])
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.count, 14, "seven-command list, selected checked load, one prefetch, five-command after-probe")
        XCTAssertEqual(recording.operations.filter { $0 == "branches" }.count, 1)
        XCTAssertEqual(recording.operations.filter { $0 == "defaultBranch" }.count, 1)
    }

    func testExplicitRetryRefreshesBranchDiscoveryAndSelectedFile() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "other.txt"])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead(); await host.resetRecording()
        model.retry(); await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "branches" }.count, 1)
        XCTAssertEqual(recording.operations.filter { $0 == "defaultBranch" }.count, 1)
        XCTAssertEqual(recording.operations.filter { $0 == "checkedDiff" }.count, 1)
    }

    func testSplitVisibilityContinuesAcrossSuccessivePagesThatAddZeroRows() async throws {
        let patch = Data(("diff --git a/large.txt b/large.txt\n--- a/large.txt\n+++ b/large.txt\n@@ -1,20000 +1,20000 @@\n" +
            (1...20_000).map { "-old line \($0)\n" }.joined() +
            (1...20_000).map { "+new line \($0)\n" }.joined()).utf8)
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": patch])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        for _ in 0..<10 {
            if model.rows(split: true).count == 20_001 { break }
            model.rowAppeared(try XCTUnwrap(model.rows(split: true).last?.id), split: true)
            await model.waitForCurrentRead()
        }
        XCTAssertEqual(model.rows(split: true).count, 20_001)
        XCTAssertNotNil(model.loadedFile?.nextOffset)
        let ids = model.rows(split: true).map(\.id)
        await host.resetRecording()
        // The visible deletion edge does not appear again when additions fill
        // its cells. One event must cause multiple checked publications.
        model.rowAppeared(try XCTUnwrap(ids.last), split: true)
        await model.waitForCurrentRead()
        XCTAssertTrue(try XCTUnwrap(model.loadedFile).complete)
        XCTAssertNil(model.loadedFile?.nextOffset)
        XCTAssertEqual(model.rows(split: true).map(\.id), ids)
        XCTAssertEqual(model.rows(split: true).last?.new?.newLine, 20_000)
        let recording = await host.recording()
        XCTAssertGreaterThan(recording.operations.filter { $0 == "checkedDiff" }.count, 1)
        XCTAssertFalse(model.loadingMore)
    }

    func testDisappearingEdgeStopsAutomaticPagingAndFooterVisibilityCanRestartIt() async throws {
        let host = ChangesetTestHost(paths: ["large.txt"], patches: ["large.txt": singleHunkPatch()])
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        await model.waitForCurrentRead()
        await host.resetRecording()
        let gate = ChangesetTestGate()
        await host.pauseOperation("checkedDiff", gate: gate)
        let id = try XCTUnwrap(model.rows(split: false).last?.id)
        model.rowAppeared(id, split: false)
        await gate.waitUntilEntered()
        model.rowDisappeared(id, split: false)
        model.pageFooterVisibilityChanged(false)
        await gate.release(); await model.waitForCurrentRead()
        var recording = await host.recording()
        XCTAssertEqual(recording.operations, ["checkedDiff"])
        XCTAssertNotNil(model.loadedFile?.nextOffset)
        model.pageFooterVisibilityChanged(true)
        await model.waitForCurrentRead()
        XCTAssertTrue(try XCTUnwrap(model.loadedFile).complete)
        recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "checkedDiff" }.count, 7)
    }

    func testCollapsingFullFileProtectsViewportImmediatelyAndAfterRowBuildInBothLayouts() async throws {
        let model = ChangesetReviewHarness.make(scene: "gap")
        model.setVisible(true, foreground: true)
        defer { model.setVisible(false, foreground: true) }
        model.toggleFullFile(); await model.waitForCurrentRead()
        let line = try XCTUnwrap(model.loadedFile?.full?.first { $0.new?.newLine == 2 }?.new)
        model.rememberViewport(line, userInitiated: true)
        let unifiedID = try XCTUnwrap(model.viewportRowID(split: false))
        let splitID = try XCTUnwrap(model.viewportRowID(split: true))
        model.toggleFullFile()
        XCTAssertEqual(model.viewportRowID(split: false), unifiedID, "the scroll ID cannot disappear during the detached rebuild")
        XCTAssertEqual(model.viewportRowID(split: true), splitID)
        await model.waitForCurrentRead()
        XCTAssertEqual(model.viewportRowID(split: false), unifiedID)
        XCTAssertEqual(model.viewportRowID(split: true), splitID)
        XCTAssertTrue(model.rows(split: false).contains { $0.new?.newLine == 2 })
        // An outdated viewport must not keep an unchanged gap expanded.
        model.readerState.viewportOutdated = true
        await model.waitForCurrentRead()
        XCTAssertNil(model.viewportRowID(split: false))
        XCTAssertFalse(model.rows(split: false).contains { $0.new?.newLine == 2 })
    }

    func testQuoteLookupCachesByRevisionAndAnchorOffTheMainActor() async throws {
        let (model, _, result) = try await fixture()
        var file = try XCTUnwrap(result.files[.init("file.txt")])
        let line = try XCTUnwrap(file.diff.hunks.first?.lines.first { $0.kind == .addition })
        let anchor = ReviewAnchor(path: file.diff.path, side: .new, startLine: 1, endLine: 1, quotedLines: [line.content])
        let before = await model.reader.quoteLookupEvaluations
        var needed = await model.reader.needsContents(anchors: [anchor], in: file)
        XCTAssertFalse(needed)
        needed = await model.reader.needsContents(anchors: [anchor], in: file)
        XCTAssertFalse(needed)
        var count = await model.reader.quoteLookupEvaluations
        XCTAssertEqual(count, before + 1)
        var missing = anchor; missing.quotedLines = [.init("outside loaded hunks")]
        needed = await model.reader.needsContents(anchors: [missing], in: file)
        XCTAssertTrue(needed)
        file.revision = UUID()
        needed = await model.reader.needsContents(anchors: [anchor], in: file)
        XCTAssertFalse(needed)
        count = await model.reader.quoteLookupEvaluations
        XCTAssertEqual(count, before + 3)
    }

    func testFingerprintsStartBeforeBlockedWorktreeAndBranchDiscoveryFinish() async throws {
        let host = ChangesetTestHost(paths: ["file.txt"], delay: .milliseconds(5))
        await host.holdDiscoveryUntilFingerprint()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        _ = try await reader.probe(directory: .init("/repo"), compare: nil)
        let recording = await host.recording()
        let start = try XCTUnwrap(recording.events.firstIndex(of: "start:fingerprints"))
        XCTAssertLessThan(start, try XCTUnwrap(recording.events.firstIndex(of: "end:worktrees")))
        XCTAssertLessThan(start, try XCTUnwrap(recording.events.firstIndex(of: "end:branches")))
        XCTAssertEqual(recording.operations.count, 7)
        XCTAssertLessThanOrEqual(recording.peak, 2, "background work preserves the interactive admission slot")
    }

    func testFingerprintChunksOverlapButAssembleInPathOrder() async throws {
        // Two full fingerprint batches and one more path: three chunks.
        let names = (0..<(ChangesetCommands.maximumBatchPaths * 2 + 1)).map { String(format: "file-%03d.lock", $0) }
        let host = ChangesetTestHost(paths: names, delay: .milliseconds(10))
        for name in names { await host.replace(name, path: name) }
        await host.holdFirstFingerprintUntilSecondStarts()
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let bytes = try await reader.batch("fingerprints", directory: .init("/repo"), paths: names.map { .init($0) })
        let recording = await host.recording()
        XCTAssertEqual(recording.operations, ["fingerprints", "fingerprints", "fingerprints"])
        XCTAssertEqual(recording.peak, 2)
        await host.resetRecording()
        let serial = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) }, probeConcurrency: 1)
        let baseline = try await serial.batch("fingerprints", directory: .init("/repo"), paths: names.map { .init($0) })
        XCTAssertEqual(bytes, baseline)
    }

    func testEarlyFingerprintFailuresOnExcludedNestedPathsDoNotFailParentProbe() async throws {
        let host = ChangesetTestHost(paths: ["file.txt", "nested/untracked.txt"], untracked: ["nested/untracked.txt"], nestedWorktrees: ["/repo/nested"])
        await host.failBatchesContaining("nested/untracked.txt")
        let reader = ChangesetReviewReader(execute: { try await host.execute($0, limit: $1) })
        let result = try await reader.probe(directory: .init("/repo"), compare: nil)
        XCTAssertEqual(result.list.files.map(\.path), [.init("file.txt")])
        let recording = await host.recording()
        XCTAssertEqual(recording.operations.filter { $0 == "fingerprints" }.count, 2)
        XCTAssertEqual(recording.active, 0)
        await host.failBatchesContaining(nil)
        await host.overrideOutput("untrackedNumstat:nested/untracked.txt", Data("900\t0\t\0/dev/null\0nested/untracked.txt\0".utf8))
        let successful = try await reader.probe(directory: .init("/repo"), compare: nil)
        XCTAssertEqual(successful.fingerprint, result.fingerprint, "nested stats must not enter the raw parent fingerprint")
        XCTAssertEqual(Set(successful.hashes.keys), [.init("file.txt")])
    }

    /// Exercise real 96 KiB continuation windows. The row-ceiling case raises
    /// only byte admission so that the independent 200k ceiling is reachable.
    private func successiveLimitPages(lines: Int, fileLimit: Int) async throws -> (ChangesetLoadedFile, ChangesetReadResult, ChangesetTestHost, Int) {
        let (model, host, result) = try await fixture()
        var evidence = try await model.reader.checkedLoad(probe: result.probe, summary: XCTUnwrap(result.probe.list.files.first)).evidence
        let patch = Data(("diff --git a/file.txt b/file.txt\n--- a/file.txt\n+++ b/file.txt\n@@ -0,0 +1,\(lines) @@\n" + String(repeating: "+x\n", count: lines)).utf8)
        var file: ChangesetLoadedFile?, pages = 0, offset = 0
        repeat {
            evidence.offset = offset
            evidence.prefixChecksum = ChangesetParsers.prefixChecksumValue(Data(patch.prefix(offset)))
            evidence.patch = Data(patch.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
            evidence.patchCapped = offset + evidence.patch.count < patch.count
            evidence.nextHunkOffset = nil
            file = try ChangesetReviewReader.materialize(evidence, previous: file, fileLimit: fileLimit)
            pages += 1
            XCTAssertLessThan(pages, 20)
            guard let next = file?.nextOffset else { break }
            XCTAssertGreaterThan(next, offset); offset = next
        } while pages < 20
        return (try XCTUnwrap(file), result, host, pages)
    }

    private func assertLimitStaysSettled(_ file: ChangesetLoadedFile, result: ChangesetReadResult, host: ChangesetTestHost) async throws {
        XCTAssertTrue(file.stopped); XCTAssertTrue(file.showsStoppedRow)
        XCTAssertNil(file.nextOffset); XCTAssertNil(file.continuation)
        var stopped = result; stopped.files = [.init("file.txt"): file]
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        model.seed(stopped)
        model.setVisible(true, foreground: true); await model.waitForCurrentRead()
        defer { model.setVisible(false, foreground: true) }
        XCTAssertTrue(try XCTUnwrap(model.loadedFile).showsStoppedRow)
        await host.resetRecording()
        model.rowAppeared(model.rows(split: false).last?.id ?? "settled-file-edge", split: false)
        model.pageFooterVisibilityChanged(true)
        model.toggleFullFile(); model.toggleFullFile()
        model.refresh(force: true); await model.waitForCurrentRead()
        let recording = await host.recording()
        XCTAssertFalse(recording.operations.contains("checkedDiff"))
        XCTAssertFalse(recording.operations.contains("content"))
        XCTAssertTrue(try XCTUnwrap(model.loadedFile).showsStoppedRow)
    }

    func testSuccessivePagesCrossTwoHundredThousandRowCeilingAndStopReading() async throws {
        let (file, result, host, pages) = try await successiveLimitPages(lines: 200_010, fileLimit: Int.max)
        XCTAssertGreaterThan(pages, 1)
        XCTAssertEqual(file.changes.count, 200_000, "hunk headers count toward the display ceiling")
        XCTAssertEqual(file.stopReason, .pageLimit)
        XCTAssertEqual(file.diff.hunks.last?.lines.last?.newLine, 199_999)
        try await assertLimitStaysSettled(file, result: result, host: host)
    }

    func testSuccessivePagesCrossFileByteBudgetPreservePrefixAndStopReading() async throws {
        let (file, result, host, pages) = try await successiveLimitPages(lines: 100_000, fileLimit: ChangesetReviewReader.maximumFileBytes)
        XCTAssertGreaterThan(pages, 1)
        XCTAssertEqual(file.stopReason, .retainedByteLimit)
        XCTAssertLessThanOrEqual(file.retainedBytes, ChangesetReviewReader.maximumFileBytes)
        XCTAssertGreaterThan(file.changes.count, 1, "keep the previously admitted pages")
        XCTAssertLessThan(file.diff.hunks.last?.lines.last?.newLine ?? 0, 100_000)
        try await assertLimitStaysSettled(file, result: result, host: host)
    }

    // Command-count tests own every refresh. No wall-clock poll may race
    // parsing, assertions or a checked page on a slower coordinator simulator.
    private func makeModel(hostID: String, directory: ReviewBytes, execute: @escaping ChangesetExecute,
                           persistenceURL: URL? = nil, restoreAfter: Task<Void, Never>? = nil) -> ChangesetReviewModel {
        ChangesetReviewModel(hostID: hostID, directory: directory, execute: execute,
                             persistenceURL: persistenceURL, restoreAfter: restoreAfter, automaticallyPoll: false)
    }

    private func fixture() async throws -> (ChangesetReviewModel, ChangesetTestHost, ChangesetReadResult) {
        let host = ChangesetTestHost()
        let model = makeModel(hostID: "host", directory: .init("/repo"), execute: { try await host.execute($0, limit: $1) })
        let result = try await model.reader.read(directory: .init("/repo"), compare: nil, state: .init(), loaded: [:], requested: nil, reveal: [], contents: true)
        return (model, host, result)
    }
}

private actor ChangesetTestMessages {
    var messages: [String] = []
    func append(_ message: String) { messages.append(message) }
    func isEmpty() -> Bool { messages.isEmpty }
    func recorded() -> [String] { messages }
}

/// Exact core-built commands, raw stdout frames, separate stderr. No shell,
/// transport connection, filesystem repository or Agent Host is involved.
private actor ChangesetTestHost {
    private var replacement = "new"
    private var pathReplacements: [String: String] = [:]
    private var operationGates: [String: ChangesetTestGate] = [:]
    private var cappedContents = false
    private var writeFails = false
    private var writes = 0
    var diffReads = 0
    private let paths: [String]
    private let untracked: Set<String>
    private let delay: Duration
    private let nestedWorktrees: [String]
    private var patches: [String: Data]
    private var operations: [String] = []
    private var events: [String] = []
    private var active = 0
    private var peak = 0
    private var replacementOnDiff: String?
    private var replacementAfterNewContent: (text: String, path: String)?
    private var newContents: [String: Data] = [:]
    private var holdingContents = false
    private var holdingUntrackedStats = false
    private var contentStarts = 0
    private var outputOverrides: [String: Data] = [:]
    private var failedOperation: String?
    private var nextPrefixChecksum: UInt32?
    private var cappedBatchLimit: Int?
    private var locateGate: ChangesetTestGate?
    private var holdingWorktrees = false
    private var mergeBaseStarted = false
    private var discoveryWaitsForFingerprint = false
    private var fingerprintStarts = 0
    private var fingerprintWaitsForSecond = false
    private var failingBatchPath: String?
    private let comparisonContents: Bool
    init(paths: [String] = ["file.txt"], untracked: Set<String> = [], delay: Duration = .zero,
         nestedWorktrees: [String] = [], patches: [String: Data] = [:], comparisonContents: Bool = false) {
        self.paths = paths; self.untracked = untracked; self.delay = delay; self.nestedWorktrees = nestedWorktrees; self.patches = patches
        self.comparisonContents = comparisonContents
    }
    private func fingerprint(_ text: String) -> Data {
        let bytes = Data((text + "\n").utf8)
        let blob = Data("blob \(bytes.count)\0".utf8) + bytes
        return Data(("TESSERA_FP_V2\n-rw-r--r--\n" + Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined() + "\n").utf8)
    }
    func holdDiscoveryUntilFingerprint() { discoveryWaitsForFingerprint = true }
    func holdFirstFingerprintUntilSecondStarts() { fingerprintWaitsForSecond = true; fingerprintStarts = 0 }
    func failBatchesContaining(_ path: String?) { failingBatchPath = path }
    func recording() -> (operations: [String], peak: Int, active: Int, events: [String]) { (operations, peak, active, events) }
    func resetRecording() { precondition(active == 0); operations = []; events = []; peak = 0 }
    func replaceOnNextDiff(_ text: String) { replacementOnDiff = text }
    func replaceAfterNextNewContent(_ text: String, path: String) { replacementAfterNewContent = (text, path) }
    func lastNewContent(_ path: String) -> Data? { newContents[path] }
    func holdContentReadsUntilBothStart() { holdingContents = true; contentStarts = 0 }
    func holdUntrackedStatsUntilCancellation() { holdingUntrackedStats = true }
    func overrideOutput(_ key: String, _ bytes: Data?) { outputOverrides[key] = bytes }
    func failOperation(_ operation: String?) { failedOperation = operation }
    func overrideNextPrefixChecksum(_ checksum: UInt32) { nextPrefixChecksum = checksum }
    func capBatchesAbove(_ count: Int?) { cappedBatchLimit = count }
    func pauseNextLocate(_ gate: ChangesetTestGate) { locateGate = gate }
    func holdWorktreesUntilMergeBase() { holdingWorktrees = true; mergeBaseStarted = false }
    func waitForCommands(_ count: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while operations.count < count && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        return operations.count >= count
    }
    func replacePatch(_ patch: Data, path: String, fingerprintText: String) {
        patches[path] = patch; pathReplacements[path] = fingerprintText
    }
    func replace(_ text: String) { replacement = text }
    func replace(_ text: String, path: String) { pathReplacements[path] = text }
    func text(_ name: String) -> String { pathReplacements[name] ?? replacement }
    func pauseOperation(_ operation: String, gate: ChangesetTestGate) { operationGates[operation] = gate }
    func capContents(_ value: Bool) { cappedContents = value }
    func failWrites() { writeFails = true }
    func writeCountValue() -> Int { writes }
    func execute(_ shell: String, limit: Int) async throws -> ChangesetExecOutput {
        if shell.hasPrefix("(umask 077;") {
            writes += 1
            return writeFails ? .init(stdout: Data(), stderr: Data("permission denied".utf8))
                : .init(stdout: Data("/tmp/review folder/quoted\nname.json\0".utf8))
        }
        let head = String(repeating: "a", count: 40)
        var outputs: [String: (operation: String, bytes: Data, path: ReviewBytes?, side: ReviewSide?, request: ReviewCommandRequest)] = [:]
        func add(_ operation: String, _ output: Data, path: ReviewBytes? = nil, base: String? = nil,
                 revision: String? = nil, side: ReviewSide? = nil, directory: String = "/repo",
                 batch: [ReviewBytes]? = nil, checked: Bool = false, offset: Int? = nil) throws {
            var request = ReviewCommandRequest(operation: operation, directory: .init(directory))
            request.path = path; request.base = base; request.revision = revision; request.side = side
            request.paths = batch
            if operation == "pollStamp" { request.maximumBytes = 65 }
            if operation == "diffs" { request.originalPaths = batch?.map { _ in nil }; request.maximumBytes = ChangesetCommands.maximumBytes }
            if checked { request.checked = true; request.offset = offset ?? 0; request.maximumBytes = ChangesetCommands.maximumBytes }
            outputs[try ChangesetReviewReader.build(request).shell] = (checked ? "checkedDiff" : operation, output, path, side, request)
            // The reader pages status and numstat lists; fixtures fit one page.
            if ["status", "numstat", "worktrees"].contains(operation), !checked, operation == "numstat" || base == nil {
                var paged = request
                paged.offset = 0; paged.maximumBytes = ChangesetCommands.maximumBytes
                outputs[try ChangesetReviewReader.build(paged).shell] = (operation, output, path, side, paged)
            }
        }
        let stamp = SHA256.hash(data: Data(replacement.utf8)).map { String(format: "%02x", $0) }.joined()
        try add("pollStamp", Data((stamp + "\n").utf8))
        try add("locate", Data("/repo\0/repo/.git\0/repo/.git\0feature\0\(head)\0".utf8))
        let trees = "worktree /repo\0HEAD \(head)\0branch refs/heads/feature\0\0" +
            nestedWorktrees.map { "worktree \($0)\0HEAD \(head)\0branch refs/heads/nested\0\0" }.joined()
        try add("worktrees", Data(trees.utf8))
        try add("worktrees", Data(trees.utf8), directory: "/repo/.git")
        // Comparison-content fixtures read main at its own commit: old and new
        // reads of one path at a single commit would be the same command.
        let main = comparisonContents ? String(repeating: "b", count: 40) : head
        try add("mergeBase", Data((main + "\n").utf8), base: main, revision: head)
        try add("commitCount", Data("0\n".utf8), base: main, revision: head)
        var status = "# branch.oid \(head)\0# branch.head feature\0"
        var stats = ""
        for name in paths {
            if untracked.contains(name) { status += "? \(name)\0" }
            else {
                if patches[name]?.range(of: Data("new file mode".utf8)) != nil {
                    status += "1 A. N... 000000 100644 100644 \(String(repeating: "0", count: 40)) \(head) \(name)\0"
                    stats += "40000\t0\t\(name)\0"
                } else {
                    status += "1 .M N... 100644 100644 100644 \(head) \(head) \(name)\0"
                    stats += patches[name] == nil ? "1\t1\t\(name)\0" : "20000\t20000\t\(name)\0"
                }
            }
        }
        try add("status", Data(status.utf8))
        try add("numstat", Data(stats.utf8))
        try add("numstat", Data(stats.utf8), base: main, revision: head)
        try add("branches", Data("refs/heads/main\0\(main)\0\0\n".utf8))
        try add("branches", Data("refs/heads/main\0\(main)\0\0\n".utf8), revision: "refs/heads/main")
        try add("defaultBranch", Data("refs/heads/main\n".utf8))
        for name in paths {
            let path = ReviewBytes(name)
            if untracked.contains(name) { try add("untrackedNumstat", Data("1\t0\t\(name)\0".utf8), path: path) }
            try add("fingerprint", fingerprint(text(name)), path: path)
            try add("diff", Data("diff --git a/\(name) b/\(name)\n--- a/\(name)\n+++ b/\(name)\n@@ -1 +1 @@\n-old\n+\(text(name))\n".utf8), path: path)
            try add("content", Data("old\n".utf8), path: path, base: head, side: .old)
            try add("content", Data((text(name) + "\n").utf8), path: path)
        }
        // Register only batches reachable by the reader and recursive cap
        // fallback. Routing work stays linear in fixture paths, so command
        // latency tests measure scheduling rather than exponential shell builds.
        let visiblePaths = paths.filter { name in
            !nestedWorktrees.contains { "/repo/" + name == $0 || ("/repo/" + name).hasPrefix($0 + "/") }
        }
        let eligible = visiblePaths.filter { !untracked.contains($0) && patches[$0] == nil &&
            !$0.hasSuffix(".lock") && !$0.hasSuffix("-lock.json") && !$0.hasSuffix("-lock.yaml") }
        var batches: [[String]] = [], registered = Set<[String]>()
        func register(_ names: [String]) {
            guard !names.isEmpty, registered.insert(names).inserted else { return }
            // Fingerprint and untracked-count batches carry up to
            // maximumBatchPaths; diff batches keep maximumPaths.
            if names.count <= ChangesetCommands.maximumBatchPaths { batches.append(names) }
            for limit in [ChangesetCommands.maximumPaths, ChangesetCommands.maximumBatchPaths] where names.count > limit {
                for start in stride(from: 0, to: names.count, by: limit) {
                    register(Array(names[start..<min(start + limit, names.count)]))
                }
            }
            if names.count > 1 {
                let middle = names.count / 2
                register(Array(names[..<middle])); register(Array(names[middle...]))
            }
        }
        for names in [paths, visiblePaths, paths.filter(untracked.contains), visiblePaths.filter(untracked.contains), eligible] {
            register(names); register(names.sorted())
        }
        for selected in eligible {
            let others = eligible.filter { $0 != selected }; register(others); register(others.sorted())
        }
        for names in batches {
            let bytes = names.map { ReviewBytes($0) }
            let hashes = names.map { fingerprint(text($0)).map { String(format: "%02x", $0) }.joined() + "\n" }.joined()
            try add("fingerprints", Data(hashes.utf8), batch: bytes)
            if names.allSatisfy(untracked.contains) {
                let extra = names.reduce(into: Data()) { result, name in
                    // Git's real shape: a rename from /dev/null.
                    result += outputOverrides["untrackedNumstat:" + name] ?? Data("1\t0\t\0/dev/null\0\(name)\0".utf8)
                }
                try add("untrackedNumstats", extra, batch: bytes)
            }
            let patch = names.map { name in
                "diff --git a/\(name) b/\(name)\n--- a/\(name)\n+++ b/\(name)\n@@ -1 +1 @@\n-old\n+\(text(name))\n"
            }.joined()
            if names.count <= ChangesetCommands.maximumPaths { try add("diffs", Data(patch.utf8), batch: bytes) }
        }
        for name in paths {
            let patch = patches[name] ?? Data("diff --git a/\(name) b/\(name)\n--- a/\(name)\n+++ b/\(name)\n@@ -1 +1 @@\n-old\n+\(text(name))\n".utf8)
            if comparisonContents, let file = ChangesetParsers.diff(patch).files.first {
                try add("diff", Data(patch.prefix(ChangesetCommands.maximumBytes)), path: .init(name), base: main, revision: head, checked: true)
                try add("comparisonContent", file.oldPath == nil ? Data() : Data("old\n".utf8),
                    path: .init(name), base: main, side: .old)
                try add("comparisonContent", file.newPath == nil ? Data() : Data((text(name) + "\n").utf8),
                    path: .init(name), revision: head)
            }
            var offset = 0, metadata: ReviewDiffFile?, index = 0
            var continuation: ReviewHunkContinuation?
            var prefixChecksum: UInt32 = 1
            repeat {
                let bytes = Data(patch.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
                try add(untracked.contains(name) ? "untrackedDiff" : "diff", bytes, path: .init(name), checked: true, offset: offset)
                let end = offset + bytes.count
                let tail = Data(patch.dropFirst(end))
                let nextHunk = tail.starts(with: Data("@@ ".utf8)) ? end : tail.range(of: Data("\n@@ ".utf8)).map { end + $0.lowerBound + 1 }
                let page = try ChangesetParsers.diffPage(bytes, capped: end < patch.count, offset: offset, file: metadata,
                    firstHunkIndex: index, nextHunkOffset: nextHunk, lookaheadComplete: true, maximumLines: 200_000,
                    continuation: continuation, prefixChecksum: prefixChecksum)
                guard page.failure == nil else { break }
                metadata = page.file; metadata?.hunks = []; index = page.nextHunkIndex; continuation = page.continuation
                guard let next = page.nextOffset, next > offset else { break }
                prefixChecksum = try XCTUnwrap(page.file.nextPrefixChecksum)
                offset = next
            } while offset < patch.count
        }
        guard let response = outputs[shell] else { throw ChangesetReadError.remote("unexpected fixture command") }
        let signatureBefore = fingerprint(response.path.map { text($0.text) } ?? replacement)
        operations.append(response.operation)
        events.append("start:" + response.operation)
        active += 1; peak = max(peak, active)
        defer { active -= 1; events.append("end:" + response.operation) }
        if response.operation == "fingerprints" {
            fingerprintStarts += 1
            if fingerprintWaitsForSecond {
                let deadline = Date().addingTimeInterval(2)
                while fingerprintStarts < 2 {
                    guard Date() < deadline else { throw ChangesetReadError.remote("fingerprint chunks did not overlap") }
                    try await Task.sleep(for: .milliseconds(1))
                }
                fingerprintWaitsForSecond = false
            }
        }
        if discoveryWaitsForFingerprint && ["worktrees", "branches", "defaultBranch"].contains(response.operation) {
            let deadline = Date().addingTimeInterval(2)
            while fingerprintStarts == 0 {
                guard Date() < deadline else { throw ChangesetReadError.remote("fingerprints waited for discovery") }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        if let failingBatchPath, ["fingerprints", "untrackedNumstats"].contains(response.operation),
           response.request.paths?.contains(.init(failingBatchPath)) == true {
            throw ChangesetReadError.remote("excluded nested path cannot be read")
        }
        if let gate = operationGates.removeValue(forKey: response.operation + ":" + (response.path?.text ?? "")) ??
            operationGates.removeValue(forKey: response.operation) { await gate.enter() }
        if response.operation == "content" && cappedContents { return .init(stdout: Data(repeating: 120, count: limit)) }
        if response.operation == "untrackedNumstats" && holdingUntrackedStats {
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
            throw ChangesetReadError.remote("untracked stats were not cancelled")
        }
        if response.operation == "content" && holdingContents {
            contentStarts += 1
            let deadline = Date().addingTimeInterval(2)
            while contentStarts < 2 {
                guard Date() < deadline else { throw ChangesetReadError.remote("content reads did not overlap") }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        if response.operation == "mergeBase" { mergeBaseStarted = true }
        if response.operation == "worktrees" && holdingWorktrees {
            // A causal barrier, rather than relative sleep durations, proves
            // the comparison chain can start while worktrees is still running.
            let deadline = Date().addingTimeInterval(2)
            while !mergeBaseStarted {
                guard Date() < deadline else { throw ChangesetReadError.remote("comparison chain did not overlap worktrees") }
                try await Task.sleep(for: .milliseconds(1))
            }
            holdingWorktrees = false
        }
        if ["diff", "diffs", "checkedDiff"].contains(response.operation) {
            diffReads += 1
            if let next = replacementOnDiff { replacement = next; replacementOnDiff = nil }
        }
        if response.operation == "locate", let gate = locateGate {
            locateGate = nil
            await gate.enter()
        }
        // Different service times make completion order differ from input order.
        let slowPath = ["u.txt", "z.txt"].contains(response.path?.text ?? "")
        let serviceTime = response.operation == "worktrees" ? delay * 4 : (slowPath ? delay * 2 : delay)
        if serviceTime > .zero { try await Task.sleep(for: serviceTime) }
        try Task.checkCancellation()
        if let cappedBatchLimit, ["fingerprints", "untrackedNumstats"].contains(response.operation),
           (response.request.paths?.count ?? 0) > cappedBatchLimit {
            return .init(stdout: Data(repeating: 120, count: limit))
        }
        let key = response.operation + ":" + (response.path?.text ?? "")
        if response.operation == failedOperation || key == failedOperation ||
            (response.request.paths ?? []).contains(where: { failedOperation == "untrackedNumstat:" + $0.text }) {
            throw ChangesetReadError.remote("fixture failure")
        }
        if response.operation == "checkedDiff", outputOverrides["checkedDiff"] != nil {
            outputOverrides["checkedDiff"] = nil
            return .init(stdout: Data("invalid checked evidence".utf8))
        }
        let output = outputOverrides[key] ?? outputOverrides[response.operation] ?? response.bytes
        if response.operation == "content", response.side == nil, let path = response.path?.text {
            newContents[path] = output
            if let next = replacementAfterNewContent, next.path == path {
                replacement = next.text; replacementAfterNewContent = nil
            }
        }
        if response.operation == "checkedDiff" {
            let scoped = Data(status.utf8).split(separator: 0).filter { record in
                !record.starts(with: Data("#".utf8)) && Data(record.suffix((response.path?.bytes.count ?? 0) + 1)) == Data([32]) + (response.path?.bytes ?? Data())
            }.reduce(into: Data()) { $0.append(contentsOf: $1); $0.append(0) }
            func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
            let comparison = response.request.base != nil
            let fields = comparison ? Array(repeating: Data(), count: 8) + [output] :
                [Data((head + "\n").utf8), Data((head + "\n").utf8), signatureBefore, fingerprint(response.path.map { text($0.text) } ?? replacement), Data(), Data(), scoped, scoped, output]
            let mode = comparison ? "comparison" : response.request.operation == "untrackedDiff" ? "untracked" : "working"
            let offset = response.request.offset ?? 0
            // An override replaces the rest of the stream: keep the frame
            // self-consistent so it models a malformed patch, not a torn frame
            // (decodeCheckedDiff rejects patch/total length mismatches).
            let overridden = outputOverrides[key] != nil || outputOverrides[response.operation] != nil
            let patch = response.path.flatMap { patches[$0.text] }
            let total = overridden ? offset + output.count : patch?.count ?? output.count
            let tail = overridden ? Data() : patch.map { Data($0.dropFirst(offset + output.count)) } ?? Data()
            let next = tail.starts(with: Data("@@ ".utf8)) ? offset + output.count : tail.range(of: Data("\n@@ ".utf8)).map { offset + output.count + $0.lowerBound + 1 }
            let checksum = nextPrefixChecksum ?? ChangesetParsers.prefixChecksumValue(Data((patch ?? output).prefix(offset)))
            nextPrefixChecksum = nil
            let wire = Data((["TESSERA_DIFF_PAGE_V3", mode, String(offset), String(total), String(next ?? -1), String(checksum)] + fields.map(hex)).joined(separator: "\n").appending("\n").utf8)
            return .init(stdout: wire)
        }
        if ["status", "numstat", "worktrees"].contains(response.request.operation), response.request.checked != true,
           let offset = response.request.offset, outputOverrides[key] == nil, outputOverrides[response.operation] == nil {
            // TESSERA_LIST_PAGE_V1: whole-output totals, the first page's entry
            // count and the prefix checksum of the bytes before this window.
            // (An override stays unframed: it models a malformed answer.)
            let page = Data(output.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
            let entries = offset == 0 ? String(ChangesetParsers.listRecords(output, operation: response.request.operation, maximumEntries: .max).entries) : "-1"
            let fields = ["TESSERA_LIST_PAGE_V1", response.request.operation, String(offset), String(output.count), entries,
                          String(ChangesetParsers.prefixChecksumValue(Data(output.prefix(offset)))),
                          page.map { String(format: "%02x", $0) }.joined()]
            return .init(stdout: Data((fields.joined(separator: "\n") + "\n").utf8))
        }
        var wire = output; wire.append(Data("\nTESSERA_CHANGESET_EXIT:0\n".utf8))
        guard wire.count <= limit else { throw ChangesetReadError.incomplete }
        return .init(stdout: wire)
    }
}

/// Answers status list pages from a NUL-record output, switching to `later`
/// after the first page (an earlier page that changed mid-read).
private actor ChangesetListPageHost {
    private let first: Data, later: Data
    private(set) var calls = 0
    private(set) var counted = 0
    init(first: Data, later: Data) { self.first = first; self.later = later }
    func count() { counted += 1 }
    func answer(_ script: String, limit: Int) throws -> ChangesetExecOutput {
        guard let range = script.range(of: #"review_list_capture [0-9]+ "#, options: .regularExpression) else {
            throw ChangesetReadError.remote("unexpected fixture command")
        }
        let offset = Int(script[range].split(separator: " ")[1])!
        calls += 1
        let output = calls == 1 ? first : later
        let page = Data(output.dropFirst(offset).prefix(ChangesetCommands.maximumBytes))
        let entries = offset == 0 ? String(ChangesetParsers.listRecords(output, operation: "status", maximumEntries: .max).entries) : "-1"
        let fields = ["TESSERA_LIST_PAGE_V1", "status", String(offset), String(output.count), entries,
                      String(ChangesetParsers.prefixChecksumValue(Data(output.prefix(offset)))),
                      page.map { String(format: "%02x", $0) }.joined()]
        let wire = Data((fields.joined(separator: "\n") + "\n").utf8)
        guard wire.count <= limit else { throw ChangesetReadError.incomplete }
        return .init(stdout: wire)
    }
}

private actor ChangesetTestGate {
    private var released = false
    private var held: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    var calls = 0
    func enter() async {
        calls += 1
        guard calls == 1, !released else { return }
        entered?.resume(); entered = nil
        await withCheckedContinuation { held = $0 }
    }
    func waitUntilEntered() async {
        if calls > 0 { return }
        await withCheckedContinuation { entered = $0 }
    }
    func release() { released = true; held?.resume(); held = nil }
}

private struct ChangesetEntryFixtureError: Error {}
@MainActor
private final class ChangesetEntryPublication {
    var counts: [Int] = []
    var lines: [String] = []
}

extension ChangesetReviewTests {
    func testRestoredComparisonLoadsBoundedBranchesOncePerPickerOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("changeset-picker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        var saved = ChangesetReaderState()
        saved.compare = "refs/heads/main"
        await ChangesetDraftFile(url: url).save(saved)

        let directory = ReviewBytes("/repo")
        let bounded = try ChangesetReviewReader.build(.init(operation: "branches", directory: directory)).shell
        let requests = ChangesetTestMessages()
        let host = ChangesetTestHost(paths: [])
        let model = makeModel(hostID: "host", directory: directory, execute: { shell, limit in
            guard shell == bounded else { return try await host.execute(shell, limit: limit) }
            await requests.append(shell)
            let head = String(repeating: "a", count: 40)
            if await requests.recorded().count == 1 {
                return .init(stdout: Data("refs/heads/main\0\(head)\0\0\nrefs/heads/release\0\(head)\0\0\n\nTESSERA_CHANGESET_EXIT:0\n".utf8))
            }
            // A capped response cuts off the saved ref partway through its record.
            return .init(stdout: Data("refs/heads/early-release\0\(head)\0\0\nrefs/heads/mai".utf8))
        }, persistenceURL: url)
        model.setVisible(true, foreground: true)
        await model.waitForCurrentRead()
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.snapshot?.probe.branches.map(\.ref), ["refs/heads/main"])
        let beforeOpening = await requests.recorded()
        XCTAssertTrue(beforeOpening.isEmpty)

        model.showBranches = true
        await model.loadPickerBranches()
        XCTAssertEqual(Set(model.pickerBranches.map(\.ref)), ["refs/heads/main", "refs/heads/release"])
        model.refresh(force: true)
        await model.waitForCurrentRead()
        await model.loadPickerBranches()
        let whileOpen = await requests.recorded()
        XCTAssertEqual(whileOpen.count, 1)
        XCTAssertEqual(Set(model.pickerBranches.map(\.ref)), ["refs/heads/main", "refs/heads/release"])

        model.showBranches = false
        model.showBranches = true
        await model.loadPickerBranches()
        let reopened = await requests.recorded()
        XCTAssertEqual(reopened.count, 2)
        XCTAssertEqual(Set(model.pickerBranches.map(\.ref)), ["refs/heads/early-release", "refs/heads/main"])
        model.showBranches = false
        model.setVisible(false, foreground: true)
        await model.finishClosing()
    }
}
