package com.bambouville.tessera.feature.session

import java.io.IOException
import java.io.InputStream
import java.util.Collections
import java.util.IdentityHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*

/** Remote text must remain printable even inside a JUnit cause/suppressed chain. */
internal fun agentLiveXmlSafe(text: String): String = buildString {
    var index = 0
    while (index < text.length) {
        val character = text[index++]
        val code = character.code
        when {
            code <= 0x1f || code in 0x7f..0x9f -> append("\\x" + code.toString(16).padStart(2, '0'))
            character.isHighSurrogate() && index < text.length && text[index].isLowSurrogate() -> {
                append(character); append(text[index++])
            }
            character.isSurrogate() || code == 0xfffe || code == 0xffff -> append("\\u" + code.toString(16).padStart(4, '0'))
            else -> append(character)
        }
    }
}

internal fun agentLiveSafeFailure(failure: Throwable): AssertionError {
    val seen = Collections.newSetFromMap(IdentityHashMap<Throwable, Boolean>())
    fun copy(value: Throwable, depth: Int): AssertionError {
        if (depth == 8 || seen.size >= 16 || !seen.add(value)) return AssertionError("additional failure chain omitted")
        val safe = AssertionError(agentLiveXmlSafe("${value.javaClass.name}: ${value.message.orEmpty().take(4096)}"))
        safe.stackTrace = value.stackTrace.take(64).map { frame ->
            StackTraceElement(agentLiveXmlSafe(frame.className), agentLiveXmlSafe(frame.methodName),
                frame.fileName?.let(::agentLiveXmlSafe), frame.lineNumber)
        }.toTypedArray()
        value.cause?.let { safe.initCause(copy(it, depth + 1)) }
        value.suppressed.take(4).forEach { safe.addSuppressed(copy(it, depth + 1)) }
        return safe
    }
    return copy(failure, 0)
}

/** Unexpected EOF/errors are owned by the test, never an uncaught IO launch. */
internal class AgentLivePTYReader(scope: CoroutineScope, private val input: InputStream,
                                  private val onBytes: (ByteArray, Int) -> Unit) {
    private val closing = AtomicBoolean()
    private val failure = AtomicReference<Throwable?>()
    private val job = scope.launch {
        val bytes = ByteArray(8192)
        try {
            while (isActive) {
                val count = runInterruptible { input.read(bytes) }
                if (count < 0) {
                    if (!closing.get() && isActive) failure.compareAndSet(null, IOException("PTY stream ended during live case"))
                    break
                }
                if (count > 0) onBytes(bytes, count)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Throwable) {
            // SSHJ reports interrupted condition waits as InterruptedIOException.
            if (!closing.get() && currentCoroutineContext().isActive) failure.compareAndSet(null, error)
        }
    }
    fun checkHealthy() { failure.get()?.let { throw agentLiveSafeFailure(it) } }
    fun beginClose() { closing.set(true); job.cancel() }
    suspend fun awaitClosed() { withTimeout(2000) { job.join() }; checkHealthy() }
}
