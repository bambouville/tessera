import Citadel
import Foundation
import NIOCore
import NIOSSH
import TesseraCore

/// One serial worker per agent channel; device-wide synchronous admission also
/// bounds frames waiting behind that worker. Overflow fails and closes the
/// channel, cancelling its pending replies instead of accumulating placeholders.
final class SSHAgentChannelHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData
    typealias Tracker = @MainActor @Sendable (SSHAgentTicket, SSHAgentSnapshot, UUID?, SSHAgentAdmission) -> Bool
    typealias Snapshot = @MainActor @Sendable () async -> SSHAgentSnapshot?
    private struct Job {
        let request: SSHAgentRequest?
        let ticket: SSHAgentTicket
    }
    private let trackAuthority: Tracker
    var hasPendingReply: Bool { writingReply }
    private let admission: SSHAgentAdmission
    private var readScheduled = false
    private let owner: UUID
    private let snapshot: Snapshot
    private var reader = SSHAgentFrameReader()
    private var jobs: [Job] = []
    private var worker: Task<Void, Never>?
    private var ended = false
    private var writer: SSHAgentReplyWriter?
    private var waitingForWritable = false
    private var writingReply = false
    private var closeAfterReply = false
    private var closeDeadline: Scheduled<Void>?

    init(owner: UUID, admission: SSHAgentAdmission = .shared,
         trackAuthority: @escaping Tracker = { ticket, snapshot, keyID, admission in
             SSHAgentDeviceStore.shared.track(ticket, snapshot: snapshot, keyID: keyID, admission: admission)
         }, snapshot: @escaping Snapshot) {
        self.owner = owner
        self.admission = admission
        self.trackAuthority = trackAuthority
        self.snapshot = snapshot
    }

    func handlerAdded(context: ChannelHandlerContext) {
        writer = SSHAgentReplyWriter(channel: context.channel)
        context.channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in self.readIfReady(context) }
    }
    func channelActive(context: ChannelHandlerContext) {
        // NIOSSH publishes the peer's zero-window writability after activation.
        context.eventLoop.execute { self.readIfReady(context) }
        context.fireChannelActive()
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        writer?.resume()
        startWorker(context)
        readIfReady(context)
        context.fireChannelWritabilityChanged()
    }
    private func readIfReady(_ context: ChannelHandlerContext) {
        guard !readScheduled else { return }
        guard canRead(context.channel) else { return }
        readScheduled = true
        context.eventLoop.execute {
            self.readScheduled = false
            guard self.canRead(context.channel) else { return }
            context.read()
        }
    }

    private func canRead(_ channel: Channel) -> Bool {
        !ended && !closeAfterReply && channel.isActive && (channel.isWritable || worker != nil)
    }

    private func rejectInput(_ context: ChannelHandlerContext) {
        // The current reply already owns a drain deadline. Do not abort its
        // whole route because a subsequent request on this child was refused.
        if writingReply { closeAfterReply = true } else { failAndClose(context) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !ended, !closeAfterReply else { return }
        let input = unwrapInboundIn(data)
        guard input.type == .channel, case .byteBuffer(let bytes) = input.data else {
            rejectInput(context)
            return
        }
        do {
            try reader.append(Data(bytes.readableBytesView)) { body in
                guard !ended, !closeAfterReply else { return }
                guard let ticket = admission.reserve(owner: owner) else {
                    rejectInput(context)
                    return
                }
                let job = Job(request: SSHAgentRequest.parse(body), ticket: ticket)
                jobs.append(job)
                ticket.onCancel { [weak self] in
                    context.eventLoop.execute { [weak self] in self?.cancel(job, context: context) }
                }
            }
            if !ended, reader.pendingByteCount == 0 {
                context.triggerUserOutboundEvent(SSHAgentFrameBoundary(), promise: nil)
            }
            startWorker(context)
            readIfReady(context)
        } catch { rejectInput(context) }
    }

    private func startWorker(_ context: ChannelHandlerContext) {
        guard !ended, worker == nil, !writingReply, !waitingForWritable, let job = jobs.first else {
            readIfReady(context)
            return
        }
        guard context.channel.isWritable else {
            waitingForWritable = true
            writer?.waitUntilWritable().whenComplete { [weak self] result in
                guard let self else { return }
                self.waitingForWritable = false
                if case .success = result { self.startWorker(context) }
                else { self.end() }
            }
            return
        }
        admission.workStarted(job.ticket)
        let snapshot = self.snapshot
        let admission = self.admission
        let tracker = self.trackAuthority
        let channel = context.channel
        let task = Task { [weak self] in
            let response = await Self.respond(job, snapshot: snapshot, admission: admission, tracker: tracker)
            channel.eventLoop.execute { [weak self] in
                admission.workFinished(job.ticket)
                let frame = job.ticket.isValid ? response : SSHAgentResponse.failure
                self?.complete(job, frame: frame, context: context)
            }
        }
        worker = task
        job.ticket.onCancel { task.cancel() }
    }

    private func cancel(_ job: Job, context: ChannelHandlerContext) {
        guard !ended, jobs.first?.ticket.id == job.ticket.id else { return }
        if writingReply || waitingForWritable {
            writer?.abort()
            end()
        } else {
            worker?.cancel()
            complete(job, frame: SSHAgentResponse.failure, context: context)
        }
    }

    private func complete(_ job: Job, frame: Data, context: ChannelHandlerContext) {
        guard !ended, !writingReply, jobs.first?.ticket.id == job.ticket.id else { return }
        worker = nil
        writingReply = true
        var buffer = context.channel.allocator.buffer(capacity: frame.count)
        buffer.writeBytes(frame)
        let isFailure = frame == SSHAgentResponse.failure
        let ticket = job.ticket
        writer?.write(buffer, permitted: { isFailure || ticket.isValid }).whenComplete { [weak self] result in
            guard let self else { return }
            if case .failure = result { self.end(); return }
            admission.release(job.ticket)
            guard !self.ended, self.jobs.first?.ticket.id == job.ticket.id else { return }
            self.jobs.removeFirst()
            self.writingReply = false
            if self.closeAfterReply { self.failAndClose(context) } else { self.startWorker(context) }
        }
    }

    private static func respond(_ job: Job, snapshot: @escaping Snapshot, admission: SSHAgentAdmission, tracker: Tracker) async -> Data {
        switch job.request {
        case nil, .unsupported?: return SSHAgentResponse.failure
        default: break
        }
        guard job.ticket.isValid, let current = await snapshot() else { return SSHAgentResponse.failure }
        switch job.request {
        case .identities?:
            guard current.policy.refusal == nil,
                  await tracker(job.ticket, current, nil, admission) else { return SSHAgentResponse.failure }
            guard job.ticket.isValid else { return SSHAgentResponse.failure }
            return SSHAgentResponse.identities(current.policy.identities(current.keys.map(\.identity)))
        case .sign(let publicKey, let data, let flags)?:
            guard current.policy.signingRefusal(publicKey: publicKey, flags: flags,
                    identities: current.keys.map(\.identity), pendingSigns: 0) == nil,
                  let key = current.keys.first(where: { $0.identity.publicKey == publicKey && $0.identity.allowed }) else {
                return SSHAgentResponse.failure
            }
            guard await tracker(job.ticket, current, UUID(uuidString: key.identity.id), admission) else { return SSHAgentResponse.failure }
            let stillAllowed: @MainActor @Sendable () async -> Bool = {
                guard job.ticket.isValid, let fresh = await snapshot(), fresh.keys.contains(where: {
                    $0.identity.id == key.identity.id && $0.identity.publicKey == key.identity.publicKey &&
                    $0.identity.allowed && $0.algorithm == key.algorithm && $0.secureEnclave == key.secureEnclave
                }) else { return false }
                return fresh.policy.signingRefusal(publicKey: publicKey, flags: flags,
                    identities: fresh.keys.map(\.identity), pendingSigns: 0) == nil
            }
            let reason = Self.reason(current, key: key, data: data)
            guard let authorization = await SSHAgentApprovalGate.shared.approve(ticket: job.ticket, reason: reason,
                                                                               stillAllowed: stillAllowed) else {
                return SSHAgentResponse.failure
            }
            defer { authorization.context.invalidate() }
            guard await stillAllowed(), !Task.isCancelled else { return SSHAgentResponse.failure }
            let signature = await Task.detached {
                try? KeyStore.agentSignature(for: key, data: data, authorization: authorization)
            }.value
            guard job.ticket.isValid, !Task.isCancelled, await stillAllowed(), let signature,
                  let algorithm = SSHAgentKeyAlgorithm.parse(publicKey: publicKey) else { return SSHAgentResponse.failure }
            return SSHAgentResponse.signature(algorithm: algorithm, signature: signature)
        default:
            return SSHAgentResponse.failure
        }
    }

    private static func reason(_ snapshot: SSHAgentSnapshot, key: SSHAgentKeyDescriptor, data: Data) -> String {
        SSHAgentPrompt.lines(hostName: snapshot.hostName, address: snapshot.address,
                             keyName: key.identity.name, purpose: SSHAgentSignPurpose.classify(data)).map { line in
            switch line.kind {
            case .host:
                let name = line.name ?? "", address = line.address ?? ""
                return String(localized: "Host: \(name) (\(address))")
            case .key:
                let name = line.name ?? ""
                return String(localized: "Key: \(name)")
            case .hostClaim:
                let peer = line.peerText ?? ""
                let purpose: String
                switch line.purpose {
                case "userAuthentication": purpose = String(localized: "Sign in as \(peer)")
                case "sshSignature": purpose = String(localized: "Sign Data (\(peer))")
                default: purpose = String(localized: "Sign Unrecognised Data")
                }
                return String(localized: "Host says: \(purpose)")
            }
        }.joined(separator: "\n")
    }

    private func end() {
        guard !ended else { return }
        ended = true
        worker?.cancel()
        worker = nil
        for job in jobs { job.ticket.cancel() }
        writer?.inactive()
    }
    private func failAndClose(_ context: ChannelHandlerContext) {
        guard !ended else { return }
        let pendingWrite = writingReply
        // Even an emergency failure owns a slot until channel teardown.
        if jobs.isEmpty, let ticket = admission.reserve(owner: owner) {
            jobs.append(Job(request: .unsupported, ticket: ticket))
        }
        end()
        if pendingWrite {
            writer?.abort()
        } else {
            // Best effort only; teardown never awaits a flow-controlled failure.
            if !jobs.isEmpty, context.channel.isWritable {
                var buffer = context.channel.allocator.buffer(capacity: 5)
                buffer.writeBytes(SSHAgentResponse.failure)
                context.writeAndFlush(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: nil)
            }
            context.close(promise: nil)
            watchClose(context)
        }
    }
    private func watchClose(_ context: ChannelHandlerContext) {
        guard closeDeadline == nil else { return }
        closeDeadline = context.eventLoop.scheduleTask(in: .seconds(15)) {
            SSHAgentReplyWriter.abortConnection(for: context.channel)
        }
        context.channel.closeFuture.whenComplete { [weak self] result in
            self?.closeDeadline?.cancel()
            if case .failure = result { SSHAgentReplyWriter.abortConnection(for: context.channel) }
        }
    }
    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        let undelivered = writingReply || waitingForWritable
        end()
        if undelivered {
            writer?.abort()
            if let promise { context.channel.closeFuture.cascade(to: promise) }
        } else {
            watchClose(context)
            context.close(mode: mode, promise: promise)
        }
    }
    func channelInactive(context: ChannelHandlerContext) {
        closeDeadline?.cancel()
        end()
        for job in jobs { admission.release(job.ticket) }
        jobs.removeAll()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // NIOSSH retains errored channel IDs until peer CLOSE. Drop on the first
        // error so a peer cannot accumulate tombstones by withholding CLOSE.
        end()
        writer?.abort()
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed { failAndClose(context) }
        else { context.fireUserInboundEventTriggered(event) }
    }
}
