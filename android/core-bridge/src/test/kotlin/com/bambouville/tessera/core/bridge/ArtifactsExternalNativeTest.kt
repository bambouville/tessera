package com.bambouville.tessera.core.bridge

import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class ArtifactsExternalNativeTest {
    @Before fun requireCore() { assumeTrue("host shared core required", CoreBridge.inspect() is CoreBridgeState.Ready) }

    @Test fun browserMenuLoopbackRuleAndNearMissesUseTheSharedCore() {
        for (host in listOf("localhost", "LOCALHOST.", "preview.localhost", "deep.preview.localhost", "127.0.0.1", "127.255.2.3", "127.1", "0.0.0.0", "[::1]", "::1", "[::]", "::", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.2]", "[::ffff:7fff:ffff]")) {
            assertTrue(host, SharedArtifacts.webPolicy("http://$host/a?q=1#two").loopback)
        }
        for (host in listOf("localhost.example.com", "127.example", "[::2]", "10.0.0.1", "128.0.0.1", "[::ffff:10.0.0.1]", "example.com")) {
            assertFalse(host, SharedArtifacts.webPolicy("https://$host/").loopback)
        }
        assertTrue(SharedArtifacts.webPolicy("http://user@localhost:3000/").loopback)
        assertFalse(SharedArtifacts.webPolicy("not a link").loopback)
    }

    @Test fun loopbackSpellingsRemainForwardedWhilePrivateAddressesAreDeviceFirst() {
        for (host in listOf("localhost", "LOCALHOST.", "127.1", "0x7f000001", "2130706433", "0.0.0.0", "[::]", "[::1]", "[::ffff:127.0.0.1]")) {
            val url = "http://$host/"
            assertTrue(url, SharedArtifacts.webPolicy(url).valid)
            assertTrue(url, SharedArtifacts.classifyLink(url) is SharedArtifactsLinkClass.RemoteLoopback)
            assertFalse(url, SharedArtifacts.webPolicy(url).privateNetwork)
        }
        for (host in listOf("10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "100.64.0.1", "100.127.255.255", "[fc00::1]", "[fdff::1]", "[::ffff:192.168.1.1]", "box.ts.net", "BOX.TS.NET.", "svc.internal", "box.local", "box.lan", "router.home.arpa", "build")) {
            val url = "https://$host/a"
            assertEquals(url, SharedArtifactsLinkClass.External, SharedArtifacts.classifyLink(url))
            assertTrue(url, SharedArtifacts.webPolicy(url).privateNetwork)
        }
    }

    @Test fun publicBoundariesAndMalformedEntriesNeverOfferHostFallback() {
        for (host in listOf("example.com", "example.com.", "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.169.0.1", "[fbff::1]", "[fe00::1]", "10.0.0.1.example.com")) {
            val policy = SharedArtifacts.webPolicy("http://$host/")
            assertTrue(host, policy.valid)
            assertFalse(host, policy.privateNetwork)
            assertFalse(policy.canLoadThroughHost(true, true))
        }
        for (url in listOf("https://user@example.com/", "http://user@10.0.0.1/", "https://例子.com/", "https://éxample.com/", "http://%31%32%37.0.0.1/", "http://example.com:0/", "file:///secret", "javascript:alert(1)")) {
            assertFalse(url, SharedArtifacts.webPolicy(url).valid)
        }
    }

    @Test fun privateFallbackRequiresBothNetworkFailureAndLiveHost() {
        val policy = SharedArtifacts.webPolicy("https://box.internal/")
        for (failure in listOf(false, true)) for (live in listOf(false, true)) {
            assertEquals(failure && live, policy.canLoadThroughHost(failure, live))
        }
    }

    @Test fun stateFileCodecRoundTripsExternalAlongsideLegacyPageAndFileTargets() {
        val targets = listOf(SharedArtifactsTarget.File("/README.md"), SharedArtifactsTarget.Page("http", 3000, "/"),
            SharedArtifactsTarget.Web("https://example.com/a#two"), SharedArtifactsTarget.Web("https://box.internal/a", true))
        val tabs = targets.mapIndexed { index, target -> SharedArtifactTab("t$index", "h", "build", target,
            if (index == 0) SharedArtifactsKind.Docs else SharedArtifactsKind.Pages, "tab", "quickOpen", null, 1, 2, false, null, false, null) }
        val state = SharedArtifactsState(tabs = tabs, selectedId = "t2")
        val restored = state.copy(tabs = tabs.map { if (it.id == "t3") it.copy(target = SharedArtifactsTarget.Web("https://box.internal/a"), currentURL = "https://box.internal/a") else it })
        assertEquals(restored, SharedArtifacts.decodeState(SharedArtifacts.encodeState(state)))
        val files = SharedArtifacts.splitState(state)
        assertEquals(restored, SharedArtifacts.joinState(files.stateJSON, files.blobs))
        assertTrue(tabs[2].isExternal)
        assertFalse(tabs[1].isExternal)
        assertFalse(tabs[3].isExternal)
    }

    @Test fun canonicalPrivateDestinationsCarryTheBrowserHostAndPort() {
        for ((url, host, port) in listOf(
            Triple("http://10.1:8080/a?q=1#two", "10.0.0.1", 8080),
            Triple("https://0x0a000001/a", "10.0.0.1", 443),
            Triple("http://167772161/", "10.0.0.1", 80),
            Triple("https://[fd12::abc]:8443/a", "fd12::abc", 8443),
            Triple("http://[fc00::1]/", "fc00::1", 80),
        )) {
            val policy = SharedArtifacts.webPolicy(url)
            assertTrue(url, policy.privateNetwork)
            assertEquals(url, host, policy.destination?.host)
            assertEquals(url, port, policy.destination?.port)
        }
        for (url in listOf("http://10.1:0/", "http://10.1:bad/", "http://u@10.1/", "http://[fc00:::1]/")) {
            assertNull(url, SharedArtifacts.webPolicy(url).destination)
        }
    }

    @Test fun committedWebAddressRoundTripsWithoutChangingTheSubmittedTarget() {
        val target = SharedArtifactsTarget.Web("https://example.com/a")
        val tab = SharedArtifactTab("e", "h", "build", target, SharedArtifactsKind.Pages, "page", "quickOpen", null, 1, 1, false, null, false, null)
        val original = SharedArtifactsState(tabs = listOf(tab), selectedId = "e")
        val action = SharedArtifactsAction.WebNavigationCommitted("e", "http://other.example/b#two", 2)
        val committed = SharedArtifacts.reduce(original, action)
        assertNull(committed.navigatedPath)
        assertEquals(target, committed.state.tabs[0].target)
        assertEquals(action.url, committed.state.tabs[0].currentURL)
        assertEquals(committed.state, SharedArtifacts.decodeState(SharedArtifacts.encodeState(committed.state)))
        assertEquals(committed.state, SharedArtifacts.reduce(committed.state, action.copy(url = "file:///secret")).state)
        val submitted = SharedArtifacts.reduce(committed.state, SharedArtifactsAction.Navigate("e", target, "page", 3))
        assertNull(submitted.state.tabs[0].currentURL)
    }

    @Test fun webCommitReusesUnrelatedDiffTabObjects() {
        val diff = SharedArtifactTab("diff", "h", "build", SharedArtifactsTarget.Change("/a", "+line\n".repeat(40_000), "+1"),
            SharedArtifactsKind.Changes, "a", "agentEdit", null, 1, 1, false, null, false, null)
        val web = diff.copy(id = "web", target = SharedArtifactsTarget.Web("http://build.internal/", throughHost = true),
            kind = SharedArtifactsKind.Pages)
        val state = SharedArtifactsState(tabs = listOf(diff, web), selectedId = diff.id)
        val action = SharedArtifactsAction.WebNavigationCommitted(web.id, "http://build.internal/latest", 2)
        val result = SharedArtifacts.reduceWebNavigationCommitted(state, action)
        assertSame(diff, result.state.tabs.first())
        assertEquals(action.url, result.state.tabs.last().currentURL)
        assertEquals(diff.id, result.focusedTabId)
        assertSame(result.state, SharedArtifacts.reduceWebNavigationCommitted(result.state, action.copy(url = "http://reports.internal/")).state)
        assertEquals(listOf(diff.id, web.id), SharedArtifacts.overview(result.state, SharedArtifactsFilter.All, "").groups.single().tabIds)
        val overviewInput = ArtifactsJson.encode(result.state, includeDiff = false)
        assertEquals("", overviewInput.getJSONArray("tabs").getJSONObject(0).getJSONObject("target").getString("diff"))
    }

    @Test fun titleLearnedMatchesFullReductionAndReusesUnrelatedTabs() {
        val diff = SharedArtifactTab("diff", "h", "build", SharedArtifactsTarget.Change("/a", "+line\n".repeat(40_000), "+1"),
            SharedArtifactsKind.Changes, "a", "agentEdit", null, 1, 1, false, null, false, null)
        val web = diff.copy(id = "web", target = SharedArtifactsTarget.Web("https://example.org/"),
            kind = SharedArtifactsKind.Pages, currentURL = "https://example.org/next")
        val state = SharedArtifactsState(tabs = listOf(diff, web), selectedId = diff.id, filter = SharedArtifactsFilter.Changes)
        val action = SharedArtifactsAction.TitleLearned(web.id, "Next", 2)
        val result = SharedArtifacts.reduceTitleLearned(state, action)
        assertEquals(SharedArtifacts.reduce(state, action), result)
        assertSame(diff, result.state.tabs.first())
        assertSame(result.state, SharedArtifacts.reduceTitleLearned(result.state, action).state)
        assertSame(state, SharedArtifacts.reduceTitleLearned(state, action.copy(title = "")).state)
        assertSame(state, SharedArtifacts.reduceTitleLearned(state, action.copy(tabId = "missing")).state)
    }
}
