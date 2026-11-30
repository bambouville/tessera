package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import org.junit.Assert.*
import org.junit.Test

class ChangesetReviewRenderingTest {
    @Test fun cappedOrIncompleteFullFileCannotHideALaterChangedHunk() {
        val late = ChangesetLine("late", "addition", newLine = 2000, content = ChangesetBytes("late change"))
        val changes = ChangesetLineStream(listOf(ChangesetStreamRow("late-hunk", line = late)), true, false)
        val prefix = ChangesetLineStream(listOf(ChangesetStreamRow(line = ChangesetLine("first", "context", 1, 1, ChangesetBytes("prefix")))), false, true)
        assertNull(changesetCompleteFullStream(prefix))
        assertNull(changesetCompleteFullStream(prefix.copy(capped = false)))
        assertNull(changesetCompleteFullStream(prefix.copy(complete = true)))
        val complete = prefix.copy(complete = true, capped = false)
        assertSame(complete, changesetCompleteFullStream(complete))
        val file = ChangesetLoadedFile(ChangesetFile("f"), changes, emptyList(), prefix)
        for (full in listOf(false, true)) {
            assertEquals(listOf("late"), changesetDisplayRows(file, full, emptySet()).map { it.line?.id })
        }
    }

    @Test fun compactHunksCountLeadingBetweenAndTrailingUnchangedLinesAcrossDeletions() {
        val first = ChangesetHunk("first", ChangesetBytes("@@"), 4, 2, 3, 0, emptyList())
        val second = ChangesetHunk("second", ChangesetBytes("@@"), 9, 2, 7, 3, emptyList())
        val changes = ChangesetLineStream(emptyList(), true, false)
        val tail = ChangesetStreamRow(line = ChangesetLine("tail", "context", 14, 13, ChangesetBytes("tail")))
        val file = ChangesetLoadedFile(ChangesetFile("f", hunks = listOf(first, second)), changes, emptyList(),
            changes.copy(rows = listOf(tail)))
        assertEquals(mapOf("first" to 3L, "second" to 3L, "f:tail" to 4L), changesetGapCounts(file))
        assertFalse(changesetGapCounts(file.copy(full = null)).containsKey("f:tail"))
    }

    @Test fun aRestoredComposerCanRevealTheFoldThatContainsItsLastLine() {
        val line = ChangesetLine("context", "context", 8, 8, ChangesetBytes("end of quote"))
        val header = ChangesetStreamRow("following", ChangesetBytes("@@"))
        val patch = ChangesetLineStream(listOf(header), true, false)
        val context = ChangesetStreamRow(line = line)
        val file = ChangesetLoadedFile(ChangesetFile("f"), patch, emptyList(), patch.copy(rows = listOf(context, header)))
        val anchor = ChangesetAnchor(path = ChangesetBytes("file.kt"), side = "new", startLine = 5, endLine = 8,
            quotedLines = listOf(ChangesetBytes("first"), line.content))
        assertEquals("following", changesetComposerGap(file, anchor))
        assertEquals("f:tail", changesetComposerGap(file.copy(full = patch.copy(rows = listOf(header, context))), anchor))
        assertNull(changesetComposerGap(file, anchor.copy(quotedLines = listOf(ChangesetBytes("changed")))))
    }

    /** Mode, rename and submodule rows change no lines: no "+0 −0". */
    @Test fun fileRowCountsHideZeroAndUncountedLines() {
        assertNull(changesetLineCount(0, removed = false))
        assertNull(changesetLineCount(0, removed = true))
        assertNull(changesetLineCount(null, removed = false))
        assertNull(changesetLineCount(null, removed = true))
        assertEquals("+5", changesetLineCount(5, removed = false))
        assertEquals("−3", changesetLineCount(3, removed = true))
    }

    @Test fun splitContextNumbersUseTheColumnSide() {
        val context = ChangesetLine("context", "context", oldLine = 17, newLine = 23, content = ChangesetBytes("same"))
        assertEquals(17L, changesetLineNumber(context, "old"))
        assertEquals(23L, changesetLineNumber(context, "new"))
        assertEquals(23L, changesetLineNumber(context, null))
        assertNull(changesetLineNumber(context.copy(oldLine = null), "old"))
    }

    @Test fun layoutRestorationUsesSideCoordinatesAndQuoteInsteadOfNumericRow() {
        val removed = ChangesetLine("removed", "deletion", oldLine = 4, content = ChangesetBytes("before"))
        val added = ChangesetLine("added", "addition", newLine = 4, content = ChangesetBytes("after"))
        val context = ChangesetLine("context", "context", oldLine = 5, newLine = 5, content = ChangesetBytes("shared"))
        val unified = listOf(ChangesetDisplayRow("header", header = "@@"), ChangesetDisplayRow("removed", removed),
            ChangesetDisplayRow("added", added), ChangesetDisplayRow("context", context))
        val split = listOf(ChangesetSplitRow("header", header = "@@"), ChangesetSplitRow("pair", ChangesetPairedRow(removed, added)),
            ChangesetSplitRow("context", ChangesetPairedRow(context, context)))
        val oldAnchor = ChangesetAnchor(path = ChangesetBytes("old.kt"), side = "old", startLine = 4, endLine = 4, quotedLines = listOf(removed.content))
        val newAnchor = oldAnchor.copy(path = ChangesetBytes("new.kt"), side = "new", quotedLines = listOf(added.content))
        assertEquals(1, changesetViewportIndex(unified, split, false, oldAnchor))
        assertEquals(2, changesetViewportIndex(unified, split, false, newAnchor))
        assertEquals(1, changesetViewportIndex(unified, split, true, oldAnchor))
        assertEquals(1, changesetViewportIndex(unified, split, true, newAnchor))
        val contextAnchor = newAnchor.copy(startLine = 5, endLine = 5, quotedLines = listOf(context.content))
        assertEquals(3, changesetViewportIndex(unified, split, false, contextAnchor))
        assertEquals(2, changesetViewportIndex(unified, split, true, contextAnchor))
        assertEquals(-1, changesetViewportIndex(unified, split, true, oldAnchor.copy(quotedLines = listOf(ChangesetBytes("changed")))))
        assertEquals(-1, changesetViewportIndex(unified, split, false, null))
    }
    @Test fun collapsingFullModeProtectsTheViewportGapAndTailAndSeparatesCacheIdentity() {
        val path = ChangesetBytes("file.kt")
        val before = ChangesetLine("before", "context", 1, 1, ChangesetBytes("before"))
        val change = ChangesetLine("change", "addition", newLine = 2, content = ChangesetBytes("changed"))
        val tail = ChangesetLine("tail", "context", 2, 3, ChangesetBytes("tail"))
        val changes = ChangesetLineStream(listOf(ChangesetStreamRow("h", ChangesetBytes("@@")), ChangesetStreamRow("h", line = change)), true, false)
        val full = ChangesetLineStream(listOf(ChangesetStreamRow(line = before)) + changes.rows + ChangesetStreamRow(line = tail), true, false)
        val file = ChangesetLoadedFile(ChangesetFile("f", path, path), changes, emptyList(), full,
            fullPairs = listOf(ChangesetPairedRow(before, before), ChangesetPairedRow(new = change), ChangesetPairedRow(tail, tail)))
        val collapsed = changesetBuildRowCache(file, false, emptySet())
        for (line in listOf(before, tail)) for (side in listOf("old", "new")) {
            val anchor = ChangesetAnchor(path = path, side = side, startLine = changesetLineNumber(line, side)!!,
                endLine = changesetLineNumber(line, side)!!, quotedLines = listOf(line.content))
            assertFalse(collapsed.matches(file, false, emptySet(), anchor))
            val restoredRows = changesetRenderRows(file.copy(rowCache = collapsed), false, emptySet(), protectedViewport = anchor)
            assertTrue(changesetViewportIndex(restoredRows.rows, restoredRows.splitRows, false, anchor) >= 0)
            assertTrue(changesetViewportIndex(restoredRows.rows, restoredRows.splitRows, true, anchor) >= 0)
            val unprotected = changesetRenderRows(file, false, emptySet(), protectedViewport = anchor.copy(path = ChangesetBytes("other")))
            assertFalse(unprotected.rows.any { it.line?.id == line.id })
        }
    }

}
