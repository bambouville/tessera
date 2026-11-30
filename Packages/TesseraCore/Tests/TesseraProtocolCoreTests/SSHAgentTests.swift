import Foundation
import XCTest
@testable import TesseraProtocolCore

final class SSHAgentTests: XCTestCase {
    private func uint(_ n: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16),
              UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
    }
    private func str(_ data: Data) -> Data { uint(UInt32(data.count)) + data }
    private func str(_ text: String) -> Data { str(Data(text.utf8)) }
    private var key: Data { str("ssh-ed25519") + str(Data(repeating: 7, count: 32)) }
    private var ec: Data { str("ecdsa-sha2-nistp256") + str("nistp256") + str(Data([4]) + Data(repeating: 8, count: 64)) }
    private var sign: Data { Data([13]) + str(key) + str(Data([1])) + uint(0) }
    private var auth: Data {
        str(Data(repeating: 3, count: 32)) + Data([50]) + str("alice") + str("ssh-connection") +
            str("publickey") + Data([1]) + str("ssh-ed25519") + str(key)
    }
    private func sig(namespace: String = "git", hash: String = "sha512", count: Int = 64) -> Data {
        Data("SSHSIG".utf8) + str(namespace) + str("") + str(hash) + str(Data(repeating: 9, count: count))
    }
    private var policy: SSHAgentPolicy {
        .init(hostEnabled: true, supportsTransport: true, serverAccepted: true,
              appActive: true, deviceUnlocked: true, sessionVisible: true)
    }
    private var keys: [SSHAgentIdentity] {
        [.init(id: "yes", publicKey: key, name: "phone", allowed: true),
         .init(id: "no", publicKey: ec, name: "other", allowed: false)]
    }
    func testManyFrames() throws {
        var reader = SSHAgentFrameReader(), frames: [Data] = []
        var bytes = Data()
        for _ in 0..<1000 { bytes.append(SSHAgentResponse.framed(Data([11]))) }
        try reader.append(bytes) { frames.append($0) }
        XCTAssertEqual(frames, Array(repeating: Data([11]), count: 1000))
        try reader.finish()
    }
    func testEverySplitAndNonzeroIndices() throws {
        let bytes = SSHAgentResponse.framed(sign)
        for split in 0...bytes.count {
            var reader = SSHAgentFrameReader(), frames: [Data] = []
            try reader.append(bytes.prefix(split)) { frames.append($0) }
            var resumed = try SSHAgentFrameReader(pendingBytes: reader.pendingBytes)
            try resumed.append(bytes.dropFirst(split)) { frames.append($0) }
            XCTAssertEqual(frames, [sign])
            try resumed.finish()
        }
    }
    func testByteAtATime() throws {
        var reader = SSHAgentFrameReader(), frames: [Data] = []
        for byte in SSHAgentResponse.framed(sign) { try reader.append(Data([byte])) { frames.append($0) } }
        XCTAssertEqual(frames, [sign])
    }
    func testTruncationAtEveryByte() throws {
        let bytes = SSHAgentResponse.framed(sign)
        for count in 1..<bytes.count {
            var reader = SSHAgentFrameReader()
            try reader.append(bytes.prefix(count)) { _ in XCTFail() }
            XCTAssertThrowsError(try reader.finish())
        }
    }
    func testInvalidLengthsPoisonChannel() throws {
        for length: UInt32 in [0, 262_145, .max] {
            var reader = SSHAgentFrameReader()
            XCTAssertThrowsError(try reader.append(uint(length)) { _ in XCTFail() })
            XCTAssertTrue(reader.pendingBytes.isEmpty)
            XCTAssertThrowsError(try reader.append(SSHAgentResponse.framed(Data([11]))) { _ in XCTFail() })
        }
    }
    func testMaximumFrame() throws {
        var reader = SSHAgentFrameReader()
        let body = Data(repeating: 42, count: 262_144)
        var result: Data?
        try reader.append(SSHAgentResponse.framed(body)) { result = $0 }
        XCTAssertEqual(result, body)
        XCTAssertEqual(SSHAgentResponse.framed(body + Data([1])), SSHAgentResponse.failure)
    }
    func testInvalidRestoredState() {
        for bytes in [uint(0), uint(.max), Data([0,0,0,1,11]), Data(repeating: 0, count: 262_148)] {
            XCTAssertThrowsError(try SSHAgentFrameReader(pendingBytes: bytes))
        }
    }
    func testRequests() {
        XCTAssertEqual(SSHAgentRequest.parse(Data([11])), .identities)
        XCTAssertEqual(SSHAgentRequest.parse(sign), .sign(publicKey: key, data: Data([1]), flags: 0))
        for type: UInt8 in [5,12,14,17,18,22,23,27,255] {
            XCTAssertEqual(SSHAgentRequest.parse(Data([type,1,2])), .unsupported)
        }
    }
    func testMalformedBodies() {
        for bytes in [Data(), Data([11,0]), sign + Data([0]), Data([13]) + uint(.max)] {
            XCTAssertNil(SSHAgentRequest.parse(bytes))
        }
        for count in 1..<sign.count { XCTAssertNil(SSHAgentRequest.parse(sign.prefix(count))) }
    }
    func testClassification() {
        XCTAssertEqual(SSHAgentSignPurpose.classify(auth), .userAuthentication(user: "alice"))
        XCTAssertEqual(SSHAgentSignPurpose.classify(sig()), .sshSignature(namespace: "git"))
        XCTAssertEqual(SSHAgentSignPurpose.classify(sig(namespace: "file", hash: "sha256", count: 32)), .sshSignature(namespace: "file"))
    }
    func testUnrecognisedData() {
        for bytes in [auth, sig()] {
            for count in 0..<bytes.count { XCTAssertEqual(SSHAgentSignPurpose.classify(bytes.prefix(count)), .unrecognised) }
            XCTAssertEqual(SSHAgentSignPurpose.classify(bytes + Data([0])), .unrecognised)
        }
        for bytes in [Data([0,255]), sig(namespace: "git\nforged"), sig(namespace: "\u{202e}git"), sig(hash: "sha1", count: 20), sig(count: 32)] {
            XCTAssertEqual(SSHAgentSignPurpose.classify(bytes), .unrecognised)
        }
    }
    func testKeyAlgorithms() {
        XCTAssertEqual(SSHAgentKeyAlgorithm.parse(publicKey: key), .ed25519)
        XCTAssertEqual(SSHAgentKeyAlgorithm.parse(publicKey: ec), .p256)
        for bytes in [key + Data([0]), ec.dropLast(), str("ssh-rsa"), Data([255])] {
            XCTAssertNil(SSHAgentKeyAlgorithm.parse(publicKey: bytes))
        }
    }
    func testPolicyTable() {
        let cases: [(WritableKeyPath<SSHAgentPolicy, Bool>, SSHAgentRefusal)] = [
            (\.hostEnabled, .hostDisabled), (\.supportsTransport, .unsupportedTransport),
            (\.serverAccepted, .unsolicited), (\.appActive, .inactive),
            (\.deviceUnlocked, .locked), (\.sessionVisible, .sessionHidden)]
        for (field, reason) in cases {
            var changed = policy
            changed[keyPath: field] = false
            XCTAssertEqual(changed.refusal, reason)
            XCTAssertTrue(changed.identities(keys).isEmpty)
            XCTAssertEqual(changed.signingRefusal(publicKey: key, flags: 0, identities: keys, pendingSigns: 0), reason)
        }
    }
    func testAllowlistAndLimits() {
        XCTAssertEqual(policy.identities(keys).map(\.id), ["yes"])
        XCTAssertNil(policy.signingRefusal(publicKey: key, flags: 0, identities: keys, pendingSigns: 3))
        for n in [-1,4,5] { XCTAssertEqual(policy.signingRefusal(publicKey: key, flags: 0, identities: keys, pendingSigns: n), .queueFull) }
        XCTAssertEqual(policy.signingRefusal(publicKey: ec, flags: 0, identities: keys, pendingSigns: 0), .keyNotAllowed)
        XCTAssertEqual(policy.signingRefusal(publicKey: Data([1]), flags: 0, identities: keys, pendingSigns: 0), .unsupportedKey)
        for flags: UInt32 in [1,2,4,.max] { XCTAssertEqual(policy.signingRefusal(publicKey: key, flags: flags, identities: keys, pendingSigns: 0), .unsupportedFlags) }
    }
    func testResponseVectors() {
        XCTAssertEqual(SSHAgentResponse.failure, Data([0,0,0,1,5]))
        XCTAssertEqual(SSHAgentResponse.identities([]), Data([0,0,0,5,12,0,0,0,0]))
        XCTAssertEqual(SSHAgentResponse.identities([keys[0]]), SSHAgentResponse.framed(Data([12]) + uint(1) + str(key) + str("phone")))
        let signature = Data(repeating: 3, count: 64)
        XCTAssertEqual(SSHAgentResponse.signature(algorithm: .ed25519, signature: signature),
                       SSHAgentResponse.framed(Data([14]) + str(str("ssh-ed25519") + str(signature))))
        XCTAssertEqual(SSHAgentResponse.signature(algorithm: .ed25519, signature: Data([3])), SSHAgentResponse.failure)
        XCTAssertNotEqual(SSHAgentResponse.signature(algorithm: .p256, signature: str(Data([0,128])) + str(Data([127]))), SSHAgentResponse.failure)
        for bad in [Data([1]), str(Data([128])) + str(Data([1])), str(Data([0,1])) + str(Data([1]))] {
            XCTAssertEqual(SSHAgentResponse.signature(algorithm: .p256, signature: bad), SSHAgentResponse.failure)
        }
    }
    func testGarbageDoesNotTrap() {
        var seed: UInt64 = 17
        for length in 0..<512 {
            let bytes = Data((0..<length).map { _ -> UInt8 in seed = seed &* 6364136223846793005 &+ 1; return UInt8(truncatingIfNeeded: seed >> 32) })
            _ = SSHAgentRequest.parse(bytes)
            _ = SSHAgentSignPurpose.classify(bytes)
            _ = SSHAgentKeyAlgorithm.parse(publicKey: bytes)
            var reader = SSHAgentFrameReader()
            _ = try? reader.append(bytes) { _ in }
        }
    }
}

extension SSHAgentTests {
    func testP256RawSignatureUsesCanonicalPositiveMPInts() throws {
        let raw = Data(repeating: 0, count: 31) + Data([127]) + Data([128]) + Data(repeating: 0, count: 31)
        let ssh = try XCTUnwrap(SSHAgentResponse.p256SSHSignature(rawRepresentation: raw))
        XCTAssertEqual(ssh, str(Data([127])) + str(Data([0,128]) + Data(repeating: 0, count: 31)))
        XCTAssertNil(SSHAgentResponse.p256SSHSignature(rawRepresentation: Data(repeating: 0, count: 64)))
        XCTAssertNil(SSHAgentResponse.p256SSHSignature(rawRepresentation: Data([1])))
        XCTAssertNotEqual(SSHAgentResponse.signature(algorithm: .p256, signature: ssh), SSHAgentResponse.failure)
    }
}


extension SSHAgentTests {
    func testMaximumFrameByteAtATimeInPlace() throws {
        var reader = SSHAgentFrameReader()
        var output: Data?
        for byte in [UInt8]([0,4,0,0]) + [UInt8](repeating: 27, count: 262144) {
            try reader.append(Data([byte])) { output = $0 }
        }
        XCTAssertEqual(output, Data(repeating: 27, count: 262144))
        XCTAssertEqual(reader.pendingByteCount, 0)
        try reader.finish()
    }
}


extension SSHAgentTests {
    private var rsaHost: Data { str("ssh-rsa") + str(Data([1, 0, 1])) + str(Data([0, 128]) + Data(repeating: 17, count: 255)) }
    private func authentication(method: String = "publickey-hostbound-v00@openssh.com",
                                service: String = "ssh-connection", algorithm: String = "ssh-ed25519",
                                signingKey: Data? = nil, hostKey: Data? = nil, flag: UInt8 = 1) -> Data {
        var data = str(Data(repeating: 3, count: 32)) + Data([50]) + str("alice") + str(service)
        data += str(method) + Data([flag]) + str(algorithm) + str(signingKey ?? key)
        if let hostKey { data += str(hostKey) }
        return data
    }

    func testHostboundAuthenticationAcceptsSupportedSigningKeysAndRawHostKeys() {
        let hosts = [key, ec, rsaHost,
            str("ecdsa-sha2-nistp384") + str("nistp384") + str(Data([4]) + Data(repeating: 9, count: 96)),
            str("ecdsa-sha2-nistp521") + str("nistp521") + str(Data([4]) + Data(repeating: 10, count: 132))]
        for (algorithm, signingKey) in [("ssh-ed25519", key), ("ecdsa-sha2-nistp256", ec)] {
            XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(method: "publickey", algorithm: algorithm,
                signingKey: signingKey)), .userAuthentication(user: "alice"))
            for hostKey in hosts {
                XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(algorithm: algorithm,
                    signingKey: signingKey, hostKey: hostKey)), .userAuthentication(user: "alice"))
            }
        }
    }

    func testHostboundRejectsMalformedFieldsAndAllTruncations() {
        let valid = authentication(hostKey: key)
        for count in 0..<valid.count {
            XCTAssertEqual(SSHAgentSignPurpose.classify(valid.prefix(count)), .unrecognised)
        }
        let invalidHosts = [Data(), key.dropLast(), key + Data([0]),
            str("ecdsa-sha2-nistp256") + str("nistp384") + str(Data([4]) + Data(repeating: 8, count: 64)),
            str("ssh-rsa") + str(Data([1])) + str(Data([128])),
            str("ssh-rsa") + str(Data([0, 1])) + str(Data([1])), str("unknown-host-key")]
        for hostKey in invalidHosts {
            XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(hostKey: hostKey)), .unrecognised)
        }
        for bytes in [valid + Data([0]), authentication(), authentication(service: "ssh-userauth", hostKey: key),
                      authentication(hostKey: key, flag: 0), authentication(hostKey: key, flag: 2),
                      authentication(method: "publickey", hostKey: key)] {
            XCTAssertEqual(SSHAgentSignPurpose.classify(bytes), .unrecognised)
        }
    }

    func testRSAIsHostKeyOnlyAndNeverAForwardedSigningKey() {
        XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(hostKey: rsaHost)), .userAuthentication(user: "alice"))
        XCTAssertNil(SSHAgentKeyAlgorithm.parse(publicKey: rsaHost))
        for algorithm in ["ssh-rsa", "rsa-sha2-256", "rsa-sha2-512"] {
            XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(method: "publickey", algorithm: algorithm,
                signingKey: rsaHost)), .unrecognised)
        }
        XCTAssertEqual(policy.signingRefusal(publicKey: rsaHost, flags: 0,
            identities: [.init(id: "rsa", publicKey: rsaHost, name: "legacy", allowed: true)], pendingSigns: 0), .unsupportedKey)
    }

    func testPlainAndHostboundAlgorithmNamesMustMatchTheForwardedKey() {
        for method in ["publickey", "publickey-hostbound-v00@openssh.com"] {
            let hostKey = method == "publickey" ? nil : key
            XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(method: method,
                algorithm: "ecdsa-sha2-nistp256", hostKey: hostKey)), .unrecognised)
            XCTAssertEqual(SSHAgentSignPurpose.classify(authentication(method: method,
                algorithm: "ssh-ed25519", signingKey: ec, hostKey: hostKey)), .unrecognised)
        }
    }
}
