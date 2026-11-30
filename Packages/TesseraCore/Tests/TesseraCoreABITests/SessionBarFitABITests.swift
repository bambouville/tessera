import XCTest
import TesseraSessionCore
@testable import TesseraCoreABI

final class SessionBarFitABITests: XCTestCase {
    func testTwoPassProjectionMatchesSwiftAndRejectsShortBuffer() throws {
        for width in [0.0, 336, 424, 512, 900] {
            let input = SessionBarFit.Input(availableWidth: width, controls: [
                .init("back", width: 44, pinned: true), .init("session", width: 160, pinned: true),
                .init("new", width: 44), .init("find", width: 44),
                .init("files", width: 44, pinned: true), .init("agent", width: 44, pinned: true),
                .init("tunnels", width: 44), .init("continue", width: 44), .init("disconnect", width: 44)
            ], moreWidth: 44)
            let bytes = Array(try JSONEncoder().encode(input))
            try bytes.withUnsafeBufferPointer { source in
                let count = tesseraSessionBarFit(inputBytes: source.baseAddress, inputCount: source.count,
                    outputBytes: nil, outputCapacity: 0)
                XCTAssertGreaterThan(count, 0)
                var output = [UInt8](repeating: 0, count: Int(count))
                output.withUnsafeMutableBufferPointer { buffer in
                    XCTAssertEqual(tesseraSessionBarFit(inputBytes: source.baseAddress, inputCount: source.count,
                        outputBytes: buffer.baseAddress, outputCapacity: buffer.count - 1), -1)
                    XCTAssertEqual(tesseraSessionBarFit(inputBytes: source.baseAddress, inputCount: source.count,
                        outputBytes: buffer.baseAddress, outputCapacity: buffer.count), count)
                }
                XCTAssertEqual(try JSONDecoder().decode(SessionBarFit.Result.self, from: Data(output)), SessionBarFit.project(input))
            }
        }
    }
    func testMalformedInputIsRejected() {
        XCTAssertEqual(tesseraSessionBarFit(inputBytes: nil, inputCount: 0, outputBytes: nil, outputCapacity: 0), -1)
        Array("{}".utf8).withUnsafeBufferPointer { bytes in
            XCTAssertEqual(tesseraSessionBarFit(inputBytes: bytes.baseAddress, inputCount: bytes.count,
                outputBytes: nil, outputCapacity: 0), -1)
        }
    }
}
