import CryptoKit
import Foundation
import Network
import NIOCore
import Observation
import TesseraArtifactsCore
import WebKit

/// A connected TCP channel. Tests inject a fake SSH channel at this boundary;
/// neither SOCKS nor WebKit changes the HTTP bytes, TLS SNI or page URL.
@MainActor
struct ArtifactProxyTunnel {
    let run: (NWConnection, Data) async throws -> Void
    let close: () async -> Void
}

@MainActor @Observable
final class ArtifactThroughHostProxy {
    typealias OpenTunnel = @MainActor (ArtifactsSOCKSEndpoint) async throws -> ArtifactProxyTunnel
    let hostID: String
    let credentials = ArtifactsSOCKSCredentials(username: UUID().uuidString, password: UUID().uuidString)
    let websiteDataStore: WKWebsiteDataStore
    private(set) var port: UInt16 = 0
    private(set) var isRunning = false
    var isStopped: Bool { stopped }
    private var allowed: Set<ArtifactsSOCKSEndpoint> = []
    @ObservationIgnored private var revoked: Set<ArtifactsSOCKSEndpoint> = []
    @ObservationIgnored private let listener = ArtifactEphemeralListener()
    @ObservationIgnored private let openTunnel: OpenTunnel
    @ObservationIgnored private var startTask: Task<Void, Error>?
    @ObservationIgnored private var acceptTask: Task<Void, Never>?
    @ObservationIgnored private var connections: [UUID: NWConnection] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var destinations: [UUID: ArtifactsSOCKSEndpoint] = [:]
    @ObservationIgnored private var tunnelClosures: [UUID: () async -> Void] = [:]
    @ObservationIgnored private var stopped = false

    init(hostID: String, openTunnel: @escaping OpenTunnel) {
        self.hostID = hostID
        self.openTunnel = openTunnel
        websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.dataStoreID(hostID: hostID))
    }

    static func dataStoreID(hostID: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("tessera-through-host:" + hostID).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func setAllowed(_ endpoints: Set<ArtifactsSOCKSEndpoint>) {
        let changed = allowed.symmetricDifference(endpoints)
        revoked.formUnion(allowed.subtracting(endpoints))
        revoked.subtract(endpoints)
        allowed = endpoints
        // Drop keep-alive/WebSocket connections when their route changes.
        for (id, destination) in destinations where changed.contains(destination) {
            connections[id]?.cancel()
            tasks[id]?.cancel()
            if let close = tunnelClosures.removeValue(forKey: id) { Task { await close() } }
        }
    }

    func start() async throws {
        guard !stopped else { throw CancellationError() }
        if isRunning { return }
        if let startTask { try await startTask.value; return }
        let task = Task { @MainActor in
            let bound = try await listener.listen(preferredPort: 0)
            guard !Task.isCancelled, !stopped else { listener.stop(); throw CancellationError() }
            port = bound.port
            var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!))
            proxy.allowFailover = false
            proxy.applyCredential(username: credentials.username, password: credentials.password)
            // Do not depend on matchDomains suffix semantics for exact origins.
            // CONNECT for a destination the user has revoked fails closed.
            websiteDataStore.proxyConfigurations = [proxy]
            isRunning = true
            acceptTask = Task { @MainActor [weak self] in
                do {
                    for try await accepted in bound.connections {
                        guard let self, self.isRunning, self.connections.count < 128 else {
                            accepted.connection.cancel(); continue
                        }
                        self.accept(accepted.connection)
                    }
                } catch { }
                self?.stop()
            }
        }
        startTask = task
        do { try await task.value; startTask = nil }
        catch { startTask = nil; stop(); throw error }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        isRunning = false
        port = 0
        // No web view in this store may silently fall back to direct on a
        // dead carrier: retain a dead loopback proxy until its model is evicted.
        listener.stop()
        startTask?.cancel()
        acceptTask?.cancel()
        for task in tasks.values { task.cancel() }
        for connection in connections.values { connection.cancel() }
        for close in tunnelClosures.values { Task { await close() } }
        tunnelClosures.removeAll()
        tasks.removeAll(); connections.removeAll(); destinations.removeAll()
    }

    private func accept(_ local: NWConnection) {
        let id = UUID()
        connections[id] = local
        tasks[id] = Task { @MainActor [weak self] in
            guard let self else { local.cancel(); return }
            defer { local.cancel(); self.connections[id] = nil; self.tasks[id] = nil; self.destinations[id] = nil }
            let timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { local.cancel(); self?.tasks[id]?.cancel() }
            }
            defer { timeout.cancel() }
            do {
                try await ArtifactProxyIO.ready(local)
                var state = ArtifactsSOCKSState()
                while self.isRunning {
                    let received = try await ArtifactProxyIO.receive(local)
                    guard !received.data.isEmpty else { return }
                    let config = ArtifactsSOCKSConfiguration(allowed: Array(self.allowed), credentials: self.credentials, nonAllowed: .direct)
                    let step = ArtifactsSOCKS.step(state: state, input: Array(received.data), configuration: config, revoked: self.revoked)
                    state = step.state
                    if let destination = step.destination { self.destinations[id] = destination }
                    if !step.output.isEmpty { try await ArtifactProxyIO.send(local, Data(step.output)) }
                    if step.close { return }
                    guard let destination = step.destination, let route = step.route else {
                        if received.complete { return }
                        continue
                    }
                    guard !Task.isCancelled else { return }
                    let tunnel: ArtifactProxyTunnel
                    do {
                        if route == .throughHost {
                            guard self.allowed.contains(destination) else { throw CancellationError() }
                            tunnel = try await self.openTunnel(destination)
                        } else {
                            tunnel = try await ArtifactProxyIO.direct(destination)
                        }
                    } catch {
                        try? await ArtifactProxyIO.send(local, Data(ArtifactsSOCKS.reply(success: false)))
                        return
                    }
                    guard self.isRunning, !Task.isCancelled,
                          route == .throughHost ? self.allowed.contains(destination)
                              : !self.allowed.contains(destination) && !self.revoked.contains(destination) else {
                        await tunnel.close()
                        return
                    }
                    self.tunnelClosures[id] = tunnel.close
                    timeout.cancel()
                    do {
                        try await ArtifactProxyIO.send(local, Data(ArtifactsSOCKS.reply(success: true)))
                        try await withTaskCancellationHandler {
                            try await tunnel.run(local, Data(step.payload))
                        } onCancel: { local.cancel() }
                    } catch { }
                    if let close = self.tunnelClosures.removeValue(forKey: id) { await close() }
                    return
                }
            } catch { }
        }
    }
}

/// Socket-only adapter. SOCKS syntax, canonicalization and routing live in core.
enum ArtifactProxyIO {
    private static let queue = DispatchQueue(label: "com.bambouville.Tessera.artifact-proxy", qos: .userInitiated)

    static func ready(_ connection: NWConnection) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let waiter = ArtifactProxyReadyWaiter(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: waiter.finish(nil)
                    case let .failed(error), let .waiting(error): waiter.finish(error)
                    case .cancelled: waiter.finish(CancellationError())
                    default: break
                    }
                }
                connection.start(queue: queue)
                if Task.isCancelled { connection.cancel() }
            }
        } onCancel: { connection.cancel() }
    }

    static func receive(_ connection: NWConnection) async throws -> (data: Data, complete: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data ?? Data(), complete)) }
            }
        }
    }

    static func send(_ connection: NWConnection, _ data: Data?, complete: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, isComplete: complete, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    @MainActor static func direct(_ destination: ArtifactsSOCKSEndpoint) async throws -> ArtifactProxyTunnel {
        let remote = NWConnection(host: NWEndpoint.Host(destination.host), port: NWEndpoint.Port(rawValue: destination.port)!, using: .tcp)
        do { try await ready(remote) } catch { remote.cancel(); throw error }
        return ArtifactProxyTunnel(run: { local, initial in
            try await pumpDirect(local, remote: remote, initial: initial)
        }, close: { remote.cancel() })
    }

    private static func pumpDirect(_ local: NWConnection, remote: NWConnection, initial: Data) async throws {
        try await withTaskCancellationHandler {
            if !initial.isEmpty { try await send(remote, initial) }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await relay(local, to: remote) }
                group.addTask { try await relay(remote, to: local) }
                do { while let _ = try await group.next() {} }
                catch { local.cancel(); remote.cancel(); group.cancelAll(); throw error }
            }
        } onCancel: { local.cancel(); remote.cancel() }
    }

    private static func relay(_ source: NWConnection, to destination: NWConnection) async throws {
        while !Task.isCancelled {
            let input = try await receive(source)
            if !input.data.isEmpty { try await send(destination, input.data) }
            if input.complete { try await send(destination, nil, complete: true); return }
        }
        throw CancellationError()
    }

    @MainActor static func ssh(_ remote: NIOAsyncChannel<ByteBuffer, ByteBuffer>) -> ArtifactProxyTunnel {
        ArtifactProxyTunnel(run: { local, initial in
            try await pumpSSH(local, remote: remote, initial: initial)
        }, close: { try? await remote.channel.close().get() })
    }

    private static func pumpSSH(_ local: NWConnection, remote: NIOAsyncChannel<ByteBuffer, ByteBuffer>, initial: Data) async throws {
        try await remote.executeThenClose { inbound, outbound in
            if !initial.isEmpty { try await outbound.write(ByteBuffer(bytes: initial)) }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    while !Task.isCancelled {
                        let input = try await receive(local)
                        if !input.data.isEmpty { try await outbound.write(ByteBuffer(bytes: input.data)) }
                        if input.complete { outbound.finish(); return }
                    }
                    throw CancellationError()
                }
                group.addTask {
                    for try await bytes in inbound { try await send(local, Data(bytes.readableBytesView)) }
                    try await send(local, nil, complete: true)
                    // Mirrors the forwarding pump's bounded half-close drain.
                    try? await Task.sleep(for: .seconds(1))
                    local.cancel()
                }
                do { while let _ = try await group.next() {} }
                catch { local.cancel(); try? await remote.channel.close().get(); group.cancelAll(); throw error }
            }
        }
    }
}

private final class ArtifactProxyReadyWaiter: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
}
