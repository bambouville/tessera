import Citadel
import Foundation
import NIO
import NIOCore
import NIOSSH

public enum DirectTCPIPError: Error {
    case originatorAddressFailed
    case channelOpenFailed(underlying: Error)
    case asyncWrapFailed(underlying: Error)
}

// Opens a direct-tcpip SSH channel through client to (remoteHost, remotePort)
// and returns it wrapped as NIOAsyncChannel<ByteBuffer, ByteBuffer> for
// ergonomic async iteration / writing. Caller is responsible for closing.
public func openDirectTCPIP(
    over client: SSHClient,
    remoteHost: String,
    remotePort: UInt16,
    debugID: UUID? = nil
) async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
    let logID = debugID.map { String($0.uuidString.prefix(8)) } ?? "unknown"
    DiagnosticLogStore.appendForwarding("direct-tcpip open begin id=\(logID) targetPort=\(remotePort)")

    let originatorAddress: SocketAddress
    do {
        originatorAddress = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
    } catch {
        DiagnosticLogStore.appendForwarding("direct-tcpip originator failed id=\(logID) error='\(error)'")
        throw DirectTCPIPError.originatorAddressFailed
    }

    let settings = SSHChannelType.DirectTCPIP(
        targetHost: remoteHost,
        targetPort: Int(remotePort),
        originatorAddress: originatorAddress
    )

    let channel: Channel
    do {
        channel = try await awaitCancellableDirectTCPIPOpen({ retainChild in
            client.createDirectTCPIPChannelFuture(using: settings) { child in
                // The initializer runs before the server confirms the open.
                // Retain it now so cancellation can close a withheld open.
                retainChild(child)
                return child.eventLoop.makeSucceededVoidFuture()
            }
        }, close: { $0.close(promise: nil) })
    } catch {
        DiagnosticLogStore.appendForwarding("direct-tcpip open failed id=\(logID) targetPort=\(remotePort) error='\(error)'")
        if error is CancellationError { throw error }
        throw DirectTCPIPError.channelOpenFailed(underlying: error)
    }

    do {
        // `wrappingChannelSynchronously` precondition-fails if not running
        // on the channel's event loop. `makeCompletedFuture(withResultOf:)`
        // executes the closure on the CALLING thread (not the EL), so we
        // need `submit { ... }` which actually schedules onto the EL.
        let asyncChannel = try await withTaskCancellationHandler {
            let wrapped = try await channel.eventLoop.submit {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            }.get()
            try Task.checkCancellation()
            return wrapped
        } onCancel: { channel.close(promise: nil) }

        DiagnosticLogStore.appendForwarding("direct-tcpip open ok id=\(logID) targetPort=\(remotePort)")
        return asyncChannel
    } catch {
        DiagnosticLogStore.appendForwarding("direct-tcpip async-wrap failed id=\(logID) error='\(error)'")
        // Do not await the close: an open SSH child's close completes only when
        // the peer answers, and a stalled peer would hang this (often cancelled)
        // caller until the carrier ends.
        channel.close(promise: nil)
        if error is CancellationError { throw error }
        throw DirectTCPIPError.asyncWrapFailed(underlying: error)
    }
}

/// NIO's Future.get() does not observe task cancellation. Resume the waiter
/// independently of the open promise, close the initialized child immediately,
/// and close any child or successful result delivered after cancellation.
/// Generic only so a never-confirming fake can exercise the same boundary.
func awaitCancellableDirectTCPIPOpen<Value>(
    _ begin: @escaping @Sendable (@escaping @Sendable (Value) -> Void) -> EventLoopFuture<Value>,
    close: @escaping @Sendable (Value) -> Void
) async throws -> Value {
    let pending = DirectTCPIPPendingOpen<Value>(close: close)
    let value = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard pending.install(continuation) else { return }
            begin { pending.retainChild($0) }.whenComplete { pending.complete($0) }
        }
    } onCancel: { pending.cancel() }
    // Cancellation may race a successful completion just before resumption.
    if Task.isCancelled { close(value); throw CancellationError() }
    return value
}

private final class DirectTCPIPPendingOpen<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let close: @Sendable (Value) -> Void
    private var continuation: CheckedContinuation<Value, Error>?
    private var child: Value?
    private var cancelled = false

    init(close: @escaping @Sendable (Value) -> Void) { self.close = close }

    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func retainChild(_ value: Value) {
        lock.lock()
        let shouldClose = cancelled
        if !shouldClose { child = value }
        lock.unlock()
        if shouldClose { close(value) }
    }

    func complete(_ result: Result<Value, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        child = nil
        let shouldClose = cancelled
        lock.unlock()
        if shouldClose, case let .success(value) = result { close(value) }
        continuation?.resume(with: result)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let child = self.child
        self.child = nil
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        if let child { close(child) }
        continuation?.resume(throwing: CancellationError())
    }
}
