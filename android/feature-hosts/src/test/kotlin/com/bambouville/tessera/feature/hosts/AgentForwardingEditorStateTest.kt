package com.bambouville.tessera.feature.hosts

import com.bambouville.tessera.data.*
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.*
import org.junit.Assert.*
import org.junit.Test

class AgentForwardingEditorStateTest {
    @Test fun untouchedEditorOmitsPermissionFromRepositorySave() = runBlocking<Unit> {
        val repository = CapturingHostRepository()
        val draft = HostDraft(displayName = "fixture", hostname = "fixture.invalid", port = 22, username = "alice", agentForwarding = true)
        for (value in listOf(false, true)) {
            try { AgentForwardingEditorState(value).save(repository, draft) } catch (_: CapturedSave) {}
            assertNull(requireNotNull(repository.captured).agentForwarding)
        }
        try { AgentForwardingEditorState(true).edited(false).save(repository, draft) } catch (_: CapturedSave) {}
        assertEquals(false, requireNotNull(repository.captured).agentForwarding)
    }
    @Test fun explicitEditsPreserveFalseSeparatelyFromAbsence() {
        assertEquals(false, AgentForwardingEditorState(true).edited(false).permissionForSave)
        assertEquals(true, AgentForwardingEditorState(false).edited(true).permissionForSave)
    }
}

private class CapturedSave : RuntimeException()
private class CapturingHostRepository : HostRepository {
    var captured: HostDraft? = null
    override val loadedHosts = MutableStateFlow<List<SavedHost>?>(emptyList())
    override fun observeHosts(): Flow<List<SavedHost>> = flowOf(emptyList())
    override suspend fun host(id: String): SavedHost? = null
    override suspend fun save(draft: HostDraft): SavedHost { captured = draft; throw CapturedSave() }
    override suspend fun delete(id: String) = false
    override suspend fun resolveRoute(hostId: String): List<SavedHost> = emptyList()
}
