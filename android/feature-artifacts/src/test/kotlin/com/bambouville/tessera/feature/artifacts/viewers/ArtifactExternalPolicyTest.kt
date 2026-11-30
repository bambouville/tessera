package com.bambouville.tessera.feature.artifacts.viewers

import org.junit.Assert.*
import org.junit.Test

class ArtifactExternalPolicyTest {
    @Test fun externalProfilesArePersistentAndSeparateFromEveryHostProfile() {
        assertEquals("external-web-v1", artifactProfileName("h1", true))
        assertEquals(artifactProfileName("h1", true), artifactProfileName("h2", true))
        assertNotEquals(artifactProfileName("h1", true), artifactProfileName("h1", false))
        assertNotEquals(artifactProfileName("h1", false), artifactProfileName("h2", false))
        assertFalse(artifactProfileAllowed(true, false))
        assertTrue(artifactProfileAllowed(true, true))
        assertTrue(artifactProfileAllowed(false, false))
    }

    @Test fun externalNavigationIsDirectEvenWhenItReachesPrivateOrLoopbackAddresses() {
        for (url in listOf("https://other.example/a#two", "http://10.0.0.1/", "http://127.1/")) {
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation("https://example.com/", url, true, false,
                external = true, validWeb = { true }, loopback = { true }))
        }
        assertEquals(ArtifactWebNavigation.External, artifactWebNavigation("http://127.0.0.1:3000/", "https://example.com/", true, false,
            validWeb = { true }, loopback = { false }))
    }

    @Test fun onlyTappedMailAndTelephoneLinksCanLeaveTheApp() {
        for (url in listOf("mailto:p@example.com", "tel:123")) {
            assertEquals(ArtifactWebNavigation.Blocked, artifactWebNavigation("https://example.com/", url, true, false, external = true))
            assertEquals(ArtifactWebNavigation.External, artifactWebNavigation("https://example.com/", url, true, true, external = true))
        }
        for (url in listOf("sms:123", "geo:0,0", "file:///secret", "intent://open", "javascript:alert(1)")) {
            assertEquals(ArtifactWebNavigation.Blocked, artifactWebNavigation("https://example.com/", url, true, true, external = true))
        }
    }

    @Test fun artifactScriptsUseOnlyTheirExactOrigin() {
        assertEquals(setOf("http://127.0.0.1:5173"), artifactScriptOrigins("http://127.0.0.1:5173/a?b#two"))
        assertEquals(setOf("https://tab.artifact.tessera.invalid"), artifactScriptOrigins("https://tab.artifact.tessera.invalid/index.html"))
        assertFalse(artifactScriptOrigins("http://127.0.0.1:5173/").contains("*"))
        // Opaque or credentialed documents have no rule WebView accepts: install nothing.
        assertEquals(emptySet<String>(), artifactScriptOrigins("data:text/html;charset=utf-8,%3Ch1%3Ex%3C%2Fh1%3E"))
        assertEquals(emptySet<String>(), artifactScriptOrigins("about:blank"))
        assertEquals(emptySet<String>(), artifactScriptOrigins("http://user@127.0.0.1:5173/"))
        assertEquals(emptySet<String>(), artifactScriptOrigins("file:///sdcard/a.html"))
        assertEquals(setOf("http://localhost"), artifactScriptOrigins("http://LOCALHOST:80/"))
        assertEquals(setOf("https://localhost"), artifactScriptOrigins("https://LOCALHOST:443/"))
    }

    @Test fun acceptedPathCharactersDoNotBreakNavigationOrOriginChecks() {
        for (path in listOf("/{id}", "/a[b]")) {
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation("https://example.com/", "https://other.example$path", true, false,
                external = true, validWeb = { true }))
            assertTrue(artifactSameOrigin("http://127.0.0.1:5173/", "http://127.0.0.1:5173$path"))
        }
    }

    @Test fun theInitialDocumentAndSameOriginBlobsAreNeverForeign() {
        val data = "data:text/html;charset=utf-8,%3Ctitle%3Eforwarded%3C%2Ftitle%3E"
        val artifact = "https://tab.artifact.tessera.invalid/index.html"
        // An opaque initial document has no origin, but it is the viewer's own document.
        assertFalse(artifactDocumentIsForeign(data, data, external = false))
        assertTrue(artifactDocumentIsForeign(data, "data:text/html,other", external = false))
        assertFalse(artifactDocumentIsForeign(artifact, "https://tab.artifact.tessera.invalid/next.html", external = false))
        assertTrue(artifactDocumentIsForeign(artifact, "https://other.example/", external = false))
        assertFalse(artifactDocumentIsForeign(artifact, "https://other.example/", external = true))
        // A blob document carries its creator's origin.
        val sameBlob = "blob:https://tab.artifact.tessera.invalid/0c1d2e3f"
        assertTrue(artifactSameOrigin(artifact, sameBlob))
        assertFalse(artifactDocumentIsForeign(artifact, sameBlob, external = false))
        assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(artifact, sameBlob, true, false, validWeb = { true }, loopback = { false }))
        for (foreign in listOf("blob:https://other.example/0c1d", "blob:null/0c1d", "blob:https://user@tab.artifact.tessera.invalid/0c1d")) {
            assertFalse(foreign, artifactSameOrigin(artifact, foreign))
            assertTrue(foreign, artifactDocumentIsForeign(artifact, foreign, external = false))
            assertEquals(foreign, ArtifactWebNavigation.Blocked, artifactWebNavigation(artifact, foreign, true, false, validWeb = { true }, loopback = { false }))
        }
    }

    @Test fun popupBodiesAreNeverSilentlyReplayedAsGet() {
        assertEquals(ArtifactPopupRoute.Open, artifactPopupRoute("GET"))
        for (method in listOf("POST", "PUT", "HEAD", "DELETE", "")) assertEquals(method, ArtifactPopupRoute.Refuse, artifactPopupRoute(method))
        assertFalse(artifactCanOpenForeignRequest("POST", redirect = true, provisionalNonGet = true))
        assertFalse(artifactCanOpenForeignRequest("GET", redirect = true, provisionalNonGet = true))
        assertTrue(artifactCanOpenForeignRequest("GET", redirect = true, provisionalNonGet = false))
        assertTrue(artifactCanOpenForeignRequest("GET", redirect = false, provisionalNonGet = true))
    }

    @Test fun downloadsKeepTheSourceRouteAndRejectForeignBlobs() {
        val source = "http://127.0.0.1:54321/view"
        assertTrue(artifactDownloadAllowed(source, "http://127.0.0.1:54321/file", external = false))
        assertTrue(artifactDownloadAllowed(source, "blob:http://127.0.0.1:54321/report", external = false))
        assertFalse(artifactDownloadAllowed(source, "blob:http://127.0.0.1:54322/report", external = true))
        assertFalse(artifactDownloadAllowed(source, "http://127.0.0.1:54322/file", external = false))
        assertFalse(artifactDownloadAllowed(source, "file:///private/report", external = true))
    }
}
