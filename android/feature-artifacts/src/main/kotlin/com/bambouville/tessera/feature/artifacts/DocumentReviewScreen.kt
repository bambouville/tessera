package com.bambouville.tessera.feature.artifacts

import android.content.ClipData
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.*
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.bambouville.tessera.core.bridge.ChangesetComment
import com.bambouville.tessera.design.*
import com.bambouville.tessera.feature.artifacts.viewers.LocalDocumentReview
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

@Composable
private fun DocumentWideComposer(controller: DocumentReviewController, state: DocumentReviewState,
    composer: ChangesetComment, modifier: Modifier) {
    val position by controller.composerPosition.collectAsStateWithLifecycle()
    var origin by remember { mutableStateOf(Offset.Zero) }
    Layout(content = {
        ReviewInlineComposer("document", stringResource(R.string.document_quote), documentQuote(composer), composer.text,
            controller::editComment, controller::cancelComment, controller::addComment,
            enabled = !state.busy && state.ready && composer.placement != "noLongerOnPage",
            error = if (state.error || state.storageError) stringResource(
                if (state.storageError) R.string.document_storage_failed
                else if (state.saveTooLarge) R.string.document_save_too_large
                else R.string.document_review_failed
            ) else null)
    }, modifier = modifier.onGloballyPositioned { origin = it.localToWindow(Offset.Zero) }) { measurables, constraints ->
        val bounds = position?.takeIf {
            it.anchor == composer.anchor && it.generation == state.generation && composer.placement != "noLongerOnPage"
        }?.bounds?.translate(-origin)
        val margin = 8.dp.roundToPx()
        val gap = 4.dp.roundToPx()
        val height = constraints.maxHeight
        val width = constraints.maxWidth
        val innerHeight = (height - 2 * margin).coerceAtLeast(0)
        val above = bounds?.let { (it.top.roundToInt() - gap - margin).coerceIn(0, innerHeight) } ?: 0
        val below = bounds?.let { (height - margin - gap - it.bottom.roundToInt()).coerceIn(0, innerHeight) } ?: 0
        val room = maxOf(above, below)
        val maxHeight = minOf(340.dp.roundToPx(), if (room >= 120.dp.roundToPx()) room else innerHeight)
        val card = measurables.single().measure(Constraints(
            maxWidth = minOf(reviewInlineCardWidth.roundToPx(), (width - 2 * margin).coerceAtLeast(0)),
            maxHeight = maxHeight,
        ))
        val offset = documentComposerOffset(bounds, width, height, card.width, card.height, margin, gap)
        layout(width, height) { card.place(offset.x, offset.y) }
    }
}

internal fun documentComposerOffset(bounds: Rect?, width: Int, height: Int, cardWidth: Int, cardHeight: Int,
    margin: Int, gap: Int): IntOffset {
    val rightmost = (width - cardWidth - margin).coerceAtLeast(margin)
    val bottommost = (height - cardHeight - margin).coerceAtLeast(margin)
    val left = bounds?.left?.roundToInt() ?: (width - cardWidth) / 2
    val below = bounds?.bottom?.roundToInt()?.plus(gap)
    val above = bounds?.top?.roundToInt()?.minus(gap + cardHeight)
    val top = when {
        below == null -> bottommost
        below <= bottommost -> below
        above != null && above >= margin -> above
        else -> bottommost
    }
    return IntOffset(left.coerceIn(margin, rightmost), top.coerceIn(margin, bottommost))
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DocumentReviewLayout(controller: DocumentReviewController?, wide: Boolean, modifier: Modifier = Modifier,
    composerFocusChanged: (Boolean) -> Unit = {},
    content: @Composable () -> Unit) {
    if (controller == null) { Box(modifier) { content() }; return }
    SideEffect { controller.layout(wide) }
    val state by controller.state.collectAsStateWithLifecycle()
    val tokens=LocalTesseraTokens.current
    val scope=rememberCoroutineScope(); val clipboard=LocalClipboard.current
    val locked=LocalArtifactsLocked.current
    val available=state.reviewAvailable && !locked
    val enabled=state.enabled && !locked
    var submission by remember(controller) {mutableStateOf<DocumentSubmission?>(null)}
    var copySubmission by remember(controller) {mutableStateOf<DocumentSubmission?>(null)}
    var earlierExpanded by rememberSaveable(controller) { mutableStateOf(false) }
    BackHandler(available && documentReviewBack(enabled && state.composer!=null, state.sheet, state.elementMarkArmed) != DocumentReviewBack.Document) { controller.back() }
    DisposableEffect(controller) {
        controller.ensureSavedLoaded()
        onDispose { }
    }
    LaunchedEffect(available) {if(!available){submission=null;copySubmission=null}}
    LaunchedEffect(state.sheet, state.summary, state.agentId, state.ready, state.device.document,
        state.device.comments, state.comments, state.saved, state.savedStatus, state.stale, state.unconfirmed,
        state.generation, state.snapshot?.exactBytes) {
        submission=null
        copySubmission=null
        if(state.sheet==DocumentReviewSheet.Send && state.hasSendContent) {
            kotlinx.coroutines.delay(200)
            submission=controller.submission()
            copySubmission=controller.submission(copy=true,reportErrors=false)
        }
    }
    // Fence actions immediately, before the debounced effect can replace a
    // preview after an edit, route/snapshot change or recipient selection.
    val note = documentReviewNote(state.summary)
    val currentSubmission = submission?.takeIf {
        documentReviewNote(it.document.summary) == note && it.generation == state.generation &&
            it.drafts == state.device.comments && it.base == state.saved && it.recipient == state.agentId
    }
    val currentCopySubmission = copySubmission?.takeIf {
        documentReviewNote(it.document.summary) == note && it.generation == state.generation &&
            it.drafts == state.device.comments && it.base == state.saved
    }
    val snackbar = remember { SnackbarHostState() }
    val sentMessage = stringResource(R.string.review_sent)
    CompositionLocalProvider(LocalDocumentReview provides controller.takeIf { state.reviewAvailable && !locked }) {
        Box(modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().imePadding().testTag("document-review")) {
            BoxWithConstraints(Modifier.fillMaxWidth().weight(1f)) {
                val compactPhone = isReviewCompactPhone()
                val inlineComposer = wide && !compactPhone
                val composerMaximumHeight = maxHeight * reviewComposerHeightFraction(compactPhone)
                Column(Modifier.fillMaxSize()) {
                    Row(Modifier.fillMaxWidth().weight(1f)) {
                        Box(Modifier.weight(1f).fillMaxHeight()) {
                            content()
                            val composer = state.composer
                            if (inlineComposer && enabled && composer != null) {
                                DocumentWideComposer(controller, state, composer, Modifier.matchParentSize())
                            }
                        }
                        if(enabled && wide && state.rail) {
                            Box(Modifier.width(1.dp).fillMaxHeight().background(tokens.border))
                            Column(Modifier.width(300.dp).fillMaxHeight()) {
                                DocumentCommentList(controller, state, Modifier.weight(1f).testTag("document-review-rail"),
                                    earlierExpanded, { earlierExpanded = !earlierExpanded }, wide = true)
                                // Keep selection hints in the same place while writing a comment.
                                DocumentSelectionHintLine(state)
                                if (state.composer == null) DocumentReviewBar(controller, state, wide = true)
                            }
                        }
                    }
                    if(enabled) {
                        val composer=state.composer
                        // Off the rail, the hint sits above the composer or the review bar: a
                        // column sibling, so it shrinks the composer's scrolling editor and never
                        // covers its actions.
                        if (!wide || !state.rail) DocumentSelectionHintLine(state)
                        if(!inlineComposer && composer!=null) ReviewComposer("document",stringResource(R.string.document_quote),documentQuote(composer),composer.text,
                            controller::editComment,controller::cancelComment,controller::addComment,!state.busy && state.ready && composer.placement!="noLongerOnPage",modifier=Modifier.heightIn(max=composerMaximumHeight), error = if(state.error || state.storageError) stringResource(
                                if(state.storageError) R.string.document_storage_failed else if(state.saveTooLarge) R.string.document_save_too_large else R.string.document_review_failed) else null,
                            onFocus = composerFocusChanged)
                        else if (composer == null && (!wide || !state.rail)) DocumentReviewBar(controller, state, wide)

                    }
                }
            }
        }
        SnackbarHost(snackbar, Modifier.align(androidx.compose.ui.Alignment.BottomCenter).imePadding().padding(bottom = 72.dp).testTag("document-snackbar"))
        }
    }
    if(available && state.sheet==DocumentReviewSheet.Changes)ModalBottomSheet({controller.sheet(DocumentReviewSheet.None)},containerColor=tokens.panelBg,
        modifier=Modifier.testTag("document-changes-sheet")){
        val before=state.reviewedBytes;val after=state.snapshot?.bytes
        if(state.comparisonLoading) CircularProgressIndicator(Modifier.padding(24.dp))
        if(state.comparisonFailure) Text(stringResource(R.string.document_snapshot_failed),Modifier.padding(16.dp).testTag("document-comparison-failure"),color=tokens.red)
        if(before!=null && after!=null)DocumentReviewComparison(before,after,Modifier.fillMaxWidth().height(600.dp))
    }
    if(available && state.sheet==DocumentReviewSheet.Comments) ModalBottomSheet({controller.sheet(DocumentReviewSheet.None)},containerColor=tokens.panelBg,
        modifier=Modifier.testTag("document-comment-list")) {
        Column(Modifier.fillMaxWidth().heightIn(max=600.dp)) {
            DocumentCommentList(controller, state, Modifier.fillMaxWidth().weight(1f),
                earlierExpanded, { earlierExpanded = !earlierExpanded })
            DocumentSendAction(controller, state, tag = "document-list-send-review")
        }
    }
    if(available && state.sheet==DocumentReviewSheet.Agents) ReviewAgentPicker(state.agents,state.agentId,{controller.sheet(DocumentReviewSheet.None)},controller::agent)
    if(available && state.sheet==DocumentReviewSheet.Send) ModalBottomSheet({controller.sheet(DocumentReviewSheet.None)},containerColor=tokens.panelBg,
        modifier=Modifier.imePadding().testTag("document-send-sheet")) {
        val hasContent = state.hasSendContent
        ReviewSendContents("document",state.summary.orEmpty(),controller::overall,
            preview = currentSubmission?.json, failed = hasContent && currentSubmission == null && state.saveTooLarge,
            commentCount = currentSubmission?.draftIds?.size,
            pointer = if (hasContent) stringResource(R.string.document_pointer_pending) +
                (currentSubmission?.pointerPreview?.let { "\n$it" }.orEmpty()) else null, recipient={
                // One "To" row, as the change-set sheet: the agent, a chevron, and a menu that checks the choice.
                ReviewRecipientRow("document-send-agent-picker","document-send-agent-menu",state.agents,
                    state.agents.firstOrNull{it.id==state.agentId}) { id -> controller.agent(id);controller.sheet(DocumentReviewSheet.Send) }
                Text(stringResource(R.string.document_copies),Modifier.padding(vertical=8.dp),color=tokens.fgDim,style=TesseraType.rowMicro)
            },extra={
                // A refused send says why and where the review already is; a refused retry keeps its own line.
                val refusal=state.deliveryRefusal
                if(refusal!=null && !state.retryRefused) Box(Modifier.testTag("document-send-error")) { ReviewRefusalNotice("document",refusal) }
                // A concurrent save (exit 3) reloads the comments into this preview: say so, not "Could not update" (peer r9).
                else if(state.deliveryError)Text(stringResource(if(state.retryRefused)R.string.document_retry_refused else if(state.stale)R.string.document_stale else R.string.document_review_failed),Modifier.testTag("document-send-error"),color=tokens.red,style=TesseraType.bodySmall)
                if(state.unconfirmed) DocumentPendingDelivery(controller,state)

            },working=state.agents.firstOrNull{it.id==state.agentId}?.working==true,
            canCopy=hasContent && currentCopySubmission!=null && !state.busy && !state.unconfirmed,
            canSend=hasContent && currentSubmission!=null && state.agentId!=null && !state.busy && !state.unconfirmed,showSend=state.agents.isNotEmpty(),
            emptyMessage = if (hasContent) null else stringResource(R.string.document_nothing_to_send),
            copy={currentCopySubmission?.let { review -> scope.launch { controller.deliver(review) { pointer -> clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("review",pointer))) } }}},
            send={currentSubmission?.let{review->scope.launch{
                if(controller.deliver(review)==com.bambouville.tessera.design.ChangesetReviewDelivery.Delivered) snackbar.showSnackbar(sentMessage)
            }}})
    }
}
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DocumentCommentList(controller: DocumentReviewController, state: DocumentReviewState, modifier: Modifier,
    earlierExpanded: Boolean, toggleEarlier: () -> Unit, wide: Boolean = false) {
    val tokens=LocalTesseraTokens.current
    val listState = rememberLazyListState()
    LaunchedEffect(state.focus?.id, state.revealRevision, state.ordered, state.savedStatus) {
        val index = state.ordered.indexOfFirst { it.id == state.focus?.id }
        if (index >= 0) listState.scrollToItem(1 + index)
    }
    LazyColumn(modifier.background(tokens.panelBg), state = listState) {
        item {
            Column(Modifier.padding(horizontal = 12.dp)) {
                Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                    Text(stringResource(R.string.document_comments), Modifier.weight(1f), color=tokens.fg, style=TesseraType.rowTitle)
                    if (wide) TextButton(controller::toggleRail, Modifier.heightIn(min=48.dp).testTag("document-rail-toggle")) {
                        Text(stringResource(R.string.document_fold_comments), color=tokens.fgMuted)
                    }
                }
                state.saved?.review?.savedAt?.let { Text(stringResource(R.string.document_review_latest, documentReviewClock(it)),
                    Modifier.testTag("document-review-latest"), color=tokens.fgDim, style=TesseraType.rowMicro) }
                if (state.saved?.review?.document?.revision?.let { it != state.snapshot?.identity?.revision } == true && state.snapshot?.exactBytes == true) {
                    TextButton({controller.comparison()},Modifier.heightIn(min=48.dp).testTag("document-changes"),enabled=state.ready && state.composer==null){Text(stringResource(R.string.document_changes_since))}
                }
                if (state.device.document.kind == "markdown") SecondaryTabRow(if (state.source) 1 else 0, containerColor = tokens.panelBg,
                    modifier = Modifier.padding(vertical = 4.dp)) {
                    Tab(!state.source, { if (state.source) controller.toggleSource() }, Modifier.heightIn(min=48.dp).testTag("document-rendered-tab"),
                        text = { Text(stringResource(R.string.document_rendered)) })
                    Tab(state.source, { if (!state.source) controller.toggleSource() }, Modifier.heightIn(min=48.dp).testTag("document-source"),
                        text = { Text(stringResource(R.string.document_source)) })
                }
                val refusal = state.deliveryRefusal?.takeIf { !state.storageError && !state.saveTooLarge && !state.retryRefused }
                if (refusal != null) Box(Modifier.testTag("document-review-error")) { ReviewRefusalNotice("document-list", refusal, dismiss = controller::dismissRefusal) }
                else if(state.error || state.storageError) Text(stringResource(if(state.storageError)R.string.document_storage_failed else if(state.saveTooLarge)R.string.document_save_too_large else if(state.retryRefused)R.string.document_retry_refused else R.string.document_review_failed),
                    Modifier.testTag("document-review-error"), color=tokens.red, style=TesseraType.bodySmall)
                if(state.ready && state.snapshot?.exactBytes==false) Text(stringResource(R.string.document_bytes_unavailable),Modifier.testTag("document-bytes-unavailable"),color=tokens.fgDim,style=TesseraType.rowMicro)
                if(state.loadFailure) {
                    Text(stringResource(R.string.document_load_failed),Modifier.testTag("document-load-failure"),color=tokens.red,style=TesseraType.rowMicro)
                    TextButton(controller::reload,Modifier.heightIn(min=48.dp)){Text(stringResource(R.string.document_reload))}
                } else if(state.savedStatus=="notLoaded") Text(stringResource(R.string.document_load_pending),Modifier.testTag("document-load-pending"),color=tokens.fgDim,style=TesseraType.rowMicro)
                if(state.stale) Text(stringResource(R.string.document_stale),Modifier.testTag("document-stale"),color=tokens.fgMuted,style=TesseraType.rowMicro)
                if(state.unconfirmed) DocumentPendingDelivery(controller,state)
            }
        }
        if(state.ordered.isEmpty() && state.earlier.isEmpty() && state.savedStatus!="notLoaded" && !state.loadFailure)item{Text(stringResource(R.string.document_no_comments),Modifier.padding(16.dp).testTag("document-no-comments"),color=tokens.fgDim)}
        itemsIndexed(state.ordered,key={_,c->"draft:${c.id}"}){index,comment->
            if(comment.placement=="noLongerOnPage" && (index==0 || state.ordered[index-1].placement!="noLongerOnPage"))
                Text(stringResource(R.string.document_missing),Modifier.padding(16.dp).testTag("document-missing"),color=tokens.fgDim,style=TesseraType.rowMicro)
            ReviewCommentCard(documentQuote(comment), comment.text, Modifier.testTag("document-comment-${comment.id}"),
                number = index + 1, selected = state.focus?.id == comment.id,
                onClick = { controller.focus(comment) },
                onDelete = if (!state.busy) { { controller.remove(comment.id) } } else null,
                deleteLabel = stringResource(R.string.document_delete_draft, index + 1), deleteTag = "document-delete-${index+1}")
        }
        if (state.earlier.isNotEmpty()) {
            item(key = "document-earlier-toggle") {
                val description = stringResource(if (earlierExpanded) R.string.changeset_folder_expanded else R.string.changeset_folder_collapsed)
                Row(
                    Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button, onClick = toggleEarlier)
                        .semantics { stateDescription = description }.testTag("document-earlier-toggle").padding(horizontal = 16.dp),
                    verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
                ) {
                    Text(stringResource(R.string.document_earlier_comments, state.earlier.size), Modifier.weight(1f),
                        color = tokens.fg, style = TesseraType.rowTitle)
                    Icon(if (earlierExpanded) TesseraIcons.ChevronUp else TesseraIcons.ChevronDown, contentDescription = null,
                        modifier = Modifier.size(18.dp), tint = tokens.fgMuted)
                }
            }
            if (earlierExpanded) items(state.earlier, key = { "earlier:${it.id}" }) { comment ->
                val status = comment.firstSavedAt?.let { savedAt ->
                    val clock = documentReviewClock(savedAt)
                    val recipient = comment.recipient
                    if (recipient != null) stringResource(R.string.document_sent_agent, clock,
                        state.agents.firstOrNull { it.id == recipient }?.title ?: recipient)
                    else stringResource(R.string.document_saved, clock)
                }
                ReviewCommentCard(documentQuote(comment), comment.text, Modifier.testTag("document-earlier-${comment.id}"), status = status)
            }
        }
    }
}

/**
 * A quiet, passing note above the review bar or the composer, spoken once per hint; a selection
 * problem is never a page problem.
 */
@Composable
private fun DocumentSelectionHintLine(state: DocumentReviewState) {
    val hint = state.selectionHint ?: return
    val tokens = LocalTesseraTokens.current
    // Each revision is a new live-region node, so the same hint again is announced as the first was.
    key(state.selectionHintRevision) {
        Text(stringResource(when (hint) {
                DocumentSelectionHint.Frame -> R.string.document_review_frame_selection
                DocumentSelectionHint.TooLong -> R.string.document_review_selection_too_long
                DocumentSelectionHint.Refused -> R.string.document_review_selection_refused
                DocumentSelectionHint.SaveLimit -> R.string.document_save_too_large
            }),
            Modifier.fillMaxWidth().background(tokens.panelBg).padding(horizontal = 16.dp, vertical = 8.dp)
                .semantics { liveRegion = LiveRegionMode.Polite }.testTag("document-selection-hint"),
            color = tokens.fgMuted, style = TesseraType.bodySmall)
    }
}

@Composable
private fun DocumentPendingDelivery(controller: DocumentReviewController, state: DocumentReviewState) {
    val record=state.pendingDelivery ?: return
    val tokens=LocalTesseraTokens.current
    Column(Modifier.fillMaxWidth().padding(horizontal=12.dp).testTag("document-pending-delivery")) {
        Text(stringResource(R.string.document_maybe_sent,record.recipientName,documentReviewClock(record.savedAt)),color=tokens.fgMuted,style=TesseraType.rowMicro)
        Row {
            TextButton(controller::itArrived,enabled=!state.busy,modifier=Modifier.heightIn(min=48.dp).testTag("document-it-arrived")){Text(stringResource(R.string.document_it_arrived))}
            TextButton(controller::sendAgain,enabled=!state.busy,modifier=Modifier.heightIn(min=48.dp).testTag("document-send-again")){Text(stringResource(R.string.document_send_again))}
        }
    }
}
