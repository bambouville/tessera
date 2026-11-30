package com.bambouville.tessera.feature.session

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PaneThreadHoverHelpInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private fun content(text: () -> String? = { "codex · working\nMeta+Shift+A opens its thread" }) {
        compose.setContent { TesseraTheme {
            PaneThreadHoverHelp(text()) { Box(Modifier.size(48.dp).testTag("hover-anchor")) }
        } }
        compose.mainClock.autoAdvance = false
    }
    private fun enter() {
        compose.onNodeWithTag("hover-anchor").performMouseInput { enter(); moveTo(center) }
        compose.mainClock.advanceTimeByFrame()
    }
    @Test fun unfocusedPaneTooltipShowsStateWithoutFocusedPaneShortcut() {
        content { paneThreadTooltipText("codex", "working", "", "Meta+Shift+A opens its thread", focused = false) }
        enter()
        compose.mainClock.advanceTimeBy(500)
        compose.onNodeWithTag("pane-thread-hover-help").assertIsDisplayed().assertTextEquals("codex · working")
    }
    @Test fun mouseHoverWaitsThenShowsAndExitHides() {
        content(); enter()
        compose.mainClock.advanceTimeBy(300)
        compose.onNodeWithTag("pane-thread-hover-help").assertDoesNotExist()
        compose.mainClock.advanceTimeBy(200)
        compose.onNodeWithTag("pane-thread-hover-help").assertIsDisplayed()
        // Leave the anchor as a trackpad does. An in-bounds hover exit is held back by
        // Compose until the main looper runs, in case a press follows, which the paused
        // test clock never allows.
        compose.onNodeWithTag("hover-anchor").performMouseInput { moveTo(androidx.compose.ui.geometry.Offset(width * 3f, height * 3f)) }
        compose.mainClock.advanceTimeByFrame()
        compose.onNodeWithTag("pane-thread-hover-help").assertDoesNotExist()
    }
    @Test fun pressDuringDelayCancelsPendingTooltip() {
        content(); enter()
        compose.onNodeWithTag("hover-anchor").performMouseInput { press(); release() }
        compose.mainClock.advanceTimeBy(600)
        compose.onNodeWithTag("pane-thread-hover-help").assertDoesNotExist()
    }
    @Test fun wheelScrollHidesAndCancelsTooltip() {
        content(); enter()
        compose.mainClock.advanceTimeBy(500)
        compose.onNodeWithTag("pane-thread-hover-help").assertIsDisplayed()
        compose.onNodeWithTag("hover-anchor").performMouseInput { scroll(12f) }
        compose.mainClock.advanceTimeByFrame()
        compose.onNodeWithTag("pane-thread-hover-help").assertDoesNotExist()
        compose.mainClock.advanceTimeBy(600)
        compose.onNodeWithTag("pane-thread-hover-help").assertDoesNotExist()
    }
    @Test fun losingThreadDismissesWithoutPointerMovement() {
        var text by mutableStateOf<String?>("claude · idle")
        content { text }; enter()
        compose.mainClock.advanceTimeBy(500)
        compose.onNodeWithTag("pane-thread-hover-help").assertIsDisplayed()
        compose.runOnIdle { text = null }
        compose.mainClock.advanceTimeByFrame()
        compose.onNodeWithTag("pane-thread-hover-help").assertDoesNotExist()
    }
}
