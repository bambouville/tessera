import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if os(macOS) || os(Linux)
/// How a command reaches its shell on a host.
enum HostCommandShape {
    /// As sshd starts a channel's command: the shell leads its group.
    case groupLeader
    /// As tcsh or fish runs it: a shell that leads the group forks the
    /// command's shell, then prints its status as `probe=<status>`.
    case forkedByLoginShell
}

/// Runs a command sent to a host the way sshd would, with a scripted `ps`,
/// for the tests of `AgentHostDeadline`'s users.
enum HostCommandLauncher {
    /// The host's `/bin/sh`: bash on macOS, dash on Debian and Ubuntu.
    static let shells = ["/bin/sh", "/bin/dash"].filter { FileManager.default.isExecutableFile(atPath: $0) }

    struct Run {
        let process: Process
        let output: URL
        let errors: URL
        var text: String { (try? String(contentsOf: output, encoding: .utf8)) ?? "" }
    }

    /// Runs `command` under `shell -c` with `psScript` as the only `ps`.
    /// Output goes to a file: a pipe would wait for a hung pipeline.
    static func launch(_ command: String, psScript: String, shape: HostCommandShape,
                       shell: String = "/bin/sh", in test: XCTestCase) throws -> Run {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"), "needs /usr/bin/perl to lead a group")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let ps = directory.appendingPathComponent("ps")
        try Data(psScript.utf8).write(to: ps)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ps.path)
        let output = directory.appendingPathComponent("output")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let errors = directory.appendingPathComponent("errors")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        let leadGroup = "setpgrp(0, 0) or die \"setpgrp: $!\"; exec @ARGV or die \"exec: $!\""
        switch shape {
        case .groupLeader:
            process.arguments = ["-e", leadGroup, shell, "-c", command]
        case .forkedByLoginShell:
            process.arguments = ["-e", leadGroup, "/bin/sh", "-c", "\"$1\" -c \"$2\"; echo \"probe=$?\"", "sh", shell, command]
        }
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": directory.path + ":/usr/bin:/bin"]) { _, new in new }
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
        return Run(process: process, output: output, errors: errors)
    }

    /// Waits up to `seconds` for `run` to end. A command that outlives that
    /// is killed with its group (a broken deadline would otherwise hold the
    /// test until the hung `ps` ends, hours later), and the wait fails.
    static func wait(for run: Run, seconds: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while run.process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        guard run.process.isRunning else { return true }
        signalGroup(run.process.processIdentifier)
        run.process.waitUntilExit()
        return false
    }

    private static func signalGroup(_ leader: Int32) {
        #if canImport(Darwin)
        _ = Darwin.kill(-leader, SIGKILL)
        #elseif canImport(Glibc)
        _ = Glibc.kill(-leader, SIGKILL)
        #endif
    }

    /// A `ps` that never answers: it becomes `hung`, a `sleep` with a long,
    /// unique duration that `isRunning` and `kill` can name.
    static func hungPS() -> (script: String, hung: String) {
        let hung = "sleep \(Int.random(in: 10_000..<90_000))"
        return ("#!/bin/sh\nexec \(hung)\n", hung)
    }

    /// Whether a process whose arguments are exactly `arguments` still runs
    /// after up to 2 s.
    static func isRunning(_ arguments: String) throws -> Bool {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/pgrep"), "needs /usr/bin/pgrep")
        for _ in 0..<40 {
            let pgrep = Process()
            pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            pgrep.arguments = ["-f", "^\(arguments)$"]
            pgrep.standardOutput = FileHandle.nullDevice
            try pgrep.run(); pgrep.waitUntilExit()
            if pgrep.terminationStatus != 0 { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }

    /// Whether a process other than this test still has `file` open: what
    /// sshd would count as the channel when the file is its output.
    static func holdsOpen(_ file: URL) throws -> Bool {
        let lsof = ["/usr/sbin/lsof", "/usr/bin/lsof"].first { FileManager.default.isExecutableFile(atPath: $0) }
        try XCTSkipUnless(lsof != nil, "needs lsof")
        let process = Process()
        let holders = Pipe()
        process.executableURL = URL(fileURLWithPath: lsof!)
        process.arguments = ["-t", file.path]
        process.standardOutput = holders
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: holders.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let own = Int(ProcessInfo.processInfo.processIdentifier)
        return text.split(whereSeparator: \.isNewline).contains { Int($0) != own }
    }

    static func kill(_ arguments: String) {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-f", "^\(arguments)$"]
        if (try? pkill.run()) != nil { pkill.waitUntilExit() }
    }
}
#endif
