package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.core.bridge.SharedAgentValue
import com.bambouville.tessera.core.bridge.SharedArtifactsLinkClass
import com.bambouville.tessera.design.ArtifactOpenOrigin
import com.bambouville.tessera.design.ArtifactOpenRequest
import com.bambouville.tessera.design.ArtifactOpener
import com.bambouville.tessera.files.RemoteSelectionPathResolver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The transcript menu decision against the real shared link classifier and
 * the terminal's real path gate (no stand-ins for either).
 */
class AgentTranscriptSelectionTest {
    private val connected = AgentSelectionContext("host-1", "live-1", sessionConnected = true, openerAvailable = true)
    private val disconnected = connected.copy(sessionConnected = false)
    private val unbound = AgentSelectionContext("host-1", null, sessionConnected = false, openerAvailable = true)

    @Test fun fileLinkDestinationsDecodeAndDropOnlyEditorLocations() {
        val cases = mapOf(
            "/srv/report.md" to "/srv/report.md",
            "~/notes.md:12" to "~/notes.md",
            "~/x" to "~/x",
            "file:///srv/my%20report%2Bv1.md:12:3" to "/srv/my report+v1.md",
            "file://localhost/srv/report.md#L2" to "/srv/report.md",
            "docs/report.md#L12" to "docs/report.md",
            "../report.md#L12-L30" to "../report.md",
            "README.md:12:3" to "README.md",
            "README.md:12#L3" to "README.md",
            "LICENSE" to "LICENSE",
            "/srv/a+b%2520.md" to "/srv/a+b%20.md",
            "/srv/x%3A12%23L3" to "/srv/x:12#L3",
            "file:///srv/report%23L12" to "/srv/report#L12",
            "file:///srv/report%3A12" to "/srv/report:12",
            "docs/report.md#intro" to "docs/report.md",
            "docs/report.md?mode=raw#intro" to "docs/report.md",
            "docs/report.md:12:3?mode=raw#L4" to "docs/report.md",
            "file:///srv/report.md:12?mode=raw#intro" to "/srv/report.md",
            "file:///srv/a+b.md" to "/srv/a+b.md",
            "docs/my report.md" to "docs/my report.md",
            "docs/my%20report.md" to "docs/my report.md",
            "docs/report%3Fraw%23intro" to "docs/report?raw#intro",
            "/srv/report.md." to "/srv/report.md.",
            "/srv/report.md%20" to "/srv/report.md ",
            "/srv/%FF.md" to "/srv/�.md",
        )
        cases.forEach { (destination, expected) -> assertEquals(destination, expected, agentTranscriptLinkPath(destination)) }
        for (destination in listOf(
            "",
            "https://example.com/a:12#L9",
            "http://localhost:8000/a",
            "mailto:a@b.com",
            "tel:123",
            "ssh://host/a",
            "#section",
            "?query",
            "file://other-host/a",
            "file:///bad%ZZ",
            "file://user@localhost/a",
            "file:relative",
            "file:///a[b]",
            "file:///a\\b",
            "file:///a#bad\u0001fragment",
            "file:///a#b#c",
            "/bad%00path",
            "/bad%7Fpath",
            "/bad%C2%85path",
            "a".repeat(4097),
        )) {
            assertEquals(destination, null, agentTranscriptLinkPath(destination))
        }
    }

    @Test fun tappingFileLinksUsesTheSelectionActionAndHostFallbackAndReportsMissingDirectory() {
        val opened = mutableListOf<ArtifactOpenRequest>()
        val routed = mutableListOf<String>()
        val misses = mutableListOf<String>()
        var live = true
        var cwd: String? = "/srv/app"
        val scope = AgentTranscriptSelectionScope(
            AgentTranscriptSelectionActions({ live }, { _, action, text ->
                assertEquals(AgentSelectionPathAction.OpenInArtifacts, action)
                routed += text
            }, { misses += it }, { error("must not connect") }),
            { thread("live-1") }, ArtifactOpener { opened += it }, directory = { cwd }, beforeLeaving = {},
        )
        assertTrue(scope.openLinkPath("docs/report.md#L1-L20"))
        assertTrue(scope.openLinkPath("~/report.md:2"))
        assertEquals(listOf("/srv/app/docs/report.md", "~/report.md").map(RemoteSelectionPathResolver::exactPathAction), routed)
        live = false
        assertTrue(scope.openLinkPath("file:///srv/my%20report.md:2:4"))
        assertTrue(scope.openLinkPath("docs/report.md"))
        assertEquals(listOf("/srv/my report.md", "/srv/app/docs/report.md"), opened.map { (it as ArtifactOpenRequest.File).path })
        cwd = null
        live = true
        assertTrue(scope.openLinkPath("docs/report.md"))
        assertEquals(listOf("Can't resolve docs/report.md — no terminal directory is available for a relative path."), misses)
        assertEquals(2, routed.size)
        assertEquals(false, scope.openLinkPath("https://example.com"))
        assertTrue(scope.linkMenu("file:///srv/report.md#L3") is AgentSelectionMenu.Path)
        assertTrue(scope.linkMenu("LICENSE") is AgentSelectionMenu.Path)
    }

    @Test fun fileLinksUseExactActionsWhileSelectedTextKeepsItsTolerantAction() {
        val opened = mutableListOf<ArtifactOpenRequest>()
        val routed = mutableListOf<String>()
        var live = true
        val scope = AgentTranscriptSelectionScope(
            AgentTranscriptSelectionActions({ live }, { _, _, text -> routed += text },
                { error(it) }, { error("must not connect") }),
            { thread("live-1") }, ArtifactOpener { opened += it }, beforeLeaving = {},
        )
        val paths = listOf("/srv/report.md.", "/srv/report.md,", "/srv/report.md;", "/srv/report.md:", "/srv/my report.md")
        paths.forEach { assertTrue(scope.openLinkPath(it)) }
        assertEquals(paths.map(RemoteSelectionPathResolver::exactPathAction), routed)
        scope.openPath("/srv/report.md.")
        assertEquals("/srv/report.md.", routed.last())
        live = false
        paths.forEach { assertTrue(scope.openLinkPath(it)) }
        assertEquals(paths, opened.map { (it as ArtifactOpenRequest.File).path })
        val encoded = "file:///srv/%20report%3A12%23L3%20?raw=1#intro"
        assertTrue(scope.openLinkPath(encoded))
        assertEquals("/srv/ report:12#L3 ", (opened.last() as ArtifactOpenRequest.File).path)
        live = true
        assertTrue(scope.openLinkPath(encoded))
        assertEquals(RemoteSelectionPathResolver.exactPathAction("/srv/ report:12#L3 "), routed.last())
    }

    @Test fun remoteLoopbackLinkOpensAPageTabOnTheThreadHostAndNeverOffersReveal() {
        val menu = agentSelectionMenu(" \nhttp://localhost:5173/app?q=1#view\t", connected)
        assertEquals(AgentSelectionMenu.Link(ArtifactOpenRequest.Page(
            "host-1", "http", 5173, "/app?q=1#view", ArtifactOpenOrigin.TerminalLink, "live-1",
        ), browser = false), menu)
    }

    @Test fun linkOnAnUnboundOrDisconnectedThreadStillOpensThroughTheHostLevelOpener() {
        assertEquals(AgentSelectionMenu.Link(ArtifactOpenRequest.Page(
            "host-1", "http", 3000, "/", ArtifactOpenOrigin.TerminalLink, null,
        ), browser = false), agentSelectionMenu("http://127.0.0.1:3000/", unbound))
        assertEquals(AgentSelectionMenu.Link(ArtifactOpenRequest.Page(
            "host-1", "http", 3000, "/", ArtifactOpenOrigin.TerminalLink, "live-1",
        ), browser = false), agentSelectionMenu("http://127.0.0.1:3000/", disconnected))
    }

    @Test fun absolutePathOffersBothItemsOnlyWhileTheBoundSessionIsConnected() {
        assertEquals(AgentSelectionMenu.Path(open = true, reveal = true), agentSelectionMenu("/var/log/nginx/error.log", connected))
        assertEquals(AgentSelectionMenu.Path(open = true, reveal = false), agentSelectionMenu("/var/log/nginx/error.log", disconnected))
        assertEquals(AgentSelectionMenu.Path(open = true, reveal = false), agentSelectionMenu("/var/log/nginx/error.log", unbound))
    }

    @Test fun homeAndRelativePathsUseTheTerminalGate() {
        for (path in listOf("~/projects/app/README.md", "src/main/App.kt", "README.md", ".env", "docs/review\n    v3.pdf")) {
            assertEquals(path, AgentSelectionMenu.Path(open = true, reveal = true), agentSelectionMenu(path, connected))
            assertEquals(path, AgentSelectionMenu.Path(open = true, reveal = false), agentSelectionMenu(path, unbound))
        }
    }

    @Test fun loopbackMenuHidesBrowserAndNearMissesKeepIt() {
        for (host in listOf("localhost", "app.localhost", "127.0.0.2", "0.0.0.0", "[::1]", "[::]", "[::ffff:127.0.0.1]")) {
            val menu = agentSelectionMenu("http://$host/", connected) as AgentSelectionMenu.Link
            assertEquals(host, false, menu.browser)
        }
        for (host in listOf("localhost.example.com", "127.example", "[::2]", "10.0.0.1", "example.com")) {
            val menu = agentSelectionMenu("https://$host/", connected) as AgentSelectionMenu.Link
            assertEquals(host, true, menu.browser)
        }
    }

    @Test fun publicMessageLinksUseAnExternalTabOnTheThreadHost() {
        assertEquals(AgentSelectionMenu.Link(ArtifactOpenRequest.Web("host-1", "https://example.com/a", ArtifactOpenOrigin.TerminalLink, "live-1")),
            agentSelectionMenu("https://example.com/a", connected))
    }

    @Test fun plainProseExternalAndRefusedLinksAddNothing() {
        for (text in listOf(
            "", "   ", "plain prose sentence", "noextension", "two words",
            "http://viewer@127.0.0.1:3000/",
            "x".repeat(9_000) + "/a.txt",
        )) {
            for (context in listOf(connected, disconnected, unbound)) {
                assertEquals(text.take(40), AgentSelectionMenu.None, agentSelectionMenu(text, context))
            }
        }
    }

    @Test fun aMissingOpenerOrHostLeavesOnlyWhatCanStillRun() {
        val noOpener = connected.copy(openerAvailable = false)
        assertEquals(AgentSelectionMenu.None, agentSelectionMenu("http://localhost:5173/", noOpener))
        assertEquals(AgentSelectionMenu.Path(open = false, reveal = true), agentSelectionMenu("/srv/app.log", noOpener))
        assertEquals(AgentSelectionMenu.None, agentSelectionMenu("/srv/app.log", noOpener.copy(sessionConnected = false)))
        assertEquals(AgentSelectionMenu.None, agentSelectionMenu("/srv/app.log", connected.copy(hostId = " ")))
        // A connected flag without a bound session can never offer Reveal.
        assertEquals(AgentSelectionMenu.Path(open = true, reveal = false),
            agentSelectionMenu("/srv/app.log", unbound.copy(sessionConnected = true)))
    }

    @Test fun aClassifierFailureAddsNothingInsteadOfBreakingTheMenu() {
        assertEquals(AgentSelectionMenu.None, agentSelectionMenu("/srv/app.log", connected, classifyLink = { error("core unavailable") }))
        assertEquals(AgentSelectionMenu.None, agentSelectionMenu("/srv/app.log", connected,
            classifyLink = { SharedArtifactsLinkClass.Unsupported }, isPlausiblePath = { false }))
    }

    @Test fun hostLevelOpenTakesOnlyAbsolutePathsAndOtherwiseMissesWithTheTerminalMessage() {
        assertEquals(AgentHostLevelPathOpen.Open(ArtifactOpenRequest.File(
            "host-1", "/srv/app/logs/out.log", ArtifactOpenOrigin.TerminalSelection, "live-1",
        )), agentHostLevelPathOpen(" '/srv/app/./logs/../logs/out.log:12' ", "host-1", "live-1"))
        assertEquals(AgentHostLevelPathOpen.Miss(
            "Can't resolve src/App.kt — no terminal directory is available for a relative path.",
        ), agentHostLevelPathOpen("src/App.kt", "host-1", null))
        assertEquals(AgentHostLevelPathOpen.Miss(
            "Can't resolve ~/notes.md — no terminal directory is available for a relative path.",
        ), agentHostLevelPathOpen("~/notes.md", "host-1", "live-1"))
    }

    @Test fun itemsRouteConnectedPathsToTheSessionAndEverythingElseToTheHostOpener() {
        var connectedNow = true
        val opened = mutableListOf<ArtifactOpenRequest>()
        val routed = mutableListOf<Pair<AgentSelectionPathAction, String>>()
        val misses = mutableListOf<String>()
        var unavailable = 0
        var left = 0
        val scope = AgentTranscriptSelectionScope(
            AgentTranscriptSelectionActions(
                isSessionConnected = { connectedNow },
                onPathAction = { detail, action, selection ->
                    assertEquals("host-1", detail.row.hostID)
                    routed += action to selection
                },
                onMiss = { misses += it },
                onSessionUnavailable = { unavailable++ },
            ),
            detail = { thread("live-1") },
            opener = ArtifactOpener { opened += it },
            beforeLeaving = { left++ },
        )
        assertEquals(AgentSelectionMenu.Path(open = true, reveal = true), scope.menu("src/App.kt"))
        scope.openPath("src/App.kt")
        scope.revealPath("/srv/app.log")
        assertEquals(listOf(AgentSelectionPathAction.OpenInArtifacts to "src/App.kt",
            AgentSelectionPathAction.RevealInFiles to "/srv/app.log"), routed)
        assertTrue(opened.isEmpty())

        // The session dropped between the menu and the tap: nothing dials it.
        connectedNow = false
        scope.revealPath("/srv/app.log")
        scope.openPath("/srv/app.log")
        scope.openPath("src/App.kt")
        assertEquals(1, unavailable)
        assertEquals(2, routed.size)
        assertEquals(listOf<ArtifactOpenRequest>(ArtifactOpenRequest.File(
            "host-1", "/srv/app.log", ArtifactOpenOrigin.TerminalSelection, "live-1",
        )), opened)
        assertEquals(listOf("Can't resolve src/App.kt — no terminal directory is available for a relative path."), misses)

        val link = scope.menu("http://localhost:8000/") as AgentSelectionMenu.Link
        scope.openLink(link.request)
        assertEquals(link.request, opened.last())
        assertEquals(3, left)
    }

    @Test fun boundTmuxPaneIsReadOnlyFromAWellFormedPaneID() {
        assertEquals(7, thread("live-1", paneID = "%7").boundTmuxPaneID())
        for (malformed in listOf(null, "7", "%", "%-1", "%x")) {
            assertEquals(malformed, null, thread("live-1", paneID = malformed).boundTmuxPaneID())
        }
    }

    private fun thread(liveSessionID: String?, paneID: String? = "%2"): AgentThreadDetail {
        val row = AgentThreadRow(
            key = "host-1:claude:t", title = "Fixture", provider = "Claude", model = null, preview = null,
            status = "working", attention = "none", location = "~/app", queuedCount = null, isFork = false,
            actionAvailable = true, spawnAvailable = false, forkAvailable = false, hostID = "host-1",
            providerID = "claude", providerSessionID = "t",
        )
        val fields = buildMap<String, SharedAgentValue> {
            liveSessionID?.let { put("liveSessionID", SharedAgentValue.StringValue(it)) }
            put("transport", SharedAgentValue.StringValue("sshTmux"))
            paneID?.let { put("paneID", SharedAgentValue.StringValue(it)) }
        }
        return AgentThreadDetail(row, emptyList(), emptyList(), emptyList(), SharedAgentValue.ObjectValue(fields), false)
    }
}
