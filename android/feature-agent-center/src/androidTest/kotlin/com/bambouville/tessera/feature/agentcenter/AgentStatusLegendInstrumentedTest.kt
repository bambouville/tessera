package com.bambouville.tessera.feature.agentcenter

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.SharedPaneThreadChip
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class AgentStatusLegendInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    @Test fun legendPaneAndCountSamplesMatchNativeCoreProjection() {
        AgentStatusLegend.entries.filter { it.section != AgentStatusLegend.Section.Dots }.forEach {
            val chip = SharedPaneThreadChip.project(it.input)
            if (it.countKind == null) assertEquals(it.id, it.tone, chip.glyphTone)
            else {
                assertEquals(it.id, it.countKind, chip.countGlyphs.single().kind)
                assertEquals(it.id, it.tone, chip.countGlyphs.single().tone)
                assertNotSame(TesseraIcons.Agents, TesseraIcons.agentCountMark(it.countKind!!))
            }
        }
        val compact = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", waiting = 2,
            agentWaiting = 2, compact = true, reduceMotion = true))
        assertEquals("green", compact.glyphTone)
        assertTrue(compact.countGlyphs.isEmpty())
        assertTrue(compact.workingMark)
        assertFalse(compact.breathes)
    }
    @Test fun helpControlOpensAccessibleLegend() {
        compose.setContent { TesseraTheme { AgentListMoreButton() } }
        // The legend is in the Agents list's overflow menu.
        compose.onNodeWithTag("agent-list-more").performClick()
        compose.onNodeWithTag("agent-status-help").performClick()
        compose.onNodeWithTag("agent-status-legend").assertIsDisplayed()
        for (kind in listOf("waiting", "failed", "finished")) {
            compose.onNodeWithTag("agent-status-swatch-count-$kind", useUnmergedTree = true).assertExists()
        }
    }
}
