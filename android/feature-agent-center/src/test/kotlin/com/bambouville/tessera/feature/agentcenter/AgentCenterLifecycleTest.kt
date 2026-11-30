package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.agent.platform.*
import com.bambouville.tessera.core.bridge.SharedAgentIntegrationInstallOutcome
import com.bambouville.tessera.core.bridge.SharedAgentRuntimeEvent
import com.bambouville.tessera.core.bridge.SharedAgentSnapshot
import com.bambouville.tessera.core.bridge.SharedAgentSnapshotKind
import com.bambouville.tessera.core.bridge.SharedAgentValue
import com.bambouville.tessera.data.AndroidAgentCenterViewPreferences
import com.bambouville.tessera.data.AndroidAgentMetadataRepository
import java.lang.reflect.Proxy
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import kotlinx.coroutines.*
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.TestDispatcher
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import sun.misc.Unsafe

/** Production presenter, coordinator and host JNI Core; no Android storage or host connections. */
class AgentCenterLifecycleTest {
    @Test fun candidateOnlyListTriggersDiscoveryAndClearingNeverResetsIt() = runBlocking {
        val rig = Rig()
        try {
            rig.onPresenter { assertFalse(it.hasDiscoveredAgent.value) }
            val candidate = SharedAgentValue.ObjectValue(mapOf(
                "id" to SharedAgentValue.ObjectValue(mapOf(
                    "hostID" to SharedAgentValue.StringValue(rig.endpoint.binding.value.hostID),
                    "providerID" to SharedAgentValue.ObjectValue(mapOf("rawValue" to SharedAgentValue.StringValue("codex"))),
                    "sourceIdentity" to SharedAgentValue.StringValue("pane-%75"),
                )),
                "providerName" to SharedAgentValue.StringValue("Codex"),
                "fallback" to SharedAgentValue.ObjectValue(mapOf("status" to SharedAgentValue.StringValue("idle"))),
            ))
            rig.publishList(listOf(candidate))
            val listed = rig.await { it.candidates.size == 1 }
            assertTrue(listed.threads.isEmpty())
            rig.onPresenter { assertTrue(it.hasDiscoveredAgent.value) }
            rig.publishList(emptyList())
            rig.onPresenter {
                assertTrue(it.state.value.threads.isEmpty())
                assertTrue(it.state.value.candidates.isEmpty())
                assertTrue(it.hasDiscoveredAgent.value)
                it.setEnabled(false)
                assertTrue(it.hasDiscoveredAgent.value)
            }
        } finally { rig.close() }
    }

    @Test fun replacementQueuesPullAndRejectsRetiredOwnerCleanup() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true && rig.endpoint.windowAcks.isNotEmpty() && key !in it.loadingTranscriptThreads }
            rig.onPresenter { presenter ->
                val before = presenter.state.value.projectedDetails[key]
                val retired = Any()
                val owner = Any()
                rig.installHold(key, owner, replacement = true)
                presenter.loadMore(key)
                presenter.loadNewer(key)
                assertTrue(rig.pendingNavigation("pendingHistoryRequests").contains(key))
                assertSame("a newer pull is ignored while the hold owns the read", owner, rig.holdToken(key))
                rig.endHold(key, retired, shows = true)
                assertSame(owner, rig.holdToken(key))
                rig.closeNativeHosts()
                assertNull(rig.holdToken(key))
                assertEquals(before, presenter.state.value.projectedDetails[key])
                // The target exists only inside the now-absent hold.
                assertFalse(rig.holds().containsKey(key))
            }
        } finally { rig.close() }
    }

    @Test fun nativeCloseDoesNotStealLegacySearchHold() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key) }
            rig.await { it.projectedDetails[key]?.hasTranscriptMessages == true && rig.endpoint.windowAcks.isNotEmpty() && key !in it.loadingTranscriptThreads }
            rig.onPresenter {
                val legacy = Any()
                rig.installHold(key, legacy, replacement = false)
                rig.closeNativeHosts()
                assertSame("the seek task retains HEAD's publication decision", legacy, rig.holdToken(key))
            }
        } finally { rig.close() }
    }

    @Test fun returnToLatestPublishesStagedReplacementBeforeCancellingPrefetch() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.hasTranscriptMessages == true && rig.endpoint.windowAcks.isNotEmpty() && key !in it.loadingTranscriptThreads }
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { presenter ->
                rig.installHold(key, Any(), replacement = true)
                rig.installOptionalPrefetch(key)
                presenter.loadNewer(key, latest = true)
                assertNull(rig.holdToken(key))
                assertEquals("staged replacement", presenter.state.value.projectedDetails[key]?.live?.firstOrNull()?.body)
            }
            withTimeout(8_000) { entered.await() }
        } finally { release.complete(Unit); rig.close() }
    }

    @Test fun gatedOldReadCannotAdvanceNewHoldAndCancellationKeepsPresentedRows() = runBlocking {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val ackEntered = CompletableDeferred<JSONObject>()
        val ackRelease = CompletableDeferred<Unit>()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.hasTranscriptMessages == true && rig.endpoint.windowAcks.isNotEmpty() && key !in it.loadingTranscriptThreads }
            rig.endpoint.pageGate = entered to release
            rig.endpoint.pageAckGate = ackEntered to ackRelease
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { entered.await() }
            val newer = Any()
            rig.onPresenter {
                val old = checkNotNull(rig.holdToken(key))
                rig.endHold(key, old, shows = false)
                rig.installHold(key, newer, replacement = true)
            }
            release.complete(Unit)
            // ACK is after Core acceptance and the page-commit hold update.
            withTimeout(8_000) { ackEntered.await() }
            rig.onPresenter { presenter ->
                assertSame(newer, rig.holdToken(key))
                assertEquals(0, rig.holdPages(key))
                val before = presenter.state.value.projectedDetails[key]
                rig.stageHeldDetail(key, "must remain hidden on cancellation")
                rig.closeNativeHosts()
                assertNull(rig.holdToken(key))
                assertEquals(before, presenter.state.value.projectedDetails[key])
            }
        } finally { release.complete(Unit); ackRelease.complete(Unit); rig.close() }
    }

    @Test fun keptPlaceOnANoSeekConnectionUsesFollowerReplacement() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        val seekRelease = CompletableDeferred<Unit>()
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.hasTranscriptMessages == true && key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            val placed = rig.await { it.projectedDetails[key]?.window?.transition == "seek" && key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.finishSearchLanding(checkNotNull(placed.searchLanding)); it.viewportAnchor(key, "match_handle_A") }
            rig.drain()
            rig.endpoint.seekGate = seekRelease
            rig.onPresenter { it.setApplicationForeground(false); it.setApplicationForeground(true) }
            withTimeout(8_000) { while (rig.endpoint.seekRequests.size < 2) delay(10) }
            rig.onPresenter { it.setApplicationForeground(false) }
            rig.drain()
            assertEquals("match_handle_A", rig.readerPlaces()[key]?.recordID)
            rig.endpoint.windowSeek = false
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { it.setApplicationForeground(true) }
            withTimeout(8_000) { entered.await() }
            rig.onPresenter {
                assertNotNull("a kept cache entry does not imply a native place on this connection", rig.holdPages(key))
                assertNull(rig.presenter.state.value.searchLanding)
            }
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.window?.atLiveHead == true && key !in it.loadingTranscriptThreads }
        } finally { seekRelease.complete(Unit); release.complete(Unit); rig.close() }
    }

    @Test fun secondResyncRetiresGatedBootstrapBeforeDroppingItsHold() = runBlocking {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val historyEntered = CompletableDeferred<JSONObject>()
        val historyRelease = CompletableDeferred<Unit>()
        val seen = CopyOnWriteArrayList<Int>()
        var observer: Job? = null
        try {
            val key = rig.loadedFollower()
            observer = launch(start = CoroutineStart.UNDISPATCHED) {
                rig.presenter.state.collect { seen.add(it.projectedDetails[key]?.live?.size ?: 0) }
            }
            rig.endpoint.retainGatedReplyOnCancel = true
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { entered.await() }
            // Install before cancellation can let the successor start. The
            // synthetic host still delivers the old reply after cancellation.
            rig.endpoint.pageGate = historyEntered to historyRelease
            rig.onPresenter { rig.endpoint.resync("A") }
            release.complete(Unit)
            withTimeout(8_000) { historyEntered.await() }
            rig.onPresenter { assertEquals(3, it.state.value.projectedDetails[key]?.live?.size) }
            historyRelease.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            rig.drain()
            assertTrue("no intermediate one-page publication: $seen", seen.all { it >= 3 })
            assertEquals(listOf("record_handle_A_8", "record_handle_A_9", "record_handle_A_10"),
                rig.presenter.state.value.projectedDetails[key]?.live?.map { it.recordID })
        } finally { release.complete(Unit); historyRelease.complete(Unit); observer?.cancel(); rig.close() }
    }

    @Test fun returnToLatestAtHeadPublishesHoldAndOtherwiseOnlyScrolls() = runBlocking {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            val before = rig.endpoint.pageOperations.toList()
            rig.onPresenter { it.returnToLatest(key) }
            rig.drain()
            assertEquals("ordinary at-head scroll issues no read", before, rig.endpoint.pageOperations.toList())
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { presenter ->
                rig.installHold(key, Any(), replacement = true)
                rig.installOptionalPrefetch(key)
                assertEquals(true, presenter.state.value.projectedDetails[key]?.window?.atLiveHead)
                presenter.loadMore(key)
                presenter.fillHistory(key)
                presenter.returnToLatest(key)
                assertNull(rig.holdToken(key))
                assertEquals("staged replacement", presenter.state.value.projectedDetails[key]?.live?.firstOrNull()?.body)
            }
            rig.onPresenter { it.refreshVisibleTranscript(key) }
            rig.drain()
            assertFalse("returning to an already staged head never reads", entered.isCompleted)
            assertEquals(before, rig.endpoint.pageOperations.toList())
        } finally { release.complete(Unit); rig.close() }
    }

    @Test fun surfaceHideDuringReplacementKeepsRowsThroughItsReturnBootstrap() = runBlocking {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val bootstrapEntered = CompletableDeferred<JSONObject>()
        val bootstrapRelease = CompletableDeferred<Unit>()
        val seen = CopyOnWriteArrayList<Int>()
        var observer: Job? = null
        try {
            val key = rig.loadedFollower()
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val positions = rig.presentedPositions(key)
            observer = launch(start = CoroutineStart.UNDISPATCHED) {
                rig.presenter.state.collect { seen.add(it.projectedDetails[key]?.live?.size ?: 0) }
            }
            // The bootstrap is held first; its release gates the first before.
            rig.endpoint.pageGate = bootstrapEntered to bootstrapRelease
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { bootstrapEntered.await() }
            rig.endpoint.pageGate = entered to release
            bootstrapRelease.complete(Unit)
            withTimeout(8_000) { entered.await() }
            val first = rig.holdToken(key)
            rig.onPresenter { presenter ->
                presenter.closeSurface()
                assertSame(first, rig.holdToken(key))
                assertTrue(rig.holdSuspended(key))
                assertFalse(rig.hasHoldDeadline(key))
                assertEquals(old, presenter.state.value.projectedDetails[key]?.live)
            }
            release.complete(Unit)
            rig.frame("A", 7, event = "PostToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            rig.drain()
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            assertSame(positions, rig.presentedPositions(key))
            val returning = CompletableDeferred<JSONObject>()
            val returningRelease = CompletableDeferred<Unit>()
            rig.endpoint.pageGate = returning to returningRelease
            try {
                rig.onPresenter { it.openSurface(); it.setOpenDetail(key) }
                withTimeout(8_000) { returning.await() }
                rig.onPresenter {
                    assertNotNull(rig.holdToken(key))
                    assertNotSame(first, rig.holdToken(key))
                    assertEquals(old, it.state.value.projectedDetails[key]?.live)
                }
                returningRelease.complete(Unit)
                rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
                rig.drain()
                assertTrue("surface hide and return never shrink: $seen", seen.all { it >= 3 })
            } finally { returningRelease.complete(Unit) }
        } finally { release.complete(Unit); bootstrapRelease.complete(Unit); observer?.cancel(); rig.close() }
    }

    @Test fun lateCancelledPageOnRetainedHostDoesNotAdvanceOrReleaseSuspendedHold() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            rig.endpoint.retainGatedReplyOnCancel = true
            release = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val token = checkNotNull(rig.holdToken(key))
            val pages = rig.holdPages(key)
            rig.onPresenter { it.closeSurface() }
            release.complete(Unit)
            rig.drain()
            rig.onPresenter { presenter ->
                rig.endHold(key, token, shows = true) // retired task cleanup
                assertSame(token, rig.holdToken(key))
                assertTrue(rig.holdSuspended(key))
                assertEquals(pages, rig.holdPages(key))
                assertEquals(old, presenter.state.value.projectedDetails[key]?.live)
            }
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun selectingAnotherThreadAfterReturnEndsSuspendedHold() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            release = rig.stageFollowerRestart(key)
            rig.onPresenter { it.closeSurface() }
            assertTrue(rig.holdSuspended(key))
            release.complete(Unit)
            rig.endpoint.live("%76", 8, "claude")
            rig.frame("B", 8, pane = "%76")
            rig.drain()
            rig.onPresenter {
                it.openSurface()
                it.select(rig.endpoint.threadKey("B"))
                assertNull(rig.holdToken(key))
                assertFalse(rig.hasHoldDeadline(key))
                assertEquals(1, it.state.value.projectedDetails[key]?.live?.size)
            }
            rig.frame("A", 7, event = "PostToolUse")
            rig.drain()
            assertNull(rig.holdToken(key))
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun manualResolveFailureOnReplacementPeerEndsSuspendedHoldWithoutBootstrap() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            release = rig.stageFollowerRestart(key)
            rig.onPresenter { it.closeSurface() }
            assertTrue(rig.holdSuspended(key))
            release.complete(Unit)
            rig.drain()
            val reads = rig.endpoint.pageOperations.size
            rig.endpoint.resolveFailureCodes["A"] = "fixtureManual"
            // A fresh peer must resolve its own handle before it can bootstrap.
            rig.onPresenter { it.setApplicationForeground(false); it.setApplicationForeground(true); it.openSurface(); it.setOpenDetail(key) }
            rig.await { it.ingestionReadStatuses[key]?.recovery == "manual" && rig.holdToken(key) == null }
            rig.drain()
            assertFalse(rig.hasHoldDeadline(key))
            assertEquals(reads, rig.endpoint.pageOperations.size)
            assertEquals(1, rig.presenter.state.value.projectedDetails[key]?.live?.size)
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun returnWithoutBootstrapArmsFreshSuspendedHoldDeadline() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            release = rig.stageFollowerRestart(key)
            rig.onPresenter { it.closeSurface() }
            release.complete(Unit)
            rig.drain()
            assertTrue(rig.holdSuspended(key))
            assertFalse(rig.hasHoldDeadline(key))
            rig.onPresenter {
                val connection = checkNotNull(rig.nativeHostEntries().values.first().connection)
                connection.onResync?.invoke("handle_A", null)
                assertFalse(rig.hasHoldDeadline(key))
            }
            rig.onPresenter { it.openSurface() }
            assertTrue(rig.holdSuspended(key))
            assertTrue(rig.hasHoldDeadline(key))
            withTimeout(12_000) { rig.presenter.state.first { rig.holdToken(key) == null } }
            assertFalse(rig.hasHoldDeadline(key))
            assertEquals(1, rig.presenter.state.value.projectedDetails[key]?.live?.size)
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun repeatedSurfaceHideRetiresReturnBootstrapAndKeepsOneHold() = runBlocking {
        val rig = Rig(nativeReads = true)
        var firstRelease: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val lastEntered = CompletableDeferred<JSONObject>()
        val lastRelease = CompletableDeferred<Unit>()
        val seen = CopyOnWriteArrayList<Int>()
        var observer: Job? = null
        try {
            val key = rig.loadedFollower()
            observer = launch(start = CoroutineStart.UNDISPATCHED) {
                rig.presenter.state.collect { seen.add(it.projectedDetails[key]?.live?.size ?: 0) }
            }
            firstRelease = rig.stageFollowerRestart(key)
            rig.onPresenter { it.closeSurface() }
            firstRelease.complete(Unit)
            rig.drain()
            rig.endpoint.retainGatedReplyOnCancel = true
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { it.openSurface(); it.setOpenDetail(key) }
            withTimeout(8_000) { entered.await() }
            val middle = rig.holdToken(key)
            rig.onPresenter { it.closeSurface() }
            assertSame(middle, rig.holdToken(key))
            assertTrue(rig.holdSuspended(key))
            release.complete(Unit)
            rig.drain()
            rig.frame("A", 7, event = "PostToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            rig.endpoint.pageGate = lastEntered to lastRelease
            rig.onPresenter { it.openSurface(); it.setOpenDetail(key) }
            withTimeout(8_000) { lastEntered.await() }
            rig.onPresenter {
                assertEquals(1, rig.holds().size)
                assertNotSame(middle, rig.holdToken(key))
            }
            lastRelease.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            rig.drain()
            assertTrue("repeated peeks never shrink: $seen", seen.all { it >= 3 })
        } finally { firstRelease?.complete(Unit); release.complete(Unit); lastRelease.complete(Unit); observer?.cancel(); rig.close() }
    }

    @Test fun backgroundMidHoldFiltersLifecycleThroughActivationRefill() = runBlocking {
        val rig = Rig(nativeReads = true)
        var oldRelease: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val seen = CopyOnWriteArrayList<Int>()
        var observer: Job? = null
        try {
            val key = rig.loadedFollower()
            oldRelease = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val token = rig.holdToken(key)
            val positions = rig.presentedPositions(key)
            observer = launch(start = CoroutineStart.UNDISPATCHED) {
                rig.presenter.state.collect { seen.add(it.projectedDetails[key]?.live?.size ?: 0) }
            }
            rig.onPresenter { it.setApplicationForeground(false) }
            assertSame(token, rig.holdToken(key))
            assertTrue(rig.holdSuspended(key))
            assertFalse(rig.hasHoldDeadline(key))
            oldRelease.complete(Unit)
            rig.frame("A", 7, event = "PreToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            rig.drain()
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            assertSame(positions, rig.presentedPositions(key))
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { it.setApplicationForeground(true) }
            withTimeout(8_000) { entered.await() }
            rig.frame("A", 7, event = "PostToolUse")
            rig.drain()
            rig.onPresenter {
                assertEquals(1, rig.holds().size)
                assertNotSame(token, rig.holdToken(key))
                assertEquals(old, it.state.value.projectedDetails[key]?.live)
            }
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            rig.drain()
            assertTrue("background and activation never shrink: $seen", seen.all { it >= 3 })
        } finally { oldRelease?.complete(Unit); release.complete(Unit); observer?.cancel(); rig.close() }
    }

    @Test fun lateBackgroundHostPageCannotAdvanceOrEndSuspendedHold() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            rig.endpoint.retainGatedReplyOnCancel = true
            release = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val token = checkNotNull(rig.holdToken(key))
            val pages = rig.holdPages(key)
            rig.onPresenter { it.setApplicationForeground(false) }
            release.complete(Unit)
            rig.drain()
            rig.onPresenter {
                rig.endHold(key, token, shows = false)
                assertSame(token, rig.holdToken(key))
                assertTrue(rig.holdSuspended(key))
                assertEquals(pages, rig.holdPages(key))
                assertEquals(old, it.state.value.projectedDetails[key]?.live)
            }
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun activationWithoutPageArmsFreshDeadline() = runBlocking {
        val rig = Rig(nativeReads = true)
        var oldRelease: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            oldRelease = rig.stageFollowerRestart(key)
            val oldDue = checkNotNull(rig.holdDeadlineDue(key))
            delay(1_000)
            rig.onPresenter { it.setApplicationForeground(false) }
            oldRelease.complete(Unit)
            assertTrue(rig.holdSuspended(key))
            assertFalse(rig.hasHoldDeadline(key))
            assertNull(rig.holdDeadlineDue(key))
            rig.endpoint.pageGate = entered to release
            var activated = 0L
            rig.onPresenter { activated = System.nanoTime(); it.setApplicationForeground(true) }
            withTimeout(8_000) { entered.await() }
            assertTrue(rig.hasHoldDeadline(key))
            val freshDue = checkNotNull(rig.holdDeadlineDue(key))
            assertTrue(freshDue - oldDue > 0)
            assertTrue("activation grants a fresh full interval", freshDue - activated >= AgentTranscriptReplacement.DEADLINE_MILLIS * 1_000_000)
            withTimeout(12_000) { rig.presenter.state.first { rig.holdToken(key) == null } }
            assertFalse(rig.hasHoldDeadline(key))
            assertNull(rig.holdDeadlineDue(key))
            assertEquals(1, rig.presenter.state.value.projectedDetails[key]?.live?.size)
        } finally { oldRelease?.complete(Unit); release.complete(Unit); rig.close() }
    }

    @Test fun suspendedDeadlineRequiresActiveAppAndDemandedSurface() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            release = rig.stageFollowerRestart(key)
            val token = rig.holdToken(key)
            rig.onPresenter { it.closeSurface(); it.setApplicationForeground(false) }
            release.complete(Unit)
            assertSame(token, rig.holdToken(key))
            rig.onPresenter { it.openSurface() }
            assertFalse("surface return while inactive", rig.hasHoldDeadline(key))
            rig.onPresenter { it.closeSurface(); it.setApplicationForeground(true) }
            assertSame(token, rig.holdToken(key))
            assertTrue(rig.holdSuspended(key))
            assertFalse("activation while hidden", rig.hasHoldDeadline(key))
            rig.frame("A", 7, event = "PostToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            rig.onPresenter { it.openSurface() }
            val deadline = checkNotNull(rig.holdDeadline(key))
            rig.onPresenter { it.openSurface(); it.setApplicationForeground(true) }
            assertSame("neither repeated transition re-arms the timer", deadline, rig.holdDeadline(key))
            assertSame(token, rig.holdToken(key))
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun backgroundWithoutInFlightHoldProtectsActivationOrdering() = runBlocking {
        val rig = Rig(nativeReads = true)
        var oldRelease: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val seen = CopyOnWriteArrayList<Int>()
        var observer: Job? = null
        try {
            val key = rig.loadedFollower()
            oldRelease = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val retired = checkNotNull(rig.holdToken(key))
            rig.onPresenter {
                // A no-publish interrupted read can leave Core smaller than
                // presentation without any replacement currently in flight.
                rig.endHold(key, retired, shows = false)
                assertNull(rig.holdToken(key))
                it.setApplicationForeground(false)
                assertTrue(rig.holdSuspended(key))
                assertNotSame(retired, rig.holdToken(key))
            }
            oldRelease.complete(Unit)
            observer = launch(start = CoroutineStart.UNDISPATCHED) {
                rig.presenter.state.collect { seen.add(it.projectedDetails[key]?.live?.size ?: 0) }
            }
            rig.frame("A", 7, event = "PreToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { it.setApplicationForeground(true) }
            withTimeout(8_000) { entered.await() }
            rig.frame("A", 7, event = "PostToolUse")
            rig.drain()
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            rig.drain()
            assertTrue("closure protects activation ordering: $seen", seen.all { it >= 3 })
        } finally { oldRelease?.complete(Unit); release.complete(Unit); observer?.cancel(); rig.close() }
    }

    @Test fun secondResyncKeepsStagedRowsWhileSuccessorWaitsForRetiredMutex() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        var oldRelease: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            rig.endpoint.retainGatedReplyOnCancel = true
            oldRelease = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val token = rig.holdToken(key)
            val retryOwner = Job()
            rig.onPresenter { rig.installFirstRetryOwner(key, retryOwner); rig.endpoint.resync("A") }
            withTimeout(8_000) { while (!rig.holdSuspended(key)) delay(10) }
            assertSame(token, rig.holdToken(key))
            assertTrue("resync retires a direct first-read retry owner too", retryOwner.isCancelled)
            rig.frame("A", 7, event = "PostToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            rig.endpoint.pageGate = entered to release
            oldRelease.complete(Unit)
            withTimeout(8_000) { entered.await() }
            assertNotSame(token, rig.holdToken(key))
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
        } finally { oldRelease?.complete(Unit); release.complete(Unit); rig.close() }
    }

    @Test(timeout = 40_000) fun interruptedPreBeginHandoverKeepsRowsPastItsDeadline() = runBlocking<Unit> {
        for (cancelled in listOf(false, true)) {
            val rig = Rig(nativeReads = true)
            var release: CompletableDeferred<Unit>? = null
            try {
                val key = rig.loadedFollower()
                rig.endpoint.retainGatedReplyOnCancel = true
                release = rig.stageFollowerRestart(key)
                val old = rig.presenter.state.value.projectedDetails[key]?.live
                val token = checkNotNull(rig.holdToken(key))
                val due = checkNotNull(rig.holdDeadlineDue(key))
                rig.onPresenter { rig.endpoint.resync("A") }
                rig.await { rig.holdSuspended(key) }
                // The successor was enqueued by resync before this dispatcher
                // barrier; the retained old read still owns its operation lock.
                rig.onPresenter { }
                assertSame("the successor still waits before begin", token, rig.holdToken(key))
                if (cancelled) rig.onPresenter { rig.cancelProjection(key) }
                else rig.onPresenter { rig.nativeHostEntries().values.distinct().forEach { it.connection?.close() } }
                release.complete(Unit)
                withTimeout(8_000) { while (!rig.readsIdle(key)) delay(20) }
                assertNotSame("the interrupted read owns no remaining gate", token, rig.holdToken(key))
                assertNotNull(rig.holdToken(key))
                assertTrue(rig.holdSuspended(key))
                assertTrue(rig.hasHoldDeadline(key))
                assertEquals("protection cannot extend the wait", due, rig.holdDeadlineDue(key))
                assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
                val entered = CompletableDeferred<JSONObject>()
                val resumed = CompletableDeferred<Unit>()
                rig.endpoint.pageGate = entered to resumed
                try {
                    rig.frame("A", 7, event = "PostToolUse")
                    rig.drain()
                    assertEquals("lifecycle cannot publish discarded staging", old, rig.presenter.state.value.projectedDetails[key]?.live)
                    if (!entered.isCompleted) rig.onPresenter { it.refreshVisibleTranscript(key) }
                    withTimeout(8_000) { entered.await() }
                    assertNotNull("reconnect protects the rows before", rig.holdToken(key))
                    assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
                    resumed.complete(Unit)
                    rig.await { it.projectedDetails[key]?.live == old && rig.holdToken(key) == null && rig.readsIdle(key) }
                    delay((due - System.nanoTime() + 1_000_000_000).coerceAtLeast(0) / 1_000_000)
                    assertEquals("no retired timer publishes later", old, rig.presenter.state.value.projectedDetails[key]?.live)
                } finally { resumed.complete(Unit) }
            } finally { release?.complete(Unit); rig.close() }
        }
    }

    @Test fun connectionClosingBetweenRefillPagesKeepsRowsThroughLifecycleAndReconnect() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        val stopped = CompletableDeferred<Pair<Any, Long>>()
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        var observer: Job? = null
        val seen = mutableListOf<Int>()
        try {
            val key = rig.loadedFollower()
            val old = checkNotNull(rig.presenter.state.value.projectedDetails[key]).live
            val connection = checkNotNull(rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
            val reads = rig.endpoint.pageOperations.size
            observer = launch(start = CoroutineStart.UNDISPATCHED) {
                rig.presenter.state.collect { seen.add(it.projectedDetails[key]?.live?.size ?: 0) }
            }
            rig.onPresenter {
                rig.diagnosticHook = { event, fields ->
                    if (event == "agent_ingestion_window_read" && fields["operation"] == "bootstrap" && fields["accepted"] == "true") {
                        rig.diagnosticHook = null
                        // Commit and ACK have finished; no refill read has
                        // started. The presenter-owned job survives this close.
                        val token = checkNotNull(rig.holdToken(key))
                        val due = checkNotNull(rig.holdDeadlineDue(key))
                        connection.close()
                        stopped.complete(token to due)
                    }
                }
                rig.endpoint.resync("A")
            }
            val (retired, due) = withTimeout(8_000) { stopped.await() }
            withTimeout(8_000) { while (!rig.readsIdle(key)) delay(20) }
            assertEquals("closure was between bootstrap and the first older read", listOf("bootstrap"), rig.endpoint.pageOperations.drop(reads))
            assertTrue("the presenter job reached generic staleEpoch cleanup", rig.logs.any {
                it.first == "agent_ingestion_prefetch_failed" && it.second["errorType"] == "IllegalStateException" && it.second["code"] == "staleEpoch"
            })
            val protection = rig.holdToken(key)
            val protectionDue = rig.holdDeadlineDue(key)
            rig.endpoint.pageGate = entered to release
            rig.frame("A", 7, event = "PostToolUse")
            rig.drain()
            assertEquals("between-page close must not expose staging on lifecycle", old, rig.presenter.state.value.projectedDetails[key]?.live)
            assertNotNull(protection)
            assertNotSame(retired, protection)
            assertEquals("protection inherits the existing deadline", due, protectionDue)
            if (!entered.isCompleted) rig.onPresenter { it.refreshVisibleTranscript(key) }
            withTimeout(8_000) { entered.await() }
            assertEquals("bootstrap", entered.await().optString("operation"))
            assertNotSame("the next bootstrap owns fresh protection", protection, rig.holdToken(key))
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.live == old && rig.holdToken(key) == null && rig.readsIdle(key) }
            assertFalse(rig.hasHoldDeadline(key))
            assertTrue("no smaller transcript was presented: $seen", seen.all { it >= old.size })
        } finally { rig.diagnosticHook = null; release.complete(Unit); observer?.cancel(); rig.close() }
    }

    @Test(timeout = 20_000) fun interruptedProtectionPublishesByInheritedDeadline() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            release = rig.stageFollowerRestart(key)
            val due = checkNotNull(rig.holdDeadlineDue(key))
            rig.onPresenter { rig.protectInterrupted(key); rig.cancelPrefetch(key) }
            rig.nativeThreads(key).forEach { assertNull(it.window); assertNull(it.liveCursor) }
            release.complete(Unit)
            assertEquals(due, rig.holdDeadlineDue(key))
            delay((due - System.nanoTime() + 1_000_000_000).coerceAtLeast(0) / 1_000_000)
            rig.await { rig.holdToken(key) == null && it.projectedDetails[key]?.live?.size == 1 }
            assertFalse(rig.hasHoldDeadline(key))
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun genericSuccessorOpenFailureReleasesCapturedHandoverToken() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            rig.endpoint.retainGatedReplyOnCancel = true
            release = rig.stageFollowerRestart(key)
            rig.onPresenter {
                rig.suspendHoldWithoutDeadline(key)
                rig.discardHostEntries(rig.nativeHostEntries())
                rig.endpoint.nativeOpenFails = true
                it.refreshVisibleTranscript(key)
            }
            rig.await { rig.holdToken(key) == null }
            assertFalse(rig.hasHoldDeadline(key))
            assertEquals(1, rig.presenter.state.value.projectedDetails[key]?.live?.size)
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun delayedEvictionCannotRetireFreshReturnHoldOrFreshWindow() = runBlocking {
        val rig = Rig(nativeReads = true)
        var oldRelease: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            oldRelease = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val positions = rig.presentedPositions(key)
            val token = rig.holdToken(key)
            rig.onPresenter { it.setApplicationForeground(false) }
            oldRelease.complete(Unit)
            rig.holdEvictions = true
            rig.evictCore()
            withTimeout(8_000) { while (rig.heldEvictions.isEmpty()) delay(10) }
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { it.setApplicationForeground(true) }
            withTimeout(8_000) { entered.await() }
            val fresh = rig.holdToken(key)
            assertNotSame(token, fresh)
            rig.releaseEvictions()
            assertSame(fresh, rig.holdToken(key))
            assertSame(positions, rig.presentedPositions(key))
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            rig.drain()
            rig.onPresenter { assertTrue(rig.nativeThreads(key).all { !it.coreEvicted }) }
            val reads = rig.endpoint.pageOperations.toList()
            rig.onPresenter { it.refreshVisibleTranscript(key) }
            rig.drain()
            assertEquals("a stale eviction cannot release/rebootstrap the fresh window", reads, rig.endpoint.pageOperations.toList())
        } finally { oldRelease?.complete(Unit); release.complete(Unit); rig.close() }
    }

    @Test fun foregroundEvictionKeepsReplacementRowsAndPositions() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            val key = rig.loadedFollower()
            rig.endpoint.retainGatedReplyOnCancel = true
            release = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val token = rig.holdToken(key)
            val positions = rig.presentedPositions(key)
            rig.evictCore()
            rig.drain()
            assertSame(token, rig.holdToken(key))
            assertSame(positions, rig.presentedPositions(key))
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            release.complete(Unit)
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            assertEquals(listOf("record_handle_A_8", "record_handle_A_9", "record_handle_A_10"),
                rig.presenter.state.value.projectedDetails[key]?.live?.map { it.recordID })
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test fun coldDetailDiscoversPromptsAtContentReadyAndReopensAnInterruptedScan() = runBlocking {
        val rig = Rig(nativeReads = true)
        val bootstrap = CompletableDeferred<Unit>()
        val scan = CompletableDeferred<Unit>()
        val reopened = CompletableDeferred<Unit>()
        try {
            val key = rig.selectedDetailWithoutPage()
            rig.endpoint.replyGates["page.end" to "handle_A"] = bootstrap
            rig.onPresenter { it.refreshVisibleTranscript(key) }
            rig.await { "A" in rig.endpoint.pageReads }
            rig.drain()
            assertTrue(rig.endpoint.requests("search").isEmpty())
            assertNull(rig.presenter.state.value.promptScanningThread)

            rig.endpoint.replyGates["search.end" to ""] = scan
            bootstrap.complete(Unit)
            val shown = rig.await { it.detail?.window != null && key !in it.loadingTranscriptThreads }
            assertTrue(shown.detail!!.prompts.isEmpty())
            // The composed detail's content-ready effect, then a tap on the list.
            rig.onPresenter { it.scanUserPrompts(key); it.scanUserPrompts(key) }
            rig.await { rig.endpoint.requests("search").size == 1 }
            rig.onPresenter { it.setApplicationForeground(false) }
            scan.complete(Unit)

            // The same content stays composed. Its ready effect cannot fire again.
            rig.endpoint.replyGates["page.end" to "handle_A"] = reopened
            rig.onPresenter { it.setApplicationForeground(true) }
            rig.await { rig.endpoint.pageReads.count { session -> session == "A" } == 2 }
            rig.drain()
            assertEquals(1, rig.endpoint.requests("search").size)
            reopened.complete(Unit)
            rig.await { it.promptIndexes[key]?.scanComplete == true && it.promptScanningThread == null }
            rig.onPresenter { it.scanUserPrompts(key) }
            rig.drain()
            assertEquals(listOf("", "", "older_handle_A"), rig.endpoint.requests("search").map { it.optString("cursor") })
        } finally {
            bootstrap.complete(Unit); scan.complete(Unit); reopened.complete(Unit); rig.close()
        }
    }

    @Test fun aReaderBackFromTheBackgroundRescansPromptsSentFromElsewhere() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            val key = rig.selectedDetailWithoutPage()
            rig.onPresenter { it.refreshVisibleTranscript(key) }
            rig.await { it.detail?.window != null && key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.scanUserPrompts(key) }
            rig.await { it.promptIndexes[key]?.scanComplete == true && it.promptScanningThread == null }
            assertEquals(listOf("prompt_2", "prompt_1"), rig.presenter.state.value.promptIndexes.getValue(key).scanned.map { it.recordID })

            // Away, the person prompts the agent from another device. The
            // host service they share keeps its epoch, and this thread's
            // activity has not reached the app yet when it comes back.
            rig.endpoint.newerPrompt = true
            rig.onPresenter { it.setApplicationForeground(false) }
            rig.onPresenter { it.setApplicationForeground(true) }
            rig.await { rig.endpoint.pageReads.count { session -> session == "A" } == 2 && rig.readsIdle(key) }
            rig.drain()
            // Opening the list asks again.
            rig.onPresenter { it.scanUserPrompts(key) }
            try {
                rig.await { it.promptIndexes[key]?.scanned?.firstOrNull()?.recordID == "prompt_3" && it.promptScanningThread == null }
            } catch (failure: AssertionError) {
                throw AssertionError("the list kept its scan from before the background: " +
                    "search=${rig.endpoint.requests("search").map { it.optString("cursor") }}", failure)
            }
            assertEquals(listOf("prompt_3", "prompt_2", "prompt_1"),
                rig.presenter.state.value.promptIndexes.getValue(key).scanned.map { it.recordID })
            // One scan after the return, and a later request on the same connection keeps it.
            rig.onPresenter { it.scanUserPrompts(key) }
            rig.drain()
            assertEquals(listOf("", "older_handle_A", "", "older_handle_A"), rig.endpoint.requests("search").map { it.optString("cursor") })
        } finally { rig.close() }
    }

    @Test fun explicitPromptListDemandCanStartWhileTheBootstrapIsPending() = runBlocking {
        val rig = Rig(nativeReads = true)
        val bootstrap = CompletableDeferred<Unit>()
        try {
            val key = rig.selectedDetailWithoutPage()
            rig.endpoint.replyGates["page.end" to "handle_A"] = bootstrap
            rig.onPresenter { it.refreshVisibleTranscript(key) }
            rig.await { "A" in rig.endpoint.pageReads }
            rig.onPresenter { it.scanUserPrompts(key) }
            val partial = rig.await { it.promptIndexes[key]?.hasScan == true }
            assertNull(partial.detail?.window)
            assertEquals(listOf(""), rig.endpoint.requests("search").map { it.optString("cursor") })
            bootstrap.complete(Unit)
            rig.await { it.promptIndexes[key]?.scanComplete == true }
            assertEquals(listOf("", "older_handle_A"), rig.endpoint.requests("search").map { it.optString("cursor") })
        } finally { bootstrap.complete(Unit); rig.close() }
    }

    @Test fun stalePromptScanRecoversAfterSameRelayHistoryAckBeforeBackoff() = runBlocking {
        for (partial in listOf(false, true)) {
            val clock = RelayClock()
            val rig = Rig(nativeReads = true, clock = clock)
            val refused = CompletableDeferred<Unit>()
            val ackEntered = CompletableDeferred<JSONObject>()
            val ackReleased = CompletableDeferred<Unit>()
            try {
                rig.endpoint.prompts = true
                rig.endpoint.pagedHistory = true
                val key = openThread(rig, clock, "A", 7)
                val peer = checkNotNull(rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
                val before = clock.now
                if (partial) rig.endpoint.failNextPromptContinuation = "staleBinding"
                else rig.endpoint.promptErrors.add("staleBinding")
                rig.endpoint.replyGates["error" to ""] = refused
                clock.call { rig.presenter.scanUserPrompts(key) }
                clock.until { !rig.endpoint.replyGates.containsKey("error" to "") }
                val reads = rig.endpoint.pageReads.size
                clock.call { rig.presenter.loadMore(key) }
                clock.until { rig.endpoint.pageReads.size > reads && rig.readsIdle(key) }
                assertEquals("before", rig.endpoint.pageOperations.last())
                refused.complete(Unit)
                clock.until { rig.presenter.state.value.promptScanningThread == null }
                val index = rig.presenter.state.value.promptIndexes[key]
                assertEquals(if (partial) listOf("prompt_2") else emptyList(), index?.scanned.orEmpty().map { it.recordID })
                assertFalse(index?.scanComplete == true)
                val priorRequests = if (partial) listOf("", "older_handle_A") else listOf("")
                assertEquals(priorRequests, rig.endpoint.requests("search").map { it.optString("cursor") })
                assertTrue("a page ACKed before the failure cannot wake it", rig.promptDiagnostics("retry").isEmpty())

                clock.call {
                    rig.endpoint.pageAckGate = ackEntered to ackReleased
                    rig.presenter.loadMore(key)
                }
                clock.until { ackEntered.isCompleted }
                assertEquals(priorRequests, rig.endpoint.requests("search").map { it.optString("cursor") })
                ackReleased.complete(Unit)
                clock.until { rig.readsIdle(key) }
                assertSame(peer, rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
                assertEquals("before", rig.endpoint.pageOperations.last())
                try {
                    clock.until {
                        rig.presenter.state.value.promptIndexes[key]?.scanComplete == true &&
                            rig.presenter.state.value.promptScanningThread == null
                    }
                } catch (failure: TimeoutCancellationException) {
                    throw AssertionError("The acknowledged history page on the retained relay did not complete the prompt index", failure)
                }
                assertEquals(before, clock.now)
                assertEquals(listOf("prompt_2", "prompt_1"), rig.presenter.state.value.promptIndexes.getValue(key).scanned.map { it.recordID })
                assertEquals(priorRequests + listOf("", "older_handle_A"), rig.endpoint.requests("search").map { it.optString("cursor") })
                assertEquals("0", rig.promptDiagnostics("retry").single()["delayMs"])
            } finally { refused.complete(Unit); ackReleased.complete(Unit); clock.call { rig.close() } }
        }
    }

    @Test fun firstForegroundPromptScanFailureRecoversOnLaterHistoryAck() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            rig.endpoint.prompts = true
            rig.endpoint.pagedHistory = true
            val key = openThread(rig, clock, "A", 7)
            val previous = checkNotNull(rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
            val before = clock.now
            clock.call {
                rig.presenter.setApplicationForeground(false)
                rig.endpoint.promptErrors.add("staleBinding")
                rig.presenter.setApplicationForeground(true)
            }
            clock.until { rig.promptDiagnostics("stopped").singleOrNull()?.get("reason") == "staleBinding" &&
                rig.presenter.state.value.promptIndexes[key]?.scanComplete == true }
            assertTrue(previous.isClosed)
            val current = checkNotNull(rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
            assertNotSame(previous, current)
            assertEquals(before, clock.now)
            assertEquals(listOf("", "", "older_handle_A"), rig.endpoint.requests("search").map { it.optString("cursor") })
            assertEquals("0", rig.promptDiagnostics("retry").single()["delayMs"])
        } finally { clock.call { rig.close() } }
    }

    @Test fun sourcePromptRefusalCanBeRecheckedByCanonicalHistoryOrListOpen() = runBlocking {
        for (requested in listOf(false, true)) {
            val clock = RelayClock()
            val rig = Rig(provider = "codex", nativeReads = true, clock = clock)
            var stage = "loading the app server page"
            try {
                rig.endpoint.prompts = true
                rig.endpoint.windowSourcePrefix = "codex-appserver:"
                val key = openThread(rig, clock, "A", 7)
                val peer = checkNotNull(rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
                stage = "receiving the source refusal"
                rig.endpoint.promptErrors.add("searchUnsupported")
                clock.call { rig.presenter.scanUserPrompts(key) }
                clock.until { rig.promptDiagnostics("stopped").singleOrNull()?.get("reason") == "unsupported" &&
                    rig.presenter.state.value.promptScanningThread == null }
                if (requested) {
                    stage = "rechecking on list open"
                    clock.call { rig.presenter.scanUserPrompts(key) }
                } else {
                    stage = "rechecking after the canonical ACK"
                    clock.call {
                        rig.endpoint.windowSourcePrefix = "codex-history:"
                        rig.endpoint.resync("A")
                    }
                }
                clock.until { rig.presenter.state.value.promptIndexes[key]?.scanComplete == true }
                assertSame(peer, rig.nativeHostEntries().values.first { it.threads.containsKey(key) }.connection)
                assertEquals(listOf("", "", "older_handle_A"), rig.endpoint.requests("search").map { it.optString("cursor") })
            } catch (failure: TimeoutCancellationException) {
                throw AssertionError("$stage, pages=${rig.endpoint.pageOperations}, " +
                    "scan=${rig.logs.filter { it.first == "v2-prompts" }}, " +
                    "failures=${rig.logs.filter { it.first == "agent_ingestion_projection_failed" }}", failure)
            } finally { clock.call { rig.close() } }
        }
    }

    @Test fun promptScanDoesNotRetryAfterCloseOrUnsupported() = runBlocking {
        for (unsupported in listOf(false, true)) {
            val clock = RelayClock()
            val rig = Rig(nativeReads = true, clock = clock)
            try {
                rig.endpoint.prompts = true
                val key = openThread(rig, clock, "A", 7)
                rig.endpoint.promptErrors.add(if (unsupported) "searchUnsupported" else "staleBinding")
                clock.call { rig.presenter.scanUserPrompts(key) }
                clock.until { rig.promptDiagnostics("stopped").size == 1 && rig.presenter.state.value.promptScanningThread == null }
                if (unsupported) {
                    val reads = rig.endpoint.pageReads.size
                    clock.call { rig.endpoint.resync("A") }
                    clock.until { rig.endpoint.pageReads.size > reads && rig.readsIdle(key) }
                } else {
                    clock.call { rig.presenter.setOpenDetail(null) }
                }
                clock.advance(60_000)
                assertEquals(1, rig.endpoint.requests("search").size)
                assertTrue(rig.promptDiagnostics("retry").isEmpty())
                assertEquals(if (unsupported) "unsupported" else "staleBinding", rig.promptDiagnostics("stopped").single()["reason"])
            } finally { clock.call { rig.close() } }
        }
    }

    @Test fun promptScanTimedRetriesHaveABoundedBackoff() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            rig.endpoint.prompts = true
            rig.endpoint.pagedHistory = true
            val key = openThread(rig, clock, "A", 7)
            repeat(7) { rig.endpoint.promptErrors.add("staleBinding") }
            clock.call { rig.presenter.scanUserPrompts(key) }
            clock.until { rig.promptDiagnostics("stopped").size == 1 && rig.presenter.state.value.promptScanningThread == null }
            clock.call { rig.presenter.loadMore(key) }
            clock.until { rig.promptDiagnostics("stopped").size == 2 && rig.readsIdle(key) }
            val delays = listOf(1_000L, 3_000L, 10_000L, 30_000L)
            for ((index, delayMs) in delays.withIndex()) {
                clock.advance(delayMs - 1)
                assertEquals(index + 2, rig.endpoint.requests("search").size)
                clock.advance(1)
                clock.until { rig.promptDiagnostics("stopped").size == index + 3 && rig.presenter.state.value.promptScanningThread == null }
            }
            clock.advance(60_000)
            assertEquals(6, rig.endpoint.requests("search").size)
            clock.call { rig.presenter.loadMore(key) }
            clock.until { rig.promptDiagnostics("stopped").size == 7 && rig.readsIdle(key) }
            clock.call { repeat(3) { rig.presenter.scanUserPrompts(key) } }
            clock.until { rig.presenter.state.value.promptIndexes[key]?.scanComplete == true }
            assertEquals(9, rig.endpoint.requests("search").size)
            assertEquals(listOf("0") + delays.map(Long::toString) + listOf("0", "0"), rig.promptDiagnostics("retry").map { it["delayMs"] })
            assertEquals((1..7).map(Int::toString), rig.promptDiagnostics("retry").map { it["attempt"] })
        } finally { clock.call { rig.close() } }
    }

    @Test fun optionalReadsResumeAfterTheSameConnectionsFirstPage() = runBlocking {
        checkOptionalReadsWait(cancel = false)
    }

    @Test fun cancellingTheFirstPageReleasesOptionalReadsAndAnExpiredPromptCursorRecovers() = runBlocking {
        checkOptionalReadsWait(cancel = true)
    }

    private suspend fun checkOptionalReadsWait(cancel: Boolean) {
        val rig = Rig(provider = "codex", nativeReads = true)
        val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "codex", nativeReads = true)
        val blocked = CompletableDeferred<Unit>()
        try {
            rig.register(other)
            rig.endpoint.pagedHistory = true
            rig.endpoint.prompts = true
            rig.endpoint.inventory.addAll(listOf("A", "B"))
            val a = rig.endpoint.threadKey("A")
            val b = rig.endpoint.threadKey("B")
            rig.startInventory()
            rig.await { listOf(a, b).all { key -> key in rig.sources() } }

            rig.endpoint.replyGates["page.end" to "handle_B"] = blocked
            rig.onPresenter { it.select(b) }
            rig.await { "B" in rig.endpoint.pageReads }
            rig.onPresenter { it.select(a); it.setOpenDetail(a) }
            rig.await { it.detail?.row?.key == a && it.detail.window != null && a !in it.loadingTranscriptThreads }
            rig.onPresenter { it.scanUserPrompts(a) }
            val partial = rig.await { it.promptIndexes[a]?.hasScan == true }.promptIndexes.getValue(a)
            assertEquals(listOf("prompt_2"), partial.scanned.map { it.recordID })
            assertFalse(partial.merge(emptyList(), hasOlder = true, hasNewer = false).exact)

            // Even the fixture's service epoch string is identical. This other
            // connection's bootstrap and optional metadata both make progress.
            other.live("%75", 7, "codex")
            rig.frame("D", 7, endpoint = other)
            rig.await { other.requests("summary", "handle_D").isNotEmpty() }
            rig.drain()
            assertEquals(listOf("bootstrap"), rig.endpoint.requests("window.read", "handle_A").map { it.getString("operation") })
            assertTrue(rig.endpoint.requests("summary", "handle_A").isEmpty())
            assertEquals(listOf(""), rig.endpoint.requests("search").map { it.optString("cursor") })

            if (cancel) {
                rig.endpoint.expireNextPromptCursor = true
                rig.onPresenter { rig.cancelProjection(b) }
            } else blocked.complete(Unit)
            rig.await { it.promptIndexes[a]?.scanComplete == true && rig.readsIdle(a) &&
                rig.endpoint.requests("summary", "handle_A").isNotEmpty() }
            assertEquals(listOf("bootstrap", "before", "before"), rig.endpoint.requests("window.read", "handle_A").map { it.getString("operation") })
            assertEquals(1, rig.endpoint.requests("summary", "handle_A").size)
            val cursors = listOf("", "older_handle_A")
            assertEquals(if (cancel) cursors + cursors else cursors, rig.endpoint.requests("search").map { it.optString("cursor") })
            val complete = rig.presenter.state.value.promptIndexes.getValue(a)
            assertEquals(listOf("prompt_2", "prompt_1"), complete.scanned.map { it.recordID })
            assertTrue(complete.merge(emptyList(), hasOlder = true, hasNewer = false).exact)
        } finally { blocked.complete(Unit); rig.close() }
    }

    @Test fun foregroundArrivingDuringThePrefetchDrainGetsTheNextRead() = runBlocking {
        val rig = Rig(nativeReads = true)
        val bootstrap = CompletableDeferred<Unit>()
        val drain = CompletableDeferred<Unit>()
        val sibling = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            val before = rig.endpoint.requests("window.read", "handle_A").size
            rig.endpoint.replyGates["page.end" to "handle_A"] = bootstrap
            rig.onPresenter { it.loadNewer(key, latest = true) }
            rig.await { rig.endpoint.requests("window.read", "handle_A").size == before + 1 }
            val unsubscribes = rig.endpoint.unsubscribes.size
            rig.endpoint.replyGates["ack" to "handle_A"] = drain
            bootstrap.complete(Unit)
            rig.await { rig.endpoint.unsubscribes.size > unsubscribes }

            rig.endpoint.replyGates["page.end" to "handle_B"] = sibling
            rig.endpoint.live("%76", 8, "claude")
            rig.frame("B", 8, pane = "%76")
            rig.await { rig.nativeThreads(rig.endpoint.threadKey("B")).isNotEmpty() }
            drain.complete(Unit)
            rig.await { "B" in rig.endpoint.pageReads }
            rig.drain()
            assertEquals(before + 1, rig.endpoint.requests("window.read", "handle_A").size)
            sibling.complete(Unit)
            rig.await { rig.readsIdle(key) && it.detail?.live?.size == 3 }
            assertEquals(listOf("bootstrap", "before", "before"),
                rig.endpoint.requests("window.read", "handle_A").drop(before).map { it.getString("operation") })
        } finally { bootstrap.complete(Unit); drain.complete(Unit); sibling.complete(Unit); rig.close() }
    }

    @Test fun newBindingGetsItsOwnDeferredCodexSummary() = runBlocking {
        val rig = Rig(provider = "codex", nativeReads = true)
        val sibling = CompletableDeferred<Unit>()
        try {
            rig.endpoint.inventory.addAll(listOf("A", "B"))
            rig.startInventory()
            val a = rig.endpoint.threadKey("A")
            val b = rig.endpoint.threadKey("B")
            rig.await { listOf(a, b).all { key -> key in rig.sources() } }
            rig.endpoint.replyGates["page.end" to "handle_B"] = sibling
            rig.onPresenter { it.select(b) }
            rig.await { "B" in rig.endpoint.pageReads }
            rig.onPresenter { it.select(a); it.setOpenDetail(a) }
            rig.await { it.detail?.row?.key == a && it.detail.window != null && rig.projectionIdle(a) }

            // A live pane replaces the inventory binding while its summary is parked.
            val inventoryToken = rig.sourceToken(a)
            rig.endpoint.live("%75", 7, "codex")
            rig.frame("A", 7)
            rig.await { rig.observed("A") == false && rig.sourceToken(a) != inventoryToken && rig.projectionIdle(a) }
            val pages = rig.endpoint.pageReads.count { it == "A" }
            rig.onPresenter { it.loadNewer(a, latest = true) }
            rig.await { rig.endpoint.pageReads.count { session -> session == "A" } > pages && rig.projectionIdle(a) }
            assertTrue(rig.endpoint.requests("summary", "handle_A").isEmpty())
            sibling.complete(Unit)
            rig.await {
                val id = rig.endpoint.requests("summary", "handle_A").singleOrNull()?.getString("id")
                id != null && rig.logs.any { (event, fields) ->
                    event == "agent_ingestion_commit" && fields["request"] == id && fields["accepted"] == "true"
                }
            }
            assertEquals(1, rig.endpoint.requests("summary", "handle_A").size)
        } finally { sibling.complete(Unit); rig.close() }
    }

    @Test fun heldOpeningAndReleaseLeaveAnotherHostsCardFreeToSubscribe() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true)
        val hello = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        try {
            rig.register(other)
            other.inventory.add("B")
            rig.startInventory(other)
            val b = other.threadKey("B")
            rig.await { b in rig.sources() }
            rig.endpoint.replyGates["hello" to ""] = hello
            rig.startInventory()
            rig.await { !rig.endpoint.replyGates.containsKey("hello" to "") }
            rig.onPresenter { it.setCardVisible(b, true) }
            rig.await { rig.nativeThreads(b).any { thread -> thread.fast == false } }
            rig.onPresenter { it.setCardVisible(b, false) }
            rig.await { rig.nativeThreads(b).all { thread -> thread.fast == null } }
            assertTrue(rig.nativeHostEntries().values.any { it.endpoint === rig.endpoint && it.opening.isActive })
            hello.complete(Unit)
            val a = rig.loadedFollower()
            rig.onPresenter { it.setCardVisible(a, true) }
            rig.await { rig.nativeThreads(a).any { thread -> thread.fast == true } }
            rig.endpoint.replyGates["window.released" to "handle_A"] = release
            rig.onPresenter {
                val (_, connection) = it.nativeConnection(rig.endpoint)
                connection.onCapacity!!.invoke("handle_A")
                it.setOpenDetail(null)
                it.select(null)
            }
            rig.await { !rig.endpoint.replyGates.containsKey("window.released" to "handle_A") }
            rig.onPresenter { it.setCardVisible(b, true) }
            rig.await { rig.nativeThreads(b).any { thread -> thread.fast == false } }
            assertTrue(a in rig.presenter.state.value.ingestionCapacityThreads)
            assertFalse(release.isCompleted)
            release.complete(Unit)
            rig.await { a !in it.ingestionCapacityThreads && rig.nativeThreads(a).any { thread -> thread.fast == false } }
        } finally { hello.complete(Unit); release.complete(Unit); rig.close() }
    }

    @Test fun selectedWatchLeadsCardChangesAndTakesADisplacedCardsSlotAtCapacity() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            val handles = linkedMapOf<String, String>()
            rig.onPresenter {
                val (host, _) = it.nativeConnection(rig.endpoint)
                repeat(65) { index ->
                    host.threads[rig.endpoint.threadKey("S$index")] = AgentCenterPresenter.NativeThread("handle_$index")
                }
                host.threads.forEach { (key, thread) -> handles[key] = thread.handle }
            }
            // Pick a detail late in the map's traversal; every other card changes in the same pass.
            val cards = handles.keys.take(64)
            val selected = cards.last()
            rig.onPresenter {
                cards.forEach { key -> it.setCardVisible(key, true) }
                it.setOpenDetail(selected)
            }
            rig.await { cards.all { key -> rig.nativeThreads(key).first().fast == false } }
            assertEquals(handles.getValue(selected), rig.endpoint.requests("subscribe").first().getString("thread"))

            val next = handles.keys.last()
            rig.onPresenter { it.setOpenDetail(next) }
            rig.await { rig.nativeThreads(next).first().fast == false }
            assertEquals(64, handles.keys.count { rig.nativeThreads(it).first().fast != null })
            assertEquals(1, rig.endpoint.requests("subscribe", handles.getValue(next)).size)
            assertTrue(rig.logs.none { it.first == "agent_ingestion_interest_failed" })
        } finally { rig.close() }
    }

    @Test fun selectedAckReleasesOtherHostInventoryWhileACardSubscribeIsPending() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val card = CompletableDeferred<Unit>()
        val selected = CompletableDeferred<Unit>()
        try {
            val b = openThread(rig, clock, "B", 8)
            val a = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.setCardVisible(b, true) }
            clock.advance(100)
            clock.call { rig.presenter.closeSurface() }
            clock.advance(100)
            val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true)
            rig.register(other)
            rig.endpoint.replyGates["subscribed" to "handle_A"] = selected
            rig.endpoint.replyGates["subscribed" to "handle_B"] = card
            clock.call { rig.presenter.openSurface(a); rig.presenter.setCardVisible(b, true) }
            clock.until { ("subscribed" to "handle_A") !in rig.endpoint.replyGates.keys }
            assertEquals(0, other.inventoryPasses())
            selected.complete(Unit)
            clock.until { rig.nativeThreads(a).any { it.fast == true } }
            clock.advance(100)
            clock.until { ("subscribed" to "handle_B") !in rig.endpoint.replyGates.keys && other.inventoryPasses() == 1 }
            assertFalse(card.isCompleted)
            assertTrue(rig.nativeThreads(b).all { it.fast == null })
        } finally { selected.complete(Unit); card.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun rapidReaderSwitchesKeepOnlyTheLastRestoreWaitingForAFirstPage() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val slowPage = CompletableDeferred<Unit>()
        try {
            val a = openThread(rig, clock, "A", 7)
            val b = openThread(rig, clock, "B", 8)
            clock.call { rig.presenter.setOpenDetail(null) }
            clock.advance(100)
            val peer = checkNotNull(rig.nativeHostEntries().values.first().connection)
            assertFalse(peer.isSubscribed("handle_A"))
            assertFalse(peer.isSubscribed("handle_B"))
            rig.endpoint.replyGates["page.end" to "handle_C"] = slowPage
            clock.call { rig.endpoint.live("%77", 9, "claude"); rig.frame("C", 9, pane = "%77") }
            clock.until { ("page.end" to "handle_C") !in rig.endpoint.replyGates.keys }
            val before = rig.endpoint.requests("subscribe").size
            val waiting = mutableListOf<Job>()
            for (key in listOf(a, b, a, b)) {
                clock.call { rig.presenter.select(key); rig.presenter.setOpenDetail(key) }
                waiting.add(checkNotNull(rig.restoringWatch()))
            }
            assertTrue(waiting.dropLast(1).all { it.isCancelled })
            assertTrue(waiting.last().isActive)
            assertEquals(before, rig.endpoint.requests("subscribe").size)
            slowPage.complete(Unit)
            clock.until { waiting.last().isCompleted && peer.isSubscribed("handle_B") }
            assertFalse(peer.isSubscribed("handle_A"))
            assertEquals(listOf("handle_B"), rig.endpoint.requests("subscribe").drop(before).map { it.getString("thread") })
        } finally { slowPage.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun displayingAWaitingThreadWakesItsHiddenPromptTimer() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val key = openThread(rig, clock, "A", 7)
            clock.call { rig.frame("A", 7, event = "PermissionRequest"); rig.presenter.closeSurface() }
            clock.until { rig.presenter.state.value.projectedDetails[key]?.row?.livePromptWatch == true }
            clock.advance(3_000)
            val parked = rig.endpoint.inspections
            clock.advance(100)
            assertEquals(parked, rig.endpoint.inspections)
            clock.call { rig.presenter.openSurface(key) }
            clock.until { rig.endpoint.inspections > parked }
        } finally { clock.call { rig.close() } }
    }

    @Test fun firstSurfaceAppearanceRequestsOneInventoryPassPerHostWithoutClosing() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, mounted = false, clock = clock)
        val sibling = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = rig.endpoint.binding.value.hostID)
        val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true)
        try {
            listOf(sibling, other).forEach(rig::register)
            val endpoints = listOf(rig.endpoint, sibling, other)
            clock.call { endpoints.forEach { it.inventory.add("S"); rig.startInventory(it) } }
            assertTrue(endpoints.all { it.inventoryPasses() == 0 && it.nativeOpens() == 0 })
            clock.call { rig.presenter.openSurface(); rig.presenter.activate() }
            clock.until { listOf(rig.endpoint, other).all { it.threadKey("S") in rig.sources() } }
            assertEquals(1, rig.endpoint.inventoryPasses() + sibling.inventoryPasses())
            assertEquals(1, other.inventoryPasses())
        } finally { clock.call { rig.close() } }
    }

    @Test fun compactListKeepsItsSelectionWithoutADetailShortcutTarget() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val key = openThread(rig, clock, "A", 7)
            clock.call {
                assertEquals(key, rig.presenter.displayedShortcutDetail()?.row?.key)
                rig.presenter.setOpenDetail(null)
                rig.presenter.setCardVisible(key, false)
                assertEquals(key, rig.presenter.state.value.detail?.row?.key)
                assertNull(rig.presenter.displayedShortcutDetail())
                rig.presenter.setOpenDetail(key)
                assertEquals(key, rig.presenter.displayedShortcutDetail()?.row?.key)
            }
        } finally { clock.call { rig.close() } }
    }

    @Test fun changedLocatorFencesAnInflightPageAndResolvesItsOwnReceiptFrontier() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val oldPage = CompletableDeferred<Unit>()
        val oldFrontier = CompletableDeferred<Unit>()
        try {
            val key = openThread(rig, clock, "A", 7)
            val binding = rig.endpoint.binding.value
            val context = JSONObject(checkNotNull(rig.owner("A")).coreBindingJSON)
            suspend fun frontier() = checkNotNull(rig.presenter.observeReceiptFrontier(rig.endpoint, binding, key, "claude", context,
                UUID.randomUUID().toString()))
            val original = clock.call { frontier() }
            assertTrue(original.isCurrent())
            rig.endpoint.replyGates["page.end" to "handle_A"] = oldPage
            clock.call { rig.presenter.loadNewer(key, latest = true) }
            clock.until { ("page.end" to "handle_A") !in rig.endpoint.replyGates.keys }
            val transaction = rig.endpoint.requests("window.read", "handle_A").last().getString("id")
            rig.endpoint.replyGates["receipt.frontier" to "handle_A"] = oldFrontier
            val pendingReceipt = async(clock) { frontier() }
            clock.until { ("receipt.frontier" to "handle_A") !in rig.endpoint.replyGates.keys }
            val ref = Base64.getUrlEncoder().withoutPadding().encodeToString("/moved/A".encodeToByteArray())
            rig.endpoint.handlesByRef[ref] = "moved_A"
            clock.call { rig.frame("A", 7, event = "PostToolUse", source = "/moved/A") }
            assertFalse(original.isCurrent())
            oldFrontier.complete(Unit)
            clock.until { pendingReceipt.isCompleted }
            val moved = pendingReceipt.await()
            assertTrue(moved.isCurrent())
            assertEquals("jsonl:moved_A", moved.frontier.getString("sourceIdentity"))
            assertEquals("moved_A", rig.endpoint.requests("receipt.frontier").last().getString("thread"))
            oldPage.complete(Unit)
            clock.until { rig.readsIdle(key) && rig.nativeThreads(key).any { it.transcriptRef == ref && it.window != null } }
            assertTrue(transaction in rig.endpoint.windowCancels)
            assertFalse(rig.endpoint.windowAcks.any { it.getString("transaction") == transaction })
            assertEquals(listOf("record_moved_A"), rig.presenter.state.value.detail?.live?.map { it.recordID })
        } finally { oldFrontier.complete(Unit); oldPage.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun changedLocatorAfterArmingWithdrawsTheSendBeforeInsertion() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val inspecting = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        try {
            val key = openThread(rig, clock, "A", 7)
            val token = rig.sourceToken(key)
            val text = "fixture message"
            rig.diagnosticHook = { event, fields ->
                if (event == "agent_send_latency" && fields["stage"] == "receipt_ready") {
                    rig.endpoint.actionInspection = { route ->
                        inspecting.complete(Unit)
                        resume.await()
                        AgentEndpointResult.Success(AgentTerminalObservation(route, "❯ \n────\nctx:25%".encodeToByteArray(),
                            false, true, currentCursorLine = "❯ ", cursorRow = 0, cursorColumn = 2, cursorVisible = true))
                    }
                }
            }
            clock.call {
                rig.presenter.setDraft(key, text)
                assertTrue(rig.presenter.requestAction(checkNotNull(rig.presenter.state.value.detail), "send", text))
            }
            clock.until { inspecting.isCompleted }
            assertEquals("handle_A", rig.endpoint.requests("receipt.frontier").single().getString("thread"))
            val ref = Base64.getUrlEncoder().withoutPadding().encodeToString("/changed/A".encodeToByteArray())
            rig.endpoint.handlesByRef[ref] = "changed_A"
            clock.call { rig.frame("A", 7, event = "PostToolUse", source = "/changed/A") }
            assertEquals(token, rig.sourceToken(key))
            resume.complete(Unit)
            clock.until { rig.logs.any { (event, fields) -> event == "agent_send_not_sent_settled" && fields["reason"] == "receiptUnavailable" } }
            assertEquals(0, rig.endpoint.inputAttempts)
            assertEquals(text, rig.presenter.state.value.drafts[key])
            assertTrue(rig.presenter.state.value.projectedDetails[key]?.outgoingMessages.orEmpty().isEmpty())
        } finally { resume.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun supersededResolveFailureCannotStopTheNextLocator() = runBlocking {
        for (error in listOf("sourceNotAuthorized", "sourceMissing")) {
            val clock = RelayClock()
            val rig = Rig(nativeReads = true, clock = clock)
            val delayed = CompletableDeferred<Unit>()
            try {
                val key = rig.endpoint.threadKey("A")
                rig.endpoint.resolveFailureCodes["A"] = error
                rig.endpoint.replyGates["error" to ""] = delayed
                clock.call {
                    rig.endpoint.live("%75", 7, "claude")
                    rig.frame("A", 7)
                    rig.presenter.select(key)
                    rig.presenter.setOpenDetail(key)
                }
                clock.until { ("error" to "") !in rig.endpoint.replyGates.keys }
                val token = rig.sourceToken(key)
                val ref = Base64.getUrlEncoder().withoutPadding().encodeToString("/moved/A".encodeToByteArray())
                rig.endpoint.handlesByRef[ref] = "moved_A"
                rig.endpoint.resolveFailureCodes.clear()
                clock.call { rig.frame("A", 7, event = "PostToolUse", source = "/moved/A") }
                assertEquals(token, rig.sourceToken(key))
                assertTrue(key in rig.pendingNavigation("pendingProjectionRefreshes"))
                delayed.complete(Unit)
                clock.until { rig.readsIdle(key) && rig.nativeThreads(key).any { it.resolvedRef == ref && it.window != null } }
                assertNull(rig.presenter.state.value.ingestionReadStatuses[key])
                assertTrue(rig.retryJobs().isEmpty())
                assertEquals(listOf("record_moved_A"), rig.presenter.state.value.detail?.live?.map { it.recordID })
            } finally { delayed.complete(Unit); clock.call { rig.close() } }
        }
    }

    @Test fun persistentAckRefusalHonorsRecoveryForWatchAndRequestedPages() = runBlocking {
        for (watch in listOf(false, true)) for (error in listOf("busy", "windowAckConflict", "windowCapacity")) {
            val clock = RelayClock()
            val rig = Rig(nativeReads = true, clock = clock)
            try {
                val sibling = openThread(rig, clock, "B", 8)
                val key = openThread(rig, clock, "A", 7)
                val reader = rig.nativeThreads(key).first()
                val peer = checkNotNull(rig.nativeHostEntries().values.first().connection)
                val reads = rig.endpoint.requests("window.read", reader.handle).size
                val acks = rig.endpoint.windowAcks.size
                rig.endpoint.persistentAckError = error
                if (watch) {
                    rig.endpoint.appendedHeads.add(reader.handle)
                    clock.call { peer.request(rig.endpoint.requests("subscribe", reader.handle).last()) }
                } else clock.call { rig.presenter.loadNewer(key, latest = true) }
                val initialReads = reads + if (watch) 0 else 1
                clock.until { rig.presenter.state.value.ingestionReadStatuses[key]?.code == error && reader.window == null }
                rig.endpoint.appendedHeads.clear()
                val refused = rig.endpoint.windowAcks.drop(acks).single().getString("transaction")
                if (watch) assertEquals("watch_append_handle_A", refused)
                assertEquals(1, rig.endpoint.windowCancels.count { it == refused })
                assertEquals(initialReads, rig.endpoint.requests("window.read", reader.handle).size)
                val policy = com.bambouville.tessera.core.bridge.SharedAgentInitialLoadPolicy
                if (error == "windowAckConflict") {
                    repeat(5) {
                        clock.advance(3_000)
                        clock.call { rig.presenter.refreshVisibleTranscript(key) }
                    }
                    assertEquals(initialReads, rig.endpoint.requests("window.read", reader.handle).size)
                    assertEquals("manual", rig.presenter.state.value.ingestionReadStatuses[key]?.recovery)
                    assertFalse(key in rig.presenter.state.value.loadingTranscriptThreads)
                    rig.endpoint.persistentAckError = null
                    clock.call { rig.presenter.returnToLatest(key) }
                } else {
                    for (attempt in 1..2) {
                        clock.advance(policy.readRetryDelayMilliseconds(attempt) - 1)
                        clock.call { rig.presenter.refreshVisibleTranscript(key) }
                        assertEquals(initialReads + attempt - 1, rig.endpoint.requests("window.read", reader.handle).size)
                        if (attempt == 2) rig.endpoint.persistentAckError = null
                        clock.advance(1)
                        clock.until { rig.endpoint.windowAcks.size == acks + 1 + attempt &&
                            (attempt == 2 || rig.endpoint.windowCancels.contains(rig.endpoint.windowAcks.last().getString("transaction"))) }
                    }
                }
                clock.until { reader.window != null && rig.readsIdle(key) }
                clock.advance(100)
                assertEquals(reader.window?.getLong("version"), rig.endpoint.requests("subscribe", reader.handle).last().getLong("windowVersion"))
                assertTrue(rig.endpoint.requests("window.release", "handle_B").isEmpty())
                assertNotNull(rig.nativeThreads(sibling).first().window)
                assertFalse(peer.isClosed)
            } finally { clock.call { rig.close() } }
        }
    }

    @Test fun timedOutWindowAckCannotBecomeTheReturningCheckpoint() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val lost = CompletableDeferred<Unit>()
        try {
            val key = openThread(rig, clock, "A", 7)
            val reader = rig.nativeThreads(key).first()
            val prior = checkNotNull(reader.window)
            rig.endpoint.replyGates["window.acked" to reader.handle] = lost
            clock.call { rig.presenter.loadNewer(key, latest = true) }
            clock.until { ("window.acked" to reader.handle) !in rig.endpoint.replyGates.keys }
            val tx = rig.endpoint.windowAcks.last().getString("transaction")
            assertSame(prior, reader.window)
            clock.call { rig.presenter.closeSurface() }
            clock.advance(15_001)
            clock.until { tx in rig.endpoint.windowCancels && rig.readsIdle(key) }
            assertNull(reader.window)
            val reads = rig.endpoint.requests("window.read", reader.handle).size
            clock.call { rig.presenter.openSurface(key) }
            clock.until { reader.window != null && rig.readsIdle(key) }
            assertEquals(listOf("bootstrap"), rig.endpoint.requests("window.read", reader.handle).drop(reads).map { it.getString("operation") })
            val reopened = reader.window
            lost.complete(Unit)
            clock.advance(100)
            assertSame(reopened, reader.window)
        } finally { lost.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun refusalOfTheFirstPageLeavesRoomForTheFourthRealWindow() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val healthy = listOf(openThread(rig, clock, "A", 7), openThread(rig, clock, "B", 8), openThread(rig, clock, "C", 9))
            rig.endpoint.missingPages.add("D")
            clock.call { rig.endpoint.live("%78", 10, "claude"); rig.frame("D", 10, pane = "%78") }
            val d = rig.endpoint.threadKey("D")
            clock.until { rig.readsIdle(d) && rig.presenter.state.value.ingestionReadStatuses[d]?.code == "sourceMissing" }
            assertFalse(rig.nativeThreads(d).first().hasRemoteWindow)
            val e = openThread(rig, clock, "E", 11)
            assertTrue((healthy + e).all { key -> rig.nativeThreads(key).first().window != null })
            assertTrue(rig.endpoint.requests("window.release").isEmpty())
        } finally { clock.call { rig.close() } }
    }

    @Test fun queuedUnwrittenBootstrapDoesNotDisplaceAHealthyWindow() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val holds = List(2) { CompletableDeferred<Unit>() }
        try {
            val healthy = listOf(openThread(rig, clock, "A", 7), openThread(rig, clock, "B", 8), openThread(rig, clock, "C", 9))
            rig.endpoint.inventory.add("D")
            clock.call { rig.startInventory() }
            val d = rig.endpoint.threadKey("D")
            clock.until { rig.observed("D") == true }
            val peer = checkNotNull(rig.nativeHostEntries().values.first { d in it.threads.keys }.connection)
            val blockers = holds.mapIndexed { index, gate ->
                val thread = "blocked_$index"
                rig.endpoint.replyGates["summary" to thread] = gate
                async(clock) { peer.request(JSONObject().put("kind", "summary").put("thread", thread)) }
            }
            clock.until { rig.endpoint.requests("summary").count { it.optString("thread").startsWith("blocked_") } == 2 }
            clock.call { rig.presenter.select(d); rig.presenter.setOpenDetail(d) }
            val reader = rig.nativeThreads(d).first()
            clock.until { reader.reservingWindow }
            clock.call { rig.setPendingSend(d, true); rig.presenter.closeSurface() }
            clock.until { rig.readsIdle(d) }
            assertFalse(reader.reservingWindow)
            assertFalse(reader.hasRemoteWindow)
            assertTrue(rig.endpoint.requests("window.read", reader.handle).isEmpty())
            holds.forEach { it.complete(Unit) }
            clock.until { blockers.all { it.isCompleted } }
            blockers.awaitAll()

            // One write refused as busy also owns no slot while its retry waits.
            rig.endpoint.busyBootstraps.add(reader.handle)
            clock.call { rig.presenter.openSurface(); rig.presenter.select(d); rig.presenter.setOpenDetail(d) }
            clock.until { rig.endpoint.requests("window.read", reader.handle).size == 1 && reader.reservingWindow && !reader.hasRemoteWindow }
            clock.call { rig.presenter.closeSurface() }
            clock.until { rig.readsIdle(d) }
            assertFalse(reader.hasRemoteWindow)
            clock.call { rig.presenter.openSurface() }
            val e = openThread(rig, clock, "E", 11)
            assertTrue((healthy + e).all { rig.nativeThreads(it).first().hasRemoteWindow })
            assertTrue(rig.endpoint.requests("window.release").isEmpty())
            assertNotNull(rig.pendingSend(d))
        } finally { holds.forEach { it.complete(Unit) }; clock.call { rig.close() } }
    }

    @Test fun oneBusyHiddenUnsubscribeDoesNotKeepSiblingWatchesOrExhaustTheDrain() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val b = openThread(rig, clock, "B", 8)
            val a = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.setCardVisible(b, true) }
            clock.advance(100)
            val host = rig.nativeHostEntries().values.first()
            val peer = checkNotNull(host.connection)
            val (busy, sibling) = host.threads.keys.map { host.threads.getValue(it).handle }
            assertTrue(peer.isSubscribed(sibling))
            rig.endpoint.busyDrains[busy] = 10
            clock.call { rig.presenter.closeSurface() }
            clock.advance(150)
            assertFalse(peer.isSubscribed(sibling))
            assertTrue(peer.isSubscribed(busy))
            clock.advance(25_000)
            assertFalse(peer.isSubscribed(busy))
            assertFalse(peer.isClosed)
            assertNotNull(rig.nativeThreads(a).first().window)
        } finally { clock.call { rig.close() } }
    }

    @Test fun committedWatchAckAndHeartbeatPassSixteenOrdinaryCallers() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val commit = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        val holds = List(16) { CompletableDeferred<Unit>() }
        try {
            val a = openThread(rig, clock, "A", 7)
            val peer = checkNotNull(rig.nativeHostEntries().values.first().connection)
            val onPage = checkNotNull(peer.onWindowPage)
            peer.onWindowPage = { handle, reply ->
                onPage(handle, reply).also { result ->
                    check((result as AgentIngestionConnection.WindowCommit).accepted)
                    commit.complete(Unit)
                    resume.await()
                }
            }
            rig.endpoint.appendedHeads.add("handle_A")
            clock.call { peer.request(rig.endpoint.requests("subscribe", "handle_A").last()) }
            clock.until { commit.isCompleted }
            val callers = holds.mapIndexed { index, gate ->
                val thread = "ordinary_$index"
                rig.endpoint.replyGates["summary" to thread] = gate
                async(clock) { peer.request(JSONObject().put("kind", "summary").put("thread", thread)) }
            }
            clock.until { rig.endpoint.requests("summary").size == 2 }
            clock.call { assertEquals("ingestion request budget", runCatching {
                peer.request(JSONObject().put("kind", "summary").put("thread", "overflow"))
            }.exceptionOrNull()?.message) }
            resume.complete(Unit)
            clock.until { rig.nativeThreads(a).first().liveCursor == "append_cursor_handle_A" }
            assertEquals(1, rig.endpoint.windowAcks.count { it.optString("transaction") == "watch_append_handle_A" })
            assertFalse("watch_append_handle_A" in rig.endpoint.windowCancels)
            clock.advance(10_000)
            assertTrue(rig.endpoint.requests("heartbeat").isNotEmpty())
            assertFalse(peer.isClosed)
            holds.forEach { it.complete(Unit) }
            clock.until { callers.all { it.isCompleted } }
            callers.awaitAll()
            Unit
        } finally { resume.complete(Unit); holds.forEach { it.complete(Unit) }; clock.call { rig.close() } }
    }

    @Test fun hiddenUnsentDrainTimeoutContinuesWithSiblingThenRetriesTheSamePeer() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val commit = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        val ack = CompletableDeferred<Unit>()
        try {
            val b = openThread(rig, clock, "B", 8)
            val a = openThread(rig, clock, "A", 7)
            val host = rig.nativeHostEntries().values.first()
            val peer = checkNotNull(host.connection)
            val first = host.threads.keys.first()
            val sibling = host.threads.getValue(if (first == a) b else a)
            val reader = host.threads.getValue(first)
            clock.call {
                rig.presenter.select(first); rig.presenter.setOpenDetail(first)
                rig.presenter.setCardVisible(if (first == a) b else a, true)
            }
            clock.advance(100)
            clock.until { reader.fast == true && peer.isSubscribed(sibling.handle) }
            val onPage = checkNotNull(peer.onWindowPage)
            peer.onWindowPage = { handle, reply ->
                onPage(handle, reply).also { result ->
                    check((result as AgentIngestionConnection.WindowCommit).accepted)
                    commit.complete(Unit)
                    resume.await()
                }
            }
            rig.endpoint.replyGates["window.acked" to reader.handle] = ack
            rig.endpoint.appendedHeads.add(reader.handle)
            clock.call { peer.request(rig.endpoint.requests("subscribe", reader.handle).last()) }
            clock.until { commit.isCompleted }
            val drains = rig.endpoint.unsubscribes.size
            clock.call { rig.presenter.closeSurface() }
            clock.advance(8_000)
            resume.complete(Unit)
            clock.until { ("window.acked" to reader.handle) !in rig.endpoint.replyGates.keys }
            clock.advance(7_100)
            assertEquals(listOf(sibling.handle), rig.endpoint.unsubscribes.drop(drains))
            assertTrue(peer.isSubscribed(reader.handle))
            assertFalse(peer.isSubscribed(sibling.handle))
            ack.complete(Unit)
            clock.advance(2_500)
            assertEquals(listOf(sibling.handle, reader.handle), rig.endpoint.unsubscribes.drop(drains))
            assertFalse(peer.isSubscribed(reader.handle))
            assertFalse(peer.isClosed)
        } finally { resume.complete(Unit); ack.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun foregroundHideDrainsWatchesAndLongReturnCatchesUpTheSameWindowBeforeCards() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            clock.call { rig.presenter.nativeConnection(rig.endpoint) }
            val b = openThread(rig, clock, "B", 8)
            val a = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.setCardVisible(b, true) }
            clock.advance(100)
            clock.until { rig.nativeThreads(b).any { it.fast == false } }
            val thread = rig.nativeThreads(a).first()
            val checkpoint = checkNotNull(thread.window)
            val peers = rig.endpoint.nativeOpens()
            val reads = rig.endpoint.requests("window.read").size
            val baseline = rig.endpoint.sentRequests.size
            val hiddenRows = rig.presenter.state.value.detail?.live
            clock.call { rig.presenter.closeSurface() }
            clock.advance(35_000)
            val hidden = rig.endpoint.sentRequests.drop(baseline)
            assertEquals(listOf("handle_A", "handle_B"), hidden.filter { it.optString("kind") == "unsubscribe" }
                .map { it.getString("thread") }.sorted())
            assertEquals(3, hidden.count { it.optString("kind") == "heartbeat" })
            assertTrue(hidden.all { it.optString("kind") in setOf("unsubscribe", "heartbeat") })
            assertSame(checkpoint, thread.window)
            assertEquals(hiddenRows, rig.presenter.state.value.detail?.live)

            rig.endpoint.appendedHeads.add("handle_A")
            val returning = rig.endpoint.sentRequests.size
            val ack = CompletableDeferred<Unit>()
            rig.endpoint.replyGates["window.acked" to "handle_A"] = ack
            clock.call { rig.presenter.openSurface(a); rig.presenter.setCardVisible(b, true) }
            clock.advance(100)
            val appendID = "watch_append_handle_A"
            clock.until { ("window.acked" to "handle_A") !in rig.endpoint.replyGates.keys }
            assertEquals(appendID, rig.endpoint.windowAcks.last().getString("transaction"))
            assertSame("a write does not publish a checkpoint", checkpoint, thread.window)
            ack.complete(Unit)
            clock.until { thread.fast == true && thread.liveCursor == "append_cursor_handle_A" }
            clock.advance(100)
            clock.until { rig.nativeThreads(b).any { it.fast == false } }
            val caughtUp = checkNotNull(thread.window)
            assertEquals(checkpoint.getLong("version") + 1, caughtUp.getLong("version"))
            assertEquals(1, rig.presenter.state.value.detail?.live?.count { it.recordID == "append_handle_A" })
            assertEquals(1, rig.endpoint.windowAcks.count { it.getString("transaction") == appendID })
            val requests = rig.endpoint.sentRequests.drop(returning)
            val watches = requests.filter { it.optString("kind") == "subscribe" }
            assertEquals(listOf("handle_A", "handle_B"), watches.map { it.getString("thread") })
            assertEquals("subscribe", requests.first().getString("kind"))
            assertEquals("fast", watches.first().getString("interest"))
            assertEquals(checkpoint.getString("liveCursor"), watches.first().getString("liveCursor"))
            assertEquals(checkpoint.getLong("version"), watches.first().getLong("windowVersion"))
            assertEquals(reads, rig.endpoint.requests("window.read").size)
            assertTrue(rig.endpoint.requests("window.read").none { it.has("readTiming") })
            assertEquals(peers, rig.endpoint.nativeOpens())

            clock.call {
                repeat(4) { rig.presenter.closeSurface(); rig.presenter.openSurface(a); rig.presenter.setCardVisible(b, true) }
                rig.presenter.closeSurface()
            }
            clock.advance(100)
            assertNull(thread.fast)
            assertNull(rig.nativeThreads(b).first().fast)
            assertSame(caughtUp, thread.window)
            assertEquals(1, rig.endpoint.windowAcks.count { it.getString("transaction") == appendID })
            val old = rig.nativeHostEntries().values.first().connection!!
            clock.call { rig.presenter.setApplicationForeground(false); rig.presenter.setApplicationForeground(true) }
            assertTrue(old.isClosed)
            clock.call { rig.presenter.openSurface(a) }
            clock.until { rig.readsIdle(a) && rig.nativeThreads(a).any { it.window != null } }
            val fresh = rig.nativeHostEntries().values.first().connection!!
            assertNotSame(old, fresh)
            assertEquals(old.epoch, fresh.epoch)
            assertEquals(listOf("handle_A"), rig.endpoint.requests("window.read").drop(reads).map { it.getString("thread") })
        } finally { clock.call { rig.close() } }
    }

    @Test fun fifthWindowCountsAConcurrentReservationAndReclaimsTheOldestEligibleReader() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val pending = CompletableDeferred<Unit>()
        try {
            val a = openThread(rig, clock, "A", 7)
            val b = openThread(rig, clock, "B", 8)
            clock.call { rig.presenter.openSearchResult(AgentSearchResultRow(b, "match_handle_B", "Match", sequence = "0")) }
            clock.until { rig.readsIdle(b) && rig.presenter.state.value.projectedDetails[b]?.window?.transition == "seek" }
            clock.call {
                rig.presenter.finishSearchLanding(checkNotNull(rig.presenter.state.value.searchLanding))
                rig.presenter.viewportAnchor(b, "match_handle_B")
            }
            openThread(rig, clock, "C", 9)
            clock.call { rig.presenter.select(a); rig.presenter.setOpenDetail(a) }
            clock.advance(100)
            val d = rig.endpoint.threadKey("D")
            val e = rig.endpoint.threadKey("E")
            rig.endpoint.replyGates["page.end" to "handle_D"] = pending
            clock.call {
                rig.endpoint.live("%78", 10, "claude")
                rig.frame("D", 10, pane = "%78")
            }
            clock.until { rig.nativeThreads(d).any { it.reservingWindow } && ("page.end" to "handle_D") !in rig.endpoint.replyGates.keys }
            clock.call { rig.endpoint.live("%79", 11, "claude"); rig.frame("E", 11, pane = "%79") }
            clock.until { rig.nativeThreads(e).any { it.window != null } && rig.readsIdle(e) }
            assertEquals(listOf("handle_B"), rig.endpoint.requests("window.release").map { it.getString("thread") })
            assertNull(rig.nativeThreads(b).first().window)
            assertNotNull(rig.nativeThreads(a).first().window)
            pending.complete(Unit)
            clock.until { rig.nativeThreads(d).any { it.window != null } && rig.readsIdle(d) }
            assertEquals(4, rig.nativeHostEntries().values.first().threads.values.count { it.window != null })

            // The service can be full even after local admission. One more reclaim buys one retry.
            clock.call { rig.setPendingSend(d, true) }
            val protectedSend = rig.pendingSend(d)
            val protectedWindow = rig.nativeThreads(d).first().window
            rig.endpoint.nextWindowCapacity = true
            val f = rig.endpoint.threadKey("F")
            clock.call { rig.endpoint.live("%80", 12, "claude"); rig.frame("F", 12, pane = "%80") }
            clock.until { rig.nativeThreads(f).any { it.window != null } && rig.readsIdle(f) }
            assertEquals(2, rig.endpoint.requests("window.read", "handle_F").size)
            assertTrue(rig.endpoint.requests("window.release", "handle_A").isEmpty())
            assertSame(protectedWindow, rig.nativeThreads(d).first().window)
            assertSame(protectedSend, rig.pendingSend(d))
            assertEquals(setOf(a, d, f), rig.nativeHostEntries().values.first().threads.filterValues { it.window != null }.keys)
            val releases = rig.endpoint.requests("window.release").map { it.getString("thread") }
            assertEquals(setOf("handle_C", "handle_E"), releases.drop(1).toSet())
            assertEquals(3, releases.size)
            clock.call { rig.setPendingSend(d, false); rig.presenter.select(b); rig.presenter.setOpenDetail(b) }
            clock.until { rig.readsIdle(b) && rig.nativeThreads(b).any { it.window?.optString("transition") == "seek" } }
            val reopened = rig.presenter.state.value
            assertEquals("match_handle_B", reopened.searchLanding?.recordID)
            assertEquals(false, reopened.searchLanding?.marked)
            assertTrue(reopened.detail?.live?.any { it.recordID == "match_handle_B" } == true)
            assertEquals(false, reopened.detail?.window?.atLiveHead)
            assertEquals(listOf("bootstrap", "seek"), rig.endpoint.requests("window.read", "handle_B").takeLast(2).map { it.getString("operation") })
            assertEquals(0L, rig.endpoint.seekRequests.last().getLong("order"))
        } finally { pending.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun releaseReplyCannotRestoreAPlaceTheReopenedReaderLeft() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val release = CompletableDeferred<Unit>()
        try {
            val a = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.openSearchResult(AgentSearchResultRow(a, "match_handle_A", "Match", sequence = "0")) }
            clock.until { rig.readsIdle(a) && rig.presenter.state.value.detail?.window?.transition == "seek" }
            clock.call {
                rig.presenter.finishSearchLanding(checkNotNull(rig.presenter.state.value.searchLanding))
                rig.presenter.viewportAnchor(a, "match_handle_A")
            }
            for ((pid, session) in listOf(8 to "B", 9 to "C", 10 to "D")) openThread(rig, clock, session, pid)
            rig.endpoint.replyGates["window.released" to "handle_A"] = release
            clock.call { rig.endpoint.live("%79", 11, "claude"); rig.frame("E", 11, pane = "%79") }
            clock.until { ("window.released" to "handle_A") !in rig.endpoint.replyGates.keys }
            val before = rig.endpoint.requests("window.read", "handle_A").size
            clock.call {
                rig.presenter.select(a); rig.presenter.setOpenDetail(a)
                rig.presenter.viewportAnchor(a, null)
            }
            release.complete(Unit)
            clock.until { rig.readsIdle(a) && rig.endpoint.requests("window.read", "handle_A").size > before &&
                rig.presenter.state.value.detail?.window?.atLiveHead == true }
            assertEquals(listOf("bootstrap"), rig.endpoint.requests("window.read", "handle_A").drop(before).map { it.getString("operation") })
            assertNull(rig.presenter.state.value.searchLanding)
        } finally { release.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun selectedPiCardReopensAfterTrimUsingTheNewRelayHello() = runBlocking {
        for (supported in listOf(true, false)) {
            val rig = Rig(provider = "pi", nativeReads = true)
            try {
                val key = rig.endpoint.threadKey("S")
                rig.endpoint.piCapability = true
                rig.endpoint.inventory.add("S")
                rig.startInventory()
                rig.await { rig.observed("S") == true }
                val old = checkNotNull(rig.nativeHostEntries().values.first().connection)
                rig.onPresenter { it.trimMemory(android.content.ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL) }
                assertTrue(old.isClosed)
                val passes = rig.endpoint.inventoryPasses()
                rig.endpoint.piCapability = supported
                rig.onPresenter { it.select(key); it.setOpenDetail(key) }
                rig.await { rig.readsIdle(key) && rig.nativeHostEntries().values.any { host -> host.connection?.isClosed == false } }
                assertEquals(supported, rig.endpoint.requests("window.read", "handle_S").isNotEmpty())
                assertEquals(supported, rig.presenter.state.value.projectedDetails[key]?.window != null)
                assertEquals(passes, rig.endpoint.inventoryPasses())
            } finally { rig.close() }
        }
    }

    @Test fun criticalTrimDuringAckRetiresTheRelayAndOnlyFreshDemandReopens() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        val entered = CompletableDeferred<JSONObject>()
        val finish = CompletableDeferred<Unit>()
        try {
            val key = openThread(rig, clock, "A", 7)
            val old = rig.nativeHostEntries().values.first().connection!!
            rig.endpoint.pageAckGate = entered to finish
            clock.call { rig.presenter.loadNewer(key, latest = true) }
            clock.until { entered.isCompleted }
            clock.call { rig.presenter.trimMemory(android.content.ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL) }
            assertTrue(old.isClosed)
            finish.complete(Unit)
            clock.call { rig.presenter.refreshVisibleTranscript(key) }
            clock.advance(35_000)
            assertTrue(rig.nativeHostEntries().isEmpty())
            clock.call { rig.presenter.closeSurface(); rig.presenter.openSurface(key) }
            clock.until { rig.nativeThreads(key).any { it.window != null } && rig.readsIdle(key) }
            assertNotSame(old, rig.nativeHostEntries().values.first().connection)
        } finally { finish.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun unattendedDiscoveryKeepsItsFloorWhilePaneRemovalGetsAnImmediateProofSchedule() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, mounted = false, clock = clock, appObservers = true)
        try {
            clock.call { rig.endpoint.integrationCurrent = true; rig.integration.setEnabled(true); rig.presenter.setEnabled(true) }
            clock.until { rig.endpoint.discoveryScopes == 1 && rig.endpoint.discoveryCommands == 1 && rig.endpoint.tmuxPaneRemovals.subscriptionCount.value > 0 }
            // Occupancy reads require a held, proved conversation.
            clock.call { rig.endpoint.live("%75", 7, "claude"); rig.frame("A", 7) }
            clock.advance(5_000)
            val occupancy = rig.endpoint.occupancyReads
            clock.call { rig.endpoint.tmuxPaneRemovals.emit(Unit) }
            clock.advance(300)
            assertTrue(rig.endpoint.occupancyReads > occupancy)
            clock.advance(54_699)
            assertEquals(1, rig.endpoint.discoveryCommands)
            clock.advance(1)
            assertEquals(2, rig.endpoint.discoveryCommands)
            clock.call { rig.presenter.openSurface() }
            assertEquals(3, rig.endpoint.discoveryCommands)
        } finally { clock.call { rig.close() } }
    }

    @Test fun coldTerminalWarmsOnlyAnAdvertisedExistingCarrierAndDisableRetiresPendingHello() = runBlocking {
        for (mode in listOf("legacy", "warm", "disable")) {
            val clock = RelayClock()
            val rig = Rig(AgentEndpointTransport.MOSH, nativeReads = true, mounted = false, clock = clock, appObservers = true)
            val hello = CompletableDeferred<Unit>()
            try {
                rig.endpoint.integrationCurrent = true
                rig.endpoint.warmCapability = mode != "legacy"
                if (mode == "disable") rig.endpoint.replyGates["hello" to ""] = hello
                clock.call { rig.integration.setEnabled(true); rig.presenter.setEnabled(true) }
                clock.until { rig.endpoint.nativeOpens() == 1 }
                assertTrue(rig.endpoint.openRequests.single().existingCarrierOnly)
                if (mode == "disable") {
                    clock.call { rig.presenter.setEnabled(false) }
                    hello.complete(Unit)
                }
                clock.advance(1_000)
                val requests = rig.endpoint.requests("warm")
                if (mode == "warm") {
                    assertEquals(1, requests.size)
                    assertEquals(0, requests.single().getJSONArray("targets").length())
                    assertEquals(1, requests.single().getInt("recent"))
                } else assertTrue(requests.isEmpty())
                if (mode == "disable") assertTrue(rig.nativeHostEntries().isEmpty())
                assertEquals(0, rig.endpoint.inventoryPasses())
                assertTrue(rig.endpoint.requests("window.read").isEmpty())
            } finally { hello.complete(Unit); clock.call { rig.close() } }
        }
    }

    @Test fun changedLocatorBlocksWarmWhileTheReplacementHandleResolves() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock, appObservers = true)
        val resolving = CompletableDeferred<Unit>()
        val page = CompletableDeferred<Unit>()
        try {
            rig.endpoint.warmCapability = true
            clock.call { rig.presenter.setEnabled(true) }
            val key = openThread(rig, clock, "A", 7)
            val ref = Base64.getUrlEncoder().withoutPadding().encodeToString("/second/A".encodeToByteArray())
            rig.endpoint.handlesByRef[ref] = "second_A"
            rig.endpoint.replyGates["resolved" to "second_A"] = resolving
            rig.endpoint.replyGates["page.end" to "second_A"] = page
            clock.call { rig.frame("A", 7, event = "PostToolUse", source = "/second/A") }
            clock.until { ("resolved" to "second_A") !in rig.endpoint.replyGates.keys }
            clock.call { rig.endpoint.integrationCurrent = true; rig.integration.setEnabled(true) }
            clock.until { rig.integration.currentInstallations.value[rig.endpoint.key] === rig.endpoint }
            clock.advance(100)
            assertTrue(rig.endpoint.requests("warm").isEmpty())
            assertTrue(rig.nativeHostEntries().values.any { it.pendingFirstPages.value > 0 })
            resolving.complete(Unit)
            clock.until { ("page.end" to "second_A") !in rig.endpoint.replyGates.keys }
            assertTrue(rig.endpoint.requests("warm").isEmpty())
            page.complete(Unit)
            clock.until { rig.endpoint.requests("warm").isNotEmpty() && rig.readsIdle(key) }
            assertEquals(ref, rig.endpoint.requests("warm").first().getJSONArray("targets").getJSONObject(0).getString("transcriptRef"))
        } finally { resolving.complete(Unit); page.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun warmRefinementWaitsForTheQueuedLocatorsFirstPageAcrossTheOldAck() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock, appObservers = true)
        val oldAck = CompletableDeferred<Unit>()
        val newPage = CompletableDeferred<Unit>()
        try {
            rig.endpoint.warmCapability = true
            clock.call { rig.presenter.setEnabled(true) }
            val key = openThread(rig, clock, "A", 7)
            clock.call { rig.endpoint.integrationCurrent = true; rig.integration.setEnabled(true) }
            clock.until { rig.endpoint.requests("warm").size == 1 }
            val host = rig.nativeHostEntries().values.first()
            rig.endpoint.replyGates["window.acked" to "handle_A"] = oldAck
            clock.call { rig.presenter.loadNewer(key, latest = true) }
            clock.until { ("window.acked" to "handle_A") !in rig.endpoint.replyGates.keys }
            assertEquals(0, host.pendingFirstPages.value)
            val ref = Base64.getUrlEncoder().withoutPadding().encodeToString("/queued/A".encodeToByteArray())
            rig.endpoint.handlesByRef[ref] = "queued_A"
            rig.endpoint.replyGates["page.end" to "queued_A"] = newPage
            clock.call { rig.frame("A", 7, event = "PostToolUse", source = "/queued/A") }
            assertTrue(key in rig.pendingNavigation("pendingProjectionRefreshes"))
            clock.advance(100)
            assertEquals(1, rig.endpoint.requests("warm").size)
            oldAck.complete(Unit)
            clock.until { ("page.end" to "queued_A") !in rig.endpoint.replyGates.keys }
            assertEquals(1, rig.endpoint.requests("warm").size)
            newPage.complete(Unit)
            clock.until { rig.readsIdle(key) && rig.endpoint.requests("warm").size == 2 }
            assertEquals(ref, rig.endpoint.requests("warm").last().getJSONArray("targets").getJSONObject(0).getString("transcriptRef"))
            clock.call { rig.endpoint.exitHelpers() }
            clock.until { rig.nativeHostEntries().isEmpty() }
            assertNull(rig.warmHost())
            clock.advance(100)
            assertEquals(2, rig.endpoint.requests("warm").size)
        } finally { oldAck.complete(Unit); newPage.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun knownCodexTranscriptLeavesTheWarmSlotForRecentDiscovery() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(provider = "codex", nativeReads = true, clock = clock, appObservers = true)
        try {
            rig.endpoint.warmCapability = true
            clock.call { rig.presenter.setEnabled(true) }
            openThread(rig, clock, "A", 7)
            clock.call { rig.endpoint.integrationCurrent = true; rig.integration.setEnabled(true) }
            clock.until { rig.endpoint.requests("warm").isNotEmpty() }
            val warm = rig.endpoint.requests("warm").first()
            assertEquals(0, warm.getJSONArray("targets").length())
            assertEquals(1, warm.getInt("recent"))
        } finally { clock.call { rig.close() } }
    }

    @Test fun identicalBindingReplacementMovesInstallationAndLifecycleObservers() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, mounted = false, clock = clock, appObservers = true)
        try {
            val old = rig.endpoint
            clock.call { old.integrationCurrent = true; rig.integration.setEnabled(true); rig.presenter.setEnabled(true) }
            clock.until { old.lifecycleFrames.subscriptionCount.value >= 2 && rig.integration.currentInstallations.value[old.key] === old }
            val next = Endpoint(old.binding.value.transport, old.provider, nativeReads = true, host = old.binding.value.hostID, key = old.key)
            next.integrationCurrent = true
            assertEquals(old.binding.value, next.binding.value)
            clock.call { rig.replaceEndpoint(next) }
            clock.until { next.lifecycleFrames.subscriptionCount.value >= 2 && rig.integration.currentInstallations.value[old.key] === next }
            assertEquals(0, old.lifecycleFrames.subscriptionCount.value)
        } finally { clock.call { rig.close() } }
    }

    @Test fun equalRegistrationReplaysTheFirstHookOnlyAfterThePriorTokenRetires() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(mounted = false, clock = clock)
        try {
            val old = rig.endpoint
            old.live("%75", 7, "claude")
            clock.call { rig.frame("A", 7) }
            val token = checkNotNull(rig.owner("A")).bindingToken
            val next = Endpoint(old.binding.value.transport, old.provider, host = old.binding.value.hostID, key = old.key)
            next.live("%75", 7, "claude")
            assertEquals(old.binding.value, next.binding.value)
            rig.holdRetirements = true
            clock.call { rig.replaceEndpoint(next); rig.teardown(); rig.observeEndpoint(next) }
            clock.until { rig.heldRetirements.isNotEmpty() && next.lifecycleFrames.subscriptionCount.value > 0 }
            clock.call { rig.frame("A", 7, endpoint = next, throughFeed = true) }
            clock.until { rig.awaitingRetirement(token) }
            clock.advance(5_001)
            assertEquals(0, next.proofs)
            clock.call { rig.releaseRetirements() }
            clock.advance(1_000)
            clock.until { rig.owner("A")?.endpoint === next }
            assertTrue(next.proofs > 0)
            assertNotEquals(token, rig.owner("A")?.bindingToken)
        } finally { clock.call { rig.close() } }
    }

    @Test fun firstPageLeadsTheRankedWarmTargetsOnItsAuthenticatedPeer() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock, appObservers = true)
        val page = CompletableDeferred<Unit>()
        val warmAck = CompletableDeferred<Unit>()
        try {
            rig.endpoint.warmCapability = true
            rig.endpoint.timingCapability = true
            clock.call { rig.presenter.setEnabled(true) }
            openThread(rig, clock, "A", 7)
            openThread(rig, clock, "B", 8)
            rig.endpoint.replyGates["page.end" to "handle_C"] = page
            val c = rig.endpoint.threadKey("C")
            clock.call {
                rig.endpoint.live("%77", 9, "claude"); rig.frame("C", 9, pane = "%77")
                rig.presenter.select(c); rig.presenter.setOpenDetail(c)
            }
            clock.until { ("page.end" to "handle_C") !in rig.endpoint.replyGates.keys }
            rig.endpoint.integrationCurrent = true
            rig.endpoint.replyGates["ack" to ""] = warmAck
            clock.call { rig.integration.setEnabled(true) }
            clock.until { rig.integration.currentInstallations.value[rig.endpoint.key] === rig.endpoint }
            assertTrue(rig.endpoint.requests("warm").isEmpty())
            page.complete(Unit)
            clock.until { rig.endpoint.requests("warm").isNotEmpty() }
            val warm = rig.endpoint.requests("warm").single()
            val targets = warm.getJSONArray("targets")
            assertEquals(listOf("C", "B"), (0 until targets.length()).map { targets.getJSONObject(it).getString("sessionID") })
            assertEquals(0, warm.getInt("recent"))
            assertTrue(rig.endpoint.requests("window.read").all { it.opt("readTiming") == true })
            openThread(rig, clock, "D", 10)
            assertEquals(1, rig.endpoint.requests("warm").size)
            warmAck.complete(Unit)
            clock.until { rig.endpoint.requests("warm").size == 2 }
            val refined = rig.endpoint.requests("warm").last().getJSONArray("targets")
            assertEquals(listOf("D", "C"), (0 until refined.length()).map { refined.getJSONObject(it).getString("sessionID") })
            openThread(rig, clock, "E", 11)
            assertEquals(2, rig.endpoint.requests("warm").size)
        } finally { page.complete(Unit); warmAck.complete(Unit); clock.call { rig.close() } }
    }

    @Test fun hiddenSurfaceRetiresFirstProjectionRetriesAndReturnResumesThem() = runBlocking<Unit> {
        for (background in listOf(false, true)) {
            val rig = Rig(nativeReads = true)
            try {
                rig.endpoint.live("%75", 7, "claude")
                rig.endpoint.missingSources.add("A")
                rig.onPresenter { it.nativeConnection(rig.endpoint) }
                rig.frame("A", 7)
                val key = rig.endpoint.threadKey("A")
                rig.await { it.ingestionReadStatuses[key]?.code == "sourceMissing" && rig.retryJobs().containsKey(key) }
                rig.onPresenter {
                    it.closeSurface()
                    if (background) { it.setApplicationForeground(false); it.setApplicationForeground(true) }
                }
                assertFalse(rig.retryJobs().containsKey(key))
                val opens = rig.endpoint.nativeOpens()
                val resolves = rig.endpoint.resolves.toList()
                val pages = rig.endpoint.pageOperations.toList()
                val refused = runCatching { rig.presenter.nativeConnection(rig.endpoint) }
                assertEquals("projectionInactive", refused.exceptionOrNull()?.message)
                rig.endpoint.missingSources.remove("A")
                delay(800) // beyond the first retry's 500ms pause
                assertEquals(opens, rig.endpoint.nativeOpens())
                assertEquals(resolves, rig.endpoint.resolves.toList())
                assertEquals(pages, rig.endpoint.pageOperations.toList())
                rig.onPresenter { it.openSurface(); it.activate() }
                rig.await { it.projectedDetails[key]?.hasTranscriptMessages == true && it.ingestionReadStatuses[key] == null }
                withTimeout(8_000) { while (rig.retryJobs().containsKey(key)) delay(20) }
                if (background) assertTrue(rig.endpoint.nativeOpens() > opens)
                else assertEquals(opens, rig.endpoint.nativeOpens())
                assertTrue(rig.endpoint.resolves.count { it == "A" } > resolves.count { it == "A" })
            } finally { rig.close() }
        }
    }

    @Test fun returningCompactCardsRecoverTheirOwnHandlesAfterHiddenRelayExit() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val live = openThread(rig, clock, "C", 9)
            val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = rig.endpoint.binding.value.hostID)
            val history = (1..18).map { "history_$it" }
            clock.call { rig.register(other); rig.endpoint.inventory.addAll(history); rig.startInventory() }
            clock.until { rig.catalogueClean(rig.endpoint) && history.all { rig.observed(it) == true } }
            clock.call { other.inventory.addAll(history); rig.startInventory(other) }
            clock.until { rig.catalogueClean(other) }
            val cards = history.map(rig.endpoint::threadKey) + live
            clock.call {
                rig.presenter.setOpenDetail(null)
                cards.forEach { rig.presenter.setCardVisible(it, true) }
            }
            clock.advance(100)
            val old = rig.nativeHostEntries().values.first { it.endpoint === rig.endpoint }
            clock.until { cards.all { old.threads[it]?.fast == false } }
            val reads = rig.endpoint.requests("window.read").size
            val passes = rig.endpoint.inventoryPasses() + other.inventoryPasses()
            clock.call { rig.presenter.closeSurface() }
            clock.advance(100)
            clock.call { rig.endpoint.exitHelpers() }
            clock.until { rig.nativeHostEntries().values.none { it === old } }
            val resolutions = rig.endpoint.requests("resolve").size
            val release = CompletableDeferred<Unit>()
            for (session in history + "C") rig.endpoint.replyGates["resolved" to "handle_$session"] = release
            try {
                clock.call { rig.presenter.openSurface(); cards.forEach { rig.presenter.setCardVisible(it, true) } }
                clock.until { rig.endpoint.requests("resolve").size == resolutions + 2 }
                release.complete(Unit)
                clock.until {
                    rig.nativeHostEntries().values.any { it.endpoint === rig.endpoint && it !== old && cards.all(it.threads.keys::contains) }
                }
            } finally { release.complete(Unit) }
            val fresh = rig.nativeHostEntries().values.first { it.endpoint === rig.endpoint }
            clock.advance(100)
            clock.until { cards.all { fresh.threads[it]?.fast == false && fresh.connection?.isSubscribed(fresh.threads.getValue(it).handle) == true } }
            clock.advance(rig.presenter.nativeInventoryIntervalMillis + 1)
            assertEquals(reads, rig.endpoint.requests("window.read").size)
            assertEquals(passes, rig.endpoint.inventoryPasses() + other.inventoryPasses())
        } finally { clock.call { rig.close() } }
    }

    @Test fun fourthCompactCardRetriesWhileVisibleAfterThreePendingRelayHellosMerge() = runBlocking {
        for (keepFourthVisible in listOf(true, false)) {
            val clock = RelayClock()
            val rig = Rig(nativeReads = true, clock = clock)
            val hello = CompletableDeferred<Unit>()
            try {
                val cards = listOf("A", "B", "C", "D").mapIndexed { index, name -> openThread(rig, clock, name, 7 + index) }
                clock.call { rig.presenter.setOpenDetail(null); rig.startInventory() }
                clock.until { rig.catalogueClean(rig.endpoint) }
                val passes = rig.endpoint.inventoryPasses()
                clock.call { rig.presenter.closeSurface() }
                clock.advance(100)
                clock.call { rig.endpoint.exitHelpers() }
                clock.until { rig.nativeHostEntries().isEmpty() }
                val opens = rig.endpoint.nativeOpens()
                val resolves = rig.endpoint.resolves.size

                clock.call { rig.presenter.openSurface() }
                val firstThree = cards.dropLast(1)
                for (key in firstThree) {
                    rig.endpoint.replyGates["hello" to ""] = hello
                    clock.call { rig.presenter.setCardVisible(key, true) }
                    clock.until { !rig.endpoint.replyGates.containsKey("hello" to "") }
                }
                assertEquals(3, rig.nativeHostEntries().values.distinct().count { it.opening.isActive })
                clock.call { rig.presenter.setCardVisible(cards.last(), true) }
                clock.advance(750)
                assertEquals(opens + 3, rig.endpoint.nativeOpens())
                assertEquals(resolves, rig.endpoint.resolves.size)
                if (!keepFourthVisible) clock.call { rig.presenter.setCardVisible(cards.last(), false) }

                hello.complete(Unit)
                clock.until { rig.nativeHostEntries().values.distinct().singleOrNull()?.threads?.keys?.containsAll(firstThree) == true }
                val peer = rig.nativeHostEntries().values.distinct().single()
                val expected = if (keepFourthVisible) cards else firstThree
                clock.advance(2_000)
                clock.until { peer.threads.keys.containsAll(expected) }
                clock.advance(100)
                clock.until { expected.all { peer.threads.getValue(it).fast == false } }
                assertEquals(expected.toSet(), peer.threads.keys)
                assertTrue(expected.all { peer.connection?.isSubscribed(peer.threads.getValue(it).handle) == true })
                assertEquals(opens + expected.size, rig.endpoint.nativeOpens())
                clock.advance(rig.presenter.nativeInventoryIntervalMillis + 1)
                assertTrue(rig.catalogueClean(rig.endpoint))
                assertEquals(passes, rig.endpoint.inventoryPasses())
            } finally { hello.complete(Unit); clock.call { rig.close() } }
        }
    }

    @Test fun cleanReopenReusesEachCompletedCatalogue() = runBlocking {
        val rig = Rig(nativeReads = true)
        val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.register(other)
            rig.onPresenter { it.closeSurface(); it.openSurface(); it.activate() }
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 1 || other.inventoryPasses() < 1) delay(20) }
            repeat(3) { rig.onPresenter { it.activate(); it.openSurface() }; rig.drain() }
            assertEquals(1, rig.endpoint.inventoryPasses())
            assertEquals(1, other.inventoryPasses())
            rig.onPresenter { it.closeSurface(); it.openSurface(); it.activate() }
            delay(600)
            rig.drain()
            assertEquals(1, rig.endpoint.inventoryPasses())
            assertEquals(1, other.inventoryPasses())
        } finally { rig.close() }
    }

    @Test fun hiddenForegroundDoesNotListAndOldHostDisposalKeepsSuspension() = runBlocking {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            val key = rig.loadedFollower()
            rig.endpoint.inventory.add("A")
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 1) delay(10) }
            rig.drain()
            release = rig.stageFollowerRestart(key)
            val old = rig.presenter.state.value.projectedDetails[key]?.live
            val token = rig.holdToken(key)
            val positions = rig.presentedPositions(key)
            var retired = emptyMap<Any, AgentCenterPresenter.NativeHost>()
            rig.onPresenter {
                retired = rig.nativeHostEntries()
                it.closeSurface(); it.setApplicationForeground(false); it.setApplicationForeground(true)
            }
            release.complete(Unit)
            val passes = rig.endpoint.inventoryPasses()
            rig.startInventory() // even an explicit stale request must be gated
            rig.drain()
            assertEquals(passes, rig.endpoint.inventoryPasses())
            rig.onPresenter { rig.discardHostEntries(retired) }
            rig.frame("A", 7, event = "PostToolUse")
            withTimeout(8_000) { while (rig.heldStatus(key) != "working") delay(10) }
            assertSame(token, rig.holdToken(key))
            assertSame(positions, rig.presentedPositions(key))
            assertEquals(old, rig.presenter.state.value.projectedDetails[key]?.live)
            rig.onPresenter { it.openSurface(); it.activate() }
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() == passes) delay(20) }
        } finally { release?.complete(Unit); rig.close() }
    }

    @Test(timeout = 30_000) fun retainedResyncPublishesByItsOriginalDeadline() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        var firstRelease: CompletableDeferred<Unit>? = null
        val unsubscribeEntered = CompletableDeferred<JSONObject>()
        val unsubscribeRelease = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            firstRelease = rig.stageFollowerRestart(key)
            val token = checkNotNull(rig.holdToken(key))
            val due = checkNotNull(rig.holdDeadlineDue(key))
            delay((due - System.nanoTime() - 1_000_000_000).coerceAtLeast(0) / 1_000_000)
            rig.endpoint.unsubscribeGate = unsubscribeEntered to unsubscribeRelease
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { unsubscribeEntered.await() }
            withTimeout(8_000) { while (rig.holdToken(key)?.let { it !== token } != true) delay(10) }
            assertNotSame("the successor must replace the suspended token", token, rig.holdToken(key))
            assertEquals("a new token inherits the running deadline", due, rig.holdDeadlineDue(key))
            delay((due - System.nanoTime() + 1_000_000_000).coerceAtLeast(0) / 1_000_000)
            assertNull("resync at seven seconds cannot postpone the original eight-second deadline", rig.holdToken(key))
            assertFalse(rig.hasHoldDeadline(key))
            assertNull(rig.holdDeadlineDue(key))
            assertEquals(listOf("record_handle_A_10"), rig.presenter.state.value.projectedDetails[key]?.live?.map { it.recordID })
        } finally { firstRelease?.complete(Unit); unsubscribeRelease.complete(Unit); rig.close() }
    }

    @Test(timeout = 30_000) fun replacementDeadlineSpendsOnlyOnePrefetchBudgetAcrossRefreshTicks() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        val bootstrapEntered = CompletableDeferred<JSONObject>()
        val bootstrapRelease = CompletableDeferred<Unit>()
        val firstEntered = CompletableDeferred<JSONObject>()
        val firstRelease = CompletableDeferred<Unit>()
        val secondEntered = CompletableDeferred<JSONObject>()
        val secondRelease = CompletableDeferred<Unit>()
        try {
            rig.endpoint.pagedHistory = true
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.pageGate = bootstrapEntered to bootstrapRelease
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            withTimeout(8_000) { bootstrapEntered.await() }
            rig.endpoint.pageGate = firstEntered to firstRelease
            bootstrapRelease.complete(Unit)
            withTimeout(8_000) { firstEntered.await() }
            rig.await { it.projectedDetails[key]?.live?.size == 1 && rig.presentedPositions(key) != null }
            rig.onPresenter {
                it.viewportCoverage(key, "record_handle_A_10", "record_handle_A_10")
                rig.beginReplacementHold(key)
            }
            assertNotNull(rig.holdToken(key))
            withTimeout(12_000) { while (rig.holdToken(key) != null) delay(20) }
            assertFalse(rig.hasHoldDeadline(key))
            assertFalse("the delayed history owner survives the deadline", rig.readsIdle(key))
            rig.endpoint.pageGate = secondEntered to secondRelease
            firstRelease.complete(Unit)
            withTimeout(8_000) { secondEntered.await() }
            secondRelease.complete(Unit)
            withTimeout(8_000) { while (!rig.readsIdle(key)) delay(20) }
            assertEquals(listOf("bootstrap", "before", "before"), rig.endpoint.pageOperations.toList())
            repeat(2) {
                rig.onPresenter { it.refreshVisibleTranscript(key) }
                rig.drain()
                withTimeout(8_000) { while (!rig.readsIdle(key)) delay(20) }
            }
            assertEquals("a surviving deadline owner spends the bootstrap budget once",
                listOf("bootstrap", "before", "before"), rig.endpoint.pageOperations.toList())
            assertFalse(rig.nativeThreads(key).isEmpty())
            assertTrue(rig.nativeThreads(key).all { it.initialPrefetchStarted })
        } finally {
            bootstrapRelease.complete(Unit); firstRelease.complete(Unit); secondRelease.complete(Unit); rig.close()
        }
    }

    @Test fun pendingSendAtBootstrapCompletionLeavesOrdinaryPrefetchArmed() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { entered.await() }
            rig.onPresenter {
                // requestAction publishes the hold before recording the send;
                // park only that ledger here, without transmitting a message.
                rig.endHold(key, checkNotNull(rig.holdToken(key)), shows = true)
                rig.setPendingSend(key, true)
            }
            release.complete(Unit)
            withTimeout(8_000) { while (!rig.readsIdle(key)) delay(20) }
            assertNull(rig.holdToken(key))
            assertFalse(rig.nativeThreads(key).isEmpty())
            assertTrue(rig.nativeThreads(key).all { !it.initialPrefetchStarted })
            assertEquals(listOf("bootstrap", "before", "before", "bootstrap"), rig.endpoint.pageOperations.toList())
            rig.onPresenter { rig.setPendingSend(key, false); it.refreshVisibleTranscript(key) }
            withTimeout(8_000) { while (rig.endpoint.pageOperations.size < 6 || !rig.readsIdle(key)) delay(20) }
            assertEquals(listOf("bootstrap", "before", "before", "bootstrap", "before", "before"), rig.endpoint.pageOperations.toList())
            assertFalse(rig.nativeThreads(key).isEmpty())
            assertTrue(rig.nativeThreads(key).all { it.initialPrefetchStarted })
        } finally { release.complete(Unit); rig.close() }
    }

    @Test fun completedReplacementDoesNotRearmPrefetchOnRefreshTicks() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            val key = rig.loadedFollower()
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { while (rig.endpoint.pageOperations.size < 6) delay(10) }
            rig.await { it.projectedDetails[key]?.live?.size == 3 && rig.holdToken(key) == null }
            rig.drain()
            assertEquals(listOf("bootstrap", "before", "before", "bootstrap", "before", "before"), rig.endpoint.pageOperations.toList())
            repeat(2) {
                // The screen's three-second tick calls this same entry point.
                rig.onPresenter { it.refreshVisibleTranscript(key) }
                rig.drain()
            }
            assertEquals(6, rig.endpoint.pageOperations.size)
        } finally { rig.close() }
    }

    @Test fun manualRefillFailureDiscardsQueuedNavigationUntilUserRetries() = runBlocking {
        val rig = Rig(nativeReads = true)
        val entered = CompletableDeferred<JSONObject>()
        val release = CompletableDeferred<Unit>()
        val historyEntered = CompletableDeferred<JSONObject>()
        val historyRelease = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            rig.endpoint.pageGate = entered to release
            rig.onPresenter { rig.endpoint.resync("A") }
            withTimeout(8_000) { entered.await() }
            rig.endpoint.pageGate = historyEntered to historyRelease
            release.complete(Unit)
            withTimeout(8_000) { historyEntered.await() }
            rig.onPresenter {
                it.loadMore(key)
                assertTrue(rig.pendingNavigation("pendingHistoryRequests").contains(key))
            }
            rig.endpoint.nextPageManualFailure = true
            historyRelease.complete(Unit)
            rig.await { it.ingestionReadStatuses[key]?.recovery == "manual" && rig.holdToken(key) == null }
            rig.drain()
            val reads = rig.endpoint.pageOperations.size
            rig.onPresenter { presenter ->
                for (queue in listOf("pendingHistoryRequests", "pendingFillRequests", "pendingLatestRequests", "pendingProjectionRefreshes"))
                    assertFalse(queue, rig.pendingNavigation(queue).contains(key))
                assertEquals("manual", presenter.state.value.ingestionReadStatuses[key]?.recovery)
            }
            rig.onPresenter { it.refreshVisibleTranscript(key) }
            rig.drain()
            assertEquals(reads, rig.endpoint.pageOperations.size)
            assertEquals("manual", rig.presenter.state.value.ingestionReadStatuses[key]?.recovery)
            rig.onPresenter { it.loadMore(key) }
            withTimeout(8_000) { while (rig.endpoint.pageOperations.size == reads) delay(10) }
        } finally { release.complete(Unit); historyRelease.complete(Unit); rig.close() }
    }

    @Test fun retryActionAtLiveHeadClearsManualFailureAndReadsNewest() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        var release: CompletableDeferred<Unit>? = null
        val entered = CompletableDeferred<JSONObject>()
        val resumed = CompletableDeferred<Unit>()
        try {
            val key = rig.loadedFollower()
            release = rig.stageFollowerRestart(key)
            rig.endpoint.nextPageManualFailure = true
            release.complete(Unit)
            rig.await { it.ingestionReadStatuses[key]?.recovery == "manual" && rig.readsIdle(key) }
            assertTrue(rig.presenter.state.value.projectedDetails[key]?.window?.atLiveHead == true)
            rig.endpoint.pageGate = entered to resumed
            rig.onPresenter { it.returnToLatest(key) } // the Retry button's action
            withTimeout(8_000) { entered.await() }
            assertEquals("bootstrap", entered.await().optString("operation"))
            assertNull(rig.presenter.state.value.ingestionReadStatuses[key])
            resumed.complete(Unit)
            rig.await { rig.readsIdle(key) }
        } finally { release?.complete(Unit); resumed.complete(Unit); rig.close() }
    }

    @Test fun replacingConversationDiscardsItsPresentedPositionIndex() = runBlocking<Unit> {
        val rig = Rig(nativeReads = true)
        try {
            var previous = rig.loadedFollower()
            assertNotNull(rig.presentedPositions(previous))
            for (session in listOf("B", "C")) {
                rig.frame(session, 7)
                val next = rig.endpoint.threadKey(session)
                rig.onPresenter { it.select(next); it.setOpenDetail(next) }
                rig.await { it.projectedDetails[previous] == null && it.projectedDetails[next]?.live?.size == 3 }
                assertNull("discarded $previous must leave no position index", rig.presentedPositions(previous))
                assertNotNull(rig.presentedPositions(next))
                previous = next
            }
        } finally { rig.close() }
    }

    @Test fun paneRemovalBurstSchedulesOneSweepAndRetiresTheNeedsInputThread() = runBlocking {
        for (transport in listOf(AgentEndpointTransport.SSH_TMUX, AgentEndpointTransport.MOSH_TMUX)) {
            val rig = Rig(transport)
            try {
                rig.endpoint.live("%75", 7, "claude")
                rig.frame("A", 7, event = "PermissionRequest")
                rig.await { it.threads.singleOrNull()?.let { row ->
                    row.status == "waitingForInput" && row.attention == "needsYou"
                } == true }
                rig.observeEndpoint()
                assertEquals(0, rig.endpoint.occupancyReads)
                rig.endpoint.occupancy = AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList(), allPaneIDs = emptyList()))
                rig.removalBurst()
                rig.onPresenter { assertEquals(1, rig.sweepJobs().size) }
                rig.await { it.threads.isEmpty() && it.selectedThreadKey == null }
                rig.drain()
                assertEquals(1, rig.endpoint.occupancyReads)
                assertNull(rig.owner("A"))
                assertFalse(rig.sources().containsKey(rig.endpoint.threadKey("A")))
                assertTrue(rig.presenter.state.value.projectedDetails.values.none { it.row.attention == "needsYou" })
            } finally { rig.close() }
        }
    }

    /** A search's rows show while it runs with a spinner below them; the
     * same query again keeps them, and a new one clears them at once. */
    @Test fun aNewQueryClearsTheLastRowsAndTheSpinnerStaysUntilTheSearchEnds() = runBlocking {
        val rig = Rig()
        try {
            val row = JSONObject().put("threadID", JSONObject().put("hostID", UUID.randomUUID().toString())
                .put("providerID", JSONObject().put("rawValue", "claude")).put("providerSessionID", "s1"))
                .put("recordID", "r1").put("excerpt", "alpha row")
            val publish = AgentCenterPresenter::class.java
                .getDeclaredMethod("publishSearch", JSONArray::class.java, JSONArray::class.java).also { it.isAccessible = true }
            rig.onPresenter { it.search("alpha") }
            assertTrue(rig.presenter.state.value.searching)
            // No source holds a thread: the search ends having found nothing.
            rig.await { !it.searching }
            rig.onPresenter { publish.invoke(it, JSONArray().put(row), JSONArray()) }
            rig.await { it.searchResults.map { result -> result.recordID } == listOf("r1") }
            rig.onPresenter { it.search("alpha ") }
            rig.presenter.state.value.let { state ->
                assertTrue(state.searching)
                assertEquals("the same query keeps its rows while it runs", listOf("r1"), state.searchResults.map { it.recordID })
            }
            rig.onPresenter { it.search("beta") }
            rig.await { it.searching && it.searchResults.isEmpty() }
            rig.await { !it.searching && it.searchResults.isEmpty() }
            rig.onPresenter { it.search("") }
            assertFalse(rig.presenter.state.value.searching)
        } finally { rig.close() }
    }

    @Test fun hidingDuringSearchDebounceKeepsValidResultsUntilReopen() = runBlocking<Unit> {
        hiddenSearchResumesOnlyWhenVisible(background = false)
    }

    @Test fun foregroundingWhileSurfaceHiddenDoesNotRestartSearch() = runBlocking<Unit> {
        hiddenSearchResumesOnlyWhenVisible(background = true)
    }

    private suspend fun hiddenSearchResumesOnlyWhenVisible(background: Boolean) {
        val rig = Rig()
        try {
            rig.onPresenter { it.openSurface(); it.search("alpha") }
            rig.await { !it.searching }
            val hostID = UUID.randomUUID().toString()
            val row = JSONObject().put("threadID", JSONObject().put("hostID", hostID)
                .put("providerID", JSONObject().put("rawValue", "claude")).put("providerSessionID", "s1"))
                .put("recordID", "r1").put("excerpt", "alpha row")
            val publish = AgentCenterPresenter::class.java
                .getDeclaredMethod("publishSearch", JSONArray::class.java, JSONArray::class.java).also { it.isAccessible = true }
            rig.onPresenter { publish.invoke(it, JSONArray().put(row), JSONArray().put(hostID)) }
            val valid = rig.await { it.searchResults.map { result -> result.recordID } == listOf("r1") && it.unavailableSearchHostCount == 1 }
            val completions = rig.logs.count { it.first == "agent_search_completed" }
            rig.onPresenter {
                if (!background) it.search("alpha ") // same needle, still inside debounce
                it.closeSurface()
                if (background) { it.setApplicationForeground(false); it.setApplicationForeground(true) }
            }
            delay(600)
            rig.drain()
            assertEquals("hidden search keeps valid rows", valid.searchResults, rig.presenter.state.value.searchResults)
            assertEquals(1, rig.presenter.state.value.unavailableSearchHostCount)
            assertFalse(rig.presenter.state.value.searching)
            assertEquals("no hidden search completes", completions, rig.logs.count { it.first == "agent_search_completed" })
            rig.onPresenter { it.openSurface(); it.activate() }
            rig.await { !it.searching && it.searchResults.isEmpty() && it.unavailableSearchHostCount == 0 &&
                rig.logs.count { log -> log.first == "agent_search_completed" } == completions + 1 }
            // This fixture has no sources: a visible rerun legitimately finds
            // nothing; only the hidden rerun must preserve its earlier rows.
            assertTrue(rig.presenter.state.value.searchResults.isEmpty())
            assertEquals(0, rig.presenter.state.value.unavailableSearchHostCount)
            rig.onPresenter { it.openSurface(); it.activate() }
            delay(400)
            assertEquals(completions + 1, rig.logs.count { it.first == "agent_search_completed" })
        } finally { rig.close() }
    }

    /** A search result opens at its match: a record not loaded is read
     * around from the live cursor, apart from the head; a refused seek, or
     * one already on screen, reads nothing more and keeps the newest page. */
    @Test fun aSearchResultOpensAtItsMatch() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true }

            // Already loaded: the detail lands without a read.
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "record_handle_A", "Ready", sequence = "1")) }
            assertEquals("record_handle_A", rig.presenter.state.value.searchLanding?.recordID)
            rig.drain()
            assertTrue(rig.endpoint.seekRequests.isEmpty())
            assertEquals("the landing waits for the detail to reach its row", "record_handle_A", rig.presenter.state.value.searchLanding?.recordID)

            // Refused (the record moved): no read status, the newest page stays.
            rig.endpoint.seekRefusal = "seekRecordMoved"
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            rig.await { it.searchLanding == null }
            assertEquals(1, rig.endpoint.seekRequests.size)
            rig.presenter.state.value.let { state ->
                assertNull(state.ingestionReadStatuses[key])
                assertEquals("bootstrap", state.projectedDetails[key]?.window?.transition)
                assertTrue(state.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true)
            }

            // Read around the match from the live cursor; the landing waits
            // for the detail to reach its row.
            rig.endpoint.seekRefusal = null
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0", sourceOffset = "4096",
                seekToken = "0123456789abcdef:u-0")) }
            val landed = rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "match_handle_A" } == true }
            val seek = rig.endpoint.seekRequests.last()
            assertEquals(2, rig.endpoint.seekRequests.size)
            assertEquals("live_handle_A", seek.getString("cursor"))
            assertEquals(0L, seek.getLong("order"))
            assertEquals("match_handle_A", seek.getString("recordID"))
            assertEquals(4096L, seek.getLong("sourceOffset"))
            assertEquals("0123456789abcdef:u-0", seek.getString("seekToken"))
            assertEquals("seek", landed.projectedDetails[key]?.window?.transition)
            assertEquals(false, landed.projectedDetails[key]?.window?.atLiveHead)
            val landing = checkNotNull(landed.searchLanding)
            assertEquals(AgentSearchLanding(key, "match_handle_A", landing.id), landing)
            rig.onPresenter { it.finishSearchLanding(landing) }
            assertNull(rig.presenter.state.value.searchLanding)

            // An index the host rebuilt since the search names the match
            // anew: the landing follows the record at the match's order.
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "rebuilt:0", "Match", sequence = "0", sourceOffset = "4096")) }
            val retargeted = rig.await { it.searchLanding?.recordID == "match_handle_A" && rig.endpoint.seekRequests.size == 3 }
            assertEquals("rebuilt:0", rig.endpoint.seekRequests.last().getString("recordID"))
            rig.onPresenter { it.finishSearchLanding(checkNotNull(retargeted.searchLanding)) }

            // Another match tapped here while a page applies lands there: the
            // page that arrives does not send the reader to the newest page.
            // The detail is open, so its window stays between reads.
            rig.onPresenter { it.setOpenDetail(key) }
            rig.endpoint.ackGate = CompletableDeferred()
            val seeks = rig.endpoint.seekRequests.size + 1
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "stale:0", "Match", sequence = "0", sourceOffset = "4096")) }
            withTimeout(8_000) { while (!rig.endpoint.seekAcked(seeks)) delay(10) }
            val reads = rig.endpoint.pageReads.size
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            checkNotNull(rig.endpoint.ackGate).complete(Unit)
            rig.endpoint.ackGate = null
            rig.await { key !in it.loadingTranscriptThreads }
            rig.drain()
            rig.presenter.state.value.let { state ->
                assertEquals("match_handle_A", state.searchLanding?.recordID)
                assertEquals("seek", state.projectedDetails[key]?.window?.transition)
            }
            assertEquals(reads, rig.endpoint.pageReads.size)
            rig.onPresenter { it.finishSearchLanding(checkNotNull(rig.presenter.state.value.searchLanding)) }

            // Refused from another match's page: the thread opens at its
            // newest page.
            rig.endpoint.seekRefusal = "seekRecordMoved"
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "moved:5", "x", sequence = "5")) }
            rig.await { it.searchLanding == null && it.projectedDetails[key]?.window?.transition == "bootstrap" }
            assertEquals(reads + 1, rig.endpoint.pageReads.size)
            rig.endpoint.seekRefusal = null

            // A match left for another thread while its page applies: that
            // thread reads its newest page when chosen again.
            rig.endpoint.ackGate = CompletableDeferred()
            val left = rig.endpoint.seekRequests.size + 1
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            withTimeout(8_000) { while (!rig.endpoint.seekAcked(left)) delay(10) }
            rig.onPresenter {
                it.select(null)
                it.setOpenDetail(null)
            }
            // The list can remount its first row before the seek ACK arrives.
            rig.await { it.selectedThreadKey == key && it.searchLanding == null }
            rig.onPresenter { it.setOpenDetail(key) }
            checkNotNull(rig.endpoint.ackGate).complete(Unit)
            rig.endpoint.ackGate = null
            rig.await { key !in it.loadingTranscriptThreads }
            rig.drain()
            assertEquals("seek", rig.presenter.state.value.projectedDetails[key]?.window?.transition)
            assertEquals(reads + 1, rig.endpoint.pageReads.size)
            rig.onPresenter { it.select(key) }
            rig.await { it.projectedDetails[key]?.window?.transition == "bootstrap" }
            assertEquals(reads + 2, rig.endpoint.pageReads.size)
            rig.onPresenter { it.setOpenDetail(null) }

            // Another thread's selection drops a landing still waiting.
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "elsewhere", "x", sequence = "5")) }
            rig.onPresenter { it.select(null) }
            assertNull(rig.presenter.state.value.searchLanding)
        } finally { rig.close() }
    }

    /** A host from before seeks reads no page around a match: the result
     * opens at the newest page without reopening the thread for a seek. */
    @Test fun aSearchResultOnAHostThatCannotSeekOpensAtTheNewestPage() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.windowSeek = false
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key) }
            // The detail is open, so its window stays between reads.
            rig.onPresenter { it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true }
            rig.drain()
            val reads = rig.endpoint.pageReads.size
            val unsubscribes = rig.endpoint.unsubscribes.size
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0", sourceOffset = "4096",
                seekToken = "0123456789abcdef:u-0")) }
            rig.await { it.searchLanding == null && key !in it.loadingTranscriptThreads }
            rig.drain()
            assertTrue(rig.endpoint.seekRequests.isEmpty())
            assertEquals("no read for the match: ${rig.endpoint.pageOperations}", reads, rig.endpoint.pageReads.size)
            assertEquals("the open thread is not reopened", unsubscribes, rig.endpoint.unsubscribes.size)
            rig.presenter.state.value.let { state ->
                assertNull(state.ingestionReadStatuses[key])
                assertEquals(true, state.projectedDetails[key]?.window?.atLiveHead)
                assertTrue(state.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true)
            }
            rig.onPresenter { it.setOpenDetail(null) }
        } finally { rig.close() }
    }

    /** A reader in history keeps their place when the app comes back: the new
     * connection reads around their row, unmarked, and the newest page it
     * starts from never shows. A seek cut off by leaving again keeps the
     * place, and the rows before, for the next connection. A refused seek
     * leaves the newest page, and a reader following it reads only that. */
    @Test fun aReaderInHistoryKeepsTheirPlaceAcrossANewConnection() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true &&
                key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            val opened = rig.await { it.projectedDetails[key]?.window?.transition == "seek" && key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.finishSearchLanding(checkNotNull(opened.searchLanding)) }
            // The detail reports the row its viewport starts at.
            rig.onPresenter { it.viewportAnchor(key, "match_handle_A") }
            rig.drain()
            suspend fun leave() = rig.onPresenter { it.setApplicationForeground(false) }
            suspend fun reconnect() = rig.onPresenter { it.setApplicationForeground(false); it.setApplicationForeground(true) }
            fun showsTheMatch(state: AgentCenterUiState) = state.projectedDetails[key]?.window?.transition == "seek" &&
                state.projectedDetails[key]?.live?.any { block -> block.recordID == "match_handle_A" } == true

            var gate = CompletableDeferred<Unit>().also { rig.endpoint.seekGate = it }
            val reads = rig.endpoint.pageReads.size
            reconnect()
            withTimeout(8_000) { while (rig.endpoint.seekRequests.size < 2) delay(10) }
            assertEquals("the new connection bootstraps first", reads + 1, rig.endpoint.pageReads.size)
            rig.presenter.state.value.let { state ->
                assertTrue("the rows before stay while the seek runs", showsTheMatch(state))
                val landing = checkNotNull(state.searchLanding)
                assertEquals(AgentSearchLanding(key, "match_handle_A", landing.id, marked = false), landing)
                assertTrue(key in state.loadingTranscriptThreads)
            }
            rig.endpoint.seekRequests.last().let { seek ->
                assertEquals("live_handle_A", seek.getString("cursor"))
                assertEquals(0L, seek.getLong("order"))
                assertEquals("match_handle_A", seek.getString("recordID"))
            }
            assertEquals("match_handle_A", rig.readerPlaces()[key]?.recordID)

            // Left again before the seek lands: the place, and the rows before,
            // wait for the next connection, with no landing left behind.
            leave()
            rig.drain()
            rig.presenter.state.value.let { state ->
                assertTrue(showsTheMatch(state))
                assertNull(state.searchLanding)
            }
            assertEquals("match_handle_A", rig.readerPlaces()[key]?.recordID)
            gate.complete(Unit)
            gate = CompletableDeferred<Unit>().also { rig.endpoint.seekGate = it }
            rig.onPresenter { it.setApplicationForeground(true) }
            withTimeout(8_000) { while (rig.endpoint.seekRequests.size < 3) delay(10) }
            assertTrue("Core's window holds the newest page by now; the kept place opens", showsTheMatch(rig.presenter.state.value))
            gate.complete(Unit)
            rig.endpoint.seekGate = null
            val placed = rig.await { key !in it.loadingTranscriptThreads }
            assertTrue(showsTheMatch(placed))
            assertEquals(false, placed.projectedDetails[key]?.window?.atLiveHead)
            assertTrue("the place landed", rig.readerPlaces().isEmpty())
            rig.onPresenter { it.finishSearchLanding(checkNotNull(placed.searchLanding)) }
            rig.drain()

            // Refused: the newest page shows and the landing ends.
            rig.endpoint.seekRefusal = "seekRecordMoved"
            reconnect()
            val refused = rig.await { rig.endpoint.seekRequests.size == 4 && key !in it.loadingTranscriptThreads && it.searchLanding == null }
            assertEquals("bootstrap", refused.projectedDetails[key]?.window?.transition)
            assertTrue(refused.projectedDetails[key]?.live?.none { block -> block.recordID == "match_handle_A" } == true)
            assertTrue(rig.readerPlaces().isEmpty())
            rig.endpoint.seekRefusal = null
            rig.drain()

            // Following the newest page: only it is read.
            rig.onPresenter { it.viewportAnchor(key, null) }
            val before = rig.endpoint.pageReads.size
            reconnect()
            withTimeout(8_000) { while (rig.endpoint.pageReads.size == before) delay(10) }
            rig.await { key !in it.loadingTranscriptThreads }
            rig.drain()
            assertEquals("only the newest page: ${rig.endpoint.pageOperations}", before + 1, rig.endpoint.pageReads.size)
            assertEquals(4, rig.endpoint.seekRequests.size)
            assertNull(rig.presenter.state.value.searchLanding)
            assertEquals("bootstrap", rig.presenter.state.value.projectedDetails[key]?.window?.transition)
            rig.onPresenter { it.setOpenDetail(null) }
        } finally { rig.close() }
    }

    @Test fun aReaderInHistoryKeepsTheirPlaceAfterReadingAnotherThread() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val a = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.openSearchResult(AgentSearchResultRow(a, "match_handle_A", "Match", sequence = "0")) }
            clock.until { rig.presenter.state.value.searchLanding != null && rig.readsIdle(a) &&
                rig.presenter.state.value.projectedDetails[a]?.window?.transition == "seek" }
            clock.call {
                rig.presenter.finishSearchLanding(checkNotNull(rig.presenter.state.value.searchLanding))
                rig.presenter.viewportAnchor(a, "match_handle_A")
            }
            val checkpoint = rig.nativeThreads(a).first().window
            openThread(rig, clock, "B", 8)
            val reads = rig.endpoint.requests("window.read").size
            clock.call { rig.presenter.select(a); rig.presenter.setOpenDetail(a) }
            clock.advance(100)
            clock.until { rig.readsIdle(a) && rig.nativeThreads(a).any { it.fast == true } }
            val shown = checkNotNull(rig.presenter.state.value.detail)
            assertEquals(a, shown.row.key)
            assertTrue(shown.live.any { it.recordID == "match_handle_A" })
            assertEquals(false, shown.window?.atLiveHead)
            assertSame(checkpoint, rig.nativeThreads(a).first().window)
            assertEquals(1, rig.endpoint.seekRequests.size)
            assertEquals(reads, rig.endpoint.requests("window.read").size)
            assertTrue(rig.endpoint.requests("window.release").isEmpty())

            val b = rig.endpoint.threadKey("B")
            clock.call { rig.presenter.select(b); rig.presenter.setOpenDetail(b); rig.evictCore() }
            clock.until { rig.presenter.state.value.projectedDetails[a]?.window == null }
            clock.advance(100)
            clock.until { rig.nativeThreads(a).all { it.window == null } }
            val evictedReads = rig.endpoint.requests("window.read", "handle_A").size
            clock.call { rig.frame("A", 7, event = "PostToolUse"); rig.presenter.select(a) }
            clock.until { rig.readsIdle(a) }
            assertEquals(evictedReads, rig.endpoint.requests("window.read", "handle_A").size)
            clock.call { rig.presenter.setOpenDetail(a) }
            clock.until { rig.readsIdle(a) && rig.presenter.state.value.detail?.window?.transition == "seek" }
            assertEquals(2, rig.endpoint.seekRequests.size)
            assertEquals("match_handle_A", rig.endpoint.seekRequests.last().getString("recordID"))
            assertEquals(false, rig.presenter.state.value.searchLanding?.marked)
            assertTrue(rig.presenter.state.value.detail?.live?.any { it.recordID == "match_handle_A" } == true)
        } finally { clock.call { rig.close() } }
    }

    /** A notification opens its conversation at the newest reply rather than
     * wait on a read of the reader's place. A place still shown on a live
     * connection stays; one being read gives way to the newest page that
     * read started from; one no read has reached yet is never read, even
     * when the detail reports its old row again. The next opening read ends
     * that: a place the reader takes later is read as before. */
    @Test fun aNotificationOpensTheNewestReplyRatherThanReadTheReadersPlace() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true &&
                key !in it.loadingTranscriptThreads }
            suspend fun intoHistory() {
                rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
                val opened = rig.await { it.projectedDetails[key]?.window?.transition == "seek" && key !in it.loadingTranscriptThreads }
                rig.onPresenter { it.finishSearchLanding(checkNotNull(opened.searchLanding)); it.viewportAnchor(key, "match_handle_A") }
                rig.drain()
            }
            fun showsTheMatch(state: AgentCenterUiState) = state.projectedDetails[key]?.window?.transition == "seek" &&
                state.projectedDetails[key]?.live?.any { block -> block.recordID == "match_handle_A" } == true
            fun showsTheNewestPage(state: AgentCenterUiState) = state.projectedDetails[key]?.window?.transition == "bootstrap" &&
                state.projectedDetails[key]?.live?.none { block -> block.recordID == "match_handle_A" } == true
            intoHistory()

            // Still shown on a live connection: the place stays, unread.
            var reads = rig.endpoint.pageReads.size
            rig.onPresenter { it.openNotificationThread(key) }
            rig.drain()
            assertTrue(showsTheMatch(rig.presenter.state.value))
            assertNull(rig.presenter.state.value.latestOpening)
            assertEquals(reads, rig.endpoint.pageReads.size)
            assertEquals(1, rig.endpoint.seekRequests.size)

            // Opened while the new connection reads the place: the newest page
            // it read first shows at once, and the seek's reply is dropped.
            val gate = CompletableDeferred<Unit>().also { rig.endpoint.seekGate = it }
            rig.onPresenter { it.setApplicationForeground(false); it.setApplicationForeground(true) }
            withTimeout(8_000) { while (rig.endpoint.seekRequests.size < 2) delay(10) }
            rig.onPresenter { it.openNotificationThread(key) }
            rig.presenter.state.value.let { state ->
                assertTrue("the newest page, not the place: ${state.projectedDetails[key]?.window}", showsTheNewestPage(state))
                assertEquals("the detail follows the newest page", key, state.latestOpening)
                assertTrue("the dropped seek is not waited on", key !in state.loadingTranscriptThreads)
                assertNull(state.searchLanding)
            }
            assertTrue(rig.readerPlaces().isEmpty())
            gate.complete(Unit)
            rig.endpoint.seekGate = null
            val settled = rig.await { key !in it.loadingTranscriptThreads }
            rig.drain()
            assertTrue(showsTheNewestPage(rig.presenter.state.value))
            assertNull(settled.searchLanding)
            assertTrue(rig.readerPlaces().isEmpty())

            // Opened before the new connection reads anything: only the newest
            // page is read.
            intoHistory()
            val seeks = rig.endpoint.seekRequests.size
            rig.onPresenter { it.setApplicationForeground(false) }
            rig.onPresenter { it.openNotificationThread(key) }
            assertEquals(key, rig.presenter.state.value.latestOpening)
            // A detail mounting with its kept state reports the old row again.
            rig.onPresenter { it.viewportAnchor(key, "match_handle_A") }
            reads = rig.endpoint.pageReads.size
            rig.onPresenter { it.setApplicationForeground(true) }
            withTimeout(8_000) { while (rig.endpoint.pageReads.size == reads) delay(10) }
            rig.await { key !in it.loadingTranscriptThreads }
            rig.drain()
            assertEquals("only the newest page: ${rig.endpoint.pageOperations}", reads + 1, rig.endpoint.pageReads.size)
            assertEquals(seeks, rig.endpoint.seekRequests.size)
            assertTrue(showsTheNewestPage(rig.presenter.state.value))
            assertNull(rig.presenter.state.value.searchLanding)

            // A place the reader takes later is read as before.
            intoHistory()
            val later = rig.endpoint.seekRequests.size
            rig.onPresenter { it.setApplicationForeground(false); it.setApplicationForeground(true) }
            withTimeout(8_000) { while (rig.endpoint.seekRequests.size == later) delay(10) }
            rig.await { key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.setOpenDetail(null) }
        } finally { rig.close() }
    }

    /** A match opened while a read is in flight waits for that read, which
     * may move the window, and is checked again when it ends. A reader who
     * leaves the match (the newest page, another thread) or a reset ends it. */
    @Test fun aSearchResultWaitsForTheReadInFlightAndYieldsToTheReader() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true }
            rig.drain()
            val match = { record: String, sequence: String? -> AgentSearchResultRow(key, record, "x", sequence = sequence) }

            // A loaded match still waits for the read in flight, then needs none.
            rig.onPresenter {
                it.loadNewer(key, latest = true)
                it.openSearchResult(match("record_handle_A", "1"))
            }
            rig.drain()
            assertTrue(rig.endpoint.seekRequests.isEmpty())
            assertEquals("record_handle_A", rig.presenter.state.value.searchLanding?.recordID)

            // The newest page, chosen over a match still waiting, ends it,
            // and is read again once the read in flight ends.
            val reads = rig.endpoint.pageReads.size
            rig.onPresenter {
                it.loadNewer(key, latest = true)
                it.openSearchResult(match("match_handle_A", "0"))
                it.returnToLatest(key)
            }
            assertNull(rig.presenter.state.value.searchLanding)
            rig.await { rig.endpoint.pageReads.size == reads + 2 && key !in it.loadingTranscriptThreads &&
                it.projectedDetails[key]?.window?.transition == "bootstrap" }
            assertTrue(rig.endpoint.seekRequests.isEmpty())
            assertNull(rig.presenter.state.value.searchLanding)

            // Another thread's selection drops a match queued behind a read.
            rig.onPresenter {
                it.loadNewer(key, latest = true)
                it.openSearchResult(match("match_handle_A", "0"))
                it.select(null)
                it.select(key)
            }
            rig.drain()
            assertTrue(rig.endpoint.seekRequests.isEmpty())
            assertNull(rig.presenter.state.value.searchLanding)

            // Behind a read, a match it does not load is read around, at an
            // order no Long holds.
            rig.onPresenter {
                it.loadNewer(key, latest = true)
                it.openSearchResult(match("match_handle_A", "18446744073709551615"))
            }
            val landed = rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "match_handle_A" } == true }
            assertEquals(1, rig.endpoint.seekRequests.size)
            assertEquals("18446744073709551615", rig.endpoint.seekRequests.last().get("order").toString())
            assertEquals("seek", landed.projectedDetails[key]?.window?.transition)
            rig.drain()
            assertEquals("match_handle_A", rig.presenter.state.value.searchLanding?.recordID)

            // A reset ends a landing still waiting.
            rig.onPresenter { it.setApplicationForeground(false) }
            assertNull(rig.presenter.state.value.searchLanding)
        } finally { rig.close() }
    }

    /** In an open detail: rows whose window the host no longer holds show a
     * loaded match only after the read that replaces them; navigation asked
     * for after a loaded match still runs; and a reader who leaves a match
     * while its page is read (the newest page, another thread) keeps the
     * window they chose, the page given back unapplied. */
    @Test fun aSearchResultWaitsOnStaleRowsAndYieldsMidRead() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.live?.any { block -> block.recordID == "record_handle_A" } == true &&
                key !in it.loadingTranscriptThreads }
            rig.drain()
            val loaded = AgentSearchResultRow(key, "record_handle_A", "x", sequence = "1")
            val match = AgentSearchResultRow(key, "match_handle_A", "x", sequence = "0")
            suspend fun seekSent(count: Int) = withTimeout(8_000) { while (rig.endpoint.seekRequests.size < count) delay(10) }

            // The refresh that reads a closed window again shows no spinner;
            // a loaded match there waits for it, then needs no read.
            assertTrue(rig.nativeThreads(key).isNotEmpty())
            rig.nativeThreads(key).forEach { it.window = null }
            rig.onPresenter {
                it.refreshVisibleTranscript(key)
                assertFalse(key in it.state.value.loadingTranscriptThreads)
                it.openSearchResult(loaded)
                assertTrue("the detail waits for the read in flight", key in it.state.value.loadingTranscriptThreads)
            }
            rig.await { key !in it.loadingTranscriptThreads && rig.nativeThreads(key).all { thread -> thread.window != null } }
            rig.drain()
            assertTrue(rig.endpoint.seekRequests.isEmpty())
            assertEquals("record_handle_A", rig.presenter.state.value.searchLanding?.recordID)

            // The newest page asked for after a loaded match is still read.
            val before = rig.endpoint.pageReads.size
            rig.onPresenter {
                it.loadNewer(key, latest = true)
                it.openSearchResult(loaded)
                it.loadNewer(key, latest = true)
            }
            rig.await { rig.endpoint.pageReads.size == before + 2 && key !in it.loadingTranscriptThreads }
            assertEquals("record_handle_A", rig.presenter.state.value.searchLanding?.recordID)
            rig.drain()

            // The newest page, chosen while the match is read.
            var gate = CompletableDeferred<Unit>().also { rig.endpoint.seekGate = it }
            rig.onPresenter { it.openSearchResult(match) }
            seekSent(1)
            rig.onPresenter {
                assertTrue(key in it.state.value.loadingTranscriptThreads)
                it.returnToLatest(key)
            }
            assertNull(rig.presenter.state.value.searchLanding)
            // Every earlier read of the thread ended before the seek began.
            val reads = rig.endpoint.pageReads.size
            gate.complete(Unit)
            rig.await { rig.endpoint.pageReads.size == reads + 1 && key !in it.loadingTranscriptThreads }
            rig.drain()
            assertTrue("the match's page is given back unapplied",
                rig.endpoint.seekRequests.last().getString("id") in rig.endpoint.windowCancels)
            rig.presenter.state.value.projectedDetails[key].let { detail ->
                assertEquals("bootstrap", detail?.window?.transition)
                assertTrue(detail?.live?.none { block -> block.recordID == "match_handle_A" } == true)
            }

            // Another thread, chosen while the match is read.
            gate = CompletableDeferred<Unit>().also { rig.endpoint.seekGate = it }
            rig.onPresenter { it.openSearchResult(match) }
            seekSent(2)
            rig.onPresenter { it.select(null) }
            assertNull(rig.presenter.state.value.searchLanding)
            gate.complete(Unit)
            val second = rig.endpoint.seekRequests.last().getString("id")
            withTimeout(8_000) { while (second !in rig.endpoint.windowCancels) delay(10) }
            rig.drain()
            rig.onPresenter { it.select(key) }
            rig.drain()
            rig.presenter.state.value.projectedDetails[key].let { detail ->
                assertEquals("bootstrap", detail?.window?.transition)
                assertTrue(detail?.live?.none { block -> block.recordID == "match_handle_A" } == true)
            }
            assertNull(rig.presenter.state.value.searchLanding)
        } finally { rig.close() }
    }

    @Test fun paneGlyphKeepsAcknowledgedStopAndShowsRealFailureThenNewWork() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.frame("A", 7, "Stop")
            rig.await { it.projectedDetails[rig.endpoint.threadKey("A")]?.row?.attention == "unreadCompletion" }
            rig.onPresenter { it.terminalVisible(rig.endpoint.key.liveSessionID, "%75") }
            rig.await { it.projectedDetails[rig.endpoint.threadKey("A")]?.row?.attention == "none" }
            fun state(thread: com.bambouville.tessera.agent.platform.AgentPaneThread) =
                com.bambouville.tessera.core.bridge.SharedPaneThreadChip.project(
                    com.bambouville.tessera.core.bridge.SharedPaneThreadChip.Input(status = thread.status,
                        attention = thread.attention, lifecycleEvents = thread.lifecycleEvents)).state
            val finished = withTimeout(8_000) { rig.presenter.paneThreads.first {
                it[rig.endpoint.key]?.get(75)?.let { thread -> state(thread) == "finished" && thread.attention == "none" } == true
            } }
            assertEquals("finished", state(checkNotNull(finished[rig.endpoint.key]?.get(75))))
            rig.frame("A", 7, "StopFailure")
            val failed = withTimeout(8_000) { rig.presenter.paneThreads.first { it[rig.endpoint.key]?.get(75)?.let { thread -> state(thread) == "failed" } == true } }
            assertEquals("failed", state(checkNotNull(failed[rig.endpoint.key]?.get(75))))
            rig.frame("A", 7, "UserPromptSubmit")
            val working = withTimeout(8_000) { rig.presenter.paneThreads.first { it[rig.endpoint.key]?.get(75)?.let { thread -> state(thread) == "working" } == true } }
            assertEquals("working", state(checkNotNull(working[rig.endpoint.key]?.get(75))))
        } finally { rig.close() }
    }

    @Test fun paneThreadReturnsFromDetachedHistoryToNewestPage() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            val key = rig.endpoint.threadKey("A")
            rig.onPresenter { it.select(key); it.setOpenDetail(key) }
            rig.await { it.projectedDetails[key]?.hasTranscriptMessages == true && rig.endpoint.windowAcks.isNotEmpty() && key !in it.loadingTranscriptThreads }
            rig.onPresenter { it.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            rig.await { it.projectedDetails[key]?.window?.atLiveHead == false && key !in it.loadingTranscriptThreads }
            rig.onPresenter { assertTrue(it.openPaneThread(rig.endpoint.key, 75)) }
            val returned = rig.await { it.projectedDetails[key]?.window?.atLiveHead == true && key !in it.loadingTranscriptThreads }
            assertNull(returned.searchLanding)
            assertTrue(returned.projectedDetails[key]?.live?.none { it.recordID == "match_handle_A" } == true)
        } finally { rig.close() }
    }

    @Test fun paneActionWhileHiddenConsumesLatestOnTheDetailMount() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val key = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            clock.until { rig.readsIdle(key) && rig.presenter.state.value.detail?.window?.atLiveHead == false }
            clock.call {
                rig.presenter.finishSearchLanding(checkNotNull(rig.presenter.state.value.searchLanding))
                rig.presenter.viewportAnchor(key, "match_handle_A")
                rig.presenter.closeSurface()
            }
            clock.advance(100)
            val reads = rig.endpoint.requests("window.read").size
            clock.call { assertTrue(rig.presenter.openPaneThread(rig.endpoint.key, 75)) }
            assertEquals(reads, rig.endpoint.requests("window.read").size)
            assertEquals(key, rig.presenter.state.value.latestOpening)
            clock.call { rig.presenter.openSurface(); rig.presenter.setOpenDetail(key) }
            clock.until { rig.readsIdle(key) && rig.presenter.state.value.detail?.window?.atLiveHead == true }
            assertEquals(listOf("bootstrap"), rig.endpoint.requests("window.read").drop(reads).map { it.getString("operation") })
            assertEquals(listOf("record_handle_A"), rig.presenter.state.value.detail?.live?.map { it.recordID })
        } finally { clock.call { rig.close() } }
    }

    @Test fun notificationRejectsTheOldLocatorsCheckpointOnTheSamePeer() = runBlocking {
        val clock = RelayClock()
        val rig = Rig(nativeReads = true, clock = clock)
        try {
            val key = openThread(rig, clock, "A", 7)
            clock.call { rig.presenter.openSearchResult(AgentSearchResultRow(key, "match_handle_A", "Match", sequence = "0")) }
            clock.until { rig.readsIdle(key) && rig.presenter.state.value.detail?.window?.atLiveHead == false }
            clock.call {
                rig.presenter.finishSearchLanding(checkNotNull(rig.presenter.state.value.searchLanding))
                rig.presenter.viewportAnchor(key, "match_handle_A")
                rig.presenter.closeSurface()
            }
            val peer = rig.nativeHostEntries().values.first().connection
            val ref = Base64.getUrlEncoder().withoutPadding().encodeToString("/moved/A".encodeToByteArray())
            rig.endpoint.handlesByRef[ref] = "moved_A"
            clock.call { rig.frame("A", 7, event = "PostToolUse", source = "/moved/A") }
            assertNotNull(rig.nativeThreads(key).first().window)
            clock.call { rig.presenter.openNotificationThread(key) }
            assertEquals(key, rig.presenter.state.value.latestOpening)
            clock.call { rig.presenter.openSurface(key) }
            clock.until { rig.readsIdle(key) && rig.nativeThreads(key).any { it.handle == "moved_A" && it.window != null } }
            assertSame(peer, rig.nativeHostEntries().values.first().connection)
            assertEquals(listOf("bootstrap"), rig.endpoint.requests("window.read", "moved_A").map { it.getString("operation") })
            assertEquals(true, rig.presenter.state.value.detail?.window?.atLiveHead)
        } finally { clock.call { rig.close() } }
    }

    @Test fun paneThreadsIncludeRawRoutesRejectAmbiguityAndOpenNewest() = runBlocking {
        for (transport in AgentEndpointTransport.entries) {
            val rig = Rig(transport)
            try {
                val pane = rig.endpoint.binding.value.paneID
                rig.endpoint.live(pane, 7, "claude")
                rig.frame("A", 7)
                val threads = withTimeout(8_000) { rig.presenter.paneThreads.first { it[rig.endpoint.key]?.isNotEmpty() == true } }
                val paneId = pane?.removePrefix("%")?.toInt()
                val thread = checkNotNull(threads[rig.endpoint.key]?.get(paneId))
                assertEquals(rig.endpoint.threadKey("A"), thread.threadKey)
                val details = rig.presenter.state.value.projectedDetails
                val owners = rig.owners().toMap()
                assertTrue(rig.threads(details, owners, false).isEmpty())
                assertTrue(rig.threads(emptyMap(), owners).isEmpty())
                val owner = checkNotNull(owners[thread.threadKey])
                val detail = checkNotNull(details[thread.threadKey])
                assertTrue(rig.threads(details + ("duplicate" to detail), owners + ("duplicate" to owner)).isEmpty())
                assertTrue(rig.threads(details, mapOf(thread.threadKey to owner.copy(coreBindingJSON = "{}"))).isEmpty())
                rig.onPresenter { assertTrue(it.openPaneThread(rig.endpoint.key, paneId)) }
                assertEquals(thread.threadKey, rig.presenter.state.value.selectedThreadKey)
                assertEquals(thread.threadKey, rig.presenter.state.value.latestOpening)
                assertTrue(rig.presenter.readerPresentation.compactDetail)
                rig.endpoint.routeCurrent = false
                rig.onPresenter { assertFalse(it.openPaneThread(rig.endpoint.key, paneId)) }
            } finally { rig.close() }
        }
    }

    @Test fun paneProvidersRequireMatchingSnapshotCurrentRegistrationAndEnabledCenter() = runBlocking {
        for (transport in listOf(AgentEndpointTransport.SSH_TMUX, AgentEndpointTransport.MOSH_TMUX)) {
            val rig = Rig(transport)
            try {
                rig.endpoint.live("%75", 7, "claude")
                rig.frame("A", 7)
                val key = rig.endpoint.key
                val expected = mapOf(key to mapOf(75 to "claude"))
                withTimeout(8_000) { rig.presenter.paneAgentProviders.first { it == expected } }
                val owners = rig.owners().toMap()
                val details = rig.presenter.state.value.projectedDetails
                assertEquals(expected, rig.providers(details, owners))
                assertTrue(rig.providers(details, owners, enabled = false).isEmpty())
                assertTrue(rig.providers(emptyMap(), owners).isEmpty())
                assertTrue(rig.providers(details, emptyMap()).isEmpty())
                val threadKey = rig.endpoint.threadKey("A")
                val owner = owners.getValue(threadKey)
                val stale = JSONObject(owner.coreBindingJSON).put("agentPID", 999).toString()
                assertTrue(rig.providers(details, mapOf(threadKey to owner.copy(coreBindingJSON = stale))).isEmpty())
                val wrongGeneration = owner.copy(endpointKey = key.copy(carrierGeneration = 2))
                assertTrue(rig.providers(details, mapOf(threadKey to wrongGeneration)).isEmpty())
                // The same key and route on a replacement endpoint is a different registration.
                val replacement = object : AgentSessionEndpoint by rig.endpoint {}
                assertTrue(rig.providers(details, mapOf(threadKey to owner.copy(endpoint = replacement))).isEmpty())
                rig.onPresenter { it.setEnabled(false) }
                assertTrue(rig.presenter.paneAgentProviders.value.isEmpty())
            } finally { rig.close() }
        }
    }

    @Test fun paneProvidersSuppressDifferentProvidersButKeepSameProviderThreadsAndExactSessionKeys() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            withTimeout(8_000) { rig.presenter.paneAgentProviders.first { it.isNotEmpty() } }
            val key = rig.endpoint.threadKey("A")
            val detail = rig.presenter.state.value.projectedDetails.getValue(key)
            val owner = rig.owner("A")!!
            val sameOwners = linkedMapOf(key to owner, "same" to owner)
            val sameDetails = linkedMapOf(key to detail, "same" to detail)
            assertEquals(mapOf(rig.endpoint.key to mapOf(75 to "claude")), rig.providers(sameDetails, sameOwners))
            val codexID = JSONObject(owner.threadID).put("providerID", JSONObject().put("rawValue", "codex"))
            val ambiguousOwners = sameOwners + ("codex" to owner.copy(threadID = codexID.toString())) + ("last" to owner)
            val ambiguousDetails = sameDetails + ("codex" to detail.copy(row = detail.row.copy(providerID = "codex"))) + ("last" to detail)
            assertTrue(rig.providers(ambiguousDetails, ambiguousOwners).isEmpty())
            // A pane on another live session/carrier cannot consume this entry.
            val providers = rig.providers(sameDetails, sameOwners)
            assertNull(providers[rig.endpoint.key.copy(liveSessionID = "another-session")])
            assertNull(providers[rig.endpoint.key.copy(carrierGeneration = 2)])
            rig.endpoint.occupancy = AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList(), allPaneIDs = emptyList()))
            rig.sweep()
            withTimeout(8_000) { rig.presenter.paneAgentProviders.first { it.isEmpty() } }
            assertTrue(rig.presenter.paneAgentProviders.value.isEmpty())
        } finally { rig.close() }
    }

    @Test fun refusedEndAndBlankExitRetireOnlyTheAbsentFieldOwner() = runBlocking {
        val rig = Rig()
        try {
            val endpoint = rig.endpoint
            endpoint.live("%75", 95076, "claude")
            rig.frame("A", 95076)
            rig.await { it.threads.map { row -> row.providerSessionID } == listOf("A") }
            endpoint.live("%75", 2, "claude")
            endpoint.occupancy = AgentEndpointResult.Failed("pending-field-observation")
            rig.forgetProofMemo()
            rig.frame("A", 95076, event = "SessionEnd")
            rig.frame("", null, event = "WrapperExit")
            rig.frame("B", 2)
            rig.await { it.threads.map { row -> row.providerSessionID }.toSet() == setOf("A", "B") }
            endpoint.occupancy = null
            rig.sweep()
            rig.await { it.threads.map { row -> row.providerSessionID } == listOf("B") }
            assertNull(rig.owner("A"))
            assertFalse(rig.sources().containsKey(endpoint.threadKey("A")))
            assertNotNull(rig.owner("B"))
            val refusals = rig.logs.filter { it.first == "agent_lifecycle_refused" }.map { it.second["detail"].orEmpty() }
            assertTrue("$refusals", refusals.any { "proof_exit_1" in it })
            assertTrue("$refusals", refusals.any { "blank-session-id" in it })
            // The list can publish B before the ordered retirement callback
            // emits its diagnostic; await that callback's own evidence.
            withTimeout(8_000) {
                while (rig.logs.none { it.first == "agent_route_retired" && it.second["pid"] == "95076" }) delay(10)
            }
            assertEquals(1, rig.logs.count { it.first == "agent_route_retired" && it.second["pid"] == "95076" })
            assertTrue(rig.logs.filter { it.first == "agent_route_retired" }.all { entry -> entry.second.values.none { '@' in it } })
        } finally { rig.close() }
    }

    @Test fun incompleteOrUnavailableOccupancyKeepsOwnersUntilACompletePaneList() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            val owner = rig.owner("A")!!
            for (observation in listOf<AgentEndpointResult<AgentOccupancySnapshot>>(
                AgentEndpointResult.Success(AgentOccupancySnapshot(listOf(AgentOccupancyPane("%75", true, false, emptyList())))),
                AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList())),
                AgentEndpointResult.Failed("timeout"))) {
                rig.endpoint.occupancy = observation
                rig.sweep(); rig.drain()
                assertEquals(owner.bindingToken, rig.owner("A")?.bindingToken)
                assertEquals(listOf("A"), rig.presenter.state.value.threads.map { it.providerSessionID })
            }
            rig.endpoint.occupancy = AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList(), allPaneIDs = emptyList()))
            rig.sweep()
            rig.await { it.threads.isEmpty() && it.selectedThreadKey == null }
            assertNull(rig.owner("A"))
        } finally { rig.close() }
    }

    @Test fun rawOccupancyRetiresTheMissingProviderWithoutATmuxPane() = runBlocking {
        for (transport in listOf(AgentEndpointTransport.SSH, AgentEndpointTransport.MOSH)) {
            val rig = Rig(transport)
            try {
                rig.endpoint.live(null, 7, "claude")
                rig.frame("A", 7, pane = null)
                rig.await { it.threads.size == 1 }
                rig.endpoint.live(null, 7, "codex")
                rig.sweep()
                rig.await { it.threads.isEmpty() }
                assertNull(rig.owner("A"))
            } finally { rig.close() }
        }
    }

    @Test fun occupancyReadBeforeANewOwnerIsInstalledCannotRetireThatOwner(): Unit = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            rig.endpoint.occupancyGate = entered to release
            val reading = async { rig.sweep() }
            withTimeout(8_000) { entered.await() }
            rig.endpoint.live("%75", 8, "claude")
            rig.frame("B", 8)
            rig.await { it.threads.map { row -> row.providerSessionID }.toSet() == setOf("A", "B") }
            release.complete(Unit)
            assertNull(reading.await())
            assertNotNull(rig.owner("B"))
            rig.sweep()
            rig.await { it.threads.map { row -> row.providerSessionID } == listOf("B") }
        } finally { rig.close() }
    }

    @Test fun provedBlankCodexRootRetiresItsRootAndChildAndSelection() = runBlocking {
        val rig = Rig(provider = "codex")
        try {
            rig.endpoint.live("%75", 7, "codex")
            rig.frame("root", 7)
            rig.await { it.threads.size == 1 }
            rig.frame("child", 7, event = "PermissionRequest", child = "worker")
            rig.await { it.threads.size == 2 }
            rig.onPresenter { it.select(rig.endpoint.threadKey("root")) }
            rig.frame("", 7)
            rig.await { it.threads.isEmpty() && it.selectedThreadKey == null && it.detail == null }
            assertNull(rig.owner("root")); assertNull(rig.owner("child"))
            assertTrue(rig.sources().isEmpty())
        } finally { rig.close() }
    }

    @Test fun blankClaudeAndUnprovedCodexDoNotClearLiveOwners() = runBlocking {
        for (provider in listOf("claude", "codex")) {
            val rig = Rig(provider = provider)
            try {
                rig.endpoint.live("%75", 7, provider)
                rig.frame("root", 7)
                rig.await { it.threads.size == 1 }
                val owner = rig.owner("root")!!
                rig.frame("", if (provider == "claude") 7 else null)
                rig.drain()
                assertEquals(owner.bindingToken, rig.owner("root")?.bindingToken)
                assertEquals(listOf("root"), rig.presenter.state.value.threads.map { it.providerSessionID })
            } finally { rig.close() }
        }
    }

    @Test fun unlocatableSuccessorRetiresThePredecessorWithoutCreatingARow() = runBlocking {
        for (provider in listOf("claude", "codex")) {
            val rig = Rig(provider = provider)
            try {
                rig.endpoint.live("%75", 7, provider)
                rig.frame("A", 7)
                rig.await { it.threads.size == 1 }
                rig.onPresenter { it.select(rig.endpoint.threadKey("A")) }
                rig.frame("B", 7, locatable = false)
                rig.await { it.threads.isEmpty() && it.selectedThreadKey == null }
                assertNull(rig.owner("A")); assertNull(rig.owner("B"))
                assertTrue(rig.logs.any { it.first == "agent_conversation_cleared" && it.second["detail"].orEmpty().contains("successor=unlocatable") })
                assertTrue(rig.logs.any { it.first == "agent_lifecycle_refused" && it.second["detail"].orEmpty().contains("v9-no-transcript") })
            } finally { rig.close() }
        }
    }

    @Test fun lateOrSameConversationWithoutALocatorKeepsTheHeldRoot() = runBlocking {
        for (provider in listOf("claude", "codex")) {
            val rig = Rig(provider = provider)
            try {
                rig.endpoint.live("%75", 7, provider)
                val started = System.nanoTime()
                rig.frame("A", 7, timestampNs = started)
                rig.await { it.threads.size == 1 }
                val owner = rig.owner("A")!!
                // The same conversation briefly without a locator is not a successor.
                rig.frame("A", 7, event = "UserPromptSubmit", locatable = false)
                // A replayed frame older than A's tenure cannot end it: the clear
                // carries its source timestamp and Core spares newer tenures.
                rig.frame("B", 7, locatable = false, timestampNs = started - 1_000_000)
                rig.drain()
                assertEquals(owner.bindingToken, rig.owner("A")?.bindingToken)
                assertEquals(listOf("A"), rig.presenter.state.value.threads.map { it.providerSessionID })
                // Another process in the pane is not this root's successor.
                rig.frame("C", 8, locatable = false)
                rig.drain()
                assertEquals(listOf("A"), rig.presenter.state.value.threads.map { it.providerSessionID })
                assertEquals(owner.bindingToken, rig.owner("A")?.bindingToken)
            } finally { rig.close() }
        }
    }

    @Test fun delayedRetirementOfAnOlderProofKeepsTheNewOwnerAndSource() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            val old = rig.owner("A")!!
            rig.holdRetirements = true
            rig.endpoint.capabilities.value = AgentEndpointCapabilities(lifecycleFeed = true, remoteData = true)
            rig.forgetProofMemo()
            rig.frame("A", 7)
            rig.await { it.threads.singleOrNull()?.providerSessionID == "A" && rig.owner("A")?.bindingToken != old.bindingToken }
            val newer = rig.owner("A")!!
            assertTrue(rig.heldRetirements.any { it.retirements.any { retired -> retired.bindingToken == old.bindingToken } })
            rig.releaseRetirements()
            assertEquals(newer.bindingToken, rig.owner("A")?.bindingToken)
            assertEquals(newer.endpointKey, rig.owner("A")?.endpointKey)
            assertTrue(rig.sources().containsKey(rig.endpoint.threadKey("A")))
        } finally { rig.close() }
    }

    @Test fun blankKimiWithoutConformanceStillTriggersAnOccupancySweep() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            rig.endpoint.live("%75", null, "claude")
            rig.frame("", 7, providerOverride = "kimi")
            rig.await { it.threads.isEmpty() }
            assertNull(rig.owner("A"))
            assertTrue(rig.logs.any { it.first == "agent_lifecycle_refused" && it.second["detail"].orEmpty().contains("blank-session-id") })
        } finally { rig.close() }
    }

    @Test fun capabilityChangeRetiresThePreviousConversationAndFollowsItsSuccessor() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            rig.onPresenter { it.select(rig.endpoint.threadKey("A")) }
            rig.endpoint.capabilities.value = AgentEndpointCapabilities(lifecycleFeed = true, remoteData = true)
            rig.frame("B", 7)
            rig.await { it.threads.map { row -> row.providerSessionID } == listOf("B") && it.selectedThreadKey == rig.endpoint.threadKey("B") }
            assertNull(rig.owner("A"))
            assertFalse(rig.sources().containsKey(rig.endpoint.threadKey("A")))
            assertFalse(rig.presenter.state.value.projectedDetails.containsKey(rig.endpoint.threadKey("A")))
        } finally { rig.close() }
    }

    @Test fun resumeKeepsALivePaneOwnerAndTransfersAfterItsProcessDisappears() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.live("%76", 8, "claude")
            rig.frame("B", 7)
            rig.await { it.threads.size == 1 }
            val old = rig.owner("B")!!
            rig.frame("B", 8, pane = "%76")
            rig.drain()
            assertEquals(old.bindingToken, rig.owner("B")?.bindingToken)
            assertEquals("%75", rig.owner("B")?.endpointBinding?.paneID)
            assertNull(rig.presenter.state.value.notice)
            assertTrue(rig.logs.any { it.first == "agent_lifecycle_refused" && it.second["detail"].orEmpty().contains("bind_liveElsewhere") })
            rig.endpoint.live("%75", null, "claude")
            rig.frame("B", 8, pane = "%76")
            rig.await { it.threads.singleOrNull()?.providerSessionID == "B" && rig.owner("B")?.endpointBinding?.paneID == "%76" }
            assertNotEquals(old.bindingToken, rig.owner("B")?.bindingToken)
        } finally { rig.close() }
    }

    // O2: lifecycle recovery is independent of selection and of the old retry budget.
    @Test(timeout = 40_000) fun sameSourceLifecycleRenewsPendingAndExhaustedFirstReadBudgets() = runBlocking {
        for (exhausted in listOf(false, true)) {
            val rig = Rig(nativeReads = true)
            try {
                val key = rig.endpoint.threadKey("A")
                rig.endpoint.live("%75", 7, "claude")
                rig.endpoint.missingSources.add("A")
                // Neutral child hooks do not advance Core's summary sequence.
                // Acceptance must still correlate to their exact source.
                rig.frame("A", 7, event = if (exhausted) "SubagentStart" else "SessionStart")
                // The failed read can land before the snapshot publishes its detail.
                val failed = rig.await { it.ingestionReadStatuses[key]?.code == "sourceMissing" && it.projectedDetails[key] != null }
                val detail = requireNotNull(failed.projectedDetails[key])
                assertNull(agentVisibleReadStatus(failed.ingestionReadStatuses[key], transcriptShown = false,
                    hasLiveBinding = (detail.binding?.number("agentPID")?.toIntOrNull() ?: -1) > 1,
                    hasTranscriptMessages = detail.hasTranscriptMessages))
                if (exhausted) withTimeout(22_000) {
                    while (rig.endpoint.resolves.count { it == "A" } < 6 || rig.retryJobs().containsKey(key)) delay(20)
                }
                val owner = requireNotNull(rig.owner("A"))
                val reads = rig.endpoint.resolves.count { it == "A" }
                rig.frame("A", 7, event = if (exhausted) "SubagentStop" else "UserPromptSubmit")
                // Leave the source missing for the renewed immediate read, so
                // success subsequently requires a freshly armed bounded ladder.
                withTimeout(4_000) { while (rig.endpoint.resolves.count { it == "A" } <= reads ||
                    !rig.retryJobs().containsKey(key)) delay(10) }
                assertEquals(owner.bindingToken, rig.owner("A")?.bindingToken)
                rig.endpoint.missingSources.remove("A")
                rig.await { it.projectedDetails[key]?.live?.isNotEmpty() == true && it.ingestionReadStatuses[key] == null }
                assertEquals(reads + 2, rig.endpoint.resolves.count { it == "A" })
            } finally { rig.close() }
        }
    }

    @Test fun sameSourceLifecyclePreservesOtherManualFirstReadFailures() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            val key = rig.endpoint.threadKey("A")
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.resolveFailureCodes["A"] = "sourceNotAuthorized"
            rig.frame("A", 7)
            val failed = rig.await { it.ingestionReadStatuses[key]?.code == "sourceNotAuthorized" }
            val status = failed.ingestionReadStatuses[key]
            rig.endpoint.resolveFailureCodes.remove("A")
            rig.frame("A", 7, event = "UserPromptSubmit")
            rig.drain()
            assertEquals(status, rig.presenter.state.value.ingestionReadStatuses[key])
            assertEquals(1, rig.endpoint.resolves.count { it == "A" })
            assertFalse(rig.retryJobs().containsKey(key))
        } finally { rig.close() }
    }

    @Test fun sourceMissingFirstReadRecoversWhileAnotherThreadIsSelected() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.live("%76", 8, "claude")
            rig.endpoint.missingSources.add("A")
            rig.frame("A", 7)
            rig.await { it.ingestionReadStatuses[rig.endpoint.threadKey("A")]?.code == "sourceMissing" }
            rig.frame("C", 8, pane = "%76")
            rig.onPresenter { it.select(rig.endpoint.threadKey("C")) }
            rig.await { it.detail?.row?.providerSessionID == "C" && it.detail.live.isNotEmpty() }
            rig.endpoint.missingSources.remove("A")
            // The page lands before the bootstrap read returns and clears its status.
            rig.await { it.projectedDetails[rig.endpoint.threadKey("A")]?.live?.isNotEmpty() == true &&
                it.ingestionReadStatuses[rig.endpoint.threadKey("A")] == null }
            assertTrue(rig.endpoint.resolves.count { it == "A" } >= 2)
            assertEquals(rig.endpoint.threadKey("C"), rig.presenter.state.value.selectedThreadKey)
            assertNull(rig.presenter.state.value.ingestionReadStatuses[rig.endpoint.threadKey("A")])
        } finally { rig.close() }
    }

    @Test fun movingTheSamePaneToAnotherWindowRefreshesItsOwner() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            val before = rig.owner("A")!!
            rig.endpoint.binding.value = rig.endpoint.binding.value.copy(windowID = "@2")
            rig.frame("A", 7)
            rig.await { it.threads.singleOrNull()?.providerSessionID == "A" && rig.owner("A")?.endpointBinding?.windowID == "@2" }
            assertNotEquals(before.bindingToken, rig.owner("A")?.bindingToken)
            assertFalse(rig.logs.any { it.first == "agent_lifecycle_refused" && it.second["detail"].orEmpty().contains("bind_liveElsewhere") })
        } finally { rig.close() }
    }

    @Test fun aNewOwnerWithoutATranscriptTakesTheSourceItsPaneNamed() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            val key = rig.endpoint.threadKey("A")
            val before = rig.owner("A")!!
            assertEquals(before.bindingToken, rig.sourceToken(key))
            // An older integration names no transcript; the pane moved, so
            // the frame installs an owner with a new token.
            rig.endpoint.binding.value = rig.endpoint.binding.value.copy(windowID = "@2")
            rig.frame("A", 7, event = "UserPromptSubmit", locatable = false, version = 8)
            rig.await { rig.owner("A")?.bindingToken.let { it != null && it != before.bindingToken } }
            val after = rig.owner("A")!!
            assertEquals(after.bindingToken, rig.sourceToken(key))
            assertEquals(after.endpointKey, rig.sourceEndpoint(key))
        } finally { rig.close() }
    }

    @Test fun ownerRetirementCancelsFirstReadRecovery() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.missingSources.add("A")
            rig.frame("A", 7)
            rig.await { it.ingestionReadStatuses[rig.endpoint.threadKey("A")]?.code == "sourceMissing" }
            rig.frame("B", 7)
            rig.await { it.threads.map { row -> row.providerSessionID } == listOf("B") && rig.owner("A") == null }
            val reads = rig.endpoint.resolves.count { it == "A" }
            delay(800)
            assertEquals(reads, rig.endpoint.resolves.count { it == "A" })
            assertFalse(rig.retryJobs().containsKey(rig.endpoint.threadKey("A")))
        } finally { rig.close() }
    }

    @Test fun sourceMissingOnTheFirstPageRecoversAfterResolveSucceeded() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.missingPages.add("A")
            rig.frame("A", 7)
            rig.await { it.ingestionReadStatuses[rig.endpoint.threadKey("A")]?.code == "sourceMissing" }
            rig.endpoint.missingPages.remove("A")
            rig.await { it.projectedDetails[rig.endpoint.threadKey("A")]?.live?.isNotEmpty() == true &&
                it.ingestionReadStatuses[rig.endpoint.threadKey("A")] == null }
            assertEquals(listOf("A"), rig.endpoint.resolves.toList())
            assertTrue(rig.endpoint.pageReads.count { it == "A" } >= 2)
            assertNull(rig.presenter.state.value.ingestionReadStatuses[rig.endpoint.threadKey("A")])
        } finally { rig.close() }
    }

    @Test fun acceptedEndSchedulesOccupancyAfterTheProcessExits() = runBlocking {
        val rig = Rig()
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            rig.frame("A", 7, event = "SessionEnd")
            withTimeout(8_000) { while (rig.events.none { event ->
                event is SharedAgentRuntimeEvent.Snapshot && event.snapshot.payload.obj("thread")?.bool("conversationEnded") == true
            }) delay(10) }
            rig.endpoint.live("%75", null, "claude")
            rig.await { it.threads.isEmpty() }
            assertNull(rig.owner("A"))
        } finally { rig.close() }
    }

    @Test(timeout = 30_000) fun missingFirstReadExhaustsItsBudgetAndKeepsManualRetryStatus() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.endpoint.missingSources.add("A")
            rig.frame("A", 7)
            rig.await { it.ingestionReadStatuses[rig.endpoint.threadKey("A")]?.code == "sourceMissing" }
            withTimeout(22_000) { while (rig.endpoint.resolves.count { it == "A" } < 6 || rig.retryJobs().isNotEmpty()) delay(20) }
            assertEquals(6, rig.endpoint.resolves.count { it == "A" })
            assertEquals("manual", rig.presenter.state.value.ingestionReadStatuses[rig.endpoint.threadKey("A")]?.recovery)
            // Reopening resumes interrupted owners, never an exhausted ladder.
            rig.onPresenter { it.closeSurface(); it.openSurface(); it.activate() }
            delay(600)
            assertEquals(6, rig.endpoint.resolves.count { it == "A" })
            assertTrue(rig.retryJobs().isEmpty())
            assertEquals("manual", rig.presenter.state.value.ingestionReadStatuses[rig.endpoint.threadKey("A")]?.recovery)
        } finally { rig.close() }
    }

    // A conversation a live pane holds was refused an observation binding, and
    // that ended the whole inventory pass: no later row was listed, and the
    // pass repeated every 10 s for as long as the pane lived.
    @Test fun inventoryListsTheRestPastAThreadALivePaneHolds() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            // Core still holds A's live route, but this endpoint no longer
            // presents it (its pane address went stale, say).
            rig.endpoint.routeCurrent = false
            rig.endpoint.inventory.addAll(listOf("A", "B", "C"))
            rig.startInventory()
            withTimeout(8_000) { while (listOf("B", "C").any { rig.endpoint.threadKey(it) !in rig.sources() }) delay(20) }
            rig.drain()
            assertEquals(1, rig.endpoint.inventoryPasses())
            assertTrue(rig.logs.none { it.second["reason"] == "inventory-failed" })
            assertTrue(rig.logs.any { it.second["reason"] == "live-threads-skipped" && it.second["count"] == "1" })
        } finally { rig.close() }
    }

    // Each pass walks every transcript on the host, and one ran every 10 s
    // even when nothing had changed. Rows admit in one list per page.
    @Test(timeout = 30_000) fun inventoryListsOncePerPageAndRunsAgainOnlyForAgentActivity() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.presenter.successorBindGraceMillis = 300
            rig.endpoint.inventoryPageSize = 100
            repeat(250) { rig.endpoint.inventory.add("S%03d".format(it)) }
            val before = rig.lists()
            rig.startInventory()
            withTimeout(8_000) { while (rig.sources().size < 250) delay(20) }
            rig.drain()
            val lists = rig.lists() - before
            assertTrue("$lists list snapshots for 3 pages", lists <= 3 + 2)
            delay(1_000)
            assertEquals(1, rig.endpoint.inventoryPasses())
            rig.endpoint.inventory.add("T")
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("T", 7)
            withTimeout(5_000) { while (rig.endpoint.inventoryPasses() < 2) delay(20) }
            delay(1_000)
            assertEquals(2, rig.endpoint.inventoryPasses())
            // Every hook of a working agent asked again, so the whole host
            // catalog was walked and resent every interval. A conversation
            // held here asks for nothing, live or stored.
            rig.frame("T", 7, event = "PreToolUse")
            rig.endpoint.live("%76", 8, "claude")
            rig.frame("S007", 8, event = "UserPromptSubmit", pane = "%76")
            rig.await { state -> state.threads.map { it.providerSessionID }.toSet() == setOf("T", "S007") }
            delay(1_000)
            assertEquals(2, rig.endpoint.inventoryPasses())
            // A conversation its pane no longer hosts is history: list it.
            rig.frame("S010", 7)
            withTimeout(8_000) { while (rig.observed("T") != true) delay(20) }
            assertEquals(3, rig.endpoint.inventoryPasses())
            delay(1_000)
            assertEquals(3, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // A hook the presenter refuses (here a provider whose host integration
    // is unproven) repeats with every tool call, and each one asked again.
    @Test(timeout = 30_000) fun aRefusedConversationAsksForOnePass() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 1) delay(20) }
            rig.drain()
            repeat(3) {
                rig.frame("K", 7, event = "PreToolUse", providerOverride = "kimi")
                delay(500)
            }
            assertEquals(3, rig.logs.count { it.second["detail"]?.endsWith("reason=kimi-not-conformant") == true })
            assertEquals(2, rig.endpoint.inventoryPasses())
            // Its first Stop asks once more: by then its transcript exists.
            repeat(2) {
                rig.frame("K", 7, event = "Stop", providerOverride = "kimi")
                delay(500)
            }
            assertEquals(3, rig.endpoint.inventoryPasses())
            // A first turn that ends in failure ends it too.
            for (event in listOf("PreToolUse", "StopFailure", "StopFailure")) {
                rig.frame("L", 7, event = event, providerOverride = "kimi")
                delay(500)
            }
            assertEquals(5, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // Core refuses an observation for an identity no thread can carry. Each
    // pass got the same answer and retried every interval for good.
    @Test(timeout = 30_000) fun aRowCoreCannotHoldEndsThePassLikeAnyOther() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.inventory.addAll(listOf("A", "B\u0007", "C"))
            rig.startInventory()
            withTimeout(8_000) { while (listOf("A", "C").any { rig.observed(it) != true }) delay(20) }
            rig.drain()
            delay(1_000)
            assertEquals(1, rig.endpoint.inventoryPasses())
            assertNull(rig.sources()[rig.endpoint.threadKey("B\u0007")])
            assertTrue(rig.logs.any { it.second["reason"] == "threads-unbound" && it.second["count"] == "1" })
        } finally { rig.close() }
    }

    // The host skips a transcript still being written and says so; the
    // client asked nothing more, so it stayed missing until an agent hooked.
    // One the host can never read while its agent keeps writing ends every
    // pass incomplete: one retry, not one every interval.
    @Test(timeout = 30_000) fun anIncompletePassListsOnceMore() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.inventory.add("S")
            rig.endpoint.incompletePasses = Int.MAX_VALUE
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 2) delay(20) }
            delay(1_000)
            assertEquals(2, rig.endpoint.inventoryPasses())
            assertEquals(1, rig.logs.count { it.first == "agent_native_inventory" && it.second["reason"] == "incomplete" })
        } finally { rig.close() }
    }

    // A pass may already have listed past what a request during it asks
    // about, so one more pass follows it.
    @Test(timeout = 30_000) fun aRequestDuringAPassRunsOneMore() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            val gate = CompletableDeferred<Unit>()
            rig.endpoint.inventoryGate = gate
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 1) delay(20) }
            rig.endpoint.inventory.add("T")
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("T", 7)
            rig.endpoint.inventoryGate = null
            gate.complete(Unit)
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 2) delay(20) }
            delay(1_000)
            assertEquals(2, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    @Test fun interruptedDirtyCatalogueResumesOnReturnAfterAnEarlierCleanPass() = runBlocking {
        val rig = Rig(nativeReads = true)
        val secondPage = CompletableDeferred<Unit>()
        try {
            rig.presenter.nativeInventoryIntervalMillis = 100
            rig.endpoint.inventoryPageSize = 1
            rig.endpoint.inventory.add("A")
            rig.startInventory()
            rig.await { rig.observed("A") == true }
            rig.endpoint.inventory.add("B")
            rig.endpoint.inventoryGates["after_1"] = secondPage
            rig.frame("unlisted", 7)
            rig.await { "after_1" in rig.endpoint.inventoryCursors }
            rig.onPresenter { it.closeSurface() }
            rig.endpoint.inventoryGates.remove("after_1")
            secondPage.complete(Unit)
            rig.onPresenter { it.openSurface() }
            rig.await { rig.observed("B") == true }
            assertEquals(3, rig.endpoint.inventoryPasses())
        } finally { secondPage.complete(Unit); rig.close() }
    }

    @Test(timeout = 30_000) fun aHiddenCatalogueInvalidationListsTheHostOnceOnReturn() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.inventory.add("S")
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.threadKey("S") !in rig.sources()) delay(20) }
            rig.drain()
            delay(500)
            rig.onPresenter { it.closeSurface() }
            rig.endpoint.inventory.add("N")
            rig.frame("unlisted", null)
            rig.onPresenter { it.openSurface(); it.activate() }
            withTimeout(8_000) { while (rig.endpoint.threadKey("N") !in rig.sources()) delay(20) }
            assertEquals(2, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // Two rows for one conversation (one rollout in two directories) failed
    // every pass, which retried every interval for good.
    @Test(timeout = 30_000) fun aConversationListedTwiceEndsThePassLikeAnyOther() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.inventory.addAll(listOf("A", "A#copy", "B"))
            rig.startInventory()
            withTimeout(8_000) { while (listOf("A", "B").any { rig.observed(it) != true }) delay(20) }
            rig.drain()
            delay(1_000)
            assertEquals(1, rig.endpoint.inventoryPasses())
            assertTrue(rig.logs.none { it.second["reason"] == "inventory-failed" })
        } finally { rig.close() }
    }

    @Test fun movedInventoryOnlyConversationResolvesItsNewLocatorBeforeOpening() = runBlocking {
        for (lostPeer in listOf(false, true)) {
            val rig = Rig(nativeReads = true)
            try {
                rig.presenter.nativeInventoryIntervalMillis = 50
                rig.endpoint.inventory.add("A")
                rig.startInventory()
                val a = rig.endpoint.threadKey("A")
                // The host observation and the native thread entry land in
                // separate steps; under a loaded suite the first can lead.
                rig.await { rig.observed("A") == true && rig.nativeThreads(a).isNotEmpty() }
                val oldHandle = rig.nativeThreads(a).first().handle
                rig.onPresenter { it.setOpenDetail(null) }
                if (lostPeer) {
                    rig.onPresenter { rig.endpoint.exitHelpers() }
                    rig.await { rig.nativeHostEntries().isEmpty() }
                }
                val path = "/moved/inventory/A"
                val ref = Base64.getUrlEncoder().withoutPadding().encodeToString(path.encodeToByteArray())
                rig.endpoint.inventoryPaths["A#copy"] = path
                rig.endpoint.handlesByRef[ref] = "handle_A_copy"
                rig.endpoint.inventory.clear()
                rig.endpoint.inventory.addAll(listOf("A#copy", "B"))
                rig.frame("unlisted", 7)
                rig.await { rig.observed("B") == true }
                if (!lostPeer) assertEquals(oldHandle, rig.nativeThreads(a).first().handle)
                assertTrue(rig.endpoint.requests("resolve").none { it.optString("transcriptRef") == ref })
                rig.endpoint.sources[ref] = "different-session"
                rig.onPresenter { it.select(a); it.setOpenDetail(a) }
                rig.await { rig.readsIdle(a) && rig.endpoint.requests("resolve").any { it.optString("transcriptRef") == ref } }
                assertTrue(rig.endpoint.requests("window.read", "handle_A_copy").isEmpty())
                assertTrue(rig.endpoint.requests("window.release", oldHandle).isEmpty())
                val denied = rig.endpoint.requests("resolve").size
                rig.endpoint.sources[ref] = "A"
                rig.onPresenter { it.refreshVisibleTranscript(a) }
                rig.await { rig.readsIdle(a) && it.projectedDetails[a]?.live?.any { row -> row.recordID == "record_handle_A_copy" } == true }
                assertEquals(denied + 1, rig.endpoint.requests("resolve").size)
                assertEquals("handle_A_copy", rig.nativeThreads(a).first().handleFor(ref))
            } finally { rig.close() }
        }
    }

    @Test fun changedInventoryHandleSkipsOnlyItsOwnRow() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 100
            rig.endpoint.inventory.add("A")
            rig.startInventory()
            rig.await { rig.observed("A") == true }
            rig.endpoint.inventory.clear()
            rig.endpoint.inventory.addAll(listOf("A#copy", "B"))
            rig.frame("unlisted", 7)
            rig.await { rig.observed("B") == true }
            assertEquals("handle_A", rig.nativeThreads(rig.endpoint.threadKey("A")).first().handle)
            assertEquals(2, rig.endpoint.inventoryPasses())
            assertTrue(rig.logs.none { it.second["reason"] == "inventory-failed" })
        } finally { rig.close() }
    }

    // The tab asked to list a host was whichever came first, so one whose
    // carrier dropped (its every pass failing) kept a working tab unasked.
    @Test(timeout = 30_000) fun openingTheAgentsScreenAsksATabWhoseLastPassWorked() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            val host = UUID.randomUUID().toString()
            lateinit var failing: Endpoint
            lateinit var working: Endpoint
            do {
                failing = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = host)
                working = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = host)
                val order = java.util.concurrent.ConcurrentHashMap<AgentSessionKey, Unit>().apply {
                    put(failing.key, Unit); put(working.key, Unit) }.keys.toList()
            } while (order.indexOf(failing.key) > order.indexOf(working.key))
            listOf(failing, working).forEach(rig::register)
            failing.inventoryFails = true
            rig.startInventory(failing)
            rig.startInventory(working)
            withTimeout(8_000) { while (working.inventoryPasses() < 1 || failing.inventoryPasses() < 2) delay(20) }
            rig.drain()
            delay(500)
            val before = working.inventoryPasses()
            rig.onPresenter { it.closeSurface() }
            rig.frame("unlisted", null, endpoint = failing)
            rig.onPresenter { it.openSurface(); it.activate() }
            delay(1_000)
            assertEquals(before + 1, working.inventoryPasses())
        } finally { rig.close() }
    }

    // Any one tab's pass lists its whole host; opening the screen ran one per tab.
    @Test(timeout = 30_000) fun openingTheAgentsScreenListsEachHostOnce() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            val other = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = rig.endpoint.binding.value.hostID)
            rig.register(other)
            listOf(rig.endpoint, other).forEach { tab -> tab.inventory.add("S"); rig.startInventory(tab) }
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 1 || other.inventoryPasses() < 1) delay(20) }
            rig.drain()
            delay(500)
            rig.onPresenter { it.closeSurface() }
            listOf(rig.endpoint, other).forEach { rig.frame("unlisted", null, endpoint = it) }
            rig.onPresenter { it.openSurface(); it.activate() }
            withTimeout(8_000) {
                while (listOf(rig.endpoint, other).any { endpoint ->
                    rig.nativeHostEntries().values.none { it.endpoint === endpoint && it.admitted && it.connection?.isClosed == false }
                }) delay(20)
            }
            delay(1_000)
            assertEquals(3, rig.endpoint.inventoryPasses() + other.inventoryPasses())
        } finally { rig.close() }
    }

    // Core replaces a thread's token before its successor binds. One that
    // never bound (a refused or superseded bind) left the conversation
    // unlisted until something else asked for a pass.
    @Test(timeout = 30_000) fun aConversationWhoseSuccessorNeverBindsIsListedAgain() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.presenter.successorBindGraceMillis = 1_500
            rig.endpoint.inventory.add("S")
            rig.startInventory()
            withTimeout(8_000) { while (rig.observed("S") != true) delay(20) }
            rig.drain()
            rig.retireToSuccessor("S")
            assertNull(rig.owner("S"))
            // The successor usually binds at once: it gets the grace first.
            delay(500)
            assertEquals(1, rig.endpoint.inventoryPasses())
            withTimeout(8_000) { while (rig.observed("S") != true) delay(20) }
            assertEquals(2, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    @Test(timeout = 30_000) fun aConversationWhoseSuccessorBindsAsksForNothing() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.presenter.successorBindGraceMillis = 500
            rig.endpoint.inventory.add("S")
            rig.startInventory()
            withTimeout(8_000) { while (rig.observed("S") != true) delay(20) }
            rig.drain()
            val held = rig.retireToSuccessor("S")
            rig.onPresenter { rig.bindOwner("S", held) }
            delay(1_500)
            assertEquals(1, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // A pass lists no conversation another owner holds, and then waits. When
    // that owner left, nothing asked again: a closed tab's history left
    // search, and a killed pane's conversation never became history.
    @Test(timeout = 30_000) fun closingATabListsItsConversationsOnTheOtherTab() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            val others = List(2) { Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true,
                host = rig.endpoint.binding.value.hostID) }
            others.forEach(rig::register)
            repeat(50) { "S%03d".format(it).let { session -> (others + rig.endpoint).forEach { tab -> tab.inventory.add(session) } } }
            rig.startInventory()
            withTimeout(8_000) { while (rig.owners().size < 50) delay(20) }
            for (other in others) {
                rig.startInventory(other)
                withTimeout(8_000) { while (other.inventoryPasses() < 1) delay(20) }
            }
            rig.drain()
            assertTrue(rig.owners().values.all { it.endpointKey == rig.endpoint.key })
            val retired = rig.retirements()
            rig.vanish(rig.endpoint)
            withTimeout(8_000) { while (rig.owners().size < 50 || rig.owners().values.any { it.endpointKey == rig.endpoint.key }) delay(20) }
            rig.drain()
            // One small retirement per replaced token, all absorbed; no list each.
            assertEquals(50, rig.retirements() - retired)
            assertTrue(rig.retiredObservationTokens().isEmpty())
            delay(1_000)
            // Any tab's pass lists the whole host: one other tab lists it.
            assertEquals(3, others.sumOf { it.inventoryPasses() })
            assertEquals(1, rig.owners().values.map { it.endpointKey }.toSet().size)
        } finally { rig.close() }
    }

    // Tabs closing in one update: the first's owners asked the second, which
    // was closing too, and the ask was lost with it.
    @Test(timeout = 30_000) fun closingTwoTabsTogetherListsTheirConversationsOnTheThird() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            // The ask went to whichever same-host tab the map lists first:
            // make that the closing one, which hash order otherwise decides.
            lateinit var closing: Endpoint
            lateinit var staying: Endpoint
            do {
                closing = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = rig.endpoint.binding.value.hostID)
                staying = Endpoint(AgentEndpointTransport.SSH_TMUX, "claude", nativeReads = true, host = rig.endpoint.binding.value.hostID)
                val order = java.util.concurrent.ConcurrentHashMap<AgentSessionKey, Unit>().apply {
                    put(rig.endpoint.key, Unit); put(closing.key, Unit); put(staying.key, Unit) }.keys.toList()
            } while (order.indexOf(closing.key) > order.indexOf(staying.key))
            listOf(closing, staying).forEach(rig::register)
            repeat(20) { "S%03d".format(it).let { session -> listOf(rig.endpoint, closing, staying).forEach { tab -> tab.inventory.add(session) } } }
            rig.startInventory()
            withTimeout(8_000) { while (rig.owners().size < 20) delay(20) }
            for (tab in listOf(closing, staying)) {
                rig.startInventory(tab)
                withTimeout(8_000) { while (tab.inventoryPasses() < 1) delay(20) }
            }
            rig.drain()
            assertTrue(rig.owners().values.all { it.endpointKey == rig.endpoint.key })
            rig.vanish(rig.endpoint, closing)
            withTimeout(8_000) { while (rig.owners().size < 20 || rig.owners().values.any { it.endpointKey != staying.key }) delay(20) }
            assertEquals(2, staying.inventoryPasses())
        } finally { rig.close() }
    }

    @Test(timeout = 30_000) fun aKilledPanesConversationIsListedAsHistory() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            rig.endpoint.inventory.addAll(listOf("A", "B"))
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.threadKey("B") !in rig.sources()) delay(20) }
            rig.drain()
            assertEquals(1, rig.endpoint.inventoryPasses())
            rig.endpoint.occupancy = AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList(), allPaneIDs = emptyList()))
            rig.sweep()
            rig.await { it.threads.isEmpty() }
            withTimeout(8_000) { while (rig.observed("A") != true) delay(20) }
            assertEquals(2, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // An owner that leaves while a pass runs asks for another only if that
    // pass already skipped its thread. A reconnect retires live panes while
    // the new carrier's pass lists, and each one ran a second pass.
    @Test(timeout = 30_000) fun aPaneKilledAfterThePassSkippedItsRowListsItOnceMore() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            rig.endpoint.inventory.addAll(listOf("A", "B"))
            rig.endpoint.inventoryPageSize = 1
            val gate = CompletableDeferred<Unit>()
            rig.endpoint.inventoryGates["after_1"] = gate
            rig.startInventory()
            withTimeout(8_000) { while ("after_1" !in rig.endpoint.inventoryCursors) delay(20) }
            rig.endpoint.occupancy = AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList(), allPaneIDs = emptyList()))
            rig.sweep()
            rig.await { it.threads.isEmpty() }
            gate.complete(Unit)
            withTimeout(8_000) { while (rig.observed("A") != true) delay(20) }
            rig.drain()
            assertEquals(2, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // A pass waits out its interval before listing; requests made meanwhile
    // are answered by it rather than queueing one more.
    @Test(timeout = 30_000) fun requestsBeforeAPassListsAreAnsweredByIt() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 2_000
            rig.endpoint.inventory.add("S")
            rig.startInventory()
            withTimeout(8_000) { while (rig.endpoint.threadKey("S") !in rig.sources()) delay(20) }
            rig.drain()
            rig.onPresenter {
                it.closeSurface()
                rig.endpoint.inventory.add("T")
                rig.frame("T", null, locatable = false)
                it.openSurface()
                it.activate()
            }
            delay(200)
            rig.onPresenter { it.closeSurface(); it.openSurface(); it.activate() }
            rig.drain()
            assertEquals(1, rig.endpoint.inventoryPasses())
            // The same waiting pass must also answer this visible invalidation.
            rig.endpoint.inventory.add("U")
            rig.frame("U", null, locatable = false)
            withTimeout(8_000) { while (rig.endpoint.inventoryPasses() < 2) delay(20) }
            delay(3_000)
            assertEquals(2, rig.endpoint.inventoryPasses())
            assertTrue(listOf("T", "U").all { rig.observed(it) == true })
        } finally { rig.close() }
    }

    @Test(timeout = 30_000) fun aPaneKilledBeforeThePassReachesItsRowAsksForNoOtherPass() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            rig.endpoint.inventory.addAll(listOf("B", "A"))
            rig.endpoint.inventoryPageSize = 1
            val gate = CompletableDeferred<Unit>()
            rig.endpoint.inventoryGates["after_1"] = gate
            rig.startInventory()
            withTimeout(8_000) { while ("after_1" !in rig.endpoint.inventoryCursors) delay(20) }
            rig.endpoint.occupancy = AgentEndpointResult.Success(AgentOccupancySnapshot(emptyList(), allPaneIDs = emptyList()))
            rig.sweep()
            rig.await { it.threads.isEmpty() }
            gate.complete(Unit)
            withTimeout(8_000) { while (rig.observed("A") != true) delay(20) }
            rig.drain()
            delay(1_000)
            assertEquals(1, rig.endpoint.inventoryPasses())
        } finally { rig.close() }
    }

    // A reconnect tears the old carrier's owners down. One unbind per catalog
    // observation made Core publish a thread and a list snapshot for each
    // stored conversation, and the live pane's proof queued behind them all.
    @Test(timeout = 30_000) fun teardownRetiresCatalogObservationsWithoutAListEach() = runBlocking {
        val rig = Rig(nativeReads = true)
        try {
            rig.presenter.nativeInventoryIntervalMillis = 300
            rig.endpoint.live("%75", 7, "claude")
            rig.frame("A", 7)
            rig.await { it.threads.size == 1 }
            repeat(300) { rig.endpoint.inventory.add("S%03d".format(it)) }
            rig.startInventory()
            withTimeout(8_000) { while (rig.sources().size < 301) delay(20) }
            rig.drain()
            val lists = rig.lists()
            val threads = rig.threadSnapshots()
            rig.teardown()
            rig.await { it.threads.isEmpty() }
            rig.drain()
            assertTrue("${rig.lists() - lists} lists", rig.lists() - lists <= 4)
            assertTrue("${rig.threadSnapshots() - threads} thread snapshots", rig.threadSnapshots() - threads <= 2)
            assertNull(rig.owner("A"))
            // The same endpoint lists them again, and Core hands back the
            // tokens it still holds: their later retirement is a real one.
            withTimeout(8_000) { while (rig.sources().size < 300) delay(20) }
            rig.drain()
            assertEquals(2, rig.endpoint.inventoryPasses())
            assertTrue(rig.retiredObservationTokens().isEmpty())
            assertTrue(rig.presenter.state.value.projectedDetails.size <= 1)
            assertTrue(rig.logs.none { it.second["reason"] == "inventory-failed" })
        } finally { rig.close() }
    }

    /** Real JNI posts back asynchronously. Run only posted work until the stated event;
     * the test alone advances relay heartbeats, debounce and deadlines. */
    @OptIn(InternalCoroutinesApi::class, ExperimentalCoroutinesApi::class)
    private class RelayClock(
        val scheduler: TestCoroutineScheduler = TestCoroutineScheduler(),
        private val delegate: TestDispatcher = StandardTestDispatcher(scheduler),
    ) : CoroutineDispatcher(), Delay by delegate {
        private val posted = Channel<Unit>(Channel.CONFLATED)
        val now get() = scheduler.currentTime
        override fun dispatch(context: CoroutineContext, block: Runnable) {
            delegate.dispatch(context, block)
            posted.trySend(Unit)
        }
        suspend fun until(done: () -> Boolean) = withTimeout(8_000) {
            while (true) {
                scheduler.runCurrent()
                if (done()) return@withTimeout
                posted.receive()
            }
        }
        suspend fun <T> call(block: suspend () -> T): T = coroutineScope {
            val task = async(this@RelayClock) { block() }
            until { task.isCompleted }
            task.await()
        }
        fun advance(millis: Long) { scheduler.advanceTimeBy(millis); scheduler.runCurrent() }
    }

    private suspend fun openThread(rig: Rig, clock: RelayClock, session: String, pid: Int): String {
        val key = rig.endpoint.threadKey(session)
        val pane = "%${pid + 68}"
        clock.call {
            rig.endpoint.live(pane, pid, rig.endpoint.provider)
            rig.frame(session, pid, pane = pane)
            rig.presenter.select(key)
            rig.presenter.setOpenDetail(key)
        }
        clock.until { rig.readsIdle(key) && rig.nativeThreads(key).any { it.window != null } }
        clock.advance(100)
        clock.until { rig.nativeThreads(key).any { it.fast == true } }
        return key
    }

    private class Rig(transport: AgentEndpointTransport = AgentEndpointTransport.SSH_TMUX,
        provider: String = "claude", nativeReads: Boolean = false, mounted: Boolean = true, clock: RelayClock? = null, appObservers: Boolean = false) {
        private val executor = if (clock == null) Executors.newSingleThreadExecutor().asCoroutineDispatcher() else null
        private val dispatcher: CoroutineDispatcher = clock ?: checkNotNull(executor)
        private val scope = CoroutineScope(SupervisorJob() + dispatcher)
        private val registry = LiveAgentSessionRegistry()
        private val coordinator = AndroidAgentSessionCoordinator(registry)
        val integration = AgentSessionIntegrationCoordinator(coordinator.directory, scope, coordinator,
            monotonicNanos = { clock?.scheduler?.currentTime?.times(1_000_000L) ?: System.nanoTime() })
        val endpoint = Endpoint(transport, provider, nativeReads)
        private val registrations = mutableMapOf<AgentSessionKey, AgentSessionRegistration>(endpoint.key to registry.register(endpoint))
        private val others = mutableListOf<Endpoint>()
        fun register(other: Endpoint) { registrations[other.key] = registry.register(other); others.add(other) }
        fun replaceEndpoint(next: Endpoint) { registrations.remove(next.key)?.close(); register(next) }
        val logs = CopyOnWriteArrayList<Pair<String, Map<String, String>>>()
        fun promptDiagnostics(result: String) = logs.filter { it.first == "v2-prompts" && it.second["result"] == result }.map { it.second }
        val events = CopyOnWriteArrayList<SharedAgentRuntimeEvent>()
        var diagnosticHook: ((String, Map<String, String>) -> Unit)? = null
        val presenter = AgentCenterPresenter(coordinator, metadata(), unusedPreferences(), scope, integration,
            diagnostics = { event, fields -> logs.add(event to fields); diagnosticHook?.invoke(event, fields) })
        private val runtime = coordinator.runtime()
        @Volatile var holdEvictions = false
        val heldEvictions = CopyOnWriteArrayList<SharedAgentRuntimeEvent.Snapshot>()
        @Volatile var holdRetirements = false
        val heldRetirements = CopyOnWriteArrayList<SharedAgentRuntimeEvent.RoutesRetired>()
        init {
            if (clock != null) presenter.monotonicNanos = { clock.scheduler.currentTime * 1_000_000 }
            if (mounted) presenter.openSurface()
            if (!appObservers) {
                field("runtime").set(presenter, runtime)
                field("enabled").setBoolean(presenter, true)
            }
            if (!appObservers) scope.launch { runtime.events.collect { event ->
                events.add(event)
                if (holdEvictions && event is SharedAgentRuntimeEvent.Snapshot && event.snapshot.payload.string("code") == "cacheEvicted") heldEvictions.add(event)
                else if (holdRetirements && event is SharedAgentRuntimeEvent.RoutesRetired) heldRetirements.add(event)
                else presenter.consume(event)
            } }
        }
        suspend fun frame(session: String, pid: Int?, event: String = "SessionStart", pane: String? = this.endpoint.binding.value.paneID,
            child: String? = null, endpoint: Endpoint = this.endpoint, providerOverride: String? = null,
            locatable: Boolean = true, timestampNs: Long = System.nanoTime(), version: Int = 9,
            source: String = "/fixture/$session", throughFeed: Boolean = false) = withContext(dispatcher) {
            val transcriptRef = Base64.getUrlEncoder().withoutPadding().encodeToString(source.encodeToByteArray())
            endpoint.sources[transcriptRef] = session
            val frame = AgentLifecycleFrame(endpoint.binding.value.copy(paneID = pane), JSONObject()
                .put("version", version).put("provider", providerOverride ?: endpoint.provider).put("event", event)
                .put("state", when (event) {
                    "PermissionRequest" -> "waitingForInput"
                    "SessionEnd", "WrapperExit", "StopFailure" -> "unavailable"
                    "UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop" -> "working"
                    else -> "idle"
                })
                .put("timestampNs", "$timestampNs").put("sessionId", session).putOpt("agentPid", pid).putOpt("agentId", child)
                .put("transcriptRef", if (locatable) transcriptRef else "")
                .toString().encodeToByteArray())
            if (throughFeed) endpoint.lifecycleFrames.emit(frame) else presenter.consumeLifecycle(endpoint, frame)
            Unit
        }
        suspend fun onPresenter(action: suspend (AgentCenterPresenter) -> Unit) = withContext(dispatcher) { action(presenter) }
        suspend fun publishList(candidates: List<SharedAgentValue>) = withContext(dispatcher) {
            presenter.consume(SharedAgentRuntimeEvent.Snapshot(SharedAgentSnapshot(1, SharedAgentSnapshotKind.List,
                SharedAgentValue.ObjectValue(mapOf("list" to SharedAgentValue.ObjectValue(mapOf(
                    "threads" to SharedAgentValue.ArrayValue(emptyList()),
                    "candidates" to SharedAgentValue.ArrayValue(candidates),
                )))))))
        }
        suspend fun startInventory(endpoint: Endpoint = this.endpoint) = withContext(dispatcher) {
            AgentCenterPresenter::class.java.getDeclaredMethod("startNativeInventory", AgentSessionEndpoint::class.java)
                .also { it.isAccessible = true }.invoke(presenter, endpoint)
            Unit
        }
        /** The session observer's teardown of endpoints whose keys left the directory in one update. */
        suspend fun vanish(vararg endpoints: Endpoint) = withContext(dispatcher) {
            endpoints.forEach { registrations.remove(it.key)?.close() }
            AgentCenterPresenter::class.java.getDeclaredMethod("retireEndpoints", List::class.java)
                .also { it.isAccessible = true }.invoke(presenter, endpoints.map { it.key })
            Unit
        }
        /** Core replaced the session's token for the same thread; returns the retired owner. */
        suspend fun retireToSuccessor(session: String): AgentCenterPresenter.ThreadOwner = withContext(dispatcher) {
            val held = owner(session)!!
            AgentCenterPresenter::class.java.getDeclaredMethod("retireThreadOwner", String::class.java,
                AgentCenterPresenter.ThreadOwner::class.java, String::class.java)
                .also { it.isAccessible = true }.invoke(presenter, endpoint.threadKey(session), held, endpoint.threadKey(session))
            held
        }
        @Suppress("UNCHECKED_CAST") fun bindOwner(session: String, owner: AgentCenterPresenter.ThreadOwner) {
            (field("threadOwners").get(presenter) as MutableMap<String, AgentCenterPresenter.ThreadOwner>)[endpoint.threadKey(session)] = owner
        }
        fun retirements() = events.count { it is SharedAgentRuntimeEvent.RoutesRetired }
        @Suppress("UNCHECKED_CAST") fun retiredObservationTokens() = field("retiredObservationTokens").get(presenter) as Set<String>
        fun observed(session: String) = sources()[endpoint.threadKey(session)]?.let { source ->
            source.javaClass.getDeclaredField("hostObservation").also { it.isAccessible = true }.getBoolean(source) }
        fun lists() = events.count { it is SharedAgentRuntimeEvent.Snapshot && it.snapshot.kind == SharedAgentSnapshotKind.List }
        fun threadSnapshots() = events.count { it is SharedAgentRuntimeEvent.Snapshot && it.snapshot.kind == SharedAgentSnapshotKind.Thread }
        suspend fun teardown() = withContext(dispatcher) {
            AgentCenterPresenter::class.java.getDeclaredMethod("teardownEndpointOwners", AgentSessionKey::class.java)
                .also { it.isAccessible = true }.invoke(presenter, endpoint.key)
            Unit
        }
        suspend fun sweep() = withContext(dispatcher) { presenter.reconcileEndpointOccupancy(endpoint) }
        suspend fun observeEndpoint(endpoint: Endpoint = this.endpoint) = withContext(dispatcher) {
            scope.launch { presenter.observeEndpointEvents(endpoint) }
            endpoint.tmuxPaneRemovals.subscriptionCount.first { it > 0 }
        }
        suspend fun removalBurst() = withContext(dispatcher) {
            repeat(20) { endpoint.tmuxPaneRemovals.emit(Unit); yield() }
        }
        @Suppress("UNCHECKED_CAST") fun sweepJobs() = field("occupancySweepJobs").get(presenter) as Map<AgentSessionKey, Job>
        /** The thread's state on each open Agent Host connection. */
        fun nativeThreads(threadKey: String) = (field("ingestionHosts").get(presenter) as Map<*, *>).values
            .mapNotNull { (it as AgentCenterPresenter.NativeHost).threads[threadKey] }
        suspend fun drain() {
            withContext(dispatcher) { runtime.sendCanonical(JSONObject().put("v", 1).put("kind", "filter")
                .put("grouping", "host").toString().encodeToByteArray()) }
            delay(100)
        }
        // Predicates also read presenter fields (a hold, a job) that change
        // without a state emission, so the state is offered again on a tick.
        suspend fun await(predicate: (AgentCenterUiState) -> Boolean): AgentCenterUiState =
            withTimeoutOrNull(8_000) {
                kotlinx.coroutines.flow.merge(presenter.state,
                    kotlinx.coroutines.flow.flow { while (true) { delay(20); emit(presenter.state.value) } }).first(predicate)
            }
                ?: throw AssertionError("timed out; state=${presenter.state.value.threads.map { it.providerSessionID }} " +
                    "live=${presenter.state.value.projectedDetails.mapValues { (_, detail) -> detail.live.map { it.recordID } }} " +
                    "holds=${holdSummary()} loading=${presenter.state.value.loadingTranscriptThreads} pages=${endpoint.pageOperations} " +
                    "statuses=${presenter.state.value.ingestionReadStatuses} resolves=${endpoint.resolves} logs=${logs.takeLast(30)}")
        /** What each held thread waits on, for a timeout's message. */
        fun holdSummary(): String = synchronized(field("presentationHoldLock").get(presenter)) {
            holds().entries.joinToString { (key, hold) ->
                fun read(name: String) = hold.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(hold)
                val replacement = read("replacement") as AgentTranscriptReplacement?
                "${key.takeLast(8)}:suspended=${read("suspended")} step=${replacement?.step} pages=${replacement?.pages} " +
                    "deadline=${hasHoldDeadline(key)} held=${(field("heldDetails").get(presenter) as Map<*, *>)[key]?.let { (it as AgentThreadDetail).live.map { row -> row.recordID } }}"
            }
        }
        fun threads(details: Map<String, AgentThreadDetail>, owners: Map<String, AgentCenterPresenter.ThreadOwner>, enabled: Boolean = true) =
            derivePaneAgentThreads(enabled, details, owners, coordinator.directory)
        fun providers(
            details: Map<String, AgentThreadDetail>,
            owners: Map<String, AgentCenterPresenter.ThreadOwner>,
            enabled: Boolean = true,
        ) = derivePaneAgentProviders(enabled, details, owners, coordinator.directory)
        fun owner(session: String): AgentCenterPresenter.ThreadOwner? = owners()[endpoint.threadKey(session)]
        fun catalogueClean(endpoint: Endpoint): Boolean {
            val pass = (field("nativeInventoryRequests").get(presenter) as Map<*, *>)[endpoint.key] ?: return false
            fun value(name: String) = pass.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(pass)
            return value("worked") == true && value("running") == null && value("completedRevision") == (value("requested") as StateFlow<*>).value
        }
        fun restoringWatch() = field("restoringWatch").get(presenter) as? Job
        fun awaitingRetirement(token: String) = (field("occupancyRetirements").get(presenter) as Map<*, *>).containsKey(token)
        fun warmHost(): Any? {
            val pass = (field("warmPasses").get(presenter) as Map<*, *>).values.single()!!
            return pass.javaClass.getDeclaredField("host").also { it.isAccessible = true }.get(pass)
        }
        @Suppress("UNCHECKED_CAST") fun owners() = field("threadOwners").get(presenter) as Map<String, AgentCenterPresenter.ThreadOwner>
        @Suppress("UNCHECKED_CAST") fun sources() = field("projectionSources").get(presenter) as Map<String, *>
        @Suppress("UNCHECKED_CAST") fun readerPlaces() = field("readerPlaces").get(presenter) as Map<String, AgentSearchResultRow>
        private fun sourceField(key: String, name: String): Any? = sources()[key]?.let { source ->
            source.javaClass.getDeclaredField(name).also { it.isAccessible = true }.get(source)
        }
        fun sourceToken(key: String) = sourceField(key, "bindingToken") as String?
        fun sourceEndpoint(key: String) = sourceField(key, "endpointKey") as AgentSessionKey?
        @Suppress("UNCHECKED_CAST") fun retryJobs() = field("firstProjectionRetryJobs").get(presenter) as Map<String, Job>
        fun forgetProofMemo() {
            val memo = coordinator.javaClass.getDeclaredField("issuedRoutes").also { it.isAccessible = true }.get(coordinator)
            memo.javaClass.getDeclaredMethod("clear").also { it.isAccessible = true }.invoke(memo)
        }
        suspend fun releaseRetirements() = withContext(dispatcher) {
            holdRetirements = false
            heldRetirements.toList().forEach { presenter.consume(it) }; heldRetirements.clear()
        }
        suspend fun close() {
            withContext(NonCancellable + dispatcher) { presenter.close(); integration.close(); coordinator.close() }
            registrations.values.forEach { it.close() }; endpoint.close(); others.forEach { it.close() }; scope.cancel(); executor?.close()
        }
        @Suppress("UNCHECKED_CAST") fun holds() = field("presentationHolds").get(presenter) as MutableMap<String, Any>
        @Suppress("UNCHECKED_CAST") fun pendingNavigation(name: String) = field(name).get(presenter) as Set<String>
        fun holdToken(key: String): Any? = synchronized(field("presentationHoldLock").get(presenter)) {
            holds()[key]?.let { hold -> hold.javaClass.getDeclaredField("token").also { it.isAccessible = true }.get(hold) }
        }
        fun installHold(key: String, token: Any, replacement: Boolean) {
            val type = AgentCenterPresenter::class.java.declaredClasses.single { it.simpleName == "PresentationHold" }
            val ctor = type.declaredConstructors.single().also { it.isAccessible = true }
            @Suppress("UNCHECKED_CAST")
            val positions = (field("presentedTranscriptPositions").get(presenter) as Map<String, AgentTranscriptPositions>)[key]
                ?: error("presented positions missing")
            holds()[key] = ctor.newInstance(token,
                if (replacement) AgentTranscriptReplacement(checkNotNull(positions.source), 0uL, 100uL, 4) else null,
                positions)
            stageHeldDetail(key)
        }
        fun stageHeldDetail(key: String, body: String = "staged replacement") {
            val shown = checkNotNull(presenter.state.value.projectedDetails[key])
            @Suppress("UNCHECKED_CAST")
            val staged = field("heldDetails").get(presenter) as MutableMap<String, AgentThreadDetail>
            staged[key] = shown.copy(live = shown.live.map { it.copy(body = body) })
        }
        fun holdPages(key: String): Int? = synchronized(field("presentationHoldLock").get(presenter)) {
            holds()[key]?.let { hold ->
                (hold.javaClass.getDeclaredField("replacement").also { it.isAccessible = true }.get(hold) as AgentTranscriptReplacement?)?.pages
            }
        }
        fun holdSuspended(key: String): Boolean = synchronized(field("presentationHoldLock").get(presenter)) {
            holds()[key]?.let { hold -> hold.javaClass.getDeclaredField("suspended").also { it.isAccessible = true }.getBoolean(hold) } == true
        }
        fun presentedPositions(key: String): AgentTranscriptPositions? = synchronized(field("presentationHoldLock").get(presenter)) {
            (field("presentedTranscriptPositions").get(presenter) as Map<*, *>)[key] as? AgentTranscriptPositions
        }
        fun holdDeadline(key: String): Any? = (field("presentationHoldDeadlines").get(presenter) as Map<*, *>)[key]
        fun holdDeadlineDue(key: String): Long? = (field("presentationHoldDeadlineDueTimes").get(presenter) as Map<*, *>)[key] as? Long
        fun hasHoldDeadline(key: String): Boolean = (field("presentationHoldDeadlines").get(presenter) as Map<*, *>).containsKey(key)
        fun heldStatus(key: String): String? = synchronized(field("presentationHoldLock").get(presenter)) {
            (field("heldDetails").get(presenter) as Map<*, *>)[key]?.let { (it as AgentThreadDetail).row.status }
        }
        fun beginReplacementHold(key: String) {
            AgentCenterPresenter::class.java.getDeclaredMethod("beginReplacementHold", String::class.java,
                AgentIngestionConnection::class.java, java.lang.Boolean.TYPE).also { it.isAccessible = true }
                .invoke(presenter, key, null, false)
        }
        fun pendingSend(key: String): Any? = (field("pendingActions").get(presenter) as Map<*, *>)[key]
        @Suppress("UNCHECKED_CAST") fun setPendingSend(key: String, pending: Boolean) {
            val actions = field("pendingActions").get(presenter) as MutableMap<String, Any>
            if (!pending) { actions.remove(key); return }
            val owner = checkNotNull(owners()[key])
            val type = AgentCenterPresenter::class.java.declaredClasses.first { it.simpleName == "PendingAction" }
            // Completion carries ChangesetReviewDelivery and beforeWrite a review's
            // identity hook; nulls keep the erased 17-argument constructor.
            val ctor = type.declaredConstructors.first { it.parameterTypes.size == 17 }.also { it.isAccessible = true }
            actions[key] = ctor.newInstance(key, "send", "pending", JSONObject(owner.coreBindingJSON), owner.bindingToken,
                null, null, null, null, null, System.nanoTime(), false, 0L, null, null, null, null)
        }
        fun installOptionalPrefetch(key: String) {
            @Suppress("UNCHECKED_CAST")
            val jobs = field("initialPrefetchJobs").get(presenter) as MutableMap<String, Job>
            jobs[key] = Job()
        }
        fun endHold(key: String, token: Any, shows: Boolean) {
            AgentCenterPresenter::class.java.getDeclaredMethod("endReplacementHold", String::class.java,
                Any::class.java, java.lang.Boolean.TYPE).also { it.isAccessible = true }.invoke(presenter, key, token, shows)
        }
        fun closeNativeHosts() {
            AgentCenterPresenter::class.java.getDeclaredMethod("closeIngestionHosts").also { it.isAccessible = true }.invoke(presenter)
        }
        fun protectInterrupted(key: String) {
            AgentCenterPresenter::class.java.getDeclaredMethod("protectInterruptedReplacement", String::class.java, Any::class.java, java.lang.Boolean.TYPE)
                .also { it.isAccessible = true }.invoke(presenter, key, checkNotNull(holdToken(key)), false)
        }
        fun cancelPrefetch(key: String) {
            AgentCenterPresenter::class.java.getDeclaredMethod("cancelInitialPrefetch", String::class.java)
                .also { it.isAccessible = true }.invoke(presenter, key)
        }
        fun cancelProjection(key: String) {
            (field("projectionJobs").get(presenter) as Map<*, *>)[key].let { (it as? Job)?.cancel() }
        }
        fun projectionIdle(key: String) = !(field("projectionJobs").get(presenter) as Map<*, *>).containsKey(key)
        fun readsIdle(key: String) = projectionIdle(key) && !(field("initialPrefetchJobs").get(presenter) as Map<*, *>).containsKey(key)
        suspend fun selectedDetailWithoutPage(): String {
            val key = endpoint.threadKey("A")
            endpoint.prompts = true
            endpoint.nativeOpenFails = true
            endpoint.live("%75", 7, "claude")
            frame("A", 7)
            onPresenter { it.select(key); it.setOpenDetail(key) }
            await { it.detail?.row?.key == key && readsIdle(key) }
            endpoint.nativeOpenFails = false
            return key
        }
        suspend fun loadedFollower(): String {
            endpoint.pagedHistory = true
            endpoint.live("%75", 7, "claude")
            frame("A", 7)
            val key = endpoint.threadKey("A")
            onPresenter { it.select(key); it.setOpenDetail(key) }
            await { it.projectedDetails[key]?.live?.size == 3 }
            withTimeout(8_000) { while (!withContext(dispatcher) { readsIdle(key) }) delay(10) }
            onPresenter { it.viewportCoverage(key, "record_handle_A_8", "record_handle_A_10") }
            return key
        }
        suspend fun stageFollowerRestart(key: String): CompletableDeferred<Unit> {
            val bootstrapEntered = CompletableDeferred<JSONObject>()
            val bootstrapRelease = CompletableDeferred<Unit>()
            val historyEntered = CompletableDeferred<JSONObject>()
            val historyRelease = CompletableDeferred<Unit>()
            endpoint.pageGate = bootstrapEntered to bootstrapRelease
            try {
                onPresenter { endpoint.resync("A") }
                withTimeout(8_000) { bootstrapEntered.await() }
                endpoint.pageGate = historyEntered to historyRelease
                bootstrapRelease.complete(Unit)
                withTimeout(8_000) { historyEntered.await() }
                check(holdToken(key) != null)
                return historyRelease
            } finally { bootstrapRelease.complete(Unit) }
        }
        suspend fun evictCore() = withContext(dispatcher) {
            runtime.sendCanonical(JSONObject().put("v", 1).put("kind", "memoryWarning").toString().encodeToByteArray())
        }
        suspend fun releaseEvictions() = withContext(dispatcher) {
            holdEvictions = false
            heldEvictions.toList().forEach { presenter.consume(it) }
            heldEvictions.clear()
        }
        @Suppress("UNCHECKED_CAST") fun nativeHostEntries(): Map<Any, AgentCenterPresenter.NativeHost> =
            (field("ingestionHosts").get(presenter) as Map<Any, AgentCenterPresenter.NativeHost>).toMap()
        @Suppress("UNCHECKED_CAST") fun discardHostEntries(entries: Map<Any, AgentCenterPresenter.NativeHost>) {
            (field("ingestionHosts").get(presenter) as MutableMap<Any, AgentCenterPresenter.NativeHost>).putAll(entries)
            val method = AgentCenterPresenter::class.java.getDeclaredMethod("discardNativeHost", AgentCenterPresenter.NativeHost::class.java)
                .also { it.isAccessible = true }
            entries.values.distinct().forEach { method.invoke(presenter, it) }
        }
        @Suppress("UNCHECKED_CAST") fun installFirstRetryOwner(key: String, job: Job) {
            (field("firstProjectionRetryJobs").get(presenter) as MutableMap<String, Job>)[key] = job
        }
        @Suppress("UNCHECKED_CAST") fun suspendHoldWithoutDeadline(key: String) {
            synchronized(field("presentationHoldLock").get(presenter)) {
                val hold = checkNotNull(holds()[key])
                hold.javaClass.getDeclaredField("suspended").also { it.isAccessible = true }.setBoolean(hold, true)
                hold.javaClass.getDeclaredField("suspendedForInvisibility").also { it.isAccessible = true }.setBoolean(hold, true)
                @Suppress("UNCHECKED_CAST")
                val deadlines = field("presentationHoldDeadlines").get(presenter) as MutableMap<String, Job>
                deadlines.remove(key)?.cancel()
                (field("presentationHoldDeadlineDueTimes").get(presenter) as MutableMap<String, Long>).remove(key)
            }
        }
        private fun field(name: String) = AgentCenterPresenter::class.java.getDeclaredField(name).also { it.isAccessible = true }
    }

    private class Endpoint(transport: AgentEndpointTransport, val provider: String, private val nativeReads: Boolean = false,
        host: String = UUID.randomUUID().toString(), override val key: AgentSessionKey = AgentSessionKey(UUID.randomUUID().toString(), 1)) : AgentSessionEndpoint {
        private val tmux = transport.name.endsWith("TMUX")
        override val binding = MutableStateFlow(AgentEndpointBinding(key, host, transport,
            tmuxSession = if (tmux) "fixture" else null, windowID = if (tmux) "@1" else null, paneID = if (tmux) "%75" else null))
        override val ingestionBinding get() = binding.value.copy(windowID = null, paneID = null)
        override fun isCurrentIngestion(candidate: AgentEndpointBinding) = candidate.sameRouteAs(ingestionBinding)
        @Volatile var nativeOpenFails = false
        var warmCapability = false
        var piCapability = false
        var timingCapability = false
        var integrationCurrent = false
        var discoveryScopes = 0
        var discoveryCommands = 0
        var inspections = 0
        var inputAttempts = 0
        var proofs = 0
        var actionInspection: (suspend (AgentEndpointBinding) -> AgentEndpointResult<AgentTerminalObservation>)? = null
        val openRequests = CopyOnWriteArrayList<AgentExecRequest>()
        var nextWindowCapacity = false
        var persistentAckError: String? = null
        val busyDrains = ConcurrentHashMap<String, Int>()
        val busyBootstraps = ConcurrentHashMap.newKeySet<String>()
        val appendedHeads = ConcurrentHashMap.newKeySet<String>()
        val handlesByRef = ConcurrentHashMap<String, String>()
        @Volatile var routeCurrent = true
        override fun isCurrentRoute(candidate: AgentEndpointBinding) = routeCurrent && candidate.copy(windowID = null, paneID = null).sameRouteAs(ingestionBinding)
        override val capabilities = MutableStateFlow(AgentEndpointCapabilities(lifecycleFeed = true, remoteData = true,
            freshTerminalObservation = true, verifiedInput = true, semanticKeys = true))
        override val lifecycleFrames = MutableSharedFlow<AgentLifecycleFrame>()
        override val tmuxPaneRemovals = MutableSharedFlow<Unit>()
        @Volatile var occupancyReads = 0
        private val processes = java.util.concurrent.ConcurrentHashMap<String, List<AgentOccupancyProcess>>()
        @Volatile var occupancy: AgentEndpointResult<AgentOccupancySnapshot>? = null
        @Volatile var occupancyGate: Pair<CompletableDeferred<Unit>, CompletableDeferred<Unit>>? = null
        val sources = java.util.concurrent.ConcurrentHashMap<String, String>()
        val missingSources = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        val resolveFailureCodes = java.util.concurrent.ConcurrentHashMap<String, String>()
        val missingPages = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        val resolves = CopyOnWriteArrayList<String>()
        val pageReads = CopyOnWriteArrayList<String>()
        /** The operation of each read [pageReads] counts. */
        val pageOperations = CopyOnWriteArrayList<String>()
        /** Each `window.read` seek, as sent. */
        val seekRequests = CopyOnWriteArrayList<JSONObject>()
        /** Whether a host started from now on reads around a match (`window.seek.v1`). */
        @Volatile var windowSeek = true
        @Volatile var prompts = false
        /** A prompt sent since, from another device: the newest a scan finds. */
        @Volatile var newerPrompt = false
        @Volatile var expireNextPromptCursor = false
        @Volatile var failNextPromptContinuation: String? = null
        val promptErrors = java.util.concurrent.ConcurrentLinkedQueue<String>()
        val sentRequests = CopyOnWriteArrayList<JSONObject>()
        fun requests(kind: String, handle: String? = null) = sentRequests.filter {
            it.optString("kind") == kind && (handle == null || it.optString("thread") == handle)
        }
        // Hold a single terminal reply while the duplex writer stays available
        // to every sibling. Holding send() would serialize the traffic under test.
        val replyGates = ConcurrentHashMap<Pair<String, String>, CompletableDeferred<Unit>>()
        /** The thread handle of each `unsubscribe`. */
        val unsubscribes = CopyOnWriteArrayList<String>()
        @Volatile var unsubscribeGate: Pair<CompletableDeferred<JSONObject>, CompletableDeferred<Unit>>? = null
        /** A seek the host refuses with this status-less code. */
        @Volatile var seekRefusal: String? = null
        /** Holds each seek's reply until completed. */
        @Volatile var seekGate: CompletableDeferred<Unit>? = null
        @Volatile var retainGatedReplyOnCancel = false
        @Volatile var pagedHistory = false
        @Volatile var windowSourcePrefix = "jsonl:"
        @Volatile var nextPageManualFailure = false
        @Volatile var pageGate: Pair<CompletableDeferred<JSONObject>, CompletableDeferred<Unit>>? = null
        @Volatile var pageAckGate: Pair<CompletableDeferred<JSONObject>, CompletableDeferred<Unit>>? = null
        /** Each `window.ack`, as sent; a gate holds each seek's ack reply until completed. */
        val windowAcks = CopyOnWriteArrayList<JSONObject>()
        @Volatile var ackGate: CompletableDeferred<Unit>? = null
        fun seekAcked(count: Int) = seekRequests.size >= count &&
            windowAcks.any { it.optString("transaction") == seekRequests[count - 1].getString("id") }
        /** Each `window.cancel`'s transaction. */
        val windowCancels = CopyOnWriteArrayList<String>()
        val inventory = CopyOnWriteArrayList<String>()
        val inventoryPaths = ConcurrentHashMap<String, String>()
        @Volatile var inventoryPageSize = 500
        /** Holds each inventory reply until completed. */
        @Volatile var inventoryGate: CompletableDeferred<Unit>? = null
        /** Holds the reply to the page at that cursor until completed. */
        val inventoryGates = ConcurrentHashMap<String, CompletableDeferred<Unit>>()
        /** Passes whose last page reports a source skipped mid-write. */
        @Volatile var incompletePasses = 0
        /** Every inventory request fails, as on a dropped carrier. */
        @Volatile var inventoryFails = false
        /** Each inventory request's cursor; a pass starts without one. */
        val inventoryCursors = CopyOnWriteArrayList<String>()
        fun inventoryPasses() = inventoryCursors.count { it.isEmpty() }
        private val streams = CopyOnWriteArrayList<HostStream>()
        fun nativeOpens(): Int = streams.size
        fun live(pane: String?, pid: Int?, provider: String) { processes[pane ?: "raw"] = pid?.let {
            listOf(AgentOccupancyProcess(it, AgentProofProvider.fromWire(provider)!!)) } ?: emptyList() }
        fun threadKey(session: String) = canonicalAgentThreadKey(binding.value.hostID, provider, session)
        override suspend fun observeOccupancy(bindings: List<AgentEndpointBinding>): AgentEndpointResult<AgentOccupancySnapshot> {
            occupancyReads++
            val observed = occupancy ?: AgentEndpointResult.Success(AgentOccupancySnapshot(bindings.map { route ->
                AgentOccupancyPane(route.paneID, true, true, processes[route.paneID ?: "raw"].orEmpty())
            }, processes.keys.toList().takeIf { tmux }))
            occupancyGate?.let { (entered, release) ->
                occupancyGate = null; entered.complete(Unit); release.await()
            }
            return observed
        }
        override suspend fun proveProcess(binding: AgentEndpointBinding, claimedPID: Int, provider: AgentProofProvider, requireForeground: Boolean): AgentEndpointResult<AgentProcessProof> {
            proofs++
            return if (processes[binding.paneID ?: "raw"].orEmpty().any { it.pid == claimedPID && it.provider == provider })
                AgentEndpointResult.Success(AgentProcessProof(setOf(claimedPID), provider, "fixture-$claimedPID"))
            else AgentEndpointResult.Failed("proof_exit_1")
        }
        override suspend fun execute(binding: AgentEndpointBinding, request: AgentExecRequest): AgentEndpointResult<AgentRemoteExecStream> {
            openRequests.add(request)
            return if (nativeReads && !nativeOpenFails) AgentEndpointResult.Success(HostStream().also(streams::add)) else unavailable()
        }
        fun resync(session: String) { streams.forEach { it.resync("handle_$session") } }
        private inner class HostStream : AgentRemoteExecStream {
            private val subscriptions = mutableSetOf<String>()
            private val stagedCursors = mutableMapOf<String, String>()
            private val committedCursors = mutableMapOf<String, String>()
            fun resync(handle: String) { emit(envelope("resyncRequired", "watch_resync", handle)) }
            private val frames = Channel<ByteArray>(Channel.UNLIMITED)
            private fun emit(value: JSONObject) {
                if (value.optString("kind") == "page.end" && value.has("liveCursor")) {
                    stagedCursors[value.getString("id")] = value.getString("liveCursor")
                }
                val bytes = AgentIngestionConnection.frame(value)
                val gate = replyGates.remove(value.getString("kind") to value.optString("thread"))
                if (gate == null) frames.trySend(bytes) else gate.invokeOnCompletion { frames.trySend(bytes) }
            }
            private fun envelope(kind: String, id: String, handle: String = "") = JSONObject().put("kind", kind).put("id", id)
                .put("serviceEpoch", "lifecycle_epoch").put("thread", handle)
            init { emit(envelope("hello", "hello").put("v", 3).put("contextScope", "0000000000000001")
                .put("capabilities", JSONArray(listOf("bounded.windows", "window.partitions", "read.progress.v1") +
                    listOfNotNull("pi.sessions.v1-v3".takeIf { piCapability }, "window.seek.v1".takeIf { windowSeek }, "prompts.v1".takeIf { prompts },
                        "warm.v1".takeIf { warmCapability }, "read.timing.v1".takeIf { timingCapability })))) }
            override val stdout = frames.receiveAsFlow()
            override val stderr: Flow<ByteArray> = flow { awaitCancellation() }
            override suspend fun awaitExit(): AgentExecExitStatus { awaitCancellation() }
            override suspend fun send(bytes: ByteArray) {
                val request = JSONObject(bytes.copyOfRange(4, bytes.size).decodeToString())
                sentRequests.add(request)
                val id = request.getString("id")
                val handle = request.optString("thread")
                when (request.getString("kind")) {
                    "resolve" -> {
                        val session = sources[request.getString("transcriptRef")]!!
                        resolves.add(session)
                        val failureCode = resolveFailureCodes[session] ?: "sourceMissing".takeIf { session in missingSources }
                        if (failureCode != null) emit(envelope("error", id).put("code", failureCode).put("status", JSONObject()
                            .put("v", 1).put("state", "failed").put("domain", "source").put("recovery", "manual").put("code", failureCode)))
                        else emit(envelope("resolved", id, handlesByRef[request.getString("transcriptRef")] ?: "handle_$session")
                            .put("provider", provider).put("sessionID", session))
                    }
                    "inventory" -> {
                        val cursor = request.optString("cursor")
                        inventoryCursors.add(cursor)
                        inventoryGate?.await()
                        inventoryGates[cursor]?.await()
                        if (inventoryFails) { emit(envelope("error", id).put("code", "unavailable")); return }
                        val start = cursor.removePrefix("after_").toIntOrNull() ?: 0
                        val page = inventory.drop(start).take(inventoryPageSize)
                        emit(envelope("inventory.begin", id))
                        for (entry in page) {
                            // "A#copy" lists A again under another handle.
                            val session = entry.substringBefore('#')
                            val path = inventoryPaths[entry] ?: "/fixture/$session"
                            sources[Base64.getUrlEncoder().withoutPadding().encodeToString(path.encodeToByteArray())] = session
                            emit(envelope("inventory.thread", id, "handle_" + entry.replace('#', '_')).put("provider", provider)
                                .put("sessionID", session).put("transcriptRef", path).put("modified", System.currentTimeMillis() / 1_000))
                        }
                        val next = start + page.size
                        val incomplete = next >= inventory.size && incompletePasses > 0
                        if (incomplete) incompletePasses--
                        emit(envelope("inventory.end", id).put("hasMore", next < inventory.size)
                            .putOpt("cursor", "after_$next".takeIf { next < inventory.size })
                            .putOpt("incomplete", true.takeIf { incomplete }))
                    }
                    "window.read" -> {
                        val session = handle.removePrefix("handle_")
                        if (request.optString("operation") == "seek") {
                            seekRequests.add(request)
                            seekGate?.await()
                            seekRefusal?.let { emit(envelope("error", id, handle).put("code", it)); return }
                            // A history page around the match, apart from the head.
                            emit(envelope("page.begin", id, handle).put("sourceIdentity", "jsonl:$handle").put("operation", "history")
                                .put("from", request.getString("cursor")))
                            emit(envelope("page.record", id, handle).put("recordID", "match_$handle").put("revision", 1).put("order", 0)
                                .put("record", JSONObject().put("type", "message").put("role", "assistant").put("blocks", JSONArray()
                                    .put(JSONObject().put("type", "text").put("text", "Match $handle")))))
                            emit(envelope("page.end", id, handle).put("records", 1).put("hasOlder", false)
                                .put("backend", "jsonl").put("window", JSONObject().put("lane", "seek")
                                    .put("version", request.optLong("windowVersion") + 1).put("segmentID", "seek_$id")
                                    .put("before", "seek_before_$handle").put("after", "seek_after_$handle")
                                    .put("hasOlder", false).put("hasNewer", true)))
                            return
                        }
                        pageReads.add(session); pageOperations.add(request.optString("operation"))
                        if (request.optString("operation") == "bootstrap" && busyBootstraps.remove(handle)) {
                            emit(envelope("error", id, handle).put("code", "busy"))
                            return
                        }
                        if (nextWindowCapacity) {
                            nextWindowCapacity = false
                            emit(envelope("error", id, handle).put("code", "windowCapacity").put("status", JSONObject()
                                .put("v", 1).put("state", "resourceLimited").put("domain", "host").put("recovery", "retryRead")
                                .put("code", "windowCapacity")))
                            return
                        }
                        pageGate?.let { (entered, release) ->
                            pageGate = null; entered.complete(request)
                            if (retainGatedReplyOnCancel) withContext(NonCancellable) { release.await() }
                            else release.await()
                        }
                        if (session in missingPages) {
                            emit(envelope("error", id, handle).put("code", "sourceMissing").put("status", JSONObject()
                                .put("v", 1).put("state", "failed").put("domain", "source").put("recovery", "manual").put("code", "sourceMissing")))
                            return
                        }
                        if (nextPageManualFailure) {
                            nextPageManualFailure = false
                            emit(envelope("error", id, handle).put("code", "fixtureManual").put("status", JSONObject()
                                .put("v", 1).put("state", "failed").put("domain", "source").put("recovery", "manual").put("code", "fixtureManual")))
                            return
                        }
                        val operation = if (pagedHistory) request.getString("operation") else "bootstrap"
                        val order = if (!pagedHistory) 1 else if (operation == "bootstrap") 10
                            else request.getString("cursor").substringAfterLast('_').toInt() - 1
                        val record = if (pagedHistory) "record_${handle}_$order" else "record_$handle"
                        val begin = envelope("page.begin", id, handle).put("sourceIdentity", "$windowSourcePrefix$handle")
                            .put("operation", if (operation == "bootstrap") "bootstrap" else "history")
                        if (operation != "bootstrap") begin.put("from", request.getString("cursor"))
                        emit(begin)
                        val row = envelope("page.record", id, handle).put("recordID", record).put("revision", 1).put("order", order)
                            .put("record", JSONObject().put("type", "message").put("role", "assistant").put("blocks", JSONArray()
                                .put(JSONObject().put("type", "text").put("text", "Ready $handle"))))
                        if (windowSourcePrefix == "codex-history:") row.put("sourceOffset", order)
                        emit(row)
                        // As the host writes it: an older page names where
                        // the next one starts, and only a page that reaches
                        // the head carries the live frontier.
                        val end = envelope("page.end", id, handle).put("records", 1).put("hasOlder", pagedHistory)
                            .put("backend", if (windowSourcePrefix == "codex-appserver:") "codex-appserver" else "jsonl")
                        if (pagedHistory) end.put("historyCursor", "before_$order")
                        if (operation == "bootstrap") {
                            end.put("hasNewer", false).put("liveCursor", "live_$handle")
                            if (windowSourcePrefix != "codex-appserver:") end.put("sourceEnd", 100)
                        }
                        emit(end.put("window", JSONObject()
                                .put("lane", operation).put("version", request.optLong("windowVersion") + 1).put("segmentID", "segment_$id")
                                .put("before", if (pagedHistory) "before_$order" else "before_$handle").put("after", "after_$handle")
                                .put("hasOlder", pagedHistory).put("hasNewer", false)))
                    }
                    "receipt.frontier" -> {
                        val session = handlesByRef.entries.firstOrNull { it.value == handle }?.let { sources[it.key] }
                            ?: handle.removePrefix("handle_")
                        emit(envelope("receipt.frontier", id, handle).put("frontier", JSONObject().put("version", 1)
                            .put("actionID", request.getString("actionID")).put("serviceEpoch", "lifecycle_epoch")
                            .put("provider", provider).put("providerSessionID", session).put("sourceIdentity", "jsonl:$handle")
                            .put("sourceEnd", "100").put("consistency", "observedPrefix")))
                    }
                    "window.ack" -> {
                        windowAcks.add(request)
                        pageAckGate?.let { (entered, release) ->
                            pageAckGate = null; entered.complete(request); release.await()
                        }
                        if (seekRequests.any { it.getString("id") == request.optString("transaction") }) ackGate?.await()
                        val error = persistentAckError
                        if (error != null) {
                            val failure = envelope("error", id, handle).put("code", error)
                            if (error != "busy") {
                                val capacity = error == "windowCapacity"
                                val status = JSONObject().put("v", 1).put("state", if (capacity) "resourceLimited" else "failed")
                                    .put("domain", if (capacity) "host" else "source").put("recovery", if (capacity) "retryRead" else "manual")
                                    .put("code", error)
                                subscriptions.remove(handle)
                                emit(envelope("resyncRequired", "watch_reset", handle).put("reason", error).put("status", status))
                                failure.put("status", status)
                            }
                            emit(failure)
                        } else {
                            val cursor = stagedCursors.remove(request.getString("transaction")) ?: committedCursors.getValue(handle)
                            committedCursors[handle] = cursor
                            emit(envelope("window.acked", id, handle).put("windowVersion", request.getLong("windowVersion")).put("liveCursor", cursor))
                        }
                    }
                    "window.cancel" -> windowCancels.add(request.getString("transaction"))
                    "search" -> {
                        val cursor = request.optString("cursor")
                        val continuationError = if (cursor.isEmpty()) null else
                            failNextPromptContinuation.also { failNextPromptContinuation = null }
                        (continuationError ?: promptErrors.poll())?.let { code ->
                            if (code == "searchUnsupported") {
                                val thread = request.getJSONArray("threads").getString(0)
                                emit(envelope("search.begin", id))
                                emit(envelope("search.skipped", id, thread).put("code", code))
                                emit(envelope("search.end", id).put("records", 0))
                            } else {
                                emit(envelope("error", id).put("code", code))
                            }
                            return
                        }
                        if (cursor.isNotEmpty() && expireNextPromptCursor) {
                            expireNextPromptCursor = false
                            emit(envelope("error", id).put("code", "cursorExpired"))
                            return
                        }
                        val first = cursor.isEmpty()
                        val thread = if (first) request.getJSONArray("threads").getString(0) else cursor.removePrefix("older_")
                        val orders = if (!first) listOf(1) else if (newerPrompt) listOf(3, 2) else listOf(2)
                        emit(envelope("search.begin", id))
                        for (order in orders) {
                            emit(envelope("search.record", id, thread).put("recordID", "prompt_$order").put("revision", 1).put("order", order)
                                .put("record", JSONObject().put("type", "message").put("role", "user").put("blocks", JSONArray()
                                    .put(JSONObject().put("type", "text").put("text", "Fixture $order")))))
                        }
                        emit(envelope("search.end", id).put("records", orders.size).putOpt("cursor", "older_$thread".takeIf { first }))
                    }
                    "summary" -> emit(envelope("summary", id, handle).put("revision", "1").put("modified", 1).put("records", JSONArray()))
                    "subscribe" -> {
                        if (handle !in subscriptions && subscriptions.size >= 64) emit(envelope("error", id, handle).put("code", "invalidRequest"))
                        else {
                            subscriptions.add(handle)
                            emit(envelope("subscribed", id, handle))
                            if (handle in appendedHeads && request.optString("interest") == "fast" &&
                                request.optString("liveCursor") == "live_$handle") {
                                val tx = "watch_append_$handle"
                                emit(envelope("page.begin", tx, handle).put("sourceIdentity", "jsonl:$handle")
                                    .put("operation", "updates").put("from", request.getString("liveCursor")))
                                emit(envelope("page.record", tx, handle).put("recordID", "record_$handle").put("revision", 1).put("order", 1)
                                    .put("record", JSONObject().put("type", "message").put("role", "assistant").put("blocks", JSONArray()
                                        .put(JSONObject().put("type", "text").put("text", "Ready $handle")))))
                                emit(envelope("page.record", tx, handle).put("recordID", "append_$handle").put("revision", 1).put("order", 2)
                                    .put("record", JSONObject().put("type", "message").put("role", "assistant").put("blocks", JSONArray()
                                        .put(JSONObject().put("type", "text").put("text", "Appended")))))
                                emit(envelope("page.end", tx, handle).put("records", 2).put("hasNewer", false)
                                    .put("liveCursor", "append_cursor_$handle").put("sourceEnd", 200).put("backend", "jsonl")
                                    .put("window", JSONObject().put("lane", "head").put("version", request.getLong("windowVersion") + 1)
                                        .put("segmentID", tx).put("before", "before_$tx").put("after", "after_$tx")
                                        .put("hasOlder", false).put("hasNewer", false)))
                            }
                        }
                    }
                    "window.release" -> emit(envelope("window.released", id, handle))
                    "unsubscribe" -> {
                        if ((busyDrains[handle] ?: 0) > 0) {
                            busyDrains.computeIfPresent(handle) { _, count -> count - 1 }
                            emit(envelope("error", id, handle).put("code", "busy"))
                            return
                        }
                        subscriptions.remove(handle)
                        unsubscribes.add(handle)
                        unsubscribeGate?.let { (entered, release) ->
                            unsubscribeGate = null; entered.complete(request); release.await()
                        }
                        emit(envelope("ack", id, handle))
                    }
                    else -> emit(envelope("ack", id, handle))
                }
            }
            override fun cancel() { frames.close() }
            override fun close() = cancel()
        }
        fun exitHelpers() = streams.forEach { it.close() }
        override fun close() = exitHelpers()
        private fun unavailable() = AgentEndpointResult.Unavailable("synthetic lifecycle fixture")
        override suspend fun inspect(binding: AgentEndpointBinding): AgentEndpointResult<AgentTerminalObservation> {
            inspections++
            return actionInspection?.invoke(binding) ?: unavailable()
        }
        override suspend fun processDiscoveryScope(binding: AgentEndpointBinding): AgentEndpointResult<AgentProcessDiscoveryScope> {
            discoveryScopes++
            return if (integrationCurrent) AgentEndpointResult.Success(AgentProcessDiscoveryScope.RootProcess(7)) else unavailable()
        }
        override suspend fun probeIntegration(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentIntegrationStatus> =
            if (integrationCurrent) AgentEndpointResult.Success(AgentIntegrationStatus.Current) else unavailable()
        override suspend fun readIntegrationConfigs(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentIntegrationConfigSnapshots> = unavailable()
        override suspend fun installIntegration(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<SharedAgentIntegrationInstallOutcome> = unavailable()
        override suspend fun inspectCurrentShell(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentCurrentShellStatus> = unavailable()
        override suspend fun discoverProcesses(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentProcessDiscoverySnapshot> {
            discoveryCommands++
            return AgentEndpointResult.Success(AgentProcessDiscoverySnapshot(emptyList(),
                com.bambouville.tessera.core.bridge.SharedAgentIntegrationForeground.Other, emptySet(), emptySet(), emptySet(), false))
        }
        override suspend fun activateCurrentShell(binding: AgentEndpointBinding, expectedProcessIDs: Set<Int>, command: AgentShellActivationCommand): AgentEndpointResult<Unit> = unavailable()
        override suspend fun validatedDirectories(binding: AgentEndpointBinding): AgentEndpointResult<List<String>> = unavailable()
        override suspend fun sendInput(binding: AgentEndpointBinding, bytes: ByteArray): AgentEndpointResult<Unit> {
            inputAttempts++
            return unavailable()
        }
        override suspend fun sendSemanticKey(binding: AgentEndpointBinding, key: AgentSemanticKey): AgentEndpointResult<Unit> = unavailable()
        override suspend fun focus(binding: AgentEndpointBinding): AgentEndpointResult<Unit> = unavailable()
        override suspend fun placeTmux(binding: AgentEndpointBinding, placement: AgentTmuxPlacement): AgentEndpointResult<AgentTmuxPlacementReceipt> = unavailable()
        override suspend fun launchTmux(binding: AgentEndpointBinding, placement: AgentTmuxPlacement, requestID: String, request: ByteArray): AgentEndpointResult<AgentTmuxLaunchReceipt> = unavailable()
    }

    private companion object {
        fun metadata(): AndroidAgentMetadataRepository {
            val dao = Class.forName("com.bambouville.tessera.data.AgentMetadataDao")
            val empty = Proxy.newProxyInstance(dao.classLoader, arrayOf(dao)) { _, method, _ ->
                when (method.name) { "threads", "repairThreadKeys" -> emptyList<Any>(); "thread" -> null; else -> Unit }
            }
            return AndroidAgentMetadataRepository::class.java.getDeclaredConstructor(dao).also { it.isAccessible = true }
                .newInstance(empty)
        }
        // The whole-app fixture observes defaults without creating an Android DataStore.
        fun unusedPreferences(): AndroidAgentCenterViewPreferences {
            val unsafe = Unsafe::class.java.getDeclaredField("theUnsafe").also { it.isAccessible = true }.get(null) as Unsafe
            val preferences = unsafe.allocateInstance(AndroidAgentCenterViewPreferences::class.java) as AndroidAgentCenterViewPreferences
            preferences.javaClass.getDeclaredField("values").apply { isAccessible = true }
                .set(preferences, flowOf(com.bambouville.tessera.data.AgentCenterViewPreferences()))
            return preferences
        }
    }
}
