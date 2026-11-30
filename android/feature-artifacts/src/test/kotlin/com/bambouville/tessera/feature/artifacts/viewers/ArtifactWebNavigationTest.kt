package com.bambouville.tessera.feature.artifacts.viewers

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import android.webkit.WebView
import org.junit.Test

class ArtifactWebNavigationTest {
    private val origin = "https://tab.artifact.tessera.invalid/index.html"

    private fun navigation(initial: String, target: String, main: Boolean, gesture: Boolean): ArtifactWebNavigation =
        artifactWebNavigation(initial, target, main, gesture,
            validWeb = { value -> val uri = java.net.URI(value); uri.rawUserInfo == null && uri.rawAuthority?.contains('%') == false },
            loopback = { value -> artifactDeviceLocalHost(artifactUrlHost(java.net.URI(value))) })

    @Test fun formGesturesDoNotBecomeLinkOpens() {
        for (type in listOf(WebView.HitTestResult.SRC_ANCHOR_TYPE, WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE)) {
            assertTrue(artifactLinkActivated(true, type))
            assertFalse(artifactLinkActivated(false, type))
        }
        for (type in listOf(WebView.HitTestResult.UNKNOWN_TYPE, WebView.HitTestResult.EDIT_TEXT_TYPE, WebView.HitTestResult.IMAGE_TYPE)) {
            assertFalse(artifactLinkActivated(true, type))
        }
        for (external in listOf(false, true)) {
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation("https://example.org/form", "https://example.org/search?q=1",
                true, true, external, validWeb = { true }, linkActivated = false))
        }
    }

    @Test fun tappedSameOriginLinksRedirectsAndFramesStayInPage() {
        for (external in listOf(false, true)) {
            val initial = "https://example.org/a"
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(initial, "$initial#two", true, true, external, validWeb = { true }))
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(initial, "https://example.org/b#two", true, true, external, validWeb = { true }))
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(initial, "$initial#two", true, false, external, validWeb = { true }))
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(initial, "$initial#two", false, true, external, validWeb = { true }))
            assertEquals(if (external) ArtifactWebNavigation.InPage else ArtifactWebNavigation.External,
                artifactWebNavigation(initial, "https://other.example.org/next", true, true, external, validWeb = { true }))
        }
    }

    @Test fun anchorsUseTheLiveDocumentForServedForwardedAndExternalPages() {
        for ((initial, current, external) in listOf(
            Triple(origin, "https://tab.artifact.tessera.invalid/next.html?q=%2F#old", false),
            Triple("http://127.0.0.1:5173/", "http://127.0.0.1:5173/next?q=%2F#old", false),
            Triple("https://example.org/start", "https://redirected.org/next?q=%2F#old", true),
        )) {
            for (fragment in listOf("installation", "", "old")) {
                val destination = current.substringBefore('#') + "#" + fragment
                assertTrue(artifactSameDocument(current, destination))
                assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(initial, destination, true, true, external,
                    validWeb = { true }, currentUrl = current))
            }
            assertEquals(ArtifactWebNavigation.InPage, artifactWebNavigation(initial, initial, true, true, external,
                validWeb = { true }, currentUrl = current))
        }
    }

    @Test fun sameDocumentKeepsEncodedPathsQueriesAndOriginBoundaries() {
        val current = "https://example.org?q=%2F#old"
        assertTrue(artifactSameDocument(current, "HTTPS://EXAMPLE.ORG:443/?q=%2F#new"))
        assertFalse(artifactSameDocument(current, "not a url"))
        for (destination in listOf("https://example.org/?q=/#new", "https://example.org/?q=other#new",
            "https://example.org/other?q=%2F#new", "https://example.org:8443/?q=%2F#new", "http://example.org/?q=%2F#new",
            "https://user@example.org/?q=%2F#new", "https://other.org/?q=%2F#new", "file:///secret#new", "javascript:alert(1)#new")) {
            assertFalse(destination, artifactSameDocument(current, destination))
        }
        assertFalse(artifactSameDocument("https://example.org/docs#old", "https://example.org/docs/#new"))
        assertFalse(artifactSameDocument("https://example.org/a%2Fb#old", "https://example.org/a/b#new"))
    }

    @Test fun everyExternalAppRequiresAGesture() {
        for (target in listOf(
            "tel:12345", "mailto:user@example.org", "https://example.org/", "http://example.org/",
        )) {
            assertEquals(target, if (target.startsWith("http")) ArtifactWebNavigation.External else ArtifactWebNavigation.Blocked, navigation(origin, target, true, false))
            assertEquals(target, ArtifactWebNavigation.External, navigation(origin, target, true, true))
        }
    }

    @Test fun sameOriginScriptNavigationStaysInThePage() {
        assertEquals(ArtifactWebNavigation.InPage, navigation(origin, "https://tab.artifact.tessera.invalid/next", true, false))
        assertEquals(ArtifactWebNavigation.InPage, navigation("http://127.0.0.1:5173/", "http://127.0.0.1:5173/next", true, false))
        assertEquals(ArtifactWebNavigation.Blocked, navigation("http://127.0.0.1:5173/", "http://127.0.0.1:8080/", true, false))
    }

    @Test fun aGestureCannotSendAnyPageToADeviceLocalAddress() {
        val hosts = listOf(
            "127.0.0.1", "127.42.9.8", "127.1", "2130706433", "0x7f000001", "0177.0.0.1",
            "localhost", "LOCALHOST.", "app.localhost", "0.0.0.0", "0", "[::1]", "[::]",
            "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]", "[::ffff:7f00:1]", "[::ffff:0:0]",
            "[::127.0.0.1]", "[::7f00:1]", "[0:0:0:0:0:0:7f2a:908]",
            "127%2e0%2e0%2e1", "%6cocalhost",
        )
        for (initial in listOf(origin, "http://127.0.0.1:5173/", "https://example.org/")) {
            for (host in hosts) for (scheme in listOf("http", "https")) for (userinfo in listOf("", "user:password@")) {
                val target = "$scheme://$userinfo$host:8080/private"
                assertEquals("$initial -> $target", ArtifactWebNavigation.Blocked, navigation(initial, target, true, true))
            }
        }
    }

    @Test fun sameOriginLoopbackNavigationStaysInsideItsForward() {
        for (host in listOf("127.0.0.1", "localhost", "[::1]", "[::ffff:7f00:1]", "[::7f00:1]")) {
            for (gesture in listOf(false, true)) {
                val initial = "http://$host:5173/"
                assertEquals(initial, ArtifactWebNavigation.InPage, navigation(initial, "${initial}next", true, gesture))
            }
        }
    }

    @Test fun publicLookalikesAndNonLoopbackMappedAddressesCanStillOpenExternally() {
        for (host in listOf("localhost.example.org", "127.example.org", "128.0.0.1", "[2001:db8::1]", "[::ffff:c000:201]", "[::c000:201]")) {
            val target = "https://$host/"
            assertEquals(target, ArtifactWebNavigation.External, navigation(origin, target, true, true))
        }
    }

    @Test fun aGestureCannotAuthorizeAppPrivateOrIntentUrls() {
        for (target in listOf("sms:12345", "geo:0,0", "file:///private/key", "content://private/key", "intent://open/#Intent;end", "javascript:alert(1)", "data:text/html,hi")) {
            assertEquals(target, ArtifactWebNavigation.Blocked, navigation(origin, target, true, true))
        }
    }

    @Test fun subframesCannotLaunchAppsAndForwardedSubresourcesStillLoad() {
        assertEquals(ArtifactWebNavigation.Blocked, navigation(origin, "tel:12345", false, true))
        assertEquals(ArtifactWebNavigation.Blocked, navigation(origin, "mailto:user@example.org", false, false))
        assertEquals(ArtifactWebNavigation.Blocked, navigation("http://127.0.0.1:5173/", "http://127.0.0.1:8080/api", false, false))
    }

    @Test fun foreignPublicIframesStayEmbeddedWithoutOpeningATab() {
        for (initial in listOf(origin, "http://127.0.0.1:5173/")) {
            for (target in listOf("https://example.org/frame", "http://example.org/next")) {
                for (gesture in listOf(false, true)) {
                    assertEquals("$initial -> $target", ArtifactWebNavigation.InPage, navigation(initial, target, false, gesture))
                }
            }
            for (target in listOf("http://127.1:8080/private", "http://localhost:8080/private", "http://user@example.org/frame")) {
                assertEquals(target, ArtifactWebNavigation.Blocked, navigation(initial, target, false, false))
            }
        }
    }
}
