package com.bambouville.tessera.feature.artifacts

import android.graphics.Bitmap
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.viewinterop.AndroidView
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.feature.artifacts.viewers.*
import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * A forwarded page loads straight from a loopback port, with no interceptor to keep its bytes.
 * The review fetches it again and may save those bytes only when they are the body on screen
 * (peer r18 S4: with no fetch, every forwarded page was stuck at "Can't read this page").
 */
@RunWith(AndroidJUnit4::class)
class DocumentReviewForwardedRefetchTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()

    /** "/live" grows on every GET, like a live page rebuilt between the load and the review's fetch. */
    private class PageServer : Closeable {
        private val socket = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val gets = AtomicInteger()
        private val worker = thread(name = "document-review-refetch-fixture", isDaemon = true) {
            while (!socket.isClosed) {
                try {
                    socket.accept().use { connection ->
                        connection.soTimeout = 5_000
                        val input = connection.getInputStream().bufferedReader()
                        val first = input.readLine() ?: return@use
                        while (true) { val header = input.readLine() ?: break; if (header.isEmpty()) break }
                        val path = first.split(' ').getOrNull(1).orEmpty()
                        val body = when {
                            path.startsWith("/live") -> gets.incrementAndGet().let { build ->
                                "<title>live</title><h1>Live report</h1><p>Build $build ${"x".repeat(build)}</p>"
                            }
                            path.startsWith("/static") -> { gets.incrementAndGet(); "<title>static</title><h1>Static report</h1><p>Review this paragraph.</p>" }
                            else -> null
                        }?.toByteArray()
                        val head = if (body == null) "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            else "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
                        connection.getOutputStream().apply { write(head.toByteArray()); body?.let { write(it) }; flush() }
                    }
                } catch (_: IOException) { if (socket.isClosed) break }
            }
        }
        fun url(path: String) = "http://127.0.0.1:${socket.localPort}$path"
        override fun close() { socket.close(); worker.join(1_000) }
    }

    private fun review(url: String): DocumentReviewController {
        val identity = SharedDocumentReview.identity(address = url, kind = "html", contents = byteArrayOf())
        var holder: DocumentReviewController? = null
        // A new key per page: AndroidView would otherwise keep the previous page's WebView and bridge.
        compose.activity.installFixture { key(url) {
            val scope = rememberCoroutineScope()
            val controller = remember(url) {
                DocumentReviewController(DocumentReviewDeviceDrafts(host = "fixture", document = identity), scope, DocumentCannedExec())
            }
            SideEffect { holder = controller }
            DisposableEffect(controller) { controller.agentCenter(true, emptyList()); controller.commentMode(true); onDispose {} }
            AndroidView(modifier = Modifier.fillMaxSize(), factory = { context -> DocumentReviewWebView(context).apply {
                settings.javaScriptEnabled = true
                review = DocumentReviewWebBridge(this, controller, scope, url,
                    forwarded = DocumentReviewForwardedCapture(DocumentReviewForwardedFetcher()) { true })
                webViewClient = object : WebViewClient() {
                    override fun onPageStarted(view: WebView, url: String, icon: Bitmap?) { review?.started() }
                    override fun onPageFinished(view: WebView, url: String) {
                        view.evaluateJavascript(context.assets.open("document-review-v1.js").bufferedReader().use { it.readText() }) { review?.finished() }
                    }
                }
                loadUrl(url)
            }}, onRelease = { it.review?.detach(); it.destroy() })
        } }
        compose.waitUntil(20_000) { holder?.state?.value?.let { (it.ready && it.snapshot != null) || it.error } == true }
        return requireNotNull(holder)
    }

    @Test fun aForwardedPageSavesOnlyWhenItsRefetchMatchesTheDisplayedBody() {
        PageServer().use { server ->
            val static = review(server.url("/static.html"))
            compose.runOnIdle {
                val state = static.state.value
                assertFalse(state.error)
                assertEquals("the WebView's load and the review's fetch", 2, server.gets.get())
                assertEquals("an unchanged page saves", true, state.snapshot?.exactBytes)
                assertNotEquals(DocumentChromeProblem.Unreadable, documentChromeProblem(state))
            }
            server.gets.set(0)
            val live = review(server.url("/live.html"))
            compose.runOnIdle {
                val state = live.state.value
                assertFalse(state.error)
                assertEquals(2, server.gets.get())
                // The fetch returned build 2 while build 1 is on screen: keep drafts, never save build 2.
                assertEquals(false, state.snapshot?.exactBytes)
                assertEquals(DocumentChromeProblem.Unreadable, documentChromeProblem(state))
            }
        }
    }
}
