import Foundation
import XCTest
import TmuxControlCore

final class SSHAgentSocketTests: XCTestCase {
    func testRoutingMatrixAndQuotedTargets() {
        for forwarding in [false, true] {
            for tmux in [false, true] {
                for mosh in [false, true] {
                    XCTAssertEqual(SSHAgentSocket.enabled(forwarding: forwarding, tmux: tmux, mosh: mosh),
                                   forwarding && tmux && !mosh)
                }
            }
        }
        let command = SSHAgentSocket.prefix(sessionTarget: "work's pane")
        XCTAssertTrue(command.contains("'work'\\''s pane'"))
        XCTAssertFalse(command.contains("set-environment -g"))
        XCTAssertFalse(command.contains(SSHAgentSocket.diagnosticPrefix))
    }

    func testNewSessionEnvironmentIsQuotedAndVersionGated() {
        let command = SSHAgentSocket.preparation
        XCTAssertTrue(command.contains(#"set -- "$@" -e "SSH_AUTH_SOCK=$link""#))
        XCTAssertTrue(command.contains(#"SSH_AUTH_SOCK= tmux "$@""#))
        XCTAssertEqual(SSHAgentSocket.sessionName("work.dev"), "work_dev")
    }

    func testDiagnosticChunkBoundariesAndEcho() {
        let marker = SSHAgentSocket.diagnosticPrefix + "ready__"
        for boundary in 0...marker.utf8.count {
            var scanner = SSHAgentSocketDiagnosticScanner()
            let bytes = Array(marker.utf8)
            let first = scanner.feed(Array(bytes.prefix(boundary)))
            let second = scanner.feed(Array(bytes.dropFirst(boundary)))
            XCTAssertEqual(first ?? second, "ready")
            XCTAssertNil(scanner.feed(bytes))
        }
        XCTAssertNil(SSHAgentSocket.diagnostic(in: SSHAgentSocket.prefix(sessionTarget: "tessera")))
        XCTAssertNil(SSHAgentSocket.diagnostic(in: "__TESSERA_AGENT_SOCKET_arbitrary__"))
    }

    /// Real local filesystem, mock tmux, no remote connection. Tests execute
    /// the same POSIX sh text delivered to Linux and macOS hosts.
    func testShellSafetyAndReconnect() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ts-\(UUID().uuidString.prefix(12))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home with ' quote")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("tmux-log")
        let mock = bin.appendingPathComponent("tmux")
        try #"""
        #!/bin/sh
        case "$1" in
        -V) echo "tmux ${TEST_TMUX_VERSION:-3.4}" ;;
        display-message)
            if [ "$5" = '#{default-command}' ]; then
                echo 'printf %s "$SSH_AUTH_SOCK" > "$TEST_LOG.legacy"'; exit
            fi
            [ "$TEST_NO_SESSION" != 1 ] || exit 1
            case "$4" in
                '=personal:') echo '$8:personal' ;;
                '=renamed:') echo '$7:renamed' ;;
                '=tessera-test:') if [ "$TEST_REUSED_NAME" = 1 ]; then echo '$11:tessera-test'; else echo '$7:tessera-test'; fi ;;
                '=legacy_only:') exit 1 ;;
                '=fresh:') [ -f "$TEST_LOG.fresh" ] && echo '$9:fresh' ;;
                *) echo '$7:tessera-test' ;;
            esac ;;
        new-session)
            # Model the first pane's environment and the session-local option.
            [ -z "$SSH_AUTH_SOCK" ] || exit 1
            if [ "$4" = legacy_only ]; then
                SHELL=/bin/sh TMUX_PANE=%10 "$8" "$9" "${10}" "${11}" "${12}" "${13}" || exit 1
                echo '$10'; exit
            fi
            [ "$4" = fresh ] && [ "$8" = -e ] || exit 1
            printf %s "${9#SSH_AUTH_SOCK=}" > "$TEST_LOG.fresh"
            for arg do
                if [ "$last" = @tessera_agent_socket ]; then key=$arg; break; fi
                last=$arg
            done
            printf %s "$key" > "$TEST_LOG.\$9"
            echo '$9' ;;
        show-options) printf %s "$TEST_UPDATE_ENV" ;;
        set-option)
            key="$TEST_LOG.${4%:}"
            [ -f "$key" ] || printf %s "$6" > "$key"
            cat "$key" ;;
        *) echo "$*" >> "$TEST_LOG" ;;
        esac
        """#.write(to: mock, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mock.path)
        // A bound AF_UNIX socket inode remains a socket after the process exits.
        let temp = "/tmp/ssh-tessera-\(UUID())"
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let first = temp + "/agent.first", second = temp + "/agent.second"
        _ = try run("python3 -c " + AutoTmuxCommands.singleQuoted(
            "import socket; a=socket.socket(socket.AF_UNIX); a.bind(\(String(reflecting: first))); b=socket.socket(socket.AF_UNIX); b.bind(\(String(reflecting: second)))"), env: [:])
        let ssh = home.appendingPathComponent(".ssh")
        var env = ["HOME": home.path, "SSH_AUTH_SOCK": first, "TMPDIR": root.path,
                   "PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin", "TEST_LOG": log.path]
        let setup = SSHAgentSocket.prefix(sessionTarget: "tessera-test")
            + "printf 'SOCK=%s\\n' \"$SSH_AUTH_SOCK\""
        let ready = try run(setup, env: env)
        XCTAssertTrue(ready.contains("__TESSERA_AGENT_SOCKET_ready__"), ready)
        let link = try XCTUnwrap(ready.components(separatedBy: "SOCK=").last).trimmingCharacters(in: .newlines)
        XCTAssertTrue(link.hasPrefix(ssh.path + "/ta-"))
        env["SSH_AUTH_SOCK"] = second
        let personal = try run(SSHAgentSocket.prefix(sessionTarget: "personal") + "printf %s \"$SSH_AUTH_SOCK\"", env: env)
        let personalLink = try XCTUnwrap(personal.split(separator: "\n").last.map(String.init))
        XCTAssertNotEqual(link, personalLink)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: personalLink), second)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), first)
        let renamed = try run(SSHAgentSocket.prefix(sessionTarget: "renamed") + "printf %s \"$SSH_AUTH_SOCK\"", env: env)
        XCTAssertTrue(renamed.hasSuffix(link), renamed)
        env["TEST_REUSED_NAME"] = "1"
        env["SSH_AUTH_SOCK"] = first
        let reused = try run(SSHAgentSocket.prefix(sessionTarget: "tessera-test") + "printf %s \"$SSH_AUTH_SOCK\"", env: env)
        let reusedLink = try XCTUnwrap(reused.split(separator: "\n").last.map(String.init))
        XCTAssertNotEqual(reusedLink, link)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: reusedLink), first)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), second)
        env["TEST_REUSED_NAME"] = nil
        env["SSH_AUTH_SOCK"] = first
        let fresh = try run(SSHAgentSocket.prefix(sessionTarget: "fresh") + "printf %s \"$SSH_AUTH_SOCK\"", env: env)
        let firstPane = try String(contentsOfFile: log.path + ".fresh")
        XCTAssertTrue(fresh.hasSuffix(firstPane), fresh)
        XCTAssertNotEqual(firstPane, link)
        XCTAssertNotEqual(firstPane, personalLink)
        env["SSH_AUTH_SOCK"] = second
        let reconnect = try run(SSHAgentSocket.prefix(sessionTarget: "fresh") + "printf %s \"$SSH_AUTH_SOCK\"", env: env)
        XCTAssertTrue(reconnect.hasSuffix(firstPane), reconnect)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: firstPane), second)
        env["TEST_TMUX_VERSION"] = "3.1"
        env["TEST_UPDATE_ENV"] = "DISPLAY SSH_AUTH_SOCK"
        let legacy = try run(SSHAgentSocket.prefix(sessionTarget: "legacy.only") + "printf %s \"$SSH_AUTH_SOCK\"", env: env)
        let legacyPane = try String(contentsOfFile: log.path + ".legacy")
        XCTAssertTrue(legacy.hasSuffix(legacyPane), legacy)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: legacyPane), second)
        env["TEST_TMUX_VERSION"] = nil
        let mode = try FileManager.default.attributesOfItem(atPath: ssh.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
        XCTAssertTrue(try String(contentsOf: log).contains("set-environment -t $7 SSH_AUTH_SOCK " + link))
        let managed = home.appendingPathComponent("managed-ssh")
        try FileManager.default.moveItem(at: ssh, to: managed)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: managed.path)
        try FileManager.default.createSymbolicLink(atPath: ssh.path, withDestinationPath: managed.path)
        env["SSH_AUTH_SOCK"] = second
        XCTAssertTrue(try run(setup, env: env).contains("__TESSERA_AGENT_SOCKET_ready__"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), second)
        // User rc, including a dangling link, must leave both env and link alone.
        try FileManager.default.createSymbolicLink(atPath: ssh.appendingPathComponent("rc").path, withDestinationPath: "missing")
        env["SSH_AUTH_SOCK"] = first
        let skipped = try run(setup, env: env)
        XCTAssertTrue(skipped.contains("__TESSERA_AGENT_SOCKET_rc__"))
        XCTAssertTrue(skipped.contains("SOCK=" + first))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), second)
        try FileManager.default.removeItem(at: ssh.appendingPathComponent("rc"))
        try FileManager.default.removeItem(atPath: link)
        try "owned".write(toFile: link, atomically: true, encoding: .utf8)
        XCTAssertTrue(try run(setup, env: env).contains("__TESSERA_AGENT_SOCKET_destination__"))
        XCTAssertEqual(try String(contentsOfFile: link), "owned")
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/custom/agent.sock")
        XCTAssertTrue(try run(setup, env: env).contains("__TESSERA_AGENT_SOCKET_target__"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), "/custom/agent.sock")
        try FileManager.default.removeItem(atPath: link)
        env["SSH_AUTH_SOCK"] = "/custom/agent.sock"
        XCTAssertTrue(try run(setup, env: env).contains("__TESSERA_AGENT_SOCKET_source__"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link))
        env["SSH_AUTH_SOCK"] = first
        let failLn = bin.appendingPathComponent("ln")
        try "#!/bin/sh\nexit 1\n".write(to: failLn, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failLn.path)
        let failed = try run(setup, env: env)
        XCTAssertTrue(failed.contains("__TESSERA_AGENT_SOCKET_failed__"))
        XCTAssertTrue(failed.contains("SOCK=" + first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link))
        env["TEST_TMUX_VERSION"] = "3.1"
        env["TEST_NO_SESSION"] = "1"
        env["TEST_UPDATE_ENV"] = "DISPLAY"
        XCTAssertTrue(try run(setup, env: env).contains("__TESSERA_AGENT_SOCKET_environment__"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link))
        // Linux /tmp, Darwin /private/tmp and a quoted TMPDIR all match;
        // nested paths and empty components do not. Shape check needs no socket.
        env["TMPDIR"] = root.path + "/"
        let shape = SSHAgentSocket.preparation.components(separatedBy: ";\nfail() {")[0]
        for (path, accepted) in [(first, true), ("/private/tmp/ssh-Ab/agent.1", true),
                                 (root.path + "/ssh-X/agent.2", true), (root.path + "//ssh-X/agent.2", true),
                                 ("/tmp/ssh-X/sub/ssh-Y/agent.2", false),
                                 ("/tmp/ssh-/agent.2", false), ("/tmp/ssh-X/agent.", false)] {
            XCTAssertEqual(try run(shape + "; if p " + AutoTmuxCommands.singleQuoted(path)
                + "; then printf yes; else printf no; fi", env: env), accepted ? "yes" : "no", path)
        }
    }

    func testMaximumSessionNameLaunchLinesAndShellSyntax() throws {
        let name = String(repeating: "x", count: TmuxSessionName.maximumUTF8Length)
        XCTAssertTrue(TmuxSessionName.isValid(name))
        XCTAssertFalse(TmuxSessionName.isValid(name + "x"))
        for forwarding in [false, true] {
            for geometry in [false, true] {
                let command = AutoTmuxCommands.controlModeSessionCommand(
                    sessionTarget: name, preserveInitialGeometry: geometry, agentForwarding: forwarding)
                for line in command.components(separatedBy: "\n") {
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

    func testForeignOwnedSSHDirectoryIsRefused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-owner-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A symlink lets an unprivileged test use an existing foreign-owned
        // directory without chown, sudo, or writing anything into that target.
        let own = try FileManager.default.attributesOfItem(atPath: root.path)[.ownerAccountID] as? NSNumber
        let foreign = try FileManager.default.attributesOfItem(atPath: "/")[.ownerAccountID] as? NSNumber
        try XCTSkipIf(own == foreign, "requires an unprivileged test runner")
        let ssh = root.appendingPathComponent(".ssh")
        try FileManager.default.createSymbolicLink(atPath: ssh.path, withDestinationPath: "/")
        let output = try run(SSHAgentSocket.prefix(sessionTarget: "tessera-test")
            + "printf 'SOCK=%s' \"$SSH_AUTH_SOCK\"", env: ["HOME": root.path, "SSH_AUTH_SOCK": "/unchanged"])
        XCTAssertTrue(output.contains("__TESSERA_AGENT_SOCKET_destination__"), output)
        XCTAssertTrue(output.contains("SOCK=/unchanged"), output)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: ssh.path), "/")
    }

    private func run(_ command: String, env: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, text)
        return text
    }
}
