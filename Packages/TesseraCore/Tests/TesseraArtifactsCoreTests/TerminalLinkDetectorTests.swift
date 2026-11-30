import Foundation
import XCTest
@testable import TesseraArtifactsCore

final class TerminalLinkDetectorTests: XCTestCase {
    // Twin: android/terminal/.../TerminalLinkDetectorTest.kt. Never silently skip vectors.
    private let expectedVectorCount = 353

    func testSharedVectors() throws {
        struct Vector: Decodable {
            let name: String
            let text: String
            let target: Int
            let expected: String?
            let host: String?
            let validate: Bool?
            let truncatedStart: Bool?
            let truncatedEnd: Bool?
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf:
            root.appendingPathComponent("SharedAssets/terminal-link-vectors.json")))
        XCTAssertEqual(vectors.count, expectedVectorCount)
        var ran = 0
        for vector in vectors {
            let result = vector.validate == true ? TerminalLinkDetector.validate(vector.text) : TerminalLinkDetector.find(
                vector.text, target: vector.target, truncatedStart: vector.truncatedStart ?? false, truncatedEnd: vector.truncatedEnd ?? false)
            XCTAssertEqual(result?.target, vector.expected, vector.name)
            XCTAssertEqual(result?.displayHost, vector.host, vector.name)
            ran += 1
        }
        XCTAssertEqual(ran, expectedVectorCount)
    }

    func testHostilePeriodsAreLinearWork() {
        let text = "https://" + String(repeating: ".", count: 4000)
        let start = Date()
        for _ in 0..<5 { XCTAssertNil(TerminalLinkDetector.find(text, target: 5)) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}
