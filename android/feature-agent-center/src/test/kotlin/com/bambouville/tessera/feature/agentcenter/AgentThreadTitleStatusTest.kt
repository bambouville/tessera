package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.core.bridge.*
import org.junit.Assert.*
import org.junit.Test

class AgentThreadTitleStatusTest {
    private fun entry(state: SharedProgramStatusState, kind: SharedProgramStatusBlockedKind? = null) =
        SharedProgramStatusEntry(SharedProgramStatusTerminal.Raw, emptyList(), state, kind, 40,
            null, null, null, false, false, 1, null, null)

    /** After a reconnect the root is historical; a child's fresh report must still reach the title. */
    @Test fun freshChildReportOutranksAHistoricalRoot() {
        val root = entry(SharedProgramStatusState.DONE).copy(isHistorical = true, progress = null, updateToken = 1)
        val child = entry(SharedProgramStatusState.WORKING).copy(idPath = listOf("job"), updateToken = 2)
        assertNull(currentProgramStatusEntry(SharedProgramStatusTerminalSnapshot(SharedProgramStatusTerminal.Raw, listOf(root), root, null)))
        val terminal = SharedProgramStatusTerminalSnapshot(SharedProgramStatusTerminal.Raw, listOf(root, child), root, null)
        assertEquals(child, currentProgramStatusEntry(terminal))
        val resolved = resolveAgentThreadTitleStatus(currentProgramStatusEntry(terminal), true, "idle", "none")
        assertEquals(AgentThreadTitleStatus.Word.Working, resolved?.word)
        assertEquals(40, resolved?.progress)
        val freshRoot = root.copy(isHistorical = false, updateToken = 3)
        assertEquals(freshRoot, currentProgramStatusEntry(SharedProgramStatusTerminalSnapshot(
            SharedProgramStatusTerminal.Raw, listOf(freshRoot, child), freshRoot, null)))
        assertNull(currentProgramStatusEntry(null))
    }

    @Test fun currentOscOwnsEveryWordToneAndProgress() {
        val cases = listOf(
            Triple(SharedProgramStatusState.IDLE, AgentThreadTitleStatus.Word.Ready, AgentThreadTitleStatus.Tone.Muted),
            Triple(SharedProgramStatusState.WORKING, AgentThreadTitleStatus.Word.Working, AgentThreadTitleStatus.Tone.Green),
            Triple(SharedProgramStatusState.BLOCKED, AgentThreadTitleStatus.Word.NeedsInput, AgentThreadTitleStatus.Tone.Amber),
            Triple(SharedProgramStatusState.DONE, AgentThreadTitleStatus.Word.Finished, AgentThreadTitleStatus.Tone.Green),
            Triple(SharedProgramStatusState.ERROR, AgentThreadTitleStatus.Word.Failed, AgentThreadTitleStatus.Tone.Red),
        )
        cases.forEach { (state, word, tone) ->
            assertEquals(AgentThreadTitleStatus(word, tone, 40), resolveAgentThreadTitleStatus(entry(state), true, "idle", "needsYou"))
        }
        listOf(SharedProgramStatusBlockedKind.PERMISSION to AgentThreadTitleStatus.Word.NeedsApproval,
            SharedProgramStatusBlockedKind.QUESTION to AgentThreadTitleStatus.Word.NeedsAnswer,
            SharedProgramStatusBlockedKind.AUTH to AgentThreadTitleStatus.Word.SignInNeeded).forEach { (kind, word) ->
            assertEquals(AgentThreadTitleStatus(word, AgentThreadTitleStatus.Tone.Amber, 40),
                resolveAgentThreadTitleStatus(entry(SharedProgramStatusState.BLOCKED, kind), true, "working", "none"))
        }
    }

    @Test fun historicalDisabledAndMissingOscUseFallbackWithoutProgress() {
        val report = entry(SharedProgramStatusState.ERROR)
        val expected = AgentThreadTitleStatus(AgentThreadTitleStatus.Word.Working, AgentThreadTitleStatus.Tone.Green)
        assertEquals(expected, resolveAgentThreadTitleStatus(report.copy(isHistorical = true), true, "working", "none"))
        assertEquals(expected, resolveAgentThreadTitleStatus(report, false, "working", "none"))
        assertEquals(expected, resolveAgentThreadTitleStatus(null, true, "working", "none"))
    }

    @Test fun fallbackCoversEveryStateAndNeedsYouOverridesIdle() {
        listOf(
            Triple("working", AgentThreadTitleStatus.Word.Working, AgentThreadTitleStatus.Tone.Green),
            Triple("waitingForInput", AgentThreadTitleStatus.Word.NeedsInput, AgentThreadTitleStatus.Tone.Amber),
            Triple("finished", AgentThreadTitleStatus.Word.Finished, AgentThreadTitleStatus.Tone.Green),
            Triple("idle", AgentThreadTitleStatus.Word.Ready, AgentThreadTitleStatus.Tone.Muted),
            Triple("unavailable", AgentThreadTitleStatus.Word.Unavailable, AgentThreadTitleStatus.Tone.Muted),
        ).forEach { (status, word, tone) ->
            assertEquals(AgentThreadTitleStatus(word, tone), resolveAgentThreadTitleStatus(null, true, status, "none"))
        }
        assertEquals(AgentThreadTitleStatus(AgentThreadTitleStatus.Word.NeedsInput, AgentThreadTitleStatus.Tone.Amber),
            resolveAgentThreadTitleStatus(null, true, "idle", "needsYou"))
        assertNull(resolveAgentThreadTitleStatus(null, true, "", "none"))
    }
}
