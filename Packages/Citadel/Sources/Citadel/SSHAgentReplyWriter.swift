import NIOCore
import NIOSSH

/// Event-loop confined. One bounded reply, including bytes waiting inside NIOSSH.
/// Local child CLOSE alone does not purge pending SSH-window writes.
public final class SSHAgentReplyWriter {
    public static let maximumFrameBytes = 256 * 1024 + 4
    private let channel: Channel
    private let timeout: TimeAmount
    private let abortTransport: (Channel) -> Void
    private var waiting: EventLoopPromise<Void>?
    private var frame: ByteBuffer?
    private var permitted: (@Sendable () -> Bool)?
    private var submitted = false
    private var aborting = false
    private var deadline: Scheduled<Void>?
    public var isPending: Bool { waiting != nil }

    public init(channel: Channel, timeout: TimeAmount = .seconds(5),
                abortTransport: @escaping (Channel) -> Void = { channel in
                    SSHAgentReplyWriter.abortConnection(for: channel)
                }) {
        self.channel = channel
        self.timeout = timeout
        self.abortTransport = abortTransport
    }

    /// Reach the real transport even when the final SSH connection is tunneled.
    public static func abortConnection(for channel: Channel) {
        var transport = channel
        while let parent = transport.parent { transport = parent }
        transport.close(promise: nil)
    }

    public func waitUntilWritable() -> EventLoopFuture<Void> {
        start(frame: nil, permitted: { true })
    }

    public func write(_ frame: ByteBuffer, permitted: @escaping @Sendable () -> Bool) -> EventLoopFuture<Void> {
        guard frame.readableBytes <= Self.maximumFrameBytes else {
            return channel.eventLoop.makeFailedFuture(ChannelError.operationUnsupported)
        }
        return start(frame: frame, permitted: permitted)
    }

    private func start(frame: ByteBuffer?, permitted: @escaping @Sendable () -> Bool) -> EventLoopFuture<Void> {
        channel.eventLoop.preconditionInEventLoop()
        guard !aborting, waiting == nil else { return channel.eventLoop.makeFailedFuture(ChannelError.operationUnsupported) }
        let promise = channel.eventLoop.makePromise(of: Void.self)
        waiting = promise
        self.frame = frame
        self.permitted = permitted
        submitted = false
        deadline = channel.eventLoop.scheduleTask(in: timeout) { [weak self] in self?.abort() }
        resume()
        return promise.futureResult
    }

    public func resume() {
        channel.eventLoop.preconditionInEventLoop()
        guard waiting != nil, !submitted else { return }
        guard permitted?() == true else { abort(); return }
        guard channel.isActive else { inactive(); return }
        guard channel.isWritable else { return }
        guard let frame else { finish(.success(())); return }
        submitted = true
        self.frame = nil
        let promise = channel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { [weak self] result in
            guard let self, self.waiting != nil else { return }
            if self.permitted?() != true { self.abort(); return }
            if case .failure = result { self.abort(); return }
            self.finish(result)
        }
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(frame),
            authorization: .init(permitted: permitted ?? { false })), promise: promise)
    }

    /// Cancellation while submitted must discard bytes queued below this handler.
    public func abort() {
        channel.eventLoop.preconditionInEventLoop()
        guard !aborting else { return }
        aborting = true
        abortTransport(channel)
        finish(.failure(ChannelError.ioOnClosedChannel))
    }

    public func inactive() { finish(.failure(ChannelError.ioOnClosedChannel)) }

    private func finish(_ result: Result<Void, Error>) {
        guard let promise = waiting else { return }
        waiting = nil
        frame = nil
        permitted = nil
        submitted = false
        deadline?.cancel()
        deadline = nil
        promise.completeWith(result)
    }
}
