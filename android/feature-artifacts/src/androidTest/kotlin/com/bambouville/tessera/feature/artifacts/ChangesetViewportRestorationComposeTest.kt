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
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChangesetViewportRestorationComposeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()
    private val path = ChangesetBytes("file.kt")
    private val root = ChangesetBytes("/fixture/viewport")
    private val lines = (1..120).map {
        ChangesetLine("line:$it", "addition", newLine = it.toLong(), content = ChangesetBytes("line $it"))
    }
    private fun anchor(line: Long = 100, quote: String = "removed quote") = ChangesetAnchor(
        path = path, side = "new", startLine = line, endLine = line, quotedLines = listOf(ChangesetBytes(quote)))
    private fun file(complete: Boolean) = ChangesetLoadedFile(
        ChangesetFile("f", newPath = path, hunks = listOf(ChangesetHunk("h", ChangesetBytes("@@"), 0, 0, 1, 120, lines)), complete = complete),
        ChangesetLineStream(lines.map { ChangesetStreamRow("h", line = it) }, complete, false),
        lines.map { ChangesetPairedRow(new = it) }, nextOffset = if (complete) null else 100)
    private fun state(file: ChangesetLoadedFile, viewport: ChangesetAnchor) = ChangesetReviewState(
        page = ChangesetPage.Ready, file = path, loaded = mapOf(path to file), viewport = viewport, viewportOffset = 7)

    @Test fun savedThirdPageAnchorLoadsAndRestoresWithoutManualPaging() {
        for ((split, width) in listOf(false to 360, true to 360, false to 840, true to 840)) {
            val fixture = ChangesetCannedExec(ChangesetHarnessScene.LargeDiff)
            val (initial, thirdPageLine) = runBlocking(Dispatchers.Default) {
                val first = fixture.state()
                val reader = ChangesetReader(fixture)
                val second = reader.read(first.probe!!, first.summaries.single(), false, previous = first.current).loaded
                val third = reader.read(first.probe!!, first.summaries.single(), false, previous = second).loaded
                assertEquals(3, third.pageCount)
                val previousEnd = second.file.hunks.last().lines.last().newLine!!
                first to third.file.hunks.asSequence().flatMap { it.lines.asSequence() }
                    .first { it.newLine == previousEnd + 64 }
            }
            val saved = ChangesetAnchor(path = fixture.path, side = "new", startLine = thirdPageLine.newLine!!,
                endLine = thirdPageLine.newLine!!, quotedLines = listOf(thirdPageLine.content))
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val reports = CopyOnWriteArrayList<ChangesetReviewState>()
            val controller = ChangesetReviewController("fixture", fixture.root, ChangesetReader(fixture), scope,
                initial.copy(viewport = saved, viewportOffset = 7), save = { reports.add(it) })
            try {
                compose.runOnIdle { controller.visible(true) }
                compose.activity.installFixture { TesseraTheme {
                    // As ChangesetTabScreen: a fresh subtree per controller, so no frame renders
                    // this controller with the previous iteration's collected state.
                    key(controller, split, width) {
                        val current by controller.state.collectAsState()
                        ChangesetDiff(controller, current, split, true, Modifier.width(width.dp).fillMaxSize())
                    }
                } }
                compose.waitUntil(15000) { controller.state.value.current!!.pageCount >= 3 && !controller.state.value.loadingMore }
                compose.waitForIdle()
                compose.onNodeWithTag("changeset-line-${thirdPageLine.id}").assertIsDisplayed()
                assertEquals(saved.startLine, controller.state.value.viewport!!.startLine)
                assertEquals(7, controller.state.value.viewportOffset)
                assertTrue("pending restoration must preserve the saved anchor", reports.filter { it.current!!.pageCount < 3 }
                    .all { it.viewport == saved && it.viewportOffset == 7 })
            } finally {
                compose.runOnIdle { controller.visible(false) }
                scope.cancel()
            }
        }
    }

    @Test fun missingQuoteInCompleteFileSettlesAndLaterScrollingPersists() {
        assertFallbackPersists(file(true))
    }

    @Test fun incompleteFileWithoutAContinuationSettlesAndLaterScrollingPersists() {
        assertFallbackPersists(file(false).copy(nextOffset = null, limited = true))
    }

    @Test fun stoppedReadSettlesAndLaterScrollingPersists() {
        assertFallbackPersists(changesetStopped(file(false), ChangesetStop.FileMemory))
    }

    private fun assertFallbackPersists(loaded: ChangesetLoadedFile) {
        for ((split, width) in listOf(false to 360, true to 360, false to 840, true to 840)) {
            val saved = anchor()
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val reports = CopyOnWriteArrayList<ChangesetReviewState>()
            val controller = ChangesetReviewController("fixture", root,
                ChangesetReader(ChangesetExec { _, _ -> error("must not execute") }), scope, state(loaded, saved), save = { reports.add(it) })
            val count = AtomicInteger()
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(controller, split, width) {
                        val current by controller.state.collectAsState()
                        ChangesetDiff(controller, current, split, true, Modifier.width(width.dp).fillMaxSize(), count::set)
                    }
                } }
                compose.waitUntil(10000) { count.get() == lines.size }
                compose.waitForIdle()
                compose.onNodeWithTag("changeset-rows").performScrollToIndex(60)
                compose.waitUntil(10000) { controller.state.value.viewport?.startLine == 61L }
                assertEquals(lines[60].content, controller.state.value.viewport!!.quotedLines.single())
                assertTrue("scroll must reach the persistence callback", reports.any { it.viewport?.startLine == 61L })
            } finally { scope.cancel() }
        }
    }

    @Test fun failedPendingReadSettlesWithoutANewRowPublicationAndScrollingPersists() {
        val saved = anchor(200)
        var current by mutableStateOf(state(file(false), saved).copy(loadingMore = true))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", root,
            ChangesetReader(ChangesetExec { _, _ -> error("must not execute") }), scope, current)
        val count = AtomicInteger()
        try {
            compose.activity.installFixture { TesseraTheme {
                ChangesetDiff(controller, current, false, true, Modifier.width(360.dp).fillMaxSize(), count::set)
            } }
            compose.waitUntil(10000) { count.get() == lines.size }
            compose.onNodeWithTag("changeset-rows").performScrollToIndex(20)
            compose.waitForIdle()
            assertEquals(saved, controller.state.value.viewport)
            compose.runOnIdle { current = current.copy(loadingMore = false, error = true) }
            compose.waitForIdle()
            compose.onNodeWithTag("changeset-rows").performScrollToIndex(60)
            compose.waitUntil(10000) { controller.state.value.viewport?.startLine == 61L }
        } finally { scope.cancel() }
    }

    @Test fun explicitNavigationSupersedesAPendingSavedAnchor() {
        val saved = anchor(200)
        var current by mutableStateOf(state(file(false), saved).copy(loadingMore = true))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", root,
            ChangesetReader(ChangesetExec { _, _ -> error("must not execute") }), scope, current)
        val count = AtomicInteger()
        try {
            compose.activity.installFixture { TesseraTheme {
                ChangesetDiff(controller, current, false, true, Modifier.width(360.dp).fillMaxSize(), count::set)
            } }
            compose.waitUntil(10000) { count.get() == lines.size }
            compose.runOnIdle { current = current.copy(target = ChangesetTarget("f", "h", lines[39].id, 0, 0), navigationVersion = 1) }
            compose.waitForIdle()
            compose.onNodeWithTag("changeset-line-${lines[39].id}").assertIsDisplayed()
            compose.waitUntil(10000) { controller.state.value.viewport?.startLine == 40L }
        } finally { scope.cancel() }
    }
}
