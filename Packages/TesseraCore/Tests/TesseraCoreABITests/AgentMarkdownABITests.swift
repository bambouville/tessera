import Foundation
import XCTest
@testable import TesseraCoreABI

final class AgentMarkdownABITests: XCTestCase {
    private func parseMarkdown(_ source: String, document: Bool) throws -> Data {
        let input = Array(source.utf8)
        let entry = document ? tesseraAgentMarkdownParseDocument : tesseraAgentMarkdownParse
        let required = input.withUnsafeBytes { entry($0.bindMemory(to: UInt8.self).baseAddress, input.count, nil, 0) }
        XCTAssertGreaterThan(required, 0)
        guard required > 0 else { throw NSError(domain: "markdown-abi", code: 1) }
        var output = [UInt8](repeating: 0, count: Int(required))
        let capacity = output.count
        let written = input.withUnsafeBytes { raw in output.withUnsafeMutableBytes {
            entry(raw.bindMemory(to: UInt8.self).baseAddress, input.count, $0.bindMemory(to: UInt8.self).baseAddress, capacity)
        } }
        XCTAssertEqual(written, required)
        return Data(output)
    }

    func testDocumentSourcePositionsMatchSharedAndroidVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "markdown-source-positions-v1", withExtension: "json", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "markdown-source-positions-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let blockKinds: Set<String> = ["paragraph", "heading", "quote", "unorderedList", "orderedList", "listItem",
            "codeBlock", "thematicBreak", "table", "tableRow", "tableCell"]
        for vector in vectors {
            let source = try XCTUnwrap(vector["source"] as? String)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: parseMarkdown(source, document: true)) as? [String: Any])
            var ranges: [[String: Any]] = []
            var destinations: [String] = []
            func collect(_ nodes: [[String: Any]]) {
                for node in nodes {
                    let kind = node["kind"] as? String ?? ""
                    if blockKinds.contains(kind) {
                        ranges.append(["kind": kind,
                            "sourceStartLine": node["sourceStartLine"] ?? NSNull(),
                            "sourceEndLine": node["sourceEndLine"] ?? NSNull()])
                    } else {
                        XCTAssertNil(node["sourceStartLine"])
                        XCTAssertNil(node["sourceEndLine"])
                    }
                    if kind == "link", let destination = node["destination"] as? String { destinations.append(destination) }
                    collect(node["children"] as? [[String: Any]] ?? [])
                }
            }
            collect(document["blocks"] as? [[String: Any]] ?? [])
            XCTAssertEqual(ranges as NSArray, vector["ranges"] as? NSArray, vector["name"] as? String ?? "vector")
            if let expected = vector["destinations"] as? [String] { XCTAssertEqual(destinations, expected) }
        }
    }

    func testTranscriptJSONRemainsByteIdenticalAcrossDocumentCacheUse() throws {
        let source = "# Heading\n\nplain"
        let expected = Data(#"{"blocks":[{"children":[{"children":[],"kind":"text","text":"Heading"}],"kind":"heading","level":1},{"children":[{"children":[],"kind":"text","text":"plain"}],"kind":"paragraph"}],"truncated":false}"#.utf8)
        // The existing ABI encoder does not sort dictionary keys. Canonicalize
        // solely in this assertion; preserve its production encoding unchanged.
        func canonical(_ document: Bool) throws -> Data {
            try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: parseMarkdown(source, document: document)), options: [.sortedKeys])
        }
        XCTAssertEqual(try canonical(false), expected)
        let documentBytes = try canonical(true)
        XCTAssertNotEqual(documentBytes, expected)
        XCTAssertEqual(try canonical(false), expected)
        XCTAssertEqual(try canonical(true), documentBytes)
    }

    func testMarkdownABIProducesCanonicalBoundedJSONWithRequiredSizeConvention() throws {
        let input = Array("# Heading\n\n[link](https://example.com)".utf8)
        let required = input.withUnsafeBytes { raw in
            tesseraAgentMarkdownParse(
                inputBytes: raw.bindMemory(to: UInt8.self).baseAddress,
                inputCount: input.count,
                outputBytes: nil,
                outputCapacity: 0
            )
        }
        XCTAssertGreaterThan(required, 0)
        var output = [UInt8](repeating: 0, count: Int(required))
        let outputCapacity = output.count
        let written = input.withUnsafeBytes { raw in output.withUnsafeMutableBytes { destination in
            tesseraAgentMarkdownParse(
                inputBytes: raw.bindMemory(to: UInt8.self).baseAddress,
                inputCount: input.count,
                outputBytes: destination.bindMemory(to: UInt8.self).baseAddress,
                outputCapacity: outputCapacity
            )
        } }
        XCTAssertEqual(written, required)
        let document = try JSONSerialization.jsonObject(with: Data(output)) as? [String: Any]
        XCTAssertEqual(document?["truncated"] as? Bool, false)
        XCTAssertEqual(((document?["blocks"] as? [[String: Any]])?.first?["kind"] as? String), "heading")
    }

    func testDocumentMarkdownABIKeepsRelativeLinks() throws {
        let input = Array("[guide](docs/guide.md)".utf8)
        func parse(_ entry: (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UInt8>?, Int) -> Int32) throws -> [String: Any] {
            let required = input.withUnsafeBytes { entry($0.bindMemory(to: UInt8.self).baseAddress, input.count, nil, 0) }
            XCTAssertGreaterThan(required, 0)
            var output = [UInt8](repeating: 0, count: Int(required))
            let capacity = output.count
            let written = input.withUnsafeBytes { raw in output.withUnsafeMutableBytes {
                entry(raw.bindMemory(to: UInt8.self).baseAddress, input.count, $0.bindMemory(to: UInt8.self).baseAddress, capacity)
            } }
            XCTAssertEqual(written, required)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output)) as? [String: Any])
        }
        func destination(_ document: [String: Any]) -> String? {
            let paragraph = (document["blocks"] as? [[String: Any]])?.first
            return ((paragraph?["children"] as? [[String: Any]])?.first)?["destination"] as? String
        }
        XCTAssertEqual(destination(try parse(tesseraAgentMarkdownParseDocument)), "docs/guide.md")
        XCTAssertNil(destination(try parse(tesseraAgentMarkdownParse)))
        XCTAssertEqual(tesseraAgentMarkdownParseDocument(inputBytes: nil, inputCount: 1, outputBytes: nil, outputCapacity: 0), -1)
    }

    func testMarkdownABIRejectsInvalidAndOversizedInputWithoutWritingShortOutput() {
        let invalidUTF8: [UInt8] = [0xC3, 0x28]
        XCTAssertEqual(invalidUTF8.withUnsafeBytes { raw in
            tesseraAgentMarkdownParse(
                inputBytes: raw.bindMemory(to: UInt8.self).baseAddress,
                inputCount: invalidUTF8.count,
                outputBytes: nil,
                outputCapacity: 0
            )
        }, -1)

        let oversized = [UInt8](repeating: 0x61, count: 128 * 1024 + 1)
        XCTAssertEqual(oversized.withUnsafeBytes { raw in
            tesseraAgentMarkdownParse(
                inputBytes: raw.bindMemory(to: UInt8.self).baseAddress,
                inputCount: oversized.count,
                outputBytes: nil,
                outputCapacity: 0
            )
        }, -1)

        let input = Array("text".utf8)
        var output = [UInt8](repeating: 0xA5, count: 1)
        let outputCapacity = output.count
        let result = input.withUnsafeBytes { raw in output.withUnsafeMutableBytes { destination in
            tesseraAgentMarkdownParse(
                inputBytes: raw.bindMemory(to: UInt8.self).baseAddress,
                inputCount: input.count,
                outputBytes: destination.bindMemory(to: UInt8.self).baseAddress,
                outputCapacity: outputCapacity
            )
        } }
        XCTAssertEqual(result, -1)
        XCTAssertEqual(output, [0xA5])
        XCTAssertGreaterThan(tesseraAgentMarkdownParse(inputBytes: nil, inputCount: 0, outputBytes: nil, outputCapacity: 0), 0)
        XCTAssertEqual(tesseraAgentMarkdownParse(inputBytes: nil, inputCount: 1, outputBytes: nil, outputCapacity: 0), -1)
    }
}
