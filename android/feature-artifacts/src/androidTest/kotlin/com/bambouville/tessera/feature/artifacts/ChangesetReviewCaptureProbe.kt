package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.*
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Visual evidence only: renders every canned change-set scene in both themes and
 * screencaps it into /sdcard/Pictures/tessera-changeset for the runtime gate to pull.
 * Every byte comes from [ChangesetCannedExec]; nothing reaches a host.
 */
@RunWith(AndroidJUnit4::class)
class ChangesetReviewCaptureProbe {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()

    @Test fun captureWideReviewControlsAndInlineComment() {
        val configuration = compose.activity.resources.configuration
        assumeTrue(configuration.smallestScreenWidthDp >= 600 && configuration.screenWidthDp >= 740)
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-changeset").close()
        fun capture(name: String) {
            compose.waitForIdle()
            android.os.SystemClock.sleep(750)
            automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-changeset/wide-$name.png")
                .let { android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use { stream -> stream.readBytes() } }
        }
        compose.activity.installFixture {
            TesseraTheme(darkTheme = true) {
                ChangesetReviewHarness(ChangesetHarnessScene.File, Modifier.fillMaxSize().safeDrawingPadding())
            }
        }
        compose.waitUntil(10_000) { compose.onAllNodesWithTag("changeset-view-options").fetchSemanticsNodes().isNotEmpty() }
        capture("file-tree")
        compose.onNodeWithTag("changeset-view-options").performClick()
        capture("view-options")
        compose.onNodeWithTag("changeset-layout-unified").performClick()
        compose.onNodeWithTag("changeset-file-more").performClick()
        capture("file-menu")
        compose.onNodeWithTag("changeset-menu-file-comment").performClick()
        compose.onNodeWithTag("changeset-cancel-comment").performClick()
        compose.onNodeWithText("    return 2").performClick()
        compose.onNodeWithTag("changeset-comment-text").performTextInput("Check the first return value")
        capture("inline-comment")
        compose.onNodeWithTag("changeset-add-comment").performClick()
        compose.waitUntil(10_000) { compose.onAllNodesWithTag("changeset-composer").fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithTag("changeset-count").performClick()
        capture("comments")
    }

    @Test fun captureEveryScene() {
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-changeset").close()
        val missing = mutableListOf<String>()
        var captured = 0
        for (dark in listOf(true, false)) for (scene in ChangesetHarnessScene.entries) {
            compose.activity.installFixture {
                TesseraTheme(darkTheme = dark) {
                    androidx.compose.runtime.key(scene, dark) {
                        ChangesetReviewHarness(scene, Modifier.fillMaxSize().safeDrawingPadding())
                    }
                }
            }
            // Only a timeout is tolerated (Loading and NoRepository never show the review);
            // any other failure, such as a fixture exception rethrown here, fails at once.
            val shown = try {
                compose.waitUntil(10_000) { compose.onAllNodesWithTag("changeset-review").fetchSemanticsNodes().isNotEmpty() }; true
            } catch (_: androidx.compose.ui.test.ComposeTimeoutException) { false }
            if (!shown && scene !in setOf(ChangesetHarnessScene.Loading, ChangesetHarnessScene.NoRepository)) missing += "${scene.name}-${if (dark) "dark" else "light"}"
            // screencap reads the display, not the composition: let the canned reads land and a frame present.
            compose.waitForIdle()
            android.os.SystemClock.sleep(900)
            compose.waitForIdle()
            android.os.SystemClock.sleep(300)
            val name = "${scene.name.lowercase()}-${if (dark) "dark" else "light"}"
            automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-changeset/$name.png")
                .let { android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use { stream -> stream.readBytes() } }
            captured++
        }
        assertTrue("scenes never showed changeset-review: $missing", missing.isEmpty())
        assertTrue("captured $captured", captured == ChangesetHarnessScene.entries.size * 2)
    }
}
