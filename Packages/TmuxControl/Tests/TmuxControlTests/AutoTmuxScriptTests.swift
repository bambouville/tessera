import Foundation
import TmuxControlCore
import XCTest
@testable import TmuxControl
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class AutoTmuxScriptTests: XCTestCase {

    // MARK: - command(sessionName:)

    func test_command_includesSessionName() {
        let cmd = AutoTmuxScript.command(sessionName: "tessera-abcdef01")
        XCTAssertTrue(cmd.contains("tessera-abcdef01"),
                      "session name must appear in the generated command")
    }

    func test_command_attachesIfSessionExists() {
        // The has-session check + exec attach must be in the script,
        // and they must reference the same session name.
        let cmd = AutoTmuxScript.command(sessionName: "tessera-deadbeef")
        XCTAssertTrue(cmd.contains(#"tmux has-session -t "$tessera_n""#),
                      "must check for the session before attaching")
        XCTAssertTrue(cmd.contains("exec tmux -CC if-shell -F -t 'tessera-deadbeef:'"),
                      "happy path attach must use exec so the shell exits with tmux")
    }

    func test_command_enablesMouseBeforeAttachingNewOrExistingSession() {
        for preservesGeometry in [false, true] {
            let command = AutoTmuxScript.command(
                sessionName: "tessera-deadbeef",
                preserveExistingGeometry: preservesGeometry
            )
            let mouse = command.range(of: #"tmux set-option -t "$tessera_n" mouse on"#)
            let attach = command.range(of: "exec tmux -CC")
            XCTAssertNotNil(mouse)
            XCTAssertNotNil(attach)
            if let mouse, let attach {
                XCTAssertLessThan(mouse.upperBound, attach.lowerBound)
            }
            XCTAssertFalse(command.contains("set-option -g"))
        }
    }

    func test_command_createsMissingSessionWithAPlainDetachedClient() {
        // The create step must NOT be a control-mode client: `tmux -CC new`
        // has to start the server and speak control mode on the same
        // client, and a server that fails to start leaves the app waiting
        // on a DCS prologue that never arrives. A plain `new-session -d`
        // surfaces that failure as ordinary shell output instead.
        let cmd = AutoTmuxScript.command(sessionName: "tessera-12345678")
        XCTAssertTrue(cmd.contains(#"tmux new-session -d -s "$tessera_n""#),
                      "missing sessions must be created with a plain detached client")
        XCTAssertFalse(cmd.contains("tmux -CC new"),
                      "control mode must only ever attach to an already-running server")
        XCTAssertTrue(cmd.contains("exec tmux -CC if-shell -F -t 'tessera-12345678:'"),
                      "both branches converge on the same control-mode attach")
    }

    func test_command_reportsStartFailureWhenTheSessionCannotBeCreated() {
        let cmd = AutoTmuxScript.command(sessionName: "tessera-12345678")
        XCTAssertFalse(
            cmd.contains(AutoTmuxScript.startFailedSentinel),
            "the literal marker must not appear — the PTY echo would false-positive it"
        )
        XCTAssertTrue(
            cmd.contains("\\137\\137TESSERA_TMUX_START_FAILED\\137\\137"),
            "a failed create must print the escaped start-failure marker"
        )
    }

    func test_command_geometryNeutralClientIgnoresSizeOnlyForExistingSession() {
        let cmd = AutoTmuxScript.command(
            sessionName: "tessera-12345678",
            preserveExistingGeometry: true
        )
        XCTAssertTrue(
            cmd.contains(AutoTmuxCommands.singleQuoted("attach -f ignore-size -t 'tessera-12345678'"))
        )
        XCTAssertTrue(cmd.contains("tmux -V 2>/dev/null"))
        XCTAssertTrue(cmd.contains(AutoTmuxCommands.singleQuoted("attach -t 'tessera-12345678'")))
        XCTAssertTrue(
            cmd.contains(#"tmux new-session -d -s "$tessera_n""#)
        )
        XCTAssertFalse(
            cmd.contains("new-session -d -f ignore-size")
        )
    }

    // MARK: - failure scanning

    func test_command_reportsNestingInsteadOfAttachingFromInsideTmux() {
        // A host whose dotfiles `exec tmux` runs this one-liner inside a
        // pane. Attaching in control mode from there is refused by tmux,
        // and `exec`ing that refusal takes the login shell — and the
        // connection — down with it.
        let cmd = AutoTmuxScript.command(sessionName: "tessera-12345678")
        XCTAssertTrue(cmd.contains("if [ -n \"$TMUX\" ]; then"),
                      "the script must check for an inherited tmux client first")
        XCTAssertTrue(
            cmd.contains("\\137\\137TESSERA_TMUX_NESTED\\137\\137"),
            "being inside tmux must report the escaped nested marker"
        )
        XCTAssertFalse(
            cmd.contains(AutoTmuxScript.nestedSentinel),
            "the literal marker must not appear — the PTY echo would false-positive it"
        )
    }

    func test_scanner_distinguishesUnavailableFromStartFailure() {
        var scanner = AutoTmuxSentinelScanner()
        XCTAssertEqual(
            scanner.feedForFailure(Array("noise\n".utf8)),
            nil
        )
        XCTAssertEqual(
            scanner.feedForFailure(Array(AutoTmuxScript.startFailedSentinel.utf8)),
            .startFailed
        )

        var second = AutoTmuxSentinelScanner()
        XCTAssertEqual(
            second.feedForFailure(Array(AutoTmuxScript.unavailableSentinel.utf8)),
            .unavailable
        )
    }

    func test_scanner_detectsStartFailureAcrossChunkBoundary() {
        var scanner = AutoTmuxSentinelScanner()
        let bytes = Array(AutoTmuxScript.startFailedSentinel.utf8)
        let split = bytes.count / 2
        XCTAssertNil(scanner.feedForFailure(Array(bytes[..<split])))
        XCTAssertEqual(
            scanner.feedForFailure(Array(bytes[split...])),
            .startFailed
        )
    }

    func test_geometryPreservingClientCommand_requiresTmuxThreeTwo() {
        let cmd = AutoTmuxScript.geometryPreservingClientCommand(
            tmuxCommand: "tmux -u attach-session",
            arguments: "-t target"
        )

        XCTAssertTrue(cmd.contains("[ \"$tessera_tmux_major\" -gt 3 ]"))
        XCTAssertTrue(cmd.contains("[ \"$tessera_tmux_major\" -eq 3 ]"))
        XCTAssertTrue(cmd.contains("[ \"$tessera_tmux_minor\" -ge 2 ]"))
        XCTAssertTrue(cmd.contains("exec tmux -u attach-session -f ignore-size -t target"))
        XCTAssertTrue(cmd.contains("else exec tmux -u attach-session -t target"))
    }

    func test_command_emitsSentinelViaOctalEscapesNotLiterals() {
        // The interpreted printf output is what matches the scanner —
        // the source command must NOT contain the literal sentinel
        // string, otherwise the PTY echoes the command back to us
        // and the scanner false-positives the banner before the shell
        // even runs the if-then-else.
        let cmd = AutoTmuxScript.command(sessionName: "tessera-00000000")
        XCTAssertFalse(
            cmd.contains(AutoTmuxScript.unavailableSentinel),
            "command must NOT contain the literal sentinel string — that would false-positive when the PTY echoes the command back"
        )
        // The escaped form must be present so that the printf produces
        // the sentinel bytes when actually executed.
        XCTAssertTrue(
            cmd.contains("\\137\\137TESSERA_NO_TMUX\\137\\137"),
            "the no-tmux branch must use \\137 octal escapes (which printf interprets as `_`) so the source command doesn't contain the needle"
        )
    }

    func test_command_exportsCOLORTERMBeforeClear() {
        // COLORTERM=truecolor tells CLI tools (bat, delta, Claude Code)
        // to use 24-bit colour. Exported before `clear` so the
        // environment is inherited by tmux and all child panes.
        let cmd = AutoTmuxScript.command(sessionName: "tessera-feedface")
        XCTAssertTrue(cmd.hasPrefix("export COLORTERM=truecolor; clear; "),
                      "command must export COLORTERM then clear before tmux handoff")
    }

    func test_command_endsWithNewline() {
        // The shell needs an Enter to actually run the line — caller
        // would otherwise have to remember to append \n separately.
        let cmd = AutoTmuxScript.command(sessionName: "tessera-cafebabe")
        XCTAssertTrue(cmd.hasSuffix("\n"),
                      "command must end with a newline so the shell executes it")
    }

    func test_command_usesPosixCompatibleShellSyntax() {
        // No bash-isms — should work in /bin/sh, dash, ash, busybox sh,
        // zsh, bash. The script uses only `if/then/else/fi`,
        // `command -v`, `printf`, `exec`, `tmux`. Sanity-check via
        // explicit substring presence rather than execution.
        let cmd = AutoTmuxScript.command(sessionName: "x")
        XCTAssertTrue(cmd.contains("command -v tmux"),
                      "use POSIX-portable `command -v` instead of bash-only `which`")
        XCTAssertTrue(cmd.contains("if "),
                      "use POSIX if/then/else/fi structure")
        XCTAssertTrue(cmd.contains("fi"),
                      "the if blocks must be properly terminated")
    }

    func test_agentSocketSetupOnlyWhenRequestedAndBeforeCreate() {
        let plain = AutoTmuxScript.command(sessionName: "tessera-test")
        XCTAssertFalse(plain.contains("tessera_agent_result="))
        let enabled = AutoTmuxScript.command(sessionName: "tessera-test", agentForwarding: true)
        XCTAssertLessThan(enabled.range(of: "tessera_agent_result=")!.lowerBound,
                          enabled.range(of: "tmux new-session -d")!.lowerBound)
        // set-option resolves a pane target: only `=name:` is an exact session.
        XCTAssertTrue(enabled.contains(#"tmux set-option -t "=$tessera_n:" mouse on"#))
        XCTAssertTrue(enabled.contains(#"tmux has-session -t "=$tessera_n""#))
        XCTAssertTrue(enabled.contains("exec tmux -CC attach -t '=tessera-test'"))
    }

    func testNegotiatedSocketSurvivesStartupAndRefusalClearsHostAgent() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let tmux = home.appendingPathComponent("tmux")
        try "#!/bin/sh\ncase $1 in -V) echo 'tmux 3.4';; -CC) echo SOCK=\"$SSH_AUTH_SOCK\";; esac\n"
            .write(to: tmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmux.path)
        let cases: [(Bool?, String)] = [(true, "/original"), (false, ""), (nil, "/startup")]
        for (accepted, expected) in cases {
            let command = AutoTmuxScript.command(sessionName: "work", agentForwarding: accepted,
                prologue: "export SSH_AUTH_SOCK=/startup\n")
            if accepted == false {
                XCTAssertTrue(command.contains(#"tmux has-session -t "=$tessera_n""#))
                XCTAssertTrue(command.contains(#"tmux set-option -t "=$tessera_n:" mouse on"#))
            }
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = ["HOME": home.path, "PATH": home.path + ":/usr/bin:/bin",
                                   "SSH_AUTH_SOCK": "/original", "TERM": "xterm"]
            process.standardOutput = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(text.hasSuffix("SOCK=\(expected)\n"), text)
            XCTAssertEqual(SSHAgentSocket.diagnostic(in: text), accepted == true ? "source" : nil)
        }
    }

    func testForwardingOffStillFitsOneWriteAtFormerSingleWriteNameLimit() {
        let command = AutoTmuxScript.command(sessionName: String(repeating: "x", count: 148))
        XCTAssertFalse(TmuxLaunchUpload.isNeeded(for: command))
    }

    func testUnforwardedAttachPreservesPreparedSocketInNewPane() throws {
        let fm = FileManager.default
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        guard let tmux = paths.map({ $0 + "/tmux" }).first(where: fm.isExecutableFile(atPath:)) else {
            throw XCTSkip("requires a local tmux executable")
        }
        let home = URL(fileURLWithPath: "/tmp").appendingPathComponent("tessera-\(UUID())")
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        // -C accepts pipes. Both control modes use the same server attach code.
        let wrapper = home.appendingPathComponent("tmux")
        try #"""
        #!/bin/sh
        if [ "$1" = -CC ]; then shift; set -- -C "$@"; fi
        exec "$TEST_TMUX" -S "$HOME/s" -f /dev/null "$@"
        """#.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

        let clients: [(Bool?, String?)] = [(false, "/host-agent"), (nil, nil), (nil, "/host-agent")]
        for (accepted, clientSocket) in clients {
            for geometry in [false, true] {
                let launches = [
                    AutoTmuxScript.command(sessionName: "work", preserveExistingGeometry: geometry,
                                           agentForwarding: accepted),
                    AutoTmuxCommands.controlModeSessionCommand(sessionTarget: "work", preserveInitialGeometry: geometry,
                                                               restoreCapturedAgentSocket: accepted != nil)
                ]
                for launch in launches {
                    // nil starts with no server, false with an ordinary existing session.
                    for prepared: Bool? in [nil, false, true] {
                        let process = Process(), output = Pipe()
                        process.executableURL = URL(fileURLWithPath: "/bin/sh")
                        process.arguments = ["-ec", """
                            trap 'tmux kill-server 2>/dev/null || :' EXIT
                            \(prepared == nil ? "" : "tmux new-session -ds work && tmux set-environment -t work SSH_AUTH_SOCK /agent-A")
                            \(prepared == true ? "tmux set-option -t work @tessera_agent_socket 0abcdef0123456789abcdef012345678" : "")
                            (\(launch)
                            ) </dev/null
                            rm -f "$HOME/pane"
                            tmux new-window -d -t work: 'echo "${SSH_AUTH_SOCK-unset}" > "$HOME/pane"'
                            for i in 1 2 3 4 5 6 7 8 9 10; do
                                [ -s "$HOME/pane" ] && break
                                sleep 0.1
                            done
                            cat "$HOME/pane"
                            """]
                        process.environment = ["HOME": home.path, "PATH": home.path + ":/usr/bin:/bin",
                                               "TEST_TMUX": tmux, "TERM": "xterm", "SHELL": "/bin/sh"]
                        process.environment?["SSH_AUTH_SOCK"] = clientSocket
                        process.standardOutput = output
                        process.standardError = output
                        try process.run()
                        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                        process.waitUntilExit()
                        XCTAssertEqual(process.terminationStatus, 0, text)
                        XCTAssertTrue(text.contains("%session-changed $0 work"), text)
                        let expected = prepared == true ? "/agent-A" : (accepted == false ? "unset" : clientSocket ?? "unset")
                        XCTAssertEqual(text.split(separator: "\n").last.map(String.init), expected, text)
                    }
                }
            }
        }
    }

    func test_command_boundsEveryCanonicalPTYLineAtMaximumNameLength() throws {
        let name = String(repeating: "x", count: TmuxSessionName.maximumUTF8Length)
        for forwarding in [false, true] {
            for geometry in [false, true] {
                let command = AutoTmuxScript.command(sessionName: name,
                    preserveExistingGeometry: geometry, agentForwarding: forwarding)
                for line in command.components(separatedBy: "\n") {
                    // Include Enter in the budget; measure bytes, not characters.
                    XCTAssertLessThan(line.utf8.count + 1, AutoTmuxCommands.maximumPTYLineBytes, line)
                }
                for shell in ["/bin/sh", "/bin/bash", "/bin/zsh"] where FileManager.default.isExecutableFile(atPath: shell) {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: shell)
                    process.arguments = ["-n", "-c", command]
                    try process.run()
                    process.waitUntilExit()
                    XCTAssertEqual(process.terminationStatus, 0, shell)
                }
            }
        }
    }

    func test_command_typedLaunchBoundsWithLargePrologue() {
        for name in ["tessera-xxxxxxxx", String(repeating: "x", count: TmuxSessionName.maximumUTF8Length)] {
            for forwarding in [false, true] {
                for geometry in [false, true] {
                    for prologue in ["", String(repeating: "export NOTE='🦊 quoted '\\''value!'\n", count: 200)] {
                        let command = prologue + AutoTmuxScript.command(sessionName: name,
                            preserveExistingGeometry: geometry, agentForwarding: forwarding)
                        let launch = TypedLaunchSequencer(text: command)
                        XCTAssertTrue(launch.chunks.allSatisfy { $0.count <= TypedLaunchSequencer.maximumChunkBytes })
                        if command.utf8.count <= TypedLaunchSequencer.maximumChunkBytes {
                            XCTAssertEqual(launch.chunks, [Array(command.utf8)])
                        } else {
                            XCTAssertGreaterThan(launch.chunks.count, 1)
                        }
                    }
                }
            }
        }
    }

    /// The launch is typed into an interactive login shell, where history
    /// expansion runs before parsing (`-n -c` above bypasses it). Drive the real
    /// script through a PTY into interactive shells with a fake tmux and
    /// require it to reach the attach.
    func test_command_reachesAttachThroughInteractiveShellHistoryExpansion() throws {
        let scriptTool = URL(fileURLWithPath: "/usr/bin/script")
        guard FileManager.default.isExecutableFile(atPath: scriptTool.path) else { throw XCTSkip("needs script(1)") }
        // A shell that exits before acknowledging a chunk closes script(1)'s
        // stdin. Report the write error with its transcript, not a SIGPIPE
        // that kills the whole test process.
        signal(SIGPIPE, SIG_IGN)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tmux = dir.appendingPathComponent("tmux")
        try Data("#!/bin/sh\ncase \"$1\" in -V) echo 'tmux 3.4' ;; -CC) echo TESSERA_FAKE_ATTACH; exit 0 ;; *) exit 0 ;; esac\n".utf8)
            .write(to: tmux)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmux.path)
        let shells: [(String, [String])] = [
            ("/bin/zsh", ["-f", "-i"]),
            ("/bin/bash", ["--norc", "--noprofile", "-i"]),
            ("/bin/sh", ["-i"]),
            ("/bin/dash", ["-i"]),
            ("/opt/homebrew/bin/bash", ["--norc", "--noprofile", "-i"]),
        ]
        // Tab, Escape, CR, Backspace and DEL would drive readline/ZLE or the
        // tty if typed literally; the padding forces the chunked path.
        let controlBytes = "a\tb\u{1B}c\rd\u{08}e\u{7F}f"
        let controlOut = dir.appendingPathComponent("control.out")
        let shortControlPrologue = "printf '%s' '\(controlBytes)' > \"$HOME/control.out\"\n"
        let controlPrologue = shortControlPrologue
            + String(repeating: ": " + String(repeating: "p", count: 98) + "\n", count: 11)
        var ran = 0
        for (shell, arguments) in shells where FileManager.default.isExecutableFile(atPath: shell) {
            for forwarding in [false, true] {
                for geometry in [false, true] {
                    for name in ["tessera-xxxxxxxx", String(repeating: "x", count: TmuxSessionName.maximumUTF8Length)] {
                    for prologue in ["", shortControlPrologue, controlPrologue] {
                        try? FileManager.default.removeItem(at: controlOut)
                        let command = prologue + AutoTmuxScript.command(sessionName: name,
                            preserveExistingGeometry: geometry, agentForwarding: forwarding)
                        // The app stages launches carrying a startup snippet.
                        let staged = !prologue.isEmpty
                        let process = Process()
                        process.executableURL = scriptTool
                        #if os(macOS)
                        process.arguments = ["-q", "/dev/null", shell] + arguments
                        #else
                        // util-linux script takes one command string, unlike Darwin.
                        process.arguments = ["-q", "-e", "-c", ([shell] + arguments).joined(separator: " "), "/dev/null"]
                        #endif
                        process.environment = ["PATH": "\(dir.path):/usr/bin:/bin", "HOME": dir.path,
                            "TERM": "xterm-256color", "COLUMNS": "120", "LINES": "40"]
                        let input = Pipe(), output = Pipe()
                        process.standardInput = input
                        process.standardOutput = output
                        process.standardError = output
                        try process.run()
                        let watchdog = DispatchWorkItem {
                            if process.isRunning { process.terminate() }
                            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                            }
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: watchdog)
                        let driver = InteractiveLaunchDriver()
                        let reader = DispatchGroup()
                        reader.enter()
                        DispatchQueue.global().async {
                            // Drain continuously while script/the shell run; never
                            // wait for EOF before acknowledging the next write.
                            driver.run(command: command, staged: staged, input: input.fileHandleForWriting,
                                       output: output.fileHandleForReading)
                            reader.leave()
                        }
                        process.waitUntilExit()
                        reader.wait()
                        watchdog.cancel()
                        try? input.fileHandleForWriting.close()
                        let text = String(decoding: driver.transcript, as: UTF8.self)
                        let label = "\(shell) forwarding=\(forwarding) geometry=\(geometry) nameBytes=\(name.utf8.count) prologueBytes=\(prologue.utf8.count): \(text.suffix(800))"
                        XCTAssertEqual(process.terminationStatus, 0, label)
                        XCTAssertNil(driver.failure, label)
                        XCTAssertTrue(driver.isComplete, label)
                        XCTAssertTrue(text.contains("TESSERA_FAKE_ATTACH"), label)
                        XCTAssertFalse(text.contains("event not found"), label)
                        if !prologue.isEmpty {
                            XCTAssertEqual(try? Data(contentsOf: controlOut), Data(controlBytes.utf8), label)
                        }
                        ran += 1
                    }
                    }
                }
            }
        }
        XCTAssertGreaterThan(ran, 0, "no interactive shell available")
    }

    // MARK: - defaultSessionName(forHostKey:)

    func test_defaultSessionName_isDeterministic() {
        // Same host key → same name on every call. Critical for the
        // "reinstall doesn't strand my server-side session" property.
        let a = AutoTmuxScript.defaultSessionName(forHostKey: "user@127.0.0.1:22")
        let b = AutoTmuxScript.defaultSessionName(forHostKey: "user@127.0.0.1:22")
        XCTAssertEqual(a, b)
    }

    func test_defaultSessionName_differsByHostKey() {
        let a = AutoTmuxScript.defaultSessionName(forHostKey: "user@127.0.0.1:22")
        let b = AutoTmuxScript.defaultSessionName(forHostKey: "user@192.168.1.10:22")
        XCTAssertNotEqual(a, b,
                          "different host keys should hash to different session names")
    }

    func test_defaultSessionName_format() {
        // tessera-[0-9a-f]{8} so it's safe to interpolate into a
        // shell `-t <name>` argument without escaping.
        let name = AutoTmuxScript.defaultSessionName(forHostKey: "alice@example.com:2222")
        XCTAssertTrue(name.hasPrefix("tessera-"))
        XCTAssertEqual(name.count, "tessera-".count + 8)
        let hex = String(name.dropFirst("tessera-".count))
        XCTAssertEqual(hex.count, 8)
        XCTAssertTrue(hex.allSatisfy { "0123456789abcdef".contains($0) },
                      "the hex suffix must be all lowercase hex digits")
    }

    // MARK: - sessionNameDigest(_:)

    func test_sessionNameDigest_isDeterministic() {
        // The whole point of the log field: the same session yields the same
        // token across log lines, across reconnects, and across two reports
        // from the same user. A non-deterministic token correlates nothing.
        XCTAssertEqual(
            AutoTmuxScript.sessionNameDigest("acme-prod-payments"),
            AutoTmuxScript.sessionNameDigest("acme-prod-payments")
        )
    }

    func test_sessionNameDigest_distinguishesSessionsOnOneHost() {
        XCTAssertNotEqual(
            AutoTmuxScript.sessionNameDigest("acme-prod-payments"),
            AutoTmuxScript.sessionNameDigest("acme-prod-billing")
        )
    }

    func test_sessionNameDigest_isEightLowercaseHexAndNotTheName() {
        let name = "acme-prod-payments"
        let digest = AutoTmuxScript.sessionNameDigest(name)
        XCTAssertEqual(digest.count, 8)
        XCTAssertTrue(digest.allSatisfy { "0123456789abcdef".contains($0) })
        // No dashes, so the sanitizer's full-UUID rule cannot match it, and no
        // fragment of the user's own label survives.
        XCTAssertFalse(digest.contains("-"))
        XCTAssertFalse(digest.contains("acme"))
        XCTAssertFalse(name.contains(digest))
    }

    func test_sessionNameDigest_sharesOneDerivationWithDefaultSessionName() {
        // `defaultSessionName` must keep using the same primitive: two
        // derivations would silently mint two tokens for one session.
        let key = "alice@example.com:2222"
        let name = AutoTmuxScript.defaultSessionName(forHostKey: key)
        XCTAssertEqual(name, "tessera-\(AutoTmuxScript.sessionNameDigest(key))")
    }

    func test_sessionNameDigest_ofAutoModeNameHidesTheHostKeyDigest() {
        // Auto-mode names are themselves `tessera-<8 hex of host key>`. Hashing
        // again keeps the host-key digest out of the log.
        let autoName = AutoTmuxScript.defaultSessionName(forHostKey: "user@10.0.0.5:22")
        let logged = AutoTmuxScript.sessionNameDigest(autoName)
        XCTAssertFalse(autoName.contains(logged))
    }

    // MARK: - chunkContainsSentinel(_:)

    func test_chunkContainsSentinel_findsExactMatch() {
        let chunk = Array(AutoTmuxScript.unavailableSentinel.utf8)
        XCTAssertTrue(AutoTmuxScript.chunkContainsSentinel(chunk))
    }

    func test_chunkContainsSentinel_findsMatchSurroundedByOtherBytes() {
        // Realistic case: clear escape sequences before, prompt redraw
        // bytes after.
        var chunk: [UInt8] = [0x1B, 0x5B, 0x48, 0x1B, 0x5B, 0x32, 0x4A] // ESC[H ESC[2J
        chunk.append(contentsOf: Array("__TESSERA_NO_TMUX__".utf8))
        chunk.append(contentsOf: Array("\n(base) user@host % ".utf8))
        XCTAssertTrue(AutoTmuxScript.chunkContainsSentinel(chunk))
    }

    func test_chunkContainsSentinel_returnsFalseForOrdinaryOutput() {
        let chunk = Array("hello shell\n(base) user@host % ls /tmp\nfoo bar baz\n".utf8)
        XCTAssertFalse(AutoTmuxScript.chunkContainsSentinel(chunk))
    }

    func test_chunkContainsSentinel_returnsFalseForChunkShorterThanNeedle() {
        let chunk = Array("__TES".utf8) // partial sentinel, too short
        XCTAssertFalse(AutoTmuxScript.chunkContainsSentinel(chunk))
    }

    func test_chunkContainsSentinel_doesNotFalsePositiveOnPartialMatch() {
        // Looks similar but isn't. Common almost-substrings shouldn't
        // trigger the banner.
        let chunk = Array("__TESSERA_NO_TMUX_OK__\n".utf8) // trailing _OK_
        XCTAssertFalse(
            AutoTmuxScript.chunkContainsSentinel(chunk),
            "the scanner shouldn't match a near-miss superstring"
        )
    }

    func test_chunkContainsSentinel_emptyChunkReturnsFalse() {
        XCTAssertFalse(AutoTmuxScript.chunkContainsSentinel([]))
    }

    // MARK: - AutoTmuxSentinelScanner

    func test_sentinelScannerFindsMatchAcrossChunkBoundary() {
        var scanner = AutoTmuxSentinelScanner()

        XCTAssertFalse(scanner.feed(Array("prefix __TESSERA".utf8)))
        XCTAssertTrue(scanner.feed(Array("_NO_TMUX__ suffix".utf8)))
    }

    func test_sentinelScannerResetDropsPartialMatch() {
        var scanner = AutoTmuxSentinelScanner()

        XCTAssertFalse(scanner.feed(Array("__TESSERA".utf8)))
        scanner.reset()

        XCTAssertFalse(scanner.feed(Array("_NO_TMUX__".utf8)))
    }
}

/// The reader queue alone owns the mutable transcript and sequencer. The test
/// reads the result only after its DispatchGroup has joined.
private final class InteractiveLaunchDriver: @unchecked Sendable {
    private(set) var transcript = Data()
    private(set) var isComplete = false
    private(set) var failure: String?

    func run(command: String, staged: Bool, input: FileHandle, output: FileHandle) {
        var launch = TypedLaunchSequencer(text: command, staged: staged)
        do {
            try input.write(contentsOf: Data(launch.first))
            // availableData returns whatever has arrived; read(upToCount:)
            // waits for the full count or EOF and would never see a marker.
            while case let bytes = output.availableData, !bytes.isEmpty {
                transcript.append(bytes)
                if let next = launch.feed(Array(bytes)) { try input.write(contentsOf: Data(next)) }
            }
        } catch {
            failure = String(describing: error)
        }
        isComplete = launch.isComplete
    }
}
