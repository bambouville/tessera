package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.key
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.text.AnnotatedString
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.core.bridge.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DocumentReviewComposeTest {
    @get:Rule val compose=createAndroidComposeRule<ArtifactsFixtureActivity>()
    /**
     * A real wide window on a phone emulator: the layout measures 760 dp, as on a
     * tablet, so width rules such as documentReviewUsesRail see a tablet too.
     */
    @androidx.compose.runtime.Composable
    private fun WideWindow(fontScale: Float = 1f, content: @androidx.compose.runtime.Composable () -> Unit) {
        androidx.compose.foundation.layout.BoxWithConstraints(Modifier.fillMaxSize()) {
            val current = androidx.compose.ui.platform.LocalDensity.current
            val size = with(current) { androidx.compose.ui.unit.IntSize(maxWidth.roundToPx(), maxHeight.roundToPx()) }
            val windowInfo = androidx.compose.ui.platform.LocalWindowInfo.current
            val wideWindow = object : androidx.compose.ui.platform.WindowInfo by windowInfo {
                override val containerSize = size
            }
            val configuration = android.content.res.Configuration(androidx.compose.ui.platform.LocalConfiguration.current).apply { smallestScreenWidthDp = 700 }
            androidx.compose.runtime.CompositionLocalProvider(
                androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(size.width / 760f, fontScale),
                androidx.compose.ui.platform.LocalWindowInfo provides wideWindow,
                androidx.compose.ui.platform.LocalConfiguration provides configuration, content = content)
        }
    }
    private fun show(kind:DocumentHarnessKind,scene:DocumentHarnessScene,wide:Boolean=false,fontScale:Float=1f,chrome:Boolean=false,
        realWide:Boolean=false,onController:(DocumentReviewController)->Unit={}){
        compose.runOnUiThread {
            val bar=androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
            compose.activity.enableEdgeToEdge(statusBarStyle=bar,navigationBarStyle=bar)
            compose.activity.window.isNavigationBarContrastEnforced=false
        }
        compose.activity.installFixture {
            val harness = @androidx.compose.runtime.Composable {
                TesseraTheme(darkTheme=true){key(kind,scene,wide,fontScale,realWide){DocumentReviewHarness(kind,scene,Modifier.fillMaxSize(),wide,onController=onController,browserChrome=chrome)}}
            }
            if (realWide) WideWindow(fontScale, harness) else {
                val density=androidx.compose.ui.platform.LocalDensity.current
                androidx.compose.runtime.CompositionLocalProvider(androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(density.density,fontScale), content = harness)
            }
        }
        val tag=when(scene) {
            DocumentHarnessScene.Composer->"document-composer"
            DocumentHarnessScene.Missing->"document-missing"
            DocumentHarnessScene.Send,DocumentHarnessScene.Failure->"document-send-sheet"
            DocumentHarnessScene.PendingDelivery->"document-problem-PendingDelivery"
            DocumentHarnessScene.RetryRefused->"document-problem-PendingDelivery"
            DocumentHarnessScene.Limit->"document-composer-error"
            DocumentHarnessScene.LoadFailure->"document-problem-Unreadable"
            DocumentHarnessScene.Stale->"document-problem-Conflict"
            DocumentHarnessScene.Comparison->"document-changes-sheet"
            else->"document-review"
        }
        compose.waitUntil(15000){compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
    }
    @Test fun tabletReviewPaneCollapsesSecondaryChromeBeforeItsTitlePill() {
        compose.activity.installFixture { TesseraTheme {
            // Three 48 dp buttons, four separately rounded 4 dp paddings,
            // and an exact 240 dp address. At 2.625x, 400 dp is two pixels short.
            val paneWidth = with(androidx.compose.ui.platform.LocalDensity.current) {
                (3 * 48.dp.roundToPx() + 4 * 4.dp.roundToPx() + 240.dp.roundToPx()).toDp()
            }
            DocumentReviewHarness(DocumentHarnessKind.Text, DocumentHarnessScene.Empty,
                Modifier.requiredWidth(paneWidth).fillMaxHeight(), wide = true, browserChrome = true, startCommenting = false)
        } }
        compose.waitUntil(15_000) { compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("artifacts-address").assertWidthIsAtLeast(240.dp)
        compose.onNodeWithTag("artifacts-bottom-toolbar").assertIsDisplayed()
        val address = compose.onNodeWithTag("artifacts-address").fetchSemanticsNode().boundsInRoot
        val history = compose.onNodeWithTag("artifacts-page-back").fetchSemanticsNode().boundsInRoot
        org.junit.Assert.assertTrue("secondary history belongs below the title", history.top >= address.bottom)
    }

    @Test fun glyphSemanticsAndBadgeStayAccurateWhenModeIsOffAndOn() {
        for (problem in listOf(false, true)) {
            val fixture = documentHarnessFixture(DocumentHarnessKind.Text, DocumentHarnessScene.Drafts)
            var on by androidx.compose.runtime.mutableStateOf(false)
            compose.activity.installFixture { TesseraTheme(darkTheme=true) {
                val state = DocumentReviewState(fixture.device, ready=true, savedStatus="none", error=problem)
                DocumentCommentModeButton(state, on) { on = !on }
            } }
            val value = "Off, 1 unsent comment" + if (problem) ", Review needs attention" else ""
            compose.onNodeWithTag("document-comment-mode").assertContentDescriptionEquals("Comment mode")
                .assert(SemanticsMatcher.expectValue(androidx.compose.ui.semantics.SemanticsProperties.StateDescription, value))
                .assertHeightIsAtLeast(48.dp).assertWidthIsAtLeast(48.dp).performClick()
            compose.onNodeWithTag("document-comment-mode").assertIsSelected()
                .assert(SemanticsMatcher.expectValue(androidx.compose.ui.semantics.SemanticsProperties.StateDescription, value.replace("Off", "On")))
            compose.onNodeWithTag("document-mode-badge", useUnmergedTree=true).assertExists()
            if(problem)compose.onNodeWithTag("document-mode-problem", useUnmergedTree=true).assertExists()
        }
    }
    @Test fun phoneToolbarReturnsAndTabletRailFollowsCommentMode() {
        for (wide in listOf(false, true)) {
            // The browser chrome picks the rail by its measured width, so the tablet pass needs a tablet-wide window.
            compose.activity.installFixture { key(wide) {
                val harness = @androidx.compose.runtime.Composable { TesseraTheme(darkTheme=true) {
                    DocumentReviewHarness(DocumentHarnessKind.Text, DocumentHarnessScene.Drafts, wide=wide,
                        browserChrome=true, startCommenting=false)
                } }
                if (wide) WideWindow(content = harness) else harness()
            } }
            compose.waitUntil(15000){compose.onAllNodesWithTag("document-comment-mode").fetchSemanticsNodes().isNotEmpty()}
            compose.onNodeWithTag("document-review-bar").assertDoesNotExist()
            if(!wide)compose.onNodeWithTag("artifacts-bottom-toolbar").assertExists()
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.onNodeWithTag("document-review-bar").assertExists()
            compose.onNodeWithTag("artifacts-bottom-toolbar").assertDoesNotExist()
            if(wide)compose.onNodeWithTag("document-review-rail").assertExists()
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.onNodeWithTag("document-review-bar").assertDoesNotExist()
            compose.onNodeWithTag("document-review-rail").assertDoesNotExist()
            if(!wide)compose.onNodeWithTag("artifacts-bottom-toolbar").assertExists()
        }
    }

    @Test fun offModeCommentsSheetListsDraftsAndComposerReturnsUnchanged() {
        for (wide: Boolean in listOf(false,true)) {
            var holder: DocumentReviewController? = null
            compose.activity.installFixture { TesseraTheme(darkTheme=true) {
                DocumentReviewHarness(DocumentHarnessKind.Text,DocumentHarnessScene.Composer,wide=wide,
                    browserChrome=true,onController={holder=it})
            } }
            compose.waitUntil(15000){holder != null && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
            compose.onNodeWithTag("document-comment-text").performTextReplacement("unfinished mode toggle")
            compose.waitForIdle()
            val drafts: com.bambouville.tessera.core.bridge.DocumentReviewDeviceDrafts = requireNotNull(holder).state.value.device
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.onNodeWithTag("document-composer").assertDoesNotExist()
            compose.onNodeWithTag("artifacts-tab-menu").performClick()
            compose.onNodeWithTag("document-menu-comments").performClick()
            compose.onNodeWithTag("document-comment-list").assertExists()
            for (comment: com.bambouville.tessera.core.bridge.ChangesetComment in drafts.comments) {
                compose.onNodeWithText(comment.text).assertExists()
            }
            compose.runOnIdle { org.junit.Assert.assertEquals(drafts,requireNotNull(holder).state.value.device) }
            compose.runOnUiThread { requireNotNull(holder).sheet(DocumentReviewSheet.None) }
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.onNodeWithTag("document-comment-text").assertTextContains("unfinished mode toggle")
            compose.runOnIdle { org.junit.Assert.assertEquals(drafts,requireNotNull(holder).state.value.device) }
        }
    }

    @Test fun commentModeSurvivesSwitchingTheProductionTabSurface() {
        var browser: ArtifactHarnessStore? = null
        compose.activity.installFixture { TesseraTheme(darkTheme=true) {
            DocumentReviewHarness(DocumentHarnessKind.Text, DocumentHarnessScene.Drafts,
                browserChrome=true, startCommenting=false, onBrowserStore={browser=it})
        } }
        compose.waitUntil(15000){browser != null && compose.onAllNodesWithTag("document-comment-mode").fetchSemanticsNodes().isNotEmpty()}
        compose.onNodeWithTag("document-comment-mode").performClick()
        compose.onNodeWithTag("document-review-bar").assertExists()
        compose.runOnUiThread { requireNotNull(browser).select("stale") }
        compose.onNodeWithTag("artifacts-tab-stale").assertExists()
        compose.onNodeWithTag("document-comment-mode").assertDoesNotExist()
        compose.runOnUiThread { requireNotNull(browser).select("plan") }
        compose.waitUntil(10000){compose.onAllNodesWithTag("document-comment-mode").fetchSemanticsNodes().isNotEmpty()}
        compose.onNodeWithTag("document-comment-mode").assertIsSelected()
        compose.onNodeWithTag("document-review-bar").assertExists()
    }

    @Test fun eachProblemUsesTheSingleToolbarSlotAndKeepsItsFixAction() {
        for ((scene, tag, label) in listOf(
            Triple(DocumentHarnessScene.Offline, "Loading", "Comments not loaded · retry"),
            Triple(DocumentHarnessScene.LoadFailure, "Unreadable", "Can't read this page · retry"),
            Triple(DocumentHarnessScene.PendingDelivery, "PendingDelivery", "Send waiting · confirm"),
            Triple(DocumentHarnessScene.Stale, "Conflict", "Comments reloaded · send again")
        )) {
            show(DocumentHarnessKind.Text, scene)
            // One toolbar row, as with no problem: 48 dp controls in 8 dp padding.
            compose.onNodeWithTag("document-review-bar").assertHeightIsEqualTo(64.dp)
            compose.onNodeWithTag("document-problem-$tag").assertTextContains(label).assertHasClickAction()
            compose.onNodeWithTag("document-review-error").assertDoesNotExist()
        }
    }

    @Test fun largestFontComposerKeepsBothActionsAboveImeOnPhoneAndTablet() {
        compose.runOnUiThread {
            compose.activity.window.setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        for(wide in listOf(false,true)) {
            show(DocumentHarnessKind.Markdown,DocumentHarnessScene.Composer,wide,fontScale=2f,realWide=wide)
            compose.onNodeWithTag("document-comment-text").performClick().performTextReplacement("first line\nsecond line\nthird line")
            compose.waitUntil(10_000) {
                androidx.core.view.ViewCompat.getRootWindowInsets(compose.activity.window.decorView)
                    ?.isVisible(androidx.core.view.WindowInsetsCompat.Type.ime())==true
            }
            for(tag in listOf("document-cancel-comment","document-add-comment")) {
                val action=try { compose.onNodeWithTag(tag).assertIsDisplayed().assertHasClickAction() }
                    catch (e: AssertionError) { throw AssertionError("wide=$wide: ${e.message}", e) }
                val bounds=action.fetchSemanticsNode().boundsInWindow
                compose.runOnIdle {
                    val insets=checkNotNull(androidx.core.view.ViewCompat.getRootWindowInsets(compose.activity.window.decorView))
                    val ime=insets.getInsets(androidx.core.view.WindowInsetsCompat.Type.ime()).bottom
                    org.junit.Assert.assertTrue(ime>0)
                    val keyboardTop=compose.activity.windowManager.currentWindowMetrics.bounds.height()-ime
                    org.junit.Assert.assertTrue("$tag is under the IME",bounds.bottom<=keyboardTop)
                }
                action.assertHeightIsAtLeast(48.dp)
            }
            if(wide) compose.onNodeWithTag("document-review-rail").assertIsDisplayed()
            compose.onNodeWithTag("document-add-comment").performClick()
            // Adding saves on a worker first; Compose idleness does not cover it.
            compose.waitUntil(10_000) { compose.onAllNodesWithTag("document-composer").fetchSemanticsNodes().isEmpty() }
        }
    }

    @Test fun narrowComposerWrapsFullActionLabelsAtFontScaleTwo() {
        compose.activity.installFixture {
            val density=androidx.compose.ui.platform.LocalDensity.current
            androidx.compose.runtime.CompositionLocalProvider(androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(density.density,2f)) {
                TesseraTheme(darkTheme=true) {
                    Column {
                        ReviewComposer("document","quote","selected words","draft",{}, {}, {},true,
                            Modifier.width(280.dp))
                        // A negative control: the checks below must catch actual glyph clipping.
                        androidx.compose.material3.Text("clipped control", Modifier.width(16.dp).height(8.dp),
                            maxLines=1, style=com.bambouville.tessera.design.TesseraType.button)
                    }
                }
            }
        }
        for(id in listOf(R.string.changeset_cancel,R.string.changeset_add_comment)) {
            val label=compose.activity.getString(id)
            val layouts=mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
            compose.onNodeWithText(label,useUnmergedTree=true).assertIsDisplayed().performSemanticsAction(
                androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
            org.junit.Assert.assertTrue(layouts.isNotEmpty())
            val layout=layouts.single()
            // Text(String)'s 1.12.1 semantics slow path rebuilds MultiParagraph at
            // prevConstraints.maxWidth but retains the drawn, intrinsic layoutSize.
            // didOverflowWidth compares those widths, not glyphs. Check the actual
            // line extents instead, retaining strict height/ellipsis/full-text checks.
            org.junit.Assert.assertFalse("$label clipped: size=${layout.size}, paragraph=${layout.multiParagraph.width}x${layout.multiParagraph.height}, widthOverflow=${layout.didOverflowWidth}, heightOverflow=${layout.didOverflowHeight}",
                clippedActionLabel(layout))
            val tag=if(id==R.string.changeset_cancel) "document-cancel-comment" else "document-add-comment"
            val button=compose.onNodeWithTag(tag).getUnclippedBoundsInRoot()
            val glyphBox=compose.onNodeWithText(label,useUnmergedTree=true).getUnclippedBoundsInRoot()
            org.junit.Assert.assertTrue("$label must stay inside its button",glyphBox.left>=button.left && glyphBox.right<=button.right && glyphBox.top>=button.top && glyphBox.bottom<=button.bottom)
            compose.onNodeWithTag(tag).assertHeightIsAtLeast(48.dp)
        }
        val clipped=mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
        compose.onNodeWithText("clipped control").performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(clipped) }
        org.junit.Assert.assertTrue("the same check must reject real clipping",clippedActionLabel(clipped.single()))
    }

    @Test fun compactHeightLargeFontComposerReclaimsChromeAndScrollsQuoteAboveRealIme() {
        val short = documentHarnessFixture(DocumentHarnessKind.Markdown, DocumentHarnessScene.Composer)
        val long = documentHarnessFixture(DocumentHarnessKind.Markdown, DocumentHarnessScene.Composer, longQuote = true)
        val shortQuote = requireNotNull(short.device.composer?.anchor?.document).quote.text
        val longQuote = requireNotNull(long.device.composer?.anchor?.document).quote.text
        org.junit.Assert.assertEquals("per account", shortQuote)
        org.junit.Assert.assertTrue(longQuote.startsWith("Count attempts per account"))
        org.junit.Assert.assertTrue(longQuote.length > 500)
        org.junit.Assert.assertTrue(long.bytes.decodeToString().contains("Keep the account key through retries"))
        org.junit.Assert.assertEquals("Decide this before rollout.", long.device.composer?.text)
        compose.runOnUiThread {
            compose.activity.window.setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        compose.activity.installFixture {
            val density = androidx.compose.ui.platform.LocalDensity.current
            val windowInfo = androidx.compose.ui.platform.LocalWindowInfo.current
            val landscapeWindow = object : androidx.compose.ui.platform.WindowInfo by windowInfo {
                override val containerSize = with(density) {
                    androidx.compose.ui.unit.IntSize(874.dp.roundToPx(), 402.dp.roundToPx())
                }
            }
            val configuration = android.content.res.Configuration(androidx.compose.ui.platform.LocalConfiguration.current).apply {
                smallestScreenWidthDp = 393
                orientation = android.content.res.Configuration.ORIENTATION_LANDSCAPE
            }
            androidx.compose.runtime.CompositionLocalProvider(
                androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(density.density, 2f),
                androidx.compose.ui.platform.LocalConfiguration provides configuration,
                androidx.compose.ui.platform.LocalWindowInfo provides landscapeWindow
            ) {
                TesseraTheme(darkTheme = true) {
                    // Reproduce the measured 178 dp landscape remainder on any
                    // fixture device, while using a real software keyboard below it.
                    androidx.compose.foundation.layout.Box(Modifier.fillMaxSize().imePadding()) {
                        DocumentReviewHarness(DocumentHarnessKind.Markdown, DocumentHarnessScene.Composer,
                            Modifier.fillMaxWidth().height(178.dp).align(androidx.compose.ui.Alignment.BottomCenter),
                            wide = false, browserChrome = true, longQuote = true)
                    }
                }
            }
        }
        compose.waitUntil(15_000) {
            compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty() &&
                compose.onAllNodesWithTag("artifacts-toolbar").fetchSemanticsNodes().isEmpty()
        }
        // The rendered page finishes asynchronously after the composer takes
        // focus. Its mark-mode setup must not dismiss this field's keyboard.
        compose.onNodeWithTag("document-comment-text").assertIsFocused()
        compose.waitUntil(10_000) {
            androidx.core.view.ViewCompat.getRootWindowInsets(compose.activity.window.decorView)
                ?.isVisible(androidx.core.view.WindowInsetsCompat.Type.ime()) == true
        }
        compose.onNodeWithTag("document-comment-text").assertIsFocused()
        for (tag in listOf("document-cancel-comment", "document-add-comment")) {
            val action = compose.onNodeWithTag(tag).assertIsDisplayed().assertHasClickAction().assertIsEnabled()
            action.assertHeightIsAtLeast(48.dp)
            // The root insets report the keyboard's final height as soon as it
            // starts to show, while imePadding lifts the composer frame by
            // frame. Let the lift finish before comparing; the assert below
            // still fails if the settled action stays under the keyboard.
            runCatching {
                compose.waitUntil(5_000) {
                    val bottom = compose.onNodeWithTag(tag).fetchSemanticsNode().boundsInWindow.bottom
                    val ime = androidx.core.view.ViewCompat.getRootWindowInsets(compose.activity.window.decorView)
                        ?.getInsets(androidx.core.view.WindowInsetsCompat.Type.ime())?.bottom ?: 0
                    ime > 0 && bottom <= compose.activity.windowManager.currentWindowMetrics.bounds.height() - ime
                }
            }
            val bounds = action.fetchSemanticsNode().boundsInWindow
            compose.runOnIdle {
                val insets = checkNotNull(androidx.core.view.ViewCompat.getRootWindowInsets(compose.activity.window.decorView))
                val ime = insets.getInsets(androidx.core.view.WindowInsetsCompat.Type.ime()).bottom
                org.junit.Assert.assertTrue("software keyboard is required", ime > 0)
                org.junit.Assert.assertTrue("$tag must be wholly above the IME",
                    bounds.bottom <= compose.activity.windowManager.currentWindowMetrics.bounds.height() - ime)
            }
        }
        val quote = compose.onNodeWithTag("document-composer-quote").performScrollTo().assertIsDisplayed()
        compose.onNodeWithTag("document-composer-editor").performSemanticsAction(
            androidx.compose.ui.semantics.SemanticsActions.ScrollBy) { it(0f, -10_000f) }
        compose.waitForIdle()
        // A narrow fixture may wrap the action row, leaving room for a quote
        // line but not its heading too. Scroll precisely to the first quote line.
        val headingBounds = compose.onNodeWithTag("document-composer-heading").getUnclippedBoundsInRoot()
        val headingHeight = (headingBounds.bottom - headingBounds.top).value *
            compose.activity.resources.displayMetrics.density
        compose.onNodeWithTag("document-composer-editor").performSemanticsAction(
            androidx.compose.ui.semantics.SemanticsActions.ScrollBy) { it(0f, headingHeight) }
        compose.waitForIdle()
        val quoteBounds = quote.getUnclippedBoundsInRoot()
        val editorBounds = compose.onNodeWithTag("document-composer-editor").getUnclippedBoundsInRoot()
        val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
        quote.performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
        val firstLineBottomDp = layouts.single().getLineBottom(0) / compose.activity.resources.displayMetrics.density
        org.junit.Assert.assertTrue("first quote line must be reachable above the field",
            quoteBounds.top >= editorBounds.top && quoteBounds.top.value + firstLineBottomDp <= editorBounds.bottom.value + 0.5f)
        compose.onNodeWithTag("document-comment-text").performScrollTo().performTextReplacement("landscape comment")
        compose.onNodeWithTag("document-add-comment").performClick()
        // Adding saves on a worker first; Compose idleness does not cover it.
        compose.waitUntil(10_000) { compose.onAllNodesWithTag("document-composer").fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithTag("artifacts-toolbar").assertExists()
    }

    private fun clippedActionLabel(layout: androidx.compose.ui.text.TextLayoutResult): Boolean =
        layout.didOverflowHeight || layout.lineCount==0 ||
            layout.getLineEnd(layout.lineCount-1)!=layout.layoutInput.text.length ||
            (0 until layout.lineCount).any { line ->
                layout.isLineEllipsized(line) || layout.getLineLeft(line)<0 ||
                    layout.getLineRight(line)>layout.size.width || layout.getLineBottom(line)>layout.size.height
            }

    @Test fun revealingAnOffscreenCommentScrollsAndSelectsTheWideRail() {
        val fixture=documentHarnessFixture(DocumentHarnessKind.Text,DocumentHarnessScene.Drafts)
        val comments=(1..30).map { fixture.device.comments.single().copy(id="rail-$it") }
        var holder:DocumentReviewController?=null
        compose.activity.installFixture { TesseraTheme(darkTheme=true) {
            val scope=androidx.compose.runtime.rememberCoroutineScope()
            val controller=androidx.compose.runtime.remember { DocumentReviewController(fixture.device.copy(comments=comments),scope,DocumentCannedExec()) }
            androidx.compose.runtime.SideEffect { holder=controller }
            androidx.compose.runtime.DisposableEffect(controller) {
                controller.commentMode(true);controller.agentCenter(true,emptyList());onDispose {}
            }
            DocumentReviewLayout(controller,wide=true) {}
        } }
        compose.waitUntil(10_000) { holder?.state?.value?.let { it.enabled && it.savedStatus!="notLoaded" }==true && compose.onAllNodesWithTag("document-review-rail").fetchSemanticsNodes().isNotEmpty() }
        repeat(2) {
            compose.onNodeWithTag("document-review-rail").performScrollToIndex(0)
            compose.onNodeWithTag("document-comment-rail-30").assertDoesNotExist()
            compose.runOnUiThread { requireNotNull(holder).reveal(comments.last()) }
            compose.waitUntil(10_000) { compose.onAllNodesWithTag("document-comment-rail-30").fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithTag("document-comment-rail-30").assertIsDisplayed().assertIsSelected()
            compose.onNodeWithTag("document-comment-list").assertDoesNotExist()
        }
    }
    @Test fun everyKindReadsWithoutAgentCenterControls(){
        for(kind in DocumentHarnessKind.entries){show(kind,DocumentHarnessScene.AgentCenterOff,chrome=true)
            compose.onNodeWithTag("document-send-review").assertDoesNotExist()
            compose.onNodeWithTag("document-comment-mode").assertDoesNotExist()
            compose.onNodeWithTag("document-review-rail").assertDoesNotExist()
            compose.onNodeWithTag("document-review-bar").assertDoesNotExist()
            compose.onNodeWithTag("document-composer").assertDoesNotExist()
        }
    }
    @Test fun tabletRailStacksAProblemAboveAWholeSend() {
        var controller:DocumentReviewController?=null
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Stale,true,onController={controller=it})
        compose.onNodeWithTag("document-review-rail").assertIsDisplayed()
        val problem=compose.onNodeWithTag("document-problem-Conflict").assertIsDisplayed().assertHasClickAction().fetchSemanticsNode().boundsInRoot
        val send=compose.onNodeWithTag("document-send-review").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        // Beside the problem, the 300 dp rail left Send a sliver and the count nothing.
        org.junit.Assert.assertTrue("problem $problem above send $send",problem.bottom<=send.top)
        compose.onNodeWithTag("document-send-review").assertWidthIsAtLeast(96.dp)
        compose.onNodeWithTag("document-count").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
        // A long agent name (r23's) no longer reaches the button: Send names only its
        // count, so it and the count stay readable beside each other.
        compose.runOnUiThread { requireNotNull(controller).agentCenter(true,listOf(
            ChangesetAgentChoice("fixture-agent","Await Tessera review payload","fixture","/fixture",true))) }
        compose.waitForIdle()
        compose.onNodeWithTag("document-count").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
        compose.onNodeWithTag("document-send-review").assertIsDisplayed().assertWidthIsAtLeast(96.dp)
            .assert(!hasText("Await Tessera review payload", substring = true)).assertTextContains("Send", substring = true)
    }
    @Test fun emptyTabletHasFoldableRail(){
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Empty,true)
        compose.onNodeWithTag("document-review-rail").assertIsDisplayed()
        compose.onNodeWithTag("document-no-comments").assertIsDisplayed()
        compose.onNodeWithTag("document-rail-toggle").performClick()
        compose.onNodeWithTag("document-review-rail").assertDoesNotExist()
        compose.onNodeWithTag("document-count").performClick()
        compose.onNodeWithTag("document-review-rail").assertIsDisplayed()
    }
    @Test fun draftsSentAndMissingAppearInPhoneList(){
        for(scene in listOf(DocumentHarnessScene.Drafts,DocumentHarnessScene.Sent,DocumentHarnessScene.Missing)){
            show(DocumentHarnessKind.Text,scene)
            compose.onNodeWithTag("document-review-rail").assertDoesNotExist()
            if(scene!=DocumentHarnessScene.Missing)compose.onNodeWithTag("document-count").performClick()
            else compose.waitUntil(15000){compose.onAllNodesWithTag("document-missing").fetchSemanticsNodes().isNotEmpty()}
            compose.onNodeWithTag("document-comment-list").assertIsDisplayed()
            if (scene == DocumentHarnessScene.Sent) {
                compose.onNodeWithTag("document-comment-fixture-comment").assertDoesNotExist()
                compose.onNodeWithTag("document-no-comments").assertDoesNotExist()
                compose.onNodeWithTag("document-earlier-fixture-comment").assertDoesNotExist()
                compose.onNodeWithTag("document-earlier-toggle").performClick()
                compose.onNodeWithTag("document-earlier-fixture-comment").assertExists()
            } else compose.onNodeWithTag("document-comment-fixture-comment").assertExists()
            if(scene==DocumentHarnessScene.Missing)compose.onNodeWithTag("document-missing").assertExists()
        }
    }
    @Test fun composerKeepsQuoteAndAddsComment(){
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Composer)
        compose.onNodeWithTag("document-composer").assertIsDisplayed()
        compose.onNodeWithTag("document-comment-text").performTextReplacement("wait one clean day")
        compose.waitUntil(15000){compose.onAllNodesWithTag("document-add-comment").fetchSemanticsNodes().any { !it.config.contains(androidx.compose.ui.semantics.SemanticsProperties.Disabled) }}
        // The composer rides the IME while it animates in, so a coordinate tap
        // can land on Cancel beside Add. Invoke Add itself.
        compose.onNodeWithTag("document-add-comment").performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.OnClick)
        compose.waitUntil(10000){compose.onAllNodesWithTag("document-composer").fetchSemanticsNodes().isEmpty()}
        compose.onNodeWithTag("document-count").performClick()
        // The list opens on the next frames; the new draft shows up there.
        compose.waitUntil(10000){compose.onAllNodesWithText("wait one clean day").fetchSemanticsNodes().isNotEmpty()}
        compose.onNodeWithText("wait one clean day").assertExists()
    }
    @Test fun backClosesComposerThenListThenAgentPicker(){
        for(wide in listOf(false,true)) {
            show(DocumentHarnessKind.Text,DocumentHarnessScene.Composer,wide)
            compose.runOnUiThread{compose.activity.onBackPressedDispatcher.onBackPressed()}
            compose.waitUntil(10000){compose.onAllNodesWithTag("document-composer").fetchSemanticsNodes().isEmpty()}
            compose.onNodeWithTag("document-count").performClick()
            compose.waitUntil(10000){compose.onAllNodesWithTag("document-comment-list").fetchSemanticsNodes().isNotEmpty()}
            compose.onNodeWithTag("document-comment-list").assertIsDisplayed()
            compose.runOnUiThread{compose.activity.onBackPressedDispatcher.onBackPressed()}
            compose.waitUntil(10000){compose.onAllNodesWithTag("document-comment-list").fetchSemanticsNodes().isEmpty()}
            compose.onNodeWithTag("document-send-review").assertIsDisplayed()
            if(wide)compose.onNodeWithTag("document-review-rail").assertIsDisplayed()
            compose.onNodeWithTag("document-send-review").performClick()
            compose.onNodeWithTag("document-send-sheet").assertIsDisplayed()
            compose.onNodeWithTag("document-send-agent-picker").performClick()
            compose.onNodeWithTag("document-send-agent-menu").assertIsDisplayed()
            compose.onNode(hasText("lead") and hasAnyAncestor(hasTestTag("document-send-agent-menu"))).assertIsDisplayed()
            // A popup owns another window; use real Back rather than bypassing it
            // through the activity dispatcher (which would close the send sheet).
            // sendKeyDownUpSync supplies uptime timestamps and a keyboard source;
            // raw KeyEvent(action, code) events have time zero and can be dropped.
            androidx.test.platform.app.InstrumentationRegistry.getInstrumentation()
                .sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
            compose.waitUntil(10000){compose.onAllNodesWithTag("document-send-agent-menu").fetchSemanticsNodes().isEmpty()}
            compose.onNodeWithTag("document-send-agent-menu").assertDoesNotExist()
            compose.onNodeWithTag("document-send-sheet").assertIsDisplayed()
            compose.runOnUiThread{compose.activity.onBackPressedDispatcher.onBackPressed()}
            compose.waitUntil(10000){compose.onAllNodesWithTag("document-send-sheet").fetchSemanticsNodes().isEmpty()}
            compose.onNodeWithTag("document-send-review").assertIsDisplayed()
        }
    }
    @Test fun sendAndFailureSheetsShowTheCorePreview(){
        for(scene in listOf(DocumentHarnessScene.Send,DocumentHarnessScene.Failure)){
            show(DocumentHarnessKind.Text,scene)
            if(scene==DocumentHarnessScene.Failure)compose.onNodeWithTag("document-send-error").assertExists()
            compose.onNodeWithTag("document-preview").assertDoesNotExist()
            val ready = hasTestTag("document-preview-row") and isEnabled()
            compose.waitUntil(15_000) { compose.onAllNodes(ready).fetchSemanticsNodes().isNotEmpty() }
            val activity = compose.activity
            val count = activity.resources.getQuantityString(R.plurals.document_chrome_count, 1, 1)
            val label = activity.getString(R.string.review_preview)
            compose.onNode(ready).performScrollTo().assertHeightIsAtLeast(48.dp)
                .assertContentDescriptionEquals(activity.getString(R.string.review_preview_description, label, count)).performClick()
            compose.onNodeWithTag("document-preview").assertTextContains("Document review",substring=true)
            // Preview owns a window, so Back must go to the focused window.
            val instrumentation = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation()
            instrumentation.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
            compose.onNodeWithTag("document-preview").assertDoesNotExist()
            compose.onNodeWithTag("document-send-sheet").assertIsDisplayed()
        }
    }
    // Peer r9: a review saved from another device first (exit 3) reloads the comments into
    // the open send sheet, which must say the host review changed, not "Could not update".
    @Test fun aConcurrentHostSaveSaysTheReviewChangedInTheSendSheet(){
        var review:DocumentReviewController?=null
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Stale,onController={review=it})
        compose.waitUntil(15000){review?.state?.value?.let{it.stale && !it.busy}==true}
        // The chrome says the comments reloaded and leads back to Send; the page did not change.
        compose.onNodeWithTag("document-problem-Changed").assertDoesNotExist()
        compose.onNodeWithTag("document-problem-Conflict").assertIsEnabled().performClick()
        compose.waitUntil(15000){compose.onAllNodesWithTag("document-send-sheet").fetchSemanticsNodes().isNotEmpty()}
        compose.onNodeWithTag("document-send-error").assertTextEquals(compose.activity.getString(R.string.document_stale))
    }
    @Test fun htmlElementMarkIsExplicitAndBackAndEscapeDisarmIt(){
        for (wide in listOf(false, true)) {
            var review: DocumentReviewController? = null
            compose.activity.installFixture { TesseraTheme(darkTheme=true) {
                // A new width is a fresh scene; the preceding iteration switched its mode off.
                key(wide) { DocumentReviewHarness(DocumentHarnessKind.Html, DocumentHarnessScene.Mark, wide=wide,
                    onController={review=it}, browserChrome=true) }
            } }
            compose.waitUntil(15000){compose.onAllNodesWithTag("document-comment-mode").fetchSemanticsNodes().isNotEmpty() && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty() && review?.state?.value?.ready==true}
            compose.runOnIdle { org.junit.Assert.assertFalse(requireNotNull(review).state.value.mark) }
            compose.onNodeWithTag("document-mark-element").assertIsOff()
                .assertContentDescriptionEquals(compose.activity.getString(R.string.document_mark_element)).performClick()
            compose.onNodeWithTag("document-mark-element").assertIsOn()
            compose.onNodeWithTag("document-count").assertTextContains(compose.activity.getString(R.string.document_mark_element_hint))
            compose.onNodeWithTag("document-mark-element").performClick().assertIsOff()
            compose.onNodeWithTag("document-mark-element").performClick().assertIsOn()
            compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
            compose.onNodeWithTag("document-mark-element").assertIsOff()
            compose.onNodeWithTag("document-review-bar").assertIsDisplayed()
            compose.onNodeWithTag("document-mark-element").performClick().assertIsOn()
            // A keyboard's Esc goes to whatever holds focus, and after the
            // mark button nothing in the page does (H-09).
            androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_ESCAPE)
            compose.waitUntil(5000) { review?.state?.value?.mark == false }
            compose.onNodeWithTag("document-mark-element").assertIsOff()
            compose.onNodeWithTag("document-mark-element").performClick().assertIsOn()
            // A page that holds focus takes Esc itself.
            compose.runOnUiThread {
                fun reviewView(view: android.view.View): com.bambouville.tessera.feature.artifacts.viewers.DocumentReviewWebView? = when (view) {
                    is com.bambouville.tessera.feature.artifacts.viewers.DocumentReviewWebView -> view
                    is android.view.ViewGroup -> (0 until view.childCount).firstNotNullOfOrNull { reviewView(view.getChildAt(it)) }
                    else -> null
                }
                val web = requireNotNull(reviewView(compose.activity.window.decorView))
                for (action in listOf(android.view.KeyEvent.ACTION_DOWN, android.view.KeyEvent.ACTION_UP))
                    org.junit.Assert.assertTrue(web.dispatchKeyEvent(android.view.KeyEvent(action, android.view.KeyEvent.KEYCODE_ESCAPE)))
                org.junit.Assert.assertFalse(requireNotNull(review).state.value.mark)
            }
            compose.onNodeWithTag("document-mark-element").assertIsOff()
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.onNodeWithTag("document-review-bar").assertDoesNotExist()
            if (wide) compose.onNodeWithTag("artifacts-toolbar").assertIsDisplayed()
            else compose.onNodeWithTag("artifacts-bottom-toolbar").assertIsDisplayed()
            compose.runOnIdle { org.junit.Assert.assertFalse(requireNotNull(review).state.value.mark) }
        }
    }
    @Test fun hostMergeOfflineLoadFailureAndPendingRecoveryAreVisible(){
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Loaded,true)
        compose.onNodeWithTag("document-comment-fixture-comment").assertExists()
        val rail = compose.onNodeWithTag("document-review-rail")
        rail.performScrollToNode(hasTestTag("document-earlier-toggle"))
        val toggle = compose.onNodeWithTag("document-earlier-toggle")
        val activity = compose.activity
        toggle.assertTextEquals(activity.getString(R.string.document_earlier_comments, 2))
            .assertHeightIsAtLeast(48.dp).assertHasClickAction()
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Button))
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, activity.getString(R.string.changeset_folder_collapsed)))
        compose.onNodeWithTag("document-earlier-fixture-sent").assertDoesNotExist()
        compose.onNodeWithTag("document-earlier-fixture-saved").assertDoesNotExist()
        toggle.performClick().assert(SemanticsMatcher.expectValue(
            SemanticsProperties.StateDescription, activity.getString(R.string.changeset_folder_expanded)))
        rail.performScrollToNode(hasTestTag("document-earlier-fixture-saved"))
        compose.onNodeWithTag("document-earlier-fixture-saved").assertExists()
        rail.performScrollToNode(hasTestTag("document-earlier-toggle"))
        toggle.performClick()
        compose.onNodeWithTag("document-earlier-fixture-saved").assertDoesNotExist()
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Offline)
        compose.onNodeWithTag("document-count").performClick()
        compose.onNodeWithTag("document-load-pending").assertExists()
        show(DocumentHarnessKind.Text,DocumentHarnessScene.LoadFailure)
        compose.onNodeWithTag("document-count").performClick()
        compose.onNodeWithTag("document-load-failure").assertIsDisplayed()
        show(DocumentHarnessKind.Text,DocumentHarnessScene.PendingDelivery)
        compose.onNodeWithTag("document-problem-PendingDelivery").performClick()
        compose.onNodeWithTag("document-comment-list").assertIsDisplayed()
        compose.onNodeWithTag("document-list-send-review").assertIsNotEnabled()
        compose.onNodeWithTag("document-it-arrived").performClick()
        compose.waitUntil(10000){compose.onAllNodesWithTag("document-pending-delivery").fetchSemanticsNodes().isEmpty()}
        // Acceptance closes recovery, as before. The compact bar now owns send.
        compose.onNodeWithTag("document-send-review").assertIsDisplayed().assertIsEnabled()
        compose.onNodeWithTag("document-count").performClick()
        compose.onNodeWithTag("document-comment-list").assertIsDisplayed()
        compose.onNodeWithTag("document-list-send-review").assertIsEnabled()
        compose.onNodeWithTag("document-earlier-toggle").performClick()
        compose.onNodeWithTag("document-earlier-fixture-sent").assertExists()
    }
    @Test fun forwardedCaptureEnablesSaveAndComparisonAndOfflineKeepsDrafts() {
        show(DocumentHarnessKind.Forwarded,DocumentHarnessScene.Send)
        compose.onNodeWithTag("document-copy").assertIsEnabled()
        compose.onNodeWithTag("document-confirm-send").assertIsEnabled()
        compose.onNodeWithTag("document-bytes-unavailable").assertDoesNotExist()
        show(DocumentHarnessKind.Forwarded,DocumentHarnessScene.Comparison)
        compose.onNodeWithTag("document-changes-sheet").assertExists()
        show(DocumentHarnessKind.Forwarded,DocumentHarnessScene.Offline)
        compose.onNodeWithTag("document-problem-Unreadable").assertExists()
        compose.onNodeWithTag("document-count").performClick()
        compose.onNodeWithTag("document-bytes-unavailable").assertExists()
        compose.onNodeWithTag("document-list-send-review").assertIsNotEnabled()
        compose.onNodeWithTag("document-comment-fixture-comment").assertExists()
    }
    @Test fun overallNotePreviewUpdatesAfterTypingAndThenEnablesDelivery(){
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Send)
        compose.onNodeWithTag("document-overall-note").performTextReplacement("check the account rule")
        val ready = hasTestTag("document-preview-row") and isEnabled()
        compose.waitUntil(10_000) { compose.onAllNodes(ready).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(ready).performScrollTo().performClick()
        compose.onNodeWithTag("document-preview").assertTextContains("check the account rule",substring=true)
        compose.onNodeWithContentDescription(compose.activity.getString(R.string.artifacts_close)).performClick()
        compose.onNodeWithTag("document-copy").assertIsEnabled()
        compose.onNodeWithTag("document-confirm-send").assertIsEnabled()
        compose.onNodeWithTag("document-overall-note").performScrollTo().performTextClearance()
        val canSend = hasTestTag("document-confirm-send") and isEnabled()
        compose.waitUntil(10_000) { compose.onAllNodes(canSend).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("document-copy").assertIsEnabled()
    }

    @Test fun earlierOnlyReviewStartsWithAnEmptyNoteAndRequiresNewContent() {
        show(DocumentHarnessKind.Text, DocumentHarnessScene.Sent)
        val activity = compose.activity
        compose.onNodeWithTag("document-send-review")
            .assertTextEquals(activity.getString(R.string.review_send_with_count, 0)).assertIsEnabled().performClick()
        val note = compose.onNodeWithTag("document-overall-note")
        val empty = SemanticsMatcher.expectValue(SemanticsProperties.EditableText, AnnotatedString(""))
        note.assert(empty)
        compose.onNodeWithText(activity.getString(R.string.document_nothing_to_send)).performScrollTo().assertIsDisplayed()
        compose.onNodeWithTag("document-copy").assertIsNotEnabled()
        compose.onNodeWithTag("document-confirm-send").assertIsNotEnabled()
        note.performScrollTo().performTextReplacement("New note without a comment")
        val canSend = hasTestTag("document-confirm-send") and isEnabled()
        compose.waitUntil(10_000) { compose.onAllNodes(canSend).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("document-copy").assertIsEnabled()
        note.performTextClearance()
        compose.onNodeWithTag("document-copy").assertIsNotEnabled()
        compose.onNodeWithTag("document-confirm-send").assertIsNotEnabled()
    }

    @Test fun mixedReviewPreviewCountsAndShowsOnlyDraftsWithAnEmptyNote() {
        show(DocumentHarnessKind.Text, DocumentHarnessScene.Loaded)
        val activity = compose.activity
        compose.onNodeWithTag("document-send-review")
            .assertTextEquals(activity.getString(R.string.review_send_with_count, 1)).performClick()
        compose.onNodeWithTag("document-overall-note").assert(
            SemanticsMatcher.expectValue(SemanticsProperties.EditableText, AnnotatedString("")))
        val ready = hasTestTag("document-preview-row") and isEnabled()
        compose.waitUntil(10_000) { compose.onAllNodes(ready).fetchSemanticsNodes().isNotEmpty() }
        val count = activity.resources.getQuantityString(R.plurals.document_chrome_count, 1, 1)
        compose.onNode(ready).performScrollTo()
            .assertContentDescriptionEquals(activity.getString(R.string.review_preview_description, activity.getString(R.string.review_preview), count))
            .performClick()
        compose.onNodeWithTag("document-preview").assertTextContains("Count by account before falling back", substring = true)
        for (earlier in listOf("Check the fallback before rollout.", "Keep the account key through retries.", "Earlier host note.")) {
            compose.onNode(hasTestTag("document-preview") and hasText(earlier, substring = true)).assertDoesNotExist()
        }
    }
    @Test fun sendSizeFailureKeepsCopyEnabledUntilItsOwnDocumentIsTooLarge(){
        val fixture=documentHarnessFixture(DocumentHarnessKind.Text,DocumentHarnessScene.Drafts)
        val drafts=fixture.device.copy(comments=(1..3).map { fixture.device.comments.single().copy(id="large-$it",text="x".repeat(16384)) })
        val hostReview=SharedDocumentReview.prepareSave(drafts.copy(comments=emptyList()),
            savedStatus="none",savedAt="2100-01-01T00:00:00Z")
        val savedReview=documentHarnessSavedReview(hostReview,fixture.bytes)
        var low=0;var high=16384
        while(low<high) {
            val middle=(low+high+1)/2
            val fits=try {
                SharedDocumentReview.prepareSave(drafts,savedReview,"loaded","2100-01-01T00:00:00.001Z",summary="n".repeat(middle));true
            } catch (_: Exception) { false }
            if(fits) low=middle else high=middle-1
        }
        for(wide in listOf(false,true)) {
            var holder:DocumentReviewController?=null
            // installFixture replaces a lambda in the same composition. A new
            // layout case needs a fresh controller and its setup effect, rather
            // than the previous case's final "short note" and cleared size error.
            compose.activity.installFixture { TesseraTheme(darkTheme=true) { key(wide) {
                val scope=androidx.compose.runtime.rememberCoroutineScope()
                val controller=androidx.compose.runtime.remember {
                    DocumentReviewController(drafts,scope,DocumentCannedExec().apply { saved=savedReview;source=fixture.bytes })
                }
                androidx.compose.runtime.SideEffect { holder=controller }
                androidx.compose.runtime.LaunchedEffect(controller) {
                    controller.agentCenter(true,listOf(ChangesetAgentChoice("a","r".repeat(256),"fixture","/fixture",false)))
                    controller.refresh(DocumentReviewSnapshot(drafts.document,fixture.bytes))
                    controller.overall("n".repeat(low))
                    controller.sheet(DocumentReviewSheet.Send)
                }
                DocumentReviewLayout(controller,wide=wide) {}
            } } }
            compose.waitUntil(15_000) {
                holder?.state?.value?.let { it.ready && it.savedStatus == "loaded" && it.agentId == "a" && it.saveTooLarge } == true &&
                    compose.onAllNodesWithTag("document-copy").fetchSemanticsNodes()
                        .any { !it.config.contains(androidx.compose.ui.semantics.SemanticsProperties.Disabled) }
            }
            compose.runOnIdle {
                org.junit.Assert.assertFalse("saved review must load before sizing", requireNotNull(holder).state.value.loadFailure)
                org.junit.Assert.assertEquals("n".repeat(low), requireNotNull(holder).state.value.summary)
            }
            compose.onNodeWithTag("document-copy").assertIsEnabled()
            compose.onNodeWithTag("document-confirm-send").assertIsNotEnabled()
            compose.onNodeWithTag("document-preview-row").assertIsNotEnabled()
            compose.onNodeWithText(compose.activity.getString(R.string.changeset_review_too_large)).performScrollTo().assertIsDisplayed()
            compose.runOnUiThread { requireNotNull(holder).overall("n".repeat(low+1)) }
            compose.waitUntil(10_000) {
                compose.onAllNodesWithTag("document-copy").fetchSemanticsNodes()
                    .all { it.config.contains(androidx.compose.ui.semantics.SemanticsProperties.Disabled) }
            }
            // Wait beyond the debounce: Copy must remain disabled after its own failed check.
            compose.mainClock.advanceTimeBy(500)
            compose.waitForIdle()
            compose.onNodeWithTag("document-copy").assertIsNotEnabled()
            compose.onNodeWithTag("document-confirm-send").assertIsNotEnabled()
            compose.runOnIdle { org.junit.Assert.assertTrue(requireNotNull(holder).state.value.saveTooLarge) }
            compose.runOnUiThread { requireNotNull(holder).overall("short note") }
            compose.waitUntil(10_000) {
                listOf("document-copy","document-confirm-send").all { tag ->
                    compose.onAllNodesWithTag(tag).fetchSemanticsNodes()
                        .any { !it.config.contains(androidx.compose.ui.semantics.SemanticsProperties.Disabled) }
                }
            }
            compose.onNodeWithTag("document-copy").assertIsEnabled()
            compose.runOnIdle { org.junit.Assert.assertFalse(requireNotNull(holder).state.value.saveTooLarge) }
        }
    }
    @Test fun draftDeleteIsAccessibleOnPhoneAndTabletWhileSavedCardsHaveNoDelete(){
        for(wide in listOf(false,true)) {
            show(DocumentHarnessKind.Text,DocumentHarnessScene.Drafts,wide)
            if(!wide)compose.onNodeWithTag("document-count").performClick()
            // Delete is in the draft card's long-press menu and its accessibility action.
            compose.onNodeWithTag("document-comment-fixture-comment")
                .assert(SemanticsMatcher.keyIsDefined(androidx.compose.ui.semantics.SemanticsActions.CustomActions))
                .assertHeightIsAtLeast(48.dp).performTouchInput { longClick() }
            compose.onNodeWithTag("document-delete-1").assertContentDescriptionEquals("Delete draft comment 1").assertHeightIsAtLeast(48.dp).performClick()
            compose.waitUntil(10000){compose.onAllNodesWithTag("document-comment-fixture-comment").fetchSemanticsNodes().isEmpty()}
            compose.onNodeWithTag("document-comment-fixture-comment").assertDoesNotExist()
            show(DocumentHarnessKind.Text,DocumentHarnessScene.Sent,wide)
            if(!wide)compose.onNodeWithTag("document-count").performClick()
            compose.onNodeWithTag("document-earlier-toggle").performClick()
            val earlier = hasTestTag("document-earlier-fixture-comment")
            compose.onNode(earlier).assertExists().assertHasNoClickAction()
                .assert(SemanticsMatcher.keyNotDefined(SemanticsActions.CustomActions))
            val savedStatus = compose.activity.getString(R.string.document_sent_agent, documentReviewClock("2026-11-15T10:12:00Z"), "lead")
            compose.onNode(hasText(savedStatus) and hasAnyAncestor(earlier), useUnmergedTree = true).assertExists()
            compose.onNode(hasText("1") and hasAnyAncestor(earlier), useUnmergedTree = true).assertDoesNotExist()
            compose.onNodeWithTag("document-delete-1").assertDoesNotExist()
        }
    }
    @Test fun barCountsOnlyDrafts(){
        for((scene,label) in listOf(DocumentHarnessScene.Empty to "No comments",DocumentHarnessScene.Sent to "No comments",DocumentHarnessScene.Loaded to "1 comment")) {
            show(DocumentHarnessKind.Text,scene)
            compose.onNodeWithTag("document-count").assertTextEquals(label)
        }
    }
    @Test fun refusedRetryRetainsBothRecoveryChoicesAndLimitKeepsComposer(){
        var review: DocumentReviewController? = null
        show(DocumentHarnessKind.Text,DocumentHarnessScene.RetryRefused,onController={review=it})
        compose.runOnIdle {
            val state = requireNotNull(review).state.value
            org.junit.Assert.assertTrue(state.retryRefused)
            org.junit.Assert.assertTrue(state.unconfirmed)
            org.junit.Assert.assertFalse(state.busy)
        }
        compose.onNodeWithTag("document-problem-PendingDelivery").assertIsEnabled().performClick()
        compose.onNodeWithTag("document-comment-list").assertIsDisplayed()
        val list = hasAnyAncestor(hasTestTag("document-comment-list"))
        compose.waitUntil(10000){compose.onAllNodes(hasTestTag("document-it-arrived") and list and isEnabled()).fetchSemanticsNodes().isNotEmpty()}
        compose.onNode(hasTestTag("document-it-arrived") and list).assertIsDisplayed().assertIsEnabled()
        compose.onNode(hasTestTag("document-send-again") and list).assertIsDisplayed().assertIsEnabled().performClick()
        compose.waitUntil(10000){compose.onAllNodes(hasTestTag("document-review-error") and list).fetchSemanticsNodes().any {
            it.config.getOrElse(androidx.compose.ui.semantics.SemanticsProperties.Text) { emptyList() }.any { text -> text.text.contains("The retry was not sent") }
        }}
        compose.waitUntil(10000){compose.onAllNodes(hasTestTag("document-send-again") and list and isEnabled()).fetchSemanticsNodes().isNotEmpty()}
        compose.onNode(hasTestTag("document-it-arrived") and list).assertIsDisplayed().assertIsEnabled()
        compose.onNode(hasTestTag("document-send-again") and list).assertIsDisplayed().assertIsEnabled()
        compose.onNode(hasTestTag("document-review-error") and list).assertTextContains("The retry was not sent; the earlier delivery is still uncertain")
        compose.onNodeWithTag("document-it-arrived").performClick()
        compose.waitUntil(10000){compose.onAllNodesWithTag("document-pending-delivery").fetchSemanticsNodes().isEmpty()}
        compose.onNodeWithTag("document-pending-delivery").assertDoesNotExist()
        show(DocumentHarnessKind.Text,DocumentHarnessScene.Limit)
        compose.onNodeWithTag("document-composer").assertExists()
        compose.onNodeWithTag("document-composer-error").assertTextContains("This review is too large to save; send or remove comments first")
    }

}
