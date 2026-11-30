package com.bambouville.tessera

import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import org.junit.Assume.assumeTrue
import com.bambouville.tessera.feature.agentcenter.AgentBackNavigationEndpoint
import androidx.lifecycle.Lifecycle
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.data.AndroidHostRepository
import com.bambouville.tessera.data.AndroidAppPreferences
import com.bambouville.tessera.data.AndroidSessionRestoreRepository
import com.bambouville.tessera.data.HostDraft
import com.bambouville.tessera.data.SessionRestoreRecord
import com.bambouville.tessera.data.TransportKinds
import kotlinx.coroutines.flow.MutableStateFlow
import com.bambouville.tessera.feature.agentcenter.AgentCenterPresenter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.After
import java.util.UUID
import com.bambouville.tessera.feature.session.LiveSessionStore
import com.bambouville.tessera.onboarding.OnboardingPresentation
import com.bambouville.tessera.onboarding.onboardingPresentation
import org.junit.Before

/**
 * The system back gesture is in-app navigation, not an exit.
 *
 * Android routes the edge swipe through the same dispatcher as the three-button
 * back key, so a screen that registers no callback silently hands the gesture to
 * the activity — which is how a swipe from inside a live terminal used to leave
 * the app instead of returning to the tab bar. These press the dispatcher
 * directly, which is exactly what the gesture and the key both do.
 */
@RunWith(AndroidJUnit4::class)
class BackNavigationInstrumentedTest {
    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    @Before
    fun dismissTheFirstStartCardBeforeTestingNavigation() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val presentation = runBlocking {
            val preferences = AndroidAppPreferences(context).values.first()
            val hosts = AndroidHostRepository(context).observeHosts().first()
            onboardingPresentation(hosts.size, preferences.hasSeenWelcome, preferences.lastSeenWhatsNewVersion)
        }
        if (presentation != OnboardingPresentation.None) {
            waitForTag("onboarding-dim")
            pressBack()
        }
        waitForTag("root-hosts")
    }

    /**
     * A session opened here outlives this Activity now, and every case in this
     * module shares one process — so a terminal left open by this class is a
     * terminal the next class launches into. Whoever opens one puts it back.
     */
    @After
    fun endEverySessionThisClassOpened() {
        LiveSessionStore.resetForTests()
    }

    @Test
    fun backLeavesTheTerminalForTheTabBar() {
        val token = System.currentTimeMillis().toString()
        val displayName = "Back $token"
        // A UUID, because that is what a session id is. The shared persist plan
        // takes them as `[UUID]`, so a readable fixture string reached the ABI,
        // failed to decode, and came back as the core's one -1 — which the JNI
        // reports as `shared restore persist plan failed` from whichever write
        // happened to run next.
        val sessionId = UUID.randomUUID().toString()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val hosts = AndroidHostRepository(context)
        val restore = AndroidSessionRestoreRepository(context)
        // A dormant restore record is what puts a host on the Sessions tab, and
        // a Sessions row presents its terminal without opening a transport —
        // the only route into the session screen that automation may take. The
        // hostname is unroutable regardless, so nothing here can reach a host.
        val host = runBlocking {
            hosts.save(
                HostDraft(
                    displayName = displayName,
                    hostname = "back-$token.example",
                    port = 2222,
                    username = "tester",
                    transportKind = TransportKinds.SSH,
                ),
            )
        }
        val record = SessionRestoreRecord(
            sessionId = sessionId,
            hostId = host.id,
            transportKind = TransportKinds.SSH,
            tmuxTarget = null,
            lastSelection = null,
            reconnectRequired = true,
            updatedAtEpochMilliseconds = System.currentTimeMillis(),
        )

        try {
            waitForTag("root-sessions")
            compose.onNodeWithTag("root-sessions").performClick()
            seedUntilTheSessionRowSurvives(displayName) {
                runBlocking {
                    if (restore.record(sessionId) == null) restore.save(record)
                }
            }
            compose.onNodeWithText(displayName).performClick()

            waitForTag("session-switcher-button")
            compose.onNodeWithTag("session-switcher-button").assertIsDisplayed()
            // The tab bar is gone while a session is presented; that absence is
            // what the gesture has to undo.
            assertTrue(compose.onAllNodesWithTag("root-sessions").fetchSemanticsNodes().isEmpty())

            pressBack()

            waitForTag("root-sessions")
            compose.onNodeWithTag("root-sessions").assertIsDisplayed()
            // And it stayed inside the app. Had the gesture reached the
            // activity, Android would have moved the task to the background,
            // which is the bug this test exists for.
            assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
        } finally {
            runBlocking {
                restore.deleteForHost(host.id)
                hosts.observeHosts().first().firstOrNull { it.id == host.id }?.let {
                    hosts.delete(it.id)
                }
            }
        }
    }

    @Test
    fun backLeavesASettingsSectionForTheSettingsList() {
        compose.onNodeWithTag("root-settings").performClick()
        waitForText("Appearance")
        compose.onNodeWithText("Appearance").performClick()
        waitForText("Terminal font")

        pressBack()

        waitForText("Sync & continuity")
        compose.onNodeWithText("Sync & continuity").performScrollTo().assertIsDisplayed()
    }

    @Test
    fun agentsSettingsShowsAgentControlsAndReturnsToTheSettingsList() = withAgentCenterEnabled {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val summary = context.getString(R.string.app_settings_agents_summary)
        val agentCenter = context.getString(R.string.app_agent_center)
        val notifications = context.getString(R.string.app_agent_notifications)

        compose.onNodeWithTag("root-settings").performClick()
        waitForText(summary)
        compose.onNodeWithText("Experimental").assertDoesNotExist()
        compose.onNodeWithText(summary).performScrollTo().performClick()

        waitForText(agentCenter)
        compose.onNodeWithText(agentCenter).assertIsDisplayed()
        compose.onNodeWithText(notifications).assertIsDisplayed()
        for (id in listOf(R.string.app_agent_notify_input, R.string.app_agent_notify_finished, R.string.app_agent_notify_failed, R.string.app_agent_notify_details)) {
            compose.onNodeWithText(context.getString(id)).performScrollTo().assertIsDisplayed().assertIsNotEnabled()
        }

        pressBack()

        waitForText(summary)
        compose.onNodeWithText(summary).assertIsDisplayed()
        compose.onNodeWithText(agentCenter).assertDoesNotExist()
    }

    @Test
    fun backLeavesADestinationPageForTheSettingsList() {
        // Diagnostics, known hosts and pairing return early from the settings
        // landing, so the section page's own handler is not composed over them.
        // Each carries the shared sub-page header, and that is what answers.
        compose.onNodeWithTag("root-settings").performClick()
        waitForText("Diagnostics")
        compose.onNodeWithText("Diagnostics").performScrollTo().performClick()
        waitForText("Debug log")

        pressBack()

        waitForText("Sync & continuity")
        compose.onNodeWithText("Sync & continuity").performScrollTo().assertIsDisplayed()
    }

    @Test
    fun backLeavesKeysForSettingsThenThePreviousTab() {
        waitForTag("root-sessions")
        compose.onNodeWithTag("root-sessions").performClick()
        compose.onNodeWithTag("root-settings").performClick()
        waitForText("Keys")
        compose.onNodeWithText("Keys").performScrollTo().performClick()
        waitForTag("identity-name")

        pressBack()

        waitForText("Sync & continuity")
        compose.onNodeWithTag("root-settings").assertIsSelected()
        assertTrue(compose.onAllNodesWithTag("identity-name").fetchSemanticsNodes().isEmpty())

        pressBack()

        compose.onNodeWithTag("root-sessions").assertIsSelected()
        assertTrue(compose.onAllNodesWithText("Sync & continuity").fetchSemanticsNodes().isEmpty())
        assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
    }

    @Test
    fun backLeavesKnownHostsForSettingsThenArtifacts() {
        waitForTag("root-artifacts")
        compose.onNodeWithTag("root-artifacts").performClick()
        compose.onNodeWithTag("root-settings").performClick()
        waitForText("Known hosts")
        compose.onNodeWithText("Known hosts").performScrollTo().performClick()
        compose.onNodeWithTag("root-settings").assertIsSelected()

        pressBack()

        waitForText("Sync & continuity")
        compose.onNodeWithTag("root-settings").assertIsSelected()

        pressBack()

        compose.onNodeWithTag("root-artifacts").assertIsSelected()
        assertTrue(compose.onAllNodesWithText("Sync & continuity").fetchSemanticsNodes().isEmpty())
        assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
    }

    @Test
    fun backLeavesAgentsRootForHosts() = withAgentCenterEnabled {
        compose.onNodeWithTag("root-sessions").performClick()
        compose.onNodeWithTag("root-agents").performClick()
        compose.onNodeWithTag("agent-search").assertIsDisplayed()

        pressBack()

        compose.onNodeWithTag("root-hosts").assertIsSelected()
        assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
    }

    @Test
    fun backPopsAgentsThreadThenLeavesTheListForHosts() = popAgentsThreadThenLeaveTheList {
        InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
    }

    /** The reported case: a predictive back swipe from the screen edge under gesture navigation. */
    @Test
    fun edgeSwipePopsAgentsThreadThenLeavesTheListForHosts() = withGestureNavigation {
        popAgentsThreadThenLeaveTheList {
            val metrics = compose.activity.resources.displayMetrics
            val y = metrics.heightPixels / 2
            shell("input touchscreen swipe 2 $y ${metrics.widthPixels * 3 / 5} $y 300")
        }
    }

    private fun popAgentsThreadThenLeaveTheList(systemBack: () -> Unit) {
        assumeTrue("Run on a phone below the 760dp split threshold", screenWidthDp() < 760)
        withAgentCenterEnabled {
            withAgentThread { endpoint ->
                compose.onNodeWithTag("agent-search").assertDoesNotExist()
                compose.onNodeWithTag("agent-thread-detail").assertIsDisplayed()

                // System back reaches the app's OnBackInvokedCallback on the main thread
                // after the injected input has finished; wait for the list, not for idle.
                systemBack()
                waitForTag("agent-search")

                compose.onNodeWithTag("root-agents").assertIsSelected()
                compose.onNodeWithTag("agent-search").assertIsDisplayed()
                compose.onNodeWithTag("agent-thread-${endpoint.threadKey}").assertIsDisplayed()
                compose.onNodeWithTag("agent-thread-detail").assertDoesNotExist()
                assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)

                systemBack()
                compose.waitUntil(timeoutMillis = 5_000) {
                    runCatching { compose.onNodeWithTag("root-hosts").assertIsSelected() }.isSuccess
                }

                compose.onNodeWithTag("root-hosts").assertIsSelected()
                assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
            }
        }
    }

    private fun shell(command: String): String =
        android.os.ParcelFileDescriptor.AutoCloseInputStream(InstrumentationRegistry.getInstrumentation().uiAutomation
            .executeShellCommand(command)).use { it.readBytes().decodeToString() }

    /**
     * Switching navigation modes relaunches every Activity and settles asynchronously,
     * which leaks into later tests; the gate sets gesture navigation before the run.
     */
    private fun withGestureNavigation(test: () -> Unit) {
        assumeTrue("Run on an emulator set to gesture navigation",
            shell("settings get secure navigation_mode").trim() == "2")
        test()
    }

    @Test
    fun backLeavesAgentsSplitForHosts() {
        assumeTrue("Run on a landscape tablet at least 760dp wide", screenWidthDp() >= 760)
        withAgentCenterEnabled {
            withAgentThread { endpoint ->
                compose.onNodeWithTag("agent-search").assertIsDisplayed()
                compose.onNodeWithTag("agent-thread-${endpoint.threadKey}").assertIsDisplayed()
                compose.onNodeWithTag("agent-thread-detail").assertIsDisplayed()

                pressBack()

                compose.onNodeWithTag("root-hosts").assertIsSelected()
                assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
            }
        }
    }

    private fun screenWidthDp() = compose.activity.resources.configuration.screenWidthDp

    private fun withAgentCenterEnabled(test: () -> Unit) {
        val preferences = AndroidAppPreferences(compose.activity.applicationContext)
        val original = runBlocking { preferences.values.first() }
        val runtime = agentRuntime()
        val originalDiscovery = runtime.presenter.hasDiscoveredAgent.value
        val originalTrigger = compose.runOnIdle { runtime.notificationPermissionRequest.pendingTrigger }
        try {
            runBlocking {
                // Keep an OS notification permission prompt out of a back-navigation test.
                preferences.updateAgentCenterNotificationsEnabled(false)
                preferences.updateAgentCenterEnabled(true)
            }
            waitForTag("root-agents")
            test()
        } finally {
            compose.onNodeWithTag("root-hosts").performClick()
            compose.waitForIdle()
            // Synthetic discovery must not leave a pending permission request
            // that fires when notification preferences are restored below.
            @Suppress("UNCHECKED_CAST")
            val discovered = AgentCenterPresenter::class.java.getDeclaredField("mutableHasDiscoveredAgent").also {
                it.isAccessible = true
            }.get(runtime.presenter) as MutableStateFlow<Boolean>
            compose.runOnIdle { discovered.value = originalDiscovery }
            compose.waitForIdle()
            compose.runOnIdle { runtime.notificationPermissionRequest.pendingTrigger = originalTrigger }
            runBlocking {
                preferences.updateAgentCenterEnabled(original.agentCenterEnabled)
                preferences.updateAgentCenterNotificationsEnabled(original.agentCenterNotificationsEnabled)
            }
        }
    }

    private fun agentRuntime(): AgentSessionViewModel {
        lateinit var runtime: AgentSessionViewModel
        compose.activityRule.scenario.onActivity { activity ->
            runtime = MainActivity::class.java.getDeclaredMethod("getAgentRuntime").also { it.isAccessible = true }
                .invoke(activity) as AgentSessionViewModel
        }
        return runtime
    }

    private fun withAgentThread(test: (AgentBackNavigationEndpoint) -> Unit) {
        // Same retained production runtime as MainActivity. Only the registered
        // endpoint is synthetic; no socket, terminal input or provider process exists.
        val runtime = agentRuntime()
        val endpoint = AgentBackNavigationEndpoint()
        val registration = runtime.sessions.register(endpoint)
        try {
            runBlocking { endpoint.publish() }
            compose.onNodeWithTag("root-agents").performClick()
            val rowTag = "agent-thread-${endpoint.threadKey}"
            waitForTag(rowTag)
            compose.onNodeWithTag(rowTag).performClick()
            waitForTag("agent-thread-detail")
            test(endpoint)
        } finally {
            compose.onNodeWithTag("root-hosts").performClick()
            registration.close()
            compose.waitUntil(timeoutMillis = 15_000) {
                runtime.presenter.state.value.threads.none { it.key == endpoint.threadKey }
            }
        }
    }

    /**
     * Wait for the seeded session row, re-seeding its restore record as needed.
     *
     * The app prunes every restore record no foreground-restore document claims,
     * once, on the first composition that has hosts, continuity state and an
     * unlocked screen. A record written from a test lands on either side of that
     * pass depending on how fast the continuity flows settle, so offer it again
     * until it survives — the pass is latched, so at most one re-seed is needed.
     */
    private fun seedUntilTheSessionRowSurvives(displayName: String, seed: () -> Unit) {
        val deadline = System.currentTimeMillis() + 20_000
        while (System.currentTimeMillis() < deadline) {
            seed()
            compose.waitForIdle()
            if (compose.onAllNodesWithText(displayName).fetchSemanticsNodes().isNotEmpty()) return
            Thread.sleep(250)
        }
        throw AssertionError("Session row for $displayName never appeared")
    }

    /** Drive the dispatcher the edge swipe and the back key both arrive on. */
    private fun pressBack() {
        compose.activityRule.scenario.onActivity { it.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()
    }

    private fun waitForTag(tag: String) {
        compose.waitUntil(timeoutMillis = 15_000) {
            compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
        }
    }

    private fun waitForText(text: String) {
        compose.waitUntil(timeoutMillis = 15_000) {
            compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty()
        }
    }
}
