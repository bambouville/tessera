import XCTest
@testable import TesseraArtifactsCore

final class ArtifactsSOCKSTests: XCTestCase {
    private let endpoint = ArtifactsSOCKSEndpoint(host: "nas.home.arpa", port: 8080)
    private var config: ArtifactsSOCKSConfiguration { .init(allowed: [endpoint]) }
    private func request(_ host: String = "nas.home.arpa", port: UInt16 = 8080) -> [UInt8] {
        [5, 1, 0, 3, UInt8(host.utf8.count)] + Array(host.utf8) + [UInt8(port >> 8), UInt8(port & 255)]
    }
    private func feed(_ input: [UInt8], configuration: ArtifactsSOCKSConfiguration? = nil) -> ArtifactsSOCKSStep {
        ArtifactsSOCKS.step(state: .init(), input: input, configuration: configuration ?? config)
    }

    func testCanonicalPairsRefuseIDNAndMatchCaseTrailingDotAndDefaultPorts() {
        XCTAssertEqual(ArtifactsSOCKS.canonical(host: "NAS.HOME.ARPA.", port: 8080), endpoint)
        XCTAssertEqual(ArtifactsSOCKS.endpoint(url: "http://NAS.HOME.ARPA./x"), .init(host: endpoint.host, port: 80))
        XCTAssertEqual(ArtifactsSOCKS.endpoint(url: "https://nas.home.arpa/x"), .init(host: endpoint.host, port: 443))
        for host in ["", "nas..arpa", "nas..", "-nas", "nas-", "é.local", "xn--9ca.local", "XN--9CA.local", "[nas]", "[::1", "::1]", "foo:bar", "fe80::1%en0", "01.2.3.4", "127.1", "12", "a\u{0}b"] {
            XCTAssertNil(ArtifactsSOCKS.canonical(host: host, port: 80), host)
        }
        XCTAssertNil(ArtifactsSOCKS.canonical(host: "nas", port: 0))
        XCTAssertNil(ArtifactsSOCKS.canonical(host: String(repeating: "a", count: 64), port: 80))
        XCTAssertNil(ArtifactsSOCKS.endpoint(url: "http://ｎａｓ.local/"))
        XCTAssertNil(ArtifactsSOCKS.endpoint(url: "https://xn--9ca.local/"))
    }

    func testIPv6BracketsCompressionAndEmbeddedIPv4CanonicalizeIdentically() {
        XCTAssertEqual(ArtifactsSOCKS.canonical(host: "[FD00::A]", port: 80), ArtifactsSOCKS.canonical(host: "fd00:0:0:0:0:0:0:a", port: 80))
        XCTAssertEqual(ArtifactsSOCKS.canonical(host: "::ffff:192.168.1.1", port: 80), ArtifactsSOCKS.canonical(host: "0:0:0:0:0:ffff:c0a8:101", port: 80))
        XCTAssertNotEqual(ArtifactsSOCKS.canonical(host: "fd00::a", port: 80), ArtifactsSOCKS.canonical(host: "fd00::a", port: 443))
    }

    func testEverySplitOfGreetingAndDomainConnectPreservesRemoteNameAndPayload() {
        let packet = [5, 1, 0] + request() + [71, 69, 84]
        for split in 0...packet.count {
            let first = feed(Array(packet.prefix(split)))
            let result: ArtifactsSOCKSStep
            if first.destination != nil { result = first }
            else { result = ArtifactsSOCKS.step(state: first.state, input: Array(packet.dropFirst(split)), configuration: config) }
            XCTAssertEqual(result.destination, endpoint, "split \(split)")
            XCTAssertEqual(result.route, .throughHost)
            // If CONNECT arrived before split, the caller already owns subsequent socket data.
            XCTAssertEqual(result.payload, split >= packet.count - 3 ? Array(packet[(packet.count - 3)..<split]) : [71, 69, 84])
            XCTAssertFalse(result.close)
            XCTAssertEqual(result.state.phase, .complete)
        }
    }

    func testOneByteAtATimeNegotiation() {
        var state = ArtifactsSOCKSState()
        var replies: [UInt8] = []
        var last: ArtifactsSOCKSStep?
        for byte in [5, 1, 0] + request() {
            let next = ArtifactsSOCKS.step(state: state, input: [byte], configuration: config)
            replies += next.output; state = next.state; last = next
        }
        XCTAssertEqual(replies, [5, 0])
        XCTAssertEqual(last?.destination, endpoint)
        XCTAssertEqual(ArtifactsSOCKS.reply(success: true), [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(ArtifactsSOCKS.reply(success: false)[1], 5)
    }

    func testAuthenticationEverySplitAndNoSuccessConnectReplyBeforeDial() {
        let configuration = ArtifactsSOCKSConfiguration(allowed: [endpoint], credentials: .init(username: "user", password: "secret"))
        let auth: [UInt8] = [1, 4] + Array("user".utf8) + [6] + Array("secret".utf8)
        let packet = [5, 2, 0, 2] + auth + request()
        for split in 0..<packet.count {
            let first = feed(Array(packet.prefix(split)), configuration: configuration)
            let next = ArtifactsSOCKS.step(state: first.state, input: Array(packet.dropFirst(split)), configuration: configuration)
            XCTAssertEqual(first.output + next.output, [5, 2, 1, 0])
            XCTAssertEqual(next.destination, endpoint)
            XCTAssertFalse(next.close)
        }
    }

    func testAuthenticationFailureNeverReachesConnectEvenWhenPipelined() {
        let configuration = ArtifactsSOCKSConfiguration(allowed: [endpoint], credentials: .init(username: "u", password: "p"))
        for auth: [UInt8] in [[1, 1, 117, 1, 120], [2, 1, 117, 1, 112], [1, 0], [1, 1, 117, 0]] {
            let result = feed([5, 1, 2] + auth + request(), configuration: configuration)
            XCTAssertTrue(result.close)
            XCTAssertNil(result.destination)
            XCTAssertEqual(result.output, [5, 2, 1, 1])
        }
        XCTAssertEqual(feed([5, 1, 0], configuration: configuration).output, [5, 255])
        XCTAssertEqual(feed([5, 1, 2]).output, [5, 255])
    }

    func testMalformedGreetingAndInvalidCredentialsFailClosed() {
        for bytes: [UInt8] in [[4, 1, 0], [5, 0], [0, 255]] {
            XCTAssertEqual(feed(bytes).output, [5, 255])
            XCTAssertTrue(feed(bytes).close)
        }
        let invalid = ArtifactsSOCKSConfiguration(allowed: [], credentials: .init(username: "", password: "p"))
        XCTAssertTrue(feed([5, 1, 2], configuration: invalid).close)
    }

    func testExactAllowlistRejectsOtherPortsAndSuffixesAndAllowsCanonicalName() {
        for (host, port): (String, UInt16) in [("nas.home.arpa.evil", 8080), ("nas.home.arpa", 8081), ("other.home.arpa", 8080)] {
            let result = feed([5, 1, 0] + request(host, port: port))
            XCTAssertEqual(result.output, [5, 0, 5, 2, 0, 1, 0, 0, 0, 0, 0, 0])
            XCTAssertTrue(result.close); XCTAssertNil(result.destination)
        }
        XCTAssertEqual(feed([5, 1, 0] + request("NAS.HOME.ARPA.")).destination, endpoint)
    }

    func testNonAllowedDirectPolicyNeverReturnsThroughHost() {
        let configuration = ArtifactsSOCKSConfiguration(allowed: [endpoint], nonAllowed: .direct)
        let result = feed([5, 1, 0] + request("example.com", port: 443), configuration: configuration)
        XCTAssertEqual(result.route, .direct)
        XCTAssertEqual(result.destination, .init(host: "example.com", port: 443))
        XCTAssertEqual(result.output, [5, 0])
    }

    func testRevokedEndpointIsRefusedUntilItIsApprovedAgain() {
        let packet = [5, 1, 0] + request("NAS.HOME.ARPA.")
        let noApproval = ArtifactsSOCKSConfiguration(allowed: [], nonAllowed: .direct)
        let refused = ArtifactsSOCKS.step(state: .init(), input: packet, configuration: noApproval, revoked: [endpoint])
        XCTAssertTrue(refused.close)
        XCTAssertNil(refused.route)
        XCTAssertEqual(refused.output[3], 2)
        let renewed = ArtifactsSOCKSConfiguration(allowed: [endpoint], nonAllowed: .direct)
        XCTAssertEqual(ArtifactsSOCKS.step(state: .init(), input: packet, configuration: renewed, revoked: [endpoint]).route, .throughHost)
    }

    func testPunycodeConnectIsValidButNeverApprovedAndMalformedHostsStillRefuse() {
        let idn = ArtifactsSOCKSEndpoint(host: "xn--bcher-kva.de", port: 443)
        // Even an invalid approval supplied by a caller cannot send IDN via SSH.
        for allowed in [[endpoint], [idn]] {
            let direct = feed([5, 1, 0] + request("XN--BCHER-KVA.DE.", port: 443),
                              configuration: .init(allowed: allowed, nonAllowed: .direct))
            XCTAssertEqual(direct.destination, idn)
            XCTAssertEqual(direct.route, .direct)
            XCTAssertEqual(direct.output, [5, 0])
            XCTAssertFalse(direct.close)
            let refused = feed([5, 1, 0] + request(idn.host, port: idn.port),
                               configuration: .init(allowed: allowed))
            XCTAssertEqual(refused.output[3], 2, "valid but unapproved, not malformed")
        }
        for host in ["é.de", "bad..de", "bad_name.de", "-bad.de", "bad.de/evil", "bad\u{0}de"] {
            let malformed = feed([5, 1, 0] + request(host, port: 443),
                                 configuration: .init(allowed: [], nonAllowed: .direct))
            XCTAssertTrue(malformed.close, host)
            XCTAssertNil(malformed.destination, host)
            XCTAssertEqual(malformed.output[3], 8, host)
        }
    }

    func testIPv4AndIPv6WireAddresses() {
        let ipv4 = ArtifactsSOCKSEndpoint(host: "192.168.1.2", port: 80)
        let ipv6 = ArtifactsSOCKS.canonical(host: "fd00::1", port: 443)!
        let configuration = ArtifactsSOCKSConfiguration(allowed: [ipv4, ipv6])
        XCTAssertEqual(feed([5, 1, 0, 5, 1, 0, 1, 192, 168, 1, 2, 0, 80], configuration: configuration).destination, ipv4)
        let address: [UInt8] = [253, 0] + Array(repeating: 0, count: 13) + [1]
        XCTAssertEqual(feed([5, 1, 0, 5, 1, 0, 4] + address + [1, 187], configuration: configuration).destination, ipv6)
    }

    func testMalformedConnectAndUnsupportedCommandHaveRFCRefusalCodes() {
        for (packet, code): ([UInt8], UInt8) in [([5, 2, 0, 1], 7), ([5, 3, 0, 1], 7), ([5, 1, 1, 1], 1), ([4, 1, 0, 1], 1), ([5, 1, 0, 2], 8), ([5, 1, 0, 3, 0], 8), (request(port: 0), 8), (request("[::1]"), 8)] {
            let result = feed([5, 1, 0] + packet)
            XCTAssertEqual(result.output, [5, 0, 5, code, 0, 1, 0, 0, 0, 0, 0, 0])
            XCTAssertTrue(result.close)
        }
    }

    func testBoundsAndClosedStatesDiscardUntrustedInput() {
        XCTAssertTrue(feed(Array(repeating: 0, count: 65_537)).close)
        let oversized = ArtifactsSOCKSConfiguration(allowed: Array(repeating: endpoint, count: 257))
        XCTAssertTrue(feed([5], configuration: oversized).close)
        var state = ArtifactsSOCKSState(); state.buffered = Array(repeating: 0, count: 514)
        XCTAssertTrue(ArtifactsSOCKS.step(state: state, input: [], configuration: config).close)
        let completed = feed([5, 1, 0] + request())
        let repeated = ArtifactsSOCKS.step(state: completed.state, input: request(), configuration: config)
        XCTAssertTrue(repeated.close); XCTAssertNil(repeated.destination); XCTAssertTrue(repeated.payload.isEmpty)
    }
    func testThroughHostNavigationCommitAndRestoreRetainOnlyApprovedDestination() {
        let target = ArtifactsTarget.web(url: "http://nas.home.arpa:8080/start", throughHost: true)
        let tab = ArtifactTab(id: "t", hostID: "h", hostLabel: "dev", target: target, title: "nas", openedAt: 1, viewedAt: 1)
        let state = ArtifactsState(tabs: [tab], selectedID: "t")
        let committed = "http://NAS.HOME.ARPA.:8080/dashboard?q=1#here"
        let updated = ArtifactsReducer.reduce(state, .webNavigationCommitted(tabID: "t", url: committed, nowMillis: 2)).state
        XCTAssertEqual(updated.tabs[0].currentURL, committed)
        XCTAssertEqual(updated.tabs[0].target, target)
        for url in ["http://nas.home.arpa:8081/x", "http://other.home.arpa:8080/x", "https://example.com/", "javascript:evil()"] {
            XCTAssertEqual(ArtifactsReducer.reduce(updated, .webNavigationCommitted(tabID: "t", url: url, nowMillis: 3)).state.tabs[0].currentURL, committed)
        }
        let stored = ArtifactsPersistence.encode(updated)
        XCTAssertTrue(String(decoding: stored, as: UTF8.self).contains("throughHost\":true"))
        let restored = ArtifactsPersistence.decode(stored)
        XCTAssertEqual(restored.tabs[0].target, .web(url: "http://nas.home.arpa:8080/start", throughHost: false))
        XCTAssertEqual(restored.tabs[0].currentURL, committed)
        var malicious = state
        malicious.tabs[0].currentURL = "http://other.home.arpa:8080/x"
        let maliciousWire = try! JSONEncoder().encode(malicious)
        XCTAssertEqual(ArtifactsPersistence.decode(maliciousWire).tabs[0].currentURL, "http://nas.home.arpa:8080/start")
    }

    func testMaximumGreetingAndCredentialsAndIncompleteFramesStayBounded() {
        let username = String(repeating: "u", count: 255)
        let password = String(repeating: "p", count: 255)
        let configuration = ArtifactsSOCKSConfiguration(allowed: [endpoint], credentials: .init(username: username, password: password))
        let greeting: [UInt8] = [5, 255] + Array(repeating: 1, count: 254) + [2]
        let auth: [UInt8] = [1, 255] + Array(username.utf8) + [255] + Array(password.utf8)
        let first = feed(greeting + Array(auth.dropLast()), configuration: configuration)
        XCTAssertFalse(first.close)
        XCTAssertEqual(first.state.buffered.count, 512)
        let last = ArtifactsSOCKS.step(state: first.state, input: [112] + request(), configuration: configuration)
        XCTAssertEqual(first.output + last.output, [5, 2, 1, 0])
        XCTAssertEqual(last.destination, endpoint)
        for prefix in 0..<request().count {
            let partial = feed([5, 1, 0] + Array(request().prefix(prefix)))
            XCTAssertFalse(partial.close)
            XCTAssertNil(partial.destination)
            XCTAssertLessThanOrEqual(partial.state.buffered.count, 262)
        }
        XCTAssertTrue(feed([5, 1, 2], configuration: .init(allowed: [], credentials: .init(username: String(repeating: "u", count: 256), password: "p"))).close)
    }

}
