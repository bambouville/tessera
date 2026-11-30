package com.bambouville.tessera.feature.artifacts

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Exercises the production decision and shared classifier, including the current viewer URL. */
class ArtifactTabBrowserPolicyTest {
    @Test fun externalLoopbackPagesHideBrowser() {
        for (url in listOf("http://localhost:3000/", "http://preview.localhost/", "http://127.1/", "http://[::1]/")) {
            assertTrue(url, artifactTabHidesBrowser(ArtifactContent.ExternalPage(url), url))
        }
    }

    @Test fun externalRemotePagesAndLoopbackNearMissesKeepBrowser() {
        for (url in listOf("https://example.com/", "http://localhost.example.com/", "http://127.example/", "http://[::2]/", "http://10.0.0.1/")) {
            assertFalse(url, artifactTabHidesBrowser(ArtifactContent.ExternalPage(url), url))
        }
    }

    @Test fun forwardedLoopbackPagesKeepBrowser() {
        val url = "http://127.0.0.1:43123/"
        assertFalse(artifactTabHidesBrowser(ArtifactContent.ForwardedPage(url, "preview", true), url))
    }

    @Test fun externalNavigationUsesCurrentUrlRatherThanOpeningUrl() {
        val remote = "https://example.com/"
        val loopback = "http://localhost:3000/"
        assertTrue(artifactTabHidesBrowser(ArtifactContent.ExternalPage(remote), loopback))
        assertFalse(artifactTabHidesBrowser(ArtifactContent.ExternalPage(loopback), remote))
    }
}
