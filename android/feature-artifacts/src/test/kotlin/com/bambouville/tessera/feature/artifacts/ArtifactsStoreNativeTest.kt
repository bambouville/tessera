package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.ArtifactOpenOrigin
import com.bambouville.tessera.design.ArtifactOpenRequest
import com.bambouville.tessera.forwarding.PortForwardRule
import com.bambouville.tessera.forwarding.PortForwardRuleStore
import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class ArtifactsStoreNativeTest {
    @get:Rule val temporary = TemporaryFolder()
    @Before fun requireNativeCore() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private class Rules : PortForwardRuleStore {
        private val value = MutableStateFlow(emptyList<PortForwardRule>())
        override fun observe(hostId: String) = value
        override suspend fun replace(hostId: String, rules: List<PortForwardRule>) { value.value = rules }
        override suspend fun delete(hostId: String) { value.value = emptyList() }
    }

    @Test fun storeActionsMatchSharedReductionsAndPersistTheCanonicalState() = runTest {
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
        val dispatcher = StandardTestDispatcher(testScheduler)
        val loader = ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher)
        val stateFile = ArtifactsStateFile(File(temporary.root, "artifacts/state.json"))
        var now = 100L
        val store = ArtifactsStore(stateFile, hosts, loader, ArtifactPageForwarder(hosts, Rules()), backgroundScope, { now },
            persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "dev")))
        store.open(ArtifactOpenRequest.File("h", "/work/./a.md", ArtifactOpenOrigin.Files))
        runCurrent()
        val tab = store.state.value.tabs.single()
        var expected = SharedArtifacts.reduce(SharedArtifactsState(), SharedArtifactsAction.Open(
            SharedArtifactsOpenRequest(tab.id, "h", "dev", SharedArtifactsTarget.File("/work/./a.md"), "a.md", "files"), now,
        )).state
        assertEquals(expected, store.state.value)
        store.setPinned(tab.id, true); runCurrent()
        expected = SharedArtifacts.reduce(expected, SharedArtifactsAction.Pin(tab.id, true, now)).state
        store.setFilter(SharedArtifactsFilter.Docs); runCurrent()
        expected = SharedArtifacts.reduce(expected, SharedArtifactsAction.SetFilter(SharedArtifactsFilter.Docs, now)).state
        now = 200
        store.open(ArtifactOpenRequest.File("h", "/work/a.md", ArtifactOpenOrigin.TerminalSelection)); runCurrent()
        expected = SharedArtifacts.reduce(expected, SharedArtifactsAction.Open(
            SharedArtifactsOpenRequest("ignored-id", "h", "dev", SharedArtifactsTarget.File("/work/a.md"), "a.md", "terminalSelection"), now,
        )).state
        assertEquals(expected, store.state.value)
        assertEquals(1, store.state.value.tabs.size)
        store.flush()
        runCurrent()
        assertEquals(expected, stateFile.load())
        assertEquals(SharedArtifacts.encodeState(expected), File(temporary.root, "artifacts/state.json").readText())
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "renamed"))); runCurrent()
        expected = SharedArtifacts.reduce(expected, SharedArtifactsAction.HostRelabelled("h", "renamed", now)).state
        assertEquals(expected, store.state.value)
        store.updateHosts(emptyList()); runCurrent()
        assertTrue(store.state.value.tabs.isEmpty())
        assertTrue(store.revision.value > 0)
    }

    @Test fun changeListFirstHistorySkipsFreshBytesAndSharedReducerChecksEachTab() = runTest {
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
        val dispatcher = StandardTestDispatcher(testScheduler)
        val tabs = listOf(100L, 300L).mapIndexed { index, fetched ->
            SharedArtifactTab("t$index", "h", "dev", SharedArtifactsTarget.File("/work/a.md"), SharedArtifactsKind.Docs,
                "a.md", "files", null, 1, 1, false, SharedArtifactsCacheMetadata(fetched, null, 3), false, null)
        }
        val initial = SharedArtifactsState(tabs = tabs)
        val file = File(temporary.root, "state.json").apply { writeText(SharedArtifacts.encodeState(initial)) }
        val store = ArtifactsStore(ArtifactsStateFile(file), hosts,
            ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher),
            ArtifactPageForwarder(hosts, Rules()), backgroundScope, { 999L }, persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "dev")))
        runCurrent()
        store.agentEditObserved("h", "/work/a.md", "+old", "history", null, 100)
        runCurrent()
        store.agentEditObserved("h", "/work/a.md", "+old", "history", null, 100)
        runCurrent()
        assertEquals(initial, store.state.value)
        store.agentEditObserved("h", "/work/a.md", "+new", "new", null, 200)
        runCurrent()
        assertEquals(initial.tabs[1], store.state.value.tabs[1])
        assertTrue(store.state.value.tabs[0].unseenChange)
        assertTrue(checkNotNull(store.state.value.tabs[0].cache).isStale)
        assertEquals(200L, store.state.value.tabs[0].agentEditedAt)
    }

    @Test fun agentEditsUseTheSharedActionAndSkipUnprovenRelativePaths() = runTest {
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
        val diagnostics = mutableListOf<String>()
        val dispatcher = StandardTestDispatcher(testScheduler)
        val store = ArtifactsStore(ArtifactsStateFile(File(temporary.root, "state.json")), hosts,
            ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher), ArtifactPageForwarder(hosts, Rules()), backgroundScope,
            { 100L }, { code, _ -> diagnostics += code }, persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "dev")))
        store.open(ArtifactOpenRequest.File("h", "/work/a.md", ArtifactOpenOrigin.Files)); runCurrent()
        store.agentEditObserved("h", "a.md", "+new", "record1", null); runCurrent()
        assertTrue(diagnostics.contains("artifacts_agent_edit_skipped"))
        assertEquals(false, store.state.value.tabs.single().unseenChange)
        store.agentEditObserved("h", "a.md", "+new", "record2", "/work"); runCurrent()
        assertTrue(store.state.value.tabs.single().unseenChange)
        val expected = SharedArtifacts.reduce(store.state.value, SharedArtifactsAction.AgentEditObserved("h", "/work/a.md", 100)).state
        assertEquals(expected, store.state.value)
    }
    @Test fun unreadableReviewRetriesBeforePublishingAControllerOrReplacingDrafts() = runTest {
        val fake = ChangesetCannedExec()
        val draft = fake.state().copy(composerText = "protected composer")
        val root = fake.root
        val key = SharedChangesetReview.workingTreeKey("h", root)
        val directory = File(temporary.root, "reviews")
        ChangesetStateFile(directory).save(key, draft, host = "h", root = root)
        val bytes = File(directory, "$key.json").readBytes()
        val entered = CompletableDeferred<Unit>()
        var unavailable = true
        val savedReviews = ChangesetStateFile(directory, readBytes = {
            if (unavailable) { entered.complete(Unit); throw java.io.IOException("locked") }
            it.readBytes()
        })
        val tab = SharedArtifactTab("review", "h", "dev", SharedArtifactsTarget.Change(root.text,
            java.util.Base64.getEncoder().encodeToString(root.bytes), CHANGESET_TAB_MARKER), SharedArtifactsKind.Changes,
            "review", "changeset", null, 1, 1, false, null, false, null)
        val manifest = File(temporary.root, "state.json").apply {
            writeText(SharedArtifacts.encodeState(SharedArtifactsState(tabs = listOf(tab), selectedId = tab.id)))
        }
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
        val dispatcher = StandardTestDispatcher(testScheduler)
        var holdPublication = false
        var isPublished: () -> Boolean = { false }
        val heldResume = CompletableDeferred<Pair<kotlin.coroutines.CoroutineContext, Runnable>>()
        val persistence = object : kotlinx.coroutines.CoroutineDispatcher() {
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) {
                if (holdPublication && isPublished()) {
                    holdPublication = false
                    heldResume.complete(context to block)
                } else dispatcher.dispatch(context, block)
            }
        }
        val store = ArtifactsStore(ArtifactsStateFile(manifest), hosts,
            ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher),
            ArtifactPageForwarder(hosts, Rules()), backgroundScope, persistenceDispatcher = persistence,
            changesetStateFile = savedReviews)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "dev"))); runCurrent()
        store.updateReviewAgents(true, emptyList())
        val opening = async { store.reviewController(tab.id) }
        entered.await(); runCurrent()
        assertFalse(opening.isCompleted)
        @Suppress("UNCHECKED_CAST")
        val reviews = store.javaClass.getDeclaredField("reviews").apply { isAccessible = true }.get(store) as Map<String, *>
        assertTrue("no empty fallback controller may be published", reviews.isEmpty())
        store.flush(); runCurrent()
        org.junit.Assert.assertArrayEquals(bytes, File(directory, "$key.json").readBytes())
        isPublished = { reviews.isNotEmpty() }
        holdPublication = true
        unavailable = false
        testScheduler.advanceTimeBy(1_000); runCurrent()
        val (resumeContext, resumeBlock) = heldResume.await()
        opening.cancel()
        dispatcher.dispatch(resumeContext, resumeBlock)
        opening.join()
        // A second observer must get a fully initialized, writable controller,
        // even though the first observer vanished during publication/resume.
        val restored = checkNotNull(store.reviewController(tab.id))
        assertTrue(restored.state.value.agentCenter)
        assertEquals("protected composer", restored.state.value.composerText)
        restored.editComment("after recovery")
        store.close(tab.id); runCurrent()
        @Suppress("UNCHECKED_CAST")
        val closings = store.javaClass.getDeclaredField("reviewClosings").apply { isAccessible = true }.get(store) as Map<String, Job>
        closings.values.toList().forEach { it.join() }
        assertEquals("after recovery", savedReviews.load(key, "h", root).composerText)
    }

    @Test fun closingAReviewFlushesAndEvictsItThenReopeningReloadsProtectedDrafts() = runTest {
        val fake = ChangesetCannedExec(ChangesetHarnessScene.Outdated)
        val draft = fake.state()
        val root = fake.root
        val key = SharedChangesetReview.workingTreeKey("h", root)
        val savedReviews = ChangesetStateFile(File(temporary.root, "reviews"))
        savedReviews.save(key, draft, host = "h", root = root)
        val tab = SharedArtifactTab("review", "h", "dev", SharedArtifactsTarget.Change(root.text,
            java.util.Base64.getEncoder().encodeToString(root.bytes), CHANGESET_TAB_MARKER), SharedArtifactsKind.Changes,
            "review", "changeset", null, 1, 1, false, null, false, null)
        val manifest = File(temporary.root, "state.json").apply {
            writeText(SharedArtifacts.encodeState(SharedArtifactsState(tabs = listOf(tab), selectedId = tab.id)))
        }
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
        val dispatcher = StandardTestDispatcher(testScheduler)
        val store = ArtifactsStore(ArtifactsStateFile(manifest), hosts,
            ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher),
            ArtifactPageForwarder(hosts, Rules()), backgroundScope, persistenceDispatcher = dispatcher,
            changesetStateFile = savedReviews)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "dev"))); runCurrent()
        val first = checkNotNull(store.reviewController(tab.id))
        first.editComment("still composing"); first.overall("latest note")
        store.close(tab.id); runCurrent()
        @Suppress("UNCHECKED_CAST")
        fun field(name: String) = store.javaClass.getDeclaredField(name).apply { isAccessible = true }.get(store) as Map<String, *>
        (field("reviewClosings").values.singleOrNull() as? kotlinx.coroutines.Job)?.join()
        assertTrue(field("reviews").isEmpty())
        assertTrue("closed snapshots must leave memory", field("reviewSnapshots").isEmpty())
        assertEquals(draft.drafts, savedReviews.load(key, "h", root).drafts)
        assertEquals("still composing", savedReviews.load(key, "h", root).composerText)
        // Model an older controller whose canceled child is still closing. B
        // begins waiting for it, then closes without ever owning a controller.
        val cleanup = CompletableDeferred<Unit>()
        val olderClose = backgroundScope.launch { cleanup.await() }
        @Suppress("UNCHECKED_CAST")
        val closingMap = field("reviewClosings") as MutableMap<String, Job>
        closingMap[key] = olderClose
        store.reopenClosed(); runCurrent()
        val b = store.state.value.tabs.single().id
        val waitingB = async { store.reviewController(b) }; runCurrent()
        assertFalse(waitingB.isCompleted)
        store.close(b); runCurrent()
        store.reopenClosed(); runCurrent()
        val waitingC = async { store.reviewController(store.state.value.tabs.single().id) }; runCurrent()
        assertFalse("C must inherit A's barrier even though B had no model", waitingC.isCompleted)
        // ON_STOP must not overwrite the protected identity while the final
        // close flush is waiting and no live controller owns this snapshot.
        @Suppress("UNCHECKED_CAST")
        val pendingSnapshots = field("reviewSnapshots") as MutableMap<String, Pair<Long, ChangesetReviewState>>
        pendingSnapshots[key] = 999L to savedReviews.load(key, "h", root)
        val scopeJob = checkNotNull(backgroundScope.coroutineContext[Job])
        val beforeFlush = scopeJob.children.toSet()
        store.flush(); runCurrent()
        scopeJob.children.filter { it !in beforeFlush }.toList().forEach { it.join() }
        assertEquals(draft.drafts, savedReviews.load(key, "h", root).drafts)
        assertEquals("still composing", savedReviews.load(key, "h", root).composerText)
        cleanup.complete(Unit)
        val reopened = checkNotNull(waitingC.await())
        assertEquals(null, waitingB.await())
        assertTrue(first !== reopened)
        assertEquals(draft.drafts, reopened.state.value.drafts)
        assertEquals("still composing", reopened.state.value.composerText)
        assertEquals("latest note", reopened.state.value.overall)
        assertFalse(reopened.state.value.busy)
    }

}
