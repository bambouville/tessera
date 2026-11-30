package com.bambouville.tessera.feature.agentcenter

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class AgentReaderRestorationTest {
    @Test fun reconnectPrefersTheSavedExpandedChildToItsRunHeader() {
        val blocks = listOf(AgentBlock("call", "call", "toolCall", "r1"),
            AgentBlock("result", "body", "toolResult", "r2"))
        val run = AgentToolRunDescriptor("r1#0", listOf("r1#0", "r2#0"), "Tools", null)
        val collapsed = agentTranscriptItems(blocks, listOf(run))
        val expanded = agentTranscriptDisplayItems(collapsed, listOf("r2#0"))
        assertEquals(2, agentLandingIndex(expanded, "r1", "agent-tool-detail:r2#0"))
        assertEquals(0, agentLandingIndex(collapsed, "r1", "agent-tool-detail:r2#0"))
    }

    @Test fun userMutationCancellationReturnsToAnchorReporting() = runTest {
        val restored = restoreAgentReadingPlace("row-73", { 0.37f }, findIndex = { 72 },
            scroll = { _, _ -> throw CancellationException("reader gesture owns scroll") }, measuredSize = { 400 })
        assertFalse("an interrupted restore must return so anchor reporting can resume", restored)
        currentCoroutineContext().ensureActive()
    }

    @Test fun gestureBeforeRowArrivalNeverStartsARestoreScroll() = runTest {
        val row = CompletableDeferred<Int>()
        val scrolls = mutableListOf<Pair<Int, Int>>()
        var interrupted = false
        val job = async(start = CoroutineStart.UNDISPATCHED) {
            restoreAgentReadingPlace("row-73", { 0.37f }, findIndex = { row.await() },
                scroll = { index, offset -> scrolls += index to offset }, measuredSize = { 400 }, interrupted = { interrupted })
        }
        interrupted = true
        row.complete(72)
        assertFalse("a gesture must cancel the pending landing", job.await())
        assertEquals(emptyList<Pair<Int, Int>>(), scrolls)
    }

    @Test fun scopeDisposalStillPropagatesCancellation() = runTest {
        val entered = CompletableDeferred<Unit>()
        var returned = false
        val job = async(start = CoroutineStart.UNDISPATCHED) {
            restoreAgentReadingPlace("row-73", { 0.37f }, findIndex = { entered.complete(Unit); awaitCancellation() },
                scroll = { _, _ -> }, measuredSize = { 400 }).also { returned = true }
        }
        entered.await(); job.cancel()
        try { job.await(); fail("scope cancellation must propagate") }
        catch (_: CancellationException) { assertTrue(job.isCancelled) }
        assertFalse("scope cancellation must not return normally to the caller", returned)
    }

    @Test fun fractionIsReadAfterTheOutgoingPaneCanCaptureIt() = runTest {
        val measured = CompletableDeferred<Int>()
        val measuring = CompletableDeferred<Unit>()
        var fraction = 0f
        val scrolls = mutableListOf<Pair<Int, Int>>()
        val job = async(start = CoroutineStart.UNDISPATCHED) {
            restoreAgentReadingPlace("row-73", { fraction }, findIndex = { 72 },
                scroll = { index, offset -> scrolls += index to offset },
                measuredSize = { measuring.complete(Unit); measured.await() })
        }
        measuring.await(); fraction = 0.37f; measured.complete(400)
        assertTrue(job.await())
        assertEquals(listOf(72 to 0, 72 to 148), scrolls)
    }
}
