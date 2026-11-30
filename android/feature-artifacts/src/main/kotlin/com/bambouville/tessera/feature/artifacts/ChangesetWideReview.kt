package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.core.bridge.ChangesetBytes
import com.bambouville.tessera.design.*
import java.util.Base64
import kotlin.math.roundToInt

@Composable
internal fun ChangesetWideToolbar(state: ChangesetReviewState, controller: ChangesetReviewController,
    tree: ChangesetFileTree,
    filesVisible: Boolean, toggleFiles: () -> Unit, splitAllowed: Boolean, split: Boolean, wrap: Boolean,
    commentsVisible: Boolean, toggleComments: () -> Unit, send: () -> Unit, source: @Composable (Modifier) -> Unit) {
    val tokens = LocalTesseraTokens.current
    val locked = LocalArtifactsLocked.current
    var options by remember { mutableStateOf(false) }
    LaunchedEffect(locked) { if (locked) options = false }
    val count = state.summaries.size + state.omittedFiles
    val totals = remember(state.summaries, state.omittedFiles, state.probe?.fingerprint?.complete) {
        state.summaries.takeIf { state.omittedFiles == 0 && state.probe?.fingerprint?.complete == true }?.let { files ->
            val additions = files.sumOf { it.additions ?: 0 }
            val deletions = files.sumOf { it.deletions ?: 0 }
            (additions to deletions).takeIf { files.all { f -> f.binary || f.additions != null && f.deletions != null } }
        }
    }
    val fileID = state.current?.file?.id
    val changeCount = state.current?.targets?.size ?: 0
    Row(Modifier.fillMaxWidth().height(56.dp).background(tokens.panelBg).padding(end = 8.dp)
        .testTag("changeset-navigation"), verticalAlignment = Alignment.CenterVertically) {
        ChangesetIconButton(TesseraIcons.ListBullet, R.string.changeset_file_list, "changeset-toggle-files",
            toggleFiles, enabled = state.file != null && !locked, selected = filesVisible)
        source(Modifier.weight(2f))
        Row(Modifier.weight(1f), horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(pluralStringResource(R.plurals.changeset_file_count, count, count),
                Modifier.weight(1f, fill = false).testTag("changeset-files-count"), color = tokens.fg, style = TesseraType.rowMeta,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            totals?.let { ChangesetLineTotals(it.first, it.second) }
        }
        Text(pluralStringResource(R.plurals.changeset_viewed_progress, count, state.viewed.size, count),
            Modifier.padding(horizontal = 6.dp).testTag("changeset-viewed-progress"), color = tokens.fgMuted,
            style = TesseraType.rowMicro, maxLines = 1)
        Box(Modifier.width(1.dp).height(24.dp).background(tokens.border))
        val canStep = state.file != null && state.showsNavigation && !locked
        ChangesetIconButton(TesseraIcons.ArrowUp, R.string.changeset_previous_change, "changeset-previous-change",
            { controller.stepChange(false, tree) }, enabled = canStep)
        if (changeCount > 0) {
            val position = (state.target?.takeIf { it.fileID == fileID }?.changeIndex ?: 0) + 1
            Text(stringResource(R.string.changeset_change_fraction, position, changeCount),
                Modifier.semanticsLabel(stringResource(R.string.changeset_change_position, position, changeCount)),
                color = tokens.fgMuted, style = TesseraType.rowMicro, maxLines = 1)
        }
        ChangesetIconButton(TesseraIcons.ArrowDown, R.string.changeset_next_change, "changeset-next-change",
            { controller.stepChange(true, tree) }, enabled = canStep)
        Box {
            ChangesetIconButton(TesseraIcons.Settings, R.string.changeset_view_options, "changeset-view-options",
                { options = true }, enabled = !locked)
            DropdownMenu(options, { options = false }, containerColor = tokens.panelBg) {
                ChangesetMenuHeading(R.string.changeset_layout)
                ChangesetViewOption(R.string.changeset_unified, "changeset-layout-unified", !split) {
                    if (split) controller.split(splitAllowed)
                    options = false
                }
                if (splitAllowed) ChangesetViewOption(R.string.changeset_split, "changeset-layout-split", split) {
                    if (!split) controller.split(splitAllowed)
                    options = false
                }
                HorizontalDivider(color = tokens.border)
                ChangesetMenuHeading(R.string.changeset_contents)
                ChangesetViewOption(R.string.changeset_changes, "changeset-contents-changes", !state.full, state.file != null) {
                    if (state.full) controller.full()
                    options = false
                }
                ChangesetViewOption(R.string.changeset_full, "changeset-contents-full", state.full,
                    state.file != null && (state.full || state.file !in state.fullUnavailable)) {
                    if (!state.full) controller.full()
                    options = false
                }
                HorizontalDivider(color = tokens.border)
                ChangesetViewOption(R.string.changeset_wrap, "changeset-wrap-lines", wrap) {
                    controller.wrap(false)
                    options = false
                }
            }
        }
        if (state.agentCenter) {
            val drafts = state.drafts.size
            val commentsLabel = stringResource(R.string.document_comments)
            val draftLabel = pluralStringResource(R.plurals.changeset_drafts, drafts, drafts)
            IconButton(toggleComments, Modifier.size(48.dp).testTag("changeset-count")
                .semantics { selected = commentsVisible; stateDescription = draftLabel }, enabled = !locked) {
                BadgedBox(badge = { if (drafts > 0) Badge { Text(drafts.toString()) } }) {
                    Icon(TesseraIcons.Comment, commentsLabel, tint = tokens.fgMuted)
                }
            }
            Button(send, enabled = state.canPrepareReview && !state.busy && !state.deliveryPending && !state.composer && !locked,
                modifier = Modifier.heightIn(min = 48.dp).testTag("changeset-send-review"),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp)) {
                Text(stringResource(if (state.agents.isNotEmpty()) R.string.changeset_send_review_count else R.string.review_copy_count, drafts),
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
    TesseraHairline()
}

@Composable
internal fun ChangesetMenuHeading(label: Int) {
    Text(stringResource(label), Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
        color = LocalTesseraTokens.current.fgDim, style = TesseraType.rowMicro)
}

@Composable
private fun ChangesetViewOption(label: Int, tag: String, chosen: Boolean, enabled: Boolean = true, onClick: () -> Unit) {
    DropdownMenuItem(text = { Text(stringResource(label)) }, onClick = onClick, enabled = enabled,
        leadingIcon = { Box(Modifier.size(24.dp)) { if (chosen) Icon(TesseraIcons.Check, null) } },
        modifier = Modifier.testTag(tag).semantics { selected = chosen })
}

@Composable
internal fun ChangesetWideFileHeader(state: ChangesetReviewState, controller: ChangesetReviewController,
    tree: ChangesetFileTree, copy: (String) -> Unit) {
    val path = state.file ?: return
    val tokens = LocalTesseraTokens.current
    val locked = LocalArtifactsLocked.current
    val summary = remember(state.summaries, path) { state.summaries.firstOrNull { it.path == path } }
    val absolute = "${controller.root.text}/${path.text}"
    val opener = LocalArtifactOpener.current
    // A branch comparison shows another revision's bytes; the opener reads the
    // checked-out file, so it is offered only for the working tree.
    val canOpen = opener != null && summary?.change != "deleted" && state.compareRef == null &&
        path.text.encodeToByteArray().contentEquals(path.bytes)
    val viewed = path in state.viewed
    var menu by remember(path) { mutableStateOf(false) }
    LaunchedEffect(locked) { if (locked) menu = false }
    Row(Modifier.fillMaxWidth().height(48.dp).background(tokens.panelBg).padding(start = 12.dp).testTag("changeset-file-header"),
        verticalAlignment = Alignment.CenterVertically) {
        Text(changesetDisplayPath(path.text), Modifier.weight(1f), color = tokens.fg, style = TesseraType.code,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
        ChangesetIconButton(TesseraIcons.Copy, R.string.changeset_copy_path, "changeset-copy-path",
            { copy(absolute) }, enabled = !locked)
        ChangesetLineTotals(summary?.additions, summary?.deletions, proportion = true)
        Row(Modifier.height(48.dp).testTag("changeset-viewed").toggleable(viewed, enabled = !locked, role = Role.Checkbox) {
            controller.viewed()
        }.padding(horizontal = 8.dp), horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
            Checkbox(viewed, onCheckedChange = null, enabled = !locked, modifier = Modifier.size(18.dp))
            Text(stringResource(R.string.changeset_viewed_label), color = tokens.fg, style = TesseraType.rowMicro, maxLines = 1)
        }
        if (state.agentCenter) ChangesetIconButton(TesseraIcons.Comment, R.string.changeset_comment_on_file,
            "changeset-file-comment", controller::fileComment, enabled = !locked && !state.reconcilingReview)
        Box {
            ChangesetIconButton(TesseraIcons.MoreVertical, R.string.changeset_more, "changeset-file-more",
                { menu = true }, enabled = !locked)
            DropdownMenu(menu, { menu = false }, containerColor = tokens.panelBg) {
                if (state.agentCenter) DropdownMenuItem(text = { Text(stringResource(R.string.changeset_comment_on_file)) },
                    onClick = { menu = false; controller.fileComment() }, enabled = !state.reconcilingReview,
                    modifier = Modifier.testTag("changeset-menu-file-comment"))
                DropdownMenuItem(text = { Text(stringResource(R.string.changeset_copy_path)) },
                    onClick = { menu = false; copy(absolute) }, modifier = Modifier.testTag("changeset-menu-copy-path"))
                if (canOpen) DropdownMenuItem(text = { Text(stringResource(R.string.changeset_open_file)) },
                    onClick = { menu = false; opener.open(ArtifactOpenRequest.File(controller.host, absolute, ArtifactOpenOrigin.Files)) },
                    modifier = Modifier.testTag("changeset-open-file"))
                HorizontalDivider(color = tokens.border)
                DropdownMenuItem(text = { Text(stringResource(R.string.changeset_previous_file)) },
                    onClick = { menu = false; controller.stepFile(false, tree) }, enabled = state.summaries.size >= 2,
                    modifier = Modifier.testTag("changeset-previous-file"))
                DropdownMenuItem(text = { Text(stringResource(R.string.changeset_next_file)) },
                    onClick = { menu = false; controller.stepFile(true, tree) }, enabled = state.summaries.size >= 2,
                    modifier = Modifier.testTag("changeset-next-file"))
            }
        }
    }
    TesseraHairline()
}

@Composable
private fun ChangesetIconButton(icon: androidx.compose.ui.graphics.vector.ImageVector, label: Int, tag: String,
    onClick: () -> Unit, enabled: Boolean = true, selected: Boolean? = null) {
    val tokens = LocalTesseraTokens.current
    IconButton(onClick, Modifier.size(48.dp).testTag(tag).semantics { selected?.let { this.selected = it } }, enabled = enabled) {
        Icon(icon, stringResource(label), tint = if (enabled) tokens.fgMuted else tokens.fgDim)
    }
}

@Composable
internal fun ChangesetTreeItem(row: ChangesetTreeRow, selectedPath: ChangesetBytes?, viewed: Set<ChangesetBytes>,
    collapsed: Set<String>, commentCount: Int, open: (ChangesetBytes) -> Unit, toggleFolder: (String) -> Unit,
    markViewed: (ChangesetBytes) -> Unit) {
    val tokens = LocalTesseraTokens.current
    val indent = (8 + 12 * row.depth.coerceAtMost(5)).dp
    when (row) {
        is ChangesetTreeRow.Folder -> {
            val expanded = row.key !in collapsed
            val status = stringResource(if (expanded) R.string.changeset_folder_expanded else R.string.changeset_folder_collapsed)
            Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).clickable { toggleFolder(row.key) }.padding(start = indent, end = 6.dp)
                .semantics { stateDescription = status }.testTag("changeset-tree-${row.path}"),
                horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(if (expanded) TesseraIcons.ChevronDown else TesseraIcons.ChevronRight, null, Modifier.size(14.dp), tint = tokens.fgMuted)
                Icon(TesseraIcons.Folder, null, Modifier.size(16.dp), tint = tokens.fgMuted)
                Text(changesetDisplayPath(row.name), color = tokens.fg, style = TesseraType.rowMicro, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        is ChangesetTreeRow.File -> {
            val file = row.summary
            val selected = selectedPath == file.path
            val checked = file.path in viewed
            val viewedLabel = stringResource(R.string.changeset_viewed_label)
            Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).background(if (selected) tokens.inputBg else tokens.bg),
                verticalAlignment = Alignment.CenterVertically) {
                Row(Modifier.weight(1f).heightIn(min = 40.dp).clickable { open(file.path) }
                    .padding(start = indent + 8.dp).testTag("changeset-file-${file.id}").semantics { this.selected = selected },
                    horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(TesseraIcons.File, null, Modifier.size(14.dp), tint = tokens.fgMuted)
                    Text(changesetDisplayPath(row.name), Modifier.weight(1f), color = tokens.fg, style = TesseraType.code,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    ChangesetFileCommentBadge(commentCount)
                    ChangesetLineTotals(file.additions, file.deletions)
                }
                Box(Modifier.size(40.dp).toggleable(checked, role = Role.Checkbox) { markViewed(file.path) }
                    .testTag("changeset-viewed-${file.path.text}").semanticsLabel(viewedLabel),
                    contentAlignment = Alignment.Center) {
                    if (checked) Icon(TesseraIcons.Check, null, Modifier.size(16.dp), tint = tokens.green)
                }
            }
        }
    }
}

@Composable
private fun ChangesetLineTotals(additions: Long?, deletions: Long?, proportion: Boolean = false) {
    val tokens = LocalTesseraTokens.current
    val added = additions ?: 0L
    val removed = deletions ?: 0L
    val total = added.toDouble() + removed
    Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
        changesetLineCount(additions, removed = false)?.let { Text(it, color = tokens.green, style = TesseraType.rowMicro, maxLines = 1) }
        changesetLineCount(deletions, removed = true)?.let { Text(it, color = tokens.red, style = TesseraType.rowMicro, maxLines = 1) }
        if (proportion && (additions != null || deletions != null)) {
            val colored = if (total == 0.0) 0 else 4
            val green = if (colored == 0) 0 else (colored * added / total).roundToInt()
                .coerceIn(if (added > 0) 1 else 0, if (removed > 0) colored - 1 else colored)
            Row(Modifier.padding(start = 2.dp), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                repeat(5) { index ->
                    Box(Modifier.size(6.dp).background(when {
                        index < green -> tokens.green
                        index < colored -> tokens.red
                        else -> tokens.border
                    }, RoundedCornerShape(1.dp)))
                }
            }
        }
    }
}

@Composable
internal fun ChangesetComments(state: ChangesetReviewState, controller: ChangesetReviewController,
    focused: String?, focusRevision: Int, modifier: Modifier, picker: () -> Unit, send: () -> Unit) {
    val tokens = LocalTesseraTokens.current
    val list = rememberLazyListState()
    val listedPaths = remember(state.summaries) { state.summaries.mapTo(hashSetOf()) { it.path } }
    LaunchedEffect(focusRevision) {
        val index = state.drafts.indexOfFirst { it.comment.id == focused }
        if (index >= 0) list.scrollToItem(index)
    }
    Column(modifier.fillMaxHeight().background(tokens.panelBg).testTag("changeset-comments")) {
        Text(stringResource(R.string.document_comments), Modifier.padding(12.dp), color = tokens.fg, style = TesseraType.rowTitle)
        LazyColumn(Modifier.weight(1f), state = list) {
            items(state.drafts, key = { it.comment.id }) { draft ->
                val anchor = draft.comment.anchor
                ReviewCommentCard(anchor.quotedLines.joinToString("\n") { it.text }, draft.comment.text,
                    Modifier.testTag("changeset-draft"), selected = focused == draft.comment.id,
                    status = if (draft.outdated) stringResource(R.string.changeset_outdated) else changesetCommentLocation(anchor),
                    onDelete = if (!state.busy) { { controller.removeComment(draft.comment.id) } } else null,
                    deleteLabel = stringResource(R.string.changeset_remove_comment), deleteTag = "changeset-remove-comment")
            }
            items(state.parked.entries.toList(), key = { "parked:" + Base64.getUrlEncoder().withoutPadding().encodeToString(it.key.bytes) }) { (path, draft) ->
                TextButton({ controller.continueComment(path) }, Modifier.fillMaxWidth().heightIn(min = 48.dp),
                    enabled = path in listedPaths) {
                    Column {
                        Text(stringResource(R.string.changeset_continue_comment))
                        Text(changesetCommentLocation(draft.selection), style = TesseraType.code)
                    }
                }
            }
            if (state.drafts.isEmpty() && state.parked.isEmpty()) item {
                Text(stringResource(R.string.document_no_comments), Modifier.padding(horizontal = 12.dp),
                    color = tokens.fgDim, style = TesseraType.bodySmall)
            }
        }
        if (!state.composer) ReviewBar("changeset-comments",
            pluralStringResource(R.plurals.changeset_drafts, state.drafts.size, state.drafts.size),
            state.agents.firstOrNull { it.id == state.agentId }, state.agents.isNotEmpty(),
            !state.canPrepareReview || state.busy || state.deliveryPending, picker = picker, send = send,
            draftCount = state.drafts.size, pickerTag = "changeset-agent-picker")
    }
}
