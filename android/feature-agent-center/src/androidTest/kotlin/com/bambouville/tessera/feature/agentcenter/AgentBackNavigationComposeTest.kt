package com.bambouville.tessera.feature.agentcenter

import android.os.ParcelFileDescriptor
import android.view.KeyEvent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.agent.platform.AndroidAgentSessionCoordinator
import com.bambouville.tessera.agent.platform.AgentSessionIntegrationCoordinator
import com.bambouville.tessera.agent.platform.LiveAgentSessionRegistry
import com.bambouville.tessera.data.AndroidAgentCenterViewPreferences
import com.bambouville.tessera.data.AndroidAgentMetadataRepository
import com.bambouville.tessera.design.TesseraTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The real compact route and dispatcher, with a synthetic endpoint and no host I/O. */
@RunWith(AndroidJUnit4::class)
class AgentBackNavigationComposeTest {
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>()

    private enum class BackInput { Dispatcher, Key, EdgeSwipe }

    @Test fun dispatcherPopsThreadBeforeRootAndLeavesTheSameRow() = exerciseBack(BackInput.Dispatcher)
    @Test fun systemBackPopsThreadBeforeRootAndLeavesTheSameRow() = exerciseBack(BackInput.Key)
    @Test fun lockedThreadDoesNotHandleBack() = exerciseBack(BackInput.Dispatcher, initiallyLocked = true)

    @Test fun phoneBackKeepsTheListScrollPosition() = exerciseBack(BackInput.Dispatcher, scrollList = true)

    /** The user's input: a predictive back swipe from the screen edge under gesture navigation. */
    @Test fun gestureEdgeSwipePopsThreadBeforeRoot() = withGestureNavigation { exerciseBack(BackInput.EdgeSwipe) }

    private fun shell(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(InstrumentationRegistry.getInstrumentation().uiAutomation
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

    @OptIn(ExperimentalComposeUiApi::class)
    private fun exerciseBack(input: BackInput, initiallyLocked: Boolean = false, scrollList: Boolean = false) {
        val context = compose.activity.applicationContext
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val registry = LiveAgentSessionRegistry()
        val coordinator = AndroidAgentSessionCoordinator(registry)
        val integration = AgentSessionIntegrationCoordinator(coordinator.directory, scope, coordinator)
        val presenter = AgentCenterPresenter(coordinator, AndroidAgentMetadataRepository(context),
            AndroidAgentCenterViewPreferences(context), scope, integration)
        val endpoints = List(if (scrollList) 24 else 1) { AgentBackNavigationEndpoint() }
        val registrations = endpoints.map(registry::register)
        val locked = mutableStateOf(false)
        val rootBacks = AtomicInteger()
        val unhandled = mutableListOf<Key>()
        var inputModes: InputModeManager? = null
        // System back reaches the app's OnBackInvokedCallback on the main thread after the
        // injected event has finished, so callers wait for the expected state, not for idle.
        fun back() {
            when (input) {
                BackInput.Dispatcher -> compose.activityRule.scenario.onActivity { it.onBackPressedDispatcher.onBackPressed() }
                BackInput.Key -> InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
                BackInput.EdgeSwipe -> {
                    val metrics = compose.activity.resources.displayMetrics
                    val y = metrics.heightPixels / 2
                    shell("input touchscreen swipe 2 $y ${metrics.widthPixels * 3 / 5} $y 300")
                }
            }
            compose.waitForIdle()
        }
        fun waitForTag(tag: String) = compose.waitUntil(5_000) {
            compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
        }
        try {
            compose.runOnIdle { presenter.setEnabled(true) }
            runBlocking { endpoints.forEach { it.publish() } }
            compose.waitUntil(15_000) { presenter.state.value.threads.size == endpoints.size }
            compose.activityRule.scenario.onActivity { activity ->
                activity.installFixture { TesseraTheme {
                    // The app registers its tab callback before composing this screen.
                    // This sentinel prevents a second back from exiting the fixture Activity.
                    BackHandler { rootBacks.incrementAndGet() }
                    inputModes = LocalInputModeManager.current
                    AgentCenterScreen(presenter, onOpenTerminal = {}, captureProtectionEnabled = false,
                        backNavigationEnabled = !locked.value,
                        modifier = Modifier.width(390.dp).fillMaxHeight().safeDrawingPadding().onKeyEvent { event ->
                            if (scrollList && event.type == KeyEventType.KeyDown && event.key in setOf(Key.One, Key.Escape)) {
                                unhandled.add(event.key)
                                true
                            } else false
                        })
                } }
            }
            val rowIndex = if (scrollList) endpoints.lastIndex - 1 else 0
            val threadKey = presenter.state.value.threads[rowIndex].key
            if (scrollList) compose.onNodeWithTag("agent-thread-list").performScrollToIndex(rowIndex)
            val before = compose.runOnIdle {
                presenter.readerPresentation.threadList.let { it.firstVisibleItemIndex to it.firstVisibleItemScrollOffset }
            }
            val row = compose.onNodeWithTag("agent-thread-$threadKey")
            row.assertIsDisplayed().performClick()
            compose.onNodeWithTag("agent-search").assertDoesNotExist()
            compose.onNodeWithTag("agent-thread-detail").assertIsDisplayed()
            if (initiallyLocked) {
                compose.runOnIdle { locked.value = true }
                compose.waitForIdle()
                back()
                compose.waitUntil(5_000) { rootBacks.get() == 1 }
                compose.onNodeWithTag("agent-search").assertDoesNotExist()
                compose.runOnIdle { rootBacks.set(0); locked.value = false }
                compose.waitForIdle()
            }

            back()

            waitForTag("agent-search")
            compose.onNodeWithTag("agent-search").assertIsDisplayed()
            row.assertIsDisplayed()
            compose.onNodeWithTag("agent-thread-detail").assertDoesNotExist()
            compose.runOnIdle {
                assertEquals(0, rootBacks.get())
                assertEquals(before, presenter.readerPresentation.threadList.let {
                    it.firstVisibleItemIndex to it.firstVisibleItemScrollOffset
                })
            }
            back()
            compose.waitUntil(5_000) { rootBacks.get() == 1 }
            row.assertIsDisplayed()
            compose.runOnIdle { assertEquals("Only the outer app handles back from the list", 1, rootBacks.get()) }
            assertEquals(Lifecycle.State.RESUMED, compose.activityRule.scenario.state)
            if (scrollList) {
                compose.onNodeWithTag("agent-thread-list").performScrollToIndex(0)
                row.assertDoesNotExist()
                compose.runOnIdle {
                    // The old selection still owns a running process and a digit-addressable prompt.
                    @Suppress("UNCHECKED_CAST")
                    val state = AgentCenterPresenter::class.java.getDeclaredField("mutableState").let {
                        it.isAccessible = true
                        it.get(presenter) as kotlinx.coroutines.flow.MutableStateFlow<AgentCenterUiState>
                    }
                    val detail = checkNotNull(state.value.detail)
                    val waiting = detail.copy(row = detail.row.copy(actionAvailable = true),
                        prompt = AgentPrompt("Permission", null, "fixture", listOf(AgentPromptOption("1", "Allow", true))))
                    state.value = state.value.copy(detail = waiting, projectedDetails = state.value.projectedDetails + (threadKey to waiting))
                    assertTrue(checkNotNull(inputModes).requestInputMode(InputMode.Keyboard))
                }
                val more = compose.onNodeWithTag("agent-list-more")
                more.performSemanticsAction(SemanticsActions.RequestFocus) { assertTrue(it()) }
                more.performKeyInput { pressKey(Key.One); pressKey(Key.Escape) }
                compose.runOnIdle { assertEquals(listOf(Key.One, Key.Escape), unhandled) }
            }
        } finally {
            compose.activityRule.scenario.onActivity { it.installFixture {} }
            compose.runOnIdle { presenter.close() }
            registrations.forEach { it.close() }; integration.close(); coordinator.close(); scope.cancel()
        }
    }
}
