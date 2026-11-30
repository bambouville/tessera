package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.design.*
import com.bambouville.tessera.files.ChangesetFolderEntry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ChangesetEntryComposeTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()

    @Test fun phoneEntryRetriesWhenRouteArrivesAndShowsMembershipBeforeCount() {
        val available = MutableStateFlow<String?>(null)
        val count = CompletableDeferred<Unit>()
        val access = object : ChangesetAccess {
            override fun availability(hostId: String) = available
            override suspend fun locate(hostId: String, directory: String): ChangesetLocation? = error("use updates")
            override fun locateUpdates(hostId: String, directory: String) = flow<ChangesetLocation?> {
                if (available.value == null) { emit(null); return@flow }
                emit(ChangesetLocation("/repo", "fixture-branch", -1))
                count.await()
                emit(ChangesetLocation("/repo", "fixture-branch", 2))
            }
            override fun open(hostId: String, directory: String, file: String?, agentId: String?) {}
        }
        compose.activity.installFixture {
            TesseraTheme {
                CompositionLocalProvider(LocalChangesetAccess provides access) {
                    Column(Modifier.requiredWidth(320.dp)) { ChangesetFolderEntry("host", "/repo/inside") }
                }
            }
        }
        compose.onNodeWithTag("changeset-files-entry").assertDoesNotExist()
        compose.runOnIdle { available.value = "route-1" }
        compose.waitUntil(5_000) { compose.onAllNodesWithTag("changeset-files-entry").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("fixture-branch ›", substring = true).assertExists()
        val pending = compose.activity.getString(com.bambouville.tessera.files.R.string.files_changes_here)
        compose.onNodeWithText("± $pending").assertExists()
        compose.runOnIdle { count.complete(Unit) }
        val counted = compose.activity.resources.getQuantityString(com.bambouville.tessera.files.R.plurals.files_changes_count, 2, 2)
        compose.waitUntil(5_000) { compose.onAllNodesWithText("± $counted").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("changeset-files-entry").assertHasClickAction()
    }
}
