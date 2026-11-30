package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetContinuationTest {
    @Before fun core() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private fun TestScope.until(done: () -> Boolean) {
        repeat(1000) { runCurrent(); if (done()) return; advanceTimeBy(10) }
        error("continuation did not settle within 10s virtual time")
    }
    private fun TestScope.controller(fake: ChangesetDelayedExec, initial: ChangesetReviewState,
        save: (ChangesetReviewState) -> Unit = {}) = ChangesetReviewController("fixture", fake.root,
        ChangesetReader(fake), backgroundScope, initial, save = save, worker = StandardTestDispatcher(testScheduler))

    @Test fun trackedAndUntrackedFortyThousandLineAddsReachTheirLastRowThroughCheckedPages() = runTest {
        for (untracked in listOf(false, true)) {
            val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = if (untracked) 1 else 0, singleHunkLines = 40000)
            val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
            val summary = probe.list.files.single(); fake.clear()
            val pagingStarted = currentTime
            var loaded: ChangesetLoadedFile? = null
            var pages = 0
            do {
                val prior = loaded
                val read = reader.validatedRead(probe, summary, false, previous = prior)
                assertEquals(ChangesetCheckedValidation.Accepted, changesetCheckedValidation(read, probe, true))
                loaded = read.loaded; pages++
                assertFalse(loaded.limited)
                if (prior != null) {
                    assertEquals(prior.changes.rows, loaded.changes.rows.take(prior.changes.rows.size))
                    assertSame(prior.pageOrigin, loaded.pageOrigin)
                    assertSame(prior.rowCache!!.rows.first(), loaded.rowCache!!.rows.first())
                    assertSame(prior.rowCache!!.splitRows.first(), loaded.rowCache!!.splitRows.first())
                    assertEquals(prior.changes.rows.size - 1, prior.file.hunks.single().lines.size)
                    assertTrue(loaded.file.hunks.single().lines.size > prior.file.hunks.single().lines.size)
                }
            } while (loaded!!.nextOffset != null)
            val complete = loaded!!
            assertTrue(complete.file.complete); assertTrue(complete.changes.complete)
            assertNull(complete.continuation)
            assertEquals(40000, complete.file.hunks.single().lines.size)
            assertEquals((1L..40000L).toList(), complete.file.hunks.single().lines.map { it.newLine })
            assertEquals("line-0-40000", complete.file.hunks.single().lines.last().content.text)
            assertEquals(40001, complete.rowCache!!.rows.size)
            assertEquals(40001, complete.rowCache!!.splitRows.size)
            assertEquals(40000, complete.pairs.size)
            assertEquals(1, complete.targets!!.size)
            assertEquals(40000, complete.file.hunks.single().lines.map { it.id }.toSet().size)
            // The 549000-byte fixture uses six 96 KiB SSH windows, regardless of JNI's 512-line reply cap.
            assertEquals(6, pages)
            assertEquals((0 until 40000).map { "${complete.file.id}:pl:0:$it" }, complete.file.hunks.single().lines.map { it.id })
            assertEquals(pages, fake.calls.size)
            assertTrue(fake.calls.all { it.checked && it.operation == (if (untracked) "untrackedDiff" else "diff") })
            assertEquals(6 * 40L, currentTime - pagingStarted)
        }
    }

    @Test fun aHugeHunkFollowedBySmallHunksKeepsEveryHunkReachable() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000, trailingHunks = 3)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); val summary = probe.list.files.single()
        var loaded = reader.validatedRead(probe, summary, false).loaded
        while (loaded.nextOffset != null) loaded = reader.validatedRead(probe, summary, false, previous = loaded).loaded
        assertTrue(loaded.file.complete); assertFalse(loaded.limited)
        assertEquals(listOf(40000, 2, 2, 2), loaded.file.hunks.map { it.lines.size })
        assertEquals(listOf(0, 1, 2, 3), loaded.targets!!.map { it.changeIndex })
        assertEquals(listOf("old-tail-2", "new-tail-2"), loaded.file.hunks.last().lines.map { it.content.text })
        assertEquals(4, loaded.file.hunks.map { it.id }.toSet().size)
    }

    @Test fun aFileChangeBetweenPagesRejectsTheContinuationAndStartsAtZeroFromAFreshProbe() = runTest {
        for (untracked in listOf(false, true)) {
            val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = if (untracked) 1 else 0, singleHunkLines = 40000)
            val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); val path = fake.paths.single()
            val first = reader.validatedRead(probe, probe.list.files.single(), false).loaded
            val published = mutableListOf<ChangesetReviewState>()
            val controller = controller(fake, ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = path,
                loaded = mapOf(path to first), branches = listOf(ChangesetBranch("refs/heads/main", fake.base))), published::add)
            controller.visible(true); until { fake.inFlight == 0 && fake.calls.count { it.operation == "locate" } == 2 }
            fake.clear()
            // The command captures version 0, then observes version 1 after the patch.
            fake.onCompleted = { if (it.checked && it.offset > 0) fake.version = 1 }
            controller.loadMore()
            // The reader's near-end request survives the recovery: the fresh
            // read starts at zero, then continues from that fresh origin.
            until { controller.state.value.current?.let { it.pageOrigin !== first.pageOrigin && it.pageCount == 2 } == true &&
                !controller.state.value.loadingMore && fake.inFlight == 0 }
            val fresh = controller.state.value.current!!
            assertEquals(2, fresh.pageCount)
            assertTrue(fresh.file.hunks.single().lines.all { it.content.text.startsWith("line-1-") })
            assertFalse(published.any { it.current?.pageOrigin === first.pageOrigin && (it.current?.pageCount ?: 0) > 1 })
            assertTrue(fake.calls.first().offset > 0)
            assertTrue(fake.calls.drop(1).any { it.operation == "locate" })
            val zero = fake.calls.indexOfFirst { it.checked && it.offset == 0L }
            assertTrue(zero > 0)
            assertTrue(fake.calls.drop(zero + 1).any { it.checked && it.offset > 0 })
            controller.visible(false)
        }
    }

    @Test fun anAttributeChangeDiscardsAllAccumulatedPagesAndTheirRowCaches() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 2, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val files = probe.list.files.associate { summary ->
            val first = reader.validatedRead(probe, summary, false).loaded
            summary.path to reader.validatedRead(probe, summary, false, previous = first).loaded
        }
        val path = fake.paths.first(); val old = files.getValue(path)
        val controller = controller(fake, ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = path,
            loaded = files, branches = listOf(ChangesetBranch("refs/heads/main", fake.base))))
        controller.visible(true); until { fake.inFlight == 0 && fake.calls.count { it.operation == "locate" } == 2 }
        fake.clear(); fake.attributeVersion = 1; fake.holdChecked = true; controller.retry()
        until { controller.state.value.probe!!.list.files.any { it.path.text.endsWith(".gitattributes") } }
        assertTrue(controller.state.value.loaded.isEmpty())
        fake.checkedGate.complete(Unit)
        until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertNotSame(old.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertEquals(1, controller.state.value.current!!.pageCount)
        assertFalse(controller.state.value.loaded.values.any { value -> files.values.any { it.pageOrigin === value.pageOrigin } })
        controller.visible(false)
    }

    @Test fun anIdlePollWithUnchangedFingerprintsStillPublishesNewWorktreesAndRegroupsAgents() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0)
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val controller = controller(fake, ChangesetReviewState(page = ChangesetPage.Ready, probe = probe,
            branches = listOf(ChangesetBranch("refs/heads/main", fake.base))))
        val linked = ChangesetAgentChoice("linked", "linked", "fixture", "${fake.root.text}/.worktrees/fix", false)
        val here = ChangesetAgentChoice("here", "here", "fixture", fake.root.text, false)
        controller.agentCenter(true, listOf(linked, here)); runCurrent()
        assertEquals(listOf("linked", "here"), controller.state.value.agents.map { it.id })
        fake.clear(); fake.linkedWorktree = true; controller.visible(true)
        until { fake.inFlight == 0 && controller.state.value.agents.map { it.id } == listOf("here", "linked") }
        assertEquals(2, controller.state.value.probe!!.worktrees.size)
        assertEquals(probe.fingerprint, controller.state.value.probe!!.fingerprint)
        assertFalse(fake.calls.any { it.checked })
        controller.visible(false)
    }

    @Test fun splitPairsFillDeletionSlotsAcrossPagesWithoutRebuildingThePrefixOrDuplicatingTargets() {
        val path = ChangesetBytes("f")
        val patch = ("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2000 +1,2000 @@\n" +
            (1..2000).joinToString("") { "-old-$it\n" } + (1..2000).joinToString("") { "+new-$it\n" }).encodeToByteArray()
        var loaded: ChangesetLoadedFile? = null
        do {
            val prior = loaded
            val offset = prior?.nextOffset ?: 0
            val page = SharedChangesetReview.diffPage(patch.copyOfRange(offset.toInt(), minOf(patch.size, offset.toInt() + 80000)),
                offset = offset, metadata = prior?.file, firstHunkIndex = prior?.nextHunkIndex ?: 0, continuation = prior?.continuation)
            loaded = changesetAppendPage(prior, page)
            if (prior != null) {
                assertSame(prior.rowCache!!.rows.first(), loaded.rowCache!!.rows.first())
                if (prior.pairs.last() == loaded.pairs.last())
                    assertSame(prior.rowCache!!.splitRows.last(), loaded.rowCache!!.splitRows.last())
            }
        } while (loaded!!.nextOffset != null)
        assertEquals(path, loaded!!.file.path)
        assertEquals(2000, loaded!!.pairs.size)
        assertEquals(1, loaded!!.targets!!.size)
        loaded!!.pairs.forEachIndexed { index, pair ->
            assertEquals("old-${index + 1}", pair.old!!.content.text)
            assertEquals("new-${index + 1}", pair.new!!.content.text)
        }
        assertEquals(changesetBuildRowCache(loaded!!, false, emptySet()).splitRows, loaded!!.rowCache!!.splitRows)
        assertEquals(changesetBuildRowCache(loaded!!, false, emptySet()).anchors, loaded!!.rowCache!!.anchors)
    }
    @Test fun aCheckedWindowMatchesAnUncappedReferenceAcrossHunksAndNoNewlineMarkers() {
        val patch = ("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@\n same\n-old\n+new\n\\ No newline at end of file\n last\n" +
            "@@ -50 +50 @@\n-old-tail\n+new-tail\n\\ No newline at end of file\n").encodeToByteArray()
        val reference = SharedChangesetReview.diffPage(patch)
        var loaded: ChangesetLoadedFile? = null
        do {
            val offset = loaded?.nextOffset ?: 0
            val end = minOf(patch.size.toLong(), offset + 101).toInt()
            val evidence = ChangesetCheckedDiff("working", offset, null, null, byteArrayOf(), byteArrayOf(), null, null,
                byteArrayOf(), byteArrayOf(), patch.copyOfRange(offset.toInt(), end), end < patch.size, null)
            loaded = changesetAppendPage(loaded, changesetWindowPage(evidence, loaded))
            assertFalse(loaded.limited)
        } while (loaded!!.nextOffset != null)
        assertEquals(reference.file, loaded!!.file)
        assertEquals(reference.nextHunkIndex, loaded!!.nextHunkIndex)
    }

    @Test fun emptyFirstPatchKeepsTheListedPathAndCompletes() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0)
        val summary = ChangesetReader(fake).probe(fake.root, null).list.files.single()
        val evidence = ChangesetCheckedDiff("working", 0, null, null, byteArrayOf(), byteArrayOf(), null, null,
            byteArrayOf(), byteArrayOf(), byteArrayOf(), false, null)
        val loaded = changesetAppendPage(null, changesetWindowPage(evidence, null, summary))
        assertEquals(summary.path, loaded.file.path)
        assertEquals(summary.id, loaded.file.id)
        assertTrue(loaded.file.complete)
        assertTrue(loaded.changes.rows.isEmpty())
        assertNull(loaded.nextOffset)
    }

    @Test fun cappedBranchListKeepsOnlyWholeRefRecords() {
        val first = "refs/heads/a\u0000${"a".repeat(40)}\u0000\u0000"
        val second = "\nrefs/heads/partial\u0000${"b".repeat(40)}\u0000"
        val prefix = changesetBranchPrefix((first + second).encodeToByteArray())
        assertArrayEquals(first.encodeToByteArray(), prefix)
        assertEquals(listOf("refs/heads/a"), SharedChangesetReview.branches(prefix).map { it.ref })
    }

    @Test fun checkedWindowAssemblyHonorsCancellationBetweenAbiSegments() {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val patch = fake.patch(fake.paths.single()).copyOf(SharedChangesetReview.MAXIMUM_BYTES)
        val evidence = ChangesetCheckedDiff("working", 0, null, null, byteArrayOf(), byteArrayOf(), null, null,
            byteArrayOf(), byteArrayOf(), patch, true, null)
        var checks = 0
        try {
            changesetWindowPage(evidence, null) { if (++checks == 4) throw kotlinx.coroutines.CancellationException("cancel parse") }
            fail("cancelled window was assembled")
        } catch (_: kotlinx.coroutines.CancellationException) { assertEquals(4, checks) }
    }

    @Test fun checkedWindowAssemblyStopsParsingWhenTheRemainingRowBudgetIsReached() {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 40000)
        val patch = fake.patch(fake.paths.single())
        val first = changesetAppendPage(null, SharedChangesetReview.diffPage(patch.copyOf(98304), capped = true))
        val prior = first.copy(changes = first.changes.copy(rows = List(CHANGESET_MAXIMUM_ROWS - 10) { first.changes.rows.last() }))
        val offset = prior.nextOffset!!
        val evidence = ChangesetCheckedDiff("working", offset, null, null, byteArrayOf(), byteArrayOf(), null, null,
            byteArrayOf(), byteArrayOf(), patch.copyOfRange(offset.toInt(), offset.toInt() + 98304), true, null)
        val window = changesetWindowPage(evidence, prior)
        assertEquals(512, window.file.hunks.sumOf { it.lines.size })
        val loaded = changesetAppendPage(prior, window)
        assertTrue(loaded.changes.rows.size <= CHANGESET_MAXIMUM_ROWS)
        assertTrue(loaded.limited); assertNull(loaded.nextOffset)
    }

}
