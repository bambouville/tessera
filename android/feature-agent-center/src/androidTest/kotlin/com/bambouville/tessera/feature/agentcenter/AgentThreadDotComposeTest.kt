package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.MotionDurationScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class AgentThreadDotComposeTest {
    private val motionScale = object : MotionDurationScale {
        override var scaleFactor by mutableFloatStateOf(1f)
    }
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>(motionScale)

    private fun row(key: String, status: String) = AgentThreadRow(
        key = key, title = key, provider = "codex", model = null, preview = null,
        status = status, attention = "none", location = "", queuedCount = null,
        isFork = false, actionAvailable = false, spawnAvailable = false, forkAvailable = false,
    )

    private fun dotGreen(key: String): Float {
        val pixels = compose.onNodeWithTag("agent-status-dot-$key", useUnmergedTree = true)
            .captureToImage().toPixelMap()
        return pixels[pixels.width / 2, pixels.height / 2].green
    }

    @Test fun workingRowDotAnimatesAlphaFinishedDoesNotAndReducedMotionStopsIt() {
        val reduced = mutableStateOf(false)
        val status = mutableStateOf("working")
        compose.mainClock.autoAdvance = false
        compose.activityRule.scenario.onActivity { it.installFixture { TesseraTheme {
            Row(Modifier.background(Color.Black).padding(20.dp)) {
                Box(Modifier.size(24.dp).testTag("working-slot"), contentAlignment = Alignment.Center) {
                    AgentStatusDot(row("working", status.value), reducedMotion = reduced.value)
                }
                AgentStatusDot(row("finished", "finished"), reducedMotion = reduced.value)
            }
        } } }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()
        val bright = dotGreen("working")
        val finished = dotGreen("finished")
        compose.mainClock.advanceTimeBy(1152)
        val dim = dotGreen("working")
        assertTrue("working dot must fade toward 0.35 alpha", dim < bright * 0.65f)
        assertEquals(finished, dotGreen("finished"), 0.01f)
        compose.mainClock.advanceTimeBy(1152)
        assertTrue("working dot must return toward full alpha", dotGreen("working") > dim * 1.5f)

        compose.runOnUiThread { reduced.value = true }
        compose.mainClock.advanceTimeByFrame()
        val static = dotGreen("working")
        compose.mainClock.advanceTimeBy(2304)
        assertEquals(bright, static, 0.03f)
        assertEquals(static, dotGreen("working"), 0.01f)
        val glow = compose.onNodeWithTag("working-slot").captureToImage().toPixelMap()
        assertTrue("reduced motion retains the static working halo",
            glow[glow.width * 3 / 4, glow.height / 2].green > 0.005f)
        assertEquals(finished, dotGreen("finished"), 0.01f)

        compose.runOnUiThread { reduced.value = false }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeBy(1152)
        assertTrue("motion resumes when reduced motion is removed", dotGreen("working") < static * 0.65f)
        compose.runOnUiThread { status.value = "finished" }
        compose.mainClock.advanceTimeByFrame()
        assertEquals(finished, dotGreen("working"), 0.01f)
    }

    @Test fun composeAnimatorOffUsesStaticWorkingGlow() {
        motionScale.scaleFactor = 0f
        compose.mainClock.autoAdvance = false
        compose.activityRule.scenario.onActivity { it.installFixture { TesseraTheme {
            Box(Modifier.size(24.dp).background(Color.Black).testTag("working-slot"), contentAlignment = Alignment.Center) {
                AgentStatusDot(row("working", "working"))
            }
        } } }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()
        val initial = dotGreen("working")
        compose.mainClock.advanceTimeBy(2304)
        assertEquals(initial, dotGreen("working"), 0.01f)
        val glow = compose.onNodeWithTag("working-slot").captureToImage().toPixelMap()
        assertTrue("animator-off retains a static halo",
            glow[glow.width * 3 / 4, glow.height / 2].green > 0.005f)
    }

    @Test fun workingRowsReachIdleWithTheNormalComposeInfiniteAnimationPolicy() {
        compose.activityRule.scenario.onActivity { it.installFixture { TesseraTheme {
            AgentThreadRow(row("idle-check", "working"), selected = false, onClick = {}, dotReducedMotion = false)
        } } }
        compose.waitForIdle()
        compose.onNodeWithTag("agent-status-dot-idle-check", useUnmergedTree = true).assertExists()
    }
}
