import Foundation
import TesseraSessionCore

/// Two-pass JSON copy-out, like the other chrome projections.
@_cdecl("tessera_session_bar_fit")
public func tesseraSessionBarFit(inputBytes: UnsafePointer<UInt8>?, inputCount: Int,
    outputBytes: UnsafeMutablePointer<UInt8>?, outputCapacity: Int) -> Int32 {
    guard let inputBytes, inputCount > 0, inputCount <= 16384,
          let input = try? JSONDecoder().decode(SessionBarFit.Input.self, from: Data(bytes: inputBytes, count: inputCount)),
          let data = try? JSONEncoder().encode(SessionBarFit.project(input)) else { return -1 }
    guard let outputBytes, outputCapacity > 0 else { return Int32(data.count) }
    guard outputCapacity >= data.count else { return -1 }
    data.copyBytes(to: outputBytes, count: data.count)
    return Int32(data.count)
}
