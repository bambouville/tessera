package com.bambouville.tessera.feature.session

import android.content.res.Configuration
import androidx.activity.ComponentActivity
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.agent.platform.AgentPaneThread
import com.bambouville.tessera.data.SavedHost
import com.bambouville.tessera.data.TmuxModes
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.forwarding.ForwardingChromePresentation
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Host-free production chrome. Configuration overrides describe phones even on a tablet runner. */
@RunWith(AndroidJUnit4::class)
class PhoneSessionBarInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private var serving by mutableStateOf(1)
    private var agentState by mutableStateOf("working")
    private var lastAction = ""
    private lateinit var barDensity: Density
    private val host = SavedHost(id = "bar", displayName = "mosh-devbox · api", hostname = "fixture.invalid",
        port = 22, username = "test", jumpHostId = null, identityId = null, tmuxMode = TmuxModes.AUTOMATIC)

    private fun show(landscape: Boolean = false, wide: Boolean = false, agent: Boolean = true,
        tmux: Boolean = true, tunnels: Boolean = true, width: Dp? = null) {
        compose.setContent {
            val config = Configuration(LocalConfiguration.current).apply {
                orientation = if (landscape) Configuration.ORIENTATION_LANDSCAPE else Configuration.ORIENTATION_PORTRAIT
            }
            CompositionLocalProvider(LocalConfiguration provides config) {
                DeviceConfigurationOverride(DeviceConfigurationOverride.ForcedSize(
                    if (landscape || wide) DpSize(width ?: 820.dp, 390.dp) else DpSize(width ?: 390.dp, 820.dp))) {
                    barDensity = LocalDensity.current
                    TesseraTheme {
                    SessionChrome(host, SshSessionUiState.Connected, filesOpen = false, compact = !wide,
                        tmuxEnabled = tmux, paneThread = if (agent) AgentPaneThread("thread", null, null,
                            "retry", "claude", agentState, "none") else null,
                        paneReducedMotionForCapture = true, animates = false,
                        forwarding = ForwardingChromePresentation(visible = tunnels, activeCount = 1, servingCount = serving),
                        onBack = { lastAction = "back" }, onConnect = {}, onPaste = {},
                        onToggleFiles = { lastAction = "files" }, onOpenSwitcher = { lastAction = "session" },
                        onOpenPaneThread = { lastAction = "agent" }, onNewTmuxWindow = { lastAction = "new" },
                        onSearch = { lastAction = "find" }, onToggleForwarding = { lastAction = "tunnels" },
                        onContinueOnAnotherDevice = { lastAction = "continue" }, onCloseSession = { lastAction = "disconnect" })
                } }
            }
        }
    }

    @Test fun portraitHasExactlySixTargetsAndLabelledMenuInOrder() {
        show()
        val tags = listOf("session-back", "session-switcher-button", "session-find", "program-attention-summary", "session-files", "session-more")
        val bounds = tags.map { compose.onNodeWithTag(it).assertIsDisplayed().fetchSemanticsNode().boundsInRoot }
        assertEquals(6, compose.onNodeWithTag("session-phone-bar").onChildren().filter(hasClickAction()).fetchSemanticsNodes().size)
        bounds.zipWithNext().forEach { (left, right) -> assertTrue(left.right <= right.left + 1) }
        bounds.forEach { assertTrue(it.width >= with(barDensity) { 48.dp.toPx() } - 1) }
        compose.onNodeWithTag("session-find").performClick()
        compose.runOnIdle { assertEquals("find", lastAction) }
        compose.onNodeWithTag("session-more").assertContentDescriptionEquals("More").performClick()
        compose.onNodeWithTag("session-more-find").assertDoesNotExist()
        val ids = listOf("new", "tunnels", "continue", "disconnect")
        val rows = ids.map { compose.onNodeWithTag("session-more-$it").assertIsDisplayed().fetchSemanticsNode().boundsInRoot }
        rows.zipWithNext().forEach { (top, bottom) -> assertTrue(top.bottom <= bottom.top + 1) }
        rows.forEach { assertTrue(it.height >= with(barDensity) { 48.dp.toPx() } - 1) }
        compose.onNodeWithText("1 serving").assertIsDisplayed()
        for (id in ids) {
            if (id != "new") compose.onNodeWithTag("session-more").performClick()
            compose.onNodeWithTag("session-more-$id").performClick()
            compose.runOnIdle { assertEquals(id, lastAction) }
            compose.onNodeWithTag("session-more-menu").assertDoesNotExist()
        }
    }

    @Test fun servingPipTracksOnlyServingAndMenuUsesPluralCount() {
        show()
        compose.onNodeWithTag("session-more-serving-pip", useUnmergedTree = true).assertExists()
        compose.runOnIdle { serving = 0 }
        compose.onNodeWithTag("session-more-serving-pip", useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag("session-more").performClick()
        compose.onNodeWithText("1 serving").assertDoesNotExist()
        compose.runOnIdle { serving = 2 }
        compose.onNodeWithText("2 serving").assertIsDisplayed()
    }

    @Test fun landscapeWithRoomKeepsOriginalOrderWithoutMore() {
        show(landscape = true)
        compose.onNodeWithTag("session-more").assertDoesNotExist()
        val labels = listOf("Back", SESSION_SWITCHER_LABEL, "New window", "Find in terminal",
            "Files", "claude, Working", "1 active tunnel, 1 serving", "Continue on another device", "Disconnect")
        val frames = labels.map { compose.onNodeWithContentDescription(it).fetchSemanticsNode().boundsInRoot }
        frames.zipWithNext().forEach { (left, right) -> assertTrue(left.right <= right.left + 1) }
    }

    @Test fun narrowLandscapeWithoutAgentKeepsContinueAndDisconnectDirect() {
        // 544 dp minus 20 dp surface padding and 4 dp row padding leaves 520 dp.
        // Visible controls require 496 dp; a phantom 48 dp agent forces overflow.
        show(landscape = true, agent = false, width = 544.dp)
        compose.onNodeWithTag("program-attention-summary").assertDoesNotExist()
        compose.onNodeWithTag("session-more").assertDoesNotExist()
        val labels = listOf("Back", SESSION_SWITCHER_LABEL, "New window", "Find in terminal",
            "Files", "1 active tunnel, 1 serving", "Continue on another device", "Disconnect")
        val frames = labels.map { compose.onNodeWithContentDescription(it).assertIsDisplayed().fetchSemanticsNode().boundsInRoot }
        frames.zipWithNext().forEach { (left, right) -> assertTrue(left.right <= right.left + 1) }
        compose.onNodeWithContentDescription("Continue on another device").performClick()
        compose.runOnIdle { assertEquals("continue", lastAction) }
        compose.onNodeWithTag("session-disconnect").assertContentDescriptionEquals("Disconnect").performClick()
        compose.runOnIdle { assertEquals("disconnect", lastAction) }
    }

    @Test fun narrowLandscapeWithAgentStillReservesChipAndOverflows() {
        show(landscape = true, width = 544.dp)
        compose.onNodeWithContentDescription("New window").assertIsDisplayed()
        compose.onNodeWithTag("session-find").assertIsDisplayed()
        compose.onNodeWithTag("program-attention-summary").assertIsDisplayed()
        compose.onNodeWithTag("session-forwarding-button").assertIsDisplayed()
        compose.onNodeWithContentDescription("Continue on another device").assertDoesNotExist()
        compose.onNodeWithTag("session-disconnect").assertDoesNotExist()
        compose.onNodeWithTag("session-more").performClick()
        compose.onNodeWithTag("session-more-continue").assertIsDisplayed()
        compose.onNodeWithTag("session-more-disconnect").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals("disconnect", lastAction) }
    }

    @Test fun rawSessionOmitsNewWindowTunnelsAndAgent() {
        show(agent = false, tmux = false, tunnels = false)
        compose.onNodeWithTag("program-attention-summary").assertDoesNotExist()
        compose.onNodeWithTag("session-find").assertIsDisplayed()
        compose.onNodeWithTag("session-more").performClick()
        compose.onNodeWithTag("session-more-new").assertDoesNotExist()
        compose.onNodeWithTag("session-more-tunnels").assertDoesNotExist()
        compose.onNodeWithTag("session-more-find").assertDoesNotExist()
        compose.onNodeWithTag("session-more-disconnect").assertExists()
    }

    @Test fun phoneSparkleCentreMatchesNeighboursWithAndWithoutDots() = geometry(wide = false)
    @Test fun wideSparkleCentreMatchesNeighboursWithAndWithoutDots() = geometry(wide = true)
    private fun geometry(wide: Boolean) {
        show(wide = wide)
        for (state in listOf("working", "finished")) {
            compose.runOnIdle { agentState = state }
            val sparkle = compose.onNodeWithTag("pane-thread-sparkle", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
            val neighbour = compose.onNodeWithContentDescription("Files").fetchSemanticsNode().boundsInRoot
            assertEquals(neighbour.center.y, sparkle.center.y, with(barDensity) { 0.5.dp.toPx() })
            compose.onAllNodesWithTag("pane-thread-working-mark", useUnmergedTree = true).assertCountEquals(if (state == "working") 1 else 0)
        }
    }
}
