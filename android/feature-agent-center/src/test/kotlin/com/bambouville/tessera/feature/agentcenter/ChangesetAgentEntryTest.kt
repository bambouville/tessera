package com.bambouville.tessera.feature.agentcenter

import org.junit.Assert.*
import org.junit.Test

class ChangesetAgentEntryTest {
    @Test fun oneEditUsesOnlyTheProvenThreadDirectoryForItsAllChangesLink() {
        val block = AgentBlock(kind = "edit", title = "edit", body = "", path = "src/file.kt", diff = "+new")
        assertEquals("/repo/.worktrees/fix/src/file.kt", block.artifactChange("host", directory = "/repo/.worktrees/fix")?.path)
        assertEquals("src/file.kt", block.artifactChange("host")?.path)
        assertNull(block.artifactChange(""))
    }
}
