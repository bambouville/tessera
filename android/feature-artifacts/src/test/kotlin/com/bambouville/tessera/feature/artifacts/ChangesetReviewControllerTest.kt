package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.design.ChangesetReviewDelivery

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetReviewControllerTest {
    @Before fun nativeCore() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    @Test fun invalidRestoredCommentIsNotReportedAsOversizedDuringAdmission() = runTest {
        val fake = ChangesetCannedExec()
        val base = fake.state()
        val anchor = checkNotNull(changesetSelection(base.current!!.file, base.current!!.file.hunks.single().lines.first()))
        val invalid = ChangesetDraft(ChangesetComment("restored", anchor.copy(startLine = 0), "old"))
        val initial = base.copy(drafts = listOf(invalid), selection = anchor, composer = true, composerText = "new comment")
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        controller.addComment(); runCurrent()
        assertFalse(controller.state.value.reviewTooLarge)
        assertEquals("invalid", controller.state.value.reviewFailure)
        assertEquals(1, controller.state.value.drafts.size)
        assertTrue(controller.state.value.composer)
    }
    @Test fun noAgentSubmissionSupportsNoteOnlyAndDisablesEmptyReview() = runTest {
        val fake = ChangesetCannedExec()
        val initial = fake.state().copy(drafts = emptyList(), overall = "", agents = emptyList(), agentId = null)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        val prepared = controller.submission()!!
        assertNull(prepared.recipientId)
        assertEquals("empty", controller.reviewPreview(prepared).failure)
        val noteOnly = prepared.withOverall("please check this")
        val preview = controller.reviewPreview(noteOnly)
        assertNull(preview.failure)
        val json = org.json.JSONObject(preview.text!!)
        assertEquals(0, json.getJSONArray("comments").length())
        assertTrue(json.getString("overallComment").endsWith("please check this"))
        assertEquals("empty", controller.reviewPreview(noteOnly.withOverall(" \n")).failure)
        assertEquals(0, fake.writes)
    }
    @Test fun sharedRefreshDetectsEqualCountContentChangesAndRetainsFingerprintOnFailure() {
        val path = ChangesetBytes("a")
        val old = SharedChangesetReview.fingerprint("scope", byteArrayOf(), byteArrayOf(), listOf(SharedChangesetReview.fileFingerprint(path, byteArrayOf(), byteArrayOf(), "old".encodeToByteArray())), true)
        val new = SharedChangesetReview.fingerprint("scope", byteArrayOf(), byteArrayOf(), listOf(SharedChangesetReview.fileFingerprint(path, byteArrayOf(), byteArrayOf(), "new".encodeToByteArray())), true)
        val state = ChangesetRefreshState(fingerprint = old)
        val changed = SharedChangesetReview.refresh(state, 10, true, new)
        assertEquals(listOf(path), changed.fetchPaths)
        assertFalse(SharedChangesetReview.accepts(old, new))
        val failed = SharedChangesetReview.refresh(state, 10, true, failed = true)
        assertEquals(old, failed.state.fingerprint); assertTrue(failed.delayMillis >= 1500)
        assertTrue(SharedChangesetReview.refresh(state.copy(wasVisible = false), 10, true).probeContents)
    }
    @Test fun comparisonUsesPinnedCommitDiffAndExcludesWorkingCopyHashes() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        val comparison = ChangesetReader(fake).probe(fake.root, "refs/heads/main")
        assertEquals(fake.base, comparison.comparison?.base); assertEquals(fake.head, comparison.comparison?.tip)
        assertEquals(1, comparison.list.files.size); assertTrue(comparison.list.complete)
        val reader = ChangesetReader(fake)
        reader.probe(fake.root, "refs/heads/main")
        val swapped = reader.probe(fake.root, "refs/heads/main", true)
        assertEquals(fake.chosen, swapped.comparison?.tip)
        assertTrue(swapped.comparison!!.swapped)
        assertEquals(fake.chosenPath, swapped.list.files.single().path)
        assertNotEquals(comparison.fingerprint.scope, swapped.fingerprint.scope)
        val loaded = reader.read(swapped, swapped.list.files.single(), full = true)
        assertEquals(fake.chosen, loaded.request.revision)
        assertArrayEquals(fake.new, loaded.loaded.new)
        for (request in listOf(
            ChangesetCommandRequest("mergeBase", fake.root, base = fake.head, revision = fake.chosen),
            ChangesetCommandRequest("commitCount", fake.root, base = fake.base, revision = fake.chosen),
            changesetListRequest(ChangesetCommandRequest("numstat", fake.root, base = fake.base, revision = fake.chosen)),
            ChangesetCommandRequest("content", fake.root, path = fake.chosenPath, revision = fake.chosen))) {
            assertTrue(fake.commands.contains(SharedChangesetReview.command(request).shell))
        }
        assertFalse(fake.commands.any { it == SharedChangesetReview.command(ChangesetCommandRequest("content", fake.root, path = fake.path)).shell })
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope,
            ChangesetReviewState(probe = swapped, compareRef = "refs/heads/main", compareSwapped = true), worker = StandardTestDispatcher(testScheduler))
        val document = controller.document()!!
        assertEquals(fake.chosen, document.compareTip); assertEquals(true, document.compareSwapped)
        assertEquals("refs/heads/main", document.compareBranch)
    }
    @Test fun comparisonProbesResolveOnlyTheSelectedRefEvenWhenTheBranchMenuIsCapped() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Comparing)
        fake.prepare()
        val ref = "refs/heads/main"
        val exact = SharedChangesetReview.command(ChangesetCommandRequest("branches", fake.root, revision = ref)).shell
        val broad = "refs/heads/ refs/remotes/"
        val many = (1..2200).joinToString("") { "refs/heads/another-$it\u0000${"a".repeat(40)}\u0000\u0000\n" }.encodeToByteArray()
        val selected = "$ref\u0000${fake.chosen}\u0000\u0000\n\nTESSERA_CHANGESET_EXIT:0\n".encodeToByteArray()
        var exactReads = 0
        var broadReads = 0
        val exec = com.bambouville.tessera.files.ChangesetExec { shell, limit ->
            when {
                shell == exact -> { exactReads++; com.bambouville.tessera.files.ChangesetExecResult(selected, byteArrayOf(), 0) }
                broad in shell -> { broadReads++; com.bambouville.tessera.files.ChangesetExecResult(many.copyOf(limit), byteArrayOf(), 0) }
                else -> fake.run(shell, limit)
            }
        }
        val reader = ChangesetReader(exec)
        val first = reader.probe(fake.root, ref)
        assertEquals(ref, first.comparison?.ref)
        assertEquals(first.fingerprint, reader.probe(fake.root, ref).fingerprint)
        assertEquals(2, exactReads)
        assertEquals(0, broadReads)
        val menu = reader.branches(fake.root)
        assertTrue(menu.isNotEmpty())
        assertTrue(menu.none { it.ref == ref })
        assertEquals(2, broadReads)
    }

    @Test fun swappedFallbackKeepsTheChosenRange() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Submodule); fake.prepare()
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, "refs/heads/main", true)
        val summary = probe.list.files.single()
        val checked = reader.read(probe, summary, full = false)
        val unverifiable = checked.copy(evidence = checked.evidence.copy(before = ByteArray(8193)))
        assertEquals(ChangesetCheckedValidation.Unverifiable, changesetCheckedValidation(unverifiable, probe, true))
        val loaded = reader.validatedRead(probe, summary, full = false, checkedRead = unverifiable)
        assertEquals(fake.chosen, loaded.request.revision)
        assertEquals(probe.fingerprint, loaded.fallbackFingerprint)
    }
    @Test fun failedComparisonKeepsItsBranchAndReturnsToTheWorkingCopy() = runTest {
        val fake = ChangesetCannedExec()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, fake.state(),
            worker = StandardTestDispatcher(testScheduler))
        fun settle(done: () -> Boolean) {
            repeat(1000) { runCurrent(); if (done()) return; advanceTimeBy(10) }
            fail("controller did not settle")
        }
        controller.visible(true)
        settle { controller.state.value.probe != null }
        // A branch deleted since the list loaded (or one with no merge base):
        // the comparison read fails.
        controller.compare("refs/heads/deleted")
        // Loading, not an empty page that reads as "no changes".
        assertEquals(ChangesetPage.Loading, controller.state.value.page)
        settle { controller.state.value.page == ChangesetPage.Failed }
        // The screen draws its header from compareRef, so swap and the way
        // back stay; returning reads the working copy again.
        assertEquals("refs/heads/deleted", controller.state.value.compareRef)
        assertNull(controller.state.value.probe)
        controller.compare(null)
        settle { controller.state.value.page == ChangesetPage.Ready && controller.state.value.probe != null }
        assertNull(controller.state.value.compareRef)
        assertNull(controller.state.value.probe?.comparison)
        controller.visible(false)
    }
    @Test fun swapInvalidatesDraftsAndComposerAndClearsThePreviousFiles() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated)
        val saved = fake.state()
        val anchor = saved.drafts.single().comment.anchor
        val initial = saved.copy(compareRef = "refs/heads/main", drafts = saved.drafts.map { it.copy(outdated = false) },
            composer = true, selection = anchor, composerText = "keep my quote")
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        controller.compare("refs/heads/main", true)
        assertTrue(controller.state.value.compareSwapped)
        assertTrue(controller.state.value.drafts.all { it.outdated })
        assertTrue(controller.state.value.selectionOutdated)
        assertEquals("keep my quote", controller.state.value.composerText)
        assertTrue(controller.state.value.loaded.isEmpty())
        assertNull(controller.state.value.probe)
    }
    @Test fun hiddenFileOpenAndRetryNeverReadTheTransport() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state(); val baseline = fake.reads
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.openFile(fake.path); controller.retry(); runCurrent()
        assertEquals(baseline, fake.reads)
        controller.visible(true); runCurrent(); assertTrue(fake.reads > baseline)
        controller.visible(false); val hidden = fake.reads
        controller.openFile(fake.path); controller.retry(); advanceTimeBy(60000); runCurrent()
        assertEquals(hidden, fake.reads)
    }
    @Test fun revealingTheRestoredFileAndChangingLayoutKeepItsComposerAndViewport() = runTest {
        val fake = ChangesetCannedExec()
        val base = fake.state()
        val quote = changesetSelection(base.current!!.file, base.current!!.file.hunks.single().lines.first())!!
        val initial = base.copy(selection = quote, composer = true, composerText = "unfinished",
            selectionOutdated = true, viewport = quote, viewportOffset = 17)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope,
            initial, worker = StandardTestDispatcher(testScheduler))
        controller.openFile(fake.path)
        // Only the derived Next Change index fills in; the restored state stays.
        assertEquals(initial.copy(lastTargetByFile = controller.state.value.lastTargetByFile), controller.state.value)
        assertEquals(initial.targets.lastOrNull(), controller.state.value.lastTargetByFile[0])
        controller.full()
        assertEquals(quote, controller.state.value.selection)
        assertEquals("unfinished", controller.state.value.composerText)
        assertTrue(controller.state.value.composer)
        assertTrue(controller.state.value.selectionOutdated)
        assertEquals(quote, controller.state.value.viewport)
        assertEquals(17, controller.state.value.viewportOffset)
        controller.openFile(ChangesetBytes("another.kt"))
        assertNull(controller.state.value.selection); assertNull(controller.state.value.viewport)
        assertFalse(controller.state.value.composer); assertEquals("", controller.state.value.composerText)
        assertEquals(0, controller.state.value.viewportOffset)
        // The unsent comment was parked with its file, not discarded.
        assertEquals("unfinished", controller.state.value.parked[fake.path]?.text)
        controller.openFile(fake.path)
        assertTrue(controller.state.value.composer)
        assertEquals("unfinished", controller.state.value.composerText)
        assertEquals(quote, controller.state.value.selection)
        assertTrue(controller.state.value.selectionOutdated)
        assertTrue(controller.state.value.parked.isEmpty())
    }
    @Test fun aBlankComposerIsNotParkedWhenSwitchingFiles() = runTest {
        val fake = ChangesetCannedExec()
        val base = fake.state()
        val quote = changesetSelection(base.current!!.file, base.current!!.file.hunks.single().lines.first())!!
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope,
            base.copy(selection = quote, composer = true, composerText = "   "), worker = StandardTestDispatcher(testScheduler))
        controller.openFile(ChangesetBytes("another.kt"))
        assertTrue(controller.state.value.parked.isEmpty())
        controller.openFile(fake.path)
        assertFalse(controller.state.value.composer); assertEquals("", controller.state.value.composerText)
    }

    @Test fun backWalksComposerThenFileThenOverviewAndReadOnlyIgnoresLines() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.selectLine(initial.current!!.file.hunks.single().lines.last())
        assertTrue(controller.state.value.composer)
        assertTrue(controller.back()); assertFalse(controller.state.value.composer)
        assertTrue(controller.back()); assertNull(controller.state.value.file); assertFalse(controller.back())
        val readOnly = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial.copy(agentCenter = false), worker = StandardTestDispatcher(testScheduler))
        readOnly.selectLine(initial.current!!.file.hunks.single().lines.first()); assertNull(readOnly.state.value.selection)
    }
    @Test fun explicitCancelClearsTheTextBeforeSelectingAnotherLine() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial)
        val lines = initial.current!!.file.hunks.single().lines.filter { it.newLine != null }
        controller.selectLine(lines.first())
        controller.editComment("cancel this")
        controller.cancelComment()
        controller.selectLine(lines.last())
        assertTrue(controller.state.value.composer)
        assertEquals("", controller.state.value.composerText)
    }

    @Test fun explicitEntryRecipientBeatsTheCurrentChoiceAndSurvivesPassiveRegrouping() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state()
        val a = initial.agents.single()
        val b = a.copy(id = "another-agent")
        val agents = listOf(a, b)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope,
            initial.copy(agents = agents), worker = StandardTestDispatcher(testScheduler))
        controller.agentCenter(true, agents, preferred = b.id)
        assertEquals(b.id, controller.submission()?.recipientId)
        controller.agentCenter(true, agents)
        runCurrent()
        assertEquals(b.id, controller.submission()?.recipientId)
        controller.agent(a.id)
        controller.agentCenter(true, agents)
        runCurrent()
        assertEquals(a.id, controller.submission()?.recipientId)
    }

    @Test fun duplicateSendWhileAPollOwnsTheLockWritesOnlyOnce() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        val probing = CompletableDeferred<Unit>()
        val releaseProbe = CompletableDeferred<Unit>()
        val transport = com.bambouville.tessera.files.ChangesetExec { shell, limit ->
            if (!probing.isCompleted) {
                probing.complete(Unit)
                releaseProbe.await()
            }
            fake.run(shell, limit)
        }
        var sends = 0
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(transport), backgroundScope, initial,
            send = { _, _ -> sends++; ChangesetReviewDelivery.Delivered }, worker = StandardTestDispatcher(testScheduler))
        controller.visible(true)
        probing.await()
        val submission = controller.submission()!!
        repeat(2) { controller.deliver(submission) {} }
        assertTrue(controller.state.value.deliveryPending)
        releaseProbe.complete(Unit)
        runCurrent()
        controller.deliver(submission) {}
        runCurrent()
        assertEquals(1, sends)
        assertEquals(1, fake.writes)
        controller.visible(false)
    }

    @Test fun changedFingerprintIsBlockedUntilActiveAndParkedAnchorsAreReconciled() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Rename); val fixture = fake.state()
        val probe = fixture.probe!!
        val before = probe.fingerprint.copy(files = probe.fingerprint.files.map { it.copy(signature = "before") })
        val oldPath = ChangesetBytes("src/oldLimit.kt")
        val anchor = ChangesetAnchor(path = oldPath, side = "new", startLine = 1, endLine = 1,
            quotedLines = listOf(ChangesetBytes("    return 2")))
        val initial = fixture.copy(probe = probe.copy(fingerprint = before), file = null, loaded = emptyMap(),
            parked = mapOf(oldPath to ChangesetParkedComposer(anchor, "unfinished", signature = "before")),
            drafts = listOf(ChangesetDraft(ChangesetComment("draft", anchor, "keep it"))))
        val reachedRead = CompletableDeferred<Unit>()
        val releaseRead = CompletableDeferred<Unit>()
        val transport = com.bambouville.tessera.files.ChangesetExec { shell, limit ->
            if ("TESSERA_DIFF_PAGE_V3" in shell) {
                reachedRead.complete(Unit)
                releaseRead.await()
            }
            fake.run(shell, limit)
        }
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(transport), backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        val previous = controller.submission()!!
        controller.visible(true)
        reachedRead.await()
        assertEquals(probe.fingerprint, controller.state.value.probe?.fingerprint)
        assertNull(controller.submission())
        assertFalse(controller.canExport(previous))
        releaseRead.complete(Unit)
        runCurrent()
        val accepted = controller.submission()!!
        assertEquals(2L, accepted.document.comments.single().anchor.startLine)
        assertFalse(controller.canExport(previous))
        assertFalse(controller.state.value.parked.containsKey(oldPath))
        val parked = controller.state.value.parked.getValue(fake.path)
        assertEquals("unfinished", parked.text)
        assertEquals(fake.path, parked.selection.path)
        assertEquals(2L, parked.selection.startLine)
        assertFalse(parked.outdated)
        controller.visible(false)
    }

    @Test fun revertingAnInterruptedRefreshRestoresTheReconciledFingerprint() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        val blockedRead = CompletableDeferred<Unit>()
        val exec = com.bambouville.tessera.files.ChangesetExec { shell, limit ->
            if (fake.changed && "TESSERA_DIFF_PAGE_V3" in shell) {
                blockedRead.complete(Unit)
                awaitCancellation()
            }
            fake.run(shell, limit)
        }
        val selection = initial.drafts.single().comment.anchor
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(exec), backgroundScope,
            initial.copy(selection = selection, composer = true, composerText = "unfinished"),
            worker = StandardTestDispatcher(testScheduler))
        val accepted = controller.submission()!!
        fake.changed = true
        controller.visible(true)
        blockedRead.await()
        assertNotEquals(accepted.fingerprint, controller.state.value.probe?.fingerprint)
        assertNull(controller.submission())
        controller.openFile(ChangesetBytes("another.kt"))
        val lastSignature = accepted.fingerprint.files.first { it.path == fake.path }.signature
        assertEquals(lastSignature, controller.state.value.parked.getValue(fake.path).signature)
        controller.visible(false)
        runCurrent()

        fake.changed = false
        controller.visible(true)
        runCurrent()
        assertEquals(accepted.fingerprint, controller.submission()?.fingerprint)
        assertTrue(controller.canExport(accepted))
        controller.visible(false)
    }

    @Test fun writeFailureNeverSendsAndConfirmedDeliveryClearsOnlyPreviewedDrafts() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        val sent = mutableListOf<String>(); var accepted = false
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            send = { _, pointer -> sent += pointer; if (accepted) ChangesetReviewDelivery.Delivered else ChangesetReviewDelivery.NotDelivered }, worker = StandardTestDispatcher(testScheduler))
        val submission = controller.submission()!!
        fake.failWrite = true; controller.deliver(submission) {}; runCurrent()
        assertTrue(sent.isEmpty()); assertEquals(1, controller.state.value.drafts.size)
        assertEquals(ReviewRefusalReason.HostWriteFailed, controller.state.value.deliveryRefusal?.reason)
        fake.failWrite = false; controller.deliver(submission) {}; runCurrent()
        assertEquals(1, sent.size); assertEquals(1, controller.state.value.drafts.size)
        assertEquals(SharedChangesetReview.pointer("/tmp/tessera-review/fixture\nreview.json"), sent.single())
        // A refused send is not a read failure: it names the review already saved on the host.
        assertFalse(controller.state.value.error)
        assertEquals(ReviewRefusalReason.NotSent, controller.state.value.deliveryRefusal?.reason)
        assertEquals("/tmp/tessera-review/fixture\nreview.json", controller.state.value.deliveryRefusal?.path)
        accepted = true; controller.deliver(submission) {}; runCurrent()
        assertTrue(controller.state.value.drafts.isEmpty())
        assertNull(controller.state.value.deliveryRefusal)
    }
    @Test fun changedFingerprintRejectsStalePreviewBeforeWriting() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        val submission = controller.submission()!!; fake.changed = true
        controller.deliver(submission) {}; runCurrent()
        assertEquals(0, fake.writes); assertEquals(1, controller.state.value.drafts.size)
        assertEquals(ReviewRefusalReason.FilesChanged, controller.state.value.deliveryRefusal?.reason)
    }
    @Test fun turningAgentCenterOffCannotBeOverwrittenByOlderPickerResult() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.agentCenter(true, initial.agents); controller.agentCenter(false, initial.agents)
        runCurrent(); assertFalse(controller.state.value.agentCenter)
    }
    @Test fun previewAndNoteEditsNeverWriteUntilFinalSend() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        var sends = 0
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            send = { _, _ -> sends++; ChangesetReviewDelivery.Delivered }, worker = StandardTestDispatcher(testScheduler))
        val prepared = controller.prepare(controller.submission()!!)
        assertNull(prepared.pointer)
        controller.prepare(prepared.withOverall("edited note"))
        assertEquals(0, fake.writes); assertEquals(0, sends)
        controller.deliver(prepared) {}; runCurrent()
        assertEquals(1, fake.writes); assertEquals(1, sends)
    }

    @Test fun modeOnlyChangesInvalidateThePerFileFingerprint() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        val before = ChangesetReader(fake).probe(fake.root, null)
        val statusCommand = SharedChangesetReview.command(changesetListRequest(ChangesetCommandRequest("status", fake.root))).shell
        val edited = com.bambouville.tessera.files.ChangesetExec { shell, bound ->
            val result = fake.run(shell, bound)
            // The status list page, re-framed over the mode-changed output.
            if (shell == statusCommand) result.copy(stdout = changesetListFrame(shell,
                "1 .M N... 100644 100644 100755 ${fake.head} ${fake.head} ${fake.path.text}\u0000".encodeToByteArray())!!) else result
        }
        val after = ChangesetReader(edited).probe(fake.root, null)
        assertEquals(listOf(fake.path), SharedChangesetReview.refresh(ChangesetRefreshState(fingerprint = before.fingerprint), 10, true, after.fingerprint).fetchPaths)
    }
    @Test fun restoredRenameDraftFollowsItsQuoteToTheKnownNewPath() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Rename); val fixture = fake.state()
        val anchor = ChangesetAnchor(path = ChangesetBytes("src/oldLimit.kt"), side = "new", startLine = 2, endLine = 2, quotedLines = listOf(ChangesetBytes("    return 2")))
        val initial = fixture.copy(probe = null, loaded = emptyMap(), drafts = listOf(ChangesetDraft(ChangesetComment("restored", anchor, "keep it"))))
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); runCurrent()
        assertEquals(fake.path, controller.state.value.drafts.single().comment.anchor.path)
        assertFalse(controller.state.value.drafts.single().outdated)
        controller.visible(false)
    }

    @Test fun cappedFileDiffStillRendersItsLimitedPrefix() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val diff = SharedChangesetReview.command(ChangesetCommandRequest("diff", fake.root, path = fake.path,
            maximumBytes = SharedChangesetReview.MAXIMUM_BYTES, checked = false, offset = 0)).shell
        val bounded = com.bambouville.tessera.files.ChangesetExec { shell, bound ->
            if (shell == diff) {
                // A complete wire frame containing a capped, oversized first hunk.
                val patch = ("diff --git a/${fake.path.text} b/${fake.path.text}\n--- a/${fake.path.text}\n+++ b/${fake.path.text}\n@@ -1,100000 +1,100000 @@\n" + " context\n".repeat(20000))
                    .encodeToByteArray().copyOf(SharedChangesetReview.MAXIMUM_BYTES)
                val wire = (listOf("TESSERA_DIFF_PAGE_V2", "working", "0", (patch.size + 1000000).toString(), "-1") +
                    List(8) { "" } + patch.joinToString("") { "%02x".format(it.toInt() and 255) }).joinToString("\n", postfix = "\n")
                com.bambouville.tessera.files.ChangesetExecResult(wire.encodeToByteArray(), byteArrayOf(), 0)
            }
            else fake.run(shell, bound)
        }
        val loaded = ChangesetReader(bounded).load(probe, probe.list.files.single(), full = true)
        assertFalse(loaded.changes.complete)
        assertTrue(loaded.changes.rows.isNotEmpty())
        assertNull(loaded.full)
    }

    @Test fun oversizedCommentsStayInTheComposerInsteadOfBecomingUnsendableDrafts() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        val line = initial.current!!.file.hunks.single().lines[1]
        repeat(5) {
            controller.selectLine(line); controller.editComment("x".repeat(16384)); controller.addComment(); runCurrent()
        }
        assertTrue(controller.state.value.reviewTooLarge)
        assertTrue(controller.state.value.drafts.size < 5)
        assertEquals(16384, controller.state.value.composerText.length)
        assertTrue(SharedChangesetReview.document(controller.document()!!).size <= 65536)
    }

    @Test fun restoredComposerFollowsItsQuoteAcrossRename() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Rename); val fixture = fake.state()
        val anchor = ChangesetAnchor(path = ChangesetBytes("src/oldLimit.kt"), side = "new", startLine = 1, endLine = 1,
            quotedLines = listOf(ChangesetBytes("    return 2")))
        val initial = fixture.copy(probe = null, loaded = emptyMap(), composer = true, selection = anchor, composerText = "unsent")
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); runCurrent()
        assertEquals(fake.path, controller.state.value.selection?.path)
        assertEquals(2L, controller.state.value.selection?.startLine)
        assertFalse(controller.state.value.selectionOutdated)
        assertEquals("unsent", controller.state.value.composerText)
        controller.visible(false)
    }
    @Test fun missingComposerQuoteStaysOutdatedWhenAddedAfterRefresh() = runTest {
        val fake = ChangesetCannedExec(); val fixture = fake.state()
        val anchor = ChangesetAnchor(path = fake.path, side = "new", startLine = 2, endLine = 2,
            quotedLines = listOf(ChangesetBytes("removed quote")))
        val initial = fixture.copy(probe = null, loaded = emptyMap(), composer = true, selection = anchor, composerText = "unsent")
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); runCurrent()
        assertEquals(anchor, controller.state.value.selection)
        assertTrue(controller.state.value.selectionOutdated)
        controller.addComment(); runCurrent()
        assertTrue(controller.state.value.drafts.single().outdated)
        assertEquals(anchor, controller.state.value.drafts.single().comment.anchor)
        controller.visible(false)
    }
    @Test fun everyHarnessSceneBuildsItsFixtureState() = runTest {
        // A scene whose fixture throws kills the harness composition, and every later scene stays a spinner.
        val failures = ChangesetHarnessScene.entries.mapNotNull { scene ->
            runCatching { ChangesetCannedExec(scene).state() }.exceptionOrNull()?.let { "$scene: ${it.message}" }
        }
        assertEquals(emptyList<String>(), failures)
    }
    @Test fun untrackedFileStaysUntrackedWithGitsRenameFromDevNullCounts() = runTest {
        // D-18: Git reports untracked line counts as a rename from /dev/null.
        val file = ChangesetCannedExec(ChangesetHarnessScene.Untracked).state().summaries.single()
        assertEquals("untracked", file.change)
        assertEquals(null, file.originalPath)
        assertEquals(3L, file.additions)
    }
    @Test fun agentsRegroupWhenTheTreesWorktreesArriveWithoutANewAgentList() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state().copy(probe = null)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        val linked = ChangesetAgentChoice("linked", "linked", "fixture", "/fixture/repo/.worktrees/fix", false)
        val here = ChangesetAgentChoice("here", "here", "fixture", "/fixture/repo", false)
        // The store pushes this list once; it does not repeat it on every presenter emission.
        controller.agentCenter(true, listOf(linked, here)); runCurrent()
        assertEquals(listOf("linked", "here"), controller.state.value.agents.map { it.id })
        controller.visible(true); runCurrent(); runCurrent()
        assertNotNull(controller.state.value.probe)
        assertEquals(listOf("here", "linked"), controller.state.value.agents.map { it.id })
        controller.visible(false)
    }
    @Test fun previewRecipientNeverChangesWhenSelectedAgentDisappears() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        val sent = mutableListOf<String>()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            send = { id, _ -> sent += id; ChangesetReviewDelivery.Delivered }, worker = StandardTestDispatcher(testScheduler))
        val submission = controller.submission()!!
        val replacement = initial.agents.single().copy(id = "replacement")
        controller.agentCenter(true, listOf(replacement)); runCurrent()
        assertEquals("replacement", controller.state.value.agentId)
        assertEquals("agent", submission.recipientId)
        assertFalse(controller.canDeliver(submission))
        var completed: ChangesetReviewDelivery? = null
        controller.deliver(submission) { completed = it }; runCurrent()
        assertEquals(ChangesetReviewDelivery.NotDelivered, completed); assertTrue(sent.isEmpty()); assertEquals(0, fake.writes)
        val explicitlyRetargeted = submission.copy(recipientId = "replacement")
        assertTrue(controller.canDeliver(explicitlyRetargeted))
        controller.deliver(explicitlyRetargeted) {}; runCurrent()
        assertEquals(listOf("replacement"), sent)
    }

    @Test fun overallEditDuringSizeValidationCannotAdmitAnUncheckedDocument() = runTest {
        val fake = ChangesetCannedExec(); val fixture = fake.state()
        val anchor = changesetSelection(fixture.current!!.file, fixture.current!!.file.hunks.single().lines[1])!!
        val initial = fixture.copy(drafts = List(2) { ChangesetDraft(ChangesetComment("existing-$it", anchor, "x".repeat(16384))) },
            selection = anchor, composer = true, composerText = "x".repeat(16384))
        val heldWorker = object : CoroutineDispatcher() {
            val tasks = java.util.ArrayDeque<Runnable>()
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) { tasks.addLast(block) }
        }
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = heldWorker)
        controller.addComment(); runCurrent()
        assertEquals(1, heldWorker.tasks.size)
        controller.overall("x".repeat(16384))
        heldWorker.tasks.removeFirst().run(); runCurrent()
        assertEquals(2, controller.state.value.drafts.size)
        assertEquals(initial.composerText, controller.state.value.composerText)
        assertTrue(controller.state.value.composer)
        assertFalse(controller.state.value.busy)
        // Retrying checks the current larger document, retains the text and shows overflow.
        controller.addComment(); runCurrent()
        heldWorker.tasks.removeFirst().run(); runCurrent()
        assertTrue(controller.state.value.reviewTooLarge)
        assertEquals(2, controller.state.value.drafts.size)
        assertEquals(initial.composerText, controller.state.value.composerText)
    }
    @Test fun refreshedRenameDraftReanchorsEvenWhenOnlyTheNewPathIsFetched() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Rename); val fixture = fake.state()
        val probe = fixture.probe!!
        val before = probe.fingerprint.copy(files = probe.fingerprint.files.map { it.copy(signature = "before") })
        val anchor = ChangesetAnchor(path = ChangesetBytes("src/oldLimit.kt"), side = "new", startLine = 1, endLine = 1,
            quotedLines = listOf(ChangesetBytes("    return 2")))
        val initial = fixture.copy(probe = probe.copy(fingerprint = before), loaded = emptyMap(),
            drafts = listOf(ChangesetDraft(ChangesetComment("draft", anchor, "keep it"))))
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial, worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); runCurrent()
        assertEquals(fake.path, controller.state.value.drafts.single().comment.anchor.path)
        assertEquals(2L, controller.state.value.drafts.single().comment.anchor.startLine)
        assertFalse(controller.state.value.drafts.single().outdated)
        controller.visible(false)
    }

    @Test fun closingWaitsForDeliveryAndFlushesItsFinalDraftOutcome() = runTest {
        for (delivered in ChangesetReviewDelivery.entries) {
            val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
            val completion = CompletableDeferred<ChangesetReviewDelivery>()
            val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
                send = { _, _ -> completion.await() }, worker = StandardTestDispatcher(testScheduler))
            controller.deliver(controller.submission()!!) {}; runCurrent()
            val closed = controller.close(); runCurrent()
            assertFalse("close must not freeze the state before delivery settles", closed.isCompleted)
            completion.complete(delivered); runCurrent()
            val final = closed.await()
            assertEquals(if (delivered == ChangesetReviewDelivery.Delivered) emptyList<ChangesetDraft>() else initial.drafts, final.drafts)
            assertFalse(final.busy)
            assertFalse(controller.canDeliver(controller.submission()!!))
        }
    }
    @Test fun closingWaitsForAnAdmittedCommentBeforeCapturingDrafts() = runTest {
        val fake = ChangesetCannedExec(); val fixture = fake.state()
        val anchor = changesetSelection(fixture.current!!.file, fixture.current!!.file.hunks.single().lines[1])!!
        val heldWorker = object : CoroutineDispatcher() {
            val tasks = java.util.ArrayDeque<Runnable>()
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) { tasks.addLast(block) }
        }
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope,
            fixture.copy(selection = anchor, composer = true, composerText = "keep comment"), worker = heldWorker)
        controller.addComment(); runCurrent()
        val closed = controller.close(); runCurrent()
        assertFalse(closed.isCompleted)
        heldWorker.tasks.removeFirst().run(); runCurrent()
        assertEquals("keep comment", closed.await().drafts.single().comment.text)
        assertEquals("", closed.await().composerText)
    }
    @Test fun closingAfterHidingStillWaitsForCancelledReadCleanup() = runTest {
        val fake = ChangesetCannedExec(); val initial = fake.state()
        val entered = CompletableDeferred<Unit>()
        val cleanup = CompletableDeferred<Unit>()
        val stalled = com.bambouville.tessera.files.ChangesetExec { _, _ ->
            entered.complete(Unit)
            try { awaitCancellation() }
            finally { withContext(NonCancellable) { cleanup.await() } }
        }
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(stalled), backgroundScope,
            initial, worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); runCurrent(); entered.await()
        controller.visible(false); runCurrent()
        val closed = controller.close(); runCurrent()
        assertFalse("a hidden poll still owns its closing child", closed.isCompleted)
        cleanup.complete(Unit); runCurrent()
        assertEquals(initial.drafts, closed.await().drafts)
    }

    @Test fun unconfirmedDeliveryKeepsCommentsAndRequiresAnExplicitQueueCheckBeforeRetry() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        var sends = 0
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            send = { _, _ -> sends++; ChangesetReviewDelivery.Unconfirmed }, worker = StandardTestDispatcher(testScheduler))
        val submission = controller.submission()!!
        var result: ChangesetReviewDelivery? = null
        controller.deliver(submission) { result = it }; runCurrent()
        assertEquals(ChangesetReviewDelivery.Unconfirmed, result)
        assertEquals(initial.drafts, controller.state.value.drafts)
        assertEquals(initial.overall, controller.state.value.overall)
        assertTrue(controller.state.value.deliveryUnconfirmed)
        assertFalse("this is a delivery warning, not a read retry", controller.state.value.error)
        assertFalse(controller.canDeliver(submission))
        controller.deliver(submission) {}; runCurrent()
        assertEquals(1, sends); assertEquals(1, fake.writes)
        controller.acknowledgeUnconfirmed()
        assertTrue(controller.canDeliver(submission))
        controller.deliver(submission) {}; runCurrent()
        assertEquals(2, sends)
    }

    @Test fun reopeningAnUnconfirmedReviewKeepsItsRetryGateAndComments() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated)
        val initial = fake.state().copy(deliveryUnconfirmed = true)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            worker = StandardTestDispatcher(testScheduler))
        assertEquals(initial.drafts, controller.state.value.drafts)
        assertTrue(controller.state.value.deliveryUnconfirmed)
        assertFalse(controller.canDeliver(controller.submission()!!))
        controller.acknowledgeUnconfirmed()
        assertFalse(controller.state.value.deliveryUnconfirmed)
        assertTrue(controller.canDeliver(controller.submission()!!))
    }

    @Test fun deliveryAdapterFailureAfterInvocationIsUnconfirmed() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated); val initial = fake.state()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), backgroundScope, initial,
            send = { _, _ -> throw java.io.IOException("receipt unavailable") }, worker = StandardTestDispatcher(testScheduler))
        var result: ChangesetReviewDelivery? = null
        controller.deliver(controller.submission()!!) { result = it }; runCurrent()
        assertEquals(ChangesetReviewDelivery.Unconfirmed, result)
        assertTrue(controller.state.value.deliveryUnconfirmed)
        assertEquals(initial.drafts, controller.state.value.drafts)
    }

}
