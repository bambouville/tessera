package com.bambouville.tessera.feature.artifacts

import android.view.WindowManager
import android.content.res.Configuration
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.WindowInfo
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.ChangesetBytes
import com.bambouville.tessera.design.TesseraTheme
import kotlinx.coroutines.*
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChangesetReviewComposeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()
    private fun show(scene: ChangesetHarnessScene) {
        compose.activity.installFixture { TesseraTheme(darkTheme = true) { androidx.compose.runtime.key(scene) { ChangesetReviewHarness(scene, Modifier.fillMaxSize()) } } }
        compose.waitUntil(10000) { compose.onAllNodesWithTag("changeset-review").fetchSemanticsNodes().isNotEmpty() }
    }
    private fun hasTag(tag: String) = compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()

    @Composable
    private fun WideWindow(heightDp: Int = 700, content: @Composable () -> Unit) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val physicalWidth = with(LocalDensity.current) { maxWidth.roundToPx() }
            val density = Density(physicalWidth / 760f, 1f)
            val windowInfo = LocalWindowInfo.current
            val wideWindow = object : WindowInfo by windowInfo {
                override val containerSize = with(density) { IntSize(physicalWidth, heightDp.dp.roundToPx()) }
            }
            val configuration = Configuration(LocalConfiguration.current).apply { smallestScreenWidthDp = 700 }
            CompositionLocalProvider(LocalDensity provides density, LocalWindowInfo provides wideWindow,
                LocalConfiguration provides configuration) {
                TesseraTheme(darkTheme = true, content = content)
            }
        }
    }

    @Test fun wideToolbarAndInlineCardFollowTheReviewedRange() {
        compose.activity.installFixture {
            WideWindow { ChangesetReviewHarness(ChangesetHarnessScene.File, Modifier.fillMaxSize()) }
        }
        compose.waitUntil(10_000) { hasTag("changeset-file-header") }
        compose.onNodeWithTag("changeset-source").assertIsDisplayed()
        compose.onNodeWithTag("changeset-tree-src").assertIsDisplayed()
        compose.onNodeWithTag("changeset-toggle-files").performClick()
        compose.onNodeWithTag("changeset-file-list").assertDoesNotExist()
        compose.onNodeWithTag("changeset-view-options").performClick()
        compose.onNodeWithText("Layout").assertIsDisplayed()
        compose.onNodeWithText("Contents").assertIsDisplayed()
        compose.onNodeWithTag("changeset-layout-split").performClick()
        val added = compose.onNodeWithText("    return 2")
        added.performClick()
        compose.onNodeWithTag("changeset-composer-heading").assertTextEquals("Comment on line 2")
        val editor = compose.onNodeWithTag("changeset-comment-text")
        editor.performTextInput("inline draft")
        val last = compose.onAllNodesWithText("}").onLast()
        last.performClick()
        compose.onNodeWithTag("changeset-composer-heading").assertTextEquals("Comment on lines 2–3")
        editor.assertTextContains("inline draft")
        val rowBottom = last.fetchSemanticsNode().boundsInRoot.bottom
        val cardTop = compose.onNodeWithTag("changeset-composer").fetchSemanticsNode().boundsInRoot.top
        assertTrue("the card starts after the last selected line", cardTop >= rowBottom)
        compose.onNodeWithTag("changeset-send-review").assertIsNotEnabled()
        compose.onNodeWithTag("changeset-add-comment").performClick()
        compose.waitUntil(10_000) { !hasTag("changeset-composer") }
        compose.onNodeWithTag("changeset-toggle-files").performClick()
        compose.onNode(hasContentDescription("1 comment") and hasAnyAncestor(hasTestTag("changeset-file-list")),
            useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("changeset-count").performClick()
        compose.onNodeWithTag("changeset-draft").assertTextContains("inline draft")
        compose.onNodeWithTag("changeset-send-review").assertIsEnabled()
    }

    @Test fun shortWideWindowUsesTheDockedEditorAcrossImeVisibilityChanges() {
        compose.runOnUiThread {
            compose.activity.window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        compose.activity.installFixture {
            WideWindow(heightDp = 420) { ChangesetReviewHarness(ChangesetHarnessScene.File, Modifier.fillMaxSize()) }
        }
        compose.waitUntil(10_000) { hasTag("changeset-file-header") }
        compose.onNodeWithText("    return 2").performClick()
        compose.onNodeWithTag("changeset-add-comment").assertTextEquals("Add comment")
        val editor = compose.onNodeWithTag("changeset-comment-text")
        editor.performClick().performTextInput("docked draft")
        waitForIme(true)
        editor.assertIsDisplayed().assertTextContains("docked draft")
        compose.onNodeWithTag("changeset-add-comment").assertIsDisplayed().assertIsEnabled()
        hideIme()
        waitForIme(false)
        editor.assertTextContains("docked draft")
        compose.onNodeWithTag("changeset-add-comment").assertTextEquals("Add comment")
        compose.onNodeWithTag("changeset-cancel-comment").performClick()
        compose.onNodeWithTag("changeset-view-options").assertIsDisplayed()
    }

    @Test fun hidingTheImeAndResizingLeaveAScrolledAwayInlineDraftOffScreen() {
        compose.runOnUiThread {
            compose.activity.window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        val bottomPadding = mutableStateOf(0.dp)
        compose.activity.installFixture {
            WideWindow {
                ChangesetReviewHarness(ChangesetHarnessScene.LargeDiff,
                    Modifier.fillMaxSize().padding(bottom = bottomPadding.value))
            }
        }
        compose.waitUntil(10_000) { compose.onAllNodesWithText("line-1").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("line-1").performClick()
        val editor = compose.onNodeWithTag("changeset-comment-text")
        editor.performClick().performTextInput("keep this draft")
        waitForIme(true)
        compose.onNodeWithTag("changeset-add-comment").assertIsDisplayed().assertTextEquals("Add comment")

        val rows = compose.onNodeWithTag("changeset-rows")
        rows.performScrollToIndex(240)
        hideIme()
        waitForIme(false)
        editor.assertIsNotDisplayed()
        compose.runOnIdle { bottomPadding.value = 32.dp }
        editor.assertIsNotDisplayed()

        rows.performScrollToIndex(0)
        editor.assertIsDisplayed().assertTextContains("keep this draft")
    }

    @Test fun collapsingAFolderKeepsTheTreeViewportAndFileMenuWrapExpandsItsDestination() {
        val fixture = ChangesetCannedExec()
        val base = runBlocking(Dispatchers.Default) { fixture.state() }
        val selected = base.summaries.single()
        val first = selected.copy(id = "first", path = ChangesetBytes("a/item.kt"))
        val files = listOf(first) + (100..179).map {
            selected.copy(id = "m$it", path = ChangesetBytes("m/$it.kt"))
        } + selected
        val probe = checkNotNull(base.probe)
        val initial = base.copy(probe = probe.copy(list = probe.list.copy(files = files)))
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", fixture.root, ChangesetReader(fixture), scope, initial)
        try {
            compose.activity.installFixture { WideWindow { ChangesetReviewScreen(controller, "fixture", {}) } }
            val selectedRow = compose.onNodeWithTag("changeset-file-${selected.id}")
            compose.waitUntil(10_000) { hasTag("changeset-file-${selected.id}") }
            selectedRow.assertIsDisplayed()
            val tree = compose.onNode(hasScrollToIndexAction() and hasAnyAncestor(hasTestTag("changeset-file-list")))
            tree.performScrollToIndex(0)
            compose.onNodeWithTag("changeset-tree-a").performClick()
            compose.onNodeWithTag("changeset-tree-a").assertIsDisplayed()
            selectedRow.assertIsNotDisplayed()
            compose.onNodeWithTag("changeset-file-first").assertDoesNotExist()

            compose.onNodeWithTag("changeset-file-more").performClick()
            compose.onNodeWithTag("changeset-next-file").assertIsEnabled().performClick()
            compose.onNodeWithTag("changeset-file-first").assertIsDisplayed().assertIsSelected()
            compose.onNodeWithTag("changeset-file-more").performClick()
            compose.onNodeWithTag("changeset-previous-file").assertIsEnabled().performClick()
            selectedRow.assertIsDisplayed().assertIsSelected()
        } finally { scope.cancel() }
    }

    private fun waitForIme(visible: Boolean) = compose.waitUntil(10_000) {
        ViewCompat.getRootWindowInsets(compose.activity.window.decorView)
            ?.isVisible(WindowInsetsCompat.Type.ime()) == visible
    }

    private fun hideIme() = compose.runOnUiThread {
        val decor = compose.activity.window.decorView
        ViewCompat.getWindowInsetsController(decor)?.hide(WindowInsetsCompat.Type.ime())
    }

    @Test fun doubleTextSuggestionsStartBelowTheMeasuredChangeAddressField() {
        val fake = ChangesetCannedExec()
        val initial = runBlocking(Dispatchers.Default) { fake.state() }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), scope, initial)
        val base = ArtifactHarnessStore.create(compose.activity)
        val store = object : ArtifactsUiStore by base {
            override suspend fun reviewController(tabId: String) = controller
        }
        val tab = base.state.value.tabs.first().copy(title = "review changes")
        try {
            for (width in listOf(320.dp, 700.dp)) {
                compose.activity.installFixture {
                    val density = LocalDensity.current
                    CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                        TesseraTheme { androidx.compose.runtime.key(width) {
                            ChangesetTabScreen(store, tab, {}, Modifier.requiredWidth(width).fillMaxSize(), null)
                        } }
                    }
                }
                compose.onNodeWithTag("artifacts-address").performClick()
                val field = compose.onNodeWithTag("artifacts-address-field").fetchSemanticsNode().boundsInRoot
                val cancel = compose.onNodeWithTag("artifacts-address-cancel").fetchSemanticsNode().boundsInRoot
                val suggestions = compose.onNodeWithTag("artifacts-address-suggestions").fetchSemanticsNode().boundsInRoot
                assertTrue("suggestions overlap the field at $width", suggestions.top >= field.bottom)
                assertTrue("suggestions overlap Cancel at $width", suggestions.top >= cancel.bottom)
            }
        } finally { scope.cancel() }
    }

    @Test fun agentCenterOffKeepsNavigationWithRestoredComposer() {
        val fake = ChangesetCannedExec()
        val base = runBlocking(Dispatchers.Default) { fake.state() }
        val initial = base.copy(agentCenter = false, composer = true)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), scope, initial)
        try {
            compose.activity.installFixture { TesseraTheme(darkTheme = true) {
                ChangesetReviewScreen(controller, "fixture", {}, Modifier.fillMaxSize())
            } }
            if (hasTag("changeset-file-more")) compose.onNodeWithTag("changeset-file-more").performClick()
            compose.onNodeWithTag("changeset-next-file").assertIsDisplayed()
            compose.onNodeWithTag("changeset-composer").assertDoesNotExist()
        } finally { scope.cancel() }
    }
    @Test fun firstNoAgentPreviewAcceptsNoteOnlyAndDisablesEmptyCopy() {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.NoAgent)
        val initial = runBlocking(Dispatchers.Default) { fake.state() }.copy(drafts = emptyList(), overall = "")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), scope, initial)
        try {
            compose.activity.installFixture { TesseraTheme(darkTheme = true) {
                ChangesetReviewScreen(controller, "fixture", {}, Modifier.fillMaxSize())
            } }
            compose.onNodeWithTag("changeset-send-review").performClick()
            val emptyReview = compose.activity.getString(R.string.changeset_review_empty)
            compose.waitUntil(10000) { compose.onAllNodesWithText(emptyReview).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithTag("changeset-preview-row").assertIsNotEnabled()
            compose.onNodeWithTag("changeset-copy").assertIsNotEnabled()
            compose.onNodeWithTag("changeset-overall-note").performTextInput("please check this")
            openReviewPreview()
            compose.onNodeWithTag("changeset-preview").assertTextContains("\"comments\":[]", substring = true)
                .assertTextContains("please check this", substring = true)
            compose.onNodeWithContentDescription(compose.activity.getString(R.string.artifacts_close)).performClick()
            compose.onNodeWithTag("changeset-copy").assertIsEnabled()
            compose.onNodeWithTag("changeset-overall-note").performTextClearance()
            compose.waitUntil(10000) { compose.onAllNodesWithText(emptyReview).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithTag("changeset-copy").assertIsNotEnabled()
        } finally { scope.cancel() }
    }
    @Test fun threeLineComposerActionsStayAboveTheImeInUnifiedAndSplit() {
        compose.runOnUiThread {
            compose.activity.window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        for (scene in listOf(ChangesetHarnessScene.File, ChangesetHarnessScene.Split)) {
            show(scene)
            compose.waitForIdle()
            compose.onNodeWithText("    return 1").performClick()
            compose.onNodeWithTag("changeset-comment-text").performClick().performTextInput("first line\nsecond line\nthird line")
            compose.waitUntil(10000) {
                ViewCompat.getRootWindowInsets(compose.activity.window.decorView)
                    ?.isVisible(WindowInsetsCompat.Type.ime()) == true
            }
            compose.onNodeWithTag("changeset-add-comment").assertIsDisplayed().assertIsEnabled()
            val bottom = compose.onNodeWithTag("changeset-add-comment").fetchSemanticsNode().boundsInWindow.bottom
            compose.runOnIdle {
                val insets = checkNotNull(ViewCompat.getRootWindowInsets(compose.activity.window.decorView))
                val ime = insets.getInsets(WindowInsetsCompat.Type.ime()).bottom
                assertTrue("the software IME must be open", ime > 0)
                val keyboardTop = compose.activity.windowManager.currentWindowMetrics.bounds.height() - ime
                assertTrue("add comment must be above the IME: $bottom > $keyboardTop", bottom <= keyboardTop)
            }
            if (hasTag("changeset-view-options")) compose.onNodeWithTag("changeset-send-review").assertIsNotEnabled()
            else compose.onNodeWithTag("changeset-send-review").assertDoesNotExist()
            compose.onNodeWithTag("changeset-add-comment").performClick()
            compose.onNodeWithTag("changeset-composer").assertDoesNotExist()
            compose.onNodeWithTag("changeset-send-review").assertIsDisplayed()
        }
    }

    @Test fun detachedHeadShowsTheSourceWithoutComparisonActions() {
        show(ChangesetHarnessScene.Detached)
        val source = compose.onNodeWithTag("changeset-source")
        source.assertContentDescriptionEquals("Showing: Main checkout · HEAD — Uncommitted changes").performClick()
        compose.onNodeWithTag("changeset-working-copy").assertIsSelected()
        compose.onNodeWithTag("changeset-source-compare").assertDoesNotExist()
        compose.onNodeWithText("Main checkout · HEAD").assertIsSelected()
        compose.onNodeWithText("All Working Trees…").performClick()
        compose.onNodeWithText("/fixture/repo ✓").assertIsDisplayed()
    }
    @Test fun backReturnsFromFileToList() {
        show(ChangesetHarnessScene.File)
        compose.onNodeWithTag("changeset-diff").assertIsDisplayed()
        compose.onNodeWithTag("changeset-back").performClick()
        compose.onNodeWithTag("changeset-file-list").assertIsDisplayed()
    }
    @Test fun commentsQuoteRemovedLinesAndAddDrafts() {
        show(ChangesetHarnessScene.File)
        compose.onNodeWithText("    return 1").performClick()
        compose.onNodeWithTag("changeset-composer").assertIsDisplayed()
        compose.onNodeWithTag("changeset-comment-text").performTextInput("keep the first start time")
        compose.onNodeWithTag("changeset-add-comment").performClick()
        compose.waitUntil(10000) { compose.onAllNodesWithTag("changeset-composer").fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithTag("changeset-send-review").assertIsEnabled().performClick()
        compose.onNodeWithTag("changeset-send-sheet").assertIsDisplayed()
        openReviewPreview()
        compose.onNodeWithTag("changeset-preview").assertTextContains("keep the first start time", substring = true)
        compose.onNodeWithContentDescription(compose.activity.getString(R.string.artifacts_close)).performClick()
        compose.onNodeWithTag("changeset-pointer-preview").assertDoesNotExist()
        compose.onNodeWithTag("changeset-confirm-send").assertIsEnabled()
        compose.onNodeWithTag("changeset-copy").assertIsEnabled()
    }
    @Test fun previewAndNoteEditsWriteOnlyAfterFinalSend() {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated)
        val initial = runBlocking(Dispatchers.Default) { fake.state() }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val sends = AtomicInteger()
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), scope, initial,
            send = { _, _ -> sends.incrementAndGet(); com.bambouville.tessera.design.ChangesetReviewDelivery.Delivered })
        try {
            compose.activity.installFixture { TesseraTheme(darkTheme = true) {
                ChangesetReviewScreen(controller, "fixture", {}, Modifier.fillMaxSize())
            } }
            compose.onNodeWithTag("changeset-send-review").performClick()
            compose.onNodeWithTag("changeset-overall-note").performTextInput("keep this local")
            openReviewPreview()
            compose.onNodeWithTag("changeset-preview").assertTextContains("keep this local", substring = true)
            compose.onNodeWithContentDescription(compose.activity.getString(R.string.artifacts_close)).performClick()
            compose.runOnIdle { assertEquals(0, fake.writes); assertEquals(0, sends.get()) }
            compose.onNodeWithTag("changeset-pointer-preview").assertDoesNotExist()
            compose.onNodeWithTag("changeset-overall-note").performScrollTo().performClick()
            // Typing raised the keyboard, and the tablet's sheet rises with it
            // on the platform's animation, which Compose idleness does not
            // wait for. A tap placed while the sheet moves lands on its dismiss
            // scrim: with the keyboard still up, as a user sends, tap Send once
            // its place on screen has held for 300 ms. The sheet's last move
            // can clip Send out of its scroll view again (int-android-r4), so
            // it must be shown as well as still, scrolled back when it is not.
            compose.onNodeWithTag("changeset-send-sheet").assertIsDisplayed()
            var place: androidx.compose.ui.geometry.Offset? = null
            var since = 0L
            compose.waitUntil(10_000) {
                val send = compose.onNodeWithTag("changeset-confirm-send")
                if (runCatching { send.assertIsDisplayed() }.isFailure) {
                    runCatching { send.performScrollTo() }
                    place = null
                    return@waitUntil false
                }
                val here = send.fetchSemanticsNode().positionOnScreen
                val now = android.os.SystemClock.uptimeMillis()
                if (here != place) { place = here; since = now }
                now - since >= 300
            }
            compose.onNodeWithTag("changeset-confirm-send").assertIsDisplayed().assertIsEnabled().performClick()
            compose.waitUntil(10000) { sends.get() == 1 }
            compose.runOnIdle { assertEquals(1, fake.writes) }
        } finally { scope.cancel() }
    }
    private fun openReviewPreview() {
        val ready = hasTestTag("changeset-preview-row") and isEnabled()
        compose.waitUntil(10_000) { compose.onAllNodes(ready).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(ready).performScrollTo().performClick()
    }
    @Test fun changingFullFileModeKeepsTheRestoredComposer() {
        val fake = ChangesetCannedExec()
        val base = runBlocking(Dispatchers.Default) { fake.state() }
        val quote = checkNotNull(changesetSelection(base.current!!.file, base.current!!.file.hunks.single().lines.first()))
        val initial = base.copy(selection = quote, composer = true, composerText = "unfinished", viewport = quote)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ChangesetReviewController("fixture", fake.root, ChangesetReader(fake), scope, initial)
        try {
            compose.activity.installFixture { TesseraTheme(darkTheme = true) {
                ChangesetReviewScreen(controller, "fixture", {}, Modifier.fillMaxSize())
            } }
            compose.onNodeWithTag("changeset-comment-text").assertTextContains("unfinished")
            compose.onNodeWithTag(if (hasTag("changeset-view-options")) "changeset-view-options" else "changeset-more").performClick()
            compose.onNodeWithText("Full file").performClick()
            compose.onNodeWithTag("changeset-comment-text").assertTextContains("unfinished")
            compose.runOnIdle {
                assertEquals(quote, controller.state.value.selection)
                // The full-file layout may report its top row again, without
                // the diff's hunk header. The reading place is the same line.
                val viewport = checkNotNull(controller.state.value.viewport)
                assertEquals(listOf(quote.path, quote.side, quote.startLine, quote.endLine),
                    listOf(viewport.path, viewport.side, viewport.startLine, viewport.endLine))
            }
        } finally { scope.cancel() }
    }

    @Test fun readOnlyHasNoComposerOrReviewBar() {
        show(ChangesetHarnessScene.ReadOnly)
        compose.onNodeWithText("    return 2").performClick()
        compose.onNodeWithTag("changeset-composer").assertDoesNotExist()
        compose.onNodeWithTag("changeset-send-review").assertDoesNotExist()
        compose.onNodeWithTag("changeset-draft").assertDoesNotExist()
    }
    @Test fun generatedFileNeedsAnExplicitOpen() {
        show(ChangesetHarnessScene.Generated)
        compose.onNodeWithTag("changeset-collapsed").assertIsDisplayed()
        compose.onNodeWithTag("changeset-show-diff").performClick()
        compose.onNodeWithText("    return 2").assertIsDisplayed()
    }
    @Test fun dirtyTreeMenuOffersComparisonAndSwap() {
        show(ChangesetHarnessScene.File)
        val source = compose.onNodeWithTag("changeset-source")
        source.assertContentDescriptionEquals("Showing: Main checkout · feature/rate-limit — Uncommitted changes").performClick()
        compose.onNodeWithTag("changeset-working-copy").assertIsSelected()
        compose.onNodeWithTag("changeset-source-compare").assertIsDisplayed().performClick()
        compose.onNodeWithText("main").performClick()
        awaitSource("main ← feature/rate-limit — 3 commits")
        source.performClick()
        compose.onNodeWithTag("changeset-swap").performClick()
        awaitSource("feature/rate-limit ← main — 2 commits")
        compose.onNodeWithText("chosenOnly.kt", substring = true).assertIsDisplayed()
        source.performClick()
        compose.onNodeWithTag("changeset-working-copy").performClick()
        awaitSource("Main checkout · feature/rate-limit — Uncommitted changes")
    }
    /** The checked-out branch is behind main: main...HEAD is empty. The empty state says which
     * side has nothing (not "no changes between these branches") and its button reads the
     * swapped direction, where main's commits are. */
    @Test fun emptyComparisonNamesItsDirectionAndSwapsToTheOtherSide() {
        show(ChangesetHarnessScene.Behind)
        compose.onNodeWithTag("changeset-source").performClick()
        compose.waitUntil(10_000) { hasTag("changeset-compare-default") }
        compose.onNodeWithTag("changeset-compare-default").assertTextEquals("Compare with main").performClick()
        compose.waitUntil(10000) { compose.onAllNodesWithTag("changeset-comparison-empty").fetchSemanticsNodes().isNotEmpty() }
        awaitSource("main ← feature/rate-limit — 0 commits")
        compose.onNodeWithTag("changeset-comparison-empty").assertIsDisplayed()
            .assertTextEquals("feature/rate-limit has no changes that aren't on main")
        compose.onNodeWithText("rateLimit.kt", substring = true).assertDoesNotExist()
        compose.onNodeWithTag("changeset-empty-swap").assertIsDisplayed()
            .assertTextEquals("Compare main with feature/rate-limit").performClick()
        awaitSource("feature/rate-limit ← main — 2 commits")
        compose.onNodeWithText("chosenOnly.kt", substring = true).assertIsDisplayed()
        compose.onNodeWithTag("changeset-comparison-empty").assertDoesNotExist()
        compose.onNodeWithTag("changeset-empty-swap").assertDoesNotExist()
    }
    private fun awaitSource(label: String) {
        compose.waitUntil(10_000) {
            compose.onAllNodesWithContentDescription("Showing: $label").fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag("changeset-source").assertContentDescriptionEquals("Showing: $label").assertIsDisplayed()
    }
    @Test fun cleanTreeOffersBranchComparison() {
        show(ChangesetHarnessScene.Clean)
        compose.onNodeWithTag("changeset-clean").assertIsDisplayed()
        compose.onNodeWithTag("changeset-compare").assertIsDisplayed()
    }
    @Test fun oversizedFileKeepsChangesAndDisablesFullFile() {
        show(ChangesetHarnessScene.Oversized)
        compose.onNodeWithTag("changeset-limited").assertIsDisplayed()
        compose.onNodeWithText("    return 2").assertIsDisplayed()
        compose.onNodeWithTag(if (hasTag("changeset-view-options")) "changeset-view-options" else "changeset-more").performClick()
        compose.onNodeWithText("Full file").assertIsNotEnabled()
    }
    @Test fun outdatedCommentRetainsItsQuote() {
        show(ChangesetHarnessScene.Outdated)
        if (hasTag("changeset-view-options")) compose.onNodeWithTag("changeset-count").performClick()
        compose.onNodeWithTag("changeset-draft").performScrollTo()
        compose.onNodeWithText("Lines changed since this comment").assertIsDisplayed()
        compose.onNodeWithText("keep the first hit’s start time").assertIsDisplayed()
    }
    @Test fun cannotReadOffersRetry() {
        show(ChangesetHarnessScene.Failed)
        // The failure names what went wrong and offers Retry in place, and in the menu.
        compose.onNodeWithTag("changeset-failed-retry").assertIsDisplayed()
        compose.onNodeWithTag("changeset-more").performClick()
        compose.onAllNodesWithText("Retry").assertCountEquals(2)
    }
    @Test fun cleanComparisonReadsPinnedCommits() {
        show(ChangesetHarnessScene.Clean)
        compose.onNodeWithTag("changeset-compare").performClick()
        compose.waitUntil(10000) { compose.onAllNodesWithText("main").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("main").performClick()
        compose.waitUntil(10000) { compose.onAllNodesWithText("3 commits", substring = true).fetchSemanticsNodes().isNotEmpty() }
    }
    @Test fun metadataAndRemovalStatesStayVisible() {
        for ((scene, text) in listOf(ChangesetHarnessScene.Binary to "Binary or large file", ChangesetHarnessScene.Mode to "File details",
            ChangesetHarnessScene.Rename to "File details", ChangesetHarnessScene.Removed to "This working tree was removed")) {
            show(scene)
            compose.onAllNodesWithText(text).onFirst().assertIsDisplayed()
        }
    }
    @Test fun noAgentOffersCopy() {
        show(ChangesetHarnessScene.NoAgent)
        compose.onNodeWithTag("changeset-send-review").assertIsEnabled().performClick()
        compose.onNodeWithTag("changeset-copy").assertIsEnabled()
        compose.onNodeWithTag("changeset-confirm-send").assertDoesNotExist()
    }
    // Its own activity: a send sheet left open by another scene is a separate
    // window that can still cover this content while it animates away.
    @Test fun noRepositoryHidesEntryPoints() {
        compose.activity.installFixture { TesseraTheme { androidx.compose.runtime.key("no-repository") { ChangesetReviewHarness(ChangesetHarnessScene.NoRepository) } } }
        compose.waitUntil(10000) { compose.onAllNodesWithText("~/notes").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("~/notes").assertIsDisplayed()
        compose.onNodeWithTag("changeset-files-entry").assertDoesNotExist()
    }

}
