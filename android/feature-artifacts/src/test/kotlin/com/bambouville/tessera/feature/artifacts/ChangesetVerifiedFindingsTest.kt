package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.ChangesetExec
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetVerifiedFindingsTest {
    private fun TestScope.until(done: () -> Boolean) {
        repeat(1000) { runCurrent(); if (done()) return; advanceTimeBy(10) }
        error("review regression did not settle within 10s virtual time")
    }
    private fun initial(fake: ChangesetDelayedExec, probe: ChangesetProbe) = ChangesetReviewState(
        page = ChangesetPage.Ready, probe = probe, branches = listOf(ChangesetBranch("refs/heads/main", fake.base)))

    @Test fun anotherFilesAcceptedPollDoesNotDiscardTheSelectedContinuation() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 2, untrackedCount = 0, singleHunkLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val a = fake.paths.first(); val b = fake.paths.last()
        val first = reader.validatedRead(probe, probe.list.files.single { it.path == a }, false).loaded
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope,
            initial(fake, probe).copy(file = a, loaded = mapOf(a to first)), worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); until { fake.calls.count { it.operation == "locate" } == 2 && fake.inFlight == 0 }
        fake.clear()
        fake.latency = { if (it.checked && it.path == a && it.offset > 0) 800L else 40L }
        controller.loadMore(); until { fake.calls.any { it.checked && it.offset > 0 } }
        fake.versionedPath = b; fake.version = 1; controller.retry()
        until { controller.state.value.probe!!.fingerprint != probe.fingerprint && fake.inFlight == 1 }
        until { !controller.state.value.loadingMore && fake.inFlight == 0 }
        val loaded = controller.state.value.current!!
        assertSame(first.pageOrigin, loaded.pageOrigin)
        assertEquals(2, loaded.pageCount)
        assertFalse(fake.calls.any { it.path == a && it.checked && it.offset == 0L })
        controller.visible(false)
    }

    @Test fun continuationGateUsesOwnEvidenceAndStillRejectsScopeStatusAndAttributeChanges() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 2, untrackedCount = 0)
        val base = ChangesetReader(fake).probe(fake.root, null); val a = fake.paths.first(); val b = fake.paths.last()
        val elsewhere = base.copy(fingerprint = base.fingerprint.copy(metadata = "another poll",
            files = base.fingerprint.files.map { if (it.path == b) it.copy(signature = "changed") else it }),
            status = base.status.copy(entries = base.status.entries.map { if (it.path == b) it.copy(xy = "M.") else it }))
        assertFalse(changesetPagedFileChanged(base, elsewhere, a))
        assertTrue(changesetPagedFileChanged(base, elsewhere, b))
        assertTrue(changesetPagedFileChanged(base, base.copy(fingerprint = base.fingerprint.copy(scope = "new HEAD")), a))
        assertTrue(changesetPagedFileChanged(base, base.copy(status = base.status.copy(entries = base.status.entries.map {
            if (it.path == a) it.copy(xy = "M.") else it
        })), a))
        assertTrue(changesetPagedFileChanged(base, base.copy(fingerprint = base.fingerprint.copy(files =
            base.fingerprint.files.filterNot { it.path == a })), a))
        assertTrue(changesetPagedFileChanged(base, base.copy(fingerprint = base.fingerprint.copy(complete = false)), a))
        assertTrue(changesetPagedFileChanged(base, base.copy(fingerprint = base.fingerprint.copy(files =
            base.fingerprint.files + ChangesetFileFingerprint(ChangesetBytes("nested/.gitattributes"), "changed"))), a))
    }

    @Test fun fullAndCollapsedStreamsResolvePagedChangeTargetsInBothLayouts() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val file = reader.validatedRead(probe, probe.list.files.single(), true).loaded
        assertNotNull(file.full)
        for (full in listOf(false, true)) {
            val rendered = changesetRenderRows(file, full, emptySet())
            for (split in listOf(false, true)) for (target in file.targets!!) {
                val index = changesetTargetIndex(file, rendered.rows, rendered.splitRows, split, target)
                assertTrue("unreachable target in full=$full split=$split", index >= 0)
                val line = if (split) rendered.splitRows[index].pair!!.old else rendered.rows[index].line
                assertEquals("old", line!!.content.text)
            }
        }
    }

    @Test fun malformedPrefetchSkipsOnlyItsCandidateAndKeepsItsLaneAndSiblingHealthy() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 4, untrackedCount = 0)
        val reader = ChangesetReader(ChangesetExec { shell, maximum ->
            val output = fake.run(shell, maximum)
            // A malformed checked frame fails during parsing, after transport succeeds.
            if (fake.completed.last().checked && fake.completed.last().path == fake.paths.first())
                output.copy(stdout = "malformed\n".encodeToByteArray()) else output
        })
        val probe = reader.probe(fake.root, null)
        fake.clear()
        val loaded = reader.prefetch(probe, fake.paths.map { path -> probe.list.files.single { it.path == path } })
        assertEquals(fake.paths.drop(1).toSet(), loaded.keys)
        assertEquals(0, fake.inFlight)
        assertTrue(currentCoroutineContext().isActive)
        assertEquals(2, fake.peak)
    }

    @Test fun malformedBackgroundRefreshDoesNotInvalidateTheSnapshotAndCanRetry() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 2, untrackedCount = 0)
        var malformed = false
        val a = fake.paths.first(); val b = fake.paths.last()
        val reader = ChangesetReader(ChangesetExec { shell, maximum ->
            val output = fake.run(shell, maximum)
            if (malformed && fake.completed.last().checked && fake.completed.last().path == a)
                output.copy(stdout = "malformed\n".encodeToByteArray()) else output
        })
        val probe = reader.probe(fake.root, null)
        val loaded = probe.list.files.associate { it.path to reader.validatedRead(probe, it, false).loaded }
        val published = mutableListOf<ChangesetReviewState>()
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope,
            initial(fake, probe).copy(file = b, loaded = loaded), save = published::add, worker = StandardTestDispatcher(testScheduler))
        fake.clear(); fake.versionedPath = a; fake.version = 1; malformed = true
        controller.visible(true)
        until { fake.calls.any { it.checked && it.path == a } && fake.inFlight == 0 }
        assertFalse(controller.state.value.error)
        assertFalse(published.any { it.error })
        assertSame(loaded[b]!!.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertFalse(a in controller.state.value.loaded)
        malformed = false; controller.retry()
        until { a in controller.state.value.loaded && fake.inFlight == 0 }
        assertFalse(controller.state.value.error)
        assertEquals("new-B", controller.state.value.loaded.getValue(a).file.hunks.single().lines.last().content.text)
        controller.visible(false)
    }

    @Test fun prefetchStillPropagatesCancellation() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 2, untrackedCount = 0)
        var cancel = false
        val reader = ChangesetReader(ChangesetExec { shell, maximum ->
            if (cancel) throw CancellationException("fixture cancellation")
            fake.run(shell, maximum)
        })
        val probe = reader.probe(fake.root, null); cancel = true
        try { reader.prefetch(probe, probe.list.files); fail("swallowed cancellation") }
        catch (_: CancellationException) { }
    }

    @Test fun openingAReaderMemoryPlaceholderReadsTheFileAgain() = runTest {
        assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        val fake = ChangesetDelayedExec(fileCount = 1, untrackedCount = 0)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null); val path = fake.paths.single()
        val original = reader.validatedRead(probe, probe.list.files.single(), false).loaded
        val placeholder = original.copy(file = original.file.copy(hunks = emptyList(), complete = false),
            changes = ChangesetLineStream(emptyList(), false, true), pairs = emptyList(), targets = emptyList(),
            rowCache = null, stopped = ChangesetStop.ReaderMemory, limited = true, nextOffset = null)
        val controller = ChangesetReviewController("fixture", fake.root, reader, backgroundScope,
            initial(fake, probe).copy(loaded = mapOf(path to placeholder)), worker = StandardTestDispatcher(testScheduler))
        controller.visible(true); until { fake.calls.count { it.operation == "locate" } == 2 && fake.inFlight == 0 }
        fake.clear(); controller.openFile(path)
        until { controller.state.value.current?.stopped == null && !controller.state.value.busy }
        assertTrue(controller.state.value.current!!.changes.rows.isNotEmpty())
        assertNotSame(original.pageOrigin, controller.state.value.current!!.pageOrigin)
        assertEquals(1, fake.calls.count { it.checked && it.offset == 0L })
        controller.visible(false)
    }

    @Test fun resumingDropsRowCachesWithoutRescanningRetainedStreams() = runTest {
        var reads = 0
        val line = ChangesetLine("l", "addition", newLine = 1, content = ChangesetBytes("new"))
        val rows = object : AbstractList<ChangesetStreamRow>() {
            override val size = 100
            override fun get(index: Int): ChangesetStreamRow { reads++; return ChangesetStreamRow("h", line = line) }
        }
        val path = ChangesetBytes("file.kt")
        val file = ChangesetLoadedFile(ChangesetFile("f", newPath = path), ChangesetLineStream(rows, true, false), emptyList())
        val cached = file.copy(rowCache = changesetBuildRowCache(file, false, emptySet()))
        val bytes = changesetRetainedBytes(cached); reads = 0
        val controller = ChangesetReviewController("fixture", ChangesetBytes("/fixture"),
            ChangesetReader(ChangesetExec { _, _ -> error("must not execute") }), backgroundScope,
            ChangesetReviewState(file = path, loaded = mapOf(path to cached)), worker = StandardTestDispatcher(testScheduler))
        // The synchronous resume update is the Main-thread path; do not dispatch the poll.
        controller.visible(true)
        assertNull(controller.state.value.current!!.rowCache)
        assertEquals(bytes, changesetRetainedBytes(controller.state.value.current!!))
        assertEquals("resume rescanned retained content", 0, reads)
        controller.visible(false)
        // Content-changing copies must still get a fresh measurement.
        assertTrue(changesetRetainedBytes(cached.copy(changes = ChangesetLineStream(emptyList(), true, false))) < bytes)
    }
}
