package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.SharedArtifactsLinkClass
import com.bambouville.tessera.design.ArtifactOpenOrigin
import org.junit.Assert.*
import org.junit.Test

class TerminalLinkRouteTest {
    @Test fun loopbackUsesOriginatingHostAndSession() {
        val route = terminalLinkRoute("http://localhost:5173/app?q=1#top", "host", "session", true) {
            SharedArtifactsLinkClass.RemoteLoopback("http", 5173, "/app?q=1#top")
        } as TerminalLinkRoute.Page
        assertEquals("host", route.request.hostId)
        assertEquals("session", route.request.sessionHint)
        assertEquals(ArtifactOpenOrigin.TerminalLink, route.request.origin)
        assertEquals(5173, route.request.port)
        assertEquals("/app?q=1#top", route.request.path)
    }

    @Test fun externalAndUnavailableArtifactsUseSystemRoute() {
        val external = "https://example.com/a"
        assertEquals(TerminalLinkRoute.Web(com.bambouville.tessera.design.ArtifactOpenRequest.Web("host", external, ArtifactOpenOrigin.TerminalLink)), terminalLinkRoute(external, "host", null, true) {
            SharedArtifactsLinkClass.External
        })
        val local = "http://localhost:3000/"
        assertEquals(TerminalLinkRoute.External(local), terminalLinkRoute(local, "host", "session", false) {
            SharedArtifactsLinkClass.RemoteLoopback("http", 3000, "/")
        })
    }

    @Test fun refusedOrUnsupportedLinksNeverReachSystem() {
        for (classification in listOf(SharedArtifactsLinkClass.Refused, SharedArtifactsLinkClass.Unsupported)) {
            var calls = 0
            val valid = "http://localhost:3000/"
            assertEquals(TerminalLinkRoute.Refused, terminalLinkRoute(valid, "host", null, true) {
                calls++
                assertEquals(valid, it)
                classification
            })
            assertEquals("Classifier must run for $classification", 1, calls)
        }
        for (link in listOf("file:///tmp/a", "intent://example.com", "javascript:alert(1)", "ssh://example.com", "mailto:a@b.com")) {
            assertEquals(TerminalLinkRoute.Refused, terminalLinkRoute(link, "host", null, true) {
                fail("Unsafe schemes must be refused before classification")
                SharedArtifactsLinkClass.External
            })
        }
    }

    @Test fun uppercaseSchemeIsCanonicalBeforeClassificationAndDispatch() {
        assertEquals(TerminalLinkRoute.Web(com.bambouville.tessera.design.ArtifactOpenRequest.Web("host", "https://Example.COM/a", ArtifactOpenOrigin.TerminalLink, "session")),
            terminalLinkRoute("HTTPS://Example.COM/a", "host", "session", true) {
                assertEquals("https://Example.COM/a", it)
                SharedArtifactsLinkClass.External
            })
    }

    @Test fun productionClassifierMatchesIOSLoopbackRoutes() {
        for ((link, port) in listOf(
            "http://localhost:5173/app?q=1#top" to 5173,
            "http://LOCALHOST.:5173/app" to 5173,
            "https://127.42.0.2/dashboard" to 443,
            "http://0.0.0.0:8080/" to 8080,
            "https://[::1]:8443/app" to 8443,
            "http://[::]:3000/" to 3000,
        )) {
            val route = terminalLinkRoute(link, "host", "session", true)
            assertTrue("$link -> $route", route is TerminalLinkRoute.Page)
            assertEquals(link, port, (route as TerminalLinkRoute.Page).request.port)
        }
        assertEquals(TerminalLinkRoute.Refused,
            terminalLinkRoute("http://viewer@127.0.0.1:3000/", "host", "session", true))
        assertEquals(TerminalLinkRoute.Web(com.bambouville.tessera.design.ArtifactOpenRequest.Web("host", "https://localhost.example.com/a", ArtifactOpenOrigin.TerminalLink, "session")),
            terminalLinkRoute("https://localhost.example.com/a", "host", "session", true))
    }
}
