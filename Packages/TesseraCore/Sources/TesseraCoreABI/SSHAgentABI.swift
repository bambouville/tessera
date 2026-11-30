import Foundation
import TesseraProtocolCore
import TmuxControlCore

/// Data fields use Codable base64. Calls are pure; Android validates four-byte
/// headers here and sends bodies only once complete, never a native handle.
private struct SSHAgentABIRequest: Decodable {
    let operation: String
    var hostName: String?
    var address: String?
    var keyName: String?
    var purpose: String?
    var user: String?
    var namespace: String?
    var chunks: [Data]?
    var finish: Bool?
    var pending: Data?
    var bytes: Data?
    var publicKey: Data?
    var flags: UInt32?
    var policy: SSHAgentPolicy?
    var identities: [SSHAgentIdentity]?
    var pendingSigns: Int?
    var algorithm: SSHAgentKeyAlgorithm?
    var signature: Data?
    var sessionTarget: String?
    var restoreCapturedAgentSocket: Bool?
    var forwarding: Bool?
    var tmux: Bool?
    var mosh: Bool?
    var text: String?
    var preserveInitialGeometry: Bool?
}

private struct SSHAgentABIResponse: Encodable {
    var lines: [SSHAgentPromptLine]?
    var bodyLength: Int?
    var maximumChannels: Int?
    var maximumPendingSigns: Int?
    var requestTimeoutSeconds: Int?
    var fatal: Bool?
    var frames: [Data]?
    var pending: Data?
    var kind: String?
    var publicKey: Data?
    var data: Data?
    var flags: UInt32?
    var purpose: String?
    var user: String?
    var namespace: String?
    var refusal: SSHAgentRefusal?
    var allowed: Bool?
    var frame: Data?
    var command: String?
    var outcome: String?
}

@_cdecl("tessera_ssh_agent")
public func tesseraSSHAgent(
    requestBytes: UnsafePointer<UInt8>?, requestCount: Int,
    outputBytes: UnsafeMutablePointer<UInt8>?, outputCapacity: Int
) -> Int32 {
    guard let request = SharedABI.decode(SSHAgentABIRequest.self, requestBytes, requestCount) else { return -1 }
    var result = SSHAgentABIResponse()
    switch request.operation {
    case "socketCommand":
        guard let target = request.sessionTarget,
              TmuxSessionName.isValid(target) else { return -1 }
        result.command = AutoTmuxCommands.controlModeSessionCommand(
            sessionTarget: target, preserveInitialGeometry: request.preserveInitialGeometry ?? false,
            agentForwarding: SSHAgentSocket.enabled(forwarding: request.forwarding ?? false,
                tmux: request.tmux ?? false, mosh: request.mosh ?? false),
            restoreCapturedAgentSocket: request.restoreCapturedAgentSocket == true)
    case "socketDiagnostic":
        result.outcome = SSHAgentSocket.diagnostic(in: request.text ?? "")
    case "prompt":
        guard let hostName = request.hostName, let address = request.address, let keyName = request.keyName else { return -1 }
        let purpose: SSHAgentSignPurpose
        switch request.purpose {
        case "userAuthentication": purpose = .userAuthentication(user: request.user ?? "")
        case "sshSignature": purpose = .sshSignature(namespace: request.namespace ?? "")
        default: purpose = .unrecognised
        }
        result.lines = SSHAgentPrompt.lines(hostName: hostName, address: address, keyName: keyName, purpose: purpose)
    case "limits":
        result.maximumChannels = SSHAgentPolicy.maximumChannels
        result.maximumPendingSigns = SSHAgentPolicy.maximumPendingSigns
        result.requestTimeoutSeconds = SSHAgentPolicy.requestTimeoutSeconds
    case "header":
        do {
            result.bodyLength = try SSHAgentFrameReader.bodyLength(header: request.bytes ?? Data())
            result.fatal = false
        } catch { result.fatal = true }
    case "stream":
        guard let chunks = request.chunks else { return -1 }
        do {
            var reader = SSHAgentFrameReader()
            var frames: [Data] = []
            for chunk in chunks { try reader.append(chunk) { frames.append($0) } }
            if request.finish ?? true { try reader.finish() }
            result.frames = frames
            result.pending = reader.pendingBytes
            result.fatal = false
        } catch {
            result.fatal = true
            result.frame = SSHAgentResponse.failure
        }
    case "feed":
        guard let bytes = request.bytes, bytes.count <= 65_536 else { return -1 }
        do {
            var reader = try SSHAgentFrameReader(pendingBytes: request.pending ?? Data())
            var frames: [Data] = []
            try reader.append(bytes) { frames.append($0) }
            result.frames = frames
            result.pending = reader.pendingBytes
            result.fatal = false
        } catch {
            result.fatal = true
            result.frame = SSHAgentResponse.failure
        }
    case "parse":
        guard let bytes = request.bytes else { return -1 }
        switch SSHAgentRequest.parse(bytes) {
        case .identities?: result.kind = "identities"
        case .sign(let key, let data, let flags)?:
            result.kind = "sign"
            result.publicKey = key
            result.data = data
            result.flags = flags
            switch SSHAgentSignPurpose.classify(data) {
            case .userAuthentication(let user): result.purpose = "userAuthentication"; result.user = user
            case .sshSignature(let namespace): result.purpose = "sshSignature"; result.namespace = namespace
            case .unrecognised: result.purpose = "unrecognised"
            }
        case .unsupported?: result.kind = "unsupported"
        case nil: result.kind = "malformed"
        }
    case "identities":
        guard let policy = request.policy, let identities = request.identities else { return -1 }
        result.frame = policy.refusal == nil
            ? SSHAgentResponse.identities(policy.identities(identities)) : SSHAgentResponse.failure
    case "policy":
        guard let policy = request.policy, let key = request.publicKey, let flags = request.flags,
              let identities = request.identities, let pending = request.pendingSigns else { return -1 }
        result.refusal = policy.signingRefusal(publicKey: key, flags: flags,
                                              identities: identities, pendingSigns: pending)
        result.allowed = result.refusal == nil
    case "signature":
        guard let algorithm = request.algorithm, let signature = request.signature else { return -1 }
        result.frame = SSHAgentResponse.signature(algorithm: algorithm, signature: signature)
    case "failure": result.frame = SSHAgentResponse.failure
    default: return -1
    }
    return SharedABI.copyOutJSON(result, outputBytes, outputCapacity)
}
