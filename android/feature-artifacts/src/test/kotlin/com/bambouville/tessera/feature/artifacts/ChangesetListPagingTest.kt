package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

/** Large change sets page status/numstat through the shared list assembly. The fake
 * frames pages exactly as review_list_capture prints them; no host is contacted. */
@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetListPagingTest {
    @Before fun nativeCore() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }

    @Test fun worktreeDiscoveryReadsWholeRecordsBeyondTheSingleReplyCap() = runTest {
        val root = ChangesetBytes("/fixture")
        val paths = (1..131).map { ChangesetBytes("/fixture/" + "sub/".repeat(115) + "tree-$it") }
        val bytes = paths.joinToString("") { "worktree ${it.text}\u0000HEAD ${"a".repeat(40)}\u0000\u0000" }.encodeToByteArray()
        val pageRequest = Regex("review_list_capture (\\d+) (\\d+) w review_produce")
        var pages = 0
        val exec = com.bambouville.tessera.files.ChangesetExec { shell, wireLimit ->
            val request = pageRequest.find(shell)
            val response = if (request == null) bytes.copyOf(wireLimit) else {
                pages++
                val (offset, cap) = request.destructured.toList().map(String::toInt)
                val end = minOf(offset + cap, bytes.size)
                val checksum = java.util.zip.Adler32().apply { update(bytes, 0, offset) }.value
                val window = java.util.HexFormat.of().formatHex(bytes, offset, end)
                listOf("TESSERA_LIST_PAGE_V1", "worktrees", offset, bytes.size,
                    if (offset == 0) paths.size else -1, checksum, window).joinToString("\n", postfix = "\n").encodeToByteArray()
            }
            com.bambouville.tessera.files.ChangesetExecResult(response, byteArrayOf(), 0)
        }
        assertEquals(paths, ChangesetReader(exec).worktrees(root).map { it.path })
        assertTrue(pages > 1)
    }

    @Test fun sixHundredTrackedFilesPageStatusPaintFromTheFirstPageAndListEveryFile() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 600, untrackedCount = 0)
        // Over the old single-read bound (64 KiB / 512 entries) that used to fail the review.
        assertTrue(fake.status().size > 65_536)
        val previews = mutableListOf<ChangesetProbe>()
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null, onPreview = { previews += it })
        assertEquals(600, probe.list.files.size); assertTrue(probe.list.complete)
        assertEquals(0, probe.omittedFiles); assertEquals(600, probe.stats.size)
        assertTrue(probe.list.files.all { it.additions == 1L && it.deletions == 1L })
        val pages = fake.calls.filter { it.operation == "status" }.map { it.offset }
        assertTrue("pages $pages", pages.size >= 3)
        assertEquals(pages.size, probe.listPages)
        assertEquals(0L, pages.first()); assertTrue(pages.zipWithNext().all { (a, b) -> b > a })
        // First paint from the first page (provisional), then once whole.
        assertEquals(2, previews.size)
        assertFalse(previews.first().fingerprint.complete)
        assertTrue(previews.first().list.files.size in 1 until 600)
        assertEquals(600, previews.last().list.files.size)
        assertTrue(previews.all { it.stats.isEmpty() })
        // 256-path fingerprint batches: 256 + 256 + 88.
        assertEquals(listOf(256, 256, 88), fake.calls.filter { it.operation == "fingerprints" }.map { it.paths.size }.sortedDescending())
        assertEquals(600, probe.fingerprint.files.size)
        assertEquals(fake.paths.sortedBy { it.text }, probe.fingerprint.files.map { it.path })
        val statusReads = fake.calls.count { it.operation == "status" }
        assertEquals(600, reader.entryCount(probe.repository))
        // Entry lookups run per folder, pane and `cd`: they read page 0 only.
        assertEquals(statusReads + 1, fake.calls.count { it.operation == "status" })
        // The controller's header reads this (no "N of M" without omitted files).
        assertEquals(0, ChangesetReviewState(probe = probe).omittedFiles)
    }

    @Test fun fourHundredEightyFilesReadTwoPagesAndSixFilesOne() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 480, untrackedCount = 0)
        assertTrue(fake.status().size in SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES + 1 until SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES * 2)
        val previews = mutableListOf<ChangesetProbe>()
        val probe = ChangesetReader(fake).probe(fake.root, null, onPreview = { previews += it })
        assertEquals(480, probe.list.files.size); assertEquals(0, probe.omittedFiles); assertEquals(480, probe.stats.size)
        assertEquals(2, fake.calls.count { it.operation == "status" })
        assertEquals(2, previews.size)
        // A one-page list never reports a provisional probe.
        val small = ChangesetDelayedExec(); val none = mutableListOf<ChangesetProbe>()
        assertEquals(6, ChangesetReader(small).probe(small.root, null, onPreview = { none += it }).list.files.size)
        assertEquals(1, small.calls.count { it.operation == "status" }); assertTrue(none.isEmpty())
    }

    @Test fun fiveThousandUntrackedFilesListWithoutLineCountsInLargeBatches() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 5000, untrackedCount = 5000)
        val probe = ChangesetReader(fake).probe(fake.root, null)
        assertEquals(5000, probe.list.files.size); assertEquals(0, probe.omittedFiles)
        assertTrue(probe.list.files.all { it.change == "untracked" && it.additions == null && it.deletions == null })
        // Above 512 untracked files, line counts are skipped (one Git process per file).
        assertFalse(fake.calls.any { it.operation == "untrackedNumstats" })
        assertTrue(fake.calls.count { it.operation == "status" } >= 2)
        val batches = fake.calls.filter { it.operation == "fingerprints" }
        assertEquals(20, batches.size); assertTrue(batches.all { it.paths.size <= SharedChangesetReview.MAXIMUM_BATCH_PATHS })
        assertEquals(5000, probe.fingerprint.files.size)
        assertTrue(fake.peak <= 3)
    }

    @Test fun onePastTheCapListsTheCapAndCountsTheRest() = runTest {
        val cap = SharedChangesetReview.MAXIMUM_LISTED_ENTRIES
        val fake = ChangesetDelayedExec(fileCount = cap + 1, untrackedCount = cap + 1)
        val reader = ChangesetReader(fake)
        val probe = reader.probe(fake.root, null)
        assertEquals(cap, probe.list.files.size); assertEquals(1, probe.omittedFiles)
        assertTrue(probe.list.complete)
        assertEquals(cap, probe.fingerprint.files.size)
        assertEquals(1, ChangesetReviewState(probe = probe).omittedFiles)
        // The entry count includes what the list could not show.
        assertEquals(cap + 1, reader.entryCount(probe.repository))
    }

    @Test fun aChangedEarlierPageRestartsTheListAndATreeThatKeepsChangingSaysSo() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 600, untrackedCount = 0)
        var bumps = 0
        // The tree changes once while the second status page is read.
        fake.onStarted = { call -> if (call.operation == "status" && call.offset > 0 && bumps == 0) { bumps++; fake.version++ } }
        val probe = ChangesetReader(fake).probe(fake.root, null)
        val pages = fake.calls.filter { it.operation == "status" }.map { it.offset }
        assertEquals(0L, pages[0]); assertTrue(pages[1] > 0); assertEquals(0L, pages[2])
        assertEquals(600, probe.list.files.size)
        // Every entry comes from the changed tree, none from the stale first page.
        assertTrue(probe.status.entries.all { it.xy == "M." })
        val busy = ChangesetDelayedExec(fileCount = 600, untrackedCount = 0)
        // Toggle: the fixture's status differs only between version 0 and any other version.
        busy.onStarted = { call -> if (call.operation == "status" && call.offset > 0) busy.version = if (busy.version == 0) 1 else 0 }
        val failure = try { ChangesetReader(busy).probe(busy.root, null); null } catch (failed: ChangesetReadFailure) { failed }
        assertEquals(CHANGESET_LIST_CHANGED, failure?.reason)
        // Three restarts, then the fourth change stops the read.
        assertEquals(4, busy.calls.count { it.operation == "status" && it.offset > 0 })
        assertEquals(ChangesetReadProblem.FilesChanged, changesetReadProblem(failure!!))
    }

    @Test fun aListPageProducerFailureIsClassifiedLikeAnyOtherCommand() = runTest {
        val fake = ChangesetDelayedExec()
        val failing = com.bambouville.tessera.files.ChangesetExec { shell, bound ->
            if ("TESSERA_LIST_PAGE_V1" in shell && "status --porcelain" in shell)
                com.bambouville.tessera.files.ChangesetExecResult("TESSERA_LIST_EXIT:127\n".encodeToByteArray(), "sh: 1: git: not found\n".encodeToByteArray(), 0)
            else fake.run(shell, bound)
        }
        val failure = try { ChangesetReader(failing).probe(fake.root, null); null } catch (failed: ChangesetReadFailure) { failed }
        assertEquals("exit-127", failure?.reason)
        assertEquals(ChangesetReadProblem.GitMissing, changesetReadProblem(failure!!))
    }

    @Test fun frameHelperCountsEntriesLikeTheHostCapture() {
        val head = "a".repeat(40)
        val status = "# branch.oid $head\u0000# branch.head main\u00002 R. N... 100644 100644 100644 $head $head R100 new\u0000old\u0000? u\u0000".encodeToByteArray()
        assertEquals(2, changesetListEntries(status, true))
        val numstat = "1\t2\ta\u00000\t0\t\u0000old\u0000new\u0000-\t-\tbin\u0000".encodeToByteArray()
        assertEquals(3, changesetListEntries(numstat, false))
    }
}
