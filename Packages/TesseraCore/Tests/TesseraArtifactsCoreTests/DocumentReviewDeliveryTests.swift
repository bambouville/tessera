import Foundation
import XCTest
@testable import TesseraArtifactsCore

final class DocumentReviewDeliveryTests: XCTestCase {
    private let simulationRoot = ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_SIMULATE_ROOT"]
        ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("tessera-document-review-sim")
    private let time = "2026-11-15T10:00:00Z"
    private var reviewDirectory: String { "tessera-review-\(geteuid())" }
    private func document(_ bytes: Data = Data(), time: String = "2026-11-15T10:00:00Z", address: Bool = false) throws -> DocumentReviewDocument {
        let identity = try DocumentReviewCodec.identity(path: address ? nil : ReviewBytes("/docs/a.txt"),
            address: address ? "http://localhost:5173/a" : nil, kind: address ? .html : .text, contents: bytes)
        return .init(document: identity, savedAt: time, comments: [])
    }
    private func saved(_ review: DocumentReviewDocument, base: String = "/tmp") throws -> DocumentReviewSavedReview {
        _ = try DocumentReviewDelivery.write(review, contents: Data(), nonce: "n")
        return .init(review: review, bundlePath: base + "/tessera-review/" + (try DocumentReviewDelivery.bundleName(review, nonce: "n")))
    }
    func testWriteExactSnapshotThenJSONStdinAndDerivedUTCName() throws {
        let bytes = Data([255, 0, 13, 10])
        let review = try document(bytes, time: "2026-11-15T05:00:00-05:00")
        let plan = try DocumentReviewDelivery.write(review, contents: bytes, nonce: String(repeating: "n", count: 40))
        XCTAssertEqual(plan.filename, DocumentReviewDelivery.outgoingName)
        XCTAssertTrue(try DocumentReviewDelivery.bundleName(review, nonce: String(repeating: "n", count: 40))
            .hasPrefix("document-" + (try DocumentReviewCodec.documentKey(review.document)) + "-20261115T100000000Z-"))
        let records = plan.stdin!.split(separator: 10)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[0], as: UTF8.self)), bytes)
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[1], as: UTF8.self)), try DocumentReviewCodec.outgoing(review).json())
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[2], as: UTF8.self)), try review.json())
        XCTAssertFalse(plan.shell.contains(bytes.base64EncodedString()))
        XCTAssertTrue(plan.shell.contains("umask 077")); XCTAssertTrue(plan.shell.contains("set -C"))
        XCTAssertLessThan(plan.shell.utf8.count, 65_536)
        XCTAssertEqual(try DocumentReviewDelivery.receipt(stdout: Data(("/tmp/" + plan.filename + "\0").utf8), exitCode: 0, filename: plan.filename), "/tmp/" + plan.filename)
        XCTAssertThrowsError(try DocumentReviewDelivery.write(review, contents: Data(), nonce: "n"))
        XCTAssertThrowsError(try DocumentReviewDelivery.write(review, contents: bytes, nonce: "$(bad)"))
        for fraction in ["0001", "123456", "123001", "123999"] {
            XCTAssertThrowsError(try DocumentReviewDelivery.write(document(time: "2026-11-15T10:00:00." + fraction + "Z"), contents: Data(), nonce: "n"))
        }
    }
    func testReadFramesStrictIdentityRevisionBoundsAndStatuses() throws {
        let review = try document(), stored = try saved(review)
        let found = Data(("TDR1\0found\0" + stored.bundlePath + "\0").utf8) + (try review.json())
        let current = try document(Data("changed".utf8)).document
        XCTAssertEqual(try DocumentReviewDelivery.decodeLoad(stdout: found, exitCode: 0, document: current).saved, stored)
        XCTAssertEqual(try DocumentReviewDelivery.decodeLoad(stdout: Data("TDR1\0none\0".utf8), exitCode: 0, document: current).status, "none")
        for bytes in [Data(), Data("TDR1\0none\0extra".utf8), Data("TDR1\0found\0/tmp/elsewhere\0{}".utf8), found + Data([0]), Data(repeating: 0, count: DocumentReviewDelivery.loadOutputBytes + 1)] {
            XCTAssertThrowsError(try DocumentReviewDelivery.decodeLoad(stdout: bytes, exitCode: 0, document: current))
        }
        XCTAssertThrowsError(try DocumentReviewDelivery.decodeLoad(stdout: found, exitCode: 2, document: current))
        var other = current; other.path = ReviewBytes("/other")
        XCTAssertThrowsError(try DocumentReviewDelivery.decodeLoad(stdout: found, exitCode: 0, document: other))
        XCTAssertEqual(try DocumentReviewDelivery.decodeSnapshot(stdout: Data("TDS1\0".utf8), exitCode: 0, saved: stored), Data())
        XCTAssertThrowsError(try DocumentReviewDelivery.decodeSnapshot(stdout: Data("TDS1\0x".utf8), exitCode: 0, saved: stored))
        XCTAssertThrowsError(try DocumentReviewDelivery.decodeSnapshot(stdout: Data("TDS1\0".utf8), exitCode: 1, saved: stored))
        XCTAssertThrowsError(try DocumentReviewDelivery.decodeSnapshot(stdout: Data(repeating: 0, count: DocumentReviewDelivery.snapshotOutputBytes + 1), exitCode: 0, saved: stored))
    }
    func testPointerAndReceiptRemainStrictSingleLine() throws {
        XCTAssertThrowsError(try DocumentReviewDelivery.receipt(stdout: Data("/tmp/\0".utf8), exitCode: 0, filename: ""))
        let path = "/tmp/line\nbreak/document.json"
        XCTAssertFalse(try DocumentReviewDelivery.pointer(path: path).contains("\n"))
        for (bytes, status) in [(Data(path.utf8), 0), (Data((path + "\0extra").utf8), 0), (Data((path + "\0").utf8), 1)] {
            XCTAssertThrowsError(try DocumentReviewDelivery.receipt(stdout: bytes, exitCode: status, filename: "document.json"))
        }
    }
    func testWriteRejectsDroppingHistoryAndLoadPlanReadsOnlyKey() throws {
        let bytes = Data("line\n".utf8), identity = try document(bytes).document
        let anchor = try DocumentReviewAnchoring.lines(document: identity, contents: bytes, range: .init(startLine: 1, endLine: 1))
        let comment = ReviewComment(id: "earlier", anchor: anchor, text: "keep", firstSavedAt: time)
        let review = DocumentReviewDocument(document: identity, savedAt: time, comments: [comment])
        let first = try DocumentReviewDelivery.write(review, contents: bytes, nonce: "n")
        _ = first
        let stored = DocumentReviewSavedReview(review: review, bundlePath: "/tmp/tessera-review/" + (try DocumentReviewDelivery.bundleName(review, nonce: "n")))
        var next = review; next.savedAt = "2026-11-15T11:00:00Z"; next.comments = []
        XCTAssertThrowsError(try DocumentReviewDelivery.write(next, contents: bytes, nonce: "next", saved: stored))
        // An unconfirmed earlier write's draft may come back as this save's comment, for this save's recipient only.
        var resent = comment; resent.firstSavedAt = next.savedAt; next.comments = [resent]
        XCTAssertNoThrow(try DocumentReviewDelivery.write(next, contents: bytes, nonce: "next", saved: stored))
        resent.recipient = "someone else"; next.comments = [resent]
        XCTAssertThrowsError(try DocumentReviewDelivery.write(next, contents: bytes, nonce: "next", saved: stored))
        var relabeled = comment; relabeled.recipient = "someone else"; next.comments = [relabeled]
        XCTAssertThrowsError(try DocumentReviewDelivery.write(next, contents: bytes, nonce: "next", saved: stored))
        next.comments = [comment]
        let second = try DocumentReviewDelivery.write(next, contents: bytes, nonce: "next", saved: stored)
        XCTAssertTrue(second.shell.contains(".lock")); XCTAssertTrue(second.shell.contains("exit 3"))
        let read = try DocumentReviewDelivery.load(document: identity)
        XCTAssertTrue(read.shell.contains("document-" + (try DocumentReviewCodec.documentKey(identity)) + "-"))
        XCTAssertFalse(read.shell.contains("chmod"))
        XCTAssertEqual(read.maximumOutputBytes, DocumentReviewDelivery.loadOutputBytes)
    }

    func testPortableCommandShapeBoundsAndLargestWritePlan() throws {
        let script = "printf '%s' \"$value\" # ! % ' \n\n"
        let command = try DocumentReviewDelivery.portableCommand(script)
        XCTAssertFalse(command.contains("\n")); XCTAssertFalse(command.contains("\r"))
        let payload = try XCTUnwrap(command.split(separator: "'", omittingEmptySubsequences: false).dropFirst().first)
        XCTAssertFalse(payload.contains("'")); XCTAssertFalse(payload.contains("!"))
        XCTAssertEqual(command.filter { $0 == "'" }.count, 2)
        XCTAssertTrue(payload.contains(Data(script.utf8).base64EncodedString()))
        XCTAssertThrowsError(try DocumentReviewDelivery.portableCommand("x\0y"))
        XCTAssertThrowsError(try DocumentReviewDelivery.portableCommand(String(repeating: "x", count: 49_152)))
        XCTAssertThrowsError(try DocumentReviewDelivery.portableCommand(String(repeating: "😀", count: 16_384)))
        XCTAssertLessThanOrEqual(try DocumentReviewDelivery.portableCommand(String(repeating: "x", count: 49_000)).utf8.count, 65_536)
        let bytes = Data(repeating: 255, count: DocumentReviewLimits.sourceBytes)
        let first = try document(bytes)
        let initial = try DocumentReviewDelivery.write(first, contents: bytes, nonce: String(repeating: "n", count: 40))
        _ = initial
        let stem = try DocumentReviewDelivery.bundleName(first, nonce: String(repeating: "n", count: 40))
        let tail = "/tessera-review/" + stem
        let path = "/" + String(repeating: "'", count: 4096 - tail.utf8.count - 1) + tail
        var next = first; next.savedAt = "2026-11-15T11:00:00Z"
        let largest = try DocumentReviewDelivery.write(next, contents: bytes, nonce: String(repeating: "n", count: 40), saved: .init(review: first, bundlePath: path))
        // A maximum path consisting of quotes maximizes shell escaping. Source
        // and JSON sizes affect stdin only, never command size.
        XCTAssertLessThanOrEqual(try DocumentReviewDelivery.portableCommand(largest.shell + "\nexit $?\n").utf8.count, 65_536)
    }

    private func simulationDirectory() throws -> String {
        guard ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_SIMULATE"] == "1" else {
            throw XCTSkip("set TESSERA_DOCUMENT_REVIEW_SIMULATE=1 for isolated shell simulations")
        }
        let base = simulationRoot + "/" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        return base
    }

    private func runShell(_ shell: String = "/bin/sh", command: String, input: Data = Data(), base: String) throws -> (Data, Int) {
        let process = Process(); process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", command]; process.currentDirectoryURL = URL(fileURLWithPath: base)
        var env = ProcessInfo.processInfo.environment; env["TMPDIR"] = base; process.environment = env
        let id = UUID().uuidString
        let inputURL = URL(fileURLWithPath: base + "/" + id + ".in"), outputURL = URL(fileURLWithPath: base + "/" + id + ".out")
        let errorURL = URL(fileURLWithPath: base + "/" + id + ".err")
        try input.write(to: inputURL); FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: inputURL), stdout = try FileHandle(forWritingTo: outputURL), stderr = try FileHandle(forWritingTo: errorURL)
        defer { try? stdin.close(); try? stdout.close(); try? stderr.close() }
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
        try process.run(); process.waitUntilExit()
        return (try Data(contentsOf: outputURL), Int(process.terminationStatus))
    }

    func testPortableCommandShellRoundTripsWithStdinAndNonzeroStatus() throws {
        let base = try simulationDirectory(); defer { try? FileManager.default.removeItem(atPath: base) }
        let script = #"""
        IFS= read -r value || exit 2
        printf '%s\n' "$value"
        cat <<'END'
        dollar $ ! % single ' double " backslash \ backtick ` $(exit 91) ü
        END
        exit 37


        """#
        let expected = Data("stdin $ ! % ' \\ 😀\ndollar $ ! % single ' double \" backslash \\ backtick ` $(exit 91) ü\n".utf8)
        let input = Data("stdin $ ! % ' \\ 😀\n".utf8)
        let shells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/ksh", "/bin/tcsh", "/bin/csh", "/opt/homebrew/bin/fish", "/usr/bin/fish"]
        for shell in shells where FileManager.default.isExecutableFile(atPath: shell) {
            let result = try runShell(shell, command: DocumentReviewDelivery.portableCommand(script), input: input, base: base)
            XCTAssertEqual(result.0, expected, shell); XCTAssertEqual(result.1, 37, shell)
            let empty = try runShell(shell, command: DocumentReviewDelivery.portableCommand(""), base: base)
            XCTAssertEqual(empty.1, 0, shell); XCTAssertTrue(empty.0.isEmpty, shell)
            let trailing = try runShell(shell, command: DocumentReviewDelivery.portableCommand("printf ok \\\n"), base: base)
            XCTAssertEqual(trailing.0, Data("ok".utf8), shell); XCTAssertEqual(trailing.1, 0, shell)
        }
    }

    func testAbandonedSaveLockRecoveryInIsolatedScratch() throws {
        let fm = FileManager.default, base = try simulationDirectory()
        defer { try? fm.removeItem(atPath: base) }
        let review = try document(), key = try DocumentReviewCodec.documentKey(review.document)
        let dead = try runShell(command: "printf '%s' $$", base: base)
        let deadPID = String(decoding: dead.0, as: UTF8.self)
        let canReadStart = try runShell(command: "ps -p \(ProcessInfo.processInfo.processIdentifier) -o lstart=", base: base).1 == 0
        for scenario in ["live", "dead", "missing-old", "missing-fresh", "symlink", "reused-pid", "holder-symlink", "unexpected-child"] {
            if scenario == "reused-pid" && !canReadStart { continue }
            let root = base + "/" + scenario
            try fm.createDirectory(atPath: root + "/" + reviewDirectory, withIntermediateDirectories: true)
            let lock = root + "/" + reviewDirectory + "/.document-" + key + ".lock"
            if scenario == "symlink" {
                try fm.createDirectory(atPath: root + "/target", withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: lock, withDestinationPath: root + "/target")
            } else {
                try fm.createDirectory(atPath: lock, withIntermediateDirectories: true)
                if ["live", "dead", "reused-pid"].contains(scenario) {
                    let pid = scenario == "dead" ? deadPID : String(ProcessInfo.processInfo.processIdentifier)
                    let marker = scenario == "reused-pid" ? "deliberately different start" : ""
                    try Data((pid + "\n" + marker + "\n0\n").utf8).write(to: URL(fileURLWithPath: lock + "/holder"))
                }
                if scenario == "holder-symlink" {
                    try Data("protected".utf8).write(to: URL(fileURLWithPath: root + "/target"))
                    try fm.createSymbolicLink(atPath: lock + "/holder", withDestinationPath: root + "/target")
                }
                if scenario == "unexpected-child" { try Data("keep".utf8).write(to: URL(fileURLWithPath: lock + "/keep")) }
                if ["missing-old", "holder-symlink", "unexpected-child"].contains(scenario) {
                    try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -180)], ofItemAtPath: lock)
                }
            }
            let plan = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "n", fallbackDirectory: root)
            // Explicit TMPDIR in the POSIX script, wrapped only after redirection.
            let command = try DocumentReviewDelivery.portableCommand("TMPDIR=" + DocumentReviewDelivery.quote(root) + "; " + plan.shell)
            let result = try runShell(command: command, input: plan.stdin!, base: base)
            let recovers = ["dead", "missing-old", "reused-pid"].contains(scenario)
            XCTAssertEqual(result.1 == 0, recovers, scenario)
            if recovers {
                _ = try DocumentReviewDelivery.receipt(stdout: result.0, exitCode: result.1, filename: plan.filename)
                XCTAssertFalse(fm.fileExists(atPath: lock), scenario)
            } else { XCTAssertTrue(result.0.isEmpty, scenario) }
            if scenario == "holder-symlink" { XCTAssertEqual(try String(contentsOfFile: root + "/target", encoding: .utf8), "protected") }
            if scenario == "unexpected-child" {
                let quarantine = try fm.contentsOfDirectory(atPath: root + "/" + reviewDirectory).first { $0.hasPrefix(".reap-") }
                XCTAssertNotNil(quarantine)
                if let quarantine { XCTAssertEqual(try String(contentsOfFile: root + "/" + reviewDirectory + "/" + quarantine + "/lock/keep", encoding: .utf8), "keep") }
            }
        }
    }

    private func startWriter(_ script: String, base: String) throws -> (Process, FileHandle) {
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try DocumentReviewDelivery.portableCommand(script)]
        process.currentDirectoryURL = URL(fileURLWithPath: base)
        process.environment = ProcessInfo.processInfo.environment.merging(["TMPDIR": base]) { _, new in new }
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForReading.close()
        return (process, input.fileHandleForWriting)
    }

    /// Exposes only executables already used by the original directory-lock protocol.
    private func minimalHostPath(in base: String, includePS: Bool) throws -> String {
        let fm = FileManager.default
        let bin = base + "/bin"
        try fm.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let commands = ["base64", "chmod", "date", "id", "ln", "ls", "mkdir", "mktemp", "mv",
                        "rm", "rmdir", "stat", "wc"] + (includePS ? ["ps"] : [])
        for command in commands {
            let executable = try XCTUnwrap(["/bin/", "/usr/bin/"].map { $0 + command }
                .first(where: fm.isExecutableFile(atPath:)))
            try fm.createSymbolicLink(atPath: bin + "/" + command, withDestinationPath: executable)
        }
        return "PATH=" + DocumentReviewDelivery.quote(bin) + "; export PATH; "
    }

    func testPortableWriterIgnoresDeadTicketsAndChecksReusedPID() throws {
        let fm = FileManager.default, base = try simulationDirectory()
        defer { try? fm.removeItem(atPath: base) }
        let root = base + "/" + reviewDirectory
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        let review = try document(), key = try DocumentReviewCodec.documentKey(review.document)
        let prefix = ".document-" + key + ".lock.writer-"
        let peerName = prefix + "abandoned.active", peer = root + "/" + peerName
        let plan = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "portable", fallbackDirectory: base)
        // A recycled PID with an unreadable start time must still exclude this writer.
        let pid = ProcessInfo.processInfo.processIdentifier
        try Data("\(pid)\nold process start\n\(pid)\nold process start\n".utf8).write(to: URL(fileURLWithPath: peer))
        let noPS = try minimalHostPath(in: base + "/no-ps", includePS: false)
        let blocked = try runShell(command: noPS + plan.shell, input: plan.stdin!, base: base)
        XCTAssertEqual(blocked.1, 2)
        XCTAssertTrue(blocked.0.isEmpty)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root), [peerName])
        let withPS = try minimalHostPath(in: base + "/ps", includePS: true)
        let canReadStart = try runShell(command: withPS + "ps -p \(ProcessInfo.processInfo.processIdentifier) -o lstart=", base: base).1 == 0
        if !canReadStart { try fm.removeItem(atPath: peer) }
        let saved = try runShell(command: withPS + plan.shell, input: plan.stdin!, base: base)
        XCTAssertEqual(saved.1, 0)
        _ = try DocumentReviewDelivery.receipt(stdout: saved.0, exitCode: saved.1, filename: plan.filename)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root).filter { $0.hasPrefix(prefix) }.count, canReadStart ? 1 : 0)
    }

    func testConcurrentRecoveryExcludesSecondWriterThroughPublication() throws {
        let fm = FileManager.default, base = try simulationDirectory()
        defer { try? fm.removeItem(atPath: base) }
        let review = try document(), key = try DocumentReviewCodec.documentKey(review.document)
        let lock = base + "/" + reviewDirectory + "/.document-" + key + ".lock"
        try fm.createDirectory(atPath: lock, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -180)], ofItemAtPath: lock)
        let first = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "first", fallbackDirectory: base)
        let second = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "second", fallbackDirectory: base)
        let third = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "third", fallbackDirectory: base)
        // Pause recovery after its last inode check. The second writer holds stdin
        // open so a displaced lock would let the third publish from the same base.
        let command = """
        mv() {
          if [ "$2" = \(DocumentReviewDelivery.quote(lock)) ]; then
            : > reaping
            IFS= read -r resume || return 2
          fi
          command mv "$@"
        }
        """ + "\n" + first.shell
        func awaitFileOrExit(_ file: String, _ process: Process) {
            let deadline = Date(timeIntervalSinceNow: 5)
            while process.isRunning && !fm.fileExists(atPath: file) && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertTrue(!process.isRunning || fm.fileExists(atPath: file))
        }
        let (recoverer, resume) = try startWriter(command, base: base)
        defer { try? resume.close(); recoverer.waitUntilExit() }
        awaitFileOrExit(base + "/reaping", recoverer)
        let (contender, input) = try startWriter(second.shell, base: base)
        defer { try? input.close(); contender.waitUntilExit() }
        let bundle = base + "/" + reviewDirectory + "/" + (try DocumentReviewDelivery.bundleName(review, nonce: "second"))
        awaitFileOrExit(bundle, contender)
        try resume.write(contentsOf: Data("go\n".utf8) + first.stdin!)
        try resume.close()
        recoverer.waitUntilExit()
        let last = try runShell(command: third.shell, input: third.stdin!, base: base)
        if contender.isRunning { try input.write(contentsOf: second.stdin!) }
        try input.close()
        contender.waitUntilExit()
        XCTAssertEqual(recoverer.terminationStatus, 0)
        XCTAssertEqual(contender.terminationStatus, 2)
        XCTAssertEqual(last.1, 3)
        XCTAssertTrue(last.0.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: bundle))
    }

    func testActualWritingShellRecordsLiveHolderAndBlocksSecondSave() throws {
        let fm = FileManager.default, base = try simulationDirectory()
        defer { try? fm.removeItem(atPath: base) }
        let review = try document(), key = try DocumentReviewCodec.documentKey(review.document)
        let plan = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "live", fallbackDirectory: base)
        let script = "TMPDIR=" + DocumentReviewDelivery.quote(base) + "; " + plan.shell
        let (process, input) = try startWriter("TZ=Pacific/Honolulu; export TZ; " + script, base: base)
        defer { try? input.close(); process.waitUntilExit() }
        let lock = base + "/" + reviewDirectory + "/.document-" + key + ".lock"
        let holder = lock + "/holder"
        let deadline = Date(timeIntervalSinceNow: 3)
        var record = ""
        while Date() < deadline {
            record = (try? String(contentsOfFile: holder, encoding: .utf8)) ?? ""
            if record.filter({ $0 == "\n" }).count == 3 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let pid = String(try XCTUnwrap(record.split(separator: "\n").first))
        XCTAssertTrue(pid.allSatisfy(\.isNumber))
        XCTAssertEqual(try runShell(command: "kill -0 " + pid, base: base).1, 0)
        // Different caller timezone must not make a live start marker differ.
        let blocked = try runShell(command: "TZ=Europe/Paris; export TZ; " + DocumentReviewDelivery.portableCommand(script), input: plan.stdin!, base: base)
        XCTAssertEqual(blocked.1, 2); XCTAssertTrue(blocked.0.isEmpty)
        XCTAssertTrue(process.isRunning)
    }

    func testKilledWriterAllowsNewSaveWithoutLockingUtilities() throws {
        let fm = FileManager.default, base = try simulationDirectory()
        defer { try? fm.removeItem(atPath: base) }
        let review = try document(), key = try DocumentReviewCodec.documentKey(review.document)
        let root = base + "/" + reviewDirectory, lock = root + "/.document-" + key + ".lock"
        let first = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "killed", fallbackDirectory: base)
        let next = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "retry", fallbackDirectory: base)
        let path = try minimalHostPath(in: base, includePS: false)
        let (process, input) = try startWriter(path + first.shell, base: base)
        defer { try? input.close(); process.waitUntilExit() }
        let name = try DocumentReviewDelivery.bundleName(review, nonce: "killed"), bundle = root + "/" + name
        let deadline = Date(timeIntervalSinceNow: 5)
        while process.isRunning && !fm.fileExists(atPath: bundle) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(fm.fileExists(atPath: bundle))
        let holder = try String(contentsOfFile: lock + "/holder", encoding: .utf8)
        let pid = try XCTUnwrap(holder.split(separator: "\n").first.flatMap { Int32($0) })
        guard pid > 1, pid != ProcessInfo.processInfo.processIdentifier else { return XCTFail("invalid writer PID") }
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        process.waitUntilExit()
        let saved = try runShell(command: path + next.shell, input: next.stdin!, base: base)
        XCTAssertEqual(saved.1, 0)
        _ = try DocumentReviewDelivery.receipt(stdout: saved.0, exitCode: saved.1, filename: next.filename)
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/" + name + ".json"))
        XCTAssertFalse(fm.fileExists(atPath: bundle + "/" + first.filename))
    }

    func testPublishingRenameExcludesContenderAfterSupervisorDies() throws {
        let fm = FileManager.default, base = try simulationDirectory()
        defer { try? fm.removeItem(atPath: base) }
        let review = try document(), root = base + "/" + reviewDirectory
        let first = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "first", fallbackDirectory: base)
        let next = try DocumentReviewDelivery.writePlan(review, contents: Data(), nonce: "next", fallbackDirectory: base)
        let name = try DocumentReviewDelivery.bundleName(review, nonce: "first")
        let json = root + "/" + name + "/" + name + ".json"
        let path = try minimalHostPath(in: base, includePS: false)
        let shim = base + "/shim", marker = base + "/publishing"
        try fm.createDirectory(atPath: shim, withIntermediateDirectories: true)
        let mv = try XCTUnwrap(["/bin/mv", "/usr/bin/mv"].first(where: fm.isExecutableFile(atPath:)))
        try Data("""
        #!/bin/sh
        if [ "$3" = \(DocumentReviewDelivery.quote(json)) ]; then
          printf '%s\\n' "$$" > \(DocumentReviewDelivery.quote(marker))
          IFS= read -r resume || exit 2
        fi
        exec \(mv) "$@"
        """.utf8).write(to: URL(fileURLWithPath: shim + "/mv"))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim + "/mv")
        let command = path + "PATH=" + DocumentReviewDelivery.quote(shim) + ":$PATH; " + first.shell
        let (process, input) = try startWriter(command, base: base)
        defer { try? input.close(); process.waitUntilExit() }
        try input.write(contentsOf: try XCTUnwrap(first.stdin))
        let deadline = Date(timeIntervalSinceNow: 5)
        while process.isRunning && !fm.fileExists(atPath: marker) && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let renamer = try XCTUnwrap(Int32(try String(contentsOfFile: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let ticket = try XCTUnwrap(try fm.contentsOfDirectory(atPath: root).first { $0.hasSuffix(".active") })
        let fields = try String(contentsOfFile: root + "/" + ticket, encoding: .utf8).components(separatedBy: "\n")
        XCTAssertEqual(fields.first, String(renamer))
        let supervisor = try XCTUnwrap(fields.dropFirst(2).first.flatMap(Int32.init))
        guard supervisor > 1, supervisor != renamer, supervisor != ProcessInfo.processInfo.processIdentifier else {
            return XCTFail("invalid supervisor PID")
        }
        XCTAssertEqual(kill(supervisor, SIGKILL), 0)
        let blocked = try runShell(command: path + next.shell, input: next.stdin!, base: base)
        XCTAssertEqual(blocked.1, 2)
        XCTAssertTrue(blocked.0.isEmpty)
        try input.write(contentsOf: Data("go\n".utf8))
        try input.close()
        process.waitUntilExit()
        let finished = Date(timeIntervalSinceNow: 5)
        while kill(renamer, 0) == 0 && Date() < finished { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(fm.fileExists(atPath: json))
        let stale = try runShell(command: path + next.shell, input: next.stdin!, base: base)
        XCTAssertEqual(stale.1, 3)
        XCTAssertTrue(stale.0.isEmpty)
    }

    /// Shell simulations are opt-in and confined to the task's authorized
    /// scratch tree. Even literal /tmp fallback/lock roots are redirected there.
    func testHostCommandsInIsolatedScratchWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_SIMULATE"] == "1" else {
            throw XCTSkip("set TESSERA_DOCUMENT_REVIEW_SIMULATE=1 for isolated local /bin/sh simulation")
        }
        let base = simulationRoot + "/" + UUID().uuidString
        let fm = FileManager.default
        try fm.createDirectory(atPath: base + "/fallback", withIntermediateDirectories: true)
        let primary = base + "/primary"
        try fm.createDirectory(atPath: primary, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: base + "/fallback/tessera-review", withDestinationPath: primary)
        defer { try? fm.removeItem(atPath: base) }
        func run(_ shell: String, input: Data = Data(), tmp: String? = nil) throws -> (Data, Int) {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh")
            let redirected = shell.replacingOccurrences(of: "review_fallback='/tmp'",
                with: "review_fallback=" + DocumentReviewDelivery.quote(base + "/fallback"))
            process.arguments = ["-c", redirected]
            var env = ProcessInfo.processInfo.environment; env["TMPDIR"] = tmp ?? primary; process.environment = env
            let id = UUID().uuidString
            let inputURL = URL(fileURLWithPath: base + "/" + id + ".in")
            let outputURL = URL(fileURLWithPath: base + "/" + id + ".out")
            let errorURL = URL(fileURLWithPath: base + "/" + id + ".err")
            try input.write(to: inputURL); fm.createFile(atPath: outputURL.path, contents: nil); fm.createFile(atPath: errorURL.path, contents: nil)
            let stdin = try FileHandle(forReadingFrom: inputURL), stdout = try FileHandle(forWritingTo: outputURL), stderr = try FileHandle(forWritingTo: errorURL)
            process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
            try process.run(); process.waitUntilExit()
            try stdin.close(); try stdout.close(); try stderr.close()
            return (try Data(contentsOf: outputURL), Int(process.terminationStatus))
        }
        let review = try document()
        let read = try DocumentReviewDelivery.load(document: review.document)
        var result = try run(read.shell)
        XCTAssertEqual(try DocumentReviewDelivery.decodeLoad(stdout: result.0, exitCode: result.1, document: review.document).status, "none")
        let plan = try DocumentReviewDelivery.write(review, contents: Data(), nonce: "first")
        result = try run(plan.shell, input: plan.stdin!)
        XCTAssertEqual(result.1, 0)
        let receipt = try DocumentReviewDelivery.receipt(stdout: result.0, exitCode: result.1, filename: plan.filename)
        XCTAssertTrue(receipt.hasPrefix(primary + "/" + reviewDirectory + "/"))
        result = try run(read.shell)
        let loaded = try XCTUnwrap(DocumentReviewDelivery.decodeLoad(stdout: result.0, exitCode: result.1, document: review.document).saved)
        XCTAssertEqual(loaded.review, review)
        XCTAssertEqual(receipt, loaded.bundlePath + "/" + plan.filename)
        let snapshot = try DocumentReviewDelivery.snapshot(loaded)
        result = try run(snapshot.shell)
        XCTAssertEqual(try DocumentReviewDelivery.decodeSnapshot(stdout: result.0, exitCode: result.1, saved: loaded), Data())
        // Readable liberal modes are accepted unchanged by the lookup.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: primary + "/" + reviewDirectory)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: loaded.bundlePath)
        let jsonPath = loaded.bundlePath + "/" + (loaded.bundlePath as NSString).lastPathComponent + ".json"
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: jsonPath)
        result = try run(read.shell); XCTAssertEqual(result.1, 0)
        XCTAssertEqual((try fm.attributesOfItem(atPath: jsonPath)[.posixPermissions] as? NSNumber)?.intValue, 0o644)
        // Another device saved meanwhile: an expected-none write must fail.
        let newer = try document(time: "2026-11-15T11:00:00Z")
        let stale = try DocumentReviewDelivery.write(newer, contents: Data(), nonce: "stale")
        result = try run(stale.shell, input: stale.stdin!); XCTAssertEqual(result.1, 3); XCTAssertTrue(result.0.isEmpty)
        let valid = try DocumentReviewDelivery.write(newer, contents: Data(), nonce: "second", saved: loaded)
        result = try run(valid.shell, input: valid.stdin!); XCTAssertEqual(result.1, 0)
        // Interrupted stdin cleans its exclusively owned bundle and lock.
        result = try run(read.shell)
        let latest = try XCTUnwrap(DocumentReviewDelivery.decodeLoad(stdout: result.0, exitCode: result.1, document: review.document).saved)
        let partial = try document(time: "2026-11-15T12:00:00Z")
        let interrupted = try DocumentReviewDelivery.write(partial, contents: Data(), nonce: "partial", saved: latest)
        result = try run(interrupted.shell, input: Data())
        XCTAssertNotEqual(result.1, 0); XCTAssertTrue(result.0.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: primary + "/" + reviewDirectory + "/" + (try DocumentReviewDelivery.bundleName(partial, nonce: "partial"))))
    }
}
