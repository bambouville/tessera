package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.*
import com.bambouville.tessera.forwarding.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class DocumentReviewStoreTest {
    @get:Rule val temporary=TemporaryFolder()
    @Before fun nativeCore(){assumeTrue("host JNI required",CoreBridge.inspect() is CoreBridgeState.Ready)}
    private class Rules:PortForwardRuleStore{
        override fun observe(hostId:String)=MutableStateFlow(emptyList<PortForwardRule>())
        override suspend fun replace(hostId:String,rules:List<PortForwardRule>)=error("no rule writes")
        override suspend fun delete(hostId:String)=Unit
    }
    @Test fun appStoreRestoresDeviceCopyOfflineForForwardedTabAfterRestart()=runTest{
        val dispatcher=StandardTestDispatcher(testScheduler)
        val hosts=ArtifactsLiveHosts(findFiles={null},findContext={null},findForwarding={emptyList()},findOpenable={null})
        val stateFile=ArtifactsStateFile(temporary.newFile("state.json"))
        val cache=temporary.newFolder("cache");val device=DocumentReviewStorage(temporary.newFolder("document"))
        fun store()=ArtifactsStore(stateFile,hosts,ArtifactContentLoader(cache,hosts::files,ioDispatcher=dispatcher),
            ArtifactPageForwarder(hosts,Rules(),ioDispatcher=dispatcher),backgroundScope,persistenceDispatcher=dispatcher,documentStateFile=device)
        val first=store();first.updateHosts(listOf(SharedArtifactsQuickOpenHost("h","fixture",null)));runCurrent()
        first.open(ArtifactOpenRequest.Page("h","http",5173,"/settings",ArtifactOpenOrigin.Forwarding));runCurrent()
        val tab=first.state.value.tabs.single()
        val raw="<p>per account</p>".encodeToByteArray()
        val identity=SharedDocumentReview.identity(address="http://localhost:5173/settings",kind="html",contents=raw)
        val block=DocumentRenderedBlock("p",ChangesetBytes("per account"))
        val anchor=SharedDocumentReview.selection(identity,listOf(block),DocumentTextSelection(DocumentSelectionPoint("p",0),DocumentSelectionPoint("p",11)))
        val saved=DocumentReviewDeviceDrafts(host="h",document=identity,comments=listOf(ChangesetComment("stable",anchor,"keep account key",placement="noLongerOnPage")),
            composer=ChangesetComment("unfinished",anchor,""))
        device.save(saved);first.flush();runCurrent()
        val second=store();second.updateHosts(listOf(SharedArtifactsQuickOpenHost("h","fixture",null)));runCurrent()
        val restored=async{second.documentReviewController(tab.id)}
        // Controller lookup does disk/JNI on IO but never asks for any host connection.
        runCurrent()
        val controller=requireNotNull(restored.await())
        assertEquals(saved.comments,controller.state.value.comments)
        assertEquals(saved.comments,controller.state.value.ordered)
        assertEquals(mapOf("stable" to 1),controller.state.value.numbers)
        assertTrue(controller.state.value.earlier.isEmpty())
        assertNull(controller.state.value.summary)
        assertEquals(saved.composer,controller.state.value.composer)
        assertFalse(controller.state.value.ready)
        assertFalse(controller.state.value.commentMode)
        controller.agentCenter(true,emptyList());runCurrent()
        for (mode: Boolean in listOf(false,true,false,true,false)) {
            controller.commentMode(mode);runCurrent();controller.flush();second.flush();runCurrent()
            assertEquals(saved,controller.state.value.device)
            assertEquals(saved.comments,controller.state.value.comments)
            assertEquals(saved.comments,controller.state.value.ordered)
            assertTrue(controller.state.value.earlier.isEmpty())
            assertEquals(saved.composer,controller.state.value.composer)
            assertEquals(saved,withContext(Dispatchers.IO){device.load("h",identity)?.drafts})
        }
        second.updateReviewAgents(false,emptyList());assertFalse(controller.state.value.enabled)
        controller.commentMode(true);controller.agentCenter(true,emptyList());controller.editComment("offline draft");runCurrent();controller.flush()
        withContext(Dispatchers.IO){assertEquals("offline draft",device.load("h",identity)?.drafts?.composer?.text)}
        assertNull(device.load("another-host",identity))
    }
    @Test fun closingLastTabDropsControllerAndHiddenOrBackgroundReviewsNeverReload()=runTest {
        val dispatcher=StandardTestDispatcher(testScheduler)
        val hosts=ArtifactsLiveHosts(findFiles={null},findContext={null},findForwarding={emptyList()},findOpenable={null})
        val cache=temporary.newFolder("lifecycle-cache")
        val store=ArtifactsStore(ArtifactsStateFile(temporary.newFile("lifecycle-state.json")),hosts,
            ArtifactContentLoader(cache,hosts::files,ioDispatcher=dispatcher),ArtifactPageForwarder(hosts,Rules(),ioDispatcher=dispatcher),
            backgroundScope,persistenceDispatcher=dispatcher,documentStateFile=DocumentReviewStorage(temporary.newFolder("lifecycle-drafts")))
        var route="first";val loads=java.util.concurrent.atomic.AtomicInteger()
        val handle=com.bambouville.tessera.files.ChangesetExecRegistry.register("h",{true},com.bambouville.tessera.files.ChangesetExec{_,_->error("wrong exec")},
            com.bambouville.tessera.files.DocumentReviewExec{_,_,_->loads.incrementAndGet();com.bambouville.tessera.files.ChangesetExecResult("TDR1\u0000none\u0000".encodeToByteArray(),byteArrayOf(),0)},routeKey={route})
        try {
            store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h","fixture",null)));runCurrent()
            store.open(ArtifactOpenRequest.Page("h","http",5173,"/settings",ArtifactOpenOrigin.Forwarding));runCurrent()
            val tab=store.state.value.tabs.single()
            val controller=requireNotNull(store.documentReviewController(tab.id));assertEquals(1,store.documentReviewCount)
            store.updateReviewAgents(true,emptyList());store.setForeground(true);store.noteVisible(tab.id);runCurrent();controller.flush()
            assertTrue(loads.get()>0)
            store.noteVisible(null);runCurrent();controller.flush();val hidden=loads.get()
            route="hidden";advanceTimeBy(2_000);runCurrent();controller.flush();assertEquals(hidden,loads.get())
            store.noteVisible(tab.id);runCurrent();controller.flush();assertTrue(loads.get()>hidden)
            store.setForeground(false);runCurrent();controller.flush();val background=loads.get()
            route="background";advanceTimeBy(2_000);runCurrent();controller.flush();assertEquals(background,loads.get())
            store.close(tab.id);runCurrent();controller.close().await();assertEquals(0,store.documentReviewCount)
            val closed=loads.get();route="closed";store.setForeground(true);advanceTimeBy(2_000);runCurrent()
            controller.routeChanged("closed-again");controller.reload();runCurrent();assertEquals(closed,loads.get())
            assertNull(store.documentReviewController(tab.id))
        } finally {handle.close()}
    }
    @Test fun coreDraftBytesAndPendingRecordPersistAtomicallyWithoutSavedState(){
        val directory=temporary.newFolder("blobs");val storage=DocumentReviewStorage(directory)
        val bytes="hello\n".encodeToByteArray();val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.txt"),kind="text",contents=bytes)
        val anchor=SharedDocumentReview.lines(id,bytes,DocumentSourceRange(1,1))
        val original=DocumentReviewDeviceDrafts(host="h",document=id,comments=listOf(ChangesetComment("c",anchor,"note")),composer=ChangesetComment("half",anchor,""))
        val pending=DocumentDeliveryRecord("delivery","agent","Review comments: pointer","2026-11-15T10:00:00Z",setOf("c"),"outgoing-1")
        storage.save(original,pending);assertEquals(DocumentLocalDrafts(original,pending),storage.load("h",id))
        val file=directory.listFiles()!!.single()
        val json=org.json.JSONObject(file.readText())
        val core=java.util.Base64.getDecoder().decode(json.getString("draftBytes"))
        assertEquals(original,SharedDocumentReview.decodeDrafts(core,"h",id))
        assertFalse(core.decodeToString().contains("first_saved_at"));assertFalse(file.readText().contains("reviewed-source"))
        storage.save(original,null);assertNull(storage.load("h",id)?.pending)
        assertNull(storage.load("another-host",id))
    }
    @Test fun rejectedFutureEnvelopeIsRetainedAndLegacyFilesAreDeletedForSameKeyOnly(){
        val directory=temporary.newFolder("legacy");val storage=DocumentReviewStorage(directory)
        val id=SharedDocumentReview.identity(path=ChangesetBytes("/a.txt"),kind="text",contents="hello".encodeToByteArray())
        storage.save(DocumentReviewDeviceDrafts(host="h",document=id))
        val current=directory.listFiles()!!.single();val base=current.path.removeSuffix(".drafts")
        for(suffix in listOf("",".reviewed",".delivery"))java.io.File(base+suffix).writeText("old")
        val unrelated=java.io.File(directory,"unrelated.json").apply{writeText("keep")}
        storage.load("h",id)
        for(suffix in listOf("",".reviewed",".delivery"))assertFalse(java.io.File(base+suffix).exists())
        assertEquals("keep",unrelated.readText())
        val future=current.readText().replace("\"version\":1","\"version\":99");current.writeText(future)
        assertThrows(IllegalArgumentException::class.java){storage.load("h",id)}
        assertEquals(future,current.readText())
    }
}
