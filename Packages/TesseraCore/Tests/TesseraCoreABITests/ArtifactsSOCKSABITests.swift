import XCTest
@testable import TesseraCoreABI

final class ArtifactsSOCKSABITests: XCTestCase {
    private struct Fixture: Decodable { let version: Int; let cases: [Golden] }
    private struct Golden: Decodable { let name: String; let symbol: String; let requestJSON: String; let responseJSON: String }
    private typealias Entry = (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UInt8>?, Int) -> Int32

    func testGoldenWireReplayAndExactCopyOutContract() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "artifacts-socks-abi-golden", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(fixture.version, 1)
        XCTAssertEqual(fixture.cases.count, 17)
        for golden in fixture.cases {
            let entry: Entry = golden.symbol == "tessera_artifacts_socks" ? tesseraArtifactsSOCKS : tesseraArtifactsDecodeState
            let input = Array(golden.requestJSON.utf8)
            let size = input.withUnsafeBufferPointer { entry($0.baseAddress, $0.count, nil, 0) }
            XCTAssertGreaterThan(size, 0, golden.name)
            guard size > 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: Int(size))
            let copied = input.withUnsafeBufferPointer { request in
                bytes.withUnsafeMutableBufferPointer { entry(request.baseAddress, request.count, $0.baseAddress, $0.count) }
            }
            XCTAssertEqual(copied, size, golden.name)
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), golden.responseJSON, golden.name)
            var short = [UInt8](repeating: 0xa5, count: Int(size))
            XCTAssertEqual(input.withUnsafeBufferPointer { request in
                short.withUnsafeMutableBufferPointer { entry(request.baseAddress, request.count, $0.baseAddress, $0.count - 1) }
            }, -1)
            XCTAssertTrue(short.allSatisfy { $0 == 0xa5 })
        }
    }

    func testInvalidOperationsAndMalformedWireBytesReturnMinusOne() {
        for json in ["{", "[]", #"{"operation":"other"}"#, #"{"operation":"step"}"#, #"{"operation":"canonical","host":"nas","port":65536}"#,
                     #"{"operation":"step","state":{"phase":"greeting","buffered":[]},"input":[256],"configuration":{"allowed":[],"nonAllowed":"refuse"}}"#] {
            let bytes = Array(json.utf8)
            XCTAssertEqual(bytes.withUnsafeBufferPointer { tesseraArtifactsSOCKS(requestBytes: $0.baseAddress, requestCount: $0.count, outputBytes: nil, outputCapacity: 0) }, -1)
        }
        XCTAssertEqual(tesseraArtifactsSOCKS(requestBytes: nil, requestCount: 0, outputBytes: nil, outputCapacity: 0), -1)
    }
}
