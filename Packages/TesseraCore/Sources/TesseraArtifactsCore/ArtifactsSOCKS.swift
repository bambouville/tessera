import Foundation

/// A normalized TCP destination. Approval keys use the stricter `ArtifactsSOCKS.canonical`.
public struct ArtifactsSOCKSEndpoint: Codable, Equatable, Hashable, Sendable {
    public let host: String
    public let port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }
}

public struct ArtifactsSOCKSCredentials: Codable, Equatable, Sendable {
    public let username: String
    public let password: String
    public init(username: String, password: String) { self.username = username; self.password = password }
}
public enum ArtifactsSOCKSNonAllowed: String, Codable, Sendable { case direct, refuse }
public enum ArtifactsSOCKSRoute: String, Codable, Sendable { case throughHost, direct }
public struct ArtifactsSOCKSConfiguration: Codable, Equatable, Sendable {
    public let allowed: [ArtifactsSOCKSEndpoint]
    public let credentials: ArtifactsSOCKSCredentials?
    public let nonAllowed: ArtifactsSOCKSNonAllowed
    public init(allowed: [ArtifactsSOCKSEndpoint], credentials: ArtifactsSOCKSCredentials? = nil,
                nonAllowed: ArtifactsSOCKSNonAllowed = .refuse) {
        self.allowed = allowed; self.credentials = credentials; self.nonAllowed = nonAllowed
    }
}

/// Serializable negotiation only: platforms own TCP sockets and SSH channel lifetime.
public struct ArtifactsSOCKSState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case greeting, authentication, connect, complete, closed }
    public internal(set) var phase: Phase = .greeting
    public internal(set) var buffered: [UInt8] = []
    public init() {}
}
public struct ArtifactsSOCKSStep: Codable, Equatable, Sendable {
    public let state: ArtifactsSOCKSState
    public let output: [UInt8]
    public let destination: ArtifactsSOCKSEndpoint?
    public let route: ArtifactsSOCKSRoute?
    /// Bytes following CONNECT in the same TCP read; forward after connect succeeds.
    public let payload: [UInt8]
    public let close: Bool
}

/// RFC 1928 CONNECT and RFC 1929 username/password, with no DNS or socket effects.
public enum ArtifactsSOCKS {
    public static let maximumInputBytes = 65_536
    public static let maximumAllowedEndpoints = 256

    /// Approval boundary: IDN/punycode is deliberately ineligible for SSH routing.
    public static func canonical(host: String, port: UInt16) -> ArtifactsSOCKSEndpoint? {
        guard let endpoint = destination(host: host, port: port),
              !endpoint.host.split(separator: ".").contains(where: { $0.hasPrefix("xn--") }) else { return nil }
        return endpoint
    }

    /// CONNECT syntax is independent of approval policy. A valid ASCII DNS
    /// name, including punycode, can still be reached directly by the device.
    private static func destination(host: String, port: UInt16) -> ArtifactsSOCKSEndpoint? {
        guard port > 0, !host.isEmpty, host.utf8.count <= 255,
              host.unicodeScalars.allSatisfy({ $0.value < 128 }) else { return nil }
        var name = host.lowercased()
        if name.hasPrefix("[") {
            guard name.hasSuffix("]"), name.contains(":") else { return nil }
            name = String(name.dropFirst().dropLast())
        }
        if name.contains(":") {
            guard let words = ArtifactsHTTPURL.ipv6Words(name) else { return nil }
            // Fixed eight-word form makes every compressed/mapped spelling compare equally.
            return .init(host: words.map { String($0, radix: 16) }.joined(separator: ":"), port: port)
        }
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 253 else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63
                && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 })
        }) else { return nil }
        if labels.allSatisfy({ $0.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }) {
            guard labels.count == 4, labels.allSatisfy({ ($0.count == 1 || $0.first != "0") && UInt8($0) != nil }) else { return nil }
        }
        return .init(host: name, port: port)
    }

    public static func endpoint(url: String) -> ArtifactsSOCKSEndpoint? {
        // Refuse Unicode/IDNA at the authorization boundary, even if a URL parser maps it.
        guard let separator = url.range(of: "://") else { return nil }
        let authority = url[separator.upperBound...].prefix { !"/?#".contains($0) }
        guard authority.unicodeScalars.allSatisfy({ $0.value < 128 }),
              let destination = ArtifactsWebPolicy.destination(url) else { return nil }
        return canonical(host: destination.host, port: destination.port)
    }

    /// Only emit this after the platform has actually opened its TCP/SSH channel.
    public static func reply(success: Bool) -> [UInt8] { reply(code: success ? 0 : 5) }
    private static func reply(code: UInt8) -> [UInt8] { [5, code, 0, 1, 0, 0, 0, 0, 0, 0] }

    public static func step(state initial: ArtifactsSOCKSState, input: [UInt8],
                            configuration: ArtifactsSOCKSConfiguration,
                            revoked: Set<ArtifactsSOCKSEndpoint> = []) -> ArtifactsSOCKSStep {
        var state = initial
        var output: [UInt8] = []
        func result(_ destination: ArtifactsSOCKSEndpoint? = nil, _ route: ArtifactsSOCKSRoute? = nil,
                    _ payload: [UInt8] = []) -> ArtifactsSOCKSStep {
            .init(state: state, output: output, destination: destination, route: route,
                  payload: payload, close: state.phase == .closed)
        }
        func fail(_ response: [UInt8]) -> ArtifactsSOCKSStep {
            output += response; state.buffered = []; state.phase = .closed; return result()
        }
        guard state.phase != .closed && state.phase != .complete else { return fail([]) }
        guard input.count <= maximumInputBytes, state.buffered.count <= 513,
              input.count + state.buffered.count <= maximumInputBytes,
              configuration.allowed.count <= maximumAllowedEndpoints else { return fail(reply(code: 1)) }
        if let credentials = configuration.credentials {
            guard (1...255).contains(credentials.username.utf8.count),
                  (1...255).contains(credentials.password.utf8.count) else { return fail([5, 255]) }
        }
        state.buffered += input
        while true {
            let bytes = state.buffered
            switch state.phase {
            case .greeting:
                guard bytes.count >= 2 else { return result() }
                guard bytes[0] == 5, bytes[1] > 0 else { return fail([5, 255]) }
                let count = 2 + Int(bytes[1])
                guard bytes.count >= count else { return result() }
                let method: UInt8 = configuration.credentials == nil ? 0 : 2
                guard bytes[2..<count].contains(method) else { return fail([5, 255]) }
                output += [5, method]; state.buffered.removeFirst(count)
                state.phase = method == 2 ? .authentication : .connect
            case .authentication:
                guard bytes.count >= 2 else { return result() }
                guard bytes[0] == 1, bytes[1] > 0 else { return fail([1, 1]) }
                let passwordIndex = 2 + Int(bytes[1])
                guard bytes.count > passwordIndex else { return result() }
                let count = passwordIndex + 1 + Int(bytes[passwordIndex])
                guard bytes[passwordIndex] > 0 else { return fail([1, 1]) }
                guard bytes.count >= count else { return result() }
                guard let credentials = configuration.credentials,
                      equal(Array(bytes[2..<passwordIndex]), Array(credentials.username.utf8)),
                      equal(Array(bytes[(passwordIndex + 1)..<count]), Array(credentials.password.utf8)) else { return fail([1, 1]) }
                output += [1, 0]; state.buffered.removeFirst(count); state.phase = .connect
            case .connect:
                guard bytes.count >= 4 else { return result() }
                guard bytes[0] == 5, bytes[2] == 0 else { return fail(reply(code: 1)) }
                guard bytes[1] == 1 else { return fail(reply(code: 7)) }
                let addressStart: Int
                let addressCount: Int
                switch bytes[3] {
                case 1: addressStart = 4; addressCount = 4
                case 4: addressStart = 4; addressCount = 16
                case 3:
                    guard bytes.count >= 5 else { return result() }
                    guard bytes[4] > 0 else { return fail(reply(code: 8)) }
                    addressStart = 5; addressCount = Int(bytes[4])
                default: return fail(reply(code: 8))
                }
                let end = addressStart + addressCount
                guard bytes.count >= end + 2 else { return result() }
                let host: String
                switch bytes[3] {
                case 1: host = bytes[addressStart..<end].map(String.init).joined(separator: ".")
                case 4:
                    host = stride(from: addressStart, to: end, by: 2).map {
                        String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16)
                    }.joined(separator: ":")
                default:
                    guard let domain = String(bytes: bytes[addressStart..<end], encoding: .ascii),
                          !domain.contains(":"), !domain.contains("[") else { return fail(reply(code: 8)) }
                    host = domain
                }
                let port = UInt16(bytes[end]) << 8 | UInt16(bytes[end + 1])
                guard let destination = destination(host: host, port: port) else { return fail(reply(code: 8)) }
                let allowed = configuration.allowed.contains { canonical(host: $0.host, port: $0.port) == destination }
                guard allowed || (configuration.nonAllowed == .direct && !revoked.contains(destination)) else {
                    return fail(reply(code: 2))
                }
                let payload = Array(bytes.dropFirst(end + 2))
                state.buffered = []; state.phase = .complete
                return result(destination, allowed ? .throughHost : .direct, payload)
            case .complete, .closed: return fail([])
            }
        }
    }

    private static func equal(_ left: [UInt8], _ right: [UInt8]) -> Bool {
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }
}

public extension ArtifactsTarget {
    /// Through-host navigation can update path/query/fragment within its explicit TCP approval.
    /// Another origin requires a fresh device-first load and an explicit user decision.
    func acceptsWebNavigation(_ url: String) -> Bool {
        guard ArtifactsWebPolicy.valid(url) else { return false }
        switch self {
        case let .page(scheme, port, _):
            guard let destination = ArtifactsWebPolicy.destination(url),
                  let endpoint = ArtifactsSOCKS.endpoint(url: url) else { return false }
            return destination.scheme == scheme && endpoint.port == port
                && ["localhost", "127.0.0.1", "0:0:0:0:0:0:0:1"].contains(endpoint.host)
        case let .web(original, throughHost):
            if !throughHost { return true }
            guard let originalEndpoint = ArtifactsSOCKS.endpoint(url: original) else { return false }
            return originalEndpoint == ArtifactsSOCKS.endpoint(url: url)
        default: return false
        }
    }
}
