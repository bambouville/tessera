import Foundation
import TesseraArtifactsCore

/// Bounded stateless request: operation canonical|endpoint|step|reply.
/// Byte arrays are JSON integers, never UTF-8 decoded. State is negotiation-only.
public struct ArtifactsSOCKSABIRequest: Codable, Sendable {
    public let operation: String
    public let host: String?
    public let port: UInt16?
    public let url: String?
    public let state: ArtifactsSOCKSState?
    public let input: [UInt8]?
    public let configuration: ArtifactsSOCKSConfiguration?
    public let success: Bool?
}

private struct ArtifactsSOCKSEndpointResponse: Encodable { let endpoint: ArtifactsSOCKSEndpoint? }
private struct ArtifactsSOCKSReplyResponse: Encodable { let output: [UInt8] }

@_cdecl("tessera_artifacts_socks")
public func tesseraArtifactsSOCKS(requestBytes: UnsafePointer<UInt8>?, requestCount: Int,
                                 outputBytes: UnsafeMutablePointer<UInt8>?, outputCapacity: Int) -> Int32 {
    guard let request = SharedABI.decode(ArtifactsSOCKSABIRequest.self, requestBytes, requestCount, maximum: 1024 * 1024) else { return -1 }
    switch request.operation {
    case "canonical":
        guard let host = request.host, let port = request.port else { return -1 }
        return SharedABI.copyOutJSON(ArtifactsSOCKSEndpointResponse(endpoint: ArtifactsSOCKS.canonical(host: host, port: port)), outputBytes, outputCapacity)
    case "endpoint":
        guard let url = request.url else { return -1 }
        return SharedABI.copyOutJSON(ArtifactsSOCKSEndpointResponse(endpoint: ArtifactsSOCKS.endpoint(url: url)), outputBytes, outputCapacity)
    case "step":
        guard let state = request.state, let input = request.input, let configuration = request.configuration else { return -1 }
        return SharedABI.copyOutJSON(ArtifactsSOCKS.step(state: state, input: input, configuration: configuration), outputBytes, outputCapacity)
    case "reply":
        guard let success = request.success else { return -1 }
        return SharedABI.copyOutJSON(ArtifactsSOCKSReplyResponse(output: ArtifactsSOCKS.reply(success: success)), outputBytes, outputCapacity)
    default: return -1
    }
}
