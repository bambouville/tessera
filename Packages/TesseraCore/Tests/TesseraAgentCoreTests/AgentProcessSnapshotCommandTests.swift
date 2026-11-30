import Foundation
import XCTest
@testable import TesseraAgentCore

#if os(macOS) || os(Linux)
final class AgentProcessSnapshotCommandTests: XCTestCase {
    func testBusyCodexIdentitySurvivesTheBoundedProcessInventory() throws {
        let output = try probe(expectedPID: 101)
        let rows = output.split(separator: "\n")
        XCTAssertLessThanOrEqual(rows.count, AgentProcessSnapshotCommand.outputLineLimit)
        XCTAssertLessThanOrEqual(output.utf8.count, AgentProcessSnapshotCommand.maximumExpectedOutputBytes)
        XCTAssertTrue(rows.contains { $0.hasPrefix("101 ") }, "Fresh input proof must retain the expected Codex process")
        XCTAssertFalse(rows.contains { $0.hasPrefix("9999 ") }, "Another route's Codex is never input authority")
    }

    func testExpectedPIDCannotPullAnotherRoutesAgentIntoTheInventory() throws {
        let output = try probe(expectedPID: 9999)
        XCTAssertFalse(output.split(separator: "\n").contains { $0.hasPrefix("9999 ") })
    }

    /// A raw SSH terminal's root is the connection's sshd, which parents every
    /// channel's command. A login shell such as tcsh forks the probe instead
    /// of becoming it, so the probe's parent is that shell (50 here), under
    /// which the terminal's agent never runs.
    func testRawSSHRootIsTheConnectionsSSHDThroughAForkingLoginShell() throws {
        // macOS lists sshd by the title it sets, as "sshd-session: user@ttys002".
        for sshd in ["sshd", "/usr/sbin/sshd", "sshd-session", "sshd-session: dev@ttys002", "sshd: dev@ttys002"] {
            let rows = ["40 1 Ss ? \(sshd) sshd", "50 40 Ss ? tcsh tcsh", "100 40 Ss pts/1 bash bash",
                        "101 100 Sl+ pts/1 codex codex", "9999 1 Sl+ pts/2 codex codex"]
            let output = try probe(rows: rows, rootPID: nil, expectedPID: 101).split(separator: "\n")
            XCTAssertTrue(output.contains { $0.hasPrefix("101 ") }, "\(sshd): \(output)")
            XCTAssertFalse(output.contains { $0.hasPrefix("9999 ") }, "\(sshd): \(output)")
        }
        // With no sshd above it, the probe's parent stays the root.
        let rows = ["50 1 Ss pts/3 tcsh tcsh", "60 50 S+ pts/3 codex codex", "101 1 Sl+ pts/1 codex codex"]
        let output = try probe(rows: rows, rootPID: nil, expectedPID: 101).split(separator: "\n")
        XCTAssertTrue(output.contains { $0.hasPrefix("60 ") }, "\(output)")
        XCTAssertFalse(output.contains { $0.hasPrefix("101 ") }, "\(output)")
    }

    /// 2026-11-24, iPad to a loaded Mac: a `ps` that hung outlived the app's
    /// timeout and kept its sshd session until the connection was full. At
    /// its deadline the probe's process group ends, so the hung `ps` and the
    /// rest of its pipeline end with the shell, wherever `ps` hangs.
    ///
    /// The deadline is 2 s, not 1: on a loaded machine a 1 s group kill can
    /// land while the shell is still forking the `ps` pipeline, and a child
    /// mid-fork can miss a group signal (seen on the build Mac). Production's
    /// deadline is 8 s, long after `ps` has started.
    func testAHungPSEndsTheProbeAndItsPipelineAtTheDeadline() throws {
        for shell in HostCommandLauncher.shells {
            for rootPID in [100, nil] as [Int?] {
                let label = "\(shell), root \(String(describing: rootPID))"
                let (ps, hung) = HostCommandLauncher.hungPS()
                addTeardownBlock { HostCommandLauncher.kill(hung) }
                let started = Date()
                let run = try HostCommandLauncher.launch(
                    AgentProcessSnapshotCommand.makeCommand(rootPID: rootPID, expectedPID: 101, deadlineSeconds: 2),
                    psScript: ps, shape: .groupLeader, shell: shell, in: self)
                XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
                XCTAssertEqual(run.process.terminationReason, .uncaughtSignal, label)
                XCTAssertEqual(run.process.terminationStatus, SIGKILL, label)
                XCTAssertLessThan(Date().timeIntervalSince(started), 4, "\(label): the shell outlived its deadline")
                XCTAssertFalse(try HostCommandLauncher.isRunning(hung), "\(label): the hung ps outlived the probe")
            }
        }
    }

    /// A login shell such as tcsh forks the probe instead of becoming it, so
    /// the probe's shell leads no group. The watchdog's group kill then names
    /// no group, and it kills the probe's shell alone: the login shell goes on
    /// and the session ends. Only the hung `ps` is left to finish.
    func testAHungPSUnderAForkingLoginShellStillEndsTheProbesShell() throws {
        for shell in HostCommandLauncher.shells {
            let (ps, hung) = HostCommandLauncher.hungPS()
            addTeardownBlock { HostCommandLauncher.kill(hung) }
            let started = Date()
            let run = try HostCommandLauncher.launch(
                AgentProcessSnapshotCommand.makeCommand(rootPID: 100, expectedPID: 101, deadlineSeconds: 2),
                psScript: ps, shape: .forkedByLoginShell, shell: shell, in: self)
            XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
            XCTAssertEqual(run.process.terminationReason, .exit, shell)
            XCTAssertEqual(run.process.terminationStatus, 0, "\(shell): the login shell was killed with the probe")
            XCTAssertEqual(run.text, "probe=\(128 + SIGKILL)\n", shell)
            XCTAssertLessThan(Date().timeIntervalSince(started), 4, "\(shell): the probe's shell outlived its deadline")
            HostCommandLauncher.kill(hung)
        }
    }

    /// On the normal path the watchdog stops, with its `sleep`, before the
    /// shell exits: no process is left behind and the probe exits 0. Several
    /// fast probes, so a stop that races the watchdog's start would show.
    func testASnapshotLeavesNoWatchdogBehind() throws {
        let deadline = 1_000 + Int.random(in: 0..<8_000)
        addTeardownBlock { HostCommandLauncher.kill("sleep \(deadline)") }
        for shell in HostCommandLauncher.shells {
            for _ in 0..<8 {
                let output = try probe(rows: ["100 1 Ss pts/1 bash bash", "101 100 Sl+ pts/1 codex codex"],
                                       expectedPID: 101, deadlineSeconds: deadline, shell: shell)
                XCTAssertTrue(output.split(separator: "\n").contains { $0.hasPrefix("101 ") }, shell)
            }
        }
        XCTAssertFalse(try HostCommandLauncher.isRunning("sleep \(deadline)"), "the watchdog's sleep \(deadline) outlived the probe")
    }

    /// `ps` answers from `rows` (pid ppid stat tty comm args); a process it
    /// does not list, which is the probe's own shell, is `sh` under 50.
    private func probe(
        rows: [String] = ["100 1 Ss pts/1 bash bash", "101 100 Sl+ pts/1 codex codex"]
            + (102...301).map { "\($0) 101 S+ pts/1 sleep sleep" }
            + ["9999 1 Sl+ pts/2 codex codex"],
        rootPID: Int? = 100,
        expectedPID: Int,
        deadlineSeconds: Int = AgentProcessSnapshotCommand.hostDeadlineSeconds,
        shell: String = "/bin/sh"
    ) throws -> String {
        let run = try HostCommandLauncher.launch(
            AgentProcessSnapshotCommand.makeCommand(rootPID: rootPID, expectedPID: expectedPID, deadlineSeconds: deadlineSeconds),
            psScript: Self.fakePS(rows: rows), shape: .groupLeader, shell: shell, in: self)
        XCTAssertTrue(HostCommandLauncher.wait(for: run), "the command outlived its deadline by far")
        XCTAssertEqual(run.process.terminationReason, .exit)
        XCTAssertEqual(run.process.terminationStatus, 0)
        return run.text
    }

    private static func fakePS(rows: [String]) -> String {
        """
            #!/bin/sh
            pid=''; field=''
            while [ $# -gt 0 ]; do
                case "$1" in -p) pid=$2; shift ;; -o) [ -n "$field" ] || field=$2; shift ;; esac
                shift
            done
            rows() { cat <<'ROWS'
            \(rows.joined(separator: "\n"))
            ROWS
            }
            [ -n "$pid" ] || { rows; exit 0; }
            rows | awk -v pid="$pid" -v field="$field" '
                $1 == pid { found = 1; if (field == "ppid=") print $2; else if (field == "comm=") print $5 }
                END { if (!found) print (field == "ppid=" ? "50" : "sh") }'

            """
    }
}
#endif
