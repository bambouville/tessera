package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.forwarding.PortForwardRule
import com.bambouville.tessera.forwarding.PortForwardRuleStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class ArtifactsExternalStoreTest {
    @get:Rule val temporary = TemporaryFolder()
    @Before fun requireCore() { assumeTrue("host shared core required", CoreBridge.inspect() is CoreBridgeState.Ready) }
    private class Rules : PortForwardRuleStore {
        override fun observe(hostId: String) = MutableStateFlow(emptyList<PortForwardRule>())
        override suspend fun replace(hostId: String, rules: List<PortForwardRule>) = error("must not save a rule")
        override suspend fun delete(hostId: String) = Unit
    }

    @Test fun typedWebAddressesAndPagePopupsOpenDeviceTabsWithoutAnyLiveHost() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() }, findOpenable = { null })
        val loader = ArtifactContentLoader(temporary.newFolder("cache"), hosts::files, ioDispatcher = dispatcher)
        val store = ArtifactsStore(ArtifactsStateFile(temporary.newFile("state.json")), hosts, loader,
            ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope, persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "build", null)))
        runCurrent()
        val outcome = store.quickOpen("https://example.com/article#two", "h") as ArtifactQuickOpenOutcome.Opened
        val first = checkNotNull(store.tab(outcome.tabId))
        assertTrue(first.isExternal)
        assertEquals("https://example.com/article#two", (store.content(first.id) as ArtifactContent.ExternalPage).url)
        assertNull(store.filesReconnect(first.id))
        assertTrue(store.presentation(first.id).canRefresh)
        assertFalse(store.canLoadThroughHost(first.id, "https://box.internal/", true))
        store.loadThroughHost(first.id, "https://box.internal/", true)
        runCurrent()
        assertTrue(checkNotNull(store.tab(first.id)).isExternal)
        store.setForeground(true); store.noteVisible(first.id); runCurrent()
        store.openExternal("http://127.1/", first)
        runCurrent()
        assertEquals(2, store.state.value.tabs.size)
        assertTrue(store.state.value.tabs.all { it.hostId == "h" && it.isExternal })
    }

    @Test fun acceptedBraceAndBracketUrlsOpenThroughTheRealStore() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() }, findOpenable = { null })
        val loader = ArtifactContentLoader(temporary.newFolder("paths-cache"), hosts::files, ioDispatcher = dispatcher)
        val store = ArtifactsStore(ArtifactsStateFile(temporary.newFile("paths-state.json")), hosts, loader,
            ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher), backgroundScope, persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "build", null)))
        runCurrent()
        for (url in listOf("https://example.com/{id}", "https://example.com/a[b]")) {
            store.open(com.bambouville.tessera.design.ArtifactOpenRequest.Web("h", url, com.bambouville.tessera.design.ArtifactOpenOrigin.TerminalLink))
            runCurrent()
            val opened = checkNotNull(store.state.value.tabs.find { (it.target as? SharedArtifactsTarget.Web)?.url == url })
            assertEquals("example.com", opened.title)
            assertEquals(url, (store.content(opened.id) as ArtifactContent.ExternalPage).url)
        }
    }

    @Test fun crossOriginCommitsSurviveViewEvictionAndStoreRestore() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val hosts = ArtifactsLiveHosts(findFiles = { null }, findContext = { null }, findForwarding = { emptyList() }, findOpenable = { null })
        val file = ArtifactsStateFile(temporary.newFile("restore-state.json"))
        val loader = ArtifactContentLoader(temporary.newFolder("restore-cache"), hosts::files, ioDispatcher = dispatcher)
        val store = ArtifactsStore(file, hosts, loader, ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher),
            backgroundScope, persistenceDispatcher = dispatcher)
        store.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "build", null)))
        runCurrent()
        val initial = "https://example.com/a"
        val current = "http://other.example/b#two"
        val id = (store.quickOpen(initial, "h") as ArtifactQuickOpenOutcome.Opened).tabId
        val target = checkNotNull(store.tab(id)).target
        val reading = store.browserReading
        val page = reading.page(id, "h", initial, null, 0, external = true,
            onCommittedUrl = { store.webNavigationCommitted(id, it, target) })
        page.state.value = page.state.value.copy(url = current)
        page.onCommittedUrl(current)
        reading.hide()
        store.trimReadingMemory()
        assertNull(reading.retainedPage(id))
        assertEquals(current, checkNotNull(store.tab(id)).currentURL)
        val recreated = reading.page(id, "h", initial, null, 0, external = true, committedUrl = store.tab(id)?.currentURL)
        assertEquals(current, recreated.state.value.url)
        assertNull("a failed restore must not retry the opening URL", recreated.readingFallbackAddress())
        // Even a fresh reading owner can restore from the tab model alone.
        assertEquals(current, ArtifactBrowserReadingStore().page(id, "h", initial, null, 0, external = true,
            committedUrl = store.tab(id)?.currentURL).state.value.url)
        store.webNavigationCommitted(id, "file:///secret", target)
        assertEquals(current, checkNotNull(store.tab(id)).currentURL)
        store.flush()
        runCurrent()
        val restored = ArtifactsStore(file, hosts, loader, ArtifactPageForwarder(hosts, Rules(), ioDispatcher = dispatcher),
            backgroundScope, persistenceDispatcher = dispatcher)
        restored.updateHosts(listOf(SharedArtifactsQuickOpenHost("h", "build", null)))
        runCurrent()
        assertEquals(current, checkNotNull(restored.tab(id)).currentURL)
        assertEquals(target, checkNotNull(restored.tab(id)).target)
    }
}
