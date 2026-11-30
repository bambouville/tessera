import Foundation

public enum SSHAgentWireError: Error, Equatable {
    case invalidLength
    case truncated
    case poisoned
}

/// A poisoned channel must be closed: scanning for another length would let a
/// hostile peer choose a different interpretation of the same byte stream.
public struct SSHAgentFrameReader: Sendable {
    public static let maximumBodyBytes = 256 * 1024
    private var pending = Data()
    private var poisoned = false
    public var pendingBytes: Data { pending }
    public var pendingByteCount: Int { pending.count }

    /// Header validation can cross an ABI without carrying any partial body.
    public static func bodyLength(header: Data) throws -> Int {
        guard header.count == 4 else { throw SSHAgentWireError.invalidLength }
        let length = Self.length(header)
        guard length > 0, length <= maximumBodyBytes else { throw SSHAgentWireError.invalidLength }
        return length
    }

    public init() {}

    public init(pendingBytes: Data) throws {
        guard pendingBytes.count <= Self.maximumBodyBytes + 3 else {
            throw SSHAgentWireError.invalidLength
        }
        if pendingBytes.count >= 4 {
            let length = Self.length(pendingBytes)
            guard length > 0, length <= Self.maximumBodyBytes,
                  pendingBytes.count < length + 4 else {
                throw SSHAgentWireError.invalidLength
            }
        }
        pending = Data(pendingBytes)
    }

    public mutating func append(_ bytes: Data, frame: (Data) -> Void) throws {
        guard !poisoned else { throw SSHAgentWireError.poisoned }
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let target: Int
            if pending.count < 4 {
                target = 4
            } else {
                let length = Self.length(pending)
                guard length > 0, length <= Self.maximumBodyBytes else {
                    pending.removeAll(keepingCapacity: false)
                    poisoned = true
                    throw SSHAgentWireError.invalidLength
                }
                target = length + 4
            }
            let count = min(target - pending.count, bytes.endIndex - offset)
            pending.append(contentsOf: bytes[offset..<(offset + count)])
            offset += count
            if pending.count >= 4 {
                let length = Self.length(pending)
                guard length > 0, length <= Self.maximumBodyBytes else {
                    pending.removeAll(keepingCapacity: false)
                    poisoned = true
                    throw SSHAgentWireError.invalidLength
                }
                if pending.count == length + 4 {
                    let body = Data(pending.dropFirst(4))
                    pending.removeAll(keepingCapacity: false)
                    frame(body)
                }
            }
        }
    }

    public func finish() throws {
        guard !poisoned else { throw SSHAgentWireError.poisoned }
        guard pending.isEmpty else { throw SSHAgentWireError.truncated }
    }

    private static func length(_ data: Data) -> Int {
        data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    }
}

public enum SSHAgentKeyAlgorithm: String, Codable, Sendable {
    case ed25519 = "ssh-ed25519"
    case p256 = "ecdsa-sha2-nistp256"

    public static func parse(publicKey: Data) -> Self? {
        var reader = AgentStringReader(publicKey)
        guard let name = reader.text() else { return nil }
        switch name {
        case Self.ed25519.rawValue:
            guard let bytes = reader.string(), bytes.count == 32, reader.isAtEnd else { return nil }
            return .ed25519
        case Self.p256.rawValue:
            guard reader.text() == "nistp256", let bytes = reader.string(),
                  bytes.count == 65, bytes.first == 4, reader.isAtEnd else { return nil }
            return .p256
        default:
            return nil
        }
    }
}

public enum SSHAgentRequest: Equatable, Sendable {
    case identities
    case sign(publicKey: Data, data: Data, flags: UInt32)
    case unsupported

    /// Nil means malformed; an unsupported opcode is a well-framed refusal.
    public static func parse(_ body: Data) -> Self? {
        guard !body.isEmpty, body.count <= SSHAgentFrameReader.maximumBodyBytes else { return nil }
        var reader = AgentStringReader(body)
        switch reader.byte() {
        case 11:
            return reader.isAtEnd ? .identities : nil
        case 13:
            guard let key = reader.string(), !key.isEmpty,
                  let data = reader.string(), let flags = reader.uint32(),
                  reader.isAtEnd else { return nil }
            return .sign(publicKey: key, data: data, flags: flags)
        case .some:
            return .unsupported
        case .none:
            return nil
        }
    }
}

public enum SSHAgentSignPurpose: Equatable, Sendable {
    case userAuthentication(user: String)
    case sshSignature(namespace: String)
    case unrecognised

    public static func classify(_ data: Data) -> Self {
        guard data.count <= SSHAgentFrameReader.maximumBodyBytes else { return .unrecognised }
        if data.starts(with: Data("SSHSIG".utf8)) {
            var reader = AgentStringReader(Data(data.dropFirst(6)))
            guard let namespace = reader.displayText(maximum: SSHAgentPrompt.maximumPeerBytes), !namespace.isEmpty,
                  let reserved = reader.string(), reserved.isEmpty,
                  let hash = reader.text(), let digest = reader.string(), reader.isAtEnd,
                  (hash == "sha256" && digest.count == 32) ||
                    (hash == "sha512" && digest.count == 64) else { return .unrecognised }
            return .sshSignature(namespace: namespace)
        }
        var reader = AgentStringReader(data)
        guard let sessionID = reader.string(), !sessionID.isEmpty,
              reader.byte() == 50, let user = reader.displayText(maximum: SSHAgentPrompt.maximumPeerBytes), !user.isEmpty,
              reader.text() == "ssh-connection", let method = reader.text(),
              method == "publickey" || method == "publickey-hostbound-v00@openssh.com",
              reader.byte() == 1, let algorithm = reader.text(), let key = reader.string(),
              SSHAgentKeyAlgorithm.parse(publicKey: key)?.rawValue == algorithm else { return .unrecognised }
        if method == "publickey-hostbound-v00@openssh.com" {
            // OpenSSH PROTOCOL: hostbound appends the server key to userauth.
            // Validate its wire shape; it grants no trust in that destination.
            guard let hostKey = reader.string(), validHostKey(hostKey) else { return .unrecognised }
        }
        guard reader.isAtEnd else { return .unrecognised }
        return .userAuthentication(user: user)
    }

    private static func validHostKey(_ key: Data) -> Bool {
        if SSHAgentKeyAlgorithm.parse(publicKey: key) != nil { return true }
        var reader = AgentStringReader(key)
        guard let algorithm = reader.text() else { return false }
        switch algorithm {
        case "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curve = algorithm == "ecdsa-sha2-nistp384" ? "nistp384" : "nistp521"
            let size = curve == "nistp384" ? 97 : 133
            guard reader.text() == curve, let point = reader.string(),
                  point.count == size, point.first == 4 else { return false }
        case "ssh-rsa":
            // RSA may identify the server, although neither keystore offers it.
            guard let exponent = reader.string(), positiveMPInt(exponent),
                  let modulus = reader.string(), positiveMPInt(modulus) else { return false }
        default: return false
        }
        return reader.isAtEnd
    }

    private static func positiveMPInt(_ bytes: Data) -> Bool {
        guard let first = bytes.first, first < 128 else { return false }
        if first == 0 { return bytes.count > 1 && bytes.dropFirst().first.map { $0 >= 128 } == true }
        return true
    }
}

/// One presentation rule on both platforms: local identity first, host claims
/// last. Reject hidden formatting rather than trying to explain forged text.
public enum SSHAgentPrompt {
    public static let maximumPeerBytes = 64

    private static func visible(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        return !properties.isDefaultIgnorableCodePoint &&
            properties.generalCategory != .control && properties.generalCategory != .format &&
            properties.generalCategory != .lineSeparator && properties.generalCategory != .paragraphSeparator &&
            (!properties.isWhitespace || scalar.value == 0x20)
    }

    public static func isSafePeerText(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maximumPeerBytes && text.unicodeScalars.allSatisfy(visible)
    }

    private static func localLabel(_ text: String, maximum: Int) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            guard visible(scalar) else { continue }
            guard result.utf8.count + scalar.utf8.count <= maximum else { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    public static func lines(hostName: String, address: String, keyName: String,
                             purpose: SSHAgentSignPurpose) -> [SSHAgentPromptLine] {
        var claim = SSHAgentPromptLine(kind: .hostClaim, purpose: "unrecognised")
        switch purpose {
        case .userAuthentication(let user) where isSafePeerText(user):
            claim.purpose = "userAuthentication"; claim.peerText = user
        case .sshSignature(let namespace) where isSafePeerText(namespace):
            claim.purpose = "sshSignature"; claim.peerText = namespace
        default: break
        }
        return [
            SSHAgentPromptLine(kind: .host, name: localLabel(hostName, maximum: 48),
                               address: localLabel(address, maximum: 96)),
            SSHAgentPromptLine(kind: .key, name: localLabel(keyName, maximum: 48)),
            claim,
        ]
    }
}

public struct SSHAgentPromptLine: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case host, key, hostClaim }
    public var kind: Kind
    public var name: String?
    public var address: String?
    public var purpose: String?
    public var peerText: String?
}

public struct SSHAgentIdentity: Equatable, Sendable, Codable {
    public var id: String
    public var publicKey: Data
    public var name: String
    public var allowed: Bool

    public init(id: String, publicKey: Data, name: String, allowed: Bool) {
        self.id = id
        self.publicKey = publicKey
        self.name = name
        self.allowed = allowed
    }
}

public enum SSHAgentRefusal: String, Codable, Sendable {
    case hostDisabled, unsupportedTransport, unsolicited, inactive, locked
    case sessionHidden, queueFull, keyNotAllowed, unsupportedKey, unsupportedFlags
}

/// Platform facts are supplied afresh, including after owner approval. This
/// policy grants no authority by itself and never represents a cached approval.
public struct SSHAgentPolicy: Equatable, Codable, Sendable {
    public static let maximumPendingSigns = 4
    public static let maximumChannels = 4
    public static let requestTimeoutSeconds = 60
    public var hostEnabled: Bool
    public var supportsTransport: Bool
    public var serverAccepted: Bool
    public var appActive: Bool
    public var deviceUnlocked: Bool
    public var sessionVisible: Bool

    public init(hostEnabled: Bool, supportsTransport: Bool, serverAccepted: Bool,
                appActive: Bool, deviceUnlocked: Bool, sessionVisible: Bool) {
        self.hostEnabled = hostEnabled
        self.supportsTransport = supportsTransport
        self.serverAccepted = serverAccepted
        self.appActive = appActive
        self.deviceUnlocked = deviceUnlocked
        self.sessionVisible = sessionVisible
    }

    public var refusal: SSHAgentRefusal? {
        if !hostEnabled { return .hostDisabled }
        if !supportsTransport { return .unsupportedTransport }
        if !serverAccepted { return .unsolicited }
        if !appActive { return .inactive }
        if !deviceUnlocked { return .locked }
        if !sessionVisible { return .sessionHidden }
        return nil
    }

    public func identities(_ keys: [SSHAgentIdentity]) -> [SSHAgentIdentity] {
        guard refusal == nil else { return [] }
        return keys.filter { $0.allowed && SSHAgentKeyAlgorithm.parse(publicKey: $0.publicKey) != nil }
    }

    public func signingRefusal(publicKey: Data, flags: UInt32,
                               identities: [SSHAgentIdentity], pendingSigns: Int) -> SSHAgentRefusal? {
        if let refusal { return refusal }
        guard pendingSigns >= 0, pendingSigns < Self.maximumPendingSigns else { return .queueFull }
        guard flags == 0 else { return .unsupportedFlags }
        guard SSHAgentKeyAlgorithm.parse(publicKey: publicKey) != nil else { return .unsupportedKey }
        guard identities.contains(where: { $0.allowed && $0.publicKey == publicKey }) else { return .keyNotAllowed }
        return nil
    }
}

public enum SSHAgentResponse {
    public static var failure: Data { Data([0, 0, 0, 1, 5]) }

    public static func identities(_ identities: [SSHAgentIdentity]) -> Data {
        guard identities.count <= (SSHAgentFrameReader.maximumBodyBytes - 5) / 8 else { return failure }
        var body = Data([12])
        body.agentUInt32(UInt32(identities.count))
        for identity in identities {
            guard SSHAgentKeyAlgorithm.parse(publicKey: identity.publicKey) != nil,
                  identity.name.utf8.count <= SSHAgentFrameReader.maximumBodyBytes,
                  body.count + identity.publicKey.count + identity.name.utf8.count + 8 <=
                    SSHAgentFrameReader.maximumBodyBytes else { return failure }
            body.agentString(identity.publicKey)
            body.agentString(Data(identity.name.utf8))
        }
        return framed(body)
    }

    /// `signature` is Ed25519's 64 bytes or P-256's SSH mpint pair, not DER.
    public static func signature(algorithm: SSHAgentKeyAlgorithm, signature: Data) -> Data {
        guard validSignature(algorithm: algorithm, signature: signature) else { return failure }
        var blob = Data()
        blob.agentString(Data(algorithm.rawValue.utf8))
        blob.agentString(signature)
        var body = Data([14])
        body.agentString(blob)
        return framed(body)
    }

    public static func framed(_ body: Data) -> Data {
        guard !body.isEmpty, body.count <= SSHAgentFrameReader.maximumBodyBytes else { return failure }
        var frame = Data()
        frame.agentUInt32(UInt32(body.count))
        frame.append(body)
        return frame
    }

    /// CryptoKit exposes fixed-width unsigned r/s; the agent wire uses mpints.
    public static func p256SSHSignature(rawRepresentation: Data) -> Data? {
        guard rawRepresentation.count == 64 else { return nil }
        var result = Data()
        for half in [rawRepresentation.prefix(32), rawRepresentation.suffix(32)] {
            var integer = Data(half.drop(while: { $0 == 0 }))
            guard let first = integer.first else { return nil }
            if first >= 128 { integer.insert(0, at: integer.startIndex) }
            result.agentString(integer)
        }
        return result
    }

    private static func validSignature(algorithm: SSHAgentKeyAlgorithm, signature: Data) -> Bool {
        switch algorithm {
        case .ed25519:
            return signature.count == 64
        case .p256:
            var reader = AgentStringReader(signature)
            guard let r = reader.string(), let s = reader.string(), reader.isAtEnd else { return false }
            return [r, s].allSatisfy { value in
                guard let first = value.first, value.count <= 33, first < 128 else { return false }
                if first == 0 {
                    return value.count > 1 && value.dropFirst().first.map { $0 >= 128 } == true
                }
                return value.count <= 32
            }
        }
    }
}

private struct AgentStringReader {
    let data: Data
    var offset: Int
    init(_ data: Data) { self.data = data; offset = data.startIndex }
    var isAtEnd: Bool { offset == data.endIndex }
    mutating func byte() -> UInt8? {
        guard offset < data.endIndex else { return nil }
        defer { offset += 1 }
        return data[offset]
    }
    mutating func uint32() -> UInt32? {
        guard data.endIndex - offset >= 4 else { return nil }
        var value: UInt32 = 0
        for _ in 0..<4 { value = (value << 8) | UInt32(data[offset]); offset += 1 }
        return value
    }
    mutating func string() -> Data? {
        guard let count = uint32(), count <= data.endIndex - offset else { return nil }
        let end = offset + Int(count)
        defer { offset = end }
        return Data(data[offset..<end])
    }
    mutating func text() -> String? {
        guard let bytes = string() else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
    mutating func displayText(maximum: Int) -> String? {
        guard let bytes = string(), bytes.count <= maximum,
              let text = String(data: bytes, encoding: .utf8),
              SSHAgentPrompt.isSafePeerText(text) else { return nil }
        return text
    }
}

private extension Data {
    mutating func agentUInt32(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value >> 24))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }
    mutating func agentString(_ value: Data) {
        agentUInt32(UInt32(value.count))
        append(value)
    }
}
