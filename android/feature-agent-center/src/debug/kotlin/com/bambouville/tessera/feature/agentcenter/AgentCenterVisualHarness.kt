package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.BoxWithConstraints
import com.bambouville.tessera.core.bridge.SharedProgramStatusEntry
import com.bambouville.tessera.core.bridge.SharedProgramStatusState
import com.bambouville.tessera.core.bridge.SharedProgramStatusBlockedKind
import com.bambouville.tessera.core.bridge.SharedProgramStatusTerminal
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.core.bridge.SharedAgentSnapshot
import com.bambouville.tessera.core.bridge.SharedAgentSnapshotKind
import com.bambouville.tessera.core.bridge.SharedAgentValue
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraHairline

/** Debug-only, host-free fixture scenes for visual and accessibility review. */
enum class AgentCenterHarnessScene(val slug: String, val label: String) {
    PhoneList("agents-list", "agents list"),
    PhonePrompt("agents-prompt", "agents prompt"),
    Markdown("agents-markdown", "agents markdown"),
    Prompts("agents-prompts", "agents prompt bar"),
    PromptsCapped("agents-prompts-capped", "agents prompt bar past the limit"),
    TabletSplit("agents-tablet", "agents tablet"),
    Degraded("agents-degraded", "agents degraded"),
    Spawn("agents-spawn", "agents spawn"),
    Fork("agents-fork", "agents fork"),
    StatusReady("agents-status-ready", "agent ready"),
    StatusWorking("agents-status-working", "agent working"),
    StatusInput("agents-status-input", "agent needs input"),
    StatusApproval("agents-status-approval", "agent needs approval"),
    StatusQuestion("agents-status-question", "agent needs an answer"),
    StatusAuth("agents-status-auth", "agent sign-in needed"),
    StatusFinished("agents-status-finished", "agent finished"),
    StatusFailed("agents-status-failed", "agent failed"),
    StatusHistorical("agents-status-historical", "agent historical fallback"),
    StatusDisabled("agents-status-disabled", "agent disabled fallback"),
    StatusUnbound("agents-status-unbound", "agent unbound fallback"),
}

@Composable
fun AgentCenterVisualHarness(scene: AgentCenterHarnessScene, modifier: Modifier = Modifier) {
    val fixture = remember { AgentHarnessFixture() }
    // This is a fake port, not an endpoint: harness interactions never reach
    // SSH, tmux, JNI, or the app database.
    val port = remember { FakeAgentHarnessPort() }
    val detail = if (scene == AgentCenterHarnessScene.Degraded) fixture.observeOnlyDetail else fixture.actionableDetail
    when (scene) {
        AgentCenterHarnessScene.PhoneList -> AgentListPane(
            state = fixture.state,
            onSearch = port::search,
            onSelect = port::select,
            onGroupingChange = port::grouping,
            onSpawn = { port.launch(AgentLaunchKind.Spawn) },
            modifier = modifier,
        )
        AgentCenterHarnessScene.PhonePrompt,
        AgentCenterHarnessScene.Degraded -> AgentDetailPane(
            detail = detail,
            draft = "",
            onDraftChange = port::draft,
            onSend = port::send,
            onInterrupt = port::interrupt,
            onPromptAnswer = port::answer,
            onNewestVisible = port::acknowledge,
            onLoadMore = {},
            onOpenTerminal = port::openTerminal,
            onFork = { port.launch(AgentLaunchKind.Fork) },
            onStartSpeech = port::voice,
            modifier = modifier,
        )
        AgentCenterHarnessScene.Markdown -> AgentDetailPane(
            detail = fixture.markdownDetail,
            draft = "",
            onDraftChange = port::draft,
            onSend = port::send,
            onInterrupt = port::interrupt,
            onPromptAnswer = port::answer,
            onNewestVisible = port::acknowledge,
            onLoadMore = {},
            onOpenTerminal = port::openTerminal,
            onFork = { port.launch(AgentLaunchKind.Fork) },
            onStartSpeech = port::voice,
            modifier = modifier,
        )
        AgentCenterHarnessScene.Prompts,
        AgentCenterHarnessScene.PromptsCapped -> AgentDetailPane(
            detail = fixture.promptsDetail,
            draft = "",
            onDraftChange = port::draft,
            onSend = port::send,
            onInterrupt = port::interrupt,
            onPromptAnswer = port::answer,
            onNewestVisible = port::acknowledge,
            onLoadMore = {},
            onOpenTerminal = port::openTerminal,
            onFork = { port.launch(AgentLaunchKind.Fork) },
            onStartSpeech = port::voice,
            modifier = modifier,
            promptIndex = if (scene == AgentCenterHarnessScene.PromptsCapped) fixture.cappedPromptScan else null,
        )
        AgentCenterHarnessScene.TabletSplit -> Box(modifier.background(LocalTesseraTokens.current.bg)) {
            // Waiting rows keep one height; their answers are in each row's long-press menu.
            Row(Modifier.fillMaxSize()) {
                AgentListPane(fixture.tabletState, port::search, port::select, port::grouping, { port.launch(AgentLaunchKind.Spawn) }, Modifier.width(320.dp).fillMaxHeight(),
                    expandedStrip = true)
                TesseraHairline(Modifier.width(1.dp).fillMaxHeight())
                AgentDetailPane(
                    detail = fixture.actionableDetail, draft = "", onDraftChange = port::draft, onSend = port::send,
                    onInterrupt = port::interrupt, onPromptAnswer = port::answer, onNewestVisible = port::acknowledge,
                    onLoadMore = {},
                    onOpenTerminal = port::openTerminal, onFork = { port.launch(AgentLaunchKind.Fork) },
                    onStartSpeech = port::voice,
                    modifier = Modifier.weight(1f),
                    expandedStrip = true,
                )
            }
        }
        AgentCenterHarnessScene.StatusReady,
        AgentCenterHarnessScene.StatusWorking,
        AgentCenterHarnessScene.StatusInput,
        AgentCenterHarnessScene.StatusApproval,
        AgentCenterHarnessScene.StatusQuestion,
        AgentCenterHarnessScene.StatusAuth,
        AgentCenterHarnessScene.StatusFinished,
        AgentCenterHarnessScene.StatusFailed,
        AgentCenterHarnessScene.StatusHistorical,
        AgentCenterHarnessScene.StatusDisabled,
        AgentCenterHarnessScene.StatusUnbound -> BoxWithConstraints(modifier) {
            val state = when (scene) {
                AgentCenterHarnessScene.StatusReady -> SharedProgramStatusState.IDLE
                AgentCenterHarnessScene.StatusFinished -> SharedProgramStatusState.DONE
                AgentCenterHarnessScene.StatusFailed -> SharedProgramStatusState.ERROR
                AgentCenterHarnessScene.StatusWorking, AgentCenterHarnessScene.StatusHistorical -> SharedProgramStatusState.WORKING
                else -> SharedProgramStatusState.BLOCKED
            }
            val kind = when (scene) {
                AgentCenterHarnessScene.StatusApproval -> SharedProgramStatusBlockedKind.PERMISSION
                AgentCenterHarnessScene.StatusQuestion -> SharedProgramStatusBlockedKind.QUESTION
                AgentCenterHarnessScene.StatusAuth -> SharedProgramStatusBlockedKind.AUTH
                else -> null
            }
            val report = SharedProgramStatusEntry(SharedProgramStatusTerminal.Raw, emptyList(), state, kind,
                if (state in listOf(SharedProgramStatusState.WORKING, SharedProgramStatusState.BLOCKED)) 40 else null,
                null, null, null, scene == AgentCenterHarnessScene.StatusHistorical, false, 1, null, null)
            val shown = fixture.actionableDetail.copy(row = fixture.actionableDetail.row.copy(status = "idle", attention = "none"), prompt = null)
            AgentDetailPane(
                detail = shown, draft = "", onDraftChange = port::draft, onSend = port::send,
                onInterrupt = port::interrupt, onPromptAnswer = port::answer, onNewestVisible = port::acknowledge,
                onLoadMore = {}, onOpenTerminal = port::openTerminal, onFork = { port.launch(AgentLaunchKind.Fork) },
                onStartSpeech = port::voice, modifier = Modifier.fillMaxSize(),
                onBack = if (maxWidth < 760.dp) ({}) else null,
                programStatusForThread = {
                    report.takeUnless { scene == AgentCenterHarnessScene.StatusDisabled || scene == AgentCenterHarnessScene.StatusUnbound }
                },
            )
        }
        AgentCenterHarnessScene.Spawn,
        AgentCenterHarnessScene.Fork -> {
            // Kept visible even though the fake port has no executor, exercising
            // the truthful disabled launch state and every form field.
            AgentSpawnSheet(
                kind = if (scene == AgentCenterHarnessScene.Fork) AgentLaunchKind.Fork else AgentLaunchKind.Spawn,
                onDismiss = {}, selected = fixture.actionableDetail, onLaunchRequested = null,
            )
        }
    }
}

private class FakeAgentHarnessPort {
    private var lastInteraction by mutableStateOf("")
    fun search(value: String) { lastInteraction = "search:$value" }
    fun select(value: String) { lastInteraction = "select:$value" }
    fun grouping(value: String) { lastInteraction = "grouping:$value" }
    fun draft(value: String) { lastInteraction = "draft:$value" }
    fun send() { lastInteraction = "send" }
    fun interrupt() { lastInteraction = "interrupt" }
    fun answer(prompt: AgentPrompt, answer: AgentPromptAnswerChoice) { lastInteraction = "answer:${prompt.actionToken}:$answer" }
    fun acknowledge(value: String) { lastInteraction = "ack:$value" }
    fun openTerminal() { lastInteraction = "open-terminal" }
    fun voice() { lastInteraction = "voice" }
    fun launch(value: AgentLaunchKind) { lastInteraction = "launch:$value" }
}

private class AgentHarnessFixture {
    private val summary = SharedAgentValue.ObjectValue(mapOf(
        "id" to SharedAgentValue.ObjectValue(mapOf(
            "hostID" to SharedAgentValue.StringValue("fixture-host"),
            "providerID" to SharedAgentValue.StringValue("claude"),
            "providerSessionID" to SharedAgentValue.StringValue("fixture-session"),
        )),
        "title" to SharedAgentValue.StringValue("Review release notes"),
        "providerName" to SharedAgentValue.StringValue("Claude Code"),
        "model" to SharedAgentValue.StringValue("fixture model"),
        "preview" to SharedAgentValue.StringValue("Waiting for deployment choice"),
        "status" to SharedAgentValue.StringValue("waitingForInput"),
        "attention" to SharedAgentValue.StringValue("needsYou"),
        "projectBasename" to SharedAgentValue.StringValue("tessera"),
        "branch" to SharedAgentValue.StringValue("feature/agents"),
        "availability" to SharedAgentValue.ObjectValue(mapOf(
            "actions" to SharedAgentValue.BooleanValue(true),
            "spawn" to SharedAgentValue.BooleanValue(true),
            "fork" to SharedAgentValue.BooleanValue(true),
        )),
    ))
    private val prompt: SharedAgentValue.ObjectValue = run {
        val wire = SharedAgentValue.ObjectValue(mapOf(
            "token" to SharedAgentValue.ObjectValue(mapOf("rawValue" to SharedAgentValue.StringValue("fixture-token"))),
            "title" to SharedAgentValue.StringValue("Choose deployment"),
            "detail" to SharedAgentValue.StringValue("Fixture prompt; no remote action is possible."),
            "options" to SharedAgentValue.ArrayValue(listOf(
                SharedAgentValue.ObjectValue(mapOf("id" to SharedAgentValue.StringValue("safe"), "label" to SharedAgentValue.StringValue("Safe"))),
                SharedAgentValue.ObjectValue(mapOf("id" to SharedAgentValue.StringValue("fast"), "label" to SharedAgentValue.StringValue("Fast"))),
            )),
        ))
        SharedAgentValue.ObjectValue(mapOf(
            "actionPrompt" to SharedAgentValue.ObjectValue(mapOf("_0" to wire)),
        ))
    }
    private fun detailSnapshot(capabilities: String): SharedAgentSnapshot {
        val binding = SharedAgentValue.ObjectValue(mapOf(
            "liveSessionID" to SharedAgentValue.StringValue("fixture-live-session"),
            "tmuxSession" to SharedAgentValue.StringValue("main"),
            "windowID" to SharedAgentValue.StringValue("@1"),
            "paneID" to SharedAgentValue.StringValue("%2"),
            "capabilities" to SharedAgentValue.NumberValue(capabilities),
        ))
        val messages = SharedAgentValue.ArrayValue(listOf(
            SharedAgentValue.ObjectValue(mapOf(
                "recordID" to SharedAgentValue.StringValue("fixture-message"),
                "role" to SharedAgentValue.StringValue("assistant"),
                "blocks" to SharedAgentValue.ArrayValue(listOf(
                    SharedAgentValue.ObjectValue(mapOf("text" to SharedAgentValue.ObjectValue(mapOf(
                        "_0" to SharedAgentValue.StringValue("I found two deploy options."),
                    )))),
                    prompt,
                )),
            )),
        ))
        val thread = SharedAgentValue.ObjectValue(mapOf(
            "summary" to summary,
            "binding" to binding,
            "messages" to messages,
        ))
        return SharedAgentSnapshot(
            runtimeGeneration = 1,
            kind = SharedAgentSnapshotKind.Thread,
            payload = SharedAgentValue.ObjectValue(mapOf("thread" to thread)),
        )
    }

    val actionableDetail = requireNotNull(AgentPresentation.detail(detailSnapshot("8")))
    val observeOnlyDetail = requireNotNull(AgentPresentation.detail(detailSnapshot("1")))
    val markdownDetail = actionableDetail.copy(
        row = actionableDetail.row.copy(title = "Markdown sample", preview = null),
        live = listOf(AgentBlock("assistant", AGENT_MARKDOWN_VERIFICATION_SAMPLE, kind = "text", recordID = "fixture-markdown")),
        hasMore = false,
        prompt = null,
    )
    /** Twelve prompts and their replies, for the prompt bar. */
    val promptsDetail: AgentThreadDetail = run {
        val texts = listOf(
            "Fix the flaky upload resume test",
            "Add a test that kills the upload mid-chunk and resumes from the token. This is the log from the last failure:\n\n```\n09:12:44 upload chunk 14/40 sent (3.1 MB)\n09:12:44 connection reset by peer\n09:12:46 resume token missing; restarting at byte 0\n```\n\nIt should resume at chunk 15, not restart. Keep the test under two seconds and don't touch the network: fake the reset in the transport.",
            "Why does the resume token survive a host restart but not a reinstall?",
            "`/review uploads`",
            "Run them 50 times on the device sim and tell me the failure rate",
        )
        val start = 1_795_560_000_000L
        val blocks = mutableListOf<AgentBlock>()
        val prompts = mutableListOf<AgentUserPrompt>()
        for (index in 0 until 12) {
            val text = if (index == 11) "Keep the token device-only, but show “Resume unavailable” instead of restarting silently"
                else texts[index % texts.size]
            val time = start + index * 420_000L
            blocks += AgentBlock("", text, kind = "text", recordID = "prompt-$index", role = "user", displayTimeMillis = time)
            blocks += AgentBlock("", "Reply to prompt ${index + 1}. Checked the change against the other upload paths and the Android client.",
                kind = "text", recordID = "reply-$index", role = "assistant", displayTimeMillis = time + 60_000L)
            val command = text.startsWith("`/")
            val line = if (command) text.trim('`') else text.lineSequence().filter { !it.startsWith("```") }
                .joinToString(" ").split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
            prompts += AgentUserPrompt("prompt-$index", displayTimeMillis = time, line = line,
                longer = !command && line != text.trim(), isCommand = command)
        }
        actionableDetail.copy(row = actionableDetail.row.copy(title = "Fix flaky upload resume", preview = null),
            live = blocks, prompts = prompts, hasMore = false, prompt = null)
    }
    /** A host scan that stopped at the 2,000-prompt limit. */
    val cappedPromptScan: AgentUserPromptIndex = AgentUserPromptIndex().beginScan().appendScan(
        (0 until 2_000).map { AgentUserPrompt("early-$it", sequence = (10_000 - it).toString(), line = "Earlier prompt ${2_000 - it}: check upload case ${2_000 - it}") },
        finished = false)
    val state = AgentCenterUiState(
        loading = false,
        threads = listOf(actionableDetail.row),
        selectedThreadKey = actionableDetail.row.key,
        detail = actionableDetail,
    )
    /** A second waiting thread that is not the one open beside the list. */
    private val otherWaitingDetail = actionableDetail.copy(
        row = actionableDetail.row.copy(
            key = canonicalAgentThreadKey("fixture-host", "claude", "fixture-billing"),
            providerSessionID = "fixture-billing",
            title = "Migrate billing tables",
            preview = "Run the migration now?",
        ),
        prompt = actionableDetail.prompt?.copy(actionToken = "fixture-token-billing", title = "Run the migration now?"),
    )
    val tabletState = state.copy(
        threads = listOf(actionableDetail.row, otherWaitingDetail.row),
        projectedDetails = listOf(actionableDetail, otherWaitingDetail).associateBy { it.row.key },
    )
}

/** Mirrors `AgentMarkdownDocument.verificationSample` in shared Swift Core. */
internal const val AGENT_MARKDOWN_VERIFICATION_SAMPLE = "# Deployment summary\n\nThe **migration** completed with `0` failures.\n\n- [x] Back up state\n- [ ] Verify the remote host\n\n| Check | Result |\n| :--- | ---: |\n| Tests | passing |\n\n```sh\ntessera status\n```"
