package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.ChangesetExec
import com.bambouville.tessera.files.ChangesetExecResult
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.io.IOException

internal class ChangesetReadFailure(val diagnostic: String = "", val missing: Boolean = false, val reason: String = "decode", val stderr: ByteArray = byteArrayOf()) : IOException(diagnostic)
internal data class ChangesetComparison(val ref: String, val base: String, val tip: String, val commits: Long, val swapped: Boolean = false)
internal data class ChangesetProbe(
    val repository: ChangesetRepository,
    val worktrees: List<ChangesetWorktree>,
    val status: ChangesetStatus,
    val stats: List<ChangesetNumstat>,
    val list: ChangesetFileList,
    val fingerprint: ChangesetFingerprint,
    val comparison: ChangesetComparison?,
    val hashes: Map<ChangesetBytes, ByteArray> = emptyMap(),
    /** Status entries past SharedChangesetReview.MAXIMUM_LISTED_ENTRIES (counted, not listed). */
    val omittedFiles: Int = 0,
    val listPages: Int = 1,
)
/** Reader reason when a list kept changing between pages (more than three restarts). */
internal const val CHANGESET_LIST_CHANGED = "list-changed"
/** Untracked files cost one Git process each for line counts. Larger sets list
 * without counts (they still diff when opened). Same bound as iOS. */
internal const val CHANGESET_UNTRACKED_NUMSTAT_LIMIT = 512
/** Batch failures worth retrying in halves: a capped or truncated frame. */
private val CHANGESET_SPLIT_REASONS = setOf("capped", "decode")
/** A status or numstat list joined from pages on whole records; each slice
 * parses on its own (the core's per-operation byte bound). */
internal class ChangesetListOutput(val slices: List<ByteArray>, val assembly: ChangesetListAssembly) {
    val omittedEntries: Int get() = assembly.omittedEntries
    val bytes: ByteArray by lazy {
        val joined = ByteArray(slices.sumOf { it.size }); var at = 0
        slices.forEach { it.copyInto(joined, at); at += it.size }
        joined
    }
}
internal fun changesetListedStatus(list: ChangesetListOutput): ChangesetStatus {
    val headers = LinkedHashMap<String, String>(); val entries = ArrayList<ChangesetStatusEntry>(); var complete = true
    for (slice in list.slices) {
        if (slice.isEmpty()) continue
        val part = SharedChangesetReview.status(slice, SharedChangesetReview.MAXIMUM_LISTED_ENTRIES, SharedChangesetReview.MAXIMUM_BYTES, false)
        part.headers.forEach { (key, value) -> headers.putIfAbsent(key, value) }
        entries += part.entries; complete = complete && part.complete
    }
    return ChangesetStatus(headers, entries, complete)
}
internal fun changesetListedNumstat(list: ChangesetListOutput): List<ChangesetNumstat> = list.slices.filter { it.isNotEmpty() }
    .flatMap { SharedChangesetReview.numstat(it, SharedChangesetReview.MAXIMUM_LISTED_ENTRIES, SharedChangesetReview.MAXIMUM_BYTES) }
/** Past the listed-entry cap, numstat may name files status did not list. */
internal fun changesetListedStats(stats: List<ChangesetNumstat>, status: ChangesetStatus, omitted: Int): List<ChangesetNumstat> {
    if (omitted <= 0) return stats
    val paths = HashSet<ChangesetBytes>(status.entries.size * 2)
    status.entries.forEach { paths += it.path; it.originalPath?.let(paths::add) }
    return stats.filter { it.path in paths }
}
/** The paths (and first original path of each) that fileList(status, stats) lists, sorted. */
internal fun changesetFingerprintPaths(status: ChangesetStatus, stats: List<ChangesetNumstat>): List<ChangesetBytes> {
    val originals = LinkedHashMap<ChangesetBytes, ChangesetBytes?>()
    fun add(path: ChangesetBytes, original: ChangesetBytes?) {
        if (!originals.containsKey(path)) originals[path] = original
        else if (originals[path] == null && original != null) originals[path] = original
    }
    status.entries.forEach { if (it.kind != "!") add(it.path, it.originalPath) }
    stats.forEach { add(it.path, it.originalPath) }
    return (originals.keys + originals.values.filterNotNull()).distinct().sortedWith { a, b -> compareChangesetBytes(a.bytes, b.bytes) }
}
internal data class ChangesetLoadedFile(
    val file: ChangesetFile,
    val changes: ChangesetLineStream,
    val pairs: List<ChangesetPairedRow>,
    val full: ChangesetLineStream? = null,
    val old: ByteArray? = null,
    val new: ByteArray? = null,
    val fullPairs: List<ChangesetPairedRow> = emptyList(),
    val nextOffset: Long? = null,
    val nextHunkIndex: Int = 0,
    val continuation: ChangesetHunkContinuation? = null,
    val pairingTail: ChangesetPairingTail? = null,
    val limited: Boolean = false,
    val targets: List<ChangesetTarget>? = null,
    val pageCount: Int = 1,
    val contentsAttempted: Boolean = false,
    /** Identity of page one; continuations preserve it, fresh reads replace it. */
    val pageOrigin: Any = Any(),
    val rowCache: ChangesetRowCache? = null,
    val stopped: ChangesetStop? = null,
) {
    @Volatile private var measuredRetainedBytes: Long? = null
    val retainedBytes: Long get() = measuredRetainedBytes ?: changesetMeasureRetainedBytes(this).also { measuredRetainedBytes = it }

    /** Layouts are already reserved in the estimate. Only this content-preserving
     * copy may carry it; ordinary data-class copies measure their changed payload. */
    fun withoutRowCache(): ChangesetLoadedFile = if (rowCache == null) this else
        copy(rowCache = null).also { it.measuredRetainedBytes = measuredRetainedBytes }

    val hasPayload: Boolean get() = stopped != ChangesetStop.ReaderMemory
    val fullUnavailable: Boolean get() = contentsAttempted && full == null &&
        (old == null || new == null || file.binary || nextOffset == null || stopped != null)
}

/** Background commands can occupy two slots; visible reads always have the third. */
private object ChangesetPrefetch : AbstractCoroutineContextElement(Key) {
    object Key : CoroutineContext.Key<ChangesetPrefetch>
}

/** All calls, including JNI parsing and pairing, run on the controller's IO lane. */
internal class ChangesetReader(private val exec: ChangesetExec,
    /** Paths per fingerprint/untracked-numstat command (opt-in batches; iOS uses the same 256). */
    private val batchPaths: Int = SharedChangesetReview.MAXIMUM_BATCH_PATHS) {
    private companion object { val BATCHED = setOf("fingerprints", "untrackedNumstats") }
    private val permits = Semaphore(3)
    private val backgroundPermits = Semaphore(2)
    private suspend fun execute(shell: String, maximumBytes: Int): ChangesetExecResult? {
        return if (currentCoroutineContext()[ChangesetPrefetch.Key] != null)
            backgroundPermits.withPermit { permits.withPermit { exec.run(shell, maximumBytes) } }
        else permits.withPermit { exec.run(shell, maximumBytes) }
    }
    private var comparisonCache: Pair<String, ChangesetComparison>? = null
    private var comparisonDiffCache: Pair<String, ChangesetDiff>? = null
    private suspend fun output(request: ChangesetCommandRequest, requireComplete: Boolean = false): Pair<ChangesetCommandOutput, ByteArray> {
        val plan = try {
            if (request.operation in BATCHED) SharedChangesetReview.command(request, batchPaths) else SharedChangesetReview.command(request)
        } catch (failure: IllegalArgumentException) { throw ChangesetReadFailure(failure.message.orEmpty()) }
        val result = execute(plan.shell, plan.maximumWireBytes) ?: throw ChangesetReadFailure(reason = "exec-null")
        if (result.capped) throw ChangesetReadFailure(reason = "capped", stderr = result.stderr)
        if (result.exitStatus != 0) throw ChangesetReadFailure(reason = "exit-${result.exitStatus}", stderr = result.stderr)
        val decoded = try { SharedChangesetReview.decodeOutput(result.stdout, plan.maximumBytes) }
            catch (failure: Exception) { throw ChangesetReadFailure(reason = "decode", stderr = result.stderr) }
        if (decoded.exitCode == null && !decoded.capped) throw ChangesetReadFailure(reason = "decode", stderr = result.stderr)
        if (decoded.exitCode != 0 && !decoded.capped) throw ChangesetReadFailure(result.stderr.decodeToString(), decoded.exitCode == 2, "exit-${decoded.exitCode}", result.stderr)
        if (requireComplete && decoded.capped) throw ChangesetReadFailure(reason = "capped", stderr = result.stderr)
        return decoded to result.stderr
    }
    private suspend fun <T> parsed(request: ChangesetCommandRequest, parse: (ByteArray) -> T): T {
        val (decoded, stderr) = output(request, requireComplete = true)
        if (!decoded.complete) throw ChangesetReadFailure(reason = if (decoded.capped) "capped" else "decode", stderr = stderr)
        return try { parse(decoded.bytes) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) { throw ChangesetReadFailure(reason = "decode", stderr = stderr) }
    }
    suspend fun command(request: ChangesetCommandRequest): ByteArray = parsed(request) { it }
    suspend fun pollStamp(root: ChangesetBytes): String? = try {
        val stamp = command(ChangesetCommandRequest("pollStamp", root, maximumBytes = 65)).decodeToString()
        stamp.takeIf { (it.length == 41 || it.length == 65) && it.last() == '\n' && it.dropLast(1).all { c -> c in '0'..'9' || c in 'a'..'f' } }
    } catch (cancelled: CancellationException) { throw cancelled }
    catch (_: Exception) { null }

    private suspend fun diff(request: ChangesetCommandRequest): ChangesetDiff {
        val decoded = output(request).first
        return SharedChangesetReview.diff(decoded.bytes, decoded.capped)
    }
    suspend fun locate(directory: ChangesetBytes): ChangesetRepository =
        parsed(ChangesetCommandRequest("locate", directory), SharedChangesetReview::repository)

    /** Status and numstat page within MAXIMUM_LIST_PAGE_BYTES on whole records, up to
     * MAXIMUM_LISTED_ENTRIES (later entries are counted, not listed). A page that shows an
     * earlier page changed restarts the list, at most three times. [firstPage] sees the first
     * page of a list that needs more than one, and the whole list once it is complete. */
    internal suspend fun list(
        base: ChangesetCommandRequest,
        firstPageOnly: Boolean = false,
        firstPage: (suspend (ChangesetListOutput) -> Unit)? = null,
    ): ChangesetListOutput {
        var assembly = ChangesetListAssembly(base.operation, SharedChangesetReview.MAXIMUM_LISTED_ENTRIES)
        val slices = ArrayList<ByteArray>()
        var reported = false
        while (!assembly.complete) {
            currentCoroutineContext().ensureActive()
            val request = base.copy(offset = assembly.nextOffset, maximumBytes = SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES)
            val plan = try { SharedChangesetReview.command(request) }
                catch (failure: IllegalArgumentException) { throw ChangesetReadFailure(failure.message.orEmpty()) }
            val result = execute(plan.shell, plan.maximumWireBytes) ?: throw ChangesetReadFailure(reason = "exec-null")
            if (result.capped) throw ChangesetReadFailure(reason = "capped", stderr = result.stderr)
            val decoded = try { SharedChangesetReview.listPage(result.stdout, request) } catch (_: IllegalArgumentException) { null }
            val page = decoded?.page ?: run {
                // A producer failure prints its status instead of a frame.
                val code = decoded?.exitCode ?: result.exitStatus?.takeIf { it != 0 }
                throw if (code == null) ChangesetReadFailure(reason = "decode", stderr = result.stderr)
                    else ChangesetReadFailure(result.stderr.decodeToString(), code == 2, "exit-$code", result.stderr)
            }
            val appended = try { SharedChangesetReview.listAssemblyAppend(assembly, page) }
                catch (_: IllegalArgumentException) { throw ChangesetReadFailure(reason = "decode", stderr = result.stderr) }
            assembly = appended.assembly
            when (appended.step) {
                ChangesetListStep.Restarted -> {
                    // Busy trees (a build writing files) can keep changing; stop rather than loop.
                    if (assembly.restarts > 3) throw ChangesetReadFailure("files changed while listing", reason = CHANGESET_LIST_CHANGED, stderr = result.stderr)
                    slices.clear(); reported = false
                }
                ChangesetListStep.Next -> {
                    slices += appended.consumed
                    if (firstPageOnly) return ChangesetListOutput(slices.toList(), assembly)
                    if (!reported) { reported = true; firstPage?.invoke(ChangesetListOutput(slices.toList(), assembly)) }
                }
                ChangesetListStep.Done -> slices += appended.consumed
            }
        }
        return ChangesetListOutput(slices, assembly).also { if (reported) firstPage?.invoke(it) }
    }
    private fun listedStatus(list: ChangesetListOutput): ChangesetStatus {
        val status = try { changesetListedStatus(list) } catch (_: IllegalArgumentException) { throw ChangesetReadFailure(reason = "decode") }
        if (!status.complete) throw ChangesetReadFailure(reason = "decode")
        return status
    }
    private fun listedNumstat(list: ChangesetListOutput): List<ChangesetNumstat> =
        try { changesetListedNumstat(list) } catch (_: IllegalArgumentException) { throw ChangesetReadFailure(reason = "decode") }

    /** Same entry count as iOS: status records outside nested worktrees, plus
     * entries past the listed cap; no numstats. Entry lookups run per folder,
     * pane and `cd`, so they read page 0 only: exact when the list fits there,
     * otherwise the host's total less the ignored or nested entries page 0 shows. */
    suspend fun entryCount(repository: ChangesetRepository): Int = coroutineScope {
        val trees = async { worktrees(repository.worktree) }
        val listed = list(ChangesetCommandRequest("status", repository.worktree), firstPageOnly = true)
        val whole = listed.assembly.complete
        val status = if (whole) listedStatus(listed)
            else try { changesetListedStatus(listed) } catch (_: IllegalArgumentException) { throw ChangesetReadFailure(reason = "decode") }
        val nested = nestedChangesetRoots(repository.worktree, trees.await())
        val visible = status.entries.count { entry -> entry.kind != "!" && nested.none { belowChangesetPath(entry.path, it) } }
        if (whole) visible + listed.omittedEntries
        else maxOf(visible.toLong(), listed.assembly.totalEntries - (status.entries.size - visible)).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }

    /** Entry points need repository membership and a file count, never content hashes/diffs. */
    suspend fun summary(repository: ChangesetRepository): ChangesetFileList {
        return coroutineScope {
            val trees = async { worktrees(repository.worktree) }
            val statusTask = async { list(ChangesetCommandRequest("status", repository.worktree)) }
            val statTask = async { list(ChangesetCommandRequest("numstat", repository.worktree)) }
            val listed = statusTask.await()
            val status = listedStatus(listed)
            val nested = nestedChangesetRoots(repository.worktree, trees.await())
            val filtered = status.copy(entries = status.entries.filterNot { entry -> nested.any { belowChangesetPath(entry.path, it) } })
            val untrackedPaths = filtered.entries.filter { it.kind == "?" }.map { it.path }
            val untracked = if (untrackedPaths.size <= CHANGESET_UNTRACKED_NUMSTAT_LIMIT) batchNumstats(repository.worktree, untrackedPaths) else emptyList()
            val stats = changesetListedStats(listedNumstat(statTask.await()), status, listed.omittedEntries)
            SharedChangesetReview.fileList(filtered, stats + untracked, null, repository.head != null && repository.branch != "HEAD")
        }
    }

    /** Split capped output, retaining exact input ordering. Never parse a truncated frame. */
    private suspend fun <T> batch(paths: List<ChangesetBytes>, read: suspend (List<ChangesetBytes>) -> List<T>): List<T> {
        suspend fun chunk(values: List<ChangesetBytes>): List<T> {
            return try { read(values) } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: ChangesetReadFailure) {
                // Only an over-long frame shrinks with fewer paths. Other failures (disconnect,
                // Git errors) would cost up to 2 x batchPaths commands per batch before failing.
                if (values.size == 1 || failure.reason !in CHANGESET_SPLIT_REASONS) throw failure
                val half = values.size / 2
                coroutineScope {
                    val left = async { chunk(values.take(half)) }
                    val right = async { chunk(values.drop(half)) }
                    left.await() + right.await()
                }
            }
        }
        return coroutineScope {
            paths.chunked(batchPaths).map { async { chunk(it) } }.awaitAll().flatten()
        }
    }
    private suspend fun batchNumstats(root: ChangesetBytes, paths: List<ChangesetBytes>) = batch(paths) {
        SharedChangesetReview.numstat(command(ChangesetCommandRequest("untrackedNumstats", root, paths = it)))
    }
    private suspend fun batchHashes(root: ChangesetBytes, paths: List<ChangesetBytes>) = batch(paths) {
        SharedChangesetReview.decodeFingerprints(command(ChangesetCommandRequest("fingerprints", root, paths = it)), it, batchPaths)
    }.associate { it.path to it.bytes }

    private suspend fun comparison(repository: ChangesetRepository, ref: String, swapped: Boolean, runCommand: suspend (ChangesetCommandRequest) -> ByteArray): ChangesetComparison {
        val chosen = parsed(ChangesetCommandRequest("branches", repository.worktree, revision = ref), SharedChangesetReview::branches)
            .firstOrNull { it.ref == ref }?.`object` ?: throw ChangesetReadFailure()
        val head = repository.head ?: throw ChangesetReadFailure()
        val range = SharedChangesetReview.comparisonRange(head, chosen, swapped)
        val tip = range.tip
        val cacheKey = "$ref:${range.base}:$tip:$swapped"
        comparisonCache?.takeIf { it.first == cacheKey }?.let { return it.second }
        val base = runCommand(ChangesetCommandRequest("mergeBase", repository.worktree, base = range.base, revision = tip)).decodeToString().trim()
        val commits = runCommand(ChangesetCommandRequest("commitCount", repository.worktree, base = base, revision = tip)).decodeToString().trim().toLong()
        return ChangesetComparison(ref, base, tip, commits, swapped).also { comparisonCache = cacheKey to it }
    }
    suspend fun branches(root: ChangesetBytes): List<ChangesetBranch> {
        val request = ChangesetCommandRequest("branches", root)
        val first = output(request)
        val (result, stderr) = if (first.first.capped)
            output(request.copy(maximumBytes = SharedChangesetReview.MAXIMUM_BYTES)) else first
        if (!result.complete && !result.capped) throw ChangesetReadFailure(reason = "decode", stderr = stderr)
        val bytes = if (result.capped) changesetBranchPrefix(result.bytes) else result.bytes
        return SharedChangesetReview.branches(bytes)
    }

    suspend fun worktrees(root: ChangesetBytes): List<ChangesetWorktree> {
        val request = ChangesetCommandRequest("worktrees", root)
        return try { parsed(request, SharedChangesetReview::worktrees) }
        catch (failure: ChangesetReadFailure) {
            if (failure.reason != "capped") throw failure
            val listed = list(request)
            // A partial list cannot safely exclude nested worktrees.
            if (listed.omittedEntries != 0) throw ChangesetReadFailure(reason = "capped")
            listed.slices.filter { it.isNotEmpty() }.flatMap(SharedChangesetReview::worktrees)
        }
    }
    suspend fun defaultBranch(root: ChangesetBytes): String =
        command(ChangesetCommandRequest("defaultBranch", root)).decodeToString().trim().trimEnd('\u0000')

    private class ProbeInputs(val statusBytes: ByteArray, val status: ChangesetStatus, val statBytes: ByteArray,
        val stats: List<ChangesetNumstat>, val omitted: Int, val listPages: Int)

    /** [onPreview] receives a provisional probe (status only, no counts or signatures,
     * incomplete fingerprint) after the first and the last page of a status list that
     * needs several pages, so a large list paints early. */
    suspend fun probe(root: ChangesetBytes, compareRef: String?, swapped: Boolean = false,
        onPreview: (suspend (ChangesetProbe) -> Unit)? = null): ChangesetProbe = coroutineScope {
        // Inherit the caller's worker dispatcher; other SSH features share the connection.
        suspend fun probeCommand(request: ChangesetCommandRequest): ByteArray = command(request)
        val repo = locate(root)
        val hasHead = repo.head != null && repo.branch != "HEAD"
        val treesTask = async { worktrees(repo.worktree) }
        val comparisonTask = async { compareRef?.let { comparison(repo, it, swapped, ::probeCommand) } }
        val preview = onPreview?.takeIf { compareRef == null }?.let { publish ->
            val callback: suspend (ChangesetListOutput) -> Unit = { listed ->
                val status = listedStatus(listed)
                publish(ChangesetProbe(repo, emptyList(), status, emptyList(), SharedChangesetReview.fileList(status, emptyList(), null, hasHead),
                    ChangesetFingerprint("provisional", "", emptyList(), complete = false), null,
                    omittedFiles = if (listed.assembly.complete) listed.omittedEntries else 0))
            }
            callback
        }
        val statusTask = async { if (compareRef == null) list(ChangesetCommandRequest("status", repo.worktree), firstPage = preview) else null }
        val statTask = async {
            val comparison = comparisonTask.await()
            list(ChangesetCommandRequest("numstat", repo.worktree, base = comparison?.base, revision = comparison?.tip))
        }
        val inputsTask = async {
            val statusList = statusTask.await()
            val status = statusList?.let { listedStatus(it) } ?: ChangesetStatus()
            val statList = statTask.await()
            // Comparisons list from numstat; its cap is the one that omits files.
            val omitted = statusList?.omittedEntries ?: statList.omittedEntries
            ProbeInputs(statusList?.bytes ?: byteArrayOf(), status, statList.bytes,
                changesetListedStats(listedNumstat(statList), status, if (statusList != null) omitted else 0), omitted,
                maxOf(statList.slices.size, statusList?.slices?.size ?: 0))
        }
        // Fingerprints depend on status/numstat, not branch/worktree discovery.
        // Only untracked paths need the nested-worktree filter before reading.
        val hashesTask = async {
            val inputs = inputsTask.await()
            val rawStatus = inputs.status
            if (compareRef != null) emptyMap() else {
                val paths = changesetFingerprintPaths(rawStatus, inputs.stats)
                val untracked = rawStatus.entries.filter { it.kind == "?" }.map { it.path }.toSet()
                if (untracked.isEmpty()) batchHashes(repo.worktree, paths)
                else if (treesTask.isCompleted) {
                    val nested = nestedChangesetRoots(repo.worktree, treesTask.await())
                    batchHashes(repo.worktree, paths.filterNot { path -> nested.any { belowChangesetPath(path, it) } })
                } else coroutineScope {
                    val tracked = async { batchHashes(repo.worktree, paths.filterNot { it in untracked }) }
                    val nested = nestedChangesetRoots(repo.worktree, treesTask.await())
                    val other = batchHashes(repo.worktree, paths.filter { path -> path in untracked && nested.none { belowChangesetPath(path, it) } })
                    tracked.await() + other
                }
            }
        }
        val inputs = inputsTask.await()
        val rawStatus = inputs.status
        val listedTrees = treesTask.await()
        val trees = if (listedTrees.any { it.path == repo.worktree }) listedTrees else listedTrees +
            ChangesetWorktree(repo.worktree, repo.head,
                branch = repo.branch.takeUnless { it == "HEAD" }?.let { "refs/heads/$it" }, detached = repo.branch == "HEAD")
        val comparison = comparisonTask.await()
        // Nested worktrees belong to their own tabs. Do not read their untracked files.
        val nested = nestedChangesetRoots(repo.worktree, trees)
        val status = rawStatus.copy(entries = rawStatus.entries.filterNot { entry -> nested.any { belowChangesetPath(entry.path, it) } })
        val stats = inputs.stats.toMutableList()
        val untracked = status.entries.filter { it.kind == "?" }.map { it.path }
        if (untracked.size <= CHANGESET_UNTRACKED_NUMSTAT_LIMIT) stats += batchNumstats(repo.worktree, untracked)
        val comparisonDiff = if (comparison == null) null else {
            val key = "${comparison.base}:${comparison.tip}"
            comparisonDiffCache?.takeIf { it.first == key }?.second ?: run {
                diff(ChangesetCommandRequest("diff", repo.worktree, base = comparison.base, revision = comparison.tip, context = 0))
            }.also { comparisonDiffCache = key to it }
        }
        val list = SharedChangesetReview.fileList(if (comparison == null) status else null, stats, comparisonDiff, hasHead)
        if (!list.complete && comparison == null) throw ChangesetReadFailure(reason = "decode")
        val hashes = hashesTask.await()
        val entries = HashMap<ChangesetBytes, ChangesetStatusEntry>(status.entries.size * 2)
        status.entries.forEach { entries.putIfAbsent(it.path, it) }
        val statsByPath = HashMap<ChangesetBytes, ChangesetNumstat>(stats.size * 2)
        stats.forEach { statsByPath.putIfAbsent(it.path, it) }
        val signatures = SharedChangesetReview.fileFingerprints(list.files.sortedWith { a, b -> compareChangesetBytes(a.path.bytes, b.path.bytes) }.map { file ->
            val entry = entries[file.path]
            val stat = statsByPath[file.path]
            // Canonical per-path fields, with NUL delimiters; never display text as identity.
            val perStatus = ((listOf(entry?.kind.orEmpty(), entry?.xy.orEmpty(), entry?.submodule.orEmpty()) + entry?.fields.orEmpty())
                .joinToString("\u0000").encodeToByteArray() + (entry?.originalPath?.bytes ?: byteArrayOf()))
            val perStat = "${stat?.additions}:${stat?.deletions}:${stat?.binary}".encodeToByteArray()
            val hash = if (comparison == null) hashes[file.path] ?: throw ChangesetReadFailure()
                else "${comparison.base}:${comparison.tip}".encodeToByteArray()
            ChangesetFileFingerprintInput(file.path, perStatus, perStat, hash)
        })
        val scope = SharedChangesetReview.workingTreeKey("", repo.worktree) + ":${repo.head}:${repo.branch}:${comparison?.base}:${comparison?.tip}:${comparison?.swapped}"
        val fingerprint = SharedChangesetReview.fingerprint(scope, inputs.statusBytes, inputs.statBytes, signatures, true)
        ChangesetProbe(repo, trees, status, stats, list, fingerprint, comparison, hashes, omittedFiles = inputs.omitted, listPages = inputs.listPages)
    }

    private fun request(probe: ChangesetProbe, summary: ChangesetFileSummary, checked: Boolean, offset: Long = 0) =
        ChangesetCommandRequest(if (probe.status.entries.any { it.path == summary.path && it.kind == "?" }) "untrackedDiff" else "diff",
            probe.repository.worktree, path = summary.path, originalPath = summary.originalPath,
            base = probe.comparison?.base, revision = probe.comparison?.tip,
            maximumBytes = SharedChangesetReview.MAXIMUM_BYTES, checked = checked, offset = offset)

    internal data class Read(val request: ChangesetCommandRequest, val evidence: ChangesetCheckedDiff,
        val loaded: ChangesetLoadedFile, val contentsFailed: Boolean = false,
        val fallbackFingerprint: ChangesetFingerprint? = null, val retainingProbe: ChangesetProbe? = null,
        val pageFailure: String? = null)

    /** Fetch contents in the same command wave; checked evidence never vouches for those bytes. */
    suspend fun read(probe: ChangesetProbe, summary: ChangesetFileSummary, full: Boolean,
        checked: Boolean = true, previous: ChangesetLoadedFile? = null, maximumBytes: Int = SharedChangesetReview.MAXIMUM_BYTES, retaining: ChangesetLoadedFile? = null): Read = coroutineScope {
        val offset = previous?.nextOffset ?: 0
        val request = request(probe, summary, checked, offset).copy(maximumBytes = maximumBytes,
            prefixChecksum = previous?.file?.nextPrefixChecksum.takeIf { offset > 0 })
        val retainedContents = previous ?: retaining
        val wantContents = full && !summary.binary && retainedContents?.contentsAttempted != true
        val pageTask = async {
            val plan = SharedChangesetReview.command(request)
            val result = execute(plan.shell, plan.maximumWireBytes) ?: throw ChangesetReadFailure()
            if (result.capped || result.exitStatus != 0) throw ChangesetReadFailure()
            SharedChangesetReview.decodeCheckedDiff(result.stdout, request)
        }
        val contentsTask = async {
            try {
                coroutineScope {
                    val old = async {
                        if (!wantContents) null else if (summary.change in setOf("added", "untracked")) byteArrayOf()
                        else command(ChangesetCommandRequest("content", probe.repository.worktree,
                            path = summary.originalPath ?: summary.path, side = "old", base = probe.comparison?.base ?: probe.repository.head))
                    }
                    val new = async {
                        if (!wantContents) null else if (summary.change == "deleted") byteArrayOf()
                        else command(ChangesetCommandRequest("content", probe.repository.worktree, path = summary.path, revision = probe.comparison?.tip))
                    }
                    old.await() to new.await()
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: ChangesetReadFailure) { null }
        }
        val evidence = pageTask.await()
        currentCoroutineContext().ensureActive()
        // The controller dispatches the complete read/parse/append to its worker.
        val context = currentCoroutineContext()
        val page = changesetWindowPage(evidence, previous, summary) { context.ensureActive() }
        if (page.failure == "changed") {
            // Publish only through the changed/reload gate, without stale rows or a resume token.
            return@coroutineScope Read(request, evidence,
                ChangesetLoadedFile(page.file, ChangesetLineStream(emptyList(), false, false), emptyList()),
                pageFailure = page.failure)
        }
        var loaded = (retaining ?: changesetAppendPage(previous, page) { context.ensureActive() })
            .copy(contentsAttempted = wantContents || retainedContents?.contentsAttempted == true)
        currentCoroutineContext().ensureActive()
        val contents = contentsTask.await()
        val old = contents?.first ?: retainedContents?.old; val new = contents?.second ?: retainedContents?.new
        if (old != null && new != null) loaded = loaded.copy(old = old, new = new)
        if (old != null && new != null && loaded.file.complete && !loaded.file.binary) {
            val stream = changesetCompleteFullStream(runCatching { SharedChangesetReview.fullFile(loaded.file, old, new) }.getOrNull())
            loaded = loaded.copy(full = stream, old = old, new = new, fullPairs = stream?.let {
                SharedChangesetReview.pairedRows(ChangesetHunk("full", ChangesetBytes(""), 0, 0, 0, 0, it.rows.mapNotNull { r -> r.line }))
            }.orEmpty())
        }
        currentCoroutineContext().ensureActive()
        loaded = changesetLimitFile(loaded, previous)
        Read(request, evidence, loaded, contentsFailed = wantContents && contents == null, retainingProbe = probe.takeIf { retaining != null })
    }
    suspend fun load(probe: ChangesetProbe, summary: ChangesetFileSummary, full: Boolean): ChangesetLoadedFile =
        read(probe, summary, full, checked = false).loaded

    /** Every path (including poll/prefetch) enters the same publication gate. */
    suspend fun validatedRead(probe: ChangesetProbe, summary: ChangesetFileSummary, full: Boolean,
        previous: ChangesetLoadedFile? = null, maximumBytes: Int = SharedChangesetReview.MAXIMUM_BYTES, checkedRead: Read? = null, retaining: ChangesetLoadedFile? = null): Read {
        val checked = checkedRead ?: read(probe, summary, full, previous = previous, maximumBytes = maximumBytes, retaining = retaining)
        return when (changesetCheckedValidation(checked, probe, stableInterpretation = true)) {
            ChangesetCheckedValidation.Accepted -> checked
            ChangesetCheckedValidation.Changed -> throw ChangesetReadFailure("changed checked read")
            ChangesetCheckedValidation.Unverifiable -> {
                val before = this.probe(probe.repository.worktree, probe.comparison?.ref, probe.comparison?.swapped ?: false)
                if (!SharedChangesetReview.accepts(probe.fingerprint, before.fingerprint) || changesetInterpretationChanged(probe, before))
                    throw ChangesetReadFailure("changed fallback snapshot")
                val fallback = read(before, summary, full, checked = false, previous = previous, maximumBytes = maximumBytes, retaining = retaining)
                val after = this.probe(probe.repository.worktree, probe.comparison?.ref, probe.comparison?.swapped ?: false)
                if (!SharedChangesetReview.accepts(before.fingerprint, after.fingerprint) || changesetInterpretationChanged(before, after))
                    throw ChangesetReadFailure("changed fallback read")
                fallback.copy(fallbackFingerprint = after.fingerprint).also {
                    if (changesetCheckedValidation(it, after, stableInterpretation = true) != ChangesetCheckedValidation.Accepted)
                        throw ChangesetReadFailure("invalid fallback contents")
                }
            }
        }
    }

    /** Two background workers share a 512 KiB patch budget and leave a command slot for opens. */
    suspend fun prefetch(probe: ChangesetProbe, summaries: List<ChangesetFileSummary>): Map<ChangesetBytes, ChangesetLoadedFile> =
        withContext(ChangesetPrefetch) {
            summaries.withIndex().groupBy { it.index % 2 }.values.map { lane -> async {
                var budget = 256 * 1024
                val result = mutableMapOf<ChangesetBytes, ChangesetLoadedFile>()
                for ((_, summary) in lane) {
                    if (budget <= 0) break
                    val maximum = minOf(budget, SharedChangesetReview.MAXIMUM_BYTES)
                    val read = try { validatedRead(probe, summary, false, maximumBytes = maximum) }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) {
                        // Parsing/validation failures belong to this candidate. Charge
                        // its entire window so malformed files cannot evade the budget.
                        budget -= maximum
                        continue
                    }
                    budget -= read.evidence.patch.size
                    result[summary.path] = read.loaded
                }
                result
            } }.awaitAll().fold(emptyMap()) { all, lane -> all + lane }
        }

    suspend fun write(document: ChangesetDocument): String {
        val plan = SharedChangesetReview.write(document, java.time.Instant.now().toEpochMilli().toString(), java.util.UUID.randomUUID().toString())
        val result: ChangesetExecResult = permits.withPermit { exec.write(plan.shell, 8192) } ?: throw ChangesetReadFailure()
        if (result.exitStatus != 0 || result.capped) throw ChangesetReadFailure(result.stderr.decodeToString())
        require(result.stdout.isNotEmpty() && result.stdout.last() == 0.toByte() && result.stdout.dropLast(1).none { it == 0.toByte() })
        val path = result.stdout.copyOf(result.stdout.size - 1).decodeToString(throwOnInvalidSequence = true)
        require(path.startsWith('/'))
        return SharedChangesetReview.pointer(path)
    }
}

/** A capped for-each-ref stream can end inside any of its three fields. */
internal fun changesetBranchPrefix(bytes: ByteArray): ByteArray {
    var fields = 0
    var end = 0
    for (index in bytes.indices) {
        if (bytes[index] == 0.toByte() && ++fields % 3 == 0) end = index + 1
    }
    return bytes.copyOf(end)
}

internal fun compareChangesetBytes(a: ByteArray, b: ByteArray): Int {
    for (i in 0 until minOf(a.size, b.size)) { val c = (a[i].toInt() and 255).compareTo(b[i].toInt() and 255); if (c != 0) return c }
    return a.size.compareTo(b.size)
}
internal fun belowChangesetPath(path: ChangesetBytes, root: ChangesetBytes): Boolean {
    val p = path.bytes; val r = root.bytes
    if (r.size == 1 && r[0] == '/'.code.toByte()) return p.firstOrNull() == '/'.code.toByte()
    return p.contentEquals(r) || p.size > r.size && p.copyOfRange(0, r.size).contentEquals(r) && p[r.size] == '/'.code.toByte()
}
internal fun nestedChangesetRoots(root: ChangesetBytes, trees: List<ChangesetWorktree>): List<ChangesetBytes> = trees.mapNotNull {
    if (it.path != root && belowChangesetPath(it.path, root)) ChangesetBytes(it.path.bytes.copyOfRange(root.bytes.size + if (root.bytes.lastOrNull() == '/'.code.toByte()) 0 else 1, it.path.bytes.size)) else null
}

/** Full-file mode needs every row; capped prefixes can omit later changed hunks. */
internal fun changesetCompleteFullStream(stream: ChangesetLineStream?): ChangesetLineStream? =
    stream?.takeIf { it.complete && !it.capped }

/** Consume all complete ABI segments in one checked byte window, then append once.
 * JNI caps each reply at 512 lines; that is not an SSH page boundary. */
internal fun changesetWindowPage(evidence: ChangesetCheckedDiff, previous: ChangesetLoadedFile?,
    summary: ChangesetFileSummary? = null, check: () -> Unit = {}): ChangesetDiffPage {
    if (previous == null && evidence.offset == 0L && evidence.patch.isEmpty() && !evidence.patchCapped && summary != null) {
        val file = ChangesetFile(summary.id, oldPath = summary.originalPath, newPath = summary.path, complete = true)
        return ChangesetDiffPage(file, null, 0, false, false)
    }
    val end = evidence.offset + evidence.patch.size
    var offset = evidence.offset
    var metadata = previous?.file?.copy(hunks = emptyList())
    var hunkIndex = previous?.nextHunkIndex ?: 0
    var continuation = previous?.continuation
    var prefixChecksum = evidence.prefixChecksum
    val hunks = mutableListOf<ChangesetHunk>()
    val lines = mutableListOf<MutableList<ChangesetLine>>()
    var first: ChangesetDiffPage? = null
    var last: ChangesetDiffPage
    var incomplete = false
    var rows = previous?.changes?.rows?.size ?: 0
    do {
        check()
        val start = (offset - evidence.offset).toInt()
        // A segment has at most 512 rows, each with at most one marker.
        // Include the next record and leave unusually long headers to Core.
        var sliceEnd = start
        var records = 0
        while (sliceEnd < evidence.patch.size && records < 1040) {
            if (evidence.patch[sliceEnd++] == 10.toByte()) records++
        }
        fun parse(until: Int) = SharedChangesetReview.diffPage(evidence.patch.copyOfRange(start, until),
            capped = evidence.patchCapped || until < evidence.patch.size, offset = offset, metadata = metadata,
            firstHunkIndex = hunkIndex, nextHunkOffset = evidence.nextHunkOffset, lookaheadComplete = true,
            continuation = continuation, prefixChecksum = prefixChecksum)
        val segment = parse(sliceEnd)
        val page = if (sliceEnd < evidence.patch.size && (segment.requiresLargerWindow || segment.failure == "malformedOutput"))
            parse(evidence.patch.size) else segment
        // Discard the entire fetched window on failure, including any earlier local segments.
        if (page.failure == "changed") return page
        require(page.failure == null) { page.failure ?: "malformedOutput" }
        if (first == null) first = page
        incomplete = incomplete || page.incompleteHunk
        page.file.hunks.forEachIndexed { index, hunk ->
            check()
            if (index == 0 && page.continuesHunk && hunks.isNotEmpty()) {
                require(hunks.last().id == hunk.id)
                lines.last().addAll(hunk.lines)
            } else {
                hunks.add(hunk); lines.add(hunk.lines.toMutableList())
                rows += 2 // Conservatively include the header and gap affordance.
            }
            rows += hunk.lines.size
        }
        last = page
        val next = page.nextOffset
        // A capped tail can contain only a partial line or the one-line
        // no-newline lookahead. Re-fetch that tail with the next SSH window.
        if (next == null || next <= offset || next >= end || page.requiresLargerWindow || rows >= CHANGESET_MAXIMUM_ROWS) break
        offset = next; metadata = page.metadata; hunkIndex = page.nextHunkIndex; continuation = page.continuation
        prefixChecksum = page.file.nextPrefixChecksum ?: page.continuation?.prefixChecksum
    } while (true)
    check()
    return last.copy(file = last.file.copy(hunks = hunks.mapIndexed { index, hunk -> hunk.copy(lines = lines[index]) }),
        continuesHunk = requireNotNull(first).continuesHunk, incompleteHunk = incomplete,
        requiresLargerWindow = last.requiresLargerWindow && last.nextOffset == evidence.offset)
}

/** Last open change run in the final hunk; counts include rows on earlier pages. */
internal data class ChangesetPairingTail(val start: Int, val oldCount: Int, val newCount: Int)
internal data class ChangesetPairAppend(val pairs: List<ChangesetPairedRow>, val tail: ChangesetPairingTail?, val changedFrom: Int, val changedThrough: Int)

/** Pair on the JVM: the core presentation helper intentionally caps a small ABI payload.
 * A continued addition fills an earlier deletion slot; all other rows append. */
internal fun changesetAppendPairs(previous: ChangesetLoadedFile?, hunks: List<ChangesetHunk>, continues: Boolean,
    check: () -> Unit = {}): ChangesetPairAppend {
    val pairs = ArrayList(previous?.pairs.orEmpty())
    var tail = previous?.pairingTail.takeIf { continues }
    var changedFrom = pairs.size
    var changedThrough = 0
    hunks.forEachIndexed { index, hunk ->
        if (index > 0 || !continues) tail = null
        for (line in hunk.lines) {
            check()
            if (line.kind == "context") {
                pairs.add(ChangesetPairedRow(line, line)); tail = null
            } else {
                val run = tail ?: ChangesetPairingTail(pairs.size, 0, 0)
                val old = line.kind == "deletion"
                val slot = run.start + if (old) run.oldCount else run.newCount
                if (slot < pairs.size) {
                    if (slot < previous?.pairs.orEmpty().size) changedThrough = maxOf(changedThrough, slot + 1)
                    val pair = pairs[slot]
                    pairs[slot] = if (old) pair.copy(old = line) else pair.copy(new = line)
                } else pairs.add(ChangesetPairedRow(line.takeIf { old }, line.takeUnless { old }))
                changedFrom = minOf(changedFrom, slot)
                tail = run.copy(oldCount = run.oldCount + if (old) 1 else 0, newCount = run.newCount + if (old) 0 else 1)
            }
        }
    }
    return ChangesetPairAppend(pairs, tail, changedFrom, changedThrough)
}
internal fun changesetPagePairs(hunks: List<ChangesetHunk>): List<ChangesetPairedRow> =
    changesetAppendPairs(null, hunks, false).pairs

/** Same change-run rule as the core presentation index, without returning a
 * whole assembled window through the bounded JNI JSON input. */
internal fun changesetPageTargets(file: ChangesetFile, check: () -> Unit = {}): List<ChangesetTarget> = buildList {
    for (hunk in file.hunks) {
        var inChange = false
        for (line in hunk.lines) {
            check()
            if (line.kind == "context") inChange = false
            else {
                if (!inChange) add(ChangesetTarget(file.id, hunk.id, line.id, 0, size))
                inChange = true
            }
        }
    }
    if (isEmpty()) add(ChangesetTarget(file.id, null, null, 0, 0))
}

internal const val CHANGESET_MAXIMUM_ROWS = 200_000
internal fun changesetAppendPage(previous: ChangesetLoadedFile?, page: ChangesetDiffPage, check: () -> Unit = {}): ChangesetLoadedFile {
    check()
    require(page.failure == null) { page.failure ?: "malformedOutput" }
    val continues = page.continuesHunk
    if (continues) require(previous?.file?.hunks?.lastOrNull()?.id == page.file.hunks.firstOrNull()?.id)
    // Count unified gap affordances too. A resumed segment has no new header/gap.
    var room = CHANGESET_MAXIMUM_ROWS - (previous?.changes?.rows?.size ?: 0) - maxOf(0, (previous?.file?.hunks?.size ?: 0) - 1)
    var rowCap = false
    val hunks = buildList {
        page.file.hunks.forEachIndexed { index, hunk ->
            check()
            if (rowCap) return@forEachIndexed
            val overhead = if (continues && index == 0) 0 else 1 + if (isNotEmpty() || previous?.file?.hunks?.isNotEmpty() == true) 1 else 0
            if (room <= overhead) { rowCap = true; return@forEachIndexed }
            val lines = hunk.lines.take(room - overhead)
            add(hunk.copy(lines = lines)); room -= lines.size + overhead
            if (lines.size != hunk.lines.size) rowCap = true
        }
    }
    val limited = previous?.limited == true || page.incompleteHunk || page.requiresLargerWindow || rowCap || room <= 0 && page.nextOffset != null
    val next = page.nextOffset.takeUnless { rowCap || page.requiresLargerWindow || room <= 0 }
    val merged = if (continues && hunks.isNotEmpty()) previous!!.file.hunks.dropLast(1) +
        previous.file.hunks.last().let { it.copy(lines = it.lines + hunks.first().lines) } + hunks.drop(1)
        else previous?.file?.hunks.orEmpty() + hunks
    val file = page.file.copy(hunks = merged, complete = next == null && !limited && page.file.complete)
    val rows = hunks.flatMapIndexed { index, h ->
        (if (continues && index == 0) emptyList() else listOf(ChangesetStreamRow(h.id, h.header))) +
            h.lines.map { ChangesetStreamRow(h.id, line = it) }
    }
    val previousLine = previous?.file?.hunks?.lastOrNull()?.lines?.lastOrNull()
    val firstLine = hunks.firstOrNull()?.lines?.firstOrNull()
    val sameChange = continues && previousLine != null && firstLine != null && previousLine.kind != "context" && firstLine.kind != "context"
    val targets = changesetPageTargets(page.file.copy(hunks = hunks), check)
        .filter { it.hunkID != null || previous == null && page.nextOffset == null }
        .filterNot { sameChange && it.lineID == firstLine?.id }
        .mapIndexed { index, it -> it.copy(changeIndex = index + previous?.targets.orEmpty().size) }
    val pairing = changesetAppendPairs(previous, hunks, continues, check)
    val loaded = ChangesetLoadedFile(file, ChangesetLineStream(previous?.changes?.rows.orEmpty() + rows, file.complete, limited),
        pairing.pairs, nextOffset = next, nextHunkIndex = page.nextHunkIndex, continuation = page.continuation.takeIf { next != null },
        pairingTail = pairing.tail, limited = limited, targets = previous?.targets.orEmpty() + targets,
        pageCount = (previous?.pageCount ?: 0) + 1, pageOrigin = previous?.pageOrigin ?: Any(),
        old = previous?.old, new = previous?.new, contentsAttempted = previous?.contentsAttempted == true)
    check()
    val retained = changesetLimitFile(loaded, previous)
    if (retained.file !== loaded.file) return retained
    val cache = changesetAppendRowCache(previous, retained, rows, pairing.changedFrom, pairing.changedThrough, check)
    return changesetLimitFile(retained.copy(rowCache = cache), previous)
}

/** Single publication gate, used again against the latest accepted poll after an overlapping read. */
internal enum class ChangesetCheckedValidation { Accepted, Changed, Unverifiable }
internal fun changesetCheckedValidation(read: ChangesetReader.Read, probe: ChangesetProbe, stableInterpretation: Boolean = false): ChangesetCheckedValidation {
    if (read.pageFailure == "changed") return ChangesetCheckedValidation.Changed
    val path = read.request.path ?: return ChangesetCheckedValidation.Unverifiable
    val summary = probe.list.files.firstOrNull { it.path == path } ?: return ChangesetCheckedValidation.Changed
    read.retainingProbe?.let { retained ->
        if (retained.fingerprint.scope != probe.fingerprint.scope ||
            retained.fingerprint.files.firstOrNull { it.path == path } != probe.fingerprint.files.firstOrNull { it.path == path } ||
            changesetInterpretationChanged(retained, probe)) return ChangesetCheckedValidation.Changed
    }
    if (read.loaded.file.path != path || summary.originalPath != read.request.originalPath || read.request.directory != probe.repository.worktree ||
        read.request.base != probe.comparison?.base || read.request.revision != probe.comparison?.tip) return ChangesetCheckedValidation.Changed
    read.fallbackFingerprint?.let {
        return if (it == probe.fingerprint && changesetContentsMatch(read, probe)) ChangesetCheckedValidation.Accepted
            else ChangesetCheckedValidation.Changed
    }
    val expected = probe.hashes[path] ?: if (probe.comparison != null) byteArrayOf() else return ChangesetCheckedValidation.Unverifiable
    val original = summary.originalPath?.let { probe.hashes[it] }
    // The core judges only this path's (and its rename source's) entries: send just those,
    // not a 10,000-entry list, keeping completeness.
    val paths = listOfNotNull(read.request.path, read.request.originalPath)
    val scoped = probe.status.copy(entries = probe.status.entries.filter { it.path in paths || it.originalPath?.let { source -> source in paths } == true })
    return when (SharedChangesetReview.validateCheckedDiff(read.evidence, read.request, probe.repository.head, scoped,
        expected, original, stableInterpretation = stableInterpretation)) {
        "accepted" -> if (changesetContentsMatch(read, probe)) ChangesetCheckedValidation.Accepted else ChangesetCheckedValidation.Changed
        "changed" -> ChangesetCheckedValidation.Changed
        else -> ChangesetCheckedValidation.Unverifiable
    }
}
internal fun changesetContentsMatch(read: ChangesetReader.Read, probe: ChangesetProbe): Boolean {
    val path = read.request.path ?: return false
    val summary = probe.list.files.firstOrNull { it.path == path } ?: return false
    val expected = probe.hashes[path] ?: if (probe.comparison != null) byteArrayOf() else return false
    // Contents travel on sibling exec channels. Verify the exact new-side bytes too;
    // before/after evidence for the patch cannot validate a different channel's bytes.
    if (probe.comparison == null && summary.change != "deleted") read.loaded.new?.let { bytes ->
        val fields = expected.decodeToString().split('\n')
        val hash = if (fields.firstOrNull() == "TESSERA_FP_V2") {
            if (fields.size != 4 || fields[3].isNotEmpty() || fields[1].length !in 10..16 || fields[1][0] !in "-l") return false
            fields[2]
        } else expected.decodeToString().trim()
        if (hash.length !in listOf(40, 64) || hash.any { it !in "0123456789abcdef" }) return false
        val digest = java.security.MessageDigest.getInstance(if (hash.length == 40) "SHA-1" else "SHA-256")
        digest.update("blob ${bytes.size}\u0000".encodeToByteArray())
        val actual = digest.digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
        if (actual != hash) return false
    }
    return true
}
