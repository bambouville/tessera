package com.bambouville.tessera.feature.session

import java.io.InputStream
import java.io.IOException
import java.io.InterruptedIOException
import java.util.concurrent.CountDownLatch
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class AgentLiveTestSupportTest {
    @Test fun remoteControlsAndFailureChainsAreXmlSafe() {
        val controls = (0..31).map(Int::toChar).joinToString("") + (127..159).map(Int::toChar).joinToString("")
        val safe = agentLiveXmlSafe(controls + "readable")
        assertFalse(safe.any { it.code <= 31 || it.code in 127..159 })
        assertTrue(safe.contains("\\x1b"))
        assertTrue(safe.contains("\\x85"))
        assertTrue(safe.endsWith("readable"))
        val failure = IOException("remote\u001b[31m", IOException("cause\u0085"))
        failure.addSuppressed(IOException("cleanup\u0000"))
        val text = agentLiveSafeFailure(failure).stackTraceToString()
        assertFalse(text.contains('\u001b'))
        assertFalse(text.contains('\u0085'))
        assertFalse(text.contains('\u0000'))
        assertTrue(text.contains("remote\\x1b[31m"))
        assertTrue(text.contains("cleanup\\x00"))
        assertEquals("\\ud800\\uffff", agentLiveXmlSafe("\ud800\uffff"))
    }

    @Test fun sshjInterruptedIOExceptionDuringShutdownIsClean() = runBlocking<Unit> {
        val entered = CompletableDeferred<Unit>()
        val input = object : InputStream() {
            override fun read(): Int = error("array read expected")
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                entered.complete(Unit)
                try { CountDownLatch(1).await() }
                catch (_: InterruptedException) { throw InterruptedIOException("SSHJ interrupted") }
                return -1
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val reader = AgentLivePTYReader(scope, input) { _, _ -> error("no bytes") }
        try {
            withTimeout(2000) { entered.await() }
            reader.beginClose()
            reader.awaitClosed()
            reader.checkHealthy()
        } finally { scope.cancel() }
    }

    @Test fun genuineReaderFailureIsRetainedForTheCase() = runBlocking<Unit> {
        val entered = CompletableDeferred<Unit>()
        val input = object : InputStream() {
            override fun read(): Int = error("array read expected")
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                entered.complete(Unit)
                throw IOException("genuine\u001b reader failure")
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val reader = AgentLivePTYReader(scope, input) { _, _ -> }
        try {
            withTimeout(2000) { entered.await() }
            val result = withTimeout(2000) {
                while (true) {
                    try { reader.checkHealthy() } catch (failure: AssertionError) { return@withTimeout failure }
                    delay(1)
                }
                @Suppress("UNREACHABLE_CODE") error("unreachable")
            }
            assertTrue(result.message.orEmpty().contains("genuine\\x1b reader failure"))
            reader.beginClose()
            try { reader.awaitClosed(); fail("unexpected failure swallowed by close") }
            catch (failure: AssertionError) { assertTrue(failure.message.orEmpty().contains("genuine")) }
        } finally { scope.cancel() }
    }
}
