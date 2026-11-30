import XCTest
import SwiftData
import LocalAuthentication
import TmuxControl
import TmuxControlCore
@testable import Tessera

#if DEBUG
/// The existing app endpoint and authorized fixture key; no server provisioning.
final class RealHostAgentForwardingIntegrationTests: XCTestCase {
    private static let markers = AgentLiveMarkers()

    override class func setUp() {
        super.setUp()
        markers.reset()
        XCTestObservationCenter.shared.addTestObserver(markers)
    }

    override class func tearDown() {
        XCTestObservationCenter.shared.removeTestObserver(markers)
        NSLog("TESSERA_AGENT_FWD_SUMMARY platform=ios markers=%@", markers.summary)
        super.tearDown()
    }

    @MainActor func test_liveAgentTmuxReconnect() async throws {
        try await withFixture { fixture in
            try await fixture.tmuxReconnect(skipRC: false)
            self.record("TESSERA_AGENT_FWD_TMUX_RECONNECT_OK")
        }
    }
    @MainActor func test_liveAgentTmuxRC() async throws {
        try await withFixture { fixture in
            try await fixture.tmuxReconnect(skipRC: true)
            self.record("TESSERA_AGENT_FWD_TMUX_RC_OK")
        }
    }

    @MainActor func test_liveAgentList() async throws { try await run("list") }
    @MainActor func test_liveAgentSignAndVerify() async throws { try await run("sign", prompts: 1, operation: "file") }
    @MainActor func test_liveAgentOnwardSSH() async throws { try await run("ssh", prompts: 1) }
    @MainActor func test_liveAgentGitOverSSH() async throws { try await run("git", prompts: 1) }
    @MainActor func test_liveAgentNotAllowed() async throws { try await run("not_allowed") }
    @MainActor func test_liveAgentForwardingOff() async throws { try await run("off", enabled: false) }
    @MainActor func test_liveAgentFifthConnection() async throws { try await run("fifth") }
    @MainActor func test_liveAgentHostileUInt32() async throws { try await run("hostile_uint32") }
    @MainActor func test_liveAgentHostileOverCap() async throws { try await run("hostile_over_cap") }
    @MainActor func test_liveAgentByteAtATime() async throws { try await run("hostile_split") }
    @MainActor func test_liveAgentIncompleteDeadline() async throws { try await run("hostile_incomplete") }
    @MainActor func test_liveAgentGarbageAfterRequest() async throws { try await run("hostile_garbage") }

    @MainActor func test_liveAgentDeclinedThenApproved() async throws {
        try await withFixture { fixture in
            fixture.approve = false
            _ = try await fixture.command("decline")
            try await fixture.assertUsable()
            fixture.approve = true
            _ = try await fixture.command("sign")
            fixture.assertPrompts(2, operation: "file")
            self.record("TESSERA_AGENT_FWD_DECLINED_OK")
        }
    }

    @MainActor func test_liveAgentHostRevocation() async throws { try await revoke(host: true) }
    @MainActor func test_liveAgentKeyRevocation() async throws { try await revoke(host: false) }

    @MainActor private func revoke(host: Bool) async throws {
        try await withFixture { fixture in
            fixture.holdPrompt = true
            let signing = Task { @MainActor in try await fixture.command("pending") }
            do {
                try await fixture.wait("pending approval", seconds: 15) { fixture.promptShowing }
                if host {
                    try HostAgentForwardingSettings.setEnabled(false, for: fixture.host.id, in: fixture.context)
                } else { fixture.key.agentForwarding = false }
                try fixture.context.save()
                SSHAuthenticationPolicyStore.shared.refreshCurrentPolicies()
                try await fixture.wait("dismissed approval", seconds: 5) { !fixture.promptShowing }
                _ = try await signing.value
                _ = try await fixture.command("revoked")
                try await fixture.assertUsable()
                fixture.assertPrompts(1, operation: "file")
                self.record("TESSERA_AGENT_FWD_\(host ? "HOST" : "KEY")_REVOKED_OK")
            } catch { signing.cancel(); throw error }
        }
    }

    @MainActor private func run(_ mode: String, enabled: Bool = true, prompts: Int = 0,
                                operation: String? = nil) async throws {
        try await withFixture(enabled: enabled) { fixture in
            let output = try await fixture.command(mode)
            if mode == "git", output.contains("TESSERA_AGENT_REMOTE_GIT_SKIP missing=git") {
                fixture.assertPrompts(0)
                self.record("TESSERA_AGENT_FWD_GIT_SKIP")
            } else {
                XCTAssertTrue(output.contains("TESSERA_AGENT_REMOTE_\(mode.uppercased())_OK"), output)
                fixture.assertPrompts(prompts, operation: operation ?? ((mode == "ssh" || mode == "git") ? fixture.config.user : nil))
                self.record("TESSERA_AGENT_FWD_\(mode.uppercased())_OK")
            }
            try await fixture.assertUsable()
        }
    }

    @MainActor private func withFixture(enabled: Bool = true,
                                        _ body: (AgentLiveFixture) async throws -> Void) async throws {
        guard ProcessInfo.processInfo.environment["TESSERA_REAL_HOST_AGENT_FORWARDING"] == "1" else {
            throw XCTSkip("agent forwarding live tests require TESSERA_REAL_HOST_AGENT_FORWARDING=1")
        }
        let fixture = try AgentLiveFixture(enabled: enabled)
        do {
            try await fixture.connect()
            try await body(fixture)
            try await fixture.close()
        } catch {
            do { try await fixture.close() } catch { XCTFail("agent fixture cleanup failed: \(error)") }
            throw error
        }
    }

    private func record(_ marker: String) {
        Self.markers.stage(marker, for: self)
    }
}

private final class AgentLiveMarkers: NSObject, XCTestObservation, @unchecked Sendable {
    private let lock = NSLock()
    private var values: Set<String> = []
    private var pending: [ObjectIdentifier: String] = [:]
    func reset() { lock.lock(); defer { lock.unlock() }; values.removeAll(); pending.removeAll() }
    func stage(_ value: String, for test: XCTestCase) {
        lock.lock(); defer { lock.unlock() }; pending[ObjectIdentifier(test)] = value
    }
    func testCaseDidFinish(_ testCase: XCTestCase) {
        lock.lock()
        let marker = pending.removeValue(forKey: ObjectIdentifier(testCase))
        let succeeded = testCase.testRun.map { $0.hasSucceeded && !$0.hasBeenSkipped } == true
        if succeeded, let marker { values.insert(marker) }
        lock.unlock()
        // XCTest has finished assertions, thrown errors and teardown by now.
        if succeeded, let marker { NSLog("%@", marker) }
    }
    var summary: String { lock.lock(); defer { lock.unlock() }; return values.sorted().joined(separator: ",") }
}

@MainActor private final class AgentLiveFixture {
    struct Config: Decodable {
        let stableHost: String
        let port: Int
        let user: String
        let agentPrivateKeyBase64: String
        let agentHelperBase64: String
    }
    enum Failure: Error { case missingConfig, timedOut(String), command(String) }
    let config: Config
    let container: ModelContainer
    let context: ModelContext
    let key: StoredKey
    let denied: StoredKey
    let host: Host
    var session: SSHSession
    let root = "/tmp/tessera-agent-live-\(ProcessInfo.processInfo.environment["TESSERA_REAL_HOST_RUN_SESSION_PREFIX"] ?? "ios-standalone")-\(UUID().uuidString.lowercased())"
    var approve = true
    var holdPrompt = false
    var promptShowing = false
    private var reasons: [String] = []
    private var output = ""
    private var lastSentLineBytes = 0
    private var pump: Task<Void, Never>?
    private var typedLaunchSequencer: TypedLaunchSequencer?
    private var installed = false
    private var closed = false
    private var tmuxName: String?
    private var socketKeyQuery: String {
        "tmux show-options -qv -t \(quote("=" + (tmuxName ?? "") + ":")) @tessera_agent_socket"
    }

    init(enabled: Bool) throws {
        guard let value = ProcessInfo.processInfo.environment["TESSERA_REAL_HOST_CONFIG_B64"],
              let data = Data(base64Encoded: value) else { throw Failure.missingConfig }
        config = try JSONDecoder().decode(Config.self, from: data)
        guard let privateKey = Data(base64Encoded: config.agentPrivateKeyBase64),
              !privateKey.isEmpty, let helper = Data(base64Encoded: config.agentHelperBase64), !helper.isEmpty else { throw Failure.missingConfig }
        container = try TesseraModelContainer.make(inMemory: true)
        context = ModelContext(container)
        key = try KeyStore.importKey(data: privateKey, passphrase: nil, name: "Live fixture allowed")
        let importedID = key.id
        var generatedID: UUID?
        var initialized = false
        defer {
            if !initialized {
                _ = try? KeyStore.deleteKey(forKeyID: importedID)
                if let generatedID { _ = try? KeyStore.deleteKey(forKeyID: generatedID) }
            }
        }
        denied = try KeyStore.generateEd25519(name: "Live fixture denied", context: context)
        generatedID = denied.id
        key.agentForwarding = true
        denied.agentForwarding = false
        let identity = Identity(name: "Live fixture", user: config.user, credentialMode: .key(key.id))
        let saved = PersistedHost(name: "Agent live fixture", address: config.stableHost, port: config.port,
            autoTmux: false, launchMode: .customCommand, launchCommand: "exec /bin/bash --noprofile --norc", identity: identity)
        saved.user = config.user
        context.insert(identity); context.insert(saved); context.insert(key); context.insert(denied)
        try HostAgentForwardingSettings.setEnabled(enabled, for: saved.id, in: context)
        try context.save()
        host = Host(id: saved.id, name: saved.name, address: saved.address, port: config.port,
            user: config.user, transport: .ssh, storedKeyID: key.id, autoTmux: false,
            launchMode: .customCommand, launchCommand: "exec /bin/bash --noprofile --norc")
        SSHAuthenticationPolicyStore.shared.resetForTesting()
        SSHAuthenticationPolicyStore.shared.configureCurrentPolicyProvider { [context] id, _ in
            guard let saved = try? context.fetch(FetchDescriptor<PersistedHost>(predicate: #Predicate { $0.id == id })).first,
                  case .key(let keyID)? = saved.identity?.credentialMode,
                  let key = try? context.fetch(FetchDescriptor<StoredKey>(predicate: #Predicate { $0.id == keyID })).first else { return nil }
            return SSHConnectionPolicyDraft(host: Host(from: saved), requireBiometric: false,
                isSecureEnclave: key.isSecureEnclave, keyAlgorithm: key.algorithm)
        }
        SSHAuthenticationPolicyStore.shared.registerPersistedHost(host.id)
        SSHAgentDeviceStore.shared.configure(context)
        session = SSHSession(host: host)
        session.setAgentSessionVisible(true)
        SSHAgentApprovalGate.liveTestEvaluator = { [weak self] reason in
            await self?.evaluate(reason) ?? .userCancelled
        }
        initialized = true
    }

    private func evaluate(_ reason: String) async -> BiometricAuthorizationResult {
        reasons.append(reason)
        promptShowing = true
        defer { promptShowing = false }
        if holdPrompt {
            do { try await Task.sleep(for: .seconds(55)) } catch { return .userCancelled }
        }
        guard !Task.isCancelled, approve else { return .userCancelled }
        return .authenticated(BiometricAuthorization(context: LAContext()))
    }

    func connect() async throws {
        try await connectTransport()
        // Each line is acknowledged before the next is sent. Only the
        // uploaded file contents are base64, never the enclosing command.
        installed = true
        _ = try await shell("umask 077; mkdir \(quote(root))", seconds: 5)
        try await upload(config.agentHelperBase64, to: root + "/helper.py")
        try await upload(Data((key.authorizedKeysLine + "\n").utf8).base64EncodedString(), to: root + "/allowed.pub")
        try await upload(Data((denied.authorizedKeysLine + "\n").utf8).base64EncodedString(), to: root + "/denied.pub")
        _ = try await shell("for tool in python3 timeout base64 ssh-add ssh-keygen ssh; do command -v \"$tool\" >/dev/null || { printf 'TESSERA_AGENT_FWD_PREREQUISITE_MISSING tool=%s\\n' \"$tool\"; exit 1; }; done", seconds: 5)
    }

    private func connectTransport() async throws {
        pump = Task { @MainActor [weak self, session] in
            for await bytes in session.outputStream {
                guard !Task.isCancelled, let self else { return }
                self.output += String(decoding: bytes, as: UTF8.self)
                if var launch = self.typedLaunchSequencer {
                    let next = launch.feed(bytes)
                    self.typedLaunchSequencer = launch.isComplete ? nil : launch
                    if let next { session.send(next) }
                }
            }
        }
        session.connect()
        try await wait("connect", seconds: 25) {
            self.session.pendingHostKeyVerification?.accept()
            return self.session.state == .connected
        }
        _ = try await shell("printf ready", seconds: 5)
    }

    /// Drive the production -CC launch, then address the original pane by ID
    /// over an auxiliary exec channel after retiring the forwarding connection.
    func tmuxReconnect(skipRC: Bool) async throws {
        let name = "tessera-agent-live-" + UUID().uuidString.lowercased()
        tmuxName = name
        if skipRC {
            _ = try await shell("(umask 077; set -C; printf '%s\\n' \(quote("# " + root)) > \"$HOME/.ssh/rc\")", seconds: 5)
        }
        try await launchTmux(name)
        _ = try await auxiliary("cp \(quote(root + "/source")) \(quote(root + "/initial-source"))")
        let oldPane = try await auxiliary("tmux list-panes -t \(quote("=" + name)) -F '#{pane_id}'").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(oldPane.hasPrefix("%"), oldPane)
        try await probePane(oldPane, skipRC: skipRC)
        typedLaunchSequencer = nil
        session.disconnect()
        pump?.cancel()
        session = SSHSession(host: host)
        session.setAgentSessionVisible(true)
        try await connectTransport()
        try await launchTmux(name)
        let resumedPane = try await auxiliary("tmux list-panes -t \(quote("=" + name)) -F '#{pane_id}'").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(resumedPane, oldPane)
        if !skipRC {
            let gone = "while [ -S \"$(cat \(quote(root + "/initial-source")))\" ]; do sleep 0.05; done; printf gone"
            let retired = try await auxiliary("timeout -k 2 10 sh -c \(quote(gone))")
            XCTAssertEqual(retired, "gone")
        }
        try await probePane(oldPane, skipRC: skipRC)
        if !skipRC {
            // A pane target needs `=name:`; a bare `=name` prints an empty line.
            let rawSession = try await auxiliary("tmux display-message -p -t \(quote("=" + name + ":")) '#{session_id}'")
            let rawWindow = try await auxiliary("tmux display-message -p -t \(quote(oldPane)) '#{window_id}'")
            let sessionID = try XCTUnwrap(SessionId(wireValue: rawSession.trimmingCharacters(in: .whitespacesAndNewlines)))
            let windowID = try XCTUnwrap(WindowId(wireValue: rawWindow.trimmingCharacters(in: .whitespacesAndNewlines)))
            let paneID = try XCTUnwrap(PaneId(wireValue: oldPane))
            let splitCommand = TmuxWindowCommands.splitPane(paneID, horizontal: true, sessionID: sessionID, windowID: windowID)
            let split = try await auxiliary("tmux " + splitCommand + " -d -P -F '#{pane_id}'")
            try await probePane(split.trimmingCharacters(in: .whitespacesAndNewlines), skipRC: false)
            let newCommand = TmuxWindowCommands.newWindowAtEnd(target: sessionID.description, detached: true, printFormat: "#{pane_id}")
            let window = try await auxiliary("tmux " + newCommand)
            try await probePane(window.trimmingCharacters(in: .whitespacesAndNewlines), skipRC: false)
        }
        assertPrompts(0) // ssh-add -l lists keys without a signature approval.
    }

    private func launchTmux(_ name: String) async throws {
        _ = try await shell("printf %s \"$SSH_AUTH_SOCK\" > \(quote(root + "/source"))", seconds: 5)
        output = ""
        let launch = TypedLaunchSequencer(text: AutoTmuxScript.command(sessionName: name, agentForwarding: session.ptyAgentForwardingAccepted))
        typedLaunchSequencer = launch.isComplete ? nil : launch
        defer { typedLaunchSequencer = nil }
        session.send(launch.first)
        try await wait("control-mode attach", seconds: 15 + Double(2 * (launch.chunks.count - 1))) {
            self.output.contains("%session-changed ")
        }
    }

    private func probePane(_ pane: String, skipRC: Bool) async throws {
        _ = try await auxiliary("rm -f \(quote(root + "/probe-status"))")
        let probe: String
        if skipRC {
            // The old shell must retain its original, per-connection path.
            probe = "printf %s \"$SSH_AUTH_SOCK\" > \(quote(root + "/pane-source")); printf 0 > \(quote(root + "/probe-status"))"
        } else {
            probe = "test \"$SSH_AUTH_SOCK\" = \"$HOME/.ssh/ta-$(\(socketKeyQuery))\" && ssh-add -l > \(quote(root + "/probe")) 2>&1; printf %s \"$?\" > \(quote(root + "/probe-status"))"
        }
        _ = try await auxiliary("tmux send-keys -t \(quote(pane)) -l \(quote(probe)); tmux send-keys -t \(quote(pane)) Enter")
        let waitProbe = "while [ ! -f \(quote(root + "/probe-status")) ]; do sleep 0.05; done; cat \(quote(root + "/probe-status"))"
        let status = try await auxiliary("timeout -k 2 10 sh -c \(quote(waitProbe))")
        XCTAssertEqual(status.trimmingCharacters(in: .whitespacesAndNewlines), "0")
        if skipRC {
            let source = try await auxiliary("cat \(quote(root + "/initial-source"))")
            let paneSource = try await auxiliary("cat \(quote(root + "/pane-source"))")
            XCTAssertEqual(paneSource, source)
            let option = try await auxiliary(socketKeyQuery)
            XCTAssertTrue(option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else {
            let listed = try await auxiliary("cat \(quote(root + "/probe"))")
            XCTAssertTrue(listed.contains(KeyStore.canonicalFingerprint(forAuthorizedKeysLine: key.authorizedKeysLine)), listed)
        }
    }

    private func auxiliary(_ command: String) async throws -> String {
        try await session.executeConnectedCommand(command)
    }

    private var cleanupCommand: String {
        var command = ""
        if let tmuxName {
            command += "key=$(\(socketKeyQuery)); link=\"$HOME/.ssh/ta-$key\"; "
                + "case \"$key\" in ''|*[!0-9a-f]*) ;; *) if [ \"${#key}\" = 32 ] && [ -L \"$link\" ] "
                + "&& grep -Fqx \"$(readlink \"$link\")\" \(quote(root + "/source")) \(quote(root + "/initial-source")) 2>/dev/null; then rm -f \"$link\"; fi ;; esac; "
            command += "tmux kill-session -t \(quote("=" + tmuxName)) 2>/dev/null; "
            command += "if [ \"$(cat \"$HOME/.ssh/rc\" 2>/dev/null)\" = \(quote("# " + root)) ]; then rm -f \"$HOME/.ssh/rc\"; fi; "
        }
        return command + "rm -rf -- \(quote(root))"
    }

    private func upload(_ base64: String, to destination: String) async throws {
        for command in try AgentLivePTYTransport.uploadCommands(base64: base64, destination: destination) {
            _ = try await shell(command, seconds: 5)
        }
    }

    func command(_ mode: String) async throws -> String {
        try await shell("python3 \(quote(root + "/helper.py")) \(quote(mode)) --root \(quote(root)) --user \(quote(config.user)) --port \(config.port) --fingerprint \(quote(KeyStore.canonicalFingerprint(forAuthorizedKeysLine: key.authorizedKeysLine)))", seconds: 90)
    }

    func shell(_ command: String, seconds: Int) async throws -> String {
        let token = "TESSERA_DONE_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let line = try AgentLivePTYTransport.line(command: command, seconds: seconds, token: token)
        output = ""
        lastSentLineBytes = line.utf8.count
        session.send(Array(line.utf8))
        try await wait("remote \(command.prefix(60))", seconds: Double(seconds + 5)) { AgentLivePTYTransport.exitStatus(in: self.output, token: token) != nil }
        guard AgentLivePTYTransport.exitStatus(in: output, token: token) == 0 else { throw Failure.command(output) }
        return output
    }

    func assertUsable() async throws {
        _ = try await shell("printf 'TESSERA_SESSION_%s\\n' USABLE", seconds: 5)
        XCTAssertEqual(session.state, .connected)
    }

    func assertPrompts(_ count: Int, operation: String? = nil) {
        XCTAssertEqual(reasons.count, count, reasons.joined(separator: " | "))
        for reason in reasons {
            XCTAssertTrue(reason.contains(host.name), reason)
            XCTAssertTrue(reason.contains("\(host.address):\(host.port)"), reason)
            XCTAssertTrue(reason.contains(key.name), reason)
            if let operation { XCTAssertTrue(reason.contains(operation), reason) }
        }
    }

    func wait(_ label: String, seconds: Double, _ predicate: () -> Bool) async throws {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if predicate() { return }
            if case .failed(let message) = session.state { throw Failure.command(message) }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure.timedOut(label + " sentLineBytes=\(lastSentLineBytes) continuationPrompt=\(AgentLivePTYTransport.continuationPrompt(output)): " + String(output.suffix(2000)))
    }

    func close() async throws {
        guard !closed else { return }
        defer {
            closed = true
            typedLaunchSequencer = nil
            SSHAgentApprovalGate.liveTestEvaluator = nil
            session.disconnect(); pump?.cancel()
            SSHAuthenticationPolicyStore.shared.resetForTesting()
            _ = try? KeyStore.deleteKey(forKeyID: key.id)
            _ = try? KeyStore.deleteKey(forKeyID: denied.id)
        }
        guard installed else { return }
        if tmuxName != nil {
            // The PTY runs `exec tmux -CC`: killing the session ends that shell
            // and the session closes its connection under a cleanup exec
            // channel (NIOSSHError.tcpShutdown). Leave it first, then clean up
            // over the fresh connection below.
            typedLaunchSequencer = nil
            pump?.cancel()
            session.disconnect()
        }
        if session.state == .connected {
            _ = try await session.executeConnectedCommand("timeout -k 2 10 sh -c \(quote(cleanupCommand))")
        } else {
            // A failed assertion must not leak its directory after a lost PTY.
            let cleanup = SSHSession(host: host)
            defer { cleanup.disconnect() }
            cleanup.connect()
            let until = Date().addingTimeInterval(25)
            while cleanup.state != .connected, Date() < until {
                cleanup.pendingHostKeyVerification?.accept()
                try await Task.sleep(for: .milliseconds(25))
            }
            guard cleanup.state == .connected else { throw Failure.timedOut("cleanup reconnect") }
            _ = try await cleanup.executeConnectedCommand("timeout -k 2 10 sh -c \(quote(cleanupCommand))")
        }
    }

    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
#endif

final class AgentLivePTYTransportTests: XCTestCase {
    func test64KiBUploadUsesBoundedLinesAndReassembles() throws {
        let payload = Data((0..<(64 * 1024)).map { UInt8($0 % 256) })
        let commands = try AgentLivePTYTransport.uploadCommands(base64: payload.base64EncodedString(),
            destination: "/tmp/tessera-agent-live-test/helper.py")
        var encoded = ""
        for (index, command) in commands.enumerated() {
            XCTAssertLessThanOrEqual(command.utf8.count, 512)
            let token = "TESSERA_DONE_0123456789_\(index)"
            let line = try AgentLivePTYTransport.line(command: command, seconds: 5, token: token)
            XCTAssertLessThanOrEqual(line.utf8.count, 1000)
            XCTAssertEqual(line.filter { $0 == "\n" }.count, 1)
            XCTAssertFalse(line.contains(token), "terminal echo must not acknowledge a chunk")
            if command.hasPrefix("printf %s '") {
                encoded += command.dropFirst("printf %s '".count).prefix { $0 != "'" }
            }
        }
        XCTAssertEqual(Data(base64Encoded: encoded), payload)
    }

    func testOversizeLinesAreRefusedAndContinuationPromptIsDiagnosed() throws {
        XCTAssertThrowsError(try AgentLivePTYTransport.line(command: String(repeating: "x", count: 1000), seconds: 5, token: "token"))
        XCTAssertTrue(AgentLivePTYTransport.continuationPrompt("echo\r\n\u{1b}[?2004h> "))
        XCTAssertFalse(AgentLivePTYTransport.continuationPrompt("echo\r\nfixture$ "))
        XCTAssertNil(AgentLivePTYTransport.exitStatus(in: "TESSERA_DONE_x=", token: "TESSERA_DONE_x"))
        XCTAssertNil(AgentLivePTYTransport.exitStatus(in: "TESSERA_DONE_x=0", token: "TESSERA_DONE_x"))
        XCTAssertNil(AgentLivePTYTransport.exitStatus(in: "TESSERA_DONE_x=0\r", token: "TESSERA_DONE_x"))
        XCTAssertEqual(AgentLivePTYTransport.exitStatus(in: "TESSERA_DONE_x=0\r\n", token: "TESSERA_DONE_x"), 0)
        XCTAssertEqual(AgentLivePTYTransport.exitStatus(in: "TESSERA_DONE_x=12\n", token: "TESSERA_DONE_x"), 12)
    }
}


#if DEBUG
final class AgentLiveMarkerTests: XCTestCase {
    private final class ProbeCase: XCTestCase {
        var reportedRun: XCTestRun?
        override var testRun: XCTestRun? { reportedRun }
        @objc func fixture() { }
    }
    private final class ProbeRun: XCTestRun {
        var succeeded = false
        var skipped = false
        override var hasSucceeded: Bool { succeeded }
        override var hasBeenSkipped: Bool { skipped }
    }

    func testMarkerWaitsForFinalResultAndRejectsFailuresAndSkips() {
        for (succeeded, skipped) in [(true, false), (false, false), (true, true)] {
            let markers = AgentLiveMarkers()
            let test = ProbeCase(selector: #selector(ProbeCase.fixture))
            let run = ProbeRun(test: test)
            test.reportedRun = run
            markers.stage("EVIDENCE_PROBE", for: test)
            XCTAssertTrue(markers.summary.isEmpty)
            run.succeeded = succeeded; run.skipped = skipped
            markers.testCaseDidFinish(test)
            XCTAssertEqual(markers.summary, succeeded && !skipped ? "EVIDENCE_PROBE" : "")
        }
    }

    func testFailedCaseCannotDonateMarkerToAnotherFinish() {
        let markers = AgentLiveMarkers()
        let test = ProbeCase(selector: #selector(ProbeCase.fixture))
        let run = ProbeRun(test: test)
        test.reportedRun = run
        markers.stage("EVIDENCE_PROBE", for: test)
        markers.testCaseDidFinish(test)
        run.succeeded = true
        markers.testCaseDidFinish(test)
        XCTAssertTrue(markers.summary.isEmpty)
    }
}

#endif
