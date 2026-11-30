package com.bambouville.tessera.onboarding

import com.bambouville.tessera.R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OnboardingStepTest {
    @Test
    fun theElevenStepsKeepTheIPhoneOrderWithAgentCenterOnOrOff() {
        val expected = listOf(
            OnboardingStepID.AddHost, OnboardingStepID.Keys, OnboardingStepID.Tmux, OnboardingStepID.AgentCenter,
            OnboardingStepID.SwipePad, OnboardingStepID.Files, OnboardingStepID.Artifacts, OnboardingStepID.OpenInArtifacts,
            OnboardingStepID.Share, OnboardingStepID.Screenshot, OnboardingStepID.TerminalControls,
        )
        for (enabled in listOf(false, true)) {
            val steps = onboardingSteps(enabled)
            assertEquals(11, steps.size)
            assertEquals(expected, steps.map { it.id })
            assertTrue(steps.all { it.title != 0 && it.body != 0 })
            assertTrue(steps.all { it.target != null || it.illustration != null })
        }
    }

    @Test
    fun spotlightsFollowTheNewPlacesAndAgentCenterPreference() {
        val enabled = onboardingSteps(true)
        assertEquals(OnboardingTarget.AddHost, enabled[0].target)
        assertEquals(OnboardingTarget.Settings, enabled[1].target)
        assertEquals(OnboardingTarget.Agents, enabled[3].target)
        assertEquals(OnboardingTarget.Artifacts, enabled[6].target)
        assertNull(onboardingSteps(false)[3].target)
        assertEquals(OnboardingIllustration.Agents, onboardingSteps(false)[3].illustration)
        assertNotNull(enabled[1].illustration) // Centered fallback still teaches keys when settings is off screen.
    }

    @Test
    fun releaseCardListsAllEightFeatures() {
        assertEquals(listOf("look", "changes", "comments", "links", "forwarding", "threads", "prompts", "fonts"),
            whatsNewFeatures.map { it.id })
        assertEquals(listOf(
            R.string.app_whats_new_look_title,
            R.string.app_whats_new_changes_title, R.string.app_whats_new_comments_title,
            R.string.app_whats_new_links_title, R.string.app_whats_new_forwarding_title,
            R.string.app_whats_new_threads_title, R.string.app_whats_new_prompts_title,
            R.string.app_whats_new_fonts_title,
        ), whatsNewFeatures.map { it.title })
        assertTrue(whatsNewFeatures.all { it.body != 0 })
    }

    @Test
    fun androidUsesItsMenusAndControlsInsteadOfAnUnshippedSwipePadOrShortcutGrid() {
        val steps = onboardingSteps(false)
        assertEquals(OnboardingIllustration.PromptControls, steps[4].illustration)
        assertEquals(OnboardingIllustration.OpenInArtifacts, steps[7].illustration)
        assertEquals(R.string.app_onboarding_open_body, steps[7].body)
        assertEquals(R.string.app_onboarding_screenshot_body, steps[9].body)
        assertEquals(OnboardingIllustration.TerminalControls, steps.last().illustration)
        assertEquals(R.string.app_onboarding_controls_body, steps.last().body)
    }
}
