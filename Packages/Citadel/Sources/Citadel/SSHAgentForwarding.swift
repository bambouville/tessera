import NIOCore
import NIOConcurrencyHelpers
import NIOSSH

/// A single shell's forwarding capability. Install before requesting it; only
/// the server's success event authorizes inbound opens. Never reuse on reconnect.
public final class SSHAgentForwarding: Sendable {
    public typealias Initializer = @Sendable (Channel) -> EventLoopFuture<Void>
    private struct State {
        var accepted = false
        var retired = false
        var channels: [ObjectIdentifier: Channel] = [:]
    }
    private static let admittedChannels = NIOLockedValueBox<Set<ObjectIdentifier>>([])
    private let state = NIOLockedValueBox(State())
    private let maximumChannels: Int
    private let initialize: Initializer

    public init(maximumChannels: Int, initialize: @escaping Initializer) {
        self.maximumChannels = max(0, min(maximumChannels, 4))
        self.initialize = initialize
    }

    public var isAccepted: Bool { state.withLockedValue { $0.accepted } }

    internal func accepted() {
        state.withLockedValue { if !$0.retired { $0.accepted = true } }
    }

    public func retire() {
        let channels = state.withLockedValue { state -> [Channel] in
            state.retired = true
            state.accepted = false
            let channels = Array(state.channels.values)
            return channels
        }
        // A replacement shell must not reset the cap while old channels await
        // an uncooperative peer's CLOSE. Abort the real connection immediately.
        for channel in channels { SSHAgentReplyWriter.abortConnection(for: channel) }
    }

    internal func open(_ channel: Channel) -> EventLoopFuture<Void> {
        let id = ObjectIdentifier(channel)
        let allowed = state.withLockedValue { state -> Bool in
            guard state.accepted, !state.retired, state.channels.count < maximumChannels else { return false }
            let deviceAllowed = Self.admittedChannels.withLockedValue { channels -> Bool in
                guard channels.count < 4, !channels.contains(id) else { return false }
                channels.insert(id)
                return true
            }
            guard deviceAllowed else { return false }
            state.channels[id] = channel
            return true
        }
        guard allowed else { return channel.eventLoop.makeFailedFuture(CitadelError.unsupported) }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.state.withLockedValue { _ = $0.channels.removeValue(forKey: id) }
            Self.admittedChannels.withLockedValue { _ = $0.remove(id) }
        }
        return channel.setOption(SSHChildChannelOptions.agentForwardingBuffering, value: true).flatMap {
            self.initialize(channel)
        }
    }
}

/// No other want-reply request may precede this handler's request on the child.
/// Consuming its reply prevents an agent acknowledgement looking like shell success.
internal final class SSHAgentRequestHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private let forwarding: SSHAgentForwarding
    private var reply: EventLoopPromise<Bool>?
    private var timeout: Scheduled<Void>?

    init(forwarding: SSHAgentForwarding, reply: EventLoopPromise<Bool>) {
        self.forwarding = forwarding
        self.reply = reply
    }

    func handlerAdded(context: ChannelHandlerContext) {
        timeout = context.eventLoop.scheduleTask(in: .seconds(15)) { [weak self] in
            self?.finish(.failure(ChannelError.connectTimeout(.seconds(15))))
            context.close(promise: nil)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard reply != nil else { context.fireUserInboundEventTriggered(event); return }
        if event is ChannelSuccessEvent {
            forwarding.accepted()
            finish(.success(true))
        } else if event is ChannelFailureEvent {
            finish(.success(false))
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(ChannelError.ioOnClosedChannel))
        forwarding.retire()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error))
        forwarding.retire()
        context.fireErrorCaught(error)
    }

    func finish(_ result: Result<Bool, Error>) {
        guard let reply else { return }
        self.reply = nil
        timeout?.cancel()
        timeout = nil
        if case .success(true) = result {} else { forwarding.retire() }
        reply.completeWith(result)
    }
}

extension SSHClient {
    internal func requestAgentForwarding(_ forwarding: SSHAgentForwarding, on channel: Channel) async throws {
        session.inboundChannelHandler.installAgentForwarding(forwarding)
        session.channel.closeFuture.whenComplete { [weak forwarding] _ in forwarding?.retire() }
        try await withTaskCancellationHandler {
            _ = try await channel.eventLoop.flatSubmit {
                let reply = channel.eventLoop.makePromise(of: Bool.self)
                let handler = SSHAgentRequestHandler(forwarding: forwarding, reply: reply)
                return channel.pipeline.addHandler(handler, position: .first).flatMap {
                    channel.triggerUserOutboundEvent(SSHChannelRequestEvent.AgentForwardingRequest())
                }.flatMap { reply.futureResult }.flatMapErrorThrowing { error in
                    handler.finish(.failure(error))
                    throw error
                }
            }.get()
        } onCancel: {
            forwarding.retire()
            channel.close(promise: nil)
        }
    }
}
