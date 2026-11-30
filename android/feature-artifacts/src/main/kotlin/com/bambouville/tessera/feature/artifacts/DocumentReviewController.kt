package com.bambouville.tessera.feature.artifacts

import androidx.compose.ui.geometry.Rect
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.ChangesetReviewDelivery
import com.bambouville.tessera.files.DocumentReviewExec
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

internal data class DocumentSubmission(val id: String, val document: DocumentReviewDocument,
    val recipient: String?, val json: String, val pointerPreview: String, val draftIds: Set<String>,
    val base: DocumentReviewSavedReview?, val contents: ByteArray, val drafts: List<ChangesetComment>, val generation: Long)

/** Host state stays in memory; only core drafts and the pending-delivery fence reach disk. */
internal class DocumentReviewController(
    initial: DocumentReviewDeviceDrafts,
    private val scope: CoroutineScope,
    private val exec: DocumentReviewExec,
    private val save: suspend (DocumentReviewDeviceDrafts, DocumentDeliveryRecord?) -> Unit = { _, _ -> },
    private val send: suspend (String, String) -> ChangesetReviewDelivery = { _, _ -> ChangesetReviewDelivery.NotDelivered },
    private val worker: CoroutineDispatcher = Dispatchers.IO,
    private val storageBlocked: Boolean = false,
    initialDelivery: DocumentDeliveryRecord? = null,
    private val submitPending: (suspend (DocumentDeliveryRecord, suspend (String) -> Unit) -> ChangesetReviewDelivery)? = null,
    private val reconcile: suspend (DocumentDeliveryRecord) -> Boolean = { false },
    /** Agent Center's own words for a refused send, when the app can supply them. */
    private val refusalDetail: (String) -> String? = { null },
) {
    private val mutable = MutableStateFlow(DocumentReviewState(initial, storageError = storageBlocked, pendingDelivery = initialDelivery))
    val state = mutable.asStateFlow()
    private val mutableComposerPosition = MutableStateFlow<DocumentComposerPosition?>(null)
    val composerPosition = mutableComposerPosition.asStateFlow()

    fun positionComposer(anchor: ChangesetAnchor, generation: Long, bounds: Rect) {
        val current = state.value
        if (current.generation == generation && current.enabled && current.composer?.anchor == anchor)
            mutableComposerPosition.value = DocumentComposerPosition(anchor, generation, bounds)
    }
    private val lock = Mutex()
    private val delivered = mutableSetOf<String>()
    private val invalidated = mutableSetOf<String>()
    private val written = mutableMapOf<String, Pair<String, DocumentReviewSavedReview>>()
    private var agentGeneration = 0L
    private var route: String? = null
    private var routeObserved: Boolean = false
    private var active = true
    private var closing = false
    private var closeTask: Deferred<Unit>? = null
    private val mutations = mutableSetOf<Job>()
    private val reads = mutableSetOf<Job>()
    private var persistTask: Job? = null
    private var savedLoadJob: Job? = null
    private var initialLoadRequested: Boolean = false
    private var savedLoadRevision: Long = 0
    private fun launchTracked(jobs: MutableSet<Job>, block: suspend () -> Unit) {
        if (closing) return
        val job = scope.launch(start = CoroutineStart.LAZY) { block() }
        jobs += job
        job.invokeOnCompletion { jobs.remove(job) }
        job.start()
    }
    fun visible(value: Boolean) {
        if (closing || active == value) return
        active = value
        if (!value) { reads.toList().forEach { it.cancel() }; pending = null; latestRequest = null; requestJob?.cancel() }
        else reload()
    }
    /** Retire passive reads now; finish admitted mutations/delivery before reopening. */
    fun close(): Deferred<Unit> {
        closeTask?.let { return it }
        visible(false); closing = true
        val admitted = mutations.toList()
        return scope.async { admitted.joinAll(); flush() }.also { closeTask = it }
    }
    private var pending: DocumentPageRequest? = null
    private var latestRequest: DocumentPageRequest? = null
    private var requestJob: Job? = null
    private var pageAvailability: Pair<Any, suspend () -> Boolean>? = null
    fun bindPageAvailability(owner: Any, available: suspend () -> Boolean) { pageAvailability = owner to available }
    fun unbindPageAvailability(owner: Any) { if (pageAvailability?.first === owner) pageAvailability = null }
    private suspend fun sourceAvailable(): Boolean {
        val binding = pageAvailability ?: return true
        val generation = state.value.generation
        val available = try { binding.second() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { false }
        if (generation != state.value.generation || pageAvailability !== binding) return false
        if (!available) update { it.copy(snapshot = it.snapshot?.copy(exactBytes = false)) }
        return available
    }
    private fun update(block: (DocumentReviewState) -> DocumentReviewState) {
        val before = state.value
        var next = block(before)
        if (next.device.comments != before.device.comments && next.displayed == before.displayed) {
            // A mutation can remove a draft before the core merge publishes. A sent draft
            // shows its saved copy meanwhile, so it never leaves both lists; a deleted one goes.
            val draftIds = next.device.comments.mapTo(mutableSetOf()) { it.id }
            val saved = next.saved?.review?.comments?.associateBy { it.id }.orEmpty()
            val remaining = next.displayed.mapNotNull { if (it.firstSavedAt != null || it.id in draftIds) it else saved[it.id] }
            if (remaining != next.displayed) next = next.copy(displayed = remaining)
        }
        if (next.displayed != before.displayed || next.device.comments != before.device.comments) {
            val lists = documentReviewCommentLists(next.displayed, next.device.comments)
            next = next.copy(commentLists = lists, focus = next.focus?.takeIf { it.id in lists.numbers || it.id == next.composer?.id },
                displayRevision = before.displayRevision + 1)
        }
        mutable.value = next
        if (next.composer?.anchor != before.composer?.anchor || next.generation != before.generation || next.source != before.source)
            mutableComposerPosition.value = null
    }
    private suspend fun persist(): Boolean {
        if (storageBlocked) { update { it.copy(storageError = true) }; return false }
        return try {
            val s = state.value
            withContext(worker) { save(s.device, s.pendingDelivery) }
            update { it.copy(storageError = false) }; true
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { update { it.copy(storageError = true) }; false }
    }
    private fun projectedSaved(s: DocumentReviewState): DocumentReviewSavedReview? {
        val snapshot = s.snapshot ?: return s.saved
        return s.saved?.let { saved -> saved.copy(review = saved.review.copy(
            comments = SharedDocumentReview.reanchorComments(saved.review.comments, snapshot.identity, snapshot.bytes, snapshot.blocks, snapshot.elements))) }
    }
    private suspend fun collection(s: DocumentReviewState): DocumentReviewDisplayedCollection = withContext(worker) {
        SharedDocumentReview.merge(s.device, projectedSaved(s), s.savedStatus)
    }
    private fun provisionalTime(s: DocumentReviewState): String {
        val prior = s.saved?.review?.savedAt?.let(Instant::parse)
        val now = Instant.now().truncatedTo(ChronoUnit.MILLIS)
        return (if (prior != null && !now.isAfter(prior)) prior.plusMillis(1) else now).toString()
    }
    private suspend fun merge() {
        val collection = collection(state.value)
        update { it.copy(displayed = collection.comments) }
    }
    suspend fun flush() { persistTask?.cancel(); lock.withLock { persist() } }
    private fun mutation(displayChanges: Boolean = true, debounce: Boolean = false, block: suspend () -> Unit) {
        launchTracked(mutations) { lock.withLock {
            block()
            if (displayChanges) try { merge() } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { update { it.copy(error = true) } }
            persistTask?.cancel()
            if (debounce) persistTask = scope.launch { delay(200); lock.withLock { persist() } }
            else persist()
        } }
    }
    fun agentCenter(enabled: Boolean, agents: List<ChangesetAgentChoice>, preferred: String? = null) {
        val token = ++agentGeneration
        val opening = enabled && !state.value.reviewAvailable
        update { it.copy(reviewAvailable = enabled, enabled = enabled && it.commentMode,
            mark = enabled && it.commentMode && documentMarksByDefault(it.device.document.kind, it.source),
            sheet = if(enabled) it.sheet else DocumentReviewSheet.None) }
        if (!enabled) { pending = null; latestRequest = null; requestJob?.cancel() }
        scope.launch {
            val choices = withContext(worker) {
                val directory = state.value.device.document.path?.text?.substringBeforeLast('/')?.ifEmpty { "/" } ?: "/"
                val groups = SharedChangesetReview.agents(agents.map { ChangesetAgent(it.id,it.host,it.cwd?.let(::ChangesetBytes)) }, state.value.device.host,ChangesetBytes(directory),emptyList())
                (groups.workingTree + groups.repository + groups.host).mapNotNull { a -> agents.firstOrNull { it.id == a.id } }
            }
            if (token == agentGeneration) update { it.copy(agents = choices, agentId = it.agentId?.takeIf { id -> choices.any { a -> a.id == id } }
                ?: preferred?.takeIf { id -> choices.any { a -> a.id == id } } ?: choices.firstOrNull()?.id) }
        }
        if (opening) ensureSavedLoaded()
    }
    /** Called by passive route observation. No dial, probe or Files opening. */
    fun routeChanged(key: String?) {
        if (route == key) return
        val firstRoute: Boolean = !routeObserved && key != null
        if (key != null) routeObserved = true
        route = key
        if (!firstRoute) {
            savedLoadJob?.cancel()
            savedLoadJob = null
        }
        // The first route observation identifies the connection already used by
        // the initial read. A later reconnect/change must refresh that host state.
        if (!closing && active && key != null && state.value.reviewAvailable &&
            (!firstRoute || state.value.savedStatus == "notLoaded")) reload()
    }
    /** Initial consumers share one saved-review read, even if they arrive after it completes. */
    fun ensureSavedLoaded() {
        if (!initialLoadRequested && active && !closing && state.value.reviewAvailable) {
            initialLoadRequested = true
            reload()
        }
    }
    fun reload() {
        disarmElementMark()
        if (!active || closing || !state.value.reviewAvailable || savedLoadJob?.isActive == true) return
        initialLoadRequested = true
        val previousRevision = savedLoadRevision
        val job: Job = scope.launch(start = CoroutineStart.LAZY) {
            val revision = lock.withLock {
                // A delivery read may have satisfied the queued refresh.
                if (!isCurrentSavedLoad(previousRevision)) return@launch
                startSavedLoad()
            }
            try {
                val result = readSaved(state.value.device.document)
                lock.withLock { if (isCurrentSavedLoad(revision)) applySaved(result, revision) }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { if (isCurrentSavedLoad(revision)) update { it.copy(loadFailure = true) } }
            finally { endSavedLoad(revision) }
        }
        savedLoadJob = job
        reads += job
        job.invokeOnCompletion { reads.remove(job) }
        job.start()
    }
    private fun startSavedLoad(): Long {
        savedLoadRevision += 1
        update { it.copy(loading = true) }
        return savedLoadRevision
    }
    private fun isCurrentSavedLoad(revision: Long): Boolean =
        revision == savedLoadRevision && active && !closing && state.value.reviewAvailable

    private fun endSavedLoad(revision: Long) {
        if (revision == savedLoadRevision) update { it.copy(loading = false) }
    }
    private suspend fun readSaved(identity: DocumentReviewIdentity) = withContext(worker) {
        val plan = SharedDocumentReview.load(identity)
        val raw = exec.run(SharedDocumentReview.portableCommand(plan.shell), plan.maximumOutputBytes, null)
            ?: return@withContext null
        require(!raw.capped)
        SharedDocumentReview.decodeLoad(raw.stdout, raw.exitStatus ?: -1, identity)
    }
    private suspend fun applySaved(result: DocumentReviewLoadResult?, revision: Long) {
        if (result == null || !isCurrentSavedLoad(revision)) return // offline never means no saved review
        val status = if (result.status == "found") "loaded" else "none"
        val displayed = collection(state.value.copy(saved = result.saved, savedStatus = status))
        if (!isCurrentSavedLoad(revision)) return
        update { it.copy(saved = result.saved, savedStatus = status, loadFailure = false,
            summary = if (it.summaryEdited) it.summary else null,
            reviewedBytes = null, displayed = displayed.comments) }
    }
    /** Delivery callers already hold the lock. Their read supersedes a passive refresh. */
    private suspend fun load() {
        if (!active || closing || !state.value.reviewAvailable) return
        val revision = startSavedLoad()
        try {
            applySaved(readSaved(state.value.device.document), revision)
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (isCurrentSavedLoad(revision)) update { it.copy(loadFailure = true) } }
        finally { endSavedLoad(revision) }
    }
    fun comparison() {
        if(!state.value.reviewAvailable || state.value.composer!=null || state.value.saved==null || state.value.snapshot?.exactBytes!=true) return
        launchTracked(reads) { lock.withLock {
            if (!active || closing || !sourceAvailable() || !state.value.ready || state.value.snapshot?.exactBytes != true) return@withLock
            val saved = state.value.saved ?: return@withLock
            val generation = state.value.generation
            sheet(DocumentReviewSheet.Changes)
            update { it.copy(comparisonLoading = true, comparisonFailure = false, reviewedBytes = null) }
            try {
                val bytes = withContext(worker) {
                    val plan = SharedDocumentReview.snapshot(saved)
                    val raw = exec.run(SharedDocumentReview.portableCommand(plan.shell),plan.maximumOutputBytes,null) ?: error("offline")
                    require(!raw.capped)
                    SharedDocumentReview.decodeSnapshot(raw.stdout, raw.exitStatus ?: -1, saved)
                }
                if (generation == state.value.generation) update { it.copy(reviewedBytes = bytes) }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { update { it.copy(comparisonFailure = true) } }
            finally { update { it.copy(comparisonLoading = false) } }
        } }
    }
    fun navigating(): Long {
        pending = null; latestRequest = null; requestJob?.cancel()
        update { it.copy(generation = it.generation + 1, ready = false, focus = null, selectionHint = null,
            mark = it.mark && !documentMarksOnRequest(it.device.document.kind, it.source)) }
        return state.value.generation
    }
    fun refresh(snapshot: DocumentReviewSnapshot, generation: Long = state.value.generation, onRejected: (() -> Unit)? = null) = mutation {
        if (!snapshot.complete || generation != state.value.generation) return@mutation
        try {
            val current = state.value.device
            val (comments, composer) = withContext(worker) {
                val comments=SharedDocumentReview.reanchorComments(current.comments,snapshot.identity,snapshot.bytes,snapshot.blocks,snapshot.elements)
                val composer=current.composer?.let { c ->
                    val result=SharedDocumentReview.reanchor(c.anchor,snapshot.identity,snapshot.bytes,snapshot.blocks,snapshot.elements)
                    c.copy(anchor=result.anchor,placement=if(result.state in setOf("anchored","moved"))"onPage" else "noLongerOnPage")
                }
                comments to composer
            }
            if (generation != state.value.generation) return@mutation
            update { it.copy(device = it.device.copy(document = snapshot.identity, comments = comments, composer = composer), snapshot = snapshot,
                // A conflict reload succeeded: the review changed (stale), it isn't unreadable.
                ready = true, error = it.deliveryError && !it.stale) }
            merge()
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (generation == state.value.generation) { update { it.copy(error = true, ready = false, snapshot = it.snapshot?.copy(exactBytes = false)) }; onRejected?.invoke() } }
    }
    var onRetryPage: (() -> Unit)? = null
    fun retryPage() {
        reload()
        if (state.value.storageError) scope.launch { flush() }
        onRetryPage?.invoke()
    }
    fun observationFailed(){update{it.copy(error=true)}}
    fun refreshFailed() { update { it.copy(error = true, ready = false) } }
    private var hintJob: Job? = null
    /**
     * A selection the page couldn't take is never a page failure: [hint] shows for about
     * four seconds, and null (the selection collapsed before Comment) only ends the request.
     * Each hint is a new revision, so the same hint again restarts its time and is spoken again.
     */
    fun selectionHint(request: DocumentPageRequest, hint: DocumentSelectionHint?) {
        if (pending != request) return
        pending = null
        if (hint == null) return
        showHint(hint)
    }
    private fun showHint(hint: DocumentSelectionHint) {
        hintJob?.cancel()
        update { it.copy(selectionHint = hint, selectionHintRevision = it.selectionHintRevision + 1) }
        hintJob = scope.launch { delay(4_000); update { it.copy(selectionHint = null) } }
    }
    fun commentMode(value: Boolean) {
        if (state.value.commentMode == value) return
        pending = null; latestRequest = null; requestJob?.cancel()
        update { it.copy(commentMode = value, enabled = it.reviewAvailable && value, selectionHint = null,
            mark = it.reviewAvailable && value && documentMarksByDefault(it.device.document.kind, it.source),
            rail = if (value) true else it.rail, sheet = DocumentReviewSheet.None) }
    }
    // Retained command entry point: Mark now switches comment mode.
    fun toggleMark() = commentMode(!state.value.commentMode)
    fun toggleElementMark() {
        if (!state.value.enabled || !documentMarksOnRequest(state.value.device.document.kind, state.value.source)) return
        pending = null; latestRequest = null; requestJob?.cancel()
        update { it.copy(mark = !it.mark) }
    }
    fun disarmElementMark(): Boolean {
        if (!state.value.elementMarkArmed) return false
        toggleElementMark()
        return true
    }
    fun toggleSource() { update { it.copy(source = !it.source, mark = it.enabled && documentMarksByDefault(it.device.document.kind, !it.source), sourceFallback = false) } }
    /** Never a dead end: a rendered selection without a source position opens the source there. */
    private suspend fun fallBackToSource(range: DocumentSourceRange?, request: DocumentPageRequest) {
        if (!state.value.enabled || state.value.device.document.kind != "markdown") return
        val snapshot = state.value.snapshot
        val anchor = if (range == null || snapshot == null) null else try {
            withContext(worker) {
                // The parent range of a block without its own lines ends one past a final newline.
                documentClampedRange(range, documentLineCount(snapshot.bytes))?.let { SharedDocumentReview.lines(snapshot.identity, snapshot.bytes, it) }
            }
        } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
        if (latestRequest != request) return
        update { it.copy(source = true, mark = false, sourceFallback = true) }
        if (anchor != null) compose(anchor)
    }
    /** The page could not report the rendered selection at all; show the source instead. */
    fun renderedSelectionUnavailable(request: DocumentPageRequest) {
        if (pending != request) return
        pending = null
        mutation(displayChanges = false) { fallBackToSource(null, request) }
    }
    fun toggleRail() { update { it.copy(rail = !it.rail) } }
    fun dismissRefusal() { update { it.copy(deliveryRefusal = null, error = if (it.deliveryRefusal != null && !it.storageError && !it.saveTooLarge && !it.retryRefused && it.pendingDelivery == null) false else it.error,
        deliveryError = if (it.deliveryRefusal != null && it.pendingDelivery == null && !it.retryRefused) false else it.deliveryError) } }
    fun sheet(value: DocumentReviewSheet) { if (state.value.reviewAvailable && (value==DocumentReviewSheet.None || value==DocumentReviewSheet.Comments || !state.value.enabled || state.value.composer==null)) update { it.copy(sheet = value) } }
    fun agent(id: String) { if (state.value.agents.any { it.id == id }) update { it.copy(agentId = id, sheet = DocumentReviewSheet.None) } }
    private var compact = true
    fun layout(wide: Boolean) {
        if (compact == !wide) return
        compact = !wide
        if (wide && state.value.enabled && state.value.sheet == DocumentReviewSheet.Comments)
            update { it.copy(sheet = DocumentReviewSheet.None, rail = true) }
    }
    /** Page markers reveal one list: the rail on wide layouts, the sheet on phones. */
    fun reveal(comment: ChangesetComment) {
        val s = state.value
        if (comment.id !in s.numbers && comment.id != s.composer?.id) return
        update { it.copy(focus = comment, revealRevision = it.revealRevision + 1, rail = it.rail || !compact,
            sheet = if (compact && it.enabled && it.composer == null) DocumentReviewSheet.Comments else DocumentReviewSheet.None) }
    }
    fun focus(comment: ChangesetComment) {
        if (comment.id in state.value.numbers) update { it.copy(focus = comment, sheet = DocumentReviewSheet.None) }
    }
    fun back(): Boolean = when (documentReviewBack(state.value.enabled && state.value.composer != null, state.value.sheet, state.value.elementMarkArmed)) {
        DocumentReviewBack.Composer -> { cancelComment(); true }
        DocumentReviewBack.Sheet -> { update { it.copy(sheet = DocumentReviewSheet.None) }; true }
        DocumentReviewBack.Mark -> disarmElementMark()
        DocumentReviewBack.Document -> false
    }
    fun editComment(text: String) {
        if (!state.value.enabled || text.encodeToByteArray().size > 16384) return
        // Accept typing before a mode toggle, even if another operation holds the lock.
        // A canceled/replaced composer must still never receive that queued text.
        val composerId: String = state.value.composer?.id ?: return
        mutation(displayChanges = false, debounce = true) {
            if (state.value.composer?.id == composerId)
                update { s -> s.copy(device = s.device.copy(composer = s.composer?.copy(text = text))) }
        }
    }
    fun overall(text: String) { if (text.encodeToByteArray().size <= 16384) update { it.copy(summary = text, summaryEdited = true) } }
    fun cancelComment() = mutation(displayChanges = false) { update { it.copy(device = it.device.copy(composer = null)) } }
    fun addComment() = mutation {
        val s = state.value
        val comment = s.composer?.takeIf { s.enabled && s.ready && it.text.isNotBlank() && it.placement != "noLongerOnPage" } ?: return@mutation
        try {
            val next = s.device.copy(comments = s.device.comments + comment, composer = null)
            withContext(worker) {
                SharedDocumentReview.encodeDrafts(next)
                SharedDocumentReview.merge(next, projectedSaved(s), s.savedStatus)
            }
            try {
                withContext(worker) {
                    // Offline drafting bounds the known local review. Unknown
                    // host history is checked again on the first cumulative save.
                    SharedDocumentReview.prepareSave(next, projectedSaved(s), if(s.savedStatus == "notLoaded") "none" else s.savedStatus,
                        provisionalTime(s))
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { update { it.copy(saveTooLarge = true, error = true) }; return@mutation }
            update { it.copy(device = next, error = false, saveTooLarge = false) }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { update { it.copy(error = true) } }
    }
    fun remove(id: String) = mutation {
        val s = state.value
        if (s.reviewAvailable && !s.busy && s.device.comments.any { it.id == id })
            update { it.copy(device = it.device.copy(comments = it.device.comments.filterNot { c -> c.id == id }), error = false, saveTooLarge = false) }
    }
    fun lines(range: DocumentSourceRange, generation: Long) = mutation {
        val s = state.value
        val snapshot = s.snapshot ?: return@mutation
        if (!s.enabled || !s.ready || generation != s.generation) return@mutation
        try {
            // A tap below the last line used to ask for one past it (line 20 of a 19-line file),
            // which the core refused and the page showed as unreadable (peer r7 R-13 on iOS).
            val anchor = withContext(worker) {
                documentClampedRange(range, documentLineCount(snapshot.bytes))?.let { SharedDocumentReview.lines(snapshot.identity, snapshot.bytes, it) }
            } ?: return@mutation
            if (generation == state.value.generation) compose(anchor)
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            if (generation != state.value.generation) return@mutation
            val quoted = documentClampedRange(range, documentLineCount(snapshot.bytes))?.let { documentLineBytes(snapshot.bytes, it) } ?: 0L
            showHint(if (quoted > QUOTE_BYTES) DocumentSelectionHint.TooLong else DocumentSelectionHint.Refused)
        }
    }
    private suspend fun compose(anchor: ChangesetAnchor, stillCurrent: () -> Boolean = { true }): Boolean {
        // A full review can't take another comment; the page still reads (peer r7 R-13).
        if (state.value.composer == null && state.value.comments.size >= SharedDocumentReview.MAX_COMMENTS) { showHint(DocumentSelectionHint.SaveLimit); return false }
        val previous = state.value.composer?.takeIf { it.text.isNotBlank() }
        val next = state.value.device.copy(composer = previous?.copy(anchor = anchor, placement = "onPage")
            ?: ChangesetComment(UUID.randomUUID().toString(), anchor, ""))
        try { withContext(worker) { SharedDocumentReview.encodeDrafts(next) } }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (stillCurrent()) showHint(DocumentSelectionHint.SaveLimit); return false }
        if (!stillCurrent()) return false
        update { it.copy(device = next, sheet = DocumentReviewSheet.None, selectionHint = null) }
        return true
    }
    fun request(type: String, gesture: Boolean): DocumentPageRequest? {
        val s = state.value
        if (!s.enabled || !s.ready || !gesture || type == "element" && !s.mark) return null
        return DocumentPageRequest(UUID.randomUUID().toString(), s.generation, type, gesture).also { pending = it; latestRequest = it }
    }
    fun page(bytes: ByteArray, request: DocumentPageRequest, mainFrame: Boolean, ownOrigin: Boolean,
        onComposed: (ChangesetAnchor) -> Unit = {}) {
        if (pending != request || !documentPageAllowed(request, state.value.generation, mainFrame, ownOrigin,
                state.value.enabled, state.value.ready, state.value.mark)) return
        pending = null
        requestJob = scope.launch { lock.withLock {
            try {
                val snapshot = state.value.snapshot ?: return@withLock
                val anchor = withContext(worker) {
                    val message = SharedDocumentReview.pageMessage(bytes, request.id)
                    if (message.type == "noTarget") {
                        require(request.type == "element")
                        return@withContext null
                    }
                    require(message.type == request.type)
                    if (snapshot.identity.kind == "markdown") {
                        val element = requireNotNull(message.element)
                        val trusted = snapshot.elements.firstOrNull { it.locator == element.locator && it.tag == element.tag }
                        refusing { SharedDocumentReview.element(snapshot.identity, element.copy(source = trusted?.source, headingPath = trusted?.headingPath, src = trusted?.src ?: element.src, alt = trusted?.alt ?: element.alt)) }
                    } else refusing {
                        val compact = message.copy(blocks = message.blocks?.map { block ->
                            block.copy(text = ChangesetBytes(block.text.bytes, ""))
                        })
                        SharedDocumentReview.pageAnchor(compact, snapshot.identity, if (snapshot.identity.address == null) snapshot.bytes else null)
                    }
                }
                if (anchor != null && latestRequest == request && documentPageAllowed(request, state.value.generation, mainFrame, ownOrigin, state.value.enabled, state.value.ready, state.value.mark)) {
                    val accepted = compose(anchor) { latestRequest == request && documentPageAllowed(request, state.value.generation, mainFrame, ownOrigin, state.value.enabled, state.value.ready, state.value.mark) }
                    if (accepted) {
                        onComposed(anchor)
                        if (request.type == "element" && documentMarksOnRequest(state.value.device.document.kind, state.value.source))
                            update { it.copy(mark = false) }
                    }
                    persist()
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            // The core refused a well-formed selection or element: it can't take a comment, and the
            // page still reads. A malformed observation is the page misbehaving, and still an error.
            catch (_: CoreRefusal) { if (latestRequest == request) showHint(DocumentSelectionHint.Refused) }
            catch (_: Exception) { if (latestRequest == request) update { it.copy(error = true) } }
        } }
    }
    fun renderedSelection(bytes: ByteArray, request: DocumentPageRequest, ownOrigin: Boolean,
        onComposed: (ChangesetAnchor) -> Unit = {}) {
        if (pending != request || !documentPageAllowed(request, state.value.generation, true, ownOrigin,
                state.value.enabled, state.value.ready, state.value.mark)) return
        pending = null
        mutation {
            try {
                val snapshot = state.value.snapshot ?: return@mutation
                val anchor = withContext(worker) {
                    val message = SharedDocumentReview.pageMessage(bytes, request.id)
                    require(message.type == "selection" && message.blocks?.map { it.text } == snapshot.blocks.map { it.text })
                    SharedDocumentReview.selection(snapshot.identity, snapshot.blocks, requireNotNull(message.selection), snapshot.bytes)
                }
                if (latestRequest == request && documentPageAllowed(request, state.value.generation, true, ownOrigin, state.value.enabled, state.value.ready, state.value.mark)) {
                    val accepted = compose(anchor) {
                        latestRequest == request && documentPageAllowed(request, state.value.generation, true, ownOrigin,
                            state.value.enabled, state.value.ready, state.value.mark)
                    }
                    if (accepted) onComposed(anchor)
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                // The rendered words have no exact source position: comment on their source lines.
                val blocks = state.value.snapshot?.blocks.orEmpty()
                val range = try { withContext(worker) { documentSelectionSourceRange(bytes, request.id, blocks) } }
                    catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { null }
                fallBackToSource(range, request)
            }
        }
    }

    // Passive Copy sizing must neither clear Send's size failure nor publish a new error.
    suspend fun submission(copy: Boolean = false, reportErrors: Boolean = true): DocumentSubmission? = lock.withLock {
        if (!state.value.hasSendContent || state.value.snapshot?.exactBytes != true || !sourceAvailable()) return@withLock null
        val s = state.value
        if (!s.hasSendContent || !s.reviewAvailable || !s.ready || s.busy || s.unconfirmed || s.savedStatus == "notLoaded" || s.snapshot?.exactBytes != true) return@withLock null
        var checkingSaveLimit = false
        try {
            val prepared = withContext(worker) {
                val prior = s.saved?.review?.savedAt?.let(Instant::parse)
                val now = Instant.now().truncatedTo(ChronoUnit.MILLIS)
                val time = if (prior != null && !now.isAfter(prior)) prior.plusMillis(1) else now
                val snapshot = requireNotNull(s.snapshot)
                val projected = s.saved?.let { saved -> saved.copy(review = saved.review.copy(comments =
                    SharedDocumentReview.reanchorComments(saved.review.comments,snapshot.identity,snapshot.bytes,snapshot.blocks,snapshot.elements))) }
                val recipient = if(copy) null else s.agents.firstOrNull { it.id == s.agentId }?.title
                SharedDocumentReview.merge(s.device, projected, s.savedStatus)
                SharedDocumentReview.prepareSave(s.device.copy(comments = emptyList(), composer = null),
                    savedStatus = "none", savedAt = time.toString(), recipient = recipient)
                checkingSaveLimit = true
                val document = SharedDocumentReview.prepareSave(s.device, projected, s.savedStatus, time.toString(), recipient, documentReviewNote(s.summary))
                checkingSaveLimit = false
                val plan = SharedDocumentReview.write(document, requireNotNull(s.snapshot).bytes, "preview", s.saved)
                DocumentSubmission(UUID.randomUUID().toString(), document, if(copy) null else s.agentId,
                    SharedDocumentReview.preview(document), SharedDocumentReview.pointer("/<host-temp>/tessera-review-<uid>/<review-bundle>/${plan.filename}"),
                    s.device.comments.map { it.id }.toSet(), s.saved, snapshot.bytes.copyOf(), s.device.comments, s.generation)
            }
            if (reportErrors) update { it.copy(saveTooLarge = false, error = it.deliveryError && !it.stale) }
            prepared
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (reportErrors) update { it.copy(error = true, saveTooLarge = checkingSaveLimit) }; null }
    }
    private suspend fun accept(record: DocumentDeliveryRecord) {
        val before = state.value
        val recovery = before.pendingDelivery ?: record
        val sent = before.saved?.review?.takeIf { it.savedAt == record.savedAt }
        update { it.copy(device = it.device.copy(comments = it.device.comments.filterNot { c -> c.id in record.commentIds }), pendingDelivery = null,
            sheet = DocumentReviewSheet.None, deliveryError = false, error = false, retryRefused = false, deliveryRefusal = null).clearingNote(sent) }
        if (!persist()) {
            update { it.copy(device = before.device, pendingDelivery = recovery, summary = before.summary, summaryEdited = before.summaryEdited) }
        }
        merge()
    }
    /**
     * Each review has its own note: once it has gone out, the next review starts
     * empty. A note edited after that review was prepared is the next review's.
     */
    private fun DocumentReviewState.clearingNote(sent: DocumentReviewDocument?): DocumentReviewState =
        if (sent != null && documentReviewNote(summary) == documentReviewNote(sent.summary)) copy(summary = null, summaryEdited = false) else this
    /** The user supplies positive delivery evidence; absence in a partial history never proves refusal. */
    fun itArrived() { launchTracked(mutations) { withContext(NonCancellable) { lock.withLock {
        val record = state.value.pendingDelivery ?: return@withLock
        accept(record); load()
    } } } }
    fun reconcileDelivery() { if(state.value.pendingDelivery==null || state.value.busy || !state.value.reviewAvailable) return
        launchTracked(mutations) { withContext(NonCancellable) { lock.withLock {
        val record = state.value.pendingDelivery ?: return@withLock
        if (active && !closing && reconcile(record)) { accept(record); load() }
    } } } }
    private suspend fun sendRecord(record: DocumentDeliveryRecord): ChangesetReviewDelivery {
        return try {
            submitPending?.invoke(record) { outgoingId ->
                update { it.copy(pendingDelivery = record.copy(outgoingId = outgoingId)) }
                check(persist()) // must be durable before the presenter can type
            } ?: send(record.recipient, record.pointer)
        } catch (_: Exception) { ChangesetReviewDelivery.Unconfirmed }
    }
    private suspend fun settle(record: DocumentDeliveryRecord, result: ChangesetReviewDelivery, retry: Boolean = false) {
        when (result) {
            ChangesetReviewDelivery.Delivered -> accept(record)
            ChangesetReviewDelivery.NotDelivered -> {
                // The review is saved on the host; say so, with its path and why it wasn't typed.
                val refusal = ReviewRefusal(ReviewRefusalReason.NotSent, reviewPointerPath(record.pointer),
                    runCatching { refusalDetail(record.recipient) }.getOrNull())
                update { it.copy(pendingDelivery = if (retry) record else null, error = true, deliveryError = true, retryRefused = retry, deliveryRefusal = refusal) }
                if (!persist()) update { it.copy(pendingDelivery = record) }
            }
            ChangesetReviewDelivery.Unconfirmed -> update { it.copy(error = true, deliveryError = true, retryRefused = false) }
        }
    }
    /** One explicit recovery tap sends the same pointer once; concurrent taps are fenced. */
    fun sendAgain() {
        if (closing || state.value.busy || state.value.pendingDelivery == null) return
        update { it.copy(busy = true, retryRefused = false) }
        launchTracked(mutations) { withContext(NonCancellable) { lock.withLock {
            try {
                val record = state.value.pendingDelivery ?: return@withLock
                if (!persist()) return@withLock
                if (reconcile(record)) accept(record)
                else settle(record, sendRecord(record), retry = true)
                load()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { update { it.copy(error = true, deliveryError = true) } }
            finally { update { it.copy(busy = false) } }
        } } }
    }
    /** Entire write/admission/settlement survives leaving the screen after acceptance. */
    suspend fun deliver(submission: DocumentSubmission, copy: (suspend (String) -> Unit)? = null): ChangesetReviewDelivery =
        withContext(NonCancellable) { lock.withLock {
            if (closing) return@withLock ChangesetReviewDelivery.NotDelivered
            if (submission.id in delivered) return@withLock ChangesetReviewDelivery.Delivered
            if (submission.id in invalidated) return@withLock ChangesetReviewDelivery.NotDelivered
            if (state.value.snapshot?.exactBytes != true || !sourceAvailable()) return@withLock ChangesetReviewDelivery.NotDelivered
            val s = state.value
            if (!s.hasSendContent || !s.ready || s.snapshot?.exactBytes != true || submission.generation != s.generation || storageBlocked || !s.reviewAvailable || s.busy || s.unconfirmed || submission.document.document != s.device.document ||
                submission.drafts != s.device.comments || (submission.base != s.saved && written[submission.id]?.second != s.saved) ||
                documentReviewNote(submission.document.summary) != documentReviewNote(s.summary) ||
                (copy == null && s.agents.none { it.id == submission.recipient })) {
                if (copy == null && (!s.reviewAvailable || s.agents.none { it.id == submission.recipient }))
                    update { it.copy(deliveryRefusal = ReviewRefusal(ReviewRefusalReason.AgentUnavailable)) }
                return@withLock ChangesetReviewDelivery.NotDelivered
            }
            update { it.copy(busy = true, error = false, deliveryError = false, stale = false, deliveryRefusal = null) }
            try {
                val savedPair = written[submission.id] ?: withContext(worker) {
                    val plan = SharedDocumentReview.write(submission.document, submission.contents, UUID.randomUUID().toString(), submission.base)
                    val result = exec.run(SharedDocumentReview.portableCommand(plan.shell),4096,requireNotNull(plan.stdin)) ?: error("offline")
                    require(!result.capped)
                    if (result.exitStatus == 3) throw StaleDocumentBase()
                    val path = SharedDocumentReview.receipt(result.stdout,result.exitStatus ?: -1,plan.filename)
                    SharedDocumentReview.pointer(path) to DocumentReviewSavedReview(submission.document,path.substringBeforeLast('/'))
                }.also { written[submission.id] = it }
                val (pointer, saved) = savedPair
                if (!state.value.reviewAvailable) {
                    update { it.copy(deliveryRefusal = ReviewRefusal(ReviewRefusalReason.AgentUnavailable, reviewPointerPath(pointer))) }
                    load(); return@withLock ChangesetReviewDelivery.NotDelivered
                }
                if (copy != null) {
                    // The drafts leave durably before the pointer reaches the clipboard, as on iOS:
                    // a copied comment must not come back as a draft and be sent again.
                    val before = state.value
                    update { it.copy(saved = saved, savedStatus = "loaded", device = it.device.copy(comments = it.device.comments.filterNot { c -> c.id in submission.draftIds }), sheet = DocumentReviewSheet.None, retryRefused = false).clearingNote(submission.document) }
                    if (!persist()) {
                        update { it.copy(device = before.device, sheet = before.sheet, summary = before.summary, summaryEdited = before.summaryEdited) }
                        merge(); load(); return@withLock ChangesetReviewDelivery.NotDelivered
                    }
                    copy(pointer)
                    merge(); delivered += submission.id; load()
                    ChangesetReviewDelivery.Delivered
                } else {
                    val record = DocumentDeliveryRecord(submission.id, requireNotNull(submission.recipient),pointer,submission.document.savedAt,submission.draftIds,recipientName = submission.document.recipient ?: requireNotNull(submission.recipient))
                    update { it.copy(saved = saved, savedStatus = "loaded", pendingDelivery = record) }
                    if (!persist()) return@withLock ChangesetReviewDelivery.Unconfirmed
                    val result = sendRecord(record)
                    settle(record,result)
                    if(result == ChangesetReviewDelivery.Delivered) delivered += submission.id
                    load()
                    result
                }
            } catch (_: StaleDocumentBase) {
                written.remove(submission.id)
                invalidated += submission.id
                update { it.copy(stale = true, deliveryError = true) }
                load() // keep drafts, rebuild the cumulative document only on a new user submission
                ChangesetReviewDelivery.NotDelivered
            } catch (_: Exception) {
                update { it.copy(error = true, deliveryError = true,
                    deliveryRefusal = if (it.pendingDelivery == null) ReviewRefusal(ReviewRefusalReason.HostWriteFailed) else it.deliveryRefusal) }
                if(state.value.pendingDelivery != null) ChangesetReviewDelivery.Unconfirmed else ChangesetReviewDelivery.NotDelivered
            } finally { update { it.copy(busy = false) } }
        } }
    private class StaleDocumentBase : Exception()
    private class CoreRefusal(cause: Exception) : Exception(cause)
    private inline fun <T> refusing(block: () -> T): T =
        try { block() } catch (cancelled: CancellationException) { throw cancelled } catch (e: Exception) { throw CoreRefusal(e) }
}

/** The core's quote limit for one comment (DocumentReviewLimits.quoteBytes on iOS). */
private const val QUOTE_BYTES = 16_384L
