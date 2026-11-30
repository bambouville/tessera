package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.*
import com.bambouville.tessera.design.keepingKnownCount
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ChangesetEntryLookupTest {
    @Before fun core() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private fun wire(body: String, exit: Int = 0) = ChangesetExecResult(
        (body + "\nTESSERA_CHANGESET_EXIT:$exit\n").encodeToByteArray(), "failure /private/repository/file".encodeToByteArray(), 0)
    /** Status is read as list pages; a failed producer prints its status instead of a frame. */
    private fun listWire(script: String, body: String, exit: Int = 0) = ChangesetExecResult(
        if (exit == 0) changesetListFrame(script, body.encodeToByteArray())!! else "TESSERA_LIST_EXIT:$exit\n".encodeToByteArray(),
        "failure /private/repository/file".encodeToByteArray(), 0)
    private fun listPage(operation: String, root: ChangesetBytes) =
        SharedChangesetReview.command(changesetListRequest(ChangesetCommandRequest(operation, root))).shell

    @Test fun entryArrivesBeforeDelayedCountAndNeverReadsNumstats() = runTest {
        val fake = ChangesetDelayedExec(fileCount = 3, untrackedCount = 2).apply { holdWorktrees = true }
        val lookup = ChangesetEntryLookup({ true }, route = { "session" }, dispatcher = StandardTestDispatcher(testScheduler),
            exec = { _, script, cap -> fake.run(script, cap) })
        val seen = mutableListOf<com.bambouville.tessera.design.ChangesetLocation?>()
        val job = launch { lookup.updates("host", fake.root.text).toList(seen) }
        advanceUntilIdle()
        assertEquals(listOf(-1), seen.map { it!!.count })
        assertEquals("feature/speed", seen.single()!!.branch)
        assertFalse(job.isCompleted)
        fake.worktreeGate.complete(Unit)
        advanceUntilIdle(); job.join()
        assertEquals(listOf(-1, 3), seen.map { it!!.count })
        assertEquals(setOf("locate", "status", "worktrees"), fake.calls.map { it.operation }.toSet())
    }

    @Test fun cancellationDuringCountPropagatesWithoutFailureDiagnostics() = runTest {
        val fake = ChangesetDelayedExec().apply { holdWorktrees = true }
        val records = mutableListOf<Map<String, String>>()
        val lookup = ChangesetEntryLookup({ true }, { _, fields -> records += fields }, route = { "session" },
            dispatcher = StandardTestDispatcher(testScheduler), exec = { _, script, cap -> fake.run(script, cap) })
        val job = launch { lookup.updates("host", fake.root.text).toList() }
        advanceUntilIdle()
        job.cancelAndJoin()
        assertEquals(listOf("success"), records.map { it["reason"] })
        assertEquals(0, fake.inFlight)
    }

    @Test fun countExcludesIgnoredAndNestedWorktreeEntriesAndKeepsCleanZero() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        val status = listPage("status", fake.root)
        var clean = false
        val lookup = ChangesetEntryLookup({ true }, route = { "files-channel" }, dispatcher = StandardTestDispatcher(testScheduler),
            exec = { _, script, cap -> if (script == status) listWire(script, if (clean) "" else "? ordinary\u0000? .worktrees/fix/hidden\u0000! ignored\u0000") else fake.run(script, cap) })
        assertEquals(1, lookup.updates("host", fake.root.text).toList().last()!!.count)
        clean = true
        assertEquals(0, lookup.updates("host", fake.root.text).toList().last()!!.count)
    }

    @Test fun everyFailureKindHasBoundedStructuredEvidenceAndNoRepeatedPollLines() = runTest {
        val records = mutableListOf<Map<String, String>>()
        val dispatcher = StandardTestDispatcher(testScheduler)
        var active = false
        var route = "none"
        var result: ChangesetExecResult? = null
        var thrown: Exception? = null
        val lookup = ChangesetEntryLookup({ active }, { code, fields -> assertEquals("changeset-entry", code); records += fields },
            route = { route }, dispatcher = dispatcher, exec = { _, _, _ -> thrown?.let { throw it }; result })
        suspend fun attempt(reason: String, stage: String = "locate") {
            repeat(3) { assertEquals(listOf<com.bambouville.tessera.design.ChangesetLocation?>(null), lookup.updates("host", "/private/repo").toList()) }
            assertEquals(reason, records.last()["reason"])
            assertEquals(stage, records.last()["stage"])
            assertEquals(1, records.count { it["reason"] == reason })
            assertTrue(records.last().getValue("elapsed-ms").toLong() >= 0)
            assertFalse(records.last().values.any { it.contains("/private/") })
        }
        attempt("not-foreground", "route")
        active = true; attempt("no-route", "route")
        route = "session"; attempt("exec-null")
        result = wire("").copy(exitStatus = 7); attempt("exit-7")
        result = wire("").copy(capped = true); attempt("capped")
        result = wire("", 128); attempt("exit-128")
        // Shared decoder rejects a wire beyond the payload cap + framing allowance.
        result = wire("x".repeat(524_289)); attempt("decode")
        thrown = java.io.IOException("must not log exception text /private/repo")
        attempt("IOException")
        assertEquals(8, records.size)
    }

    @Test fun malformedPayloadKeepsItsMatchingStderrForLocateStatusAndWorktrees() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        for (operation in listOf("locate", "status", "worktrees")) {
            val script = if (operation == "status") listPage(operation, fake.root) else SharedChangesetReview.command(ChangesetCommandRequest(operation, fake.root)).shell
            val records = mutableListOf<Map<String, String>>()
            val lookup = ChangesetEntryLookup({ true }, { _, fields -> records += fields }, route = { "session" },
                dispatcher = StandardTestDispatcher(testScheduler), exec = { _, command, cap ->
                    if (command == script) wire("invalid").copy(stderr = "$operation detail".encodeToByteArray()) else fake.run(command, cap)
                })
            val values = lookup.updates("host", fake.root.text).toList()
            assertEquals(if (operation == "locate") null else -1, values.last()?.count)
            val failure = records.last()
            assertEquals("decode", failure["reason"])
            assertEquals("$operation detail", failure["stderr"])
            assertEquals(if (operation == "locate") "locate" else "summary", failure["stage"])
        }
    }

    @Test fun summaryFailureKeepsLocationAndFirstSuccessIsSharedAcrossLookups() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        val locate = SharedChangesetReview.command(ChangesetCommandRequest("locate", fake.root)).shell
        val records = mutableListOf<Map<String, String>>()
        val lookup = ChangesetEntryLookup({ true }, { _, fields -> records += fields }, route = { "session" },
            dispatcher = StandardTestDispatcher(testScheduler), exec = { _, script, cap ->
                if (script == locate) fake.run(script, cap) else if ("TESSERA_LIST_PAGE_V1" in script) listWire(script, "", 2) else wire("", 2)
            })
        repeat(3) {
            val values = lookup.updates("host", fake.root.text).toList()
            assertEquals(1, values.size); assertEquals(-1, values.single()!!.count)
        }
        assertEquals(listOf("success", "exit-2"), records.map { it["reason"] })
        assertEquals(listOf("locate", "summary"), records.map { it["stage"] })
    }

    @Test fun diagnosticsKeysIncludeHostAndDirectoryAndScrubPathsSecretsAndByteBound() {
        val records = mutableListOf<Map<String, String>>()
        val diagnostics = ChangesetEntryDiagnostics { _, fields -> records += fields }
        for ((host, dir) in listOf("h1" to "/one", "h1" to "/two", "h2" to "/one")) repeat(5) {
            diagnostics.record(host, dir, "summary", "decode", "files-channel", 9,
                "password=private /full/path with spaces\n${"界".repeat(150)}".encodeToByteArray())
        }
        assertEquals(3, records.size)
        records.forEach {
            assertFalse(it.getValue("stderr").contains("private")); assertFalse(it.getValue("stderr").contains("/full"))
            assertTrue(it.getValue("stderr").encodeToByteArray().size <= 120)
        }
    }

    @Test fun ordinaryFoldersOutsideRepositoriesWriteNoLineAndTheKeySetIsBounded() {
        val records = mutableListOf<Map<String, String>>()
        val diagnostics = ChangesetEntryDiagnostics { _, fields -> records += fields }
        val outside = "fatal: not a git repository (or any of the parent directories): .git".encodeToByteArray()
        diagnostics.record("h", "/tmp", "locate", "exit-128", "session", 3, outside)
        assertTrue(records.isEmpty())
        // Other locate failures (dubious ownership also exits 128) still record.
        diagnostics.record("h", "/srv", "locate", "exit-128", "session", 3, "fatal: detected dubious ownership".encodeToByteArray())
        assertEquals(1, records.size)
        repeat(ChangesetEntryDiagnostics.MAXIMUM_SEEN * 3) { diagnostics.record("h", "/d$it", "summary", "capped", "session", 1, byteArrayOf()) }
        assertEquals(1 + ChangesetEntryDiagnostics.MAXIMUM_SEEN * 3, records.size)
        // The oldest keys were dropped, so the earliest folder may record again; the newest stay de-duplicated.
        diagnostics.record("h", "/d${ChangesetEntryDiagnostics.MAXIMUM_SEEN * 3 - 1}", "summary", "capped", "session", 1, byteArrayOf())
        assertEquals(1 + ChangesetEntryDiagnostics.MAXIMUM_SEEN * 3, records.size)
    }

    @Test fun aFreshUncountedLocationKeepsTheCountAlreadyShown() {
        val shown = com.bambouville.tessera.design.ChangesetLocation("/repo", "main", 4)
        assertEquals(4, shown.copy(count = -1).keepingKnownCount(shown).count)
        assertEquals(7, shown.copy(count = 7).keepingKnownCount(shown).count)
        assertEquals(-1, shown.copy(count = -1).keepingKnownCount(null).count)
        assertEquals(-1, com.bambouville.tessera.design.ChangesetLocation("/other", "main", -1).keepingKnownCount(shown).count)
    }
}
