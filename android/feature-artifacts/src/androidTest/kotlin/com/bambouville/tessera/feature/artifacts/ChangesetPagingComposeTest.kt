package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.ui.unit.dp
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.files.ChangesetExec
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.collect
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChangesetPagingComposeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()

    @Test fun appendingRowsKeepsTheVisibleLineAndItsPixelPositionInUnifiedAndSplit() {
        for ((split, width) in listOf(false to 360, true to 360, false to 840, true to 840)) {
            val path = ChangesetBytes("large.kt")
            val root = ChangesetBytes("/fixture/pages")
            // A real mid-hunk append: the first page has 512 addition rows.
            val patch = buildString {
                append("diff --git a/large.kt b/large.kt\n--- /dev/null\n+++ b/large.kt\n@@ -0,0 +1,900 @@\n")
                repeat(900) { append("+new-${it + 1}\n") }
            }.encodeToByteArray()
            val firstPage = SharedChangesetReview.diffPage(patch)
            val first = changesetAppendPage(null, firstPage)
            val nextPage = SharedChangesetReview.diffPage(patch.copyOfRange(first.nextOffset!!.toInt(), patch.size),
                offset = first.nextOffset!!, metadata = first.file, firstHunkIndex = first.nextHunkIndex, continuation = first.continuation)
            val second = changesetAppendPage(first, nextPage)
            val summary = ChangesetFileSummary(first.file.id, path, null, "modified", null, 2000, 2000, false)
            val repository = ChangesetRepository(root, ChangesetBytes("/fixture/pages/.git"), ChangesetBytes("/fixture/pages/.git"), "fixture")
            val probe = ChangesetProbe(repository, emptyList(), ChangesetStatus(), emptyList(),
                ChangesetFileList(listOf(summary), false, true, false), ChangesetFingerprint("fixture", "fixture", emptyList()), null)
            var state by mutableStateOf(ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = path, loaded = mapOf(path to first)))
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val controller = ChangesetReviewController("fixture", root, ChangesetReader(ChangesetExec { _, _ -> error("fixture must not execute") }), scope, state)
            val expectedRows = changesetDisplayRows(second, false, emptySet()).size
            val publishedRows = java.util.concurrent.atomic.AtomicInteger()
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(controller, split, width) { ChangesetDiff(controller, state, split, true, Modifier.width(width.dp).fillMaxSize(), publishedRows::set) }
                } }
                val line = first.file.hunks.single().lines[300]
                val tag = "changeset-line-${line.id}"
                compose.onNodeWithTag("changeset-rows").performScrollToNode(hasTestTag(tag))
                compose.waitForIdle()
                val bounds = compose.onNodeWithTag("changeset-rows").fetchSemanticsNode().boundsInRoot
                val visible = compose.onAllNodes(SemanticsMatcher("nonempty line tag") {
                    it.config.getOrElse(SemanticsProperties.TestTag) { "" }.let { tag -> tag.startsWith("changeset-line-") && tag != "changeset-line-" }
                }).fetchSemanticsNodes().filter { it.boundsInRoot.bottom > bounds.top && it.boundsInRoot.top < bounds.bottom }
                val firstVisible = visible.minBy { it.boundsInRoot.top }
                val firstTag = firstVisible.config[SemanticsProperties.TestTag]
                val top = firstVisible.boundsInRoot.top
                compose.runOnIdle { state = state.copy(loaded = mapOf(path to second)) }
                compose.waitUntil(10000) { publishedRows.get() == expectedRows }
                compose.waitForIdle()
                assertEquals(top, compose.onNodeWithTag(firstTag).fetchSemanticsNode().boundsInRoot.top, 1f)
                compose.onNodeWithTag("changeset-page-end").assertDoesNotExist()
            } finally { scope.cancel() }
        }
    }
    @Test fun scrollingSplitReplacementToTheEndKeepsLoadingWhenAppendsOnlyFillExistingCells() {
        for (width in listOf(360, 840)) {
            val fixture = ChangesetCannedExec(ChangesetHarnessScene.ReplacementDiff)
            val initial = runBlocking(Dispatchers.Default) { fixture.state() }
                .copy(split = true, branches = listOf(ChangesetBranch("refs/heads/main", fixture.base)))
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val controller = ChangesetReviewController("fixture", fixture.root, ChangesetReader(fixture), scope, initial)
            val settled = java.util.concurrent.atomic.AtomicReference(initial)
            val renderedRows = java.util.concurrent.atomic.AtomicInteger()
            val filledWithoutGrowth = java.util.concurrent.atomic.AtomicBoolean(false)
            val watch = scope.launch {
                var prior = initial.current!!
                controller.state.collect { state ->
                    settled.set(state)
                    state.current?.let { file ->
                        if (file.pageCount > prior.pageCount && file.pairs.size == prior.pairs.size)
                            filledWithoutGrowth.set(true)
                        prior = file
                    }
                }
            }
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(controller, width) {
                        val state by controller.state.collectAsState()
                        ChangesetDiff(controller, state, true, true, Modifier.width(width.dp).fillMaxSize(), renderedRows::set)
                    }
                } }
                compose.runOnIdle { renderedRows.set(0); controller.visible(true) }
                // Reach the last deletion slot through the actual LazyColumn.
                // Later additions keep that slot/key and must cause another
                // settled near-end evaluation without another scroll event.
                repeat(12) {
                    compose.waitUntil(15000) { renderedRows.get() == settled.get().current!!.changes.rows.size }
                    compose.waitForIdle()
                    // Read the continuation and page count from one settled state:
                    // a reader resting at the end keeps paging by itself while
                    // appends only fill cells, and may finish the file meanwhile.
                    val before = settled.get().current!!
                    if (before.nextOffset != null) {
                        compose.onNodeWithTag("changeset-rows").performScrollToIndex(before.pairs.size)
                        compose.waitUntil(15000) { settled.get().current!!.pageCount > before.pageCount || settled.get().error }
                        assertFalse(settled.get().error)
                    }
                }
                compose.waitUntil(15000) { settled.get().current!!.nextOffset == null && !settled.get().loadingMore }
                val final = settled.get().current!!
                compose.waitUntil(15000) { renderedRows.get() == final.changes.rows.size }
                compose.waitForIdle()
                assertTrue(final.file.complete); assertFalse(final.limited)
                assertEquals(3500, final.pairs.size)
                assertTrue("fixture must exercise zero-growth split publications", filledWithoutGrowth.get())
                final.pairs.forEachIndexed { index, pair ->
                    assertTrue(pair.old!!.content.text.startsWith("old-${index + 1}-"))
                    assertTrue(pair.new!!.content.text.startsWith("new-${index + 1}-"))
                }
                compose.onNodeWithTag("changeset-rows").performScrollToIndex(3500)
                compose.onNodeWithTag("changeset-line-${final.pairs.last().new!!.id}").assertIsDisplayed()
                compose.onNodeWithTag("changeset-page-end").assertDoesNotExist()
            } finally {
                compose.runOnIdle { controller.visible(false) }
                watch.cancel(); scope.cancel()
            }
        }
    }

    @Test fun settledNonfinalFooterOffersAnAccessibleTapToLoadEvenAfterAnError() {
        val fixture = ChangesetCannedExec(ChangesetHarnessScene.ReplacementDiff)
        val initial = runBlocking(Dispatchers.Default) { fixture.state() }
            .copy(branches = listOf(ChangesetBranch("refs/heads/main", fixture.base)))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", fixture.root, ChangesetReader(fixture), scope, initial)
        val renderedRows = java.util.concurrent.atomic.AtomicInteger()
        try {
            compose.activity.installFixture { TesseraTheme {
                key(controller) {
                    val state by controller.state.collectAsState()
                    // Retain a visible error to suppress automatic loading and
                    // isolate the user's explicit recovery action.
                    ChangesetDiff(controller, state.copy(error = true), true, true, Modifier.fillMaxSize(), renderedRows::set)
                }
            } }
            compose.runOnIdle { renderedRows.set(0); controller.visible(true) }
            compose.waitUntil(15000) { renderedRows.get() == controller.state.value.current!!.changes.rows.size }
            compose.waitForIdle()
            val first = controller.state.value.current!!
            compose.onNodeWithTag("changeset-rows").performScrollToIndex(first.pairs.size + 1)
            compose.onNodeWithTag("changeset-page-end").assertHasClickAction().assertIsEnabled()
                .assertHeightIsAtLeast(48.dp).performClick()
            compose.waitUntil(15000) { controller.state.value.current!!.pageCount > first.pageCount && !controller.state.value.loadingMore }
        } finally {
            compose.runOnIdle { controller.visible(false) }
            scope.cancel()
        }
    }

}
