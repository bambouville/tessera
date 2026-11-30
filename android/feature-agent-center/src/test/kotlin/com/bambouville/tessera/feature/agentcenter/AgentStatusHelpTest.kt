package com.bambouville.tessera.feature.agentcenter

import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.TargetBasedAnimation
import androidx.compose.animation.core.VectorConverter
import org.junit.Assert.*
import org.junit.Test

class AgentStatusHelpTest {
    @Test fun dotLegendMatchesProductionMappingAndMotion() {
        val entries = AgentStatusLegend.entries
        assertEquals(entries.size, entries.map { it.id }.toSet().size)
        assertEquals(AgentStatusLegend.Section.entries.toSet(), entries.map { it.section }.toSet())
        entries.filter { it.section == AgentStatusLegend.Section.Dots }.forEach {
            val tone = when (agentStatusDotTone(it.input.status!!, it.input.attention)) {
                AgentStatusDotTone.Amber -> "amber"
                AgentStatusDotTone.Green -> "green"
                AgentStatusDotTone.Faint -> "faint"
            }
            assertEquals(it.id, it.tone, tone)
            assertEquals(it.id, agentDotMotion(it.input.status!!) == AgentDotMotion.Breathing, it.breathes)
            assertEquals(it.id, if (it.breathes) AgentDotMotion.Glow else AgentDotMotion.Steady,
                agentDotMotion(it.input.status!!, reducedMotion = true))
        }
    }
    @Test fun attentionPrecedenceAndQuietStatesStayConsistent() {
        listOf("working", "finished", "waitingForInput", "idle", "unavailable").forEach {
            assertEquals(AgentStatusDotTone.Amber, agentStatusDotTone(it, "needsYou"))
        }
        assertEquals(AgentStatusDotTone.Amber, agentStatusDotTone("waitingForInput", "unreadCompletion"))
        assertEquals(AgentStatusDotTone.Faint, agentStatusDotTone("idle", "unreadCompletion"))
    }
    @Test fun workingMotionIsSharedByRowsTitlesAndLegendIncludingAmber() {
        listOf("working", "finished", "idle", "waitingForInput", "unavailable").forEach { status ->
            listOf("none", "needsYou").forEach { attention ->
                val title = resolveAgentThreadTitleStatus(null, false, status, attention)!!
                assertEquals(if (status == "working") AgentDotMotion.Breathing else AgentDotMotion.Steady,
                    agentDotMotion(status))
                assertEquals(agentDotMotion(status), agentDotMotion(title.dotStatus))
                assertEquals(if (status == "working") AgentDotMotion.Glow else AgentDotMotion.Steady,
                    agentDotMotion(status, reducedMotion = true))
            }
        }
    }
    @Test fun breathingMatchesBothPaneTweenLegsAndRepeats() {
        val animation = TargetBasedAnimation(AgentDotBreathingSpec, Float.VectorConverter, 1f, 0.35f)
        fun value(millis: Long) = animation.getValueFromNanos(millis * 1_000_000)
        val easedHalf = FastOutSlowInEasing.transform(0.5f)
        assertEquals(1f, value(0), 0.0001f)
        assertEquals(1f - 0.65f * easedHalf, value(575), 0.0001f)
        assertEquals(0.35f, value(1150), 0.0001f)
        assertEquals(0.35f + 0.65f * easedHalf, value(1725), 0.0001f)
        assertEquals(1f, value(2300), 0.0001f)
        assertEquals(value(575), value(2875), 0.0001f)
    }
    @Test fun paneAndCountLegendHasAllProjectedStatesAndKinds() {
        assertEquals(setOf("green", "amber", "red", "neutral"), AgentStatusLegend.entries
            .filter { it.section == AgentStatusLegend.Section.Pane }.map { it.tone }.toSet())
        assertEquals(listOf("waiting", "failed", "finished"), AgentStatusLegend.entries.mapNotNull { it.countKind })
    }
}
