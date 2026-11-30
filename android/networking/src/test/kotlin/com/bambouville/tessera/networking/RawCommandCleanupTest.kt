package com.bambouville.tessera.networking

import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.junit.Assert.*
import org.junit.Test

class RawCommandCleanupTest {
    @Test(timeout = 5_000)
    fun cancellationRetainsAdmissionUntilCloseAndWorkerBothFinish() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val closeStarted = CompletableDeferred<Boolean>()
        val finishClose = CompletableDeferred<Unit>()
        val finishWorker = CompletableDeferred<Unit>()
        val admitted = CompletableDeferred<Unit>()
        val lane = Mutex()
        val worker = scope.async { finishWorker.await(); "done" }
        try {
            val first = launch(start = CoroutineStart.UNDISPATCHED) {
                lane.withLock {
                    awaitRawCommandCleanup(worker, scope) { cancelled ->
                        closeStarted.complete(cancelled)
                        finishClose.await()
                    }
                }
            }
            first.cancel()
            assertTrue(closeStarted.await())
            val next = launch(start = CoroutineStart.UNDISPATCHED) { lane.withLock { admitted.complete(Unit) } }
            assertFalse(admitted.isCompleted)
            finishClose.complete(Unit)
            yield()
            assertFalse("close alone must not release a still-running reader", admitted.isCompleted)
            finishWorker.complete(Unit)
            first.join(); next.join()
            assertTrue(admitted.isCompleted)
        } finally {
            finishClose.complete(Unit); finishWorker.complete(Unit); scope.cancel()
        }
    }

    @Test(timeout = 5_000)
    fun successfulCommandAlsoWaitsForClose() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val closeStarted = CompletableDeferred<Boolean>()
        val finishClose = CompletableDeferred<Unit>()
        try {
            val flight = async {
                awaitRawCommandCleanup(CompletableDeferred("result"), scope) { cancelled ->
                    closeStarted.complete(cancelled); finishClose.await()
                }
            }
            assertFalse(closeStarted.await())
            assertFalse(flight.isCompleted)
            finishClose.complete(Unit)
            assertEquals("result", flight.await())
        } finally { finishClose.complete(Unit); scope.cancel() }
    }

    @Test(timeout = 5_000)
    fun hungWorkerWithoutCallerCancellationTimesOutAndReleasesItsLane() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val finishWorker = CompletableDeferred<Unit>()
        val finishClose = CompletableDeferred<Unit>()
        val closeStarted = CompletableDeferred<Boolean>()
        val lane = Mutex()
        val callerThread = Thread.currentThread()
        val worker = scope.async { finishWorker.await(); "never reaches EOF" }
        try {
            val flight = async {
                lane.withLock {
                    try {
                        awaitRawCommandCleanup(worker, scope, timeoutMillis = 50, workerTimeoutMillis = 50) { cancelled ->
                            assertNotEquals("SSHJ close must run off the caller thread", callerThread, Thread.currentThread())
                            closeStarted.complete(cancelled)
                            finishClose.await()
                        }
                        fail("a hung result worker must fail")
                    } catch (_: java.io.IOException) { /* ordinary failure, not caller cancellation */ }
                }
            }
            assertTrue(withTimeout(2_000) { closeStarted.await() })
            withTimeout(2_000) { flight.await(); lane.withLock { assertTrue(isActive) } }
            assertFalse("a wedged reader must not be awaited by the caller", worker.isCompleted)
            assertFalse("a wedged child close must not retain the lane", finishClose.isCompleted)
        } finally { finishWorker.complete(Unit); finishClose.complete(Unit); scope.cancel() }
    }

    @Test(timeout = 5_000)
    fun hungCloseHasBoundedAdmissionFence() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val closeStarted = CompletableDeferred<Unit>()
        val finishClose = CompletableDeferred<Unit>()
        try {
            val flight = async {
                awaitRawCommandCleanup(CompletableDeferred("result"), scope, timeoutMillis = 50) {
                    closeStarted.complete(Unit); finishClose.await()
                }
            }
            closeStarted.await()
            assertEquals("result", withTimeout(2_000) { flight.await() })
            assertFalse(finishClose.isCompleted)
        } finally { finishClose.complete(Unit); scope.cancel() }
    }
}
