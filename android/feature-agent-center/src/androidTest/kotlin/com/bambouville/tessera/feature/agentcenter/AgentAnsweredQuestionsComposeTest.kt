package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The person's answers in Codex's and Claude's own question dialogs, as the
 * card Shared Core makes of them, never the raw reply. Screenshots land in
 * /sdcard/Download/agent-answered-*.png for the aggregate visual review.
 */
@RunWith(AndroidJUnit4::class)
class AgentAnsweredQuestionsComposeTest {
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>()

    @Test fun answersShowAsACardOnThePersonsSide() {
        val shown = AgentThreadDetail(
            row = AgentThreadRow(
                key = "host:codex:answered", title = "release checks", provider = "Codex", model = null, preview = null,
                status = "working", attention = "none", location = "dev · pane %10",
                queuedCount = null, isFork = false, actionAvailable = false, spawnAvailable = false, forkAvailable = false,
                hostID = "fixture-host", providerID = "codex", providerSessionID = "answered-thread", host = "fixture-host",
            ),
            live = listOf(
                AgentBlock("", "Before I start, I need two decisions.", kind = "text", recordID = "a1"),
                AgentBlock("answered", "", kind = "answeredQuestions", recordID = "u1", role = "user", displayTimeMillis = 1_704_067_200_000L,
                    answers = listOf(
                        AgentAnsweredQuestion("Scope", "Which tests should run before the release?", "Unit and integration", null),
                        AgentAnsweredQuestion("Host", "Where should they run?", null, "Use the disposable fixture, not my Mac."),
                    )),
                AgentBlock("", "Running unit and integration tests on the fixture.", kind = "text", recordID = "a2"),
            ),
            activity = emptyList(), changes = emptyList(), binding = null, hasMore = false,
        )
        compose.activityRule.scenario.onActivity { activity ->
            activity.installFixture {
                TesseraTheme {
                    AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding())
                }
            }
        }
        compose.waitForIdle()
        assertEquals(1, compose.onAllNodesWithTag("agent-answered-questions").fetchSemanticsNodes().size)
        compose.onNodeWithText("Which tests should run before the release?").assertIsDisplayed()
        compose.onNodeWithText("Unit and integration").assertIsDisplayed()
        compose.onNodeWithText("Use the disposable fixture, not my Mac.").assertIsDisplayed()
        capture("card")
    }

    private fun capture(name: String) {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        compose.waitForIdle(); instrumentation.waitForIdleSync()
        val shot = checkNotNull(instrumentation.uiAutomation.takeScreenshot())
        java.io.FileOutputStream("/sdcard/Download/agent-answered-$name.png").use {
            check(shot.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it))
        }
        shot.recycle()
    }
}
