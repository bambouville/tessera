package com.bambouville.tessera.feature.session

import androidx.activity.ComponentActivity
import androidx.compose.runtime.*
import androidx.compose.foundation.layout.Column
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.bambouville.tessera.core.bridge.SharedTmuxPane
import com.bambouville.tessera.core.bridge.SharedTmuxWindow
import com.bambouville.tessera.design.tesseraSystemAnimationsRemoved
import org.junit.Assume.assumeFalse
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.agent.platform.AgentPaneThread
import com.bambouville.tessera.data.SavedHost
import com.bambouville.tessera.data.TmuxModes
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PaneThreadChipInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val host = SavedHost(id = "pane-host", displayName = "fixture", hostname = "fixture.invalid",
        port = 22, username = "test", jumpHostId = null, identityId = null, tmuxMode = TmuxModes.OFF, tmuxTarget = null)
    private fun thread(state: String) = AgentPaneThread("thread", null, null, "retry backoff", "claude",
        if (state == "failed") "unavailable" else state, "none",
        lifecycleEvents = if (state == "failed") listOf("StopFailure") else emptyList())

    @Test fun phoneOwnGlyphRoutesDirectlyAndIgnoresOtherAttention() {
        var state by mutableStateOf("working")
        var opened = 0
        compose.setContent { TesseraTheme {
            SessionChrome(host, SshSessionUiState.Connected, false, compact = true, animates = false,
                paneThread = thread(state), programStatusAgents = ProgramStatusAgentInput(waiting = 3, finished = 2),
                onOpenPaneThread = { assertNull(it); opened++ },
                onBack = {}, onConnect = {}, onPaste = {}, onToggleFiles = {}, onCloseSession = {})
        } }
        for (value in listOf("working", "finished", "waitingForInput", "idle")) {
            compose.runOnIdle { state = value }
            compose.waitForIdle()
            capture("compact-$value")
            val chip = compose.onNodeWithTag("program-attention-summary")
            chip.assertIsDisplayed().performClick()
            compose.onNodeWithTag("program-attention-list").assertDoesNotExist()
            compose.onAllNodesWithTag("pane-thread-sparkle", useUnmergedTree = true).assertCountEquals(1)
            for (kind in listOf("waiting", "failed", "finished")) {
                compose.onNodeWithTag("pane-thread-count-$kind", useUnmergedTree = true).assertDoesNotExist()
            }
            assertTrue(chip.fetchSemanticsNode().boundsInRoot.width >= with(compose.density) { 48.dp.toPx() })
        }
        compose.runOnIdle { assertEquals(4, opened) }
    }

    @Test fun wideListLeadsWithCurrentPaneAndOpensItsThread() {
        var opened = false
        compose.setContent { TesseraTheme {
            SessionChrome(host, SshSessionUiState.Connected, false, compact = false, animates = false,
                paneThread = thread("working"), programStatusAgents = ProgramStatusAgentInput(waiting = 1),
                onOpenAgentCenter = {}, onOpenPaneThread = { opened = true },
                onBack = {}, onConnect = {}, onPaste = {}, onToggleFiles = {}, onCloseSession = {})
        } }
        compose.onNodeWithTag("program-attention-summary").performClick()
        compose.onNodeWithTag("pane-thread-this-pane").assertIsDisplayed()
        capture("wide-list-leads-with-this-pane")
        compose.onNodeWithTag("pane-thread-this-pane").performClick()
        compose.runOnIdle { assertTrue(opened) }
    }

    @Test fun wideOtherAttentionUsesStaticCountGlyphsAndCompleteLabel() {
        var state by mutableStateOf("working")
        var reduced by mutableStateOf(false)
        var opened = 0
        val failedTerminal = com.bambouville.tessera.core.bridge.SharedProgramStatusTerminal.Pane(3)
        val failed = com.bambouville.tessera.core.bridge.SharedProgramStatusEntry(failedTerminal, emptyList(),
            com.bambouville.tessera.core.bridge.SharedProgramStatusState.ERROR, null, null, "claude", null, null,
            false, true, 1, 1, com.bambouville.tessera.core.bridge.SharedProgramStatusAttention.FAILED)
        val center = ProgramStatusCenter().apply {
            publish(host.id, ProgramStatusSessionState(host.displayName,
                com.bambouville.tessera.core.bridge.SharedProgramStatusSnapshot(1, listOf(
                    com.bambouville.tessera.core.bridge.SharedProgramStatusTerminalSnapshot(failedTerminal, listOf(failed), failed, 1))),
                emptyMap()), acknowledge = { _, _ -> })
        }
        val agents = ProgramStatusAgentInput(waiting = 1, finished = 1, panes = mapOf(
            ProgramStatusPaneRef(host.id, 1) to ProgramStatusAgentPane(1, true, false),
            ProgramStatusPaneRef(host.id, 2) to ProgramStatusAgentPane(1, false, true),
            ProgramStatusPaneRef(host.id, 3) to ProgramStatusAgentPane(1, false, false)))
        compose.setContent { TesseraTheme {
            SessionChrome(host, SshSessionUiState.Connected, false, compact = false, animates = false,
                paneThread = if (state == "shell") null else thread(state), programHostId = host.id, programStatusCenter = center,
                programStatusAgents = agents, paneReducedMotionForCapture = reduced,
                onOpenPaneThread = { opened++ }, onOpenAgentCenter = {},
                onBack = {}, onConnect = {}, onPaste = {}, onToggleFiles = {}, onCloseSession = {})
        } }
        for (value in listOf("working", "finished", "idle", "failed", "waitingForInput", "shell")) {
            compose.runOnIdle { state = value; reduced = value == "working" }
            val words = when (value) { "waitingForInput" -> "Needs you"; else -> value.replaceFirstChar(Char::uppercase) }
            val chip = compose.onNodeWithTag("program-attention-summary")
            chip.assertContentDescriptionEquals(if (value == "shell") "1 waiting, 1 failed, 1 finished"
                else "claude, $words; 1 waiting, 1 failed, 1 finished")
            // Includes working + others and counts without a pane agent.
            compose.onAllNodesWithTag("pane-thread-sparkle", useUnmergedTree = true).assertCountEquals(1)
            for ((kind, mark) in listOf("waiting" to "Exclamation", "failed" to "Close", "finished" to "Check")) {
                compose.onNodeWithTag("pane-thread-count-$kind", useUnmergedTree = true).assertExists()
                compose.onNodeWithTag("pane-thread-count-mark-$kind-$mark", useUnmergedTree = true).assertExists()
                compose.onNodeWithTag("pane-thread-count-mark-$kind-AgentsSparkles", useUnmergedTree = true).assertDoesNotExist()
            }
            compose.onAllNodesWithTag("pane-thread-working-mark", useUnmergedTree = true)
                .assertCountEquals(if (value == "working") 1 else 0)
            assertTrue(chip.fetchSemanticsNode().boundsInRoot.height >= with(compose.density) { 48.dp.toPx() })
            capture("wide-$value-mixed-others")
            if (value != "shell") {
                chip.performClick()
                compose.onNodeWithTag("pane-thread-this-pane").assertIsDisplayed().performClick()
            }
        }
        compose.runOnIdle { assertEquals(5, opened) }
    }

    @Test fun retainedTmuxPaneGlyphStopsWhenSessionHiddenOrActivityNotResumed() {
        assumeFalse("system animations are removed", tesseraSystemAnimationsRemoved(compose.activity))
        var visible by mutableStateOf(true)
        val owner = object : LifecycleOwner { override val lifecycle = LifecycleRegistry(this) }
        compose.runOnUiThread { owner.lifecycle.currentState = Lifecycle.State.RESUMED }
        val panes = listOf(SharedTmuxPane(1, "agent", "claude", true), SharedTmuxPane(2, "shell", "sh", false))
        val window = SharedTmuxWindow(1, 0, "split", 1, panes, false, null)
        compose.mainClock.autoAdvance = false
        compose.setContent { CompositionLocalProvider(LocalLifecycleOwner provides owner) { TesseraTheme { Column {
            TmuxChrome(windows = listOf(window), activeWindowId = 1, activeWindow = window,
                animates = visible, paneThread = { pane -> if (pane == 1) thread("working").copy(paneId = 1) else null },
                agentGlyphsEnabled = true,
                onSelectWindow = {}, onNewWindow = {}, onRenameWindow = {}, onCloseWindow = {},
                onSplit = { _, _ -> }, onZoom = { _, _ -> }, onSelectPane = {}, onClosePane = {})
        } } } }
        compose.mainClock.advanceTimeByFrame()
        compose.waitForIdle()
        fun pixels(): IntArray = compose.onRoot().captureToImage().asAndroidBitmap().let { bitmap ->
            IntArray(bitmap.width * bitmap.height).also {
                bitmap.getPixels(it, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
            }
        }
        fun assertBreathing(expected: Boolean) {
            compose.mainClock.advanceTimeBy(300)
            val before = pixels()
            compose.mainClock.advanceTimeBy(500)
            val after = pixels()
            assertEquals("glyph animation expected=$expected", expected,
                before.indices.any { before[it] != after[it] })
        }
        assertBreathing(true)
        // The row remains mounted: its session's visibility gates the frame loop.
        visible = false
        compose.mainClock.advanceTimeByFrame()
        assertBreathing(false)
        visible = true
        compose.mainClock.advanceTimeByFrame()
        assertBreathing(true)
        compose.runOnUiThread { owner.lifecycle.currentState = Lifecycle.State.STARTED }
        compose.mainClock.advanceTimeByFrame()
        assertBreathing(false)
        compose.runOnUiThread { owner.lifecycle.currentState = Lifecycle.State.RESUMED }
        compose.mainClock.advanceTimeByFrame()
        assertBreathing(true)
    }

    @Test fun reducedWorkingHasStaticMarkAndFinishedDoesNot() {
        var state by mutableStateOf("working")
        compose.setContent { TesseraTheme {
            SessionChrome(host, SshSessionUiState.Connected, false, compact = true, animates = false,
                paneThread = thread(state), paneReducedMotionForCapture = true,
                onBack = {}, onConnect = {}, onPaste = {}, onToggleFiles = {}, onCloseSession = {})
        } }
        compose.onNodeWithTag("pane-thread-working-mark", useUnmergedTree = true).assertExists()
        capture("reduced-working")
        compose.runOnIdle { state = "finished" }
        compose.onNodeWithTag("pane-thread-working-mark", useUnmergedTree = true).assertDoesNotExist()
        capture("reduced-finished")
    }

    private fun capture(name: String) {
        // Public shell-owned evidence survives Gradle uninstalling the test APK;
        // the runtime gate pulls it when TESSERA_ANDROID_RUNTIME_CAPTURE_DIR is set.
        // screencap reads the display, not the composition: let the settled
        // frame reach the screen, or the shot shows the previous state.
        compose.waitForIdle()
        android.os.SystemClock.sleep(400)
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-pane-thread").close()
        automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-pane-thread/$name.png")
            .let { descriptor -> android.os.ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { it.readBytes() } }
    }
}
