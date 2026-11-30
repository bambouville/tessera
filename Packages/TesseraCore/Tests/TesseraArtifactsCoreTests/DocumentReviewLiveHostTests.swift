import Foundation
import XCTest
@testable import TesseraArtifactsCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Coordinator-only Linux lane. No local shell ever interprets the SSH argv.
/// Keep the runner's expected count in sync: exactly 10 XCTest methods.
final class DocumentReviewLiveHostTests: XCTestCase {
    private var ssh: [String] = []
    private var base = ""
    /// Bundles and locks live in per-user tessera-review-<uid> directories.
    private var reviewDirectory = ""
    private let time = "2026-11-15T10:00:00Z"
    private enum Wire: CaseIterable { case portable, ios }
    private struct Output {
        var stdout: Data
        var stderr: Data
        var status: Int
    }

    override func setUpWithError() throws {
        guard let value = ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_LIVE_SSH"] else {
            throw XCTSkip("set TESSERA_DOCUMENT_REVIEW_LIVE_SSH to a JSON SSH argv prefix for the live Linux lane")
        }
        ssh = try JSONDecoder().decode([String].self, from: Data(value.utf8))
        guard ssh.count >= 2, ssh[0].hasPrefix("/"), ssh.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }),
              let root = ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_LIVE_ROOT"],
              root.hasPrefix("/"), root != "/", !root.hasSuffix("/"),
              root.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 47, 95].contains($0) }),
              !root.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw Failure.invalidConfiguration
        }
        base = root + "/case-" + UUID().uuidString
        try utility("test -d \(q(root)) && test ! -L \(q(root)) && mkdir -m 700 -- \(q(base)) && mkdir -m 700 -- \(q(base + "/tmp"))")
        let uid = String(decoding: try utility("id -u").stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty, uid.utf8.allSatisfy({ (48...57).contains($0) }) else { throw Failure.invalidConfiguration }
        reviewDirectory = "/tessera-review-" + uid
        let linux = try utility("uname -s")
        XCTAssertEqual(String(decoding: linux.stdout, as: UTF8.self), "Linux\n", "this lane requires the Linux fixture")
    }

    override func tearDownWithError() throws {
        // Only this test's exclusive child, never the lane root or shared /tmp.
        if !base.isEmpty { try utility("rm -rf -- \(q(base))") }
    }

    private enum Failure: Error { case invalidConfiguration, timeout, invalidTrailer }
    private func q(_ s: String) -> String { DocumentReviewDelivery.quote(s) }

    /// Disk-backed output prevents pipe deadlocks for snapshots; stdin is a pipe
    /// (also lets the lock tests stop between the two production payload records).
    private final class Running {
        let process = Process()
        let input = Pipe()
        let directory: URL
        let output: URL
        let error: URL
        let outHandle: FileHandle
        let errHandle: FileHandle
        init(argv: [String], command: String) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("document-review-ssh-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            output = directory.appendingPathComponent("stdout")
            error = directory.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            FileManager.default.createFile(atPath: error.path, contents: nil)
            outHandle = try FileHandle(forWritingTo: output)
            errHandle = try FileHandle(forWritingTo: error)
            process.executableURL = URL(fileURLWithPath: argv[0])
            process.arguments = Array(argv.dropFirst()) + [command] // ONE additional argv element
            process.standardInput = input
            process.standardOutput = outHandle
            process.standardError = errHandle
            try process.run()
            // Only SSH owns the read end; a failed remote reader must unblock
            // the input worker rather than leave a parent-held reader alive.
            try? input.fileHandleForReading.close()
        }
        func finish() throws -> Output {
            let deadline = Date(timeIntervalSinceNow: 40)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            guard !process.isRunning else { throw Failure.timeout }
            process.waitUntilExit()
            return Output(stdout: try Data(contentsOf: output), stderr: try Data(contentsOf: error), status: Int(process.terminationStatus))
        }
        func stop() {
            // Explicitly stop on timeout even if the input worker still retains
            // this object while blocked on write. Ending SSH releases its pipe.
            if process.isRunning {
                process.terminate()
                let deadline = Date(timeIntervalSinceNow: 2)
                while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            try? input.fileHandleForWriting.close()
        }
        deinit {
            stop()
            try? outHandle.close(); try? errHandle.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func execute(_ command: String, input: Data = Data()) throws -> Output {
        let running = try Running(argv: ssh, command: command)
        let writer = DispatchGroup()
        defer {
            running.stop()
            _ = writer.wait(timeout: .now() + 2)
        }
        // Writing on a worker keeps a dead remote reader bounded by finish().
        writer.enter()
        DispatchQueue.global().async {
            defer { writer.leave() }
            try? running.input.fileHandleForWriting.write(contentsOf: input)
            try? running.input.fileHandleForWriting.close()
        }
        return try running.finish()
    }

    @discardableResult private func utility(_ script: String) throws -> Output {
        let result = try execute(DocumentReviewDelivery.portableCommand(script))
        XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
        guard result.status == 0 else { throw Failure.invalidConfiguration }
        return result
    }

    /// Mirrors DocumentReviewExecReceipt.wireCommand: trailer INSIDE portableCommand.
    private func wire(_ script: String, mode: Wire, token: String) throws -> String {
        let trailer = "\nreview_status=$?; printf '\\000TESSERA_STATUS_" + token + ":%s\\000' \"$review_status\" >&2; exit \"$review_status\""
        return try DocumentReviewDelivery.portableCommand(script + (mode == .ios ? trailer : ""))
    }
    private func receiptStatus(_ raw: Output, mode: Wire, token: String) throws -> Output {
        guard mode == .ios else { return raw }
        let prefix = Data(("\0TESSERA_STATUS_" + token + ":").utf8)
        guard let range = raw.stderr.range(of: prefix), raw.stderr.last == 0,
              raw.stderr.range(of: prefix, in: range.upperBound..<raw.stderr.endIndex) == nil,
              let digits = String(data: raw.stderr[range.upperBound..<raw.stderr.index(before: raw.stderr.endIndex)], encoding: .utf8),
              !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let code = Int(digits), (0...255).contains(code) else { throw Failure.invalidTrailer }
        XCTAssertEqual(code, raw.status, "iOS trailer must match SSH exit status")
        return Output(stdout: raw.stdout, stderr: Data(raw.stderr.prefix(range.lowerBound)), status: code)
    }

    private func confined(_ script: String, tmp: Bool = true) -> String {
        // load has no fallback parameter. Redirect only its known fallback
        // expressions, just as writePlan(... fallbackDirectory:) does internally.
        let redirected = script.replacingOccurrences(of: "${TMPDIR:-/tmp}", with: "${TMPDIR:-\(base)}")
            .replacingOccurrences(of: "review_tmp=/tmp", with: "review_tmp=\(q(base))")
            .replacingOccurrences(of: "\"$review_tmp\" /tmp", with: "\"$review_tmp\" \(q(base))")
            .replacingOccurrences(of: "review_fallback='/tmp'", with: "review_fallback=\(q(base))")
        return (tmp ? "TMPDIR=\(q(base + "/tmp")); export TMPDIR;\n" : "unset TMPDIR;\n") + redirected
    }
    private func run(_ script: String, input: Data = Data(), mode: Wire, tmp: Bool = true, loginShell: String? = nil) throws -> Output {
        let token = UUID().uuidString
        var command = try wire(confined(script, tmp: tmp), mode: mode, token: token)
        if let loginShell { command = q(loginShell) + " -c " + q(command) }
        return try receiptStatus(execute(command, input: input), mode: mode, token: token)
    }
    private func document(_ bytes: Data, name: String = "文档-😀 ' $ !.txt", time: String = "2026-11-15T10:00:00Z") throws -> DocumentReviewDocument {
        let identity = try DocumentReviewCodec.identity(path: ReviewBytes(base + "/" + name), address: nil, kind: .text, contents: bytes)
        return .init(document: identity, savedAt: time, comments: [])
    }
    private func plan(_ review: DocumentReviewDocument, _ bytes: Data, nonce: String = "first", saved: DocumentReviewSavedReview? = nil) throws -> ReviewWritePlan {
        try DocumentReviewDelivery.writePlan(review, contents: bytes, nonce: nonce, saved: saved, fallbackDirectory: base)
    }
    private func load(_ identity: ReviewDocumentIdentity, mode: Wire, tmp: Bool = true, shell: String? = nil) throws -> DocumentReviewLoadResult {
        let plan = try DocumentReviewDelivery.load(document: identity)
        let result = try run(plan.shell, mode: mode, tmp: tmp, loginShell: shell)
        XCTAssertLessThanOrEqual(result.stdout.count, plan.maximumOutputBytes)
        return try DocumentReviewDelivery.decodeLoad(stdout: result.stdout, exitCode: result.status, document: identity)
    }
    @discardableResult private func save(_ review: DocumentReviewDocument, _ bytes: Data, mode: Wire, nonce: String = "first", saved: DocumentReviewSavedReview? = nil, tmp: Bool = true, shell: String? = nil) throws -> DocumentReviewSavedReview {
        let write = try plan(review, bytes, nonce: nonce, saved: saved)
        let result = try run(write.shell, input: XCTUnwrap(write.stdin), mode: mode, tmp: tmp, loginShell: shell)
        XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
        let path = try DocumentReviewDelivery.receipt(stdout: result.stdout, exitCode: result.status, filename: write.filename)
        XCTAssertTrue(path.hasPrefix(base + "/"))
        let loaded = try XCTUnwrap(load(review.document, mode: mode, tmp: tmp, shell: shell).saved)
        XCTAssertEqual(loaded.review, review)
        XCTAssertEqual(loaded.bundlePath + "/" + write.filename, path)
        // The agent's file holds this save's comments only; the bundle's JSON keeps the history.
        XCTAssertEqual(try DocumentReviewCodec.decodeDocument(utility("cat -- \(q(path))").stdout), DocumentReviewCodec.outgoing(review))
        let snapshot = try DocumentReviewDelivery.snapshot(loaded)
        let snapshotResult = try run(snapshot.shell, mode: mode, tmp: tmp, loginShell: shell)
        XCTAssertLessThanOrEqual(snapshotResult.stdout.count, snapshot.maximumOutputBytes)
        XCTAssertEqual(try DocumentReviewDelivery.decodeSnapshot(stdout: snapshotResult.stdout, exitCode: snapshotResult.status, saved: loaded), bytes)
        return loaded
    }
    private func lock(_ identity: ReviewDocumentIdentity) throws -> String {
        base + reviewDirectory + "/.document-" + (try DocumentReviewCodec.documentKey(identity)) + ".lock"
    }
    /// The bundle this plan creates, as its own shell names it.
    private func bundleName(_ write: ReviewWritePlan) throws -> String {
        let start = try XCTUnwrap(write.shell.range(of: "review_bundle=\"$review_dir/")).upperBound
        let end = try XCTUnwrap(write.shell[start...].firstIndex(of: "\""))
        return String(write.shell[start..<end])
    }
    private func assertNothingWritten(_ write: ReviewWritePlan, tmp: Bool = true) throws {
        let root = (tmp ? base + "/tmp" : base) + reviewDirectory + "/"
        try utility("test ! -e \(q(root + (try bundleName(write))))")
    }

    func testBinaryCRLFAndNoFinalNewlineRoundTrips() throws {
        for mode in Wire.allCases {
            for (index, bytes) in [Data([0, 255, 128, 10, 0, 13]), Data("one\r\ntwo\r\n".utf8), Data("no final newline é😀".utf8)].enumerated() {
                try save(document(bytes, name: "\(mode)-\(index).txt"), bytes, mode: mode)
            }
        }
    }

    func testMaximumSourceAndUnicodeIdentity() throws {
        // The contract currently caps source at 256 KiB, not 1 MiB. Exercise
        // its actual boundary without silently weakening the production limit.
        let bytes = Data((0..<DocumentReviewLimits.sourceBytes).map { UInt8($0 % 256) })
        for mode in Wire.allCases {
            let review = try document(bytes, name: "\(mode)-文档-😀 ' $ !.bin")
            XCTAssertNotEqual(try DocumentReviewCodec.documentKey(review.document), try DocumentReviewCodec.documentKey(document(bytes, name: "ascii").document))
            try save(review, bytes, mode: mode)
        }
        XCTAssertThrowsError(try document(Data(repeating: 65, count: 1_048_576)))
    }

    func testEmptyLoadWithTMPDIRSetAndUnset() throws {
        for mode in Wire.allCases {
            for tmp in [true, false] {
                let bytes = Data("fallback\r\n".utf8)
                let review = try document(bytes, name: "\(mode)-\(tmp).txt")
                let empty = try load(review.document, mode: mode, tmp: tmp)
                XCTAssertEqual(empty.status, "none"); XCTAssertNil(empty.saved)
                let saved = try save(review, bytes, mode: mode, tmp: tmp)
                XCTAssertTrue(saved.bundlePath.hasPrefix((tmp ? base + "/tmp" : base) + reviewDirectory + "/"))
            }
        }
    }

    func testCumulativeSaveAndStaleBase() throws {
        let bytes = Data("line one\nline two\n".utf8)
        for mode in Wire.allCases {
            var first = try document(bytes, name: "\(mode).txt")
            let anchor = try DocumentReviewAnchoring.lines(document: first.document, contents: bytes, range: .init(startLine: 1, endLine: 1))
            first.comments = [.init(id: "earlier", anchor: anchor, text: "keep é", firstSavedAt: time)]
            let saved = try save(first, bytes, mode: mode)
            var next = first; next.savedAt = "2026-11-15T11:00:00Z"
            next.comments.append(.init(id: "new", anchor: anchor, text: "second", firstSavedAt: next.savedAt))
            let latest = try save(next, bytes, mode: mode, nonce: "second", saved: saved)
            var stale = next; stale.savedAt = "2026-11-15T12:00:00Z"
            let write = try plan(stale, bytes, nonce: "stale", saved: saved)
            let inventory = "{ find \(q(base)) -print && find \(q(base)) -type f -exec sha256sum {} \\;; } | LC_ALL=C sort"
            let before = try utility(inventory).stdout
            let result = try run(write.shell, input: XCTUnwrap(write.stdin), mode: mode)
            XCTAssertEqual(result.status, 3); XCTAssertTrue(result.stdout.isEmpty)
            try assertNothingWritten(write)
            XCTAssertEqual(try utility(inventory).stdout, before)
            XCTAssertEqual(try load(first.document, mode: mode).saved, latest)
        }
    }

    /// Supply only snapshot stdin: the unmodified writer blocks before JSON.
    private func paused(_ write: ReviewWritePlan, mode: Wire) throws -> (Running, String, Data) {
        let token = UUID().uuidString
        let running = try Running(argv: ssh, command: wire(confined(write.shell), mode: mode, token: token))
        let input = try XCTUnwrap(write.stdin)
        let split = try XCTUnwrap(input.firstIndex(of: 10))
        try running.input.fileHandleForWriting.write(contentsOf: input[...split])
        return (running, token, Data(input[input.index(after: split)...]))
    }
    private func awaitSnapshot(_ write: ReviewWritePlan) throws {
        let bundle = base + "/tmp" + reviewDirectory + "/" + (try bundleName(write))
        // Bounded on-host polling avoids a wall-clock race and excessive SSHs.
        try utility("""
        n=0
        while [ "$n" -lt 200 ]; do
          if [ -f \(q(bundle + "/" + DocumentReviewDelivery.snapshotName)) ] && [ ! -e \(q(bundle + "/" + write.filename)) ]; then exit 0; fi
          n=$((n + 1)); sleep 0.05
        done
        exit 2
        """)
    }

    func testConcurrentSavesExposeOnlyCompleteWinner() throws {
        let bytes = Data([0, 255, 13, 10, 65])
        for mode in Wire.allCases {
            let review = try document(bytes, name: "\(mode).bin")
            let first = try plan(review, bytes, nonce: "winner")
            let (running, token, rest) = try paused(first, mode: mode)
            defer { try? running.input.fileHandleForWriting.close() }
            try awaitSnapshot(first)
            let second = try plan(review, bytes, nonce: "loser")
            let loser = try run(second.shell, input: XCTUnwrap(second.stdin), mode: mode)
            XCTAssertTrue([2, 3].contains(loser.status)); XCTAssertTrue(loser.stdout.isEmpty)
            XCTAssertEqual(try load(review.document, mode: mode).status, "none", "partial snapshot must stay invisible")
            try assertNothingWritten(second)
            try running.input.fileHandleForWriting.write(contentsOf: rest)
            try running.input.fileHandleForWriting.close()
            let winner = try receiptStatus(running.finish(), mode: mode, token: token)
            XCTAssertEqual(winner.status, 0)
            let path = try DocumentReviewDelivery.receipt(stdout: winner.stdout, exitCode: winner.status, filename: first.filename)
            let loaded = try XCTUnwrap(load(review.document, mode: mode).saved)
            XCTAssertEqual(loaded.bundlePath + "/" + first.filename, path)
            XCTAssertEqual(loaded.review, review)
            let snapshot = try run(DocumentReviewDelivery.snapshot(loaded).shell, mode: mode)
            XCTAssertEqual(try DocumentReviewDelivery.decodeSnapshot(stdout: snapshot.stdout, exitCode: snapshot.status, saved: loaded), bytes)
            try utility("test ! -e \(q(lock(review.document)))")
        }
    }

    func testKilledWriterLockRecoveryOnLinux() throws {
        let bytes = Data("interrupted\r\n".utf8)
        for mode in Wire.allCases {
            let review = try document(bytes, name: "\(mode).txt")
            let write = try plan(review, bytes, nonce: "killed")
            let (running, _, _) = try paused(write, mode: mode)
            defer { try? running.input.fileHandleForWriting.close() }
            try awaitSnapshot(write)
            let holder = try lock(review.document) + "/holder"
            // The real writer's holder identifies its owning shell, not sshd
            // or a login shell. Re-prove its ps start marker before signalling.
            // The whole writer dies, as when its session is lost: the supervising
            // shell first, which would otherwise clean the lock up at once.
            try utility("""
            { IFS= read -r pid && IFS= read -r started && IFS= read -r created; } < \(q(holder)) || exit 2
            case "$pid" in ''|0|1|*[!0-9]*) exit 2;; esac
            current=$(LC_ALL=C TZ=UTC0 ps -p "$pid" -o lstart=) || exit 2
            [ -n "$started" ] && [ "$current" = "$started" ] || exit 2
            parent=$(ps -p "$pid" -o ppid= | tr -d ' ') || exit 2
            case "$parent" in ''|0|1|*[!0-9]*) exit 2;; esac
            case "$(ps -p "$parent" -o comm=)" in *sshd*) exit 2;; esac
            kill -9 "$parent" "$pid"
            """)
            try running.input.fileHandleForWriting.close()
            XCTAssertNotEqual(try running.finish().status, 0)
            try utility("test -f \(q(holder))")
            XCTAssertEqual(try load(review.document, mode: mode).status, "none")
            try save(review, bytes, mode: mode, nonce: "recovered")
            try utility("test ! -e \(q(lock(review.document)))")
        }
    }

    func testMissingHolderOldLockRecovers() throws {
        for mode in Wire.allCases {
            let bytes = Data("old lock".utf8), review = try document(bytes, name: "\(mode).txt")
            let path = try lock(review.document)
            try utility("mkdir -p -m 700 -- \(q(path)) && touch -d '5 minutes ago' -- \(q(path))")
            try save(review, bytes, mode: mode)
            try utility("test ! -e \(q(path)) && test -z \"$(find \(q(base + reviewDirectory)) -name '.reap-*' -print)\"")
        }
    }

    func testMissingHolderFreshLockBlocks() throws {
        for mode in Wire.allCases {
            let bytes = Data("fresh lock".utf8), review = try document(bytes, name: "\(mode).txt")
            let path = try lock(review.document)
            try utility("mkdir -p -m 700 -- \(q(path))")
            let write = try plan(review, bytes)
            let result = try run(write.shell, input: XCTUnwrap(write.stdin), mode: mode)
            XCTAssertEqual(result.status, 2); XCTAssertTrue(result.stdout.isEmpty)
            try assertNothingWritten(write)
            XCTAssertEqual(try load(review.document, mode: mode).status, "none")
            try utility("test -d \(q(path)) && test ! -e \(q(path + "/holder"))")
        }
    }

    func testSymlinkedLockAndBundleRefused() throws {
        for mode in Wire.allCases {
            let bytes = Data("protected".utf8), review = try document(bytes, name: "\(mode).txt")
            let path = try lock(review.document), target = base + "/target-\(mode)"
            try utility("mkdir -p -m 700 -- \(q(base + reviewDirectory)) \(q(target)) && printf protected > \(q(target + "/keep")) && ln -s -- \(q(target)) \(q(path))")
            let write = try plan(review, bytes)
            let denied = try run(write.shell, input: XCTUnwrap(write.stdin), mode: mode)
            XCTAssertEqual(denied.status, 2); XCTAssertTrue(denied.stdout.isEmpty)
            try assertNothingWritten(write)
            try utility("test -L \(q(path)) && test \"$(cat \(q(target + "/keep")))\" = protected && rm -- \(q(path))")
            let saved = try save(review, bytes, mode: mode)
            let moved = base + "/moved-\(mode)"
            try utility("mv -- \(q(saved.bundlePath)) \(q(moved)) && ln -s -- \(q(moved)) \(q(saved.bundlePath))")
            XCTAssertEqual(try load(review.document, mode: mode).status, "none")
            let snapshot = try run(DocumentReviewDelivery.snapshot(saved).shell, mode: mode)
            XCTAssertEqual(snapshot.status, 2); XCTAssertTrue(snapshot.stdout.isEmpty)
            let before = try utility("find \(q(moved)) -type f -exec sha256sum {} \\;").stdout
            let collision = try run(write.shell, input: XCTUnwrap(write.stdin), mode: mode)
            XCTAssertEqual(collision.status, 2); XCTAssertTrue(collision.stdout.isEmpty)
            XCTAssertEqual(try utility("find \(q(moved)) -type f -exec sha256sum {} \\;").stdout, before)
            try utility("test -L \(q(saved.bundlePath))")
        }
    }

    func testAvailableLoginShells() throws {
        var ran: [String] = [], absent: [String] = []
        for name in ["sh", "bash", "dash", "zsh", "fish", "tcsh"] {
            let detected = try utility("command -v \(name) || :")
            let path = String(decoding: detected.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { absent.append(name); continue }
            XCTAssertTrue(path.hasPrefix("/"))
            ran.append(name)
            for mode in Wire.allCases {
                let bytes = Data("stdin $ ! % ' \\ 😀\r\nno newline".utf8)
                try save(document(bytes, name: "\(name)-\(mode).txt"), bytes, mode: mode, shell: path)
                let nonzero = try run("printf error >&2; (exit 37)", mode: mode, loginShell: path)
                XCTAssertEqual(nonzero.status, 37); XCTAssertEqual(nonzero.stderr, Data("error".utf8))
            }
        }
        XCTAssertTrue(ran.contains("sh"))
        // Absent optional shells are reported, not XCTest skips. The wrapper
        // still requires ten executed, passing, non-skipped test cases.
        print("DOCUMENT_REVIEW_LOGIN_SHELLS ran=\(ran.joined(separator: ",")) absent=\(absent.joined(separator: ","))")
    }
}
