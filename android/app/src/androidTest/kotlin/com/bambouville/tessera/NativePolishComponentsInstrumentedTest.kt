package com.bambouville.tessera

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.bambouville.tessera.design.TesseraButton
import com.bambouville.tessera.design.TesseraDialog
import com.bambouville.tessera.design.TesseraFormDialog
import com.bambouville.tessera.design.TesseraTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

/** Host-free checks for the shared Material controls and the compact thread shell. */
class NativePolishComponentsInstrumentedTest {
    @get:Rule val compose = createComposeRule()

    @Test fun recoveryActionsRemainVisibleWithALongDialogBody() {
        val labels = listOf("Help", "Delete stale integration", "Cancel", "Retry connection")
        val clicks = mutableListOf<String>()
        compose.setContent {
            TesseraTheme {
                TesseraDialog("Connection recovery", {}, actions = {
                    labels.forEach { label -> TesseraButton(label, { clicks += label }, compact = true) }
                }) { Text("Recovery details. ".repeat(200)) }
            }
        }
        labels.forEach { compose.onNodeWithText(it).assertIsDisplayed().performClick() }
        compose.runOnIdle { assertEquals(labels, clicks) }
    }

    @Test fun editorExposesCloseAndKeepsConfirmationDisabledUntilValid() {
        var closed = false
        compose.setContent {
            TesseraTheme {
                TesseraFormDialog("Edit host", { closed = true }, "Cancel", "Save", {}, submitEnabled = false) {
                    Text("Editor content")
                }
            }
        }
        compose.onNodeWithText("Save").assertIsNotEnabled()
        compose.onNodeWithContentDescription("Cancel").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(true, closed) }
    }

    @Test fun threadOwnsBottomEdgeAndTheListRestoresNavigation() {
        var inThread by mutableStateOf(true)
        compose.setContent {
            TesseraTheme {
                CompactRootScaffold(CompactRootTab.Agents, true, {}, Modifier.fillMaxSize(), hideBottomBar = inThread) {
                    Text("Thread content")
                }
            }
        }
        compose.onNodeWithTag("root-agents").assertDoesNotExist()
        compose.onNodeWithText("Thread content").assertIsDisplayed()
        compose.runOnIdle { inThread = false }
        compose.onNodeWithTag("root-agents").assertIsDisplayed()
    }
}
