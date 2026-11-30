package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.*
import com.bambouville.tessera.files.*
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DocumentReviewControllerTest {
    @Before fun nativeCore(){assumeTrue("host JNI shared core required",CoreBridge.inspect() is CoreBridgeState.Ready)}
    private val bytes="one\ntwo\nthree\n".encodeToByteArray()
    private fun identity(content:ByteArray=bytes)=SharedDocumentReview.identity(path=ChangesetBytes("/plan.txt"),kind="text",contents=content)
    private fun initial():DocumentReviewDeviceDrafts {
        val doc=identity();val anchor=SharedDocumentReview.lines(doc,bytes,DocumentSourceRange(2,2))
        return DocumentReviewDeviceDrafts(host="h",document=doc,comments=listOf(ChangesetComment("c",anchor,"keep this")))
    }
    private fun TestScope.controller(exec:DocumentReviewExec=DocumentCannedExec(),send:suspend(String,String)->ChangesetReviewDelivery={_,_->ChangesetReviewDelivery.Delivered}) =
        DocumentReviewController(initial(),backgroundScope,exec,send=send,worker=StandardTestDispatcher(testScheduler))
    private suspend fun TestScope.ready(controller:DocumentReviewController){
        controller.commentMode(true);controller.agentCenter(true,listOf(ChangesetAgentChoice("a","lead","h","/",false)))
        controller.refresh(DocumentReviewSnapshot(identity(),bytes));runCurrent()
    }
    @Test fun commentModeDisarmsRequestsHidesPinsAndKeepsDraftsAcrossTabSwitches()=runTest {
        val raw="<p>hello</p><svg id='chart'></svg>".encodeToByteArray()
        val doc=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val block: DocumentRenderedBlock = DocumentRenderedBlock("p",ChangesetBytes("hello"))
        val anchor: ChangesetAnchor = SharedDocumentReview.selection(doc,listOf(block),DocumentTextSelection(DocumentSelectionPoint("p",0),DocumentSelectionPoint("p",5)))
        val drafts: DocumentReviewDeviceDrafts = DocumentReviewDeviceDrafts(host="h",document=doc,comments=listOf(ChangesetComment("saved",anchor,"keep this")))
        val c=DocumentReviewController(drafts,backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(doc,raw,listOf(block)));runCurrent()
        val comments: List<ChangesetComment> = c.state.value.comments
        assertEquals(1,comments.size)
        assertFalse(c.state.value.enabled);assertNull(c.request("selection",true));assertNull(c.request("element",true))
        c.toggleElementMark();assertFalse(c.state.value.mark)
        c.commentMode(true);assertTrue(c.state.value.enabled);assertFalse(c.state.value.mark)
        assertNotNull(c.request("selection",true));assertNull(c.request("element",true))
        c.toggleElementMark();assertTrue(c.state.value.mark)
        c.toggleElementMark();assertFalse(c.state.value.mark)
        c.toggleElementMark()
        assertNotNull(c.request("selection",true));assertNotNull(c.request("element",true))
        c.visible(false);c.visible(true);runCurrent()
        assertTrue(c.state.value.commentMode);assertFalse(c.state.value.mark)
        c.commentMode(false);runCurrent()
        assertFalse(c.state.value.mark);assertFalse(c.state.value.enabled);assertEquals(comments,c.state.value.comments)
        assertNull(c.request("selection",true));assertNull(c.request("element",true))
        c.commentMode(true);c.toggleSource();assertFalse(c.state.value.mark);assertTrue(c.state.value.enabled)
        c.toggleElementMark();assertFalse(c.state.value.mark)
        c.toggleSource();assertFalse(c.state.value.mark)
        c.toggleElementMark();assertTrue(c.state.value.mark)
        c.agentCenter(true,emptyList());assertFalse(c.state.value.mark)
    }
    @Test fun markdownKeepsDefaultMarksAndIgnoresElementRequests()=runTest {
        val raw="# plan\n".encodeToByteArray()
        val doc=SharedDocumentReview.identity(path=ChangesetBytes("/plan.md"),kind="markdown",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=doc),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());runCurrent()
        assertTrue(c.state.value.mark)
        c.toggleElementMark();assertTrue(c.state.value.mark);assertFalse(c.back())
        c.navigating();assertTrue(c.state.value.mark)
        c.reload();assertTrue(c.state.value.mark)
        c.toggleSource();assertFalse(c.state.value.mark)
        c.toggleElementMark();assertFalse(c.state.value.mark)
        c.toggleSource();assertTrue(c.state.value.mark)
        c.commentMode(false);assertFalse(c.state.value.mark)
        c.commentMode(true);assertTrue(c.state.value.mark)
    }
    @Test fun htmlNavigationReloadAndBackDisarmElementRequests()=runTest {
        val raw="<p>hello</p>".encodeToByteArray()
        val doc=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=doc),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(doc,raw));runCurrent()
        c.toggleElementMark();assertTrue(c.state.value.mark)
        val generation=c.state.value.generation
        assertEquals(generation+1,c.navigating());assertFalse(c.state.value.mark)
        c.toggleElementMark();c.reload();assertFalse(c.state.value.mark);runCurrent()
        c.toggleElementMark();c.retryPage();assertFalse(c.state.value.mark);runCurrent()
        c.toggleElementMark();c.sheet(DocumentReviewSheet.Comments)
        assertTrue(c.back());assertEquals(DocumentReviewSheet.None,c.state.value.sheet);assertTrue(c.state.value.mark)
        assertTrue(c.back());assertFalse(c.state.value.mark);assertFalse(c.back())
        assertTrue(c.state.value.commentMode);assertTrue(c.state.value.enabled)
    }
    @Test fun malformedHtmlElementObservationKeepsTheRequestArmed()=runTest {
        val raw="<p>hello</p>".encodeToByteArray()
        val doc=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=doc),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(doc,raw));runCurrent()
        c.toggleElementMark()
        val request=requireNotNull(c.request("element",true))
        c.page("{}".encodeToByteArray(),request,true,true);runCurrent()
        assertTrue(c.state.value.error);assertTrue(c.state.value.mark);assertNull(c.state.value.composer)
    }
    /** A gutter tap below a final newline asked for one line past the file; the core refused it as an unreadable page. */
    @Test fun aLineRangePastTheEndCommentsOnTheLastLineAndARefusalOnlyHints()=runTest {
        val c=controller();ready(c)
        c.lines(DocumentSourceRange(4,4),c.state.value.generation);runCurrent()
        assertFalse(c.state.value.error);assertNull(c.state.value.selectionHint)
        assertEquals(3L,c.state.value.composer?.anchor?.startLine);assertEquals(3L,c.state.value.composer?.anchor?.endLine)
        assertEquals(3L,documentLineCount(bytes));assertEquals(2L,documentLineCount("a\nb".encodeToByteArray()));assertEquals(0L,documentLineCount(ByteArray(0)))
        assertEquals(DocumentSourceRange(2,3),documentClampedRange(DocumentSourceRange(2,9),3));assertNull(documentClampedRange(DocumentSourceRange(1,1),0))
        assertEquals(3L,documentLineBytes("ab\ncd\n".encodeToByteArray(),DocumentSourceRange(2,2)));assertEquals(6L,documentLineBytes("ab\ncd\n".encodeToByteArray(),DocumentSourceRange(1,2)))
        // A well-formed page selection the core refuses (page anchors are for HTML; this is a text file) is a hint too.
        val request=requireNotNull(c.request("selection",true))
        c.page("""{"version":1,"type":"selection","requestID":"${request.id}","blocks":[{"id":"p","text":{"bytes":"b25l"}}],"selection":{"start":{"blockID":"p","offset":0},"end":{"blockID":"p","offset":3}},"quote":"one"}""".encodeToByteArray(),request,true,true);runCurrent()
        assertFalse(c.state.value.error);assertEquals(DocumentSelectionHint.Refused,c.state.value.selectionHint)
        // Over the quote limit the core still refuses: the too-long hint, never an unreadable page.
        val long=("x".repeat(20_000)+"\n").encodeToByteArray()
        val doc=SharedDocumentReview.identity(path=ChangesetBytes("/long.txt"),kind="text",contents=long)
        val d=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=doc),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        d.commentMode(true);d.agentCenter(true,emptyList());d.refresh(DocumentReviewSnapshot(doc,long));runCurrent()
        d.lines(DocumentSourceRange(1,1),d.state.value.generation);runCurrent()
        assertFalse(d.state.value.error);assertNull(d.state.value.composer);assertEquals(DocumentSelectionHint.TooLong,d.state.value.selectionHint)
        assertEquals(20_001L,documentLineBytes(long,DocumentSourceRange(1,1)))
        assertNotEquals(DocumentChromeProblem.Unreadable,documentChromeProblem(d.state.value))
    }
    @Test fun modeOffKeepsMergedCommentsAndComposerAndCanSaveTheFullReview()=runTest {
        val exec: DocumentCannedExec = DocumentCannedExec()
        val local: DocumentReviewDeviceDrafts = initial()
        val hostDrafts: DocumentReviewDeviceDrafts = local.copy(comments=local.comments.map { it.copy(id="host",text="Earlier comment body") })
        val review: DocumentReviewDocument = SharedDocumentReview.prepareSave(hostDrafts,savedStatus="none",savedAt="2026-11-15T10:00:00Z")
        exec.saved=documentHarnessSavedReview(review,bytes)
        var persisted: DocumentReviewDeviceDrafts? = null
        val c: DocumentReviewController = DocumentReviewController(local,backgroundScope,exec,save={d,_->persisted=d},worker=StandardTestDispatcher(testScheduler))
        ready(c);c.lines(DocumentSourceRange(3,3),c.state.value.generation);runCurrent()
        c.editComment("unfinished");runCurrent()
        val drafts: DocumentReviewDeviceDrafts = c.state.value.device
        val displayed: List<ChangesetComment> = c.state.value.comments
        for (mode: Boolean in listOf(false,true,false)) {
            c.commentMode(mode);runCurrent();c.flush()
            assertEquals(drafts,c.state.value.device);assertEquals(drafts,persisted)
            assertEquals(displayed,c.state.value.comments)
            assertEquals(listOf("c"),c.state.value.ordered.map { it.id })
            assertEquals(mapOf("c" to 1),c.state.value.numbers)
            assertEquals(listOf("host"),c.state.value.earlier.map { it.id })
            assertEquals(1,c.state.value.device.comments.size)
        }
        c.sheet(DocumentReviewSheet.Comments)
        assertEquals(DocumentReviewSheet.Comments,c.state.value.sheet)
        c.layout(true);assertEquals(DocumentReviewSheet.Comments,c.state.value.sheet)
        c.sheet(DocumentReviewSheet.Send);assertEquals(DocumentReviewSheet.Send,c.state.value.sheet)
        c.overall("Current copy note")
        val submission: DocumentSubmission = requireNotNull(c.submission(copy=true))
        assertEquals(setOf("c","host"),submission.document.comments.map { it.id }.toSet())
        assertTrue(submission.json.contains("keep this"))
        assertFalse(submission.json.contains("Earlier comment body"))
        assertEquals(ChangesetReviewDelivery.Delivered,c.deliver(submission) { pointer ->
            assertTrue(pointer.contains("/comments.json"))
        })
        val agentRecord = requireNotNull(exec.input).decodeToString().lineSequence().elementAt(1)
        val agentReview = SharedDocumentReview.decodeDocument(java.util.Base64.getDecoder().decode(agentRecord))
        assertEquals(listOf("c"),agentReview.comments.map { it.id })
        assertEquals("Current copy note",agentReview.summary)
        assertNull(c.state.value.summary)
        assertEquals(drafts.composer,c.state.value.composer)
        assertEquals(2,c.state.value.comments.size);assertTrue(c.state.value.device.comments.isEmpty())
        assertTrue(c.state.value.ordered.isEmpty());assertTrue(c.state.value.numbers.isEmpty())
        assertEquals(setOf("c","host"),c.state.value.earlier.map { it.id }.toSet())
        assertEquals(c.state.value.device,persisted)
    }
    @Test fun initialConsumersAndOverlappingRefreshesShareOneSavedReviewLoad()=runTest {
        val finish: CompletableDeferred<Unit> = CompletableDeferred()
        val canned: DocumentCannedExec = DocumentCannedExec()
        val exec: DocumentReviewExec = DocumentReviewExec { command,maximum,stdin ->
            finish.await();canned.run(command,maximum,stdin)
        }
        val c: DocumentReviewController = controller(exec)
        c.agentCenter(true,emptyList());c.ensureSavedLoaded();c.commentMode(true)
        c.agentCenter(true,listOf(ChangesetAgentChoice("a","lead","h","/",false)))
        c.refresh(DocumentReviewSnapshot(identity(),bytes));c.reload();c.reload();runCurrent()
        c.commentMode(false);c.commentMode(true);c.ensureSavedLoaded()
        finish.complete(Unit);runCurrent()
        assertEquals(1,canned.loads)
        c.ensureSavedLoaded();c.commentMode(false);c.commentMode(true)
        c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(identity(),bytes));runCurrent()
        assertEquals(1,canned.loads)
        c.routeChanged("existing");runCurrent();assertEquals(1,canned.loads)
        c.reload();c.reload();runCurrent();assertEquals(2,canned.loads)
        c.routeChanged(null);c.routeChanged("reconnected");runCurrent();assertEquals(3,canned.loads)
    }
    @Test fun typingAndPersistenceProceedWhileReconnectReadIsSuspended() = runTest {
        val entered = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        val canned = DocumentCannedExec()
        val exec = DocumentReviewExec { command, maximum, stdin ->
            if (canned.loads != 0) { entered.complete(Unit); finish.await() }
            canned.run(command, maximum, stdin)
        }
        var persisted: DocumentReviewDeviceDrafts? = null
        val c = DocumentReviewController(initial(), backgroundScope, exec,
            save = { drafts, _ -> persisted = drafts }, worker = StandardTestDispatcher(testScheduler))
        ready(c)
        c.lines(DocumentSourceRange(1, 1), c.state.value.generation); runCurrent()
        c.routeChanged("initial")
        c.routeChanged("reconnect")
        entered.await()
        c.editComment("typed during reconnect"); runCurrent()
        assertEquals("typed during reconnect", c.state.value.composer?.text)
        advanceTimeBy(201); runCurrent()
        assertEquals("typed during reconnect", persisted?.composer?.text)
        assertTrue(c.state.value.loading)
        finish.complete(Unit); runCurrent()
        assertEquals("typed during reconnect", c.state.value.composer?.text)
        assertFalse(c.state.value.loading)
    }
    @Test fun visibilityLoadSatisfiesTheLaterLayoutInitialConsumer()=runTest {
        val exec: DocumentCannedExec = DocumentCannedExec()
        val c: DocumentReviewController = controller(exec)
        c.visible(false);c.agentCenter(true,emptyList());runCurrent();assertEquals(0,exec.loads)
        c.visible(true);runCurrent();assertEquals(1,exec.loads)
        c.ensureSavedLoaded();c.commentMode(true);runCurrent();assertEquals(1,exec.loads)
    }
    @Test fun acceptedTypingSurvivesTurningModeOffBeforeTheMutationRuns()=runTest {
        val c: DocumentReviewController = controller();ready(c)
        c.lines(DocumentSourceRange(1,1),c.state.value.generation);runCurrent()
        val composerId: String = requireNotNull(c.state.value.composer).id
        c.editComment("last keystroke");c.commentMode(false);runCurrent();c.flush()
        assertEquals(composerId,c.state.value.composer?.id)
        assertEquals("last keystroke",c.state.value.composer?.text)
        c.commentMode(true);assertEquals("last keystroke",c.state.value.composer?.text)
    }
    @Test fun perTabModeSurvivesSectionRoundTripButClosingAndNewSessionClearIt() {
        val reading=ArtifactBrowserReadingStore()
        reading.setCommentMode("a",true);reading.place("b");reading.show(null)
        assertTrue(reading.commentMode("a"));assertFalse(reading.commentMode("b"))
        reading.remove("a");assertFalse(reading.commentMode("a"))
        assertFalse(ArtifactBrowserReadingStore().commentMode("a"))
    }

    @Test fun markersRevealTheCompactSheetOrTheWideRailAndFollowLayoutChanges()=runTest {
        val c=controller();ready(c)
        val comment=c.state.value.ordered.single()
        c.reveal(comment)
        assertEquals(comment.id,c.state.value.focus?.id);assertEquals(DocumentReviewSheet.Comments,c.state.value.sheet)
        c.layout(true)
        assertEquals(DocumentReviewSheet.None,c.state.value.sheet)
        c.toggleRail();assertFalse(c.state.value.rail)
        c.reveal(comment)
        assertEquals(comment.id,c.state.value.focus?.id);assertTrue(c.state.value.rail)
        assertEquals(DocumentReviewSheet.None,c.state.value.sheet)
        val revision=c.state.value.revealRevision
        c.reveal(comment);assertEquals(revision+1,c.state.value.revealRevision)
        c.layout(false);c.reveal(comment)
        assertEquals(DocumentReviewSheet.Comments,c.state.value.sheet)
    }
    @Test fun retargetingNonblankComposerKeepsTextAndIdButMovesAnchor()=runTest {
        val c=controller();ready(c)
        c.lines(DocumentSourceRange(1,1),c.state.value.generation);runCurrent()
        c.editComment("half typed");runCurrent();val original=requireNotNull(c.state.value.composer)
        c.lines(DocumentSourceRange(3,3),c.state.value.generation);runCurrent()
        assertEquals(original.id,c.state.value.composer?.id);assertEquals(original.text,c.state.value.composer?.text)
        assertEquals(3L,c.state.value.composer?.anchor?.startLine)
        c.editComment("  ");runCurrent();c.lines(DocumentSourceRange(2,2),c.state.value.generation);runCurrent()
        assertNotEquals(original.id,c.state.value.composer?.id);assertEquals("",c.state.value.composer?.text)
    }
    @Test fun pageSelectionAndElementRetargetKeepHalfTypedComposer()=runTest {
        val raw="<p>hello</p><svg id='chart'></svg>".encodeToByteArray()
        val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val block=DocumentRenderedBlock("p",ChangesetBytes("hello"))
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=id),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(id,raw,listOf(block)));runCurrent()
        fun select() {
            val request=requireNotNull(c.request("selection",true))
            val report="""{"version":1,"type":"selection","requestID":"${request.id}","blocks":[{"id":"p","text":{"bytes":"aGVsbG8="}}],"selection":{"start":{"blockID":"p","offset":0},"end":{"blockID":"p","offset":5}},"quote":"hello"}""".encodeToByteArray()
            c.page(report,request,true,true)
        }
        select();runCurrent();c.editComment("half typed");runCurrent();val original=requireNotNull(c.state.value.composer)
        select();runCurrent();assertEquals(original.id,c.state.value.composer?.id);assertEquals(original.text,c.state.value.composer?.text)
        c.toggleElementMark();val request=requireNotNull(c.request("element",true))
        c.page("""{"version":1,"type":"element","requestID":"${request.id}","element":{"locator":"svg#chart","tag":"svg","excerpt":"chart","box":{"x":0,"y":0,"width":100,"height":50,"unit":"css_px"}}}""".encodeToByteArray(),request,true,true);runCurrent()
        assertEquals(original.id,c.state.value.composer?.id);assertEquals(original.text,c.state.value.composer?.text)
        assertEquals("svg#chart",c.state.value.composer?.anchor?.document?.element?.locator)
        assertFalse(c.state.value.mark)
        c.toggleElementMark();assertTrue(c.back());runCurrent()
        assertNull(c.state.value.composer);assertTrue(c.state.value.mark)
        assertTrue(c.back());assertFalse(c.state.value.mark)
    }
    @Test fun noTargetKeepsComposerAndConsumesOnlyTheCurrentElementRequest()=runTest {
        val raw="<p>one</p>".encodeToByteArray()
        val doc=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=doc),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(doc,raw));runCurrent()
        val selectionRequest: DocumentPageRequest = requireNotNull(c.request("selection",true))
        c.page("""{"version":1,"type":"selection","requestID":"${selectionRequest.id}","blocks":[{"id":"p","text":{"bytes":"b25l"}}],"selection":{"start":{"blockID":"p","offset":0},"end":{"blockID":"p","offset":3}},"quote":"one"}""".encodeToByteArray(),selectionRequest,true,true)
        runCurrent();c.editComment("half typed");runCurrent()
        val original: ChangesetComment = requireNotNull(c.state.value.composer)
        assertFalse(c.state.value.error) // HTML uses rendered selection, never source-line anchors.
        c.toggleElementMark();val empty=requireNotNull(c.request("element",true))
        val report="""{"version":1,"type":"noTarget","requestID":"${empty.id}"}""".encodeToByteArray()
        c.page(report,empty,true,true);runCurrent()
        assertEquals(original,c.state.value.composer);assertFalse(c.state.value.error)
        assertTrue(c.state.value.mark)
        // A consumed request cannot deliver a second, malformed observation.
        c.page("{}".encodeToByteArray(),empty,true,true);runCurrent();assertFalse(c.state.value.error)
        val selection=requireNotNull(c.request("selection",true))
        c.page("""{"version":1,"type":"noTarget","requestID":"${selection.id}"}""".encodeToByteArray(),selection,true,true)
        runCurrent();assertTrue(c.state.value.error);assertEquals(original,c.state.value.composer)
    }
    @Test fun newerBlankTapPreventsAlreadyAuthorizedOlderElementFromComposing()=runTest {
        val raw="<svg id='chart'></svg>".encodeToByteArray()
        val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=id),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(id,raw));runCurrent();c.toggleElementMark()
        val older=requireNotNull(c.request("element",true))
        c.page("""{"version":1,"type":"element","requestID":"${older.id}","element":{"locator":"svg#chart","tag":"svg","box":{"x":0,"y":0,"width":100,"height":50,"unit":"css_px"}}}""".encodeToByteArray(),older,true,true)
        // page() consumed the older gate, but its parsing/mutation job has not run.
        val blank=requireNotNull(c.request("element",true))
        c.page("""{"version":1,"type":"noTarget","requestID":"${blank.id}"}""".encodeToByteArray(),blank,true,true)
        runCurrent();assertNull(c.state.value.composer);assertFalse(c.state.value.error);assertTrue(c.state.value.mark)
        val next=requireNotNull(c.request("element",true))
        c.page("""{"version":1,"type":"element","requestID":"${next.id}","element":{"locator":"svg#chart","tag":"svg","box":{"x":0,"y":0,"width":100,"height":50,"unit":"css_px"}}}""".encodeToByteArray(),next,true,true)
        runCurrent();assertEquals("svg#chart",c.state.value.composer?.anchor?.document?.element?.locator);assertFalse(c.state.value.mark)
    }
    @Test fun blankTapDuringDraftEncodingPreventsOlderComposerCommit()=runTest {
        val raw="<svg id='chart'></svg>".encodeToByteArray()
        val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val queued=java.util.ArrayDeque<Runnable>()
        val delegate=StandardTestDispatcher(testScheduler)
        var hold=false
        val worker=object:CoroutineDispatcher() {
            override fun dispatch(context:CoroutineContext,block:Runnable) {
                if(hold)queued.addLast(block) else delegate.dispatch(context,block)
            }
        }
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=id),backgroundScope,DocumentCannedExec(),worker=worker)
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(id,raw));runCurrent();c.toggleElementMark()
        val older=requireNotNull(c.request("element",true))
        hold=true
        c.page("""{"version":1,"type":"element","requestID":"${older.id}","element":{"locator":"svg#chart","tag":"svg","box":{"x":0,"y":0,"width":100,"height":50,"unit":"css_px"}}}""".encodeToByteArray(),older,true,true)
        runCurrent();assertEquals(1,queued.size) // page decoding
        queued.removeFirst().run();runCurrent()
        assertEquals(1,queued.size) // compose passed admission, now encoding drafts
        val blank=requireNotNull(c.request("element",true))
        c.page("""{"version":1,"type":"noTarget","requestID":"${blank.id}"}""".encodeToByteArray(),blank,true,true)
        hold=false;queued.removeFirst().run();runCurrent()
        assertTrue(queued.isEmpty());assertNull(c.state.value.composer);assertFalse(c.state.value.error);assertTrue(c.state.value.mark)
    }
    @Test fun fiveLargeCommentsAreBoundedByTheCumulativeSavedReviewAndKeepRejectedComposer()=runTest {
        val c=DocumentReviewController(initial().copy(comments=emptyList()),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        ready(c)
        repeat(5) {
            c.lines(DocumentSourceRange(1,1),c.state.value.generation);runCurrent()
            c.editComment("x".repeat(16384));runCurrent();c.addComment();runCurrent()
        }
        assertTrue(c.state.value.device.comments.size<5);assertNotNull(c.state.value.composer);assertTrue(c.state.value.saveTooLarge)
        c.cancelComment();runCurrent();assertNotNull(c.submission(copy=true))
        c.deliver(requireNotNull(c.submission(copy=true))){}
        c.lines(DocumentSourceRange(2,2),c.state.value.generation);runCurrent();c.editComment("y".repeat(16384));runCurrent();c.addComment();runCurrent()
        assertTrue(c.state.value.saveTooLarge);assertNotNull(c.state.value.composer);assertTrue(c.state.value.device.comments.isEmpty())
    }
    @Test fun unsentNoteDoesNotConsumeTheAddCommentSaveBudgetAndPreviewRecovers()=runTest {
        val c=DocumentReviewController(initial().copy(comments=emptyList()),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        ready(c)
        repeat(3) {
            c.lines(DocumentSourceRange(1,1),c.state.value.generation);runCurrent()
            c.editComment("x".repeat(16384));runCurrent();c.addComment();runCurrent()
        }
        assertEquals(3,c.state.value.device.comments.size)
        c.overall("n".repeat(16384));c.sheet(DocumentReviewSheet.Send)
        assertNull(c.submission());assertTrue(c.state.value.saveTooLarge)
        c.sheet(DocumentReviewSheet.None)
        c.lines(DocumentSourceRange(2,2),c.state.value.generation);runCurrent()
        c.editComment("small comment");runCurrent();c.addComment();runCurrent()
        assertEquals(4,c.state.value.device.comments.size);assertNull(c.state.value.composer)
        c.sheet(DocumentReviewSheet.Send);assertNull(c.submission());assertTrue(c.state.value.saveTooLarge)
        c.overall("short note");assertNotNull(c.submission());assertFalse(c.state.value.saveTooLarge);assertFalse(c.state.value.error)
    }
    @Test fun sendSizeFailureKeepsRecipientFreeCopyAvailableUntilItsOwnLimit()=runTest {
        val local=initial()
        val drafts=local.copy(comments=(1..3).map { local.comments.single().copy(id="large-$it",text="x".repeat(16384)) })
        // A future saved time makes every probe use the same encoded timestamp.
        val hostReview=SharedDocumentReview.prepareSave(drafts.copy(comments=emptyList()),savedStatus="none",savedAt="2100-01-01T00:00:00Z")
        val c=DocumentReviewController(drafts,backgroundScope,DocumentCannedExec().apply {
            saved=documentHarnessSavedReview(hostReview,bytes)
        },worker=StandardTestDispatcher(testScheduler))
        ready(c)
        assertEquals("the saved review must load before probing size limits","loaded",c.state.value.savedStatus)
        assertFalse(c.state.value.loadFailure)
        c.agentCenter(true,listOf(ChangesetAgentChoice("a","r".repeat(256),"h","/",false)))
        runCurrent()
        c.overall("n".repeat(16384))
        assertNull(c.submission(copy=true,reportErrors=false))
        assertFalse("passive Copy failure must not create an error",c.state.value.error)
        assertFalse(c.state.value.saveTooLarge)
        var low=0;var high=16384
        while(low<high) {
            val middle=(low+high+1)/2
            c.overall("n".repeat(middle))
            if(c.submission(copy=true,reportErrors=false)!=null) low=middle else high=middle-1
        }
        c.overall("n".repeat(low))
        assertNull("recipient metadata pushes Send beyond the limit",c.submission())
        assertTrue(c.state.value.saveTooLarge);assertTrue(c.state.value.error)
        val copy=requireNotNull(c.submission(copy=true,reportErrors=false))
        assertNull(copy.recipient);assertNull(copy.document.recipient)
        assertTrue(copy.document.comments.all { it.recipient==null })
        assertTrue(SharedDocumentReview.document(copy.document).size<=SharedDocumentReview.MAX_JSON_BYTES)
        assertTrue("successful Copy sizing retains Send's explanation",c.state.value.saveTooLarge)
        assertTrue(c.state.value.error)
        c.overall("n".repeat(low+1))
        assertNull("Copy enforces its own size limit",c.submission(copy=true,reportErrors=false))
        assertTrue(c.state.value.saveTooLarge);assertTrue(c.state.value.error)
        c.overall("short note");assertNotNull(c.submission())
        assertFalse(c.state.value.saveTooLarge);assertFalse(c.state.value.error)
    }
    @Test fun malformedRecipientKeepsGenericPreparationError()=runTest {
        val c=controller();ready(c)
        c.commentMode(true);c.agentCenter(true,listOf(ChangesetAgentChoice("a","bad\u0000name","h","/",false)));runCurrent()
        assertNull(c.submission());assertTrue(c.state.value.error);assertFalse(c.state.value.saveTooLarge)
    }
    @Test fun refusedThenUnconfirmedRetryClearsRefusalAndKeepsPendingRecord()=runTest {
        val record=DocumentDeliveryRecord("delivery","a","Review comments: same pointer","2026-11-15T10:00:00Z",setOf("c"))
        var result:ChangesetReviewDelivery=ChangesetReviewDelivery.NotDelivered
        var persisted:DocumentDeliveryRecord?=null
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),initialDelivery=record,
            save={_,r->persisted=r},send={_,_->result},worker=StandardTestDispatcher(testScheduler))
        ready(c);c.sendAgain();runCurrent();assertTrue(c.state.value.retryRefused)
        result=ChangesetReviewDelivery.Unconfirmed;c.sendAgain()
        assertFalse(c.state.value.retryRefused) // cleared before the attempt can complete
        runCurrent();assertFalse(c.state.value.retryRefused);assertEquals(record,c.state.value.pendingDelivery);assertEquals(record,persisted)
    }
    @Test fun lineMarkersMergeDuplicatesAndKeepOtherLinesSeparate() {
        val comment=initial().comments.single()
        val groups=documentReviewLineMarkers(listOf(comment,comment.copy(id="two"),comment.copy(id="three"),
            comment.copy(id="other",anchor=comment.anchor.copy(startLine=3,endLine=3))))
        assertEquals(listOf(1,2,3),groups[2]);assertEquals(listOf(4),groups[3])
        assertEquals("1 +2",documentReviewMarkerTitle(requireNotNull(groups[2])))
        assertEquals("4",documentReviewMarkerTitle(requireNotNull(groups[3])))
    }

    @Test fun removePersistsOnlyDraftsAndNeverDeletesHostComments()=runTest {
        val exec=DocumentCannedExec();val savedDraft=initial().copy(comments=initial().comments.map{it.copy(id="host")})
        val review=SharedDocumentReview.prepareSave(savedDraft,savedStatus="none",savedAt="2026-11-15T10:00:00Z")
        exec.saved=documentHarnessSavedReview(review,bytes)
        var persisted:DocumentReviewDeviceDrafts?=null
        val c=DocumentReviewController(initial(),backgroundScope,exec,save={d,_->persisted=d},worker=StandardTestDispatcher(testScheduler));ready(c)
        c.remove("host");runCurrent();assertEquals(2,c.state.value.comments.size)
        c.remove("c");runCurrent();assertEquals(listOf("host"),c.state.value.comments.map{it.id});assertTrue(requireNotNull(persisted).comments.isEmpty())
        assertTrue(c.state.value.ordered.isEmpty())
        assertEquals(listOf("host"),c.state.value.earlier.map { it.id })
        assertEquals(listOf("host"),c.state.value.saved?.review?.comments?.map{it.id})
    }
    @Test fun refusedRetryKeepsOriginalUncertaintyAndJournalUntilAcceptance()=runTest {
        val record=DocumentDeliveryRecord("delivery","a","Review comments: same pointer","2026-11-15T10:00:00Z",setOf("c"))
        var persisted:DocumentDeliveryRecord?=null;var accepted=false
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),initialDelivery=record,
            save={_,r->persisted=r},send={_,_->if(accepted)ChangesetReviewDelivery.Delivered else ChangesetReviewDelivery.NotDelivered},worker=StandardTestDispatcher(testScheduler))
        ready(c);c.sendAgain();runCurrent()
        assertEquals(record,c.state.value.pendingDelivery);assertEquals(record,persisted);assertTrue(c.state.value.retryRefused)
        assertNull(c.submission());assertEquals(1,c.state.value.device.comments.size)
        accepted=true;c.sendAgain();runCurrent();assertNull(persisted);assertNull(c.state.value.pendingDelivery);assertTrue(c.state.value.device.comments.isEmpty())
    }
    @Test fun retryRefusalRestoresOriginalOutgoingEvidenceAfterRetryIdentityWasPersisted()=runTest {
        val original=DocumentDeliveryRecord("delivery","a","Review comments: pointer","2026-11-15T10:00:00Z",setOf("c"),"original-outgoing")
        var persisted:DocumentDeliveryRecord?=null
        var receiptObserved = false
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),initialDelivery=original,save={_,p->persisted=p},
            submitPending={_,onIdentity->onIdentity("refused-retry-outgoing");assertEquals("refused-retry-outgoing",persisted?.outgoingId);ChangesetReviewDelivery.NotDelivered},
            reconcile={receiptObserved && it.outgoingId=="original-outgoing"},worker=StandardTestDispatcher(testScheduler))
        ready(c);c.sendAgain();runCurrent()
        assertEquals(original,c.state.value.pendingDelivery);assertEquals(original,persisted)
        receiptObserved = true
        c.reconcileDelivery();runCurrent();assertNull(c.state.value.pendingDelivery)
    }
    @Test fun retryReconcilesAcceptedOutgoingBeforeSubmittingAnotherPointer() = runTest {
        val record = DocumentDeliveryRecord("delivery", "a", "Review comments: pointer",
            "2026-11-15T10:00:00Z", setOf("c"), "observed-outgoing")
        var submissions = 0
        val c = DocumentReviewController(initial(), backgroundScope, DocumentCannedExec(), initialDelivery = record,
            submitPending = { _, _ -> submissions++; ChangesetReviewDelivery.Delivered },
            reconcile = { it.outgoingId == "observed-outgoing" }, worker = StandardTestDispatcher(testScheduler))
        ready(c)
        c.sendAgain(); runCurrent()
        assertEquals(0, submissions)
        assertNull(c.state.value.pendingDelivery)
        assertTrue(c.state.value.device.comments.isEmpty())
    }

    @Test fun typingReusesDisplayAndNumberingAndDebouncesDraftEncoding()=runTest {
        var saves=0
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),save={_,_->saves++},worker=StandardTestDispatcher(testScheduler));ready(c)
        c.lines(DocumentSourceRange(1,1),c.state.value.generation);runCurrent()
        val display=c.state.value.displayed;val ordered=c.state.value.ordered;val earlier=c.state.value.earlier;val numbers=c.state.value.numbers;val revision=c.state.value.displayRevision;val before=saves
        for(text in listOf("a","ab","abc")){c.editComment(text);runCurrent()}
        assertSame(display,c.state.value.displayed);assertSame(ordered,c.state.value.ordered);assertSame(numbers,c.state.value.numbers)
        assertSame(earlier,c.state.value.earlier)
        assertEquals(revision,c.state.value.displayRevision);assertEquals(before,saves)
        advanceTimeBy(200);runCurrent();assertEquals(before+1,saves)
        c.addComment();runCurrent();assertTrue(c.state.value.displayRevision>revision);assertEquals(setOf(1,2),c.state.value.numbers.values.toSet())
    }
    @Test fun hiddenAndClosedControllersDoNotReloadOnRouteChangesAndCloseFlushesEdits()=runTest {
        val exec=DocumentCannedExec();var persisted:DocumentReviewDeviceDrafts?=null
        val c=DocumentReviewController(initial(),backgroundScope,exec,save={d,_->persisted=d},worker=StandardTestDispatcher(testScheduler));ready(c)
        val before=exec.loads;c.visible(false);c.routeChanged("hidden");c.reload();runCurrent();assertEquals(before,exec.loads)
        c.visible(true);runCurrent();assertEquals(before+1,exec.loads)
        c.lines(DocumentSourceRange(1,1),c.state.value.generation);runCurrent();c.editComment("last edit");runCurrent()
        c.close().await();val closed=exec.loads
        assertEquals("last edit",persisted?.composer?.text)
        c.routeChanged("closed");c.reload();c.visible(true);advanceTimeBy(2000);runCurrent();assertEquals(closed,exec.loads)
    }
    @Test fun openAndNewRouteLoadPassivelyAndFailureRetainsPreviousState()=runTest {
        val exec=DocumentCannedExec().apply{offline=true};val c=controller(exec)
        ready(c);assertEquals("notLoaded",c.state.value.savedStatus);assertEquals(0,exec.loads)
        exec.offline=false;c.routeChanged("held-1");runCurrent();assertEquals(1,exec.loads);assertEquals("none",c.state.value.savedStatus)
        c.routeChanged("held-1");runCurrent();assertEquals(1,exec.loads)
        exec.loadFailure=true;c.routeChanged("held-2");runCurrent()
        assertTrue(c.state.value.loadFailure);assertEquals("none",c.state.value.savedStatus);assertEquals(initial().comments.map{it.copy(placement="onPage")},c.state.value.comments)
        c.reload();runCurrent();assertEquals(3,exec.loads)
    }
    @Test fun loadedCommentsMergeWithDraftsAndSavedCopyHasNoRecipient()=runTest {
        val exec=DocumentCannedExec();val savedDraft=initial().copy(comments=initial().comments.map{it.copy(id="host")})
        val review=SharedDocumentReview.prepareSave(savedDraft,savedStatus="none",savedAt="2026-11-15T10:00:00Z")
        exec.saved=documentHarnessSavedReview(review,bytes)
        val c=controller(exec);ready(c)
        assertEquals(setOf("c","host"),c.state.value.comments.map{it.id}.toSet())
        assertNotNull(c.state.value.comments.first{it.id=="host"}.firstSavedAt)
        assertNull(c.state.value.comments.first{it.id=="host"}.recipient)
        assertEquals(listOf("c"),c.state.value.device.comments.map{it.id})
        exec.loadFailure=true;c.reload();runCurrent();assertEquals(2,c.state.value.comments.size);assertNotNull(c.state.value.saved)
    }
    @Test fun writeFailureNeverSendsAndEveryCommandUsesPortableWrapper()=runTest {
        val exec=DocumentCannedExec(true);var sends=0
        val c=controller(exec){_,_->sends++;ChangesetReviewDelivery.Delivered};ready(c)
        val review=requireNotNull(c.submission())
        assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(review));assertEquals(0,sends)
        assertEquals(initial().comments.map{it.copy(placement="onPage")},c.state.value.device.comments)
        exec.fail=false;assertEquals(ChangesetReviewDelivery.Delivered,c.deliver(review))
        assertEquals(1,sends);assertTrue(c.state.value.device.comments.isEmpty())
        c.deliver(review);assertEquals(1,sends)
    }
    @Test fun positiveRefusalClearsFenceAndRetryUsesSamePointerWithoutRewrite()=runTest {
        val exec=DocumentCannedExec();val pointers=mutableListOf<String>();var attempts=0
        val c=controller(exec){_,p->pointers+=p;attempts++;if(attempts==1)ChangesetReviewDelivery.NotDelivered else ChangesetReviewDelivery.Delivered};ready(c)
        val review=requireNotNull(c.submission())
        c.deliver(review);assertNull(c.state.value.pendingDelivery);assertEquals(1,c.state.value.device.comments.size)
        c.deliver(review);assertEquals(1,exec.writes);assertEquals(pointers[0],pointers[1]);assertTrue(c.state.value.device.comments.isEmpty())
    }
    @Test fun uncertainAdmissionPersistsBeforeSubmitAndFencesNewSubmissions()=runTest {
        var persisted:DocumentDeliveryRecord?=null
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),save={_,p->persisted=p},
            submitPending={record,onIdentity->assertEquals(record,persisted);onIdentity("outgoing-1");assertEquals("outgoing-1",persisted?.outgoingId);ChangesetReviewDelivery.Unconfirmed},
            worker=StandardTestDispatcher(testScheduler))
        ready(c);c.deliver(requireNotNull(c.submission()))
        assertNotNull(c.state.value.pendingDelivery);assertNull(c.submission());assertEquals("outgoing-1",persisted?.outgoingId)
    }
    @Test fun restartedPendingNeverAutomaticallySendsAndItArrivedClearsDrafts()=runTest {
        val record=DocumentDeliveryRecord("delivery","a","Review comments: pointer","2026-11-15T10:00:00Z",setOf("c"))
        var sends=0;var pending:DocumentDeliveryRecord?=record
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),initialDelivery=record,save={_,p->pending=p},send={_,_->sends++;ChangesetReviewDelivery.Delivered},worker=StandardTestDispatcher(testScheduler))
        ready(c);assertEquals(0,sends);assertNull(c.submission())
        c.itArrived();runCurrent();assertNull(pending);assertTrue(c.state.value.device.comments.isEmpty());assertEquals(0,sends)
    }
    @Test fun explicitSendAgainReusesPointerOnceAndClearsOnAcceptance()=runTest {
        val record=DocumentDeliveryRecord("delivery","a","Review comments: same pointer","2026-11-15T10:00:00Z",setOf("c"))
        val exec=DocumentCannedExec();var sends=0
        val c=DocumentReviewController(initial(),backgroundScope,exec,initialDelivery=record,send={_,p->assertEquals(record.pointer,p);sends++;yield();ChangesetReviewDelivery.Delivered},worker=StandardTestDispatcher(testScheduler))
        ready(c);c.sendAgain();c.sendAgain();runCurrent()
        assertEquals(1,sends);assertEquals(0,exec.writes);assertNull(c.state.value.pendingDelivery)
    }
    @Test fun staleBaseReloadsAndNewSubmissionUsesFreshCumulativeBase()=runTest {
        val exec=DocumentCannedExec().apply{stale=true};val c=controller(exec);ready(c)
        assertEquals(1,exec.loads)
        val first=requireNotNull(c.submission());assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(first))
        assertTrue(c.state.value.stale);assertEquals(2,exec.loads);assertEquals(1,c.state.value.device.comments.size)
        // The conflict reload read the page: the review changed, nothing failed to load.
        assertFalse("a stale write is not a read failure",c.state.value.error)
        assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(first));assertEquals(1,exec.writes)
        val retry=requireNotNull(c.submission());assertNotEquals(first.id,retry.id);assertFalse(c.state.value.error)
        assertEquals(ChangesetReviewDelivery.Delivered,c.deliver(retry));assertTrue(c.state.value.device.comments.isEmpty())
    }
    @Test fun staleBaseReloadAlsoSatisfiesARefreshQueuedDuringTheWrite()=runTest {
        val writing: CompletableDeferred<Unit> = CompletableDeferred()
        val finish: CompletableDeferred<Unit> = CompletableDeferred()
        val canned: DocumentCannedExec = DocumentCannedExec().apply { stale=true }
        val exec: DocumentReviewExec = DocumentReviewExec { command,maximum,stdin ->
            if (stdin != null) { writing.complete(Unit);finish.await() }
            canned.run(command,maximum,stdin)
        }
        val c: DocumentReviewController = controller(exec);ready(c)
        assertEquals(1,canned.loads)
        val submission: DocumentSubmission = requireNotNull(c.submission())
        val delivery: Deferred<ChangesetReviewDelivery> = async { c.deliver(submission) }
        writing.await();c.reload();runCurrent()
        finish.complete(Unit);assertEquals(ChangesetReviewDelivery.NotDelivered,delivery.await());runCurrent()
        assertEquals(2,canned.loads);assertEquals(1,c.state.value.device.comments.size)
    }
    @Test fun cancellationAfterAcceptanceStillSettlesAndPersists()=runTest {
        val entered=CompletableDeferred<Unit>();val finish=CompletableDeferred<Unit>();var saved:DocumentReviewDeviceDrafts?=null
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),save={d,_->saved=d},send={_,_->entered.complete(Unit);finish.await();ChangesetReviewDelivery.Delivered},worker=StandardTestDispatcher(testScheduler))
        ready(c);val review=requireNotNull(c.submission());val delivery=launch{c.deliver(review)}
        entered.await();delivery.cancel();finish.complete(Unit);delivery.join()
        assertTrue(saved!!.comments.isEmpty());assertNull(c.state.value.pendingDelivery);assertFalse(c.state.value.busy)
    }
    @Test fun snapshotIsLazyAndUsesExactCoreFrame()=runTest {
        val exec=DocumentCannedExec();val c=controller(exec);ready(c)
        c.deliver(requireNotNull(c.submission(copy=true))){};assertEquals(0,exec.snapshots)
        c.comparison();runCurrent();assertEquals(1,exec.snapshots);assertArrayEquals(bytes,c.state.value.reviewedBytes)
    }
    @Test fun staleSubmissionAndMissingExactBytesCannotSend()=runTest {
        var sends=0;val c=controller(){_,_->sends++;ChangesetReviewDelivery.Delivered};ready(c)
        val review=requireNotNull(c.submission());c.overall("new note")
        assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(review));assertEquals(0,sends)
        c.refresh(DocumentReviewSnapshot(identity(),bytes,exactBytes=false));runCurrent();assertNull(c.submission())
    }
    @Test fun composerAndMissingAnchorsSurviveFailedOrStaleRefreshAndBack()=runTest {
        val c=controller();ready(c);c.lines(DocumentSourceRange(2,2),c.state.value.generation);runCurrent()
        assertNotNull(c.state.value.composer);c.editComment("half typed");runCurrent()
        val prior=c.state.value.device;val generation=c.navigating()
        c.refresh(DocumentReviewSnapshot(identity(),bytes,complete=false),generation);runCurrent();assertEquals(prior,c.state.value.device)
        c.refreshFailed();assertEquals(prior,c.state.value.device)
        val removed="nothing\n".encodeToByteArray();c.refresh(DocumentReviewSnapshot(identity(removed),removed),generation);runCurrent()
        assertEquals("noLongerOnPage",c.state.value.comments.single().placement);assertEquals("half typed",c.state.value.composer!!.text)
        assertTrue(c.back());runCurrent();assertNull(c.state.value.composer)
        c.sheet(DocumentReviewSheet.Comments);assertTrue(c.back());assertFalse(c.back())
    }
    @Test fun hostNotesNeverPrefillAndExactOutgoingEvidenceClearsTheLocalNote()=runTest {
        val exec=DocumentCannedExec()
        val first=SharedDocumentReview.prepareSave(initial().copy(comments=initial().comments.map{it.copy(id="host")}),savedStatus="none",savedAt="2026-11-15T10:00:00Z",summary="first host note")
        fun host(review:DocumentReviewDocument) {
            exec.saved=documentHarnessSavedReview(review,bytes)
        }
        host(first)
        val record=DocumentDeliveryRecord("delivery","a","Review comments: pointer","2026-11-15T10:00:00Z",setOf("c"),"lease-1")
        val c=DocumentReviewController(initial(),backgroundScope,exec,initialDelivery=record,reconcile={it.outgoingId=="lease-1"},worker=StandardTestDispatcher(testScheduler))
        ready(c);assertNull(c.state.value.summary)
        assertEquals("first host note",c.state.value.saved?.review?.summary)
        host(first.copy(savedAt="2026-11-15T10:01:00Z",summary="new host note"));c.reload();runCurrent()
        assertNull(c.state.value.summary)
        c.overall("local edit");host(first.copy(savedAt="2026-11-15T10:02:00Z",summary="third host note"));c.reload();runCurrent()
        assertEquals("local edit",c.state.value.summary)
        c.reconcileDelivery();runCurrent();assertNull(c.state.value.pendingDelivery);assertTrue(c.state.value.device.comments.isEmpty())
        // Typed after that hand-off was prepared, the note is the next review's.
        assertEquals("local edit",c.state.value.summary);assertTrue(c.state.value.summaryEdited)
    }

    @Test fun aNoteTypedWhileASendIsInFlightStaysForTheNextReview()=runTest {
        for (edit in listOf(true, false)) {
            val entered=CompletableDeferred<Unit>();val finish=CompletableDeferred<Unit>()
            val c=controller(){_,_->entered.complete(Unit);finish.await();ChangesetReviewDelivery.Delivered};ready(c)
            c.overall("sent note")
            val delivery=async{c.deliver(requireNotNull(c.submission()))}
            entered.await()
            if (edit) c.overall("next note")
            finish.complete(Unit)
            assertEquals(ChangesetReviewDelivery.Delivered,delivery.await())
            assertEquals(if (edit) "next note" else null,c.state.value.summary)
        }
    }

    @Test fun aSentDraftNeverLeavesBothListsAndCopyPersistsBeforeTheClipboard()=runTest {
        for (copy in listOf(false, true)) {
            val c=controller();ready(c)
            val seen=mutableListOf<DocumentReviewState>()
            val watcher=backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { c.state.collect { seen += it } }
            var clipboard: String? = null
            val submission=requireNotNull(c.submission(copy=copy))
            assertEquals(ChangesetReviewDelivery.Delivered,if (copy) c.deliver(submission) { clipboard = it } else c.deliver(submission))
            runCurrent();watcher.cancel()
            assertTrue(seen.size > 1)
            for (s in seen) assertTrue("the comment shows as a draft or an earlier one", "c" in (s.ordered + s.earlier).map { it.id })
            assertEquals(listOf("c"),c.state.value.earlier.map { it.id });assertTrue(c.state.value.ordered.isEmpty())
            if (copy) assertNotNull(clipboard)
        }
        // A copy whose draft removal cannot be stored leaves the clipboard and the drafts alone.
        var failing=false
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),save={d,_->if(failing&&d.comments.isEmpty())error("disk")},
            worker=StandardTestDispatcher(testScheduler));ready(c)
        c.overall("kept note");failing=true
        var clipboard: String? = null
        assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(requireNotNull(c.submission(copy=true))) { clipboard = it })
        assertNull(clipboard)
        assertEquals(listOf("c"),c.state.value.device.comments.map { it.id });assertEquals(listOf("c"),c.state.value.ordered.map { it.id })
        assertEquals("kept note",c.state.value.summary)
    }

    @Test fun clearedNoteMatchesThePreparedNullNoteForSendAndCopy()=runTest {
        for (copy in listOf(false, true)) {
            val c=controller();ready(c)
            c.overall("remove this")
            c.overall("")
            val submission=requireNotNull(c.submission(copy=copy))
            assertNull(submission.document.summary)
            val result=if (copy) c.deliver(submission) {} else c.deliver(submission)
            assertEquals(ChangesetReviewDelivery.Delivered,result)
            assertNull(c.state.value.summary)
        }
    }

    @Test fun savedHistoryAndBlankNoteCannotSubmitButANoteAloneCanSend()=runTest {
        val local=initial()
        val review=SharedDocumentReview.prepareSave(local,savedStatus="none",savedAt="2026-11-15T10:00:00Z",summary="Earlier note")
        val exec=DocumentCannedExec().apply { saved=documentHarnessSavedReview(review,bytes) }
        val c=DocumentReviewController(local.copy(comments=emptyList()),backgroundScope,exec,
            send={_,_->ChangesetReviewDelivery.Delivered},worker=StandardTestDispatcher(testScheduler))
        ready(c)
        assertEquals(listOf("c"),c.state.value.earlier.map { it.id })
        assertNull(c.submission());assertNull(c.submission(copy=true))
        c.overall(" \t")
        assertNull(c.submission());assertNull(c.submission(copy=true))
        c.overall("Current note")
        val submission=requireNotNull(c.submission())
        assertTrue(submission.draftIds.isEmpty())
        assertEquals(listOf("c"),submission.document.comments.map { it.id })
        assertTrue(submission.json.contains("Current note"))
        assertFalse(submission.json.contains("Earlier note"))
        assertFalse(submission.json.contains("keep this"))
        assertNotNull(c.submission(copy=true))
        assertEquals(ChangesetReviewDelivery.Delivered,c.deliver(submission))
        assertNull(c.state.value.summary)
        assertNull(c.submission())
    }
    @Test fun pageMessagesAreGestureScopedAndReplaysNeverCreateAnotherComposer()=runTest {
        val raw="<p>hello</p>".encodeToByteArray();val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=id),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(id,raw,listOf(DocumentRenderedBlock("p",ChangesetBytes("hello")))));runCurrent()
        val request=requireNotNull(c.request("selection",true))
        val report="""{"version":1,"type":"selection","requestID":"${request.id}","blocks":[{"id":"p","text":{"bytes":"aGVsbG8="}}],"selection":{"start":{"blockID":"p","offset":0},"end":{"blockID":"p","offset":5}},"quote":"hello"}""".encodeToByteArray()
        c.page(report,request,false,true);runCurrent();assertNull(c.state.value.composer)
        c.page(report,request,true,true);runCurrent();val first=requireNotNull(c.state.value.composer).id
        c.page(report,request,true,true);runCurrent();assertEquals(first,c.state.value.composer!!.id)
    }
    @Test fun reanchoredPlacementIsPersistedInCoreCompatibleDraftsJSON()=runTest {
        var persisted:DocumentReviewDeviceDrafts?=null
        val c=DocumentReviewController(initial(),backgroundScope,DocumentCannedExec(),save={drafts,_->persisted=drafts},worker=StandardTestDispatcher(testScheduler))
        ready(c)
        val drafts=requireNotNull(persisted)
        assertEquals("onPage",drafts.comments.single().placement)
        val json=SharedDocumentReview.encodeDrafts(drafts)
        val decoded=SharedDocumentReview.decodeDrafts(json,"h",identity())
        assertEquals(drafts,decoded)
        assertEquals("onPage",org.json.JSONObject(json.decodeToString()).getJSONArray("comments").getJSONObject(0).getString("placement"))
        assertNull(decoded.comments.single().firstSavedAt);assertNull(decoded.comments.single().sentAt);assertNull(decoded.comments.single().recipient)
    }
    @Test fun sameURLReloadInvalidatesPreviewAndLateSnapshotEvenWithIdenticalBytes()=runTest {
        val c=controller();ready(c)
        val preview=requireNotNull(c.submission());val previous=c.state.value.generation
        val next=c.navigating()
        c.refresh(DocumentReviewSnapshot(identity(),bytes),previous);runCurrent();assertFalse(c.state.value.ready)
        assertNull(c.submission());assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(preview))
        c.refresh(DocumentReviewSnapshot(identity(),bytes),next);runCurrent();assertTrue(c.state.value.ready)
        assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(preview));assertNotNull(c.submission())
    }
    @Test fun forwardLossBeforeSubmissionOrWriteDisablesExactBytesAndKeepsDrafts()=runTest {
        val exec=DocumentCannedExec();val c=controller(exec);ready(c)
        val preview=requireNotNull(c.submission());val drafts=c.state.value.device
        val owner=Any();c.bindPageAvailability(owner){false}
        assertEquals(ChangesetReviewDelivery.NotDelivered,c.deliver(preview));assertEquals(0,exec.writes)
        assertNull(c.submission());assertEquals(false,c.state.value.snapshot?.exactBytes)
        assertEquals(drafts,c.state.value.device);assertTrue(c.state.value.ready)
        c.unbindPageAvailability(owner)
    }
    @Test fun coreRefusalKeepsDraftsAndCanPublishDraftOnlyFallback()=runTest {
        val c=controller();ready(c);val drafts=c.state.value.device
        val token=c.navigating();var rejected=false
        val foreign=SharedDocumentReview.identity(path=ChangesetBytes("/other.txt"),kind="text",contents=bytes)
        c.refresh(DocumentReviewSnapshot(foreign,bytes),token,onRejected={rejected=true})
        runCurrent();assertTrue(rejected);assertEquals(drafts,c.state.value.device);assertFalse(c.state.value.ready)
        c.refresh(DocumentReviewSnapshot(identity(),bytes,exactBytes=false),token);runCurrent()
        assertTrue(c.state.value.ready);assertNull(c.submission());assertEquals(drafts,c.state.value.device)
    }
    @Test fun frameSelectionHintsWithoutFailingThePageAndSpendsOnlyItsOwnRequest()=runTest {
        val raw="<p>hello</p>".encodeToByteArray();val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=id),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(id,raw,listOf(DocumentRenderedBlock("p",ChangesetBytes("hello")))));runCurrent()
        fun report(request:DocumentPageRequest)="""{"version":1,"type":"selection","requestID":"${request.id}","blocks":[{"id":"p","text":{"bytes":"aGVsbG8="}}],"selection":{"start":{"blockID":"p","offset":0},"end":{"blockID":"p","offset":5}},"quote":"hello"}""".encodeToByteArray()
        // Text selected inside an embedded frame: a passing hint, never an unreadable page.
        val framed=requireNotNull(c.request("selection",true))
        c.selectionHint(framed,documentSelectionHint("frame"));runCurrent()
        val hinted=c.state.value
        assertFalse(hinted.error);assertEquals(DocumentSelectionHint.Frame,hinted.selectionHint)
        assertEquals(documentChromeProblem(hinted.copy(selectionHint=null)),documentChromeProblem(hinted))
        // The hint spent the request: a late observation for it cannot compose.
        c.page(report(framed),framed,true,true);runCurrent();assertNull(c.state.value.composer)
        advanceTimeBy(3_900);runCurrent();assertEquals(DocumentSelectionHint.Frame,c.state.value.selectionHint)
        advanceTimeBy(200);runCurrent();assertNull(c.state.value.selectionHint);assertFalse(c.state.value.error)
        // The selection collapsed before Comment: nothing changes, but the request is spent.
        val collapsed=requireNotNull(c.request("selection",true));val before=c.state.value
        c.selectionHint(collapsed,documentSelectionHint("none"));runCurrent()
        assertEquals(before,c.state.value)
        c.page(report(collapsed),collapsed,true,true);runCurrent();assertNull(c.state.value.composer)
        // A stale request is ignored and leaves the newer one pending.
        val stale=requireNotNull(c.request("selection",true));val current=requireNotNull(c.request("selection",true))
        c.selectionHint(stale,DocumentSelectionHint.Frame);runCurrent()
        assertNull(c.state.value.selectionHint);assertFalse(c.state.value.error)
        c.selectionHint(current,DocumentSelectionHint.Frame);runCurrent();assertEquals(DocumentSelectionHint.Frame,c.state.value.selectionHint)
        // Opening a composer or changing Comment Mode clears a shown hint.
        val next=requireNotNull(c.request("selection",true))
        c.page(report(next),next,true,true);runCurrent()
        assertNotNull(c.state.value.composer);assertNull(c.state.value.selectionHint)
        val tooLong=requireNotNull(c.request("selection",true))
        c.selectionHint(tooLong,documentSelectionHint("long"));runCurrent();assertEquals(DocumentSelectionHint.TooLong,c.state.value.selectionHint)
        c.commentMode(false);assertNull(c.state.value.selectionHint);assertFalse(c.state.value.error)
    }
    private suspend fun TestScope.htmlPage(raw:ByteArray,blocks:List<DocumentRenderedBlock>):DocumentReviewController {
        val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.html"),kind="html",contents=raw)
        val c=DocumentReviewController(DocumentReviewDeviceDrafts(host="h",document=id),backgroundScope,DocumentCannedExec(),worker=StandardTestDispatcher(testScheduler))
        c.commentMode(true);c.agentCenter(true,emptyList());c.refresh(DocumentReviewSnapshot(id,raw,blocks));runCurrent()
        return c
    }
    @Test fun repeatedSelectionHintIsANewStateThatRestartsItsTime()=runTest {
        val c=htmlPage("<p>hello</p>".encodeToByteArray(),listOf(DocumentRenderedBlock("b0",ChangesetBytes("hello"))))
        val seen=mutableListOf<DocumentReviewState>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { c.state.collect { seen.add(it) } }
        c.selectionHint(requireNotNull(c.request("selection",true)),DocumentSelectionHint.Frame);runCurrent()
        val first=c.state.value
        advanceTimeBy(3_000);runCurrent();assertEquals(DocumentSelectionHint.Frame,c.state.value.selectionHint)
        // The same hint again within four seconds must still be a new value, or the
        // StateFlow drops it and the live region never speaks it a second time.
        c.selectionHint(requireNotNull(c.request("selection",true)),DocumentSelectionHint.Frame);runCurrent()
        val second=c.state.value
        assertEquals(DocumentSelectionHint.Frame,second.selectionHint);assertNotEquals(first,second)
        assertEquals(first.selectionHintRevision+1,second.selectionHintRevision)
        assertEquals(listOf(first.selectionHintRevision,second.selectionHintRevision),
            seen.filter{it.selectionHint==DocumentSelectionHint.Frame}.map{it.selectionHintRevision}.distinct())
        // The repeat restarts the four seconds: the first hint's timer no longer clears it.
        advanceTimeBy(3_900);runCurrent();assertEquals(DocumentSelectionHint.Frame,c.state.value.selectionHint)
        advanceTimeBy(200);runCurrent();assertNull(c.state.value.selectionHint);assertFalse(c.state.value.error)
    }
    @Test fun escapeHeavyHtmlQuoteDoesNotSpendJniBudgetOnBlockPreviews() = runTest {
        val text = "x" + "\\".repeat(999)
        val raw = List(240) { "<p>$text</p>" }.joinToString("").encodeToByteArray()
        val blocks = List(240) { DocumentRenderedBlock("b$it", ChangesetBytes(text.encodeToByteArray(), "")) }
        val c = htmlPage(raw, blocks)
        val request = requireNotNull(c.request("selection", true))
        val encoded = java.util.Base64.getEncoder().encodeToString(text.encodeToByteArray())
        val wireBlocks = (0 until 240).joinToString(",") { """{"id":"b$it","text":{"bytes":"$encoded"}}""" }
        val wire = """{"version":1,"type":"selection","requestID":"${request.id}","blocks":[$wireBlocks],"selection":{"start":{"blockID":"b0","offset":0},"end":{"blockID":"b0","offset":1}},"quote":"x"}"""
        c.page(wire.encodeToByteArray(), request, true, true); runCurrent()
        assertEquals("x", documentQuote(requireNotNull(c.state.value.composer)))
    }
    @Test fun selectionClippedBeforeAnImageParagraphComposesOnItsText()=runTest {
        // Dragged from "hello" into a following <p><img></p>: the range ends on the image
        // paragraph, (p, 1), and the page clips it to the last reviewed leaf in the range, the
        // body's "\n" between the paragraphs, as iOS does. The quote is the text alone.
        val raw="<p>hello</p>\n<p><img src=\"chart.png\" alt=\"chart\"></p>\n".encodeToByteArray()
        val c=htmlPage(raw,listOf(DocumentRenderedBlock("b0",ChangesetBytes("hello")),DocumentRenderedBlock("b1",ChangesetBytes("\n\n"))))
        val request=requireNotNull(c.request("selection",true))
        val report="""{"version":1,"type":"selection","requestID":"${request.id}","blocks":[{"id":"b0","text":{"bytes":"aGVsbG8="}},{"id":"b1","text":{"bytes":"Cgo="}}],"selection":{"start":{"blockID":"b0","offset":0},"end":{"blockID":"b1","offset":1}},"quote":"hello"}"""
        c.page(report.encodeToByteArray(),request,true,true);runCurrent()
        val composer=requireNotNull(c.state.value.composer)
        assertFalse(c.state.value.error);assertEquals("hello",documentQuote(composer))
        assertEquals(1L,composer.anchor.startLine);assertEquals(1L,composer.anchor.endLine)
    }
    @Test fun whitespaceOnlySelectionIsASilentNoneHintBecauseTheCoreRefusesAnEmptyQuote()=runTest {
        val c=htmlPage("<p>hello world</p>".encodeToByteArray(),listOf(DocumentRenderedBlock("b0",ChangesetBytes("hello world"))))
        // Only the space selected: the page answers `none`, which spends the request silently.
        val request=requireNotNull(c.request("selection",true));val before=c.state.value
        c.selectionHint(request,documentSelectionHint("none"));runCurrent()
        assertEquals(before,c.state.value);assertFalse(c.state.value.error);assertNull(c.state.value.composer)
        // Sending the normalized empty quote instead would fail the page: the core refuses it.
        fun message(start:Int,end:Int,quote:String)=runCatching { SharedDocumentReview.pageMessage(
            """{"version":1,"type":"selection","requestID":"r","blocks":[{"id":"b0","text":{"bytes":"aGVsbG8gd29ybGQ="}}],"selection":{"start":{"blockID":"b0","offset":$start},"end":{"blockID":"b0","offset":$end}},"quote":"$quote"}""".encodeToByteArray(),"r") }
        assertTrue(message(0,5,"hello").isSuccess)
        assertTrue(message(5,6,"").isFailure)
    }

}
