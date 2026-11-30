package com.bambouville.tessera.feature.agentcenter

import android.content.ClipData
import android.content.ClipboardManager
import android.text.format.DateUtils
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraIconButton
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.TesseraSearchField
import com.bambouville.tessera.design.TesseraType
import java.text.NumberFormat

/**
 * A thread's prompts as the bar and its list show them: the Agent Host's scan
 * merged with loaded history (shared Core's rule, [AgentUserPromptIndex]),
 * oldest first.
 */
@Immutable
internal class AgentPromptList(
    val entries: List<AgentUserPrompt>,
    val positions: Map<String, Int>,
    /** Where the first loaded prompt sits in [entries]. */
    val firstLoaded: Int?,
    /** Every prompt of the thread is listed, so the count is exact. */
    val exact: Boolean,
    /** No host scan: loaded history only, with older history unloaded. */
    val loadedOnly: Boolean,
    /** The scan stopped at its limit; older prompts are unlisted. */
    val capped: Boolean,
)

internal fun agentPromptList(loaded: List<AgentUserPrompt>, index: AgentUserPromptIndex?, hasOlder: Boolean,
    hasNewer: Boolean = false): AgentPromptList {
    val merge = (index ?: AgentUserPromptIndex()).merge(loaded, hasOlder, hasNewer)
    val positions = merge.entries.withIndex().associate { (index, entry) -> entry.recordID to index }
    return AgentPromptList(merge.entries, positions, loaded.firstOrNull()?.let { positions[it.recordID] },
        exact = merge.exact, loadedOnly = !merge.usedScan && (hasOlder || hasNewer), capped = merge.capped)
}

internal fun agentPromptReadingPositions(
    list: AgentPromptList, recordOrder: List<String>, firstOrder: Pair<String, ULong>?,
): Map<String, Int> {
    var preceding = if (firstOrder != null) {
        val (generation, order) = firstOrder
        list.entries.indexOfLast { entry ->
            val position = entry.transcriptOrder()
            position != null && position.first == generation && position.second <= order
        }.takeIf { it >= 0 }
    } else list.firstLoaded?.takeIf { it > 0 }?.minus(1)
    return buildMap {
        for (id in recordOrder) {
            preceding = list.positions[id] ?: preceding
            preceding?.let { put(id, it) }
        }
    }
}

/**
 * After a tap, the prompt the bar shows (the one before the prompt it jumped
 * to), until the reader scrolls by hand or returns to the latest.
 */
@Stable
internal class AgentPromptBarReading {
    var held: String? by mutableStateOf(null)
    fun release() { if (held != null) held = null }
}

/**
 * The prompt the reader's place answers to: the one a tap left held, the
 * latest while following, else the newest prompt at or above the record at
 * the top of the screen; past the first prompt, the latest (the bar wraps).
 */
internal fun agentPromptBarShown(
    list: AgentPromptList, held: String?, followingLatest: Boolean, firstVisibleRecordID: String?,
    readingPositions: Map<String, Int>,
): Int = held?.let(list.positions::get)
    ?: (if (followingLatest) null else firstVisibleRecordID?.let(readingPositions::get))
    ?: list.entries.lastIndex

private fun agentPromptCount(index: Int, list: AgentPromptList): Pair<String, String> {
    val format = NumberFormat.getIntegerInstance()
    return format.format(index + 1) to format.format(list.entries.size)
}

/**
 * One line under the thread header: the prompt the reader's place answers to.
 * A tap jumps to it and the bar steps to the one before, wrapping to the
 * latest after the first. The button at its end lists every prompt. Shown
 * from the second prompt.
 */
@Composable
internal fun AgentPromptBar(
    threadKey: String,
    list: AgentPromptList,
    shown: Int,
    scanning: Boolean,
    fullText: (AgentUserPrompt) -> AgentPromptText,
    onOpen: (AgentSearchResultRow, String) -> Unit,
    onListOpened: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    val locked = LocalAgentCenterLocked.current
    var showingList by remember(threadKey, locked) { mutableStateOf(false) }
    val entry = list.entries[shown]
    val reviewKind = entry.reviewPointerKind(fullText)
    val spokenLine = if (reviewKind == null) entry.line else stringResource(R.string.agent_center_review_comments)
    val (number, total) = agentPromptCount(shown, list)
    val count = when {
        list.loadedOnly -> stringResource(R.string.agent_prompt_bar_count_loaded, number, total)
        !list.exact -> "$number/$total+"
        else -> "$number/$total"
    }
    val spoken = when {
        list.loadedOnly -> stringResource(R.string.agent_prompt_bar_spoken_loaded, number, total, spokenLine)
        !list.exact -> stringResource(R.string.agent_prompt_bar_spoken_more, number, total, spokenLine)
        else -> stringResource(R.string.agent_prompt_bar_spoken, number, total, spokenLine)
    }
    fun jump(index: Int, directional: Boolean = false): Boolean {
        if (locked || index !in list.entries.indices) return false
        val heldIndex = agentPromptIndexAfterLanding(index, list.entries.size, directional)
        onOpen(list.entries[index].landing(threadKey), list.entries[heldIndex].recordID)
        return true
    }
    fun openList(): Boolean {
        if (locked) return false
        onListOpened()
        showingList = true
        return true
    }
    val previous = stringResource(R.string.agent_prompt_previous)
    val next = stringResource(R.string.agent_prompt_next)
    val all = stringResource(R.string.agent_prompt_all)
    Column(Modifier.fillMaxWidth().background(tokens.bg)) {
        // One line, 48 dp: the touch target, however long the prompt.
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).height(IntrinsicSize.Min), verticalAlignment = Alignment.CenterVertically) {
            Row(
                Modifier.weight(1f).fillMaxHeight()
                    .clickable(onClickLabel = stringResource(R.string.agent_prompt_bar_show)) { jump(shown) }
                    .semantics(mergeDescendants = true) {
                        contentDescription = spoken
                        customActions = listOf(
                            CustomAccessibilityAction(previous) { jump(shown - 1, directional = true) },
                            CustomAccessibilityAction(next) { jump(shown + 1, directional = true) },
                            CustomAccessibilityAction(all, ::openList),
                        )
                    }
                    .testTag("agent-prompt-bar")
                    .padding(start = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                PromptTrack(shown, list.entries.size)
                Text(count, color = tokens.accent, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
                    style = TesseraType.rowMicro.copy(fontFeatureSettings = "tnum"))
                PromptLine(entry, reviewKind, Modifier.weight(1f))
            }
            TesseraIconButton(TesseraIcons.ListBullet, all, { openList() }, Modifier.testTag("agent-prompt-bar-list"))
        }
        HorizontalDivider(thickness = 1.dp, color = tokens.border)
    }
    if (!locked && showingList) {
        AgentPromptListSheet(list, shown, scanning, fullText,
            onJump = { index -> showingList = false; jump(index) },
            onDismiss = { showingList = false })
    }
}

internal fun agentPromptIndexAfterLanding(index: Int, count: Int, directional: Boolean): Int =
    if (directional) index else (index + count - 1) % count

/** A 2 dp track whose thumb says where the bar's prompt sits. */
@Composable
private fun PromptTrack(shown: Int, count: Int) {
    val tokens = LocalTesseraTokens.current
    val height = 18f
    val thumb = maxOf(4f, height / count)
    val top = if (count > 1) shown.toFloat() / (count - 1) * (height - thumb) else 0f
    Box(Modifier.width(2.dp).height(height.dp).clip(RoundedCornerShape(1.dp)).background(tokens.border)) {
        Box(Modifier.offset(y = top.dp).width(2.dp).height(thumb.dp).clip(RoundedCornerShape(1.dp)).background(tokens.accent))
    }
}

@Composable
private fun PromptLine(entry: AgentUserPrompt, reviewKind: AgentReviewPointer.Kind?, modifier: Modifier = Modifier) {
    val tokens = LocalTesseraTokens.current
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        entry.attachments.firstOrNull()?.let { attachment ->
            Icon(TesseraIcons.Photo, contentDescription = null, tint = tokens.fgDim, modifier = Modifier.size(14.dp))
            if (entry.line.isEmpty()) Text(attachment, color = tokens.fg, style = TesseraType.rowMicro, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (reviewKind != null) {
            AgentReviewPointerChip(reviewKind, TesseraType.rowMeta.copy(fontSize = 13.sp))
        } else {
            Text(entry.line, color = tokens.fg, maxLines = 1, overflow = TextOverflow.Ellipsis,
                style = if (entry.isCommand) TesseraType.code else TesseraType.rowMeta.copy(fontSize = 13.sp))
        }
    }
}

@Composable
internal fun AgentReviewPointerChip(kind: AgentReviewPointer.Kind, style: TextStyle, modifier: Modifier = Modifier) {
    val tokens = LocalTesseraTokens.current
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        val icon = when (kind) {
            AgentReviewPointer.Kind.Changeset -> TesseraIcons.Changes
            AgentReviewPointer.Kind.Document -> TesseraIcons.File
        }
        Icon(icon, contentDescription = null, tint = tokens.fgDim, modifier = Modifier.size(14.dp))
        Text(stringResource(R.string.agent_center_review_comments), style = style, color = tokens.fg,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

private fun AgentUserPrompt.reviewPointerKind(fullText: (AgentUserPrompt) -> AgentPromptText): AgentReviewPointer.Kind? {
    if (isCommand) return null
    // The folded line can lose text or change whitespace. Recover the original
    // from loaded history for a candidate when the index only has the line.
    val original = when {
        !textIsIncomplete && text != null -> text
        !textIsIncomplete && !longer -> line
        line.startsWith("Review comments:") -> fullText(this).takeIf { it.complete }?.value
        else -> null
    }
    return original?.let(AgentReviewPointer::kind)
}

/** Every prompt of the thread, oldest at the top, opened at the bar's. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AgentPromptListSheet(
    list: AgentPromptList,
    current: Int,
    scanning: Boolean,
    fullText: (AgentUserPrompt) -> AgentPromptText,
    onJump: (Int) -> Unit,
    onDismiss: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    var filter by remember { mutableStateOf("") }
    var expanded by remember { mutableStateOf(setOf<String>()) }
    // The list keeps the bar's prompt in view as rows arrive, until the reader scrolls it.
    var anchored by remember { mutableStateOf(true) }
    val needle = filter.trim()
    val rows = remember(list, needle) {
        list.entries.withIndex().filter { (_, entry) ->
            needle.isEmpty() || entry.line.contains(needle, ignoreCase = true) ||
                entry.attachments.any { it.contains(needle, ignoreCase = true) }
        }
    }
    val listState = rememberLazyListState(initialFirstVisibleItemIndex = remember {
        val row = list.entries.indices.indexOf(current)
        val notes = (if (list.loadedOnly || list.capped || (!list.exact && !scanning)) 1 else 0) + (if (scanning) 1 else 0)
        if (row >= 0) maxOf(0, notes + row - 2) else 0
    })
    val note = when {
        list.loadedOnly -> stringResource(R.string.agent_prompt_note_loaded_only)
        list.capped -> stringResource(R.string.agent_prompt_note_capped, NumberFormat.getIntegerInstance().format(list.entries.size))
        !list.exact && !scanning -> stringResource(R.string.agent_prompt_note_incomplete)
        else -> null
    }
    val leading = (if (note != null) 1 else 0) + (if (scanning) 1 else 0)
    // The bar's prompt, two rows down from the top.
    fun anchorItem(): Int? = rows.indexOfFirst { it.index == current }.takeIf { it >= 0 }?.let { maxOf(0, leading + it - 2) }
    LaunchedEffect(list.entries.size, needle.isEmpty()) {
        if (!anchored || needle.isNotEmpty()) return@LaunchedEffect
        anchorItem()?.let { if (listState.firstVisibleItemIndex != it) listState.scrollToItem(it) }
    }
    val userScroll = remember {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput && available.y != 0f) anchored = false
                return Offset.Zero
            }
        }
    }
    ModalBottomSheet(onDismissRequest = onDismiss, containerColor = tokens.panelBg,
        modifier = Modifier.fillMaxHeight(),
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().fillMaxHeight().imePadding().navigationBarsPadding().testTag("agent-prompt-list")) {
            Row(Modifier.padding(horizontal = 20.dp).padding(bottom = 8.dp), verticalAlignment = Alignment.Bottom,
                horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.agent_prompt_list_title), style = TesseraType.section, color = tokens.fg)
                Text(NumberFormat.getIntegerInstance().format(list.entries.size), style = TesseraType.rowMicro, color = tokens.fgDim)
            }
            TesseraSearchField(filter, { filter = it }, stringResource(R.string.agent_prompt_filter),
                stringResource(R.string.agent_prompt_filter_clear), Modifier.padding(horizontal = 16.dp),
                inputTestTag = "agent-prompt-list-filter")
            HorizontalDivider(Modifier.padding(top = 8.dp), thickness = 1.dp, color = tokens.border)
            LazyColumn(Modifier.fillMaxWidth().weight(1f).nestedScroll(userScroll), state = listState) {
                // Every note is about prompts above the first row.
                if (note != null) item(key = "note") {
                    Text(note, style = TesseraType.rowMicro, color = tokens.fgDim,
                        modifier = Modifier.padding(horizontal = 20.dp, vertical = 10.dp).testTag("agent-prompt-list-note"))
                }
                if (scanning) item(key = "scanning") {
                    Row(Modifier.padding(horizontal = 20.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.5.dp, color = tokens.fgDim)
                        Text(stringResource(R.string.agent_prompt_loading), style = TesseraType.rowMicro, color = tokens.fgDim)
                    }
                }
                items(rows, key = { it.value.recordID }) { (index, entry) ->
                    PromptRow(entry, index + 1, index == current, { fullText(entry) }, entry.recordID in expanded,
                        toggle = { expanded = if (entry.recordID in expanded) expanded - entry.recordID else expanded + entry.recordID },
                        open = { onJump(index) })
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PromptRow(
    entry: AgentUserPrompt,
    number: Int,
    isCurrent: Boolean,
    fullText: () -> AgentPromptText,
    isExpanded: Boolean,
    toggle: () -> Unit,
    open: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    val context = LocalContext.current
    var menu by remember { mutableStateOf(false) }
    val whole = if (isExpanded || menu) fullText() else null
    val reviewKind = entry.reviewPointerKind { whole ?: fullText() }
    val spokenLine = if (reviewKind == null) entry.line else stringResource(R.string.agent_center_review_comments)
    val spoken = stringResource(R.string.agent_prompt_row_spoken, NumberFormat.getIntegerInstance().format(number), spokenLine)
    Row(Modifier.fillMaxWidth().background(if (isCurrent) tokens.accentSoft else tokens.panelBg).padding(start = 12.dp, end = 4.dp),
        verticalAlignment = Alignment.Top) {
        Box(Modifier.weight(1f)) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 48.dp)
                    .combinedClickable(onClick = open, onLongClick = { menu = true })
                    .semantics(mergeDescendants = !isExpanded) { if (!isExpanded) contentDescription = spoken }
                    .padding(vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Text(NumberFormat.getIntegerInstance().format(number), style = TesseraType.rowMicro.copy(fontFeatureSettings = "tnum"),
                    color = if (isCurrent) tokens.accent else tokens.fgDim, modifier = Modifier.widthIn(min = 26.dp))
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    entry.attachments.firstOrNull()?.let { attachment ->
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            Icon(TesseraIcons.Photo, contentDescription = null, tint = tokens.fgDim, modifier = Modifier.size(14.dp))
                            Text(attachment, style = TesseraType.rowMicro, color = tokens.fgDim, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                    if (reviewKind != null && !isExpanded) {
                        AgentReviewPointerChip(reviewKind, TesseraType.rowMeta.copy(fontSize = 14.sp))
                    } else {
                        PromptText(entry, whole, isExpanded, isReview = reviewKind != null, toggle = toggle)
                    }
                    entry.displayTimeMillis?.let { time ->
                        Text(DateUtils.getRelativeTimeSpanString(time, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS,
                            DateUtils.FORMAT_ABBREV_RELATIVE).toString(), style = TesseraType.rowMicro.copy(fontSize = 11.sp), color = tokens.fgDim)
                    }
                }
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                DropdownMenuItem(
                    text = { Text(stringResource(if (whole?.complete == false) R.string.agent_prompt_copy_preview else R.string.agent_prompt_copy)) },
                    leadingIcon = { Icon(TesseraIcons.Copy, contentDescription = null) },
                    onClick = {
                        menu = false
                        context.getSystemService(ClipboardManager::class.java)
                            ?.setPrimaryClip(ClipData.newPlainText("", whole?.value ?: return@DropdownMenuItem))
                    },
                )
            }
        }
        if (entry.longer || reviewKind != null) {
            TesseraIconButton(TesseraIcons.ChevronDown,
                stringResource(if (isExpanded) R.string.agent_prompt_show_less else R.string.agent_prompt_show_whole),
                toggle, Modifier.rotate(if (isExpanded) 180f else 0f))
        } else Spacer(Modifier.width(4.dp))
    }
}

@Composable
private fun PromptText(entry: AgentUserPrompt, fullText: AgentPromptText?, isExpanded: Boolean, isReview: Boolean, toggle: () -> Unit) {
    val tokens = LocalTesseraTokens.current
    val style = if (entry.isCommand) TesseraType.code.copy(fontSize = 13.sp) else TesseraType.rowMeta.copy(fontSize = 14.sp)
    when {
        isExpanded && fullText != null -> SelectionContainer {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                if (entry.isCommand || isReview) Text(fullText.value, style = style, color = tokens.fg)
                else agentPromptSegments(fullText.value).forEach { (code, text) ->
                    if (code) Text(text, style = TesseraType.code, color = tokens.fg,
                        modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(6.dp)).background(tokens.inputBgSoft).padding(8.dp))
                    else Text(text, style = style, color = tokens.fg)
                }
                if (!fullText.complete) {
                    Text(stringResource(R.string.agent_prompt_tap_to_read), style = TesseraType.rowMicro, color = tokens.fgDim)
                }
                if (fullText.value.length > 300) {
                    Text(stringResource(R.string.agent_prompt_show_less), color = tokens.accent, fontSize = 12.sp, fontWeight = FontWeight.Medium,
                        modifier = Modifier.heightIn(min = 48.dp).clickable(onClick = toggle).padding(vertical = 14.dp))
                }
            }
        }
        isExpanded -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(entry.line, style = style, color = tokens.fg)
            Text(stringResource(R.string.agent_prompt_tap_to_read), style = TesseraType.rowMicro, color = tokens.fgDim)
        }
        entry.line.isNotEmpty() -> Text(entry.line, style = style, color = tokens.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
    }
}

/** Prose and ``` fenced blocks, in order; blank lines at a prose segment's ends dropped (as on iOS). */
internal fun agentPromptSegments(text: String): List<Pair<Boolean, String>> {
    val result = mutableListOf<Pair<Boolean, String>>()
    val lines = mutableListOf<String>()
    var inCode = false
    fun flush() {
        var body = lines.joinToString("\n")
        if (!inCode) body = body.trim('\n', '\r')
        if (inCode || body.isNotBlank()) result += inCode to body
        lines.clear()
    }
    for (line in text.split("\n")) {
        if (line.trimStart(' ').startsWith("```")) { flush(); inCode = !inCode; continue }
        lines += line
    }
    flush()
    return result
}
