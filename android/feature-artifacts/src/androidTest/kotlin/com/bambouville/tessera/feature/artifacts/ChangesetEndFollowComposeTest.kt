package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.getValue
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performMouseInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.files.ChangesetExec
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * End before the whole file is read (peer r8 D-11: End seemed to do nothing for ~20 s while
 * 40,000 lines were read page by page). The diff goes to the end read so far, where the
 * page-end row shows "loading more", after End and after every page, then lands on the
 * file's last row. Page reads are held so each step is observed (iOS: the same probe found
 * a follow that scrolled before its page was laid out and left the wait a page below).
 */
@RunWith(AndroidJUnit4::class)
class ChangesetEndFollowComposeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()

    @Test fun endFollowsTheReadThenLandsOnTheLastRow() {
        for ((split, width) in listOf(false to 360, true to 840)) {
            val fixture = ChangesetCannedExec(ChangesetHarnessScene.LargeDiff)
            val initial = runBlocking(Dispatchers.Default) { fixture.state() }.copy(split = split)
            // From here every page read waits for one permit.
            val permits = Channel<Unit>(Channel.UNLIMITED)
            val held = AtomicInteger()
            val exec = ChangesetExec { shell, maximumBytes ->
                if ("TESSERA_DIFF_PAGE_V" in shell) { held.incrementAndGet(); permits.receive() }
                fixture.run(shell, maximumBytes)
            }
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val controller = ChangesetReviewController("fixture", fixture.root, ChangesetReader(exec), scope, initial)
            val renderedRows = AtomicInteger()
            // ChangesetDiff reports its unified row count in both layouts.
            fun rowsShown() = controller.state.value.current!!.changes.rows.size
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(controller, split, width) {
                        val state by controller.state.collectAsState()
                        ChangesetDiff(controller, state, split, true, Modifier.width(width.dp).fillMaxSize(), renderedRows::set)
                    }
                } }
                compose.runOnIdle { controller.visible(true) }
                compose.waitUntil(15000) { renderedRows.get() == rowsShown() }
                compose.waitForIdle()
                assertTrue("the fixture must start with page one only", controller.state.value.current!!.nextOffset != null)

                compose.runOnIdle { controller.jumpToEdge(true) }
                var pages = 0
                while (true) {
                    compose.waitUntil(15000) { held.get() > 0 && controller.state.value.loadingMore }
                    // Counted once this page's request is held: the next page's makes it one more.
                    val requested = held.get()
                    compose.waitForIdle()
                    compose.onNodeWithTag("changeset-page-end").assertIsDisplayed()
                    val before = controller.state.value.current!!.pageCount
                    permits.trySend(Unit)
                    compose.waitUntil(15000) { controller.state.value.current!!.pageCount > before }
                    pages++
                    if (controller.state.value.current!!.nextOffset == null) break
                    // The next page is asked for and the follow has the new rows laid out.
                    compose.waitUntil(15000) { held.get() > requested || controller.state.value.current!!.nextOffset == null }
                    if (controller.state.value.current!!.nextOffset == null) break
                    compose.waitUntil(15000) { renderedRows.get() == rowsShown() }
                    assertTrue("End must not read forever", pages < 64)
                }
                assertTrue("the fixture must take more than one page", pages > 1)
                val last = controller.state.value.current!!.file.hunks.last().lines.last()
                compose.waitUntil(15000) { renderedRows.get() == rowsShown() }
                compose.waitUntil(15000) {
                    runCatching { compose.onNodeWithTag("changeset-line-${last.id}").assertIsDisplayed() }.isSuccess
                }
                assertNull(controller.state.value.current!!.nextOffset)
            } finally {
                permits.close()
                compose.runOnIdle { controller.visible(false) }
                scope.cancel()
            }
        }
    }

    /**
     * Scrolling during End takes the view back from it: a drag or a vertical mouse wheel
     * stops End's page reads and follows, so no later page pulls the view to the end
     * (review: only the controller side was tested; removing the screen's cancel passed).
     */
    @OptIn(ExperimentalTestApi::class)
    @Test fun scrollingDuringEndStopsItsReadsAndFollows() {
        for (gesture in listOf("drag", "wheel")) {
            val fixture = ChangesetCannedExec(ChangesetHarnessScene.LargeDiff)
            val initial = runBlocking(Dispatchers.Default) { fixture.state() }.copy(split = false)
            val permits = Channel<Unit>(Channel.UNLIMITED)
            val held = AtomicInteger()
            val exec = ChangesetExec { shell, maximumBytes ->
                if ("TESSERA_DIFF_PAGE_V" in shell) { held.incrementAndGet(); permits.receive() }
                fixture.run(shell, maximumBytes)
            }
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            val controller = ChangesetReviewController("fixture", fixture.root, ChangesetReader(exec), scope, initial)
            val renderedRows = AtomicInteger()
            fun rowsShown() = controller.state.value.current!!.changes.rows.size
            fun pageEndShown() = runCatching { compose.onNodeWithTag("changeset-page-end").assertIsDisplayed() }.isSuccess
            try {
                compose.activity.installFixture { TesseraTheme {
                    key(controller, gesture) {
                        val state by controller.state.collectAsState()
                        ChangesetDiff(controller, state, false, true, Modifier.width(360.dp).fillMaxSize(), renderedRows::set)
                    }
                } }
                compose.runOnIdle { controller.visible(true) }
                compose.waitUntil(15000) { renderedRows.get() == rowsShown() }
                compose.waitForIdle()
                compose.runOnIdle { controller.jumpToEdge(true) }
                compose.waitUntil(15000) { held.get() > 0 && controller.state.value.loadingMore }
                compose.waitForIdle()
                assertTrue("$gesture: End shows the read so far first", pageEndShown())
                val rows = compose.onNodeWithTag("changeset-rows")
                if (gesture == "drag") rows.performTouchInput { swipeDown() }
                else rows.performMouseInput { repeat(10) { scroll(-8f) } }
                compose.waitForIdle()
                assertTrue("$gesture must move the view off the page end", !pageEndShown())
                val follows = controller.state.value.edgeFollow
                val edges = controller.state.value.edge.version
                // Pages are free to land: the list's own near-end paging may still read
                // below the view (it appends without moving it); End must not resume.
                repeat(16) { permits.trySend(Unit) }
                val until = System.currentTimeMillis() + 3000
                while (System.currentTimeMillis() < until) { compose.waitForIdle(); Thread.sleep(100) }
                assertEquals("$gesture: End must not follow another page", follows, controller.state.value.edgeFollow)
                assertEquals("$gesture: End must not jump to the last row", edges, controller.state.value.edge.version)
                assertTrue("$gesture: nothing may pull the view back to the end", !pageEndShown())
            } finally {
                permits.close()
                compose.runOnIdle { controller.visible(false) }
                scope.cancel()
            }
        }
    }
}
