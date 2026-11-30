package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.CoreBridge
import com.bambouville.tessera.core.bridge.CoreBridgeState
import com.bambouville.tessera.core.bridge.SharedArtifactsQuickOpenHost
import com.bambouville.tessera.core.bridge.SharedArtifactsTarget
import com.bambouville.tessera.design.ArtifactOpenOrigin
import com.bambouville.tessera.design.ArtifactOpenRequest
import com.bambouville.tessera.forwarding.ArtifactLiveForwardingRegistry
import com.bambouville.tessera.forwarding.BoundForwardEndpoint
import com.bambouville.tessera.forwarding.PortForwardRule
import com.bambouville.tessera.forwarding.PortForwardRuleStore
import com.bambouville.tessera.forwarding.PortForwardingLease
import java.io.File
import java.util.UUID
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.assertSame
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * The browser's open, navigate and reopen paths through the real shared
 * reducer, with a fake forwarding session: nothing here connects.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class ArtifactsBrowserStoreNativeTest {
    @get:Rule val temporary = TemporaryFolder()
    @Before fun requireNativeCore() { assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready) }

    private class Rules : PortForwardRuleStore {
        val value = MutableStateFlow(emptyList<PortForwardRule>())
        override fun observe(hostId: String) = value
        override suspend fun replace(hostId: String, rules: List<PortForwardRule>) { value.value = rules }
        override suspend fun delete(hostId: String) { value.value = emptyList() }
    }
    private class Lease : PortForwardingLease {
        override val bound = BoundForwardEndpoint("127.0.0.1", 45_555)
        override val activeConnectionCount = MutableStateFlow(0)
        override val isOpen = MutableStateFlow(true)
        override fun close() { isOpen.value = false }
    }

    private val host = UUID.randomUUID().toString()
    private val session = UUID.randomUUID().toString()
    private val leases = mutableListOf<Lease>()
    private val provider = ArtifactLiveForwardingRegistry.publishAcquirer(session, { true }, { Lease().also { leases += it } })
    private val registration = ArtifactLiveForwardingRegistry.register(host, session, MutableStateFlow(emptyMap())) { true }

    @After fun closeRegistry() { registration.close(); provider.close() }

    private fun TestScope.store(): ArtifactsStore {
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findOpenable = { null })
        val dispatcher = StandardTestDispatcher(testScheduler)
        val store = ArtifactsStore(ArtifactsStateFile(File(temporary.root, "state.json")), hosts,
            ArtifactContentLoader(File(temporary.root, "cache"), hosts::files, ioDispatcher = dispatcher),
            ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope,
            { 100L }, persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost(host, "devbox")))
        runCurrent()
        return store
    }

    private suspend fun ArtifactsStore.typed(input: String, placement: ArtifactOpenPlacement = ArtifactOpenPlacement.NewTab): String =
        (quickOpen(input, host, placement) as ArtifactQuickOpenOutcome.Opened).tabId

    private fun ArtifactsStore.page(id: String) = content(id) as ArtifactContent.ForwardedPage

    @Test fun typedOpensOnOnePortAreNewTabsThatShareOneForward() = runTest {
        val store = store()
        val root = store.typed("localhost:8001")
        val laptop = store.typed("localhost:8001/laptop.html")
        val again = store.typed("localhost:8001/laptop.html")
        runCurrent()
        assertEquals("the identical address opens a third tab", 3, setOf(root, laptop, again).size)
        assertEquals(3, store.state.value.tabs.size)
        assertEquals(SharedArtifactsTarget.Page("http", 8001, "/"), store.tab(root)?.target)
        assertEquals(SharedArtifactsTarget.Page("http", 8001, "/laptop.html"), store.tab(laptop)?.target)
        assertEquals(SharedArtifactsTarget.Page("http", 8001, "/laptop.html"), store.tab(again)?.target)
        assertEquals("http://127.0.0.1:45555/", store.page(root).url)
        assertEquals("http://127.0.0.1:45555/laptop.html", store.page(laptop).url)
        assertTrue(store.page(again).isEphemeral)
        assertEquals("one forward serves every tab on the port", 1, leases.size)
        store.close(root); runCurrent()
        assertTrue("closing one tab keeps the forward its siblings use", leases.single().isOpen.value)
        store.close(laptop); runCurrent()
        assertTrue(leases.single().isOpen.value)
        store.close(again); runCurrent()
        assertFalse("the last tab closes the forward", leases.single().isOpen.value)
    }

    @Test fun automaticOpensFocusTheExactTabAndTheAddressBarNavigatesItsOwnTab() = runTest {
        val store = store()
        val root = store.typed("localhost:8001")
        val laptop = store.typed("localhost:8001/laptop.html")
        runCurrent()
        store.select(root); runCurrent()
        // Terminal selections, agent follows and Open in Artifacts still dedupe.
        store.open(ArtifactOpenRequest.Page(host, "http", 8001, "/laptop.html", ArtifactOpenOrigin.TerminalSelection)); runCurrent()
        assertEquals(2, store.state.value.tabs.size)
        assertEquals(laptop, store.state.value.selectedId)

        val before = store.page(root)
        assertEquals(root, store.typed("localhost:8001/docs/?q=1", ArtifactOpenPlacement.Navigate(root)))
        runCurrent()
        assertEquals(2, store.state.value.tabs.size)
        assertEquals(root, store.state.value.selectedId)
        assertEquals(SharedArtifactsTarget.Page("http", 8001, "/docs/?q=1"), store.tab(root)?.target)
        val after = store.page(root)
        assertEquals("the viewer keeps its origin and history", "http://127.0.0.1:45555/docs/?q=1", after.url)
        assertTrue(after.navigation > before.navigation)
        // Return on the unchanged address loads it again, as a browser does.
        store.typed("localhost:8001/docs/?q=1", ArtifactOpenPlacement.Navigate(root)); runCurrent()
        assertTrue(store.page(root).navigation > after.navigation)
        assertEquals(1, leases.size)
        assertEquals("the other tab is untouched", "http://127.0.0.1:45555/laptop.html", store.page(laptop).url)
    }

    @Test fun automaticPathsAndCommittedLocationsUseSeparateTabsAndExactFocusDoesNotReload() = runTest {
        val store = store()
        fun request(path: String) = ArtifactOpenRequest.Page(host, "http", 8001, path, ArtifactOpenOrigin.TerminalLink)
        store.open(request("/a")); runCurrent()
        val a = store.state.value.selectedId!!
        store.open(request("/b")); runCurrent()
        val b = store.state.value.selectedId!!
        assertNotEquals(a, b)
        val before = store.page(a)
        store.open(request("/a")); runCurrent()
        assertEquals(a, store.state.value.selectedId)
        assertSame(before, store.page(a))
        store.webNavigationCommitted(a, "http://127.0.0.1:45555/moved?q#one", store.tab(a)!!.target)
        assertEquals("http://localhost:8001/moved?q#one", store.tab(a)?.currentURL)
        store.open(request("/moved?q#one")); runCurrent()
        assertEquals(a, store.state.value.selectedId)
        assertSame(before, store.page(a))
        store.open(request("/moved?q#two")); runCurrent()
        assertEquals(a, store.state.value.selectedId)
        assertTrue(store.page(a).navigation > before.navigation)
        assertEquals("http://127.0.0.1:45555/moved?q#two", store.page(a).url)
        assertEquals(1, leases.size)
        store.open(request("/a")); runCurrent()
        val old = store.state.value.selectedId!!
        assertNotEquals(a, old)
        assertEquals(3, store.state.value.tabs.size)
        assertEquals(b, store.typed("localhost:8001/b", ArtifactOpenPlacement.Automatic))
        runCurrent()
        store.open(request("/c")); runCurrent()
        assertEquals(4, store.state.value.tabs.size)
        assertEquals(SharedArtifactsTarget.Page("http", 8001, "/c"), store.tab(store.state.value.selectedId!!)?.target)
        assertEquals(1, leases.size)
        store.close(a); runCurrent()
        assertTrue(leases.single().isOpen.value)
    }

    @Test fun learningPageTitlesKeepsOpenDiffTabObjects() = runTest {
        val store = store()
        repeat(2) { index ->
            store.open(ArtifactOpenRequest.Change(host, "/work/$index.txt", "+line\n".repeat(40_000), "+1", ArtifactOpenOrigin.AgentEdit))
        }
        runCurrent()
        val pageId = store.typed("localhost:8001")
        runCurrent()
        store.webNavigationCommitted(pageId, "http://127.0.0.1:45555/next", store.tab(pageId)!!.target)
        val before = store.state.value
        val page = store.tab(pageId)!!
        val diffs = before.tabs.filter { it.target is SharedArtifactsTarget.Change }
        assertEquals("http://localhost:8001/next", page.currentURL)
        assertEquals(2, diffs.size)

        store.titleLearned(pageId, "Next page"); runCurrent()
        assertEquals(page.copy(title = "Next page"), store.tab(pageId))
        assertEquals(before.selectedId, store.state.value.selectedId)
        assertEquals(before.tabs.map { it.id }, store.state.value.tabs.map { it.id })
        diffs.forEach { assertSame(it, store.tab(it.id)) }
    }

    @Test fun nativeDocumentLinksReplaceTheirTabEvenWhenTheDestinationIsOpen() = runTest {
        val store = store()
        fun request(path: String, owner: String = host) = ArtifactOpenRequest.File(owner, path, ArtifactOpenOrigin.DocumentLink)
        store.open(request("/docs/guide.md")); runCurrent()
        val source = store.state.value.selectedId!!
        val staged = temporary.newFile("setup.md").apply { writeText("# Setup\n") }
        store.open(request("/docs/setup.md").copy(stagedFile = staged)); runCurrent()
        val destination = store.state.value.selectedId!!
        val original = store.tab(source)!!
        assertTrue(store.openDocumentLink(request("/docs/setup.md"), original)); runCurrent()
        assertEquals("viewer links do not focus an existing destination tab", source, store.state.value.selectedId)
        assertEquals(2, store.state.value.tabs.size)
        assertEquals(SharedArtifactsTarget.File("/docs/setup.md"), store.tab(source)?.target)
        assertEquals("setup.md", store.tab(source)?.title)
        assertEquals("/docs/setup.md", artifactTabAddress(store.tab(source)!!))
        assertEquals(SharedArtifactsTarget.File("/docs/setup.md"), store.tab(destination)?.target)
        assertEquals("# Setup\n", (store.content(source) as ArtifactContent.Document).file.readText())
        assertFalse(store.openDocumentLink(request("/docs/stale.md"), original))
        val current = store.tab(source)!!
        val otherHost = UUID.randomUUID().toString()
        // The store refuses hosts it does not know, so the other host must be configured.
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost(host, "devbox"), SharedArtifactsQuickOpenHost(otherHost, "builder"))); runCurrent()
        assertTrue(store.openDocumentLink(request("/docs/setup.md", otherHost), current)); runCurrent()
        assertNotEquals(source, store.state.value.selectedId)
        assertEquals(otherHost, store.tab(store.state.value.selectedId!!)?.hostId)
        assertTrue(store.openDocumentLink(ArtifactOpenRequest.Page(host, "http", 3000, "/", ArtifactOpenOrigin.DocumentLink), current)); runCurrent()
        assertNotEquals(source, store.state.value.selectedId)
        assertEquals(SharedArtifactsTarget.File("/docs/setup.md"), store.tab(source)?.target)
        assertTrue(store.openDocumentLink(request("/docs/notes.txt"), current)); runCurrent()
        assertEquals(source, store.state.value.selectedId)
        assertEquals("a previously unopened document also replaces the source", 4, store.state.value.tabs.size)
        assertEquals("notes.txt", store.tab(source)?.title)
        store.open(request("/docs/guide.md")); runCurrent()
        assertNotEquals("app-level opens keep their automatic placement", source, store.state.value.selectedId)
        assertEquals(SharedArtifactsTarget.File("/docs/notes.txt"), store.tab(source)?.target)
    }

    @Test fun externalAppOpensMatchCommittedLocationsAndForeignViewerLinksRemainSeparate() = runTest {
        val store = store()
        val request = ArtifactOpenRequest.Web(host, "https://example.org/a", ArtifactOpenOrigin.TerminalLink)
        store.open(request); runCurrent()
        val id = store.state.value.selectedId!!
        val before = store.content(id)
        store.webNavigationCommitted(id, "https://other.example.org/b#one", store.tab(id)!!.target)
        store.open(ArtifactOpenRequest.Web(host, "https://other.example.org/b#one", ArtifactOpenOrigin.TerminalLink)); runCurrent()
        assertEquals(id, store.state.value.selectedId)
        assertEquals(before, store.content(id))
        store.open(ArtifactOpenRequest.Web(host, "https://other.example.org/b#two", ArtifactOpenOrigin.TerminalLink)); runCurrent()
        assertEquals(id, store.state.value.selectedId)
        assertTrue((store.content(id) as ArtifactContent.ExternalPage).navigation > (before as ArtifactContent.ExternalPage).navigation)
        store.open(request); runCurrent()
        assertEquals(2, store.state.value.tabs.size)
        assertNotEquals(id, store.state.value.selectedId)
        val source = store.tab(id)!!
        // A popup opens only from the page on screen.
        store.openExternal("https://foreign.example.org/next", source); runCurrent()
        assertEquals(2, store.state.value.tabs.size)
        store.setForeground(true); store.noteVisible(source.id); runCurrent()
        store.openExternal("https://foreign.example.org/next", source); runCurrent()
        val external = store.state.value.selectedId
        store.openExternal("https://foreign.example.org/next", source); runCurrent()
        assertEquals(4, store.state.value.tabs.size)
        assertNotEquals(external, store.state.value.selectedId)
        assertEquals(SharedArtifactsTarget.Web("https://foreign.example.org/next"), store.tab(store.state.value.selectedId!!)?.target)
    }

    @Test fun anotherPortNavigatesInPlaceAndMovesTheTabToItsOwnForward() = runTest {
        val store = store()
        val root = store.typed("localhost:8001")
        val sibling = store.typed("localhost:8001/laptop.html")
        runCurrent()
        assertEquals(root, store.typed("localhost:9000/", ArtifactOpenPlacement.Navigate(root)))
        runCurrent()
        assertEquals(SharedArtifactsTarget.Page("http", 9000, "/"), store.tab(root)?.target)
        assertEquals(2, leases.size)
        assertTrue("the sibling still holds port 8001", leases[0].isOpen.value)
        store.close(sibling); runCurrent()
        assertFalse(leases[0].isOpen.value)
        assertTrue(leases[1].isOpen.value)
    }

    @Test fun navigatingAPageTabToAFileReleasesItsForward() = runTest {
        val store = store()
        val root = store.typed("localhost:8001")
        runCurrent()
        assertTrue(leases.single().isOpen.value)
        assertEquals(root, store.typed("/work/notes.md", ArtifactOpenPlacement.Navigate(root)))
        runCurrent()
        assertEquals(SharedArtifactsTarget.File("/work/notes.md"), store.tab(root)?.target)
        assertEquals("notes.md", store.tab(root)?.title)
        assertFalse(leases.single().isOpen.value)
        assertEquals(ArtifactContent.Unavailable(ArtifactUnavailable.Offline), store.content(root))
        assertEquals(1, store.state.value.tabs.size)
    }

    @Test fun reopenClosedBringsBackTheLastClosedTabAsANewTabAndForgetsRemovedHosts() = runTest {
        val store = store()
        store.open(ArtifactOpenRequest.File(host, "/work/a.md", ArtifactOpenOrigin.Files)); runCurrent()
        store.open(ArtifactOpenRequest.File(host, "/work/b.md", ArtifactOpenOrigin.Files)); runCurrent()
        val b = store.state.value.tabs.single { it.target == SharedArtifactsTarget.File("/work/b.md") }
        store.setPinned(b.id, true); runCurrent()
        store.close(b.id); runCurrent()
        assertEquals(1, store.state.value.tabs.size)
        store.reopenClosed(); runCurrent()
        val reopened = store.state.value.tabs.single { it.target == SharedArtifactsTarget.File("/work/b.md") }
        assertNotEquals(b.id, reopened.id)
        assertTrue(reopened.pinned)
        assertEquals(reopened.id, store.state.value.selectedId)
        assertEquals("files", reopened.origin)
        store.reopenClosed(); runCurrent()
        assertEquals("nothing else was closed", 2, store.state.value.tabs.size)
        store.closeAll(host); runCurrent()
        store.updateHosts(emptyList()); runCurrent()
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost(host, "devbox"))); runCurrent()
        store.reopenClosed(); runCurrent()
        assertTrue("a removed host's closed tabs cannot come back", store.state.value.tabs.isEmpty())
    }

    @Test fun shareOffersFilesOnlyAndNeverAnUndownloadedOne() = runTest {
        val store = store()
        store.open(ArtifactOpenRequest.File(host, "/work/a.md", ArtifactOpenOrigin.Files)); runCurrent()
        val file = store.state.value.tabs.single().id
        assertEquals(ArtifactShare.Unavailable(ARTIFACT_SHARE_NOT_DOWNLOADED), store.share(file))
        val page = store.typed("localhost:8001"); runCurrent()
        assertNull("a forwarded page has no share control", store.share(page))
    }
}
