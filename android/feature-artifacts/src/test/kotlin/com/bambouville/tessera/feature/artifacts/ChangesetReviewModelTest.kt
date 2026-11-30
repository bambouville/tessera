package com.bambouville.tessera.feature.artifacts

import android.view.KeyEvent
import com.bambouville.tessera.core.bridge.*
import org.junit.Assert.*
import org.junit.Test

class ChangesetReviewModelTest {
    /** Tabs and newlines in names are drawn escaped, not as a gap or a cut row. */
    @Test fun fileRowsShowControlCharactersInPathsEscaped() {
        assertEquals("src/plain.txt", changesetDisplayPath("src/plain.txt"))
        assertEquals("renamed\\tnew.txt", changesetDisplayPath("renamed\tnew.txt"))
        assertEquals("a\\nb\\rc", changesetDisplayPath("a\nb\rc"))
        assertEquals("bell\u2407", changesetDisplayPath("bell\u0007"))
        assertEquals("del\u2421", changesetDisplayPath("del\u007F"))
        assertEquals("café/ünï", changesetDisplayPath("café/ünï"))
    }

    @Test fun readFailuresSayWhatIsWrong() {
        // Host conditions come from the shared classifier (native core).
        org.junit.Assume.assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)
        assertEquals(ChangesetReadProblem.TimedOut, changesetReadProblem(java.io.IOException("SSH command timed out")))
        assertEquals(ChangesetReadProblem.TimedOut, changesetReadProblem(java.net.SocketTimeoutException()))
        assertEquals(ChangesetReadProblem.GitMissing, changesetReadProblem(ChangesetReadFailure(reason = "exit-127")))
        assertEquals(ChangesetReadProblem.GitMissing, changesetReadProblem(ChangesetReadFailure(reason = "exit-1",
            stderr = "sh: 1: git: not found".encodeToByteArray())))
        assertEquals(ChangesetReadProblem.GitTooOld, changesetReadProblem(ChangesetReadFailure(reason = "exit-129",
            stderr = "error: unknown option `config-env=core.fsmonitor'".encodeToByteArray())))
        assertEquals(ChangesetReadProblem.GitTooOld, changesetReadProblem(ChangesetReadFailure(reason = "exit-128",
            stderr = "error: unknown option `path-format=absolute'".encodeToByteArray())))
        // Too many changed files is no longer a failure: the list pages and counts the rest.
        assertEquals(ChangesetReadProblem.FilesChanged, changesetReadProblem(ChangesetReadFailure(reason = CHANGESET_LIST_CHANGED)))
        assertEquals(ChangesetReadProblem.GitMissing, changesetReadProblem(ChangesetReadFailure(reason = "exit-127", stderr = "bash: git: command not found".encodeToByteArray())))
        assertEquals(ChangesetReadProblem.GitTooOld, changesetReadProblem(ChangesetReadFailure(reason = "exit-129",
            stderr = "unknown option: --config-env=core.fsmonitor=GIT_CONFIG_VALUE_0\nusage: git [--version]".encodeToByteArray())))
        assertEquals(ChangesetReadProblem.Unknown, changesetReadProblem(ChangesetReadFailure(reason = "exit-128",
            stderr = "fatal: not a git repository".encodeToByteArray())))
        assertEquals(ChangesetReadProblem.Unknown, changesetReadProblem(ChangesetReadFailure(reason = "capped")))
        assertEquals(R.string.changeset_git_missing, changesetReadProblemText(ChangesetReadProblem.GitMissing))
        assertEquals(R.string.changeset_git_too_old, changesetReadProblemText(ChangesetReadProblem.GitTooOld))
        assertEquals(R.string.changeset_files_changed, changesetReadProblemText(ChangesetReadProblem.FilesChanged))
        assertEquals(R.string.changeset_not_connected, changesetReadProblemText(ChangesetReadProblem.NotConnected))
        assertEquals(ChangesetReadProblem.NotConnected, changesetReadProblem(ChangesetReadFailure(reason = "exec-null")))
        assertEquals(ChangesetReadProblem.Unknown, changesetReadProblem(ChangesetReadFailure(reason = "decode")))
        // A reader failure that mentions a timeout in its diagnostic is not a transport timeout.
        assertEquals(ChangesetReadProblem.Unknown, changesetReadProblem(ChangesetReadFailure("hook timed out", reason = "exit-1")))
        assertEquals(R.string.changeset_read_failed, changesetReadProblemText(ChangesetReadProblem.Unknown))
        assertEquals(R.string.changeset_read_timed_out, changesetReadProblemText(ChangesetReadProblem.TimedOut))
    }
    @Test fun aSwitchedFileKeepsItsUnsentComposerAndOnlyItsOwn() {
        val a = ChangesetBytes("a.kt"); val b = ChangesetBytes("b.kt")
        val anchor = ChangesetAnchor(path = a, side = "new", startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("x")))
        val start = ChangesetReviewState(agentCenter = true, file = a, selection = anchor, composer = true, composerText = "unsent")
        val onB = changesetSwitchFile(start, b)
        assertEquals(b, onB.file); assertNull(onB.selection); assertFalse(onB.composer); assertEquals("", onB.composerText)
        assertEquals("unsent", onB.parked[a]?.text)
        val back = changesetSwitchFile(onB, a)
        assertEquals(anchor, back.selection); assertTrue(back.composer); assertEquals("unsent", back.composerText)
        assertTrue(back.parked.isEmpty())
        // Without Agent Center there is no composer to keep.
        assertTrue(changesetSwitchFile(start.copy(agentCenter = false), b).parked.isEmpty())
        assertSame(start, changesetSwitchFile(start, a))
    }
    @Test fun navigationIsHiddenOnlyForVisibleComposer() {
        for (agentCenter in listOf(false, true)) for (composer in listOf(false, true)) {
            assertEquals(!(agentCenter && composer), ChangesetReviewState(agentCenter = agentCenter, composer = composer).showsNavigation)
        }
    }
    @Test fun previewReasonsDoNotMislabelInvalidOrEmptyAsTooLarge() {
        assertNull(changesetPreviewFailure(null))
        assertEquals(R.string.changeset_review_empty, changesetPreviewFailure("empty"))
        assertEquals(R.string.changeset_review_too_large, changesetPreviewFailure("tooLarge"))
        assertEquals(R.string.changeset_review_invalid, changesetPreviewFailure("invalid"))
        assertEquals(R.string.changeset_review_unsupported, changesetPreviewFailure("unsupportedVersion"))
        assertEquals(R.string.document_review_failed, changesetPreviewFailure("unknown"))
    }
    @Test fun keysLeaveTextAndSystemChordsAlone() {
        assertNull(changesetKey(KeyEvent.KEYCODE_J, editing = true, modified = false))
        assertNull(changesetKey(KeyEvent.KEYCODE_DPAD_UP, editing = false, modified = true))
        assertNull(changesetKey(KeyEvent.KEYCODE_TAB, editing = false, modified = false))
        assertEquals(ChangesetKey.Escape, changesetKey(KeyEvent.KEYCODE_ESCAPE, true, false))
        val mappings = mapOf(KeyEvent.KEYCODE_J to ChangesetKey.NextChange, KeyEvent.KEYCODE_K to ChangesetKey.PreviousChange,
            KeyEvent.KEYCODE_DPAD_DOWN to ChangesetKey.NextChange, KeyEvent.KEYCODE_DPAD_UP to ChangesetKey.PreviousChange,
            KeyEvent.KEYCODE_RIGHT_BRACKET to ChangesetKey.NextFile, KeyEvent.KEYCODE_LEFT_BRACKET to ChangesetKey.PreviousFile,
            KeyEvent.KEYCODE_U to ChangesetKey.Split, KeyEvent.KEYCODE_F to ChangesetKey.Full, KeyEvent.KEYCODE_V to ChangesetKey.Viewed, KeyEvent.KEYCODE_C to ChangesetKey.Comment,
            KeyEvent.KEYCODE_MOVE_HOME to ChangesetKey.FileStart, KeyEvent.KEYCODE_MOVE_END to ChangesetKey.FileEnd)
        mappings.forEach { (code, action) -> assertEquals(action, changesetKey(code, false, false)) }
        // Ctrl+Home and Ctrl+End do the same; other Ctrl chords and typing stay untouched.
        assertEquals(ChangesetKey.FileEnd, changesetKey(KeyEvent.KEYCODE_MOVE_END, editing = false, modified = true, control = true))
        assertEquals(ChangesetKey.FileStart, changesetKey(KeyEvent.KEYCODE_MOVE_HOME, editing = false, modified = true, control = true))
        assertNull(changesetKey(KeyEvent.KEYCODE_MOVE_END, editing = true, modified = true, control = true))
        assertNull(changesetKey(KeyEvent.KEYCODE_MOVE_END, editing = true, modified = false))
        assertNull(changesetKey(KeyEvent.KEYCODE_J, editing = false, modified = true, control = true))
        assertNull(changesetKey(KeyEvent.KEYCODE_MOVE_END, editing = false, modified = true))
    }
    @Test fun refreshGateRequiresBothVisibilityAndForeground() {
        assertTrue(changesetCanPoll(true, true))
        assertFalse(changesetCanPoll(false, true)); assertFalse(changesetCanPoll(true, false)); assertFalse(changesetCanPoll(false, false))
    }
    @Test fun nestedWorktreesUseByteAndComponentBoundaries() {
        val root = ChangesetBytes("/repo")
        val nested = ChangesetWorktree(ChangesetBytes("/repo/.worktrees/fix\n"))
        assertEquals(listOf(ChangesetBytes(".worktrees/fix\n")), nestedChangesetRoots(root, listOf(ChangesetWorktree(root), nested, ChangesetWorktree(ChangesetBytes("/repository/other")))))
        assertTrue(belowChangesetPath(ChangesetBytes(".worktrees/fix\n/a"), ChangesetBytes(".worktrees/fix\n")))
        assertFalse(belowChangesetPath(ChangesetBytes(".worktrees/fix2/a"), ChangesetBytes(".worktrees/fix")))
        assertEquals(listOf(ChangesetBytes("tree")), nestedChangesetRoots(ChangesetBytes("/"), listOf(ChangesetWorktree(ChangesetBytes("/tree")))))
        assertTrue(compareChangesetBytes(byteArrayOf(0x80.toByte()), byteArrayOf(0x7f)) > 0)
        val raw = byteArrayOf('/'.code.toByte(), 0xff.toByte(), 10)
        val token = com.bambouville.tessera.design.changesetDirectoryToken(raw)
        assertArrayEquals(raw, java.util.Base64.getDecoder().decode(token.removePrefix("tessera-changeset:")))
    }
    @Test fun onlyGeneratedFilesCollapseAndLargeOrdinaryFilesArePrefetchExcluded() {
        fun summary(path: String, added: Long = 1) = ChangesetFileSummary("id", ChangesetBytes(path), null, "modified", null, added, 0, false)
        assertTrue(changesetCollapsed(summary("pnpm-lock.yaml")))
        assertTrue(changesetCollapsed(summary("app.min.js")))
        assertFalse(changesetCollapsed(summary("large.kt", 1500)))
        assertFalse(changesetPrefetchable(summary("large.kt", 1500)))
        assertTrue(changesetPrefetchable(summary("small.kt", 400)))
        assertFalse(changesetPrefetchable(summary("small.kt", 401)))
        assertFalse(changesetPrefetchable(summary("package-lock.json")))
        assertFalse(changesetPrefetchable(summary("binary").copy(binary = true)))
        assertFalse(changesetPrefetchable(summary("unknown").copy(additions = null)))
        assertFalse(changesetCollapsed(summary("src/main.kt")))
    }
    @Test fun paginationStartsWithinTwoScreensOfTheEnd() {
        assertFalse(changesetNearEnd(69, 10, 100))
        assertTrue(changesetNearEnd(79, 10, 100))
        assertTrue(changesetNearEnd(99, 10, 100))
        assertFalse(changesetNearEnd(-1, 0, 0))
    }
    @Test fun removedLineRangePreservesOldNumbersAndExactBytes() {
        val a = ChangesetLine("a", "deletion", oldLine = 4, content = ChangesetBytes(byteArrayOf(0xff.toByte(), 13)))
        val b = ChangesetLine("b", "deletion", oldLine = 5, content = ChangesetBytes("old"))
        val add = ChangesetLine("c", "addition", newLine = 4, content = ChangesetBytes("new"))
        val hunk = ChangesetHunk("h", ChangesetBytes("@@"), 4, 2, 4, 1, listOf(a, b, add))
        val file = ChangesetFile("f", ChangesetBytes("old.kt"), ChangesetBytes("new.kt"), hunks = listOf(hunk))
        val anchor = changesetSelection(file, b, a)!!
        assertEquals("old", anchor.side); assertEquals(4L, anchor.startLine); assertEquals(5L, anchor.endLine)
        assertEquals(ChangesetBytes("old.kt"), anchor.path)
        assertArrayEquals(byteArrayOf(0xff.toByte(), 13), anchor.quotedLines.first().bytes)
        assertNull(changesetSelection(file, a, add))
        val changeAnchor = changesetChangeSelection(file, ChangesetTarget("f", "h", "a", 0, 0))!!
        assertEquals("new", changeAnchor.side); assertEquals(listOf(ChangesetBytes("new")), changeAnchor.quotedLines)
    }
    @Test fun changeGapsExpandInPlaceAndFullFallbackKeepsChanges() {
        val a = ChangesetLine("a", "context", oldLine = 1, newLine = 1, content = ChangesetBytes("a"))
        val b = ChangesetLine("b", "context", oldLine = 2, newLine = 2, content = ChangesetBytes("b"))
        val c = ChangesetLine("c", "addition", newLine = 3, content = ChangesetBytes("c"))
        val changes = ChangesetLineStream(listOf(ChangesetStreamRow("h", ChangesetBytes("@@")), ChangesetStreamRow("h", line = c)), true, false)
        val full = ChangesetLineStream(listOf(ChangesetStreamRow(line = a), ChangesetStreamRow(line = b)) + changes.rows, true, false)
        val file = ChangesetLoadedFile(ChangesetFile("f"), changes, emptyList(), full)
        assertTrue(changesetDisplayRows(file, false, emptySet()).first().gap == "h")
        assertEquals(listOf("a", "b", "h:h", "c"), changesetDisplayRows(file, false, setOf("h")).map { it.key })
        assertEquals(listOf("h:h", "c"), changesetDisplayRows(file.copy(full = null), true, emptySet()).map { it.key })
    }
    @Test fun changesetMarkerDoesNotCaptureOneEditTabs() {
        fun tab(summary: String) = SharedArtifactTab("t", "h", "host", SharedArtifactsTarget.Change("/repo", "", summary), SharedArtifactsKind.Changes, "repo", "changeset", null, 0, 0, false, null, false, null)
        assertTrue(tab(CHANGESET_TAB_MARKER).isChangeset()); assertFalse(tab("one edit").isChangeset())
        val raw = byteArrayOf('/'.code.toByte(), 0xff.toByte())
        val encoded = tab(CHANGESET_TAB_MARKER).copy(target = SharedArtifactsTarget.Change("/display", java.util.Base64.getEncoder().encodeToString(raw), CHANGESET_TAB_MARKER))
        assertArrayEquals(raw, encoded.changesetRoot().bytes)
        assertEquals(ChangesetBytes("/repo"), tab(CHANGESET_TAB_MARKER).changesetRoot())
    }

    @Test fun commentLocationNamesAFileCommentByPathAloneAndLinesAsCardsDo() {
        fun anchor(kind: String, start: Long, end: Long, side: String? = "new") =
            ChangesetAnchor(resourceKind = kind, path = ChangesetBytes("scripts/run.sh"), side = side, startLine = start, endLine = end,
                quotedLines = List((end - start + 1).toInt()) { ChangesetBytes("") })
        assertEquals("scripts/run.sh", changesetCommentLocation(anchor("git-file", 1, 1, side = null)))
        assertEquals("scripts/run.sh:5", changesetCommentLocation(anchor("git", 5, 5)))
        assertEquals("scripts/run.sh:5–8", changesetCommentLocation(anchor("git", 5, 8)))
        assertEquals("scripts/run.sh:2 (−)", changesetCommentLocation(anchor("git", 2, 2, side = "old")))
    }

    @Test fun commentTextIsCappedAt16KiBOfUtf8() {
        assertFalse(changesetCommentTooLong("x".repeat(16384)))
        assertTrue(changesetCommentTooLong("x".repeat(16385)))
        // é is two bytes: 8,193 of them are 16,386 bytes.
        assertTrue(changesetCommentTooLong("é".repeat(8193)))
    }
}
