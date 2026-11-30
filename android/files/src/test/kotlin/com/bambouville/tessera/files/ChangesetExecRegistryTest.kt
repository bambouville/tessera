package com.bambouville.tessera.files

import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import net.schmizz.sshj.connection.channel.OpenFailException
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetExecRegistryTest {
    private fun receipt() = ChangesetExecResult(byteArrayOf(0, 0xff.toByte(), 10), "error".encodeToByteArray(), 0)

    @Test fun passiveExecOverlapsAndPreservesRawBytesAndSeparateStderr() = runTest {
        var live = true
        var running = 0
        var maximum = 0
        val registration = ChangesetExecRegistry.register("raw-fixture", { live }, ChangesetExec { _, _ ->
            running++; maximum = maxOf(maximum, running)
            try { delay(5); receipt() } finally { running-- }
        })
        try {
            val first = async { ChangesetExecRegistry.run("raw-fixture", "one", 16) }
            val second = async { ChangesetExecRegistry.run("raw-fixture", "two", 16) }
            advanceUntilIdle()
            assertEquals(2, maximum)
            assertArrayEquals(byteArrayOf(0, 0xff.toByte(), 10), first.await()!!.stdout)
            assertEquals("error", second.await()!!.stderr.decodeToString())
            live = false
            assertNull(ChangesetExecRegistry.run("raw-fixture", "three", 16))
        } finally { registration.close() }
        assertNull(ChangesetExecRegistry.run("raw-fixture", "four", 16))
    }

    @Test fun threeReadLimitIsSharedAcrossSourcesButIndependentAcrossHosts() = runTest {
        val gate = CompletableDeferred<Unit>()
        val entered = mutableListOf<String>()
        val exec = ChangesetExec { shell, _ -> entered += shell; gate.await(); receipt() }
        val firstSource = ChangesetExecRegistry.register("bounded-fixture", { true }, exec)
        var secondSource: java.io.Closeable? = null
        val otherHost = ChangesetExecRegistry.register("independent-fixture", { true }, exec)
        try {
            val first = (1..3).map { async { ChangesetExecRegistry.run("bounded-fixture", "read-$it", 16) } }
            runCurrent()
            assertEquals(3, entered.size)
            secondSource = ChangesetExecRegistry.register("bounded-fixture", { true }, exec)
            val waiting = async { ChangesetExecRegistry.run("bounded-fixture", "fourth", 16) }
            val independent = async { ChangesetExecRegistry.run("independent-fixture", "other-host", 16) }
            runCurrent()
            assertEquals(listOf("read-1", "read-2", "read-3", "other-host"), entered)
            assertFalse(waiting.isCompleted)
            gate.complete(Unit)
            (first + waiting + independent).awaitAll()
            assertEquals("fourth", entered.last())
        } finally { gate.complete(Unit); secondSource?.close(); firstSource.close(); otherHost.close() }
    }

    @Test fun resourceRefusalDowngradesReadsAcrossTheRouteAndNeverReplaysWrites() = runTest {
        val entered = mutableListOf<String>()
        val held = CompletableDeferred<Unit>()
        fun refuse(): Nothing = throw OpenFailException("session", OpenFailException.Reason.CONNECT_FAILED, "open failed")
        val exec = ChangesetExec { command, _ ->
            entered += command
            when (command) {
                "held" -> held.await()
                "retry" -> if (!held.isCompleted) refuse()
                "write" -> refuse()
            }
            receipt()
        }
        ChangesetExecRegistry.register("serial-fixture", { true }, exec).use {
            val first = async { ChangesetExecRegistry.run("serial-fixture", "held", 16) }
            val retry = async { ChangesetExecRegistry.run("serial-fixture", "retry", 16) }
            runCurrent()
            val another = async { ChangesetExecRegistry.run("serial-fixture", "another", 16) }
            runCurrent()
            assertEquals(listOf("held", "retry"), entered)
            held.complete(Unit)
            first.await(); retry.await(); another.await()
            assertEquals(listOf("held", "retry", "retry", "another"), entered)
            try { ChangesetExecRegistry.write("serial-fixture", "write", 16); fail("refusal was swallowed") }
            catch (_: OpenFailException) { }
            assertEquals(1, entered.count { it == "write" })
        }
    }

    @Test fun queuedReadDoesNotUseARegistrationThatWasRemoved() = runTest {
        val finish = CompletableDeferred<Unit>()
        val entered = mutableListOf<String>()
        val registration = ChangesetExecRegistry.register("retired-fixture", { true }, ChangesetExec { command, _ ->
            entered += command
            finish.await()
            receipt()
        })
        try {
            val holding = (1..3).map { async { ChangesetExecRegistry.run("retired-fixture", "held-$it", 16) } }
            runCurrent()
            val waiting = async { ChangesetExecRegistry.run("retired-fixture", "queued", 16) }
            runCurrent()
            registration.close()
            finish.complete(Unit)
            holding.awaitAll()
            assertNull(waiting.await())
            assertFalse("queued" in entered)
        } finally { finish.complete(Unit); registration.close() }
    }

    @Test fun cancelledReadRetainsItsPermitThroughCleanupBeforeAQueuedReadEnters() = runTest {
        val finishCleanup = CompletableDeferred<Unit>()
        val releaseOtherReads = CompletableDeferred<Unit>()
        val entered = mutableListOf<String>()
        val registration = ChangesetExecRegistry.register("cancel-fixture", { true }, ChangesetExec { shell, _ ->
            entered += shell
            if (shell == "cancel") {
                try { awaitCancellation() }
                finally { withContext(NonCancellable) { finishCleanup.await() } }
            } else if (shell != "fourth") releaseOtherReads.await()
            receipt()
        })
        try {
            val first = launch { ChangesetExecRegistry.run("cancel-fixture", "cancel", 16) }
            val others = (1..2).map { async { ChangesetExecRegistry.run("cancel-fixture", "held-$it", 16) } }
            runCurrent()
            first.cancel()
            val fourth = async { ChangesetExecRegistry.run("cancel-fixture", "fourth", 16) }
            runCurrent()
            assertEquals(3, entered.size)
            assertFalse(fourth.isCompleted)
            finishCleanup.complete(Unit)
            first.join(); fourth.await()
            assertEquals("fourth", entered.last())
            releaseOtherReads.complete(Unit)
            others.awaitAll()
        } finally { finishCleanup.complete(Unit); releaseOtherReads.complete(Unit); registration.close() }
    }

    @Test fun documentsDrainReadsExcludeEachOtherAndBlockLaterReads() = runTest {
        val readsGate = CompletableDeferred<Unit>()
        val documentGate = CompletableDeferred<Unit>()
        val entered = mutableListOf<String>()
        val registration = ChangesetExecRegistry.register("exclusive-fixture", { true }, ChangesetExec { shell, _ ->
            entered += shell
            if (shell.startsWith("held")) readsGate.await()
            receipt()
        }, DocumentReviewExec { shell, _, _ ->
            entered += shell
            if (shell == "document-1") documentGate.await()
            receipt()
        })
        try {
            val reads = (1..3).map { async { ChangesetExecRegistry.run("exclusive-fixture", "held-$it", 16) } }
            runCurrent()
            val firstDocument = async { ChangesetExecRegistry.document("exclusive-fixture", "document-1", null) }
            val secondDocument = async { ChangesetExecRegistry.document("exclusive-fixture", "document-2", null) }
            val laterRead = async { ChangesetExecRegistry.run("exclusive-fixture", "later-read", 16) }
            runCurrent()
            assertEquals(listOf("held-1", "held-2", "held-3"), entered)
            readsGate.complete(Unit)
            runCurrent()
            assertEquals("document-1", entered.last())
            assertEquals(4, entered.size)
            assertFalse(secondDocument.isCompleted)
            assertFalse(laterRead.isCompleted)
            documentGate.complete(Unit)
            (reads + firstDocument + secondDocument + laterRead).awaitAll()
            assertEquals(listOf("held-1", "held-2", "held-3", "document-1", "document-2", "later-read"), entered)
        } finally { readsGate.complete(Unit); documentGate.complete(Unit); registration.close() }
    }

    @Test fun cancelledPartialDocumentDrainReleasesAllAcquiredPermitsAndAdmission() = runTest {
        val gate = CompletableDeferred<Unit>()
        val reads = mutableListOf<String>()
        var documents = 0
        val registration = ChangesetExecRegistry.register("drain-cancel-fixture", { true }, ChangesetExec { shell, _ ->
            reads += shell
            gate.await()
            receipt()
        }, DocumentReviewExec { _, _, _ -> documents++; receipt() })
        try {
            val held = async { ChangesetExecRegistry.run("drain-cancel-fixture", "held", 16) }
            runCurrent()
            // Two free permits are drained; the third belongs to the held read.
            val document = launch { ChangesetExecRegistry.document("drain-cancel-fixture", "cancel", null) }
            runCurrent()
            val waiting = (1..2).map { async { ChangesetExecRegistry.run("drain-cancel-fixture", "next-$it", 16) } }
            runCurrent()
            assertEquals(listOf("held"), reads)
            document.cancelAndJoin()
            runCurrent()
            assertEquals(listOf("held", "next-1", "next-2"), reads)
            assertEquals(0, documents)
            gate.complete(Unit)
            (waiting + held).awaitAll()
            assertNotNull(ChangesetExecRegistry.document("drain-cancel-fixture", "recovered", null))
            assertEquals(1, documents)
        } finally { gate.complete(Unit); registration.close() }
    }

    @Test fun cancelledDocumentHoldsExclusionThroughCleanupAndThenRestoresReads() = runTest {
        val cleanup = CompletableDeferred<Unit>()
        var documentStarted = false
        var reads = 0
        val registration = ChangesetExecRegistry.register("document-cancel-fixture", { true }, ChangesetExec { _, _ ->
            reads++; delay(5); receipt()
        }, DocumentReviewExec { _, _, _ ->
            documentStarted = true
            try { awaitCancellation() }
            finally { withContext(NonCancellable) { cleanup.await() } }
        })
        try {
            val document = launch { ChangesetExecRegistry.document("document-cancel-fixture", "cancel", null) }
            runCurrent()
            assertTrue(documentStarted)
            document.cancel()
            val waiting = (1..3).map { async { ChangesetExecRegistry.run("document-cancel-fixture", "read-$it", 16) } }
            runCurrent()
            assertEquals(0, reads)
            cleanup.complete(Unit)
            document.join()
            runCurrent()
            assertEquals(3, reads)
            waiting.awaitAll()
        } finally { cleanup.complete(Unit); registration.close() }
    }

    @Test fun cancelledQueuedReadAndFailingCommandsDoNotLeakAdmissionOrPermits() = runTest {
        var gate = CompletableDeferred<Unit>()
        val entered = mutableListOf<String>()
        val registration = ChangesetExecRegistry.register("failure-fixture", { true }, ChangesetExec { shell, _ ->
            entered += shell
            if (shell == "fail") throw java.io.IOException("fixture")
            if (shell.startsWith("held")) gate.await()
            receipt()
        }, DocumentReviewExec { _, _, _ -> throw java.io.IOException("fixture") })
        try {
            val held = (1..3).map { async { ChangesetExecRegistry.run("failure-fixture", "held-$it", 16) } }
            runCurrent()
            val cancelled = launch { ChangesetExecRegistry.run("failure-fixture", "cancelled", 16) }
            runCurrent()
            cancelled.cancelAndJoin()
            gate.complete(Unit)
            held.awaitAll()
            assertFalse("cancelled" in entered)
            try { ChangesetExecRegistry.run("failure-fixture", "fail", 16); fail("read should fail") }
            catch (_: java.io.IOException) { }
            try { ChangesetExecRegistry.document("failure-fixture", "fail", null); fail("document should fail") }
            catch (_: java.io.IOException) { }
            gate = CompletableDeferred()
            val recovered = (1..3).map { async { ChangesetExecRegistry.run("failure-fixture", "held-recovered-$it", 16) } }
            runCurrent()
            assertEquals(3, entered.count { it.startsWith("held-recovered") })
            gate.complete(Unit)
            recovered.awaitAll()
        } finally { gate.complete(Unit); registration.close() }
    }
}
