package com.bambouville.tessera.core.bridge

import java.util.zip.Adler32
import org.junit.Assert.*
import org.junit.Test

/** List paging, host-problem classification and opt-in batches across JNI. */
class SharedChangesetListTest {
    private val head = "a".repeat(40)
    private val root = ChangesetBytes("/repo")
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 255) }
    /** One page exactly as the host's review_list_capture frames it. */
    private fun wire(output: ByteArray, operation: String, offset: Int, cap: Int, entries: Int): ByteArray {
        val start = minOf(offset, output.size)
        val checksum = Adler32().apply { update(output, 0, start) }.value
        return ("TESSERA_LIST_PAGE_V1\n$operation\n$offset\n${output.size}\n${if (offset == 0) entries else -1}\n$checksum\n" +
            hex(output.copyOfRange(start, minOf(output.size, start + cap))) + "\n").encodeToByteArray()
    }
    private fun tracked(count: Int, prefix: String = "f") = buildString {
        append("# branch.oid $head\u0000# branch.head main\u0000")
        for (i in 1..count) append("1 .M N... 100644 100644 100644 $head $head $prefix/${"%04d".format(i)}.txt\u0000")
    }.encodeToByteArray()
    private class Assembled(val slices: List<ByteArray>, val assembly: ChangesetListAssembly, val steps: List<ChangesetListStep>)
    private fun assemble(operation: String, entries: Int, cap: Int = SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES,
        maximumEntries: Int = SharedChangesetReview.MAXIMUM_LISTED_ENTRIES, output: (Int) -> ByteArray): Assembled {
        var assembly = ChangesetListAssembly(operation, maximumEntries)
        val slices = mutableListOf<ByteArray>(); val steps = mutableListOf<ChangesetListStep>()
        var pages = 0
        while (!assembly.complete) {
            val request = ChangesetCommandRequest(operation, root, offset = assembly.nextOffset, maximumBytes = cap)
            assertTrue(SharedChangesetReview.command(request).shell.contains("TESSERA_LIST_PAGE_V1"))
            val decoded = SharedChangesetReview.listPage(wire(output(pages), operation, assembly.nextOffset.toInt(), cap, entries), request)
            assertNull(decoded.exitCode)
            val appended = SharedChangesetReview.listAssemblyAppend(assembly, decoded.page!!)
            steps += appended.step
            if (appended.step == ChangesetListStep.Restarted) { slices.clear(); assertEquals(0, appended.consumed.size) } else slices += appended.consumed
            assembly = appended.assembly
            assertEquals(assembly.omittedEntries, appended.omittedEntries)
            assertEquals(assembly, ChangesetListAssembly.from(assembly.json()))
            check(++pages < 200)
        }
        return Assembled(slices, assembly, steps)
    }

    @Test fun statusPagesAssembleOnWholeRecordsAndParsePastTheSingleReadBound() {
        val output = tracked(600)
        assertTrue(output.size > 65_536)
        val result = assemble("status", 600) { output }
        assertTrue(result.steps.size >= 3); assertEquals(ChangesetListStep.Done, result.steps.last())
        assertArrayEquals(output, result.slices.fold(byteArrayOf()) { all, slice -> all + slice })
        val entries = result.slices.flatMap { SharedChangesetReview.status(it, SharedChangesetReview.MAXIMUM_LISTED_ENTRIES, SharedChangesetReview.MAXIMUM_BYTES, false).entries }
        assertEquals(600, entries.size); assertEquals(0, result.assembly.omittedEntries)
        assertEquals(ChangesetBytes("f/0600.txt"), entries.last().path)
        // The v1 parse still stops at 512 entries.
        assertFalse(SharedChangesetReview.status(output).complete)
        val numstat = (1..700).joinToString("") { "3\t1\tsrc/m$it.kt\u0000" }.encodeToByteArray()
        val stats = assemble("numstat", 700, cap = 4096) { numstat }.slices.flatMap {
            SharedChangesetReview.numstat(it, SharedChangesetReview.MAXIMUM_LISTED_ENTRIES, SharedChangesetReview.MAXIMUM_BYTES)
        }
        assertEquals(700, stats.size)
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.numstat(numstat) }
    }

    @Test fun changedEarlierPagesRestartAndTheCapCountsTheRest() {
        val before = tracked(400); val after = tracked(401, "e")
        val result = assemble("status", 401) { if (it == 0) before else after }
        assertEquals(listOf(ChangesetListStep.Next, ChangesetListStep.Restarted), result.steps.take(2))
        assertEquals(1, result.assembly.restarts)
        assertArrayEquals(after, result.slices.fold(byteArrayOf()) { all, slice -> all + slice })
        val untracked = (1..5).joinToString("") { "? node_modules/m$it.js\u0000" }.encodeToByteArray()
        val capped = assemble("status", 5, maximumEntries = 4) { untracked }
        assertEquals(4, capped.assembly.entries); assertEquals(1, capped.assembly.omittedEntries)
    }

    @Test fun pagesRefuseOversizeCapsAndCarryProducerFailures() {
        val request = ChangesetCommandRequest("status", root, offset = 0, maximumBytes = SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES)
        assertEquals(SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES * 2 + 256, SharedChangesetReview.command(request).maximumWireBytes)
        for (cap in listOf(null, SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES + 1, SharedChangesetReview.MAXIMUM_BYTES)) {
            assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(request.copy(maximumBytes = cap)) }
        }
        // Single reads are unchanged.
        assertTrue(SharedChangesetReview.command(ChangesetCommandRequest("status", root)).shell.contains("TESSERA_CHANGESET_EXIT"))
        val failed = SharedChangesetReview.listPage("TESSERA_LIST_EXIT:127\n".encodeToByteArray(), request)
        assertEquals(127, failed.exitCode); assertNull(failed.page)
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.listPage("garbage\n".encodeToByteArray(), request) }
        val page = SharedChangesetReview.listPage(wire("? a\u0000".encodeToByteArray(), "status", 0, 32_000, 1), request).page!!
        val fresh = ChangesetListAssembly("status", SharedChangesetReview.MAXIMUM_LISTED_ENTRIES)
        assertEquals(ChangesetListStep.Done, SharedChangesetReview.listAssemblyAppend(fresh, page).step)
        // Forged state is refused, never trusted.
        for (forged in listOf(fresh.copy(restarts = 65), fresh.copy(entries = 10_001), fresh.copy(nextOffset = -1), fresh.copy(operation = "diff"), fresh.copy(maximumEntries = 0))) {
            assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.listAssemblyAppend(forged, page) }
        }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.listAssemblyAppend(fresh, page.copy(offset = 8)) }
    }

    @Test fun hostProblemsAndGitVersionsUseTheSharedRules() {
        assertEquals(ChangesetHostProblem.GitMissing, SharedChangesetReview.classifyHostProblem(127, "sh: 1: git: not found\n".encodeToByteArray(), false))
        assertEquals(ChangesetHostProblem.GitMissing, SharedChangesetReview.classifyHostProblem(1, "bash: git: command not found".encodeToByteArray(), false))
        assertEquals(ChangesetHostProblem.GitTooOld, SharedChangesetReview.classifyHostProblem(129,
            "unknown option: --config-env=core.fsmonitor=GIT_CONFIG_VALUE_0\nusage: git [--version]".encodeToByteArray(), false))
        assertEquals(ChangesetHostProblem.TimedOut, SharedChangesetReview.classifyHostProblem(null, byteArrayOf(), true))
        assertNull(SharedChangesetReview.classifyHostProblem(128, "fatal: not a git repository".encodeToByteArray(), false))
        // Stderr past the classifier's window is trimmed by the wrapper, not refused.
        assertEquals(ChangesetHostProblem.GitMissing, SharedChangesetReview.classifyHostProblem(127, ByteArray(100_000) { 'x'.code.toByte() }, false))
        assertEquals(ChangesetGitVersion("2.25.1", true), SharedChangesetReview.gitVersion("git version 2.25.1\n".encodeToByteArray()))
        assertEquals(ChangesetGitVersion("2.39.3", false), SharedChangesetReview.gitVersion("git version 2.39.3 (Apple Git-146)\n".encodeToByteArray()))
        assertNull(SharedChangesetReview.gitVersion("bash: git: command not found".encodeToByteArray()))
    }

    @Test fun optInBatchesCarryMorePathsAndBatchSignaturesMatchSingleOnes() {
        val paths = (1..SharedChangesetReview.MAXIMUM_BATCH_PATHS).map { ChangesetBytes("node_modules/pkg/m$it.js") }
        for (operation in listOf("fingerprints", "untrackedNumstats")) {
            val request = ChangesetCommandRequest(operation, root, paths = paths)
            assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(request) }
            val command = SharedChangesetReview.command(request, SharedChangesetReview.MAXIMUM_BATCH_PATHS)
            assertTrue(command.shell.encodeToByteArray().size <= SharedChangesetReview.MAXIMUM_COMMAND_BYTES)
            assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(request, SharedChangesetReview.MAXIMUM_BATCH_PATHS + 1) }
            // The shell is the v1 shell for a batch both accept.
            val small = ChangesetCommandRequest(operation, root, paths = paths.take(3))
            assertEquals(SharedChangesetReview.command(small).shell, SharedChangesetReview.command(small, SharedChangesetReview.MAXIMUM_BATCH_PATHS).shell)
        }
        val frames = "m-rw-r--r--:$head\n".repeat(40).encodeToByteArray()
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.decodeFingerprints(frames, paths.take(40)) }
        assertEquals(40, SharedChangesetReview.decodeFingerprints(frames, paths.take(40), SharedChangesetReview.MAXIMUM_BATCH_PATHS).size)
        val inputs = (0 until 1500).map { ChangesetFileFingerprintInput(ChangesetBytes("f$it"), "1\u0000.M".encodeToByteArray(), "1:1:false".encodeToByteArray(), "h$it".encodeToByteArray()) }
        val batch = SharedChangesetReview.fileFingerprints(inputs)
        assertEquals(1500, batch.size)
        for (index in listOf(0, 1023, 1024, 1499)) {
            val input = inputs[index]
            assertEquals(SharedChangesetReview.fileFingerprint(input.path, input.status, input.numstat, input.contentHash), batch[index])
        }
    }

    @Test fun listOperationsCarryAWholeTenThousandEntryList() {
        val count = SharedChangesetReview.MAXIMUM_LISTED_ENTRIES
        val entries = (0 until count).map { ChangesetStatusEntry("?", "?", "N...", ChangesetBytes("node_modules/pkg-${it / 100}/file-$it.js")) }
        val list = SharedChangesetReview.fileList(ChangesetStatus(entries = entries), emptyList(), null, true)
        assertEquals(count, list.files.size); assertTrue(list.complete)
        val files = list.files.map { ChangesetFileFingerprint(it.path, "%016x".format(it.path.hashCode())) }
        val fingerprint = SharedChangesetReview.fingerprint("s", ByteArray(1_500_000), byteArrayOf(), files, true)
        assertEquals(count, fingerprint.files.size)
        assertTrue(SharedChangesetReview.accepts(fingerprint, fingerprint))
        assertTrue(SharedChangesetReview.refresh(ChangesetRefreshState(fingerprint = fingerprint), 1, true, fingerprint).fetchPaths.isEmpty())
        assertFalse(SharedChangesetReview.interpretationChanged(fingerprint, fingerprint, ChangesetStatus(entries = entries), ChangesetStatus(entries = entries)))
    }
}
