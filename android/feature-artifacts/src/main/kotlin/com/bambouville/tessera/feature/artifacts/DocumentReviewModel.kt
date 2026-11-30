package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*

internal enum class DocumentReviewSheet { None, Comments, Agents, Send, Changes }
internal fun documentMarksByDefault(kind: String, source: Boolean) = !source && kind != "text" && kind != "html"
internal fun documentMarksOnRequest(kind: String, source: Boolean) = !source && kind == "html"

internal enum class DocumentReviewBack { Composer, Sheet, Mark, Document }
internal fun documentReviewBack(composer: Boolean, sheet: DocumentReviewSheet, mark: Boolean = false) = when {
    composer -> DocumentReviewBack.Composer
    sheet != DocumentReviewSheet.None -> DocumentReviewBack.Sheet
    mark -> DocumentReviewBack.Mark
    else -> DocumentReviewBack.Document
}
internal data class DocumentReviewControls(val comment: Boolean, val mark: Boolean, val rail: Boolean, val send: Boolean)
internal fun documentReviewControls(enabled: Boolean, supported: Boolean, wide: Boolean, elements: Boolean) =
    DocumentReviewControls(enabled && supported, enabled && supported && elements, enabled && supported && wide, enabled && supported)

internal data class DocumentReviewSnapshot(
    val identity: DocumentReviewIdentity,
    val bytes: ByteArray,
    val blocks: List<DocumentRenderedBlock> = emptyList(),
    val elements: List<DocumentMarkedElement> = emptyList(),
    val complete: Boolean = true,
    val exactBytes: Boolean = true,
)
internal data class DocumentReviewState(
    val device: DocumentReviewDeviceDrafts,
    val snapshot: DocumentReviewSnapshot? = null,
    val reviewAvailable: Boolean = false,
    val commentMode: Boolean = false,
    // Effective interaction flag consumed by the existing native page bridge.
    val enabled: Boolean = false,
    val mark: Boolean = false,
    val rail: Boolean = true,
    val source: Boolean = false,
    val sheet: DocumentReviewSheet = DocumentReviewSheet.None,
    val agents: List<ChangesetAgentChoice> = emptyList(),
    val agentId: String? = null,
    val generation: Long = 0,
    val ready: Boolean = false,
    val busy: Boolean = false,
    val error: Boolean = false,
    val deliveryError: Boolean = false,
    val storageError: Boolean = false,
    val pendingDelivery: DocumentDeliveryRecord? = null,
    val saved: DocumentReviewSavedReview? = null,
    val savedStatus: String = "notLoaded",
    val displayed: List<ChangesetComment> = device.comments,
    val summary: String? = null,
    val summaryEdited: Boolean = false,
    val loadFailure: Boolean = false,
    val loading: Boolean = false,
    val stale: Boolean = false,
    val comparisonLoading: Boolean = false,
    val comparisonFailure: Boolean = false,
    val focus: ChangesetComment? = null,
    val revealRevision: Long = 0,
    val reviewedBytes: ByteArray? = null,
    val saveTooLarge: Boolean = false,
    val retryRefused: Boolean = false,
    /** Why the last Send did not reach the agent; null after a success or a new attempt. */
    val deliveryRefusal: ReviewRefusal? = null,
    /** A rendered selection had no source position, so the source opened at it instead. */
    val sourceFallback: Boolean = false,
    /** A passing note about a selection that couldn't take a comment; never a page problem. */
    val selectionHint: DocumentSelectionHint? = null,
    /** Counts hints shown, so the same hint again is a new state and is spoken again. */
    val selectionHintRevision: Long = 0,
    val displayRevision: Long = 0,
    val commentLists: DocumentReviewCommentLists = documentReviewCommentLists(displayed, device.comments),
) {
    val comments get() = displayed
    val ordered: List<ChangesetComment> get() = commentLists.ordered
    val earlier: List<ChangesetComment> get() = commentLists.earlier
    val numbers: Map<String, Int> get() = commentLists.numbers
    val hasSendContent get() = device.comments.isNotEmpty() || documentReviewNote(summary) != null
    val unconfirmed get() = pendingDelivery != null
    val composer get() = device.composer
    val elementMarkArmed get() = enabled && mark && documentMarksOnRequest(device.document.kind, source)

}

/** Why a selection couldn't take a comment. The page still reads; the next selection can. */
/** [Refused]: the shared core refused a line comment for another reason; a comment that can't start isn't an unreadable page. */
/** [SaveLimit]: the drafts no longer fit the device's store (or the comment cap); selecting again can't help. */
internal enum class DocumentSelectionHint { Frame, TooLong, Refused, SaveLimit }
/** The page script's `selectionHint`; `none` (the selection collapsed before Comment) is no hint. */
internal fun documentSelectionHint(value: String): DocumentSelectionHint? = when (value) {
    "frame" -> DocumentSelectionHint.Frame
    "long" -> DocumentSelectionHint.TooLong
    else -> null
}

internal enum class DocumentChromeProblem { PendingDelivery, Conflict, Unreadable, Changed, Loading, SendFailed }
internal fun documentChromeProblem(state: DocumentReviewState): DocumentChromeProblem? {
    val unreadable = state.error || state.storageError || state.loadFailure || !state.ready || state.snapshot?.exactBytes == false
    return when {
        state.unconfirmed -> DocumentChromeProblem.PendingDelivery
        // A save conflict (another review was saved first) reloads the comments; on a readable
        // page the way on is Send again, not "Page changed" (peer r9: the page had not changed).
        // If that reload failed, the comments shown are not the host's: a read problem.
        state.stale -> if (unreadable) DocumentChromeProblem.Unreadable else DocumentChromeProblem.Conflict
        state.deliveryError -> DocumentChromeProblem.SendFailed
        unreadable -> DocumentChromeProblem.Unreadable
        state.saved?.review?.document?.revision?.let { it != state.snapshot?.identity?.revision } == true -> DocumentChromeProblem.Changed
        state.loading || state.savedStatus == "notLoaded" -> DocumentChromeProblem.Loading
        else -> null
    }
}
internal fun documentPhoneToolbar(wide: Boolean, available: Boolean, mode: Boolean) = !wide && !(available && mode)

internal fun documentReviewOrder(comments: List<ChangesetComment>): List<ChangesetComment> =
    comments.withIndex().sortedWith(compareBy<IndexedValue<ChangesetComment>>(
        { it.value.placement == "noLongerOnPage" },
        { if (it.value.anchor.startLine > 0) it.value.anchor.startLine else it.value.anchor.document?.position?.toLong() ?: 0L },
        { it.index })).map { it.value }

internal data class DocumentReviewCommentLists(val ordered: List<ChangesetComment>, val earlier: List<ChangesetComment>) {
    val numbers = ordered.mapIndexed { index, comment -> comment.id to index + 1 }.toMap()
}

internal fun documentReviewCommentLists(displayed: List<ChangesetComment>, drafts: List<ChangesetComment>): DocumentReviewCommentLists {
    val draftIds = drafts.mapTo(mutableSetOf()) { it.id }
    val (ordered, earlier) = documentReviewOrder(displayed).partition { it.id in draftIds }
    return DocumentReviewCommentLists(ordered, earlier)
}

internal fun documentReviewNote(summary: String?): String? = summary?.takeIf { it.isNotBlank() }

/** UTF-16 platform endpoints become UTF-8 byte offsets, never character counts. */
internal fun documentSelectionPoint(block: DocumentRenderedBlock, utf16: Int): DocumentSelectionPoint {
    val text = block.text.bytes.decodeToString(throwOnInvalidSequence = true)
    require(utf16 in 0..text.length && !(utf16 in 1 until text.length && text[utf16].isLowSurrogate() && text[utf16 - 1].isHighSurrogate()))
    return DocumentSelectionPoint(block.id, text.substring(0, utf16).encodeToByteArray().size)
}
/** Probe only the core normalizer's non-whitespace text, preserving projection block IDs and offsets. */
internal fun documentFirstReviewableCharacter(blocks: List<DocumentRenderedBlock>): DocumentTextSelection? {
    for (block in blocks) {
        val text = block.text.bytes.decodeToString(throwOnInvalidSequence = true)
        val start = text.indexOfFirst { it != '\t' && it != '\n' && it != '\r' && it != ' ' }
        if (start < 0) continue
        val end = start + Character.charCount(text.codePointAt(start))
        return DocumentTextSelection(documentSelectionPoint(block, start), documentSelectionPoint(block, end))
    }
    return null
}
/** Source lines spanning a rendered selection's first and last blocks, when the projection knows them. */
internal fun documentSelectionSourceRange(report: ByteArray, requestId: String, blocks: List<DocumentRenderedBlock>): DocumentSourceRange? {
    val message = SharedDocumentReview.pageMessage(report, requestId)
    // A page showing another revision has other blocks; its block IDs would name the wrong lines.
    if (message.blocks?.map { it.text } != blocks.map { it.text }) return null
    val selection = message.selection ?: return null
    val start = blocks.firstOrNull { it.id == selection.start.blockID }?.source
    val end = blocks.firstOrNull { it.id == selection.end.blockID }?.source
    val first = start ?: end ?: return null
    val last = end ?: first
    return DocumentSourceRange(minOf(first.startLine, last.startLine), maxOf(first.endLine, last.endLine))
}
/** A file's lines: newline-terminated runs plus an unterminated tail; after a final newline there is no line. */
internal fun documentLineCount(bytes: ByteArray): Long {
    var newlines = 0L
    for (b in bytes) if (b == 10.toByte()) newlines++
    return newlines + if (bytes.isNotEmpty() && bytes.last() != 10.toByte()) 1 else 0
}
/** The bytes of lines [range], newlines included: what a line comment would quote. */
internal fun documentLineBytes(bytes: ByteArray, range: DocumentSourceRange): Long {
    var line = 1L; var count = 0L
    for (b in bytes) {
        if (line > range.endLine) break
        if (line >= range.startLine) count++
        if (b == 10.toByte()) line++
    }
    return count
}
/** [range] within a file of [lines] lines (a tap below the last line is on the last line), or null for an empty file. */
internal fun documentClampedRange(range: DocumentSourceRange, lines: Long): DocumentSourceRange? {
    if (lines < 1) return null
    val start = range.startLine.coerceIn(1, lines)
    return DocumentSourceRange(start, range.endLine.coerceIn(start, lines))
}
internal fun documentLineRange(text: String, start: Int, end: Int): DocumentSourceRange {
    require(start in 0..text.length && end in start..text.length && start != end)
    return DocumentSourceRange(1L + text.take(start).count { it == '\n' }, 1L + text.take((end - 1).coerceAtLeast(start)).count { it == '\n' })
}
internal data class DocumentComposerPosition(
    val anchor: ChangesetAnchor,
    val generation: Long,
    val bounds: androidx.compose.ui.geometry.Rect,
)

internal data class DocumentPageRequest(val id: String, val generation: Long, val type: String, val gesture: Boolean)
internal fun documentPageAllowed(request: DocumentPageRequest?, generation: Long, mainFrame: Boolean, ownOrigin: Boolean,
    enabled: Boolean, ready: Boolean, mark: Boolean): Boolean = request != null && request.generation == generation &&
    mainFrame && ownOrigin && enabled && ready && request.gesture && (request.type == "selection" || request.type == "element" && mark)
internal fun documentQuote(comment: ChangesetComment) = comment.anchor.document?.quote?.preview
    ?: comment.anchor.quotedLines.joinToString("\n") { it.preview }

internal fun documentReviewUsesRail(widthDp: Float): Boolean = widthDp >= 700f

internal fun documentReviewServedHtml(path: String): Boolean =
    path.substringAfterLast('.').lowercase(java.util.Locale.ROOT) in setOf("html", "htm")

internal fun documentReviewKind(name: String, bytes: ByteArray): String? {
    val ext = name.substringAfterLast('.', "").lowercase()
    if (ext in setOf("pdf","png","jpg","jpeg","gif","webp","avif","svg","zip","gz","mp4","mp3","woff","ttf")) return null
    if (bytes.any { it == 0.toByte() }) return null
    return when(ext) {
        "md","markdown","mdown","mkdn","mkd","mdwn","mdtext","mdtxt","rmd","qmd","mdx" -> "markdown"
        "html","htm" -> "html"
        else -> if (bytes.count { (it.toInt() and 255)<32 && it.toInt() !in listOf(9,10,12,13) } * 20 <= bytes.size) "text" else null
    }
}

/** The local forward's ephemeral port never becomes the persisted host-facing identity. */
internal fun documentReviewAddress(stable:String,current:String?):String? = runCatching {
    val base=java.net.URI(stable)
    if(base.scheme !in setOf("http","https") || base.host==null || base.rawUserInfo!=null)return@runCatching null
    val page=current?.takeIf{it.isNotBlank()}?.let{java.net.URI(it)}
    val path=page?.rawPath?:base.rawPath
    val query=page?.rawQuery?:if(page==null)base.rawQuery else null
    "${base.scheme}://${base.rawAuthority}${path.ifEmpty{"/"}}${query?.let{"?$it"}.orEmpty()}"
}.getOrNull()

/**
 * Native Mark intercepts the entire gesture, including when page code lies about its mode.
 * [interceptsGesture] is false for rendered Markdown: it marks elements on tap while
 * long-press still selects prose for a text comment (iOS keeps both on its text view).
 */
internal fun documentMarkShield(enabled: Boolean, ready: Boolean, mark: Boolean, ownPage: Boolean, interceptsGesture: Boolean = true) =
    enabled && ready && mark && ownPage && interceptsGesture

internal fun documentReviewClock(value: String): String = runCatching {
    java.time.Instant.parse(value).atZone(java.time.ZoneId.systemDefault()).format(java.time.format.DateTimeFormatter.ofLocalizedTime(java.time.format.FormatStyle.SHORT).withLocale(java.util.Locale.getDefault()))
}.getOrDefault(value)

/** Gutter numbers use logical source lines, so wrapping never duplicates a marker. */
internal fun documentReviewLineMarkers(comments: List<ChangesetComment>): Map<Int, List<Int>> =
    comments.withIndex().filter { it.value.placement != "noLongerOnPage" }
        .groupBy({ it.value.anchor.startLine.toInt() }, { it.index + 1 })
internal fun documentReviewMarkerTitle(numbers: List<Int>): String =
    if (numbers.size == 1) numbers.first().toString() else "${numbers.first()} +${numbers.size - 1}"

internal data class DocumentReviewMarkerPosition(val numbers: List<Int>, val y: Double, val width: Double)
/** The HTML page owns its realm; malformed marker geometry must stay inert. */
internal fun documentReviewPageMarkers(result: org.json.JSONObject?, count: Int): List<DocumentReviewMarkerPosition> {
    val groups=result?.optJSONArray("groups") ?: return emptyList()
    if(groups.length()>128)return emptyList()
    return (0 until groups.length()).mapNotNull { index ->
        val group=groups.optJSONObject(index) ?: return@mapNotNull null
        val tokens=group.optJSONArray("tokens") ?: return@mapNotNull null
        if(tokens.length() !in 1..128)return@mapNotNull null
        val numbers=(0 until tokens.length()).map { tokens.optInt(it) }
        if(numbers.any { it !in 1..count } || numbers.distinct().size!=numbers.size)return@mapNotNull null
        val y=group.optDouble("y");val width=group.optDouble("width")
        if(!y.isFinite() || !width.isFinite() || width !in 44.0..1024.0)return@mapNotNull null
        DocumentReviewMarkerPosition(numbers,y,width)
    }
}

internal data class DocumentReviewMarkerTarget(val numbers: List<Int>, val left: Int, val top: Int, val width: Int, val height: Int)
/** View pixels, clamped inside the left edge; adjacent targets share a midpoint boundary. */
internal fun documentReviewMarkerTargets(groups: List<DocumentReviewMarkerPosition>, scale: Double, density: Double): List<DocumentReviewMarkerTarget> {
    val sorted = groups.sortedBy { it.y }
    val height = kotlin.math.ceil(maxOf(48 * scale, 48 * density))
    val centres = sorted.map { (it.y + 10) * scale } // badge top is y - 14, height is 48 CSS px
    return sorted.mapIndexed { index, group ->
        val centre = centres[index]
        val top = maxOf(centre - height / 2, centres.getOrNull(index - 1)?.let { (it + centre) / 2 } ?: Double.NEGATIVE_INFINITY)
        val bottom = minOf(centre + height / 2, centres.getOrNull(index + 1)?.let { (it + centre) / 2 } ?: Double.POSITIVE_INFINITY)
        val width = maxOf(group.width * scale, 48 * density)
        val left = kotlin.math.floor((group.width * scale - width) / 2).toInt().coerceAtLeast(0)
        val first = kotlin.math.floor(top + 0.5).toInt()
        DocumentReviewMarkerTarget(group.numbers, left, first,
            kotlin.math.ceil(width).toInt(), kotlin.math.floor(bottom + 0.5).toInt() - first)
    }
}
