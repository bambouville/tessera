package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.ChangesetExec
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import java.util.zip.Adler32

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetPrefixChecksumTest {
    @Before fun core() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }

    private fun checksum(bytes: ByteArray, end: Long) = Adler32().apply { update(bytes, 0, end.toInt()) }.value
    private fun evidence(patch: ByteArray, offset: Long = 0, end: Int = patch.size) = ChangesetCheckedDiff(
        "working", offset, null, null, byteArrayOf(), byteArrayOf(), null, null, byteArrayOf(), byteArrayOf(),
        patch.copyOfRange(offset.toInt(), end), end < patch.size, null, checksum(patch, offset))
    private fun TestScope.until(done: () -> Boolean) {
        repeat(1000) { runCurrent(); if (done()) return; advanceTimeBy(10) }
        error("prefix checksum read did not settle within 10s virtual time")
    }

    @Test fun matchingResumesBindTheRequestAndRetainedContentsKeepTheLastPageChecksum() = runTest {
        for (untracked in listOf(false, true)) {
            val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = if (untracked) 1 else 0, singleHunkLines = 2000)
            val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); val summary = probe.list.files.single()
            val first = reader.validatedRead(probe, summary, false, maximumBytes = 1024)
            assertNull(first.request.prefixChecksum)
            assertEquals(1L, first.evidence.prefixChecksum)
            val prior = first.loaded
            val expected = checksum(fake.patch(summary.path), prior.nextOffset!!)
            assertEquals(expected, prior.file.nextPrefixChecksum)
            assertEquals(expected, prior.continuation!!.prefixChecksum)
            val resumed = reader.validatedRead(probe, summary, false, previous = prior, maximumBytes = 1024)
            assertEquals(expected, resumed.request.prefixChecksum)
            assertEquals(expected, resumed.evidence.prefixChecksum)
            assertEquals(ChangesetCheckedValidation.Accepted, changesetCheckedValidation(resumed, probe, true))
            assertEquals(prior.changes.rows, resumed.loaded.changes.rows.take(prior.changes.rows.size))
            assertTrue(resumed.loaded.changes.rows.size > prior.changes.rows.size)
            val retained = reader.validatedRead(probe, summary, true, retaining = resumed.loaded).loaded
            assertSame(resumed.loaded.file, retained.file)
            assertEquals(resumed.loaded.file.nextPrefixChecksum, retained.file.nextPrefixChecksum)
            assertEquals(resumed.loaded.continuation, retained.continuation)
            assertTrue(retained.contentsAttempted)
            val next = reader.validatedRead(probe, summary, false, previous = retained, maximumBytes = 1024)
            assertEquals(retained.file.nextPrefixChecksum, next.request.prefixChecksum)
        }
    }

    @Test fun oneFetchedWindowAdvancesAcrossAbiSegmentsUsingExactlyTheConsumedBytes() {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 4000)
        val patch = fake.patch(fake.paths.single())
        val window = evidence(patch, end = 24000)
        val firstSegment = SharedChangesetReview.diffPage(window)
        assertNull(firstSegment.failure)
        assertEquals(512, firstSegment.file.hunks.single().lines.size)
        assertTrue(firstSegment.nextOffset!! < window.patch.size)
        val assembled = changesetWindowPage(window, null)
        assertNull(assembled.failure)
        assertTrue(assembled.file.hunks.single().lines.size > 1024)
        assertTrue(assembled.nextOffset!! > firstSegment.nextOffset!!)
        assertEquals(checksum(patch, assembled.nextOffset!!), assembled.file.nextPrefixChecksum)
        assertEquals(assembled.file.nextPrefixChecksum, assembled.continuation!!.prefixChecksum)
        val loaded = changesetAppendPage(null, assembled)
        val resumed = changesetWindowPage(evidence(patch, loaded.nextOffset!!), loaded)
        val complete = changesetAppendPage(loaded, resumed)
        assertTrue(complete.file.complete)
        assertEquals((1L..4000L).toList(), complete.file.hunks.single().lines.map { it.newLine })
        assertNull(complete.file.nextPrefixChecksum)
    }

    @Test fun mismatchedAndMissingFrameEvidenceReturnChangedWithoutAnyStaleRowsOrContinuation() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 2000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); val summary = probe.list.files.single()
        val prior = reader.validatedRead(probe, summary, false, maximumBytes = 1024).loaded
        for (missing in listOf(false, true)) {
            val corrupt = ChangesetExec { shell, bound ->
                val result = fake.run(shell, bound)
                if ("TESSERA_DIFF_PAGE_V3" !in shell) result else {
                    val frames = result.stdout.decodeToString().trimEnd('\n').split('\n').toMutableList()
                    if (missing) { frames[0] = "TESSERA_DIFF_PAGE_V2"; frames.removeAt(5) }
                    else frames[5] = (prior.file.nextPrefixChecksum!! xor 1L).toString()
                    result.copy(stdout = frames.joinToString("\n", postfix = "\n").encodeToByteArray())
                }
            }
            val read = ChangesetReader(corrupt).read(probe, summary, false, previous = prior, maximumBytes = 1024)
            assertEquals("changed", read.pageFailure)
            assertEquals(ChangesetCheckedValidation.Changed, changesetCheckedValidation(read, probe, true))
            assertEquals(ChangesetCheckedValidation.Changed,
                changesetCheckedValidation(read.copy(fallbackFingerprint = probe.fingerprint), probe, true))
            assertTrue(read.loaded.file.hunks.isEmpty()); assertTrue(read.loaded.changes.rows.isEmpty())
            assertNull(read.loaded.nextOffset); assertNull(read.loaded.continuation)
            assertEquals(1, prior.pageCount)
            assertNotNull(prior.continuation)
        }
    }

    @Test fun checksumAdvancesAtHunkBoundariesWithoutAContinuationToken() {
        val patch = buildString {
            append("diff --git a/f b/f\n--- a/f\n+++ b/f\n")
            repeat(4) { hunk ->
                val start = hunk * 1000 + 1
                append("@@ -$start,200 +$start,200 @@\n")
                repeat(200) { append("-old-$hunk-$it\n") }
                repeat(200) { append("+new-$hunk-$it\n") }
            }
        }.encodeToByteArray()
        val window = evidence(patch)
        val first = SharedChangesetReview.diffPage(window)
        assertNotNull(first.nextOffset); assertNull(first.continuation)
        assertEquals(checksum(patch, first.nextOffset!!), first.file.nextPrefixChecksum)
        val assembled = changesetWindowPage(window, null)
        assertNull(assembled.failure); assertNull(assembled.nextOffset)
        assertTrue(assembled.file.complete)
        assertEquals(listOf(400, 400, 400, 400), assembled.file.hunks.map { it.lines.size })
    }

    @Test fun mismatchedPrefixReloadsFromZeroEvenWhenStatusAndFingerprintsMatch() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0, singleHunkLines = 2000)
        var corruptResume = true
        val exec = ChangesetExec { shell, bound ->
            val result = fake.run(shell, bound)
            if ("TESSERA_DIFF_PAGE_V3" !in shell) result else {
                val frames = result.stdout.decodeToString().trimEnd('\n').split('\n').toMutableList()
                if (frames[2] != "0" && corruptResume) {
                    frames[5] = (frames[5].toLong() xor 1L).toString(); corruptResume = false
                }
                result.copy(stdout = frames.joinToString("\n", postfix = "\n").encodeToByteArray())
            }
        }
        val reader = ChangesetReader(exec); val probe = reader.probe(fake.root, null); val path = fake.paths.single()
        val first = reader.validatedRead(probe, probe.list.files.single(), false, maximumBytes = 1024).loaded
        val published = mutableListOf<ChangesetReviewState>()
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope,
            ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = path, loaded = mapOf(path to first),
                branches = listOf(ChangesetBranch("refs/heads/main", fake.base))), save = published::add,
            worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); until { fake.inFlight == 0 && fake.calls.count { it.operation == "locate" } == 2 }
        fake.clear(); controller.loadMore()
        until { !corruptResume && controller.state.value.current?.pageOrigin !== first.pageOrigin &&
            controller.state.value.current != null && !controller.state.value.loadingMore && fake.inFlight == 0 }
        assertEquals(probe.fingerprint, controller.state.value.probe!!.fingerprint)
        assertFalse(published.any { it.current?.pageOrigin === first.pageOrigin && (it.current?.pageCount ?: 0) > 1 })
        assertTrue(fake.calls.first().offset > 0)
        assertTrue(fake.calls.drop(1).any { it.checked && it.offset == 0L })
        assertEquals(1, controller.state.value.current!!.pageCount)
        controller.visible(false)
    }

    @Test fun malformedLaterSegmentDiscardsTheWindowAndLeavesOtherFilesReadable() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 2, untrackedCount = 0, singleHunkLines = 2000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val good = probe.list.files.last(); val bad = probe.list.files.first()
        val retained = reader.validatedRead(probe, good, false).loaded
        val patch = fake.patch(bad.path)
        // Damage a line after the first ABI segment, retaining the window's exact length.
        val marker = "+line-0-900".encodeToByteArray()
        val damaged = patch.copyOf()
        val at = patch.decodeToString().indexOf(marker.decodeToString())
        assertTrue(at > 0); damaged[at] = '!'.code.toByte()
        val malformed = ChangesetExec { shell, bound ->
            val result = fake.run(shell, bound)
            if ("TESSERA_DIFF_PAGE_V3" !in shell) result else {
                val frames = result.stdout.decodeToString().trimEnd('\n').split('\n').toMutableList()
                frames[frames.lastIndex] = damaged.joinToString("") { "%02x".format(it.toInt() and 255) }
                result.copy(stdout = frames.joinToString("\n", postfix = "\n").encodeToByteArray())
            }
        }
        try {
            ChangesetReader(malformed).read(probe, bad, false)
            fail("malformed file was accepted")
        } catch (failure: IllegalArgumentException) { assertEquals("malformedOutput", failure.message) }
        assertTrue(retained.file.complete)
        assertEquals(2000, retained.file.hunks.single().lines.size)
        val other = reader.validatedRead(probe, good, false)
        assertEquals(ChangesetCheckedValidation.Accepted, changesetCheckedValidation(other, probe, true))
        assertEquals(retained.file, other.loaded.file)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(malformed), backgroundScope,
            ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = good.path, loaded = mapOf(good.path to retained),
                branches = listOf(ChangesetBranch("refs/heads/main", fake.base))),
            worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); until { fake.inFlight == 0 && fake.calls.count { it.operation == "locate" } == 2 }
        controller.openFile(bad.path); until { controller.state.value.error && !controller.state.value.busy }
        assertEquals(ChangesetPage.Ready, controller.state.value.page)
        assertEquals(bad.path, controller.state.value.file)
        assertNull(controller.state.value.current)
        assertSame(retained.pageOrigin, controller.state.value.loaded.getValue(good.path).pageOrigin)
        assertEquals(retained.file, controller.state.value.loaded.getValue(good.path).file)
        controller.visible(false)
    }
}
