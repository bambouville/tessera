package com.bambouville.tessera.networking

import com.bambouville.tessera.core.bridge.SharedSSHAgent
import com.bambouville.tessera.security.SSHAgentApprovalGate
import com.bambouville.tessera.security.SSHAgentRequestLease
import com.bambouville.tessera.security.SSHAgentDebugTrace
import java.io.Closeable
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.TimeUnit
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import net.schmizz.sshj.common.Message
import net.schmizz.sshj.common.Buffer
import net.schmizz.sshj.common.SSHPacket
import net.schmizz.sshj.connection.Connection
import net.schmizz.sshj.connection.ConnectionException
import net.schmizz.sshj.connection.channel.OpenFailException
import net.schmizz.sshj.connection.channel.direct.Session
import net.schmizz.sshj.connection.channel.direct.SessionChannel
import net.schmizz.sshj.connection.channel.forwarded.AbstractForwardedChannel
import net.schmizz.sshj.connection.channel.forwarded.ForwardedChannelOpener

private const val agentChannelType = "auth-agent@openssh.com"

/** Attached only to the final route, and requested only by its shell channel. */
class SSHAgentForwarding(
    private val owner: String,
    private val respond: suspend (String, ByteArray, () -> Boolean, SSHAgentRequestLease) -> ByteArray,
) : Closeable {
    // Held privately: modules that depend on this one see no SSHJ type.
    private val opener = object : ForwardedChannelOpener {
        override fun getChannelType(): String = agentChannelType
        override fun handleOpen(packet: SSHPacket) = this@SSHAgentForwarding.handleOpen(packet)
    }
    private val lock = Any()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val channels = linkedSetOf<AgentChannel>()
    private var connection: Connection? = null
    private var abortConnection: (() -> Unit)? = null
    private var accepted = false
    private var retired = false
    private val maximumChannels = SharedSSHAgent.limits().channels

    internal fun attachToConnection(connection: Connection, abortConnection: () -> Unit) {
        synchronized(lock) {
            check(this.connection == null && !retired)
            this.connection = connection
            this.abortConnection = abortConnection
        }
        synchronized(connection) { connection.attach(opener) }
    }

    internal val isAccepted: Boolean get() = synchronized(lock) { accepted }

    internal fun forwardingAccepted() { synchronized(lock) { if (!retired) accepted = true } }

    internal fun openSession(connection: Connection, abortConnection: () -> Unit): Session {
        attachToConnection(connection, abortConnection)
        val session = AgentSessionChannel(connection)
        try {
            session.open()
            if (session.requestForwarding()) {
                forwardingAccepted()
            } else {
                close()
            }
            return session
        } catch (failure: Throwable) {
            close()
            cleanup.launch { runCatching { session.close() } }
            throw failure
        }
    }

    internal fun handleOpen(packet: SSHPacket) {
        val connection = checkNotNull(connection)
        // A readable sender permits a channel-scoped refusal, even if the
        // remaining header is malformed. Only a missing sender kills the route.
        val sender = try { packet.readUInt32().toInt() }
        catch (_: Buffer.BufferException) { throw ConnectionException("Missing SSH agent sender channel") }
        val header = parseAgentOpenRemainder(sender, packet)
        if (header == null || header.maximumPacket == 0L) {
            refuseOpen(connection, sender, OpenFailException.Reason.ADMINISTRATIVELY_PROHIBITED, "Invalid SSH agent channel open")
            return
        }
        val allowed = synchronized(lock) { accepted && !retired && channels.size < maximumChannels }
        if (!allowed) {
            refuseOpen(connection, header.sender, OpenFailException.Reason.ADMINISTRATIVELY_PROHIBITED,
                "SSH agent forwarding unavailable")
            return
        }
        val channelOwner = "$owner/${UUID.randomUUID()}"
        val permit = SSHAgentApprovalGate.shared.reserveChannel()
        if (permit == null) {
            refuseOpen(connection, header.sender, OpenFailException.Reason.RESOURCE_SHORTAGE, "SSH agent device limit")
            return
        }
        val channel = try {
            AgentChannel(connection, header) { SSHAgentApprovalGate.shared.cancel(channelOwner) }
        } catch (_: Exception) {
            SSHAgentApprovalGate.shared.releaseChannel(permit)
            refuseOpen(connection, header.sender, OpenFailException.Reason.RESOURCE_SHORTAGE, "SSH agent channel unavailable")
            return
        }
        val reserved = synchronized(lock) {
            if (retired || !accepted || channels.size >= maximumChannels) false else { channels += channel; true }
        }
        if (!reserved) {
            try { refuseOpen(connection, header.sender, OpenFailException.Reason.ADMINISTRATIVELY_PROHIBITED, "SSH agent channel limit") }
            finally { channel.retireLocally(); SSHAgentApprovalGate.shared.releaseChannel(permit) }
            return
        }
        startOwnedAgentChannel(scope, channel, SSHAgentApprovalGate.shared, permit,
            abortSocket = { abortConnection?.invoke(); close() },
            retired = { synchronized(lock) { channels.remove(channel) } }) {
            serveAgent(channel.inputStream, channel.outputStream, channelOwner,
                beginWrite = channel::beginWrite, beginFailureWrite = channel::beginFailureWrite, endWrite = channel::endWrite,
                expireIncompleteFrame = { /* Worker completion closes the confirmed child first. */ },
                abortWrite = {
                    channel.abortOutput()
                    cleanup.launch { abortConnection?.invoke() }
                }) { body, lease ->
                val active = { !channel.inputEnded.get() && !channel.closed.get() && synchronized(lock) { !retired } }
                if (active()) respond(channelOwner, body, active, lease) else SharedSSHAgent.failure()
            }
        }
    }

    private fun refuseOpen(connection: Connection, sender: Int, reason: OpenFailException.Reason, message: String) {
        // A transport write failure cannot turn an ordinary channel refusal into
        // an uncaught opener exception on SSHJ's reader thread.
        runCatching { connection.transport.write(agentOpenFailure(sender, reason, message)) }
            .onFailure { cleanup.launch { abortConnection?.invoke() } }
    }

    override fun close() {
        val closing = synchronized(lock) {
            if (retired) return
            retired = true
            accepted = false
            channels.toList()
        }
        closing.forEach { it.abortOutput() }
        SSHAgentApprovalGate.shared.cancel(owner)
        scope.cancel()
        // SSHJ close can wait for the peer for 30s. Never charge that to Main.
        // Keep this retired opener as a rejection sentinel until the connection
        // dies or a replacement attaches. Forgetting it would route late agent
        // opens through SSHJ's malformed unknown-type failure encoder.
        cleanup.launch { closing.forEach { it.abortOutput() } }
    }

    private class AgentSessionChannel(connection: Connection) : SessionChannel(connection) {
        fun requestForwarding(): Boolean {
            val reply = sendChannelRequest("auth-agent-req@openssh.com", true, Buffer.PlainBuffer())
            val accepted = try { reply.tryAwait(15, TimeUnit.SECONDS) } catch (_: ConnectionException) { false }
            if (!accepted && !reply.inError()) throw ConnectionException("SSH agent request timed out")
            return accepted
        }
    }
    internal class AgentChannel(connection: Connection, header: AgentOpenHeader,
                                private val gate: SSHAgentApprovalGate = SSHAgentApprovalGate.shared,
                                private val onEnd: () -> Unit) : AbstractForwardedChannel(
        connection, agentChannelType, header.sender, header.window, header.maximumPacket, "", 0,
    ) {
        private val aborted = AtomicBoolean(false)
        private val registrationLock = Any()
        val confirmed = AtomicBoolean(false)
        override fun confirm() {
            // Pair registration with retirement. super.confirm attaches before a
            // blocking write, so a late start could otherwise reattach after forget.
            synchronized(registrationLock) {
                check(!aborted.get())
                conn.attach(this)
            }
            trans.write(newBuffer(Message.CHANNEL_OPEN_CONFIRMATION).putUInt32(id.toLong())
                .putUInt32(localWinSize).putUInt32(localMaxPacketSize.toLong()))
            if (!aborted.get()) { openEvent.set(); confirmed.set(true) }
        }
        private data class WriteAuthority(val lease: SSHAgentRequestLease, val failureOnly: Boolean)
        @Volatile private var writeAuthority: WriteAuthority? = null
        override fun isOpen(): Boolean = !aborted.get() &&
            (writeAuthority?.let { if (it.failureOnly) gate.isFailureReplyInFlight(it.lease) else gate.isAuthorised(it.lease) } != false) && super.isOpen()
        fun beginWrite(lease: SSHAgentRequestLease) { writeAuthority = WriteAuthority(lease, false) }
        fun beginFailureWrite(lease: SSHAgentRequestLease) { writeAuthority = WriteAuthority(lease, true) }
        fun endWrite() { writeAuthority = null }
        fun abortOutput() { aborted.set(true) }
        fun canCloseGracefully(): Boolean = confirmed.get() && !aborted.get()
        fun isRegistered(): Boolean = conn.get(id) === this
        fun retireLocally() {
            synchronized(registrationLock) { abortOutput(); conn.forget(this) }
            // finishOff signals an event sharing SSHJ's openCloseLock. Never
            // make permit release depend on that signal or a blocked writer.
            agentChannelCloser.launch { finishOff() }
        }
        val inputEnded = AtomicBoolean(false)
        val closed = AtomicBoolean(false)
        @Volatile private var work: Job? = null
        fun attach(job: Job) { work = job; if (closed.get()) job.cancel() }
        override fun eofInputStreams() {
            inputEnded.set(true)
            onEnd()
            super.eofInputStreams()
        }
        override fun closeAllStreams() {
            closed.set(true)
            work?.cancel()
            onEnd()
            super.closeAllStreams()
        }
    }

    companion object {
        private val cleanup = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
}

internal fun agentOpenFailure(sender: Int, reason: OpenFailException.Reason, description: String): SSHPacket =
    SSHPacket(Message.CHANNEL_OPEN_FAILURE).putUInt32FromInt(sender).putUInt32(reason.code.toLong())
        .putString(description).putString("")

internal data class AgentOpenHeader(val sender: Int, val window: Long, val maximumPacket: Long)

/** SSHJ already consumed the channel type string; agent opens have no payload. */
internal fun parseAgentOpen(packet: SSHPacket): AgentOpenHeader? = try {
    parseAgentOpenRemainder(packet.readUInt32().toInt(), packet)
} catch (_: Buffer.BufferException) { null }

private fun parseAgentOpenRemainder(sender: Int, packet: SSHPacket): AgentOpenHeader? = try {
    AgentOpenHeader(sender, packet.readUInt32(), packet.readUInt32()).takeIf { packet.available() == 0 }
} catch (_: Buffer.BufferException) { null }

/** Bounded reads and Core framing; one response worker per channel preserves order. */
internal suspend fun serveAgent(input: InputStream, output: OutputStream,
                                owner: String = UUID.randomUUID().toString(),
                                beginWrite: (SSHAgentRequestLease) -> Unit = {},
                                beginFailureWrite: (SSHAgentRequestLease) -> Unit = beginWrite,
                                endWrite: () -> Unit = {},
                                abortWrite: () -> Unit = {},
                                incompleteFrameTimeoutMilliseconds: Long = 30_000,
                                expireIncompleteFrame: () -> Unit = abortWrite,
                                respond: suspend (ByteArray, SSHAgentRequestLease) -> ByteArray) {
    val reader = SharedSSHAgent.FrameReader()
    val gate = SSHAgentApprovalGate.shared
    suspend fun send(frame: ByteArray, lease: SSHAgentRequestLease): Boolean {
        return try {
            var failure = frame.contentEquals(SharedSSHAgent.failure())
            suspend fun deny() = gate.transmitFailure(lease, abortWrite) { fixedFrame ->
                beginFailureWrite(lease)
                output.write(fixedFrame)
                output.flush()
                endWrite()
            }
            var delivered = if (failure) deny() else gate.transmit(lease, abortWrite, abortUnstarted = false) {
                beginWrite(lease)
                output.write(frame)
                output.flush()
                endWrite()
            }
            if (!delivered && !failure) {
                // Revocation may win after response preparation. Deny only if
                // no signature write attached; transmitFailure enforces that.
                failure = true
                delivered = deny()
            }
            SSHAgentDebugTrace.emit(if (delivered) "reply_sent" else "reply_failed", lease, if (failure) 5L else frame.size.toLong())
            delivered
        } catch (_: Exception) { abortWrite(); false }
    }
    suspend fun failure() {
        val lease = gate.reserve(owner) ?: return // No reply started. The owner closes this child.
        try { send(SharedSSHAgent.failure(), lease) } finally { gate.release(lease) }
    }
    val bytes = ByteArray(16 * 1024)
    val reads = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    try {
        coroutineScope<Unit> {
            // Reserve the whole read before starting it. Each queued body owns a
            // device-wide slot until its ordered reply drains or the child closes.
            val requests = Channel<Pair<ByteArray, SSHAgentRequestLease>>(SharedSSHAgent.limits().pendingSigns,
                onUndeliveredElement = { gate.release(it.second) })
            val replyWrite = Mutex()
            val replies = launch {
                for ((frame, lease) in requests) {
                    try {
                        val response = gate.request(lease) { respond(frame, lease) } ?: SharedSSHAgent.failure()
                        replyWrite.withLock {
                            ensureActive()
                            if (!send(response, lease)) this@coroutineScope.cancel()
                        }
                    } finally { gate.release(lease) }
                }
            }
            suspend fun stopUnsentReplies() {
                requests.cancel()
                // Cancelling a submitted write aborts the SSH route. Allow its existing
                // drain deadline to finish, then cancel any unstarted approval.
                replyWrite.withLock { replies.cancel() }
                replies.join()
            }
            var partialDeadline: Long? = null
            try {
                var refused = false
                receive@ while (isActive) {
                    // SSHJ reads may ignore interruption. Never join the blocking read on retirement.
                    val reading = reads.async { runInterruptible { input.read(bytes) } }
                    val count = try {
                        val deadline = partialDeadline
                        if (deadline == null) reading.await() else {
                            val remaining = (deadline - System.nanoTime()) / 1_000_000L
                            withTimeoutOrNull(remaining) { reading.await() } ?: run {
                                expireIncompleteFrame()
                                stopUnsentReplies()
                                throw CancellationException("SSH agent frame incomplete")
                            }
                        }
                    } finally { reading.cancel() }
                    val before = reader.incompleteGeneration
                    val receivedAt = System.nanoTime()
                    val frames = try {
                        if (count < 0) {
                            reader.finish()
                            break
                        }
                        reader.feed(bytes, count)
                    } catch (_: IllegalArgumentException) {
                        refused = true
                        break
                    }
                    if (before != reader.incompleteGeneration) {
                        partialDeadline = reader.incompleteGeneration?.let {
                            receivedAt + incompleteFrameTimeoutMilliseconds * 1_000_000L
                        }
                    }
                    if (frames.isEmpty()) continue
                    val admitted = mutableListOf<Pair<ByteArray, SSHAgentRequestLease>>()
                    for (frame in frames) {
                        val lease = gate.reserve(owner)
                        if (lease == null) {
                            admitted.forEach { gate.release(it.second) }
                            refused = true
                            break@receive
                        }
                        SSHAgentDebugTrace.emit("received", lease, frame.size.toLong())
                        admitted += frame to lease
                    }
                    for (request in admitted) check(requests.trySend(request).isSuccess)
                }
                if (refused) {
                    stopUnsentReplies()
                    failure()
                } else {
                    requests.close()
                    replies.join()
                }
            } finally {
                requests.cancel()
                replies.cancel()
                gate.cancel(owner)
            }
        }
    } finally { reads.cancel() }
}

/** Install completion ownership before confirmation can register or block. */
internal fun startOwnedAgentChannel(
    scope: CoroutineScope, channel: SSHAgentForwarding.AgentChannel, gate: SSHAgentApprovalGate, permit: UUID,
    abortSocket: () -> Unit, retired: () -> Unit = {}, confirmationTimeoutMilliseconds: Long = 15_000,
    closeTimeoutMilliseconds: Long = 15_000, serve: suspend () -> Unit,
): Job {
    val worker = scope.launch(start = CoroutineStart.LAZY) {
        try {
            confirmAgentChannel(channel, confirmationTimeoutMilliseconds)
            serve()
        } catch (_: Exception) { /* Completion below always owns retirement. */ }
    }
    worker.invokeOnCompletion {
        agentChannelCloser.launch {
            try {
                retireAgentChannel(close = channel::close, registered = channel::isRegistered,
                    forceRetire = channel::retireLocally, dropConnection = abortSocket,
                    timeoutMilliseconds = closeTimeoutMilliseconds, graceful = channel.canCloseGracefully())
            } finally {
                if (!channel.isRegistered()) { gate.releaseChannel(permit); retired() }
            }
        }
    }
    channel.attach(worker)
    worker.start()
    return worker
}

/** Called only inside a worker whose retirement callback is already installed. */
internal suspend fun confirmAgentChannel(channel: SSHAgentForwarding.AgentChannel, timeoutMilliseconds: Long = 15_000) {
    val confirming = agentChannelCloser.async { runInterruptible(Dispatchers.IO) { channel.confirm() } }
    try { withTimeout(timeoutMilliseconds) { confirming.await() } }
    finally { confirming.cancel() }
}

/** One unanswered CLOSE (N=1) retires locally and drops the owning route. */
internal suspend fun retireAgentChannel(
    close: () -> Unit, registered: () -> Boolean, forceRetire: () -> Unit,
    dropConnection: () -> Unit, timeoutMilliseconds: Long = 15_000, graceful: Boolean = true,
) {
    // SSHJ can wait on a non-interruptible channel lock. The deadline must not
    // be a child of that blocking call, otherwise timeout waits for it too.
    if (graceful) {
        val closing = agentChannelCloser.async { runInterruptible(Dispatchers.IO) { close() } }
        try { withTimeout(timeoutMilliseconds) { closing.await() } }
        catch (_: Exception) { /* Registration below is the authoritative result. */ }
        finally { closing.cancel() }
    }
    if (registered() || !graceful) {
        try { dropConnection() } finally { forceRetire() }
    }
}

private val agentChannelCloser = CoroutineScope(SupervisorJob() + Dispatchers.IO)
