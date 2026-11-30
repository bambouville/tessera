import Foundation
import XCTest
@testable import TesseraArtifactsCore

/// Status/numstat list paging. Commands run locally against disposable scratch
/// repositories only: no SSH, no host connection, no user repository.
final class ChangesetListPagingTests: XCTestCase {
    private struct Run { var status: Int32; var stdout: Data; var stderr: Data }
    private func run(_ args: [String], directory: URL, shell: Bool = false, path: String = "/usr/bin:/bin:/usr/sbin:/sbin") throws -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell ? (ProcessInfo.processInfo.environment["TESSERA_CHANGESET_SHELL"] ?? "/bin/sh") : "/usr/bin/git")
        process.arguments = shell ? ["-c", args[0]] : args; process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys.filter({ $0.hasPrefix("GIT_") }) { environment.removeValue(forKey: key) }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"; environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["LC_ALL"] = "C"; environment["PATH"] = path; process.environment = environment
        let stdout = Pipe(), stderr = Pipe(); process.standardOutput = stdout; process.standardError = stderr
        try process.run()
        var errors = Data()
        let drained = DispatchGroup(); drained.enter()
        DispatchQueue.global().async { errors = stderr.fileHandleForReading.readDataToEndOfFile(); drained.leave() }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        drained.wait(); process.waitUntilExit()
        return Run(status: process.terminationStatus, stdout: output, stderr: errors)
    }
    private func scratch() throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { throw XCTSkip("local Git command fixtures require /usr/bin/git") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertEqual(try run(["init", "-b", "main"], directory: directory).status, 0)
        _ = try run(["config", "user.name", "Fixture"], directory: directory)
        _ = try run(["config", "user.email", "fixture@example.invalid"], directory: directory)
        return directory
    }
    private func write(_ count: Int, in directory: URL, folder: String, name: (Int) -> String, contents: (Int) -> String) throws {
        let base = directory.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for i in 1...count { try Data(contents(i).utf8).write(to: base.appendingPathComponent(name(i))) }
    }
    private func request(_ operation: String, offset: Int, cap: Int? = nil, directory: URL) -> ReviewCommandRequest {
        var request = ReviewCommandRequest(operation: operation, directory: ReviewBytes(directory.path))
        request.offset = offset; request.maximumBytes = cap
        return request
    }
    private func page(_ operation: String, offset: Int, cap: Int? = nil, directory: URL) throws -> ReviewListPage {
        let request = request(operation, offset: offset, cap: cap, directory: directory)
        let command = try ChangesetCommands.build(request)
        let result = try run([command.shell], directory: directory, shell: true)
        XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
        return try ChangesetCommands.decodeListPage(result.stdout, request: request)
    }
    /// Pages a list to completion, as the readers do.
    private func assemble(_ operation: String, cap: Int? = nil, maximumEntries: Int = ChangesetCommands.maximumListedEntries,
                          directory: URL, between: ((Int) throws -> Void)? = nil) throws -> (ReviewListAssembly, pages: Int) {
        var assembly = try ReviewListAssembly(operation: operation, maximumEntries: maximumEntries)
        var pages = 0
        while !assembly.complete {
            let next = try page(operation, offset: assembly.nextOffset, cap: cap, directory: directory)
            pages += 1
            _ = try assembly.append(next)
            try between?(pages)
            XCTAssertLessThan(pages, 400, "no progress")
            if pages >= 400 { break }
        }
        return (assembly, pages)
    }
    private func parse(_ assembly: ReviewListAssembly) -> ChangesetStatus {
        ChangesetParsers.status(assembly.bytes, maximumEntries: assembly.maximumEntries, maximumBytes: .max)
    }

    func test600TrackedChangesPageStatusOver64KiBAndNumstatOver512() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try write(600, in: directory, folder: "f", name: { String(format: "%04d.txt", $0) }, contents: { "line \($0)\n" })
        XCTAssertEqual(try run(["add", "--all"], directory: directory).status, 0)
        XCTAssertEqual(try run(["commit", "-q", "-m", "base"], directory: directory).status, 0)
        try write(600, in: directory, folder: "f", name: { String(format: "%04d.txt", $0) }, contents: { "line \($0)\nchanged\n" })

        // The single-shot read is what failed before: capped at 64 KiB / 512 entries.
        let single = try ChangesetCommands.build(ReviewCommandRequest(operation: "status", directory: ReviewBytes(directory.path)))
        let raw = try run([single.shell], directory: directory, shell: true)
        let output = try ChangesetCommands.decodeOutput(raw.stdout, maximumBytes: single.maximumBytes)
        XCTAssertTrue(output.capped || !ChangesetParsers.status(output.bytes).complete)

        let status = try assemble("status", directory: directory)
        XCTAssertGreaterThan(status.0.bytes.count, 65_536, "status over 64 KiB")
        XCTAssertGreaterThan(status.pages, 0)
        let parsed = parse(status.0)
        XCTAssertTrue(parsed.complete)
        XCTAssertEqual(parsed.entries.count, 600)
        XCTAssertEqual(status.0.entries, 600); XCTAssertEqual(status.0.totalEntries, 600); XCTAssertEqual(status.0.omittedEntries, 0)
        XCTAssertNotNil(parsed.headers["branch.head"])

        // Small pages force many record-aligned boundaries.
        let small = try assemble("status", cap: 4096, directory: directory)
        XCTAssertGreaterThan(small.pages, 10)
        XCTAssertEqual(small.0.bytes, status.0.bytes)

        // numstat over 512 records: the ABI parser refuses it, pages do not.
        let stats = try assemble("numstat", cap: 4096, directory: directory)
        XCTAssertGreaterThan(stats.pages, 1)
        XCTAssertThrowsError(try ChangesetParsers.numstat(stats.0.bytes))
        let parsedStats = try ChangesetParsers.numstat(stats.0.bytes, maximumEntries: stats.0.maximumEntries, maximumBytes: .max)
        XCTAssertEqual(parsedStats.count, 600)
        XCTAssertTrue(parsedStats.allSatisfy { $0.additions == 1 && $0.deletions == 0 })
        XCTAssertEqual(stats.0.totalEntries, 600)
    }

    func test5000UntrackedEntriesListAndOneMoreThanTheCapIsCounted() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try write(5_000, in: directory, folder: "node_modules/pkg", name: { String(format: "m%04d.js", $0) }, contents: { "module \($0)\n" })
        let all = try assemble("status", directory: directory)
        XCTAssertGreaterThan(all.pages, 1, "5,000 untracked entries exceed one page")
        let parsed = parse(all.0)
        XCTAssertTrue(parsed.complete)
        XCTAssertEqual(parsed.entries.count, 5_000)
        XCTAssertTrue(parsed.entries.allSatisfy { $0.kind == "?" })
        XCTAssertEqual(all.0.omittedEntries, 0)
        XCTAssertEqual(Set(parsed.entries.map(\.path)).count, 5_000)

        // The hard cap lists the first N and says how many more exist.
        let capped = try assemble("status", maximumEntries: 4_999, directory: directory)
        XCTAssertTrue(capped.0.complete)
        XCTAssertEqual(capped.0.entries, 4_999)
        XCTAssertEqual(capped.0.omittedEntries, 1)
        XCTAssertEqual(parse(capped.0).entries.map(\.path), Array(parsed.entries.prefix(4_999)).map(\.path))
    }

    func testCapPlusOneEntriesListTheCapAndCountTheRest() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let cap = ChangesetCommands.maximumListedEntries
        try write(cap + 1, in: directory, folder: "out", name: { String(format: "%05d.o", $0) }, contents: { _ in "" })
        let result = try assemble("status", directory: directory)
        XCTAssertTrue(result.0.complete)
        XCTAssertEqual(result.0.entries, cap)
        XCTAssertEqual(result.0.totalEntries, cap + 1)
        XCTAssertEqual(result.0.omittedEntries, 1)
        XCTAssertEqual(parse(result.0).entries.count, cap)
    }

    func testAChangedEarlierPageRestartsFromTheFirstPage() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try write(300, in: directory, folder: "b", name: { String(format: "%03d.txt", $0) }, contents: { "\($0)\n" })
        var assembly = try ReviewListAssembly(operation: "status", maximumEntries: ChangesetCommands.maximumListedEntries)
        XCTAssertEqual(try assembly.append(try page("status", offset: 0, cap: 2048, directory: directory)), .next)
        let resume = assembly.nextOffset
        XCTAssertGreaterThan(resume, 0)
        // An entry that sorts before everything already read changes page one.
        try Data("early\n".utf8).write(to: directory.appendingPathComponent("a-first.txt"))
        XCTAssertEqual(try assembly.append(try page("status", offset: resume, cap: 2048, directory: directory)), .restarted)
        XCTAssertEqual(assembly.restarts, 1)
        XCTAssertEqual(assembly.nextOffset, 0)
        XCTAssertTrue(assembly.bytes.isEmpty)
        while !assembly.complete { _ = try assembly.append(try page("status", offset: assembly.nextOffset, cap: 2048, directory: directory)) }
        let parsed = parse(assembly)
        XCTAssertEqual(parsed.entries.count, 301)
        XCTAssertEqual(parsed.entries.first?.path, ReviewBytes("a-first.txt"))
        // A page from another offset is a caller error, not a restart.
        var other = try ReviewListAssembly(operation: "status", maximumEntries: 10)
        XCTAssertThrowsError(try other.append(try page("status", offset: 10, cap: 2048, directory: directory)))
    }

    func testRenamesAndHeadersStayWholeAcrossPageBoundaries() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        try write(40, in: directory, folder: "src", name: { String(format: "module-with-a-long-name-%03d.swift", $0) }, contents: { "let value = \($0)\nlet other = \($0 * 2)\n" })
        XCTAssertEqual(try run(["add", "--all"], directory: directory).status, 0)
        XCTAssertEqual(try run(["commit", "-q", "-m", "base"], directory: directory).status, 0)
        for i in 1...40 where i % 2 == 0 {
            let name = String(format: "module-with-a-long-name-%03d.swift", i)
            XCTAssertEqual(try run(["mv", "src/" + name, "src/renamed-" + name], directory: directory).status, 0)
        }
        let whole = try assemble("status", directory: directory)
        let expected = parse(whole.0)
        XCTAssertEqual(expected.entries.filter { $0.kind == "2" }.count, 20)
        XCTAssertEqual(whole.0.totalEntries, expected.entries.count)
        // Every small page size splits some rename pair or header; the result is identical.
        // A page must hold the largest entry (a rename record is ~200 bytes here).
        for cap in [256, 400, 512, 1500] {
            let paged = try assemble("status", cap: cap, directory: directory)
            XCTAssertEqual(paged.0.bytes, whole.0.bytes, "cap \(cap)")
            XCTAssertEqual(parse(paged.0).entries, expected.entries, "cap \(cap)")
        }
        let stats = try assemble("numstat", directory: directory)
        let parsedStats = try ChangesetParsers.numstat(stats.0.bytes, maximumEntries: 100, maximumBytes: .max)
        XCTAssertEqual(stats.0.totalEntries, parsedStats.count)
        XCTAssertEqual(parsedStats.filter { $0.originalPath != nil }.count, 20)
        for cap in [128, 300] {
            let paged = try assemble("numstat", cap: cap, directory: directory)
            XCTAssertEqual(paged.0.bytes, stats.0.bytes, "cap \(cap)")
        }
    }

    func testRecordScannerKeepsPartialEntriesForTheNextPage() {
        let rename = Data("2 R. N... 100644 100644 100644 a b R100 new\0old\0".utf8)
        let header = Data("# branch.head main\0".utf8)
        let plain = Data("? file\0".utf8)
        XCTAssertEqual(ChangesetParsers.listRecords(header + rename, operation: "status", maximumEntries: 10).entries, 1)
        let cut = header + Data(rename.prefix(rename.count - 4))
        let scan = ChangesetParsers.listRecords(cut, operation: "status", maximumEntries: 10)
        XCTAssertEqual(scan.consumed, header.count); XCTAssertEqual(scan.entries, 0)
        XCTAssertEqual(ChangesetParsers.listRecords(plain + plain + plain, operation: "status", maximumEntries: 2).consumed, plain.count * 2)
        let numstatRename = Data("1\t2\t\0old name\0new name\0".utf8)
        XCTAssertEqual(ChangesetParsers.listRecords(numstatRename, operation: "numstat", maximumEntries: 10).entries, 1)
        XCTAssertEqual(ChangesetParsers.listRecords(Data(numstatRename.prefix(12)), operation: "numstat", maximumEntries: 10).consumed, 0)
        XCTAssertEqual(ChangesetParsers.listRecords(Data("-\t-\tbinary\0".utf8) + numstatRename, operation: "numstat", maximumEntries: 10).entries, 2)
    }

    func testWorktreePagesKeepCompleteRecordsAndCountAllTrees() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try run(["commit", "--allow-empty", "-qm", "base"], directory: directory).status, 0)
        let link = directory.appendingPathComponent("linked\ncheckout")
        XCTAssertEqual(try run(["worktree", "add", "--detach", link.path], directory: directory).status, 0)
        let whole = try run(["worktree", "list", "--porcelain", "-z"], directory: directory)
        let boundary = try XCTUnwrap(whole.stdout.range(of: Data([0, 0]))).upperBound
        let cap = max(boundary, whole.stdout.count - boundary)
        let result = try assemble("worktrees", cap: cap, directory: directory)
        XCTAssertGreaterThan(result.pages, 1)
        XCTAssertEqual(result.0.totalEntries, 2)
        let trees = try ChangesetParsers.worktrees(result.0.bytes)
        XCTAssertEqual(trees.count, 2)
        XCTAssertTrue(trees.last?.path.text.hasSuffix("/linked\ncheckout") == true)
    }

    func testListPageDecoderRejectsForgedFramesAndRequestsThatCannotPage() throws {
        var request = ReviewCommandRequest(operation: "status", directory: ReviewBytes("/repo")); request.offset = 0
        let good = Data("TESSERA_LIST_PAGE_V1\nstatus\n0\n4\n1\n1\n3f20610000\n".utf8)
        XCTAssertThrowsError(try ChangesetCommands.decodeListPage(good, request: request)) // 5 bytes against a total of 4
        let exact = Data("TESSERA_LIST_PAGE_V1\nstatus\n0\n4\n1\n1\n3f206100\n".utf8)
        let page = try ChangesetCommands.decodeListPage(exact, request: request)
        XCTAssertEqual(page.bytes, Data("? a\0".utf8)); XCTAssertTrue(page.final); XCTAssertEqual(page.totalEntries, 1)
        for forged in ["TESSERA_LIST_PAGE_V1\nnumstat\n0\n4\n1\n1\n3f206100\n", "TESSERA_LIST_PAGE_V1\nstatus\n0\n4\n-1\n1\n3f206100\n",
                       "TESSERA_LIST_PAGE_V1\nstatus\n0\n4\n1\n1\n3F206100\n", "TESSERA_DIFF_PAGE_V3\nstatus\n0\n4\n1\n1\n3f206100\n",
                       "TESSERA_LIST_PAGE_V1\nstatus\n0\n4\n1\n1\n3f206100", "TESSERA_LIST_EXIT:128\n"] {
            XCTAssertThrowsError(try ChangesetCommands.decodeListPage(Data(forged.utf8), request: request), forged)
        }
        XCTAssertEqual(ChangesetCommands.listPageExitCode(Data("TESSERA_LIST_EXIT:128\n".utf8)), 128)
        XCTAssertNil(ChangesetCommands.listPageExitCode(exact))
        // Paths, checked evidence and status comparisons have no list paging.
        let changes: [(inout ReviewCommandRequest) -> Void] = [{ $0.path = ReviewBytes("f") }, { $0.checked = true }, { $0.base = "main" }]
        for change in changes {
            var invalid = request; change(&invalid)
            XCTAssertThrowsError(try ChangesetCommands.build(invalid))
        }
        var comparison = ReviewCommandRequest(operation: "numstat", directory: ReviewBytes("/repo"))
        comparison.offset = 0; comparison.base = String(repeating: "a", count: 40); comparison.revision = String(repeating: "b", count: 40)
        XCTAssertNoThrow(try ChangesetCommands.build(comparison))
        // Requests without an offset keep the single-shot framing (Android today).
        let single = try ChangesetCommands.build(ReviewCommandRequest(operation: "status", directory: ReviewBytes("/repo")))
        XCTAssertTrue(single.shell.contains("TESSERA_CHANGESET_EXIT")); XCTAssertFalse(single.shell.contains("TESSERA_LIST_PAGE_V1"))
        XCTAssertEqual(single.maximumWireBytes, ChangesetCommands.defaultMaximumBytes + 64)
        let paged = try ChangesetCommands.build(request)
        XCTAssertLessThanOrEqual(paged.maximumBytes, ChangesetCommands.maximumBytes)
    }

    func testHostProblemsAreClassifiedForBothApps() throws {
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: 127, stderr: Data("sh: 1: git: not found\n".utf8)), .gitMissing)
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: 127, stderr: Data()), .gitMissing)
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: 1, stderr: Data("bash: git: command not found\n".utf8)), .gitMissing)
        let old = "unknown option: --config-env=core.fsmonitor=GIT_CONFIG_VALUE_0\nusage: git [--version] [--help] [-C <path>]\n"
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: 129, stderr: Data(old.utf8)), .gitTooOld)
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: 128, stderr: Data("error: unknown option `path-format=absolute'\n".utf8)), .gitTooOld)
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: nil, stderr: Data(), timedOut: true), .timedOut)
        XCTAssertNil(ReviewHostProblem.classify(exitCode: 128, stderr: Data("fatal: not a git repository (or any of the parent directories): .git\n".utf8)))
        XCTAssertNil(ReviewHostProblem.classify(exitCode: 0, stderr: Data()))
        XCTAssertEqual(ReviewHostProblem.gitVersion(Data("git version 2.25.1\n".utf8)), "2.25.1")
        XCTAssertEqual(ReviewHostProblem.gitVersion(Data("git version 2.39.3 (Apple Git-146)\n".utf8)), "2.39.3")
        XCTAssertNil(ReviewHostProblem.gitVersion(Data("bash: git: command not found".utf8)))
        XCTAssertTrue(ReviewHostProblem.isTooOld("2.25.1")); XCTAssertTrue(ReviewHostProblem.isTooOld("2.30.9"))
        XCTAssertTrue(ReviewHostProblem.isTooOld("2.35.9")); XCTAssertFalse(ReviewHostProblem.isTooOld("2.36.0"))
        XCTAssertFalse(ReviewHostProblem.isTooOld("2.43.0")); XCTAssertFalse(ReviewHostProblem.isTooOld("3.0"))
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: 129,
            stderr: Data("error: unknown switch `z'\nusage: git worktree list [--porcelain]\n".utf8)), .gitTooOld)
    }

    /// A real shell without Git, and a fake Git 2.30 that refuses --config-env,
    /// produce the exit statuses and stderr the classifier expects.
    func testLocateFailuresCarryTheStatusAndStderrThatClassifyThem() throws {
        let directory = try scratch(); defer { try? FileManager.default.removeItem(at: directory) }
        let locate = try ChangesetCommands.build(ReviewCommandRequest(operation: "locate", directory: ReviewBytes(directory.path)))
        // A PATH with the shell tools but no Git.
        let tools = directory.appendingPathComponent("no-git-bin")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tools.appendingPathComponent("head"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/head"))
        let missing = try run([locate.shell], directory: directory, shell: true, path: tools.path + ":/bin")
        let missingOutput = try ChangesetCommands.decodeOutput(missing.stdout, maximumBytes: locate.maximumBytes)
        XCTAssertEqual(missingOutput.exitCode, 127)
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: missingOutput.exitCode, stderr: missing.stderr), .gitMissing)

        let bin = directory.appendingPathComponent("old-git-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appendingPathComponent("git")
        try Data("""
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo "git version 2.30.2"; exit 0; fi
        case "$1" in --config-env=*) echo "unknown option: $1" >&2; echo "usage: git [--version] [--help] [-C <path>] [-c <name>=<value>]" >&2; exit 129;; esac
        exit 0

        """.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let old = try run([locate.shell], directory: directory, shell: true, path: bin.path + ":/usr/bin:/bin")
        let oldOutput = try ChangesetCommands.decodeOutput(old.stdout, maximumBytes: locate.maximumBytes)
        XCTAssertEqual(oldOutput.exitCode, 129)
        XCTAssertEqual(ReviewHostProblem.classify(exitCode: oldOutput.exitCode, stderr: old.stderr), .gitTooOld)
        let version = try ChangesetCommands.build(ReviewCommandRequest(operation: "gitVersion", directory: ReviewBytes(directory.path)))
        let reported = try run([version.shell], directory: directory, shell: true, path: bin.path + ":/usr/bin:/bin")
        let versionOutput = try ChangesetCommands.decodeOutput(reported.stdout, maximumBytes: version.maximumBytes)
        XCTAssertEqual(versionOutput.exitCode, 0)
        XCTAssertEqual(ReviewHostProblem.gitVersion(versionOutput.bytes), "2.30.2")

        // A list page whose producer fails reports its status instead of a frame.
        let notRepo = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-list-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: notRepo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: notRepo) }
        let request = request("status", offset: 0, directory: notRepo)
        let failed = try run([try ChangesetCommands.build(request).shell], directory: notRepo, shell: true)
        XCTAssertNotNil(ChangesetCommands.listPageExitCode(failed.stdout))
        XCTAssertNotEqual(ChangesetCommands.listPageExitCode(failed.stdout), 0)
        XCTAssertThrowsError(try ChangesetCommands.decodeListPage(failed.stdout, request: request))
    }

    func testFingerprintBatchesCarryMorePathsWithinTheCommandBudget() throws {
        var request = ReviewCommandRequest(operation: "fingerprints", directory: ReviewBytes("/repo"))
        request.paths = (1...ChangesetCommands.maximumBatchPaths).map { ReviewBytes(String(format: "node_modules/pkg/m%04d.js", $0)) }
        // ABI v1 (build(_:), used by Android through JNI) keeps maximumPaths.
        XCTAssertThrowsError(try ChangesetCommands.build(request))
        let command = try ChangesetCommands.build(request, batchPaths: ChangesetCommands.maximumBatchPaths)
        XCTAssertLessThanOrEqual(command.shell.utf8.count, ChangesetCommands.maximumCommandBytes)
        for operation in ["fingerprints", "untrackedNumstats"] {
            var other = request; other.operation = operation
            XCTAssertLessThanOrEqual(try ChangesetCommands.build(other, batchPaths: ChangesetCommands.maximumBatchPaths).shell.utf8.count,
                                     ChangesetCommands.maximumCommandBytes, operation)
        }
        request.paths?.append(ReviewBytes("one-more"))
        XCTAssertThrowsError(try ChangesetCommands.build(request, batchPaths: ChangesetCommands.maximumBatchPaths))
        var diffs = ReviewCommandRequest(operation: "diffs", directory: ReviewBytes("/repo"))
        diffs.paths = Array(repeating: ReviewBytes("p"), count: ChangesetCommands.maximumPaths + 1)
        XCTAssertThrowsError(try ChangesetCommands.build(diffs, batchPaths: ChangesetCommands.maximumBatchPaths))
        // Fingerprint frames for more than maximumPaths decode only when asked.
        let paths = (1...(ChangesetCommands.maximumPaths + 1)).map { ReviewBytes("f\($0)") }
        let frames = Data(String(repeating: "m-rw-r--r--:" + String(repeating: "a", count: 40) + "\n", count: paths.count).utf8)
        XCTAssertThrowsError(try ChangesetCommands.decodeFingerprints(frames, paths: paths))
        XCTAssertEqual(try ChangesetCommands.decodeFingerprints(frames, paths: paths, maximumPaths: ChangesetCommands.maximumBatchPaths).count, paths.count)
    }
}
