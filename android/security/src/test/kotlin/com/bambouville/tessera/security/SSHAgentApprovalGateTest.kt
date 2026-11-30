package com.bambouville.tessera.security

import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class SSHAgentApprovalGateTest {
    @Test fun deniedPolicyAndDeclineNeverSign() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({4},{1000})
        val calls = AtomicInteger()
        assertNull(gate.perform("owner", {false}, { error("no prompt") }, { calls.incrementAndGet() }))
        assertNull(gate.perform("owner", {true}, {false}, { calls.incrementAndGet() }))
        assertEquals(0,calls.get())
    }
    @Test fun singlePromptFreshEveryTimeAndQueueBounded() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({4},{5000})
        val shown = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val prompts = AtomicInteger()
        val first = async(Dispatchers.Default) { gate.perform("owner", {true}, {
            prompts.incrementAndGet(); shown.complete(Unit); release.await(); true
        }, {1}) }
        shown.await()
        val rest = (1..3).map { async(start = CoroutineStart.UNDISPATCHED) {
            gate.perform("owner", {true}, { prompts.incrementAndGet(); true }, {1})
        } }
        assertNull(gate.perform("overflow", {true}, {error("queue full")}, {2}))
        assertEquals(1,prompts.get())
        release.complete(Unit)
        assertEquals(1,first.await())
        rest.forEach { assertEquals(1,it.await()) }
        assertEquals(4,prompts.get())
    }
    @Test fun timeoutDismissesPrompt() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({4},{1000})
        val dismissed = CompletableDeferred<Unit>()
        assertNull(gate.perform("owner", {true}, {
            try { awaitCancellation() } finally { dismissed.complete(Unit) }
        }, {error("no signing")}))
        withTimeout(3000) { dismissed.await() }
    }
    @Test fun ownerCancellationDismissesPrompt() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({4},{5000})
        val shown = CompletableDeferred<Unit>()
        val dismissed = CompletableDeferred<Unit>()
        val result = async { gate.perform("owner/channel", {true}, {
            try { shown.complete(Unit); awaitCancellation() } finally { dismissed.complete(Unit) }
        }, {error("no signing")}) }
        shown.await(); gate.cancel("owner")
        assertNull(result.await())
        withTimeout(1000) { dismissed.await() }
    }
}

class SSHAgentAdmissionTest {
    @Test fun decodedFramesShareAdmissionAndDeadline() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({4},{10})
        val leases = (0..<4).map { requireNotNull(gate.reserve("owner")) }
        assertNull(gate.reserve("overflow"))
        delay(20)
        assertNull(gate.perform("owner", {true}, {error("expired prompt")}, {1}, admission = leases[0]))
        leases.forEach { assertFalse(gate.release(it)) }
        val next = requireNotNull(gate.reserve("new"))
        assertTrue(gate.release(next))
    }
}

class SSHAgentBlockingMetadataTest {
    @Test fun stalledMetadataReturnsFailureWhileKeepingItsAdmission() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({1},{100})
        val lease = requireNotNull(gate.reserve("owner"))
        val entered = CompletableDeferred<Unit>()
        val release = java.util.concurrent.CountDownLatch(1)
        try {
            val response = async { gate.request(lease) {
                entered.complete(Unit)
                // Model an OS call which cannot be interrupted by coroutine cancellation.
                release.await()
                7
            } }
            withTimeout(1000) { entered.await() }
            assertNull(withTimeout(2000) { response.await() })
            assertFalse(gate.release(lease))
            assertNull(gate.reserve("overflow"))
        } finally { release.countDown() }
    }
}


class SSHAgentTransmissionTest {
    @Test fun revokedBlockedWriteCannotSendAfterWindowOpens() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({1},{5000})
        val lease = requireNotNull(gate.reserve("owner/channel"))
        val entered = CompletableDeferred<Unit>()
        val window = java.util.concurrent.CountDownLatch(1)
        val aborted = java.util.concurrent.atomic.AtomicBoolean()
        val bytes = AtomicInteger()
        val writing = async {
            try { gate.transmit(lease, { aborted.set(true) }) {
                entered.complete(Unit)
                // A hostile window that ignores interruption must still be fenced.
                while (true) { try { window.await(); break } catch (_: InterruptedException) {} }
                if (!aborted.get() && gate.isAuthorised(lease)) bytes.incrementAndGet()
            } } catch (_: CancellationException) { false }
        }
        try {
            withTimeout(1000) { entered.await() }
            assertNull(gate.reserve("overflow"))
            gate.cancel("owner")
            assertTrue(aborted.get())
            assertFalse(withTimeout(1000) { writing.await() })
            gate.release(lease)
            assertNull(gate.reserve("still blocked"))
        } finally { window.countDown() }
        withTimeout(1000) { while (gate.reserve("probe")?.also { gate.release(it) } == null) delay(1) }
        assertEquals(0, bytes.get())
    }

    /** A client that reads its reply and closes its socket ends the channel
     *  before the lease is released. That must not abort the connection. */
    @Test fun aCloseAfterADeliveredReplyDoesNotAbortTheConnection() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({1},{5000})
        val lease = requireNotNull(gate.reserve("owner/channel"))
        val aborted = java.util.concurrent.atomic.AtomicBoolean()
        assertTrue(gate.transmit(lease, { aborted.set(true) }) { })
        gate.cancel("owner") // EOF from the client, before the server's release
        assertFalse(aborted.get())
        assertFalse(gate.release(lease))
    }

    @Test fun deadlineAbortsBlockedTransmission() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({1},{100})
        val lease = requireNotNull(gate.reserve("owner"))
        val aborted = java.util.concurrent.atomic.AtomicBoolean()
        val entered = CompletableDeferred<Unit>()
        val result = async {
            try { gate.transmit(lease, { aborted.set(true) }) {
                entered.complete(Unit)
                Thread.sleep(10_000)
                error("must be interrupted")
            } } catch (_: CancellationException) { false }
        }
        withTimeout(1000) { entered.await() }
        assertFalse(withTimeout(2000) { result.await() })
        assertTrue(aborted.get())
        assertFalse(gate.release(lease))
    }

    @Test fun channelPermitSurvivesCancellationUntilRetirement() {
        val gate = SSHAgentApprovalGate({1},{1000})
        val permit = requireNotNull(gate.reserveChannel())
        gate.cancelAll()
        assertNull(gate.reserveChannel())
        gate.releaseChannel(permit)
        assertNotNull(gate.reserveChannel())
    }
}


class SSHAgentTargetedAuthorityTest {
    @Test fun unrelatedAuthorityAndOtherHostRevocationLeaveLeaseUntouched() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({4},{5000})
        val first = requireNotNull(gate.reserve("owner"))
        var unchanged = true
        gate.watch(first, setOf("first"), setOf("key")) { unchanged }
        gate.refreshAuthorities("owner")
        gate.cancelHost("other")
        assertTrue(gate.isAuthorised(first))
        unchanged = false
        gate.refreshAuthorities("owner")
        assertFalse(gate.isAuthorised(first))
        gate.release(first)
        val deleted = requireNotNull(gate.reserve("owner"))
        gate.watch(deleted, setOf("first"), setOf("key")) { true }
        gate.cancelKey("key")
        assertFalse(gate.isAuthorised(deleted))
        gate.release(deleted)
    }
    @Test fun deletedRouteSnapshotFailsClosedAndAbortsBlockedWrite() = runBlocking<Unit> {
        val gate = SSHAgentApprovalGate({1},{5000})
        val lease = requireNotNull(gate.reserve("owner"))
        val entered = CompletableDeferred<Unit>()
        val release = java.util.concurrent.CountDownLatch(1)
        val aborted = java.util.concurrent.atomic.AtomicBoolean()
        gate.watch(lease, setOf("deleted"), setOf("key")) { error("host deleted") }
        val writing = async {
            gate.transmit(lease, { aborted.set(true); release.countDown() }) {
                entered.complete(Unit)
                release.await()
            }
        }
        try {
            withTimeout(1000) { entered.await() }
            gate.refreshAuthorities("owner")
            assertFalse(withTimeout(1000) { writing.await() })
            assertTrue(aborted.get())
        } finally { release.countDown(); gate.release(lease) }
    }
}
