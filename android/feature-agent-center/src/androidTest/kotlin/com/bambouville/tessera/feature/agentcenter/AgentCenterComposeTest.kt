package com.bambouville.tessera.feature.agentcenter

import android.annotation.SuppressLint
import android.content.ClipboardManager
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.Scaffold
import androidx.compose.runtime.getValue
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.DeviceConfigurationOverride
import androidx.compose.ui.test.ForcedSize
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.WindowInsets
import androidx.compose.ui.test.then
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.unit.dp
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.click
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.sp
import androidx.core.graphics.Insets
import androidx.core.view.WindowInsetsCompat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.agent.platform.AndroidAgentSessionCoordinator
import com.bambouville.tessera.agent.platform.AgentSessionIntegrationCoordinator
import com.bambouville.tessera.agent.platform.LiveAgentSessionRegistry
import com.bambouville.tessera.core.bridge.SharedAgentValue
import com.bambouville.tessera.core.bridge.SharedAgentMarkdown
import com.bambouville.tessera.core.bridge.SharedAgentReadStatus
import com.bambouville.tessera.data.AndroidAgentCenterViewPreferences
import com.bambouville.tessera.data.AndroidAgentMetadataRepository
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.design.TesseraTokens
import com.bambouville.tessera.markdown.TesseraMarkdownText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNotNull
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import kotlin.math.abs

@RunWith(AndroidJUnit4::class)
class AgentCenterComposeTest {
    @get:Rule val compose = createAndroidComposeRule<AgentFixtureActivity>()

    @OptIn(ExperimentalComposeUiApi::class)
    @Test fun candidateOnlyListAcceptsArrowKeysWithoutSelectingAThread() {
        val candidate = AgentTerminalCandidate("candidate", "host", "claude", "Claude Code", "Claude Code terminal",
            "Host", "working", "", "", binding = null)
        val state = AgentCenterUiState(loading = false, candidates = listOf(candidate))
        var inputModes: InputModeManager? = null
        setFixtureContent { TesseraTheme {
            inputModes = LocalInputModeManager.current
            AgentListPane(state, {}, { error("Selected thread $it from a candidate-only list") }, {}, {},
                Modifier.fillMaxSize())
        } }
        // Arrow keys come from a hardware keyboard. Buttons are not focusable in touch mode.
        compose.runOnIdle { assertTrue(checkNotNull(inputModes).requestInputMode(InputMode.Keyboard)) }
        val open = compose.onNodeWithText(compose.activity.getString(R.string.agent_center_open_terminal))
        for (key in listOf(Key.DirectionUp, Key.DirectionDown)) {
            open.performSemanticsAction(SemanticsActions.RequestFocus) { assertTrue(it()) }
            open.performKeyInput { pressKey(key) }
        }
        open.assertIsDisplayed()
    }

    @Test fun shellComposerIndicatorPreservesPhoneFieldGeometryAndProviderScope() {
        var draft by mutableStateOf("ls")
        var provider by mutableStateOf("claude")
        setFixtureContent { TesseraTheme {
            Composer(draft, { draft = it }, {}, {}, {}, enabled = true, onAttach = {}, onQueue = null,
                sending = false, uploading = false, provider = provider)
        } }
        compose.onNodeWithTag("agent-composer-shell-indicator").assertDoesNotExist()
        val initial = compose.onNodeWithTag("agent-composer").fetchSemanticsNode().boundsInRoot
        for (value in listOf("!ls", "! ls", "  !ls")) {
            compose.runOnIdle { draft = value }
            compose.onNodeWithTag("agent-composer-shell-indicator").assertIsDisplayed()
            assertEquals(initial, compose.onNodeWithTag("agent-composer").fetchSemanticsNode().boundsInRoot)
        }
        compose.runOnIdle { provider = "codex" }
        compose.onNodeWithTag("agent-composer-shell-indicator").assertIsDisplayed()
        compose.runOnIdle { provider = "pi" }
        compose.onNodeWithTag("agent-composer-shell-indicator").assertDoesNotExist()
        compose.runOnIdle { provider = "claude"; draft = "explain !ls" }
        compose.onNodeWithTag("agent-composer-shell-indicator").assertDoesNotExist()
    }

    private fun setFixtureContent(content: @Composable () -> Unit) {
        compose.activityRule.scenario.onActivity { it.installFixture(content) }
    }

    @Test fun copyTargetsStayBelowTimedAndUntimedReplies() {
        val messages = listOf(
            AgentBlock("user", "Can the work begin?", kind = "text", recordID = "copy-prompt",
                displayTimeMillis = 1_704_111_980_000L, role = "user"),
            AgentBlock("assistant", "The plan is set. ".repeat(14) + "Work can begin.", kind = "text",
                recordID = "copy-timed", displayTimeMillis = 1_704_112_040_000L),
            AgentBlock("assistant", "The reply ends with plain prose.", kind = "text", recordID = "copy-untimed"),
            AgentBlock("assistant", "Here is the next row.", kind = "text", recordID = "copy-next"),
        )
        val shown = detail("8", true).copy(live = messages, prompt = null, hasMore = false)
        setFixtureContent { TesseraTheme {
            // Leave room for System UI's clipboard preview beneath the transcript.
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding().padding(bottom = 112.dp))
        } }

        val clipboard = checkNotNull(compose.activity.getSystemService(ClipboardManager::class.java))
        var clipboardWrites = 0
        val listener = ClipboardManager.OnPrimaryClipChangedListener { clipboardWrites += 1 }
        val root = compose.onRoot()
        val transcript = compose.onNodeWithTag("agent-transcript-list")
        fun tap(point: Offset) {
            assertTrue("The tap must be visible in the transcript", transcript.fetchSemanticsNode().boundsInRoot.contains(point))
            root.performTouchInput { click(point) }
        }
        fun copyButton(message: AgentBlock) = compose.onNodeWithTag("agent-message-copy-${message.recordID}")
        fun hasFeedback(copy: SemanticsNodeInteraction) =
            copy.fetchSemanticsNode().config.contains(SemanticsProperties.StateDescription)

        compose.runOnIdle { clipboard.addPrimaryClipChangedListener(listener) }
        try {
            for ((message, nextMessage) in messages.zipWithNext()) {
                val text = compose.onNodeWithText(message.body, useUnmergedTree = true)
                val nextText = compose.onNodeWithText(nextMessage.body, useUnmergedTree = true)
                val copy = copyButton(message).assertHasClickAction()
                val nextCopy = copyButton(nextMessage)
                val prose = text.fetchSemanticsNode().boundsInRoot
                val nextProse = nextText.fetchSemanticsNode().boundsInRoot
                val target = copy.fetchSemanticsNode().touchBoundsInRoot
                val glyphX = target.center.x
                val rowPadding = with(compose.density) { 4.dp.roundToPx() }
                val inset = with(compose.density) { 2.dp.toPx() }
                val nextRowTop = nextProse.top - rowPadding
                val footerTop = prose.bottom + rowPadding
                val footerBottom = nextRowTop - rowPadding

                fun assertNoCopy(point: Offset, position: String) {
                    val before = compose.runOnIdle { clipboardWrites }
                    tap(point)
                    assertFalse("${message.recordID} $position triggered copy feedback", hasFeedback(copy) || hasFeedback(nextCopy))
                    InstrumentationRegistry.getInstrumentation().waitForIdleSync()
                    compose.runOnIdle {
                        assertEquals("${message.recordID} $position wrote to the clipboard", before, clipboardWrites)
                    }
                }

                if (message.role != "user") {
                    // The old target covered a band at the bottom of a reply.
                    val above = with(compose.density) { 3.dp.toPx() }
                    assertNoCopy(Offset(glyphX, prose.bottom - above), "reply prose")
                }
                assertFalse("The copy target must clear its message's prose", target.overlaps(prose))

                val lines = mutableListOf<TextLayoutResult>()
                nextText.performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(lines) }
                val firstLine = lines.single()
                val nextX = glyphX.coerceIn(nextProse.left + firstLine.getLineLeft(0) + inset,
                    nextProse.left + firstLine.getLineRight(0) - inset)
                assertTrue("The next prose tap must be in the target's horizontal span",
                    nextX > target.left && nextX < target.right)
                assertNoCopy(Offset(nextX, nextRowTop + 1f), "one pixel into next row")
                for (depth in listOf(0.5.dp, 1.5.dp, 3.dp)) {
                    val y = nextProse.top + with(compose.density) { depth.toPx() }
                    assertNoCopy(Offset(nextX, y), "next row prose at $depth")
                }
                assertTrue("The copy touch bounds must end at or before the next row", target.bottom <= nextRowTop)
                assertFalse("The copy target must clear the next row's prose", target.overlaps(nextProse))

                // Anchor the taps to the visible row geometry. A clipped target's
                // reported bounds would otherwise move the test taps inward.
                for ((position, y) in listOf("glyph" to (footerTop + footerBottom) / 2, "lower extension" to nextRowTop - inset)) {
                    val before = compose.runOnIdle { clipboardWrites }
                    tap(Offset(glyphX, y))
                    compose.waitUntil("${message.recordID} $position clipboard write", 5_000) {
                        compose.runOnUiThread { clipboardWrites > before }
                    }
                    compose.runOnIdle {
                        val clip = clipboard.primaryClip
                        assertTrue("${message.recordID} $position copied the wrong payload",
                            clip?.itemCount == 1 && clip.getItemAt(0).text?.toString() == message.body)
                    }
                }
            }
        } finally {
            compose.runOnIdle { clipboard.removePrimaryClipChangedListener(listener) }
        }
    }

    @Test fun followingLatestNeverPinsAnOldViewportRecord() {
        var anchor: String? = "not-observed"
        val shown = detail("8", true).copy(live = historyBlocks(0 until 100), prompt = null, hasMore = false)
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), onViewportAnchor = { anchor = it })
        } }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals("Following live must not retain an older visible record", null, anchor) }
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        compose.waitUntil(5_000) { anchor != null }
        compose.onNodeWithTag("agent-return-latest").performClick()
        compose.waitUntil(5_000) { anchor == null }
    }

    @Test fun initialTranscriptLoadDoesNotClaimTheConversationIsUnavailable() {
        var loading by mutableStateOf(true)
        val shown = detail("8", true).copy(live = emptyList(), prompt = null, hasMore = false)
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), loadingTranscript = loading)
        } }
        // Boot-time configuration changes must not erase the test surface.
        compose.activityRule.scenario.recreate()
        compose.activityRule.scenario.onActivity {
            assertEquals(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING,
                it.window.attributes.softInputMode and android.view.WindowManager.LayoutParams.SOFT_INPUT_MASK_ADJUST)
        }
        compose.onNodeWithText("Loading conversation…").assertIsDisplayed()
        compose.onAllNodesWithText("Live projection is unavailable").assertCountEquals(0)
        compose.runOnIdle { loading = false }
        compose.onNodeWithText("Live projection is unavailable").assertIsDisplayed()
    }

    @Test fun readProgressAndFailureKeepContentAndExposeRetry() {
        fun status(state: String, recovery: String, code: String) = requireNotNull(SharedAgentReadStatus.decode(
            org.json.JSONObject().put("v", 1).put("state", state).put("domain", "source")
                .put("recovery", recovery).put("code", code)))
        var current by mutableStateOf<SharedAgentReadStatus?>(status("preparing", "continue", "readPending"))
        var shown by mutableStateOf(detail("8", true).copy(live = emptyList(), prompt = null, hasMore = false))
        var retried = 0
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readStatus = current,
                loadingTranscript = current?.isProgress == true, onReturnToLatest = { retried++ })
        } }
        fun transcriptTop() = compose.onNodeWithTag("agent-transcript-list").fetchSemanticsNode().boundsInRoot.top
        fun capture(name: String) {
            val instrumentation = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation()
            compose.waitForIdle(); instrumentation.waitForIdleSync()
            val bitmap = instrumentation.uiAutomation.takeScreenshot()
            for (prefix in listOf("agent-window-", "agent-window-immediate-")) {
                java.io.File(instrumentation.targetContext.filesDir, "$prefix$name.png").outputStream().use {
                    bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it)
                }
            }
            bitmap.recycle()
        }
        compose.onNodeWithTag("agent-read-status").assertTextContains("Preparing conversation", substring = true)
        compose.onAllNodesWithText("Live projection is unavailable").assertCountEquals(0)
        compose.onAllNodesWithText("Retry").assertCountEquals(0)
        capture("read-preparing")
        compose.runOnIdle {
            shown = shown.copy(live = historyBlocks(0 until 3))
            current = status("verifying", "continue", "readPending")
        }
        compose.onNodeWithTag("agent-transcript-list").assertIsDisplayed()
        // A working agent's refreshes pass through progress constantly; over
        // a transcript on screen its row pushed the conversation down and back.
        compose.onAllNodesWithTag("agent-read-status").assertCountEquals(0)
        val progressTop = transcriptTop()
        compose.runOnIdle { current = null }
        compose.waitForIdle()
        assertEquals(progressTop, transcriptTop(), 0.5f)
        compose.runOnIdle { current = status("verifying", "continue", "readPending") }
        compose.waitForIdle()
        assertEquals(progressTop, transcriptTop(), 0.5f)
        capture("read-verifying")
        compose.runOnIdle { current = status("failed", "manual", "sourceNotAuthorized") }
        compose.onNodeWithTag("agent-transcript-list").assertIsDisplayed()
        compose.onNodeWithTag("agent-read-retry").assertIsEnabled().performClick()
        compose.runOnIdle { assertEquals(1, retried) }
        compose.onAllNodesWithText("Live updates paused at the history memory limit.").assertCountEquals(0)
        capture("read-failed")
    }

    @Test fun historyPrependPreservesTheVisibleMessageOffset() {
        var shown by mutableStateOf(detail("8", true).copy(
            live = historyBlocks(60 until 90), prompt = null, cursor = "60", hasMore = true,
        ))
        var loading by mutableStateOf(false)
        var requests = 0
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {
                requests += 1
                loading = true
            }, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding(), loadingTranscript = loading)
        } }
        compose.waitForIdle()
        assertEquals("Opening a long transcript must start at its newest message", 0, requests)
        // Establish real reader intent before the exact test-only position.
        // A programmatic scrollToIndex is no longer mistaken for a user pan.
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        compose.onNodeWithTag("agent-transcript-list").performScrollToIndex(0)
        compose.waitUntil(5_000) { requests == 1 }
        // The first item is guaranteed visible after scrollToIndex(0);
        // a sixth item need not fit at every viewport/font configuration.
        val anchor = compose.onNodeWithText("History message 60", substring = true)
        anchor.assertIsDisplayed()
        val before = anchor.fetchSemanticsNode().boundsInRoot.top
        captureTranscriptFixture("history-before")
        compose.runOnIdle {
            shown = shown.copy(live = historyBlocks(30 until 90), cursor = "30")
            loading = false
        }
        compose.waitForIdle()
        anchor.assertIsDisplayed()
        assertEquals(before, anchor.fetchSemanticsNode().boundsInRoot.top, 2f)
        captureTranscriptFixture("history-after")
        assertEquals("A prepend must move the prefetch edge away without another request", 1, requests)
        compose.onAllNodesWithText("load older").assertCountEquals(0)
    }

    @Test fun shortHistoryRetriesFailureAndStopsWhenExhausted() {
        var shown by mutableStateOf(detail("8", true).copy(
            live = historyBlocks(88 until 90), prompt = null, cursor = "88", hasMore = true,
        ))
        var loading by mutableStateOf(false)
        var requests = 0
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {
                requests += 1
                loading = true
            }, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding(), loadingTranscript = loading)
        } }
        compose.waitUntil(5_000) { requests == 1 }
        compose.runOnIdle { loading = false } // A transient failure keeps its cursor.
        compose.waitUntil(5_000) { requests == 2 }
        compose.runOnIdle {
            shown = shown.copy(hasMore = false, cursor = "0")
            loading = false
        }
        compose.waitForIdle()
        assertEquals(2, requests)
        captureTranscriptFixture("history-retried")
        compose.onAllNodesWithText("load older").assertCountEquals(0)
    }

    @Test fun metadataOnlyPagesContinueUntilVisibleMessagesArrive() {
        var shown by mutableStateOf(detail("8", true).copy(
            live = emptyList(), prompt = null, cursor = "metadata", hasMore = true,
        ))
        var requested = false
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {
                requested = true
                shown = shown.copy(live = historyBlocks(1..2), cursor = "0", hasMore = false)
            }, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding())
        } }
        compose.waitUntil(5_000) { requested }
        compose.onNodeWithText("History message 2", substring = true).assertIsDisplayed()
    }

    @Test fun emptyNativeWindowFillsHistoryAfterAnInterruptedInitialLoad() {
        var shown by mutableStateOf(detail("8", true).copy(
            live = emptyList(), prompt = null, cursor = "metadata", hasMore = true,
            window = AgentHistoryWindow(3, atLiveHead = true, hasNewer = false, after = null,
                transition = "before", olderPageFits = true),
        ))
        var requests = 0
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), onFillHistory = {
                    requests++
                    shown = shown.copy(live = historyBlocks(1..2), cursor = "0", hasMore = false)
                })
        } }
        captureTranscriptFixture("empty-native-before-fill")
        compose.waitUntil(5_000) { requests == 1 }
        compose.onNodeWithText("History message 2", substring = true).assertIsDisplayed()
        captureTranscriptFixture("empty-native-filled")
    }

    @Test fun collapsedToolHeaderKeepsItsKeyWhenAnOlderRunMerges() {
        fun projected(first: Int): AgentThreadDetail {
            val tools = (first..60).map { AgentBlock("tool", "Read file $it", kind = "toolCall", recordID = "tool$it") }
            val ids = tools.map { "${it.recordID}#0" }
            return detail("8", true).copy(live = tools + historyBlocks(61 until 90), prompt = null,
                cursor = first.toString(), hasMore = true,
                toolRuns = listOf(AgentToolRunDescriptor(ids.first(), ids, "${tools.size} tool calls", null)))
        }
        var shown by mutableStateOf(projected(60))
        var loading by mutableStateOf(false)
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, { loading = true }, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), loadingTranscript = loading)
        } }
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        compose.onNodeWithTag("agent-transcript-list").performScrollToIndex(0)
        compose.waitUntil(5_000) { loading }
        val header = compose.onNodeWithTag("agent-tool-run-tool60#0")
        header.assertIsDisplayed()
        val before = header.fetchSemanticsNode().boundsInRoot.top
        compose.runOnIdle { shown = projected(30) }
        compose.waitForIdle()
        header.assertIsDisplayed()
        assertEquals(before, header.fetchSemanticsNode().boundsInRoot.top, 2f)
    }

    @Test fun olderPagesCoalescingIntoTheTopRunKeepPagingWithoutLooping() {
        // Each older page is tool activity that Core merges into the top run:
        // the rows, the first visible item and its key do not change.
        fun projected(first: Int, version: Long): AgentThreadDetail {
            val tools = (first..60).map { AgentBlock("tool", "Read file $it", kind = "toolCall", recordID = "tool$it") }
            val ids = tools.map { "${it.recordID}#0" }
            return detail("8", true).copy(live = tools + historyBlocks(61 until 90), prompt = null,
                cursor = first.toString(), hasMore = first > 0,
                toolRuns = listOf(AgentToolRunDescriptor(ids.first(), ids, "${tools.size} tool calls", null)),
                window = AgentHistoryWindow(version, atLiveHead = true, hasNewer = false, after = null, transition = "before"))
        }
        var shown by mutableStateOf(projected(60, 1))
        var loading by mutableStateOf(false)
        val requested = mutableListOf<String>()
        val anchors = mutableListOf<String?>()
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {
                requested += shown.cursor.orEmpty()
                loading = true
            }, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding(), loadingTranscript = loading,
                onViewportAnchor = { anchors += it })
        } }
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        compose.onNodeWithTag("agent-transcript-list").performScrollToIndex(0)
        compose.waitUntil(5_000) { requested.size == 1 }
        val header = compose.onNodeWithTag("agent-tool-run-tool60#0")
        header.assertIsDisplayed()
        val top = header.fetchSemanticsNode().boundsInRoot.top
        for ((index, first) in listOf(50, 40, 30).withIndex()) {
            compose.runOnIdle { shown = projected(first, index + 2L); loading = false }
            compose.waitUntil(5_000) { requested.size == index + 2 }
            header.assertIsDisplayed()
            assertEquals(top, header.fetchSemanticsNode().boundsInRoot.top, 2f)
        }
        compose.onNodeWithText("31 tool calls").assertIsDisplayed()
        // Automatic history demand stops after four pages per reader gesture,
        // even though nothing on screen moved.
        compose.runOnIdle { shown = projected(20, 5); loading = false }
        compose.waitForIdle()
        Thread.sleep(1_500)
        compose.waitForIdle()
        assertEquals(listOf("60", "50", "40", "30"), requested)
        // The reader asks again on the same unchanged row, and paging resumes.
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        compose.waitUntil(5_000) { requested.size == 5 }
        assertEquals("20", requested.last())
        compose.runOnIdle { shown = projected(0, 6); loading = false }
        header.assertIsDisplayed()
        assertEquals(top, header.fetchSemanticsNode().boundsInRoot.top, 2f)
        // Exhausted history never asks again.
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        compose.waitForIdle()
        Thread.sleep(1_500)
        compose.waitForIdle()
        assertEquals(5, requested.size)
        // The grown run still pins the record its row was first read at.
        compose.runOnIdle {
            org.junit.Assert.assertTrue("reading the top run must pin it: $anchors", "tool60" in anchors)
            val pinned = anchors.drop(anchors.indexOf("tool60"))
            assertEquals(setOf("tool60"), pinned.toSet())
        }
    }

    private fun historyBlocks(range: IntRange) = range.map {
        AgentBlock("assistant", "History message $it\nA stable reading position while earlier messages arrive.", recordID = "history$it")
    }

    @Test fun claudeInsertionUsesSharedVisiblePasteEventsWithoutDuplicatingText() {
        val text = "first\n\nsecond\n"
        val bytes = requireNotNull(com.bambouville.tessera.core.bridge.SharedAgentComposerEvidence.insertion("claude", text))
        val chunks = bytes.decodeToString().split("\u001b[200~").drop(1).map { it.removeSuffix("\u001b[201~") }
        assertEquals(text, chunks.joinToString(""))
        org.junit.Assert.assertTrue(chunks.all { it.count { char -> char == '\n' } <= 1 })
    }

    @Test fun projectorPermissionDiagnosticsCrossTheNativeBridgeWithoutPrivateFields() {
        val wire = """{"v":1,"kind":"error","error":"permissionDenied","diagnostics":{"provider":"codex","pathKind":"windowsDrive","reason":"ownerMismatch","stage":"sourcePolicy","ownerUID":"0","path":"private-path","text":"private-transcript"}}"""
        assertEquals(mapOf(
            "error" to "permissionDenied", "provider" to "codex", "pathKind" to "windowsDrive",
            "reason" to "ownerMismatch", "stage" to "sourcePolicy", "ownerUID" to "0",
        ), com.bambouville.tessera.core.bridge.SharedAgentIntegrationParsing.projectorDiagnostics(wire.encodeToByteArray()))
    }

    @Test fun sharedCoreTranscriptFixtureHasNoArtifactsOrDuplicateAnswer() {
        val file = java.io.File("/data/local/tmp/tessera-agent-transcript-fixture.json")
        org.junit.Assume.assumeTrue("runner must provide the Core-generated fixture", file.exists())
        val event = com.bambouville.tessera.core.bridge.SharedAgentEventDecoder.decode(file.readBytes())
            as com.bambouville.tessera.core.bridge.SharedAgentRuntimeEvent.Snapshot
        val shown = requireNotNull(AgentPresentation.detail(event.snapshot))
        assertEquals(1, shown.live.count { "one final answer" in it.body })
        org.junit.Assert.assertTrue(shown.live.none { "<oai-mem-citation>" in it.body })
        // Assistant prose shaped like an agent envelope stays prose; only a
        // structured provider record carries attribution (audit M4/M10).
        assertEquals("text", shown.live.single { "Message Type: FINAL_ANSWER" in it.body }.kind)
        val reviewer = shown.live.single { it.kind == "subagentGroup" }
        assertEquals("reviewer", reviewer.recordID)
        org.junit.Assert.assertFalse("Message Type:" in reviewer.body)
        assertEquals("3 tool calls", shown.toolRuns.single().summaryTitle)
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier.safeDrawingPadding())
        } }
        compose.onNodeWithTag("agent-transcript-list").performTouchInput { swipeDown(durationMillis = 600) }
        // Three calls collapse into one row, their count and the latest call
        // (device report 2026-11-24: three identical rows had replaced it);
        // expanded, each call has its own quiet row.
        compose.onNodeWithTag("agent-tool-run-call-1#0").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("3 tool calls").assertIsDisplayed()
        compose.onNodeWithText("\u00B7 exec", substring = true).assertIsDisplayed()
        compose.onAllNodesWithText("exec").assertCountEquals(0)
        for (id in listOf("call-1", "call-2", "call-3")) compose.onNodeWithTag("agent-block-expand-$id").assertDoesNotExist()
        compose.onNodeWithTag("agent-tool-run-call-1#0").performClick()
        compose.onNodeWithText("3 tool calls").assertExists()
        compose.onAllNodesWithText("exec").assertCountEquals(3)
        for (id in listOf("call-1", "call-2", "call-3")) compose.onNodeWithTag("agent-block-expand-$id").assertExists()
        captureTranscriptFixture("expanded")
        compose.onNodeWithTag("agent-tool-run-call-1#0").performScrollTo().performClick()
        captureTranscriptFixture("collapsed")
        compose.onNodeWithTag("agent-block-expand-${reviewer.recordID}").performScrollTo().performClick()
        compose.onNodeWithText("Structured reviewer records keep their attribution after expansion.").performScrollTo().assertIsDisplayed()
        captureTranscriptFixture("reviewer")
    }

    private fun captureTranscriptFixture(name: String) {
        compose.waitForIdle()
        val shot = checkNotNull(androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot())
        java.io.FileOutputStream("/sdcard/Download/agent-transcript-$name.png").use {
            check(shot.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it))
        }
        shot.recycle()
    }

    @Test fun toolRunStartsCollapsedAndKeepsExpansionWhenOlderToolsArrive() {
        val blocks = listOf(
            AgentBlock("Bash", "pwd", "toolCall", "call"),
            AgentBlock("result", "/repo", "toolResult", "result"),
        )
        val descriptor = AgentToolRunDescriptor("call#0", listOf("call#0", "result#0"), "1 tool call", "latest: Bash · pwd")
        var shown by mutableStateOf(detail(capabilities = "8", actions = true).copy(
            live = blocks, prompt = null, toolRuns = listOf(descriptor),
        ))
        setFixtureContent {
            TesseraTheme {
                AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier)
            }
        }
        // Collapsed: one quiet row naming the call, with no count and no arguments.
        compose.onNodeWithText("Bash").assertIsDisplayed()
        compose.onNodeWithText("1 tool call").assertDoesNotExist()
        compose.onNodeWithText("pwd").assertDoesNotExist()
        compose.onNodeWithTag("agent-block-expand-call").assertDoesNotExist()
        compose.onNodeWithTag("agent-tool-run-call#0").performClick()
        // Expanded, a single call keeps its own row (as on iOS); no count appears.
        compose.onNodeWithText("1 tool call").assertDoesNotExist()
        compose.onNodeWithTag("agent-block-expand-call").assertExists()
        compose.onNodeWithTag("agent-block-expand-result").assertExists()
        // Each call opens to its own arguments.
        compose.onNodeWithTag("agent-block-expand-call").performClick()
        compose.onNodeWithText("pwd").assertExists()
        compose.runOnIdle {
            shown = shown.copy(
                live = listOf(AgentBlock("Read", "older", "toolCall", "older")) + blocks,
                toolRuns = listOf(descriptor.copy(key = "older#0", entryIDs = listOf("older#0") + descriptor.entryIDs, summaryTitle = "2 tool calls")),
            )
        }
        compose.onNodeWithTag("agent-block-expand-call").assertExists()
        compose.onNodeWithText("Read older").assertExists()
        // The run keeps the row key it had before the older call merged in.
        compose.onNodeWithTag("agent-tool-run-call#0").performScrollTo().performClick()
        compose.onNodeWithTag("agent-block-expand-call").assertDoesNotExist()
        // Collapsed, the run of two reads as its count and its latest call.
        compose.onNodeWithText("2 tool calls").assertIsDisplayed()
        compose.onNodeWithText("Read older").assertDoesNotExist()
    }

    @Test fun toolRunStacksItsLatestCallUnderTheCountAtTheLargestFontScales() {
        val blocks = listOf(
            AgentBlock("Read", "a.txt", "toolCall", "r1"),
            AgentBlock("Read", "b.txt", "toolCall", "r2"),
        )
        val descriptor = AgentToolRunDescriptor("r1#0", listOf("r1#0", "r2#0"), "2 tool calls", null)
        var fontScale by mutableStateOf(1f)
        val shown = detail(capabilities = "8", actions = true).copy(live = blocks, prompt = null, toolRuns = listOf(descriptor))
        setFixtureContent {
            TesseraTheme {
                val base = androidx.compose.ui.platform.LocalDensity.current
                androidx.compose.runtime.CompositionLocalProvider(
                    androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(base.density, fontScale)
                ) {
                    AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier.width(320.dp))
                }
            }
        }
        // The clickable row merges its texts; read each text's own node.
        fun bounds(text: String) = compose.onNodeWithText(text, substring = true, useUnmergedTree = true).assertIsDisplayed()
            .fetchSemanticsNode().boundsInRoot
        // Default scale: the latest call follows the count on its line.
        compose.onNodeWithTag("agent-tool-run-r1#0").performScrollTo()
        val countAt1 = bounds("2 tool calls")
        val latestAt1 = bounds("Read b.txt")
        assertTrue("two texts, not one merged row: $countAt1 / $latestAt1", latestAt1.left > countAt1.right - 1f)
        assertTrue("same line at 1x", latestAt1.top < countAt1.bottom)
        // Largest scales: it moves under the count instead of being squeezed.
        compose.runOnIdle { fontScale = 2f }
        compose.onNodeWithTag("agent-tool-run-r1#0").performScrollTo()
        val count = bounds("2 tool calls")
        val latest = bounds("Read b.txt")
        assertTrue("stacked at 2x: $count / $latest", latest.top >= count.bottom - 1f)
        assertTrue("the latest call keeps most of the row at 2x: $latest", latest.width > count.width / 2)
    }

    @Test fun compactionSummaryStartsAsOneCollapsedRowAndExpandsAsMarkdown() {
        val summary = "_Shortened preview · some content is omitted_\n\n" +
            "This session is being continued from a previous conversation that ran out of context.\n\n" +
            "Summary:\n1. **Primary Request** and intent"
        setFixtureContent {
            TesseraTheme {
                AgentDetailPane(detail(capabilities = "8", actions = true).copy(prompt = null,
                    live = listOf(AgentBlock("context compacted", summary, "compactSummary", "compact"))),
                    "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier)
            }
        }
        compose.onNodeWithText("Context compacted").assertIsDisplayed()
        compose.onNodeWithText("This session is being continued", substring = true).assertDoesNotExist()
        compose.onNodeWithText("Shortened preview", substring = true).assertDoesNotExist()
        compose.onNodeWithTag("agent-block-expand-compact").performClick()
        compose.onNodeWithText("This session is being continued", substring = true).performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Primary Request", substring = true).performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("**Primary Request**", substring = true).assertDoesNotExist()
        compose.onNodeWithTag("agent-block-expand-compact").performScrollTo().performClick()
        compose.onNodeWithText("This session is being continued", substring = true).assertDoesNotExist()
    }

    @Test fun outgoingBubbleStaysVisibleAcrossLongTranscriptReplacementAndReceipt() {
        fun records(version: Int) = (0..30).map { index ->
            AgentBlock("assistant", "Snapshot $version message $index\n" + "conversation text ".repeat(20), recordID = "$version-$index")
        }
        var shown by mutableStateOf(detail("8", true).copy(prompt = null, live = records(0)))
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier.safeDrawingPadding())
        } }
        compose.runOnIdle { shown = shown.copy(outgoingMessages = listOf(AgentOutgoingMessage("pending", "new message", "sending"))) }
        compose.onNodeWithTag("agent-outgoing-sending").assertIsDisplayed()
        repeat(3) { update ->
            compose.runOnIdle { shown = shown.copy(live = records(update + 1)) }
            compose.onNodeWithTag("agent-outgoing-sending").assertIsDisplayed()
        }
        compose.runOnIdle {
            shown = shown.copy(outgoingMessages = emptyList(), live = records(4) + AgentBlock("user", "new message", recordID = "receipt"))
        }
        compose.onNodeWithText("new message").assertIsDisplayed()
        compose.onNodeWithTag("agent-outgoing-sending").assertDoesNotExist()
    }

    /** Core keeps an observed send as advisory state; the transcript row is its only display. */
    @Test fun observedSendShowsOnlyAsItsTranscriptRow() {
        val live = listOf(AgentBlock("assistant", "ready", recordID = "reply"), AgentBlock("user", "sent once", recordID = "receipt"))
        var shown by mutableStateOf(detail("8", true).copy(prompt = null, live = live,
            outgoingMessages = listOf(AgentOutgoingMessage("sent", "sent once", "awaitingReceipt"))))
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown,
                "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier.safeDrawingPadding())
        } }
        compose.onNodeWithTag("agent-outgoing-awaitingReceipt").assertIsDisplayed()
        captureTranscriptFixture("receipt-before-background")
        compose.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.CREATED)
        compose.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED)
        // The shared-core history regression supplies this observed status
        // after accepting the older canonical page on foreground recovery.
        compose.runOnIdle { shown = shown.copy(outgoingMessages = listOf(AgentOutgoingMessage("sent", "sent once", "observed"))) }
        compose.onNodeWithText("sent once").assertIsDisplayed()
        compose.onAllNodesWithText("sent once").assertCountEquals(1)
        compose.onNodeWithTag("agent-outgoing-awaitingReceipt").assertDoesNotExist()
        compose.onNodeWithTag("agent-outgoing-observed").assertDoesNotExist()
        captureTranscriptFixture("receipt-after-background")
    }

    // The pane runs inside a subcomposition, as the screen hosts it.
    @SuppressLint("UnusedBoxWithConstraintsScope")
    @Test fun pendingScrollSurvivesSubcompositionAndMultilineResize() {
        var draft by mutableStateOf("")
        var shown by mutableStateOf(detail("8", true).copy(prompt = null, outgoingMessages = listOf(
            AgentOutgoingMessage("pending", "pending during layout", "sending"),
        )))
        setFixtureContent { TesseraTheme {
            androidx.compose.foundation.layout.BoxWithConstraints(Modifier.fillMaxSize()) {
                AgentDetailPane(shown, draft, { draft = it }, {}, {}, { _, _ -> }, {}, {}, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding())
            }
        } }
        compose.onNodeWithTag("agent-outgoing-sending").assertIsDisplayed()
        repeat(4) { count ->
            compose.onNodeWithTag("agent-composer").performTextReplacement("line\n".repeat(count + 1))
            compose.runOnIdle { shown = shown.copy(outgoingMessages = listOf(AgentOutgoingMessage("pending-$count", "pending during layout", "sending"))) }
            captureTranscriptFixture("pending-layout-$count")
            compose.waitUntil(3_000) { runCatching { compose.onNodeWithTag("agent-outgoing-sending").assertIsDisplayed() }.isSuccess }
        }
    }

    // The pane runs inside a subcomposition, as the screen hosts it.
    @SuppressLint("UnusedBoxWithConstraintsScope")
    @Test fun liveSnapshotReplacementFollowsNewContentWhileAtTail() {
        fun records(version: Int) = (0..30).map { index ->
            AgentBlock("assistant", "Snapshot $version message $index\n" + "conversation text ".repeat(20), recordID = "$version-$index")
        }
        var shown by mutableStateOf(detail("8", true).copy(prompt = null, live = records(0)))
        var visibleTail: String? = null
        setFixtureContent { TesseraTheme {
            androidx.compose.foundation.layout.BoxWithConstraints(Modifier.fillMaxSize()) {
                AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, { visibleTail = it }, {}, {}, {}, {}, Modifier.fillMaxSize().safeDrawingPadding())
            }
        } }
        compose.waitUntil(10_000) { visibleTail == "0-30" }
        repeat(4) { update ->
            compose.runOnIdle { shown = shown.copy(live = records(update + 1)) }
            compose.waitUntil(10_000) { visibleTail == "${update + 1}-30" }
        }
    }

    @Test fun visibleFinishIsReadWithNoRecordsOrWhenTheTailWasAlreadyShown() {
        val finished = detail("8", true).row.copy(status = "finished", attention = "unreadCompletion")
        // A finish whose thread has no transcript records at all.
        var shown by mutableStateOf(detail("8", true).copy(prompt = null, live = emptyList(), row = finished, attentionEpoch = 3))
        val completions = mutableListOf<Long>()
        val newestVisible = mutableListOf<String>()
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, { newestVisible += it }, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), onCompletionVisible = { completions += shown.attentionEpoch })
        } }
        compose.waitUntil(5_000) { completions == listOf(3L) }
        // The newest record is already on screen while the agent works...
        compose.runOnIdle {
            shown = shown.copy(row = finished.copy(status = "working", attention = "none"),
                live = listOf(AgentBlock("assistant", "Done", recordID = "r1")))
        }
        compose.waitUntil(5_000) { newestVisible.lastOrNull() == "r1" }
        val tailReports = newestVisible.size
        // ...and its Stop lands without a new record: only the completion hook sees it.
        compose.runOnIdle { shown = shown.copy(row = finished, attentionEpoch = 4, deliveryGeneration = 9) }
        compose.waitUntil(5_000) { completions == listOf(3L, 4L) }
        compose.runOnIdle { assertEquals("the tail path cannot read a finish that adds no record", tailReports, newestVisible.size) }
        // A later frame of the same finish is not a second read.
        compose.runOnIdle { shown = shown.copy(deliveryGeneration = 10) }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(listOf(3L, 4L), completions) }
    }

    @Test fun promptDetailShowsLiveConversationAndImeComposerOnPhone() {
        var sent = 0
        setFixtureContent {
            var draft by remember { mutableStateOf("") }
            TesseraTheme {
                AgentDetailPane(
                    detail = detail(capabilities = "8", actions = true), draft = draft, onDraftChange = { draft = it },
                    onSend = { sent++ }, onInterrupt = {}, onPromptAnswer = { _, _ -> }, onNewestVisible = {}, onLoadMore = {},
                    onOpenTerminal = {}, onFork = {}, onStartSpeech = {},
                    modifier = Modifier.fillMaxSize().safeDrawingPadding(),
                )
            }
        }

        compose.onNodeWithText("Safe").assertIsDisplayed()
        compose.onNodeWithText("Fast").assertIsDisplayed()
        compose.onNodeWithText("Ready").assertIsDisplayed()
        compose.onNodeWithTag("agent-dictation").assertIsDisplayed()
        compose.onNodeWithTag("agent-send").assertDoesNotExist()
        compose.onNodeWithTag("agent-composer").performTextReplacement("ship it")
        compose.onNodeWithTag("agent-send").assertIsDisplayed()
        compose.onNodeWithTag("agent-dictation").assertDoesNotExist()
        compose.onNodeWithTag("agent-composer").performClick().performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithTag("agent-composer").assertTextContains("ship it\n")
        captureTranscriptFixture("prompt-ime-newline")
        compose.runOnIdle { assertEquals(0, sent) }
        compose.onNodeWithTag("agent-send").performClick()
        compose.runOnIdle { assertEquals(1, sent) }
    }

    @Test fun markdownRendererUsesTheSharedAstRatherThanLiteralFallback() {
        val source = "# Deployment summary\n\nThe **migration** completed with `0` failures.\n\n- [x] Back up state\n- [ ] Verify the remote host\n\n| Check | Result |\n| :--- | ---: |\n| Tests | passing |\n\n```sh\ntessera status\n```"
        assertNotNull(SharedAgentMarkdown.parse(source))

        setFixtureContent {
            TesseraTheme {
                androidx.compose.foundation.layout.Column(
                    Modifier.fillMaxSize().verticalScroll(rememberScrollState()),
                ) { TesseraMarkdownText(source) }
            }
        }

        compose.onNodeWithText("Deployment summary").assertIsDisplayed()
        compose.onNodeWithText("The migration completed with 0 failures.").assertIsDisplayed()
        compose.onNodeWithText("Back up state").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Verify the remote host").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Check").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Result").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Tests").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("passing").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("tessera status").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("**migration**", substring = true).assertDoesNotExist()
        compose.onNodeWithText("# Deployment summary", substring = true).assertDoesNotExist()
    }

    @Test fun listSelectsTheSnapshotThreadWithoutCreatingAnEndpoint() {
        var selected: String? = null
        val detail = detail(capabilities = "8", actions = true)
        setFixtureContent {
            TesseraTheme {
                AgentListPane(
                    state = AgentCenterUiState(loading = false, threads = listOf(detail.row), selectedThreadKey = null),
                    onSearch = {}, onSelect = { selected = it }, onGroupingChange = {}, onSpawn = {}, modifier = Modifier,
                )
            }
        }

        compose.onNodeWithText("Fixture").performClick()
        compose.onNodeWithText(agentRelativeTime(detail.row.lastActivityMillis!!,
            words = InstrumentationRegistry.getInstrumentation().targetContext.resources.agentRowWords())).assertIsDisplayed()
        compose.runOnIdle { assertEquals(detail.row.key, selected) }
    }

    @Test fun listExposesSharedGroupingAndAuthoritativeSummaryMetadata() {
        var grouping: String? = null
        val detail = detail(capabilities = "8", actions = true)
        setFixtureContent {
            TesseraTheme {
                AgentListPane(
                    state = AgentCenterUiState(loading = false, grouping = "host", threads = listOf(detail.row)),
                    onSearch = {}, onSelect = {}, onGroupingChange = { grouping = it }, onSpawn = {}, modifier = Modifier,
                )
            }
        }

        // Grouped by host, the host heads its section; rows keep one height
        // with no meter or host line of their own.
        compose.onNode(hasText("fixture-host") and !hasClickAction()).assertIsDisplayed()
        compose.onNodeWithText("62% context · $1.20").assertDoesNotExist()
        compose.onNodeWithText("Changes", substring = true).assertDoesNotExist()
        compose.onNodeWithText("project").assertDoesNotExist()
        // Grouping is a menu in the app bar.
        compose.onNodeWithTag("agent-grouping").assertIsDisplayed().performClick()
        compose.onNodeWithTag("agent-grouping-host").assertIsSelected()
        compose.onNodeWithTag("agent-grouping-attention").performClick()
        compose.runOnIdle { assertEquals("attention", grouping) }
    }

    @Test fun headerActionsShareOnePlainGlyphStyle() {
        val row = detail(capabilities = "8", actions = true).row
        lateinit var tokens: TesseraTokens
        setFixtureContent { TesseraTheme {
            tokens = LocalTesseraTokens.current
            AgentListPane(AgentCenterUiState(loading = false, grouping = "attention", threads = listOf(row)), {}, {}, {}, {}, Modifier.safeDrawingPadding())
        } }
        compose.waitForIdle()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        // The status legend sits in the overflow, the bar's third action.
        val help = compose.onNodeWithTag("agent-list-more").fetchSemanticsNode().boundsInRoot
        val spawn = compose.onNode(hasContentDescription(context.getString(R.string.agent_center_spawn_agent)))
            .fetchSemanticsNode().boundsInRoot
        assertEquals(spawn.width, help.width, 1f)
        assertEquals(spawn.height, help.height, 1f)
        assertEquals("both actions share one row", spawn.center.y, help.center.y, 1f)
        // No fill or border behind either glyph: the strip above the icon is the page background.
        val pixels = compose.onRoot().captureToImage().toPixelMap()
        val inset = with(compose.density) { 4.dp.toPx() }
        for ((name, bounds) in listOf("help" to help, "spawn" to spawn)) {
            for (x in listOf(bounds.left + inset, bounds.center.x, bounds.right - inset)) {
                val actual = pixels[x.toInt(), (bounds.top + inset).toInt()]
                assertTrue("$name button paints $actual behind its glyph", abs(actual.red - tokens.bg.red) < 0.02f &&
                    abs(actual.green - tokens.bg.green) < 0.02f && abs(actual.blue - tokens.bg.blue) < 0.02f)
            }
        }
        captureTranscriptFixture("list-header")
    }

    @Test fun statusDotsUseIOSTonesWithoutHalosWhileMoving() {
        val row = detail(capabilities = "8", actions = true).row
        val rows = listOf(
            row.copy(key = "needs", title = "Needs you row", status = "idle", attention = "needsYou"),
            row.copy(key = "working", title = "Working row", status = "working", attention = "none"),
            row.copy(key = "finished", title = "Finished row", status = "finished", attention = "unreadCompletion"),
            row.copy(key = "idle", title = "Idle row", status = "idle", attention = "none"),
        )
        lateinit var tokens: TesseraTokens
        setFixtureContent { TesseraTheme {
            tokens = LocalTesseraTokens.current
            AgentListPane(AgentCenterUiState(loading = false, grouping = "attention", threads = rows), {}, {}, {}, {}, Modifier.safeDrawingPadding())
        } }
        compose.onNodeWithText("Idle row").performScrollTo().assertIsDisplayed()
        val pixels = compose.onRoot().captureToImage().toPixelMap()
        fun dot(key: String) = compose.onNodeWithTag("agent-status-dot-$key", useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        fun near(actual: Color, expected: Color) = abs(actual.red - expected.red) < 0.03f &&
            abs(actual.green - expected.green) < 0.03f && abs(actual.blue - expected.blue) < 0.03f
        for ((key, expected) in mapOf(
            "needs" to tokens.amber,
            "working" to tokens.green,
            "finished" to tokens.green,
            "idle" to tokens.fgFaint.compositeOver(tokens.bg),
        )) {
            val centre = dot(key).center
            val actual = pixels[centre.x.toInt(), centre.y.toInt()]
            assertTrue("$key dot is $actual, expected $expected", near(actual, expected))
        }
        // With motion, working dots blink instead of glowing: no dot leaves a
        // halo past its own bounds. Reduced motion's static working halo is
        // AgentThreadDotComposeTest's.
        val outside = with(compose.density) { 2.dp.toPx() }
        for (key in listOf("working", "idle")) {
            val bounds = dot(key)
            assertTrue("$key dot glows", near(pixels[(bounds.left - outside).toInt(), bounds.center.y.toInt()], tokens.bg))
        }
        captureTranscriptFixture("list-status-dots")
    }

    @Test fun hostGroupingUsesSavedHostNamesAndDoesNotInventTags() {
        val row = detail(capabilities = "8", actions = true).row
        val rows = listOf(
            row.copy(key = "mac-1", title = "Mac conversation", host = "mac"),
            row.copy(key = "windows-1", title = "Windows first", host = "windows"),
            row.copy(key = "windows-2", title = "Windows second", host = "windows"),
        )
        setFixtureContent { TesseraTheme {
            AgentListPane(AgentCenterUiState(loading = false, grouping = "host", threads = rows), {}, {}, {}, {}, Modifier.safeDrawingPadding())
        } }
        compose.onNode(hasText("mac") and !hasClickAction()).assertIsDisplayed()
        compose.onNode(hasText("windows") and !hasClickAction()).performScrollTo().assertIsDisplayed()
        compose.onAllNodes(hasText("windows") and !hasClickAction()).assertCountEquals(1)
        compose.onNodeWithText("Windows second").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Unlabeled host").assertDoesNotExist()
    }

    @Test fun compactListKeepsUrgentAnswersAtZeroDepthWithTerminalFallback() {
        val detail = detail(capabilities = "1", actions = false)
        setFixtureContent {
            TesseraTheme {
                AgentListPane(
                    // No selected detail: this is a projection arriving while
                    // the phone remains on its list route.
                    state = AgentCenterUiState(loading = false, threads = listOf(detail.row), projectedDetails = mapOf(detail.row.key to detail)),
                    onSearch = {}, onSelect = {}, onGroupingChange = {}, onSpawn = {}, modifier = Modifier,
                )
            }
        }

        // A waiting row keeps one height and answers from its touch-and-hold
        // menu, as on iOS; without the answer capability the menu offers the
        // terminal instead (AgentRowAnswersComposeTest covers the answer order).
        compose.onNodeWithText("Open terminal to answer").assertDoesNotExist()
        compose.onNodeWithTag("agent-thread-${detail.row.key}").performTouchInput { longClick() }
        compose.onNodeWithTag("agent-row-terminal-${detail.row.key}").assertIsDisplayed()
            .assertTextEquals("Open terminal to answer")
    }

    @Test fun candidateKeepsItsLiveTailAndOnlyOpensTheExistingTerminal() {
        var opened: AgentTerminalCandidate? = null
        val candidate = AgentTerminalCandidate(
            key = "host:claude:pane", hostID = "fixture-host", providerID = "claude", provider = "Claude",
            title = "unproven terminal", host = "fixture-host", status = "waitingForInput", location = "main · pane %2",
            liveTail = "approval requested", binding = null,
        )
        setFixtureContent {
            TesseraTheme {
                AgentListPane(
                    state = AgentCenterUiState(loading = false, candidates = listOf(candidate)),
                    onSearch = {}, onSelect = {}, onGroupingChange = {}, onSpawn = {},
                    onOpenCandidateTerminal = { opened = it }, modifier = Modifier,
                )
            }
        }

        compose.onNodeWithText("Transcript identity unavailable; review in terminal.").assertIsDisplayed()
        compose.onNodeWithText("approval requested").assertIsDisplayed()
        compose.onNodeWithText("Open terminal").performClick()
        compose.runOnIdle { assertEquals(candidate.key, opened?.key) }
    }

    @Test fun actionCapableCandidateRendersOnlyItsBoundedPromptOptions() {
        val candidate = AgentTerminalCandidate(
            key = "host:claude:pane", hostID = "fixture-host", providerID = "claude", provider = "Claude",
            title = "unproven terminal", host = "fixture-host", status = "waitingForInput", location = "main · pane %2",
            liveTail = "", binding = SharedAgentValue.ObjectValue(mapOf(
                "agentPID" to SharedAgentValue.NumberValue("42"),
                "capabilities" to SharedAgentValue.NumberValue("8"),
            )),
            prompt = AgentPrompt("Approve deployment", null, "candidate-token", listOf(AgentPromptOption("approve", "Approve", true))),
        )
        var answered = false
        setFixtureContent {
            TesseraTheme {
                AgentListPane(
                    state = AgentCenterUiState(loading = false, candidates = listOf(candidate)),
                    onSearch = {}, onSelect = {}, onGroupingChange = {}, onSpawn = {},
                    onCandidatePromptAnswer = { _, _, _ -> answered = true }, modifier = Modifier,
                )
            }
        }

        compose.onNodeWithText("Approve deployment").assertIsDisplayed()
        compose.onNodeWithText("Approve").performClick()
        compose.runOnIdle { assertEquals(true, answered) }
    }

    @Test fun degradedDetailShowsTerminalFallbackAndDoesNotEnableComposer() {
        setFixtureContent {
            TesseraTheme {
                AgentDetailPane(
                    detail = detail(capabilities = "1", actions = false), draft = "", onDraftChange = {}, onSend = {},
                    onInterrupt = {}, onPromptAnswer = { _, _ -> }, onNewestVisible = {}, onLoadMore = {}, onOpenTerminal = {},
                    onFork = {}, onStartSpeech = {}, modifier = Modifier,
                )
            }
        }

        compose.onNodeWithText("Open terminal to answer").assertIsDisplayed()
        compose.onNodeWithTag("agent-composer").assertIsNotEnabled()
    }

    @Test fun spawnSheetRendersAllLaunchFieldsButIsDisabledWithoutExecutor() {
        setFixtureContent {
            TesseraTheme {
                AgentSpawnSheet(AgentLaunchKind.Spawn, onDismiss = {}, selected = detail("8", true), onLaunchRequested = null)
            }
        }

        compose.onNodeWithTag("agent-launch-task").assertIsDisplayed()
        compose.onNodeWithTag("agent-launch-name").assertIsDisplayed()
        compose.onNodeWithTag("agent-launch-directory").assertIsDisplayed()
        compose.onNodeWithTag("agent-launch-directory-choice").assertIsDisplayed()
        compose.onNodeWithText("Spawn").assertIsNotEnabled()
    }

    @Test fun spawnSheetOnlyAcceptsAJustProvenDirectory() {
        setFixtureContent {
            TesseraTheme {
                AgentSpawnSheet(AgentLaunchKind.Spawn, onDismiss = {}, selected = detail("8", true), onLaunchRequested = {})
            }
        }

        compose.onNodeWithTag("agent-launch-task").performTextReplacement("Review the fixture")
        compose.onNodeWithTag("agent-launch-directory").performTextReplacement("/not-proven")
        compose.onNodeWithText("Spawn").assertIsNotEnabled()
        compose.onNodeWithTag("agent-launch-directory-choice").performClick()
        compose.onNodeWithText("Spawn").assertIsEnabled()
    }

    @Test fun compactSpawnSheetUsesExplicitCancelAndCanLaunchAnyRouteCapableProvider() {
        var dismissed = false
        var request: AgentLaunchRequest? = null
        setFixtureContent {
            TesseraTheme {
                AgentSpawnSheet(
                    AgentLaunchKind.Spawn,
                    onDismiss = { dismissed = true },
                    selected = detail("8", true),
                    onLaunchRequested = { request = it },
                )
            }
        }

        compose.onNodeWithTag("agent-launch-task").performTextReplacement("Review the fixture")
        // The selected transcript is Claude, but launch is a property of its
        // live route, so Codex remains a deliberate spawn target. With the
        // task field focused the keyboard can scroll the picker out of the
        // sheet, so reach it as a person would; it must then be the choice.
        compose.onNodeWithText("Codex").performScrollTo().performClick()
        compose.onNodeWithText("Codex").assertIsSelected()
        compose.onNodeWithText("Spawn").performClick()
        compose.runOnIdle {
            assertEquals("codex", request?.providerID)
            assertEquals(true, dismissed)
        }
    }

    @Test fun compactSpawnSheetHasAnExplicitCancelRoute() {
        var dismissed = false
        setFixtureContent {
            TesseraTheme {
                AgentSpawnSheet(AgentLaunchKind.Spawn, onDismiss = { dismissed = true }, selected = detail("8", true), onLaunchRequested = {})
            }
        }

        compose.onNodeWithText("Cancel").performClick()
        compose.runOnIdle { assertEquals(true, dismissed) }
    }

    @Test fun expandedHeadersShareTitleStyleAndActionCenterline() =
        verifyExpandedHeaders(DpSize(840.dp, 600.dp))

    @Test fun landscapePhoneSplitHeadersKeepMainHeightWithSideCutout() =
        verifyExpandedHeaders(DpSize(915.dp, 411.dp), leftCutoutPx = 48)

    private fun verifyExpandedHeaders(size: DpSize, leftCutoutPx: Int = 0) {
        val context = compose.activity.applicationContext
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val registry = LiveAgentSessionRegistry()
        val coordinator = AndroidAgentSessionCoordinator(registry)
        val integration = AgentSessionIntegrationCoordinator(coordinator.directory, scope, coordinator)
        val presenter = AgentCenterPresenter(coordinator, AndroidAgentMetadataRepository(context),
            AndroidAgentCenterViewPreferences(context), scope, integration)
        val endpoint = AgentBackNavigationEndpoint()
        val registration = registry.register(endpoint)
        try {
            compose.runOnIdle { presenter.setEnabled(true) }
            runBlocking { endpoint.publish() }
            compose.waitUntil(15_000) { presenter.state.value.threads.any { it.key == endpoint.threadKey } }
            val cutoutType = WindowInsetsCompat.Type.displayCutout()
            val insets = WindowInsetsCompat.Builder()
                .setInsets(cutoutType, Insets.of(leftCutoutPx, 0, 0, 0))
                .setVisible(cutoutType, leftCutoutPx > 0)
                .build()
            setFixtureContent {
                Box(Modifier.fillMaxSize().safeDrawingPadding()) {
                    DeviceConfigurationOverride(
                        DeviceConfigurationOverride.WindowInsets(insets) then DeviceConfigurationOverride.ForcedSize(size),
                    ) {
                        TesseraTheme {
                            // Mirror the app shell: Scaffold owns system and cutout insets.
                            Scaffold(
                                modifier = Modifier.fillMaxSize().testTag("agent-test-scaffold"),
                                bottomBar = { NavigationBar {} },
                            ) { padding ->
                                AgentCenterScreen(presenter, onOpenTerminal = {},
                                    modifier = Modifier.fillMaxSize().padding(padding).consumeWindowInsets(padding),
                                    captureProtectionEnabled = false)
                            }
                        }
                    }
                }
            }
            compose.onNodeWithTag("agent-thread-${endpoint.threadKey}").assertIsDisplayed().performClick()
            val listTitle = compose.onNodeWithText(context.getString(R.string.agent_center_title), useUnmergedTree = true)
            val threadTitle = compose.onNodeWithTag("agent-thread-title-text", useUnmergedTree = true)

            fun SemanticsNodeInteraction.textLayout(): TextLayoutResult {
                val layouts = mutableListOf<TextLayoutResult>()
                performSemanticsAction(SemanticsActions.GetTextLayoutResult) { assertTrue(it(layouts)) }
                return layouts.single()
            }

            val listLayout = listTitle.textLayout().layoutInput
            val listStyle = listLayout.style
            val threadStyle = threadTitle.textLayout().layoutInput.style
            assertEquals("Both app bars must render the same title size", listStyle.fontSize, threadStyle.fontSize)
            assertEquals(17.sp, listStyle.fontSize)
            assertEquals(FontWeight.Bold, listStyle.fontWeight)
            assertEquals(listStyle.fontWeight, threadStyle.fontWeight)
            assertEquals(listStyle.fontFamily, threadStyle.fontFamily)

            val tolerance = with(listLayout.density) { 1.dp.toPx() }
            val mainHeight = with(listLayout.density) { 64.dp.roundToPx() }
            val listBar = compose.onNodeWithTag("agent-list-top-bar").fetchSemanticsNode()
            val detailBar = compose.onNodeWithTag("agent-thread-top-bar").fetchSemanticsNode()
            assertEquals("List app bar height", mainHeight, listBar.size.height)
            assertEquals("Thread app bar height", mainHeight, detailBar.size.height)
            val shell = compose.onNodeWithTag("agent-test-scaffold").fetchSemanticsNode().boundsInRoot
            val stripLeft = minOf(listBar.boundsInRoot.left, detailBar.boundsInRoot.left)
            assertEquals("Cutout padding is applied once", leftCutoutPx.toFloat(), stripLeft - shell.left, tolerance)
            assertEquals("List bar starts at the top", shell.top, listBar.boundsInRoot.top, tolerance)
            assertEquals("Thread bar starts at the top", shell.top, detailBar.boundsInRoot.top, tolerance)

            val centerY = listTitle.fetchSemanticsNode().boundsInRoot.center.y
            assertEquals("Thread title center Y", centerY, threadTitle.fetchSemanticsNode().boundsInRoot.center.y, tolerance)
            for (tag in listOf("agent-grouping", "agent-spawn", "agent-list-more", "agent-open-terminal", "agent-more")) {
                val action = compose.onNodeWithTag(tag).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
                assertEquals("$tag center Y", centerY, action.center.y, tolerance)
            }
        } finally {
            setFixtureContent {}
            compose.runOnIdle { presenter.close() }
            registration.close()
            integration.close()
            coordinator.close()
            scope.cancel()
        }
    }

    @Test fun detailRendersBoundedSharedMetadata() {
        setFixtureContent {
            TesseraTheme {
                AgentDetailPane(
                    detail = detail(capabilities = "8", actions = true), draft = "", onDraftChange = {}, onSend = {},
                    onInterrupt = {}, onPromptAnswer = { _, _ -> }, onNewestVisible = {}, onLoadMore = {}, onOpenTerminal = {},
                    onFork = {}, onStartSpeech = {}, modifier = Modifier,
                )
            }
        }

        // The metadata lives behind ⋯ → info, not above the transcript.
        compose.onNodeWithText("Host fixture-host · sshTmux · Session main · Pane %2").assertDoesNotExist()
        compose.onNodeWithTag("agent-more").performClick()
        compose.onNodeWithTag("agent-info").performClick()
        // tmux's window ID is no window number, so only the pane shows.
        compose.onNodeWithText("Host fixture-host · sshTmux · Session main · Pane %2").assertIsDisplayed()
        compose.onNodeWithText("Mode plan · 62% context · $1.20").assertIsDisplayed()
    }

    @Test fun forkSheetDefaultsToTheSameExactTargetFields() {
        setFixtureContent {
            TesseraTheme {
                AgentSpawnSheet(AgentLaunchKind.Fork, onDismiss = {}, selected = detail("8", true), onLaunchRequested = null)
            }
        }

        compose.onNodeWithText("Fork agent").assertIsDisplayed()
        compose.onNodeWithText("Window @1 · Pane %2").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("Fork").assertIsNotEnabled()
    }

    @Test fun typingInAnOlderTranscriptDoesNotEnableFollow() {
        val shown = detail("8", true).copy(prompt = null, live = historyBlocks(1..100))
        val readers = AgentReaderPresentation()
        val reader = readers.thread(shown.row.key, false)
        var draft by mutableStateOf("")
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, draft, { draft = it }, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers)
        } }
        compose.runOnIdle { assertFalse(reader.followingLatest) }
        compose.onNodeWithTag("agent-composer").performTextInput("an unsent review")
        compose.runOnIdle {
            assertEquals("an unsent review", draft)
            assertFalse(reader.followingLatest)
        }
    }

    @Test fun switchingDetailDuringTheAnchorDebounceFlushesTheOutgoingRecord() {
        val a = detail("8", true).copy(prompt = null, hasMore = false, live = historyBlocks(1..100))
        val b = a.copy(row = a.row.copy(key = "host:claude:other"), live = historyBlocks(201..300))
        val readers = AgentReaderPresentation()
        val reader = readers.thread(a.row.key, false)
        val anchors = mutableMapOf<String, String?>()
        var shown by mutableStateOf(a)
        setFixtureContent { TesseraTheme {
            val mounted = shown
            AgentDetailPane(mounted, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers,
                onViewportAnchor = { anchors[mounted.row.key] = it })
        } }
        compose.runOnIdle { reader.list.requestScrollToItem(20) }
        compose.waitUntil(5_000) { anchors[a.row.key] == "history21" }
        compose.mainClock.autoAdvance = false
        try {
            compose.runOnIdle { reader.list.requestScrollToItem(40) }
            compose.mainClock.advanceTimeByFrame()
            compose.runOnIdle {
                assertEquals(40, reader.list.firstVisibleItemIndex)
                assertEquals("history21", anchors[a.row.key])
                shown = b
            }
            compose.mainClock.advanceTimeByFrame()
            compose.runOnIdle {
                assertEquals("history41", anchors[a.row.key])
                assertEquals("history41#0", reader.visibleKey)
                assertFalse(anchors[b.row.key] == "history41")
            }
        } finally { compose.mainClock.autoAdvance = true }
    }

    @Test fun replacingTheSplitDetailSavesTheOutgoingLayoutsKey() {
        val a = detail("8", true).copy(prompt = null, live = historyBlocks(1..100))
        val b = a.copy(row = a.row.copy(key = "host:claude:other"),
            live = a.live.map { it.copy(recordID = "other-" + it.recordID) })
        val readers = AgentReaderPresentation()
        val reader = readers.thread(a.row.key, false)
        var shown by mutableStateOf(a)
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers)
        } }
        compose.runOnIdle { reader.list.requestScrollToItem(12, 7) }
        compose.waitForIdle()
        var key = ""
        compose.runOnIdle {
            key = reader.list.layoutInfo.visibleItemsInfo.first { it.index == reader.list.firstVisibleItemIndex }.key as String
            shown = b
        }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(key, reader.visibleKey) }
    }

    @Test fun collapsingABlockRemovesItsRetainedDisclosureEntry() {
        val shown = detail("8", true).copy(prompt = null,
            live = listOf(AgentBlock("Thought", "A bounded review thought.", kind = "thinking", recordID = "thought")))
        val readers = AgentReaderPresentation()
        val reader = readers.thread(shown.row.key, false)
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers)
        } }
        compose.onNodeWithTag("agent-block-expand-thought").performClick()
        compose.runOnIdle { assertTrue(reader.expandedBlocks.values.any { it }) }
        compose.onNodeWithTag("agent-block-expand-thought").performClick()
        compose.runOnIdle { assertTrue(reader.expandedBlocks.isEmpty()) }
    }

    @Test fun aShorterRestoredRowUsesItsFractionAndReportsItsAnchor() {
        val shown = detail("8", true).copy(prompt = null, live = historyBlocks(1..100))
        val readers = AgentReaderPresentation()
        val reader = readers.thread(shown.row.key, false).apply {
            visibleKey = "history47#0"; visibleOffset = 5000; visibleFraction = 0.35f
        }
        var anchor: String? = null
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers, onViewportAnchor = { anchor = it })
        } }
        compose.waitUntil(5_000) { anchor == "history47" }
        compose.runOnIdle {
            val row = reader.list.layoutInfo.visibleItemsInfo.first { it.key == "history47#0" }
            assertEquals(46, reader.list.firstVisibleItemIndex)
            assertEquals(agentRestoredRowOffset(0.35f, row.size), reader.list.firstVisibleItemScrollOffset)
        }
    }

    @Test fun firstWidthTransitionRestoresFractionCapturedByTheOutgoingPane() {
        val prose = (1..450).joinToString(" ") { "wrapping review word$it" }
        val shown = detail("8", true).copy(prompt = null,
            live = (1..12).map { AgentBlock("assistant", prose, recordID = "tall$it") })
        val readers = AgentReaderPresentation()
        val reader = readers.thread(shown.row.key, false)
        var wide by mutableStateOf(false)
        var anchor: String? = null
        setFixtureContent { TesseraTheme {
            androidx.compose.runtime.key(wide) {
                AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                    Modifier.width(if (wide) 560.dp else 260.dp).fillMaxSize().safeDrawingPadding(),
                    readers = readers, onViewportAnchor = { anchor = it })
            }
        } }
        compose.waitUntil(5_000) { reader.list.layoutInfo.visibleItemsInfo.isNotEmpty() }
        compose.runOnIdle { reader.list.requestScrollToItem(4, 0) }
        compose.waitForIdle()
        var oldSize = 0
        compose.runOnIdle {
            oldSize = reader.list.layoutInfo.visibleItemsInfo.first { it.index == 4 }.size
            reader.list.requestScrollToItem(4, (oldSize * 0.35f).toInt())
        }
        compose.waitForIdle()
        // The live pane records its settled place; nothing in this test seeds one.
        compose.waitUntil(5_000) { reader.visibleKey == "tall5#0" }
        var fraction = 0f
        compose.runOnIdle {
            val row = reader.list.layoutInfo.visibleItemsInfo.first { it.index == reader.list.firstVisibleItemIndex }
            assertEquals("tall5#0", row.key)
            assertTrue(reader.list.firstVisibleItemScrollOffset > 0)
            fraction = reader.list.firstVisibleItemScrollOffset.toFloat() / row.size
            assertEquals(fraction, reader.visibleFraction, 0.0001f)
            anchor = null
            wide = true
        }
        compose.waitUntil(5_000) { anchor != null && reader.visibleKey == "tall5#0" }
        compose.runOnIdle {
            val row = reader.list.layoutInfo.visibleItemsInfo.first { it.key == "tall5#0" }
            assertTrue("width must change the measured row height", row.size < oldSize)
            assertEquals(4, reader.list.firstVisibleItemIndex)
            assertEquals(agentRestoredRowOffset(fraction, row.size), reader.list.firstVisibleItemScrollOffset)
        }
    }

    @Test fun aMissingRestoredRowEventuallyReenablesAnchorReporting() {
        val shown = detail("8", true).copy(prompt = null, live = historyBlocks(1..100))
        val readers = AgentReaderPresentation()
        readers.thread(shown.row.key, false).visibleKey = "removed-row#0"
        var anchor: String? = null
        setFixtureContent { TesseraTheme {
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers, onViewportAnchor = { anchor = it })
        } }
        compose.waitUntil(5_000) { anchor != null }
        compose.runOnIdle { assertTrue(anchor!!.startsWith("history")) }
    }

    @Test fun aUserScrollInterruptingRestoreStillReportsViewportAnchors() {
        var shown by mutableStateOf(detail("8", true).copy(prompt = null, live = historyBlocks(1..40)))
        val readers = AgentReaderPresentation()
        val reader = readers.thread(shown.row.key, false).apply { visibleKey = "history73#0"; visibleFraction = 0.37f }
        val entered = kotlinx.coroutines.CompletableDeferred<Unit>()
        val release = kotlinx.coroutines.CompletableDeferred<Unit>()
        lateinit var scope: kotlinx.coroutines.CoroutineScope
        var anchor: String? = null
        setFixtureContent { TesseraTheme {
            scope = rememberCoroutineScope()
            AgentDetailPane(shown, "", {}, {}, {}, { _, _ -> }, {}, {}, {}, {}, {},
                Modifier.fillMaxSize().safeDrawingPadding(), readers = readers, onViewportAnchor = { anchor = it })
        } }
        try {
            compose.runOnIdle { scope.launch {
                reader.list.scroll(androidx.compose.foundation.MutatePriority.UserInput) {
                    scrollBy(17f)
                    entered.complete(Unit)
                    release.await()
                }
            } }
            compose.waitUntil(1_000) { entered.isCompleted }
            compose.runOnIdle { shown = shown.copy(live = historyBlocks(1..100)) }
            compose.waitUntil(1_500) { anchor != null }
            compose.runOnIdle {
                assertTrue("the user mutation still owns scrolling", reader.list.isScrollInProgress)
                assertTrue("interrupted restoration must re-enable anchors", anchor!!.startsWith("history"))
            }
            release.complete(Unit)
            compose.waitForIdle()
            compose.runOnIdle { reader.list.requestScrollToItem(9) }
            compose.waitUntil(5_000) { anchor == "history10" }
        } finally { release.complete(Unit) }
    }

    private fun detail(capabilities: String, actions: Boolean): AgentThreadDetail {
        val row = AgentThreadRow(
            key = "host:claude:thread", title = "Fixture", provider = "Claude", model = null, preview = null,
            status = "waitingForInput", attention = "needsYou", location = "fixture", queuedCount = null,
            isFork = false, actionAvailable = actions, spawnAvailable = true, forkAvailable = true,
            hostID = "fixture-host", providerID = "claude", providerSessionID = "fixture-thread",
            host = "fixture-host", permissionMode = "plan", contextPercent = "62.0", totalCost = "1.20",
            linesAdded = "14", linesRemoved = "3",
            lastActivityMillis = 1_704_067_200_000L,
        )
        return AgentThreadDetail(
            row = row,
            live = listOf(AgentBlock("assistant", "Ready", recordID = "1")),
            activity = listOf(
                AgentBlock("tool", "Checked", recordID = "2", displayTimeMillis = 1_704_112_040_000L),
                AgentBlock("system", "Background synchronization", kind = "system", recordID = "system-1"),
            ),
            changes = listOf(AgentBlock("modified", "file", recordID = "3")),
            binding = SharedAgentValue.ObjectValue(mapOf(
                "liveSessionID" to SharedAgentValue.StringValue("fixture-live"),
                "carrierGeneration" to SharedAgentValue.NumberValue("1"),
                "transport" to SharedAgentValue.StringValue("sshTmux"),
                "tmuxSession" to SharedAgentValue.StringValue("main"),
                "windowID" to SharedAgentValue.StringValue("@1"),
                "paneID" to SharedAgentValue.StringValue("%2"),
                "capabilities" to SharedAgentValue.NumberValue(capabilities),
            )),
            hasMore = false,
            prompt = AgentPrompt("Choose deployment", null, livePromptActionToken("fresh-fixture-signature"), listOf(
                AgentPromptOption("safe", "Safe", true), AgentPromptOption("fast", "Fast", false),
            ), fresh = AgentFreshPrompt(
                signature = "fresh-fixture-signature",
                options = listOf(
                    AgentFreshPromptOption("safe", "Safe", "1", true),
                    AgentFreshPromptOption("fast", "Fast", "2", false),
                ),
            )),
            provenDirectories = listOf("/fixture"),
        )
    }
}
