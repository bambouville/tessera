package com.bambouville.tessera.feature.session

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class SSHAgentGenerationTest {
    @Test fun lateOpenAndTeardownCannotReplaceOrRetireNewGeneration() = runBlocking<Unit> {
        val slot = SSHAgentGenerationSlot<Any>()
        val first = Any(); val replacement = Any()
        val readStarted = CompletableDeferred<Unit>()
        val hostRead = CompletableDeferred<Unit>()
        val old = async {
            slot.replaceAndRead(first, {}) {
                readStarted.complete(Unit)
                hostRead.await()
                "old host lookup"
            }
        }
        readStarted.await()
        var retired: Any? = null
        assertEquals("new host lookup", slot.replaceAndRead(replacement, { retired = it }) { "new host lookup" })
        assertSame(first, retired)
        assertTrue(slot.install(replacement) {})
        hostRead.complete(Unit)
        assertNull(old.await())
        assertNull(slot.take(first))
        assertSame(replacement, slot.current)
        assertSame(replacement, slot.take(replacement))
        assertNull(slot.current)
    }
}
