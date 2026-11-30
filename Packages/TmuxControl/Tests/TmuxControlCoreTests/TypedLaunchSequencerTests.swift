import Foundation
import XCTest
@testable import TmuxControlCore

final class TypedLaunchSequencerTests: XCTestCase {
    func testUploadBoundsHandoffAndRunsSnippetOnceInTheLoginShell() throws {
        XCTAssertFalse(TmuxLaunchUpload.isNeeded(for: String(repeating: "x", count: 1000)))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("launch!' \(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for (loginShell, size) in [("/bin/sh", 8192), ("/bin/bash", 8192), ("/bin/zsh", 131072)]
        where FileManager.default.isExecutableFile(atPath: loginShell) {
            let text = "export TESSERA_TEST=\"$LOGIN_VALUE\"\n# " + String(repeating: "p", count: size)
                + "\nprintf 'snippet=%s\\n' \"$TESSERA_TEST\"\nTESSERA_TEST='updated 🦊!'\nprintf 'launch=%s\\n' \"$TESSERA_TEST\"\n"
            XCTAssertTrue(TmuxLaunchUpload.isNeeded(for: text))
            let upload = TmuxLaunchUpload(text: text)
            let echo = Data(upload.command.utf8)
            XCTAssertNil(echo.range(of: upload.readyMarker), "a forced shell must never receive the payload")
            XCTAssertNil(upload.handoff(from: echo), "an exec request echo is not a receipt")
            let helper = Process(), input = Pipe(), output = Pipe()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", upload.command]
            helper.environment = ["HOME": home.path, "PATH": "/missing"]
            helper.standardInput = input
            helper.standardOutput = output
            try helper.run()
            let deadline = DispatchWorkItem { try? input.fileHandleForWriting.close() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
            defer { deadline.cancel(); try? input.fileHandleForWriting.close(); helper.waitUntilExit() }
            XCTAssertEqual(output.fileHandleForReading.readData(ofLength: upload.readyMarker.count), upload.readyMarker)
            try input.fileHandleForWriting.write(contentsOf: Data(upload.payload))
            var receipt = Data()
            while upload.handoff(from: receipt) == nil {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { return XCTFail("upload ended before its receipt") }
                receipt += chunk
            }
            var launch = try XCTUnwrap(upload.handoff(from: receipt))
            XCTAssertGreaterThan(TypedLaunchSequencer(text: text, staged: true).chunks.count - 1, 8)
            XCTAssertEqual(launch.chunks.count, 2, "one PTY acknowledgment across both payload sizes")
            XCTAssertTrue(launch.chunks.allSatisfy { $0.count <= TypedLaunchSequencer.maximumChunkBytes })
            let ack = Array(TypedLaunchSequencer.acknowledgment(nonce: launch.nonce, index: 0).utf8)
            let evaluate = try XCTUnwrap(launch.feed(ack))
            XCTAssertNil(launch.feed(ack))
            let shell = Process(), result = Pipe()
            shell.executableURL = URL(fileURLWithPath: loginShell)
            shell.arguments = ["-c", String(decoding: launch.first + evaluate, as: UTF8.self)]
            shell.environment = ["HOME": "/", "PATH": "/missing", "LOGIN_VALUE": "login"]
            shell.standardOutput = result
            try shell.run()
            let rendered = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            XCTAssertTrue(rendered.hasSuffix("\nsnippet=login\nlaunch=updated 🦊!\n"), rendered)
            helper.waitUntilExit()
            XCTAssertEqual(helper.terminationStatus, 0)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [])
        }
    }

    func testInterruptedUploadLeavesNoScriptOrHandoff() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let upload = TmuxLaunchUpload(text: String(repeating: "x", count: 8192))
        for count in [100, upload.payload.count] {
            let helper = Process(), input = Pipe(), output = Pipe()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", upload.stagingCommand(claimSeconds: 1)]
            helper.environment = ["HOME": home.path, "PATH": "/missing"]
            helper.standardInput = input
            helper.standardOutput = output
            try helper.run()
            let deadline = DispatchWorkItem { if helper.isRunning { helper.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
            defer { deadline.cancel() }
            try input.fileHandleForWriting.write(contentsOf: Data(upload.payload.prefix(count)))
            // A partial transfer gets EOF. For a complete, abandoned upload,
            // leave stdin open just as a lingering sshd session might do.
            if count < upload.payload.count { try input.fileHandleForWriting.close() }
            let receipt = output.fileHandleForReading.readDataToEndOfFile()
            helper.waitUntilExit()
            try? input.fileHandleForWriting.close()
            XCTAssertEqual(helper.terminationStatus, count == upload.payload.count ? 0 : 1)
            XCTAssertEqual(upload.handoff(from: receipt) != nil, count == upload.payload.count)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [])
        }
    }

    func testSmallLaunchIsOneUnchangedWriteIncludingAtBudget() {
        for text in ["", "printf 'hello!'\n", String(repeating: "x", count: 1000)] {
            var launch = TypedLaunchSequencer(text: text)
            XCTAssertEqual(launch.chunks, [Array(text.utf8)])
            XCTAssertEqual(launch.first, Array(text.utf8))
            XCTAssertTrue(launch.isComplete)
            XCTAssertNil(launch.feed(Array(TypedLaunchSequencer.acknowledgment(nonce: launch.nonce, index: 0).utf8)))
        }
    }

    func testLaunchMatrixBoundsEveryWriteAndRoundTripsLargePrologue() throws {
        let prologue = String(repeating: "export NOTE='quoted '\\''value 🦊!'; printf '%s\\n' \"$NOTE\"\n", count: 150)
        for forwarding in [false, true] {
            for geometry in [false, true] {
                for name in ["tessera-xxxxxxxx", String(repeating: "x", count: TmuxSessionName.maximumUTF8Length)] {
                    let text = prologue + AutoTmuxCommands.controlModeSessionCommand(
                        sessionTarget: name, preserveInitialGeometry: geometry, agentForwarding: forwarding) + "\n"
                    let launch = TypedLaunchSequencer(text: text)
                    XCTAssertGreaterThan(launch.chunks.count, 2)
                    for chunk in launch.chunks {
                        XCTAssertLessThanOrEqual(chunk.count, TypedLaunchSequencer.maximumChunkBytes)
                        XCTAssertEqual(chunk.last, 10)
                        XCTAssertNotNil(String(bytes: chunk, encoding: .utf8))
                        XCTAssertFalse(chunk.contains(33), "history expansion must never see a bang")
                    }
                    XCTAssertEqual(Array(try decodedPieces(launch).joined().utf8), Array(text.utf8))
                    XCTAssertTrue(String(decoding: launch.first, as: UTF8.self).hasPrefix("tessera_launch_s='"))
                    XCTAssertEqual(String(decoding: launch.chunks.last!, as: UTF8.self),
                                   "eval \"$tessera_launch_s\"; unset tessera_launch_s\n")
                }
            }
        }
    }

    func testLongLinesSplitAtScalarsAndAccountForQuoteExpansion() throws {
        for text in [String(repeating: "'", count: 2500),
                     String(repeating: "🧑🏽‍💻e\u{301}!\\'", count: 500),
                     String(repeating: "x", count: 1001)] {
            let launch = TypedLaunchSequencer(text: text)
            XCTAssertEqual(Array(try decodedPieces(launch).joined().utf8), Array(text.utf8))
            for chunk in launch.chunks {
                XCTAssertLessThanOrEqual(chunk.count, 1000)
                XCTAssertNotNil(String(bytes: chunk, encoding: .utf8))
            }
        }
    }

    func testPrefersLineBoundariesAndPreservesTrailingNewlines() throws {
        let text = String(repeating: String(repeating: "a", count: 160) + "\n", count: 30) + "\n\n"
        let pieces = try decodedPieces(TypedLaunchSequencer(text: text))
        XCTAssertEqual(Array(pieces.joined().utf8), Array(text.utf8))
        XCTAssertTrue(pieces.allSatisfy { $0.hasSuffix("\n") })
    }

    func testScannerFindsEverySplitAndIgnoresTypedEcho() {
        let text = String(repeating: "printf 'hello __TESSERA_LAUNCH_t0_0__'\n", count: 200)
        let marker = Array("__TESSERA_LAUNCH_t0_0__".utf8)
        for split in 0...marker.count {
            var launch = TypedLaunchSequencer(text: text, nonce: "t0")
            for chunk in launch.chunks { XCTAssertNil(launch.feed(chunk), "typed echo is not an acknowledgment") }
            let prefixResult = launch.feed(Array(marker.prefix(split)))
            if split == marker.count {
                XCTAssertEqual(prefixResult, launch.chunks[1])
            } else {
                XCTAssertNil(prefixResult)
                XCTAssertEqual(launch.feed(Array(marker.dropFirst(split))), launch.chunks[1])
            }
        }
    }

    func testEvaluationRestoresQuotedBytesAndUnsetsAccumulatorOnFailure() throws {
        let text = String(repeating: ":;\n", count: 400)
            + "printf '%s\\n' \"literal '\\\"🦊! __TESSERA_LAUNCH_0__\"; false\n"
        let launch = TypedLaunchSequencer(text: text)
        XCTAssertEqual(Array(try decodedPieces(launch).joined().utf8), Array(text.utf8))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "tessera_launch_s=stale\n" + launch.chunks.map { String(decoding: $0, as: UTF8.self) }.joined()
            + "printf 'CLEAN=%s\\n' \"${tessera_launch_s+leaked}\"\n"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let result = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(result.contains("literal '\"🦊! __TESSERA_LAUNCH_0__\n"), result)
        XCTAssertTrue(result.hasSuffix("CLEAN=\n"), result)
        XCTAssertFalse(result.contains("stale"), result)
    }

    func testSequencerIgnoresOldDuplicateAndFutureMarkersAndCompletesInOrder() {
        var launch = TypedLaunchSequencer(text: String(repeating: "x", count: 12000), nonce: "t0")
        XCTAssertFalse(launch.isComplete)
        // Includes indices >=10, to catch prefix matching of 1 against 10.
        for index in 0..<(launch.chunks.count - 1) {
            XCTAssertNil(launch.feed(Array("__TESSERA_LAUNCH_t0_\(index + 1)__".utf8)))
            if index > 0 { XCTAssertNil(launch.feed(Array("__TESSERA_LAUNCH_t0_\(index - 1)__".utf8))) }
            let markers = "noise\r\n__TESSERA_LAUNCH_t0_\(index)____TESSERA_LAUNCH_t0_\(index + 1)__"
            XCTAssertEqual(launch.feed(Array(markers.utf8)), launch.chunks[index + 1])
            XCTAssertNil(launch.feed([]), "future marker in the same read must not be retained")
            XCTAssertNil(launch.feed(Array("__TESSERA_LAUNCH_t0_\(index)__".utf8)))
            XCTAssertEqual(launch.isComplete, index == launch.chunks.count - 2)
        }
        XCTAssertNil(launch.feed(Array("__TESSERA_LAUNCH_t0_999__".utf8)))
    }

    func testAcknowledgmentsRequireThisAttemptsNonce() {
        let text = String(repeating: "x", count: 3000)
        var launch = TypedLaunchSequencer(text: text, nonce: "abc123")
        XCTAssertTrue(launch.isAwaitingFirstAcknowledgment)
        // A PS2 or MOTD that prints the unframed or another attempt's marker.
        for spoof in ["__TESSERA_LAUNCH_0__", "__TESSERA_LAUNCH__0__", "__TESSERA_LAUNCH_abc12_0__",
                      "__TESSERA_LAUNCH_abc1234_0__", "__TESSERA_LAUNCH_ffff_0__", "__TESSERA_LAUNCH_abc123_00__"] {
            XCTAssertNil(launch.feed(Array(spoof.utf8)), spoof)
        }
        XCTAssertTrue(launch.isAwaitingFirstAcknowledgment)
        for (index, chunk) in launch.chunks.dropLast().enumerated() {
            XCTAssertTrue(String(decoding: chunk, as: UTF8.self).hasSuffix("\\137\\137\\n' abc123 \(index)\n"))
        }
        XCTAssertEqual(launch.feed(Array("__TESSERA_LAUNCH_abc123_0__".utf8)), launch.chunks[1])
        XCTAssertFalse(launch.isAwaitingFirstAcknowledgment)
    }

    func testRestartUsesFreshNonceAndIgnoresTheOldAttempt() {
        let text = String(repeating: "y", count: 2500)
        let old = TypedLaunchSequencer(text: text, nonce: "old0")
        var fresh = old.restarted()
        XCTAssertNotEqual(fresh.nonce, old.nonce)
        XCTAssertEqual(fresh.chunks.count, old.chunks.count)
        XCTAssertTrue(fresh.isAwaitingFirstAcknowledgment)
        XCTAssertNil(fresh.feed(Array("__TESSERA_LAUNCH_old0_0__".utf8)))
        XCTAssertEqual(fresh.feed(Array("__TESSERA_LAUNCH_\(fresh.nonce)_0__".utf8)), fresh.chunks[1])
        // Unsafe injected nonces never reach the shell.
        XCTAssertEqual(TypedLaunchSequencer(text: text, nonce: "a b;$(x)'1").nonce, "abx1")
        XCTAssertFalse(TypedLaunchSequencer(text: text, nonce: "; '").nonce.isEmpty)
    }

    func testControlBytesAreTypedPrintablyAndRestoredExactly() throws {
        let controls = (1...31).filter { $0 != 10 }.map { UInt8($0) } + [127]
        let line = "printf '%s' '" + String(decoding: controls, as: UTF8.self) + "a\0b\t!_'\n"
        let text = String(repeating: line, count: 40)
        XCTAssertGreaterThan(text.utf8.count, TypedLaunchSequencer.maximumChunkBytes)
        let launch = TypedLaunchSequencer(text: text, nonce: "c0")
        for chunk in launch.chunks {
            XCTAssertLessThanOrEqual(chunk.count, TypedLaunchSequencer.maximumChunkBytes)
            XCTAssertFalse(chunk.contains { $0 == 0 || $0 == 127 || ($0 < 32 && $0 != 10) },
                           "terminal-active byte typed literally")
        }
        let expected = Array(text.utf8).filter { $0 != 0 }
        XCTAssertEqual(Array(try decodedPieces(launch).joined().utf8), expected)
        // The shell itself reassembles the same bytes.
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("tessera-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", launch.chunks.dropLast().map { String(decoding: $0, as: UTF8.self) }.joined()
            + "printf '%s' \"$tessera_launch_s\" > \"$1\"\n", "sh", out.path]
        let discard = Pipe()
        process.standardOutput = discard
        process.standardError = discard
        try process.run()
        _ = discard.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(Array(try Data(contentsOf: out)), expected)
    }

    func testShortLaunchWithTerminalActiveBytesIsEncoded() throws {
        let text = "printf '%s' 'a\tb\u{1B}c\rd'\nexec tmux\n"
        XCTAssertLessThan(text.utf8.count, TypedLaunchSequencer.maximumChunkBytes)
        var launch = TypedLaunchSequencer(text: text, nonce: "s0")
        XCTAssertEqual(launch.chunks.count, 2)
        XCTAssertFalse(launch.chunks.joined().contains { $0 == 127 || ($0 < 32 && $0 != 10) })
        XCTAssertEqual(Array(try decodedPieces(launch).joined().utf8), Array(text.utf8))
        XCTAssertEqual(launch.feed(Array("__TESSERA_LAUNCH_s0_0__".utf8)), launch.chunks[1])
        XCTAssertTrue(launch.isComplete)
    }

    func testStagedShortLaunchAcknowledgesBeforeEvaluatingAndRestartsStaged() throws {
        let text = "sleep 30\nexec tmux -CC attach\n"
        let fast = TypedLaunchSequencer(text: text)
        XCTAssertEqual(fast.chunks, [Array(text.utf8)])
        var launch = TypedLaunchSequencer(text: text, staged: true, nonce: "g0")
        XCTAssertEqual(launch.chunks.count, 2)
        XCTAssertTrue(String(decoding: launch.first, as: UTF8.self).hasPrefix("tessera_launch_s='"))
        XCTAssertEqual(String(decoding: launch.chunks[1], as: UTF8.self), "eval \"$tessera_launch_s\"; unset tessera_launch_s\n")
        XCTAssertEqual(Array(try decodedPieces(launch).joined().utf8), Array(text.utf8))
        XCTAssertTrue(launch.isAwaitingFirstAcknowledgment)
        XCTAssertEqual(launch.restarted().chunks.count, 2, "a restart keeps staging")
        XCTAssertEqual(launch.feed(Array("__TESSERA_LAUNCH_g0_0__".utf8)), launch.chunks[1])
        XCTAssertFalse(launch.isAwaitingFirstAcknowledgment)
        XCTAssertTrue(launch.isComplete)
        XCTAssertEqual(TypedLaunchSequencer(text: "", staged: true).chunks, [[]])
    }

    /// Byte-level decoding: a piece may begin with a combining scalar, which
    /// Character-based searches would fold into the opening quote.
    private func decodedPieces(_ launch: TypedLaunchSequencer) throws -> [String] {
        let suffix = Array("; printf '\\137\\137TESSERA_LAUNCH_%s".utf8)
        let quoteEscape = Array("'\\''".utf8)
        let printfPrefix = Array("'\"$(printf '\\".utf8)
        let printfSuffix = Array("')\"'".utf8)
        return try launch.chunks.dropLast().map { chunk in
            let open = try XCTUnwrap(chunk.firstIndex(of: 39))
            let end = try XCTUnwrap((open...(chunk.count - suffix.count)).reversed().first {
                chunk[$0...].starts(with: suffix)
            })
            XCTAssertEqual(chunk[end - 1], 39)
            let body = Array(chunk[(open + 1)..<(end - 1)])
            var out: [UInt8] = []
            var index = 0
            while index < body.count {
                if body[index...].starts(with: quoteEscape) {
                    out.append(39)
                    index += quoteEscape.count
                } else if body[index...].starts(with: printfPrefix) {
                    let digits = index + printfPrefix.count
                    XCTAssertTrue(body[(digits + 3)...].starts(with: printfSuffix))
                    out.append(try XCTUnwrap(UInt8(String(decoding: body[digits..<(digits + 3)], as: UTF8.self), radix: 8)))
                    index = digits + 3 + printfSuffix.count
                } else {
                    XCTAssertNotEqual(body[index], 39, "unescaped quote inside the assignment")
                    out.append(body[index])
                    index += 1
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }
}
