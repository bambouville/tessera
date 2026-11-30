package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.SharedDocumentReview
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DocumentReviewForwardedFetchTest {
    private val html = "<!doctype html><p>exact response</p>".encodeToByteArray()
    private fun request(url: String = "http://127.0.0.1:49152/a%20b?q=%2F#mark") =
        DocumentReviewPageFetchRequest("http://127.0.0.1:49152/", url, "WebView test agent") { "session=review" }
    private fun response(status: Int = 200, type: String? = "text/html; charset=utf-8", location: String? = null, bytes: ByteArray = html) =
        DocumentReviewHTTPResponse(status, type, location, bytes)
    private suspend fun refused(block: suspend () -> Unit) {
        try { block(); fail("request should be refused") }
        catch (e: IllegalArgumentException) { /* policy refusal */ }
    }
    @Test fun exactBytesUseBrowserHeadersAndPreserveEscapedURL() = runTest {
        val fetcher = DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { url, headers, _ ->
            assertEquals("http://127.0.0.1:49152/a%20b?q=%2F", url)
            assertEquals("WebView test agent", headers["User-Agent"])
            assertEquals(DOCUMENT_REVIEW_HTML_ACCEPT, headers["Accept"])
            assertEquals("session=review", headers["Cookie"])
            assertEquals("identity", headers["Accept-Encoding"])
            response()
        })
        assertArrayEquals(html, fetcher.fetch(request()))
    }
    @Test fun relativeSameOriginRedirectUsesCookiesForEachURL() = runTest {
        val visited = mutableListOf<String>(); val cookies = mutableListOf<String>()
        val fetcher = DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { url, headers, _ ->
            visited += url; assertEquals(if (visited.size == 1) "a=1" else "b=2", headers["Cookie"])
            if (visited.size == 1) response(302, location = "/next") else response(type = "application/xhtml+xml")
        })
        val req = request().copy(cookie = { url -> cookies += url; if (url.endsWith("/next")) "b=2" else "a=1" })
        assertArrayEquals(html, fetcher.fetch(req)); assertEquals(visited, cookies); assertEquals(2, visited.size)
    }
    @Test fun crossOriginRedirectIsRefusedBeforeAnyForeignRequest() = runTest {
        for (target in listOf("http://127.0.0.1:49153/", "http://localhost:49152/", "https://127.0.0.1:49152/", "http://example.org/", "http://user@127.0.0.1:49152/")) {
            var requests = 0
            val fetcher = DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { _, _, _ -> requests++; response(302, location = target) })
            refused { fetcher.fetch(request()) }; assertEquals(1, requests)
        }
    }
    @Test fun redirectLimitAllowsFiveAndRefusesSix() = runTest {
        for (redirects in listOf(5, 6)) {
            var requests = 0
            val fetcher = DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { _, _, _ ->
                requests++; if (requests <= redirects) response(307, location = "/$requests") else response()
            })
            if (redirects == 5) assertArrayEquals(html, fetcher.fetch(request())) else refused { fetcher.fetch(request()) }
            assertEquals(6, requests)
        }
    }
    @Test fun nonSuccessAndNonHTMLAreRefused() = runTest {
        for (bad in listOf(response(404), response(304), response(type = "application/json"), response(type = null), response(type = "text/plain"))) {
            refused { DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { _, _, _ -> bad }).fetch(request()) }
        }
    }
    @Test fun sourceLimitAcceptsExactBoundAndRefusesOneMoreByte() = runTest {
        for (size in listOf(SharedDocumentReview.MAX_SOURCE_BYTES, SharedDocumentReview.MAX_SOURCE_BYTES + 1)) {
            val fetcher = DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { _, _, _ -> response(bytes = ByteArray(size)) })
            if (size == SharedDocumentReview.MAX_SOURCE_BYTES) assertEquals(size, fetcher.fetch(request()).size)
            else refused { fetcher.fetch(request()) }
        }
    }
    @Test fun timeoutFallsBackWithoutKeepingBytes() = runTest {
        val fetcher = DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { _, _, _ -> delay(20_000); response() }, timeoutMillis = 10_000)
        val capture = DocumentReviewForwardedCapture(fetcher) { true }
        assertNull(capture.capture(request())); assertEquals(10_000L, testScheduler.currentTime)
    }
    @Test fun staleNavigationDropsEvenSuccessfulFetchForSameURL() = runTest {
        val pending = CompletableDeferred<ByteArray>()
        val capture = DocumentReviewForwardedCapture(DocumentReviewPageFetcher { pending.await() }) { true }
        val result = async { capture.capture(request()) }; runCurrent()
        capture.invalidate(); pending.complete(html)
        assertNull(result.await())
        assertArrayEquals(html, capture.capture(request()))
    }
    @Test fun forwardGoneIsOfflineAndNeverFetchesOrRetainsLateBytes() = runTest {
        var live = false; var calls = 0
        val pending = CompletableDeferred<ByteArray>()
        val capture = DocumentReviewForwardedCapture(DocumentReviewPageFetcher { calls++; pending.await() }) { live }
        assertNull(capture.capture(request())); assertEquals(0, calls)
        live = true; val result = async { capture.capture(request()) }; runCurrent()
        live = false; pending.complete(html)
        assertNull(result.await()); assertEquals(1, calls)
    }
    @Test fun failedFetcherAndCancellationNeverInventBytes() = runTest {
        val failed = DocumentReviewForwardedCapture(DocumentReviewPageFetcher { throw java.io.IOException("offline") }) { true }
        assertNull(failed.capture(request()))
        val waiting = DocumentReviewForwardedCapture(DocumentReviewPageFetcher { awaitCancellation() }) { true }
        val job = async { waiting.capture(request()) }; runCurrent(); job.cancel(); job.join(); assertTrue(job.isCancelled)
    }
    @Test fun originRejectsOpaqueCredentialsAndForeignInitialURL() = runTest {
        for (url in listOf("file:///tmp/a", "data:text/html,a", "http://user@127.0.0.1/", "http://127.0.0.1:0/")) {
            refused { documentReviewFetchOrigin(url) }
        }
        assertEquals(documentReviewFetchOrigin("https://LOCALHOST/a"), documentReviewFetchOrigin("https://localhost:443/b"))
        var calls = 0
        refused { DocumentReviewForwardedFetcher(DocumentReviewHTTPTransport { _, _, _ -> calls++; response() }).fetch(request("http://other.invalid/")) }
        assertEquals(0, calls)
    }
}
