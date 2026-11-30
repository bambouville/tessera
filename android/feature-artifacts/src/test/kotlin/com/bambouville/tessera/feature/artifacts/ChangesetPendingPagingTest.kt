package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetPendingPagingTest {
    @Before fun nativeCore() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }

    private fun TestScope.until(done: () -> Boolean) {
        repeat(1000) { runCurrent(); if (done()) return; advanceTimeBy(10) }
        error("pending page did not settle within 10s virtual time")
    }
    private fun TestScope.controller(fake: ChangesetDelayedExec, probe: ChangesetProbe, first: ChangesetLoadedFile? = null,
        save: (ChangesetReviewState) -> Unit = {}) =
        ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope,
            ChangesetReviewState(page = ChangesetPage.Ready, probe = probe,
                branches = listOf(ChangesetBranch("refs/heads/main", fake.base)),
                file = fake.paths.single().takeIf { first != null },
                loaded = first?.let { mapOf(fake.paths.single() to it) }.orEmpty()),
            save = save, worker = StandardTestDispatcher(testScheduler))
    private fun TestScope.show(controller: ChangesetReviewController, fake: ChangesetDelayedExec) {
        fake.clear(); controller.visible(true)
        until { fake.calls.any { it.operation == "locate" } && fake.inFlight == 0 }
        fake.clear()
    }

    /** Peer D-11: End reads every remaining page, then asks the screen to scroll once; Home reads nothing. */
    @Test fun endReadsTheRestOfTheFileThenAsksForItsLastRow() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val controller = controller(fake, probe); show(controller, fake)
        controller.openFile(fake.paths.single())
        until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertNotNull("the fixture has pages left to read", controller.state.value.current?.nextOffset)
        val before = controller.state.value.edge.version
        val follow = controller.state.value.edgeFollow
        controller.key(ChangesetKey.FileEnd, splitAllowed = true)
        until { controller.state.value.edge.version != before }
        assertNull("End read every page", controller.state.value.current?.nextOffset)
        assertEquals(ChangesetEdge(fake.paths.single(), true, before + 1), controller.state.value.edge)
        val followed = controller.state.value.edgeFollow
        assertTrue("while reading, End followed the end read so far (peer r8 D-11)", followed > follow)
        until { fake.inFlight == 0 && !controller.state.value.loadingMore }
        fake.clear()
        controller.key(ChangesetKey.FileStart, splitAllowed = true)
        until { controller.state.value.edge.version == before + 2 }
        assertFalse(controller.state.value.edge.end)
        controller.key(ChangesetKey.FileEnd, splitAllowed = true)
        until { controller.state.value.edge.version == before + 3 }
        assertTrue("a second End scrolls again", controller.state.value.edge.end)
        assertEquals("with every page read, End goes straight to the last row", followed, controller.state.value.edgeFollow)
        assertEquals("with every page read, Home and End read nothing", 0, fake.calls.count { it.checked })
        controller.visible(false)
    }

    /** Review: taking the scroll during End voids what End already published, so a page landing later can't move the view. */
    @Test fun takingTheScrollDuringEndVoidsWhatEndPublished() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val controller = controller(fake, probe); show(controller, fake)
        controller.openFile(fake.paths.single())
        until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        val before = controller.state.value.edge.version
        val follow = controller.state.value.edgeFollow
        fake.clear(); fake.holdChecked = true
        controller.key(ChangesetKey.FileEnd, splitAllowed = true)
        until { controller.state.value.edgeFollow > follow && fake.calls.any { it.checked } }
        controller.cancelEdgeJump()
        controller.state.value.let { assertEquals(it.edgeFollow, it.edgeFollowVoid); assertEquals(it.edge.version, it.edgeVoid) }
        fake.checkedGate.complete(Unit)
        until { fake.inFlight == 0 && !controller.state.value.loadingMore && !controller.state.value.busy }
        assertEquals("a cancelled End asks for no last row", before, controller.state.value.edge.version)
        controller.state.value.let { assertTrue("nothing End published is left to scroll to", it.edgeFollow <= it.edgeFollowVoid) }
        // A new End is the user's own again.
        fake.holdChecked = false
        controller.key(ChangesetKey.FileEnd, splitAllowed = true)
        until { controller.state.value.edge.version != before }
        controller.state.value.let { assertTrue(it.edge.version > it.edgeVoid) }
        controller.visible(false)
    }

    @Test fun fullFileBecomesAvailableOnTheFinalPageWithoutRereadingContents() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 80)
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null)
        val summary = probe.list.files.single()
        val initial = reader.validatedRead(probe, summary, full = true, maximumBytes = 512).loaded
        assertNotNull(initial.nextOffset)
        assertTrue(initial.contentsAttempted)
        assertNotNull(initial.old)
        assertNotNull(initial.new)
        assertNull(initial.full)
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope,
            ChangesetReviewState(page = ChangesetPage.Ready, probe = probe,
                file = summary.path, loaded = mapOf(summary.path to initial), full = true),
            worker = StandardTestDispatcher(testScheduler))
        show(controller, fake)
        controller.loadMore()
        until { controller.state.value.current?.nextOffset == null && !controller.state.value.loadingMore }
        val complete = controller.state.value.current!!
        assertTrue(complete.file.complete)
        assertNotNull(complete.full)
        assertTrue(summary.path !in controller.state.value.fullUnavailable)
        assertFalse(fake.calls.any { it.operation == "content" })
        controller.visible(false)
    }

    @Test fun loadMoreDuringInitialOpenReadsTheNextPageAfterTheOpenSettles() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val controller = controller(fake, probe); show(controller, fake)
        fake.holdChecked = true; controller.openFile(fake.paths.single())
        until { fake.calls.any { it.checked } }
        assertNull(controller.state.value.current)
        repeat(3) { controller.loadMore() }; runCurrent()
        assertEquals(1, fake.calls.count { it.checked })
        fake.checkedGate.complete(Unit)
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.busy &&
            !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertEquals(2, fake.calls.count { it.checked })
        assertTrue(fake.calls.last { it.checked }.offset > 0)
        controller.visible(false)
    }

    @Test fun loadMoreDuringSelectedRefreshReadsItsNewContinuationAfterTheRefreshSettles() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first)
        fake.clear(); fake.version = 1; fake.holdChecked = true; controller.visible(true)
        until { fake.calls.any { it.checked } }
        repeat(3) { controller.loadMore() }; runCurrent()
        fake.checkedGate.complete(Unit)
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.busy &&
            !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertNotSame(first.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertEquals(2, fake.calls.count { it.checked })
        assertEquals(1, fake.calls.count { it.checked && it.offset > 0 })
        assertTrue(controller.state.value.current!!.file.hunks.first().lines.first().content.text.startsWith("line-1-"))
        controller.visible(false)
    }

    @Test fun pollReanchorsAMovedQuoteWhileAnOlderPageIsInFlight() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 800, insertFirstLineOnChange = true)
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null)
        val summary = probe.list.files.single()
        val first = reader.validatedRead(probe, summary, false, maximumBytes = 512).loaded
        assertNotNull(first.nextOffset)
        val anchor = changesetSelection(first.file, first.file.hunks.first().lines.first())!!
        val initial = ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = summary.path,
            loaded = mapOf(summary.path to first), drafts = listOf(ChangesetDraft(ChangesetComment("draft", anchor, "keep it"))))
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        show(controller, fake)
        fake.holdChecked = true; controller.loadMore()
        until { fake.calls.any { it.checked && it.offset > 0 } }

        // Let new reads run while the continuation still waits on its gate.
        fake.holdChecked = false; fake.version = 1; controller.retry()
        until { controller.state.value.probe?.fingerprint != probe.fingerprint }
        assertNull(controller.submission())
        until { !controller.state.value.reconcilingReview }
        assertTrue(controller.state.value.loadingMore)
        assertFalse(controller.state.value.drafts.single().outdated)
        assertEquals(anchor.startLine + 1, controller.submission()!!.document.comments.single().anchor.startLine)

        fake.checkedGate.complete(Unit)
        until { !controller.state.value.loadingMore && fake.inFlight == 0 }
        val final = controller.state.value.drafts.single()
        assertFalse(final.outdated)
        assertEquals(anchor.startLine + 1, final.comment.anchor.startLine)
        controller.visible(false)
    }

    /** A saved quote that moves down a line follows it when the file's full
     * contents cannot be read (a file past the contents limit): the patch
     * alone shows where it went (peer r15 Q4). */
    @Test fun aMovedQuoteFollowsThePatchWhenFullContentsAreUnavailable() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 800, insertFirstLineOnChange = true)
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null)
        val summary = probe.list.files.single()
        val first = reader.validatedRead(probe, summary, false).loaded
        val anchor = changesetSelection(first.file, first.file.hunks.first().lines.first())!!
        val initial = ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = summary.path,
            loaded = mapOf(summary.path to first), drafts = listOf(ChangesetDraft(ChangesetComment("draft", anchor, "keep it"))))
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        show(controller, fake)

        fake.failOperation = "content"; fake.version = 1; controller.retry()
        until { controller.state.value.probe?.fingerprint != probe.fingerprint }
        until { !controller.state.value.reconcilingReview && fake.inFlight == 0 }
        assertTrue("contents were asked for and failed", fake.calls.any { it.operation == "content" })
        val draft = controller.state.value.drafts.single()
        assertFalse(draft.outdated)
        assertEquals(anchor.startLine + 1, draft.comment.anchor.startLine)
        controller.visible(false)
    }

    /** A line selected while a poll's probe runs reanchors with that poll,
     * as one selected before it did. */
    @Test fun aSelectionMadeWhileThePollProbesReanchorsWithIt() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 800, insertFirstLineOnChange = true)
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null)
        val summary = probe.list.files.single()
        val first = reader.validatedRead(probe, summary, false, maximumBytes = 512).loaded
        assertNotNull(first.nextOffset)
        val line = first.file.hunks.first().lines.first()
        val anchor = changesetSelection(first.file, line)!!
        val initial = ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = summary.path, loaded = mapOf(summary.path to first), agentCenter = true)
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        show(controller, fake)
        fake.holdChecked = true; controller.loadMore()
        until { fake.calls.any { it.checked && it.offset > 0 } }

        // The reader selects the line while the poll's probe is reading the new snapshot.
        var selected = false
        var callsAtSelection = 0
        fake.onStarted = { call -> if (!selected && call.operation == "status" && fake.version == 1) { selected = true; callsAtSelection = fake.calls.size; controller.selectLine(line) } }
        fake.holdChecked = false; fake.version = 1; controller.retry()
        until { controller.state.value.probe?.fingerprint != probe.fingerprint }
        until { !controller.state.value.reconcilingReview }
        assertTrue(selected)
        // The selection's quote moved, so this poll reads whole contents for it
        // rather than leaving it to the patch alone.
        assertTrue("the poll read contents for the new selection", fake.calls.drop(callsAtSelection).any { it.operation == "content" })
        val reanchored = controller.state.value
        assertFalse(reanchored.selectionOutdated)
        assertEquals(anchor.startLine + 1, reanchored.selection?.startLine)

        fake.checkedGate.complete(Unit)
        until { !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertFalse(controller.state.value.selectionOutdated)
        controller.visible(false)
    }

    @Test fun overlappingLoadMoreRequestsCoalesceIntoOneFollowingPage() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first); show(controller, fake)
        fake.holdChecked = true; controller.loadMore()
        until { fake.calls.any { it.checked } }
        repeat(3) { controller.loadMore() }; runCurrent()
        assertEquals(1, fake.calls.count { it.checked })
        fake.checkedGate.complete(Unit)
        until { controller.state.value.current?.pageCount == 3 && !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertSame(first.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertEquals(2, fake.calls.count { it.checked })
        assertEquals(2, fake.calls.filter { it.checked }.map { it.offset }.distinct().size)
        controller.visible(false)
    }

    @Test fun aFirstFrameLoadMoreWaitsForVisibilityAndCoalesces() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first)
        fake.clear()
        repeat(3) { controller.loadMore() }; runCurrent()
        assertTrue(fake.calls.isEmpty())
        controller.visible(true)
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertEquals(listOf(first.nextOffset!!), fake.calls.filter { it.checked }.map { it.offset })
        controller.visible(false)
        advanceTimeBy(2000); runCurrent()
        assertEquals(1, fake.calls.count { it.checked })
    }

    @Test fun anAdmittedLoadMoreSatisfiesTheIntentCarriedIntoVisibility() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first)
        fake.clear(); fake.holdChecked = true
        controller.loadMore() // First-frame intent, before reads are active.
        controller.visible(true)
        controller.loadMore() // The screen re-evaluates after visibility changes.
        until { fake.calls.any { it.checked } }
        fake.checkedGate.complete(Unit)
        until { !controller.state.value.loadingMore && !controller.state.value.busy && fake.inFlight == 0 }
        assertEquals(listOf(first.nextOffset!!), fake.calls.filter { it.checked }.map { it.offset })
        assertEquals(2, controller.state.value.current!!.pageCount)
        assertSame(first.pageOrigin, controller.state.value.current!!.pageOrigin)
        advanceTimeBy(5000); runCurrent()
        until { fake.inFlight == 0 }
        assertEquals(1, fake.calls.count { it.checked })
        assertEquals(2, controller.state.value.current!!.pageCount)
        assertFalse(controller.state.value.error)
        controller.visible(false)
    }

    @Test fun inactiveIntentIsDiscardedWhenHiddenOrWhenLeavingAndReopeningThePath() = runTest {
        for (leave in listOf("hide", "back")) {
            val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
            val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
            val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
            val controller = controller(fake, probe, first)
            fake.clear(); controller.loadMore()
            if (leave == "hide") controller.visible(false) else {
                assertTrue(controller.back())
                controller.openFile(fake.paths.single())
            }
            controller.visible(true)
            until { fake.calls.any { it.operation == "locate" } && fake.inFlight == 0 }
            // Exercise a second settled poll, not merely the first activation.
            val locates = fake.calls.count { it.operation == "locate" }
            controller.retry()
            until { fake.calls.count { it.operation == "locate" } > locates && fake.inFlight == 0 }
            assertEquals(leave, 1, controller.state.value.current!!.pageCount)
            assertTrue(leave, fake.calls.none { it.checked })
            controller.visible(false)
        }
    }

    @Test fun loadMoreOnAStaleSnapshotAppendsAfterTheForcedRefresh() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first); show(controller, fake)
        // A failed ordinary poll invalidates the retained snapshot without
        // replacing its rows/continuation. The next explicit request must both
        // recover that snapshot AND append, without another UI emission.
        fake.failOperation = "locate"; controller.retry()
        until { controller.state.value.error && fake.inFlight == 0 }
        fake.failOperation = null; fake.clear()
        controller.loadMore()
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertFalse(controller.state.value.error)
        assertEquals(listOf(0L, first.nextOffset!!), fake.calls.filter { it.checked }.map { it.offset })
        runCurrent()
        assertEquals(2, fake.calls.count { it.checked })
        controller.visible(false)
    }

    @Test fun aRecoveredIdleSnapshotDoesNotRereadPageOneOnLaterPolls() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first); show(controller, fake)
        controller.loadMore()
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.loadingMore && fake.inFlight == 0 }
        // An unchanged failed poll marks the accepted snapshot stale but keeps
        // the reader's appended pages. Only its first successful recovery may
        // replace page one; subsequent idle polls must preserve new appends.
        fake.failOperation = "locate"; controller.retry()
        until { controller.state.value.error && fake.inFlight == 0 }
        assertEquals(2, controller.state.value.current!!.pageCount)
        assertSame(first.pageOrigin, controller.state.value.current!!.pageOrigin)
        fake.failOperation = null; fake.clear(); controller.retry()
        until { !controller.state.value.error && controller.state.value.current?.pageCount == 1 &&
            !controller.state.value.busy && fake.inFlight == 0 }
        val recovered = controller.state.value.current!!
        assertNotSame(first.pageOrigin, recovered.pageOrigin)
        assertEquals(listOf(0L), fake.calls.filter { it.checked }.map { it.offset })
        // Exercise an ordinary idle poll before another interactive request can
        // force recovery itself. The old stale mark re-read page one here.
        val polls = fake.completed.count { it.operation == "pollStamp" }
        advanceTimeBy(2000); runCurrent()
        until { fake.completed.count { it.operation == "pollStamp" } > polls && fake.inFlight == 0 }
        assertEquals(1, controller.state.value.current!!.pageCount)
        assertSame(recovered.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertEquals(listOf(0L), fake.calls.filter { it.checked }.map { it.offset })
        controller.loadMore()
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertSame(recovered.pageOrigin, controller.state.value.current!!.pageOrigin)
        repeat(3) {
            val polls = fake.completed.count { it.operation == "pollStamp" }
            advanceTimeBy(2000); runCurrent()
            until { fake.completed.count { it.operation == "pollStamp" } > polls && fake.inFlight == 0 }
            assertEquals(2, controller.state.value.current!!.pageCount)
            assertSame(recovered.pageOrigin, controller.state.value.current!!.pageOrigin)
            assertFalse(controller.state.value.error)
            assertEquals(listOf(0L, recovered.nextOffset!!), fake.calls.filter { it.checked }.map { it.offset })
        }
        controller.visible(false)
    }

    @Test fun aRejectedAppendRetainsTheRequestAcrossRefreshingPageOne() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val controller = controller(fake, probe, first); show(controller, fake)
        // Change HEAD before the checked append: its evidence cannot be
        // published against the old accepted probe. Recovery loads page one.
        fake.head = "c".repeat(40)
        controller.loadMore()
        until { controller.state.value.current?.pageCount == 2 && !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertFalse(controller.state.value.error)
        assertEquals(fake.head, controller.state.value.probe!!.repository.head)
        assertNotSame(first.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertEquals(listOf(first.nextOffset!!, 0L, first.nextOffset!!), fake.calls.filter { it.checked }.map { it.offset })
        controller.visible(false)
    }

    @Test fun aFailedReadDiscardsCoalescedRequestsInsteadOfAutomaticallyRetrying() = runTest {
        for (refreshing in listOf(false, true)) {
            val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
            val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
            val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
            val controller = controller(fake, probe, first)
            if (refreshing) {
                fake.clear(); fake.version = 1; fake.holdChecked = true; controller.visible(true)
            } else {
                show(controller, fake); fake.holdChecked = true; controller.loadMore()
            }
            until { fake.calls.any { it.checked } }
            repeat(3) { controller.loadMore() }; runCurrent()
            // Hold the failure-triggered poll so only deferred interactive reads
            // can run. An error must consume the queue rather than retry it.
            fake.failOperation = "diff"; fake.holdLocatesAfter = 0; fake.checkedGate.complete(Unit)
            until { controller.state.value.error && !controller.state.value.loadingMore && !controller.state.value.busy }
            runCurrent()
            assertEquals("refreshing=$refreshing", 1, fake.calls.count { it.checked })
            controller.visible(false)
        }
    }

    @Test fun aContinuationThatKeepsChangingStopsAfterOneRecoveryReplay() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        var errorSeen = false
        val controller = controller(fake, probe, first) { if (it.error) errorSeen = true }
        show(controller, fake)
        // Fresh page-one reads always succeed; every continuation changes
        // beneath its checked evidence. A replay must not feed itself forever.
        fake.onCompleted = { if (it.checked && it.offset > 0)
            fake.head = (if (fake.head == "c".repeat(40)) "d" else "c").repeat(40) }
        controller.loadMore()
        until { fake.calls.count { it.checked } >= 4 && !controller.state.value.loadingMore &&
            !controller.state.value.busy && fake.inFlight == 0 }
        assertEquals(listOf(first.nextOffset!!, 0L, first.nextOffset!!, 0L), fake.calls.filter { it.checked }.map { it.offset })
        assertFalse(errorSeen)
        assertFalse(controller.state.value.error)
        advanceTimeBy(5000); runCurrent()
        until { fake.inFlight == 0 }
        assertEquals(4, fake.calls.count { it.checked })
        assertEquals(1, controller.state.value.current!!.pageCount)
        assertFalse(errorSeen)
        assertFalse(controller.state.value.error)
        controller.visible(false)
    }

    @Test fun pendingPageDoesNotSurviveLeavingThePathHidingOrChangingComparison() = runTest {
        for (leave in listOf("back", "hide", "compare")) {
            val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
            val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
            val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
            val controller = controller(fake, probe, first); show(controller, fake)
            fake.holdChecked = true; controller.loadMore()
            until { fake.calls.any { it.checked } }
            controller.loadMore(); runCurrent()
            when (leave) {
                "back" -> controller.back()
                "hide" -> controller.visible(false)
                "compare" -> controller.compare("main")
            }
            fake.checkedGate.complete(Unit)
            until { !controller.state.value.loadingMore && fake.inFlight == 0 }
            assertEquals(leave, 1, fake.calls.count { it.checked && it.offset > 0 })
            controller.visible(false)
        }
    }

    @Test fun pendingPageIsDiscardedWhenTheOpeningReadHasNoContinuation() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0)
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val controller = controller(fake, probe); show(controller, fake)
        fake.holdChecked = true; controller.openFile(fake.paths.single())
        until { fake.calls.any { it.checked } }
        controller.loadMore(); runCurrent()
        fake.checkedGate.complete(Unit)
        until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertNull(controller.state.value.current!!.nextOffset)
        assertEquals(1, fake.calls.count { it.checked })
        controller.visible(false)
    }
}
