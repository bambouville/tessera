package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.*
import com.bambouville.tessera.forwarding.*
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.async
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class ChangesetEntryPointTest {
    @get:Rule val temporary = TemporaryFolder()
    @Before fun core() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }
    private class Rules : PortForwardRuleStore {
        private val rules = MutableStateFlow(emptyList<PortForwardRule>())
        override fun observe(hostId: String) = rules
        override suspend fun replace(hostId: String, rules: List<PortForwardRule>) { this.rules.value = rules }
        override suspend fun delete(hostId: String) { rules.value = emptyList() }
    }
    @Test fun repositoryWithUnreadableChangedFileKeepsItsEntryButNonRepositoryHidesIt() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        var noRepository = false
        val locate = SharedChangesetReview.command(ChangesetCommandRequest("locate", fake.root)).shell
        val registration = ChangesetExecRegistry.register("fixture", { true }, ChangesetExec { shell, bound ->
            if (shell == locate && !noRepository) fake.run(shell, bound)
            else ChangesetExecResult("\nTESSERA_CHANGESET_EXIT:128\n".encodeToByteArray(), "cannot read".encodeToByteArray(), 0)
        })
        try {
            val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
            // Test dispatchers: setForeground waits for state loading, which must
            // finish within runCurrent() rather than on a real IO thread.
            val dispatcher = StandardTestDispatcher(testScheduler)
            val store = ArtifactsStore(ArtifactsStateFile(File(temporary.root, "state.json")), hosts,
                ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher),
                ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope, persistenceDispatcher = dispatcher)
            store.setForeground(true)
            runCurrent()
            val found = store.locate("fixture", fake.root.text)
            assertNotNull(found); assertEquals(-1, found!!.count)
            noRepository = true
            assertNull(store.locate("fixture", fake.root.text))
        } finally { registration.close() }
    }
    @Test fun sessionExecRouteMakesTheHostLiveWithoutAFilesChannelAndBumpsTheRevision() = runTest {
        // A change set opened from an agent streams over the session's exec route; its header and the
        // overview must not say Offline just because no Files channel was ever opened (P2 promo take).
        var connected = false
        val registration = ChangesetExecRegistry.register("live-fixture", { connected }, ChangesetExec { _, _ ->
            error("liveness must never execute a command")
        })
        try {
            val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
            val dispatcher = StandardTestDispatcher(testScheduler)
            val store = ArtifactsStore(ArtifactsStateFile(File(temporary.root, "live.json")), hosts,
                ArtifactContentLoader(File(temporary.root, "live-cache"), hosts::files, ioDispatcher = dispatcher),
                ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope, persistenceDispatcher = dispatcher)
            store.updateHosts(listOf(SharedArtifactsQuickOpenHost("live-fixture", "dev")))
            store.setForeground(true); advanceTimeBy(1_100); runCurrent()
            assertFalse(store.hasLiveSession("live-fixture"))
            val before = store.revision.value
            connected = true
            assertFalse("a session's exec route is not a Files channel", store.isLive("live-fixture"))
            assertTrue(store.hasLiveSession("live-fixture"))
            advanceTimeBy(1_100); runCurrent()
            assertTrue("the liveness pass must bump the revision so the header recomposes", store.revision.value > before)
            val connectedRevision = store.revision.value
            connected = false
            advanceTimeBy(1_100); runCurrent()
            assertFalse(store.hasLiveSession("live-fixture"))
            assertTrue(store.revision.value > connectedRevision)
        } finally { registration.close() }
    }
    @Test fun lookupAvailabilityTracksForegroundAndConnectionWithoutPollingOrExec() = runTest {
        var connected = false
        var route = 1
        val registration = ChangesetExecRegistry.register("retry-fixture", { connected }, ChangesetExec { _, _ ->
            error("availability must never execute a command")
        }, routeKey = { route.toString() })
        try {
            val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
            val dispatcher = StandardTestDispatcher(testScheduler)
            val store = ArtifactsStore(ArtifactsStateFile(File(temporary.root, "retry.json")), hosts,
                ArtifactContentLoader(File(temporary.root, "retry-cache"), hosts::files, ioDispatcher = dispatcher),
                ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope, persistenceDispatcher = dispatcher)
            val seen = mutableListOf<String?>()
            backgroundScope.launch { store.availability("retry-fixture").collect { seen += it } }
            runCurrent()
            store.setForeground(true); runCurrent()
            assertEquals(listOf<String?>(null), seen)
            connected = true; ArtifactLiveFilesRegistry.changed(); runCurrent()
            val first = seen.last(); assertNotNull(first)
            store.setForeground(false); runCurrent()
            assertNull(seen.last())
            store.setForeground(true); runCurrent()
            assertNotEquals(first, seen.last()); assertNotNull(seen.last())
            val unchangedCount = seen.size
            ArtifactLiveFilesRegistry.changed(); runCurrent()
            assertEquals("unrelated registry changes must not retry", unchangedCount, seen.size)
            val beforeRapidReturn = seen.last()
            // Do not give the observer a turn between suspension and return.
            store.setForeground(false); store.setForeground(true); runCurrent()
            assertNotNull(seen.last()); assertNotEquals(beforeRapidReturn, seen.last())
            val beforeReconnect = seen.last()
            connected = false; ArtifactLiveFilesRegistry.changed()
            connected = true; route++; ArtifactLiveFilesRegistry.changed(); runCurrent()
            assertNotNull(seen.last()); assertNotEquals(beforeReconnect, seen.last())
        } finally { registration.close() }
    }

    @Test fun openingAndReopeningAReviewNeverDuplicatesItsWorkingTreeTab() = runTest {
        val fake = ChangesetCannedExec(); fake.prepare()
        val registration = ChangesetExecRegistry.register("fixture", { true }, fake)
        try {
            val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() })
            val dispatcher = StandardTestDispatcher(testScheduler)
            val store = ArtifactsStore(ArtifactsStateFile(File(temporary.root, "tabs.json")), hosts,
                ArtifactContentLoader(File(temporary.root, "documents"), hosts::files, ioDispatcher = dispatcher),
                ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope, persistenceDispatcher = dispatcher)
            store.updateHosts(listOf(SharedArtifactsQuickOpenHost("fixture", "fixture")))
            suspend fun open() {
                val opened = async(start = CoroutineStart.UNDISPATCHED) { store.opened.first() }
                store.open("fixture", fake.root.text, null, null)
                opened.await()
            }
            open(); open()
            assertEquals(1, store.state.value.tabs.size)
            val first = store.state.value.tabs.single()
            assertTrue(first.isChangeset()); assertEquals(fake.root, first.changesetRoot())
            store.close(first.id); runCurrent()
            open()
            store.reopenClosed(); runCurrent()
            assertEquals(1, store.state.value.tabs.size)
        } finally { registration.close() }
    }

}
