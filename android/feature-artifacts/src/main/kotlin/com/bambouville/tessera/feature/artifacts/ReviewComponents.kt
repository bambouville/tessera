package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.semantics.*
import androidx.compose.foundation.border
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.*
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.bambouville.tessera.design.*
import kotlin.math.roundToInt

/** Window height stays keyboard-independent; unfolded/tablet rails keep their layout. */
internal fun reviewCompactPhone(smallestWidthDp: Int, heightDp: Int): Boolean =
    smallestWidthDp < 600 && reviewShortWindow(heightDp)

internal fun reviewShortWindow(heightDp: Int): Boolean = heightDp < 480

internal fun reviewCollapsesChrome(compactPhone: Boolean, composerFocused: Boolean): Boolean =
    compactPhone && composerFocused

internal fun reviewComposerHeightFraction(compactPhone: Boolean): Float = if (compactPhone) 1f else 0.65f

@Composable
internal fun reviewWindowHeightDp(): Int =
    with(LocalDensity.current) { LocalWindowInfo.current.containerSize.height.toDp().value.roundToInt() }

@Composable
internal fun isReviewCompactPhone(): Boolean =
    reviewCompactPhone(LocalConfiguration.current.smallestScreenWidthDp, reviewWindowHeightDp())

/**
 * Shared by patch and document review; callers own anchors, persistence and delivery.
 * A standard (non-modal) bottom sheet docked above the keyboard: the page stays
 * readable above it, and Back, Escape and Cancel close it without losing the anchor.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ReviewComposer(tag: String, heading: String, quote: String, text: String, onText: (String) -> Unit,
    cancel: () -> Unit, add: () -> Unit, enabled: Boolean, modifier: Modifier = Modifier,
    outdated: Boolean = false, tooLarge: Boolean = false, error: String? = null, onFocus: (Boolean) -> Unit = {},
    tooLong: Boolean = false) {
    ReviewComposerContent(tag, heading, quote, text, onText, cancel, add, enabled, modifier,
        outdated, tooLarge, error, onFocus, tooLong, inline = false)
}

internal val reviewInlineCardWidth = 560.dp

@Composable
internal fun ReviewInlineComposer(tag: String, heading: String, quote: String, text: String, onText: (String) -> Unit,
    cancel: () -> Unit, add: () -> Unit, enabled: Boolean, modifier: Modifier = Modifier,
    outdated: Boolean = false, tooLarge: Boolean = false, error: String? = null, tooLong: Boolean = false,
    onFocus: (Boolean) -> Unit = {}) {
    ReviewComposerContent(tag, heading, quote, text, onText, cancel, add, enabled, modifier.widthIn(max = reviewInlineCardWidth),
        outdated, tooLarge, error, onFocus, tooLong, inline = true)
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ReviewComposerContent(tag: String, heading: String, quote: String, text: String, onText: (String) -> Unit,
    cancel: () -> Unit, add: () -> Unit, enabled: Boolean, modifier: Modifier,
    outdated: Boolean, tooLarge: Boolean, error: String?, onFocus: (Boolean) -> Unit, tooLong: Boolean, inline: Boolean) {
    val tokens=LocalTesseraTokens.current
    val canAdd = enabled && text.isNotBlank() && !tooLong
    Surface(color = tokens.panelBg,
        shape = if (inline) RoundedCornerShape(12.dp) else RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp),
        border = if (inline) BorderStroke(Dp.Hairline, tokens.borderStrong) else null,
        shadowElevation = if (inline) 1.dp else 3.dp,
        modifier=modifier.fillMaxWidth().testTag("$tag-composer").onPreviewKeyEvent { event ->
            if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
            when {
                event.key == Key.Escape -> { cancel(); true }
                (event.key == Key.Enter || event.key == Key.NumPadEnter) && (event.isCtrlPressed || event.isMetaPressed) -> {
                    if (canAdd) add()
                    true
                }
                else -> false
            }
        }) {
        Column(Modifier.fillMaxWidth().padding(start=16.dp,end=16.dp,top=16.dp,bottom=8.dp)) {
            // Keep actions fixed while quotes and multi-line text can scroll
            // in short landscape/freeform windows above the IME.
            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).testTag("$tag-composer-editor"),
                verticalArrangement=Arrangement.spacedBy(8.dp)) {
                Text(heading,Modifier.testTag("$tag-composer-heading"),color=tokens.fgMuted,style=TesseraType.rowMeta,
                    maxLines=2,overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis)
                if(outdated) Text(stringResource(R.string.changeset_outdated),color=tokens.fgDim,style=TesseraType.rowMicro)
                if(quote.isNotEmpty()) Text(quote,Modifier.fillMaxWidth().heightIn(max=100.dp)
                    .background(tokens.inputBg,RoundedCornerShape(8.dp)).padding(horizontal=12.dp,vertical=8.dp)
                    .verticalScroll(rememberScrollState()).testTag("$tag-composer-quote"),color=tokens.fgMuted,style=TesseraType.code)
                val focus=LocalArtifactTextFocus.current
                DisposableEffect(focus) { onDispose { focus?.note("$tag-comment",false) } }
                val currentOnFocus by rememberUpdatedState(onFocus)
                DisposableEffect(Unit) { onDispose { currentOnFocus(false) } }
                val requester=remember { FocusRequester() }
                LaunchedEffect(Unit) { requester.requestFocus() }
                OutlinedTextField(text,onText,Modifier.fillMaxWidth().focusRequester(requester).testTag("$tag-comment-text")
                    .onFocusChanged { focus?.note("$tag-comment",it.isFocused); currentOnFocus(it.isFocused) },label={Text(stringResource(R.string.changeset_comment))},maxLines=4)
                if(tooLarge) Text(stringResource(R.string.changeset_review_too_large),color=tokens.red,style=TesseraType.bodySmall)
                if(tooLong) Text(stringResource(R.string.changeset_comment_too_long),Modifier.testTag("$tag-composer-too-long"),
                    color=tokens.red,style=TesseraType.bodySmall)
                else if(error != null) Text(error,Modifier.testTag("$tag-composer-error"),color=tokens.red,style=TesseraType.bodySmall)
            }
            FlowRow(Modifier.fillMaxWidth().padding(top = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                verticalArrangement = Arrangement.spacedBy(4.dp)) {
                ReviewComposerButton(R.string.changeset_cancel, "$tag-cancel-comment", cancel)
                ReviewComposerButton(R.string.changeset_add_comment, "$tag-add-comment", add, enabled = canAdd, prominent = true)
            }
        }
    }
}

@Composable
private fun ReviewComposerButton(label: Int, tag: String, onClick: () -> Unit, enabled: Boolean = true, prominent: Boolean = false) {
    val tokens = LocalTesseraTokens.current
    Box(Modifier.testTag(tag).clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .minimumInteractiveComponentSize(), contentAlignment = Alignment.Center) {
        Box(Modifier.background(if (prominent && enabled) tokens.accentSoft else tokens.inputBg, CircleShape)
            .border(Dp.Hairline, tokens.border, CircleShape).heightIn(min = 30.dp)
            .padding(horizontal = 12.dp, vertical = 4.dp), contentAlignment = Alignment.Center) {
            Text(stringResource(label), color = if (enabled) tokens.fg else tokens.fgFaint,
                style = TesseraType.rowMicro.copy(fontSize = 12.sp, fontWeight = if (prominent) FontWeight.SemiBold else FontWeight.Normal))
        }
    }
}

/** The one filled action: Send with the draft count (the picker beside it names the agent), or Copy without agents. */
@Composable
internal fun reviewSendLabel(agent: ChangesetAgentChoice?, hasAgents: Boolean, count: Int): String = when {
    agent != null -> stringResource(R.string.review_send_with_count, count)
    hasAgents -> stringResource(R.string.changeset_send_review)
    else -> stringResource(R.string.review_copy_count, count)
}

@Composable
internal fun ReviewBar(tag: String, count: String, agent: ChangesetAgentChoice?, hasAgents: Boolean, busy: Boolean,
    picker: () -> Unit, send: () -> Unit, comments: (() -> Unit)? = null, draftCount: Int = 0, pickerTag: String = "$tag-agent-picker") {
    val tokens=LocalTesseraTokens.current
    Surface(color=tokens.panelBg,shadowElevation=3.dp,modifier=Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min=64.dp).padding(horizontal=8.dp,vertical=8.dp),
            verticalAlignment=androidx.compose.ui.Alignment.CenterVertically) {
            Box(Modifier.weight(1f).heightIn(min=48.dp).then(if(comments!=null) Modifier.clickable(onClick=comments) else Modifier)
                .padding(horizontal=8.dp).testTag("$tag-count"),contentAlignment=androidx.compose.ui.Alignment.CenterStart) {
                Text(count,color=tokens.fgMuted,style=TesseraType.bodySmall,maxLines=2,overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis)
            }
            Button(send,enabled=!busy,modifier=Modifier.heightIn(min=48.dp).widthIn(max=260.dp).testTag("$tag-send-review")) {
                Text(reviewSendLabel(agent,hasAgents,draftCount),maxLines=1,overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis)
            }
            // Split-button style recipient choice next to the one filled action.
            if(hasAgents) IconButton(picker,Modifier.size(48.dp).testTag(pickerTag)) {
                Icon(TesseraIcons.ChevronDown,stringResource(R.string.changeset_choose_agent),tint=tokens.fgMuted)
            }
        }
    }
}

/**
 * One comment as a card: an optional pin number and status, the quote, the comment.
 * Drafts carry no label row; long-press (or the accessibility action) offers Delete.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ReviewCommentCard(quote: String, text: String, modifier: Modifier = Modifier, number: Int? = null,
    status: String? = null, selected: Boolean = false, onClick: (() -> Unit)? = null,
    onDelete: (() -> Unit)? = null, deleteLabel: String = "", deleteTag: String = "") {
    val tokens=LocalTesseraTokens.current
    var menu by remember { mutableStateOf(false) }
    val delete=stringResource(R.string.review_delete)
    Box(Modifier.fillMaxWidth().padding(horizontal=12.dp,vertical=4.dp)) {
        // The caller's modifier (its test tag) sits on the clickable card, which merges its text.
        Surface(shape=RoundedCornerShape(12.dp),color=if(selected) tokens.accentSoft else tokens.panelBg,
            border=BorderStroke(1.dp,if(selected) tokens.borderStrong else tokens.border),
            modifier=modifier.fillMaxWidth().heightIn(min=48.dp)
                .semantics {
                    this.selected = selected
                    if(onDelete!=null) customActions=listOf(CustomAccessibilityAction(deleteLabel.ifEmpty { delete }) { onDelete(); true })
                }
                .then(if(onClick!=null || onDelete!=null) Modifier.combinedClickable(
                    onClick={ onClick?.invoke() },
                    onLongClick=onDelete?.let { { menu=true } },
                    onLongClickLabel=if(onDelete!=null) deleteLabel.ifEmpty { delete } else null) else Modifier)) {
            Column(Modifier.padding(horizontal=12.dp,vertical=10.dp),verticalArrangement=Arrangement.spacedBy(6.dp)) {
                if(number!=null || status!=null) Row(verticalAlignment=androidx.compose.ui.Alignment.CenterVertically,
                    horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                    number?.let { Text(it.toString(),Modifier.background(tokens.inputBg,androidx.compose.foundation.shape.CircleShape)
                        .padding(horizontal=7.dp,vertical=1.dp),color=tokens.fgMuted,style=TesseraType.rowMicro) }
                    status?.let { Text(it,color=tokens.fgDim,style=TesseraType.rowMicro,maxLines=1,overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis) }
                }
                if(quote.isNotEmpty()) Text(quote,color=tokens.fgMuted,style=TesseraType.code,maxLines=6,overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis)
                Text(text,color=tokens.fg,style=TesseraType.bodySmall)
            }
        }
        DropdownMenu(menu && onDelete!=null,{ menu=false }) {
            DropdownMenuItem(text={ Text(delete) },leadingIcon={ Icon(TesseraIcons.Trash,null) },
                onClick={ menu=false; onDelete?.invoke() },
                modifier=Modifier.testTag(deleteTag).semantics { contentDescription=deleteLabel.ifEmpty { delete } })
        }
    }
}

/** Why the last Send did not reach the agent, and where its review already sits on the host. */
@Composable
internal fun ReviewRefusalNotice(tag: String, refusal: ReviewRefusal, modifier: Modifier = Modifier, dismiss: (() -> Unit)? = null) {
    val tokens=LocalTesseraTokens.current
    val reason=stringResource(when(refusal.reason) {
        ReviewRefusalReason.AgentUnavailable -> R.string.review_refused_agent
        ReviewRefusalReason.FilesChanged -> R.string.review_refused_files_changed
        ReviewRefusalReason.HostWriteFailed -> R.string.review_refused_host_write
        ReviewRefusalReason.NotSent -> R.string.review_refused_not_sent
    })
    Row(modifier.fillMaxWidth().testTag("$tag-refusal"),verticalAlignment=androidx.compose.ui.Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(vertical=8.dp),verticalArrangement=Arrangement.spacedBy(4.dp)) {
            Text(reason,color=tokens.red,style=TesseraType.bodySmall)
            refusal.detail?.takeIf { it.isNotBlank() }?.let { Text(it,Modifier.testTag("$tag-refusal-detail"),color=tokens.fgMuted,style=TesseraType.rowMicro) }
            refusal.path?.let { Text(stringResource(R.string.review_saved_at,it),Modifier.testTag("$tag-refusal-path"),color=tokens.fgMuted,style=TesseraType.code) }
        }
        dismiss?.let { TextButton(it,Modifier.heightIn(min=48.dp).testTag("$tag-refusal-dismiss")) { Text(stringResource(R.string.review_dismiss)) } }
    }
}
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ReviewAgentPicker(agents: List<ChangesetAgentChoice>, selected: String?, dismiss: () -> Unit, select: (String) -> Unit) {
    val tokens=LocalTesseraTokens.current
    ModalBottomSheet(dismiss,containerColor=tokens.panelBg) {
        Text(stringResource(R.string.changeset_choose_agent),Modifier.padding(16.dp),color=tokens.fg)
        LazyColumn { items(agents,key={it.id}) { agent ->
            Column(Modifier.fillMaxWidth().heightIn(min=48.dp).clickable {select(agent.id)}.padding(16.dp)) {
                Text(agent.title+if(agent.id==selected)" ✓" else "",color=tokens.fg)
                Text(agent.cwd.orEmpty(),color=tokens.fgDim,style=TesseraType.rowMicro)
            }
        } }
    }
}
/**
 * The send sheet's recipient as one 48 dp row: "To" leading, the agent trailing
 * with a chevron; tapping it offers the other agents, the chosen one checked.
 */
@Composable
internal fun ReviewRecipientRow(tag: String, menuTag: String, agents: List<ChangesetAgentChoice>, selected: ChangesetAgentChoice?,
    select: (String) -> Unit) {
    val tokens=LocalTesseraTokens.current
    var choosing by remember { mutableStateOf(false) }
    Box {
        Row(Modifier.fillMaxWidth().heightIn(min=48.dp)
            .clickable(enabled=agents.isNotEmpty(),role=Role.Button) { choosing=true }
            .padding(vertical=8.dp).testTag(tag),verticalAlignment=androidx.compose.ui.Alignment.CenterVertically) {
            Text(stringResource(R.string.review_to),color=tokens.fgMuted,style=TesseraType.bodySmall)
            // The agent takes what's left and ellipsizes, so a long title never pushes out the chevron.
            Spacer(Modifier.width(8.dp))
            Text(selected?.title ?: stringResource(R.string.changeset_choose_agent),Modifier.weight(1f),color=tokens.fg,style=TesseraType.bodySmall,
                maxLines=1,overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis,textAlign=androidx.compose.ui.text.style.TextAlign.End)
            if(agents.isNotEmpty()) Icon(TesseraIcons.ChevronDown,contentDescription=null,tint=tokens.fgMuted,
                modifier=Modifier.padding(start=4.dp).size(18.dp))
        }
        DropdownMenu(choosing,{ choosing=false },modifier=Modifier.testTag(menuTag)) {
            agents.forEach { agent ->
                DropdownMenuItem(text={ Text(agent.title) },
                    trailingIcon={ if(agent.id==selected?.id) Icon(TesseraIcons.Check,contentDescription=null) },
                    onClick={ choosing=false; select(agent.id) })
            }
        }
    }
}

@Composable
internal fun ReviewSendContents(tag: String, overall: String, editOverall: (String) -> Unit, preview: String?, failed: Boolean,
    commentCount: Int?, pointer: String?, recipient: @Composable () -> Unit, extra: @Composable () -> Unit = {}, working: Boolean,
    canCopy: Boolean, canSend: Boolean, showSend: Boolean, previewMessage: String? = null, emptyMessage: String? = null,
    copy: () -> Unit, send: () -> Unit) {
    val tokens=LocalTesseraTokens.current
    val keyboard = LocalSoftwareKeyboardController.current
    var previewOpen by remember { mutableStateOf(false) }
    val previewLabel = stringResource(R.string.review_preview)
    val previewStatus = if (preview == null) {
        previewMessage ?: emptyMessage ?: stringResource(if (failed) R.string.changeset_review_too_large else R.string.changeset_loading)
    } else null
    val countLabel = commentCount?.takeIf { previewStatus == null }?.let {
        pluralStringResource(R.plurals.document_chrome_count, it, it)
    }
    val previewDescription = countLabel?.let { stringResource(R.string.review_preview_description, previewLabel, it) } ?: previewLabel
    val statusColor = if (failed || previewMessage != null) tokens.red else tokens.fgMuted
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp)) {
        Text(stringResource(R.string.changeset_send_review),color=tokens.fg,style=TesseraType.rowTitle)
        val focus=LocalArtifactTextFocus.current
        DisposableEffect(focus) {onDispose{focus?.note("$tag-overall",false)}}
        OutlinedTextField(overall,editOverall,Modifier.fillMaxWidth().testTag("$tag-overall-note")
            .onFocusChanged{focus?.note("$tag-overall",it.isFocused)},label={Text(stringResource(R.string.changeset_overall))})
        recipient()
        pointer?.let {Text(it,Modifier.fillMaxWidth().padding(vertical=8.dp).testTag("$tag-pointer-preview"),color=tokens.fg,style=TesseraType.code)}
        extra()
        Text(stringResource(R.string.changeset_receives),Modifier.padding(vertical=8.dp),color=tokens.fgMuted,style=TesseraType.rowMicro)
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp)
                .clickable(enabled = preview != null, role = Role.Button) {
                    keyboard?.hide()
                    previewOpen = true
                }
                .padding(vertical = 8.dp).testTag("$tag-preview-row")
                .semanticsLabel(previewDescription),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(previewLabel, Modifier.clearAndSetSemantics { }, color = tokens.fgMuted, style = TesseraType.bodySmall)
            if (countLabel != null) {
                Text(countLabel, Modifier.weight(1f).clearAndSetSemantics { }, color = tokens.fg,
                    style = TesseraType.bodySmall, textAlign = TextAlign.End)
            } else {
                Spacer(Modifier.weight(1f))
            }
            Icon(TesseraIcons.ChevronRight, contentDescription = null, modifier = Modifier.size(18.dp), tint = tokens.fgMuted)
        }
        if (previewStatus != null) Text(previewStatus, color = statusColor, style = TesseraType.bodySmall)
        if(working)Text(stringResource(R.string.changeset_queue_hint),color=tokens.fgDim,style=TesseraType.rowMicro)
        Row(Modifier.fillMaxWidth().padding(top=8.dp),horizontalArrangement=Arrangement.spacedBy(8.dp,androidx.compose.ui.Alignment.End)) {
            if(showSend) OutlinedButton(copy,enabled=canCopy,modifier=Modifier.heightIn(min=48.dp).testTag("$tag-copy")){Text(stringResource(R.string.changeset_copy))}
            else Button(copy,enabled=canCopy,modifier=Modifier.heightIn(min=48.dp).testTag("$tag-copy")){Text(stringResource(R.string.changeset_copy))}
            if(showSend)Button(send,enabled=canSend,modifier=Modifier.heightIn(min=48.dp).testTag("$tag-confirm-send")){Text(stringResource(R.string.changeset_send))}
        }
    }
    if (previewOpen) {
        ReviewPreviewDialog(tag, previewLabel, preview, previewStatus, onDismiss = { previewOpen = false })
    }
}

@Composable
private fun ReviewPreviewDialog(tag: String, title: String, json: String?, status: String?, onDismiss: () -> Unit) {
    val tokens = LocalTesseraTokens.current
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        Surface(Modifier.fillMaxSize(), color = tokens.panelBg) {
            Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f).semantics { heading() }, color = tokens.fg, style = TesseraType.rowTitle)
                    TesseraIconButton(TesseraIcons.Close, stringResource(R.string.artifacts_close), onDismiss)
                }
                Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp)) {
                    if (json != null) {
                        SelectionContainer {
                            Text(json, Modifier.fillMaxWidth().testTag("$tag-preview"), color = tokens.fgMuted, style = TesseraType.code)
                        }
                    } else if (status != null) {
                        Text(status, color = tokens.fgMuted, style = TesseraType.bodySmall)
                    }
                }
            }
        }
    }
}


/** Phone toolbar replacement and wide rail footer. Delivery and recipient choice stay in the send sheet. */
@Composable
internal fun DocumentReviewBar(controller: DocumentReviewController, state: DocumentReviewState, wide: Boolean) {
    val tokens = LocalTesseraTokens.current
    val problem = documentChromeProblem(state)
    val marksOnRequest = state.enabled && documentMarksOnRequest(state.device.document.kind, state.source)
    val drafts = state.device.comments.size
    val count = if (marksOnRequest && state.mark) stringResource(R.string.document_mark_element_hint)
        // This review's drafts only; earlier reviews' comments are not sent again.
        else if (drafts == 0) stringResource(R.string.document_no_comments)
        else pluralStringResource(R.plurals.document_chrome_count, drafts, drafts)
    val problemText = when (problem) {
        DocumentChromeProblem.SendFailed -> stringResource(R.string.document_chrome_send_failed)
        DocumentChromeProblem.PendingDelivery -> stringResource(R.string.document_chrome_pending)
        DocumentChromeProblem.Conflict -> stringResource(R.string.document_chrome_conflict)
        DocumentChromeProblem.Unreadable -> stringResource(R.string.document_chrome_retry)
        DocumentChromeProblem.Changed -> stringResource(R.string.document_chrome_changed)
        DocumentChromeProblem.Loading -> stringResource(R.string.document_chrome_loading)
        null -> null
    }
    val problemButton: (@Composable (Modifier) -> Unit)? = if (problem == null || problemText == null) null else { modifier ->
        OutlinedButton({ when (problem) {
            DocumentChromeProblem.SendFailed -> controller.sheet(DocumentReviewSheet.Send)
            DocumentChromeProblem.PendingDelivery -> controller.sheet(DocumentReviewSheet.Comments)
            DocumentChromeProblem.Conflict -> controller.sheet(DocumentReviewSheet.Send)
            DocumentChromeProblem.Unreadable -> controller.retryPage()
            DocumentChromeProblem.Changed -> controller.comparison()
            DocumentChromeProblem.Loading -> controller.reload()
        } }, modifier.heightIn(min = 48.dp).testTag("document-problem-${problem.name}"), enabled = !state.busy,
            colors = ButtonDefaults.outlinedButtonColors(contentColor = tokens.red)) {
            Text(problemText, maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
        }
    }
    // The 300 dp rail can't hold a problem beside Send: the row measured the problem
    // first and left Send a sliver. As on iOS, the problem sits on its own line above,
    // and Send wraps under the count when the row can't hold both (a long agent name).
    val rail = wide && state.rail
    val stacked = rail && problemButton != null
    val items: @Composable RowScope.() -> Unit = {
        TextButton({ if (wide && !state.rail) controller.toggleRail() else controller.sheet(DocumentReviewSheet.Comments) },
            Modifier.weight(1f).heightIn(min = 48.dp).testTag("document-count")) {
            Icon(TesseraIcons.Comment, contentDescription = null, tint = tokens.fgMuted, modifier = Modifier.size(18.dp))
            Spacer(Modifier.width(8.dp))
            Text(count, Modifier.weight(1f, fill = false), maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
                color = tokens.fgMuted, style = TesseraType.bodySmall)
        }
        if (marksOnRequest) {
            val label = stringResource(R.string.document_mark_element)
            val value = stringResource(if (state.mark) R.string.document_mode_on else R.string.document_mode_off)
            IconToggleButton(checked = state.mark, onCheckedChange = { controller.toggleElementMark() },
                modifier = Modifier.sizeIn(minWidth=48.dp,minHeight=48.dp).testTag("document-mark-element")
                    .semantics { contentDescription = label; stateDescription = value }) {
                val color = if (state.mark) tokens.fg else tokens.fgMuted
                Canvas(Modifier.size(22.dp)) {
                    val inset = 2.dp.toPx(); val corner = 5.dp.toPx(); val stroke = 1.5.dp.toPx()
                    for ((x, dx) in listOf(inset to corner, size.width - inset to -corner))
                        for ((y, dy) in listOf(inset to corner, size.height - inset to -corner)) {
                            drawLine(color, Offset(x, y), Offset(x + dx, y), stroke)
                            drawLine(color, Offset(x, y), Offset(x, y + dy), stroke)
                        }
                }
            }
        }
        if (problemButton != null) {
            if (!stacked) problemButton(Modifier.widthIn(max = 220.dp))
            if (wide) DocumentSendAction(controller, state)
        } else {
            Button({ controller.sheet(DocumentReviewSheet.Send) }, Modifier.heightIn(min = 48.dp).widthIn(max = 260.dp).testTag("document-send-review"),
                enabled = !state.busy) {
                Text(documentSendLabel(state), maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
            }
        }
    }
    Surface(color = tokens.panelBg, shadowElevation = 3.dp, modifier = Modifier.fillMaxWidth().testTag("document-review-bar")) {
    Column(Modifier.fillMaxWidth()) {
        if (stacked) problemButton(Modifier.padding(start = 8.dp, end = 8.dp, top = 8.dp))
        val line = Modifier.fillMaxWidth().heightIn(min = 64.dp).padding(horizontal = 8.dp, vertical = 8.dp)
        if (rail) FlowRow(line, horizontalArrangement = Arrangement.spacedBy(4.dp, androidx.compose.ui.Alignment.End),
            verticalArrangement = Arrangement.spacedBy(4.dp), itemVerticalAlignment = androidx.compose.ui.Alignment.CenterVertically) { items() }
        else Row(line, verticalAlignment = androidx.compose.ui.Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) { items() }
    }
    }
}

@Composable
private fun documentSendLabel(state: DocumentReviewState): String =
    reviewSendLabel(state.agents.firstOrNull { it.id == state.agentId }, false, state.device.comments.size)

@Composable
internal fun DocumentSendAction(controller: DocumentReviewController, state: DocumentReviewState, tag: String = "document-send-review") {
    Button({ controller.sheet(DocumentReviewSheet.Send) }, Modifier.heightIn(min=48.dp).widthIn(max=260.dp).testTag(tag),
        enabled = state.ready && !state.busy && !state.unconfirmed && state.savedStatus != "notLoaded" && state.snapshot?.exactBytes == true && !state.storageError) {
        Text(documentSendLabel(state), maxLines=1, overflow=androidx.compose.ui.text.style.TextOverflow.Ellipsis)
    }
}

@Composable
internal fun DocumentCommentModeButton(state: DocumentReviewState, isOn: Boolean, toggle: () -> Unit) {
    val tokens = LocalTesseraTokens.current
    val label = stringResource(R.string.document_comment_mode)
    val mode = stringResource(if (isOn) R.string.document_mode_on else R.string.document_mode_off)
    val value = pluralStringResource(R.plurals.document_comment_mode_value, state.device.comments.size, mode, state.device.comments.size)
    val problem = documentChromeProblem(state) != null
    val accessibleValue = if (problem) value + ", " + stringResource(R.string.document_mode_problem) else value
    // On, a circle like the bar's other icon buttons' press, and as iOS draws it
    // in its capsule bar.
    val shape = androidx.compose.foundation.shape.CircleShape
    Box(Modifier.size(48.dp).semantics(mergeDescendants = true) {
        contentDescription = label
        stateDescription = accessibleValue
        selected = isOn
        role = androidx.compose.ui.semantics.Role.Switch
    }.clickable(onClick = toggle).testTag("document-comment-mode"), contentAlignment = androidx.compose.ui.Alignment.Center) {
        Box(Modifier.size(32.dp).background(if (isOn) tokens.inputBg else androidx.compose.ui.graphics.Color.Transparent, shape)
            .border(1.dp, if (isOn) tokens.borderStrong else androidx.compose.ui.graphics.Color.Transparent, shape),
            contentAlignment = androidx.compose.ui.Alignment.Center) {
            // The bar's icon set and size (TesseraIconButton draws its icons at 22 dp).
            androidx.compose.material3.Icon(
                if (isOn) com.bambouville.tessera.design.TesseraIcons.CommentFilled else com.bambouville.tessera.design.TesseraIcons.Comment,
                contentDescription = null, tint = tokens.fgMuted, modifier = Modifier.size(22.dp))
            if (state.device.comments.isNotEmpty()) Text(state.device.comments.size.toString(),
                Modifier.align(androidx.compose.ui.Alignment.TopEnd).background(tokens.panelBg, androidx.compose.foundation.shape.CircleShape)
                    .padding(horizontal=3.dp).testTag("document-mode-badge"), color=tokens.fg, style=TesseraType.rowMicro)
            if (problem) Box(Modifier.align(androidx.compose.ui.Alignment.BottomEnd).size(5.dp)
                .background(tokens.red, androidx.compose.foundation.shape.CircleShape).testTag("document-mode-problem"))
        }
    }
}
