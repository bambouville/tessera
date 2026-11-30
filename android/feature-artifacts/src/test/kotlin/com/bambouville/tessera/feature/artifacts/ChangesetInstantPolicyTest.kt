package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class ChangesetInstantPolicyTest {
    @Before fun core() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private val path = ChangesetBytes("a.kt")
    private fun loaded(rows: Int = 1, text: String = "new"): ChangesetLoadedFile {
        val line = ChangesetLine("line", "addition", newLine = 1, content = ChangesetBytes(text))
        val hunk = ChangesetHunk("h", ChangesetBytes("@@ -0,0 +1 @@"), 0, 0, 1, 1, listOf(line))
        val file = ChangesetFile("f", newPath = path, hunks = listOf(hunk))
        return ChangesetLoadedFile(file, ChangesetLineStream(List(rows) { ChangesetStreamRow("h", line = line) }, true, false), emptyList())
    }
    @Test fun attributesPolicyUsesExactLastComponentSignatureStatusAndRenamePaths() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake)
        val base = reader.probe(fake.root, null)
        fun probe(name: String, signature: String = "one", xy: String = ".M", original: String? = null): ChangesetProbe {
            val path = ChangesetBytes(name)
            return base.copy(status = base.status.copy(entries = base.status.entries +
                ChangesetStatusEntry(if (original == null) "1" else "2", xy, "N...", path, original?.let(::ChangesetBytes))),
                fingerprint = base.fingerprint.copy(files = base.fingerprint.files + ChangesetFileFingerprint(path, signature)))
        }
        for (name in listOf(".gitattributes", "nested/.gitattributes", "\uFFFD/.gitattributes")) {
            val first = probe(name)
            assertTrue(changesetInterpretationChanged(base, first))
            assertTrue(changesetInterpretationChanged(first, base))
            assertTrue(changesetInterpretationChanged(first, probe(name, signature = "two")))
            assertTrue(changesetInterpretationChanged(first, probe(name, xy = "M.")))
            assertFalse(changesetInterpretationChanged(first, first.copy(status = first.status.copy(entries = first.status.entries.reversed()),
                fingerprint = first.fingerprint.copy(files = first.fingerprint.files.reversed()))))
        }
        assertFalse(changesetInterpretationChanged(base, probe(".gitattributes.extra")))
        assertFalse(changesetInterpretationChanged(base, probe(".gitattributes/file")))
        assertTrue(changesetInterpretationChanged(base, probe("renamed", original = "nested/.gitattributes")))
        assertTrue(changesetInterpretationChanged(base, probe("nested/.gitattributes", original = "renamed")))
        val raw = ChangesetBytes(byteArrayOf(0xff.toByte()) + "/.gitattributes".encodeToByteArray())
        assertTrue(changesetInterpretationChanged(base, base.copy(fingerprint = base.fingerprint.copy(files =
            base.fingerprint.files + ChangesetFileFingerprint(raw, "one")))))
    }
    @Test fun rowCacheRequiresRevisionModeGapsAndRebuildsAfterResumeInvalidation() {
        val file = loaded()
        val cache = changesetBuildRowCache(file, false, emptySet())
        val cached = file.copy(rowCache = cache)
        assertTrue(cache.matches(cached, false, emptySet()))
        assertSame(cache.rows, changesetRenderRows(cached, false, emptySet()).rows)
        assertFalse(cache.matches(cached, true, emptySet()))
        assertFalse(cache.matches(cached, false, setOf("gap")))
        assertFalse(cache.matches(cached.copy(file = file.file.copy(id = "new revision")), false, emptySet()))
        assertFalse(cache.matches(cached.copy(changes = file.changes.copy()), false, emptySet()))
        assertNotSame(cache.rows, changesetRenderRows(cached.copy(rowCache = null), false, emptySet()).rows)
    }
    @Test fun cancellationReachesDisplaySplitAndAnchorConstruction() {
        val file = loaded(100)
        fun cancelled(build: (() -> Unit) -> Unit) {
            var checks = 0
            try { build { if (++checks == 3) throw CancellationException("fixture") }; fail("row build ignored cancellation") }
            catch (_: CancellationException) { assertEquals(3, checks) }
        }
        cancelled { changesetDisplayRows(file, false, emptySet(), it) }
        val rows = changesetDisplayRows(file, false, emptySet())
        cancelled { changesetSplitRows(rows, emptyList(), it) }
        cancelled { changesetViewportAnchors(file.file, rows, it) }
    }
    @Test fun perFileAndReaderBudgetsStopWithAnExplicitStateAndCountUncachedLayouts() {
        // Shared fixture rows keep test allocation small while exercising real accounting limits.
        val huge = loaded(rows = 200000, text = "x".repeat(512))
        val stopped = changesetLimitFile(huge)
        assertEquals(ChangesetStop.FileMemory, stopped.stopped)
        assertTrue(stopped.limited); assertNull(stopped.nextOffset); assertFalse(stopped.file.complete)
        assertTrue(changesetRetainedBytes(stopped) <= CHANGESET_FILE_BYTES)
        val medium = loaded(rows = 40000, text = "x".repeat(256))
        assertTrue(changesetRetainedBytes(medium) < CHANGESET_FILE_BYTES)
        val files = (1..8).associate { ChangesetBytes("file-$it") to medium }
        val selected = files.keys.last()
        val retained = changesetRetainFiles(files, selected)
        assertNull(retained.getValue(selected).stopped)
        assertTrue(retained.values.any { it.stopped == ChangesetStop.ReaderMemory })
        assertTrue(retained.values.sumOf(::changesetRetainedBytes) <= CHANGESET_READER_BYTES)
        assertEquals(files.keys, retained.keys)
        val cached = medium.copy(rowCache = changesetBuildRowCache(medium, false, emptySet()))
        assertEquals(changesetRetainedBytes(medium), changesetRetainedBytes(cached))
    }
    @Test fun pollAndPrefetchValidateIndependentlyReadContentsAndRejectChangedEvidence() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        fake.contentsOverride = "different contents\n".encodeToByteArray()
        try { reader.validatedRead(probe, probe.list.files.first(), true); fail("published mismatched contents") }
        catch (_: ChangesetReadFailure) { }
        fake.contentsOverride = null
        fake.onCompleted = { if (it.checked) fake.version++ }
        assertTrue(reader.prefetch(probe, probe.list.files.take(2)).isEmpty())
        assertEquals(0, fake.inFlight)
    }
    @Test fun v2ContentsDigestSupportsSha1Sha256AndRejectsMalformedSignatures() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val read = reader.read(probe, probe.list.files.first(), true)
        val path = read.request.path!!; val bytes = read.loaded.new!!
        fun withSignature(value: String) = probe.copy(hashes = probe.hashes + (path to value.encodeToByteArray()))
        for (algorithm in listOf("SHA-1", "SHA-256")) {
            val digest = java.security.MessageDigest.getInstance(algorithm)
            digest.update("blob ${bytes.size}\u0000".encodeToByteArray())
            val hash = digest.digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
            assertTrue(changesetContentsMatch(read, withSignature("TESSERA_FP_V2\n-rw-r--r--\n$hash\n")))
            assertTrue(changesetContentsMatch(read, withSignature("TESSERA_FP_V2\nlrwxrwxrwx\n$hash\n")))
            for (invalid in listOf("TESSERA_FP_V2\n$hash\n", "TESSERA_FP_V2\ndrw-r--r--\n$hash\n",
                "TESSERA_FP_V2\n-rw-r--r--\n$hash\nextra", "TESSERA_FP_V2\n-rw-r--r--\n${"z".repeat(hash.length)}\n"))
                assertFalse(changesetContentsMatch(read, withSignature(invalid)))
        }
    }
    @Test fun untrackedPagingPassesTheCheckedGateAndRetainsAContinuation() = runTest {
        val fake = ChangesetDelayedExec(syntheticLines = 40000)
        val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val summary = probe.list.files.single { it.change == "untracked" }
        val read = reader.validatedRead(probe, summary, false)
        assertEquals(ChangesetCheckedValidation.Accepted, changesetCheckedValidation(read, probe, stableInterpretation = true))
        assertNotNull(read.loaded.nextOffset); assertFalse(read.loaded.limited)
        assertFalse(read.loaded.file.complete); assertTrue(read.loaded.changes.rows.isNotEmpty())
    }

    @Test fun contentsSettlementSurvivesRecoveryButEndsOnRetryRevisionOrInterpretationChanges() = runTest {
        val fake = ChangesetDelayedExec(); val reader = ChangesetReader(fake); val probe = reader.probe(fake.root, null)
        val path = probe.list.files.first().path
        val file = reader.validatedRead(probe, probe.list.files.first(), false).loaded.copy(contentsAttempted = true)
        val state = ChangesetReviewState(probe = probe, loaded = mapOf(path to file), error = true)
        assertTrue(changesetContentsSettled(state, probe, path))
        assertFalse(changesetContentsSettled(state.copy(loaded = mapOf(path to file.copy(contentsAttempted = false))), probe, path))
        val changed = probe.copy(fingerprint = probe.fingerprint.copy(files = probe.fingerprint.files.map {
            if (it.path == path) it.copy(signature = "changed") else it
        }))
        assertFalse(changesetContentsSettled(state, changed, path))
        assertFalse(changesetContentsSettled(state, probe.copy(fingerprint = probe.fingerprint.copy(scope = "new HEAD")), path))
        val attributes = probe.copy(fingerprint = probe.fingerprint.copy(files = probe.fingerprint.files +
            ChangesetFileFingerprint(ChangesetBytes(".gitattributes"), "changed")))
        assertFalse(changesetContentsSettled(state, attributes, path))
    }

}
