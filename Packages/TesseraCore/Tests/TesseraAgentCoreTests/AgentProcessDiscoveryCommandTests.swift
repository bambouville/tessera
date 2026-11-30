import Foundation
import XCTest
@testable import TesseraAgentCore

#if os(macOS) || os(Linux)
/// Runs the real discovery program against a scripted `ps`, so the program
/// and the root-scoped parser are checked together.
final class AgentProcessDiscoveryCommandTests: XCTestCase {
    private typealias Installer = RemoteAgentLifecycleIntegrationInstaller

    /// A process whose name falls outside the executable alphabet (WSL's
    /// `Relay(n)`, a Node `process.title`) still parents the agent below it.
    func testAnUnnameableProcessKeepsItsDescendantsInTheTree() throws {
        let output = try discover(root: 42, rows: [
            "42 1 42 60 bash",
            "50 42 50 60 Relay(50)",
            "60 50 60 60 codex",
            "61 60 60 60 node",
            "99 1 99 99 codex",
        ])
        let result = try parse(output, root: 42)
        XCTAssertEqual(result.processes.map(\.processID), [42, 50, 60, 61])
        XCTAssertEqual(result.processes.map(\.executable), ["bash", "unnamed", "codex", "node"])
        XCTAssertEqual(result.foreground, .agent)
        XCTAssertEqual(result.foregroundLifecycleProviderProcessIDs, [60])
        XCTAssertTrue(output.contains(#""truncated":false"#), output)
    }

    /// A name is the whole `comm` field: its first word can name a shell or a
    /// provider that is not running.
    func testANameWithASpaceIsUnnamed() throws {
        let output = try discover(root: 42, rows: [
            "42 1 42 60 bash",
            "60 42 60 60 codex worker",
            "61 60 60 60 /opt/bash tools/codex",
        ])
        let result = try parse(output, root: 42)
        XCTAssertEqual(result.processes.map(\.executable), ["bash", "unnamed", "unnamed"])
        XCTAssertTrue(result.foregroundProviderProcessIDs.isEmpty)
        XCTAssertTrue(result.foregroundShellProcessIDs.isEmpty)
    }

    /// PIDs wrap, so children can sort before their parent. The cap must cut
    /// whole subtrees, never an ancestor of an emitted process.
    func testTheCapKeepsAClosedTreeAndReportsTruncation() throws {
        let output = try discover(root: 42, rows: (100...299).map { "\($0) 30000 \($0) 30000 sleep" } + [
            "42 1 42 30000 bash",
            "30000 42 30000 30000 codex",
        ])
        let result = try parse(output, root: 42)
        XCTAssertEqual(result.processes.count, 128)
        XCTAssertEqual(Array(result.processes.map(\.processID).prefix(3)), [42, 30000, 100])
        XCTAssertEqual(result.foregroundLifecycleProviderProcessIDs, [30000])
        XCTAssertTrue(output.contains(#""truncated":true"#), output)
    }

    /// The foreground job decides what the pane runs. Background siblings
    /// that fill the cap first must not hide the agent and leave a shell.
    func testTheForegroundJobIsKeptBeyondTheCap() throws {
        let output = try discover(root: 42, rows: [
            "42 1 42 50 bash",
            "50 42 50 50 sh",
            "51 50 50 50 codex",
        ] + (100...226).map { "\($0) 42 \($0) 50 sleep" })
        let result = try parse(output, root: 42)
        XCTAssertEqual(result.processes.count, 128)
        XCTAssertTrue(result.processes.map(\.processID).contains(51))
        XCTAssertEqual(result.foreground, .agent)
        XCTAssertEqual(result.foregroundLifecycleProviderProcessIDs, [51])
        XCTAssertTrue(output.contains(#""truncated":true"#), output)
    }

    /// tmux reports `bash` for any script bash runs. Arguments, read once for
    /// the foreground shells and judged on the host, make it the program it
    /// runs; a login shell at its prompt stays the shell. Only a fixed flag
    /// leaves the host. A pane busy with a script once warned "Agent
    /// integration inactive here" (2026-11-30).
    func testAShellRunningAScriptIsAProgramNotAPrompt() throws {
        let rows = ["42 1 42 50 -bash", "50 42 50 50 bash", "51 50 50 50 xcodebuild"]
        let output = try discover(root: 42, rows: rows, arguments: [
            42: "-bash",
            50: "/bin/bash ./scripts/private-name.sh -privateTokenABC --out=/Users/someone/secret",
        ])
        XCTAssertTrue(output.contains(#""pid":50,"ppid":42,"executable":"bash","foreground":true,"prompt":false}"#), output)
        for secret in ["private", "someone", "secret", "Token", "--out"] {
            XCTAssertFalse(output.contains(secret), "\(secret) left the host: \(output)")
        }
        XCTAssertEqual(output.components(separatedBy: #""prompt""#).count, 2, "only the foreground shell is read: \(output)")
        let script = try parse(output, root: 42)
        XCTAssertEqual(script.foreground, .other)
        XCTAssertTrue(script.foregroundShellProcessIDs.isEmpty)

        let command = try parse(try discover(root: 42, rows: [
            "42 1 42 50 -zsh", "50 42 50 50 make", "51 50 50 50 sh",
        ], arguments: [51: "/bin/sh -c cc -o out main.c"]), root: 42)
        XCTAssertEqual(command.foreground, .other)

        let prompt = try parse(try discover(root: 42, rows: ["42 1 42 42 bash"], arguments: [42: "-bash"]), root: 42)
        XCTAssertEqual(prompt.foreground, .shell)
        XCTAssertEqual(prompt.foregroundShellProcessIDs, [42])

        // Arguments that cannot be read leave the shell counted, as before.
        let unread = try parse(try discover(root: 42, rows: rows), root: 42)
        XCTAssertEqual(unread.foreground, .shell)
        XCTAssertEqual(unread.foregroundShellProcessIDs, [50])
    }

    /// OpenBSD's `ps -p` reads only the first PID of a list: every shell the
    /// batched read leaves out is read on its own. Here a script waits on a
    /// second script that reads the terminal.
    func testAShellABatchedReadMissesIsReadOnItsOwn() throws {
        let output = try discover(root: 42, rows: [
            "42 1 42 50 -bash", "50 42 50 50 bash", "51 50 50 50 bash",
        ], arguments: [50: "bash ./outer.sh", 51: "bash ./reader.sh"], firstOfListOnly: true)
        XCTAssertTrue(output.contains(#""pid":50,"ppid":42,"executable":"bash","foreground":true,"prompt":false}"#), output)
        XCTAssertTrue(output.contains(#""pid":51,"ppid":50,"executable":"bash","foreground":true,"prompt":false}"#), output)
        let result = try parse(output, root: 42)
        XCTAssertEqual(result.foreground, .other)
        XCTAssertTrue(result.foregroundShellProcessIDs.isEmpty)
    }

    /// The host's `atprompt` and Core's `isInteractiveShellInvocation` are
    /// one rule written twice (iOS judges the arguments its own snapshot
    /// reads). One discovery reads every case at once, as one batched `ps`.
    func testTheHostJudgesShellArgumentsAsCoreDoes() throws {
        let invocations = [
            "-bash", "bash -l", "bash -i", "bash --login", "bash -li", "bash -o vi", "bash +O extglob",
            "bash --rcfile /etc/x -i", "bash --init-file=/etc/x -l", "bash -s", "bash -s -- fixture", "bash -is x",
            "bash --", "bash -", "zsh -oautocd", "zsh --emulate sh -i", "/bin/zsh -l -i", "bash --noprofile --norc",
            "bash ./install.sh", "bash -c true", "bash -lc true", "bash -ic true", "bash -e ./x.sh", "bash -- ./x.sh",
            "bash - ./x.sh", "bash -o vi ./x.sh", "bash --rcfile /etc/x ./x.sh", "bash --norc ./x.sh",
            "bash --command true", "/bin/bash /tmp/script.sh --flag=/x", "zsh -c true", "-zsh",
            "bash -s -c true", "bash -is -c true", "zsh -s -c true", "bash -s x y", "bash -s -- ./x.sh",
        ]
        var rows = ["42 1 42 50 -bash"]
        var arguments: [Int: String] = [:]
        var expected: Set<Int> = []
        for (index, invocation) in invocations.enumerated() {
            let pid = 100 + index
            let words = invocation.split(separator: " ").map(String.init)
            let name = URL(fileURLWithPath: words[0]).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            rows.append("\(pid) 42 50 50 \(name)")
            arguments[pid] = invocation
            if AgentIntegrationForegroundClassifier.isInteractiveShellInvocation(arguments: Array(words.dropFirst())) {
                expected.insert(pid)
            }
        }
        let result = try parse(try discover(root: 42, rows: rows, arguments: arguments), root: 42)
        XCTAssertEqual(result.foregroundShellProcessIDs, expected.sorted(),
                       "host and Core disagree on: \(Set(result.foregroundShellProcessIDs).symmetricDifference(expected).sorted().map { invocations[$0 - 100] })")
        XCTAssertEqual(expected.count, 21, "the table's prompts")
    }

    /// A foreground job too large to describe whole fails the read.
    func testAForegroundJobOverTheCapFailsTheRead() throws {
        let output = try discover(root: 42, rows: [
            "42 1 42 30000 bash",
            "30000 42 30000 30000 make",
        ] + (100...299).map { "\($0) 30000 30000 30000 cc" }, status: 1)
        XCTAssertNil(Installer.parseProcessDiscovery(output, scope: try scope(42)), output)
    }

    /// One PID with two parents is two process generations; the program must
    /// not stitch a child of one under the other.
    func testAPIDListedTwiceFailsTheRead() throws {
        let output = try discover(root: 42, rows: [
            "42 1 42 60 bash",
            "50 42 50 60 sleep",
            "50 900 50 60 sh",
            "60 50 60 60 codex",
        ], status: 1)
        XCTAssertNil(Installer.parseProcessDiscovery(output, scope: try scope(42)), output)
    }

    /// A `ps` that hangs on a loaded host must not keep the discovery's sshd
    /// session past Android's timeout: at its deadline the program and its
    /// hung `ps` end (2026-11-24; see `AgentHostDeadline`).
    func testAHungPSEndsTheDiscoveryAtItsDeadline() throws {
        for shell in HostCommandLauncher.shells {
            let (ps, hung) = HostCommandLauncher.hungPS()
            addTeardownBlock { HostCommandLauncher.kill(hung) }
            let started = Date()
            let run = try HostCommandLauncher.launch(
                Installer.makeProcessDiscoveryCommand(scope: try scope(42), deadlineSeconds: 1),
                psScript: ps, shape: .groupLeader, shell: shell, in: self)
            XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
            XCTAssertEqual(run.process.terminationReason, .uncaughtSignal, shell)
            XCTAssertEqual(run.process.terminationStatus, SIGKILL, shell)
            XCTAssertLessThan(Date().timeIntervalSince(started), 3, "\(shell): the discovery outlived its deadline")
            XCTAssertFalse(try HostCommandLauncher.isRunning(hung), "\(shell): the hung ps outlived the discovery")
        }
    }

    /// Under the program's `set -eu`, a shell that leads no group (a login
    /// shell forked it) is still killed once the group kill fails.
    func testAHungPSUnderAForkingLoginShellStillEndsTheDiscovery() throws {
        for shell in HostCommandLauncher.shells {
            let (ps, hung) = HostCommandLauncher.hungPS()
            addTeardownBlock { HostCommandLauncher.kill(hung) }
            let started = Date()
            let run = try HostCommandLauncher.launch(
                Installer.makeProcessDiscoveryCommand(scope: try scope(42), deadlineSeconds: 1),
                psScript: ps, shape: .forkedByLoginShell, shell: shell, in: self)
            XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
            XCTAssertEqual(run.process.terminationReason, .exit, shell)
            XCTAssertEqual(run.process.terminationStatus, 0, shell)
            // The header is written before `ps` runs.
            XCTAssertEqual(run.text, "TESSERA_AGENT_PROCESS_DISCOVERY probe=\(128 + SIGKILL)\n", shell)
            XCTAssertLessThan(Date().timeIntervalSince(started), 3, "\(shell): the discovery outlived its deadline")
            // The hung `ps` lives on, but holds neither stream sshd counts.
            XCTAssertFalse(try HostCommandLauncher.holdsOpen(run.output), "\(shell): a process still holds the output")
            XCTAssertFalse(try HostCommandLauncher.holdsOpen(run.errors), "\(shell): a process still holds the error output")
            HostCommandLauncher.kill(hung)
        }
    }

    /// The argument read can hang after the inventory read answered. Under a
    /// forking login shell the deadline kills only the command's shell, and
    /// the `awk` stuck on that read lives on: the frame is captured before it
    /// is printed and the pipeline's errors go nowhere, so that `awk` holds
    /// neither output stream sshd counts as the channel.
    func testAHungArgumentReadEndsTheDiscoveryAndHoldsNoOutput() throws {
        for shell in HostCommandLauncher.shells {
            for shape in [HostCommandShape.groupLeader, .forkedByLoginShell] {
                let hung = "sleep \(Int.random(in: 10_000..<90_000))"
                addTeardownBlock { HostCommandLauncher.kill(hung) }
                let ps = "#!/bin/sh\ncase \" $* \" in *' args= '*) exec \(hung) ;; esac\nprintf '%s\\n' '42 1 42 42 bash'\n"
                let started = Date()
                let run = try HostCommandLauncher.launch(
                    Installer.makeProcessDiscoveryCommand(scope: try scope(42), deadlineSeconds: 1),
                    psScript: ps, shape: shape, shell: shell, in: self)
                XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
                XCTAssertLessThan(Date().timeIntervalSince(started), 3, "\(shell) \(shape): the discovery outlived its deadline")
                XCTAssertFalse(run.text.contains("processDiscovery"), "\(shell) \(shape): \(run.text)")
                XCTAssertFalse(try HostCommandLauncher.holdsOpen(run.output), "\(shell) \(shape): a process still holds the output")
                XCTAssertFalse(try HostCommandLauncher.holdsOpen(run.errors), "\(shell) \(shape): a process still holds the error output")
                HostCommandLauncher.kill(hung)
            }
        }
    }

    /// The watchdog stops on every exit, and the program's status stays its
    /// own: 0 for a read, 1 for one that fails, through `set -e` (a PID listed
    /// twice) or the program's own `exit 1` (no process carries the marker).
    func testADiscoveryLeavesNoWatchdogAndKeepsItsStatus() throws {
        let deadline = 1_000 + Int.random(in: 0..<8_000)
        addTeardownBlock { HostCommandLauncher.kill("sleep \(deadline)") }
        let read = ["42 1 42 60 bash", "60 42 60 60 codex"]
        let failed = ["42 1 42 60 bash", "50 42 50 60 sleep", "50 900 50 60 sh", "60 50 60 60 codex"]
        let unmarked = try XCTUnwrap(AgentIntegrationProcessDiscoveryScope(routeMarker: UUID().uuidString))
        for shell in HostCommandLauncher.shells {
            for (scope, rows, status) in [(try scope(42), read, Int32(0)), (try scope(42), failed, 1), (unmarked, read, 1)] {
                let run = try HostCommandLauncher.launch(
                    Installer.makeProcessDiscoveryCommand(scope: scope, deadlineSeconds: deadline),
                    psScript: "#!/bin/sh\ncat <<'ROWS'\n" + rows.joined(separator: "\n") + "\nROWS\n",
                    shape: .groupLeader, shell: shell, in: self)
                XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
                XCTAssertEqual(run.process.terminationReason, .exit, shell)
                XCTAssertEqual(run.process.terminationStatus, status, "\(shell) \(scope): \(run.text)")
                if status == 0 { XCTAssertNotNil(try? parse(run.text, root: 42), shell) }
            }
        }
        XCTAssertFalse(try HostCommandLauncher.isRunning("sleep \(deadline)"), "the watchdog's sleep \(deadline) outlived the discovery")
    }

    private func scope(_ root: Int) throws -> AgentIntegrationProcessDiscoveryScope {
        try XCTUnwrap(AgentIntegrationProcessDiscoveryScope(rootProcessID: root))
    }

    private func parse(_ output: String, root: Int) throws -> AgentIntegrationProcessDiscoveryResult {
        try XCTUnwrap(Installer.parseProcessDiscovery(output, scope: try scope(root)), output)
    }

    /// Rows are `pid ppid pgid tpgid comm`, as the program asks `ps` for them.
    /// `arguments` answers `ps -o pid= -o args= -p <pid,...>`; a PID not
    /// listed prints nothing, as when `ps` cannot read it.
    /// `firstOfListOnly` answers a list with its first PID, as OpenBSD does.
    private func discover(root: Int, rows: [String], arguments: [Int: String] = [:],
                          firstOfListOnly: Bool = false, status expectedStatus: Int32 = 0) throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ps = directory.appendingPathComponent("ps")
        let answers = arguments.map { "\($0.key)) printf '%s %s\\n' \($0.key) '\($0.value)' ;;" }.joined(separator: "\n")
        let argumentQuery = "case \" $* \" in *' args= '*) list=''; prev=''; "
            + "for word in \"$@\"; do [ \"$prev\" = -p ] && list=$word; prev=$word; done; "
            + (firstOfListOnly ? "list=${list%%,*}; " : "")
            + "for pid in $(printf '%s' \"$list\" | tr ',' ' '); do case \"$pid\" in\n\(answers)\n*) ;;\nesac; done; exit 0 ;; esac\n"
        try Data(("#!/bin/sh\n" + argumentQuery + "cat <<'ROWS'\n" + rows.joined(separator: "\n") + "\nROWS\n").utf8).write(to: ps)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ps.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Installer.makeProcessDiscoveryCommand(scope: try scope(root))]
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": directory.path + ":/usr/bin:/bin"]) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, expectedStatus)
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
