package com.bambouville.tessera.feature.agentcenter

import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import androidx.activity.compose.BackHandler
import android.content.res.Configuration
import com.bambouville.tessera.core.bridge.SharedAgentReadStatus
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.shape.CircleShape
import com.bambouville.tessera.core.bridge.SharedProgramStatusEntry
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.ui.semantics.stateDescription
import com.bambouville.tessera.design.ChangesetLocation
import com.bambouville.tessera.design.LocalChangesetAccess
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.RadioButton
import androidx.compose.foundation.selection.selectable
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SmallFloatingActionButton
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.Icon
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.ensureActive
import com.bambouville.tessera.design.LocalArtifactOpener
import com.bambouville.tessera.design.keepingKnownCount
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraButton
import com.bambouville.tessera.design.TesseraButtonStyle
import com.bambouville.tessera.design.TesseraEmptyState
import com.bambouville.tessera.design.TesseraHairline
import com.bambouville.tessera.design.TesseraIconButton
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.TesseraKicker
import com.bambouville.tessera.design.TesseraPageHeader
import com.bambouville.tessera.design.TesseraSearchField
import com.bambouville.tessera.design.TesseraSegmented
import com.bambouville.tessera.design.TesseraSubPageHeader
import com.bambouville.tessera.design.TesseraTextField
import com.bambouville.tessera.design.TesseraType
import com.bambouville.tessera.markdown.TesseraMarkdownText
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.collectLatest

/** Both 16dp row gutters. */
private const val AGENT_ROW_HORIZONTAL_PADDING_DP = 32f
/** Average advance of `rowTitle` in the bundled face, near enough for a clip budget. */
private const val AGENT_ROW_TITLE_GLYPH_DP = 7.4f

private val agentExpandedTitleStyle = TesseraType.rowTitle.copy(fontSize = 17.sp, fontWeight = FontWeight.Bold)

/** Clear only the exact draft accepted in Core's asynchronous ActionPlan. */
internal fun draftAfterActionPlan(draft: String, acceptedText: String): String = if (draft == acceptedText) "" else draft

/**
 * Shared phone/tablet composition. Width chooses split layout; it does not make
 * a device-idiom assumption, so split windows and large accessibility font sizes
 * retain the phone list-to-detail route.
 */
@Composable
fun AgentCenterScreen(
    presenter: AgentCenterPresenter,
    onOpenTerminal: (AgentThreadDetail) -> Unit,
    modifier: Modifier = Modifier,
    /** Wired by the app only once it has a generation-safe launch executor. */
    onLaunchRequested: ((AgentLaunchRequest) -> Unit)? = null,
    /** Candidates have no conversation authority; this only reveals their host terminal. */
    onOpenCandidateTerminal: (AgentTerminalCandidate) -> Unit = {},
    captureProtectionEnabled: Boolean = true,
    /** Whether a thread's bound live session is connected now; read only when a menu opens. */
    isBoundSessionConnected: (AgentThreadDetail) -> Boolean = { false },
    /**
     * A transcript path for the thread's bound, connected session (Open in
     * Artifacts, Reveal in Files). Null: no session route, so a selection
     * offers Reveal nowhere and opens only absolute paths and loopback links.
     */
    onSelectionPathAction: ((AgentThreadDetail, AgentSelectionPathAction, String) -> Unit)? = null,
    programStatusForThread: @Composable (AgentThreadDetail) -> SharedProgramStatusEntry? = { null },
    /** The app keeps this screen composed underneath its lock overlay. */
    backNavigationEnabled: Boolean = true,
    onCompactThreadVisibleChanged: (Boolean) -> Unit = {},
    appLocked: Boolean = false,
) {
    val state by presenter.state.collectAsState()
    val currentBoundSessionConnected by rememberUpdatedState(isBoundSessionConnected)
    val currentSelectionPathAction by rememberUpdatedState(onSelectionPathAction)
    val selectionActions = remember(presenter) {
        AgentTranscriptSelectionActions(
            isSessionConnected = { detail -> currentSelectionPathAction != null && currentBoundSessionConnected(detail) },
            onPathAction = { detail, action, selection -> currentSelectionPathAction?.invoke(detail, action, selection) },
            onMiss = presenter::reportSelectionMiss,
            onSessionUnavailable = presenter::reportTerminalUnavailable,
        )
    }
    AgentCenterWindowPrivacy(enabled = captureProtectionEnabled)
    val context = LocalContext.current
    val speech = remember(context) { AndroidAgentSpeechAdapter(context) }
    val draftKey = state.selectedThreadKey.orEmpty()
    val draft = state.drafts[draftKey].orEmpty()
    val setDraft: (String) -> Unit = { presenter.setDraft(draftKey, it) }
    val openAttachmentPicker = rememberAgentAttachmentPicker(presenter::completeAttachmentSelection)
    val openPhotoPicker = rememberAgentPhotoPicker(presenter::completeAttachmentSelection)
    var pendingSpeech by remember(appLocked) { mutableStateOf<(() -> Unit)?>(null) }
    val microphonePermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted && !appLocked) pendingSpeech?.invoke()
        pendingSpeech = null
    }
    val startSpeech = {
        val originKey = draftKey
        val acceptDraft: (String) -> Unit = { spoken ->
            presenter.appendDraft(originKey, spoken)
        }
        speech.start(onDraft = acceptDraft, requestPermission = {
            pendingSpeech = { speech.start(onDraft = acceptDraft, requestPermission = {}) }
            microphonePermission.launch(Manifest.permission.RECORD_AUDIO)
        })
    }
    var launchKind by remember(appLocked) { mutableStateOf<AgentLaunchKind?>(null) }
    LaunchedEffect(appLocked) { if (appLocked && state.notice != null) presenter.clearNotice() }
    val readers = presenter.readerPresentation
    var compactDetail by readers::compactDetail
    // Typed answers survive the thread closing and reopening.
    val promptDrafts = readers.promptDrafts
    LaunchedEffect(state.threads, state.projectedDetails) {
        readers.retain(state.threads.map { it.key }.toSet() + state.projectedDetails.keys)
    }
    val searchFocus = remember { FocusRequester() }
    LaunchedEffect(Unit) { presenter.activate() }

    CompositionLocalProvider(LocalAgentCenterLocked provides appLocked) {
    BoxWithConstraints(modifier.fillMaxSize().onPreviewKeyEvent { appLocked }.onKeyEvent { event ->
        if (appLocked || event.type != KeyEventType.KeyDown) return@onKeyEvent false
        val command = event.isCtrlPressed || event.isMetaPressed
        val selected = presenter.displayedShortcutDetail()
        when {
            command && event.key == Key.N -> {
                // The sheet remains capability-gated; this shortcut never
                // fabricates a launch target for a list-only summary.
                if (selected?.row?.spawnAvailable == true && selected.launchTargetOrNull() != null) {
                    launchKind = AgentLaunchKind.Spawn
                    true
                } else false
            }
            command && event.key == Key.F -> {
                // A phone detail route does not compose its list search field;
                // do not request focus from an unattached FocusRequester.
                if (!compactDetail) {
                    searchFocus.requestFocus()
                    true
                } else false
            }
            command && event.key == Key.Enter -> selected?.let { onOpenTerminal(it); true } ?: false
            event.key.promptOptionIndexOrNull() != null -> {
                val detail = selected ?: return@onKeyEvent false
                val prompt = detail.prompt ?: return@onKeyEvent false
                // The card shows a permission as Deny … Allow: digit 1 is its first button.
                val option = AgentActivitySummary.shortcutOption(prompt, event.key.promptOptionIndexOrNull()!!) ?: return@onKeyEvent false
                if (detail.row.key in state.actionThreads) Unit
                else if (detail.canAnswerPrompt() && !option.acceptsText)
                    presenter.requestPromptAnswer(detail, prompt, AgentPromptAnswerChoice.Option(option.id))
                else if (!detail.canAnswerPrompt()) onOpenTerminal(detail)
                true
            }
            // Escape is intentionally only an interrupt shortcut with a clear
            // detail/action context and no unsent composer text to lose.
            event.key == Key.Escape && draft.isBlank() && selected?.row?.actionAvailable == true -> {
                presenter.requestAction(selected, "interrupt")
            }
            else -> false
        }
    }) {
        // 300dp list + a usable detail reading width. At larger font scale Compose
        // reports less effective width and naturally falls into the compact route.
        val expanded = maxWidth >= 760.dp
        val visibleThreadKey = state.selectedThreadKey.takeIf { expanded || compactDetail }
        val hasDetail = state.detail != null || state.projectedDetails[state.selectedThreadKey] != null ||
            state.threads.any { it.key == state.selectedThreadKey }
        androidx.compose.runtime.SideEffect { onCompactThreadVisibleChanged(!expanded && compactDetail && hasDetail) }
        DisposableEffect(Unit) { onDispose { onCompactThreadVisibleChanged(false) } }
        DisposableEffect(presenter) {
            presenter.openSurface(visibleThreadKey)
            onDispose { presenter.closeSurface() }
        }
        DisposableEffect(presenter, visibleThreadKey) {
            presenter.setOpenDetail(visibleThreadKey)
            // Surface disposal retires display demand for the whole mount.
            onDispose { }
        }
        LaunchedEffect(visibleThreadKey) {
            val threadKey = visibleThreadKey ?: return@LaunchedEffect
            while (true) {
                presenter.refreshVisibleTranscript(threadKey)
                kotlinx.coroutines.delay(3_000)
            }
        }
        val selected = state.detail ?: state.projectedDetails[state.selectedThreadKey] ?: state.threads.firstOrNull { it.key == state.selectedThreadKey }?.let {
            AgentThreadDetail(it, emptyList(), emptyList(), emptyList(), null, false)
        }
        // The root tab callback is composed before this screen. Register this
        // narrower route after it so the dispatcher pops the thread first.
        // A split detail is part of the root, not a pushed navigation layer.
        BackHandler(enabled = backNavigationEnabled && !expanded && compactDetail && selected != null) {
            compactDetail = false
        }
        if (expanded) {
            Row(Modifier.fillMaxSize()) {
                AgentListPane(
                    state = state,
                    onSearch = presenter::search,
                    onSelect = presenter::select,
                    onOpenSearchResult = presenter::openSearchResult,
                    onGroupingChange = presenter::setGrouping,
                    onSpawn = { launchKind = AgentLaunchKind.Spawn },
                    onPromptAnswer = presenter::requestPromptAnswer,
                    onCandidatePromptAnswer = presenter::requestCandidatePromptAnswer,
                    onOpenTerminal = onOpenTerminal,
                    onOpenCandidateTerminal = onOpenCandidateTerminal,
                    searchFocus = searchFocus,
                    onTitleWidthChange = presenter::setTitleCharacterBudget,
                    onCardVisibility = presenter::setCardVisible,
                    listState = readers.threadList,
                    searchListState = readers.searchList,
                    modifier = Modifier.widthIn(min = 300.dp, max = 360.dp).fillMaxHeight(),
                    expandedStrip = true,
                )
                TesseraHairline(Modifier.width(1.dp).fillMaxHeight())
                AgentDetailPane(
                    programStatusForThread = programStatusForThread,
                    readers = readers,
                    detail = selected,
                    promptDrafts = promptDrafts,
                    draft = draft,
                    onDraftChange = setDraft,
                    onSend = { selected?.let { detail ->
                        presenter.requestAction(detail, "send", draft)
                    } },
                    onInterrupt = { selected?.let { presenter.requestAction(it, "interrupt") } },
                    onPromptAnswer = { prompt, option -> selected?.let { presenter.requestPromptAnswer(it, prompt, option) } },
                    onNewestVisible = { recordID -> selected?.let { presenter.acknowledge(it.row.key, recordID) } },
                    onCompletionVisible = { selected?.let { presenter.acknowledgeCompletion(it.row.key) } },
                    onLoadNewer = { selected?.let { presenter.loadNewer(it.row.key) } },
                    onReturnToLatest = { selected?.let { presenter.returnToLatest(it.row.key) } },
                    onViewportAnchor = { recordID -> selected?.let { presenter.viewportAnchor(it.row.key, recordID) } },
                    onViewportCoverage = { first, last -> selected?.let { presenter.viewportCoverage(it.row.key, first, last) } },
                    searchLanding = state.searchLanding,
                    onSearchLanded = presenter::finishSearchLanding,
                    promptIndex = selected?.let { state.promptIndexes[it.row.key] },
                    promptScanning = selected?.row?.key?.let { it == state.promptScanningThread } == true,
                    onScanPrompts = { selected?.let { presenter.scanUserPrompts(it.row.key) } },
                    onOpenPrompt = presenter::openPrompt,
                    opensAtLatest = state.latestOpening != null && state.latestOpening == selected?.row?.key,
                    onOpenedAtLatest = { selected?.let { presenter.finishLatestOpening(it.row.key) } },
                    onLoadMore = { selected?.let { presenter.loadMore(it.row.key) } },
                    onFillHistory = { selected?.let { presenter.fillHistory(it.row.key) } },
                    onRetainBridgedRows = { selected?.let { presenter.retainBridgedRows(it.row.key) } },
                    onOpenTerminal = { selected?.let(onOpenTerminal) },
                    onFork = { launchKind = AgentLaunchKind.Fork },
                    onStartSpeech = startSpeech,
                    speechAvailable = speech.isAvailable,
                    onAttach = { selected?.let { if (presenter.beginAttachmentSelection(it)) openAttachmentPicker() } },
                    onAttachPhoto = { selected?.let { if (presenter.beginAttachmentSelection(it)) openPhotoPicker() } },
                    onQueue = { selected?.let { presenter.requestAction(it, "queue", draft) } },
                    sending = draftKey in state.sendingThreads,
                    promptActionPending = draftKey in state.actionThreads,
                    uploading = draftKey in state.uploadingThreads,
                    loadingTranscript = draftKey in state.loadingTranscriptThreads,
                    capacityLimited = draftKey in state.ingestionCapacityThreads,
                    readStatus = state.ingestionReadStatuses[draftKey],
                    selectionActions = selectionActions,
                    modifier = Modifier.weight(1f),
                    expandedStrip = true,
                )
            }
        } else if (compactDetail && selected != null) {
            AgentDetailPane(
                programStatusForThread = programStatusForThread,
                readers = readers,
                detail = selected,
                promptDrafts = promptDrafts,
                draft = draft,
                onDraftChange = setDraft,
                onSend = {
                    presenter.requestAction(selected, "send", draft)
                },
                onInterrupt = { presenter.requestAction(selected, "interrupt") },
                onPromptAnswer = { prompt, option -> presenter.requestPromptAnswer(selected, prompt, option) },
                onNewestVisible = { recordID -> presenter.acknowledge(selected.row.key, recordID) },
                onCompletionVisible = { presenter.acknowledgeCompletion(selected.row.key) },
                onLoadNewer = { presenter.loadNewer(selected.row.key) },
                onReturnToLatest = { presenter.returnToLatest(selected.row.key) },
                onViewportAnchor = { presenter.viewportAnchor(selected.row.key, it) },
                onViewportCoverage = { first, last -> presenter.viewportCoverage(selected.row.key, first, last) },
                searchLanding = state.searchLanding,
                onSearchLanded = presenter::finishSearchLanding,
                promptIndex = state.promptIndexes[selected.row.key],
                promptScanning = state.promptScanningThread == selected.row.key,
                onScanPrompts = { presenter.scanUserPrompts(selected.row.key) },
                onOpenPrompt = presenter::openPrompt,
                opensAtLatest = state.latestOpening == selected.row.key,
                onOpenedAtLatest = { presenter.finishLatestOpening(selected.row.key) },
                onLoadMore = { presenter.loadMore(selected.row.key) },
                onFillHistory = { presenter.fillHistory(selected.row.key) },
                onRetainBridgedRows = { presenter.retainBridgedRows(selected.row.key) },
                onOpenTerminal = { onOpenTerminal(selected) },
                onFork = { launchKind = AgentLaunchKind.Fork },
                onStartSpeech = startSpeech,
                    speechAvailable = speech.isAvailable,
                onAttach = { if (presenter.beginAttachmentSelection(selected)) openAttachmentPicker() },
                onAttachPhoto = { if (presenter.beginAttachmentSelection(selected)) openPhotoPicker() },
                onQueue = { presenter.requestAction(selected, "queue", draft) },
                sending = draftKey in state.sendingThreads,
                promptActionPending = draftKey in state.actionThreads,
                uploading = draftKey in state.uploadingThreads,
                loadingTranscript = draftKey in state.loadingTranscriptThreads,
                capacityLimited = draftKey in state.ingestionCapacityThreads,
                readStatus = state.ingestionReadStatuses[draftKey],
                selectionActions = selectionActions,
                onBack = { compactDetail = false },
                modifier = Modifier.fillMaxSize(),
            )
        } else {
            AgentListPane(
                state = state,
                onSearch = presenter::search,
                onSelect = { key -> presenter.select(key); compactDetail = true },
                onOpenSearchResult = { result -> presenter.openSearchResult(result); compactDetail = true },
                onGroupingChange = presenter::setGrouping,
                onSpawn = { launchKind = AgentLaunchKind.Spawn },
                onPromptAnswer = presenter::requestPromptAnswer,
                onCandidatePromptAnswer = presenter::requestCandidatePromptAnswer,
                onOpenTerminal = onOpenTerminal,
                onOpenCandidateTerminal = onOpenCandidateTerminal,
                searchFocus = searchFocus,
                onTitleWidthChange = presenter::setTitleCharacterBudget,
                onCardVisibility = presenter::setCardVisible,
                listState = readers.threadList,
                searchListState = readers.searchList,
                modifier = Modifier.fillMaxSize(),
            )
        }
    }
    state.notice?.takeUnless { appLocked }?.let { notice ->
        AgentNoticeDialog(notice, presenter::clearNotice,
            onSendAnyway = if (state.sendAnywayNotice == notice) ({ presenter.sendAnyway(); Unit }) else null,
            captureProtectionEnabled = captureProtectionEnabled)
    }
    launchKind?.takeUnless { appLocked }?.let { kind ->
        AgentSpawnSheet(
            kind = kind,
            captureProtectionEnabled = captureProtectionEnabled,
            onDismiss = { launchKind = null },
            selected = state.detail ?: state.projectedDetails[state.selectedThreadKey],
            onLaunchRequested = onLaunchRequested,
        )
    }
    }
}

internal val LocalAgentCenterLocked = androidx.compose.runtime.compositionLocalOf { false }

/** The one-shot retry is offered only for a settled refusal before any input. */
@Composable
internal fun AgentNoticeDialog(
    notice: String,
    onDismiss: () -> Unit,
    onSendAnyway: (() -> Unit)? = null,
    captureProtectionEnabled: Boolean = false,
) {
    val notices = rememberAgentNoticeLocalizer()
    val sendAnyway = stringResource(R.string.agent_center_send_anyway)
    AlertDialog(
        properties = androidx.compose.ui.window.DialogProperties(securePolicy = if (captureProtectionEnabled)
            androidx.compose.ui.window.SecureFlagPolicy.SecureOn else androidx.compose.ui.window.SecureFlagPolicy.Inherit),
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.agent_center_title), style = TesseraType.sheet) },
        text = { Text(remember(notice, notices) { notices.localize(notice) }, style = TesseraType.body) },
        confirmButton = { TesseraButton(stringResource(R.string.agent_center_ok), onDismiss, compact = true) },
        dismissButton = onSendAnyway?.let { send -> { TesseraButton(sendAnyway, send, compact = true) } },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentListPane(
    state: AgentCenterUiState,
    onSearch: (String) -> Unit,
    onSelect: (String) -> Unit,
    onGroupingChange: (String) -> Unit,
    onSpawn: () -> Unit,
    modifier: Modifier,
    /** Opens a match's thread at the match; a plain selection by default. */
    onOpenSearchResult: (AgentSearchResultRow) -> Unit = { onSelect(it.threadKey) },
    searchFocus: FocusRequester = FocusRequester(),
    onPromptAnswer: (AgentThreadDetail, AgentPrompt, AgentPromptAnswerChoice) -> Unit = { _, _, _ -> },
    onCandidatePromptAnswer: (AgentTerminalCandidate, AgentPrompt, AgentPromptOption) -> Unit = { _, _, _ -> },
    onOpenTerminal: (AgentThreadDetail) -> Unit = {},
    onOpenCandidateTerminal: (AgentTerminalCandidate) -> Unit = {},
    /**
     * How many characters of an opening prompt this pane can show in a row
     * title. Shared Core owns the clipping so both platforms agree on it; this
     * screen only knows how wide it is.
     */
    onTitleWidthChange: (Int) -> Unit = {},
    onCardVisibility: (String, Boolean) -> Unit = { _, _ -> },
    listState: androidx.compose.foundation.lazy.LazyListState = rememberLazyListState(),
    searchListState: androidx.compose.foundation.lazy.LazyListState = rememberLazyListState(),
    expandedStrip: Boolean = false,
) {
    val tokens = LocalTesseraTokens.current
    // A list row's capability is not enough to launch: this sheet needs the
    // exact currently bound tmux target.  Do not open a misleading blank sheet.
    val selectedDetail = state.detail ?: state.projectedDetails[state.selectedThreadKey]
    val spawnAvailable = selectedDetail?.let { it.row.spawnAvailable && it.launchTargetOrNull() != null } == true
    val density = LocalDensity.current
    Column(
        modifier.background(tokens.bg).onSizeChanged { size ->
            // A row title is one line of `rowTitle` between the 16dp gutters.
            // Estimating from the average glyph advance is deliberate: the
            // exact answer needs a text measurer per row, and this only picks
            // how much of a prompt to keep, which the reader can always widen.
            val available = with(density) { size.width.toDp().value } - AGENT_ROW_HORIZONTAL_PADDING_DP
            if (available > 0f) onTitleWidthChange((available / AGENT_ROW_TITLE_GLYPH_DP).toInt())
        },
    ) {
        val title = stringResource(R.string.agent_center_title)
        val actions: @Composable RowScope.() -> Unit = {
            AgentGroupingButton(state.grouping, onGroupingChange)
            TesseraIconButton(TesseraIcons.Compose, stringResource(R.string.agent_center_spawn_agent), onSpawn, enabled = spawnAvailable,
                modifier = Modifier.testTag("agent-spawn"))
            AgentListMoreButton()
        }
        if (expandedStrip) {
            // Match the detail app bar's height and insets so both slots share a centerline.
            TopAppBar(
                title = { Text(title, style = agentExpandedTitleStyle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                modifier = Modifier.testTag("agent-list-top-bar"),
                actions = actions,
                windowInsets = WindowInsets(0, 0, 0, 0),
            )
        } else {
            TesseraPageHeader(title, trailing = actions)
        }
        TesseraSearchField(
            value = state.searchQuery,
            onValueChange = onSearch,
            placeholder = stringResource(R.string.agent_center_search_placeholder),
            clearContentDescription = stringResource(R.string.agent_center_search_clear),
            modifier = Modifier.padding(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 8.dp),
            inputModifier = Modifier.focusRequester(searchFocus),
            inputTestTag = "agent-search",
        )
        // On a compact device this remains visible after navigating back from
        // the detail route: answering does not require a second drill-in.
        if (state.searchQuery.isNotBlank() && !state.searching && state.unavailableSearchHostCount > 0) {
            Text(
                pluralStringResource(R.plurals.agent_center_search_hosts_unavailable, state.unavailableSearchHostCount,
                    state.unavailableSearchHostCount),
                Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                style = TesseraType.rowMicro,
                color = tokens.fgMuted,
            )
        }
        when {
            state.loading -> Text(stringResource(R.string.agent_center_loading), Modifier.padding(20.dp), style = TesseraType.body, color = tokens.fgMuted)
            state.unavailableReason != null -> {
                val notices = rememberAgentNoticeLocalizer()
                TesseraEmptyState(stringResource(R.string.agent_center_unavailable_title),
                    remember(state.unavailableReason, notices) { notices.localize(state.unavailableReason) },
                    modifier = Modifier.fillMaxSize(), icon = TesseraIcons.Sessions)
            }
            state.searchQuery.isNotBlank() && state.searchResults.isEmpty() && !state.searching -> TesseraEmptyState(stringResource(R.string.agent_center_no_matches_title),
                stringResource(R.string.agent_center_no_matches_body), modifier = Modifier.fillMaxSize(), icon = TesseraIcons.Sessions)
            state.searchQuery.isNotBlank() -> LazyColumn(Modifier.fillMaxSize().testTag("agent-search-results"), state = searchListState) {
                items(state.searchResults, key = { "${it.threadKey}:${it.recordID}" }) { result ->
                    Column(
                        Modifier.fillMaxWidth().clickable(role = Role.Button) { onOpenSearchResult(result) }
                            .padding(horizontal = 16.dp, vertical = 12.dp),
                    ) {
                        val thread = state.threads.firstOrNull { it.key == result.threadKey }
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                            thread?.let { AgentStatusDot(it) }
                            Text(thread?.title ?: stringResource(R.string.agent_center_search_result_untitled),
                                style = TesseraType.rowTitle, color = tokens.fg)
                        }
                        Text(result.excerpt, Modifier.padding(top = 4.dp), style = TesseraType.bodySmall, color = tokens.fgMuted, maxLines = 4, overflow = TextOverflow.Ellipsis)
                    }
                    TesseraHairline()
                }
                // Rows show as sources find them; the spinner stays below
                // them until the search ends.
                if (state.searching) item(key = "agent-search-progress") {
                    Box(Modifier.fillMaxWidth().padding(vertical = 12.dp), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(Modifier.size(20.dp).testTag("agent-search-progress"),
                            color = tokens.fgMuted, strokeWidth = 2.dp)
                    }
                }
            }
            state.threads.isEmpty() && state.candidates.isEmpty() -> TesseraEmptyState(stringResource(R.string.agent_center_empty_title),
                stringResource(R.string.agent_center_empty_body), modifier = Modifier.fillMaxSize(), icon = TesseraIcons.Sessions)
            else -> LazyColumn(Modifier.fillMaxSize().testTag("agent-thread-list").onKeyEvent { event ->
                if (event.type == KeyEventType.KeyDown && (event.key == Key.DirectionDown || event.key == Key.DirectionUp)) {
                    if (state.threads.isEmpty()) return@onKeyEvent false
                    val current = state.threads.indexOfFirst { it.key == state.selectedThreadKey }.coerceAtLeast(0)
                    val target = (current + if (event.key == Key.DirectionDown) 1 else -1).coerceIn(0, state.threads.lastIndex)
                    onSelect(state.threads[target].key); true
                } else false
            }, state = listState) {
                if (state.candidates.isNotEmpty()) {
                    item { Text(stringResource(R.string.agent_center_live_terminals), Modifier.fillMaxWidth().padding(start = 16.dp, top = 12.dp, bottom = 5.dp), style = TesseraType.rowMicro, color = tokens.fgDim) }
                    items(state.candidates, key = { it.key }) { candidate ->
                        AgentCandidateRow(candidate, onOpenCandidateTerminal, onCandidatePromptAnswer)
                        TesseraHairline()
                    }
                }
                itemsIndexed(state.threads, key = { _, row -> row.key }) { index, row ->
                    DisposableEffect(row.key) {
                        onCardVisibility(row.key, true)
                        onDispose { onCardVisibility(row.key, false) }
                    }
                    val group = row.groupLabel(state.grouping)
                    val previousGroup = if (index == 0) null else state.threads[index - 1].groupLabel(state.grouping)
                    if (previousGroup != group) {
                        Text(
                            group,
                            Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 16.dp, bottom = 6.dp)
                                .semantics { heading() },
                            style = TesseraType.section,
                            color = if (state.grouping == "attention" && row.attention == "needsYou") tokens.amber else tokens.fgMuted,
                        )
                    }
                    // Projection data is snapshot-derived and ephemeral. A
                    // waiting row says what it asks in its status line and
                    // answers from its long-press menu, so every row keeps one
                    // height; the thread and the notification answer too.
                    val projected = state.projectedDetails[row.key]
                    val waiting = projected?.takeIf { it.row.attention == "needsYou" }
                    val prompt = waiting?.prompt
                    AgentThreadRow(
                        row,
                        selected = row.key == state.selectedThreadKey,
                        onClick = { onSelect(row.key) },
                        prompt = prompt,
                        menu = projected?.let { detail -> { dismiss ->
                            if (prompt != null) AgentRowAnswerMenuItems(
                                prompt = prompt,
                                threadKey = row.key,
                                actionAvailable = detail.canAnswerPrompt(),
                                pending = row.key in state.actionThreads,
                                onAnswer = { answer -> dismiss(); onPromptAnswer(detail, prompt, answer) },
                                onOpenThread = { dismiss(); onSelect(row.key) },
                            )
                            DropdownMenuItem(
                                text = { Text(stringResource(if (prompt != null && !detail.canAnswerPrompt()) R.string.agent_center_open_terminal_to_answer
                                    else R.string.agent_center_open_terminal)) },
                                leadingIcon = { Icon(TesseraIcons.Terminal, contentDescription = null) },
                                onClick = { dismiss(); onOpenTerminal(detail) },
                                modifier = Modifier.testTag("agent-row-terminal-${row.key}"),
                            )
                        } },
                    )
                    TesseraHairline()
                }
            }
        }
    }
}

/** An unproven live terminal is deliberately terminal-only: no transcript or action authority is invented. */
@Composable
private fun AgentCandidateRow(
    candidate: AgentTerminalCandidate,
    onOpenTerminal: (AgentTerminalCandidate) -> Unit,
    onPromptAnswer: (AgentTerminalCandidate, AgentPrompt, AgentPromptOption) -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            AgentThreadStatusDot(agentDotColor(candidate.status, "none"), candidate.status)
            Text(candidate.title, Modifier.padding(start = 10.dp).weight(1f), style = TesseraType.rowTitle, color = tokens.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            TesseraButton(stringResource(R.string.agent_center_open_terminal), { onOpenTerminal(candidate) }, compact = true)
        }
        Text(listOf(candidate.provider, candidate.host, candidate.location).filter(String::isNotBlank).joinToString(" · "), Modifier.padding(start = 17.dp, top = 4.dp), style = TesseraType.rowMeta, color = tokens.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(stringResource(R.string.agent_center_candidate_identity_unavailable), Modifier.padding(start = 17.dp, top = 3.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
        candidate.prompt?.let { prompt ->
            Text(agentPromptHeadline(prompt, agentNoticeProviderName(candidate.providerID, candidate.provider)),
                Modifier.padding(start = 17.dp, top = 8.dp), style = TesseraType.bodySmall, color = tokens.fg)
            if (candidate.canAnswerPrompt()) {
                prompt.options.forEach { option ->
                    TesseraButton(
                        option.label,
                        { onPromptAnswer(candidate, prompt, option) },
                        style = if (option.isDefault) TesseraButtonStyle.Primary else TesseraButtonStyle.Default,
                        compact = true,
                        modifier = Modifier.padding(start = 17.dp, top = 5.dp),
                    )
                }
            } else {
                TesseraButton(stringResource(R.string.agent_center_open_terminal_to_answer), { onOpenTerminal(candidate) }, compact = true, modifier = Modifier.padding(start = 17.dp, top = 5.dp))
            }
        }
        if (candidate.liveTail.isNotBlank()) Text(candidate.liveTail, Modifier.padding(start = 17.dp, top = 5.dp), style = TesseraType.bodySmall, color = tokens.fgMuted, maxLines = 3, overflow = TextOverflow.Ellipsis)
    }
}

/** Same capability rule as iOS: fallback text alone never authorizes an answer. */
internal fun AgentTerminalCandidate.canAnswerPrompt(): Boolean =
    prompt != null && (binding?.number("capabilities")?.toIntOrNull()?.and(8) == 8) &&
        (binding.number("agentPID")?.toIntOrNull() ?: -1) > 1

/**
 * A standard Material thread row: title and time, the agent's identity, and
 * one status line, so every row has one height. A waiting row's status line
 * says what it asks; [menu] (a long press) holds its answers and terminal.
 */
@Composable
internal fun AgentThreadRow(
    row: AgentThreadRow,
    selected: Boolean,
    onClick: () -> Unit,
    /** The question a waiting row asks; it becomes the row's status line. */
    prompt: AgentPrompt? = null,
    /** Long-press menu items; null keeps the row a plain button. */
    menu: (@Composable (dismiss: () -> Unit) -> Unit)? = null,
    dotReducedMotion: Boolean = rememberAgentDotReducedMotion(),
) {
    val tokens = LocalTesseraTokens.current
    val words = rememberAgentRowWords()
    val status = agentRowStatusLine(row, prompt)
    // The status words are already in the description; a question or preview is not.
    val description = listOfNotNull(row.accessibilityDescription(words),
        status.takeIf { (prompt != null || !row.preview.isNullOrBlank()) && it.isNotBlank() }).joinToString(", ")
    val locked = LocalAgentCenterLocked.current
    var menuOpen by remember(row.key, locked) { mutableStateOf(false) }
    val actionsLabel = stringResource(R.string.agent_center_row_actions)
    Box {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 72.dp).testTag("agent-thread-${row.key}").semantics {
                contentDescription = description
            }.combinedClickable(
                role = Role.Button,
                onClick = onClick,
                onLongClickLabel = if (menu != null) actionsLabel else null,
                onLongClick = if (!locked && menu != null) ({ menuOpen = true }) else null,
            ).background(if (selected) tokens.inputBgSoft else tokens.bg)
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            AgentStatusDot(row, reducedMotion = dotReducedMotion)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(row.title, Modifier.weight(1f), style = TesseraType.rowTitle, color = tokens.fg,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    row.lastActivityMillis?.let { lastActivity ->
                        Text(
                            agentRelativeTime(lastActivity, words = words),
                            Modifier.padding(start = 8.dp).testTag("agent-thread-last-activity"),
                            style = TesseraType.rowMicro,
                            color = tokens.fgMuted,
                            maxLines = 1,
                        )
                    }
                }
                Text(row.listMetadata(words), style = TesseraType.rowMeta, color = tokens.fgMuted,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(status, Modifier.testTag("agent-thread-status-${row.key}"), style = TesseraType.rowMeta,
                    color = if (row.attention == "needsYou") tokens.amber else tokens.fgMuted,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        if (!locked && menu != null) DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false },
            modifier = Modifier.testTag("agent-row-menu-${row.key}")) {
            menu { menuOpen = false }
        }
    }
}

/**
 * The row's one status line, as iOS words it: what a waiting thread asks,
 * else its newest preview or status, with any queued messages.
 */
@Composable
internal fun agentRowStatusLine(row: AgentThreadRow, prompt: AgentPrompt?): String {
    if (prompt != null) {
        if (AgentActivitySummary.isPermission(prompt)) {
            return AgentActivitySummary.permissionCommand(prompt)
                ?.let { stringResource(R.string.agent_center_row_waiting_permission_command, it) }
                ?: stringResource(R.string.agent_center_row_waiting_permission)
        }
        return prompt.question ?: prompt.title
    }
    // The status words are written to follow a provider name; a line starts with a capital.
    val locale = LocalConfiguration.current.locales[0]
    val statusWord = resolveAgentThreadTitleStatus(null, false, row.status, row.attention)?.text()
        ?.replaceFirstChar { if (it.isLowerCase()) it.titlecase(locale) else it.toString() }
    val queued = row.queuedCount?.takeIf { it != "0" }?.let { stringResource(R.string.agent_center_queued, it) }
    val preview = row.preview?.takeIf(String::isNotBlank)?.let {
        if (AgentReviewPointer.kind(it) != null) stringResource(R.string.agent_center_review_comments)
        else it.lineSequence().firstOrNull()
    }
    return listOfNotNull(preview ?: statusWord, queued).joinToString(" · ")
}

/**
 * A waiting row's answers in its long-press menu: the first few one-tap
 * answers (Deny, Always allow, Allow for a permission), Answer for a
 * question that opens its own form, and More for the rest, which opens the
 * thread. The same capability guards as the thread's card apply.
 */
@Composable
private fun AgentRowAnswerMenuItems(
    prompt: AgentPrompt,
    threadKey: String,
    actionAvailable: Boolean,
    pending: Boolean,
    onAnswer: (AgentPromptAnswerChoice) -> Unit,
    onOpenThread: () -> Unit,
) {
    if (!actionAvailable) return
    val untyped = AgentActivitySummary.orderedOptions(prompt).filterNot { it.acceptsText }
    untyped.take(AGENT_ROW_ONE_TAP_ANSWERS).forEach { option ->
        DropdownMenuItem(
            text = { Text(agentAnswerLabel(prompt, option)) },
            onClick = { onAnswer(AgentPromptAnswerChoice.Option(option.id)) },
            enabled = !pending,
            modifier = Modifier.testTag("agent-row-answer-$threadKey-${option.id}"),
        )
    }
    prompt.controls.firstOrNull { it.kind == "open" }?.let { control ->
        DropdownMenuItem(
            text = { Text(stringResource(R.string.agent_center_prompt_answer)) },
            onClick = { onAnswer(AgentPromptAnswerChoice.Control(control.kind)) },
            enabled = !pending,
            modifier = Modifier.testTag("agent-row-answer-control-$threadKey"),
        )
    }
    if (untyped.size > AGENT_ROW_ONE_TAP_ANSWERS || prompt.options.any { it.acceptsText }) {
        DropdownMenuItem(
            text = { Text(stringResource(R.string.agent_center_more)) },
            onClick = onOpenThread,
            modifier = Modifier.testTag("agent-row-answer-more-$threadKey"),
        )
    }
    HorizontalDivider()
}

/** As iOS's answer deck: answers beyond these open the thread. */
private const val AGENT_ROW_ONE_TAP_ANSWERS = 3

/**
 * A prompt card's heading. A permission asks in the platform's words, naming
 * the agent and what it would do ("Allow Claude to run this command?"), as on
 * iOS; one that names no action keeps the agent's own question, or asks to
 * continue. Other prompts keep their title.
 */
@Composable
private fun agentPromptHeadline(prompt: AgentPrompt, agentName: String?): String {
    if (!AgentActivitySummary.isPermission(prompt)) return prompt.title
    val agent = agentName ?: stringResource(R.string.agent_center_permission_agent)
    return when (AgentActivitySummary.permissionAction(prompt)) {
        AgentActivitySummary.PermissionAction.Command -> stringResource(R.string.agent_center_permission_title_command, agent)
        AgentActivitySummary.PermissionAction.Edit -> stringResource(R.string.agent_center_permission_title_edit, agent)
        AgentActivitySummary.PermissionAction.Create -> stringResource(R.string.agent_center_permission_title_create, agent)
        AgentActivitySummary.PermissionAction.Fetch -> stringResource(R.string.agent_center_permission_title_fetch, agent)
        AgentActivitySummary.PermissionAction.Read -> stringResource(R.string.agent_center_permission_title_read, agent)
        AgentActivitySummary.PermissionAction.Tool -> stringResource(R.string.agent_center_permission_title_tool, agent)
        null -> AgentActivitySummary.permissionQuestion(prompt)
            ?: stringResource(R.string.agent_center_permission_title_continue, agent)
    }
}

/** A permission's answers in the platform's words; other prompts keep the agent's labels. */
@Composable
private fun agentAnswerLabel(prompt: AgentPrompt, option: AgentPromptOption): String {
    if (!AgentActivitySummary.isPermission(prompt)) return option.label
    return when (AgentActivitySummary.permissionRole(option)) {
        AgentActivitySummary.PermissionRole.Allow -> stringResource(R.string.agent_center_permission_allow)
        AgentActivitySummary.PermissionRole.AlwaysAllow -> stringResource(R.string.agent_center_permission_always_allow)
        AgentActivitySummary.PermissionRole.Deny -> stringResource(R.string.agent_center_permission_deny)
        AgentActivitySummary.PermissionRole.Other -> option.label
    }
}

/** The list's grouping, as a menu in the app bar rather than a segmented strip. */
@Composable
private fun AgentGroupingButton(grouping: String, onGroupingChange: (String) -> Unit) {
    val locked = LocalAgentCenterLocked.current
    var open by remember(locked) { mutableStateOf(false) }
    Box {
        TesseraIconButton(TesseraIcons.Filter, stringResource(R.string.agent_center_group_threads), { if (!locked) open = true },
            modifier = Modifier.testTag("agent-grouping"))
        if (!locked) DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            AGENT_GROUPINGS.forEach { (value, label) ->
                DropdownMenuItem(
                    text = { Text(stringResource(label)) },
                    onClick = { open = false; onGroupingChange(value) },
                    trailingIcon = { if (value == grouping) Icon(TesseraIcons.Check, contentDescription = null) },
                    modifier = Modifier.testTag("agent-grouping-$value").semantics { selected = value == grouping },
                )
            }
        }
    }
}

/** The shared runtime's grouping values, with their segment labels. */
private val AGENT_GROUPINGS = listOf(
    "attention" to R.string.agent_center_grouping_attention,
    "host" to R.string.agent_center_grouping_host,
)

/** Headers merely expose the contiguous shared-runtime order; Android never re-sorts rows. */
@Composable
private fun AgentThreadRow.groupLabel(grouping: String): String = when (grouping) {
    "host" -> host.ifBlank { stringResource(R.string.agent_center_unlabeled_host) }
    else -> stringResource(when {
        attention == "needsYou" -> R.string.agent_center_needs_you
        status == "working" -> R.string.agent_center_working
        attention == "unreadCompletion" -> R.string.agent_center_finished
        else -> R.string.agent_center_recent
    })
}

/** Shared by phone/tablet rows and the detail metadata header. */
@Composable
private fun AgentThreadRow.tokenMeterText(): String? = compactContextTokens()?.let {
    stringResource(R.string.agent_context_tokens, it)
}

/** [agentPermissionModeDisplay]'s words in the reader's language. */
@Composable
private fun permissionModeLabel(mode: String): String = when (mode) {
    "default" -> stringResource(R.string.agent_center_permission_default)
    "auto" -> stringResource(R.string.agent_center_permission_auto)
    "plan" -> stringResource(R.string.agent_center_permission_plan)
    "read only" -> stringResource(R.string.agent_center_permission_read_only)
    else -> mode
}

private fun String.trimTrailingZero(): String = removeSuffix(".0")

/** Derived context is fractional; show whole percent like iOS. */
internal fun String.wholePercent(): String = toDoubleOrNull()?.toInt()?.toString() ?: trimTrailingZero()

/** Same display semantics as iOS `Text(date, style: .relative)`, in compact terminal copy. */
internal fun agentRelativeTime(timestampMillis: Long, nowMillis: Long = System.currentTimeMillis(), words: AgentRowWords): String {
    val delta = timestampMillis - nowMillis
    val future = delta > 0
    val seconds = (kotlin.math.abs(delta) / 1_000).coerceAtLeast(0)
    val (value, ago, ahead) = when {
        seconds < 60 -> Triple(0L, words.minutesAgo, words.inMinutes)
        seconds < 3_600 -> Triple(seconds / 60, words.minutesAgo, words.inMinutes)
        seconds < 86_400 -> Triple(seconds / 3_600, words.hoursAgo, words.inHours)
        else -> Triple(seconds / 86_400, words.daysAgo, words.inDays)
    }
    return if (value == 0L) words.now else if (future) ahead.invoke(value) else ago.invoke(value)
}

/** iOS renders activity `displayTime` in a locale-independent 24-hour HH:mm form. */
internal fun agentDisplayTime(timestampMillis: Long, timeZone: TimeZone = TimeZone.getDefault()): String =
    SimpleDateFormat("HH:mm", Locale.ROOT).apply { this.timeZone = timeZone }.format(Date(timestampMillis))

/**
 * The read status shown above a transcript. A working agent appends
 * constantly and the host re-validates a grown file before serving it, so
 * most refreshes briefly report progress: over a transcript already on
 * screen that row pushed the conversation down and back on nearly every
 * refresh. Progress shows only while there is nothing else to show; a
 * failure shows with Retry, except before a live agent creates its first transcript.
 */
internal fun agentVisibleReadStatus(status: SharedAgentReadStatus?, transcriptShown: Boolean,
    hasLiveBinding: Boolean = false, hasTranscriptMessages: Boolean = transcriptShown): SharedAgentReadStatus? =
    status?.takeUnless { (it.isProgress && transcriptShown) ||
        (it.code == "sourceMissing" && hasLiveBinding && !hasTranscriptMessages) }

@Composable
internal fun AgentDetailPane(
    detail: AgentThreadDetail?,
    draft: String,
    onDraftChange: (String) -> Unit,
    onSend: () -> Unit,
    onInterrupt: () -> Unit,
    onPromptAnswer: (AgentPrompt, AgentPromptAnswerChoice) -> Unit,
    onNewestVisible: (String) -> Unit,
    onLoadMore: () -> Unit,
    onOpenTerminal: () -> Unit,
    onFork: () -> Unit,
    onStartSpeech: () -> Unit,
    modifier: Modifier,
    speechAvailable: Boolean = true,
    onBack: (() -> Unit)? = null,
    onAttach: () -> Unit = {},
    onAttachPhoto: () -> Unit = onAttach,
    onQueue: () -> Unit = {},
    sending: Boolean = false,
    promptActionPending: Boolean = false,
    uploading: Boolean = false,
    loadingTranscript: Boolean = false,
    capacityLimited: Boolean = false,
    readStatus: SharedAgentReadStatus? = null,
    onLoadNewer: () -> Unit = {},
    onReturnToLatest: () -> Unit = {},
    /** History for a transcript shorter than the list; see `fillHistory`. */
    onFillHistory: () -> Unit = {},
    /** The newer page that retains a bridged window's rows; see `retainBridgedRows`. */
    onRetainBridgedRows: () -> Unit = {},
    onViewportAnchor: (String?) -> Unit = {},
    onViewportCoverage: (String, String) -> Unit = { _, _ -> },
    /** A search result to open at; [onSearchLanded] once its row is reached. */
    searchLanding: AgentSearchLanding? = null,
    onSearchLanded: (AgentSearchLanding) -> Unit = {},
    /** Opens at the newest page whatever place the reader kept; [onOpenedAtLatest] once it does. */
    opensAtLatest: Boolean = false,
    onOpenedAtLatest: () -> Unit = {},
    onCompletionVisible: () -> Unit = {},
    /** Transcript selection items; null keeps every text menu plain. */
    selectionActions: AgentTranscriptSelectionActions? = null,
    /** Typed prompt answers; AgentCenterScreen shares one with the list. */
    promptDrafts: AgentPromptDrafts = remember { AgentPromptDrafts() },
    readers: AgentReaderPresentation? = null,
    programStatusForThread: @Composable (AgentThreadDetail) -> SharedProgramStatusEntry? = { null },
    /** The Agent Host's prompt scan of this thread, for the prompt bar; null lists loaded history. */
    promptIndex: AgentUserPromptIndex? = null,
    promptScanning: Boolean = false,
    onScanPrompts: () -> Unit = {},
    /** Opens the transcript at a prompt, as a search match opens. */
    onOpenPrompt: (AgentSearchResultRow, String) -> Unit = { _, _ -> },
    expandedStrip: Boolean = false,
) {
    val tokens = LocalTesseraTokens.current
    if (detail == null) {
        TesseraEmptyState(stringResource(R.string.agent_center_select_title), stringResource(R.string.agent_center_select_body),
            modifier = modifier.background(tokens.bg), icon = TesseraIcons.Sessions)
        return
    }
    val currentDetail by rememberUpdatedState(detail)
    val artifactOpener = LocalArtifactOpener.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    val selectionScope = remember(selectionActions, artifactOpener, keyboardController, focusManager) {
        selectionActions?.let { actions ->
            AgentTranscriptSelectionScope(actions, { currentDetail }, artifactOpener) {
                keyboardController?.hide()
                focusManager.clearFocus(force = true)
            }
        }
    }
    val reader = remember(readers, detail.row.key) {
        readers?.thread(detail.row.key, detail.window?.atLiveHead != false || opensAtLatest)
            ?: AgentThreadReader(detail.window?.atLiveHead != false || opensAtLatest)
    }
    // The prompt bar: where the reader is, and the step a tap leaves held.
    val promptReading = remember(detail.row.key) { AgentPromptBarReading() }
    var promptTop by remember(detail.row.key) { mutableStateOf<String?>(null) }
    val hasNewerPrompts = detail.window?.hasNewer == true
    val promptList = remember(detail.prompts, promptIndex, detail.hasMore, hasNewerPrompts) {
        agentPromptList(detail.prompts, promptIndex, detail.hasMore, hasNewerPrompts)
    }
    val loadedPromptBlocks = remember(detail.live) {
        lazy {
            detail.live.filter { it.role == "user" && (it.kind == "text" || it.kind == "queuedMessage") }
                .groupBy { it.recordID }
        }
    }
    val incompleteLoaded = remember(detail.prompts) { lazy {
        detail.prompts.filter { it.textIsIncomplete }.mapTo(HashSet()) { it.recordID }
    } }
    val promptsOpened = detail.window != null || detail.hasTranscriptMessages
    LaunchedEffect(detail.row.key, promptsOpened) { if (promptsOpened) onScanPrompts() }
    Column(modifier.testTag("agent-thread-detail").background(tokens.bg).imePadding()) {
        AgentDetailTitleHeader(detail, onBack, onInterrupt, onOpenTerminal, onFork, programStatusForThread, expandedStrip)
        if (promptList.entries.size >= 2) {
            val recordOrder = remember(detail.live) { detail.live.mapNotNull { it.recordID }.distinct() }
            // Each loaded record's preceding prompt, computed once per list
            // or window change rather than on every scroll frame. A
            // file-backed record ID ends in its own transcript order.
            val readingPositions = remember(promptList, recordOrder) {
                val first = recordOrder.firstOrNull()
                agentPromptReadingPositions(promptList, recordOrder,
                    first?.let { agentPromptTranscriptOrder(it, it.substringAfterLast(':').toULongOrNull()) })
            }
            val shown = agentPromptBarShown(promptList, promptReading.held,
                reader.followingLatest && detail.window?.atLiveHead != false, promptTop, readingPositions)
            AgentPromptBar(detail.row.key, promptList, shown,
                scanning = promptScanning,
                fullText = { entry -> agentPromptFullText(entry, loadedPromptBlocks.value[entry.recordID].orEmpty(),
                    loadedIncomplete = entry.recordID in incompleteLoaded.value) },
                onOpen = { result, after ->
                    promptReading.held = promptList.entries[shown].recordID
                    onOpenPrompt(result, after)
                },
                onListOpened = onScanPrompts)
        }
        // Weighted children measure after the composer: a tall prompt card
        // takes its space from the transcript, never from the composer.
        Column(Modifier.weight(1f).fillMaxWidth()) {
        detail.prompt?.let { prompt ->
            AgentUrgentPrompt(
                prompt = prompt,
                agentName = agentNoticeProviderName(detail.row.providerID, detail.row.provider),
                threadKey = detail.row.key,
                drafts = promptDrafts,
                actionAvailable = detail.canAnswerPrompt(),
                pending = promptActionPending,
                onAnswer = { answer -> onPromptAnswer(prompt, answer) },
                onOpenTerminal = onOpenTerminal,
            )
        }
        val blocks = detail.live
        val blockListState = reader.list
        // A record may carry several blocks, so its record ID alone is not a
        // LazyColumn key. The per-record ordinal stays stable when older data
        // is prepended, which is the important scroll-preservation case.
        val transcriptItems = remember(blocks, detail.toolRuns) { agentTranscriptItems(blocks, detail.toolRuns) }
        val messageCopyTexts = remember(blocks) { agentMessageCopyTexts(blocks) }
        rememberAgentToolEntries(reader)
        var expandedToolEntries by reader::expandedToolEntries
        // Expanded entries are independent lazy rows. Their record/block keys
        // survive an older-page merge; the run header keeps its row key too.
        val rowKeys = reader.rowKeys
        val anchoredItems = remember(detail.row.key, transcriptItems) { rowKeys.apply(transcriptItems) }
        val displayItems = remember(anchoredItems, expandedToolEntries) {
            agentTranscriptDisplayItems(anchoredItems, expandedToolEntries)
        }
        // A send the transcript already shows is that transcript row; its
        // local bubble would repeat it under the newest reply.
        val outgoingMessages = remember(detail.outgoingMessages) { detail.outgoingMessages.filter { it.status != "observed" } }
        val pagesForward = detail.window == null && detail.row.providerID in setOf("pi", "opencode")
        // A tall expanded run can be partly visible with its newest output still
        // offscreen. Only the separate tail sentinel can acknowledge that output.
        val newestBlockKey = blocks.lastOrNull()?.recordID?.let { "agent-tail:$it" }
        val newestListIndex = displayItems.size
        val outgoingTail = outgoingMessages.lastOrNull()?.id
        // The outgoing layout captures its fraction during disposal, after this composition.
        var restoredPlace by remember(reader) { mutableStateOf(false) }
        val currentDisplayItems by key(reader) { rememberUpdatedState(displayItems) }
        val landing = searchLanding?.takeIf { it.threadKey == detail.row.key }
        val currentLanding by key(reader) { rememberUpdatedState(landing) }
        fun captureReadingPlace(): Boolean {
            val index = blockListState.firstVisibleItemIndex
            val row = blockListState.layoutInfo.visibleItemsInfo.firstOrNull { it.index == index } ?: return false
            reader.capture(row.key, blockListState.firstVisibleItemScrollOffset, row.size)
            return currentDisplayItems.getOrNull(index)?.key == row.key
        }
        var restoreInterrupted by remember(reader) { mutableStateOf(false) }
        LaunchedEffect(reader, reader.followingLatest, restoreInterrupted) {
            try {
                if (!restoredPlace && !reader.followingLatest && !restoreInterrupted && currentLanding == null) {
                    restoreAgentReader(reader,
                        findIndex = { key -> snapshotFlow { currentDisplayItems.indexOfFirst { it.key == key } }.filter { it >= 0 }.first() },
                        scroll = { index, offset -> blockListState.scrollToItem(index, offset) },
                        measuredSize = { key -> snapshotFlow { blockListState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }?.size }
                            .filter { it != null }.first()!! },
                        interrupted = { restoreInterrupted || currentLanding != null },
                    )
                }
            } finally { restoredPlace = true }
        }
        LaunchedEffect(reader) {
            snapshotFlow {
                if (blockListState.isScrollInProgress || !restoredPlace || currentLanding != null || reader.followingLatest) null
                else {
                    val index = blockListState.firstVisibleItemIndex
                    blockListState.layoutInfo.visibleItemsInfo.firstOrNull { it.index == index }?.let {
                        Triple(it.key, blockListState.firstVisibleItemScrollOffset, it.size)
                    }
                }
            }.filterNotNull().collect { (key, offset, size) -> reader.capture(key, offset, size) }
        }

        var observedOutgoingTail by reader::observedOutgoingTail
        // Follow is a reader choice, not the visibility of yesterday's tail.
        var followingLatest by reader::followingLatest
        var positioned by remember(detail.row.key) { mutableStateOf(false) }
        var nearHistoryEdge by remember(detail.row.key) { mutableStateOf(false) }
        var requestedCursor by remember(detail.row.key) { mutableStateOf<String?>(null) }
        var nextPageAttempt by remember(detail.row.key) { mutableLongStateOf(0L) }
        var pageRetryDelay by remember(detail.row.key) { mutableLongStateOf(1_000L) }
        var historyDemand by remember(detail.row.key) { mutableStateOf("") }
        var automaticPages by remember(detail.row.key) { mutableIntStateOf(0) }
        var historyDemandGeneration by remember(detail.row.key) { mutableIntStateOf(0) }
        // A notification opens the newest reply rather than the place the
        // reader kept, as Return to latest does.
        LaunchedEffect(detail.row.key, opensAtLatest) {
            if (!opensAtLatest) return@LaunchedEffect
            followingLatest = true
            historyDemand = ""; automaticPages = 0; historyDemandGeneration++
            onOpenedAtLatest()
        }
        // Pages asked for to fill a short transcript since it last filled.
        var fillPages by remember(detail.row.key) { mutableIntStateOf(0) }
        val currentViewportAnchor by key(reader) { rememberUpdatedState(onViewportAnchor) }
        val currentViewportCoverage by rememberUpdatedState(onViewportCoverage)
        // The record at the top of the screen, for the prompt bar.
        LaunchedEffect(detail.row.key, blockListState) {
            snapshotFlow {
                val items = currentDisplayItems
                val first = blockListState.firstVisibleItemIndex
                (first until minOf(items.size, first + 16)).firstNotNullOfOrNull { index ->
                    when (val item = items[index]) {
                        is AgentTranscriptItem.Block -> item.block.recordID
                        is AgentTranscriptItem.ToolRun -> (item.entries.firstOrNull { it.key == item.key } ?: item.entries.firstOrNull())?.block?.recordID
                    }
                }
            }.collect { promptTop = it }
        }
        val chatScrollConnection = remember(detail.row.key, blockListState) {
            object : NestedScrollConnection {
                override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                    // Programmatic correction, layout, and key anchoring do not
                    // count as a user's request for history or loss of follow.
                    if (source == NestedScrollSource.UserInput && available.y != 0f) {
                        restoreInterrupted = true
                        // Scrolling by hand re-aims the prompt bar at the reader's place.
                        promptReading.release()
                        val direction = if (available.y > 0f) "before" else "after"
                        if (direction == "before") followingLatest = false
                        if (direction != historyDemand || automaticPages >= 4) {
                            automaticPages = 0; historyDemandGeneration++
                        }
                        historyDemand = direction
                    }
                    return Offset.Zero
                }
            }
        }
        // The runtime preserves explicit reading anchors when a rolling head
        // drops older records. Live-follow is the opposite intent: release the
        // anchor even before layout moves (for example Return to latest).
        // A run that grew at its start keeps pinning the entry its row key
        // names, as iOS keeps the pin while the row ID is unchanged. A reader
        // always names a row (the first visible one with a record): Core
        // reads no anchor as following, which never trades the live head
        // for older history.
        fun visibleViewportAnchor(): String? {
            if (followingLatest) return null
            val items = currentDisplayItems
            for (index in blockListState.firstVisibleItemIndex until items.size) {
                val recordID = when (val item = items[index]) {
                    is AgentTranscriptItem.Block -> item.block.recordID
                    is AgentTranscriptItem.ToolRun -> (item.entries.firstOrNull { it.key == item.key } ?: item.entries.firstOrNull())?.block?.recordID
                }
                if (recordID != null) return recordID
            }
            return null
        }
        DisposableEffect(reader) {
            onDispose {
                if (currentLanding == null && captureReadingPlace() && restoredPlace && !reader.followingLatest) {
                    visibleViewportAnchor()?.let(currentViewportAnchor)
                }
                rowKeys.releaseRunPayloads()
            }
        }
        LaunchedEffect(detail.row.key, blockListState) {
            snapshotFlow {
                val items = currentDisplayItems
                val visible = blockListState.layoutInfo.visibleItemsInfo.mapNotNull { items.getOrNull(it.index) }
                fun edge(item: AgentTranscriptItem?, last: Boolean): String? = when (item) {
                    is AgentTranscriptItem.Block -> item.block.recordID
                    is AgentTranscriptItem.ToolRun -> (if (last) item.entries.lastOrNull() else item.entries.firstOrNull())?.block?.recordID
                    null -> null
                }
                edge(visible.firstOrNull(), false) to edge(visible.lastOrNull(), true)
            }.collect { (first, last) -> if (first != null && last != null) currentViewportCoverage(first, last) }
        }
        LaunchedEffect(detail.row.key, blockListState) {
            // A reading position is sent once its first visible row settles,
            // not for every row a fling passes. The index stays in the key:
            // rows changing above the reader (a re-bootstrap, which clears
            // Core's anchor) resend it. Releasing follow is immediate, and
            // paging below sends the current anchor before it asks.
            snapshotFlow {
                if (restoredPlace && currentLanding == null) visibleViewportAnchor()?.let { blockListState.firstVisibleItemIndex to it } else null
            }.filter { restoredPlace && currentLanding == null }
                .collectLatest { reading ->
                    if (reading != null) kotlinx.coroutines.delay(VIEWPORT_ANCHOR_SETTLE_MILLIS)
                    currentViewportAnchor(reading?.second)
                }
        }
        // A search result opens at its match once the transcript holds it
        // and no read can move the window off it: its row starts the
        // viewport, marked for a moment, and the reader keeps it while the
        // head rolls.
        var searchHighlightKey by remember(detail.row.key) { mutableStateOf<String?>(null) }
        LaunchedEffect(landing, displayItems, loadingTranscript) {
            if (landing == null || loadingTranscript) return@LaunchedEffect
            val savedKey = reader.visibleKey.takeUnless { landing.marked }
            val index = agentLandingIndex(displayItems, landing.recordID, savedKey)
            if (index < 0) return@LaunchedEffect
            followingLatest = false
            historyDemand = ""; automaticPages = 0
            if (savedKey != null && displayItems[index].key == savedKey) {
                val visible = blockListState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == savedKey }
                if (visible != null) {
                    val offset = agentRestoredRowOffset(reader.visibleFraction, visible.size)
                    if (blockListState.firstVisibleItemIndex != index || blockListState.firstVisibleItemScrollOffset != offset) {
                        blockListState.requestScrollToItem(index, offset)
                    }
                } else {
                    restoreAgentReader(reader, findIndex = { index },
                        scroll = { row, offset -> blockListState.scrollToItem(row, offset) },
                        measuredSize = { key -> snapshotFlow { blockListState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }?.size }
                            .filterNotNull().first() })
                }
            } else blockListState.requestScrollToItem(index)
            if (landing.marked) searchHighlightKey = displayItems[index].key
            landing.promptAfterLanding?.let { promptReading.held = it }
            currentViewportAnchor(landing.recordID)
            onSearchLanded(landing)
        }
        LaunchedEffect(searchHighlightKey) {
            if (searchHighlightKey == null) return@LaunchedEffect
            kotlinx.coroutines.delay(SEARCH_HIGHLIGHT_MILLIS)
            searchHighlightKey = null
        }
        val currentLoadMore by rememberUpdatedState(onLoadMore)
        val currentFillHistory by rememberUpdatedState(onFillHistory)
        LaunchedEffect(detail.row.key, detail.cursor, detail.hasMore, loadingTranscript, positioned, historyDemand,
            historyDemandGeneration, detail.window?.olderPageFits) {
            if (!positioned) return@LaunchedEffect
            snapshotFlow {
                val layout = blockListState.layoutInfo
                // Estimate one viewport of lookahead from measured visible
                // rows, including tall expanded tool results.
                val visible = layout.visibleItemsInfo
                val averageHeight = visible.map { it.size }.average().takeUnless { it.isNaN() } ?: 1.0
                val lookahead = ((layout.viewportEndOffset - layout.viewportStartOffset) / averageHeight).toInt().coerceAtLeast(2)
                val nearEdge = blocks.isEmpty() || (visible.isNotEmpty() && if (pagesForward) {
                    visible.last().index >= layout.totalItemsCount - lookahead - 1
                } else blockListState.firstVisibleItemIndex <= lookahead)
                // A transcript shorter than the viewport cannot be scrolled,
                // so no gesture will ever ask for its history. Fill it while
                // Core has room for an older page beside the live head.
                nearEdge to (visible.isNotEmpty() && !blockListState.canScrollBackward && !blockListState.canScrollForward)
            }.collectLatest { (nearEdge, underfilled) ->
                nearHistoryEdge = nearEdge
                if (!nearEdge) {
                    requestedCursor = null
                    pageRetryDelay = 1_000L
                    nextPageAttempt = 0L
                }
                if (!underfilled) fillPages = 0
                val cursor = detail.cursor
                val demanded = detail.window == null || (historyDemand == "before" && automaticPages < 4)
                // A fill stops where a page would trim the live head, and
                // at a page limit: rows that collapse into one tool run
                // could otherwise read every page.
                val fill = underfilled && fillPages < AGENT_FILL_PAGE_LIMIT && detail.window?.olderPageFits == true
                if (nearEdge && detail.hasMore && !loadingTranscript && cursor != null && (demanded || fill)) {
                    // An unchanged cursor can mean a transient read failure or
                    // an in-flight refresh. Retry without a button or a tight loop.
                    if (cursor == requestedCursor) {
                        kotlinx.coroutines.delay((nextPageAttempt - android.os.SystemClock.uptimeMillis()).coerceAtLeast(0))
                        pageRetryDelay = (pageRetryDelay * 2).coerceAtMost(30_000L)
                    } else pageRetryDelay = 1_000L
                    requestedCursor = cursor
                    nextPageAttempt = android.os.SystemClock.uptimeMillis() + pageRetryDelay
                    // A fill never spends the pages a history gesture is allowed.
                    if (demanded) {
                        automaticPages++
                        currentViewportAnchor(visibleViewportAnchor())
                        currentLoadMore()
                    } else {
                        fillPages++
                        currentFillHistory()
                    }
                }
            }
        }
        val currentLoadNewer by rememberUpdatedState(onLoadNewer)
        LaunchedEffect(detail.row.key, detail.window?.version, loadingTranscript, positioned, historyDemand, historyDemandGeneration) {
            if (!positioned || loadingTranscript || detail.window?.hasNewer != true || historyDemand != "after" || automaticPages >= 4) return@LaunchedEffect
            snapshotFlow { blockListState.layoutInfo.let { layout ->
                layout.visibleItemsInfo.lastOrNull()?.index?.let { it >= layout.totalItemsCount - 3 } == true
            } }.filter { it }.first()
            automaticPages++
            currentViewportAnchor(visibleViewportAnchor())
            currentLoadNewer()
        }
        val currentAtLiveHead by rememberUpdatedState(detail.window?.atLiveHead != false || outgoingTail != null)
        // The bottom sentinel's index; keep in step with the LazyColumn below.
        val bottomIndex = displayItems.size + listOfNotNull(newestBlockKey, detail.livePreview).size +
            outgoingMessages.size + (if (pagesForward) 1 else 0)
        val followsLatestHead = followingLatest && currentAtLiveHead
        // The list state outlives a thread switch, and so can a fling.
        val shownThread = remember { arrayOfNulls<String>(1) }
        SideEffect {
            // Content changes land in the same measure as the end position.
            // Scrolling after that frame drew the old position once, so every
            // append, growing reply and thread switch jumped a frame late. A
            // new thread takes its end even over the last thread's fling.
            val switched = shownThread[0] != detail.row.key
            shownThread[0] = detail.row.key
            if (followsLatestHead && (switched || !blockListState.isScrollInProgress)) blockListState.requestScrollToItem(bottomIndex)
        }
        val currentFollowsLatestHead by rememberUpdatedState(followsLatestHead)
        val currentBottomIndex by rememberUpdatedState(bottomIndex)
        val measuredListHeight = remember { intArrayOf(-1) }
        val currentReturnToLatest by rememberUpdatedState(onReturnToLatest)
        val sawLiveHead = remember(detail.row.key) { booleanArrayOf(false) }
        LaunchedEffect(detail.row.key, detail.window?.version) {
            val window = detail.window ?: return@LaunchedEffect
            if (window.atLiveHead) { sawLiveHead[0] = true; return@LaunchedEffect }
            // The window left the head under a following reader, across more
            // rows than Core bridges (`bridgesToHead`). Take them back to it
            // rather than onto history. A window that opened away from the
            // head is history the reader left there.
            if (followingLatest && sawLiveHead[0] && window.transition in setOf("revisions", "head")) currentReturnToLatest()
        }
        // A bridged window reads as live: its newest rows are shown but not
        // retained, so nothing revises them. A follower asks for the newer
        // page that retains them, backing off an unchanged cursor.
        val currentRetainBridgedRows by rememberUpdatedState(onRetainBridgedRows)
        var requestedBridgeCursor by remember(detail.row.key) { mutableStateOf<String?>(null) }
        var bridgeRetryDelay by remember(detail.row.key) { mutableLongStateOf(1_000L) }
        LaunchedEffect(detail.row.key, detail.window?.version, detail.window?.bridgesToHead, loadingTranscript, followingLatest) {
            val cursor = detail.window?.takeIf { it.bridgesToHead }?.after
            if (!followingLatest || loadingTranscript || cursor == null) return@LaunchedEffect
            if (cursor == requestedBridgeCursor) {
                kotlinx.coroutines.delay(bridgeRetryDelay)
                bridgeRetryDelay = (bridgeRetryDelay * 2).coerceAtMost(30_000L)
            } else bridgeRetryDelay = 1_000L
            requestedBridgeCursor = cursor
            currentRetainBridgedRows()
        }
        LaunchedEffect(detail.row.key, blockListState) {
            snapshotFlow {
                // layoutInfo invalidates on measurement, including same-ID
                // text growth and IME/viewport changes. No timer or file poll.
                Triple(blockListState.layoutInfo, followingLatest && currentAtLiveHead,
                    blockListState.isScrollInProgress)
            }.collect { (layout, follow, scrolling) ->
                if (!blockListState.canScrollForward && historyDemand == "after" && currentAtLiveHead) {
                    followingLatest = true
                }
                // Landscape IME + a prompt can temporarily leave no transcript
                // height. Seeking an invisible tail then remeasures forever.
                if (!scrolling && layout.totalItemsCount > 0 &&
                    layout.viewportSize.height > layout.beforeContentPadding + layout.afterContentPadding) {
                    // Growth that recomposed nothing above (the IME, a row's own
                    // relayout) is corrected at the next measure.
                    // Re-read at collection: a drag may have started since.
                    if (follow && followingLatest && currentAtLiveHead && !blockListState.isScrollInProgress &&
                        blockListState.canScrollForward) blockListState.requestScrollToItem(layout.totalItemsCount - 1)
                    positioned = true
                }
            }
        }
        val observedOnThisMount = remember(reader) { booleanArrayOf(false) }
        LaunchedEffect(detail.row.key, outgoingTail) {
            if (observedOnThisMount[0] && outgoingTail != null && outgoingTail != observedOutgoingTail) {
                followingLatest = true; historyDemand = ""; automaticPages = 0
            }
            observedOutgoingTail = outgoingTail
            observedOnThisMount[0] = true
        }
        LaunchedEffect(detail.row.key, newestBlockKey, newestListIndex, blocks.lastOrNull()?.recordID, detail.window?.atLiveHead, detail.window?.hasNewer) {
            if (detail.window?.let { !it.atLiveHead || it.hasNewer } == true) return@LaunchedEffect
            val newestRecordID = blocks.lastOrNull()?.recordID
            if (newestRecordID == null || blocks.isEmpty()) return@LaunchedEffect
            snapshotFlow {
                blockListState.layoutInfo.visibleItemsInfo.any { it.index == newestListIndex && it.key == newestBlockKey }
            }.filter { it }.first()
            onNewestVisible(newestRecordID)
        }
        // A finish that adds no record, or lands while the tail is already on
        // screen, changes no key above. Read it once the live end is in view.
        val unreadCompletionEpoch = detail.attentionEpoch.takeIf { detail.row.attention == "unreadCompletion" && it > 0 }
        LaunchedEffect(detail.row.key, unreadCompletionEpoch, newestBlockKey, newestListIndex, loadingTranscript,
            detail.window?.atLiveHead, detail.window?.hasNewer) {
            if (unreadCompletionEpoch == null || loadingTranscript) return@LaunchedEffect
            if (detail.window?.let { !it.atLiveHead || it.hasNewer } == true) return@LaunchedEffect
            if (blocks.isNotEmpty()) {
                if (newestBlockKey == null) return@LaunchedEffect
                snapshotFlow {
                    blockListState.layoutInfo.visibleItemsInfo.any { it.index == newestListIndex && it.key == newestBlockKey }
                }.filter { it }.first()
            }
            onCompletionVisible()
        }
        val shownReadStatus = agentVisibleReadStatus(readStatus,
            transcriptShown = blocks.isNotEmpty() || outgoingMessages.isNotEmpty() || detail.livePreview != null,
            hasLiveBinding = (detail.binding?.number("agentPID")?.toIntOrNull() ?: -1) > 1 && !detail.conversationEnded,
            hasTranscriptMessages = detail.hasTranscriptMessages)
        if (shownReadStatus != null) Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(shownReadStatus.message, Modifier.weight(1f).testTag("agent-read-status"),
                style = TesseraType.rowMeta, color = tokens.fgMuted)
            if (!shownReadStatus.isProgress) androidx.compose.material3.TextButton(
                onClick = onReturnToLatest, enabled = !loadingTranscript,
                modifier = Modifier.heightIn(min = 48.dp).testTag("agent-read-retry")) {
                Text(stringResource(R.string.agent_center_retry), style = TesseraType.rowMeta, color = tokens.fg)
            }
        }
        // A match still being read can be given up for the newest page.
        val landingPending = landing != null && loadingTranscript
        if (capacityLimited) Text(stringResource(R.string.agent_center_live_updates_paused),
            Modifier.padding(horizontal = 16.dp), style = TesseraType.rowMeta, color = tokens.fgMuted)
        // Return to latest floats over the transcript's corner as a small ↓
        // button, so showing it never moves the rows the reader is on.
        val showReturnToLatest = landingPending || !followingLatest || detail.window?.atLiveHead == false || capacityLimited
        val returnToLatestEnabled = landingPending || !loadingTranscript
        val returnToLatest: () -> Unit = {
            followingLatest = true
            promptReading.release()
            historyDemand = ""; automaticPages = 0; historyDemandGeneration++
            onReturnToLatest()
        }
        if (blocks.isEmpty() && outgoingMessages.isEmpty() && detail.livePreview == null && !detail.hasMore) Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
            if (readStatus == null) Text(stringResource(if (loadingTranscript) R.string.agent_center_loading_conversation
                else R.string.agent_center_projection_unavailable),
                style = TesseraType.body, color = tokens.fgMuted)
            if (showReturnToLatest) AgentReturnToLatestButton(returnToLatest, returnToLatestEnabled,
                Modifier.align(Alignment.BottomEnd).padding(16.dp))
        } else Box(Modifier.weight(1f).fillMaxWidth()) {
        // Only the transcript's selections gain the terminal's menu items.
        CompositionLocalProvider(LocalAgentTranscriptSelection provides selectionScope) {
        // A short transcript sits against the composer, as a chat does.
        LazyColumn(Modifier.fillMaxSize().layout { measurable, constraints ->
            // The IME and window resizes relayout the list without
            // recomposing this pane. Ask for the end before the list measures
            // at its new height, so the frame that resizes it shows the tail.
            if (constraints.maxHeight != measuredListHeight[0]) {
                if (measuredListHeight[0] >= 0 && currentFollowsLatestHead && !blockListState.isScrollInProgress) {
                    blockListState.requestScrollToItem(currentBottomIndex)
                }
                measuredListHeight[0] = constraints.maxHeight
            }
            val placeable = measurable.measure(constraints)
            layout(placeable.width, placeable.height) { placeable.place(0, 0) }
        }.nestedScroll(chatScrollConnection).testTag("agent-transcript-list"), state = blockListState,
            contentPadding = PaddingValues(top = 24.dp), verticalArrangement = Arrangement.Bottom) {
            items(displayItems, key = { it.key }, contentType = { item ->
                if (item is AgentTranscriptItem.ToolRun) "agent-tool-run" else "agent-block"
            }) { item ->
                Box(if (item.key == searchHighlightKey) Modifier.background(tokens.panelBg, RoundedCornerShape(8.dp))
                    .border(1.dp, tokens.border, RoundedCornerShape(8.dp)).testTag("agent-search-landing") else Modifier) {
                when (item) {
                    is AgentTranscriptItem.Block -> AgentBlockCard(
                        item.block, detail.row.hostID, detail.liveSessionID(), reader, item.key,
                        detail.provenDirectories.singleOrNull(), copyText = messageCopyTexts[item.key],
                    )
                    is AgentTranscriptItem.ToolRun -> AgentToolRunCard(item,
                        expanded = item.entries.any { it.key in expandedToolEntries },
                        onExpandedChange = { expanded ->
                            val keys = item.entries.map { it.key }
                            expandedToolEntries = if (expanded) (expandedToolEntries + keys).distinct() else expandedToolEntries - keys.toSet()
                        },
                    )
                }
                }
            }
            if (newestBlockKey != null) item(key = newestBlockKey) { Spacer(Modifier.height(1.dp)) }
            if (detail.livePreview != null) item(key = "agent-live-preview") {
                Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp).testTag("agent-live-preview")) {
                    Text(stringResource(if (detail.livePreviewHasGap) R.string.agent_center_live_preview_gap
                        else R.string.agent_center_live_preview_syncing),
                        style = TesseraType.rowMicro, color = tokens.fgDim)
                    AgentTranscriptSelectionContainer { Text(detail.livePreview, style = TesseraType.bodySmall, color = tokens.fg) }
                }
            }
            items(outgoingMessages, key = { "agent-outgoing:${it.id}" }, contentType = { "agent-outgoing" }) { message ->
                Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp), horizontalAlignment = Alignment.End) {
                    Column(Modifier.fillMaxWidth(0.8f).background(tokens.panelBg, RoundedCornerShape(11.dp))
                        .border(1.dp, tokens.border, RoundedCornerShape(11.dp)).padding(10.dp)
                        .testTag("agent-outgoing-${message.status}")) {
                        val command = agentShellCommand(detail.row.providerID, message.text)
                        if (command != null) AgentShellCommandContent(command)
                        else AgentTranscriptSelectionContainer { Text(message.text, style = TesseraType.bodySmall, color = tokens.fgDim) }
                        Text(stringResource(agentOutgoingStatusResource(message.status, detail.row.providerID, message.text)), Modifier.padding(top = 4.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
                    }
                }
            }
            if (pagesForward) item(key = "agent-history-forward-loading") {
                AgentHistoryLoadingGlyph(loadingTranscript && detail.hasMore)
            }
            item(key = "agent-conversation-bottom") { Spacer(Modifier.height(1.dp)) }
        }
        }
        // A keyed loading header would remain the first visible item at the
        // very top and pin the reader to the new page. Only messages anchor.
        if (!pagesForward) AgentHistoryLoadingGlyph(loadingTranscript && detail.hasMore && nearHistoryEdge)
        if (showReturnToLatest) AgentReturnToLatestButton(returnToLatest, returnToLatestEnabled,
            Modifier.align(Alignment.BottomEnd).padding(16.dp))
        }
        }
        Composer(
            draft = draft,
            onDraftChange = onDraftChange,
            onSend = onSend,
            onInterrupt = onInterrupt,
            onStartSpeech = onStartSpeech,
            speechAvailable = speechAvailable,
            enabled = detail.row.actionAvailable && detail.binding != null,
            onAttach = onAttach,
            onAttachPhoto = onAttachPhoto,
            onQueue = onQueue.takeIf { detail.row.providerID == "codex" && detail.row.status == "working" },
            sending = sending,
            uploading = uploading,
            interruptible = { detail.canInterruptFromComposer(programStatusForThread(detail)) },
            provider = detail.row.providerID,
        )
    }
}

private const val VIEWPORT_ANCHOR_SETTLE_MILLIS = 150L
/** How long a search landing marks its row. */
private const val SEARCH_HIGHLIGHT_MILLIS = 2_400L
/** Older pages a short transcript may ask for before it fills. */
private const val AGENT_FILL_PAGE_LIMIT = 8

/** A small floating ↓: back to the newest reply, following it from there. */
@Composable
private fun AgentReturnToLatestButton(onClick: () -> Unit, enabled: Boolean, modifier: Modifier) {
    val description = stringResource(R.string.agent_center_return_to_latest)
    SmallFloatingActionButton(
        onClick = { if (enabled) onClick() },
        modifier = modifier.testTag("agent-return-latest").semantics {
            contentDescription = description
            if (!enabled) disabled()
        },
        containerColor = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
    ) {
        Icon(TesseraIcons.ArrowDown, contentDescription = null, Modifier.size(20.dp))
    }
}

@Composable
private fun AgentHistoryLoadingGlyph(loading: Boolean) {
    val tokens = LocalTesseraTokens.current
    val loadingMessages = stringResource(R.string.agent_center_loading_messages)
    var showGlyph by remember { mutableStateOf(false) }
    LaunchedEffect(loading) {
        showGlyph = false
        if (loading) {
            kotlinx.coroutines.delay(250)
            showGlyph = true
        }
    }
    Box(Modifier.fillMaxWidth().height(24.dp), contentAlignment = Alignment.Center) {
        if (showGlyph) CircularProgressIndicator(Modifier.size(18.dp).testTag("agent-history-loading")
            .semantics { contentDescription = loadingMessages }, color = tokens.fgMuted, strokeWidth = 2.dp)
    }
}

/**
 * A Material top app bar: Back on a phone, the title with its status, and
 * Terminal, Changes and More. Chrome children observe program reports; the
 * transcript retains its reading/layout state.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentDetailTitleHeader(
    detail: AgentThreadDetail, onBack: (() -> Unit)?, onInterrupt: () -> Unit,
    onOpenTerminal: () -> Unit, onFork: () -> Unit,
    programStatusForThread: @Composable (AgentThreadDetail) -> SharedProgramStatusEntry? = { null },
    expandedStrip: Boolean = false,
) {
    val status = resolveAgentThreadTitleStatus(programStatusForThread(detail), true, detail.row.status, detail.row.attention)
    val statusText = status?.text()
    val locations = rememberAgentChangesetLocations(detail)
    TopAppBar(
        title = {
            AgentTitleStatusLabel(detail.row.title, status, Modifier.fillMaxWidth().clearAndSetSemantics {
                contentDescription = listOfNotNull(detail.row.title, statusText).joinToString(", ")
                testTag = "agent-title-status"
            }, expandedStrip = expandedStrip)
        },
        modifier = Modifier.fillMaxWidth().testTag("agent-thread-top-bar"),
        navigationIcon = {
            if (onBack != null) TesseraIconButton(TesseraIcons.ChevronLeft,
                stringResource(R.string.agent_center_back_to_agents), onBack, prominent = true)
        },
        actions = { DetailActions(detail, onOpenTerminal, onFork, locations, statusText.orEmpty()) },
        windowInsets = WindowInsets(0, 0, 0, 0),
        colors = TopAppBarDefaults.topAppBarColors(containerColor = LocalTesseraTokens.current.bg),
    )
}

/** Reserve at least half of the title area before measuring a verbose status. */
@Composable
internal fun AgentTitleStatusLabel(
    title: String,
    status: AgentThreadTitleStatus?,
    modifier: Modifier = Modifier,
    expandedStrip: Boolean = false,
) {
    val tokens = LocalTesseraTokens.current
    BoxWithConstraints(modifier) {
        val statusWidth = (maxWidth - 6.dp).coerceAtLeast(0.dp) * 0.5f
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(title, Modifier.weight(1f, fill = false).testTag("agent-thread-title-text"),
                style = if (expandedStrip) agentExpandedTitleStyle else TesseraType.rowTitle,
                color = tokens.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (status != null) AgentTitleStatusBadge(status, Modifier.widthIn(max = statusWidth))
        }
    }
}

@Composable
private fun AgentTitleStatusBadge(status: AgentThreadTitleStatus, modifier: Modifier = Modifier) {
    val tokens = LocalTesseraTokens.current
    val color = when (status.tone) {
        AgentThreadTitleStatus.Tone.Green -> tokens.green
        AgentThreadTitleStatus.Tone.Amber -> tokens.amber
        AgentThreadTitleStatus.Tone.Red -> tokens.red
        // The thread rows' faint idle dot; the word stays muted text.
        AgentThreadTitleStatus.Tone.Muted -> tokens.fgFaint
    }
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
        AgentThreadStatusDot(color, status.dotStatus, Modifier.testTag("agent-title-status-dot"))
        Text(status.text(), style = TesseraType.rowMicro, color = tokens.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Bounded shared-summary/binding metadata only; never infer provider state. */
@Composable
private fun AgentDetailMetadata(detail: AgentThreadDetail) {
    val tokens = LocalTesseraTokens.current
    val binding = detail.binding
    val terminal = listOfNotNull(
        detail.row.host.takeIf { it.isNotBlank() }?.let { stringResource(R.string.agent_center_host, it) },
        binding?.string("transport"),
        binding?.string("tmuxSession")?.let { stringResource(R.string.agent_center_route_session, it) },
        // tmux's window ID is no window number, so only the pane shows, in
        // tmux's own `%21` syntax.
        binding?.string("paneID")?.let { stringResource(R.string.agent_center_route_pane, if (it.startsWith("%")) it else "%$it") },
    ).joinToString(" · ")
    val summary = listOfNotNull(
        detail.row.permissionMode?.let { stringResource(R.string.agent_center_permission_mode, permissionModeLabel(it)) },
        detail.row.contextPercent?.let { stringResource(R.string.agent_center_context_percent, it.wholePercent()) } ?: detail.row.tokenMeterText(),
        detail.row.totalCost?.let { "$$it" },
        detail.row.queuedCount?.takeIf { it != "0" }?.let { stringResource(R.string.agent_center_queued, it) },
        if (detail.row.isFork) stringResource(R.string.agent_center_fork) else null,
    ).joinToString(" · ")
    if (terminal.isNotBlank()) Text(terminal, Modifier.padding(horizontal = 18.dp, vertical = 2.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
    if (summary.isNotBlank()) Text(summary, Modifier.padding(horizontal = 18.dp, vertical = 2.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
}

/**
 * A run of tool calls as one quiet row, as iOS draws it and as 0.4.1 did: a
 * single call reads as itself ("Read FilesPanelView.swift"); two or more read
 * as their count and the latest call ("3 tool calls · Bash"). Expanded, the
 * transcript lists one quiet row per call, each opening to its arguments or
 * output. (Drawing the newest three calls as rows put a stack of identical
 * Bash rows where one line had been; device report 2026-11-24.)
 */
@Composable
private fun AgentToolRunCard(run: AgentTranscriptItem.ToolRun, expanded: Boolean, onExpandedChange: (Boolean) -> Unit) {
    val tokens = LocalTesseraTokens.current
    val single = remember(run.entries) { agentToolRunSingleActivity(run) }
    val latest = run.entries.lastOrNull { it.block.kind.lowercase(Locale.ROOT) in AGENT_TOOL_CALL_KINDS }
    Row(
        Modifier.fillMaxWidth()
            .clickable(role = Role.Button, onClickLabel = stringResource(if (expanded) R.string.agent_center_collapse
                else R.string.agent_center_details)) { onExpandedChange(!expanded) }
            .testTag("agent-tool-run-${run.key}")
            .padding(horizontal = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (single != null) {
            AgentActivityLine(single, Modifier.weight(1f))
        } else {
            // At the largest font scales the latest call goes under the count;
            // beside it, the count would leave it almost no width (as on iOS).
            val stacked = LocalDensity.current.fontScale >= AGENT_TOOL_RUN_STACKED_FONT_SCALE
            Row(Modifier.weight(1f).heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(TesseraIcons.Tool, contentDescription = null, Modifier.size(18.dp), tint = tokens.fgMuted)
                Spacer(Modifier.width(12.dp))
                if (stacked) {
                    Column(Modifier.weight(1f).padding(vertical = 4.dp)) {
                        Text(run.summaryTitle, style = TesseraType.rowMeta, color = tokens.fg)
                        latest?.let { entry ->
                            Text(agentActivityLabel(entry.block), style = TesseraType.rowMeta, color = tokens.fgMuted,
                                maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                    }
                } else {
                    Text(run.summaryTitle, style = TesseraType.rowMeta, color = tokens.fg, maxLines = 1)
                    latest?.let { entry ->
                        Text(" \u00B7 " + agentActivityLabel(entry.block), Modifier.weight(1f, fill = false),
                            style = TesseraType.rowMeta, color = tokens.fgMuted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        }
        Icon(if (expanded) TesseraIcons.ChevronDown else TesseraIcons.ChevronRight, contentDescription = null,
            Modifier.size(18.dp), tint = tokens.fgMuted)
    }
}

/**
 * The one call (or, for a run of results alone, the one result) a run stands
 * for, if it stands for one. A shortened run keeps its summary, which says so.
 */
private fun agentToolRunSingleActivity(run: AgentTranscriptItem.ToolRun): AgentBlock? {
    val kinds = run.entries.map { it.block.kind.lowercase(Locale.ROOT) }
    if (kinds.any { it == "systemevent" || it == "system_event" }) return null
    val calls = run.entries.filter { it.block.kind.lowercase(Locale.ROOT) in AGENT_TOOL_CALL_KINDS }
    if (calls.size == 1) return calls.single().block
    val results = run.entries.filter { it.block.kind.lowercase(Locale.ROOT) in AGENT_TOOL_RESULT_KINDS }
    return if (calls.isEmpty() && results.size == 1) results.single().block else null
}

/** One quiet activity line: a small glyph and what happened, in the secondary colour. */
@Composable
private fun AgentActivityLine(block: AgentBlock, modifier: Modifier = Modifier) {
    val tokens = LocalTesseraTokens.current
    Row(modifier.heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(agentActivityIcon(block), contentDescription = null, Modifier.size(18.dp), tint = tokens.fgMuted)
        Text(agentActivityLabel(block), Modifier.weight(1f, fill = false), style = TesseraType.rowMeta, color = tokens.fgMuted,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (block.kind.lowercase(Locale.ROOT) in AGENT_EDIT_KINDS) {
            AgentActivitySummary.lineCounts(block.diff)?.let { (added, removed) ->
                Text("+$added", style = TesseraType.rowMeta, color = tokens.green, maxLines = 1)
                Text("\u2212$removed", style = TesseraType.rowMeta, color = tokens.red, maxLines = 1)
            }
        }
    }
}

/** Android's largest font-scale steps (1.5 and up), comparable to iOS accessibility sizes. */
internal const val AGENT_TOOL_RUN_STACKED_FONT_SCALE = 1.5f
private val AGENT_TOOL_CALL_KINDS = setOf("toolcall", "tool_call")
private val AGENT_TOOL_RESULT_KINDS = setOf("toolresult", "tool_result")
private val AGENT_EDIT_KINDS = setOf("edit", "change", "diff")

private fun agentActivityIcon(block: AgentBlock): androidx.compose.ui.graphics.vector.ImageVector =
    when (block.kind.lowercase(Locale.ROOT)) {
        "thinking" -> TesseraIcons.Thought
        in AGENT_TOOL_CALL_KINDS -> when (AgentActivitySummary.kind(block.title)) {
            AgentActivitySummary.Kind.Read -> TesseraIcons.File
            AgentActivitySummary.Kind.Edit -> TesseraIcons.Pencil
            AgentActivitySummary.Kind.Shell -> TesseraIcons.Terminal
            AgentActivitySummary.Kind.Other -> TesseraIcons.Tool
        }
        "toolresult", "tool_result" -> TesseraIcons.Terminal
        in AGENT_EDIT_KINDS -> TesseraIcons.Pencil
        "subagent", "subagentgroup" -> TesseraIcons.Agents
        "compactsummary" -> TesseraIcons.Info
        else -> TesseraIcons.Tool
    }

/** "Read FilesPanelView.swift", "Edited main.kt", "Thought": what a collapsed row says it did. */
@Composable
private fun agentActivityLabel(block: AgentBlock): String = when (block.kind.lowercase(Locale.ROOT)) {
    "thinking" -> stringResource(R.string.agent_center_activity_thought)
    in AGENT_TOOL_CALL_KINDS -> {
        val tool = AgentActivitySummary.tool(block.title, block.body)
        when (tool.kind) {
            AgentActivitySummary.Kind.Read -> tool.file?.let { stringResource(R.string.agent_center_activity_read, it) }
                ?: stringResource(R.string.agent_center_activity_read_file)
            AgentActivitySummary.Kind.Edit -> tool.file?.let { stringResource(R.string.agent_center_activity_edited, it) }
                ?: stringResource(R.string.agent_center_activity_edited_file)
            // Arbitrary arguments (shell commands included) stay behind disclosure.
            else -> block.title.takeIf { it.isNotBlank() && it != "tool" } ?: stringResource(R.string.agent_center_block_tool_call)
        }
    }
    "toolresult", "tool_result" -> stringResource(if ("truncated" in block.title) R.string.agent_center_activity_result_truncated
        else R.string.agent_center_activity_result)
    in AGENT_EDIT_KINDS -> (block.path ?: block.title.takeIf { it.isNotBlank() && it != "edit" })
        ?.trimEnd('/')?.substringAfterLast('/')?.takeIf(String::isNotBlank)
        ?.let { stringResource(R.string.agent_center_activity_edited, it) }
        ?: stringResource(R.string.agent_center_activity_edited_file)
    "workflow", "workflowtasks" -> stringResource(R.string.agent_center_block_workflow)
    "subagent" -> block.title.takeIf { it.isNotBlank() && it != "subagent" } ?: stringResource(R.string.agent_center_block_subagents)
    "subagentgroup" -> stringResource(R.string.agent_center_block_subagents)
    "compactsummary" -> stringResource(R.string.agent_center_block_context_compacted)
    else -> block.title
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun AgentUrgentPrompt(
    prompt: AgentPrompt,
    /** Names the agent in a permission's question; null asks for "Agent". */
    agentName: String?,
    threadKey: String,
    drafts: AgentPromptDrafts,
    actionAvailable: Boolean,
    pending: Boolean,
    onAnswer: (AgentPromptAnswerChoice) -> Unit,
    onOpenTerminal: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    val enabled = actionAvailable && !pending
    val disclosure = drafts.disclosure(threadKey, prompt.actionToken)
    var detailExpanded by disclosure
    val typed = drafts[threadKey, prompt.actionToken]
    val textRow = typed?.optionID
    val answerText = typed?.text.orEmpty()
    val reveal = remember(prompt.actionToken) { BringIntoViewRequester() }
    fun sendText() {
        if (enabled && answerText.isNotBlank()) onAnswer(AgentPromptAnswerChoice.Text(answerText))
    }
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)
            .background(tokens.inputBgSoft, RoundedCornerShape(16.dp))
            .layout { measurable, constraints ->
                // Leave the transcript a strip for its newest lines; when the
                // IME leaves less than that, split the space. No fixed ceiling
                // there: a short card clipped under empty space hides its
                // controls. In an unbounded list the card scrolls within 360dp.
                val cap = if (constraints.hasBoundedHeight) {
                    maxOf(constraints.maxHeight / 2, constraints.maxHeight - 96.dp.roundToPx())
                } else {
                    360.dp.roundToPx()
                }
                val placeable = measurable.measure(constraints.copy(maxHeight = maxOf(constraints.minHeight, cap)))
                layout(placeable.width, placeable.height) { placeable.place(0, 0) }
            }
            .verticalScroll(rememberScrollState()).padding(16.dp),
    ) {
        TesseraKicker(stringResource(R.string.agent_center_needs_your_answer))
        if (prompt.kind == "deferred") {
            // Collapsed async questions: the count is the whole message.
            val count = prompt.pendingCount ?: 0
            Text(pluralStringResource(R.plurals.agent_center_questions_waiting, count, count), Modifier.padding(top = 4.dp),
                style = TesseraType.section, color = tokens.fg)
            Text(stringResource(R.string.agent_center_codex_keeps_working), style = TesseraType.rowMicro, color = tokens.fgMuted)
        } else {
            Text(agentPromptHeadline(prompt, agentName), Modifier.padding(top = 4.dp), style = TesseraType.section, color = tokens.fg)
            prompt.progress?.let { Text(it, Modifier.padding(top = 4.dp), style = TesseraType.rowMicro, color = tokens.fgDim) }
            // A permission's heading already asks the question.
            prompt.question?.takeUnless { AgentActivitySummary.isPermission(prompt) }?.let {
                Text(it, Modifier.padding(top = 6.dp), style = TesseraType.body.copy(fontWeight = FontWeight.Medium), color = tokens.fg)
            }
        }
        prompt.detail?.let { detail ->
            var detailOverflows by remember(detail) { mutableStateOf(false) }
            Column(Modifier.fillMaxWidth().padding(top = 8.dp).background(tokens.inputBg, RoundedCornerShape(12.dp))
                .padding(12.dp)) {
                // A permission's detail is the command and its directory: machine text.
                Text(detail, style = if (AgentActivitySummary.isPermission(prompt)) TesseraType.code else TesseraType.bodySmall,
                    color = tokens.fgMuted,
                    maxLines = if (detailExpanded) Int.MAX_VALUE else 8, overflow = TextOverflow.Ellipsis,
                    onTextLayout = { if (!detailExpanded) detailOverflows = it.hasVisualOverflow })
                if (detailExpanded || detailOverflows) {
                    TesseraButton(stringResource(if (detailExpanded) R.string.agent_center_less else R.string.agent_center_more),
                        { detailExpanded = !detailExpanded },
                        compact = true, modifier = Modifier.padding(top = 4.dp).heightIn(min = 48.dp))
                }
            }
        }
        if (!prompt.isBlocking && prompt.kind != "deferred") Text(stringResource(R.string.agent_center_agent_keeps_working),
            Modifier.padding(top = 6.dp), style = TesseraType.rowMicro, color = tokens.fgMuted)
        prompt.entry?.text?.takeIf(String::isNotEmpty)?.let {
            Text(stringResource(R.string.agent_center_in_terminal, it), Modifier.padding(top = 6.dp), style = TesseraType.rowMicro, color = tokens.fgMuted)
        }
        val ordered = AgentActivitySummary.orderedOptions(prompt)
        // A permission reads Deny / Always allow / Allow along one row, as a
        // platform confirmation does, with Allow the one filled button.
        val permissionRow = AgentActivitySummary.isPermission(prompt) && ordered.isNotEmpty() &&
            ordered.none { it.acceptsText || it.detail != null }
        if (permissionRow) {
            val prominent = AgentActivitySummary.prominentOptionID(prompt)
            FlowRow(Modifier.fillMaxWidth().padding(top = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ordered.forEach { option ->
                    val label = agentAnswerLabel(prompt, option)
                    val answer = { onAnswer(AgentPromptAnswerChoice.Option(option.id)) }
                    val buttonModifier = Modifier.heightIn(min = 48.dp).testTag("agent-answer-${option.id}")
                    when {
                        option.id == prominent -> Button(answer, buttonModifier, enabled = enabled) { Text(label) }
                        AgentActivitySummary.permissionRole(option) == AgentActivitySummary.PermissionRole.Deny ->
                            TextButton(answer, buttonModifier, enabled = enabled) { Text(label) }
                        else -> FilledTonalButton(answer, buttonModifier, enabled = enabled) { Text(label) }
                    }
                }
            }
        } else if (prompt.options.isNotEmpty()) {
            val prominent = AgentActivitySummary.prominentOptionID(prompt).takeIf { AgentActivitySummary.isPermission(prompt) }
            Column(Modifier.padding(top = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                ordered.forEach { option ->
                    Column {
                        if (prompt.kind == "permission" && !option.acceptsText) {
                            TesseraButton(agentAnswerLabel(prompt, option), { onAnswer(AgentPromptAnswerChoice.Option(option.id)) },
                                modifier = Modifier.fillMaxWidth().testTag("agent-answer-${option.id}"),
                                style = if (option.id == prominent) TesseraButtonStyle.Primary else TesseraButtonStyle.Default,
                                enabled = enabled)
                            option.detail?.let { Text(it, style = TesseraType.bodySmall, color = tokens.fgMuted) }
                        } else Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
                            .border(1.dp, if (option.isDefault) tokens.borderStrong else tokens.border, RoundedCornerShape(6.dp))
                            .clickable(enabled = enabled) {
                                if (option.acceptsText) {
                                    if (textRow != option.id) drafts[threadKey] = AgentPromptDraft(prompt.actionToken, option.id, "")
                                } else onAnswer(AgentPromptAnswerChoice.Option(option.id))
                            }.testTag("agent-answer-${option.id}").padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically) {
                            if (prompt.kind == "multiSelect") {
                                Box(Modifier.size(20.dp).border(1.dp, tokens.fgMuted, RoundedCornerShape(3.dp)), contentAlignment = Alignment.Center) {
                                    if (option.isChecked == true) Icon(TesseraIcons.Check, null, Modifier.size(16.dp), tint = tokens.fg)
                                }
                                Spacer(Modifier.width(9.dp))
                            }
                            Column(Modifier.weight(1f)) {
                                Text(option.label, style = TesseraType.bodySmall,
                                    color = if (option.role == "chat") tokens.fgMuted else tokens.fg)
                                option.detail?.let { Text(it, style = TesseraType.rowMicro, color = tokens.fgMuted) }
                            }
                        }
                        if (option.acceptsText && textRow == option.id) {
                            AgentPromptTextField(answerText, { drafts[threadKey] = AgentPromptDraft(prompt.actionToken, option.id, it) },
                                enabled, ::sendText, reveal,
                                Modifier.padding(top = 6.dp))
                        }
                    }
                }
            }
        }
        if (prompt.kind == "textEntry") {
            AgentPromptTextField(answerText, { drafts[threadKey] = AgentPromptDraft(prompt.actionToken, null, it) },
                enabled, ::sendText, reveal, Modifier.padding(top = 8.dp))
        }
        if (prompt.controls.isNotEmpty()) {
            Column(Modifier.fillMaxWidth().padding(top = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                prompt.controls.chunked(2).forEach { controls ->
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        controls.forEach { control ->
                            val label = when (control.kind) {
                                "next" -> stringResource(R.string.agent_center_prompt_next)
                                "skip" -> stringResource(R.string.agent_center_prompt_skip)
                                "cancel" -> stringResource(R.string.agent_center_prompt_cancel)
                                "open" -> stringResource(R.string.agent_center_prompt_answer)
                                else -> control.label
                            }
                            TesseraButton(label, { onAnswer(AgentPromptAnswerChoice.Control(control.kind)) },
                                modifier = Modifier.weight(1f).testTag("agent-answer-control-${control.kind}").heightIn(min = 48.dp),
                                style = if (control.kind == "open") TesseraButtonStyle.Primary else TesseraButtonStyle.Default,
                                enabled = enabled, compact = true)
                        }
                        if (controls.size == 1) Spacer(Modifier.weight(1f))
                    }
                }
            }
        }
        if (!actionAvailable && !pending) {
            Text(stringResource(R.string.agent_center_open_terminal_to_answer), Modifier.padding(top = 8.dp), style = TesseraType.bodySmall, color = tokens.fgMuted)
            TesseraButton(stringResource(R.string.agent_center_open_terminal), onOpenTerminal, modifier = Modifier.padding(top = 4.dp).heightIn(min = 48.dp))
        }
    }
}

@Composable
private fun AgentPromptTextField(value: String, onValueChange: (String) -> Unit, enabled: Boolean,
    onSend: () -> Unit, reveal: BringIntoViewRequester, modifier: Modifier) {
    val tokens = LocalTesseraTokens.current
    var focused by remember { mutableStateOf(false) }
    // Focus lands before the IME shrinks the card; reveal again at each inset
    // so the field and Send end fully visible once the keyboard settles.
    val imeBottom = WindowInsets.ime.getBottom(LocalDensity.current)
    LaunchedEffect(focused, imeBottom) { if (focused) reveal.bringIntoView() }
    Row(modifier.fillMaxWidth().bringIntoViewRequester(reveal), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        BasicTextField(value, { onValueChange(it.replace('\n', ' ').replace('\r', ' ')) },
            Modifier.weight(1f).heightIn(min = 48.dp).background(tokens.inputBg, RoundedCornerShape(6.dp))
                .border(1.dp, tokens.borderStrong, RoundedCornerShape(6.dp)).testTag("agent-answer-text")
                .onFocusChanged { focused = it.isFocused }.padding(12.dp),
            enabled = enabled, singleLine = true, textStyle = TesseraType.body.copy(color = tokens.fg),
            cursorBrush = SolidColor(tokens.fg), keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
            keyboardActions = KeyboardActions(onSend = { onSend() }))
        TesseraButton(stringResource(R.string.agent_center_prompt_send), onSend, modifier = Modifier.testTag("agent-answer-send").heightIn(min = 48.dp),
            style = TesseraButtonStyle.Primary, enabled = enabled && value.isNotBlank(), compact = true)
    }
}

/** Android retains its disabled composer on historical threads, so interrupt is
 * always in the input frame. The header's overflow owns info and fork only. */
@Composable private fun DetailActions(detail: AgentThreadDetail,
    onOpenTerminal: () -> Unit, onFork: () -> Unit, locations: List<ChangesetLocation>, statusText: String) {
    val access = LocalChangesetAccess.current
    val tokens = LocalTesseraTokens.current
    val locked = LocalAgentCenterLocked.current
    var changesMenu by remember(detail.row.key, locked) { mutableStateOf(false) }
    var moreMenu by remember(detail.row.key, locked) { mutableStateOf(false) }
    var info by remember(detail.row.key, locked) { mutableStateOf(false) }
    fun open(location: ChangesetLocation) {
        if (locked) return
        changesMenu = false; info = false
        access?.open(detail.row.hostID, location.directoryToken, agentId = detail.row.key)
    }
    TesseraIconButton(TesseraIcons.Sessions, stringResource(R.string.agent_center_open_terminal), onOpenTerminal,
        modifier = Modifier.testTag("agent-open-terminal"))
    if (locations.isNotEmpty()) Box {
        TesseraIconButton(TesseraIcons.Changes, stringResource(R.string.agent_center_changes), {
            if (!locked) {
                if (locations.size == 1) open(locations.single()) else changesMenu = true
            }
        }, modifier = Modifier.testTag("agent-changes").semantics {
            // A count that could not be read (-1) is not a number of changes.
            stateDescription = locations.filter { it.count >= 0 }.sumOf { it.count }.toString()
        })
        if (!locked) DropdownMenu(expanded = changesMenu, onDismissRequest = { changesMenu = false }) {
            locations.forEach { location ->
                DropdownMenuItem(text = { Text(location.threadBarTitle()) }, onClick = { open(location) })
            }
        }
    }
    Box {
        TesseraIconButton(TesseraIcons.MoreVertical, stringResource(R.string.agent_center_more), { if (!locked) moreMenu = true },
            modifier = Modifier.testTag("agent-more"))
        if (!locked) DropdownMenu(expanded = moreMenu, onDismissRequest = { moreMenu = false }, modifier = Modifier.testTag("agent-more-menu")) {
            DropdownMenuItem(text = { Text(stringResource(R.string.agent_center_info)) },
                leadingIcon = { Icon(TesseraIcons.Info, contentDescription = null, tint = tokens.fgMuted) },
                onClick = { moreMenu = false; info = true }, modifier = Modifier.testTag("agent-info"))
            if (detail.row.forkAvailable) DropdownMenuItem(text = { Text(stringResource(R.string.agent_center_fork_thread)) },
                leadingIcon = { Icon(TesseraIcons.Plus, contentDescription = null, tint = tokens.fgMuted) },
                onClick = { moreMenu = false; onFork() }, enabled = detail.launchTargetOrNull() != null,
                modifier = Modifier.testTag("agent-fork"))
        }
        // A dropdown anchored to More works on phones, tablets and landscape;
        // scrollable and selectable, with no transcript space reserved for it.
        if (!locked) DropdownMenu(expanded = info, onDismissRequest = { info = false },
            modifier = Modifier.widthIn(max = 360.dp).heightIn(max = 440.dp).testTag("agent-thread-info")) {
            SelectionContainer {
                Column(Modifier.padding(vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(R.string.agent_center_info), Modifier.padding(horizontal = 18.dp), style = TesseraType.rowMeta, color = tokens.fg)
                    Text(statusText, Modifier.padding(horizontal = 18.dp), style = TesseraType.rowMeta, color = tokens.fgMuted)
                    Text(listOfNotNull(detail.row.provider, detail.row.model, detail.row.location.takeIf { it.isNotBlank() }).joinToString(" · "),
                        Modifier.padding(horizontal = 18.dp), style = TesseraType.rowMeta, color = tokens.fgMuted)
                    if (detail.row.providerSessionID.isNotBlank()) Text(detail.row.providerSessionID,
                        Modifier.padding(horizontal = 18.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
                    AgentDetailMetadata(detail)
                }
            }
            locations.forEach { location ->
                DropdownMenuItem(text = {
                    Column {
                        Text(location.threadBarTitle())
                        SelectionContainer { Text(location.root, style = TesseraType.rowMicro, color = tokens.fgDim) }
                    }
                }, onClick = { open(location) })
            }
        }
    }
}

/** The repository shows even when its count could not be read (-1); only the count is left out. */
internal fun ChangesetLocation.threadBarTitle() =
    listOfNotNull(root.substringAfterLast('/'), branch, count.takeIf { it >= 0 }?.let { "± $it" }).joinToString(" · ")

internal fun AgentThreadDetail.canInterruptFromComposer(program: SharedProgramStatusEntry? = null,
    enabled: Boolean = true): Boolean {
    if (row.status != "working" || !row.actionAvailable || binding?.number("capabilities")?.toIntOrNull()?.and(4) != 4) return false
    if (!enabled || program == null || program.isHistorical) return true
    return resolveAgentThreadTitleStatus(program, enabled, row.status, row.attention)?.word == AgentThreadTitleStatus.Word.Working
}

@Composable private fun AgentBlockCard(
    block: AgentBlock,
    hostId: String,
    sessionHint: String?,
    reader: AgentThreadReader? = null,
    disclosureKey: String = "${block.recordID}:${block.kind}",
    directory: String? = null,
    copyText: String? = null,
) {
    val tokens = LocalTesseraTokens.current
    val artifactOpener = LocalArtifactOpener.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    val linkContext = androidx.compose.ui.platform.LocalContext.current
    val transcriptSelection = LocalAgentTranscriptSelection.current
    val openAgentLink: (String) -> Unit = { address ->
        if (transcriptSelection?.openLinkPath(address) == true) Unit
        else if (address.substringBefore(':').lowercase() in setOf("mailto", "tel")) agentOpenSystemLink(linkContext, address)
        else when (val route = com.bambouville.tessera.files.SelectedArtifactLinks.route(address, hostId, sessionHint, artifactOpener != null)) {
            is com.bambouville.tessera.files.SelectedArtifactLinkRoute.Page -> artifactOpener?.open(route.request)
            is com.bambouville.tessera.files.SelectedArtifactLinkRoute.Web -> artifactOpener?.open(route.request)
            else -> Unit
        }
    }
    val change = remember(block, hostId, sessionHint, directory) { block.artifactChange(hostId, sessionHint, directory) }
    var localExpanded by remember(block.recordID, block.body) { mutableStateOf(false) }
    val expanded = reader?.expandedBlocks?.get(disclosureKey) ?: localExpanded
    // Prose is the conversation itself.  It deliberately has no event card or
    // wire-derived heading: assistant turns read as a transcript and user turns
    // read as a compact right-aligned message bubble.
    if (block.kind == "shellCommand") {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp), horizontalAlignment = Alignment.End) {
            Column(Modifier.fillMaxWidth(0.8f).background(tokens.panelBg, RoundedCornerShape(11.dp))
                .border(1.dp, tokens.border, RoundedCornerShape(11.dp)).padding(11.dp)) {
                AgentShellCommandContent(block.command.orEmpty(), block.output, block.exitCode, block.outputTruncated,
                    expanded = expanded, onToggle = {
                        if (reader == null) localExpanded = !expanded
                        else if (expanded) reader.expandedBlocks.remove(disclosureKey) else reader.expandedBlocks[disclosureKey] = true
                    })
            }
        }
        return
    }
    if (block.kind == "text") {
        val isUser = block.role == "user"
        val reviewKind = remember(isUser, copyText, block.body) {
            if (isUser && copyText == block.body) AgentReviewPointer.kind(block.body) else null
        }
        val bubble = Modifier.background(tokens.accentSoft, RoundedCornerShape(11.dp))
            .border(1.dp, tokens.accent.copy(alpha = 0.35f), RoundedCornerShape(11.dp))
            .padding(11.dp)
        val gutter = 16.dp
        Column(
            Modifier.fillMaxWidth().padding(top = 4.dp, bottom = if (copyText == null) agentMessageCopyBottomGap else 0.dp),
            horizontalAlignment = if (isUser) Alignment.End else Alignment.Start,
        ) {
            Box(Modifier.padding(horizontal = gutter)) {
                if (reviewKind != null) {
                    AgentReviewPointerBubble(reviewKind, bubble)
                } else {
                    AgentTranscriptSelectionContainer {
                        TesseraMarkdownText(
                            source = block.body,
                            onLink = openAgentLink,
                            modifier = if (isUser) Modifier.fillMaxWidth(0.8f).then(bubble) else Modifier.fillMaxWidth(),
                        )
                    }
                }
            }
            val displayTime = block.displayTimeMillis
            if (copyText != null) {
                androidx.compose.ui.layout.Layout(
                    modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
                    content = {
                        displayTime?.let { Text(agentDisplayTime(it), style = TesseraType.rowMicro, color = tokens.fgDim) }
                        AgentMessageCopyButton(copyText, block.recordID ?: disclosureKey)
                    },
                ) { measurables, constraints ->
                    val width = constraints.maxWidth
                    val inset = gutter.roundToPx()
                    val glyphSlot = agentMessageCopyGlyphSlot.roundToPx()
                    val gap = if (displayTime != null) 4.dp.roundToPx() else 0
                    val time = if (displayTime != null) measurables.first().measure(
                        Constraints(maxWidth = (width - 2 * inset - glyphSlot - gap).coerceAtLeast(0),
                            maxHeight = constraints.maxHeight),
                    ) else null
                    val timeWidth = time?.width ?: 0
                    val glyphRowHeight = maxOf(glyphSlot, time?.height ?: 0)
                    // The footer owns the former bottom padding and gutters so
                    // the entire target fits within its measured layout.
                    val footerHeight = glyphRowHeight + agentMessageCopyBottomGap.roundToPx()
                    val targetWidth = agentMessageCopyTargetWidth.roundToPx().coerceAtMost(width)
                    val target = measurables.last().measure(Constraints.fixed(targetWidth, footerHeight))
                    layout(width, footerHeight) {
                        val timeStart = if (isUser) width - inset - timeWidth else inset
                        time?.placeRelative(timeStart, Alignment.CenterVertically.align(time.height, glyphRowHeight))
                        val glyphStart = if (isUser) timeStart - gap - glyphSlot else timeStart + timeWidth + gap
                        val targetStart = glyphStart + (glyphSlot - target.width) / 2
                        target.placeRelative(targetStart.coerceIn(0, width - target.width), 0)
                    }
                }
            } else if (displayTime != null) {
                Text(agentDisplayTime(displayTime), Modifier.padding(horizontal = gutter).padding(top = 4.dp),
                    style = TesseraType.rowMicro, color = tokens.fgDim)
            }
        }
        return
    }
    if (block.kind == "answeredQuestions" && block.answers.isNotEmpty()) {
        AgentAnsweredQuestionsCard(block)
        return
    }
    val toggle: () -> Unit = {
        if (reader == null) localExpanded = !expanded
        else if (expanded) reader.expandedBlocks.remove(disclosureKey) else reader.expandedBlocks[disclosureKey] = true
    }
    val collapsible = block.kind.lowercase() in setOf("thinking", "toolcall", "tool_call", "toolresult", "tool_result", "workflow", "workflowtasks", "subagent", "subagentgroup", "edit", "change", "diff", "compactsummary")
    if (collapsible) {
        // Activity reads as a quiet row ("Read FilesPanelView.swift",
        // "Edited main.kt +1 −1", "Thought"); its arguments, output or
        // reasoning open beneath it on a tap.
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
            Row(
                Modifier.fillMaxWidth()
                    .clickable(role = Role.Button, onClickLabel = stringResource(if (expanded) R.string.agent_center_collapse
                        else R.string.agent_center_details), onClick = toggle)
                    .testTag("agent-block-expand-${block.recordID}"),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                AgentActivityLine(block, Modifier.weight(1f))
                Icon(if (expanded) TesseraIcons.ChevronDown else TesseraIcons.ChevronRight, contentDescription = null,
                    Modifier.size(18.dp), tint = tokens.fgMuted)
            }
            if (expanded) {
                Column(Modifier.fillMaxWidth().padding(start = 30.dp, bottom = 8.dp)
                    .background(tokens.inputBg, RoundedCornerShape(12.dp)).padding(12.dp)) {
                    AgentTranscriptSelectionContainer {
                        if (block.kind == "subagentGroup" || block.kind == "compactSummary") {
                            TesseraMarkdownText(block.body, onLink = openAgentLink)
                        } else {
                            // Arguments, output and diffs are machine text.
                            Text(block.body, style = if (block.kind == "thinking") TesseraType.bodySmall else TesseraType.code,
                                color = if (block.kind == "thinking") tokens.fgMuted else tokens.fg)
                        }
                    }
                }
            }
            if (artifactOpener != null && change != null) {
                androidx.compose.material3.TextButton(
                    onClick = {
                        keyboardController?.hide()
                        focusManager.clearFocus(force = true)
                        artifactOpener.open(change)
                    },
                    modifier = Modifier.padding(start = 18.dp).heightIn(min = 48.dp).testTag("agent-edit-open-${block.recordID}"),
                ) { Text(stringResource(R.string.agent_center_open_as_tab)) }
            }
        }
        return
    }
    val semanticTitle = when (block.kind) {
        "completion" -> stringResource(R.string.agent_center_block_completed)
        "permission" -> stringResource(R.string.agent_center_block_permission)
        "question" -> stringResource(R.string.agent_center_block_question)
        "queuedMessage" -> stringResource(R.string.agent_center_block_queued_message)
        "systemEvent" -> stringResource(R.string.agent_center_block_system)
        // An action prompt's or an attachment's heading is its own.
        "attachment" -> block.title.takeUnless { it == AGENT_ATTACHMENT_PLACEHOLDER_TITLE }
            ?: stringResource(R.string.agent_center_block_attachment)
        else -> if (block.kind in AGENT_BLOCK_KINDS && block.kind != "unknown") block.title
            else stringResource(R.string.agent_center_block_unsupported)
    }
    val body = if (block.kind == "completion" && block.body == AGENT_COMPLETION_PLACEHOLDER_BODY) {
        stringResource(R.string.agent_center_finished)
    } else block.body
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp)
        .background(tokens.inputBg, RoundedCornerShape(12.dp)).padding(12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(semanticTitle, Modifier.weight(1f), style = TesseraType.section, color = tokens.fgMuted)
            block.displayTimeMillis?.let { displayTime ->
                Text(agentDisplayTime(displayTime), style = TesseraType.rowMicro, color = tokens.fgMuted)
            }
        }
        AgentTranscriptSelectionContainer {
            Text(body, Modifier.padding(top = 4.dp), style = TesseraType.bodySmall, color = tokens.fg)
        }
    }
}

@Composable
private fun AgentReviewPointerBubble(kind: AgentReviewPointer.Kind, modifier: Modifier) {
    // The copy button under the bubble still copies the whole pointer (copyText == block.body).
    Box(Modifier.fillMaxWidth(0.8f).wrapContentWidth(Alignment.End)) {
        AgentReviewPointerChip(kind, TesseraType.body, modifier)
    }
}

private val agentMessageCopyGlyphSlot = 16.dp
private val agentMessageCopyTargetWidth = 48.dp
private val agentMessageCopyBottomGap = 4.dp

@Composable private fun AgentMessageCopyButton(text: String, messageKey: String) {
    val tokens = LocalTesseraTokens.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val description = stringResource(R.string.agent_center_copy_message)
    val copiedDescription = stringResource(R.string.agent_center_copied)
    var copied by remember { mutableStateOf(false) }
    var resetFeedback by remember { mutableStateOf<Job?>(null) }
    // Compose would otherwise expand the short target symmetrically into the prose.
    val configuration = androidx.compose.ui.platform.LocalViewConfiguration.current
    val exactTouchBounds = remember(configuration) {
        object : androidx.compose.ui.platform.ViewConfiguration by configuration {
            override val minimumTouchTargetSize = androidx.compose.ui.unit.DpSize.Zero
        }
    }
    CompositionLocalProvider(androidx.compose.ui.platform.LocalViewConfiguration provides exactTouchBounds) {
        Box(
            Modifier.testTag("agent-message-copy-$messageKey")
                .semantics {
                    contentDescription = description
                    liveRegion = LiveRegionMode.Polite
                    if (copied) stateDescription = copiedDescription
                }
                .clickable(
                    interactionSource = null,
                    indication = null,
                    enabled = !LocalAgentCenterLocked.current,
                    role = Role.Button,
                ) {
                    val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return@clickable
                    clipboard.setPrimaryClip(ClipData.newPlainText("", text))
                    copied = true
                    resetFeedback?.cancel()
                    resetFeedback = scope.launch {
                        delay(1_500)
                        copied = false
                    }
                }
                .padding(bottom = agentMessageCopyBottomGap),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                if (copied) TesseraIcons.Check else TesseraIcons.Copy,
                contentDescription = null,
                modifier = Modifier.layout { measurable, constraints ->
                    val glyph = measurable.measure(constraints)
                    val slotHeight = agentMessageCopyGlyphSlot.roundToPx()
                    val targetWidth = agentMessageCopyTargetWidth.roundToPx()
                    // Keep the original glyph alignment at fractional densities.
                    val glyphTop = (slotHeight - targetWidth) / 2 + Alignment.CenterVertically.align(glyph.height, targetWidth)
                    layout(glyph.width, slotHeight) { glyph.placeRelative(0, glyphTop) }
                }.size(14.dp),
                tint = tokens.fgDim,
            )
        }
    }
}

/**
 * The person's answers in the agent's own question dialog (Codex request_user_input,
 * Claude's AskUserQuestion), on their side of the conversation like their messages:
 * each question, then what they chose and any note.
 */
@Composable private fun AgentAnsweredQuestionsCard(block: AgentBlock) {
    val tokens = LocalTesseraTokens.current
    val isUser = block.role == "user"
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        horizontalAlignment = if (isUser) Alignment.End else Alignment.Start,
    ) {
        AgentTranscriptSelectionContainer {
            Column(
                Modifier.then(if (isUser) Modifier.fillMaxWidth(0.8f) else Modifier.fillMaxWidth())
                    .background(tokens.accentSoft, RoundedCornerShape(11.dp))
                    .border(1.dp, tokens.accent.copy(alpha = 0.35f), RoundedCornerShape(11.dp))
                    .padding(12.dp)
                    .testTag("agent-answered-questions"),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(TesseraIcons.Check, contentDescription = null, Modifier.size(16.dp), tint = tokens.fgMuted)
                    Text(stringResource(R.string.agent_center_block_answered), Modifier.padding(start = 6.dp),
                        style = TesseraType.section, color = tokens.fgMuted)
                }
                block.answers.forEachIndexed { index, item ->
                    if (index > 0) TesseraHairline(Modifier.padding(vertical = 10.dp))
                    Column(Modifier.fillMaxWidth().padding(top = if (index == 0) 8.dp else 0.dp).semantics(mergeDescendants = true) {}) {
                        item.header?.let { Text(it, style = TesseraType.rowMicro, color = tokens.fgDim) }
                        Text(item.question, style = TesseraType.bodySmall, color = tokens.fgMuted)
                        item.answer?.let {
                            Text(it, Modifier.padding(top = 2.dp), style = TesseraType.body.copy(fontWeight = FontWeight.SemiBold), color = tokens.fg)
                        }
                        // A note without a choice is the whole answer.
                        item.note?.let {
                            Text(it, Modifier.padding(top = 2.dp), style = if (item.answer == null) TesseraType.body else TesseraType.bodySmall,
                                color = if (item.answer == null) tokens.fg else tokens.fgMuted)
                        }
                    }
                }
            }
        }
        block.displayTimeMillis?.let { displayTime ->
            Text(agentDisplayTime(displayTime), Modifier.padding(top = 4.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
        }
    }
}

/** Uses Android's document provider picker for local, cloud and removable files. */
@Composable internal fun rememberAgentAttachmentPicker(onResult: (List<String>) -> Unit): () -> Unit {
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        onResult(uris.map { it.toString() })
    }
    return { picker.launch(arrayOf("*/*")) }
}

/** The system photo picker grants access only to the selected images. */
@Composable internal fun rememberAgentPhotoPicker(
    onResult: (List<String>, suspend () -> List<String>, () -> Unit) -> Unit,
): () -> Unit {
    val context = LocalContext.current.applicationContext
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { uris ->
        // The presenter captures selection authority immediately and owns preparation
        // through upload completion, so leaving this composition cannot orphan a copy.
        val directory = java.io.File(context.cacheDir, "exports/agent-photos/${java.util.UUID.randomUUID()}")
        onResult(uris.map { it.toString() }, {
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                val jobContext = kotlin.coroutines.coroutineContext
                copyAgentPhotoAttachments(context, uris, directory) {
                    jobContext.ensureActive()
                }
            }
        }, { directory.deleteRecursively(); Unit })
    }
    return { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }
}

/** Internal so the hardware-keyboard composer can be exercised in Compose tests. */
@Composable internal fun Composer(
    draft: String,
    onDraftChange: (String) -> Unit,
    onSend: () -> Unit,
    onInterrupt: () -> Unit,
    onStartSpeech: () -> Unit,
    speechAvailable: Boolean = true,
    enabled: Boolean,
    onAttach: () -> Unit,
    onAttachPhoto: () -> Unit = onAttach,
    onQueue: (() -> Unit)?,
    sending: Boolean,
    uploading: Boolean,
    interruptible: @Composable () -> Boolean = { false },
    provider: String = "",
) {
    val canInterrupt = interruptible()
    val tokens = LocalTesseraTokens.current
    val configuration = LocalConfiguration.current
    val showSendShortcutHint = configuration.keyboard == Configuration.KEYBOARD_QWERTY &&
        configuration.hardKeyboardHidden == Configuration.HARDKEYBOARDHIDDEN_NO &&
        enabled && !uploading && !sending && draft.isSafeComposerDraft()
    val locked = LocalAgentCenterLocked.current
    var queueMenu by remember(locked) { mutableStateOf(false) }
    var attachmentMenu by remember(locked) { mutableStateOf(false) }
    // As Messages draws it: an attach button, then one rounded message field
    // with the microphone inside it, which becomes Send once there is text.
    Column(Modifier.fillMaxWidth().background(tokens.bg)) {
        Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 12.dp, top = 6.dp, bottom = 8.dp),
            verticalAlignment = Alignment.Bottom) {
        if (uploading) ComposerProgress(stringResource(R.string.agent_center_uploading_attachment), "agent-upload-progress")
        else Box {
            TesseraIconButton(TesseraIcons.Plus, stringResource(R.string.agent_center_add_attachment), { if (!locked) attachmentMenu = true },
                enabled = enabled && !sending, prominent = true, modifier = Modifier.testTag("agent-attach"))
            if (!locked) DropdownMenu(expanded = attachmentMenu, onDismissRequest = { attachmentMenu = false }) {
                DropdownMenuItem(text = { Text(stringResource(R.string.agent_center_attach_file)) }, onClick = {
                    attachmentMenu = false
                    onAttach()
                }, enabled = enabled && !sending, modifier = Modifier.testTag("agent-attach-file"))
                DropdownMenuItem(text = { Text(stringResource(R.string.agent_center_attach_photo)) }, onClick = {
                    attachmentMenu = false
                    onAttachPhoto()
                }, enabled = enabled && !sending, modifier = Modifier.testTag("agent-attach-photo"))
            }
        }
        Row(Modifier.weight(1f).heightIn(min = 48.dp).background(tokens.inputBgSoft, RoundedCornerShape(24.dp))
            .testTag("agent-composer-frame").padding(start = 16.dp), verticalAlignment = Alignment.Bottom) {
        Box(Modifier.weight(1f)) {
        BasicTextField(
            value = draft, onValueChange = onDraftChange,
            singleLine = false, maxLines = 5, enabled = enabled,
            textStyle = TesseraType.body.copy(color = tokens.fg), cursorBrush = SolidColor(tokens.fg),
            decorationBox = { field ->
                Box {
                    if (draft.isEmpty()) Text(stringResource(if (enabled) R.string.agent_center_composer_placeholder
                        else R.string.agent_center_composer_placeholder_disabled), style = TesseraType.body, color = tokens.fgDim)
                    field()
                }
            },
            modifier = Modifier.fillMaxWidth().padding(top = 13.dp, bottom = 13.dp)
                .testTag("agent-composer")
                .onPreviewKeyEvent { event ->
                    handleComposerSendShortcut(
                        isEnterKey = event.key == Key.Enter || event.key == Key.NumPadEnter,
                        isKeyDown = event.type == KeyEventType.KeyDown,
                        isRepeat = event.nativeKeyEvent.repeatCount > 0,
                        isCtrlPressed = event.isCtrlPressed,
                        isMetaPressed = event.isMetaPressed,
                        draft = draft,
                        enabled = enabled,
                        sending = sending,
                        uploading = uploading,
                        onSend = onSend,
                    )
                }
                .onKeyEvent { event ->
                if (event.type != KeyEventType.KeyDown) return@onKeyEvent false
                when {
                    // Escape only interrupts when the focused composer has no
                    // draft, making the destructive intent unambiguous.
                    event.key == Key.Escape && draft.isBlank() -> {
                        onInterrupt(); true
                    }
                    else -> false
                }
            },
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Default),
        )
        if (agentShellCommand(provider, draft) != null) {
            AgentShellCommandLabel(Modifier.align(Alignment.TopStart).testTag("agent-composer-shell-indicator"), compact = true)
        }
        }
        if (canInterrupt && draft.isNotBlank()) AgentComposerInterrupt(onInterrupt)
        if (sending) ComposerProgress(stringResource(R.string.agent_center_sending_message), "agent-send-progress")
        else Box {
            val sendDescription = stringResource(when {
                draft.isNotBlank() -> R.string.agent_center_send
                speechAvailable -> R.string.agent_center_dictate_message
                else -> R.string.agent_center_dictation_unavailable
            })
            val queueOptions = stringResource(R.string.agent_center_queue_options)
            Box(Modifier.size(48.dp)
                .testTag(if (draft.isBlank()) "agent-dictation" else "agent-send")
                .semantics { contentDescription = sendDescription }
                .combinedClickable(
                    enabled = enabled && !uploading && (if (draft.isBlank()) speechAvailable else draft.isSafeComposerDraft()),
                    role = Role.Button,
                    onLongClickLabel = if (onQueue != null && draft.isNotBlank()) queueOptions else null,
                    onLongClick = if (!locked && onQueue != null && draft.isNotBlank()) ({ queueMenu = true }) else null,
                    onClick = { if (draft.isBlank()) onStartSpeech() else onSend() },
                ), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center) {
                    val active = enabled && !uploading
                    if (draft.isBlank()) {
                        Icon(TesseraIcons.Microphone, contentDescription = null,
                            tint = if (active && speechAvailable) tokens.fgMuted else tokens.fgFaint,
                            modifier = Modifier.size(if (showSendShortcutHint) 20.dp else 22.dp))
                    } else {
                        // Send is the field's one filled control.
                        val sendable = active && draft.isSafeComposerDraft()
                        Box(Modifier.size(if (showSendShortcutHint) 26.dp else 32.dp)
                            .background(if (sendable) MaterialTheme.colorScheme.primary else tokens.fgFaint, CircleShape),
                            contentAlignment = Alignment.Center) {
                            Icon(TesseraIcons.ArrowUp, contentDescription = null,
                                tint = if (sendable) MaterialTheme.colorScheme.onPrimary else tokens.bg,
                                modifier = Modifier.size(if (showSendShortcutHint) 16.dp else 20.dp))
                        }
                    }
                    if (showSendShortcutHint) {
                        Text("Ctrl ↵", Modifier.clearAndSetSemantics { testTag = "agent-send-shortcut-hint" },
                            style = TesseraType.rowMicro, color = tokens.fgMuted)
                    }
                }
            }
            if (!locked) DropdownMenu(expanded = queueMenu, onDismissRequest = { queueMenu = false }) {
                DropdownMenuItem(text = { Text(stringResource(R.string.agent_center_queue_message)) }, onClick = {
                    queueMenu = false
                    if (enabled && !uploading && !sending && draft.isSafeComposerDraft()) onQueue?.invoke()
                })
            }
        }
        if (canInterrupt && draft.isBlank()) AgentComposerInterrupt(onInterrupt)
        }
        }
        if (draft.any { (it.code < 32 && it != '\n') || it.code == 127 }) {
            Text(stringResource(R.string.agent_center_control_key_paste), Modifier.padding(start = 16.dp, end = 16.dp, bottom = 6.dp),
                style = TesseraType.rowMicro, color = tokens.fgMuted)
        }
    }
}

@Composable private fun AgentComposerInterrupt(onInterrupt: () -> Unit) {
    val tokens = LocalTesseraTokens.current
    val description = stringResource(R.string.agent_center_interrupt)
    Box(Modifier.size(48.dp).testTag("agent-interrupt")
        .semantics { contentDescription = description }
        .clickable(role = Role.Button, onClick = onInterrupt), contentAlignment = Alignment.Center) {
        Box(Modifier.size(30.dp).background(tokens.fg, CircleShape), contentAlignment = Alignment.Center) {
            Box(Modifier.size(10.dp).background(tokens.panelBg))
        }
    }
}

@Composable private fun ComposerProgress(label: String, tag: String) {
    val tokens = LocalTesseraTokens.current
    Box(Modifier.size(48.dp).testTag(tag).semantics {
        contentDescription = label
        liveRegion = LiveRegionMode.Polite
    }, contentAlignment = Alignment.Center) {
        CircularProgressIndicator(Modifier.size(20.dp), color = tokens.fgMuted, strokeWidth = 2.dp)
    }
}

private fun String.isSafeComposerDraft(): Boolean = isNotBlank() && none { (it.code < 32 && it != '\n') || it.code == 127 }

/** Return true for every command-Enter in the composer, including drafts that cannot send. */
internal fun handleComposerSendShortcut(
    isEnterKey: Boolean,
    isKeyDown: Boolean,
    isRepeat: Boolean,
    isCtrlPressed: Boolean,
    isMetaPressed: Boolean,
    draft: String,
    enabled: Boolean,
    sending: Boolean,
    uploading: Boolean,
    onSend: () -> Unit,
): Boolean {
    if (!isEnterKey || !isKeyDown || (!isCtrlPressed && !isMetaPressed)) return false
    if (!isRepeat && enabled && !uploading && !sending && draft.isSafeComposerDraft()) onSend()
    return true
}

@Composable
@OptIn(ExperimentalMaterial3Api::class)
internal fun AgentSpawnSheet(
    kind: AgentLaunchKind,
    captureProtectionEnabled: Boolean = true,
    onDismiss: () -> Unit,
    selected: AgentThreadDetail?,
    onLaunchRequested: ((AgentLaunchRequest) -> Unit)?,
) {
    val target = selected?.launchTargetOrNull()
    val providerIDs = selected?.launchProviderIDs(kind).orEmpty()
    var providerID by remember(kind, selected?.row?.key, providerIDs) {
        mutableStateOf(providerIDs.firstOrNull().orEmpty())
    }
    var draft by remember(kind, selected?.row?.key, target?.provenDirectories) {
        mutableStateOf(AgentLaunchDraft(
            directory = target?.provenDirectories?.firstOrNull().orEmpty(),
            placement = if (kind == AgentLaunchKind.Fork) AgentLaunchPlacement.SplitRight else AgentLaunchPlacement.NewWindow,
        ))
    }
    val capable = providerID in providerIDs
    val request = draft.toRequestOrNull(kind, providerID, target)
    val executable = capable && onLaunchRequested != null && request != null
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        properties = androidx.compose.material3.ModalBottomSheetProperties(securePolicy = if (captureProtectionEnabled) androidx.compose.ui.window.SecureFlagPolicy.SecureOn else androidx.compose.ui.window.SecureFlagPolicy.Inherit),
        sheetState = sheetState,
        modifier = Modifier.imePadding(),
    ) {
        Column(
            Modifier.fillMaxWidth().imePadding().padding(horizontal = 18.dp).padding(bottom = 18.dp),
        ) {
            Text(stringResource(if (kind == AgentLaunchKind.Fork) R.string.agent_center_fork_agent else R.string.agent_center_spawn_agent),
                style = TesseraType.sheet)
            // The form takes whatever height the sheet has left once the
            // keyboard and the action row are placed, so "cancel" and
            // "spawn" stay reachable on a phone while a field is focused.
            Column(
                Modifier.weight(1f, fill = false).heightIn(max = 520.dp).verticalScroll(rememberScrollState()).padding(top = 14.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                if (!capable || target == null) {
                    Text(stringResource(if (kind == AgentLaunchKind.Fork) R.string.agent_center_fork_unadvertised
                        else R.string.agent_center_spawn_unadvertised), style = TesseraType.body)
                } else {
                    TesseraKicker(stringResource(R.string.agent_center_launch_provider))
                    TesseraSegmented(
                        providerIDs.map(::launchProviderLabel),
                        providerIDs.indexOf(providerID).coerceAtLeast(0),
                        onSelect = { index -> providerID = providerIDs[index] },
                    )
                    Text(stringResource(R.string.agent_center_launch_target, target.hostLabel, target.tmuxSession ?: "tmux"), style = TesseraType.bodySmall)
                    TesseraTextField(draft.task, { draft = draft.copy(task = it) }, label = stringResource(R.string.agent_center_launch_task),
                        placeholder = stringResource(R.string.agent_center_launch_task_placeholder), singleLine = false, inputTestTag = "agent-launch-task")
                    TesseraTextField(draft.name, { draft = draft.copy(name = it) }, label = stringResource(R.string.agent_center_launch_name),
                        placeholder = stringResource(R.string.agent_center_launch_name_placeholder), inputTestTag = "agent-launch-name")
                    TesseraKicker(stringResource(R.string.agent_center_launch_directory))
                    // Choices are the only just-proven paths this route may
                    // launch in.  Typing is retained for accessibility/paste,
                    // but it must exactly match one of those live proofs.
                    // A choice, not an action: radio rows, so Spawn stays the
                    // sheet's one filled button.
                    target.provenDirectories.forEach { directory ->
                        val chosen = draft.directory.trim() == directory
                        Row(
                            Modifier.fillMaxWidth().heightIn(min = 48.dp)
                                .selectable(selected = chosen, role = Role.RadioButton) { draft = draft.copy(directory = directory) }
                                .testTag("agent-launch-directory-choice"),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(selected = chosen, onClick = null)
                            Text(directory, Modifier.padding(start = 12.dp), style = TesseraType.code, color = LocalTesseraTokens.current.fg,
                                maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
                        }
                    }
                    val directoryIsProven = draft.directory.trim() in target.provenDirectories && validProvenDirectory(draft.directory.trim())
                    TesseraTextField(
                        draft.directory,
                        { draft = draft.copy(directory = it.take(2_048)) },
                        label = stringResource(R.string.agent_center_launch_directory),
                        placeholder = stringResource(R.string.agent_center_launch_directory_placeholder),
                        supporting = stringResource(if (directoryIsProven) R.string.agent_center_launch_directory_proven
                            else R.string.agent_center_launch_directory_must_match),
                        inputTestTag = "agent-launch-directory",
                        isError = draft.directory.isNotBlank() && !directoryIsProven,
                    )
                    TesseraKicker(stringResource(R.string.agent_center_launch_placement))
                    TesseraSegmented(listOf(
                        stringResource(R.string.agent_center_launch_new_window),
                        stringResource(R.string.agent_center_launch_split_right),
                        stringResource(R.string.agent_center_launch_split_down),
                    ), draft.placement.ordinal, { index ->
                        draft = draft.copy(placement = AgentLaunchPlacement.entries[index])
                    })
                    if (draft.placement != AgentLaunchPlacement.NewWindow) {
                        val unavailable = stringResource(R.string.agent_center_unavailable)
                        Text(stringResource(R.string.agent_center_launch_split_target, target.windowID ?: unavailable, target.paneID ?: unavailable),
                            style = TesseraType.bodySmall)
                    }
                    TesseraKicker(stringResource(R.string.agent_center_launch_isolation))
                    TesseraSegmented(listOf(
                        stringResource(R.string.agent_center_launch_current_worktree),
                        stringResource(R.string.agent_center_launch_new_worktree),
                    ), if (draft.newWorktree) 1 else 0, { index ->
                        draft = draft.copy(newWorktree = index == 1)
                    })
                    // The placeholder is an example branch name, not prose.
                    if (draft.newWorktree) TesseraTextField(draft.branch, { draft = draft.copy(branch = it) },
                        label = stringResource(R.string.agent_center_launch_branch), placeholder = "feature/agent-task", inputTestTag = "agent-launch-branch")
                    if (onLaunchRequested == null) Text(stringResource(R.string.agent_center_launch_unavailable), style = TesseraType.bodySmall)
                }
            }
            Row(
                Modifier.fillMaxWidth().padding(top = 16.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
            ) {
                TesseraButton(stringResource(R.string.agent_center_launch_cancel), onDismiss, compact = true)
                TesseraButton(stringResource(if (kind == AgentLaunchKind.Fork) R.string.agent_center_launch_fork else R.string.agent_center_launch_spawn), {
                    request?.let { onLaunchRequested?.invoke(it); onDismiss() }
                }, style = TesseraButtonStyle.Primary, compact = true, enabled = executable)
            }
        }
    }
}

/** Spawn is a route capability: it is not limited to the provider of the selected transcript. */
internal fun AgentThreadDetail.launchProviderIDs(kind: AgentLaunchKind): List<String> = when (kind) {
    AgentLaunchKind.Spawn -> if (row.spawnAvailable && launchTargetOrNull() != null) listOf("claude", "codex") else emptyList()
    AgentLaunchKind.Fork -> if (row.forkAvailable && row.providerID == "claude" && launchTargetOrNull() != null) listOf("claude") else emptyList()
}

internal fun launchProviderLabel(id: String): String = when (id) {
    "claude" -> "Claude"
    "codex" -> "Codex"
    else -> id
}

private fun Key.promptOptionIndexOrNull(): Int? = when (this) {
    Key.One -> 0
    Key.Two -> 1
    Key.Three -> 2
    Key.Four -> 3
    Key.Five -> 4
    Key.Six -> 5
    Key.Seven -> 6
    Key.Eight -> 7
    Key.Nine -> 8
    else -> null
}

/** Resolve once for the bar and info, with no stale glyph during a new lookup. */
@Composable
private fun rememberAgentChangesetLocations(detail: AgentThreadDetail): List<ChangesetLocation> {
    val access = LocalChangesetAccess.current
    val directories = remember(detail.changes, detail.provenDirectories) {
        agentChangesetDirectories(detail.changes.mapNotNull { it.path }, detail.provenDirectories)
    }
    var locations by remember(access, detail.row.hostID, detail.row.key, directories) { mutableStateOf(emptyList<ChangesetLocation>()) }
    var lastLookupEdits by remember(access, detail.row.hostID, detail.row.key) { mutableStateOf<List<AgentBlock>?>(null) }
    LaunchedEffect(access, detail.row.hostID, detail.row.key, directories, detail.changes) {
        access?.availability(detail.row.hostID)?.collectLatest { opportunity ->
            if (opportunity == null) return@collectLatest
            // Let a burst of edits share one worktree count while keeping its current badge.
            if (lastLookupEdits?.let { it != detail.changes } == true) kotlinx.coroutines.delay(250)
            lastLookupEdits = detail.changes
            val answered = mutableSetOf<String>()
            kotlinx.coroutines.coroutineScope {
                directories.forEach { directory ->
                    launch {
                        access.locateUpdates(detail.row.hostID, directory).collect { found ->
                            if (found != null) {
                                answered += found.directoryToken
                                val existing = locations.firstOrNull { it.directoryToken == found.directoryToken }
                                val next = found.keepingKnownCount(existing)
                                locations = if (existing == null) locations + next else locations.map { if (it.directoryToken == found.directoryToken) next else it }
                            }
                        }
                    }
                }
            }
            locations = locations.filter { it.directoryToken in answered }
        }
    }
    return locations
}

internal fun agentChangesetDirectories(paths: List<String>, provenDirectories: List<String>): List<String> =
    paths.mapNotNull { path ->
        if (path.isBlank() || path.contains('\u0000') || path.startsWith('~')) null
        else if (path.startsWith('/')) path.substringBeforeLast('/').ifEmpty { "/" }
        else provenDirectories.singleOrNull()?.takeIf { it.startsWith('/') && !it.contains('\u0000') }
            ?.let { "$it/${path.substringBeforeLast('/', "")}" }
    }.distinct().sorted()

@Composable private fun AgentShellCommandLabel(modifier: Modifier = Modifier, compact: Boolean = false) {
    val tokens = LocalTesseraTokens.current
    val label = stringResource(R.string.agent_center_shell_command)
    val style = androidx.compose.material3.MaterialTheme.typography.labelSmall
    Row(modifier.semantics(mergeDescendants = true) { contentDescription = label },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Icon(TesseraIcons.Terminal, null, Modifier.size(if (compact) 10.dp else 12.dp), tint = tokens.fgMuted)
        Text(label, Modifier.clearAndSetSemantics {}, style = style, color = tokens.fgMuted, maxLines = 1)
    }
}

@Composable private fun AgentShellCommandContent(command: String, output: String? = null, exitCode: Int? = null,
    truncated: Boolean = false, expanded: Boolean = false, onToggle: () -> Unit = {}) {
    val tokens = LocalTesseraTokens.current
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        AgentShellCommandLabel()
        AgentTranscriptSelectionContainer {
            Text(command, style = TesseraType.code, color = tokens.fg)
        }
        if (!output.isNullOrEmpty()) {
            AgentTranscriptSelectionContainer {
                Text(output + if (truncated) "\n…" else "", style = TesseraType.code,
                    color = tokens.fgMuted, maxLines = if (expanded) Int.MAX_VALUE else 4, overflow = TextOverflow.Ellipsis)
            }
            // Mirrors iOS: short output shows whole; offer details whenever 4 lines may cut it.
            if (truncated || output.encodeToByteArray().size > 120 || output.split('\n').size > 4) TesseraButton(
                stringResource(if (expanded) R.string.agent_center_collapse else R.string.agent_center_details), onToggle,
                compact = true, modifier = Modifier.heightIn(min = 48.dp))
        }
        if (exitCode != null && exitCode != 0) Text(stringResource(R.string.agent_center_shell_exit, exitCode), style = TesseraType.rowMicro, color = tokens.fgMuted)
    }
}
