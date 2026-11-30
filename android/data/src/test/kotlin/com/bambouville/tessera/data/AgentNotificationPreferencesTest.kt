package com.bambouville.tessera.data

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentNotificationPreferencesTest {
    @Test fun absentNotificationPreferenceDefaultsOnButAStoredFalseWins() = runBlocking {
        withStore { preferences, store ->
            assertTrue(AppPreferences().agentCenterNotificationsEnabled)
            assertTrue(preferences.values.first().agentCenterNotificationsEnabled)
            // Seed the historical raw key, rather than only testing a data-class copy.
            store.edit { it[booleanPreferencesKey("agent_center_notifications_enabled")] = false }
            val oldInstall = preferences.values.first()
            assertFalse(oldInstall.agentCenterNotificationsEnabled)
            assertTrue(oldInstall.agentCenterNotifyInputEnabled)
            assertTrue(oldInstall.agentCenterNotifyFinishedEnabled)
            assertTrue(oldInstall.agentCenterNotifyFailedEnabled)
            assertTrue(oldInstall.agentCenterNotifyDetailsEnabled)
            assertTrue(AppPreferences().agentCenterNotifyDetailsEnabled)
        }
    }

    @Test fun automaticReceiptIsAtomicAcrossConcurrentClaimants() = runBlocking {
        withStore { preferences, _ ->
            assertFalse(preferences.values.first().agentNotificationPermissionAutoAsked)
            val claims = List(8) { async { preferences.claimAgentNotificationPermissionAutoAsk() } }.awaitAll()
            assertEquals(1, claims.count { it })
            assertTrue(preferences.values.first().agentNotificationPermissionAutoAsked)
            assertFalse(preferences.claimAgentNotificationPermissionAutoAsk())
        }
    }

    @Test fun receiptAndStoredOffSurviveClosingAndReopeningDataStore() = runBlocking {
        val directory = Files.createTempDirectory("agent-permission").toFile()
        val file = File(directory, "preferences.preferences_pb")
        try {
            withStore(file) { preferences, _ ->
                preferences.updateAgentCenterNotificationsEnabled(false)
                preferences.updateAgentCenterNotifyInputEnabled(false)
                preferences.updateAgentCenterNotifyFinishedEnabled(false)
                preferences.updateAgentCenterNotifyFailedEnabled(false)
                preferences.updateAgentCenterNotifyDetailsEnabled(false)
                assertTrue(preferences.claimAgentNotificationPermissionAutoAsk())
            }
            withStore(file) { preferences, _ ->
                val restored = preferences.values.first()
                assertFalse(restored.agentCenterNotificationsEnabled)
                assertFalse(restored.agentCenterNotifyInputEnabled)
                assertFalse(restored.agentCenterNotifyFinishedEnabled)
                assertFalse(restored.agentCenterNotifyFailedEnabled)
                assertFalse(restored.agentCenterNotifyDetailsEnabled)
                assertTrue(restored.agentNotificationPermissionAutoAsked)
                assertFalse(preferences.claimAgentNotificationPermissionAutoAsk())
            }
        } finally { directory.deleteRecursively() }
    }

    private suspend fun withStore(
        file: File? = null,
        block: suspend CoroutineScope.(AndroidAppPreferences, androidx.datastore.core.DataStore<androidx.datastore.preferences.core.Preferences>) -> Unit,
    ) {
        val directory = if (file == null) Files.createTempDirectory("agent-permission").toFile() else null
        val job = SupervisorJob()
        val scope = CoroutineScope(Dispatchers.IO + job)
        val store = PreferenceDataStoreFactory.create(scope = scope) {
            file ?: File(requireNotNull(directory), "preferences.preferences_pb")
        }
        try { scope.block(AndroidAppPreferences(store), store) }
        finally {
            scope.cancel()
            job.join()
            directory?.deleteRecursively()
        }
    }
}
