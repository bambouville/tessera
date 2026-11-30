package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Waiting thread rows keep the list's one row height: the status line says
 * what the agent asks and the answers live in the row's long-press menu.
 */
@RunWith(AndroidJUnit4::class)
class AgentRowAnswersComposeTest {
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>()

    private var state by mutableStateOf(AgentCenterUiState(loading = false))
    private val selections = mutableListOf<String>()
    private val answers = mutableListOf<Pair<String, AgentPromptAnswerChoice>>()
    private val terminals = mutableListOf<String>()

    private fun show(vararg details: AgentThreadDetail, pending: Set<String> = emptySet()) {
        state = AgentCenterUiState(loading = false, threads = details.map { it.row },
            projectedDetails = details.associateBy { it.row.key }, actionThreads = pending)
        compose.activityRule.scenario.onActivity { activity ->
            activity.installFixture {
                TesseraTheme {
                    AgentListPane(
                        state = state, onSearch = {}, onSelect = { selections += it }, onGroupingChange = {}, onSpawn = {},
                        modifier = Modifier.width(340.dp).fillMaxHeight(),
                        onPromptAnswer = { detail, _, answer -> answers += detail.row.key to answer },
                        onOpenTerminal = { terminals += it.row.key },
                    )
                }
            }
        }
        compose.waitForIdle()
    }

    private fun string(id: Int, vararg args: Any) = compose.activity.getString(id, *args)
    private fun row(detail: AgentThreadDetail) = compose.onNodeWithTag("agent-thread-${detail.row.key}")
    private fun menuAnswer(detail: AgentThreadDetail, id: String) = compose.onNodeWithTag("agent-row-answer-${detail.row.key}-$id")

    @Test fun aWaitingRowKeepsTheListRowHeightAndSaysWhatItAsks() {
        val atlas = waiting("atlas", answerable = false)
        val idle = atlas.copy(row = atlas.row.copy(key = canonicalAgentThreadKey("fixture-host", "claude", "idle"),
            title = "Idle thread", status = "idle", attention = "none", preview = null), prompt = null)
        show(atlas, idle)
        // No answers are drawn on the row itself.
        menuAnswer(atlas, "atlas-yes").assertDoesNotExist()
        compose.onNodeWithTag("agent-answer-atlas-yes").assertDoesNotExist()
        compose.onNodeWithTag("agent-thread-status-${atlas.row.key}", useUnmergedTree = true)
            .assertTextEquals(string(R.string.agent_center_row_waiting_permission_command, "swift build"))
        val waitingHeight = row(atlas).fetchSemanticsNode().boundsInRoot.height
        val idleHeight = row(idle).fetchSemanticsNode().boundsInRoot.height
        assertEquals(idleHeight, waitingHeight, 1f)
    }

    @Test fun aWorkingRowShowsTheReviewLabelAndRetainsTheQueueCount() {
        val fixture = waiting("review", answerable = false)
        val pointer = """Review comments: "/tmp/review.json" (tessera.document-review v1)."""
        val reviewing = fixture.copy(
            row = fixture.row.copy(status = "working", attention = "none", preview = pointer, queuedCount = "2"),
            prompt = null,
        )
        val ordinary = reviewing.copy(row = reviewing.row.copy(
            key = canonicalAgentThreadKey("fixture-host", "claude", "ordinary"),
            preview = "$pointer\nPlease read this",
            queuedCount = null,
        ))
        show(reviewing, ordinary)
        val label = string(R.string.agent_center_review_comments)
        val queued = string(R.string.agent_center_queued, "2")
        compose.onNodeWithTag("agent-thread-status-" + reviewing.row.key, useUnmergedTree = true)
            .assertTextEquals("$label · $queued")
        compose.onNodeWithTag("agent-thread-status-" + ordinary.row.key, useUnmergedTree = true)
            .assertTextEquals(pointer)
    }

    @Test fun longPressAnswersInDenyAlwaysAllowAllowOrderWithoutSelecting() {
        val atlas = waiting("atlas", answerable = true)
        show(atlas)
        row(atlas).performTouchInput { longClick() }
        val deny = menuAnswer(atlas, "atlas-no")
        val always = menuAnswer(atlas, "atlas-always")
        val allow = menuAnswer(atlas, "atlas-yes")
        deny.assertTextEquals(string(R.string.agent_center_permission_deny))
        always.assertTextEquals(string(R.string.agent_center_permission_always_allow))
        allow.assertTextEquals(string(R.string.agent_center_permission_allow))
        val tops = listOf(deny, always, allow).map { it.fetchSemanticsNode().boundsInRoot.top }
        assertEquals(tops.sorted(), tops)
        allow.performClick()
        compose.runOnIdle {
            assertEquals(listOf(atlas.row.key to AgentPromptAnswerChoice.Option("atlas-yes")), answers)
            assertTrue(selections.toString(), selections.isEmpty())
        }
    }

    @Test fun aPendingAnswerDisablesTheMenuAnswers() {
        val atlas = waiting("atlas", answerable = true)
        show(atlas, pending = setOf(atlas.row.key))
        row(atlas).performTouchInput { longClick() }
        menuAnswer(atlas, "atlas-yes").assertIsNotEnabled()
    }

    @Test fun anUnanswerableRowOffersItsTerminalInstead() {
        val atlas = waiting("atlas", answerable = false)
        show(atlas)
        row(atlas).performTouchInput { longClick() }
        menuAnswer(atlas, "atlas-yes").assertDoesNotExist()
        compose.onNodeWithTag("agent-row-terminal-${atlas.row.key}").assertIsDisplayed()
            .assertTextEquals(string(R.string.agent_center_open_terminal_to_answer))
            .performClick()
        compose.runOnIdle { assertEquals(listOf(atlas.row.key), terminals) }
    }

    private fun waiting(session: String, answerable: Boolean): AgentThreadDetail {
        val row = AgentThreadRow(
            key = canonicalAgentThreadKey("fixture-host", "claude", session), title = "Atlas retries", provider = "Claude", model = null,
            preview = "Proceed?", status = "waitingForInput", attention = "needsYou", location = "fixture", queuedCount = null,
            isFork = false, actionAvailable = answerable, spawnAvailable = false, forkAvailable = false,
            hostID = "fixture-host", providerID = "claude", providerSessionID = session, host = "fixture-host",
        )
        val signature = "$session-signature"
        val options = listOf(
            AgentPromptOption("$session-yes", "Yes", isDefault = true),
            AgentPromptOption("$session-always", "Always", isDefault = false),
            AgentPromptOption("$session-no", "No", isDefault = false),
        )
        val prompt = AgentPrompt("Bash command", "$ swift build", livePromptActionToken(signature), options,
            fresh = if (answerable) AgentFreshPrompt(signature, emptyList()) else null)
        return AgentThreadDetail(row, emptyList(), emptyList(), emptyList(), null, false, prompt = prompt)
    }
}
