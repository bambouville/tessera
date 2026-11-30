package com.bambouville.tessera.feature.agentcenter

import org.junit.Assert.*
import org.junit.Test
import kotlinx.coroutines.async

class AgentReaderPresentationTest {
    @Test fun samePresenterNewSectionRestoresReadingIntentPlaceAndDisclosures() {
        val presentation = AgentReaderPresentation()
        val first = presentation.thread("host:codex:thread", following = true)
        first.followingLatest = false
        first.visibleKey = "older-record-73#2"
        first.visibleOffset = 87
        first.visibleFraction = 0.375f
        first.observedOutgoingTail = "outgoing-17"
        first.expandedToolEntries = listOf("tool-11", "tool-14")
        first.expandedBlocks["record-9#2"] = true
        presentation.compactDetail = true
        presentation.promptDrafts["host:codex:thread"] = AgentPromptDraft("prompt-3", null, "next Tuesday")
        val rebuilt = presentation.thread("host:codex:thread", following = true)
        assertSame(first.list, rebuilt.list)
        assertFalse(rebuilt.followingLatest)
        assertEquals("older-record-73#2", rebuilt.visibleKey)
        assertEquals(87, rebuilt.visibleOffset)
        assertEquals(0.375f, rebuilt.visibleFraction, 0f)
        assertEquals("outgoing-17", rebuilt.observedOutgoingTail)
        assertEquals(listOf("tool-11", "tool-14"), rebuilt.expandedToolEntries)
        assertEquals(true, rebuilt.expandedBlocks["record-9#2"])
        assertTrue(presentation.compactDetail)
        assertEquals("next Tuesday", presentation.promptDrafts["host:codex:thread", "prompt-3"]?.text)
    }

    @Test fun followersStayFollowingAndRemovedThreadsLoseTheirPlaces() {
        val presentation = AgentReaderPresentation()
        val follower = presentation.thread("following", true)
        assertTrue(presentation.thread("following", false).followingLatest)
        presentation.retain(emptySet())
        assertNotSame(follower, presentation.thread("following", false))
    }
}

class AgentReaderSecondPassTest {
    @Test fun captureUsesTheLayoutRowsOwnKeyAndClampsReflowedFractions() {
        val reader = AgentThreadReader(false)
        reader.capture("thread-a:row-37", 43, 100)
        assertEquals("thread-a:row-37", reader.visibleKey)
        assertEquals(0.43f, reader.visibleFraction, 0f)
        assertEquals(8, agentRestoredRowOffset(reader.visibleFraction, 20))
        assertEquals(19, agentRestoredRowOffset(2.5f, 20))
        assertEquals(0, agentRestoredRowOffset(-1f, 20))
    }

    @Test fun restoreSeeksTheStartBeforeApplyingAClampedFraction() = kotlinx.coroutines.test.runTest {
        val reader = AgentThreadReader(false).apply { visibleKey = "row-73"; visibleOffset = 1897; visibleFraction = 1.7f }
        val requests = mutableListOf<Pair<Int, Int>>()
        val restored = restoreAgentReader(reader, findIndex = { 17 }, scroll = { index, offset -> requests += index to offset }, measuredSize = { 20 })
        assertTrue(restored)
        assertEquals(listOf(17 to 0, 17 to 19), requests)
    }

    @Test fun absentOrUnmeasurableRowsHaveABoundedRestore() = kotlinx.coroutines.test.runTest {
        val reader = AgentThreadReader(false).apply { visibleKey = "missing" }
        assertFalse(restoreAgentReader(reader, findIndex = { kotlinx.coroutines.awaitCancellation() }, scroll = { _, _ -> }, measuredSize = { 20 }, timeoutMillis = 200))
        assertFalse(restoreAgentReader(reader, findIndex = { 3 }, scroll = { _, _ -> }, measuredSize = { kotlinx.coroutines.awaitCancellation() }, timeoutMillis = 200))
    }
}

class AgentReaderInterruptedRestoreTest {
    @Test fun aUserScrollCancellationReturnsWithoutCancellingTheReader() = kotlinx.coroutines.test.runTest {
        val reader = AgentThreadReader(false).apply { visibleKey = "row-73"; visibleFraction = 0.37f }
        val restored = restoreAgentReader(reader, findIndex = { 72 },
            scroll = { _, _ -> throw kotlinx.coroutines.CancellationException("reader gesture owns scroll") }, measuredSize = { 400 })
        assertFalse("an interrupted restore must return so anchor reporting can resume", restored)
        assertTrue(kotlinx.coroutines.currentCoroutineContext()[kotlinx.coroutines.Job]!!.isActive)
    }

    @Test fun disposingTheReaderStillCancelsItsRestore() = kotlinx.coroutines.test.runTest {
        val reader = AgentThreadReader(false).apply { visibleKey = "row-73" }
        val entered = kotlinx.coroutines.CompletableDeferred<Unit>()
        val task = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
            restoreAgentReader(reader, findIndex = { entered.complete(Unit); kotlinx.coroutines.awaitCancellation() },
                scroll = { _, _ -> }, measuredSize = { 400 })
        }
        entered.await()
        task.cancel()
        try { task.await(); fail("scope cancellation must propagate") }
        catch (_: kotlinx.coroutines.CancellationException) { assertTrue(task.isCancelled) }
    }
}
