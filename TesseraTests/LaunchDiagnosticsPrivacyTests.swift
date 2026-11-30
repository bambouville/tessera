import XCTest
import TesseraCore
@testable import TmuxControl
@testable import Tessera

/// The tmux launch trace is written at `.ssh` level, which is on the
/// unconditional-emit list — it lands in `tessera-diagnostics.log` even with
/// verbose diagnostics off, in a file the user is invited to send to a
/// developer. Two of its fields leaked past the sanitizer; these pin the fixes
/// and the sanitizer behavior they depend on.
final class LaunchDiagnosticsPrivacyTests: XCTestCase {

    // MARK: - Failed-state descriptions

    /// `String(describing: SessionState.failed(_:))` renders the payload, which
    /// is `describeSSHError(_:)` falling through to `String(describing: error)`
    /// for anything that is neither a `LocalizedError` nor POSIX — NIO's
    /// connection errors among them.
    ///
    /// The sanitizer's only guard is `failed\([^)]*\)`, and `[^)]*` stops at the
    /// **first** `)`. NIO reports one `SingleConnectionFailure` per resolved
    /// address, so on any host with more than one A/AAAA record every address
    /// after the first sits outside the match and survives verbatim — into a
    /// file the user is invited to send to a developer.
    func testFailedStateDescriptionLeaksEveryAddressAfterTheFirst() throws {
        #if DEBUG
        let nioShaped = """
            NIOConnectionError(host: "prod-db.internal", port: 22, \
            dnsAError: nil, dnsAAAAError: nil, connectionErrors: \
            [SingleConnectionFailure(target: [IPv4]10.0.0.5/10.0.0.5:22, \
            error: connection reset), SingleConnectionFailure(target: \
            [IPv6]fd00::5/[fd00::5]:22, error: no route to host)])
            """
        let leaky = "launch state-change to=\(String(describing: SessionState.failed(nioShaped)))"
        let sanitized = DiagnosticLogStore.sanitizedMessageForTesting(leaky)

        XCTAssertTrue(
            sanitized.contains("fd00::5"),
            """
            This assertion documents WHY the log line may not use \
            String(describing:). If the sanitizer has since been taught to \
            redact the whole description, relax this test — do not relax the \
            call site.
            """
        )
        #else
        throw XCTSkip("the sanitizer test hook is DEBUG-only")
        #endif
    }

    /// The case name is the only form that may reach the log. Nothing
    /// diagnostic is lost: the reason is already logged, redacted, as
    /// `error='…'` by the transport.
    func testDiagnosticNameCarriesNoPayload() {
        XCTAssertEqual(SessionState.idle.diagnosticName, "idle")
        XCTAssertEqual(SessionState.connecting.diagnosticName, "connecting")
        XCTAssertEqual(SessionState.connected.diagnosticName, "connected")
        XCTAssertEqual(SessionState.disconnected.diagnosticName, "disconnected")

        let failed = SessionState.failed(
            #"NIOConnectionError(host: "prod-db.internal", target: [IPv4]10.0.0.5:22)"#
        )
        XCTAssertEqual(failed.diagnosticName, "failed")
        XCTAssertFalse(failed.diagnosticName.contains("prod-db.internal"))
        XCTAssertFalse(failed.diagnosticName.contains("10.0.0.5"))
    }

    /// Every agent probe on one SSH connection failed as `error=<redacted>`
    /// (2026-11-24, iPad to a Mac), so a refused channel couldn't be told
    /// from a timeout. The error's kind survives the sanitizer, in words; its
    /// text, which can carry hosts and server messages, never does.
    func testProbeFailureNamesItsErrorKindWithoutItsText() {
        XCTAssertEqual(DiagnosticLogStore.sshErrorKind(of: AgentProjectionError.channelUnavailable),
                       "AgentProjectionError.channel-unavailable")
        XCTAssertEqual(DiagnosticLogStore.sshErrorKind(of: FileBridgeError.network("ssh to 192.0.2.7 failed")),
                       "FileBridgeError.network")
        // 22 letters: the log would take the bare case name for a key.
        XCTAssertEqual(DiagnosticLogStore.sshErrorKind(of: AppleAgentPlatformError.boundedPayloadExceeded),
                       "AppleAgentPlatformError.bounded-payload-exceeded")
        // iOS boxes a CocoaError as NSError; its domain and code are the kind.
        let cocoa = DiagnosticLogStore.sshErrorKind(of: CocoaError(.fileReadNoSuchFile))
        XCTAssertTrue(["CocoaError.nscocoa-error-domain#260", "NSError.nscocoa-error-domain#260"].contains(cocoa), cocoa)
        for kind in [DiagnosticLogStore.sshErrorKind(of: AppleAgentPlatformError.boundedPayloadExceeded),
                     "NIOSSHError.channel-setup-rejected#1", "NIOSSHError.excessive-version-length"] {
            let line = "plain-ssh detect failed errorKind=\(kind) error='Reason: 1 open failed on 192.0.2.7'"
            XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(line),
                           "plain-ssh detect failed errorKind=\(kind) error=<redacted>")
        }
    }

    // MARK: - Session-name correlation token

    /// The point of hashing rather than redacting: a redacted field collapses
    /// every session to one token and stops telling you which session was in
    /// use. `nameHash=` has to survive all three sanitizer rules or the
    /// correlation is lost anyway.
    func testNameHashSurvivesTheSanitizer() throws {
        #if DEBUG
        let digest = AutoTmuxScript.sessionNameDigest("acme-prod-payments")
        let line = "launch auto-tmux-send sid=1a2b3c4d bytes=412 nameHash=\(digest)"
        let sanitized = DiagnosticLogStore.sanitizedMessageForTesting(line)

        XCTAssertTrue(
            sanitized.contains("nameHash=\(digest)"),
            """
            nameHash must not collide with a sanitizer rule. It matches neither \
            the rule-1 field list nor rule-2's (which contains `names`, not \
            `nameHash`), and a bare 8-hex token has no dashes so the full-UUID \
            rule cannot match — the same reason `sid=` survives. Any rename of \
            this field has to re-check all three.
            """
        )
        #else
        throw XCTSkip("the sanitizer test hook is DEBUG-only")
        #endif
    }

    /// The fields this replaced. `name=` is absent from both allowlists, so a
    /// pinned-mode session name — the user's own label from
    /// `host.tmuxSessionName` — survived verbatim; renaming it to `session=`
    /// would have redacted it into uselessness instead.
    func testRawSessionNameFieldsAreTheOnesTheSanitizerCannotHelp() throws {
        #if DEBUG
        let raw = DiagnosticLogStore.sanitizedMessageForTesting(
            "launch auto-tmux-send name=acme-prod-payments bytes=412"
        )
        XCTAssertTrue(raw.contains("acme-prod-payments"), "name= is not on either allowlist")

        let redacted = DiagnosticLogStore.sanitizedMessageForTesting(
            "launch auto-tmux-send session=acme-prod-payments bytes=412"
        )
        XCTAssertTrue(redacted.contains("session=<redacted>"))
        XCTAssertFalse(
            redacted.contains("acme-prod"),
            "session= is redacted wholesale — every session collapses to one token"
        )
        #else
        throw XCTSkip("the sanitizer test hook is DEBUG-only")
        #endif
    }

    // MARK: - Endpoints and window ids

    /// The file runs the shared endpoint stage, not a copy of it. Its own
    /// `\S+@\S+` copy erased authority traces from `windowSizePolicy(@3` to
    /// the space and every claim fence's `f2(@3`, though no window id is an
    /// endpoint; an endpoint must still go, port and URL around it kept.
    func testWindowIdsSurviveWhileEndpointsAreRedacted() throws {
        #if DEBUG
        let trace = "tmux authority event=windowSizePolicy(@3 f2) fence=f2(@3 ack latest)->none window=@3"
        XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(trace), trace)

        XCTAssertEqual(
            DiagnosticLogStore.sanitizedMessageForTesting(
                "connect to=alice@prod.internal:22 via ssh://bob+ops@[2001:db8::1]/ state=failed"
            ),
            "connect to=<redacted-endpoint>:22 via ssh://<redacted-endpoint>/ state=failed"
        )
        // A rejected metadata row reaches the file without verbose logging,
        // and a shell's pane title is often `user@host:dir`.
        XCTAssertEqual(
            DiagnosticLogStore.sanitizedMessageForTesting(
                #"render-ledger side-channel-metadata-rejected head=%5\t0\t23\talice@devbox:~\tzsh"#
            ),
            #"render-ledger side-channel-metadata-rejected head=%5\t0\t23\<redacted-endpoint>:~\tzsh"#
        )
        // A painted prompt's title, and one the snippet cut at the host.
        XCTAssertEqual(
            DiagnosticLogStore.sanitizedMessageForTesting(
                #"render-ledger side-channel-metadata-rejected head=\e[32malice\e[39m@\e[34mdevbox\e[39m:~ lines=1"#
            ),
            "render-ledger side-channel-metadata-rejected head=<redacted-endpoint>:~ lines=1"
        )
        XCTAssertEqual(
            DiagnosticLogStore.sanitizedMessageForTesting("render-ledger side-channel-metadata-rejected head=alice@…"),
            "render-ledger side-channel-metadata-rejected head=<redacted-endpoint>"
        )
        #else
        throw XCTSkip("the sanitizer test hook is DEBUG-only")
        #endif
    }
}

#if DEBUG
final class FixtureConnectConfigurationTests: XCTestCase {
    private func encoded(_ json: String) -> String { Data(json.utf8).base64EncodedString() }

    func testSingleObjectDefaultsAndMissingOptionalFields() throws {
        let values = FixtureConnectConfiguration.decode(encoded(#"{"name":"Fixture SSH","mode":"ssh","address":"fixture.invalid","user":"tester"}"#))
        let value = try XCTUnwrap(values.first)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(value.resolvedPort, 22)
        XCTAssertNil(value.password)
        XCTAssertNil(value.privateKeyPEM)
        XCTAssertNil(value.hostKeySHA256)
        XCTAssertNil(value.tmuxSessionName)
        XCTAssertNil(value.startDirectory)
        XCTAssertNil(value.connect)
        XCTAssertEqual(value.mode.transport, .ssh)
        XCTAssertFalse(value.mode.usesTmux)
        XCTAssertTrue(FixtureConnectConfiguration.shouldConnect(value, at: 0, in: values))
    }

    func testArrayModesAndExplicitSelection() throws {
        let values = FixtureConnectConfiguration.decode(encoded(#"[{"name":"A","mode":"ssh-tmux","address":"fixture.invalid","port":2222,"user":"tester","connect":false},{"name":"B","mode":"mosh-tmux","address":"fixture.invalid","user":"tester","connect":true,"tmuxSessionName":"fixture","startDirectory":"/tmp/fixture","password":"placeholder"},{"name":"C","mode":"mosh","address":"fixture.invalid","user":"tester"}]"#))
        XCTAssertEqual(values.count, 3)
        guard values.count == 3 else { return }
        XCTAssertEqual(values[0].resolvedPort, 2222)
        XCTAssertTrue(values[0].mode.usesTmux)
        XCTAssertEqual(values[1].mode.transport, .mosh)
        XCTAssertEqual(values[1].tmuxSessionName, "fixture")
        XCTAssertEqual(values[1].startDirectory, "/tmp/fixture")
        XCTAssertEqual(values[1].password, "placeholder")
        XCTAssertFalse(values[2].mode.usesTmux)
        XCTAssertEqual(values.enumerated().map {
            FixtureConnectConfiguration.shouldConnect($0.element, at: $0.offset, in: values)
        }, [false, true, false])
    }

    func testArrayWithoutFlagsConnectsOnlyFirst() {
        let values = FixtureConnectConfiguration.decode(encoded(#"[{"name":"A","mode":"ssh","address":"fixture.invalid","user":"tester"},{"name":"B","mode":"mosh","address":"fixture.invalid","user":"tester"}]"#))
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values.enumerated().map {
            FixtureConnectConfiguration.shouldConnect($0.element, at: $0.offset, in: values)
        }, [true, false])
    }

    func testBadBase64AndInvalidConfigurationAreIgnored() {
        XCTAssertTrue(FixtureConnectConfiguration.decode(nil).isEmpty)
        XCTAssertTrue(FixtureConnectConfiguration.decode("not base64!%").isEmpty)
        let valid = encoded(#"{"name":"Fixture","mode":"ssh","address":"fixture.invalid","user":"tester"}"#)
        XCTAssertTrue(FixtureConnectConfiguration.decode(String(valid.prefix(8)) + "%" + String(valid.dropFirst(8))).isEmpty)
        XCTAssertTrue(FixtureConnectConfiguration.decode(encoded("{}")).isEmpty)
        XCTAssertTrue(FixtureConnectConfiguration.decode(encoded(#"{"name":"Bad","mode":"invalid","address":"fixture.invalid","user":"tester"}"#)).isEmpty)
        XCTAssertTrue(FixtureConnectConfiguration.decode(encoded(#"{"name":"Bad","mode":"ssh","address":"fixture.invalid","user":"tester","hostKeySHA256":"SHA256:bad"}"#)).isEmpty)
    }

    func testFingerprintsAcceptOpenSSHUnpaddedAndPaddedBase64() {
        let raw = String(repeating: "A", count: 43)
        XCTAssertEqual(FixtureConnectConfiguration.normalizedFingerprint("SHA256:" + raw), raw)
        XCTAssertEqual(FixtureConnectConfiguration.normalizedFingerprint("SHA256:" + raw + "="), raw)
        XCTAssertNil(FixtureConnectConfiguration.normalizedFingerprint(raw))
    }
}
#endif
