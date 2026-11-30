package com.bambouville.tessera.networking

import java.io.Closeable
import java.io.InputStream
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.withContext
import net.schmizz.sshj.SSHClient
import net.schmizz.sshj.connection.channel.direct.PTYMode
import net.schmizz.sshj.connection.channel.direct.Session
import net.schmizz.sshj.connection.channel.TesseraChannelCancellation
import net.schmizz.sshj.connection.channel.OpenFailException
import net.schmizz.sshj.connection.ConnectionException
import net.schmizz.sshj.transport.TransportException

private const val RAW_COMMAND_WORKER_MILLIS = 30_000L
private const val RAW_COMMAND_CLEANUP_MILLIS = 3_000L

/** Keep the caller's single-flight lane until both the child and I/O worker finish.
 * A broken SSH close may outlive the bounded fence; it must not block all future reads.
 */
internal suspend fun <T> awaitRawCommandCleanup(
    worker: Deferred<T>,
    cleanupScope: CoroutineScope,
    timeoutMillis: Long = RAW_COMMAND_CLEANUP_MILLIS,
    workerTimeoutMillis: Long = RAW_COMMAND_WORKER_MILLIS,
    close: suspend (cancelled: Boolean) -> Unit,
): T {
    var completed = false
    try {
        // join's deadline does not cover stream EOF or a stuck SSHJ worker.
        // Convert our deadline to an ordinary read failure so polling can retry.
        val result = withTimeoutOrNull(workerTimeoutMillis) { Result.success(worker.await()) }
            ?: throw IOException("SSH command timed out")
        completed = true
        return result.getOrThrow()
    } finally {
        val cleanup = cleanupScope.async(Dispatchers.IO) { runCatching { close(!completed) } }
        withContext(NonCancellable) {
            withTimeoutOrNull(timeoutMillis) {
                cleanup.await()
                worker.join()
            }
        }
    }
}

/**
 * One authenticated final SSH route and the bounded channels opened through it.
 *
 * The owner deliberately hides SSHJ from feature modules. A terminal, tmux
 * control client, SFTP client, or projector exec stream is a child channel of
 * the same authenticated route; closing one child never closes the user's
 * other channels. Closing the owner retires its transports and every child.
 */
class SshRouteOwner internal constructor(
    private val finalClient: SSHClient,
    private val routeResources: List<Closeable>,
    /** Which remote filesystem this reaches: see [AndroidSshBackend.routeIdentity]. */
    val routeIdentity: String,
) : Closeable {
    /** A route whose identity nothing keys on, as unit tests build it. */
    internal constructor(finalClient: SSHClient, routeResources: List<Closeable>) : this(finalClient, routeResources, "")

    private val lifecycleLock = Any()
    private val children = linkedSetOf<Closeable>()
    private var closed = false
    @Volatile private var shellAgentForwarding: SSHAgentForwarding? = null

    // Sessions forward over the route they run on. Without this, every SSH and
    // SSH+tmux session refused forwarding as a "shared SSH route"; the
    // controller detaches its listeners before it closes the route.
    private val forwardingRuntimeFactory = AuthenticatedForwardingRuntimeFactory(finalClient)

    /** Live child count, unlike the endpoint's lifetime count of open attempts. */
    val activeExecChannels: Int
        get() = synchronized(lifecycleLock) { children.count { it is SshExecStream || it is RawCommandChannel } }

    val isConnected: Boolean
        get() = synchronized(lifecycleLock) { !closed && finalClient.isConnected && finalClient.isAuthenticated }

    suspend fun openTerminal(
        columns: Int,
        rows: Int,
        closeRouteOnClose: Boolean = false,
        routeMarker: String? = null,
        agentForwarding: SSHAgentForwarding? = null,
    ): SshTerminalConnection = acquireSshResource {
        require(columns >= 4 && rows >= 4)
        require(routeMarker == null || ROUTE_MARKER.matches(routeMarker))
        shellAgentForwarding?.close()
        shellAgentForwarding = agentForwarding
        val session = agentForwarding?.openSession(finalClient.connection, ::abortAgentRoute) ?: finalClient.startSession()
        try {
            // LC_* is accepted by the common OpenSSH AcceptEnv policy. Servers
            // that reject it simply leave raw-PTY Agent actions unavailable;
            // no terminal input is used to manufacture proof.
            val acceptedRouteMarker = routeMarker?.takeIf {
                runCatching { session.setEnvVar("LC_TESSERA_ROUTE", it) }.isSuccess
            }
            session.allocatePTY(
                "xterm-256color",
                columns,
                rows,
                0,
                0,
                emptyMap<PTYMode, Int>(),
            )
            val shell = session.startShell()
            register(
                SshTerminalConnection(
                    owner = this@SshRouteOwner,
                    session = session,
                    shell = shell,
                    forwardingRuntimeFactory = forwardingRuntimeFactory,
                    closeRouteOnClose = closeRouteOnClose,
                    routeMarker = acceptedRouteMarker,
                    agentForwarding = agentForwarding,
                ),
            )
        } catch (failure: Throwable) {
            agentForwarding?.close()
            runCatching { session.close() }
            throw failure
        }
    }

    suspend fun openTmux(
        sessionTarget: String,
        preserveInitialGeometry: Boolean = false,
        closeRouteOnClose: Boolean = false,
        moshViewSession: Boolean = false,
        commandTransform: (String) -> String = { it },
        agentForwarding: SSHAgentForwarding? = null,
    ): SshTmuxConnection = acquireSshResource {
        val forwarding = agentForwarding.takeUnless { moshViewSession }
        shellAgentForwarding?.close()
        shellAgentForwarding = forwarding
        val session = forwarding?.openSession(finalClient.connection, ::abortAgentRoute) ?: finalClient.startSession()
        try {
            val commandText = tmuxControlCommand(sessionTarget, preserveInitialGeometry, moshViewSession,
                forwarding?.isAccepted, commandTransform)
            require(commandText.isNotBlank() && commandText.length <= MAX_REMOTE_COMMAND_LENGTH)
            // tmux -CC calls tcgetattr and therefore refuses a non-PTY channel.
            session.allocatePTY("xterm-256color", 80, 24, 0, 0, emptyMap<PTYMode, Int>())
            val command = session.exec(commandText)
            register(
                SshTmuxConnection(
                    owner = this@SshRouteOwner,
                    session = session,
                    command = command,
                    forwardingRuntimeFactory = forwardingRuntimeFactory,
                    closeRouteOnClose = closeRouteOnClose,
                    agentForwarding = forwarding,
                ),
            )
        } catch (failure: Throwable) {
            forwarding?.close()
            runCatching { session.close() }
            throw failure
        }
    }

    suspend fun openFiles(closeRouteOnClose: Boolean = false): SshFileConnection = acquireSshResource {
        val sftp = finalClient.newSFTPClient()
        try {
            register(SshFileConnection(this@SshRouteOwner, sftp, closeRouteOnClose, forwardingRuntimeFactory))
        } catch (failure: Throwable) {
            runCatching { sftp.close() }
            throw failure
        }
    }

    /**
     * Executes one bounded bootstrap/cleanup command on this already
     * authenticated route. Mosh retains the route so an explicit disconnect
     * can retire its exact detached server without asking the Android
     * Keystore to authorize a second SSH authentication.
     */
    suspend fun executeBoundedCommand(commandText: String): SshCommandTranscript =
        withContext(Dispatchers.IO) {
            require(commandText.isNotBlank() && commandText.length <= MAX_BOUND_COMMAND_LENGTH)
            val session = finalClient.startSession()
            try {
                val command = session.exec(commandText)
                try {
                    coroutineScope {
                        val standardOutput = async(Dispatchers.IO) {
                            command.inputStream.readBoundedCommandOutput()
                        }
                        val standardError = async(Dispatchers.IO) {
                            command.errorStream.readBoundedCommandOutput()
                        }
                        command.join(BOUND_COMMAND_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                        if (command.exitStatus == null) command.close()
                        val output = standardOutput.await()
                        val error = standardError.await()
                        check(!output.overflowed && !error.overflowed) {
                            "SSH command transcript exceeds limit"
                        }
                        SshCommandTranscript(
                            standardOutput = output.text,
                            standardError = error.text,
                            exitStatus = command.exitStatus,
                        )
                    }
                } finally {
                    runCatching { command.close() }
                }
            } finally {
                runCatching { session.close() }
            }
        }

    /** Raw stdout for framed binary protocols; stderr is drained independently. Never dials. */
    suspend fun executeRawCommand(commandText: String, maximumBytes: Int, stdin: ByteArray? = null): SshRawCommandResult {
        require(commandText.isNotBlank() && commandText.length <= MAX_BOUND_COMMAND_LENGTH)
        require(maximumBytes in 1..524288) // bounded document snapshot/load frames (up to 262149 bytes)
        require(stdin == null || stdin.size <= 1048576)
        currentCoroutineContext().ensureActive()
        val child = register(RawCommandChannel())
        // SSHJ waits separately for OPEN and exec acknowledgements. Run them
        // inside the same deadline as I/O and publish the session before exec.
        val worker = rawCommandCleanup.async {
            val session = finalClient.startSession()
            if (!child.attach(session)) {
                runCatching { session.close() }
                throw CancellationException("SSH command no longer admitted")
            }
            val command = session.exec(commandText)
            if (!child.attachCommand(command)) {
                if (command !== session) runCatching { command.close() }
                throw CancellationException("SSH command no longer admitted")
            }
            coroutineScope {
                val output = async(Dispatchers.IO) { command.inputStream.readRawBounded(maximumBytes) }
                val error = async(Dispatchers.IO) { command.errorStream.readRawBounded(16384) }
                val input = async(Dispatchers.IO) {
                    if (stdin != null) command.outputStream.use { it.write(stdin); it.flush() }
                }
                input.await()
                val stdout = output.await()
                val stderr = error.await()
                command.join()
                SshRawCommandResult(stdout.first, stderr.first, command.exitStatus, stdout.second)
            }
        }
        return awaitRawCommandCleanup(worker, rawCommandCleanup) { cancelled -> child.finish(cancelled) }
    }

    private inner class RawCommandChannel : Closeable {
        private var closed = false
        private var session: Session? = null
        private var command: Session.Command? = null
        private val finished = CompletableDeferred<Unit>()

        @Synchronized fun attach(value: Session): Boolean {
            if (closed) return false
            session = value
            return true
        }

        @Synchronized fun attachCommand(value: Session.Command): Boolean {
            if (closed) return false
            command = value
            return true
        }

        suspend fun finish(cancelled: Boolean) {
            close(cancelled)
            finished.await()
        }

        override fun close() = close(terminate = false)

        private fun close(terminate: Boolean) {
            val (opened, exec) = synchronized(this) {
                if (closed) return
                closed = true
                session to command
            }
            try {
                // SSHJ's SessionChannel also implements Command while exec is
                // awaiting its acknowledgement. Signals stay on this channel.
                val active = exec ?: opened as? Session.Command
                if (terminate && active != null) {
                    runCatching { TesseraChannelCancellation.terminate(active, false) }
                    runCatching { active.join(250, TimeUnit.MILLISECONDS) }
                    runCatching { TesseraChannelCancellation.terminate(active, true) }
                }
                if (exec != null && exec !== opened) runCatching { exec.close() }
                runCatching { opened?.close() }
            } finally {
                release(this)
                finished.complete(Unit)
            }
        }
    }

    private fun InputStream.readRawBounded(limit: Int): Pair<ByteArray, Boolean> {
        val output = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(4096)
        var capped = false
        while (true) {
            val count = read(buffer)
            if (count < 0) break
            val remaining = limit - output.size()
            if (remaining > 0) output.write(buffer, 0, minOf(count, remaining))
            if (count > remaining) capped = true
        }
        return output.toByteArray() to capped
    }

    /**
     * Opens a non-PTY exec channel on this authenticated route. The command is
     * intentionally a single safe executable token; structured projector
     * requests belong on stdin rather than in a shell command string.
     */
    suspend fun execute(request: SshExecRequest): SshExecStream = acquireSshResource(dispose = { it.cancel() }) {
        val session = finalClient.startSession()
        try {
            val command = session.exec(request.remoteCommand)
            register(SshExecStream(this@SshRouteOwner, session, command, request))
        } catch (failure: Throwable) {
            runCatching { session.close() }
            throw failure
        }
    }

    internal fun release(child: Closeable) {
        synchronized(lifecycleLock) { children.remove(child) }
    }

    internal fun abortAgentRoute() {
        // A final client can be tunneled. Closing the outer real socket first
        // avoids SSHJ graceful-close locks and wakes every hop's transport.
        routeResources.filterIsInstance<SSHClient>().forEach { client ->
            runCatching { client.socket?.close() }
        }
        agentRouteCleanup.launch { close() }
    }

    override fun close() {
        shellAgentForwarding?.close()
        shellAgentForwarding = null
        val toClose = synchronized(lifecycleLock) {
            if (closed) return
            closed = true
            children.toList().also { children.clear() }
        }
        // Whole-route retirement must unblock child readers first. Waiting
        // for each child's CLOSE acknowledgement on a blackholed socket can
        // otherwise cost the SSH timeout once per child before disconnecting
        // the transport. Child-only close/cancel still preserves the route.
        routeResources.asReversed().forEach { resource -> runCatching { resource.close() } }
        toClose.asReversed().forEach { child -> runCatching { child.close() } }
    }

    private fun <T : Closeable> register(child: T): T {
        val closeImmediately = synchronized(lifecycleLock) {
            if (closed) true else {
                children += child
                false
            }
        }
        if (closeImmediately) {
            child.close()
            throw SshRouteClosedException()
        }
        return child
    }

    private fun InputStream.readBoundedCommandOutput(): BoundedCommandOutput {
        val output = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(4_096)
        var overflowed = false
        while (true) {
            val count = read(buffer)
            if (count < 0) break
            val remaining = MAX_BOUND_COMMAND_OUTPUT_BYTES - output.size()
            if (remaining > 0) output.write(buffer, 0, minOf(count, remaining))
            if (count > remaining) overflowed = true
        }
        return BoundedCommandOutput(output.toByteArray().decodeToString(), overflowed)
    }

    private data class BoundedCommandOutput(val text: String, val overflowed: Boolean)

    private companion object {
        val rawCommandCleanup = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        // Up to three 64 KiB optional shell fields, including nested quote expansion.
        const val MAX_REMOTE_COMMAND_LENGTH = 4 * 1_024 * 1_024
        const val MAX_BOUND_COMMAND_LENGTH = MAX_REMOTE_COMMAND_LENGTH
        const val MAX_BOUND_COMMAND_OUTPUT_BYTES = 128 * 1_024
        const val BOUND_COMMAND_TIMEOUT_SECONDS = 120L
        val ROUTE_MARKER = Regex("[A-Fa-f0-9-]{36}")
    }
}

/** Host-provided exception messages can contain private paths or command text. */
fun sshExecFailureCode(failure: Throwable): String = when (failure) {
    is OpenFailException -> "OpenFailException:${failure.reason.name}"
    else -> failure::class.java.simpleName
}

/** Policy rejections do not become an SSH authentication/reconnect loop. */
fun sshExecFailureNeedsNewRoute(failure: Throwable): Boolean = when (failure) {
    is OpenFailException -> failure.reason == OpenFailException.Reason.RESOURCE_SHORTAGE ||
        failure.reason == OpenFailException.Reason.CONNECT_FAILED
    is ConnectionException, is TransportException, is java.io.IOException -> true
    else -> false
}

/** Fixed remote programs admitted on an authenticated route. */
enum class SshRemoteOperation {
    AGENT_HOST,
    AGENT_PROJECT,
    AGENT_LAUNCH,
    AGENT_PROVE,
    /** Runs a core-generated integration payload through a fixed POSIX shell. */
    AGENT_INTEGRATION_SHELL,
}

/** A bounded, shell-injection-resistant remote exec request. */
data class SshExecRequest(
    val operation: SshRemoteOperation,
    val maxStdinBytes: Int = DEFAULT_MAX_STDIN_BYTES,
    val maxStdoutBytes: Int = DEFAULT_MAX_OUTPUT_BYTES,
    val maxStderrBytes: Int = DEFAULT_MAX_ERROR_BYTES,
) {
    init {
        val streamLimit = if (operation == SshRemoteOperation.AGENT_INTEGRATION_SHELL) {
            MAX_STREAM_BYTES
        } else {
            MAX_AGENT_STREAM_BYTES
        }
        require(maxStdinBytes in 1..MAX_STDIN_BYTES) { "invalid stdin limit" }
        require(maxStdoutBytes in 1..streamLimit) { "invalid stdout limit" }
        require(maxStderrBytes in 1..streamLimit) { "invalid stderr limit" }
        require(maxStdoutBytes <= streamLimit - maxStderrBytes) {
            "combined exec stream limits exceed the core payload ceiling"
        }
    }

    companion object {
        const val DEFAULT_MAX_STDIN_BYTES = 262_144
        const val DEFAULT_MAX_OUTPUT_BYTES = 262_144
        const val DEFAULT_MAX_ERROR_BYTES = 16_384
        const val MAX_STDIN_BYTES = 33_554_432
        const val MAX_AGENT_STREAM_BYTES = 1_048_576
        // Three integration config snapshots are base64-framed and may each
        // expand a valid 1 MiB file beyond the ordinary Agent payload ceiling.
        const val MAX_STREAM_BYTES = 8_388_608
    }

    /** Fixed install paths; no caller data is interpolated into a shell command. */
    internal val remoteCommand: String
        get() = when (operation) {
            SshRemoteOperation.AGENT_HOST -> "\"\$HOME/.config/tessera/tessera-agent-host\" connect --stdio --runtime-base \"\$HOME/.config/tessera/agent-host\" --context-from-hello"
            SshRemoteOperation.AGENT_PROJECT -> "\$HOME/.config/tessera/tessera-agent-project"
            SshRemoteOperation.AGENT_LAUNCH -> "\$HOME/.config/tessera/tessera-agent-launch"
            SshRemoteOperation.AGENT_PROVE -> "\$HOME/.config/tessera/tessera-agent-prove"
            // This is the only shell-bearing operation. Its script travels on
            // bounded stdin from the shared core command builder, never from
            // a remote-command string supplied by feature or UI code.
            SshRemoteOperation.AGENT_INTEGRATION_SHELL -> "/bin/sh -s"
        }
}

data class SshExecExitStatus(val code: Int?)

/** A channel was asked of a route that had already closed. */
class SshRouteClosedException : IllegalStateException("SSH route is closed")

class SshExecStreamLimitExceeded(val stream: String, val limit: Int) : IllegalStateException(
    "$stream exceeded its bounded SSH exec limit",
)

/**
 * Incremental exec I/O. Callers collect stdout/stderr concurrently when the
 * remote program can write both; [cancel] closes this child only, leaving the
 * route, terminal, tmux control client, and SFTP channels alive.
 */
class SshExecStream internal constructor(
    private val owner: SshRouteOwner,
    private val session: Session,
    private val command: Session.Command,
    private val request: SshExecRequest,
) : Closeable {
    private val isClosed = AtomicBoolean(false)
    private val closeFinished = CompletableDeferred<Unit>()
    private var writtenStdinBytes = 0

    fun stdout(): Flow<ByteArray> = boundedChunks(command.inputStream, request.maxStdoutBytes, "stdout")

    fun stderr(): Flow<ByteArray> = boundedChunks(command.errorStream, request.maxStderrBytes, "stderr")

    suspend fun writeStdin(bytes: ByteArray) = withContext(Dispatchers.IO) {
        require(bytes.size <= MAX_STDIN_CHUNK_BYTES) { "stdin chunk exceeds bound" }
        check(!isClosed.get()) { "SSH exec stream is closed" }
        if (bytes.isEmpty()) return@withContext
        synchronized(command.outputStream) {
            val duplex = request.operation == SshRemoteOperation.AGENT_HOST
            require(bytes.size <= if (duplex) 65_540 else request.maxStdinBytes - writtenStdinBytes) { "stdin exceeds bound" }
            command.outputStream.write(bytes)
            command.outputStream.flush()
            if (!duplex) writtenStdinBytes += bytes.size
        }
    }

    suspend fun closeStdin() = withContext(Dispatchers.IO) {
        if (!isClosed.get()) runCatching { command.outputStream.close() }
    }

    suspend fun awaitExit(): SshExecExitStatus = withContext(Dispatchers.IO) {
        command.join()
        SshExecExitStatus(command.exitStatus)
    }

    fun cancel() = close(terminate = true)

    override fun close() = close(terminate = false)

    internal suspend fun awaitClosed() = closeFinished.await()

    private fun close(terminate: Boolean) {
        if (!isClosed.compareAndSet(false, true)) return
        try {
            // Closing an exec channel does not terminate a silent remote child.
            // Request termination on this channel before waiting for its close;
            // no signal targets a PID supplied by the host or another channel.
            if (terminate) {
                runCatching { TesseraChannelCancellation.terminate(command, false) }
                // Give cooperative helpers a brief chance to clean up. Keep the
                // channel open until escalation: after CLOSE a later signal would
                // address a retired channel. KILL remains scoped to this exec.
                runCatching { command.join(CANCEL_GRACE_MILLIS, TimeUnit.MILLISECONDS) }
                runCatching { TesseraChannelCancellation.terminate(command, true) }
            }
            runCatching { command.close() }
            runCatching { session.close() }
            owner.release(this)
        } finally { closeFinished.complete(Unit) }
    }

    private fun boundedChunks(input: InputStream, limit: Int, stream: String): Flow<ByteArray> = flow {
        val buffer = ByteArray(16 * 1024)
        var total = 0
        try {
            while (!isClosed.get()) {
                currentCoroutineContext().ensureActive()
                val count = withContext(Dispatchers.IO) { input.read(buffer) }
                if (count < 0) break
                if (count == 0) continue
                val persistentOutput = request.operation == SshRemoteOperation.AGENT_HOST && stream == "stdout"
                if (!persistentOutput && count > limit - total) {
                    withContext(NonCancellable + Dispatchers.IO) { cancel() }
                    throw SshExecStreamLimitExceeded(stream, limit)
                }
                // Flow backpressure bounds persistent stdout to this 16 KiB
                // chunk; the ingestion decoder separately caps every frame
                // and pending page. A lifetime byte counter would eventually
                // disconnect a healthy long-running subscription.
                if (!persistentOutput) total += count
                emit(buffer.copyOf(count))
            }
        } catch (failure: CancellationException) {
            withContext(NonCancellable + Dispatchers.IO) { cancel() }
            throw failure
        }
    }

    private companion object {
        const val MAX_STDIN_CHUNK_BYTES = 262_144
        const val CANCEL_GRACE_MILLIS = 250L
    }
}

private val agentRouteCleanup = CoroutineScope(SupervisorJob() + Dispatchers.IO)

/** Byte-preserving result; no UTF-8 conversion or stream merging. */
data class SshRawCommandResult(val stdout: ByteArray, val stderr: ByteArray, val exitStatus: Int?, val capped: Boolean)
