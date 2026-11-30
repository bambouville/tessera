package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.SharedArtifactTab
import com.bambouville.tessera.core.bridge.SharedArtifactsKind
import com.bambouville.tessera.core.bridge.SharedArtifactsTarget
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Chrome at phone width using the shared URL policy; no WebView, network or repository. */
@RunWith(AndroidJUnit4::class)
class ArtifactExternalChromeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()

    @Test fun externalLoopbackHidesBrowserWhileKeepingOtherTabActions() {
        val url = "http://localhost:3000/"
        val content = ArtifactContent.ExternalPage(url)
        val tab = SharedArtifactTab("e", "host", "build", SharedArtifactsTarget.Web(url), SharedArtifactsKind.Pages,
            "loopback", "terminalLink", null, 1, 1, false, null, false, null)
        compose.activityRule.scenario.onActivity { activity -> activity.installFixture {
            TesseraTheme { Column(Modifier.requiredWidth(320.dp)) {
                ArtifactTabMenu(tab, false, null, {}, {}, {}, {}, {}, {},
                    hideBrowser = artifactTabHidesBrowser(content, url))
            } }
        } }
        compose.onNodeWithTag("artifacts-tab-menu").performClick()
        compose.onNodeWithTag("artifacts-menu-browser").assertDoesNotExist()
        compose.onNodeWithTag("artifacts-menu-copy").assertIsDisplayed()
        compose.onNodeWithTag("artifacts-menu-pin").assertIsDisplayed()
    }

    @Test fun realAddressExternalHttpLabelAndBrowserMenuFitAtPhoneWidth() {
        val url = "http://example.test/article?q=1#two"
        val content = ArtifactContent.ExternalPage(url)
        val tab = SharedArtifactTab("e", "host", "build", SharedArtifactsTarget.Web(url), SharedArtifactsKind.Pages,
            "a long external page title", "terminalLink", null, 1, 1, false, null, false, null)
        var openedBrowser = false
        compose.activityRule.scenario.onActivity { activity -> activity.installFixture {
            var editing by androidx.compose.runtime.remember { androidx.compose.runtime.mutableStateOf<androidx.compose.ui.text.input.TextFieldValue?>(null) }
            TesseraTheme { Column(Modifier.requiredWidth(320.dp)) {
                ArtifactAddressBar(tab, url, live = false, editing = editing, onEdit = { editing = it }, onCancel = { editing = null }, onSubmit = {})
                ArtifactTabMenu(tab, false, null, {}, {}, {}, {}, {}, { openedBrowser = true },
                    hideBrowser = artifactTabHidesBrowser(content, url))
            } }
        } }
        val label = compose.activity.getString(R.string.artifacts_external_not_secure)
        val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
        compose.onNodeWithText(label, useUnmergedTree = true).assertIsDisplayed().performSemanticsAction(
            androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
        val layout = layouts.single()
        // Compare glyph bounds: GetTextLayoutResult can rebuild MultiParagraph at
        // the previous max width while retaining the intrinsic drawn layout size.
        assertTrue("the full HTTP warning must fit", !layout.didOverflowHeight && layout.lineCount > 0 &&
            layout.getLineEnd(layout.lineCount - 1) == label.length &&
            (0 until layout.lineCount).all { line -> !layout.isLineEllipsized(line) &&
                layout.getLineLeft(line) >= 0 && layout.getLineRight(line) <= layout.size.width &&
                layout.getLineBottom(line) <= layout.size.height })
        // The compact pill shows a title and status. The full URL appears on edit.
        compose.onNodeWithText(tab.title, useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("artifacts-address").performClick()
        compose.onNodeWithTag("artifacts-address-field").assertIsDisplayed().assertTextEquals(url)
        compose.onNodeWithTag("artifacts-address-cancel").performClick()
        compose.onNodeWithText(label, useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("artifacts-tab-menu").performClick()
        compose.onNodeWithTag("artifacts-menu-browser").assertIsDisplayed().performClick()
        compose.runOnIdle { assertTrue(openedBrowser) }
    }

    @Test fun forwardedLoopbackKeepsBrowserAndOtherTabActionsAtPhoneWidth() {
        val url = "http://127.0.0.1:43123/"
        val content = ArtifactContent.ForwardedPage(url, "preview", true)
        val tab = SharedArtifactTab("f", "host", "build", SharedArtifactsTarget.Page("http", 3000, "/"), SharedArtifactsKind.Pages,
            "forwarded page", "terminalLink", null, 1, 1, false, null, false, null)
        var openedBrowser = false
        compose.activityRule.scenario.onActivity { activity -> activity.installFixture {
            TesseraTheme { Column(Modifier.requiredWidth(320.dp)) {
                ArtifactTabMenu(tab, false, null, {}, {}, {}, {}, {}, { openedBrowser = true },
                    hideBrowser = artifactTabHidesBrowser(content, url))
            } }
        } }
        compose.onNodeWithTag("artifacts-tab-menu").performClick()
        compose.onNodeWithTag("artifacts-menu-copy").assertIsDisplayed()
        compose.onNodeWithTag("artifacts-menu-pin").assertIsDisplayed()
        compose.onNodeWithTag("artifacts-menu-browser").assertIsDisplayed().performClick()
        compose.runOnIdle { assertTrue(openedBrowser) }
    }
}
