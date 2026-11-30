package com.bambouville.tessera.feature.artifacts

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import android.net.Uri
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performTouchInput
import androidx.core.content.IntentCompat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.feature.artifacts.viewers.*
import java.io.Closeable
import java.io.IOException
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Device-only HTTP fixtures; no SSH session, forwarding, DNS or external service. */
@RunWith(AndroidJUnit4::class)
class ArtifactExternalBoundaryTest {
    @get:Rule val compose = createAndroidComposeRule<ArtifactsFixtureActivity>()
    private val retainedPages = mutableListOf<ArtifactRetainedWebPage>()

    @After fun discardRetainedPages() {
        compose.activityRule.scenario.onActivity { activity ->
            activity.installFixture { }
            retainedPages.forEach { it.discard() }
            retainedPages.clear()
        }
    }

    @Test fun post307CannotRestartAsGetInAnotherTab() {
        requireFeatures()
        HttpFixture().use { server ->
            val destination = server.foreignUrl()
            val opened = CopyOnWriteArrayList<String>()
            val page = install(server.url("/form"), opened = { opened += it })
            val expected = compose.activity.getString(R.string.artifacts_popup_form_refused)
            compose.waitUntil(15_000) { page.state.value.failure == expected }
            compose.runOnIdle {
                assertTrue("the POST did not reach the redirect handler: ${server.requests}", server.requests.contains("POST /redirect"))
                assertTrue("the POST redirect opened a new GET tab", opened.isEmpty())
                assertNotEquals(destination, page.state.value.url)
                assertTrue("a foreign artifact context remained mounted", page.view.value == null ||
                    artifactSameOrigin(page.initialUrl, page.view.value?.url.orEmpty()))
                assertFalse(page.state.value.networkFailure)
            }
        }
    }

    @Test fun documentStartScriptCannotReachAPost307DestinationEvenWithoutNavigationCallbacks() {
        requireFeatures()
        HttpFixture().use { server ->
            server.foreignUrl() // Require a reachable second origin on the device itself.
            val titles = LinkedBlockingQueue<String>()
            var view: WebView? = null
            compose.activityRule.scenario.onActivity { activity ->
                view = createArtifactWebView(activity, "scope-${UUID.randomUUID()}", ready = { it.loadUrl(server.url("/form")) }).apply {
                    settings.javaScriptEnabled = true
                    WebViewCompat.addDocumentStartJavaScript(this, ArtifactRetainedWebPage.mediaScript, artifactScriptOrigins(server.url("/form")))
                    webViewClient = object : WebViewClient() {
                        // Deliberately allow the redirect: this checks protection before any callback can stop it.
                        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                            discardArtifactWebRenderer(view, detail)
                            return true
                        }
                    }
                    webChromeClient = object : WebChromeClient() {
                        override fun onReceivedTitle(view: WebView, title: String) { titles.offer(title) }
                    }
                }
            }
            try {
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(15)
                var result: String? = null
                while (System.nanoTime() < deadline && result == null) {
                    titles.poll(1, TimeUnit.SECONDS)?.takeIf { it.startsWith("foreign injected=") }?.let { result = it }
                }
                assertEquals("foreign injected=false", result)
                assertTrue("307 did not preserve POST: ${server.requests}", server.requests.contains("POST /foreign"))
                val evaluated = LinkedBlockingQueue<String>()
                compose.activityRule.scenario.onActivity {
                    checkNotNull(view).evaluateJavascript(artifactScopedScript(server.url("/form"), "window.__escapedEvaluation = true")) {
                        checkNotNull(view).evaluateJavascript("window.__escapedEvaluation === undefined") { result -> evaluated.offer(result) }
                    }
                }
                assertEquals("a lifecycle evaluation reached the foreign document", "true", evaluated.poll(5, TimeUnit.SECONDS))
            } finally { compose.activityRule.scenario.onActivity { view?.destroy() } }
        }
    }

    @Test fun postPopupIsVisiblyRefusedAndItsSurrogateIsDestroyed() {
        requireFeatures()
        HttpFixture().use { server ->
            val opened = CopyOnWriteArrayList<String>()
            val page = install(server.url("/popup"), opened = { opened += it })
            compose.waitUntil(15_000) { page.state.value.title == "popup form" && !page.state.value.isLoading }
            compose.onNodeWithTag("artifact-web-content").performTouchInput { click(center) }
            val expected = compose.activity.getString(R.string.artifacts_popup_form_refused)
            compose.waitUntil(15_000) { page.state.value.failure == expected }
            compose.runOnIdle {
                assertTrue(opened.isEmpty())
                assertTrue(page.popups.isEmpty())
                assertFalse("the refused body was sent by an unmounted WebView", server.requests.contains("POST /popup-target"))
            }
        }
    }

    @Test fun automaticPopupsStayBlockedAndTappedSameOriginLinksReuseTheViewer() {
        requireFeatures()
        HttpFixture().use { server ->
            val opened = CopyOnWriteArrayList<String>()
            val page = install(server.url("/same-origin-popup"), opened = { opened += it })
            compose.waitUntil(15_000) { page.state.value.title == "popup ready" && !page.state.value.isLoading }
            lateinit var source: WebView
            compose.runOnIdle {
                source = checkNotNull(page.view.value)
                assertTrue(page.popups.isEmpty())
                assertTrue(opened.isEmpty())
            }
            compose.onNodeWithTag("artifact-web-content").performTouchInput { click(center) }
            compose.waitUntil(15_000) { page.state.value.url == server.url("/popup-next") && !page.state.value.isLoading }
            compose.runOnIdle {
                assertSame(source, page.view.value)
                assertTrue(opened.isEmpty())
                assertFalse(server.requests.contains("GET /automatic-popup"))
            }
        }
    }

    @Test fun cookieProtectedAndGeneratedDownloadsShareTheOriginalBytes() {
        requireFeatures()
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val choosers = LinkedBlockingQueue<Intent>()
        val monitor = object : Instrumentation.ActivityMonitor() {
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                if (intent.action != Intent.ACTION_CHOOSER) return null
                choosers.offer(Intent(intent))
                return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
            }
        }
        instrumentation.addMonitor(monitor)
        try {
            HttpFixture().use { server ->
                for ((path, expected) in listOf("/cookie-download" to "authenticated download", "/blob-download" to "generated download")) {
                    val page = install(server.url(path), external = true)
                    compose.waitUntil(15_000) { page.state.value.title == "download ready" && !page.state.value.isLoading }
                    compose.onNodeWithTag("artifact-web-content").performTouchInput { click(center) }
                    compose.waitUntil(15_000) { choosers.isNotEmpty() || page.state.value.failure != null }
                    assertNull(page.state.value.failure)
                    val chooser = checkNotNull(choosers.poll())
                    val send = checkNotNull(IntentCompat.getParcelableExtra(chooser, Intent.EXTRA_INTENT, Intent::class.java))
                    assertEquals(Intent.ACTION_SEND, send.action)
                    val uri = checkNotNull(IntentCompat.getParcelableExtra(send, Intent.EXTRA_STREAM, Uri::class.java))
                    assertEquals(expected, compose.activity.contentResolver.openInputStream(uri)!!.bufferedReader().use { it.readText() })
                }
            }
        } finally { instrumentation.removeMonitor(monitor) }
    }

    @Test fun aForeignIframeCanNavigateWithoutReceivingArtifactScriptsOrFailingTheTab() {
        requireFeatures()
        HttpFixture().use { server ->
            server.foreignUrl()
            val opened = CopyOnWriteArrayList<String>()
            val page = install(server.url("/iframe-parent"), opened = { opened += it })
            compose.waitUntil(15_000) { page.state.value.title == "iframe injected=false" }
            compose.runOnIdle {
                assertTrue(server.requests.contains("GET /iframe-start"))
                assertTrue(server.requests.contains("GET /iframe-final"))
                assertTrue(opened.isEmpty())
                assertNull(page.state.value.failure)
                assertEquals(server.url("/iframe-parent"), page.state.value.url)
            }
        }
    }

    @Test fun timedOutAndDeadPopupSurrogatesAreReleasedAndReportFailure() {
        requireFeatures()
        val errors = CopyOnWriteArrayList<Int>()
        val closed = AtomicInteger()
        lateinit var popup: WebView
        lateinit var client: ArtifactPopupClient
        compose.activityRule.scenario.onActivity { activity ->
            popup = createArtifactWebView(activity, "popup-${UUID.randomUUID()}", external = true, ready = {})
            client = ArtifactPopupClient(popup, false, { fail("no URL was supplied") }, { errors += it }, { closed.incrementAndGet() }, timeoutMillis = 50)
            popup.webViewClient = client
        }
        compose.waitUntil(5_000) { closed.get() == 1 }
        compose.runOnIdle {
            client.close()
            assertEquals(1, closed.get())
            assertEquals(listOf(R.string.artifacts_link_failed), errors.toList())
        }
        compose.activityRule.scenario.onActivity { activity ->
            popup = createArtifactWebView(activity, "dead-popup-${UUID.randomUUID()}", external = true, ready = {})
            client = ArtifactPopupClient(popup, false, {}, { errors += it }, { closed.incrementAndGet() })
            popup.webViewClient = client
            assertTrue(client.onRenderProcessGone(popup, gone()))
            assertEquals(2, closed.get())
            assertEquals(R.string.artifacts_page_no_answer, errors.last())
        }
    }

    @Test fun rendererLossShowsReloadAndCreatesANewView() {
        requireFeatures()
        HttpFixture().use { server ->
            val controller = ArtifactWebViewController()
            val page = install(server.url("/plain"), controller = controller)
            compose.waitUntil(15_000) { !page.state.value.isLoading }
            lateinit var previous: WebView
            compose.runOnIdle {
                previous = checkNotNull(page.view.value)
                assertTrue(previous.webViewClient.onRenderProcessGone(previous, gone()))
                assertNull(page.view.value)
                assertNotNull(page.state.value.failure)
                assertFalse(page.state.value.networkFailure)
                controller.reload()
            }
            compose.waitUntil(15_000) { page.view.value != null && page.view.value !== previous && !page.state.value.isLoading }
            compose.runOnIdle { assertNull(page.state.value.failure) }
        }
    }

    private fun install(url: String, opened: (String) -> Unit = {}, controller: ArtifactWebViewController? = null,
        external: Boolean = false,
    ): ArtifactRetainedWebPage {
        val page = ArtifactRetainedWebPage("fixture", "boundary-${UUID.randomUUID()}", url, null, 0, isExternal = external)
        retainedPages += page
        compose.activityRule.scenario.onActivity { activity -> activity.installFixture {
            TesseraTheme { ArtifactWebView(url, page.hostId, retainedPage = page, controller = controller,
                onOpenExternalTab = opened, isExternal = external) }
        } }
        return page
    }

    private fun requireFeatures() {
        var supported = false
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            supported = WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE) &&
                WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
        }
        assumeTrue("requires a WebView with MULTI_PROFILE and DOCUMENT_START_SCRIPT", supported)
    }

    private fun gone() = object : RenderProcessGoneDetail() {
        override fun didCrash() = true
        override fun rendererPriorityAtExit() = 0
    }

    private class HttpFixture : Closeable {
        private val socket = ServerSocket(0)
        val requests = CopyOnWriteArrayList<String>()
        @Volatile private var active: Socket? = null
        private val worker = thread(name = "artifacts-post-307-fixture", isDaemon = true) {
            while (!socket.isClosed) {
                try {
                    socket.accept().also { active = it }.use { connection ->
                        connection.soTimeout = 5_000
                        val input = connection.getInputStream().bufferedReader()
                        val first = input.readLine() ?: return@use
                        requests += first.substringBeforeLast(' ')
                        var length = 0
                        var authenticated = false
                        while (true) {
                            val header = input.readLine() ?: break
                            if (header.isEmpty()) break
                            if (header.startsWith("Content-Length:", true)) length = header.substringAfter(':').trim().toInt()
                            if (header.startsWith("Cookie:", true)) authenticated = "artifactSession=fixture" in header
                        }
                        repeat(length.coerceAtMost(8192)) { input.read() }
                        val path = first.split(' ').getOrNull(1).orEmpty()
                        val body = when (path) {
                            "/form" -> "<form method='post' action='/redirect'><input name='body' value='kept'></form><script>document.forms[0].submit()</script>"
                            "/popup" -> "<title>popup form</title><form method='post' target='_blank' action='/popup-target'><input name='body' value='kept'><button style='position:fixed;inset:0;width:100%;height:100%'>Submit</button></form>"
                            "/same-origin-popup" -> "<a href='/popup-next' target='_blank' style='position:fixed;inset:0'>Next</a><script>window.open('/automatic-popup');document.title='popup ready'</script>"
                            "/cookie-download" -> "<title>download ready</title><a href='/download' style='position:fixed;inset:0'>Download</a>"
                            "/blob-download" -> "<title>download ready</title><a id='export' download='report.txt' style='position:fixed;inset:0'>Export</a><script>document.getElementById('export').href=URL.createObjectURL(new Blob(['generated download'],{type:'text/plain'}))</script>"
                            "/download" -> if (authenticated) "authenticated download" else "sign in"
                            "/iframe-parent" -> "<title>waiting for iframe</title><script>addEventListener('message',e=>{if(e.origin==='${foreignUrl().substringBeforeLast('/')}')document.title=e.data})</script><iframe src='${foreignUrl().substringBeforeLast('/')}/iframe-start'></iframe>"
                            "/iframe-start" -> "<script>location.href='/iframe-final'</script>"
                            "/iframe-final" -> "<script>parent.postMessage('iframe injected='+('__tesseraArtifactSurface' in window),'*')</script>"
                            "/foreign" -> "<title>loading</title><script>document.title='foreign injected='+('__tesseraArtifactSurface' in window)</script>"
                            else -> "<title>fixture ready</title>ready"
                        }.toByteArray()
                        val headers = when (path) {
                            "/redirect" -> "HTTP/1.1 307 Temporary Redirect\r\nLocation: ${foreignUrl()}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            "/download" -> "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Disposition: attachment; filename=report.txt\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
                            else -> {
                                val cookie = if (path == "/cookie-download") "Set-Cookie: artifactSession=fixture; Path=/; HttpOnly\r\n" else ""
                                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: ${body.size}\r\n${cookie}Connection: close\r\n\r\n"
                            }
                        }
                        connection.getOutputStream().apply { write(headers.toByteArray()); if (path != "/redirect") write(body); flush() }
                    }
                } catch (_: IOException) { if (socket.isClosed) break }
            }
        }
        fun url(path: String) = "http://127.0.0.1:${socket.localPort}$path"
        fun foreignUrl(): String {
            val address = NetworkInterface.getNetworkInterfaces().toList().flatMap { it.inetAddresses.toList() }
                .firstOrNull { it is Inet4Address && !it.isLoopbackAddress && !it.isLinkLocalAddress }?.hostAddress
            assumeTrue("a device IPv4 interface is required for the second origin", address != null)
            return "http://$address:${socket.localPort}/foreign"
        }
        override fun close() { socket.close(); active?.close(); worker.join(1_000) }
    }
}
