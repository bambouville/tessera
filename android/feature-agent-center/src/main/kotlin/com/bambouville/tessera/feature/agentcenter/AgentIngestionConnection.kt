package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.agent.platform.AgentEndpointBinding
import com.bambouville.tessera.agent.platform.AgentEndpointResult
import com.bambouville.tessera.agent.platform.AgentExecRequest
import com.bambouville.tessera.agent.platform.AgentRemoteExecStream
import com.bambouville.tessera.agent.platform.AgentSessionEndpoint
import com.bambouville.tessera.core.bridge.SharedAgentReadStatus
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.selects.select
import org.json.JSONObject

internal class AgentIngestionReadFailure(val status: SharedAgentReadStatus) : IllegalStateException(status.code)

/** The host answered a request with an `error` frame (no read status). Its
 * message stays the bounded diagnostic code, so callers that compare the
 * message (`busy`) are unchanged; callers that must tell a host refusal from
 * a local failure (a closed connection, a stale binding) check the type. */
internal class AgentIngestionRemoteError(code: String) : IllegalStateException(code)

/** Bounded multiplexing only; original page bytes go to the shared Swift
 * decoder/reducer. No provider parsing, lossy numeric conversion, or action
 * authority is implemented in Kotlin. */
internal class AgentIngestionConnection private constructor(
    private val endpoint: AgentSessionEndpoint,
    val binding: AgentEndpointBinding,
    private val stream: AgentRemoteExecStream,
    parent: CoroutineScope,
    private val diagnostics: ((String, Map<String, String>) -> Unit)?,
) : AutoCloseable {
    /** This connection among all this process opened: a host's service
     * epoch outlives its connections, and work done on one can need doing
     * again on the next. */
    val serial: Long = serials.incrementAndGet()
    /** [recordIDs]: each page record's ID by its order. */
    data class Reply(val end: JSONObject, val wire: ByteArray? = null, val inventory: List<JSONObject> = emptyList(),
        val sourceIdentity: String? = null, val firstOrder: String? = null,
        val recordIDs: Map<java.math.BigInteger, String> = emptyMap(),
        /** When the transaction's first frame arrived (System.nanoTime), 0 for single-frame replies. */
        val beganNanos: Long = 0L,
        val timing: ReadTiming = ReadTiming())
    /** A read's wall clock: permit wait plus busy backoff, admission retries,
     * the wait for its first page frame (host queue + read + transit) and the
     * rest of its stream. Content-free. */
    data class ReadTiming(val busyRetries: Int = 0, val queuedNanos: Long = 0L, val hostWaitNanos: Long = 0L,
                          val streamNanos: Long = 0L, val frameBytes: Int = 0)
    sealed interface WatchPage
    object ParkedPage : WatchPage
    data class WindowCommit(val snapshot: JSONObject, val accepted: Boolean, val isCurrent: () -> Boolean = { true },
                            val acknowledged: () -> Unit = {}) : WatchPage
    private class Transaction(val inventoryPage: Boolean) {
        val began = System.nanoTime()
        val bytes = ByteArrayOutputStream()
        var frames = 0
        val inventory = mutableListOf<JSONObject>()
        var sourceIdentity: String? = null
        var firstOrder: String? = null
        val recordIDs = mutableMapOf<java.math.BigInteger, String>()
    }
    private val scope = CoroutineScope(parent.coroutineContext + SupervisorJob(parent.coroutineContext[Job]))
    private val lock = Any()
    private val pending = linkedMapOf<String, CompletableDeferred<Reply>>()
    private class ReadProgress(val thread: String, val idleMillis: Long) {
        var deadlineNanos = System.nanoTime() + idleMillis * 1_000_000
        var sequence = 0uL
        var bytes = 0uL
        var sent = false
        val advanced = Channel<Unit>(Channel.CONFLATED)
    }
    private val readProgress = mutableMapOf<String, ReadProgress>()
    private val pendingThreads = mutableMapOf<String, String>()
    private val reclaimableReads = mutableSetOf<String>()
    private data class SubscriptionRequest(val thread: String, var revoked: Boolean = false)
    private val pendingSubscriptions = mutableMapOf<String, SubscriptionRequest>()
    private val subscribedThreads = mutableSetOf<String>()
    private val pages = linkedMapOf<String, Transaction>() // reader-owned
    private val searches = linkedMapOf<String, Transaction>() // reader-owned
    private val writer = Mutex()
    // A manual read must not cancel a watch transaction already committed by
    // Core but not yet ACKed on the wire. Never block the reader on a request.
    private val pausedWatches = mutableSetOf<String>()
    private val activeWatches = mutableMapOf<String, CompletableDeferred<Unit>>()
    private val activeControls = mutableSetOf<String>()
    private val reads = Semaphore(2)
    private val requests = AtomicInteger()
    private val closed = AtomicBoolean(false)
    private val hello = CompletableDeferred<Reply>()
    @Volatile private var epochValue: String? = null
    val epoch: String get() = checkNotNull(epochValue)
    val isClosed: Boolean get() = closed.get()
    fun canRetire(allowSubscriptions: Boolean): Boolean = requests.get() == 0 && synchronized(lock) {
        activeWatches.isEmpty() && pendingSubscriptions.isEmpty() && (allowSubscriptions || subscribedThreads.isEmpty())
    }
    var contextScope: String? = null; private set
    var supportsPiSessions: Boolean = false; private set
    var supportsOpenCodeSessions: Boolean = false; private set
    var supportsKimiSessions: Boolean = false; private set
    var supportsReadProgress: Boolean = false; private set
    var supportsWarm: Boolean = false; private set
    private var supportsReadTiming = false
    /** The host scans transcripts for a query itself (`search.v1`). */
    var supportsSearch: Boolean = false; private set
    /** The host reads a window page around a search match (`window.seek.v1`). */
    var supportsWindowSeek: Boolean = false; private set
    /** The host lists a thread's user prompts (`prompts.v1`). */
    var supportsPrompts: Boolean = false; private set
    /** Largest viewport this host accepts in `window.ack` (from its hello). */
    var maxWindowSegments: Int = LEGACY_WINDOW_SEGMENTS; private set
    fun supportsProvider(provider: String): Boolean = when (provider) {
        "codex", "claude" -> true
        "pi" -> supportsPiSessions
        "opencode" -> supportsOpenCodeSessions
        "kimi" -> supportsKimiSessions
        else -> false
    }
    @Volatile var onPage: (suspend (String, Reply) -> Boolean)? = null
    @Volatile var wantsWatchPage: (String) -> Boolean = { true }
    @Volatile var onWindowPage: (suspend (String, Reply) -> WatchPage?)? = null
    private val windowLimits = java.util.concurrent.ConcurrentHashMap<String, Int>()
    @Volatile var onClosed: (() -> Unit)? = null
    @Volatile var onResync: (suspend (String, SharedAgentReadStatus?) -> Unit)? = null
    @Volatile var onCapacity: (suspend (String) -> Unit)? = null
    @Volatile var reclaimForWatch: ((String, SharedAgentReadStatus) -> Boolean)? = null
    @Volatile var onReadStatus: (suspend (String, SharedAgentReadStatus) -> Unit)? = null
    @Volatile var onReadComplete: (suspend (String) -> Unit)? = null
    // Latest accepted progress per thread (request id), so a terminal
    // read.complete or resync can end only the preparation it belongs to.
    private data class DisplayedReadProgress(val id: String, val sequence: ULong, val bytes: ULong)
    private val displayedReadProgress = mutableMapOf<String, DisplayedReadProgress>()
    internal fun isSubscribed(thread: String): Boolean = synchronized(lock) { !isClosed && thread in subscribedThreads }

    fun committingWatch(thread: String): Boolean = synchronized(lock) { thread in activeWatches }

    suspend fun awaitWatchCommit(thread: String) { synchronized(lock) { activeWatches[thread] }?.await() }

    private suspend fun finishReadProgress(id: String, thread: String) {
        val finished = synchronized(lock) {
            if (displayedReadProgress[thread]?.id != id) false
            else { displayedReadProgress.remove(thread); true }
        }
        if (finished) onReadComplete?.invoke(thread)
    }

    companion object {
        private val serials = java.util.concurrent.atomic.AtomicLong()
        internal fun validateTransactionFrame(inventoryPage: Boolean, kind: String, frames: Int, bytes: Int, totalBytes: Int) {
            when (kind) {
                "inventory.begin", "inventory.thread", "inventory.end" -> require(inventoryPage)
                "page.begin", "page.record", "page.end" -> require(!inventoryPage)
                else -> error("unknown transaction frame")
            }
            require(frames in 1..(if (inventoryPage) 502 else 102))
            if (kind == "inventory.thread") require(frames <= 501)
            require(bytes in 0..300_000)
            require(totalBytes in 0..1_048_576)
        }

        /** A `search` reply: the host keeps one well under 1 MiB, with a
         * skipped frame for each thread it could not read. */
        internal fun validateSearchFrame(kind: String, frames: Int, bytes: Int) {
            require(kind in setOf("search.begin", "search.record", "search.skipped", "search.end"))
            require(frames in 1..8194 && (kind == "search.begin") == (frames == 1))
            require(bytes in 0..1_048_576)
        }

        internal fun validateHello(value: JSONObject) {
            require(value.opt("v") == 3) // getInt coerces strings and fractions.
            val capabilities = value.getJSONArray("capabilities")
            require((0 until capabilities.length()).any { capabilities.opt(it) == "bounded.windows" })
            require((0 until capabilities.length()).any { capabilities.opt(it) == "window.partitions" })
        }

        internal fun helloSupportsPiSessions(value: JSONObject): Boolean {
            validateHello(value)
            val capabilities = value.getJSONArray("capabilities")
            return (0 until capabilities.length()).any { capabilities.opt(it) == "pi.sessions.v1-v3" }
        }
        internal fun helloSupportsOpenCodeSessions(value: JSONObject): Boolean {
            validateHello(value)
            val capabilities = value.getJSONArray("capabilities")
            return (0 until capabilities.length()).any { capabilities.opt(it) == "opencode.sqlite.v1-v2" }
        }
        internal fun helloSupportsKimiSessions(value: JSONObject): Boolean {
            validateHello(value)
            val capabilities = value.getJSONArray("capabilities")
            return (0 until capabilities.length()).any { capabilities.opt(it) == "kimi.wire.v1.4-v1.5" }
        }

        /** Hosts without `window.capacity.v1` accept four viewport segments.
         * A malformed advertisement (string, fraction, missing) never grows
         * the window: it reads as a legacy host. Core clamps the same range. */
        internal fun helloMaxWindowSegments(value: JSONObject): Int {
            validateHello(value)
            val capabilities = value.getJSONArray("capabilities")
            if ((0 until capabilities.length()).none { capabilities.opt(it) == "window.capacity.v1" }) return LEGACY_WINDOW_SEGMENTS
            val advertised = when (val raw = value.opt("maxWindowSegments")) {
                is Int -> raw.toLong()
                is Long -> raw
                else -> return LEGACY_WINDOW_SEGMENTS
            }
            return advertised.coerceIn(LEGACY_WINDOW_SEGMENTS.toLong(), MAXIMUM_WINDOW_SEGMENTS.toLong()).toInt()
        }

        internal const val LEGACY_WINDOW_SEGMENTS = 4
        internal const val MAXIMUM_WINDOW_SEGMENTS = 64
        private const val INLINE_PARSE_BYTES = 16 * 1024

        suspend fun open(endpoint: AgentSessionEndpoint, scope: CoroutineScope, contextPID: Int? = null, contextScope: String? = null,
                         diagnostics: ((String, Map<String, String>) -> Unit)? = null, speculative: Boolean = false): AgentIngestionConnection {
            val binding = endpoint.ingestionBinding
            val hello = JSONObject().put("kind", "hello").put("id", "hello").put("v", 3)
            if (contextScope != null) {
                require(contextScope.matches(Regex("[0-9a-f]{16}"))); hello.put("contextScope", contextScope)
            } else contextPID?.let { require(it > 1); hello.put("contextPID", it) }
            val opened = endpoint.execute(binding, AgentExecRequest("tessera-agent-host",
                frame(hello), existingCarrierOnly = speculative))
            val stream = (opened as? AgentEndpointResult.Success)?.value ?: run {
                if (!speculative) diagnostics?.invoke("agent_ingestion_open_failed", mapOf("stage" to "exec", "code" to "execUnavailable",
                    "resultType" to opened.javaClass.simpleName, "transport" to binding.transport.name))
                error("execUnavailable")
            }
            val connection = AgentIngestionConnection(endpoint, binding, stream, scope, diagnostics)
            connection.start()
            try {
                val reply = withTimeout(15_000) { connection.hello.await() }
                validateHello(reply.end)
                val selectedScope = reply.end.optString("contextScope").takeIf { it.isNotEmpty() }
                require(selectedScope == null || selectedScope.matches(Regex("[0-9a-f]{16}")))
                require(contextScope == null || contextScope == selectedScope)
                require((contextPID == null && contextScope == null) || selectedScope != null)
                connection.contextScope = selectedScope
                connection.supportsPiSessions = helloSupportsPiSessions(reply.end)
                connection.supportsOpenCodeSessions = helloSupportsOpenCodeSessions(reply.end)
                connection.supportsKimiSessions = helloSupportsKimiSessions(reply.end)
                connection.supportsReadProgress = reply.end.getJSONArray("capabilities").let { values ->
                    (0 until values.length()).any { values.opt(it) == "read.progress.v1" }
                }
                connection.supportsSearch = reply.end.getJSONArray("capabilities").let { values ->
                    (0 until values.length()).any { values.opt(it) == "search.v1" }
                }
                connection.supportsWindowSeek = reply.end.getJSONArray("capabilities").let { values ->
                    (0 until values.length()).any { values.opt(it) == "window.seek.v1" }
                }
                connection.supportsPrompts = reply.end.getJSONArray("capabilities").let { values ->
                    (0 until values.length()).any { values.opt(it) == "prompts.v1" }
                }
                val capabilities = reply.end.getJSONArray("capabilities")
                connection.supportsWarm = (0 until capabilities.length()).any { capabilities.opt(it) == "warm.v1" }
                connection.supportsReadTiming = (0 until capabilities.length()).any { capabilities.opt(it) == "read.timing.v1" }
                connection.maxWindowSegments = helloMaxWindowSegments(reply.end)
                diagnostics?.invoke("agent_ingestion_opened", mapOf("transport" to binding.transport.name,
                    "contextPID" to (contextPID != null).toString(), "reusedScope" to (contextScope != null).toString(), "protocol" to "3",
                    "serviceEpoch" to connection.epoch, "contextScope" to (selectedScope ?: "default"),
                    "maxWindowSegments" to connection.maxWindowSegments.toString()))
                connection.scope.launch {
                    try {
                        while (!connection.isClosed) {
                            delay(10_000)
                            connection.requestNow(JSONObject().put("kind", "heartbeat"), 15_000)
                        }
                    } catch (failure: Throwable) { connection.reportFailure("heartbeat", failure); connection.close() }
                }
                return connection
            } catch (failure: Throwable) { connection.reportFailure("hello", failure); connection.close(); throw failure }
        }

        fun frame(value: JSONObject): ByteArray {
            val bytes = value.toString().encodeToByteArray()
            require(bytes.size in 1..65_536)
            return ByteBuffer.allocate(bytes.size + 4).putInt(bytes.size).put(bytes).array()
        }

        private fun identifier(value: String): Boolean = value.length in 1..128 && value.all {
            it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '_' || it == '-'
        }
    }

    suspend fun request(fields: JSONObject, timeoutMillis: Long = 15_000, beforeWrite: () -> Boolean = { true },
                        onReadRefused: () -> Unit = {}, reclaimWindow: (suspend () -> Boolean)? = null): Reply {
        require(timeoutMillis in 1..15_000)
        if (requests.incrementAndGet() > 16) { requests.decrementAndGet(); error("ingestion request budget") }
        var control: String? = null
        try {
            val kind = fields.getString("kind")
            if (kind in setOf("subscribe", "unsubscribe", "window.release")) {
                val thread = fields.getString("thread")
                synchronized(lock) { check(activeControls.add(thread)) { "controlBusy" } }
                control = thread
            }
            if (kind in setOf("resolve", "inventory", "window.read", "summary", "search")) {
                var attempt = 0
                var queued = 0L
                var reclaimed = false
                // Even under the permit a read can meet `busy`: the host counts
                // this client's pending ACKs and controls against the same two
                // slots while a cold index slice runs. Eight retries, backoff
                // capped at 400 ms (about 2.35 s), outlast several slices.
                val retries = if (kind == "search") 7 else 8
                while (true) {
                    val waited = System.nanoTime()
                    try {
                        return reads.withPermit {
                            val sent = System.nanoTime(); queued += sent - waited
                            val reply = requestNow(fields, timeoutMillis, reclaimWindow != null, beforeWrite)
                            val now = System.nanoTime()
                            val began = reply.beganNanos.takeIf { it >= sent } ?: now
                            reply.copy(timing = ReadTiming(attempt, queued, began - sent, now - began, reply.wire?.size ?: 0))
                        }
                    }
                    catch (failure: IllegalStateException) {
                        // Admission started no work. Yield the permit while a
                        // watch or the other thread's last read drains.
                        if ((failure is AgentIngestionReadFailure || failure is AgentIngestionRemoteError) &&
                            failure.message in setOf("busy", "sourceMissing", "sourceNotAuthorized", "sourceUnavailable",
                                "sourceHandleExpired", "windowCapacity")) onReadRefused()
                        if (failure.message == "windowCapacity" && reclaimWindow != null) {
                            if (!reclaimed && reclaimWindow()) { reclaimed = true; continue }
                            if (failure is AgentIngestionReadFailure) onReadStatus?.invoke(fields.getString("thread"), failure.status)
                        }
                        if (failure.message != "busy" || attempt == retries) throw failure
                        val slept = System.nanoTime()
                        delay(50L shl (if (kind == "search") attempt else minOf(attempt, 3)))
                        attempt++
                        queued += System.nanoTime() - slept
                    }
                }
            }
            return requestNow(fields, timeoutMillis, beforeWrite = beforeWrite)
        } finally {
            control?.let { synchronized(lock) { activeControls.remove(it) } }
            requests.decrementAndGet()
        }
    }

    suspend fun warm(targets: org.json.JSONArray, beforeWrite: () -> Boolean) {
        if (!supportsWarm) return
        requestNow(JSONObject().put("kind", "warm").put("targets", targets).put("recent", if (targets.length() < 2) 1 else 0),
            15_000, beforeWrite = beforeWrite)
    }

    private suspend fun requestNow(fields: JSONObject, timeoutMillis: Long, reclaimCapacity: Boolean = false,
                                   beforeWrite: () -> Boolean = { true }): Reply {
        check(!isClosed && endpoint.isCurrentIngestion(binding))
        val uuid = UUID.randomUUID().toString()
        val id = if (fields.optString("kind") == "window.ack") "window_ack_$uuid" else uuid
        val started = System.nanoTime()
        val deferred = CompletableDeferred<Reply>()
        val wireFields = JSONObject(fields.toString()).put("id", id)
        wireFields.remove("readProgress")
        wireFields.remove("readTiming")
        if (supportsReadTiming && fields.optString("kind") == "window.read") wireFields.put("readTiming", true)
        val thread = fields.optString("thread")
        val progress = if (supportsReadProgress && thread.isNotEmpty() &&
            fields.optString("kind") in setOf("window.read", "summary", "bootstrap", "history", "updates")) {
            wireFields.put("readProgress", true)
            ReadProgress(thread, timeoutMillis)
        } else null
        if (supportsReadProgress && fields.optString("kind") == "subscribe") wireFields.put("readProgress", true)
        val control = fields.optString("kind") in setOf("subscribe", "unsubscribe", "window.release")
        var writeAttempted = false
        var completed = false
        var abandoned = false
        var previousWatchPause: Boolean? = null
        if (fields.optString("kind") == "subscribe" && fields.optString("interest") == "fast")
            wireFields.put("limit", windowLimits[thread] ?: 100)
        synchronized(lock) {
            check(!isClosed); pending[id] = deferred
            pendingThreads[id] = thread
            if (reclaimCapacity) reclaimableReads.add(id)
            if (fields.optString("kind") == "subscribe") pendingSubscriptions[id] = SubscriptionRequest(thread)
            if (progress != null) readProgress[id] = progress
        }
        try {
            suspend fun sendRequest() {
                val watch = synchronized(lock) {
                    when (fields.optString("kind")) {
                        "unsubscribe", "window.release" -> {
                            previousWatchPause = thread in pausedWatches
                            pausedWatches.add(thread)
                            activeWatches[thread]
                        }
                        "subscribe" -> {
                            previousWatchPause = thread in pausedWatches
                            pausedWatches.remove(thread); null
                        }
                        else -> null
                    }
                }
                watch?.await()
                send(frame(wireFields)) {
                    check(beforeWrite()) { "requestDeferred" }
                    writeAttempted = true
                    synchronized(lock) { progress?.sent = true }
                }
            }
            val reply = if (progress == null) {
                withTimeout(timeoutMillis) { sendRequest(); deferred.await() }
            } else {
                withTimeout(timeoutMillis) { sendRequest() }
                awaitProgressRead(deferred, progress)
            }
            return reply.also {
                completed = true
                if (fields.optString("kind") == "window.release") windowLimits.remove(thread)
                if (control) synchronized(lock) {
                    if (fields.optString("kind") != "subscribe") subscribedThreads.remove(thread)
                }
                if (control && fields.optString("kind") != "subscribe") {
                    val watch = synchronized(lock) { displayedReadProgress[thread]?.id?.takeIf { it.startsWith("watch_") } }
                    if (watch != null) finishReadProgress(watch, thread)
                }
            }
        } catch (failure: Throwable) {
            // A cancelled control may already have changed remote ownership.
            // Retire only this duplex child instead of leaving an untracked
            // subscription alive until the whole app is relaunched.
            abandoned = writeAttempted && (failure is CancellationException || !deferred.isCompleted)
            if (control && abandoned) close()
            reportFailure("request", failure, mapOf("request" to id,
                "operation" to fields.optString("kind").takeIf { it in setOf("resolve", "inventory", "window.read", "summary",
                    "subscribe", "unsubscribe", "window.release", "heartbeat", "bootstrap", "history", "receipt.frontier") }.orEmpty(),
                "elapsedMs" to ((System.nanoTime() - started) / 1_000_000).toString()))
            throw failure
        } finally {
            // Unsent cancellation and explicit rejection preserve the prior
            // watch gate while this request still owns activeControls.
            if (control && !completed && !isClosed) previousWatchPause?.let { wasPaused ->
                synchronized(lock) { if (wasPaused) pausedWatches.add(thread) else pausedWatches.remove(thread) }
            }
            synchronized(lock) {
                reclaimableReads.remove(id)
                pending.remove(id); pendingThreads.remove(id); pendingSubscriptions.remove(id); readProgress.remove(id)?.advanced?.close()
            }; deferred.cancel()
            // Timeout/cancellation has no terminal wire reply. End only this
            // request's displayed progress, even in a cancelled caller; a
            // newer read or a typed failure keeps its own presentation.
            withContext(kotlinx.coroutines.NonCancellable) { finishReadProgress(id, thread) }
            if (abandoned && fields.optString("kind") == "window.read" && !isClosed) withContext(kotlinx.coroutines.NonCancellable) {
                try { cancelWindow(id, thread) } catch (_: Throwable) { close() }
            }
        }
    }

    private suspend fun awaitProgressRead(deferred: CompletableDeferred<Reply>, progress: ReadProgress): Reply {
        while (true) {
            if (deferred.isCompleted) return deferred.await()
            val remainingNanos = synchronized(lock) { progress.deadlineNanos - System.nanoTime() }
            val remainingMillis = if (remainingNanos <= 0) 0 else (remainingNanos + 999_999) / 1_000_000
            val reply = try {
                withTimeout(remainingMillis) {
                    select<Reply?> {
                        deferred.onAwait { it }
                        progress.advanced.onReceive { null }
                    }
                }
            } catch (timeout: TimeoutCancellationException) {
                // A progress frame may renew on the reader exactly as this
                // older timer fires. Parent cancellation still wins.
                currentCoroutineContext().ensureActive()
                if (synchronized(lock) { progress.deadlineNanos > System.nanoTime() }) continue
                throw timeout
            }
            if (reply != null) return reply
        }
    }

    suspend fun acknowledgeWindow(reply: Reply, checkpoint: JSONObject) {
        require(checkpoint.getString("epoch") == epoch &&
            checkpoint.getLong("version") == reply.end.getJSONObject("window").getLong("version"))
        val viewport = checkpoint.getJSONArray("viewportSegmentIDs")
        // Never ask a host to retain more pages than its hello accepts.
        require(viewport.length() in 1..maxWindowSegments) { "invalidWindowAck" }
        val thread = reply.end.getString("thread")
        val fields = JSONObject().put("kind", "window.ack").put("thread", thread).put("transaction", reply.end.getString("id"))
            .put("windowVersion", checkpoint.getLong("version")).put("viewport", viewport).put("head", checkpoint.getString("headSegmentID"))
        val ack = requestNow(fields, 15_000).end
        check(ack.optString("kind") == "window.acked" && ack.optString("thread") == thread &&
            ack.getLong("windowVersion") == checkpoint.getLong("version") &&
            ack.getString("liveCursor") == checkpoint.getString("liveCursor")) { "invalidWindowAck" }
    }

    suspend fun cancelUnacknowledgedWindow(reply: Reply, failure: Exception, isCurrent: () -> Boolean) {
        if (isClosed) return
        val thread = reply.end.getString("thread")
        try {
            cancelWindow(reply.end.getString("id"), thread)
            if (!isCurrent()) return
            val status = (failure as? AgentIngestionReadFailure)?.status ?: checkNotNull(SharedAgentReadStatus.decode(
                JSONObject().put("v", 1).put("state", "retryable").put("domain", "host").put("recovery", "retryRead")
                    .put("code", if (failure.message == "busy") "busy" else "windowAckFailed")))
            onResync?.invoke(thread, status)
        } catch (_: Exception) { close() }
    }

    suspend fun releaseWindow(thread: String) {
        val ack = request(JSONObject().put("kind", "window.release").put("thread", thread)).end
        check(ack.getString("kind") == "window.released" && ack.getString("thread") == thread)
    }

    suspend fun cancelWindow(transaction: String, thread: String) {
        send(frame(JSONObject().put("kind", "window.cancel").put("id", UUID.randomUUID().toString())
            .put("thread", thread).put("transaction", transaction)))
    }

    private suspend fun send(bytes: ByteArray, beforeWrite: (() -> Unit)? = null) = writer.withLock {
        check(!isClosed && endpoint.isCurrentIngestion(binding))
        beforeWrite?.invoke()
        stream.send(bytes)
    }

    private fun start() {
        scope.launch {
            try {
                val framer = AgentIngestionFramer()
                stream.stdout.collect { chunk ->
                    check(endpoint.isCurrentIngestion(binding))
                    // UTF-8 validation and JSON parsing are pure and can cost
                    // tens of milliseconds for a full page. Only they leave
                    // the caller's (Main) dispatcher, and only when there is
                    // enough to parse to outweigh the extra dispatch that
                    // small control replies would pay. The collector is still
                    // sequential, so frame order and every protocol state
                    // change below stay exactly where they were.
                    val raws = framer.append(chunk)
                    val frames = if (raws.sumOf { it.size } <= INLINE_PARSE_BYTES) raws.map { it to parseFrame(it) }
                        else withContext(Dispatchers.Default) { raws.map { it to parseFrame(it) } }
                            .also { check(endpoint.isCurrentIngestion(binding)) }
                    for ((raw, value) in frames) receive(raw, value)
                }
                framer.finish()
                if (!isClosed) reportFailure("stdout", IllegalStateException("streamClosed"))
            } catch (failure: Throwable) { reportFailure("decode", failure); close() }
            finally { pages.clear(); close() }
        }
        scope.launch {
            try { stream.stderr.collect { if (it.isNotEmpty()) error("helperStderr") } }
            catch (failure: Throwable) { reportFailure("stderr", failure); close() }
            finally { if (!isClosed) close() }
        }
    }

    private fun parseFrame(raw: ByteArray): JSONObject {
        val text = Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(raw)).toString()
        return JSONObject(text)
    }

    private suspend fun receive(raw: ByteArray, value: JSONObject) {
        val kind = value.getString("kind")
        val incomingEpoch = value.getString("serviceEpoch")
        require(identifier(incomingEpoch))
        if (epochValue == null) {
            require(kind == "hello" && value.getString("id") == "hello")
            epochValue = incomingEpoch; hello.complete(Reply(value)); return
        }
        require(incomingEpoch == epoch)
        if (kind == "read.progress") {
            require(supportsReadProgress)
            val id = value.getString("id")
            val thread = value.getString("thread")
            require(identifier(id) && identifier(thread))
            val sequenceText = value.opt("sequence") as? String ?: error("malformed read progress")
            val bytesText = value.opt("bytesRead") as? String ?: error("malformed read progress")
            val sequence = sequenceText.toULongOrNull()?.takeIf { it.toString() == sequenceText } ?: error("malformed read progress")
            val bytes = bytesText.toULongOrNull()?.takeIf { it.toString() == bytesText } ?: error("malformed read progress")
            val status = checkNotNull(SharedAgentReadStatus.decode(value.getJSONObject("status")))
            require(status.isProgress)
            val accepted = synchronized(lock) {
                val progress = readProgress[id]
                if (progress != null && progress.thread == thread && progress.sent && pending.containsKey(id)) {
                    if (sequence <= progress.sequence || bytes <= progress.bytes) false
                    else {
                        progress.sequence = sequence; progress.bytes = bytes
                        progress.deadlineNanos = System.nanoTime() + progress.idleMillis * 1_000_000
                        progress.advanced.trySend(Unit); true
                    }
                } else if (id.startsWith("watch_") && thread in subscribedThreads && thread !in pausedWatches) {
                    val prior = displayedReadProgress[thread]
                    sequence > 0uL && bytes > 0uL && (prior?.id != id ||
                        (sequence > prior.sequence && bytes > prior.bytes))
                } else false
            }
            if (accepted) {
                synchronized(lock) { displayedReadProgress[thread] = DisplayedReadProgress(id, sequence, bytes) }
                onReadStatus?.invoke(thread, status)
            }
            return
        }
        if (kind == "read.complete") {
            require(supportsReadProgress)
            val id = value.getString("id")
            val thread = value.getString("thread")
            require(identifier(id) && identifier(thread) && id.startsWith("watch_"))
            // Only the watch whose progress is displayed can end it; a stale
            // or foreign completion changes no cursor, ACK or status.
            if (synchronized(lock) { thread in subscribedThreads && thread !in pausedWatches }) finishReadProgress(id, thread)
            return
        }
        if (kind == "resyncRequired") {
            val status = value.optJSONObject("status")?.let { checkNotNull(SharedAgentReadStatus.decode(it)) }
            diagnostics?.invoke("agent_ingestion_resync", mapOf("code" to (status?.code ?: AgentIngestionDiagnostics.code(value.optString("reason")))))
            val thread = value.getString("thread")
            val priorProgress = synchronized(lock) {
                subscribedThreads.remove(thread)
                pendingSubscriptions.values.filter { it.thread == thread }.forEach { it.revoked = true }
                displayedReadProgress.remove(thread)
            }
            // A rejected ACK can emit this reset before the matching error. Its waiter
            // cancels the staged transaction and protects the reader before rebootstrap.
            if (status != null && !value.has("code") && value.optString("reason") == status.code && synchronized(lock) {
                    pendingThreads.any { (id, handle) -> id.startsWith("window_ack_") && handle == thread }
                }) return
            if (status != null) {
                if (status.code == "windowCapacity" && reclaimForWatch?.invoke(thread, status) == true) return
                onReadStatus?.invoke(thread, status)
                if (status.recovery == "rebootstrap") onResync?.invoke(thread, null)
            } else {
                if (priorProgress != null) onReadComplete?.invoke(thread)
                onResync?.invoke(thread, null)
            }
            return
        }
        val id = value.optString("id")
        if (kind == "hookPreview") {
            require(identifier(id))
            onPage?.invoke(value.getString("thread"), Reply(value, raw))
            return
        }
        if (kind == "summary") {
            if (value.has("metadataIssue")) diagnostics?.invoke("agent_ingestion_metadata_failed",
                mapOf("code" to AgentIngestionDiagnostics.code(value.optString("metadataIssue"))) +
                    (if (value.has("metadataReason")) mapOf("reason" to AgentIngestionDiagnostics.code(value.optString("metadataReason"))) else emptyMap()))
            require(identifier(id))
            val reply = Reply(value, raw)
            finishReadProgress(id, value.getString("thread"))
            val waiter = synchronized(lock) { pending.remove(id) }
            if (waiter != null) waiter.complete(reply)
            else {
                // An explicit metadata request can complete after selection
                // cancellation/timeout. Discard it just like a late page;
                // it is not an unsolicited subscription and must not close
                // sibling threads sharing this connection.
                if (!id.startsWith("watch_")) return
                val thread = value.getString("thread")
                if (onPage?.invoke(thread, reply) == true) {
                    send(frame(JSONObject().put("kind", "ack").put("id", UUID.randomUUID().toString()).put("requestID", id)))
                } else {
                    send(frame(JSONObject().put("kind", "unsubscribe").put("id", UUID.randomUUID().toString()).put("thread", thread)))
                    onResync?.invoke(thread, null)
                }
            }
            return
        }
        if (kind.startsWith("search.")) {
            require(identifier(id))
            if (kind == "search.begin") {
                require(id !in searches && searches.size < 4)
                searches[id] = Transaction(false)
            }
            val transaction = checkNotNull(searches[id])
            validateSearchFrame(kind, ++transaction.frames, transaction.bytes.size() + raw.size + 4)
            transaction.bytes.write(ByteBuffer.allocate(4).putInt(raw.size).array()); transaction.bytes.write(raw)
            if (kind != "search.end") return
            searches.remove(id)
            // A search abandoned by its caller is dropped like a late page.
            synchronized(lock) { pending.remove(id) }?.complete(Reply(value, transaction.bytes.toByteArray()))
            return
        }
        if (kind.startsWith("page.") || kind.startsWith("inventory.")) {
            require(identifier(id))
            if (kind == "page.begin" || kind == "inventory.begin") {
                require(id !in pages && pages.size < 16)
                pages[id] = Transaction(kind == "inventory.begin")
            }
            val transaction = checkNotNull(pages[id])
            validateTransactionFrame(transaction.inventoryPage, kind, ++transaction.frames,
                transaction.bytes.size() + raw.size + 4, pages.values.sumOf { it.bytes.size() } + raw.size + 4)
            transaction.bytes.write(ByteBuffer.allocate(4).putInt(raw.size).array()); transaction.bytes.write(raw)
            if (kind == "page.begin") transaction.sourceIdentity = value.getString("sourceIdentity")
            if (kind == "page.record" && transaction.firstOrder == null) transaction.firstOrder = value.get("order").toString()
            if (kind == "page.record") value.get("order").toString().toBigIntegerOrNull()?.let { transaction.recordIDs[it] = value.getString("recordID") }
            if (kind == "inventory.thread") transaction.inventory.add(value)
            if (kind != "page.end" && kind != "inventory.end") return
            pages.remove(id)
            val reply = Reply(value, if (kind == "page.end") transaction.bytes.toByteArray() else null, transaction.inventory,
                transaction.sourceIdentity, transaction.firstOrder, transaction.recordIDs, transaction.began)
            if (kind == "page.end") finishReadProgress(id, value.getString("thread"))
            val waiter = synchronized(lock) { pending.remove(id) }
            if (waiter != null) waiter.complete(reply)
            else if (id.startsWith("watch_")) {
                val thread = value.getString("thread")
                if (value.has("window")) {
                    val completion = synchronized(lock) {
                        if (thread in pausedWatches) null
                        else CompletableDeferred<Unit>().also { activeWatches[thread] = it }
                    }
                    if (completion == null) { cancelWindow(id, thread); return }
                    fun finishWatch() {
                        synchronized(lock) { activeWatches.remove(thread, completion) }
                        completion.complete(Unit)
                    }
                    var awaitingAck = false
                    try {
                    if (!wantsWatchPage(thread)) { cancelWindow(id, thread); return }
                    val result = onWindowPage?.invoke(thread, reply)
                    if (result === ParkedPage) { cancelWindow(id, thread); return }
                    val commit = result as? WindowCommit
                    if (commit?.accepted == true) {
                        awaitingAck = true
                        scope.launch(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                            try {
                                acknowledgeWindow(reply, commit.snapshot)
                                commit.acknowledged()
                            } catch (failure: Exception) {
                                cancelUnacknowledgedWindow(reply, failure, commit.isCurrent)
                            } finally { finishWatch() }
                        }
                    }
                    else if (commit != null) {
                        cancelWindow(id, thread)
                        if (windowLimits[thread] == 1) {
                            send(frame(JSONObject().put("kind", "unsubscribe").put("id", UUID.randomUUID().toString()).put("thread", thread)))
                            onCapacity?.invoke(thread); return
                        }
                        val limit = ((windowLimits[thread] ?: 100) / 2).coerceAtLeast(1)
                        windowLimits[thread] = limit
                        send(frame(JSONObject().put("kind", "subscribe").put("id", UUID.randomUUID().toString())
                            .put("thread", thread).put("interest", "fast").put("limit", limit)
                            .put("readProgress", supportsReadProgress)
                            .put("windowVersion", commit.snapshot.getLong("version"))
                            .put("liveCursor", commit.snapshot.getString("liveCursor"))))
                    }
                    else {
                        cancelWindow(id, thread)
                        if (!wantsWatchPage(thread)) return
                        send(frame(JSONObject().put("kind", "unsubscribe").put("id", UUID.randomUUID().toString()).put("thread", thread)))
                        onResync?.invoke(thread, null)
                    }
                    } finally { if (!awaitingAck) finishWatch() }
                } else if (onPage?.invoke(thread, reply) == true) {
                    send(frame(JSONObject().put("kind", "ack").put("id", UUID.randomUUID().toString()).put("requestID", id)))
                } else {
                    send(frame(JSONObject().put("kind", "unsubscribe").put("id", UUID.randomUUID().toString()).put("thread", thread)))
                    onResync?.invoke(thread, null)
                }
            }
            return
        }
        val status = if (kind == "error") value.optJSONObject("status")?.let { checkNotNull(SharedAgentReadStatus.decode(it)) } else null
        val (waiter, thread) = synchronized(lock) { pending.remove(id) to pendingThreads[id] }
        if (waiter == null) return
        if (kind != "error") synchronized(lock) {
            pendingSubscriptions[id]?.takeIf { !it.revoked }?.let { subscribedThreads.add(it.thread) }
        }
        if (kind == "error") {
            if (status != null) {
                synchronized(lock) {
                    if (displayedReadProgress[thread]?.id == id) displayedReadProgress.remove(thread)
                }
                if (!id.startsWith("window_ack_") && !thread.isNullOrEmpty() && !(status.code == "windowCapacity" && synchronized(lock) { id in reclaimableReads }))
                    onReadStatus?.invoke(thread, status)
                waiter.completeExceptionally(AgentIngestionReadFailure(status))
            } else waiter.completeExceptionally(AgentIngestionRemoteError(AgentIngestionDiagnostics.code(value.optString("code"))))
        }
        else waiter.complete(Reply(value))
    }

    private fun reportFailure(stage: String, failure: Throwable, fields: Map<String, String> = emptyMap()) {
        if (failure is kotlinx.coroutines.CancellationException && failure !is kotlinx.coroutines.TimeoutCancellationException) return
        diagnostics?.invoke("agent_ingestion_connection_failed", AgentIngestionDiagnostics.failure(failure) + fields +
            mapOf("stage" to stage, "transport" to binding.transport.name))
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        // Detach first, wake after. On Main.immediate a cancelled waiter
        // resumes inline on this thread, and its finally re-enters the
        // (reentrant) lock to remove itself from these maps; waking while
        // iterating them threw ConcurrentModificationException.
        val (waiters, progress) = synchronized(lock) {
            val detached = pending.values.toList() to readProgress.values.toList()
            pending.clear(); pendingThreads.clear(); pendingSubscriptions.clear()
            readProgress.clear(); displayedReadProgress.clear(); subscribedThreads.clear()
            detached
        }
        waiters.forEach { it.cancel() }; progress.forEach { it.advanced.close() }
        hello.cancel(); scope.cancel()
        onClosed?.invoke()
        // Ownership is fenced synchronously above. Blocking SSH channel
        // teardown is independent of the cancelled reader/UI scope.
        CoroutineScope(Dispatchers.IO).launch {
            try { stream.cancel() } finally { stream.close() }
        }
    }
}

/** Frame boundaries only. Semantic validation lives in TesseraAgentCore. */
internal class AgentIngestionFramer {
    private val header = ByteArray(4)
    private var headerBytes = 0
    private var body: ByteArray? = null
    private var bodyBytes = 0
    fun append(chunk: ByteArray): List<ByteArray> {
        // Transport callbacks are already bounded to 64KiB; rejecting a
        // larger callback avoids allocating an unbounded list of tiny frames.
        require(chunk.size <= 65_536)
        val complete = mutableListOf<ByteArray>()
        var index = 0
        while (index < chunk.size) {
            if (body == null) {
                val length = minOf(4 - headerBytes, chunk.size - index)
                chunk.copyInto(header, headerBytes, index, index + length); index += length; headerBytes += length
                if (headerBytes != 4) continue
                val size = ByteBuffer.wrap(header).int
                require(size in 1..65_536)
                body = ByteArray(size); bodyBytes = 0
            }
            val target = checkNotNull(body)
            val length = minOf(target.size - bodyBytes, chunk.size - index)
            chunk.copyInto(target, bodyBytes, index, index + length); index += length; bodyBytes += length
            if (bodyBytes == target.size) { complete.add(target); body = null; bodyBytes = 0; headerBytes = 0 }
        }
        return complete
    }
    fun finish() { require(headerBytes == 0 && body == null) }
}
