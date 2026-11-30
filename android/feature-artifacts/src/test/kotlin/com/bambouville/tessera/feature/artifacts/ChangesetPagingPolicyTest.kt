package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class ChangesetPagingPolicyTest {
    @Before fun core() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private val path = ChangesetBytes("a.kt")
    private fun line(id: String, kind: String = "addition", n: Long = 1) = ChangesetLine(id, kind,
        oldLine = n.takeIf { kind != "addition" }, newLine = n.takeIf { kind != "deletion" }, content = ChangesetBytes(id))
    private fun hunk(id: String, lines: List<ChangesetLine>) = ChangesetHunk(id, ChangesetBytes("@@"), 1, 1, 1, 1, lines)
    private fun file(hunks: List<ChangesetHunk>) = ChangesetFile("f", path, path, hunks = hunks)

    @Test fun batchedPairingDoesNotPairDeletionsAcrossHunkBoundaries() {
        val removed = line("old", "deletion"); val added = line("new")
        val hunks = listOf(hunk("a", listOf(removed)), hunk("b", listOf(added)))
        assertEquals(hunks.flatMap { SharedChangesetReview.pairedRows(it) }, changesetPagePairs(hunks))
    }
    @Test fun largeChangeNavigationKeepsItsBridgePayloadBounded() {
        val targets = List(20000) { ChangesetTarget("f", "h:$it", "l:$it", 0, it) }
        assertEquals(targets[19999], changesetStepTarget(targets, targets[19998], 0, true))
        assertEquals(targets.last(), changesetStepTarget(targets, targets.last(), 0, true))
        assertEquals(targets.first(), changesetStepTarget(targets, targets.first(), 0, false))
        assertEquals(targets.first(), changesetStepTarget(targets, null, 0, true))
        assertEquals(targets.last(), changesetStepTarget(targets, null, 0, false))
    }
    @Test fun viewportAnchorsKeepContextOnlyAcrossAdjacentCoordinates() {
        val a = line("a", "context", 1); val b = line("b", "context", 2); val c = line("c", "addition", 90)
        val f = file(listOf(hunk("a", listOf(a, b)), hunk("b", listOf(c))))
        val anchors = changesetViewportAnchors(f, listOf(a, b, c).map { ChangesetDisplayRow(it.id, it) })
        assertEquals(listOf(a.content), anchors[b.id to "new"]!!.contextBefore)
        assertTrue(anchors[b.id to "new"]!!.contextAfter.isEmpty())
        assertTrue(anchors[c.id to "new"]!!.contextBefore.isEmpty())
        assertNull(anchors[c.id to "old"])
    }
    /** A selection saves its actual neighbours, as viewport anchors do: rows
     * across a hunk gap are another part of the file (review r18 #1). */
    @Test fun selectionsKeepContextOnlyAcrossAdjacentCoordinates() {
        val first = (7L..13L).map { line("l$it", "context", it) }
        val second = (37L..39L).map { line("l$it", "context", it) }
        val f = file(listOf(hunk("a", first), hunk("b", second)))
        val whole = changesetSelection(f, first.first(), first.last())!!
        assertTrue(whole.contextBefore.isEmpty()); assertTrue(whole.contextAfter.isEmpty())
        val middle = changesetSelection(f, first[3])!!
        assertEquals(first.subList(0, 3).map { it.content }, middle.contextBefore)
        assertEquals(first.subList(4, 7).map { it.content }, middle.contextAfter)
        val edge = changesetSelection(f, first[5])!!
        assertEquals(listOf(first[6].content), edge.contextAfter)
    }
    @Test fun headerOnlyFirstPageDoesNotCreateAFakeChangeTarget() {
        val first = changesetAppendPage(null, ChangesetDiffPage(file(emptyList()).copy(complete = false), 100, 0, false, false))
        assertTrue(first.targets!!.isEmpty())
        val second = changesetAppendPage(first, ChangesetDiffPage(file(listOf(hunk("h", listOf(line("new"))))), null, 1, false, false))
        assertEquals(listOf(0), second.targets!!.map { it.changeIndex })
        assertSame(first.pageOrigin, second.pageOrigin)
        assertTrue(second.file.complete)
    }
    @Test fun rowBudgetStopsWithAnHonestLimitAndNeverExceedsTwoHundredThousand() {
        val prior = ChangesetStreamRow(line = line("prior"))
        val previous = ChangesetLoadedFile(file(emptyList()),
            ChangesetLineStream(List(CHANGESET_MAXIMUM_ROWS - 2) { prior }, false, false), emptyList())
        val page = ChangesetDiffPage(file(listOf(hunk("h", listOf(line("one"), line("two", n = 2))))), 200, 1, false, false)
        val loaded = changesetAppendPage(previous, page)
        assertEquals(CHANGESET_MAXIMUM_ROWS, loaded.changes.rows.size)
        assertNull(loaded.nextOffset); assertTrue(loaded.limited); assertFalse(loaded.file.complete)
    }
    @Test fun skippedOversizedHunkRemainsLimitedAfterTheLastPage() {
        val first = changesetAppendPage(null, ChangesetDiffPage(file(listOf(hunk("partial", listOf(line("one"))))).copy(complete = false), 200, 1, true, false))
        val last = changesetAppendPage(first, ChangesetDiffPage(file(listOf(hunk("later", listOf(line("two", n = 9))))), null, 2, false, false))
        assertNull(last.nextOffset); assertTrue(last.limited); assertFalse(last.changes.complete)
    }
    @Test fun aNonAdvancingWindowStopsRatherThanLoopingForever() {
        val loaded = changesetAppendPage(null, ChangesetDiffPage(file(emptyList()).copy(complete = false), 0, 0, false, true))
        assertNull(loaded.nextOffset); assertTrue(loaded.limited)
    }
    @Test fun wholeFileContentsAreNeededForUnchangedQuotesButNotQuotesAlreadyInThePatch() {
        val changed = line("new", n = 2)
        val f = file(listOf(hunk("h", listOf(changed))))
        val loaded = ChangesetLoadedFile(f, ChangesetLineStream(emptyList(), true, false), emptyList())
        val summary = ChangesetFileSummary("f", path, null, "modified", null, 1, 1, false)
        val quote = ChangesetAnchor(path = path, startLine = 2, endLine = 2, quotedLines = listOf(changed.content))
        val state = ChangesetReviewState(file = path, loaded = mapOf(path to loaded), drafts = listOf(ChangesetDraft(ChangesetComment("c", quote, "note"))))
        assertEquals(quote, changesetAnchorInDiff(quote, f)); assertFalse(changesetNeedsContents(state, summary, f))
        assertTrue(changesetNeedsContents(state, summary, f.copy(hunks = emptyList())))
        assertTrue(changesetNeedsContents(state.copy(full = true), summary, f))
        assertTrue(changesetNeedsContents(state.copy(expandedGaps = setOf("gap")), summary, f))
        assertTrue(changesetNeedsContents(state.copy(drafts = listOf(ChangesetDraft(ChangesetComment("c", quote.copy(startLine = 90, endLine = 90), "note")))), summary, f))
        assertFalse(changesetNeedsContents(state.copy(drafts = listOf(ChangesetDraft(ChangesetComment("c", quote.copy(resourceKind = "git-file"), "note")))), summary, f))
    }
    /** Without contents a quote keeps lines it still matches unless shown
     * context contradicts them, and otherwise moves only to its one run with
     * full shown context, or to its only run in a complete patch beside an
     * agreeing neighbour. Quotes without context and old-side quotes never
     * move: anything Core could call ambiguous reads as changed. */
    @Test fun aQuoteRelocatesWithinThePatchOnlyWhereItsContextAllows() {
        fun b(text: String) = ChangesetBytes(text)
        val quote = ChangesetAnchor(path = path, side = "new", startLine = 2, endLine = 3, quotedLines = listOf(b("a"), b("b")),
            contextBefore = listOf(b("p")), contextAfter = listOf(b("q")))
        fun lines(vararg pairs: Pair<String, Long>) = pairs.map { (text, n) -> line(text, n = n) }
        // Full shown context picks the run, even in a partial patch.
        val shifted = file(listOf(hunk("h", lines("x" to 1, "p" to 2, "a" to 3, "b" to 4, "q" to 5))))
        assertEquals(quote.copy(startLine = 3, endLine = 4), changesetRelocateInDiff(quote, shifted, complete = false))
        // A line inserted above (peer r15 Q4): only the following side agrees,
        // so the quote moves only in a complete patch.
        val inserted = file(listOf(hunk("h", lines("p" to 1, "new" to 2, "a" to 3, "b" to 4, "q" to 5))))
        val atOne = quote.copy(startLine = 2, endLine = 3)
        assertEquals(atOne.copy(startLine = 3, endLine = 4), changesetRelocateInDiff(atOne, inserted, complete = true))
        assertNull(changesetRelocateInDiff(atOne, inserted, complete = false))
        // Two copies, one beside a shown `p` (its next line not in the patch), one
        // beside `q`: Core finds no contextual match and two quotes, so it is
        // ambiguous here too (review r17 #2).
        val far = quote.copy(startLine = 60, endLine = 61)
        val twoHalves = file(listOf(hunk("one", lines("p" to 39, "a" to 40, "b" to 41)), hunk("two", lines("z" to 89, "a" to 90, "b" to 91, "q" to 92))))
        assertNull(changesetRelocateInDiff(far, twoHalves, complete = true))
        // The true run's next line is omitted (unchanged), while a copy shows its
        // full context: either could be the quote, so it is not moved (review r18 #2).
        val omitted = file(listOf(hunk("one", lines("p" to 39, "a" to 40, "b" to 41)), hunk("two", lines("p" to 89, "a" to 90, "b" to 91, "q" to 92))))
        assertNull(changesetRelocateInDiff(far, omitted, complete = true))
        // Still at its lines with agreeing context: kept, even with a copy elsewhere.
        val kept = file(listOf(hunk("one", lines("p" to 1, "a" to 2, "b" to 3, "q" to 4)), hunk("two", lines("a" to 40, "b" to 41))))
        assertEquals(quote, changesetRelocateInDiff(quote, kept, complete = false))
        // An edit just above keeps it too: the following side still agrees.
        val edited = file(listOf(hunk("h", lines("edited" to 1, "a" to 2, "b" to 3, "q" to 4))))
        assertEquals(quote, changesetAnchorInDiff(quote, edited))
        // Other lines took its place (X/quote/Y) while it moved with P/R: the exact
        // lines are not kept, and the run with its context wins (review r17 #1).
        val taken = file(listOf(hunk("one", lines("x" to 1, "a" to 2, "b" to 3, "y" to 4)), hunk("two", lines("p" to 99, "a" to 100, "b" to 101, "q" to 102))))
        assertNull(changesetAnchorInDiff(quote, taken))
        assertEquals(quote.copy(startLine = 100, endLine = 101), changesetRelocateInDiff(quote, taken, complete = false))
        // No saved context: kept at its lines, never moved.
        val bare = quote.copy(contextBefore = emptyList(), contextAfter = emptyList())
        assertEquals(bare, changesetRelocateInDiff(bare, kept, complete = true))
        assertNull(changesetRelocateInDiff(bare, shifted, complete = true))
        // Split across hunks with a gap between them: not one run.
        val split = file(listOf(hunk("one", lines("p" to 8, "a" to 9)), hunk("two", lines("b" to 30, "q" to 31))))
        assertNull(changesetRelocateInDiff(far, split, complete = true))
        // Old-side quotes keep their exact lines and never move.
        val oldQuote = ChangesetAnchor(path = path, side = "old", startLine = 7, endLine = 7, quotedLines = listOf(b("gone")))
        val deletion = file(listOf(hunk("h", listOf(line("added", n = 6), line("gone", "deletion", 7)))))
        assertEquals(oldQuote, changesetRelocateInDiff(oldQuote, deletion, complete = true))
        assertNull(changesetRelocateInDiff(oldQuote.copy(startLine = 5, endLine = 5, contextAfter = listOf(b("next"))), deletion, complete = true))
        // A long run of identical lines resolves in one linear pass.
        val repeated = List(20000) { line("x", "context", it + 1L) } + line("y", "context", 20001) + line("z", "context", 20002)
        val tail = quote.copy(startLine = 1, endLine = 2, quotedLines = listOf(b("x"), b("y")), contextBefore = emptyList(), contextAfter = listOf(b("z")))
        assertEquals(tail.copy(startLine = 20000, endLine = 20001), changesetRelocateInDiff(tail, file(listOf(hunk("h", repeated))), complete = false))
    }

    @Test fun quoteLookupStopsAtTheMatchedRangeWithoutFlatteningTheLoadedFile() {
        val first = line("quote", "addition", 2)
        val guarded = object : AbstractList<ChangesetLine>() {
            override val size = 40000
            override fun get(index: Int): ChangesetLine {
                check(index == 0) { "quote lookup scanned beyond its matched range" }
                return first
            }
        }
        val f = file(listOf(hunk("h", guarded)))
        val anchor = ChangesetAnchor(path = path, startLine = 2, endLine = 2, quotedLines = listOf(first.content))
        assertEquals(anchor, changesetAnchorInDiff(anchor, f))
        val state = ChangesetReviewState(file = path, drafts = listOf(ChangesetDraft(ChangesetComment("note", anchor, "comment"))))
        val summary = ChangesetFileSummary("f", path, null, "modified", null, 40000, 0, false)
        assertFalse(changesetNeedsContents(state, summary, f))
        assertNull(changesetAnchorInDiff(anchor.copy(quotedLines = listOf(ChangesetBytes("different"))), f))
    }

    @Test fun localPageTargetsMatchTheCoreForChangeRunsHunksAndMetadataOnlyFiles() {
        val hunks = listOf(hunk("one", listOf(line("old", "deletion"), line("new"), line("context", "context"), line("second"))),
            hunk("two", listOf(line("third"))))
        for (value in listOf(file(emptyList()), file(hunks), file(listOf(hunk("context-only", listOf(line("same", "context"))))))) {
            assertEquals(SharedChangesetReview.changeIndex(listOf(value)), changesetPageTargets(value))
        }
        val large = file(listOf(hunk("large", List(10000) { line("line:$it", if (it % 2 == 0) "addition" else "context", it + 1L) })))
        assertEquals(5000, changesetPageTargets(large).size)
        assertEquals(4999, changesetPageTargets(large).last().changeIndex)
    }

}
