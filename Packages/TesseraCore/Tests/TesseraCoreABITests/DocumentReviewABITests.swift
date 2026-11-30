import Foundation
import XCTest
import TesseraCoreABI
import TesseraArtifactsCore

final class DocumentReviewABITests: XCTestCase {
    private func raw(_ bytes: Data, capacity: Int? = nil) -> (Int32, Data) {
        bytes.withUnsafeBytes { p in
            let input = p.bindMemory(to: UInt8.self).baseAddress
            let count = tesseraDocumentReviewV1(requestBytes: input, requestCount: bytes.count, outputBytes: nil, outputCapacity: 0)
            guard count > 0 else { return (count, Data()) }
            var out = [UInt8](repeating: 0, count: capacity ?? Int(count))
            let written = tesseraDocumentReviewV1(requestBytes: input, requestCount: bytes.count, outputBytes: &out, outputCapacity: out.count)
            return (written, written > 0 ? Data(out.prefix(Int(written))) : Data())
        }
    }
    private func call(_ request: [String: Any], capacity: Int? = nil) throws -> (Int32, Data) { raw(try JSONSerialization.data(withJSONObject: request), capacity: capacity) }
    private func request(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] { ["version": 1, "operation": op].merging(fields) { _, new in new } }
    private func value<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
    func testSharedAndroidGoldenVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "document-review-v1", withExtension: "json", subdirectory: "Fixtures") ?? Bundle.module.url(forResource: "document-review-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        for v in vectors {
            let r = try call(XCTUnwrap(v["request"] as? [String: Any]))
            if v["refused"] as? Bool == true { XCTAssertEqual(r.0, -1, "\(v["name"] ?? "vector")") }
            else {
                XCTAssertGreaterThan(r.0, 0, "\(v["name"] ?? "vector")")
                guard r.0 > 0 else { continue }
                XCTAssertEqual(try JSONSerialization.jsonObject(with: r.1) as? NSDictionary, v["response"] as? NSDictionary, "\(v["name"] ?? "vector")")
            }
        }
    }
    func testNullVersionSizeProbeCopyOutAndMalformedUTF8Contracts() throws {
        XCTAssertEqual(tesseraDocumentReviewV1(requestBytes: nil, requestCount: 1, outputBytes: nil, outputCapacity: 0), -1)
        XCTAssertEqual(try call(request("revision", ["contents": ""]), capacity: 1).0, -1)
        XCTAssertEqual(raw(Data([255])).0, -1)
        XCTAssertEqual(raw(Data(repeating: 32, count: 1_048_577)).0, -1)
        XCTAssertEqual(try call(["version": 2, "operation": "revision", "contents": ""]).0, -1)
        let input = try JSONSerialization.data(withJSONObject: request("revision", ["contents": ""]))
        XCTAssertEqual(raw(input).1, raw(input).1)
    }
    func testBoundsApplyToIgnoredFieldsDepthAndCollectionsBeforeDecode() throws {
        let fields: [Any] = [String(repeating: "x", count: 4097), Array(repeating: "x", count: 1025)]
        for field in fields {
            XCTAssertEqual(try call(request("revision", ["contents": "", "ignored": field])).0, -1)
        }
        var deep: Any = "x"; for _ in 0..<34 { deep = ["child": deep] }
        XCTAssertEqual(try call(request("revision", ["contents": "", "ignored": deep])).0, -1)
        XCTAssertEqual(try call(request("revision", ["contents": Data(repeating: 0, count: 262145).base64EncodedString()])).0, -1)
    }
    func testDuplicateKeyDecodersCannotBypassBounds() throws {
        let huge = String(repeating: "x", count: 4097)
        for fields in ["\"ignored\":\"\(huge)\",\"ignored\":\"ok\"", "\"ignored\":\"ok\",\"ignored\":\"\(huge)\""] {
            let r = raw(Data("{\"version\":1,\"operation\":\"revision\",\"contents\":\"\",\(fields)}".utf8))
            // Foundation may keep either duplicate. Only the validated canonical
            // choice can reach the typed decoder; no second-decoder disagreement.
            XCTAssertTrue(r.0 == -1 || (r.0 > 0 && r.0 < 256))
        }
    }
    func testWritePlanStdinSurvivesABIWithoutShellArgumentAmplification() throws {
        let d = try DocumentReviewCodec.identity(path: ReviewBytes("/doc.txt"), kind: .text, contents: Data())
        let doc = DocumentReviewDocument(document: d, savedAt: "2026-11-15T00:00:00Z", comments: [])
        let response = try call(request("write", ["document": value(doc), "contents": "", "nonce": "n"]))
        XCTAssertGreaterThan(response.0, 0)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.1) as? [String: Any])
        let write = try XCTUnwrap(json["write"] as? [String: Any])
        XCTAssertLessThan(try XCTUnwrap(write["shell"] as? String).utf8.count, 65536)
        let stdin = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(write["stdin"] as? String)))
        XCTAssertEqual(stdin.last, 10)
        let records = stdin.split(separator: 10, omittingEmptySubsequences: false)
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[0], as: UTF8.self)), Data())
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[1], as: UTF8.self)), try DocumentReviewCodec.outgoing(doc).json())
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[2], as: UTF8.self)), try doc.json())
    }
    /// The agent's file is a third stdin record. With the largest source and a
    /// history sent in full, the plan must still fit the 1 MiB ABI response.
    func testLargestWritePlanStillFitsTheABIResponse() throws {
        var contents = Data(); for _ in 0..<(DocumentReviewLimits.sourceBytes / 2) { contents.append(contentsOf: [97, 10]) }
        XCTAssertEqual(contents.count, DocumentReviewLimits.sourceBytes)
        let d = try DocumentReviewCodec.identity(path: ReviewBytes("/doc.txt"), kind: .text, contents: contents)
        let anchor = try DocumentReviewAnchoring.lines(document: d, contents: contents, range: .init(startLine: 1, endLine: 1))
        let time = "2026-11-15T00:00:00Z"
        var doc = DocumentReviewDocument(document: d, savedAt: time, comments: [])
        for n in 0..<4 { doc.comments.append(ReviewComment(id: "c\(n)", anchor: anchor, text: String(repeating: "x", count: 14_000), firstSavedAt: time)) }
        let history = try doc.json()
        XCTAssertGreaterThan(history.count, 56_000)
        let response = try call(request("write", ["document": value(doc), "contents": contents.base64EncodedString(), "nonce": String(repeating: "n", count: 40)]))
        XCTAssertGreaterThan(response.0, 0, "the largest plan fits the ABI response")
        XCTAssertLessThan(response.1.count, 1_048_576)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.1) as? [String: Any])
        let write = try XCTUnwrap(json["write"] as? [String: Any])
        let stdin = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(write["stdin"] as? String)))
        let records = stdin.split(separator: 10)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[0], as: UTF8.self)), contents)
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[1], as: UTF8.self)), try DocumentReviewCodec.outgoing(doc).json())
        XCTAssertEqual(Data(base64Encoded: String(decoding: records[2], as: UTF8.self)), history)
    }
    func testPortableCommandThroughExistingABIWithBoundsAndExactCopyOut() throws {
        let script = "# " + String(repeating: "é", count: 2500) + "\nexit 37\n\n"
        let response = try call(request("portableCommand", ["script": script]))
        XCTAssertGreaterThan(response.0, 0)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.1) as? [String: Any])
        XCTAssertEqual(json["command"] as? String, try DocumentReviewDelivery.portableCommand(script))
        XCTAssertEqual(try call(request("portableCommand", ["script": script]), capacity: Int(response.0) - 1).0, -1)
        XCTAssertEqual(try call(request("portableCommand", ["script": "x\0y"])).0, -1)
        XCTAssertEqual(try call(request("portableCommand", ["script": String(repeating: "x", count: 49_153)])).0, -1)
        // The larger script allowance is specific to this operation and field.
        XCTAssertEqual(try call(request("revision", ["contents": "", "script": script])).0, -1)
    }
    func testResponseBudgetRefusesExpandedDocumentAndPinsOnProbe() throws {
        let d = try DocumentReviewCodec.identity(path: ReviewBytes("/doc.txt"), kind: .text, contents: Data("x".utf8))
        let a = try DocumentReviewAnchoring.lines(document: d, contents: Data("x".utf8), range: .init(startLine: 1, endLine: 1))
        let comments = (0..<100).map { ReviewComment(id: "c\($0)", anchor: a, text: String(repeating: "x", count: 2000)) }
        let doc = DocumentReviewDocument(document: d, savedAt: "2026-11-15T00:00:00Z", comments: comments)
        XCTAssertEqual(try call(request("document", ["document": value(doc)])).0, -1)
        XCTAssertEqual(try call(request("pins", ["comments": value(comments)])).0, -1) // HTML-only projection
    }
}
