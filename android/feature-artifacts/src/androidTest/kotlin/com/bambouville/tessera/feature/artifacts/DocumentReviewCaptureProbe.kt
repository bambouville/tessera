package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraTheme
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DocumentReviewCaptureProbe {
    @get:Rule val compose=createAndroidComposeRule<ArtifactsFixtureActivity>()
    /** Run on a portrait phone and landscape tablet; all pixels use the production chrome. */
    @Test fun captureApprovedCompactBrowserChrome() {
        val automation=InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-chrome-042").close()
        val device=if(compose.activity.resources.configuration.smallestScreenWidthDp >= 600) "tablet-landscape" else "phone-portrait"
        fun capture(name:String) {
            // Idle Compose is not yet on screen: screencap would show the previous frame.
            compose.waitForIdle();android.os.SystemClock.sleep(900);compose.waitForIdle()
            automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-chrome-042/$device-$name.png")
                .let { android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use { stream -> stream.readBytes() } }
        }
        for(kind in listOf(DocumentHarnessKind.Html,DocumentHarnessKind.Markdown)) {
            compose.activity.installFixture { TesseraTheme(darkTheme=true) {
                key(kind) { DocumentReviewHarness(kind,DocumentHarnessScene.Drafts,Modifier.fillMaxSize().safeDrawingPadding(),browserChrome=true,startCommenting=false) }
            } }
            compose.waitUntil(15000){compose.onAllNodesWithTag("document-comment-mode").fetchSemanticsNodes().isNotEmpty() && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
            capture("01-${kind.name.lowercase()}-mode-off-badge")
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.waitUntil(15000){compose.onAllNodesWithTag("document-review-bar").fetchSemanticsNodes().isNotEmpty()}
            capture("02-${kind.name.lowercase()}-mode-on-06-rail-on-tablet")
            compose.onNodeWithTag("document-comment-mode").performClick()
            compose.onNodeWithTag("artifacts-address").performClick()
            compose.onNodeWithTag("artifacts-address-field").assertExists()
            capture("04-${kind.name.lowercase()}-address-selected-suggestions")
            compose.onNodeWithTag("artifacts-address-cancel").performClick()
            compose.onNodeWithTag("artifacts-tab-menu").performClick()
            compose.onNodeWithTag("artifacts-tab-menu-footnote").assertExists()
            capture("04-${kind.name.lowercase()}-tab-menu-footnote")
        }
        for(scene in listOf(DocumentHarnessScene.Offline,DocumentHarnessScene.LoadFailure,DocumentHarnessScene.PendingDelivery,DocumentHarnessScene.Stale)) {
            compose.activity.installFixture { TesseraTheme(darkTheme=true) {
                key(scene) { DocumentReviewHarness(DocumentHarnessKind.Text,scene,Modifier.fillMaxSize().safeDrawingPadding(),browserChrome=true) }
            } }
            compose.waitUntil(15000){compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty() && compose.onAllNodesWithTag("document-review-bar").fetchSemanticsNodes().isNotEmpty()}
            capture("03-problem-${scene.name.lowercase()}")
            compose.onNodeWithTag("document-comment-mode").performClick()
            capture("03-${scene.name.lowercase()}-off-problem-dot")
        }
    }

    @Test fun captureEveryKindStateAndTheme(){
        val automation=InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-document-review").close()
        val missing=mutableListOf<String>();var captures=0
        for(dark in listOf(true,false))for(kind in DocumentHarnessKind.entries)for(scene in DocumentHarnessScene.entries){
            compose.runOnUiThread {
                val bar=if(dark)androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT) else androidx.activity.SystemBarStyle.light(android.graphics.Color.TRANSPARENT,android.graphics.Color.TRANSPARENT)
                compose.activity.enableEdgeToEdge(statusBarStyle=bar,navigationBarStyle=bar)
                compose.activity.window.isNavigationBarContrastEnforced=false
            }
            compose.activity.installFixture{TesseraTheme(darkTheme=dark){key(dark,kind,scene){DocumentReviewHarness(kind,scene,Modifier.fillMaxSize().background(LocalTesseraTokens.current.bg).safeDrawingPadding())}}}
            val tag=when(scene){DocumentHarnessScene.Missing->"document-missing";DocumentHarnessScene.Composer->"document-composer";DocumentHarnessScene.Send,DocumentHarnessScene.Failure->"document-send-sheet";DocumentHarnessScene.Offline->"document-load-pending";DocumentHarnessScene.LoadFailure->"document-load-failure";DocumentHarnessScene.Stale->"document-stale";DocumentHarnessScene.PendingDelivery,DocumentHarnessScene.RetryRefused->"document-pending-delivery";DocumentHarnessScene.Limit->"document-composer-error";DocumentHarnessScene.Comparison->"document-changes-sheet";else->"document-review"}
            if (scene in listOf(DocumentHarnessScene.Offline, DocumentHarnessScene.LoadFailure, DocumentHarnessScene.Stale, DocumentHarnessScene.PendingDelivery, DocumentHarnessScene.RetryRefused)) {
                compose.waitUntil(15000){compose.onAllNodesWithTag("document-count").fetchSemanticsNodes().isNotEmpty() && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
                compose.onNodeWithTag("document-count").performClick()
            }
            try{compose.waitUntil(15000){compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}}
            catch(_:ComposeTimeoutException){missing+="$kind-$scene-$dark";continue}
            if(scene==DocumentHarnessScene.RetryRefused) {
                compose.onNode(hasTestTag("document-it-arrived") and hasAnyAncestor(hasTestTag("document-comment-list"))).assertIsDisplayed()
                compose.onNode(hasTestTag("document-send-again") and hasAnyAncestor(hasTestTag("document-comment-list"))).assertIsDisplayed()
                compose.onNode(hasTestTag("document-review-error") and hasAnyAncestor(hasTestTag("document-comment-list")))
                    .assertTextContains("The retry was not sent; the earlier delivery is still uncertain")
            }
            if(scene==DocumentHarnessScene.Limit)compose.onNodeWithTag("document-composer").assertExists()
            if(scene==DocumentHarnessScene.Send || scene==DocumentHarnessScene.Failure) {
                // The core preview opens in its own window from this row; it is enabled once prepared.
                compose.waitUntil(15000){compose.onAllNodes(hasTestTag("document-preview-row") and isEnabled()).fetchSemanticsNodes().isNotEmpty()}
                compose.onAllNodesWithText("lead").onFirst().assertExists()
            }
            if(kind==DocumentHarnessKind.Forwarded && scene==DocumentHarnessScene.Send) {
                compose.onNodeWithTag("document-copy").assertIsEnabled()
                compose.onNodeWithTag("document-confirm-send").assertIsEnabled()
            }
            if(kind==DocumentHarnessKind.Forwarded && scene==DocumentHarnessScene.Offline) {
                // Wide layouts also retain the rail behind the comments sheet.
                compose.onNode(hasTestTag("document-bytes-unavailable") and hasAnyAncestor(hasTestTag("document-comment-list")))
                    .assertIsDisplayed().assertTextEquals(compose.activity.getString(R.string.document_bytes_unavailable))
            }
            compose.waitForIdle();android.os.SystemClock.sleep(900);compose.waitForIdle()
            val name="${kind.name.lowercase()}-${scene.name.lowercase()}-${if(dark)"dark"else"light"}"
            if(kind in listOf(DocumentHarnessKind.Markdown,DocumentHarnessKind.Html,DocumentHarnessKind.Forwarded) &&
                scene in listOf(DocumentHarnessScene.Drafts,DocumentHarnessScene.Sent,DocumentHarnessScene.Composer,
                    DocumentHarnessScene.Send,DocumentHarnessScene.Loaded)) {
                var geometry:JSONObject?=null
                compose.waitUntil(10000) {
                    val result=CompletableFuture<JSONObject?>()
                    compose.runOnUiThread { documentReviewPageMarkerGeometry(compose.activity.window.decorView) { result.complete(it) } }
                    geometry=result.get(5,TimeUnit.SECONDS)
                    if (scene == DocumentHarnessScene.Sent) geometry?.optInt("count") == 0 else geometry?.optString("title") == "1"
                }
                if (scene != DocumentHarnessScene.Sent) assertDocumentReviewPageMarkerGeometry(name,requireNotNull(geometry))
            }
            if (scene in listOf(DocumentHarnessScene.Sent, DocumentHarnessScene.Loaded)) {
                val toggle = hasTestTag("document-earlier-toggle")
                val firstEarlier = hasTestTag(if (scene == DocumentHarnessScene.Sent) "document-earlier-fixture-comment" else "document-earlier-fixture-sent")
                val rail = compose.onNodeWithTag("document-review-rail")
                val wide = compose.onAllNodesWithTag("document-review-rail").fetchSemanticsNodes().isNotEmpty()
                if (wide) rail.performScrollToNode(toggle) else compose.onNodeWithTag("document-count").performClick()
                compose.onNode(firstEarlier).assertDoesNotExist()
                compose.onNode(toggle).assertHeightIsAtLeast(48.dp).performClick()
                if (wide) rail.performScrollToNode(firstEarlier)
                compose.onNode(firstEarlier).assertIsDisplayed()
                compose.waitForIdle();android.os.SystemClock.sleep(900);compose.waitForIdle()
            }
            automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-document-review/$name.png").let{android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use{stream->stream.readBytes()}}
            captures++
        }
        assertEquals("missing states: $missing",emptyList<String>(),missing)
        assertEquals(DocumentHarnessKind.entries.size*DocumentHarnessScene.entries.size*2,captures)
    }
}
