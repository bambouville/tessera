package com.bambouville.tessera.feature.artifacts

import android.view.KeyEvent
import com.bambouville.tessera.core.bridge.*

internal const val CHANGESET_TAB_MARKER = "tessera.changeset-review.v1"
internal fun SharedArtifactTab.isChangeset() = (target as? SharedArtifactsTarget.Change)?.summary == CHANGESET_TAB_MARKER
internal fun SharedArtifactTab.changesetRoot(): ChangesetBytes {
    val change = target as SharedArtifactsTarget.Change
    return ChangesetBytes(if (change.diff.isNotEmpty()) java.util.Base64.getDecoder().decode(change.diff) else change.path.encodeToByteArray())
}
internal data class ChangesetDraft(val comment: ChangesetComment, val outdated: Boolean = false)
data class ChangesetAgentChoice(val id: String, val title: String, val host: String, val cwd: String?, val working: Boolean)
internal enum class ChangesetPage { Loading, Ready, Removed, Failed }
internal data class ChangesetReviewState(
    val page: ChangesetPage = ChangesetPage.Loading,
    val probe: ChangesetProbe? = null,
    val lastBranch: String? = null,
    val lastHead: String? = null,
    val loaded: Map<ChangesetBytes, ChangesetLoadedFile> = emptyMap(),
    val file: ChangesetBytes? = null,
    val target: ChangesetTarget? = null,
    val navigationVersion: Long = 0,
    /** Home/End: scroll the open file to its first or last row once its rows are built. */
    val edge: ChangesetEdge = ChangesetEdge(),
    /** End waiting for pages: follow the end read so far, where "loading more" shows the wait. */
    val edgeFollow: Long = 0,
    /** The newest edge and follow the user's own scroll or choice took back: never scrolled to. */
    val edgeVoid: Long = 0,
    val edgeFollowVoid: Long = 0,
    val snapshotVersion: Long = 0,
    val targets: List<ChangesetTarget> = emptyList(),
    val lastTargetByFile: Map<Int, ChangesetTarget> = emptyMap(),
    val viewed: Map<ChangesetBytes, String> = emptyMap(),
    val drafts: List<ChangesetDraft> = emptyList(),
    val viewport: ChangesetAnchor? = null,
    val viewportOffset: Int = 0,
    /** Capture only on Full → Changes, so scrolling does not rebuild gap layouts. */
    val protectedViewport: ChangesetAnchor? = null,
    val listRow: Int = 0,
    val wrap: Boolean? = null,
    val split: Boolean = false,
    val full: Boolean = false,
    val fullUnavailable: Set<ChangesetBytes> = emptySet(),
    val expanded: Set<ChangesetBytes> = emptySet(),
    val expandedGaps: Set<String> = emptySet(),
    val selection: ChangesetAnchor? = null,
    val composer: Boolean = false,
    val composerText: String = "",
    val selectionOutdated: Boolean = false,
    val reviewTooLarge: Boolean = false,
    val reviewFailure: String? = null,
    val overall: String = "",
    val compareRef: String? = null,
    val compareSwapped: Boolean = false,
    val branches: List<ChangesetBranch> = emptyList(),
    val branchesLoaded: Boolean = false,
    val defaultBranch: String? = null,
    val agents: List<ChangesetAgentChoice> = emptyList(),
    val agentId: String? = null,
    val agentCenter: Boolean = false,
    val busy: Boolean = false,
    val reconcilingReview: Boolean = false,
    val deliveryPending: Boolean = false,
    val saveFailed: Boolean = false,
    val loadingMore: Boolean = false,
    val error: Boolean = false,
    val deliveryUnconfirmed: Boolean = false,
    val changedFiles: Int = 0,
    val branchNotice: Boolean = false,
    val sentPointer: String? = null,
    /** Why the last read failed, shown while [error] is set. */
    val readProblem: ChangesetReadProblem = ChangesetReadProblem.Unknown,
    /** Why the last Send did not reach the agent; null after a success or a new attempt. */
    val deliveryRefusal: ReviewRefusal? = null,
    /** Unfinished comments on other files, restored when their file opens again. */
    val parked: Map<ChangesetBytes, ChangesetParkedComposer> = emptyMap(),
    /** Source choices stay available while a comparison replaces the probe. */
    val lastWorktrees: List<ChangesetWorktree> = emptyList(),
) {
    val showsNavigation get() = !(agentCenter && composer)
    val summaries get() = probe?.list?.files.orEmpty()
    /** Files past the listed-entry cap: counted in the header and a closing row, never listed. */
    val omittedFiles: Int get() = probe?.omittedFiles ?: 0
    val current get() = loaded[file]
    val sourceWorktrees get() = probe?.worktrees ?: lastWorktrees
    val canChooseComparison get() = page != ChangesetPage.Removed &&
        (probe?.repository?.branch ?: lastBranch) != "HEAD" &&
        if (compareRef == null) probe?.list?.canCompare == true
        else probe == null || probe.repository.head != null
    val canPrepareReview get() = page == ChangesetPage.Ready && probe?.fingerprint?.complete == true && !reconcilingReview && !error
    val index get() = summaries.indexOfFirst { it.path == file }.coerceAtLeast(0)
}
/** An unfinished comment on one file. Opening another file parks it instead of discarding it. */
internal data class ChangesetParkedComposer(val selection: ChangesetAnchor, val text: String, val outdated: Boolean = false, val signature: String? = null)
internal const val CHANGESET_PARKED_LIMIT = 64
/** What an unfinished comment may hold: past the 16 KiB a comment may be, so
 *  the composer can say why Add is off. Saved and restored drafts share it. */
internal const val CHANGESET_COMPOSER_BYTES = 65536

/** Park the open composer under its file, then restore the destination's own unfinished comment. */
internal fun changesetSwitchFile(state: ChangesetReviewState, path: ChangesetBytes?, anchorProbe: ChangesetProbe? = state.probe): ChangesetReviewState {
    if (state.file == path) return state
    val from = state.file
    val selection = state.selection
    val signature = { file: ChangesetBytes -> anchorProbe?.fingerprint?.files?.firstOrNull { it.path == file }?.signature }
    var parked = state.parked
    if (from != null && selection != null && state.composerText.isNotBlank() && state.agentCenter)
        parked = (parked - from + (from to ChangesetParkedComposer(selection, state.composerText, state.selectionOutdated, signature(from))))
            .entries.toList().takeLast(CHANGESET_PARKED_LIMIT).associate { it.key to it.value }
    val restored = path?.let { parked[it] }
    // A parked quote taken from an earlier revision of the file is sent as outdated.
    val outdated = restored != null && (restored.outdated || !state.reconcilingReview && restored.signature != path?.let(signature))
    return state.copy(file = path, target = null, selection = restored?.selection, composer = restored != null && state.agentCenter,
        composerText = restored?.text.orEmpty(), selectionOutdated = outdated, parked = if (path != null) parked - path else parked)
}

internal fun changesetReconcileParked(
    parked: Map<ChangesetBytes, ChangesetParkedComposer>,
    signatures: Map<ChangesetBytes, String>,
    changedBranch: Boolean,
    changedHead: Boolean,
    destination: (ChangesetBytes) -> ChangesetBytes?,
    reanchor: (ChangesetAnchor, ChangesetBytes) -> ChangesetAnchor?,
): Map<ChangesetBytes, ChangesetParkedComposer> = buildMap {
    for ((path, draft) in parked) {
        val target = destination(path)
        // Keep both drafts if the destination already has its own text.
        if (target == null || target != path && (target in parked || target in this)) {
            put(path, draft.copy(outdated = true))
            continue
        }
        val signature = signatures[target]
        val scopeChanged = changedBranch || changedHead && draft.selection.side == "old"
        if (path == target && signature != null && signature == draft.signature && !scopeChanged) {
            put(path, draft)
            continue
        }
        val anchor = if (scopeChanged) null else reanchor(draft.selection, target)
        put(target, draft.copy(selection = anchor ?: draft.selection, signature = signature,
            outdated = draft.outdated || anchor == null))
    }
}

/** Why a change-set read failed. Host conditions (timeout, Git missing or too old) come
 * from the shared classifier (SharedChangesetReview.classifyHostProblem), like iOS. */
internal enum class ChangesetReadProblem { Unknown, TimedOut, GitMissing, GitTooOld, FilesChanged, NotConnected }
internal fun changesetReadProblem(failure: Throwable): ChangesetReadProblem {
    val read = failure as? ChangesetReadFailure
    if (read?.reason == "exec-null") return ChangesetReadProblem.NotConnected
    if (read?.reason == CHANGESET_LIST_CHANGED) return ChangesetReadProblem.FilesChanged
    // A transport timeout is not a reader failure; a reader diagnostic that mentions one is not a timeout.
    val timedOut = read == null && (failure is java.net.SocketTimeoutException || failure.message?.contains("timed out", ignoreCase = true) == true)
    if (read == null && !timedOut) return ChangesetReadProblem.Unknown
    val exitCode = read?.reason?.takeIf { it.startsWith("exit-") }?.removePrefix("exit-")?.toIntOrNull()
    val problem = try { SharedChangesetReview.classifyHostProblem(exitCode, read?.stderr ?: byteArrayOf(), timedOut) }
        catch (_: IllegalArgumentException) { null }
    return when (problem) {
        ChangesetHostProblem.TimedOut -> ChangesetReadProblem.TimedOut
        ChangesetHostProblem.GitMissing -> ChangesetReadProblem.GitMissing
        ChangesetHostProblem.GitTooOld -> ChangesetReadProblem.GitTooOld
        null -> ChangesetReadProblem.Unknown
    }
}
internal fun changesetReadProblemText(problem: ChangesetReadProblem): Int = when (problem) {
    ChangesetReadProblem.TimedOut -> R.string.changeset_read_timed_out
    ChangesetReadProblem.GitMissing -> R.string.changeset_git_missing
    ChangesetReadProblem.GitTooOld -> R.string.changeset_git_too_old
    ChangesetReadProblem.FilesChanged -> R.string.changeset_files_changed
    ChangesetReadProblem.NotConnected -> R.string.changeset_not_connected
    ChangesetReadProblem.Unknown -> R.string.changeset_read_failed
}

/** Why a review Send did not reach the agent. Shared by change-set and document review. */
internal data class ReviewRefusal(val reason: ReviewRefusalReason, val path: String? = null, val detail: String? = null)
internal enum class ReviewRefusalReason { AgentUnavailable, FilesChanged, HostWriteFailed, NotSent }
/** The host path inside a review pointer line: `Review comments: "<JSON-escaped path>" (…)`. */
internal fun reviewPointerPath(pointer: String?): String? {
    val start = pointer?.indexOf('"') ?: return null
    val end = pointer.lastIndexOf('"')
    if (start < 0 || end <= start) return null
    return runCatching { org.json.JSONArray("[" + pointer.substring(start, end + 1) + "]").getString(0) }.getOrNull()?.takeIf { it.startsWith('/') }
}

internal data class ChangesetEdge(val path: ChangesetBytes? = null, val end: Boolean = true, val version: Long = 0)
internal enum class ChangesetKey { NextChange, PreviousChange, NextFile, PreviousFile, Split, Full, Viewed, Comment, Escape, FileStart, FileEnd }
/** [control] is Ctrl alone: Ctrl+Home and Ctrl+End go to the file's start and end, like Home and End. */
internal fun changesetKey(code: Int, editing: Boolean, modified: Boolean, control: Boolean = false): ChangesetKey? {
    if (control && !editing) return when (code) {
        KeyEvent.KEYCODE_MOVE_HOME -> ChangesetKey.FileStart
        KeyEvent.KEYCODE_MOVE_END -> ChangesetKey.FileEnd
        else -> null
    }
    if (modified) return null
    if (code == KeyEvent.KEYCODE_ESCAPE) return ChangesetKey.Escape
    if (editing) return null
    return when (code) {
        KeyEvent.KEYCODE_J, KeyEvent.KEYCODE_DPAD_DOWN -> ChangesetKey.NextChange
        KeyEvent.KEYCODE_K, KeyEvent.KEYCODE_DPAD_UP -> ChangesetKey.PreviousChange
        KeyEvent.KEYCODE_RIGHT_BRACKET -> ChangesetKey.NextFile
        KeyEvent.KEYCODE_LEFT_BRACKET -> ChangesetKey.PreviousFile
        KeyEvent.KEYCODE_U -> ChangesetKey.Split
        KeyEvent.KEYCODE_F -> ChangesetKey.Full
        KeyEvent.KEYCODE_V -> ChangesetKey.Viewed
        KeyEvent.KEYCODE_C -> ChangesetKey.Comment
        KeyEvent.KEYCODE_MOVE_HOME -> ChangesetKey.FileStart
        KeyEvent.KEYCODE_MOVE_END -> ChangesetKey.FileEnd
        else -> null
    }
}
internal fun changesetCollapsed(file: ChangesetFileSummary): Boolean {
    val name = file.path.text.substringAfterLast('/').lowercase()
    return name in setOf("package-lock.json", "pnpm-lock.yaml", "yarn.lock", "cargo.lock", "gemfile.lock", "poetry.lock", "composer.lock", "gradle.lockfile") ||
        name.endsWith(".min.js") || name.endsWith(".min.css") || name.endsWith(".generated.kt")
}
internal fun changesetSelection(file: ChangesetFile, first: ChangesetLine, last: ChangesetLine = first, side: String = if (first.kind == "deletion") "old" else "new"): ChangesetAnchor? {
    require(side == "old" || side == "new")
    fun number(line: ChangesetLine) = if (side == "old") line.oldLine else line.newLine
    val a = number(first) ?: return null
    val b = number(last) ?: return null
    val lines = file.hunks.flatMap { it.lines }.filter { number(it) != null && (if (side == "old") it.kind != "addition" else it.kind != "deletion") }
    val chosen = lines.filter { number(it)!! in minOf(a, b)..maxOf(a, b) }.sortedBy { number(it) }
    if (chosen.isEmpty() || chosen.size > 1536 || chosen.size.toLong() != maxOf(a, b) - minOf(a, b) + 1) return null
    val start = lines.indexOf(chosen.first())
    val end = lines.indexOf(chosen.last())
    // Context is the quote's actual neighbours: a row across a hunk gap is
    // another part of the file, and Core would match against it.
    val low = minOf(a, b); val high = maxOf(a, b)
    val before = ArrayList<ChangesetBytes>(3)
    for (distance in 1..3) {
        val neighbor = lines.getOrNull(start - distance) ?: break
        if (number(neighbor) != low - distance) break
        before.add(0, neighbor.content)
    }
    val after = ArrayList<ChangesetBytes>(3)
    for (distance in 1..3) {
        val neighbor = lines.getOrNull(end + distance) ?: break
        if (number(neighbor) != high + distance) break
        after.add(neighbor.content)
    }
    return ChangesetAnchor(path = if (side == "old") file.oldPath ?: file.path else file.path, side = side,
        startLine = low, endLine = high, quotedLines = chosen.map { it.content },
        contextBefore = before, contextAfter = after,
        hunkHeader = file.hunks.firstOrNull { first in it.lines }?.header)
}
internal fun changesetCanPoll(visible: Boolean, foreground: Boolean) = visible && foreground

internal fun changesetChangeSelection(file: ChangesetFile, target: ChangesetTarget?): ChangesetAnchor? {
    val hunk = file.hunks.firstOrNull { it.id == target?.hunkID } ?: return null
    val start = hunk.lines.indexOfFirst { it.id == target?.lineID }
    if (start < 0) return null
    val block = hunk.lines.drop(start).takeWhile { it.kind != "context" }
    val additions = block.filter { it.kind == "addition" }
    val chosen = additions.ifEmpty { block.filter { it.kind == "deletion" } }
    return if (chosen.isEmpty()) null else changesetSelection(file, chosen.first(), chosen.last())
}

internal fun changesetPreviewFailure(failure: String?): Int? = when (failure) {
    null -> null
    "empty" -> R.string.changeset_review_empty
    "tooLarge" -> R.string.changeset_review_too_large
    "unsupportedVersion" -> R.string.changeset_review_unsupported
    "invalid" -> R.string.changeset_review_invalid
    else -> R.string.document_review_failed
}

internal fun changesetPrefetchable(file: ChangesetFileSummary): Boolean {
    val additions = file.additions ?: return false
    val deletions = file.deletions ?: return false
    return !changesetCollapsed(file) && !file.binary && additions <= 400 && deletions <= 400 - additions
}

internal fun changesetNearEnd(lastVisible: Int, visibleRows: Int, totalRows: Int): Boolean =
    totalRows > 0 && lastVisible >= totalRows - maxOf(visibleRows, 1) * 2 - 1

/** Without full contents, a quote keeps the lines it still matches exactly
 *  ([changesetAnchorInDiff]). Otherwise a new-side quote follows its lines
 *  through the parsed patch (iOS `ChangesetReviewReader` reanchoring), to an
 *  unbroken run of consecutive lines that holds it:
 *  - a run whose saved context the patch shows in full and agrees with
 *    (Core's `ReviewAnchoring` contextual match), when no other run's shown
 *    neighbours leave it possibly matching too, or
 *  - in a complete patch, its only run, when a shown side of the saved
 *    context agrees (a line inserted beside it changes the other side).
 *  The patch omits unchanged lines, so this is stricter than Core: a quote
 *  without saved context, an old-side quote, or any doubt reads as changed. */
internal fun changesetRelocateInDiff(anchor: ChangesetAnchor, file: ChangesetFile, complete: Boolean): ChangesetAnchor? {
    changesetAnchorInDiff(anchor, file)?.let { return it }
    val pattern = anchor.quotedLines
    val count = pattern.size
    if (anchor.side == "old" || anchor.contextBefore.isEmpty() && anchor.contextAfter.isEmpty()) return null
    if (count == 0 || count > 1536 || anchor.endLine - anchor.startLine + 1 != count.toLong()) return null
    // Linear (KMP) matching, as Core's ReviewAnchoring: generated files can
    // hold thousands of identical lines. A gap in line numbers ends a run.
    val prefix = IntArray(count)
    var length = 0
    for (i in 1 until count) {
        while (length > 0 && pattern[i] != pattern[length]) length = prefix[length - 1]
        if (pattern[i] == pattern[length]) length++
        prefix[i] = length
    }
    val starts = ArrayList<Long>()
    var previous: Long? = null
    length = 0
    for (hunk in file.hunks) for (line in hunk.lines) {
        val number = line.newLine ?: continue
        if (previous != null && number != previous + 1) length = 0
        previous = number
        while (length > 0 && line.content != pattern[length]) length = prefix[length - 1]
        if (line.content == pattern[length]) length++
        if (length == count) {
            starts += number - count + 1
            // More repeats than this cannot be told apart from the patch.
            if (starts.size > 8) return null
            length = prefix[length - 1]
        }
    }
    if (starts.isEmpty()) return null
    val shown = changesetShownContext(anchor, file, starts)
    val checks = starts.map { changesetContextAt(anchor, shown, it) }
    // A run whose saved context the patch does not contradict could be the
    // quote's: it must be the only such run.
    val possible = starts.indices.filter { !checks[it].mismatch }
    val start = when {
        possible.size == 1 && checks[possible[0]].full -> starts[possible[0]]
        complete && starts.size == 1 && checks[0].agrees -> starts[0]
        else -> null
    } ?: return null
    return anchor.copy(path = file.path, startLine = start, endLine = start + count - 1)
}

/** How the saved context compares with the lines the patch shows around a
 *  run starting at a line: [full] when every saved line is shown and equal;
 *  [agrees] when some shown side matches; [mismatch] when any shown line
 *  differs; [contradicts] when a shown side differs and none matches. */
private class ChangesetContextCheck(val full: Boolean, val agrees: Boolean, val mismatch: Boolean, val contradicts: Boolean)

private fun changesetShownContext(anchor: ChangesetAnchor, file: ChangesetFile, starts: Collection<Long>): Map<Long, ChangesetBytes> {
    val count = anchor.quotedLines.size
    val wanted = HashSet<Long>()
    for (start in starts) {
        for (i in anchor.contextBefore.indices) wanted += start - anchor.contextBefore.size + i
        for (i in anchor.contextAfter.indices) wanted += start + count + i
    }
    if (wanted.isEmpty()) return emptyMap()
    val last = wanted.max()
    val shown = HashMap<Long, ChangesetBytes>()
    for (hunk in file.hunks) for (line in hunk.lines) {
        val number = (if (anchor.side == "old") line.oldLine else line.newLine) ?: continue
        if (number > last) return shown
        if (number in wanted) shown[number] = line.content
    }
    return shown
}

private fun changesetContextAt(anchor: ChangesetAnchor, shown: Map<Long, ChangesetBytes>, start: Long): ChangesetContextCheck {
    /** null: none of this side is shown; otherwise whether every shown line agrees. */
    fun side(lines: List<ChangesetBytes>, first: Long): Boolean? {
        var seen = false
        for ((i, value) in lines.withIndex()) {
            val line = shown[first + i] ?: continue
            if (line != value) return false
            seen = true
        }
        return if (seen) true else null
    }
    val before = anchor.contextBefore; val after = anchor.contextAfter
    val first = side(before, start - before.size)
    val second = side(after, start + anchor.quotedLines.size)
    val full = before.indices.all { shown[start - before.size + it] == before[it] } &&
        after.indices.all { shown[start + anchor.quotedLines.size + it] == after[it] }
    return ChangesetContextCheck(full, first == true || second == true, first == false || second == false,
        (first == false || second == false) && first != true && second != true)
}

/** Exact coordinates and bytes can be kept without downloading whole-file
 *  contents, unless the lines the patch shows around them contradict the
 *  saved context on every shown side: then other lines took the quote's
 *  place, and Core decides from whole contents. */
internal fun changesetAnchorInDiff(anchor: ChangesetAnchor, file: ChangesetFile): ChangesetAnchor? {
    if (anchor.startLine <= 0 || anchor.endLine < anchor.startLine || anchor.endLine - anchor.startLine >= 1536) return null
    if (anchor.quotedLines.size.toLong() != anchor.endLine - anchor.startLine + 1) return null
    var expected = anchor.startLine
    var matched = false
    loop@ for (hunk in file.hunks) for (line in hunk.lines) {
        val number = if (anchor.side == "old") line.oldLine else line.newLine
        if (number == null || number < anchor.startLine) continue
        if (number != expected || line.content != anchor.quotedLines[(expected - anchor.startLine).toInt()]) return null
        if (expected == anchor.endLine) { matched = true; break@loop }
        expected++
    }
    if (!matched) return null
    if ((anchor.contextBefore.isNotEmpty() || anchor.contextAfter.isNotEmpty()) &&
        changesetContextAt(anchor, changesetShownContext(anchor, file, listOf(anchor.startLine)), anchor.startLine).contradicts) return null
    return anchor.copy(path = if (anchor.side == "old") file.oldPath ?: file.path else file.path)
}
internal fun changesetNeedsContents(state: ChangesetReviewState, summary: ChangesetFileSummary, refreshedFile: ChangesetFile?): Boolean {
    if (state.file == summary.path && (state.full || state.expandedGaps.isNotEmpty())) return true
    val anchors = state.drafts.map { it.comment.anchor } + listOfNotNull(state.selection) + state.parked.values.map { it.selection }
    return anchors.any { anchor ->
        anchor.resourceKind != "git-file" && (anchor.path == summary.path || anchor.path == summary.originalPath) &&
            refreshedFile?.let { changesetAnchorInDiff(anchor, it) } == null
    }
}

/** Keep large indexes on the JVM; only a three-target navigation window crosses JNI. */
internal fun changesetStepTarget(targets: List<ChangesetTarget>, current: ChangesetTarget?, fileIndex: Int, forward: Boolean): ChangesetTarget? {
    val index = current?.let { targets.indexOf(it) } ?: -1
    val window = if (index >= 0) targets.subList(maxOf(0, index - 1), minOf(targets.size, index + 2))
        else listOfNotNull(if (forward) targets.firstOrNull { it.fileIndex >= fileIndex } else targets.lastOrNull { it.fileIndex <= fileIndex })
    return SharedChangesetReview.step(window, current, fileIndex, forward)
}

/** A failed/capped contents attempt belongs to a file revision, not to a polling attempt. */
internal fun changesetContentsSettled(state: ChangesetReviewState, probe: ChangesetProbe, path: ChangesetBytes): Boolean {
    val prior = state.probe ?: return false
    val file = state.loaded[path] ?: return false
    return file.fullUnavailable && prior.fingerprint.scope == probe.fingerprint.scope &&
        prior.fingerprint.files.firstOrNull { it.path == path } == probe.fingerprint.files.firstOrNull { it.path == path } &&
        !changesetInterpretationChanged(prior, probe)
}

/** Where a comment points, as its card and composer name it (iOS
 *  `ChangesetReviewRules.commentLocation`): a file comment names the file
 *  alone; one line reads `path:5`, a range `path:5–8`. */
internal fun changesetCommentLocation(anchor: ChangesetAnchor): String {
    val path = anchor.path.text
    if (anchor.resourceKind == "git-file") return path
    val lines = if (anchor.startLine == anchor.endLine) "${anchor.startLine}" else "${anchor.startLine}–${anchor.endLine}"
    return "$path:$lines" + if (anchor.side == "old") " (−)" else ""
}

/** One comment's text is capped at 16 KiB of UTF-8, as on iOS. */
internal fun changesetCommentTooLong(text: String): Boolean = text.encodeToByteArray().size > 16384
