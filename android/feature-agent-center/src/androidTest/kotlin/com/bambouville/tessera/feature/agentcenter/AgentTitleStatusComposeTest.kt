package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.ui.unit.dp
import androidx.compose.ui.test.assertWidthIsAtLeast
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertContentDescriptionContains
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class AgentTitleStatusComposeTest {
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>()

    @Test fun tabletTitleUpdatesWithoutRecomposingItsSibling() = verifyUpdates(false)
    @Test fun phoneTitleUpdatesWithoutRecomposingItsSibling() = verifyUpdates(true)

    @Test fun largeFontTabletHasOneStatusElementInTitle() = verifyUpdates(false, 2f)

    @Test fun narrowPhoneAtDoubleTextKeepsTitleAndEllipsizesStatus() {
        compose.activity.installFixture {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                TesseraTheme {
                    // Space remaining after Back and the two thread-bar controls on a 320 dp phone.
                    AgentTitleStatusLabel("release notes", AgentThreadTitleStatus(
                        AgentThreadTitleStatus.Word.NeedsApproval, AgentThreadTitleStatus.Tone.Amber, 40),
                        Modifier.requiredWidth(144.dp))
                }
            }
        }
        compose.onNodeWithTag("agent-thread-title-text").assertWidthIsAtLeast(68.dp)
        compose.onNodeWithText("Needs approval 40%").performSemanticsAction(
            androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { action ->
            val results = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
            assertTrue(action(results))
            assertTrue("status must ellipsize first", results.single().isLineEllipsized(0))
        }
    }

    @Test fun shortStatusLeavesItsUnusedShareForALongTitle() {
        compose.activity.installFixture { TesseraTheme {
            AgentTitleStatusLabel("release notes for the upcoming Android release", AgentThreadTitleStatus(
                AgentThreadTitleStatus.Word.Ready, AgentThreadTitleStatus.Tone.Muted), Modifier.requiredWidth(280.dp))
        } }
        compose.onNodeWithTag("agent-thread-title-text").assertWidthIsAtLeast(180.dp)
    }

    private fun verifyUpdates(phone: Boolean, fontScale: Float = 1f) {
        val report = mutableStateOf<SharedProgramStatusEntry?>(entry(SharedProgramStatusState.WORKING))
        var siblingCompositions = 0
        val row = AgentThreadRow(key = "thread", title = "release notes", provider = "codex", model = null,
            preview = null, status = "idle", attention = "none", location = "", queuedCount = null,
            isFork = false, actionAvailable = false, spawnAvailable = false, forkAvailable = false)
        val detail = AgentThreadDetail(row, emptyList(), emptyList(), emptyList(), null, false)
        compose.activityRule.scenario.onActivity { it.installFixture {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, fontScale)) {
                TesseraTheme { Column {
                    AgentDetailTitleHeader(detail, if (phone) ({}) else null, {}, {}, {}, { report.value })
                    SideEffect { siblingCompositions++ }
                    Text("transcript sibling")
                } }
            }
        } }
        fun described(status: String) = "release notes, $status"
        fun assertStatus(status: String) {
            val description = compose.onNodeWithTag("agent-title-status").fetchSemanticsNode()
                .config.getOrElse(androidx.compose.ui.semantics.SemanticsProperties.ContentDescription) { emptyList() }
            assertEquals(listOf(described(status)), description)
        }
        assertStatus("Working 40%")
        var initial = 0
        compose.runOnIdle { initial = siblingCompositions; report.value = entry(SharedProgramStatusState.BLOCKED) }
        assertStatus("Needs approval 40%")
        compose.runOnIdle { assertEquals(initial, siblingCompositions); report.value = null }
        assertStatus("Ready")
    }

    /**
     * Visual evidence for every harness status scene, light and dark, plus one at a
     * large font scale. Written where the runtime gate pulls it when
     * TESSERA_ANDROID_RUNTIME_CAPTURE_DIR is set; asserts each scene's combined label.
     */
    @Test fun captureStatusScenes() {
        var scene by mutableStateOf(AgentCenterHarnessScene.StatusReady)
        var dark by mutableStateOf(false)
        var fontScale by mutableStateOf(1f)
        compose.activityRule.scenario.onActivity { it.installFixture {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, fontScale)) {
                TesseraTheme(darkTheme = dark) { AgentCenterVisualHarness(scene, Modifier.fillMaxSize().safeDrawingPadding()) }
            }
        } }
        val expected = mapOf(
            AgentCenterHarnessScene.StatusReady to "Ready", AgentCenterHarnessScene.StatusWorking to "Working",
            AgentCenterHarnessScene.StatusInput to "Needs input", AgentCenterHarnessScene.StatusApproval to "Needs approval",
            AgentCenterHarnessScene.StatusQuestion to "Needs an answer", AgentCenterHarnessScene.StatusAuth to "Sign-in needed",
            AgentCenterHarnessScene.StatusFinished to "Finished", AgentCenterHarnessScene.StatusFailed to "Failed",
            AgentCenterHarnessScene.StatusHistorical to "Ready", AgentCenterHarnessScene.StatusDisabled to "Ready",
            AgentCenterHarnessScene.StatusUnbound to "Ready",
        )
        val shots = expected.keys.map { Triple(it, false, 1f) } +
            listOf(AgentCenterHarnessScene.StatusWorking, AgentCenterHarnessScene.StatusApproval, AgentCenterHarnessScene.StatusFailed)
                .map { Triple(it, true, 1f) } +
            listOf(Triple(AgentCenterHarnessScene.StatusApproval, false, 2f))
        for ((shown, isDark, scale) in shots) {
            compose.runOnIdle { scene = shown; dark = isDark; fontScale = scale }
            compose.onNodeWithTag("agent-title-status")
                .assertContentDescriptionContains(expected.getValue(shown), substring = true)
            capture("${shown.slug}${if (isDark) "-dark" else ""}${if (scale > 1f) "-font2" else ""}")
        }
    }

    private fun capture(name: String) {
        // screencap reads the display, not the composition: let the settled
        // frame reach the screen, or the shot shows the previous state.
        compose.waitForIdle()
        android.os.SystemClock.sleep(400)
        val automation = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-agent-title").close()
        val path = "/sdcard/Pictures/tessera-agent-title/$name.png"
        automation.executeShellCommand("rm -f $path").close()
        automation.executeShellCommand("screencap -p $path")
            .let { descriptor -> android.os.ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { it.readBytes() } }
        val bytes = automation.executeShellCommand("cat $path").let { descriptor ->
            android.os.ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { it.readBytes() }
        }
        assertCaptureContent(bytes)
    }

    private fun assertCaptureContent(bytes: ByteArray) {
        assertTrue("screenshot must contain bytes", bytes.isNotEmpty())
        val bitmap = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        assertNotNull("screenshot must decode", bitmap)
        requireNotNull(bitmap)
        try {
            assertTrue("screenshot must have dimensions", bitmap.width > 0 && bitmap.height > 0)
            val pixels = IntArray(bitmap.width * bitmap.height)
            bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
            assertTrue("screenshot must not be a flat colour", pixels.any { it != pixels[0] })
        } finally { bitmap.recycle() }
    }

    @Test fun captureValidationRejectsEmptyAndFlatImagesAndAcceptsContent() {
        fun png(coloured: Boolean): ByteArray {
            val bitmap = android.graphics.Bitmap.createBitmap(2, 2, android.graphics.Bitmap.Config.ARGB_8888)
            bitmap.eraseColor(android.graphics.Color.BLACK)
            if (coloured) bitmap.setPixel(1, 1, android.graphics.Color.WHITE)
            return java.io.ByteArrayOutputStream().use { stream ->
                bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, stream)
                bitmap.recycle(); stream.toByteArray()
            }
        }
        for (invalid in listOf(byteArrayOf(), byteArrayOf(1, 2), png(false))) {
            var rejected = false
            try { assertCaptureContent(invalid) } catch (_: AssertionError) { rejected = true }
            assertTrue("invalid capture must fail", rejected)
        }
        assertCaptureContent(png(true))
    }

    private fun entry(state: SharedProgramStatusState) = SharedProgramStatusEntry(SharedProgramStatusTerminal.Raw,
        emptyList(), state, SharedProgramStatusBlockedKind.PERMISSION, 40, null, null, null, false, false, 1, null, null)
}
