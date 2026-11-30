package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.files.ChangesetExec
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChangesetReviewFindingsComposeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()
    private val path = ChangesetBytes("file.kt")
    private val root = ChangesetBytes("/fixture/review")
    private fun reviewState(file: ChangesetLoadedFile, viewport: ChangesetAnchor? = null): ChangesetReviewState {
        val summary = ChangesetFileSummary("f", path, null, "modified", null, 120, 0, false)
        val repository = ChangesetRepository(root, ChangesetBytes("/fixture/review/.git"), ChangesetBytes("/fixture/review/.git"), "fixture")
        val probe = ChangesetProbe(repository, emptyList(), ChangesetStatus(), emptyList(),
            ChangesetFileList(listOf(summary), false, true, false), ChangesetFingerprint("fixture", "fixture", emptyList()), null)
        return ChangesetReviewState(page = ChangesetPage.Ready, probe = probe, file = path,
            loaded = mapOf(path to file), viewport = viewport, viewportOffset = 7)
    }
    private fun lines(count: Int) = (1..count).map {
        ChangesetLine("f:pl:0:$it", "addition", newLine = it.toLong(), content = ChangesetBytes("line $it"))
    }
    private fun loaded(lines: List<ChangesetLine>, complete: Boolean) = ChangesetLoadedFile(
        ChangesetFile("f", newPath = path, hunks = listOf(ChangesetHunk("h", ChangesetBytes("@@"), 0, 0, 1, 120, lines)), complete = complete),
        ChangesetLineStream(lines.map { ChangesetStreamRow("h", line = it) }, complete, false),
        lines.map { ChangesetPairedRow(new = it) }, nextOffset = if (complete) null else 100)

    @Test fun missingSavedViewportRemainsPendingUntilItsPageArrives() {
        for ((split, width) in listOf(false to 360, true to 360, false to 840, true to 840)) {
            val all = lines(120); val first = loaded(all.take(60), false)
            val last = loaded(all, true).copy(pageOrigin = first.pageOrigin, pageCount = 2)
            val anchor = ChangesetAnchor(path = path, side = "new", startLine = 100, endLine = 100, quotedLines = listOf(all[99].content))
            var state by mutableStateOf(reviewState(first, anchor))
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val controller = ChangesetReviewController("fixture", root,
                ChangesetReader(ChangesetExec { _, _ -> error("must not execute") }), scope, state)
            val count = java.util.concurrent.atomic.AtomicInteger()
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(split, width) { ChangesetDiff(controller, state, split, true, Modifier.width(width.dp).fillMaxSize(), count::set) }
                } }
                compose.waitUntil(10000) { count.get() == 60 }
                compose.onNodeWithTag("changeset-rows").performScrollToIndex(20)
                compose.waitForIdle()
                assertEquals("unreachable saved anchor was overwritten", anchor, controller.state.value.viewport)
                assertEquals(7, controller.state.value.viewportOffset)
                compose.runOnIdle { state = state.copy(loaded = mapOf(path to last)) }
                compose.waitUntil(10000) { count.get() == 120 }
                compose.waitForIdle()
                compose.onNodeWithTag("changeset-line-${all[99].id}").assertIsDisplayed()
            } finally { scope.cancel() }
        }
    }

    @Test fun pagedTargetsScrollAfterFullContentsInChangesAndFullUnifiedAndSplit() {
        for (full in listOf(false, true)) for (split in listOf(false, true)) {
            val patch = listOf(1, 100).map { n -> ChangesetLine("f:pl:$n:0", "addition", newLine = n.toLong(), content = ChangesetBytes("line $n")) }
            val complete = lines(120).mapIndexed { index, line ->
                line.copy(id = "f:l:$index", kind = if (index + 1 in listOf(1, 100)) "addition" else "context",
                    oldLine = (index + 1L).takeUnless { index + 1 in listOf(1, 100) })
            }
            val stream = ChangesetLineStream(complete.flatMap { line ->
                val hunk = line.newLine?.takeIf { it == 1L || it == 100L }?.let { "h$it" }
                (hunk?.let { listOf(ChangesetStreamRow(it, ChangesetBytes("@@"))) }.orEmpty()) +
                    ChangesetStreamRow(hunkID = hunk, line = line)
            }, true, false)
            val file = loaded(patch, true).copy(full = stream,
                fullPairs = complete.map { ChangesetPairedRow(it.takeIf { it.kind == "context" }, it) })
            var state by mutableStateOf(reviewState(file).copy(full = full, expandedGaps = setOf("h100")))
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val controller = ChangesetReviewController("fixture", root,
                ChangesetReader(ChangesetExec { _, _ -> error("must not execute") }), scope, state)
            val count = java.util.concurrent.atomic.AtomicInteger()
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(full, split) { ChangesetDiff(controller, state, split, true, Modifier.width(360.dp).fillMaxSize(), count::set) }
                } }
                compose.waitUntil(10000) { count.get() >= 100 }
                compose.runOnIdle { state = state.copy(target = ChangesetTarget("f", "h", patch.last().id, 0, 1), navigationVersion = 1) }
                compose.waitForIdle()
                compose.onNodeWithTag("changeset-line-${complete[99].id}").assertIsDisplayed()
                compose.runOnIdle { state = state.copy(target = ChangesetTarget("f", "h", patch.first().id, 0, 0), navigationVersion = 2) }
                compose.waitForIdle()
                compose.onNodeWithTag("changeset-line-${complete.first().id}").assertIsDisplayed()
            } finally { scope.cancel() }
        }
    }
}
