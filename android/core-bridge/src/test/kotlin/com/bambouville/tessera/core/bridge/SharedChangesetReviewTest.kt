package com.bambouville.tessera.core.bridge

import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SharedChangesetReviewTest {
    private fun fixture(relative: String): File = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
        .map { File(it, "Packages/TesseraCore/Tests/$relative") }.first { it.exists() }
    private fun bytes(name: String): ByteArray = fixture("TesseraArtifactsCoreTests/Fixtures/$name").readBytes()
    private fun text(value: String) = value.encodeToByteArray()

    @Test fun prefixFramesBindBothContinuationKindsAndFailuresArePerFile() {
        val patch = text("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,600 +1,600 @@\n" + "-old\n".repeat(600) + "+new\n".repeat(600))
        val command = ChangesetCommandRequest("diff", ChangesetBytes("/repo"), path = ChangesetBytes("f"), checked = true)
        val frames = List(8) { "" } + patch.joinToString("") { "%02x".format(it.toInt() and 255) }
        val output = SharedChangesetReview.decodeCheckedDiff(text("TESSERA_DIFF_PAGE_V3\nworking\n0\n${patch.size}\n-1\n1\n" + frames.joinToString("\n") + "\n"), command)
        assertEquals(1L, output.prefixChecksum)
        val first = SharedChangesetReview.diffPage(output)
        assertNotNull(first.continuation); assertNotNull(first.metadata.nextPrefixChecksum)
        val offset = first.nextOffset!!.toInt()
        val checksum = java.util.zip.Adler32().apply { update(patch, 0, offset) }.value
        assertEquals(checksum, first.metadata.nextPrefixChecksum)
        assertEquals(checksum, first.continuation!!.prefixChecksum)
        assertTrue(equalJson(first.continuation.json(), ChangesetHunkContinuation.from(first.continuation.json()).json()))
        val resumed = output.copy(offset = offset.toLong(), patch = patch.copyOfRange(offset, patch.size), prefixChecksum = checksum)
        assertNull(SharedChangesetReview.diffPage(resumed, first.metadata, first.nextHunkIndex, first.continuation).failure)
        assertEquals("changed", SharedChangesetReview.diffPage(resumed.copy(prefixChecksum = checksum + 1), first.metadata, first.nextHunkIndex, first.continuation).failure)
        assertEquals("changed", SharedChangesetReview.diffPage(resumed.patch, offset = resumed.offset, metadata = first.metadata, firstHunkIndex = first.nextHunkIndex, continuation = first.continuation).failure)
        val boundary = SharedChangesetReview.diffPage(text("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n@@ -20 +20 @@\n-c"), capped = true, prefixChecksum = 1)
        assertNull(boundary.continuation)
        assertEquals("changed", SharedChangesetReview.diffPage(text("@@ -20 +20 @@\n-c\n+d\n"), offset = boundary.nextOffset!!, metadata = boundary.metadata, firstHunkIndex = boundary.nextHunkIndex, prefixChecksum = 99).failure)
        assertEquals("malformedOutput", SharedChangesetReview.diffPage(text("invalid patch\n")).failure)
        assertNull(SharedChangesetReview.diffPage(output).failure)
        val restored = ChangesetFile.from(first.metadata.json())
        assertEquals(first.metadata.nextPrefixChecksum, restored.nextPrefixChecksum)
    }
    @Test fun scanFlagsAndAdjacentMinifiedLinesCrossJni() {
        val shell = SharedChangesetReview.command(ChangesetCommandRequest("status", ChangesetBytes("/repo"))).shell
        shell.split("command git ").drop(1).forEach { assertTrue(it.startsWith("--config-env=core.fsmonitor=GIT_CONFIG_VALUE_0 ")) }
        assertTrue(shell.contains("GIT_CONFIG_VALUE_0=''")); assertFalse(shell.contains("core.fsmonitor=false"))
        val patch = text("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-" + "a".repeat(50_000) + "\n+" + "b".repeat(50_000) + "\n")
        val first = SharedChangesetReview.diffPage(patch.copyOfRange(0, SharedChangesetReview.MAXIMUM_BYTES), capped = true)
        assertFalse(first.requiresLargerWindow); assertEquals(1, first.file.hunks.single().lines.size)
        val next = SharedChangesetReview.diffPage(patch.copyOfRange(first.nextOffset!!.toInt(), patch.size), offset = first.nextOffset, metadata = first.metadata, firstHunkIndex = first.nextHunkIndex, continuation = first.continuation)
        assertTrue(next.file.complete); assertEquals(50_000, next.file.hunks.single().lines.single().content.bytes.size)
    }
    @Test fun batchRequestsAndFingerprintFramesRoundTrip() {
        val paths = listOf(ChangesetBytes("new\nname"), ChangesetBytes(byteArrayOf(0xff.toByte())))
        for (operation in listOf("fingerprints", "untrackedNumstats", "diffs")) {
            val request = ChangesetCommandRequest(operation, ChangesetBytes("/repo"), paths = paths,
                originalPaths = listOf(null, ChangesetBytes("old")))
            assertEquals(request, ChangesetCommandRequest.from(request.json()))
            val command = SharedChangesetReview.command(request)
            assertTrue(command.readOnly)
            assertTrue(command.shell.encodeToByteArray().size <= SharedChangesetReview.MAXIMUM_COMMAND_BYTES)
        }
        val frames = SharedChangesetReview.decodeFingerprints(text("000aff\n31320a\n"), paths)
        assertEquals(paths, frames.map { it.path })
        assertArrayEquals(byteArrayOf(0, 10, 0xff.toByte()), frames[0].bytes)
        assertArrayEquals(text("12\n"), frames[1].bytes)
        for (length in listOf(40, 64)) {
            val hash = "a".repeat(length)
            assertArrayEquals(text("TESSERA_FP_V2\n-rw-r--r--\n" + hash + "\n"), SharedChangesetReview.decodeFingerprints(text("m-rw-r--r--:" + hash + "\n"), listOf(paths[0])).single().bytes)
        }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.decodeFingerprints(text("0\n"), paths) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.decodeFingerprints(text("h" + "a".repeat(40) + "\n"), listOf(paths[0])) }
        for (bad in listOf(emptyList(), List(SharedChangesetReview.MAXIMUM_PATHS + 1) { ChangesetBytes("p") }, listOf(ChangesetBytes("../bad")))) {
            assertThrows(IllegalArgumentException::class.java) {
                SharedChangesetReview.command(ChangesetCommandRequest("fingerprints", ChangesetBytes("/repo"), paths = bad))
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            SharedChangesetReview.command(ChangesetCommandRequest("diffs", ChangesetBytes("/repo"), paths = paths, originalPaths = emptyList()))
        }
    }
    @Test fun previewRejectsRealEncodedSizeLimit() {
        val anchor = ChangesetAnchor(path = ChangesetBytes("f"), startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("x")))
        val document = ChangesetDocument(workingTree = ChangesetBytes("/repo"), branch = "main", createdAt = "2026-11-16",
            comments = (0 until 5).map { ChangesetComment(it.toString(), anchor, "x".repeat(14000)) })
        val preview = SharedChangesetReview.preview(document, "")
        assertEquals("tooLarge", preview.failure)
        assertNull(preview.text)
    }
    @Test fun sharedAbiGoldenVectors() {
        val vectors = JSONArray(fixture("TesseraCoreABITests/Fixtures/changeset-review-v1.json").readText())
        for (i in 0 until vectors.length()) {
            val vector = vectors.getJSONObject(i)
            if (vector.optBoolean("refused", false)) {
                assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.exchange(vector.getJSONObject("request")) }
            } else {
                assertTrue(vector.getString("name"), equalJson(SharedChangesetReview.exchange(vector.getJSONObject("request")), vector.getJSONObject("response")))
            }
        }
    }
    @Test fun realGitParsersAndByteCodecs() {
        val status = SharedChangesetReview.status(bytes("status-v2.bin"))
        assertTrue(status.complete)
        assertTrue(status.entries.map { it.kind }.containsAll(listOf("1", "2", "u", "?", "!")))
        assertEquals("rename old.txt", status.entries.first { it.kind == "2" }.originalPath?.text)
        val stats = SharedChangesetReview.numstat(bytes("rename-numstat.bin"))
        assertEquals("new\nname", stats[0].path.text); assertTrue(stats[1].binary)
        assertEquals(2, SharedChangesetReview.worktrees(bytes("worktrees.bin")).size)
        val branch = SharedChangesetReview.branches(bytes("branches.bin")).first()
        assertTrue(equalJson(branch.json(), ChangesetBranch.from(branch.json()).json()))
        assertTrue(branch.json().has("object")); assertFalse(branch.json().has("`object`"))
        val invalid = ChangesetBytes(byteArrayOf(0xff.toByte(), 13))
        assertEquals(invalid, ChangesetBytes.from(invalid.json()))
        assertTrue(equalJson(status.json(), ChangesetStatus.from(status.json()).json()))
    }
    @Test fun crlfAndLongNonUtf8Diffs() {
        val diff = SharedChangesetReview.diff(bytes("content.patch"))
        assertTrue(diff.complete)
        val file = diff.files.single()
        val stream = SharedChangesetReview.fullFile(file, bytes("content.base"), bytes("content.new"))
        assertTrue(stream.complete)
        assertEquals(4, stream.rows.count { it.line != null })
        assertEquals(false, file.hunks.single().lines.last().hasNewline)
        assertEquals(4, SharedChangesetReview.changes(file).rows.count { it.line != null })
        assertTrue(SharedChangesetReview.pairedRows(file.hunks.single()).isNotEmpty())
        val raw = SharedChangesetReview.diff(bytes("bytes.patch"))
        assertEquals(8192, raw.files.single().hunks.single().lines.last().content.bytes.size)
        assertTrue(equalJson(raw.json(), ChangesetDiff.from(raw.json()).json()))
    }
    @Test fun normalizedCrlfFullFileAndMalformedRangeRejection() {
        val patch = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n same\n-old\n+new\n"
        val file = SharedChangesetReview.diff(text(patch)).files.single()
        assertTrue(SharedChangesetReview.fullFile(file, text("same\nold\n"), text("same\r\nnew\r\n")).complete)
        val bad = file.copy(hunks = listOf(file.hunks.single().copy(oldStart = Int.MAX_VALUE.toLong(), oldCount = 0)))
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.fullFile(bad, byteArrayOf(), byteArrayOf()) }
        val unchanged = file.copy(hunks = emptyList())
        val stream = SharedChangesetReview.fullFile(unchanged, text("same\n".repeat(2000)), text("same\n".repeat(2000)))
        assertTrue(stream.capped); assertFalse(stream.complete); assertEquals(1536, stream.rows.size)
    }
    @Test fun navigationAndBudgetStayUsableAcrossJni() {
        val patch = "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,10000 @@\n" + "+x\n".repeat(10000)
        val diff = SharedChangesetReview.diff(text(patch))
        assertTrue(diff.capped); assertFalse(diff.complete)
        assertEquals(1024, diff.files.single().hunks.single().lines.size)
        assertEquals(1024, SharedChangesetReview.pairedRows(diff.files.single().hunks.single()).size)
        val targets = SharedChangesetReview.changeIndex(diff.files)
        assertEquals(targets.first(), SharedChangesetReview.step(targets, null, 0, true))
        assertEquals(targets.first(), SharedChangesetReview.step(targets, targets.first(), 0, false))
        assertEquals(2, SharedChangesetReview.stepFile(3, 0, false)); assertNull(SharedChangesetReview.stepFile(0, 0, true))
    }
    @Test fun anchorsAreMovedMissingOrAmbiguous() {
        val anchor = ChangesetAnchor(path = ChangesetBytes("f"), side = "new", startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("line")))
        assertEquals(2, SharedChangesetReview.reanchor(anchor, anchor.path, text("insert\nline\n")).anchor.startLine)
        assertEquals("missing", SharedChangesetReview.reanchor(anchor, anchor.path, text("gone\n")).state)
        assertEquals("ambiguous", SharedChangesetReview.reanchor(anchor, anchor.path, text("line\nline\n")).state)
        assertTrue(equalJson(anchor.json(), ChangesetAnchor.from(anchor.json()).json()))
    }
    @Test fun normalizedContextWinsAndEqualContextIsAmbiguousAcrossJni() {
        val anchor = ChangesetAnchor(path = ChangesetBytes("f"), startLine = 2, endLine = 2,
            quotedLines = listOf(ChangesetBytes("same")), contextBefore = listOf(ChangesetBytes("target")))
        val matched = SharedChangesetReview.reanchor(anchor, anchor.path, text("target\nsame\r\nother\nsame\n"))
        assertEquals(2L, matched.anchor.startLine)
        assertEquals("ambiguous", SharedChangesetReview.reanchor(anchor, anchor.path, text("target\nsame\r\ntarget\nsame\n")).state)
        assertEquals(1L, SharedChangesetReview.reanchor(anchor.copy(contextBefore = emptyList(), contextAfter = listOf(ChangesetBytes("target"))),
            anchor.path, text("same\r\ntarget\nsame\nother\n")).anchor.startLine)
    }
    @Test fun oversizedIdentifiersPathsQuotesAndCommentsAreRefusedAcrossJni() {
        val file = SharedChangesetReview.diff(text("diff --git a/f b/f\nold mode 100644\nnew mode 100755\n")).files.single()
        val contents = text("x\n".repeat(10000))
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.fullFile(file.copy(id = "x".repeat(500000)), contents, contents) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.changes(file.copy(newPath = ChangesetBytes("x".repeat(4097)))) }
        val anchor = ChangesetAnchor(path = ChangesetBytes("f"), startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("x".repeat(16385))))
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.reanchor(anchor, anchor.path, text("x\n")) }
        val doc = ChangesetDocument(workingTree = ChangesetBytes("/r"), branch = "main", createdAt = "now", headCommit = null,
            comments = emptyList(), overallComment = "x".repeat(16385))
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.document(doc) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(ChangesetCommandRequest("status", ChangesetBytes("/" + "x".repeat(4096)))) }
        val capped = SharedChangesetReview.fullFile(file, contents, contents)
        assertTrue(capped.capped); assertFalse(capped.complete); assertEquals(1536, capped.rows.size)
    }
    @Test fun refreshBackoffChangedFilesAndFingerprinting() {
        val first = SharedChangesetReview.refresh(ChangesetRefreshState(), 0, true)
        assertTrue(first.probeMetadata); assertTrue(first.probeContents)
        val failure = SharedChangesetReview.refresh(first.state, 1, true, failed = true)
        assertEquals(3000L, failure.delayMillis)
        assertFalse(SharedChangesetReview.refresh(failure.state, 2, true).probeContents)
        val a = SharedChangesetReview.fileFingerprint(ChangesetBytes("a"), text("s"), text("1"), text("hash-a"))
        val b = SharedChangesetReview.fileFingerprint(a.path, text("s"), text("1"), text("hash-b"))
        assertNotEquals(a.signature, b.signature)
        val fp = SharedChangesetReview.fingerprint("tree:head", text("s"), text("1"), listOf(a), true)
        val observed = SharedChangesetReview.refresh(first.state, 3, true, fp)
        assertEquals(listOf(a.path), observed.fetchPaths)
        assertTrue(SharedChangesetReview.refresh(observed.state, 4, true, fp).fetchPaths.isEmpty())
        val changed = SharedChangesetReview.refresh(observed.state, 5, true, fp.copy(files = listOf(b)))
        assertEquals(listOf(a.path), changed.fetchPaths)
        val hidden = SharedChangesetReview.refresh(changed.state, 2000, false)
        assertEquals(30000L, hidden.delayMillis)
        assertTrue(SharedChangesetReview.refresh(hidden.state, 2001, true).probeMetadata)
        assertTrue(equalJson(changed.json(), ChangesetRefreshDecision.from(changed.json()).json()))
    }
    @Test fun agentsAreGroupedByWorktreeAndHost() {
        val agents = listOf(ChangesetAgent("other", "h", ChangesetBytes("/repo-suffix")), ChangesetAgent("linked", "h", ChangesetBytes("/linked/sub")), ChangesetAgent("here", "h", ChangesetBytes("/repo/src")), ChangesetAgent("remote", "else", ChangesetBytes("/repo")))
        val groups = SharedChangesetReview.agents(agents, "h", ChangesetBytes("/repo"), listOf(ChangesetWorktree(ChangesetBytes("/linked"))))
        assertEquals(listOf("here"), groups.workingTree.map { it.id })
        assertEquals(listOf("linked"), groups.repository.map { it.id })
        assertEquals(listOf("other"), groups.host.map { it.id })
    }
    @Test fun fileListNamesARenameSourceOnlyForRenames() {
        // A deleted file listed "Renamed from <its own path>": old ≠ new held because new was null.
        val patch = "diff --git a/delete.txt b/delete.txt\ndeleted file mode 100644\n--- a/delete.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n" +
            "diff --git a/added.txt b/added.txt\nnew file mode 100644\n--- /dev/null\n+++ b/added.txt\n@@ -0,0 +1 @@\n+new\n" +
            "diff --git a/old.txt b/new.txt\nsimilarity index 100%\nrename from old.txt\nrename to new.txt\n"
        val files = SharedChangesetReview.fileList(null, emptyList(), SharedChangesetReview.diff(text(patch)), true).files.associateBy { it.path.text }
        assertEquals("deleted", files.getValue("delete.txt").change); assertNull(files.getValue("delete.txt").originalPath)
        assertEquals("added", files.getValue("added.txt").change); assertNull(files.getValue("added.txt").originalPath)
        assertEquals("renamed", files.getValue("new.txt").change); assertEquals("old.txt", files.getValue("new.txt").originalPath?.text)
    }
    @Test fun sharedFileListCleanAndMergePolicy() {
        assertTrue(SharedChangesetReview.fileList(ChangesetStatus(), emptyList(), null, true).canCompare)
        assertFalse(SharedChangesetReview.fileList(ChangesetStatus(complete = false), emptyList(), null, true).clean)
        val list = SharedChangesetReview.fileList(SharedChangesetReview.status(bytes("status-v2.bin")), SharedChangesetReview.numstat(bytes("numstat.bin")), SharedChangesetReview.diff(bytes("changes.patch")), true)
        assertFalse(list.clean); assertTrue(list.canCompare)
        assertFalse(SharedChangesetReview.fileList(ChangesetStatus(), emptyList(), null, false).canCompare)
        assertFalse(SharedChangesetReview.fileList(SharedChangesetReview.status(bytes("status-v2.bin")), emptyList(), null, false).canCompare)
        assertEquals(ChangesetComparisonRange("chosen", "head"), SharedChangesetReview.comparisonRange("head", "chosen", false))
        assertEquals(ChangesetComparisonRange("head", "chosen"), SharedChangesetReview.comparisonRange("head", "chosen", true))
        assertTrue(list.files.any { it.change == "conflicted" }); assertTrue(list.files.any { it.change == "untracked" })
        assertTrue(list.files.any { it.binary }); assertFalse(list.files.any { it.path.text == "ignored/" })
    }
    @Test fun tabKeysAndAtomicRefreshAcceptance() {
        assertEquals(SharedChangesetReview.workingTreeKey("h", ChangesetBytes("/tree")), SharedChangesetReview.workingTreeKey("h", ChangesetBytes("/tree/")))
        assertNotEquals(SharedChangesetReview.workingTreeKey("h", ChangesetBytes("/tree")), SharedChangesetReview.workingTreeKey("h", ChangesetBytes("/linked")))
        val before = ChangesetFingerprint("scope", "m", emptyList())
        assertTrue(SharedChangesetReview.accepts(before, before))
        assertFalse(SharedChangesetReview.accepts(before, before.copy(metadata = "other")))
        assertFalse(SharedChangesetReview.accepts(before.copy(complete = false), before.copy(complete = false)))
    }
    @Test fun commandsDeliveryAndFraming() {
        for (op in listOf("locate", "worktrees", "status", "numstat", "diff", "untrackedDiff", "untrackedNumstat", "content", "branches", "defaultBranch", "mergeBase", "commitCount", "fingerprint")) {
            val command = SharedChangesetReview.command(ChangesetCommandRequest(op, ChangesetBytes("/repo"), path = ChangesetBytes("file"), base = "main"))
            assertTrue(command.readOnly); assertTrue(command.shell.contains("GIT_OPTIONAL_LOCKS=0"))
            assertTrue(command.shell.contains("LC_ALL=C")); assertTrue(command.shell.contains("head -c ${command.maximumWireBytes}"))
        }
        val output = SharedChangesetReview.decodeOutput(text("ok\nTESSERA_CHANGESET_EXIT:0\n"), 100)
        assertTrue(output.complete); assertArrayEquals(text("ok"), output.bytes)
        assertTrue(SharedChangesetReview.decodeOutput(text("incomplete"), 100).capped)
        val doc = ChangesetDocument(workingTree = ChangesetBytes("/repo"), branch = "feature", headCommit = "abc", createdAt = "2026-11-15T00:00:00Z", comments = listOf(ChangesetComment("c1", ChangesetAnchor(path = ChangesetBytes("f"), startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("line"))), "check")))
        val decoded = JSONObject(SharedChangesetReview.document(doc).decodeToString())
        assertEquals("tessera.changeset-review", decoded.getString("kind")); assertEquals(1, decoded.getInt("version"))
        assertTrue(equalJson(decoded, ChangesetDocument.from(decoded).json()))
        assertTrue(SharedChangesetReview.write(doc, "20261115", "nonce").shell.contains("set -C"))
        assertTrue(SharedChangesetReview.pointer("/tmp/a b.json").contains("\"/tmp/a b.json\""))
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(ChangesetCommandRequest("diff", ChangesetBytes("/repo"), path = ChangesetBytes("../bad"))) }
    }
    @Test fun checkedEvidenceAndContinuationPageCodecs() {
        val request = ChangesetCommandRequest("diff", ChangesetBytes("/repo"), path = ChangesetBytes("f"), checked = true, offset = 7L, prefixChecksum = 123L)
        assertEquals(request, ChangesetCommandRequest.from(request.json()))
        assertEquals(request.copy(checked = false), ChangesetCommandRequest.from(request.copy(checked = false).json()))
        val head = "a".repeat(40)
        val fp = text("TESSERA_FP_V2\n-rw-r--r--\n" + head + "\n")
        val patch = text("diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-old\n+new\n")
        val command = request.copy(operation = "untrackedDiff", offset = 0, maximumBytes = 1024, prefixChecksum = null)
        val statusBytes = text("? f\u0000")
        // The first two evidence slots are HEAD OIDs, not file fingerprints.
        // Swift decodeCheckedDiff requires an OID plus LF in each HEAD slot.
        val frames = listOf(text("$head\n"), text("$head\n"), fp, fp, byteArrayOf(), byteArrayOf(), statusBytes, statusBytes, patch)
        val wire = text("TESSERA_DIFF_PAGE_V2\nuntracked\n0\n${patch.size}\n-1\n" + frames.joinToString("\n") { bytes -> bytes.joinToString("") { "%02x".format(it.toInt() and 255) } } + "\n")
        val output = SharedChangesetReview.decodeCheckedDiff(wire, command)
        assertArrayEquals(fp, output.before); assertArrayEquals(fp, output.after)
        assertArrayEquals(patch, output.patch); assertFalse(output.patchCapped)
        assertTrue(equalJson(output.json(), ChangesetCheckedDiff.from(output.json()).json()))
        val status = SharedChangesetReview.status(statusBytes)
        assertEquals("unverifiable", SharedChangesetReview.validateCheckedDiff(output, command, head, status, fp))
        assertEquals("accepted", SharedChangesetReview.validateCheckedDiff(output, command, head, status, fp, stableInterpretation = true))
        assertEquals("changed", SharedChangesetReview.validateCheckedDiff(output.copy(headAfter = "b".repeat(40)), command, head, status, fp, stableInterpretation = true))
        val trackedBytes = text("1 .M N... 100644 100644 100644 $head $head f\u0000")
        val tracked = output.copy(mode = "working", statusBefore = trackedBytes, statusAfter = trackedBytes)
        val trackedCommand = command.copy(operation = "diff")
        val trackedStatus = SharedChangesetReview.status(trackedBytes)
        assertEquals("accepted", SharedChangesetReview.validateCheckedDiff(tracked, trackedCommand, head, trackedStatus, fp, stableInterpretation = true))
        assertEquals("changed", SharedChangesetReview.validateCheckedDiff(tracked.copy(headAfter = "b".repeat(40)), trackedCommand, head, trackedStatus, fp, stableInterpretation = true))
        val page = SharedChangesetReview.diffPage(output)
        assertEquals(1, page.nextHunkIndex); assertNull(page.nextOffset)
        assertFalse(page.incompleteHunk)
        val continuation = text("@@ -20 +20 @@\n-old\n+new\n")
        // This deliberately carries far more than one ABI payload in old rows.
        // diffPage must serialize ONLY metadata; a raw request would be refused.
        val largeFile = page.file.copy(hunks = listOf(page.file.hunks.single().copy(lines = List(40_000) { page.file.hunks.single().lines.first() })))
        val next = SharedChangesetReview.diffPage(continuation, offset = patch.size.toLong(), metadata = largeFile, firstHunkIndex = 1)
        assertTrue(next.file.hunks.single().id.endsWith(":ph:1"))
        assertEquals(20L, next.file.hunks.single().lines.first().oldLine)
        assertTrue(next.metadata.hunks.isEmpty())
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.decodeCheckedDiff(wire.copyOf(wire.size - 1), command) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(request.copy(offset = -1)) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.command(request.copy(base = "main", revision = head)) }
    }
    @Test fun pageBoundariesAndOversizedHunksAreExplicitAcrossJni() {
        val header = "diff --git a/f b/f\n--- a/f\n+++ b/f\n"
        val hunk = "@@ -1 +1 @@\n-a\n+b\n"
        val first = SharedChangesetReview.diffPage(text(header + hunk + "@@ -20 +20 @@\n-c"), capped = true)
        assertEquals((header + hunk).length.toLong(), first.nextOffset)
        assertEquals(1, first.nextHunkIndex); assertFalse(first.incompleteHunk)
        val next = SharedChangesetReview.diffPage(text("@@ -20 +20 @@\n-c\n+d\n"), offset = first.nextOffset!!, metadata = first.metadata, firstHunkIndex = first.nextHunkIndex)
        val whole = SharedChangesetReview.diffPage(text(header + hunk + "@@ -20 +20 @@\n-c\n+d\n"))
        assertTrue(equalJson(whole.file.hunks.last().json(), next.file.hunks.single().json()))
        val huge = text("@@ -1,600 +1,600 @@\n" + "-a\n".repeat(600) + "+b\n".repeat(600))
        val partial = SharedChangesetReview.diffPage(huge, offset = header.length.toLong(), metadata = first.metadata, lookaheadComplete = true)
        assertFalse(partial.incompleteHunk); assertFalse(partial.file.complete); assertNotNull(partial.nextOffset)
        assertEquals(512, partial.file.hunks.single().lines.size)
        val token = partial.continuation!!
        assertTrue(equalJson(token.json(), ChangesetHunkContinuation.from(token.json()).json()))
        val rest = SharedChangesetReview.diffPage(huge.copyOfRange((token.offset - header.length).toInt(), huge.size),
            offset = token.offset, metadata = partial.metadata, firstHunkIndex = partial.nextHunkIndex, continuation = token)
        assertTrue(rest.continuesHunk); assertEquals(partial.file.hunks.single().id, rest.file.hunks.single().id)
        assertEquals(512, rest.file.hunks.single().lines.size)
        assertEquals("malformedOutput", SharedChangesetReview.diffPage(text("+mid-hunk\n"), offset = 100, metadata = first.metadata).failure)
    }

    @Test fun fortyThousandLineSingleHunkResumesAcrossJni() {
        val patch = text("diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,40000 @@\n" +
            (0 until 40_000).joinToString("") { "+line $it\r\n" })
        var offset = 0L
        var index = 0
        var metadata: ChangesetFile? = null
        var token: ChangesetHunkContinuation? = null
        val ids = mutableSetOf<String>()
        var count = 0
        while (offset < patch.size) {
            val end = minOf(patch.size, offset.toInt() + 8192)
            val page = SharedChangesetReview.diffPage(patch.copyOfRange(offset.toInt(), end), capped = end < patch.size,
                offset = offset, metadata = metadata, firstHunkIndex = index, continuation = token)
            assertFalse(page.incompleteHunk); assertFalse(page.requiresLargerWindow)
            assertEquals(token != null, page.continuesHunk)
            for (line in page.file.hunks.flatMap { it.lines }) {
                assertEquals((count + 1).toLong(), line.newLine)
                assertArrayEquals(text("line $count\r"), line.content.bytes)
                assertTrue(line.hasNewline); assertTrue(ids.add(line.id)); count++
            }
            metadata = page.metadata; token = page.continuation; index = page.nextHunkIndex
            val next = page.nextOffset ?: break
            assertTrue(next > offset); offset = next
        }
        assertEquals(40_000, count); assertEquals(1, index); assertNull(token)
    }
    @Test fun interpretationGuardComparesAttributeSignatureAndStatusAcrossJni() {
        val status = ChangesetStatus()
        val old = ChangesetFingerprint("scope", "meta", listOf(ChangesetFileFingerprint(ChangesetBytes("nested/.gitattributes"), "a")), true)
        assertFalse(SharedChangesetReview.interpretationChanged(old, old, status, status))
        assertTrue(SharedChangesetReview.interpretationChanged(null, old, null, status))
        assertTrue(SharedChangesetReview.interpretationChanged(old, old.copy(files = emptyList()), status, status))
        assertTrue(SharedChangesetReview.interpretationChanged(old, old.copy(files = listOf(old.files.single().copy(signature = "b"))), status, status))
        assertTrue(SharedChangesetReview.interpretationChanged(old, old, status, SharedChangesetReview.status(text("? nested/.gitattributes\u0000"))))
        assertFalse(SharedChangesetReview.interpretationChanged(old, old, status, SharedChangesetReview.status(text("? ordinary\u0000"))))
    }

}

private fun equalJson(a: Any?, b: Any?): Boolean = when {
    a === JSONObject.NULL || a == null -> b === JSONObject.NULL || b == null
    a is JSONObject && b is JSONObject -> a.keys().asSequence().toSet().let { keys -> keys == b.keys().asSequence().toSet() && keys.all { equalJson(a.get(it), b.get(it)) } }
    a is JSONArray && b is JSONArray -> a.length() == b.length() && (0 until a.length()).all { equalJson(a.get(it), b.get(it)) }
    a is Number && b is Number -> java.math.BigDecimal(a.toString()).compareTo(java.math.BigDecimal(b.toString())) == 0
    else -> a == b
}
