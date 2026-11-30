package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import com.bambouville.tessera.core.bridge.SharedAgentValue
import com.bambouville.tessera.design.*
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertTrue
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

/** Run on a disposable phone and tablet; captures use the real header and composer. */
class AgentThreadBarComposeTest {
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>()

    private class Fixture : ChangesetAccess {
        var roots by mutableStateOf(1)
        var count by mutableStateOf(2)
        var files by mutableStateOf(1)
        var working by mutableStateOf(true)
        var locked by mutableStateOf(false)
        var draft by mutableStateOf("")
        var interrupts = 0
        var sends = 0
        var forks = 0
        val opens = mutableListOf<String>()
        var gate: CompletableDeferred<Unit>? = null
        val available = kotlinx.coroutines.flow.MutableStateFlow<String?>("initial")
        var lookupFails = false
        /** Lookups made with a route to the host. An unavailable emission's
         *  passive lookup runs only if the collector resumes before the next
         *  value conflates it, so counting it would make the test timing. */
        var lookups = 0
        override fun availability(hostId: String) = available
        override suspend fun locate(hostId: String, directory: String): ChangesetLocation? {
            if (available.value != null) lookups++
            gate?.await()
            if (lookupFails) return null
            return ChangesetLocation(directory, "main", count)
        }
        override fun open(hostId: String, directory: String, file: String?, agentId: String?) {
            opens += directory
        }
    }

    private fun show(fixture: Fixture = Fixture(), phone: Boolean = false): Fixture {
        compose.activityRule.scenario.onActivity { it.installFixture {
            val row = AgentThreadRow("thread", "review changes", "codex", "gpt", null,
                if (fixture.working) "working" else "idle", "none", "project · main", "2", false,
                true, true, true, hostID = "host", providerID = "codex", providerSessionID = "conversation-42",
                host = "mac mini", permissionMode = "auto", contextUsedTokens = "212000", totalCost = "1.24")
            val binding = SharedAgentValue.ObjectValue(mapOf(
                "capabilities" to SharedAgentValue.NumberValue("22"),
                "liveSessionID" to SharedAgentValue.StringValue("live-session"),
                "carrierGeneration" to SharedAgentValue.NumberValue("1"),
                "transport" to SharedAgentValue.StringValue("sshTmux"),
                "tmuxSession" to SharedAgentValue.StringValue("dev"),
                "paneID" to SharedAgentValue.StringValue("%2"),
            ))
            val edits = (1..fixture.roots).flatMap { index ->
                (1..fixture.files).map { file -> AgentBlock(title = "edit", body = "", kind = "edit", path = "/repo/$index/file$file.kt") }
            }
            val detail = AgentThreadDetail(row,
                listOf(AgentBlock(title = "", body = "Reviewing the changes.", kind = "text", recordID = "reply")),
                emptyList(), edits, binding, false)
            CompositionLocalProvider(LocalChangesetAccess provides fixture, LocalAgentCenterLocked provides fixture.locked) {
                TesseraTheme {
                    AgentDetailPane(detail = detail, draft = fixture.draft, onDraftChange = { fixture.draft = it },
                        onSend = { fixture.sends++ }, onInterrupt = { fixture.interrupts++ }, onPromptAnswer = { _, _ -> },
                        onNewestVisible = {}, onLoadMore = {}, onOpenTerminal = {}, onFork = { fixture.forks++ },
                        onStartSpeech = {}, modifier = Modifier.fillMaxSize().safeDrawingPadding(),
                        onBack = if (phone) ({}) else null)
                }
            }
        } }
        return fixture
    }

    @Test fun lockingClosesThreadInfoAndUnlockingDoesNotReopenIt() {
        val fixture = show()
        compose.onNodeWithTag("agent-more").performClick()
        compose.onNodeWithTag("agent-info").performClick()
        compose.onNodeWithTag("agent-thread-info").assertExists()
        compose.runOnIdle { fixture.locked = true }
        compose.onNodeWithTag("agent-thread-info").assertDoesNotExist()
        compose.runOnIdle { fixture.locked = false }
        compose.onNodeWithTag("agent-thread-info").assertDoesNotExist()
    }

    @Test fun barHasOnlyThreeActionsAndSingleLocationOpensDirectly() {
        val fixture = show()
        compose.onNodeWithTag("agent-changes").assertExists()
        compose.onAllNodes(hasAnyAncestor(hasTestTag("agent-thread-top-bar")) and hasClickAction()).assertCountEquals(3)
        compose.onNodeWithTag("agent-changes").assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "2"))
        compose.onNodeWithTag("agent-changes").performClick()
        compose.runOnIdle { assertEquals(listOf("/repo/1"), fixture.opens) }
        compose.onNodeWithTag("agent-changeset-card").assertDoesNotExist()
    }

    @Test fun resolvingHasNoGlyphAndZeroChangesShowsCountAndRefreshes() {
        val deferred = CompletableDeferred<Unit>()
        val fixture = show(Fixture().apply { gate = deferred; count = 0 })
        compose.onNodeWithTag("agent-changes").assertDoesNotExist()
        compose.runOnIdle { deferred.complete(Unit) }
        compose.waitForIdle()
        compose.onNodeWithTag("agent-changes").assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "0"))
        compose.onNodeWithTag("agent-changes").performClick()
        compose.runOnIdle { assertEquals(listOf("/repo/1"), fixture.opens); fixture.count = 3; fixture.files = 2 }
        val refreshedCount = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "3")
        compose.waitUntil(5_000) { compose.onAllNodes(hasTestTag("agent-changes") and refreshedCount).fetchSemanticsNodes().size == 1 }
        compose.onNodeWithTag("agent-changes").assert(refreshedCount)
        compose.runOnIdle { fixture.roots = 0 }
        compose.onNodeWithTag("agent-changes").assertDoesNotExist()
    }

    @Test fun foregroundAndReconnectEventsRetryAFailedLookupWithoutChangingTheThread() {
        val fixture = show(Fixture().apply { lookupFails = true })
        compose.onNodeWithTag("agent-changes").assertDoesNotExist()
        compose.runOnIdle { assertEquals(1, fixture.lookups); fixture.available.value = null }
        compose.waitForIdle()
        compose.runOnIdle { fixture.lookupFails = false; fixture.available.value = "foreground-2" }
        compose.onNodeWithTag("agent-changes").assertExists()
        compose.runOnIdle { assertEquals(2, fixture.lookups); fixture.available.value = null }
        // A lost route keeps a known repository: only an attempt that could
        // reach the host drops one (3100f26de).
        compose.waitForIdle()
        compose.onNodeWithTag("agent-changes").assertExists()
        compose.runOnIdle { fixture.available.value = "connection-2" }
        compose.onNodeWithTag("agent-changes").assertExists()
        compose.runOnIdle { assertEquals(3, fixture.lookups) }
    }

    @Test fun severalLocationsOfferSeparateReviews() {
        val fixture = show(Fixture().apply { roots = 2 })
        compose.onNodeWithTag("agent-changes").performClick()
        compose.onNodeWithText("1 · main · ± 2").assertExists()
        compose.onNodeWithText("2 · main · ± 2").performClick()
        compose.runOnIdle { assertEquals(listOf("/repo/2"), fixture.opens) }
    }

    @Test fun moreOrdersInfoBeforeForkAndInfoRetainsMetadata() {
        val fixture = show(phone = true)
        compose.onNodeWithText("project · main", substring = true).assertDoesNotExist()
        compose.onNodeWithTag("agent-more").performClick()
        val info = compose.onNodeWithTag("agent-info").fetchSemanticsNode().boundsInRoot
        val fork = compose.onNodeWithTag("agent-fork").fetchSemanticsNode().boundsInRoot
        assertTrue(info.top < fork.top)
        compose.onAllNodes(hasAnyAncestor(hasTestTag("agent-more-menu")) and hasClickAction()).assertCountEquals(2)
        compose.onNodeWithTag("agent-fork").performClick()
        compose.runOnIdle { assertEquals(1, fixture.forks) }
        compose.onNodeWithTag("agent-more").performClick()
        compose.onNodeWithTag("agent-info").performClick()
        compose.onNodeWithText("codex · gpt · project · main").assertExists()
        compose.onNodeWithText("conversation-42").assertExists()
        compose.onNodeWithText("Host mac mini · sshTmux · Session dev · Pane %2").assertExists()
        compose.onNodeWithText("Mode auto", substring = true).assertExists()
        compose.onNodeWithText("tokens", substring = true).assertExists()
        compose.onNodeWithText("$1.24", substring = true).assertExists()
        compose.onNodeWithText("/repo/1").assertExists()
    }

    @Test fun stopInterruptsAndRemainsBesideSendWhileWorking() {
        val fixture = show()
        compose.onNodeWithTag("agent-interrupt").assertContentDescriptionEquals("Interrupt").performClick()
        compose.runOnIdle { assertEquals(1, fixture.interrupts); fixture.draft = "queued prompt" }
        compose.onNodeWithTag("agent-send").assertExists()
        compose.onNodeWithTag("agent-interrupt").performClick()
        compose.onNodeWithTag("agent-send").performClick()
        compose.runOnIdle { assertEquals(2, fixture.interrupts); assertEquals(1, fixture.sends); fixture.working = false }
        compose.onNodeWithTag("agent-interrupt").assertDoesNotExist()
    }

    @Test fun captureThreadBarCases() {
        var phone = false
        compose.activityRule.scenario.onActivity { phone = it.resources.configuration.screenWidthDp < 760 }
        val fixture = show(phone = phone)
        capture("bar-with-changes-stop-empty")
        compose.runOnIdle { fixture.roots = 0 }
        capture("bar-without-changes")
        compose.runOnIdle { fixture.roots = 2 }
        compose.onNodeWithTag("agent-changes").performClick()
        compose.onNodeWithText("1 · main · ± 2").assertExists()
        capture("locations")
        val instrumentation = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation()
        instrumentation.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        compose.onNodeWithTag("agent-more").performClick()
        capture("more")
        compose.onNodeWithTag("agent-info").performClick()
        capture("info")
        instrumentation.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        compose.onNodeWithTag("agent-thread-info").assertDoesNotExist()
        compose.onNodeWithTag("agent-composer").performClick()
        compose.onNodeWithTag("agent-interrupt").assertIsDisplayed()
        capture("stop-empty-keyboard")
        compose.onNodeWithTag("agent-composer").performTextInput("queued prompt")
        compose.onNodeWithTag("agent-interrupt").assertIsDisplayed()
        capture("stop-typed-keyboard")
    }

    private fun capture(name: String) {
        compose.waitForIdle()
        android.os.SystemClock.sleep(400)
        val automation = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-thread-bar").close()
        automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-thread-bar/$name.png").let {
            android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use { stream -> stream.readBytes() }
        }
    }
}
