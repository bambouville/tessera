package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*

internal enum class ChangesetStop { FileMemory, ReaderMemory }
internal const val CHANGESET_FILE_BYTES = 64L * 1024 * 1024
internal const val CHANGESET_READER_BYTES = 192L * 1024 * 1024

/** Account retained text plus JVM rows, pairs, indexes and both cached layouts.
 * Reference/object allowances deliberately exceed their payload sizes. No wire bytes are retained. */
internal fun changesetRetainedBytes(file: ChangesetLoadedFile) = file.retainedBytes
internal fun changesetMeasureRetainedBytes(file: ChangesetLoadedFile): Long {
    fun stream(value: ChangesetLineStream?) = value?.rows.orEmpty().sumOf { 128L + (it.line?.content?.bytes?.size ?: 0) * 4L }
    val streamRows = maxOf(file.changes.rows.size, file.full?.rows?.size ?: 0).toLong()
    val displayRows = streamRows + file.file.hunks.size
    val anchors = if (file.full != null) file.full.rows.sumOf { row ->
        (if (row.line?.oldLine != null) 1L else 0L) + (if (row.line?.newLine != null) 1L else 0L)
    } else file.file.hunks.sumOf { h -> h.lines.sumOf { line ->
        (if (line.oldLine != null) 1L else 0L) + (if (line.newLine != null) 1L else 0L)
    } }
    return 1024L + file.file.hunks.sumOf { h -> 256L + h.header.bytes.size * 4L +
        h.lines.sumOf { 256L + it.content.bytes.size * 4L + it.id.length * 2L } } +
        stream(file.changes) + stream(file.full) + (file.old?.size ?: 0) * 2L + (file.new?.size ?: 0) * 2L +
        (file.pairs.size + file.fullPairs.size) * 96L + file.targets.orEmpty().size * 128L +
        // Reserve derived layouts even while the Compose row worker owns them,
        // and after resume has discarded the stored cache. Only one mode is retained.
        displayRows * (80L + 96L) + anchors * 256L
}
internal fun changesetStopped(file: ChangesetLoadedFile, reason: ChangesetStop): ChangesetLoadedFile =
    file.copy(stopped = reason, rowCache = null, nextOffset = null, limited = true, file = file.file.copy(complete = false),
        changes = file.changes.copy(complete = false, capped = true))

internal fun changesetLimitFile(file: ChangesetLoadedFile, previous: ChangesetLoadedFile? = null): ChangesetLoadedFile {
    if (changesetRetainedBytes(file) <= CHANGESET_FILE_BYTES) return file
    // Contents are optional; preserve the validated patch prefix when they exceed the budget.
    val patch = file.copy(full = null, old = null, new = null, fullPairs = emptyList(), rowCache = null)
    val retained = if (changesetRetainedBytes(patch) <= CHANGESET_FILE_BYTES) patch else previous ?: patch.copy(
        file = patch.file.copy(hunks = emptyList()), changes = ChangesetLineStream(emptyList(), false, true),
        pairs = emptyList(), targets = emptyList())
    return changesetStopped(retained.copy(contentsAttempted = file.contentsAttempted), ChangesetStop.FileMemory)
}
internal fun changesetRetainFiles(files: Map<ChangesetBytes, ChangesetLoadedFile>, selected: ChangesetBytes?): Map<ChangesetBytes, ChangesetLoadedFile> {
    fun placeholder(file: ChangesetLoadedFile) = changesetStopped(file.copy(file = file.file.copy(hunks = emptyList()),
        changes = ChangesetLineStream(emptyList(), false, true), pairs = emptyList(), targets = emptyList(),
        full = null, old = null, new = null, fullPairs = emptyList(), rowCache = null), ChangesetStop.ReaderMemory)
    val placeholders = files.mapValues { (_, file) -> placeholder(file) }
    var remaining = CHANGESET_READER_BYTES - placeholders.values.sumOf(::changesetRetainedBytes)
    val result = LinkedHashMap<ChangesetBytes, ChangesetLoadedFile>()
    // Reserve every placeholder before admitting payloads, including at the exact boundary.
    for (path in listOfNotNull(selected).filter { it in files } + files.keys.filter { it != selected }) {
        val file = changesetLimitFile(files.getValue(path))
        val extra = changesetRetainedBytes(file) - changesetRetainedBytes(placeholders.getValue(path))
        if (extra <= remaining) { result[path] = file; remaining -= extra }
        else result[path] = placeholders.getValue(path)
    }
    return result
}

/** The core owns Git interpretation policy, including incomplete snapshots and raw paths.
 * Only .gitattributes files decide it, so send just names ending that way (a superset
 * the core filters exactly) rather than every entry of a 10,000-file list. */
internal fun changesetInterpretationChanged(previous: ChangesetProbe?, next: ChangesetProbe): Boolean {
    fun ChangesetFingerprint.attributes() = copy(files = files.filter { changesetMayBeAttributes(it.path) })
    fun ChangesetStatus.attributes() = copy(entries = entries.filter { changesetMayBeAttributes(it.path) || it.originalPath?.let(::changesetMayBeAttributes) == true })
    return SharedChangesetReview.interpretationChanged(previous?.fingerprint?.attributes(), next.fingerprint.attributes(),
        previous?.status?.attributes(), next.status.attributes())
}
private val CHANGESET_ATTRIBUTES_SUFFIX = ".gitattributes".encodeToByteArray()
private fun changesetMayBeAttributes(path: ChangesetBytes): Boolean {
    val bytes = path.bytes
    if (bytes.size < CHANGESET_ATTRIBUTES_SUFFIX.size) return false
    val start = bytes.size - CHANGESET_ATTRIBUTES_SUFFIX.size
    return CHANGESET_ATTRIBUTES_SUFFIX.indices.all { bytes[start + it] == CHANGESET_ATTRIBUTES_SUFFIX[it] }
}

/** A continuation belongs to its path, not unrelated worktree edits. Keep the
 * global interpretation/scope gates and compare exact per-path evidence. */
internal fun changesetPagedFileChanged(previous: ChangesetProbe, next: ChangesetProbe, path: ChangesetBytes): Boolean {
    val before = previous.fingerprint.files.firstOrNull { it.path == path } ?: return true
    val after = next.fingerprint.files.firstOrNull { it.path == path } ?: return true
    return !previous.fingerprint.complete || !next.fingerprint.complete ||
        previous.fingerprint.scope != next.fingerprint.scope || before != after ||
        previous.repository.worktree != next.repository.worktree || previous.comparison != next.comparison ||
        previous.status.entries.filter { it.path == path } != next.status.entries.filter { it.path == path } ||
        changesetInterpretationChanged(previous, next)
}
