package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.core.bridge.SharedAgentValue
import com.bambouville.tessera.core.bridge.SharedProgramStatusEntry
import com.bambouville.tessera.core.bridge.SharedProgramStatusState
import com.bambouville.tessera.core.bridge.SharedProgramStatusTerminal
import com.bambouville.tessera.design.ChangesetLocation
import org.junit.Assert.*
import org.junit.Test

class AgentThreadBarTest {
    @Test fun interruptRequiresWorkingActionAndCapability() {
        assertTrue(detail().canInterruptFromComposer())
        for (status in listOf("idle", "finished", "waitingForInput", "unavailable"))
            assertFalse(detail(status = status).canInterruptFromComposer())
        assertFalse(detail(actions = false).canInterruptFromComposer())
        assertFalse(detail(capabilities = "2").canInterruptFromComposer())
        assertFalse(detail().copy(binding = null).canInterruptFromComposer())
    }

    @Test fun interruptUsesCurrentEnabledProgramStatus() {
        for (state in SharedProgramStatusState.entries) {
            val program = SharedProgramStatusEntry(SharedProgramStatusTerminal.Raw, emptyList(), state, null, null,
                null, null, null, false, false, 1, null, null)
            assertEquals(state == SharedProgramStatusState.WORKING, detail().canInterruptFromComposer(program))
            assertTrue(detail().canInterruptFromComposer(program, enabled = false))
            assertTrue(detail().canInterruptFromComposer(program.copy(isHistorical = true)))
            for (status in listOf("idle", "finished", "waitingForInput", "unavailable"))
                assertFalse(detail(status = status).canInterruptFromComposer(program))
            assertFalse(detail(actions = false).canInterruptFromComposer(program))
            assertFalse(detail(capabilities = "2").canInterruptFromComposer(program))
            assertFalse(detail().copy(binding = null).canInterruptFromComposer(program))
        }
    }

    @Test fun directoriesKeepWorktreesSeparateAndRelativePathsProven() {
        assertEquals(listOf("/repo/one", "/repo/one/src", "/repo/two"),
            agentChangesetDirectories(listOf("/repo/one/a", "/repo/two/b", "/repo/one/c", "src/d"), listOf("/repo/one")))
        assertEquals(emptyList<String>(), agentChangesetDirectories(listOf("relative/a"), emptyList()))
        assertEquals(emptyList<String>(), agentChangesetDirectories(listOf("relative/a"), listOf("/one", "/two")))
    }

    @Test fun repositoryTitlesShowZeroAndLeaveOutAnUnreadCount() {
        assertEquals("one · main · ± 0", ChangesetLocation("/repo/one", "main", 0).threadBarTitle())
        assertEquals("one · main · ± 3", ChangesetLocation("/repo/one", "main", 3).threadBarTitle())
        assertEquals("one · main", ChangesetLocation("/repo/one", "main", -1).threadBarTitle())
    }

    @Test fun invalidDirectoriesNeverReachRepositoryLookup() {
        assertEquals(emptyList<String>(), agentChangesetDirectories(listOf("", "~user/file", "/bad\u0000/file"), emptyList()))
        assertEquals(emptyList<String>(), agentChangesetDirectories(listOf("a"), listOf("relative")))
        assertEquals(listOf("/"), agentChangesetDirectories(listOf("/file"), emptyList()))
    }

    private fun detail(status: String = "working", actions: Boolean = true, capabilities: String = "6"): AgentThreadDetail {
        val row = AgentThreadRow("thread", "title", "codex", null, null, status, "none", "repo · main",
            null, false, actions, false, false)
        return AgentThreadDetail(row, emptyList(), emptyList(), emptyList(),
            SharedAgentValue.ObjectValue(mapOf("capabilities" to SharedAgentValue.NumberValue(capabilities))), false)
    }
}
