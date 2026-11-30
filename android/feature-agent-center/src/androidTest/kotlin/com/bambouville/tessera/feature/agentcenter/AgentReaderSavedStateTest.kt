package com.bambouville.tessera.feature.agentcenter

import androidx.activity.ComponentActivity
import androidx.compose.runtime.remember
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class AgentReaderSavedStateTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun expandedToolEntriesSeedAFreshReaderFromActivitySavedState() {
        val restoration = StateRestorationTester(compose)
        var current: AgentThreadReader? = null
        restoration.setContent {
            val reader = remember { AgentThreadReader(false) }
            rememberAgentToolEntries(reader)
            current = reader
        }
        lateinit var previous: AgentThreadReader
        compose.runOnIdle { previous = current!!; previous.expandedToolEntries = listOf("tool-17", "tool-31") }
        restoration.emulateSavedInstanceStateRestore()
        compose.runOnIdle {
            assertTrue(previous !== current)
            assertEquals(listOf("tool-17", "tool-31"), current!!.expandedToolEntries)
        }
    }

    @Test fun savedToolEntriesBelongToTheLastShownThread() {
        val restoration = StateRestorationTester(compose)
        var selected by mutableStateOf("a")
        var current: AgentThreadReader? = null
        restoration.setContent {
            val readers = remember { AgentReaderPresentation() }
            val reader = readers.thread(selected, false)
            rememberAgentToolEntries(reader)
            current = reader
        }
        compose.runOnIdle { current!!.expandedToolEntries = listOf("a-17"); selected = "b" }
        compose.waitForIdle()
        compose.runOnIdle { current!!.expandedToolEntries = listOf("b-31", "b-43") }
        restoration.emulateSavedInstanceStateRestore()
        compose.runOnIdle { assertEquals(listOf("b-31", "b-43"), current!!.expandedToolEntries) }
    }

}
