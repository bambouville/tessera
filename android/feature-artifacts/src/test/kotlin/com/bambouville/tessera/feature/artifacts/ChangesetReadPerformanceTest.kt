package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetReadPerformanceTest {
    @Before fun nativeCore() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private fun branches(fake: ChangesetDelayedExec) = SharedChangesetReview.branches(
        "refs/heads/main\u0000${fake.base}\u0000\u0000\n".encodeToByteArray())
    private suspend fun accepted(fake: ChangesetDelayedExec) = ChangesetReviewState(
        page = ChangesetPage.Ready, probe = ChangesetReader(fake).probe(fake.root, null), branches = branches(fake))
    private fun TestScope.controller(fake: ChangesetDelayedExec, initial: ChangesetReviewState, stable: Boolean = true, save: (ChangesetReviewState) -> Unit = {}) =
        ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            save = save, worker = StandardTestDispatcher(testScheduler), stableInterpretation = stable)
    private fun TestScope.until(done: () -> Boolean) {
        repeat(1000) { runCurrent(); if (done()) return; advanceTimeBy(10) }
        error("read did not finish within 10s virtual time")
    }
    private fun TestScope.show(controller: ChangesetReviewController, fake: ChangesetDelayedExec) {
        fake.clear(); controller.visible(true)
        until { fake.calls.size == 6 && fake.inFlight == 0 }; fake.clear()
    }

    @Test fun sixFileProbeUsesThreeWavesAndIdenticalCanonicalFingerprints() = runTest {
        val fake = ChangesetDelayedExec(); val start = currentTime
        val probe = ChangesetReader(fake).probe(fake.root, null)
        assertEquals(120L, currentTime - start)
        assertEquals(3, fake.peak); assertEquals(6, fake.calls.size)
        assertEquals(listOf("locate", "worktrees", "status", "numstat"), fake.calls.take(4).map { it.operation })
        assertEquals(setOf("fingerprints", "untrackedNumstats"), fake.calls.drop(4).map { it.operation }.toSet())
        assertEquals(fake.paths.sortedBy { it.text }, probe.fingerprint.files.map { it.path })
        val serial = ChangesetDelayedExec(transportConcurrency = 1)
        assertEquals(probe.fingerprint, ChangesetReader(serial).probe(serial.root, null).fingerprint)
        // Match the previous per-file signature construction, including field/NUL order.
        probe.list.files.forEach { file ->
            val entry = probe.status.entries.single { it.path == file.path }
            val stat = probe.stats.single { it.path == file.path }
            val status = (listOf(entry.kind, entry.xy, entry.submodule) + entry.fields).joinToString("\u0000").encodeToByteArray() + (entry.originalPath?.bytes ?: byteArrayOf())
            val expected = SharedChangesetReview.fileFingerprint(file.path, status,
                "${stat.additions}:${stat.deletions}:${stat.binary}".encodeToByteArray(), fake.hash())
            assertEquals(expected, probe.fingerprint.files.single { it.path == file.path })
        }
    }
    @Test fun batchesChunkAtThePathLimitAndSplitCappedFramesWithoutChangingIdentity() = runTest {
        // The v1 batch bound; default 256-path batches are covered by ChangesetListPagingTest.
        val fake = ChangesetDelayedExec(fileCount = 40, untrackedCount = 8)
        val expected = ChangesetReader(fake, SharedChangesetReview.MAXIMUM_PATHS).probe(fake.root, null).fingerprint
        assertTrue(fake.calls.filter { it.paths.isNotEmpty() }.all { it.paths.size <= 32 })
        fake.clear(); fake.capBatchAbove = 4
        val split = ChangesetReader(fake, SharedChangesetReview.MAXIMUM_PATHS).probe(fake.root, null)
        assertEquals(expected, split.fingerprint); assertEquals(40, split.fingerprint.files.size)
        assertTrue(fake.peak <= 3)
    }
    @Test fun cappedPrefetchIsByteBoundedAndRetainsOnlyItsOwnFilePrefixes() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 6, untrackedCount = 0, syntheticLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); fake.clear()
        val files = reader.prefetch(probe, probe.list.files)
        assertTrue(fake.returnedPatchBytes <= 512 * 1024)
        assertEquals(6, files.size); assertEquals(6, fake.calls.size)
        assertTrue(fake.calls.all { it.checked }); assertEquals(2, fake.peak)
        files.forEach { (path, loaded) -> assertEquals(path, loaded.file.path); assertNotNull(loaded.nextOffset) }
    }
    @Test fun initialListAppearsWithinThreeWavesThenPrefetchIsValidatedBeforePublication() = runTest {
        val fake = ChangesetDelayedExec()
        val controller = controller(fake, ChangesetReviewState(branches = branches(fake)))
        val start = currentTime; controller.visible(true)
        until { controller.state.value.page == ChangesetPage.Ready }
        assertTrue(currentTime - start <= 160)
        assertEquals(6, controller.state.value.summaries.size)
        assertTrue(controller.state.value.loaded.isEmpty())
        until { controller.state.value.loaded.size == 6 && fake.inFlight == 0 }
        assertEquals(5, fake.calls.count { it.operation == "diff" && it.checked })
        assertEquals(1, fake.calls.count { it.operation == "untrackedDiff" })
        assertEquals(1, fake.calls.count { it.operation == "locate" })
        assertEquals(12, fake.calls.size); assertEquals(3, fake.peak)
        fake.clear()
        controller.openFile(fake.paths.first()) // State changes synchronously, without advancing the dispatcher.
        assertNotNull(controller.state.value.current)
        assertNotNull(controller.state.value.current!!.rowCache)
        assertSame(controller.state.value.current!!.rowCache!!.rows,
            changesetRenderRows(controller.state.value.current!!, false, emptySet()).rows)
        assertTrue(fake.calls.isEmpty()); runCurrent(); assertTrue(fake.calls.isEmpty())
        controller.visible(false)
    }
    @Test fun unchangedPollUsesOneBatchedProbeAndDoesNotPublishRowsAgain() = runTest {
        val fake = ChangesetDelayedExec(); val initial = accepted(fake); var saves = 0
        val controller = controller(fake, initial) { saves++ }; show(controller, fake)
        controller.retry(); until { fake.calls.size == 6 && fake.inFlight == 0 }
        assertSame(initial, controller.state.value); assertEquals(0, saves)
        assertFalse(fake.calls.any { it.operation in setOf("diff", "diffs", "untrackedDiff", "content") })
        controller.visible(false)
    }
    @Test fun successfulPollDelayTracksDurationAndListPages() {
        assertEquals(1_500L, changesetPollDelay(1_500, 100, 1))
        assertEquals(12_000L, changesetPollDelay(1_500, 4_000, 1))
        assertEquals(30_000L, changesetPollDelay(1_500, 25_000, 1))
        assertEquals(75_000L, changesetPollDelay(1_500, 25_000, 6))
        assertEquals(120_000L, changesetPollDelay(1_500, 90_000, 6))
    }
    @Test fun stableTimerOnlyChecksMetadataEvenWithACollapsedSelection() = runTest {
        val fake = ChangesetDelayedExec(generated = true)
        val controller = controller(fake, accepted(fake).copy(file = fake.paths.first(), agentCenter = true))
        show(controller, fake)
        until { fake.completed.count { it.operation == "pollStamp" } == 2 }
        assertTrue(fake.calls.any { it.operation == "fingerprints" })
        fake.clear()
        until { fake.completed.isNotEmpty() }
        assertEquals(listOf("pollStamp"), fake.calls.map { it.operation })
        fake.clear()
        fake.version++
        until { controller.state.value.probe?.hashes?.get(fake.paths.first())?.contentEquals(fake.hash()) == true && fake.inFlight == 0 }
        assertTrue(fake.calls.any { it.operation == "fingerprints" })
        controller.turnEnded()
        runCurrent()
        assertEquals("locate", fake.calls.last().operation)
        controller.visible(false)
    }
    @Test fun unavailableStampUsesTheExactReaderWithoutRetryingEveryTick() = runTest {
        val fake = ChangesetDelayedExec()
        val controller = controller(fake, accepted(fake))
        show(controller, fake)
        fake.failOperation = "pollStamp"
        fun exactReadCompleted() = fake.completed.any { it.operation == "fingerprints" } && fake.inFlight == 0
        until { exactReadCompleted() }
        assertTrue(fake.calls.any { it.operation == "pollStamp" })
        fake.clear()
        until { exactReadCompleted() }
        assertFalse(fake.calls.any { it.operation == "pollStamp" })
        assertFalse(controller.state.value.error)
        controller.visible(false)
    }
    @Test fun ordinaryFifteenHundredLineFileOpensWithExactlyOneCheckedCommand() = runTest {
        val fake = ChangesetDelayedExec(changedLines = 1500)
        val controller = controller(fake, accepted(fake)); show(controller, fake)
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
        assertEquals(listOf("diff"), fake.calls.map { it.operation }); assertTrue(fake.calls.single().checked)
        controller.visible(false)
    }
    @Test fun explicitlyDisabledCheckedAcceptanceKeepsTheCompatibilityProbePath() = runTest {
        val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake), stable = false)
        show(controller, fake)
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
        assertEquals(13, fake.calls.size); assertEquals(2, fake.calls.count { it.operation == "locate" })
        assertFalse(fake.calls.any { it.checked }); controller.visible(false)
    }
    @Test fun checkedOpenDoesNotQueueBehindAnInFlightPollAndAllLanesShareThreePermits() = runTest {
        val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
        fake.holdLocatesAfter = 0; controller.retry(); until { fake.inFlight == 1 }
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
        assertTrue(fake.calls.any { it.checked }); assertEquals(1, fake.inFlight); assertTrue(fake.peak <= 3)
        fake.locateGate.complete(Unit); controller.visible(false)
    }
    @Test fun checkedOpenDoesNotQueueBehindPrefetchOrGetOverwrittenByItsPoll() = runTest {
        val fake = ChangesetDelayedExec(untrackedCount = 0); fake.holdPrefetch = true
        val controller = controller(fake, ChangesetReviewState(branches = branches(fake)))
        controller.visible(true); until { fake.inFlight == 2 && fake.calls.count { it.checked } == 2 }
        controller.openFile(fake.paths.last()); until { controller.state.value.current != null && !controller.state.value.busy }
        val selected = controller.state.value.current
        assertEquals(3, fake.peak)
        assertEquals(2, fake.inFlight) // Both prefetch commands remain blocked while the selected file is visible.
        fake.diffGate.complete(Unit); until { fake.inFlight == 0 }
        assertSame(selected, controller.state.value.current); assertTrue(fake.peak <= 3)
        controller.visible(false)
    }
    @Test fun checkedReadCanValidateAgainstANewerPollSnapshotRatherThanItsStartingSnapshot() = runTest {
        val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
        fake.holdChecked = true; controller.openFile(fake.paths.first())
        until { fake.calls.any { it.checked } }
        fake.version = 1; controller.retry()
        until { controller.state.value.probe!!.hashes.values.first().contentEquals(fake.hash()) }
        val accepted = controller.state.value.probe
        val locates = fake.calls.count { it.operation == "locate" }
        fake.checkedGate.complete(Unit)
        until { !controller.state.value.busy && fake.inFlight == 0 }
        assertSame(accepted, controller.state.value.probe)
        assertEquals(locates, fake.calls.count { it.operation == "locate" })
        assertTrue(controller.state.value.current!!.file.hunks.flatMap { it.lines }.any { it.content.text == "new-B" })
        assertTrue(fake.peak <= 3); controller.visible(false)
    }
    @Test fun modeRequestsDuringAnOpenAreUpgradedAfterTheFirstRead() = runTest {
        for (gap in listOf(false, true)) {
            val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
            controller.openFile(fake.paths.first()); until { fake.calls.any { it.checked } }
            if (gap) controller.expandGap("gap") else controller.full()
            until { controller.state.value.current?.full != null && !controller.state.value.busy }
            assertEquals(4, fake.calls.size)
            assertEquals(2, fake.calls.count { it.operation == "content" }); assertTrue(fake.peak <= 3)
            controller.visible(false)
        }
    }
    @Test fun staleHeadSignatureAndMidReadMutationDiscardTheCheckedRowsAndRecoverFromAFreshProbe() = runTest {
        for (mutation in listOf("head", "signature", "during")) {
            val fake = ChangesetDelayedExec(); val initial = accepted(fake)
            val publications = mutableListOf<ChangesetReviewState>()
            val controller = controller(fake, initial) { publications += it }; show(controller, fake)
            when (mutation) { "head" -> fake.head = "c".repeat(40); "signature" -> fake.version = 1 }
            if (mutation == "during") fake.onCompleted = { if (it.checked) fake.version = 1 }
            controller.openFile(fake.paths.first())
            until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
            assertEquals("diff", fake.calls.first().operation); assertTrue(fake.calls.first().checked)
            assertTrue(fake.calls.drop(1).any { it.operation == "locate" })
            assertTrue(publications.filter { it.current != null }.all { it.probe?.repository?.head == fake.head })
            if (mutation != "head") assertTrue(controller.state.value.current!!.file.hunks.flatMap { it.lines }.any { it.content.text == "new-B" })
            assertTrue(fake.peak <= 3); controller.visible(false)
        }
    }
    @Test fun changedBThatRevertsToANeverPublishesBUnderAsFingerprint() = runTest {
        val fake = ChangesetDelayedExec(); val initial = accepted(fake)
        val publications = mutableListOf<ChangesetReviewState>()
        val controller = controller(fake, initial) { publications += it }; show(controller, fake)
        fake.version = 1; fake.onCompleted = { if (it.checked) fake.version = 0 }
        controller.openFile(fake.paths.first())
        until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertTrue(publications.flatMap { it.current?.file?.hunks.orEmpty() }.flatMap { it.lines }.none { it.content.text == "new-B" })
        assertEquals(initial.probe!!.fingerprint, controller.state.value.probe!!.fingerprint)
        assertTrue(fake.calls.drop(1).any { it.operation == "locate" }); controller.visible(false)
    }
    @Test fun aReadFailureMakesTheNextAttemptProbeFreshWithoutPostponingPolling() = runTest {
        val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
        fake.failOperation = "diff"; controller.openFile(fake.paths.first())
        until { controller.state.value.error }; fake.failOperation = null
        until { controller.state.value.current != null && fake.inFlight == 0 }
        assertTrue(fake.calls.drop(1).any { it.operation == "locate" }); assertFalse(controller.state.value.error)
        controller.visible(false)
    }
    @Test fun fullFileAndGapContentsBeginInTheSameWaveAsTheCheckedPatch() = runTest {
        for (gap in listOf(false, true)) {
            val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
            controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
            fake.clear()
            if (gap) controller.expandGap("gap") else controller.full()
            until { controller.state.value.current?.full != null && !controller.state.value.busy }
            assertEquals(setOf("diff", "content"), fake.calls.map { it.operation }.toSet())
            assertEquals(3, fake.calls.size); assertEquals(3, fake.peak)
            assertTrue(fake.events.take(3).all { it.first == "start" })
            fake.clear(); controller.expandGap("another-gap"); runCurrent(); assertTrue(fake.calls.isEmpty())
            controller.visible(false)
        }
    }
    @Test fun contentsFromAnotherChannelAreNotVouchedForByPatchEvidence() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null)
        val read = reader.read(probe, probe.list.files.first(), true)
        assertEquals(ChangesetCheckedValidation.Unverifiable, changesetCheckedValidation(read, probe))
        assertEquals(ChangesetCheckedValidation.Accepted, changesetCheckedValidation(read, probe, stableInterpretation = true))
        assertEquals(ChangesetCheckedValidation.Changed, changesetCheckedValidation(read.copy(loaded = read.loaded.copy(new = "unrelated B\n".encodeToByteArray())), probe, stableInterpretation = true))
        assertEquals(ChangesetCheckedValidation.Changed, changesetCheckedValidation(read.copy(evidence = read.evidence.copy(headAfter = "c".repeat(40))), probe, stableInterpretation = true))
        assertEquals(ChangesetCheckedValidation.Changed, changesetCheckedValidation(read.copy(evidence = read.evidence.copy(after = "changed\n".encodeToByteArray())), probe, stableInterpretation = true))
        assertEquals(ChangesetCheckedValidation.Changed, changesetCheckedValidation(read.copy(loaded = read.loaded.copy(
            file = read.loaded.file.copy(newPath = ChangesetBytes("wrong.kt")))), probe, stableInterpretation = true))
    }
    @Test fun fortyThousandLinesAppendInOrderWithUniqueRowsAndStableViewportAnchor() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, changedLines = 40000, syntheticLines = 40000)
        val initial = accepted(fake)
        val controller = controller(fake, initial)
        fake.clear(); controller.visible(true); until { fake.calls.size == 5 && fake.inFlight == 0 }; fake.clear()
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
        assertEquals(1, fake.calls.size)
        val line = controller.state.value.current!!.file.hunks.first().lines.last()
        controller.viewport(line, 17)
        val anchor = controller.state.value.viewport
        val snapshotVersion = controller.state.value.snapshotVersion
        var pageCount = 1
        while (controller.state.value.current!!.nextOffset != null) {
            val prior = controller.state.value.current!!
            controller.loadMore(); until { controller.state.value.current!!.pageCount > prior.pageCount && !controller.state.value.loadingMore }
            val after = controller.state.value.current!!
            assertEquals(prior.changes.rows, after.changes.rows.take(prior.changes.rows.size))
            assertEquals(anchor, controller.state.value.viewport); assertEquals(17, controller.state.value.viewportOffset)
            assertEquals(snapshotVersion, controller.state.value.snapshotVersion); pageCount++
        }
        val loaded = controller.state.value.current!!
        assertTrue(loaded.file.complete); assertFalse(loaded.limited)
        assertEquals(40000, loaded.file.hunks.sumOf { it.lines.size })
        assertEquals(20000, loaded.file.hunks.size)
        loaded.file.hunks.forEachIndexed { index, hunk ->
            assertEquals(listOf("old-$index", "new-$index"), hunk.lines.map { it.content.text })
            assertEquals(index * 10L + 1, hunk.lines[0].oldLine)
            assertEquals(index * 10L + 1, hunk.lines[1].newLine)
            assertEquals("${loaded.file.id}:ph:$index", hunk.id)
        }
        assertEquals(loaded.changes.rows.size, loaded.changes.rows.map { it.line?.id ?: it.hunkID }.toSet().size)
        val pages = fake.calls.filter { it.operation == "diff" }
        assertEquals(pageCount, pages.size); assertTrue(pages.all { it.checked })
        assertEquals(pages.map { it.offset }.sorted(), pages.map { it.offset })
        controller.visible(false)
    }
    @Test fun unverifiableConflictEvidenceAlwaysUsesTheFullReadPath() = runTest {
        val fake = ChangesetDelayedExec(conflict = true); val controller = controller(fake, accepted(fake)); show(controller, fake)
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertEquals("diff", fake.calls.first().operation)
        assertTrue(fake.calls.first().checked)
        assertTrue(fake.calls.drop(1).any { it.operation == "locate" }); controller.visible(false)
    }
    @Test fun generatedFilesStillWaitForShowDiff() = runTest {
        val fake = ChangesetDelayedExec(generated = true); val controller = controller(fake, accepted(fake)); show(controller, fake)
        controller.openFile(fake.paths.first()); runCurrent(); assertTrue(fake.calls.isEmpty())
        controller.expand(); until { controller.state.value.current != null && !controller.state.value.busy }
        assertEquals(1, fake.calls.size); controller.visible(false)
    }
    @Test fun entrySummaryOverlapsIndependentReadsAndBatchesUntrackedNumstats() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake)
        val repository = reader.locate(fake.root); fake.clear(); val start = currentTime
        assertEquals(6, reader.summary(repository).files.size)
        assertEquals(80L, currentTime - start); assertEquals(3, fake.peak)
        assertEquals(listOf("worktrees", "status", "numstat", "untrackedNumstats"), fake.calls.map { it.operation })
    }
    @Test fun comparisonStillUsesPinnedCommitsAndItsCache() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake)
        val first = reader.probe(fake.root, "refs/heads/main")
        assertEquals(7, fake.calls.size); assertEquals(fake.base, first.comparison?.base)
        assertFalse(fake.calls.any { it.operation in setOf("status", "fingerprints", "untrackedNumstats") })
        fake.clear(); fake.version++
        assertEquals(first.fingerprint, reader.probe(fake.root, "refs/heads/main").fingerprint)
        assertEquals(listOf("locate", "worktrees", "branches", "numstat"), fake.calls.map { it.operation })
    }
    @Test fun identicalSuccessfulPollClearsAnErrorAndRestoresRemovedAvailability() = runTest {
        for (page in listOf(ChangesetPage.Ready, ChangesetPage.Removed)) {
            val fake = ChangesetDelayedExec(); val initial = accepted(fake).copy(page = page, error = true)
            val controller = controller(fake, initial); show(controller, fake)
            assertFalse(controller.state.value.error); assertEquals(ChangesetPage.Ready, controller.state.value.page)
            assertSame(initial.probe, controller.state.value.probe)
            assertSame(initial.loaded, controller.state.value.loaded)
            assertEquals(initial.snapshotVersion, controller.state.value.snapshotVersion)
            controller.visible(false)
        }
    }
    @Test fun unchangedPollClearsASelectionForAFileThatIsNoLongerListed() = runTest {
        val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
        controller.openFile(ChangesetBytes("gone.kt")); runCurrent(); controller.retry()
        until { fake.calls.size == 6 && fake.inFlight == 0 }
        assertNull(controller.state.value.file); assertFalse(controller.state.value.error); controller.visible(false)
    }
    @Test fun branchMenuQueriesOverlapAndMissingDefaultIsTolerated() = runTest {
        for (missing in listOf(false, true)) {
            val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake).copy(branches = emptyList()))
            show(controller, fake); if (missing) fake.failOperation = "defaultBranch"
            controller.loadBranches(); until { controller.state.value.branches.isNotEmpty() && fake.inFlight == 0 }
            assertEquals(listOf("start", "start"), fake.events.take(2).map { it.first })
            assertEquals(if (missing) null else "refs/heads/main", controller.state.value.defaultBranch)
            assertFalse(controller.state.value.error); controller.visible(false)
        }
    }
    @Test fun failingOptionalContentsKeepTheDiffAndJoinTheContentSiblings() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null); fake.clear(); fake.failOperation = "content"
        val result = reader.read(probe, probe.list.files.first(), true)
        assertTrue(result.contentsFailed); assertNull(result.loaded.full)
        assertTrue(result.loaded.changes.rows.isNotEmpty()); assertEquals(0, fake.inFlight)
        assertTrue(fake.peak <= 3)
    }
    @Test fun cancellingProbeOrFullReadJoinsEveryCommandChild() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake)
        val probe = async { reader.probe(fake.root, null) }; until { fake.inFlight == 3 }
        probe.cancelAndJoin(); assertEquals(0, fake.inFlight)
        val accepted = reader.probe(fake.root, null); fake.clear()
        val read = async { reader.read(accepted, accepted.list.files.first(), true) }
        until { fake.inFlight == 3 }; read.cancelAndJoin(); assertEquals(0, fake.inFlight)
    }
    @Test fun cappedContentsSettleUntilAnExplicitRetryAndFullCanStillExit() = runTest {
        val fake = ChangesetDelayedExec(); val controller = controller(fake, accepted(fake)); show(controller, fake)
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
        fake.clear(); fake.cappedContents = true; controller.full()
        until { fake.paths.first() in controller.state.value.fullUnavailable && !controller.state.value.busy && fake.inFlight == 0 }
        assertTrue(controller.state.value.current!!.contentsAttempted)
        assertEquals(2, fake.calls.count { it.operation == "content" })
        fake.clear(); advanceTimeBy(1600)
        until { fake.calls.size >= 6 && fake.inFlight == 0 }
        assertFalse(fake.calls.any { it.operation == "content" || it.checked })
        assertTrue(controller.state.value.full)
        fake.clear(); fake.cappedContents = false; controller.retry()
        until { controller.state.value.current?.full != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertEquals(2, fake.calls.count { it.operation == "content" })
        assertFalse(fake.paths.first() in controller.state.value.fullUnavailable)
        controller.visible(false)
        val capped = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope,
            controller.state.value.copy(full = true, fullUnavailable = setOf(fake.paths.first())), worker = StandardTestDispatcher(testScheduler))
        capped.full(); assertFalse(capped.state.value.full)
        capped.full(); assertFalse(capped.state.value.full) // Settled attempt cannot be retried by toggling modes.
    }
    @Test fun anAcceptedAttributeChangeClearsEveryCachedPageAndDoesNotRepublishAnOldInterpretation() = runTest {
        val fake = ChangesetDelayedExec(changedLines = 1500)
        val initial = accepted(fake); val controller = controller(fake, initial); show(controller, fake)
        controller.openFile(fake.paths.first()); until { controller.state.value.current != null && !controller.state.value.busy }
        val old = controller.state.value.current
        fake.clear(); fake.holdChecked = true
        controller.openFile(fake.paths[1]); until { fake.calls.any { it.checked } }
        fake.attributeVersion = 1; controller.retry()
        until { controller.state.value.probe!!.list.files.any { it.path.text == "nested/.gitattributes" } }
        assertTrue(controller.state.value.loaded.isEmpty())
        fake.checkedGate.complete(Unit)
        until { controller.state.value.current != null && !controller.state.value.busy && fake.inFlight == 0 }
        assertNotSame(old, controller.state.value.current)
        assertNotSame(old, controller.state.value.loaded[fake.paths.first()])
        assertTrue(fake.calls.count { it.checked && it.path == fake.paths[1] } >= 2)
        controller.visible(false)
    }
    @Test fun selectedRefreshPublishesBeforeBlockedBackgroundPrefetchAndSharesReadOwnership() = runTest {
        val fake = ChangesetDelayedExec(untrackedCount = 0)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val path = fake.paths.last()
        val initial = ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, branches = branches(fake), file = path,
            loaded = mapOf(path to reader.validatedRead(probe, probe.list.files.single { it.path == path }, false).loaded))
        val controller = controller(fake, initial)
        fake.clear(); controller.visible(true); until { fake.calls.size == 5 && fake.inFlight == 0 }
        fake.clear(); fake.version = 1; fake.holdPrefetch = true; controller.retry()
        until { controller.state.value.current?.file?.hunks?.flatMap { it.lines }?.any { it.content.text == "new-B" } == true }
        val visible = controller.state.value.current
        until { fake.inFlight == 2 }
        controller.openFile(path); runCurrent()
        assertSame(visible, controller.state.value.current)
        assertEquals(1, fake.calls.count { it.checked && it.path == path })
        fake.diffGate.complete(Unit); until { fake.inFlight == 0 }
        assertSame(visible, controller.state.value.current)
        controller.visible(false)
    }
    @Test fun contentsUpgradeKeepsAllPreviouslyValidatedPages() = runTest {
        val fake = ChangesetDelayedExec(syntheticLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); val summary = probe.list.files.first()
        val first = reader.validatedRead(probe, summary, false).loaded
        val second = reader.validatedRead(probe, summary, false, previous = first).loaded
        assertEquals(2, second.pageCount); assertNotNull(second.nextOffset)
        fake.cappedContents = true
        val upgraded = reader.validatedRead(probe, summary, true, retaining = second).loaded
        assertEquals(second.pageCount, upgraded.pageCount)
        assertSame(second.file, upgraded.file); assertSame(second.changes, upgraded.changes)
        assertEquals(second.nextOffset, upgraded.nextOffset); assertTrue(upgraded.contentsAttempted)
        assertNull(upgraded.full)
        fake.clear()
        val next = reader.validatedRead(probe, summary, true, previous = upgraded).loaded
        assertTrue(next.contentsAttempted)
        assertFalse(fake.calls.any { it.operation == "content" })
        assertEquals(upgraded.pageCount + 1, next.pageCount)
    }

    @Test fun fingerprintsStartBeforeUnrelatedWorktreeDiscoveryIncludingMixedTrackedLists() = runTest {
        for (untracked in listOf(0, 1)) {
            val fake = ChangesetDelayedExec(untrackedCount = untracked)
            val expected = ChangesetReader(fake).probe(fake.root, null).fingerprint
            fake.clear(); fake.holdWorktrees = true
            val pending = async { ChangesetReader(fake).probe(fake.root, null) }
            until { fake.completed.any { it.operation == "fingerprints" } }
            assertFalse(pending.isCompleted)
            assertFalse(fake.completed.any { it.operation == "worktrees" })
            assertTrue(fake.calls.first { it.operation == "fingerprints" }.paths.none { it in fake.paths.takeLast(untracked) })
            fake.worktreeGate.complete(Unit)
            assertEquals(expected, pending.await().fingerprint)
            assertTrue(fake.peak <= 3)
        }
    }

    @Test fun independentFingerprintChunksRunConcurrentlyAndAssembleInCanonicalOrder() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 96, untrackedCount = 0)
        val expected = ChangesetReader(fake, SharedChangesetReview.MAXIMUM_PATHS).probe(fake.root, null).fingerprint
        val fingerprintPaths = fake.calls.filter { it.operation == "fingerprints" }.map { it.paths }
        fake.clear()
        fake.latency = { call -> if (call.operation == "fingerprints" && call.paths == fingerprintPaths.first()) 120L else 40L }
        val start = currentTime
        val probe = ChangesetReader(fake, SharedChangesetReview.MAXIMUM_PATHS).probe(fake.root, null)
        assertEquals(200L, currentTime - start) // locate + metadata + slowest independent chunk
        assertEquals(3, fake.peak)
        assertEquals(7, fake.calls.size)
        assertEquals(expected, probe.fingerprint)
        val completed = fake.completed.filter { it.operation == "fingerprints" }.map { it.paths }
        assertEquals(fingerprintPaths.first(), completed.last())
        assertEquals(fake.paths.sortedBy { it.text }, probe.fingerprint.files.map { it.path })
    }

    @Test fun fullToChangesCapturesTheViewportWithoutAReadOrSynchronousGapScan() = runTest {
        val fake = ChangesetDelayedExec()
        val initial = accepted(fake).copy(full = true,
            viewport = ChangesetAnchor(path = fake.paths.first(), startLine = 90, endLine = 90, quotedLines = listOf(ChangesetBytes("context"))))
        val controller = controller(fake, initial)
        fake.clear()
        controller.full()
        assertFalse(controller.state.value.full)
        assertEquals(initial.viewport, controller.state.value.protectedViewport)
        assertTrue(fake.calls.isEmpty())
        controller.full()
        assertTrue(controller.state.value.full)
        assertNull(controller.state.value.protectedViewport)
    }

}
