package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.design.ChangesetReviewDelivery

import android.content.ClipData
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.*
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun ChangesetTabScreen(store: ArtifactsUiStore, tab: SharedArtifactTab, onBack: () -> Unit, modifier: Modifier, commands: ArtifactTabCommands?,
    revision: Long = 0, onOpenTab: (String) -> Unit = {}, onReleaseFocus: () -> Unit = {}) {
    var topBarHeight by remember(tab.id) { mutableIntStateOf(0) }
    val density = androidx.compose.ui.platform.LocalDensity.current
    val current = key(tab.id) {
        produceState<ChangesetReviewController?>(null) { value = store.reviewController(tab.id) }.value
    }
    var editing by remember(tab.id) { mutableStateOf<androidx.compose.ui.text.input.TextFieldValue?>(null) }
    val keyboard = androidx.compose.ui.platform.LocalSoftwareKeyboardController.current
    val endEditing: () -> Unit = { editing = null; keyboard?.hide(); onReleaseFocus() }
    val submitter = rememberArtifactOpenSubmitter(store, ArtifactOpenPlacement.Navigate(tab.id)) { id ->
        endEditing(); if (id != tab.id) onOpenTab(id)
    }
    val editAddress: () -> Unit = {
        val currentEdit = editing
        editing = currentEdit?.copy(selection = androidx.compose.ui.text.TextRange(0, currentEdit.text.length))
            ?: artifactAddressEditValue(artifactAddressText(tab))
    }
    val back: () -> Unit = { if (editing != null) endEditing() else if (current?.back() != true) onBack() }
    BackHandler(editing != null, onBack = endEditing)
    if (current == null) Box(modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
    else {
        if (commands != null) {
            SideEffect { commands.bind(tab.id, ArtifactTabActions(reload = current::retry, back = back, editAddress = editAddress)) }
            DisposableEffect(tab.id) { onDispose { commands.unbind(tab.id) } }
        }
        // A different controller is a different review: give it a fresh subtree
        // so no frame renders it with the previous controller's collected state,
        // restoration flag or list position.
        // The exec route counts: a change set opened from an agent is live with no Files channel.
        val live = remember(store, tab.hostId, revision) { store.hasLiveSession(tab.hostId) }
        Box(modifier.fillMaxSize()) { key(current) {
            ChangesetReviewScreen(current, tab.hostLabel, back, Modifier.fillMaxSize(),
                close = { store.close(tab.id); onBack() }, pin = { store.setPinned(tab.id, !tab.pinned) },
                addressEditing = editing != null, onTopBarHeightChanged = { topBarHeight = it }, browserTitle = {
                    ArtifactAddressBar(tab, artifactAddressText(tab), live, editing,
                        onEdit = { editing = it }, onCancel = { endEditing() },
                        onSubmit = { submitter.submit(it, tab.hostId) },
                        freshness = stringResource(if (live) R.string.artifacts_badge_live else R.string.artifacts_offline))
                }, browserFootnote = {
                    Text(artifactMessageText(artifactOpenedFrom(tab.origin)), Modifier.padding(16.dp).testTag("artifacts-tab-menu-footnote"),
                        color = LocalTesseraTokens.current.fgDim, style = TesseraType.rowMicro)
                }) }
            if (editing != null && topBarHeight > 0) Box(Modifier.fillMaxSize().imePadding().padding(top = with(density) { topBarHeight.toDp() })) {
                ArtifactAddressSuggestions(store, tab, revision, editing?.text.orEmpty(), submitter, endEditing)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChangesetReviewScreen(controller: ChangesetReviewController, hostLabel: String, onBack: () -> Unit, modifier: Modifier = Modifier,
    close: (() -> Unit)? = null, pin: (() -> Unit)? = null,
    addressEditing: Boolean = false, onTopBarHeightChanged: (Int) -> Unit = {}, browserTitle: (@Composable () -> Unit)? = null, browserFootnote: (@Composable () -> Unit)? = null) {
    val state by controller.state.collectAsStateWithLifecycle()
    val tokens = LocalTesseraTokens.current
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    val access = LocalChangesetAccess.current
    var menu by remember { mutableStateOf(false) }
    var trees by remember { mutableStateOf(false) }
    var agents by remember { mutableStateOf(false) }
    var branches by remember { mutableStateOf(false) }
    var preview by remember { mutableStateOf<ChangesetSubmission?>(null) }
    var previewText by remember(preview?.document, preview?.overallDraft) { mutableStateOf<String?>(null) }
    var previewFailure by remember(preview?.document, preview?.overallDraft) { mutableStateOf<Int?>(null) }
    var composerFocused by remember(controller) { mutableStateOf(false) }
    val windowHeight = reviewWindowHeightDp()
    val compactPhone = reviewCompactPhone(LocalConfiguration.current.smallestScreenWidthDp, windowHeight)
    val reviewFocus = remember { FocusRequester() }
    LaunchedEffect(controller, state.composer, preview, trees, agents, branches, addressEditing) {
        if (!addressEditing && !state.composer && preview == null && !trees && !agents && !branches) runCatching { reviewFocus.requestFocus() }
    }
    val locked = LocalArtifactsLocked.current
    val back: () -> Unit = if (browserTitle != null) onBack else { { if (!controller.back()) onBack() } }
    BackHandler(onBack = back)
    LaunchedEffect(locked) { if (locked) { menu = false; trees = false; agents = false; branches = false; preview = null; composerFocused = false } }
    LaunchedEffect(state.agentCenter) { if (!state.agentCenter) { preview = null; agents = false } }
    LaunchedEffect(state.probe?.fingerprint, state.reconcilingReview, state.error, state.deliveryPending) {
        val open = preview
        if (open != null && state.canPrepareReview && !state.deliveryPending && open.fingerprint != state.probe?.fingerprint) {
            preview = controller.submission()?.copy(recipientId = open.recipientId)
        }
    }
    LaunchedEffect(preview?.document, preview?.overallDraft) {
        previewText = null; previewFailure = null
        preview?.let { submission ->
            try {
                val result = controller.reviewPreview(submission)
                previewText = result.text
                previewFailure = changesetPreviewFailure(result.failure)
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
              catch (_: Exception) { previewFailure = R.string.document_review_failed }
        }
    }
    fun copy(text: String) { scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("review", text))) } }
    val snackbar = remember { SnackbarHostState() }
    val sentMessage = stringResource(R.string.review_sent)
    BoxWithConstraints(modifier.fillMaxSize().background(tokens.bg).testTag("changeset-review")) {
        val phone = maxWidth < 700.dp
        val splitAllowed = maxWidth >= 720.dp
        val split = state.split && splitAllowed
        val wide = !phone && !compactPhone
        val inlineComposer = wide && !reviewShortWindow(windowHeight)
        val shortWide = wide && !inlineComposer
        val collapseChrome = reviewCollapsesChrome(compactPhone || shortWide, composerFocused) && !addressEditing
        val fileTree = if (wide) remember(state.summaries) { changesetFileTree(state.summaries) } else null
        val treeList = if (wide) rememberLazyListState() else null
        var collapsedFolders by remember { mutableStateOf(emptySet<String>()) }
        var showFiles by remember { mutableStateOf(true) }
        var showComments by remember { mutableStateOf(false) }
        var focusedComment by remember { mutableStateOf<String?>(null) }
        var commentFocusRevision by remember { mutableIntStateOf(0) }
        val commentsVisible = wide && showComments && state.agentCenter && !locked
        val sideBySidePanels = maxWidth >= 1024.dp
        val showList = state.file == null || if (wide) showFiles && (sideBySidePanels || !commentsVisible) else !phone && !split
        val selectedPath = state.file
        val visibleTree = remember(fileTree, collapsedFolders) { fileTree?.visibleRows(collapsedFolders) }
        var treePositioned by remember(treeList) { mutableStateOf(false) }
        var revealSelection by remember(treeList, selectedPath) { mutableStateOf(selectedPath != null) }
        val flatFileIndices = if (wide) remember(state.summaries) {
            state.summaries.withIndex().associate { it.value.id to it.index }
        } else emptyMap()
        val currentFlatIndices by rememberUpdatedState(flatFileIndices)
        // Observe row changes only while a selection or the saved position is still pending.
        if (treeList != null && (revealSelection || !treePositioned)) {
            val path = selectedPath ?: state.summaries.getOrNull(state.listRow)?.path
            val complete = state.probe?.fingerprint?.complete == true
            LaunchedEffect(treeList, path, visibleTree, showList, state.page, complete) {
                if (state.page != ChangesetPage.Ready || visibleTree == null) return@LaunchedEffect
                val expanded = collapsedFolders - fileTree?.ancestors(path).orEmpty().toSet()
                if (expanded != collapsedFolders) {
                    collapsedFolders = expanded
                    return@LaunchedEffect
                }
                if (!showList) return@LaunchedEffect
                val index = visibleTree.indexOfFirst { it is ChangesetTreeRow.File && it.summary.path == path }
                if (index >= 0) {
                    if (treeList.layoutInfo.visibleItemsInfo.none { it.key == visibleTree[index].key })
                        treeList.scrollToItem(index)
                    revealSelection = false
                }
                // A later page may still contain the saved file.
                if (index >= 0 || complete) treePositioned = true
            }
        }
        if (treeList != null && showList && treePositioned) LaunchedEffect(treeList) {
            snapshotFlow { treeList.layoutInfo.visibleItemsInfo.firstNotNullOfOrNull { currentFlatIndices[it.key] } }
                .collect { index -> if (index != null) controller.listPosition(index) }
        }
        val wrap = state.wrap ?: phone
        val pickBranch = {
            controller.loadBranches()
            branches = true
        }
        val openTree: ((ChangesetBytes) -> Unit)? = access?.let { connection ->
            { path -> connection.open(controller.host, changesetDirectoryToken(path.bytes)) }
        }
        val source: @Composable (Modifier, Boolean) -> Unit = { sourceModifier, compact ->
            ChangesetSourceControl(state, controller.root, sourceModifier, compact,
                onExpand = {
                    if (state.canChooseComparison && !state.branchesLoaded) controller.loadBranches(reportFailure = false)
                },
                onCompare = controller::compare, onBranches = pickBranch, onTree = openTree, onAllTrees = { trees = true })
        }
        // Read from the BoxWithConstraints scope; the column's scope hides it.
        val composerMaxHeight = maxHeight * reviewComposerHeightFraction(compactPhone || shortWide)
        Column(Modifier.fillMaxSize().imePadding().onPreviewKeyEvent { event ->
            if (locked || event.type != KeyEventType.KeyDown) false else {
                val native = event.nativeKeyEvent
                val action = artifactChangesetKey(native.keyCode, state.composer || preview != null || agents || branches,
                    native.isCtrlPressed || native.isAltPressed || native.isMetaPressed || native.isShiftPressed, addressEditing,
                    control = native.isCtrlPressed && !native.isAltPressed && !native.isMetaPressed && !native.isShiftPressed)
                if (action == null) false else { controller.key(action, splitAllowed, fileTree); true }
            }
        }.focusRequester(reviewFocus).focusable()) {
            if (!collapseChrome) {
            TopAppBar(
                title = {
                    if (browserTitle != null) browserTitle() else Column {
                        Text(state.file?.text?.substringAfterLast('/') ?: controller.root.text.substringAfterLast('/'), color = tokens.fg,
                            style = TesseraType.rowTitle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(if (state.file == null || wide) hostLabel
                            else stringResource(R.string.changeset_position, state.index + 1, state.summaries.size), color = tokens.fgDim, style = TesseraType.rowMicro)
                    }
                },
                navigationIcon = { ReviewIconButton(TesseraIcons.ChevronLeft, R.string.changeset_back, "changeset-back", back) },
                actions = {
                    ReviewIconButton(TesseraIcons.Refresh, R.string.artifacts_refresh, "changeset-refresh", controller::retry)
                    Box {
                    ReviewIconButton(TesseraIcons.MoreVertical, R.string.changeset_more, "changeset-more", { menu = true })
                    DropdownMenu(menu && !locked, { menu = false }) {
                        if (!wide && state.file != null) DropdownMenuItem(text = { Text(stringResource(R.string.changeset_viewed)) },
                            trailingIcon = { if (state.file in state.viewed) Icon(TesseraIcons.Check, null) },
                            onClick = { controller.viewed(); menu = false }, modifier = Modifier.testTag("changeset-viewed"))
                        if (!wide) DropdownMenuItem(text = { Text(stringResource(R.string.changeset_wrap)) },
                            trailingIcon = { if (wrap) Icon(TesseraIcons.Check, null) }, onClick = { controller.wrap(phone); menu = false })
                        if (!wide) DropdownMenuItem(text = { Text(stringResource(if (state.full) R.string.changeset_changes else R.string.changeset_full)) },
                            enabled = state.file != null && (state.full || state.file !in state.fullUnavailable), onClick = { controller.full(); menu = false })
                        if (!wide && splitAllowed) DropdownMenuItem(
                            text = { Text(stringResource(if (split) R.string.changeset_unified else R.string.changeset_split)) },
                            onClick = { controller.split(true); menu = false })
                        if (state.compareRef == null && state.probe?.list?.canCompare == true) DropdownMenuItem(
                            text = { Text(stringResource(R.string.changeset_compare)) },
                            onClick = { controller.loadBranches(); branches = true; menu = false }, modifier = Modifier.testTag("changeset-menu-compare"))
                        DropdownMenuItem(text = { Text(stringResource(R.string.changeset_worktrees)) }, onClick = { trees = true; menu = false })
                        if (!wide || state.file == null) DropdownMenuItem(text = { Text(stringResource(R.string.changeset_copy_path)) }, onClick = { copy(controller.root.text + (state.file?.text?.let { "/$it" } ?: "")); menu = false })
                        DropdownMenuItem(text = { Text(stringResource(R.string.changeset_retry)) }, onClick = { controller.retry(); menu = false })
                        pin?.let { DropdownMenuItem(text = { Text(stringResource(R.string.artifacts_pin_tab)) }, onClick = { it(); menu = false }) }
                        close?.let { DropdownMenuItem(text = { Text(stringResource(R.string.artifacts_close_tab)) }, onClick = it) }
                        browserFootnote?.let { HorizontalDivider(); it() }
                    }
                    }
                },
                windowInsets = WindowInsets(0, 0, 0, 0),
                colors = TopAppBarDefaults.topAppBarColors(containerColor = tokens.panelBg, titleContentColor = tokens.fg,
                    navigationIconContentColor = tokens.fgMuted, actionIconContentColor = tokens.fgMuted),
                modifier = Modifier.onSizeChanged { onTopBarHeightChanged(it.height) }.testTag("changeset-top-bar"),
            )
            HorizontalDivider(color = tokens.border)
            }
            if (fileTree != null && !collapseChrome) ChangesetWideToolbar(state, controller, fileTree, showList, {
                showFiles = !showList
                if (showFiles && !sideBySidePanels) showComments = false
            }, splitAllowed, split, wrap, commentsVisible, {
                showComments = !showComments
                focusedComment = null
            }, send = { preview = controller.submission() }, source = { source(it, false) })
            else {
                source(Modifier.fillMaxWidth().background(tokens.panelBg), true)
                TesseraHairline()
            }
            if (state.branchNotice) Text(stringResource(R.string.changeset_branch_changed), Modifier.padding(horizontal = 12.dp), color = tokens.fgDim, style = TesseraType.rowMicro)
            if (state.changedFiles > 0) Text(pluralStringResource(R.plurals.changeset_live, state.changedFiles, state.changedFiles), Modifier.padding(horizontal = 12.dp), color = tokens.fgDim, style = TesseraType.rowMicro)
            if (state.deliveryUnconfirmed) Text(stringResource(R.string.changeset_delivery_unconfirmed), Modifier.padding(12.dp), color = tokens.fgMuted, style = TesseraType.bodySmall)
            if (preview == null) state.deliveryRefusal?.let { refusal ->
                ReviewRefusalNotice("changeset", refusal, Modifier.padding(horizontal = 16.dp), dismiss = controller::dismissRefusal)
            }
            if (state.error && state.page != ChangesetPage.Failed) Row(Modifier.fillMaxWidth().testTag("changeset-read-error"), verticalAlignment = Alignment.CenterVertically) {
                // Says what is wrong (timeout, no Git, old Git, too many changes) where it can tell.
                Text(stringResource(changesetReadProblemText(state.readProblem), hostLabel), Modifier.weight(1f).padding(16.dp), style = TesseraType.bodySmall, color = tokens.fgMuted)
                TextButton(controller::retry, Modifier.heightIn(min = 48.dp).testTag("changeset-retry")) { Text(stringResource(R.string.changeset_retry)) }
            }
            if (state.probe?.list?.complete == false) Text(stringResource(R.string.changeset_list_limited), Modifier.padding(12.dp), color = tokens.fgMuted, style = TesseraType.rowMicro)
            if (inlineComposer && state.file == null && state.composer && state.agentCenter && !locked) {
                ChangesetInlineComposer(controller, state, state.selection,
                    Modifier.padding(8.dp).heightIn(max = minOf(composerMaxHeight, 340.dp)))
            }
            Row(Modifier.fillMaxWidth().weight(1f)) {
                if (showList) {
                    ChangesetFileList(controller, state, if (phone || state.file == null) Modifier.weight(1f) else Modifier.width(if (wide) 248.dp else 280.dp),
                        pickBranch, { trees = true }, hostLabel,
                        treeRows = visibleTree, treeList = treeList, collapsedFolders = collapsedFolders,
                        toggleFolder = { folder ->
                            collapsedFolders = if (folder in collapsedFolders) collapsedFolders - folder else collapsedFolders + folder
                        })
                    if (wide && state.file != null) Box(Modifier.width(1.dp).fillMaxHeight().background(tokens.border))
                }
                if (state.file != null) {
                    Column(Modifier.weight(1f).fillMaxHeight()) {
                        if (fileTree != null) ChangesetWideFileHeader(state, controller, fileTree, ::copy)
                        ChangesetDiff(controller, state, split, wrap, Modifier.weight(1f), wide = wide, inlineComposer = inlineComposer,
                            onDraftClick = { id ->
                                focusedComment = id
                                commentFocusRevision++
                                showComments = true
                            })
                        if (wide && state.current?.nextOffset != null) Text(stringResource(R.string.changeset_more_remain),
                            Modifier.padding(horizontal = 16.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
                    }
                }
                if (commentsVisible) {
                    Box(Modifier.width(1.dp).fillMaxHeight().background(tokens.border))
                    ChangesetComments(state, controller, focusedComment, commentFocusRevision, Modifier.width(280.dp),
                        picker = { agents = true }, send = { preview = controller.submission() })
                }
            }
            val showsSteppers = state.file != null && state.showsNavigation
            val sendsFromBar = state.agentCenter && !state.composer
            if (!wide) {
                if (state.current?.nextOffset != null) Text(stringResource(R.string.changeset_more_remain),
                    Modifier.padding(horizontal = 16.dp), style = TesseraType.rowMicro, color = tokens.fgDim)
                // One bar under the thumb (changeset-review B3): files ‹ n of m › and Send. Change
                // stepping stays on the keyboard: most files hold one change, so phone ↑ ↓ buttons
                // repeated ‹ ›. The agent is chosen in the send sheet, so a phone on its side keeps its diff.
                if (showsSteppers || sendsFromBar) {
                    TesseraHairline()
                    Row(Modifier.fillMaxWidth().background(tokens.panelBg).padding(horizontal = 4.dp).heightIn(min = 56.dp)
                        .testTag("changeset-navigation"), verticalAlignment = Alignment.CenterVertically) {
                        if (showsSteppers) {
                            ReviewIconButton(TesseraIcons.ChevronLeft, R.string.changeset_previous_file, "changeset-previous-file", { controller.stepFile(false) })
                            Text(stringResource(R.string.changeset_position, state.index + 1, state.summaries.size), style = TesseraType.rowMicro,
                                color = tokens.fgMuted, maxLines = 1)
                            ReviewIconButton(TesseraIcons.ChevronRight, R.string.changeset_next_file, "changeset-next-file", { controller.stepFile(true) })
                        }
                        Spacer(Modifier.weight(1f))
                        if (sendsFromBar) Button({ preview = controller.submission() }, enabled = state.canPrepareReview && !state.busy && !state.deliveryPending,
                            modifier = Modifier.heightIn(min = 48.dp).testTag("changeset-send-review")) {
                            Text(stringResource(if (state.agents.isNotEmpty()) R.string.review_send_count else R.string.review_copy_count, state.drafts.size),
                                maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }
            if (state.saveFailed && !locked) Text(stringResource(R.string.document_storage_failed),
                Modifier.padding(horizontal = 16.dp), style = TesseraType.rowMicro, color = tokens.fgMuted)
            // Measure the composer with the content instead of reserving a
            // fixed overlay height. IME insets are consumed once by this column.
            if (!inlineComposer && state.composer && state.agentCenter && !locked) ReviewComposer(
                "changeset", state.selection?.let(::changesetCommentLocation).orEmpty(),
                state.selection?.quotedLines?.joinToString("\n") { it.text }.orEmpty(), state.composerText, controller::editComment,
                controller::cancelComment, controller::addComment, !state.busy && !state.reconcilingReview,
                modifier = Modifier.heightIn(max = composerMaxHeight).onPreviewKeyEvent { event ->
                    if (event.type == KeyEventType.KeyDown && event.nativeKeyEvent.keyCode == android.view.KeyEvent.KEYCODE_ESCAPE) { controller.cancelComment(); true } else false
                }, outdated = state.selectionOutdated, tooLarge = state.reviewTooLarge,
                error = changesetPreviewFailure(state.reviewFailure)?.let { stringResource(it) },
                onFocus = { composerFocused = it }, tooLong = changesetCommentTooLong(state.composerText))
        }
        if (trees && !locked) ModalBottomSheet(onDismissRequest = { trees = false }, containerColor = tokens.panelBg) {
            val worktrees = state.sourceWorktrees
            val treeCounts by produceState<Map<String, Int>>(emptyMap(), worktrees) {
                val counts = mutableMapOf<String, Int>()
                worktrees.filterNot { it.bare || it.prunable != null }.forEach { tree ->
                    access?.locate(controller.host, changesetDirectoryToken(tree.path.bytes))?.let { counts[tree.path.text] = it.count; value = counts.toMap() }
                }
            }
            Text(stringResource(R.string.changeset_worktrees), Modifier.padding(16.dp), style = TesseraType.rowTitle, color = tokens.fg)
            LazyColumn {
                items(worktrees.filterNot { it.bare || it.prunable != null }, key = { java.util.Base64.getEncoder().encodeToString(it.path.bytes) }) { tree ->
                    Column(Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable { openTree?.invoke(tree.path); trees = false }.padding(16.dp)) {
                        Text(tree.path.text + if (tree.path == controller.root) " ✓" else "", color = tokens.fg, style = TesseraType.bodySmall)
                        Text(tree.branch.orEmpty().removePrefix("refs/heads/").ifBlank { tree.head?.take(8).orEmpty() }, color = tokens.fgDim, style = TesseraType.rowMicro)
                        treeCounts[tree.path.text]?.takeIf { it >= 0 }?.let { count -> Text(pluralStringResource(R.plurals.changeset_file_count, count, count), color = tokens.fgDim, style = TesseraType.rowMicro) }
                        state.agents.filter { agent -> agent.cwd?.let { cwd -> worktrees.filter { belowChangesetPath(ChangesetBytes(cwd), it.path) }.maxByOrNull { it.path.bytes.size }?.path == tree.path } == true }
                            .forEach { agent -> Text(agent.title, color = tokens.fgDim, style = TesseraType.rowMicro) }
                    }
                }
            }
        }
        if (agents && !locked && state.agentCenter) ReviewAgentPicker(state.agents, state.agentId, { agents = false }) { controller.agent(it); agents = false }
        if (branches && !locked) ModalBottomSheet(onDismissRequest = { branches = false }, containerColor = tokens.panelBg) {
            Text(stringResource(R.string.changeset_compare), Modifier.padding(16.dp), color = tokens.fg)
            LazyColumn { items(state.branches, key = { it.ref }) { branch ->
                TextButton({ controller.compare(branch.ref); branches = false }, Modifier.fillMaxWidth().heightIn(min = 48.dp)) { Text(branch.ref.removePrefix("refs/heads/").removePrefix("refs/remotes/")) }
            } }
        }
        preview?.takeIf { !locked && state.agentCenter }?.let { document -> ModalBottomSheet(onDismissRequest = { preview = null }, containerColor = tokens.panelBg,
            modifier = Modifier.imePadding().testTag("changeset-send-sheet")) {
            val recipient = state.agents.firstOrNull { it.id == document.recipientId }
            ReviewSendContents("changeset", state.overall,
                { controller.overall(it); preview = preview?.let { submission -> submission.withOverall(controller.state.value.overall) } },
                preview = previewText, failed = false, commentCount = document.document.comments.size, pointer = document.pointer,
                recipient = {
                    // One "To" row, as on iOS; its menu re-prepares for the chosen agent.
                    ReviewRecipientRow("changeset-preview-recipient", "changeset-preview-recipient-menu", state.agents, recipient) { id ->
                        controller.agent(id); preview = document.copy(recipientId = id)
                    }
                }, extra = {
                    state.deliveryRefusal?.let { ReviewRefusalNotice("changeset-send", it) }
                    if (state.deliveryUnconfirmed) {
                        Text(stringResource(R.string.changeset_delivery_unconfirmed), color = tokens.fgMuted, style = TesseraType.bodySmall)
                        TextButton(controller::acknowledgeUnconfirmed, modifier = Modifier.testTag("changeset-check-queue")) { Text(stringResource(R.string.changeset_checked_queue)) }
                    }
                }, working = recipient?.working == true,
                canCopy = previewText != null && previewFailure == null && controller.canExport(document),
                canSend = previewText != null && controller.canDeliver(document) && previewFailure == null && !state.busy,
                showSend = document.recipientId != null || state.agents.isNotEmpty(),
                previewMessage = previewFailure?.let { stringResource(it) },
                copy = { if (previewText != null && previewFailure == null && controller.canExport(document)) (document.pointer ?: previewText)?.let(::copy) },
                send = { if (previewText != null && previewFailure == null) controller.deliver(document) {
                    if (it == ChangesetReviewDelivery.Delivered) { preview = null; scope.launch { snackbar.showSnackbar(sentMessage) } }
                } })
        } }
        SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).padding(bottom = 72.dp).testTag("changeset-snackbar"))
    }
}

@Composable
private fun ReviewIconButton(icon: androidx.compose.ui.graphics.vector.ImageVector, label: Int, tag: String, onClick: () -> Unit) {
    IconButton(onClick, Modifier.size(48.dp).testTag(tag)) {
        Icon(icon, contentDescription = stringResource(label), tint = LocalTesseraTokens.current.fgMuted)
    }
}
internal fun Modifier.semanticsLabel(label: String) = this.then(Modifier.semantics { contentDescription = label })

@Composable
private fun ChangesetFileList(controller: ChangesetReviewController, state: ChangesetReviewState, modifier: Modifier,
    compare: () -> Unit, trees: () -> Unit, hostLabel: String, treeRows: List<ChangesetTreeRow>? = null,
    treeList: LazyListState? = null, collapsedFolders: Set<String> = emptySet(), toggleFolder: (String) -> Unit = {}) {
    val tokens = LocalTesseraTokens.current
    val commentCounts = remember(state.agentCenter, state.drafts) {
        if (state.agentCenter) state.drafts.groupingBy { it.comment.anchor.path }.eachCount() else emptyMap()
    }
    val list = treeList ?: rememberLazyListState(initialFirstVisibleItemIndex = state.listRow)
    if (treeList == null) LaunchedEffect(list) {
        snapshotFlow { list.firstVisibleItemIndex }.distinctUntilChanged().collect(controller::listPosition)
    }
    Column(modifier.fillMaxHeight().testTag("changeset-file-list")) {
        when (state.page) {
            ChangesetPage.Loading -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            ChangesetPage.Failed -> Column(Modifier.padding(16.dp)) {
                Text(stringResource(changesetReadProblemText(state.readProblem), hostLabel), color = tokens.fgMuted, style = TesseraType.bodySmall)
                TextButton(controller::retry, Modifier.heightIn(min = 48.dp).testTag("changeset-failed-retry")) { Text(stringResource(R.string.changeset_retry)) }
            }
            ChangesetPage.Removed -> { Text(stringResource(R.string.changeset_removed), Modifier.padding(16.dp), color = tokens.fgMuted); TextButton(trees) { Text(stringResource(R.string.changeset_other_worktrees)) } }
            ChangesetPage.Ready -> {
                val omitted = state.omittedFiles
                if (state.summaries.isEmpty() && omitted == 0) {
                    val compareRef = state.compareRef
                    if (compareRef == null) {
                        Text(stringResource(R.string.changeset_clean), Modifier.padding(16.dp).testTag("changeset-clean"), color = tokens.fgMuted)
                        if (state.probe?.list?.canCompare == true) TextButton(compare, Modifier.heightIn(min = 48.dp).testTag("changeset-compare")) {
                            Text(if (state.defaultBranch != null) stringResource(R.string.changeset_compare_with, changesetDisplayBranch(state), state.defaultBranch.orEmpty().substringAfterLast('/')) else stringResource(R.string.changeset_compare))
                        }
                    } else {
                        // Only the tip's side is shown. "No changes between these
                        // branches" was false when the base was ahead, and the way
                        // to its commits is the swap action in the source menu.
                        val picked = compareRef.removePrefix("refs/heads/").removePrefix("refs/remotes/")
                        val tip = if (state.compareSwapped) picked else changesetDisplayBranch(state)
                        val base = if (state.compareSwapped) changesetDisplayBranch(state) else picked
                        Text(stringResource(R.string.changeset_no_difference, tip, base), Modifier.padding(16.dp).testTag("changeset-comparison-empty"), color = tokens.fgMuted)
                        FilledTonalButton({ controller.compare(compareRef, !state.compareSwapped) }, Modifier.padding(horizontal = 16.dp).heightIn(min = 48.dp).testTag("changeset-empty-swap")) {
                            Text(stringResource(R.string.changeset_compare_swapped, base, tip))
                        }
                    }
                } else if (treeRows == null) {
                    // Past the listed-entry cap: "N of M files", never a failure.
                    val listed = state.summaries.size
                    Text(if (omitted > 0) pluralStringResource(R.plurals.changeset_files_of_viewed, listed + omitted, listed, listed + omitted, state.viewed.size)
                        else pluralStringResource(R.plurals.changeset_files_viewed, listed, listed, state.viewed.size),
                        Modifier.padding(12.dp).testTag("changeset-files-count"), color = tokens.fgDim, style = TesseraType.rowMicro)
                }
                LazyColumn(Modifier.fillMaxSize(), state = list) {
                    if (treeRows != null) items(treeRows, key = { it.key }) { row ->
                        val comments = (row as? ChangesetTreeRow.File)?.let { commentCounts[it.summary.path] } ?: 0
                        ChangesetTreeItem(row, state.file, state.viewed.keys, collapsedFolders, comments, controller::openFile,
                            toggleFolder, controller::viewed)
                    }
                    else items(state.summaries, key = { it.id }) { file ->
                        val viewedLabel = stringResource(R.string.changeset_viewed)
                        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).background(if (state.file == file.path) tokens.inputBg else tokens.bg)
                            .clickable { controller.openFile(file.path) }.padding(12.dp).testTag("changeset-file-${file.id}"), verticalAlignment = Alignment.CenterVertically) {
                            // Status in a fixed column on the name's baseline: every name starts
                            // at one x and the letter labels its row.
                            Text(modifier = Modifier.width(14.dp).alignByBaseline(), textAlign = androidx.compose.ui.text.style.TextAlign.Center, text = when (file.change) { "added", "untracked" -> "A"; "deleted" -> "D"; "renamed" -> "R"; "conflicted" -> "!"; else -> "M" }, color = when (file.change) { "added", "untracked" -> tokens.green; "deleted" -> tokens.red; "renamed" -> tokens.accent; else -> tokens.amber }, style = TesseraType.rowMicro)
                            Column(Modifier.weight(1f).alignBy(androidx.compose.ui.layout.FirstBaseline).padding(horizontal = 8.dp)) {
                                Text(changesetDisplayPath(file.path.text), color = tokens.fg, style = TesseraType.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                file.originalPath?.let { Text(stringResource(R.string.changeset_renamed, changesetDisplayPath(it.text)), color = tokens.fgDim, style = TesseraType.rowMicro) }
                                if (file.binary || file.submodule != null) Text(stringResource(if (file.binary) R.string.changeset_binary else R.string.changeset_submodule), color = tokens.fgDim, style = TesseraType.rowMicro)
                            }
                            ChangesetFileCommentBadge(commentCounts[file.path] ?: 0)
                            // Zero and uncounted lines (mode, rename, submodule rows; large untracked sets) show no "+0 −0".
                            changesetLineCount(file.additions, removed = false)?.let { Text(it, color = tokens.green, style = TesseraType.rowMicro) }
                            changesetLineCount(file.deletions, removed = true)?.let { Text(" $it", color = tokens.red, style = TesseraType.rowMicro) }
                            // Each row's own viewed toggle: the glyph keeps its size; 48 × 24 dp, which Compose's
                            // touch-target expansion brings to 48 dp tall, without growing the row.
                            val viewedNow = file.path in state.viewed
                            Box(Modifier.size(width = 48.dp, height = 24.dp).testTag("changeset-viewed-${file.path.text}")
                                .toggleable(viewedNow, role = androidx.compose.ui.semantics.Role.Checkbox) { controller.viewed(file.path) }
                                .semantics { contentDescription = viewedLabel }, contentAlignment = Alignment.Center) {
                                Text(if (viewedNow) "✓" else "○", color = tokens.fgDim)
                            }
                        }
                        TesseraHairline()
                    }
                    val root = controller.root
                    items(state.probe?.worktrees.orEmpty().filter { it.path != root && belowChangesetPath(it.path, root) }, key = { "tree:${it.path.text}" }) { tree ->
                        val access = LocalChangesetAccess.current
                        TextButton({ access?.open(controller.host, changesetDirectoryToken(tree.path.bytes)) }, Modifier.fillMaxWidth().heightIn(min = 48.dp)) { Text("${tree.path.text.removePrefix(root.text + "/")} ›") }
                    }
                    if (treeRows != null && treeRows.isNotEmpty() && !state.error && state.probe?.fingerprint?.complete == false)
                        item(key = "changeset-more-files-loading") {
                            Text(stringResource(R.string.changeset_loading_more),
                                Modifier.fillMaxWidth().padding(12.dp).testTag("changeset-more-files-loading"),
                                color = tokens.fgDim, style = TesseraType.rowMicro)
                        }
                    if (omitted > 0) item(key = "changeset-more-files") {
                        Text(pluralStringResource(R.plurals.changeset_more_files, omitted, omitted),
                            Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 12.dp, vertical = 14.dp).testTag("changeset-more-files"),
                            color = tokens.fgDim, style = TesseraType.bodySmall)
                    }
                }
            }
        }
    }
}

/** A file row's added or removed count, or null to hide one that is absent or zero (iOS `ChangesetReviewRules.lineCount`). */
internal fun changesetLineCount(value: Long?, removed: Boolean): String? =
    value?.takeIf { it > 0 }?.let { (if (removed) "−" else "+") + it }

internal data class ChangesetSplitRow(val key: String, val pair: ChangesetPairedRow? = null, val header: String? = null, val gap: String? = null)
/** Pair only line runs; headers and expansion affordances occupy both columns. */
internal fun changesetSplitRows(rows: List<ChangesetDisplayRow>, cachedPairs: List<ChangesetPairedRow>? = null, check: () -> Unit = {}): List<ChangesetSplitRow> {
    val pairs = cachedPairs ?: changesetPagePairs(rows.fold(mutableListOf<ChangesetHunk>()) { hunks, row ->
        check()
        if (row.line != null) {
            if (hunks.isEmpty()) hunks += ChangesetHunk("display", ChangesetBytes(""), 0, 0, 0, 0, emptyList())
            val last = hunks.last(); hunks[hunks.lastIndex] = last.copy(lines = last.lines + row.line)
        } else hunks += ChangesetHunk(row.key, ChangesetBytes(""), 0, 0, 0, 0, emptyList())
        hunks
    })
    val byLine = HashMap<String, ChangesetPairedRow>()
    pairs.forEach { pair -> check(); pair.old?.let { byLine[it.id] = pair }; pair.new?.let { byLine[it.id] = pair } }
    val emitted = HashSet<String>()
    return buildList {
        rows.forEach { row ->
            check()
            if (row.line == null) add(ChangesetSplitRow(row.key, header = row.header, gap = row.gap))
            else {
                val pair = byLine[row.line.id] ?: ChangesetPairedRow(
                    old = row.line.takeIf { it.kind != "addition" }, new = row.line.takeIf { it.kind != "deletion" })
                val key = changesetPairKey(pair)
                if (emitted.add(key)) add(ChangesetSplitRow(key, pair))
            }
        }
    }
}

internal data class ChangesetDisplayRow(val key: String, val line: ChangesetLine? = null, val header: String? = null, val gap: String? = null)
internal fun changesetDisplayRows(file: ChangesetLoadedFile, full: Boolean, expanded: Set<String>, check: () -> Unit = {}, protectedViewport: ChangesetAnchor? = null): List<ChangesetDisplayRow> {
    val completeFull = changesetCompleteFullStream(file.full)
    val stream = if (full) completeFull ?: file.changes else file.changes
    if (full || completeFull == null) {
        return buildList {
            stream.rows.forEachIndexed { index, row ->
                check()
                if (!full && row.header != null && index > 0) add(ChangesetDisplayRow("gap:${row.hunkID}", gap = row.hunkID))
                add(ChangesetDisplayRow(row.line?.id ?: "h:${row.hunkID}", row.line, row.header?.text))
            }
        }
    }
    val protectedAnchor = protectedViewport?.takeIf { it.path == file.file.path || it.side == "old" && it.path == file.file.oldPath }
    fun protects(lines: List<ChangesetLine>) = protectedAnchor != null && lines.any { line ->
        check()
        changesetLineNumber(line, protectedAnchor.side) == protectedAnchor.startLine && line.content == protectedAnchor.quotedLines.firstOrNull()
    }
    return buildList {
        val hidden = mutableListOf<ChangesetLine>()
        completeFull.rows.forEach { row ->
            check()
            val unchanged = row.line
            if (row.hunkID == null && unchanged != null) hidden += unchanged
            else {
                if (row.header != null && hidden.isNotEmpty()) {
                    val id = row.hunkID.orEmpty()
                    if (id in expanded || protects(hidden)) hidden.forEach { check(); add(ChangesetDisplayRow(it.id, line = it)) }
                    else add(ChangesetDisplayRow("gap:$id", gap = id))
                    hidden.clear()
                }
                add(ChangesetDisplayRow(row.line?.id ?: "h:${row.hunkID}", row.line, row.header?.text))
            }
        }
        if (file.file.id + ":tail" in expanded || protects(hidden)) hidden.forEach { check(); add(ChangesetDisplayRow(it.id, line = it)) }
        else if (hidden.isNotEmpty()) add(ChangesetDisplayRow("gap:${file.file.id}:tail", gap = file.file.id + ":tail"))
    }
}

@Composable
internal fun ChangesetFileCommentBadge(count: Int) {
    if (count <= 0) return
    val color = LocalTesseraTokens.current.fgDim
    val label = pluralStringResource(R.plurals.document_chrome_count, count, count)
    Row(Modifier.padding(end = 6.dp).clearAndSetSemantics { contentDescription = label },
        verticalAlignment = Alignment.CenterVertically) {
        Icon(TesseraIcons.Comment, contentDescription = null, tint = color, modifier = Modifier.size(14.dp))
        Text(count.toString(), Modifier.padding(start = 2.dp), color = color, style = TesseraType.rowMicro)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ChangesetDiff(controller: ChangesetReviewController, state: ChangesetReviewState, split: Boolean, wrap: Boolean, modifier: Modifier,
    onRowsReady: (Int) -> Unit = {}, wide: Boolean = false, inlineComposer: Boolean = wide, onDraftClick: (String) -> Unit = {}) {
    val tokens = LocalTesseraTokens.current
    val path = state.file ?: return
    val summary = remember(state.summaries, path) { state.summaries.firstOrNull { it.path == path } }
    val file = state.current
    val list = remember(path) { LazyListState() }
    // Taking the scroll drops an End still reading pages, so it can't jump the view later.
    LaunchedEffect(list) {
        list.interactionSource.interactions.collect { if (it is androidx.compose.foundation.interaction.DragInteraction.Start) controller.cancelEdgeJump() }
    }
    // A vertical mouse wheel or trackpad scroll takes it too; it starts no drag interaction.
    // A sideways one (the unwrapped layout scrolls across) leaves the view's row alone.
    val wheelTakesScroll = Modifier.pointerInput(controller) {
        awaitPointerEventScope {
            while (true) {
                val event = awaitPointerEvent(androidx.compose.ui.input.pointer.PointerEventPass.Initial)
                if (event.type == androidx.compose.ui.input.pointer.PointerEventType.Scroll && event.changes.any { it.scrollDelta.y != 0f })
                    controller.cancelEdgeJump()
            }
        }
    }
    // Tag the asynchronous row result so an earlier layout cannot write back a
    // numeric position before the destination's content anchor has restored.
    val cached = remember(file, state.full, state.expandedGaps, state.protectedViewport) {
        file?.rowCache?.takeIf { it.matches(file, state.full, state.expandedGaps, state.protectedViewport) }?.let {
            ChangesetRenderedRows(file, state.full, state.expandedGaps, it.rows, it.splitRows, it.anchors, state.protectedViewport)
        }
    }
    val rendered by produceState<ChangesetRenderedRows?>(cached, file, state.full, state.expandedGaps, state.protectedViewport) {
        value = withContext(Dispatchers.Default) {
            val context = currentCoroutineContext()
            file?.let { changesetRenderRows(it, state.full, state.expandedGaps, { context.ensureActive() }, state.protectedViewport) }
        }
    }
    // Keep the old same-snapshot prefix while an appended page builds. Emptying
    // LazyColumn here would clamp its numeric viewport before the new rows arrive.
    val ready = cached ?: rendered?.takeIf { it.full == state.full && it.expanded == state.expandedGaps && it.protectedViewport == state.protectedViewport &&
        (it.file === file || file != null && it.file.pageOrigin === file.pageOrigin && it.file.pageCount < file.pageCount) }
    val rows = ready?.rows.orEmpty()
    val splitRows = ready?.splitRows.orEmpty()
    val locked = LocalArtifactsLocked.current
    val showComposer = inlineComposer && state.composer && state.agentCenter && !locked
    val activeAnchor = state.selection.takeIf { showComposer }
    val inlineAfter = remember(activeAnchor, rows, splitRows, split, state.selectionOutdated) {
        if (activeAnchor == null || activeAnchor.resourceKind == "git-file" || state.selectionOutdated) -1
        else changesetViewportIndex(rows, splitRows, split, activeAnchor.copy(startLine = activeAnchor.endLine,
            quotedLines = activeAnchor.quotedLines.takeLast(1)))
    }
    val rowCount = if (split) splitRows.size else rows.size
    val composerIndex = (inlineAfter + 1).takeIf { inlineAfter >= 0 }
    val composerGap = remember(activeAnchor, file, ready, inlineAfter, state.full, state.selectionOutdated) {
        if (activeAnchor == null || activeAnchor.resourceKind == "git-file" || state.selectionOutdated ||
            state.full || inlineAfter >= 0 || file == null || ready?.file !== file) null
        else changesetComposerGap(file, activeAnchor)
    }
    LaunchedEffect(composerGap) {
        if (composerGap != null && composerGap !in state.expandedGaps) controller.expandGap(composerGap)
    }
    fun listIndex(rowIndex: Int) = rowIndex + if (composerIndex != null && rowIndex >= composerIndex) 1 else 0
    val currentComposerIndex by rememberUpdatedState(composerIndex)
    SideEffect { onRowsReady(rows.size) }
    var consumedNavigation by remember(path) { mutableStateOf(-1L) }
    var restored by remember(path, split, state.full, state.expandedGaps, state.snapshotVersion) { mutableStateOf(false) }
    val revealIndex by rememberUpdatedState(composerIndex.takeIf { restored })
    LaunchedEffect(path, ready, split, state.full, state.expandedGaps, state.navigationVersion, state.snapshotVersion,
        state.loadingMore, state.busy, state.error) {
        if (file == null || ready?.file !== file) return@LaunchedEffect
        val target = state.target?.takeIf { it.fileID == file.file.id }
        if (state.navigationVersion != consumedNavigation && target != null) {
            val index = changesetTargetIndex(file, rows, splitRows, split, target)
            if (index >= 0 || target.lineID == null) {
                list.scrollToItem(listIndex(index.coerceAtLeast(0))); consumedNavigation = state.navigationVersion
                restored = true
                return@LaunchedEffect
            }
        }
        if (!restored) {
            val anchor = state.viewport?.takeIf { it.path == path || it.side == "old" && it.path == file.file.oldPath }
            val index = changesetViewportIndex(rows, splitRows, split, anchor)
            // Restoration must drive its own bounded paging: near-end paging
            // and viewport reports both wait for restoration to settle.
            if (anchor != null && index < 0 && !file.file.complete && file.nextOffset != null && file.stopped == null && !state.error) {
                if (!state.loadingMore && !state.busy) controller.loadMore()
                return@LaunchedEffect
            }
            // A missing quote, completed prefix, stop or failed read cannot
            // resolve the anchor. Settle even an empty file so reports can resume.
            if (rows.isNotEmpty()) list.scrollToItem(listIndex(index.coerceAtLeast(0)), if (index >= 0) state.viewportOffset else 0)
            restored = true
        }
    }
    // Home/End. Wait for this file's own rows: after End reads the last page the
    // previous prefix stays on screen until the new rows are built.
    var consumedEdge by remember(path) { mutableStateOf(state.edge.version) }
    var consumedFollow by remember(path) { mutableStateOf(state.edgeFollow) }
    LaunchedEffect(path, ready, split, state.edge) {
        val edge = state.edge
        if (edge.version <= state.edgeVoid) { consumedEdge = edge.version; return@LaunchedEffect }
        if (edge.version == consumedEdge || edge.path != path || file == null || ready?.file !== file) return@LaunchedEffect
        // Consumed first: a drag cancels scrollToItem, and the edge must not fire later.
        // The follow it ends is spent too: it would scroll back to the page-end row.
        consumedEdge = edge.version; consumedFollow = state.edgeFollow; restored = true
        if (rowCount > 0) list.scrollToItem(if (edge.end) listIndex(rowCount - 1) else 0)
    }
    // End waiting for pages: show the page-end row after the rows read so far ("loading
    // more"), and follow it as each page lands; the edge above then lands on the last row.
    // Like Home/End, wait for this file's own rows: they build after a page lands, and a
    // follow scrolled to the old page-end index was then held in place by LazyColumn while
    // the new rows went in below it (ChangesetEndFollowComposeTest).
    LaunchedEffect(path, ready, split, state.edgeFollow) {
        if (state.edgeFollow <= state.edgeFollowVoid) { consumedFollow = state.edgeFollow; return@LaunchedEffect }
        if (state.edgeFollow == consumedFollow || file == null || ready?.file !== file) return@LaunchedEffect
        consumedFollow = state.edgeFollow
        if (rowCount > 0) list.scrollToItem(listIndex(rowCount))
    }
    if (!inlineComposer) LaunchedEffect(state.selection, split, state.full, state.snapshotVersion, restored) {
        val anchor = state.selection ?: return@LaunchedEffect
        if (!restored || state.selectionOutdated) return@LaunchedEffect
        val end = anchor.copy(startLine = anchor.endLine, quotedLines = anchor.quotedLines.takeLast(1))
        val index = changesetViewportIndex(rows, splitRows, split, end)
        if (index >= 0) list.animateScrollToItem(index)
    }
    val viewportSide by rememberUpdatedState(state.viewport?.side)
    LaunchedEffect(list, ready, split, restored) {
        if (!restored || ready == null) return@LaunchedEffect
        snapshotFlow {
            val index = list.firstVisibleItemIndex
            val slot = currentComposerIndex
            val rowIndex = if (slot != null && index > slot) index - 1 else index
            if (wide) {
                val key = if (split) splitRows.getOrNull(rowIndex)?.key else rows.getOrNull(rowIndex)?.key
                if (index == slot || key == null || list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == index }?.key != key)
                    return@snapshotFlow null
            }
            rowIndex to list.firstVisibleItemScrollOffset
        }.distinctUntilChanged().collect { position ->
            val (index, offset) = position ?: return@collect
            val pair = if (split) splitRows.getOrNull(index)?.pair else null
            val side = when {
                !split -> null
                viewportSide == "old" && pair?.old != null -> "old"
                pair?.new != null -> "new"
                else -> "old"
            }
            val line = if (split) { if (side == "old") pair?.old else pair?.new } else rows.getOrNull(index)?.line
            line?.let {
                val selectedSide = side ?: if (it.kind == "deletion") "old" else "new"
                controller.viewport(it, offset, side, ready.anchors[it.id to selectedSide])
            }
        }
    }
    // Restart after every settled publication, including additions that only
    // fill split cells and leave all row IDs/counts and the viewport unchanged.
    LaunchedEffect(list, file?.nextOffset, ready, restored, state.loadingMore, state.busy, state.error) {
        if (file?.nextOffset == null || ready?.file !== file || !restored || state.loadingMore || state.busy || state.error) return@LaunchedEffect
        snapshotFlow {
            val layout = list.layoutInfo
            changesetNearEnd(layout.visibleItemsInfo.lastOrNull()?.index ?: -1,
                layout.visibleItemsInfo.size, layout.totalItemsCount)
        }.distinctUntilChanged().collect { near -> if (near) controller.loadMore() }
    }
    val drafts = remember(state.drafts, state.agentCenter, path, file?.file?.oldPath) {
        state.drafts.filter { state.agentCenter && (it.comment.anchor.path == path ||
            it.comment.anchor.side == "old" && it.comment.anchor.path == file?.file?.oldPath) }
    }
    val markers = remember(drafts, wide) {
        if (!wide) emptyMap() else drafts.filter { !it.outdated && it.comment.anchor.resourceKind != "git-file" }
            .groupBy { (it.comment.anchor.side ?: "new") to it.comment.anchor.startLine }
    }
    val gapCounts = if (wide) remember(file) { file?.let(::changesetGapCounts).orEmpty() } else emptyMap()
    val density = LocalDensity.current
    val ime = WindowInsets.ime
    val imeTarget = WindowInsets.imeAnimationTarget
    val imeVisible = inlineComposer && ime.getBottom(density) > 0
    var inlineFieldFocused by remember(list) { mutableStateOf(false) }
    suspend fun revealInlineCard(index: Int) {
        withFrameNanos { }
        val before = list.layoutInfo
        val current = before.visibleItemsInfo.firstOrNull { it.key == CHANGESET_INLINE_COMMENT_KEY }
        if (current == null || current.offset < before.viewportStartOffset) list.scrollToItem(index - 1)
        val after = list.layoutInfo
        val card = after.visibleItemsInfo.firstOrNull { it.key == CHANGESET_INLINE_COMMENT_KEY }
        if (card == null) list.scrollToItem(index)
        else if (card.offset + card.size > after.viewportEndOffset)
            list.scrollBy((card.offset + card.size - after.viewportEndOffset).toFloat())
    }
    BoxWithConstraints(modifier.fillMaxHeight().testTag("changeset-diff")) {
        val maxCardHeight = (maxHeight - 28.dp).coerceIn(56.dp, 340.dp)
        Column(Modifier.fillMaxSize()) {
        // With no file loaded (a failed or pending read) the card can't sit on
        // its row: show it here, so a restored draft is never hidden while
        // Back can still discard it.
        if (showComposer && composerIndex == null && composerGap == null &&
            (activeAnchor == null || activeAnchor.resourceKind == "git-file" || state.selectionOutdated || ready != null || file == null)) {
            ChangesetInlineComposer(controller, state, activeAnchor, Modifier.padding(8.dp).heightIn(max = maxCardHeight))
        }
        if (summary != null && changesetCollapsed(summary) && path !in state.expanded) {
            Text(stringResource(R.string.changeset_collapsed), Modifier.padding(16.dp).testTag("changeset-collapsed"), color = tokens.fgMuted)
            TextButton(controller::expand, Modifier.heightIn(min = 48.dp).testTag("changeset-show-diff")) { Text(stringResource(R.string.changeset_show_diff)) }
        } else if (file == null) {
            if (state.busy || !state.error) CircularProgressIndicator(Modifier.padding(24.dp))
            else TextButton({ controller.openFile(path) }) { Text(stringResource(R.string.changeset_retry)) }
        } else {
            if (path in state.fullUnavailable || file.limited || file.full?.capped == true) Text(stringResource(R.string.changeset_limited), Modifier.padding(12.dp).testTag("changeset-limited"), color = tokens.fgMuted, style = TesseraType.bodySmall)
            if (file.file.hunks.isEmpty()) {
                val label = when {
                    file.file.binary -> R.string.changeset_binary
                    file.file.complete && file.file.headers.isEmpty() -> R.string.artifacts_no_changes
                    else -> R.string.changeset_metadata
                }
                Text(stringResource(label), Modifier.padding(16.dp), color = tokens.fgMuted)
                file.file.headers.forEach { Text(it.text, Modifier.padding(horizontal = 12.dp), color = tokens.fgDim, style = TesseraType.rowMicro) }
                if (!wide && state.agentCenter) TextButton(controller::fileComment, Modifier.testTag("changeset-file-comment")) { Text(stringResource(R.string.changeset_comment)) }
            }
            if (!wide && file.file.binary && path.text.substringAfterLast('.').lowercase() in setOf("png", "jpg", "jpeg", "gif", "webp", "avif")) {
                val opener = LocalArtifactOpener.current
                if (opener != null) TextButton({ opener.open(ArtifactOpenRequest.File(controller.host, "${controller.root.text}/${path.text}", ArtifactOpenOrigin.Files)) }) {
                    Text(stringResource(R.string.changeset_open_image))
                }
            }
            if (!wide && summary?.submodule != null && file.file.hunks.isNotEmpty() && state.agentCenter) TextButton(controller::fileComment) { Text(stringResource(R.string.changeset_comment)) }
            val horizontal = rememberScrollState()
            BoxWithConstraints(Modifier.fillMaxWidth().weight(1f)) {
                val paneWidth = maxWidth
                val scrollHorizontally = !wrap && !split
                val paneItem = Modifier.width(paneWidth).then(if (scrollHorizontally) Modifier.offset { IntOffset(horizontal.value, 0) } else Modifier)
                val maxInlineHeight = (maxHeight - 28.dp).coerceIn(56.dp, 340.dp)
                LaunchedEffect(activeAnchor, list) {
                    if (activeAnchor == null) return@LaunchedEffect
                    revealInlineCard(snapshotFlow { revealIndex }.filterNotNull().first())
                }
                LaunchedEffect(imeVisible, list) {
                    if (!imeVisible || !inlineFieldFocused) return@LaunchedEffect
                    // Wait for the keyboard opening to settle without reacting to unrelated resizes.
                    snapshotFlow {
                        val target = imeTarget.getBottom(density)
                        target > 0 && ime.getBottom(density) >= target
                    }.first { it }
                    if (inlineFieldFocused) revealIndex?.let { revealInlineCard(it) }
                }
                Box(Modifier.fillMaxSize().then(if (scrollHorizontally) Modifier.horizontalScroll(horizontal) else Modifier)) {
                LazyColumn(Modifier.testTag("changeset-rows").then(wheelTakesScroll)
                    .then(if (scrollHorizontally) Modifier.width(maxOf(1200.dp, paneWidth)) else Modifier.fillMaxWidth())
                    .fillMaxHeight(), state = list) {
                    if (wide) {
                        fun rowKey(index: Int) = if (split) splitRows[index].key else rows[index].key
                        fun gapAt(index: Int) = if (split) splitRows.getOrNull(index)?.gap else rows.getOrNull(index)?.gap
                        fun headerAt(index: Int) = if (split) splitRows.getOrNull(index)?.header else rows.getOrNull(index)?.header
                        fun LazyListScope.codeRows(from: Int, until: Int) {
                            items(until - from, key = { rowKey(from + it) }) { relative ->
                                val index = from + relative
                                val pair = if (split) splitRows[index].pair else null
                                val line = if (split) null else rows[index].line
                                val gap = gapAt(index)
                                val header = headerAt(index)
                                when {
                                    pair != null -> Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min)) {
                                        DiffLine(pair.old, state, controller, Modifier.weight(1f).fillMaxHeight(), wrap, "old", true, markers, onDraftClick)
                                        Box(Modifier.width(1.dp).fillMaxHeight().background(tokens.border))
                                        DiffLine(pair.new, state, controller, Modifier.weight(1f).fillMaxHeight(), wrap, "new", true, markers, onDraftClick)
                                    }
                                    line != null -> DiffLine(line, state, controller, Modifier.fillMaxWidth(), wrap,
                                        wide = true, markers = markers, onDraftClick = onDraftClick)
                                    // Keep the stable row index used by the patch viewport, with one visual hunk row.
                                    gap != null && headerAt(index + 1) != null -> Spacer(Modifier.height(0.dp))
                                    else -> {
                                        val headerId = rowKey(index).removePrefix("h:")
                                        val fold = gap ?: gapAt(index - 1)?.takeIf { header != null }
                                            ?: headerId.takeIf {
                                                !state.full && index == 0 && header != null &&
                                                    (gapCounts[it] ?: 0) > 0
                                            }
                                        ChangesetDiffHunk(header, fold, gapCounts[fold], paneItem, controller::expandGap)
                                    }
                                }
                            }
                        }
                        val firstPart = composerIndex ?: rowCount
                        codeRows(0, firstPart)
                        if (composerIndex != null && activeAnchor != null) {
                            item(key = CHANGESET_INLINE_COMMENT_KEY) {
                                Box(paneItem.padding(horizontal = 8.dp, vertical = 4.dp)) {
                                    ChangesetInlineComposer(controller, state, activeAnchor, Modifier.heightIn(max = maxInlineHeight),
                                        onFocus = { inlineFieldFocused = it })
                                }
                            }
                            codeRows(composerIndex, rowCount)
                        }
                    } else if (split) {
                        items(splitRows, key = { it.key }) { row ->
                            val pair = row.pair
                            if (pair != null) Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min)) {
                                DiffLine(pair.old, state, controller, Modifier.weight(1f).fillMaxHeight(), wrap, "old")
                                Box(Modifier.width(1.dp).fillMaxHeight().background(tokens.border))
                                DiffLine(pair.new, state, controller, Modifier.weight(1f).fillMaxHeight(), wrap, "new")
                            } else if (row.gap != null) TextButton({ controller.expandGap(row.gap) }, Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("changeset-gap")) {
                                Text(stringResource(R.string.changeset_unchanged))
                            } else Text(row.header.orEmpty(), Modifier.fillMaxWidth().background(tokens.inputBg).padding(8.dp), color = tokens.fgDim, style = TesseraType.rowMicro)
                        }
                    } else items(rows, key = { it.key }) { row ->
                        when {
                            row.line != null -> DiffLine(row.line, state, controller, Modifier.fillMaxWidth(), wrap)
                            row.gap != null -> TextButton({ controller.expandGap(row.gap) }, Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("changeset-gap")) { Text(stringResource(R.string.changeset_unchanged)) }
                            else -> Text(row.header.orEmpty(), Modifier.fillMaxWidth().background(tokens.inputBg).padding(8.dp), color = tokens.fgDim, style = TesseraType.rowMicro)
                        }
                    }
                    if (file.nextOffset != null || file.limited) item(key = "changeset-page-end") {
                        if (file.nextOffset != null) TextButton(controller::loadMore,
                            Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("changeset-page-end"),
                            enabled = !state.loadingMore && !state.busy) {
                            Text(stringResource(if (state.loadingMore) R.string.changeset_loading_more else R.string.changeset_load_more),
                                color = tokens.fgDim, style = TesseraType.rowMicro)
                        } else Text(stringResource(R.string.changeset_page_limit),
                            Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(12.dp).testTag("changeset-page-end"),
                            color = tokens.fgDim, style = TesseraType.rowMicro)
                    }
                    if (!wide) items(drafts, key = { "draft:${it.comment.id}" }) { draft ->
                        ReviewCommentCard(draft.comment.anchor.quotedLines.joinToString("\n") { it.text }, draft.comment.text,
                            Modifier.testTag("changeset-draft"),
                            status = if (draft.outdated) stringResource(R.string.changeset_outdated) else null,
                            onDelete = if (state.agentCenter) { { controller.removeComment(draft.comment.id) } } else null,
                            deleteLabel = stringResource(R.string.changeset_remove_comment), deleteTag = "changeset-remove-comment")
                    }
                }
                }
            }
        }
        }
    }
}

private const val CHANGESET_INLINE_COMMENT_KEY = "changeset-inline-comment"

internal fun changesetGapCounts(file: ChangesetLoadedFile): Map<String, Long> = buildMap {
    var nextNewLine = 1L
    for (hunk in file.file.hunks) {
        val start = hunk.newStart + if (hunk.newCount == 0L) 1 else 0
        put(hunk.id, (start - nextNewLine).coerceAtLeast(0))
        nextNewLine = start + hunk.newCount
    }
    val full = changesetCompleteFullStream(file.full)
    val last = full?.rows?.asReversed()?.firstNotNullOfOrNull { it.line?.newLine }
    if (last != null) put(file.file.id + ":tail", (last + 1 - nextNewLine).coerceAtLeast(0))
}

/** A restored selection in full contents may end in a folded row. Reuse the existing gap action. */
internal fun changesetComposerGap(file: ChangesetLoadedFile, anchor: ChangesetAnchor): String? {
    val rows = changesetCompleteFullStream(file.full)?.rows ?: return null
    val quote = anchor.quotedLines.lastOrNull() ?: return null
    val index = rows.indexOfFirst { row ->
        val line = row.line
        row.hunkID == null && changesetLineNumber(line, anchor.side) == anchor.endLine && line?.content == quote
    }
    if (index < 0) return null
    for (i in index + 1 until rows.size) {
        val row = rows[i]
        if (row.header != null) return row.hunkID
    }
    return file.file.id + ":tail"
}

@Composable
private fun ChangesetDiffHunk(header: String?, gap: String?, count: Long?, modifier: Modifier, expand: (String) -> Unit) {
    val tokens = LocalTesseraTokens.current
    val expandableGap = gap?.takeUnless { count == 0L }
    if (header == null && expandableGap == null) return
    val label = if (count != null) pluralStringResource(R.plurals.changeset_show_unchanged_count, count.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), count)
        else stringResource(R.string.changeset_unchanged)
    Row(modifier.heightIn(min = 28.dp).background(tokens.inputBg).then(
        if (expandableGap != null) Modifier.clickable(role = androidx.compose.ui.semantics.Role.Button) { expand(expandableGap) }
            .semanticsLabel(label).testTag("changeset-gap") else Modifier
    ).padding(end = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(28.dp), contentAlignment = Alignment.Center) {
            if (expandableGap != null) Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(TesseraIcons.ChevronUp, null, Modifier.size(12.dp), tint = tokens.fgMuted)
                Icon(TesseraIcons.ChevronDown, null, Modifier.size(12.dp), tint = tokens.fgMuted)
            }
        }
        Text(header.orEmpty(), Modifier.weight(1f), color = tokens.fgDim, style = TesseraType.code, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (expandableGap != null && count != null) Text(pluralStringResource(R.plurals.changeset_unchanged_count,
            count.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), count), color = tokens.fgDim, style = TesseraType.rowMicro, maxLines = 1)
        else if (expandableGap != null) Text(label, color = tokens.fgDim, style = TesseraType.rowMicro, maxLines = 1)
    }
}

@Composable
private fun ChangesetInlineComposer(controller: ChangesetReviewController, state: ChangesetReviewState,
    anchor: ChangesetAnchor?, modifier: Modifier, onFocus: (Boolean) -> Unit = {}) {
    // " (−)" marks the removed side, as on iOS: in split view an unchanged
    // line's two sides otherwise read the same.
    val oldSide = if (anchor?.side == "old") " (−)" else ""
    val heading = when {
        anchor == null -> stringResource(R.string.changeset_comment)
        anchor.resourceKind == "git-file" -> stringResource(R.string.changeset_comment_on_file)
        anchor.startLine == anchor.endLine -> stringResource(R.string.changeset_comment_on_line, anchor.startLine) + oldSide
        else -> stringResource(R.string.changeset_comment_on_lines, anchor.startLine, anchor.endLine) + oldSide
    }
    ReviewInlineComposer("changeset", heading, anchor?.quotedLines.orEmpty().joinToString("\n") { it.text }, state.composerText,
        controller::editComment, controller::cancelComment, controller::addComment,
        enabled = anchor != null && !state.busy && !state.reconcilingReview, modifier = modifier,
        outdated = state.selectionOutdated, tooLarge = state.reviewTooLarge,
        error = changesetPreviewFailure(state.reviewFailure)?.let { stringResource(it) },
        tooLong = changesetCommentTooLong(state.composerText), onFocus = onFocus)
}

@Composable
private fun DiffLine(line: ChangesetLine?, state: ChangesetReviewState, controller: ChangesetReviewController, modifier: Modifier, wrap: Boolean, side: String? = null,
    wide: Boolean = false, markers: Map<Pair<String, Long>, List<ChangesetDraft>> = emptyMap(), onDraftClick: (String) -> Unit = {}) {
    val tokens = LocalTesseraTokens.current
    val selected = line?.let { l -> state.selection?.let { a ->
        val number = if (a.side == "old") l.oldLine else l.newLine
        (side == null || side == a.side) && number != null && number in a.startLine..a.endLine && (if (a.side == "old") l.kind != "addition" else l.kind != "deletion")
    } } == true
    val ink = when (line?.kind) { "addition" -> tokens.green; "deletion" -> tokens.red; else -> tokens.fgMuted }
    val background = when { selected -> tokens.accentSoft; line?.kind == "addition" -> tokens.green.copy(alpha = .08f); line?.kind == "deletion" -> tokens.red.copy(alpha = .08f); else -> tokens.bg }
    val style = if (wide) TesseraType.code.copy(fontSize = 12.sp, lineHeight = 16.sp) else TesseraType.code
    val lineNumber = changesetLineNumber(line, side)
    Row(modifier.heightIn(min = if (wide) 22.dp else 48.dp).background(background)
        .then(if (line != null && state.agentCenter) Modifier.clickable { controller.selectLine(line, side) } else Modifier)
        .padding(vertical = if (wide) 0.dp else 4.dp).testTag("changeset-line-${line?.id.orEmpty()}"),
        verticalAlignment = if (wide) Alignment.CenterVertically else Alignment.Top) {
        if (wide) {
            val pairs = when {
                side != null -> listOfNotNull(lineNumber?.let { side to it })
                line?.kind == "addition" -> listOfNotNull(line.newLine?.let { "new" to it })
                line?.kind == "deletion" -> listOfNotNull(line.oldLine?.let { "old" to it })
                else -> listOfNotNull(line?.newLine?.let { "new" to it }, line?.oldLine?.let { "old" to it })
            }
            val draft = pairs.firstNotNullOfOrNull { markers[it]?.firstOrNull() }
            if (draft == null) Spacer(Modifier.width(24.dp))
            else Box(Modifier.size(24.dp, 22.dp).clickable(role = androidx.compose.ui.semantics.Role.Button) { onDraftClick(draft.comment.id) }
                .testTag("changeset-line-comment-${draft.comment.id}"), contentAlignment = Alignment.Center) {
                Icon(TesseraIcons.Comment, stringResource(R.string.document_comments), modifier = Modifier.size(14.dp), tint = tokens.fgMuted)
            }
        }
        Text(lineNumber?.toString().orEmpty(), Modifier.width(42.dp).padding(horizontal = 4.dp), color = tokens.fgDim,
            style = if (wide) style else TesseraType.rowMicro)
        Text(when (line?.kind) { "addition" -> "+"; "deletion" -> "−"; else -> " " }, Modifier.width(16.dp), color = ink, style = style)
        Text(line?.content?.text.orEmpty().ifEmpty { " " }, Modifier.weight(1f).then(if (!wrap) Modifier.horizontalScroll(rememberScrollState()) else Modifier)
            .padding(end = 8.dp), color = ink, style = style,
            softWrap = wrap, overflow = TextOverflow.Clip)
    }
}

internal fun changesetLineNumber(line: ChangesetLine?, side: String?): Long? = when (side) {
    "old" -> line?.oldLine
    "new" -> line?.newLine
    else -> line?.newLine ?: line?.oldLine
}

internal data class ChangesetRenderedRows(
    val file: ChangesetLoadedFile, val full: Boolean, val expanded: Set<String>,
    val rows: List<ChangesetDisplayRow>, val splitRows: List<ChangesetSplitRow>,
    val anchors: Map<Pair<String, String>, ChangesetAnchor>,
    val protectedViewport: ChangesetAnchor? = null,
)

/** Match coordinates AND exact quote on the requested side in the destination layout. */
internal fun changesetViewportIndex(rows: List<ChangesetDisplayRow>, splitRows: List<ChangesetSplitRow>, split: Boolean, anchor: ChangesetAnchor?): Int {
    if (anchor == null) return -1
    fun matches(line: ChangesetLine?) = line != null && changesetLineNumber(line, anchor.side) == anchor.startLine &&
        line.content == anchor.quotedLines.firstOrNull()
    return if (split) splitRows.indexOfFirst { row -> matches(if (anchor.side == "old") row.pair?.old else row.pair?.new) }
        else rows.indexOfFirst { matches(it.line) }
}

/** Full-file rows and paged patch rows have distinct IDs. Resolve the patch
 * target by exact side/coordinate/quote when the destination uses full rows. */
internal fun changesetTargetIndex(file: ChangesetLoadedFile, rows: List<ChangesetDisplayRow>,
    splitRows: List<ChangesetSplitRow>, split: Boolean, target: ChangesetTarget): Int {
    val id = target.lineID ?: return -1
    val exact = if (split) splitRows.indexOfFirst { it.pair?.old?.id == id || it.pair?.new?.id == id }
        else rows.indexOfFirst { it.line?.id == id }
    if (exact >= 0) return exact
    val line = file.file.hunks.asSequence().flatMap { it.lines.asSequence() }.firstOrNull { it.id == id } ?: return -1
    val side = if (line.kind == "deletion") "old" else "new"
    val number = changesetLineNumber(line, side) ?: return -1
    return changesetViewportIndex(rows, splitRows, split, ChangesetAnchor(path = file.file.path, side = side,
        startLine = number, endLine = number, quotedLines = listOf(line.content)))
}

/** A path as a list row shows it: Git allows tabs and newlines in names, and drawn raw they
 * left a gap or cut the row short. Shown escaped, as `git status` quotes them; other control
 * characters as their Unicode control pictures. */
internal fun changesetDisplayPath(text: String): String {
    if (text.none { it.code < 0x20 || it.code == 0x7F }) return text
    return buildString {
        for (c in text) when {
            c == '\t' -> append("\\t")
            c == '\n' -> append("\\n")
            c == '\r' -> append("\\r")
            c.code < 0x20 -> append((0x2400 + c.code).toChar())
            c.code == 0x7F -> append('\u2421')
            else -> append(c)
        }
    }
}

/** As iOS `displayBranch`: git names a detached HEAD "HEAD"; show the commit instead. */
@Composable
internal fun changesetDisplayBranch(state: ChangesetReviewState): String {
    val repository = state.probe?.repository
    val branch = repository?.branch.orEmpty()
    return if (branch.isEmpty() || branch == "HEAD") stringResource(R.string.changeset_detached, repository?.head?.take(7).orEmpty()) else branch
}

/** Called once per content/layout change on the row worker, never from a recomposition. */
internal data class ChangesetRowCache(val rows: List<ChangesetDisplayRow>, val splitRows: List<ChangesetSplitRow>,
    val anchors: Map<Pair<String, String>, ChangesetAnchor>,
    val revision: ChangesetFile, val changes: ChangesetLineStream, val contents: ChangesetLineStream?, val full: Boolean, val expanded: Set<String>,
    val anchorTail: Map<String, List<ChangesetLine>> = emptyMap(), val protectedViewport: ChangesetAnchor? = null) {
    fun matches(file: ChangesetLoadedFile, mode: Boolean, gaps: Set<String>, anchor: ChangesetAnchor? = null) =
        revision === file.file && changes === file.changes && contents === file.full && full == mode && expanded == gaps && protectedViewport == anchor
}

internal fun changesetBuildRowCache(file: ChangesetLoadedFile, full: Boolean, expanded: Set<String>, check: () -> Unit = {}, protectedViewport: ChangesetAnchor? = null): ChangesetRowCache {
    check()
    val rows = changesetDisplayRows(file, full, expanded, check, protectedViewport)
    return ChangesetRowCache(rows,
        changesetSplitRows(rows, if (changesetCompleteFullStream(file.full) != null) file.fullPairs else file.pairs, check),
        changesetViewportAnchors(file.file, rows, check), file.file, file.changes, file.full, full, expanded.toSet(),
        changesetAnchorTail(rows), protectedViewport)
}
internal fun changesetPairKey(pair: ChangesetPairedRow): String = "pair:${pair.old?.id ?: pair.new?.id}"

private fun changesetAnchorTail(rows: List<ChangesetDisplayRow>): Map<String, List<ChangesetLine>> =
    listOf("old", "new").associateWith { side -> rows.asReversed().asSequence().mapNotNull { it.line }
        .filter { changesetLineNumber(it, side) != null && if (side == "old") it.kind != "addition" else it.kind != "deletion" }
        .take(3).toList().asReversed() }

/** Reuse prefix row objects. Only new rows, repaired split slots and the last three
 * anchors on either side are constructed; prior text never crosses JNI again. */
internal fun changesetAppendRowCache(previous: ChangesetLoadedFile?, file: ChangesetLoadedFile,
    appended: List<ChangesetStreamRow>, pairsChangedFrom: Int, pairsChangedThrough: Int, check: () -> Unit): ChangesetRowCache {
    if (previous == null) return changesetBuildRowCache(file, false, emptySet(), check)
    val prior = previous.rowCache?.takeIf { it.matches(previous, false, emptySet()) }
        ?: return changesetBuildRowCache(file, false, emptySet(), check)
    val extra = buildList {
        appended.forEachIndexed { index, row ->
            check()
            if (row.header != null && (previous.changes.rows.isNotEmpty() || index > 0))
                add(ChangesetDisplayRow("gap:${row.hunkID}", gap = row.hunkID))
            add(ChangesetDisplayRow(row.line?.id ?: "h:${row.hunkID}", row.line, row.header?.text))
        }
    }
    val rows = prior.rows + extra
    val repairs = (pairsChangedFrom until pairsChangedThrough).associate { index ->
        check()
        changesetPairKey(previous.pairs[index]) to file.pairs[index]
    }
    val newPairs = file.pairs.drop(previous.pairs.size)
    val newIds = newPairs.flatMap { listOfNotNull(it.old?.id, it.new?.id) }.toHashSet()
    // Filled deletion slots keep their key and position; untouched pending
    // deletions keep their row objects even for a 40k-line replacement run.
    val split = prior.splitRows.map { row -> check(); repairs[row.key]?.let { row.copy(pair = it) } ?: row } +
        changesetSplitRows(extra.filter { it.line == null || it.line.id in newIds }, newPairs, check)
    val anchors = prior.anchors.toMutableMap()
    val tail = mutableMapOf<String, List<ChangesetLine>>()
    for (side in listOf("old", "new")) {
        val before = prior.anchorTail[side].orEmpty()
        val incoming = extra.mapNotNull { check(); it.line }.filter {
            changesetLineNumber(it, side) != null && if (side == "old") it.kind != "addition" else it.kind != "deletion"
        }
        if (incoming.isEmpty()) { tail[side] = before; continue }
        val window = (before + incoming).map { ChangesetDisplayRow(it.id, it) }
        changesetViewportAnchors(file.file, window, check).filterKeys { it.second == side }.forEach { (key, value) ->
            // Preserve contextBefore for previous rows: the small repair window
            // may omit their earlier neighbors, but extends contextAfter.
            val old = prior.anchors[key]
            anchors[key] = if (old != null) value.copy(contextBefore = old.contextBefore) else value
        }
        tail[side] = (before + incoming).takeLast(3)
    }
    return ChangesetRowCache(rows, split, anchors, file.file, file.changes, file.full, false, emptySet(), tail)
}

internal fun changesetRenderRows(file: ChangesetLoadedFile, full: Boolean, expanded: Set<String>, check: () -> Unit = {}, protectedViewport: ChangesetAnchor? = null): ChangesetRenderedRows {
    check()
    val cache = file.rowCache?.takeIf { it.matches(file, full, expanded, protectedViewport) }
        ?: changesetBuildRowCache(file, full, expanded, check, protectedViewport)
    return ChangesetRenderedRows(file, full, expanded, cache.rows, cache.splitRows, cache.anchors, protectedViewport)
}

/** Cached with the rows. Scrolling then does one map lookup, independent of diff size. */
internal fun changesetViewportAnchors(file: ChangesetFile, rows: List<ChangesetDisplayRow>, check: () -> Unit = {}): Map<Pair<String, String>, ChangesetAnchor> = buildMap {
    for (side in listOf("old", "new")) {
        fun number(line: ChangesetLine) = if (side == "old") line.oldLine else line.newLine
        val lines = rows.mapNotNull { check(); it.line }.filter { check(); number(it) != null && if (side == "old") it.kind != "addition" else it.kind != "deletion" }
        lines.forEachIndexed { index, line ->
            check()
            val n = checkNotNull(number(line))
            val before = ArrayList<ChangesetBytes>(3)
            for (distance in 1..3) {
                val neighbor = lines.getOrNull(index - distance) ?: break
                if (number(neighbor) != n - distance) break
                before.add(0, neighbor.content)
            }
            val after = ArrayList<ChangesetBytes>(3)
            for (distance in 1..3) {
                val neighbor = lines.getOrNull(index + distance) ?: break
                if (number(neighbor) != n + distance) break
                after.add(neighbor.content)
            }
            put(line.id to side, ChangesetAnchor(path = if (side == "old") file.oldPath ?: file.path else file.path,
                side = side, startLine = n, endLine = n, quotedLines = listOf(line.content), contextBefore = before, contextAfter = after))
        }
    }
}
