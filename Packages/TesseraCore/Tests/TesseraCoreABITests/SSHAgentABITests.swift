import Foundation
import XCTest
import TesseraCoreABI

final class SSHAgentABITests: XCTestCase {
    private func call(_ request: [String: Any]) throws -> [String: Any] {
        let bytes = try JSONSerialization.data(withJSONObject: request)
        return try bytes.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: UInt8.self).baseAddress
            let count = tesseraSSHAgent(requestBytes: input, requestCount: bytes.count, outputBytes: nil, outputCapacity: 0)
            XCTAssertGreaterThan(count, 0)
            guard count > 0 else { throw NSError(domain: "SSHAgentABI", code: 1) }
            var output = [UInt8](repeating: 0, count: Int(count))
            let written = tesseraSSHAgent(requestBytes: input, requestCount: bytes.count, outputBytes: &output, outputCapacity: output.count)
            XCTAssertEqual(written, count)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output)) as? [String: Any])
        }
    }
    func testFeedRoundTripAndParse() throws {
        let first = try call(["operation": "feed", "bytes": Data([0,0]).base64EncodedString()])
        XCTAssertEqual(first["fatal"] as? Bool, false)
        let next = try call(["operation": "feed", "pending": try XCTUnwrap(first["pending"]),
                             "bytes": Data([0,1,11,0,0,0,1,11]).base64EncodedString()])
        XCTAssertEqual(next["frames"] as? [String], ["Cw==", "Cw=="])
        XCTAssertEqual(next["pending"] as? String, "")
        XCTAssertEqual(try call(["operation": "parse", "bytes": "Cw=="])["kind"] as? String, "identities")
    }
    func testFatalFrameAndMalformedBody() throws {
        XCTAssertEqual(try call(["operation": "feed", "bytes": "/////w=="])["fatal"] as? Bool, true)
        XCTAssertEqual(try call(["operation": "parse", "bytes": "CwA="])["kind"] as? String, "malformed")
    }
    func testFailureAndLimits() throws {
        XCTAssertEqual(try call(["operation": "failure"])["frame"] as? String, "AAAAAQU=")
        let limits = try call(["operation": "limits"])
        XCTAssertEqual(limits["maximumChannels"] as? Int, 4)
        XCTAssertEqual(limits["maximumPendingSigns"] as? Int, 4)
        XCTAssertEqual(limits["requestTimeoutSeconds"] as? Int, 60)
    }
    func testInvalidArgumentsAndSmallOutput() {
        XCTAssertEqual(tesseraSSHAgent(requestBytes: nil, requestCount: 1, outputBytes: nil, outputCapacity: 0), -1)
        let bytes = Data("{\"operation\":\"limits\"}".utf8)
        bytes.withUnsafeBytes { raw in
            var output: UInt8 = 0
            XCTAssertEqual(tesseraSSHAgent(requestBytes: raw.bindMemory(to: UInt8.self).baseAddress,
                                          requestCount: bytes.count, outputBytes: &output, outputCapacity: 1), -1)
        }
    }
    func testEmptyIdentityAnswerAndFailClosedPolicy() throws {
        var policy: [String: Bool] = ["hostEnabled": true, "supportsTransport": true, "serverAccepted": true,
                                     "appActive": true, "deviceUnlocked": true, "sessionVisible": true]
        XCTAssertEqual(try call(["operation": "identities", "policy": policy, "identities": []])["frame"] as? String, "AAAABQwAAAAA")
        policy["appActive"] = false
        XCTAssertEqual(try call(["operation": "identities", "policy": policy, "identities": []])["frame"] as? String, "AAAAAQU=")
    }
}

extension SSHAgentABITests {
    func testSharedAndroidConformanceVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ssh-agent-v1", withExtension: "json", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "ssh-agent-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        for vector in vectors {
            let request = try XCTUnwrap(vector["request"] as? [String: Any])
            let expected = try XCTUnwrap(vector["response"] as? [String: Any])
            XCTAssertEqual(try call(request) as NSDictionary, expected as NSDictionary, "\(vector["name"] ?? "vector")")
        }
    }
}


extension SSHAgentABITests {
    func testSharedFramingAssemblyVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ssh-agent-framing-v1", withExtension: "json", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "ssh-agent-framing-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        for vector in vectors {
            var wire = Data()
            for frame in try XCTUnwrap(vector["frames"] as? [[String: Any]]) {
                wire.append(contentsOf: try XCTUnwrap(frame["header"] as? [UInt8]))
                wire.append(Data(repeating: 27, count: try XCTUnwrap(frame["body"] as? Int)))
            }
            let sizes = try XCTUnwrap(vector["chunks"] as? [Int])
            var chunks: [String] = [], offset = 0, index = 0
            while offset < wire.count {
                let count = min(sizes[index % sizes.count], wire.count - offset)
                chunks.append(wire.subdata(in: offset..<(offset + count)).base64EncodedString())
                offset += count; index += 1
            }
            let response = try call(["operation": "stream", "chunks": chunks])
            let fatal = try XCTUnwrap(vector["fatal"] as? Bool)
            XCTAssertEqual(response["fatal"] as? Bool, fatal, "\(vector["name"] ?? "vector")")
            if !fatal {
                let frames = try XCTUnwrap(response["frames"] as? [String]).compactMap { Data(base64Encoded: $0) }
                XCTAssertEqual(frames.map(\.count), vector["lengths"] as? [Int])
                XCTAssertTrue(frames.allSatisfy { $0.allSatisfy { $0 == 27 } })
            }
        }
    }
}

extension SSHAgentABITests {
    func testSocketCommandRoutingAndDiagnosticABI() throws {
        for forwarding in [false, true] {
            for tmux in [false, true] {
                for mosh in [false, true] {
                    let command = try XCTUnwrap(call(["operation": "socketCommand", "sessionTarget": "tessera-test",
                        "forwarding": forwarding, "tmux": tmux, "mosh": mosh])["command"] as? String)
                    XCTAssertEqual(command.contains("tessera_agent_result="), forwarding && tmux && !mosh)
                }
            }
        }
        XCTAssertEqual(try call(["operation": "socketDiagnostic", "text": "__TESSERA_AGENT_SOCKET_rc__"])["outcome"] as? String, "rc")
        XCTAssertNil(try call(["operation": "socketDiagnostic", "text": "arbitrary"])["outcome"])
    }
}
