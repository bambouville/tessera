package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.design.ChangesetReviewDelivery

import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.time.Instant
import java.util.UUID

internal data class ChangesetSubmission(val document: ChangesetDocument, val fingerprint: ChangesetFingerprint, val commentIds: Set<String>, val pointer: String? = null, val overallDraft: String = "", val recipientId: String? = null, val id: Long = 0) {
    fun withOverall(text: String) = copy(document = document.copy(overallComment = document.overallComment.removeSuffix(overallDraft) + text), overallDraft = text, pointer = null)
}

private const val STAMP_LIFETIME_MILLIS = 180_000L

internal fun changesetPollDelay(nextMillis: Long, readMillis: Long, listPages: Int): Long =
    maxOf(1_500L, nextMillis, minOf(if (listPages > 1) 120_000L else 30_000L, readMillis * 3))

/** One controller and mutex per host/canonical worktree, owned by ArtifactsStore. */
internal class ChangesetReviewController(
    val host: String,
    val root: ChangesetBytes,
    private val reader: ChangesetReader,
    private val scope: CoroutineScope,
    initial: ChangesetReviewState = ChangesetReviewState(),
    private val save: (ChangesetReviewState) -> Unit = {},
    private val send: suspend (String, String) -> ChangesetReviewDelivery = { _, _ -> ChangesetReviewDelivery.NotDelivered },
    private val worker: CoroutineDispatcher = Dispatchers.IO,
    /** Agent Center's own words for a refused send, when the app can supply them. */
    private val refusalDetail: (String) -> String? = { null },
    // Accepted .gitattributes changes invalidate every retained interpretation.
    private val stableInterpretation: Boolean = true,
) {
    private val mutable = MutableStateFlow(if (initial.targets.isEmpty() || initial.lastTargetByFile.isNotEmpty()) initial
        else initial.copy(lastTargetByFile = initial.targets.associateBy { it.fileIndex }))
    val state = mutable.asStateFlow()
    private val lock = Mutex()
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private var job: Job? = null
    private val polling = mutableSetOf<Job>()
    private var generation = 0L
    private var retired = false
    private var closing = false
    private var closeTask: Deferred<ChangesetReviewState>? = null
    private val mutations = mutableSetOf<Job>()
    /** Stop reads immediately, but let admitted comments/delivery settle before flushing. */
    fun close(): Deferred<ChangesetReviewState> {
        closeTask?.let { return it }
        closing = true
        val reads = polling.toList() + auxiliary.toList()
        visible(false)
        val pending = mutations.toList()
        return scope.async(start = CoroutineStart.LAZY) {
            (reads + pending).joinAll()
            retired = true
            state.value
        }.also { closeTask = it; it.start() }
    }
    private fun mutate(block: suspend CoroutineScope.() -> Unit) {
        if (closing || retired) return
        val task = scope.launch(start = CoroutineStart.LAZY, block = block)
        mutations += task
        task.invokeOnCompletion { mutations.remove(task) }
        task.start()
    }
    private var active = false
    private val auxiliary = mutableSetOf<Job>()
    private fun readAction(block: suspend () -> Unit): Job? {
        if (!active || closing) return null
        val token = generation
        val task = scope.launch(start = CoroutineStart.LAZY) { if (active && generation == token) block() }
        auxiliary += task
        task.invokeOnCompletion { auxiliary.remove(task) }
        task.start()
        return task
    }
    private var prefetchPending = emptySet<ChangesetBytes>()
    private val staleSnapshots = mutableSetOf<ChangesetFingerprint>()
    private var staleEpoch = 0L
    private fun invalidate(fingerprint: ChangesetFingerprint) { idleStamp = null; staleEpoch++; staleSnapshots += fingerprint }
    private val opening = mutableSetOf<ChangesetBytes>()
    private data class PendingMore(val generation: Long, val recovered: Boolean = false)
    private val pendingMore = mutableMapOf<ChangesetBytes, PendingMore>()
    private val readCompletion = mutableMapOf<ChangesetBytes, CompletableDeferred<Unit>>()
    private fun resumePendingMore(path: ChangesetBytes) {
        val pending = pendingMore[path] ?: return
        val token = pending.generation
        val current = state.value
        if (!active || token != generation || current.file != path || current.error) {
            pendingMore.remove(path)
            return
        }
        // Page one may still be opening, or the accepted probe may still need
        // recovery. Keep the intent until that owner/refresh has settled.
        if (path in opening) return
        if (current.current?.nextOffset == null || current.current?.stopped != null) {
            pendingMore.remove(path)
            return
        }
        val probe = current.probe ?: return
        if (probe.fingerprint in staleSnapshots || probe.comparison?.ref != current.compareRef || (probe.comparison?.swapped ?: false) != current.compareSwapped) return
        pendingMore.remove(path)
        readAction {
            // Selection or availability may change before this action starts.
            val latest = state.value
            if (token == generation && latest.file == path && !latest.error && latest.current?.nextOffset != null && latest.current?.stopped == null)
                loadSelected(more = true, recoveredMore = pending.recovered)
        }
    }
    private val navigation = Mutex()
    private var refresh = ChangesetRefreshState(fingerprint = initial.probe?.fingerprint)
    private var idleStamp: String? = null
    private var retryStampAfter = 0L
    private var reconciledProbe = initial.probe
    private var agentGeneration = 0L
    private fun update(block: (ChangesetReviewState) -> ChangesetReviewState) {
        if (retired) return
        val proposed = block(mutable.value)
        val retained = if (proposed.loaded === mutable.value.loaded) proposed.loaded else changesetRetainFiles(proposed.loaded, proposed.file)
        val next = if (retained == proposed.loaded) proposed else proposed.copy(loaded = retained)
        if (next == mutable.value) return
        if (next.file != mutable.value.file) pendingMore.clear()
        mutable.value = next; save(next)
    }
    fun visible(value: Boolean) {
        if (!value) pendingMore.clear()
        if (retired || value && closing || active == value) return
        // A first-frame near-end effect can run before visibility activates
        // reads. Carry that coalesced intent into the new visible generation.
        val requestedMore = pendingMore.keys.toList().takeIf { value }.orEmpty()
        active = value; generation++
        pendingMore.clear()
        job?.cancel(); job = null
        auxiliary.toList().forEach { it.cancel() }
        if (value) {
            requestedMore.forEach { pendingMore[it] = PendingMore(generation) }
            // Derived rows are rebuilt on resume, including full/expanded layouts.
            update { it.copy(loaded = it.loaded.mapValues { (_, file) -> file.withoutRowCache() }) }
            refresh = refresh.copy(wasVisible = false)
            val poll = scope.launch(start = CoroutineStart.LAZY) {
                var idle = false
                while (isActive && active) {
                    val start = System.nanoTime()
                    val next = refreshNow(idle = idle)
                    val delayMillis = if (state.value.canPrepareReview)
                        changesetPollDelay(next, (System.nanoTime() - start) / 1_000_000, reconciledProbe?.listPages ?: 1)
                    else next
                    idle = withTimeoutOrNull(delayMillis) { wake.receive() } == null
                }
            }
            job = poll
            polling += poll
            poll.invokeOnCompletion { polling.remove(poll) }
            poll.start()
        }
    }
    private fun wakeRefresh() { wake.trySend(Unit) }
    fun retry() {
        val selected = state.value.file
        update { it.copy(fullUnavailable = it.fullUnavailable - setOfNotNull(selected), loaded = it.loaded.mapValues { (path, file) ->
            if (path == selected && file.fullUnavailable && file.stopped == null) file.copy(contentsAttempted = false) else file
        }) }
        if (selected != null && state.value.current?.contentsAttempted == false && (state.value.full || state.value.expandedGaps.isNotEmpty()))
            readAction { loadSelected(force = true) }
        wakeRefresh()
    }
    fun turnEnded() { if (active && state.value.agentCenter) wakeRefresh() }
    private fun canSkipIdleRead(): Boolean = state.value.run {
        canPrepareReview && compareRef == null && prefetchPending.isEmpty() && pendingMore.isEmpty() &&
            (branchesLoaded || probe?.list?.run { clean && canCompare } != true)
    }
    private suspend fun refreshNow(forceSelected: Boolean = false, idle: Boolean = false): Long = lock.withLock {
        val token = generation
        val invalidationToken = staleEpoch
        // The exact reader also observes inputs outside the metadata stamp.
        val now = System.currentTimeMillis()
        val previousStamp = idleStamp.takeIf { now - refresh.nextPollMillis in -1_500L..STAMP_LIFETIME_MILLIS }
        idleStamp = null
        if (!idle) retryStampAfter = 0
        val checkStamp = idle && now >= retryStampAfter && canSkipIdleRead()
        val stamp = if (checkStamp) withContext(worker) { reader.pollStamp(root) } else null
        if (checkStamp && stamp == null && token == generation) retryStampAfter = now + STAMP_LIFETIME_MILLIS
        if (stamp != null && stamp == previousStamp && token == generation && invalidationToken == staleEpoch && canSkipIdleRead()) {
            idleStamp = stamp
            return@withLock 1500L
        }
        val published = state.value
        val recoveringReview = published.reconcilingReview
        val previous = if (recoveringReview) published.copy(probe = reconciledProbe, loaded = emptyMap(), fullUnavailable = emptySet()) else published
        try {
            // A first read of a large list paints from its first status page (provisional:
            // no counts or signatures); the accepted probe below replaces it.
            // Publish from this poll's own dispatcher, not the reader's worker.
            val home: kotlin.coroutines.CoroutineContext = currentCoroutineContext()[kotlin.coroutines.ContinuationInterceptor] ?: kotlin.coroutines.EmptyCoroutineContext
            val preview = if (previous.probe != null) null else {
                val publish: suspend (ChangesetProbe) -> Unit = { provisional ->
                    withContext(home) {
                        if (token == generation && active) update {
                            if (it.probe != null && it.probe.fingerprint.complete) it else it.copy(probe = provisional, page = ChangesetPage.Ready)
                        }
                    }
                }
                publish
            }
            val before = withContext(worker) { reader.probe(root, previous.compareRef, previous.compareSwapped, preview) }
            if (token != generation || !active) return@withLock 1500L
            // Quotes the reader selected or saved while the probe ran need the
            // new snapshot as much as those it started with.
            val anchors = state.value
            if (before.fingerprint != reconciledProbe?.fingerprint) update { it.copy(reconcilingReview = true) }
            val interpretationChanged = changesetInterpretationChanged(previous.probe, before)
            // An interrupted revision can hold payloads newer than the draft
            // baseline. Discard them before recovering or accepting a new probe.
            if (recoveringReview) update { it.copy(probe = before, loaded = emptyMap(), targets = emptyList(),
                lastTargetByFile = emptyMap(), fullUnavailable = emptySet()) }
            if (interpretationChanged) {
                previous.probe?.fingerprint?.let(::invalidate)
                prefetchPending = emptySet()
                update { it.copy(probe = before, loaded = emptyMap(), targets = emptyList(), lastTargetByFile = emptyMap(), fullUnavailable = emptySet()) }
            }
            // The list is metadata; checked file loads publish independently of prefetch.
            if (previous.probe == null) update { it.copy(probe = before, page = ChangesetPage.Ready) }
            val snapshotStale = before.fingerprint in staleSnapshots
            var remainingPrefetch = emptySet<ChangesetBytes>()
            val pendingPrefetch = prefetchPending
            // Start a selected refresh before any background work and publish it immediately.
            val previousSignatures = HashMap<ChangesetBytes, String>()
            previous.probe?.fingerprint?.files?.forEach { previousSignatures.putIfAbsent(it.path, it.signature) }
            val changedPaths = before.fingerprint.files.filter { f -> interpretationChanged ||
                previousSignatures[f.path] != f.signature }.map { it.path }.toSet()
            val listedPaths = before.list.files.mapTo(HashSet(before.list.files.size * 2)) { it.path }
            val selected = state.value.file
            if (previous.probe?.fingerprint != before.fingerprint) update { current ->
                current.copy(probe = before, page = ChangesetPage.Ready,
                    loaded = if (interpretationChanged) emptyMap() else current.loaded.filterKeys { path -> path !in changedPaths && path in listedPaths },
                    fullUnavailable = current.fullUnavailable - changedPaths)
            }
            suspend fun refreshRead(summary: ChangesetFileSummary, contents: Boolean): ChangesetReader.Read {
                val settled = changesetContentsSettled(previous, before, summary.path)
                val read = reader.validatedRead(before, summary, contents && !settled)
                return if (settled) read.copy(loaded = read.loaded.copy(contentsAttempted = true)) else read
            }
            var refreshedSelected = false
            if (selected != null && selected !in opening && (selected in changedPaths || forceSelected || snapshotStale)) {
                val summary = before.list.files.firstOrNull { it.path == selected }
                if (summary != null && !(changesetCollapsed(summary) && selected !in previous.expanded)) {
                    val full = previous.full || previous.expandedGaps.isNotEmpty()
                    val completed = CompletableDeferred<Unit>()
                    opening += selected; readCompletion[selected] = completed
                    update { it.copy(busy = it.file in opening) }
                    try {
                        val read = withContext(worker) {
                            val first = refreshRead(summary, full)
                            // A rename-only patch has no quote rows. The selected fast path
                            // must perform the same contents upgrade as the background path.
                            if (!full && (changesetNeedsContents(previous, summary, first.loaded.file) || changesetNeedsContents(anchors, summary, first.loaded.file)))
                                refreshRead(summary, true) else first
                        }
                        if (token != generation || !active) return@withLock 1500L
                        if (withContext(worker) { changesetCheckedValidation(read, before, stableInterpretation = true) } != ChangesetCheckedValidation.Accepted)
                            throw ChangesetReadFailure()
                        if (token != generation || !active) return@withLock 1500L
                        update { it.copy(probe = before, loaded = it.loaded + (selected to read.loaded),
                            fullUnavailable = if (read.loaded.fullUnavailable) it.fullUnavailable + selected else it.fullUnavailable - selected,
                            page = ChangesetPage.Ready, error = false) }
                        refreshedSelected = true
                    } finally {
                        opening.remove(selected); readCompletion.remove(selected); completed.complete(Unit)
                        update { it.copy(busy = it.file in opening) }
                        if (!full && state.value.file == selected && (state.value.full || state.value.expandedGaps.isNotEmpty()))
                            readAction { loadSelected(force = true) }
                    }
                }
            }
            val result = withContext(worker) {
                val decision = SharedChangesetReview.refresh(refresh, System.currentTimeMillis(), true, before.fingerprint)
                val loaded = (if (interpretationChanged) emptyMap() else previous.loaded).toMutableMap()
                var didLoad = false
                decision.removedPaths.forEach { loaded.remove(it) }
                val changed = decision.fetchPaths.toSet() + if (interpretationChanged) before.list.files.map { it.path } else emptyList()
                changed.forEach { loaded.remove(it) }
                state.value.loaded[selected]?.takeIf { state.value.probe?.fingerprint == before.fingerprint }?.let { loaded[selected!!] = it }
                val candidates = before.list.files.filter { changesetPrefetchable(it) &&
                    (it.path in changed || it.path in pendingPrefetch) && it.path != state.value.file }
                val prefetched = reader.prefetch(before, candidates)
                remainingPrefetch = candidates.map { it.path }.toSet() - prefetched.keys
                loaded.putAll(prefetched)
                didLoad = prefetched.isNotEmpty()
                val paths = changed + listOfNotNull(previous.file.takeIf { forceSelected || snapshotStale })
                val summaries = HashMap<ChangesetBytes, ChangesetFileSummary>(before.list.files.size * 2)
                before.list.files.forEach { summaries.putIfAbsent(it.path, it) }
                val anchorPaths = buildSet {
                    for (source in listOf(previous, anchors)) {
                        source.drafts.forEach { add(it.comment.anchor.path) }
                        source.viewport?.let { add(it.path) }
                        source.selection?.let { add(it.path) }
                        addAll(source.parked.keys)
                    }
                }
                for (path in paths) {
                    val summary = summaries[path] ?: continue
                    val needsAnchor = path in anchorPaths || summary.originalPath in anchorPaths
                    // A deferred prefetch can wait, except when a saved quote needs it.
                    if (path in remainingPrefetch && !needsAnchor) continue
                    if (changesetCollapsed(summary) && path !in previous.expanded && !needsAnchor) continue
                    // Reanchoring needs the new snapshot even if an older page is in flight.
                    if (path == selected && (refreshedSelected || path in opening && !forceSelected && !needsAnchor)) continue
                    if (needsAnchor || path == previous.file || path in previous.loaded && path !in prefetched) {
                        val full = path == previous.file && (previous.full || previous.expandedGaps.isNotEmpty())
                        var fresh = prefetched[path]?.takeUnless { full } ?: refreshRead(summary, full).loaded
                        // Decide from the NEW patch. A surviving quote may have moved
                        // into unchanged text since the preceding snapshot/HEAD.
                        if (!full && (changesetNeedsContents(previous, summary, fresh.file) || changesetNeedsContents(anchors, summary, fresh.file))) fresh = refreshRead(summary, true).loaded
                        loaded[path] = fresh
                        didLoad = true
                    }
                }
                // Keep the accepted snapshot and avoid a second probe on idle polls.
                if (!didLoad && before.fingerprint == refresh.fingerprint) return@withContext Triple(before, decision, null)
                Triple(before, decision, loaded.toMap())
            }
            if (token != generation || !active) return@withLock 1500L
            prefetchPending = remainingPrefetch
            val (probe, decision, refreshedLoaded) = result
            val loadedResult = refreshedLoaded
            if (loadedResult == null) {
                refresh = decision.state
                reconciledProbe = probe
                // The selected fast path already published a checked replacement.
                // An idle background pass must settle that recovery too.
                if (refreshedSelected && invalidationToken == staleEpoch) staleSnapshots.clear()
                // Recover availability after a transient failure without replacing the snapshot.
                update { it.copy(page = ChangesetPage.Ready, error = false, reconcilingReview = false,
                    file = it.file?.let { path -> probe.list.files.firstOrNull { f -> f.originalPath == path || f.path == path }?.path }) }
                // A restored selection may still need its first content load.
                if (previous.probe?.worktrees != probe.worktrees) {
                    update { it.copy(probe = probe) }
                    agentInputs?.let { (enabled, agents) -> agentCenter(enabled, agents) }
                }
                // Only the clean state's compare button names branches up
                // front; the menu loads them when opened.
                if (recoveringReview) rebuildTargets()
                if (probe.list.canCompare && probe.list.clean && !state.value.branchesLoaded) loadBranches()
                if (state.value.file != null && state.value.current?.hasPayload != true) readAction { loadSelected() }
                if (stamp != null && (!snapshotStale || refreshedSelected) && canSkipIdleRead() && withContext(worker) { reader.pollStamp(root) } == stamp &&
                    generation == token && invalidationToken == staleEpoch) idleStamp = stamp
                return@withLock decision.delayMillis
            }
            // An interactive checked read may have completed while this poll was in flight.
            // Preserve its pages only when they belong to exactly this accepted snapshot.
            val interactive = state.value
            val loaded = loadedResult + interactive.loaded.filter { (path, value) ->
                interactive.probe?.fingerprint == probe.fingerprint &&
                    (value.pageCount > (loadedResult[path]?.pageCount ?: 0) || value.full != null && loadedResult[path]?.full == null ||
                        value !== previous.loaded[path] && value.pageCount >= (loadedResult[path]?.pageCount ?: 0))
            }
            val changedBranch = (previous.probe?.repository?.branch ?: previous.lastBranch)?.let { it != probe.repository.branch } == true
            val changedHead = (previous.probe?.repository?.head ?: previous.lastHead)?.let { it != probe.repository.head } == true
            val signatures = probe.fingerprint.files.associate { it.path to it.signature }
            var current: ChangesetReviewState
            data class Anchored(val drafts: List<ChangesetDraft>, val viewport: ChangesetAnchor?,
                val selection: Pair<ChangesetAnchor, Boolean>?, val parked: Map<ChangesetBytes, ChangesetParkedComposer>)
            var anchored: Anchored
            do {
                current = state.value
                anchored = withContext(worker) {
                    val byPath = probe.list.files.associateBy { it.path }
                    val byOriginal = probe.list.files.filter { it.originalPath != null }.associateBy { it.originalPath }
                    fun summary(path: ChangesetBytes) = byPath[path] ?: byOriginal[path]
                    fun anchor(value: ChangesetAnchor, path: ChangesetBytes = summary(value.path)?.path ?: value.path): ChangesetAnchorResult? {
                        if (value.resourceKind == "git-file")
                            return byPath[path]?.let { ChangesetAnchorResult("anchored", value.copy(path = path)) }
                        val file = loaded[path] ?: return null
                        val content = if (value.side == "old") file.old else file.new
                        if (content == null) return changesetRelocateInDiff(value, file.file, complete = file.nextOffset == null && !file.limited && file.file.complete)?.let { ChangesetAnchorResult(if (it == value) "anchored" else "moved", it) }
                        return runCatching { SharedChangesetReview.reanchor(value, if (value.side == "old") value.path else path, content) }.getOrNull()
                    }
                    val drafts = current.drafts.map { draft ->
                        val draftAnchor = draft.comment.anchor
                        val renamedPathChanged = byOriginal[draftAnchor.path]?.path in decision.fetchPaths
                        if (!changedBranch && !(changedHead && draftAnchor.side == "old") && !renamedPathChanged &&
                            draftAnchor.path !in decision.fetchPaths && draftAnchor.path !in decision.removedPaths && previous.probe != null) return@map draft
                        val a = anchor(draftAnchor)
                        if (changedBranch || changedHead && draft.comment.anchor.side == "old" || a == null || a.state !in setOf("anchored", "moved")) draft.copy(outdated = true)
                        else draft.copy(comment = draft.comment.copy(anchor = a.anchor))
                    }
                    val viewport = current.viewport?.let { anchor(it)?.takeIf { a -> a.state in setOf("anchored", "moved") }?.anchor ?: it }
                    val selection = current.selection?.let { selected ->
                        val a = anchor(selected, current.file?.let(::summary)?.path ?: summary(selected.path)?.path ?: selected.path)
                        if (current.selectionOutdated || changedBranch || changedHead && selected.side == "old" || a == null || a.state !in setOf("anchored", "moved")) selected to true
                        else a.anchor to false
                    }
                    val parked = changesetReconcileParked(current.parked, signatures, changedBranch, changedHead,
                        destination = { summary(it)?.path }, reanchor = { value, path ->
                            anchor(value, path)?.takeIf { it.state == "anchored" || it.state == "moved" }?.anchor
                        })
                    Anchored(drafts, viewport, selection, parked)
                }
                if (token != generation || !active) return@withLock 1500L
                val latest = state.value
            } while (latest.drafts != current.drafts || latest.selection != current.selection ||
                latest.selectionOutdated != current.selectionOutdated || latest.parked != current.parked)
            refresh = decision.state
            reconciledProbe = probe
            if (invalidationToken == staleEpoch && previous.file != null && previous.file in loaded) staleSnapshots.clear()
            update {
                // No suspension may separate this merge from publication: an open
                // or page fetch can finish while draft reanchoring is on the worker.
                val published = loaded + it.loaded.filter { (path, value) ->
                    it.probe?.fingerprint == probe.fingerprint &&
                        (value.pageCount > (loaded[path]?.pageCount ?: 0) || value.full != null && loaded[path]?.full == null ||
                            value !== previous.loaded[path] && value.pageCount >= (loaded[path]?.pageCount ?: 0))
                }
                it.copy(page = ChangesetPage.Ready, lastBranch = probe.repository.branch, lastHead = probe.repository.head, probe = if (it.probe?.fingerprint == probe.fingerprint && it.probe?.worktrees == probe.worktrees) it.probe else probe, loaded = published,
                viewed = it.viewed.filter { (path, signature) -> signatures[path] == signature },
                fullUnavailable = ((it.fullUnavailable - decision.fetchPaths.toSet()) +
                    published.filterValues { f -> f.fullUnavailable }.keys) - published.filterValues { f -> f.full != null }.keys,
                reconcilingReview = false, drafts = anchored.drafts, parked = anchored.parked,
                selection = anchored.selection?.first, selectionOutdated = anchored.selection?.second ?: false,
                branchNotice = it.branchNotice || changedBranch, snapshotVersion = if (it.loaded != published) it.snapshotVersion + 1 else it.snapshotVersion, viewport = if (it.viewport == current.viewport) anchored.viewport else it.viewport, file = it.file?.let { path -> probe.list.files.firstOrNull { f -> f.originalPath == path || f.path == path }?.path }, changedFiles = decision.fetchPaths.size.takeIf { count -> count > 0 } ?: it.changedFiles, error = false) }
            rebuildTargets()
            // The store pushes agents only when they change; grouping also depends on this tree's worktrees.
            if (previous.probe?.worktrees != probe.worktrees) agentInputs?.let { (enabled, agents) -> agentCenter(enabled, agents) }
            if (probe.list.canCompare && probe.list.clean && !state.value.branchesLoaded) loadBranches()
            if (state.value.file != null && state.value.current?.hasPayload != true) readAction { loadSelected() }
            decision.delayMillis
        } catch (cancelled: CancellationException) { throw cancelled
        } catch (failure: Exception) {
            if (token == generation && active) {
                state.value.probe?.fingerprint?.let(::invalidate)
                val remaining = previous.probe?.repository?.commonDirectory?.let { directory ->
                    withContext(worker) {
                        try { reader.worktrees(directory) }
                        catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
                    }
                }
                if (remaining != null && remaining.none { it.path == root && it.prunable == null } && token == generation) {
                    update { it.copy(page = ChangesetPage.Removed, file = null, probe = it.probe?.copy(worktrees = remaining), error = false) }
                    return@withLock 30000L
                }
                val decision = withContext(worker) { SharedChangesetReview.refresh(refresh, System.currentTimeMillis(), true, failed = true) }
                refresh = decision.state
                val problem = changesetReadProblem(failure)
                update { it.copy(page = if (it.probe != null) it.page else if ((failure as? ChangesetReadFailure)?.missing == true) ChangesetPage.Removed else ChangesetPage.Failed, error = true, readProblem = problem) }
                decision.delayMillis
            } else 1500L
        } finally {
            // A selected read can finish before this poll accepts/clears its
            // stale snapshot. Resume only after the complete refresh settles.
            state.value.file?.let(::resumePendingMore)
        }
    }
    private suspend fun rebuildTargets() {
        val current = state.value
        val (targets, lastByFile) = withContext(worker) {
            val targets = current.summaries.flatMapIndexed { index, summary ->
                val loaded = current.loaded[summary.path]
                // An unread file is one navigable stop; computing it locally keeps
                // a 10,000-file list from making one JNI call per file.
                val targets = loaded?.targets ?: loaded?.file?.let { SharedChangesetReview.changeIndex(listOf(it)) }
                    ?: changesetPageTargets(ChangesetFile(summary.id, oldPath = summary.originalPath, newPath = summary.path, binary = summary.binary))
                targets.map { it.copy(fileIndex = index) }
            }
            targets to targets.associateBy { it.fileIndex }
        }
        if (state.value.loaded === current.loaded && state.value.probe === current.probe)
            update { it.copy(targets = targets, lastTargetByFile = lastByFile) }
    }
    private fun switchFile(state: ChangesetReviewState, path: ChangesetBytes?) =
        changesetSwitchFile(state, path, if (state.reconcilingReview) reconciledProbe else state.probe)

    fun continueComment(path: ChangesetBytes) {
        val current = state.value
        if (path in current.parked && current.summaries.any { it.path == path }) openFile(path)
    }

    fun openFile(path: ChangesetBytes) {
        // An unfinished comment stays with its file; the destination's own comes back.
        if (state.value.file != path) {
            // End belongs to the file it was pressed in: coming back must not resume it.
            cancelEdgeJump()
            update { switchFile(it, path).copy(viewport = null, viewportOffset = 0, protectedViewport = null, expandedGaps = emptySet()) }
        }
        // A prefetched file is already in state; no coroutine or command is needed.
        val current = state.value
        if (current.loaded[path]?.hasPayload == true && (!current.full || current.current?.full != null || path in current.fullUnavailable)) return
        readAction { loadSelected() }
    }
    private suspend fun loadSelected(force: Boolean = false, more: Boolean = false, waitForRead: Boolean = false, recoveredMore: Boolean = false) {
        if (!active) return
        val current = state.value; val probe = current.probe ?: return; val path = current.file ?: return
        // A provisional (first-page) list has no signatures; the accepted probe loads the selection.
        if (!probe.fingerprint.complete) return
        val summary = current.summaries.firstOrNull { it.path == path } ?: return
        if (changesetCollapsed(summary) && path !in current.expanded) return
        val retained = current.current?.takeIf { it.hasPayload }
        val needsContents = (current.full || current.expandedGaps.isNotEmpty()) && (retained == null || !changesetContentsSettled(current, probe, path))
        // Even page one may still be opening, with no retained continuation yet.
        // Coalesce requests and retry against the file that the owner publishes.
        if (more && path in opening) pendingMore[path] = PendingMore(generation,
            recovered = recoveredMore || pendingMore[path]?.takeIf { it.generation == generation }?.recovered == true)
        if (more && retained?.nextOffset == null) return
        if (!force && !more && retained != null && (!needsContents || retained.contentsAttempted || path in current.fullUnavailable)) return
        if (!opening.add(path)) {
            if (waitForRead) readCompletion[path]?.await()
            return
        }
        // This admitted continuation satisfies any intent held before it started.
        // Requests coalesced while it owns the read still queue one following page.
        if (more) pendingMore.remove(path)
        val completed = CompletableDeferred<Unit>()
        readCompletion[path] = completed
        val token = generation
        var upgradeContents = false
        update { if (more) it.copy(loadingMore = true) else it.copy(busy = true) }
        try {
            if (probe.fingerprint in staleSnapshots || probe.comparison?.ref != current.compareRef || (probe.comparison?.swapped ?: false) != current.compareSwapped) {
                if (more && !recoveredMore) pendingMore[path] = PendingMore(token, recovered = true)
                refreshNow(forceSelected = true)
                stopRepeatedMoreRecovery(path, token, more && recoveredMore)
                return
            }
            var read = withContext(worker) {
                if (stableInterpretation) reader.read(probe, summary, needsContents, previous = retained.takeIf { more },
                    retaining = retained.takeIf { !more && needsContents })
                else {
                    val before = reader.probe(root, current.compareRef, current.compareSwapped)
                    if (!SharedChangesetReview.accepts(probe.fingerprint, before.fingerprint)) throw ChangesetReadFailure()
                    val result = reader.read(before, summary, needsContents, checked = false, previous = retained.takeIf { more },
                        retaining = retained.takeIf { !more && needsContents })
                    val after = reader.probe(root, current.compareRef, current.compareSwapped)
                    if (!SharedChangesetReview.accepts(before.fingerprint, after.fingerprint)) throw ChangesetReadFailure()
                    result.copy(fallbackFingerprint = after.fingerprint)
                }
            }
            if (token != generation || !active || state.value.file != path) return
            var latest = state.value.probe ?: return
            var validation = withContext(worker) {
                changesetCheckedValidation(read, latest, stableInterpretation = true)
            }
            if (validation == ChangesetCheckedValidation.Unverifiable) {
                read = withContext(worker) { reader.validatedRead(latest, summary, needsContents,
                    previous = retained.takeIf { more }, checkedRead = read, retaining = retained.takeIf { !more && needsContents }) }
                latest = state.value.probe ?: return
                validation = withContext(worker) { changesetCheckedValidation(read, latest, stableInterpretation = true) }
            }
            // Recheck after dispatching validation: another poll can accept while JNI runs.
            if (state.value.probe !== latest || validation != ChangesetCheckedValidation.Accepted ||
                (if (more) changesetPagedFileChanged(probe, latest, path) else changesetInterpretationChanged(probe, latest))) {
                if (more && !recoveredMore) pendingMore[path] = PendingMore(token, recovered = true)
                invalidate(probe.fingerprint)
                wakeRefresh() // Do not delay the ordinary poll's recovery behind an interactive retry.
                refreshNow(forceSelected = true)
                if (more && validation == ChangesetCheckedValidation.Unverifiable && state.value.file == path) update { state ->
                    val first = state.loaded[path]
                    if (first?.nextOffset == null) state else state.copy(loaded = state.loaded +
                        (path to first.copy(nextOffset = null, limited = true, file = first.file.copy(complete = false),
                            changes = first.changes.copy(complete = false, capped = true))))
                }
                stopRepeatedMoreRecovery(path, token, more && recoveredMore)
                return
            }
            if (retained != null && changesetContentsSettled(current, latest, path)) read = read.copy(loaded = read.loaded.copy(contentsAttempted = true))
            update { it.copy(loaded = it.loaded + (path to changesetLimitFile(read.loaded, current.current.takeIf { more })),
                snapshotVersion = if (more) it.snapshotVersion else it.snapshotVersion + 1, error = false,
                fullUnavailable = if (read.loaded.fullUnavailable) it.fullUnavailable + path else it.fullUnavailable - path) }
            val latestState = state.value
            upgradeContents = !needsContents && !read.loaded.contentsAttempted && (latestState.full || latestState.expandedGaps.isNotEmpty())
            rebuildTargets()
        } catch (cancelled: CancellationException) { throw cancelled
        } catch (failure: Exception) {
            invalidate(probe.fingerprint)
            if (token == generation) update { it.copy(error = true, readProblem = changesetReadProblem(failure)) }
            wakeRefresh()
        } finally {
            opening.remove(path)
            readCompletion.remove(path)
            completed.complete(Unit)
            update { it.copy(loadingMore = if (more) false else it.loadingMore, busy = it.file in opening) }
            if (upgradeContents && active && token == generation && state.value.file == path) readAction { loadSelected(force = true) }
            resumePendingMore(path)
        }
    }
    private fun stopRepeatedMoreRecovery(path: ChangesetBytes, token: Long, repeated: Boolean) {
        // One fresh continuation retry is enough to recover a transient race.
        // Repeated drift must settle through ordinary polling/near-end evaluation,
        // rather than driving an unbounded append -> refresh -> append loop.
        if (repeated && active && token == generation && state.value.file == path && state.value.current?.nextOffset != null) {
            pendingMore.remove(path)
        }
    }
    fun loadMore() {
        if (closing || retired) return
        if (!active) {
            state.value.file?.let { pendingMore[it] = PendingMore(generation) }
            return
        }
        readAction { loadSelected(more = true) }
    }
    fun back(): Boolean {
        if (state.value.composer) { cancelComment(); return true }
        if (state.value.file != null) { cancelEdgeJump(); update { switchFile(it, null) }; return true }
        return false
    }
    fun expandGap(id: String) {
        update { it.copy(expandedGaps = it.expandedGaps + id) }
        if (state.value.current?.full == null && state.value.file !in state.value.fullUnavailable) readAction { loadSelected(force = true) }
    }
    fun expand() { val path = state.value.file ?: return; update { it.copy(expanded = it.expanded + path) }; openFile(path) }
    fun wrap(phone: Boolean) = update { it.copy(wrap = !(it.wrap ?: phone)) }
    fun split(allowed: Boolean) { if (allowed) update { it.copy(split = !it.split) } }
    fun full() { if (!state.value.full && state.value.file in state.value.fullUnavailable) return; update { it.copy(full = !it.full, protectedViewport = it.viewport.takeIf { _ -> it.full }) }; state.value.file?.let(::openFile) }
    /** Toggles viewed for [target], or the open file. */
    fun viewed(target: ChangesetBytes? = null) {
        val path = target ?: state.value.file ?: return
        val signature = state.value.probe?.fingerprint?.files?.firstOrNull { it.path == path }?.signature ?: return
        update { it.copy(viewed = if (path in it.viewed) it.viewed - path else it.viewed + (path to signature)) }
    }
    fun listPosition(row: Int) = update { it.copy(listRow = row) }
    fun viewport(line: ChangesetLine, offset: Int, side: String? = null, cachedAnchor: ChangesetAnchor? = null) {
        val file = state.value.current?.file ?: return
        val selectedSide = side ?: if (line.kind == "deletion") "old" else "new"
        val number = if (selectedSide == "old") line.oldLine else line.newLine
        val anchor = cachedAnchor ?: number?.let { ChangesetAnchor(
            path = if (selectedSide == "old") file.oldPath ?: file.path else file.path,
            side = selectedSide, startLine = it, endLine = it, quotedLines = listOf(line.content)) } ?: return
        if (state.value.viewport != anchor || state.value.viewportOffset != offset) update { it.copy(viewport = anchor, viewportOffset = offset) }
    }
    private fun fileForSelection(): ChangesetFile {
        val current = state.value.current ?: return ChangesetFile("empty")
        val full = current.full ?: return current.file
        return current.file.copy(hunks = listOf(ChangesetHunk("full", ChangesetBytes(""), 0, 0, 0, 0, full.rows.mapNotNull { it.line })))
    }
    fun selectLine(line: ChangesetLine, side: String? = null) {
        if (!state.value.agentCenter || state.value.reconcilingReview) return
        val file = fileForSelection()
        val selectedSide = side ?: if (line.kind == "deletion") "old" else "new"
        val old = state.value.selection.takeUnless { state.value.selectionOutdated }
        val previous = old?.takeIf { it.path == (if (selectedSide == "old") file.oldPath ?: file.path else file.path) && it.side == selectedSide }
        fun number(value: ChangesetLine) = if (selectedSide == "old") value.oldLine else value.newLine
        val lineNumber = number(line) ?: return
        val lines = file.hunks.flatMap { it.lines }.filter { if (selectedSide == "old") it.kind != "addition" else it.kind != "deletion" }
        val first = previous?.let { a -> lines.firstOrNull { number(it) == minOf(a.startLine, lineNumber) } } ?: line
        val last = previous?.let { a -> lines.firstOrNull { number(it) == maxOf(a.endLine, lineNumber) } } ?: line
        val anchor = changesetSelection(file, first, last, selectedSide) ?: return
        update { it.copy(selection = anchor, composer = true, selectionOutdated = false) }
    }
    fun fileComment() {
        if (!state.value.agentCenter || state.value.reconcilingReview) return
        val path = state.value.file ?: return
        update { it.copy(selection = ChangesetAnchor(resourceKind = "git-file", path = path, startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes(""))), composer = true, selectionOutdated = false) }
    }
    /** The field takes a paste past the 16 KiB comment limit, so the composer
     *  can say why Add is off ([changesetCommentTooLong]); a refused edit read as
     *  a silent no-op (peer C-14). 64 KiB bounds what state keeps. */
    fun editComment(text: String) { if (text.encodeToByteArray().size <= CHANGESET_COMPOSER_BYTES) update { it.copy(composerText = text, reviewTooLarge = false, reviewFailure = null) } }
    fun cancelComment() = update { it.copy(composer = false, selection = null, composerText = "", selectionOutdated = false) }
    fun addComment() {
        val current = state.value; val selection = current.selection ?: return
        if (closing || current.composerText.isBlank() || changesetCommentTooLong(current.composerText) || !current.agentCenter || current.busy || current.reconcilingReview) return
        val comment = ChangesetComment(UUID.randomUUID().toString(), selection, current.composerText)
        val document = document() ?: return
        update { it.copy(busy = true) }
        mutate {
            try {
                val validation = withContext(worker) { SharedChangesetReview.preview(document.copy(comments = document.comments + if (current.selectionOutdated) comment.copy(text = "[written against an earlier version]\n" + comment.text) else comment), current.overall) }
                // Admission must use exactly the document whose bytes were checked. A
                // refresh or overall-note edit can change its size while JNI is running.
                val latest = state.value
                if (!latest.agentCenter || latest.reconcilingReview || latest.selection != selection || latest.composerText != current.composerText ||
                    latest.selectionOutdated != current.selectionOutdated || latest.drafts != current.drafts || latest.overall != current.overall ||
                    latest.probe != current.probe || latest.loaded != current.loaded) return@mutate
                if (validation.failure != null) {
                    update { it.copy(reviewTooLarge = validation.failure == "tooLarge", reviewFailure = validation.failure.takeUnless { reason -> reason == "tooLarge" }) }
                    return@mutate
                }
                update { it.copy(drafts = it.drafts + ChangesetDraft(comment, current.selectionOutdated), composerText = "", composer = false, selection = null, selectionOutdated = false, sentPointer = null, reviewTooLarge = false, reviewFailure = null) }
            } catch (cancelled: CancellationException) { throw cancelled }
              catch (_: IllegalArgumentException) { update { it.copy(reviewTooLarge = false, reviewFailure = "unavailable") } }
            finally { update { it.copy(busy = false) } }
        }
    }
    fun removeComment(id: String) = update { it.copy(drafts = it.drafts.filterNot { it.comment.id == id }) }
    fun overall(text: String) { if (text.encodeToByteArray().size <= 16384) update { it.copy(overall = text, sentPointer = null) } }
    private var preferredAgent: String? = null
    fun agent(id: String) {
        preferredAgent = null
        update { it.copy(agentId = id) }
    }
    /** The last agent list the store pushed; regrouped when this tree's worktrees change. */
    private var agentInputs: Pair<Boolean, List<ChangesetAgentChoice>>? = null
    fun agentCenter(enabled: Boolean, agents: List<ChangesetAgentChoice>, preferred: String? = null) {
        agentInputs = enabled to agents
        if (preferred != null) preferredAgent = preferred
        val token = ++agentGeneration
        update {
            val recipient = if (preferred == null) it.agentId else preferred.takeIf { id -> it.agents.any { agent -> agent.id == id } }
            it.copy(agentCenter = enabled, composer = enabled && it.composer, agentId = recipient)
        }
        scope.launch {
            val current = state.value
            val groups = withContext(worker) { SharedChangesetReview.agents(agents.map { ChangesetAgent(it.id, it.host, it.cwd?.let(::ChangesetBytes)) }, host, root, current.probe?.worktrees.orEmpty()) }
            val ordered = (groups.workingTree + groups.repository + groups.host).mapNotNull { a -> agents.firstOrNull { it.id == a.id } }
            if (token != agentGeneration) return@launch
            val explicit = preferredAgent
            preferredAgent = null
            update { it.copy(agentCenter = enabled, agents = ordered, agentId = explicit?.takeIf { id -> ordered.any { a -> a.id == id } }
                ?: it.agentId?.takeIf { id -> ordered.any { a -> a.id == id } } ?: ordered.firstOrNull()?.id,
                composer = enabled && it.composer) }
        }
    }
    fun compare(ref: String?, swapped: Boolean = false) {
        if (state.value.compareRef == ref && state.value.compareSwapped == (ref != null && swapped)) return
        generation++; refresh = ChangesetRefreshState(); reconciledProbe = null; prefetchPending = emptySet()
        pendingMore.clear()
        // Loading, not an empty Ready page: that reads as "no changes".
        update { it.copy(compareRef = ref, compareSwapped = ref != null && swapped, probe = null, page = ChangesetPage.Loading, loaded = emptyMap(), file = null, fullUnavailable = emptySet(), drafts = it.drafts.map { d -> d.copy(outdated = true) }, selectionOutdated = it.selection != null,
            parked = it.parked.mapValues { (_, parked) -> parked.copy(outdated = true) },
            lastBranch = it.probe?.repository?.branch ?: it.lastBranch,
            lastWorktrees = it.sourceWorktrees) }
        retry()
    }
    private var branchLoad: Job? = null
    private var reportBranchLoadFailure = false
    fun loadBranches(reportFailure: Boolean = true) {
        if (branchLoad?.isActive == true) {
            if (reportFailure) reportBranchLoadFailure = true
            return
        }
        reportBranchLoadFailure = reportFailure
        branchLoad = readAction {
            try {
                val result = withContext(worker) {
                    coroutineScope {
                        val branches = async { reader.branches(root) }
                        val default = async {
                            try { reader.defaultBranch(root) } catch (cancelled: CancellationException) { throw cancelled } catch (_: ChangesetReadFailure) { null }
                        }
                        branches.await() to default.await()
                    }
                }
                update { it.copy(branches = result.first.sortedBy { b -> b.ref != result.second }, defaultBranch = result.second, branchesLoaded = true) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (reportBranchLoadFailure) update { it.copy(error = true, readProblem = changesetReadProblem(failure)) }
            }
        }
    }
    fun stepFile(forward: Boolean, tree: ChangesetFileTree? = null) { cancelEdgeJump(); scope.launch {
        val current = state.value
        if (tree != null) {
            tree.step(current.file, forward)?.let(::openFile)
            return@launch
        }
        val next = withContext(worker) { SharedChangesetReview.stepFile(current.summaries.size, current.index, forward) } ?: return@launch
        current.summaries.getOrNull(next)?.let { openFile(it.path) }
    } }
    fun stepChange(forward: Boolean, tree: ChangesetFileTree? = null) { cancelEdgeJump(); readAction { navigation.withLock {
        val initialState = state.value
        var current = initialState
        val selectedIndex = withContext(worker) { initialState.index }
        if (state.value.file != current.file) return@readAction
        if (forward && current.current?.nextOffset != null &&
            current.lastTargetByFile[selectedIndex] == current.target) {
            loadSelected(more = true, waitForRead = true)
            current = state.value
        }
        val index = if (current === initialState) selectedIndex else withContext(worker) { current.index }
        val next = withContext(worker) {
            if (tree == null) changesetStepTarget(current.targets, current.target, index, forward)
            else tree.stepChange(current.targets, current.target, current.file, forward)
        } ?: return@readAction
        if (state.value.file != current.file) return@readAction
        val path = current.summaries.getOrNull(next.fileIndex)?.path ?: return@readAction
        update { if (it.file == path) it.copy(selection = null, composer = false) else switchFile(it, path) }
        loadSelected()
        // An unloaded file was a metadata target. Resolve to its first/last real block after loading.
        val targets = state.value.targets
        val resolved = withContext(worker) {
            next.takeIf { it in targets } ?: (if (forward) targets.firstOrNull { it.fileID == next.fileID }
                else targets.lastOrNull { it.fileID == next.fileID }) ?: next
        }
        if (state.value.file != path) return@readAction
        update { it.copy(target = resolved, navigationVersion = it.navigationVersion + 1) }
    } } }
    /**
     * Peer D-11: a 40,000-line added file is one change, so Next Change moves on
     * to the next file. End reads the file's remaining pages, then the screen
     * scrolls to its last row; Home scrolls to the first without reading.
     */
    fun jumpToEdge(end: Boolean) {
        cancelEdgeJump()
        // Nothing to scroll before page one lands (iOS ignores the key then too).
        val path = state.value.file?.takeIf { state.value.current != null } ?: return
        // Its own job, outside the navigation lock: a step, Home, another End, a
        // file switch or the user's drag cancels it instead of queueing behind it.
        edgeJob = readAction {
            var reads = 0; var stalls = 0
            while (end && state.value.file == path && reads++ < 1024) {
                val before = state.value.current?.nextOffset ?: break
                // Another read (Full File contents, a poll) only queues this page.
                val busy = path in opening
                // A long file reads page by page (40,000 lines took 20 s in peer r8 D-11). Rather
                // than sit at the top until the last page, go to the end read so far and follow it.
                navigation.withLock { if (state.value.file == path) update { it.copy(edgeFollow = it.edgeFollow + 1) } }
                loadSelected(more = true, waitForRead = true)
                val after = state.value.current?.nextOffset ?: break
                // A rejected page reloads from page one: stop rather than reread.
                if (after < before) return@readAction
                // A stop, failure or page limit leaves the offset where it was.
                if (after == before && (!busy || ++stalls > 3)) break
                if (after != before) stalls = 0
            }
            navigation.withLock {
                if (state.value.file == path) update { it.copy(edge = ChangesetEdge(path, end, it.edge.version + 1)) }
            }
        }
    }
    private var edgeJob: Job? = null
    fun cancelEdgeJump() {
        edgeJob?.cancel(); edgeJob = null
        // An edge or follow already published, whose rows are still building, must not
        // move the view once they land (review: a drag during End's last page).
        update { it.copy(edgeVoid = it.edge.version, edgeFollowVoid = it.edgeFollow) }
    }
    fun key(key: ChangesetKey, splitAllowed: Boolean, tree: ChangesetFileTree? = null) { when (key) {
        ChangesetKey.FileStart -> jumpToEdge(false); ChangesetKey.FileEnd -> jumpToEdge(true)
        ChangesetKey.NextChange -> stepChange(true, tree); ChangesetKey.PreviousChange -> stepChange(false, tree)
        ChangesetKey.NextFile -> stepFile(true, tree); ChangesetKey.PreviousFile -> stepFile(false, tree)
        ChangesetKey.Split -> split(splitAllowed); ChangesetKey.Full -> full(); ChangesetKey.Viewed -> viewed()
        ChangesetKey.Escape -> cancelComment()
        ChangesetKey.Comment -> {
            val current = state.value
            if (current.agentCenter && !current.reconcilingReview) {
                val anchor = current.current?.file?.let { changesetChangeSelection(it, current.target) }
                if (anchor == null) fileComment() else update { it.copy(selection = anchor, composer = true, selectionOutdated = false) }
            }
        }
    } }
    fun document(): ChangesetDocument? {
        val current = state.value; val probe = current.probe ?: return null
        return ChangesetDocument(workingTree = root, branch = probe.repository.branch, headCommit = probe.repository.head,
            compareBase = probe.comparison?.base, compareBranch = probe.comparison?.ref, compareTip = probe.comparison?.tip, compareSwapped = probe.comparison?.swapped, createdAt = Instant.now().toString(),
            comments = current.drafts.map { if (it.outdated) it.comment.copy(text = "[written against an earlier version]\n" + it.comment.text) else it.comment },
            overallComment = (if (!probe.list.complete || probe.omittedFiles > 0 || current.loaded.values.any { !it.changes.complete || it.changes.capped || it.full?.capped == true }) "[only the displayed changes were reviewed]\n" else "") + current.overall)
    }
    private var nextSubmission = 0L
    private var consumedSubmission = -1L
    fun submission(): ChangesetSubmission? {
        val current = state.value
        if (!current.canPrepareReview) return null
        val fingerprint = current.probe?.fingerprint ?: return null
        val doc = document() ?: return null
        return ChangesetSubmission(doc, fingerprint, doc.comments.map { it.id }.toSet(), overallDraft = current.overall,
            recipientId = current.agentId, id = ++nextSubmission)
    }
    fun canExport(submission: ChangesetSubmission): Boolean {
        val current = state.value
        return current.canPrepareReview && current.probe?.fingerprint == submission.fingerprint && submission.id > consumedSubmission
    }
    suspend fun reviewPreview(submission: ChangesetSubmission): ChangesetPreview = withContext(worker) {
        SharedChangesetReview.preview(submission.document, submission.overallDraft)
    }
    suspend fun preview(document: ChangesetDocument): String = withContext(worker) { SharedChangesetReview.document(document).decodeToString() }
    /** Preview validation is local. Only deliver(), called by the final Send, may write. */
    suspend fun prepare(submission: ChangesetSubmission): ChangesetSubmission {
        preview(submission.document)
        return submission
    }
    fun canDeliver(submission: ChangesetSubmission): Boolean {
        val current = state.value
        return !closing && !retired && !current.deliveryPending && canExport(submission) && deliveryAvailable(current, submission)
    }
    private fun deliveryAvailable(current: ChangesetReviewState, submission: ChangesetSubmission) =
        !current.deliveryUnconfirmed && current.agentCenter && !current.busy &&
            submission.recipientId?.let { id -> current.agents.any { it.id == id } } == true

    fun persistenceFailed(failure: Boolean) {
        // A status update must not enqueue another write.
        mutable.value = mutable.value.copy(saveFailed = failure)
    }
    /** Retrying an ambiguous delivery requires an explicit queue check by the user. */
    fun acknowledgeUnconfirmed() = update { it.copy(deliveryUnconfirmed = false) }
    fun dismissRefusal() = update { it.copy(deliveryRefusal = null) }
    private class FilesChangedBeforeSend : Exception()
    fun deliver(submission: ChangesetSubmission, completed: (ChangesetReviewDelivery) -> Unit) {
        if (closing || retired || state.value.deliveryPending || submission.id <= consumedSubmission) return
        update { it.copy(deliveryPending = true) }
        mutate {
            try {
                lock.withLock {
                    val current = state.value
                    if (!canExport(submission)) {
                        update { it.copy(deliveryRefusal = ReviewRefusal(ReviewRefusalReason.FilesChanged)) }
                        completed(ChangesetReviewDelivery.NotDelivered); return@withLock
                    }
                    if (!deliveryAvailable(current, submission)) {
                        // Busy and the unconfirmed-delivery gate already explain themselves.
                        if (!current.agentCenter || submission.recipientId?.let { id -> current.agents.none { it.id == id } } != false)
                            update { it.copy(deliveryRefusal = ReviewRefusal(ReviewRefusalReason.AgentUnavailable)) }
                        completed(ChangesetReviewDelivery.NotDelivered); return@withLock
                    }
                    val agent = submission.recipientId ?: return@withLock
                    val document = submission.document
                    update { it.copy(busy = true, deliveryRefusal = null) }
                    try {
                        val pointer = withContext(worker) {
                            current.probe ?: throw FilesChangedBeforeSend()
                            val fresh = reader.probe(root, current.compareRef, current.compareSwapped)
                            if (!SharedChangesetReview.accepts(submission.fingerprint, fresh.fingerprint)) throw FilesChangedBeforeSend()
                            submission.pointer ?: reader.write(document)
                        }
                        if (!state.value.agentCenter || state.value.agents.none { it.id == agent }) {
                            update { it.copy(sentPointer = pointer, deliveryRefusal = ReviewRefusal(ReviewRefusalReason.AgentUnavailable, reviewPointerPath(pointer))) }
                            completed(ChangesetReviewDelivery.NotDelivered); return@withLock
                        }
                        val result = try { send(agent, pointer) }
                            catch (cancelled: CancellationException) { throw cancelled }
                            catch (_: Exception) { ChangesetReviewDelivery.Unconfirmed }
                        if (result == ChangesetReviewDelivery.Delivered) {
                            consumedSubmission = maxOf(consumedSubmission, submission.id)
                            update { it.copy(drafts = it.drafts.filterNot { d -> d.comment.id in submission.commentIds }, overall = if (it.overall == submission.overallDraft) "" else it.overall, sentPointer = pointer, deliveryRefusal = null) }
                        }
                        // A refusal is not a read failure: the review is already on the host, so name its path and why.
                        else update { it.copy(sentPointer = pointer, deliveryUnconfirmed = result == ChangesetReviewDelivery.Unconfirmed,
                            deliveryRefusal = if (result == ChangesetReviewDelivery.NotDelivered) ReviewRefusal(ReviewRefusalReason.NotSent, reviewPointerPath(pointer),
                                runCatching { refusalDetail(agent) }.getOrNull()) else null) }
                        completed(result)
                    } catch (cancelled: CancellationException) { throw cancelled
                    } catch (failure: Exception) {
                        // Nothing reached the agent. Files changing is the one case a plain retry may not fix.
                        val refusal = ReviewRefusal(if (failure is FilesChangedBeforeSend) ReviewRefusalReason.FilesChanged else ReviewRefusalReason.HostWriteFailed)
                        update { it.copy(deliveryRefusal = refusal) }; completed(ChangesetReviewDelivery.NotDelivered)
                    } finally { update { it.copy(busy = false) } }
                }
            } finally { update { it.copy(deliveryPending = false) } }
        }
    }
}
