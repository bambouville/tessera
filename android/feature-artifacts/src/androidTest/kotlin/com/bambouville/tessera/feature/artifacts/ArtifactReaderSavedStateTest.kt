package com.bambouville.tessera.feature.artifacts

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactDocumentView
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactDiffView
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactWebView
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactRetainedWebPage
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactSftpInterceptor
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactRemoteReader
import java.util.concurrent.atomic.AtomicReference
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Rule
import org.junit.Test
import java.io.File

class ArtifactReaderSavedStateTest {
    /**
     * A CSS offset times a fractional scale can land on half a pixel (500 × 2.625 = 1312.5 on a
     * Pixel 7): the expectation rounds and the WebView's scroll position truncates. The restore
     * itself uses the stored native value, so one pixel here is rounding, not drift; the
     * CSS checks around each assertion still pin the reading place.
     */
    private fun assertNativePx(expected: Int, actual: Int) {
        org.junit.Assert.assertTrue("native offset $actual is not within 1 px of $expected", kotlin.math.abs(expected - actual) <= 1)
    }

    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun textViewerSeedsANewHolderFromActivitySavedScrollState() {
        val file = File(compose.activity.cacheDir, "reading-saved-state.txt")
        file.writeText((0..500).joinToString("\n") { "SAVED_TEXT_$it review text" })
        val restoration = StateRestorationTester(compose)
        var current: ArtifactReadingPlace? = null
        restoration.setContent {
            val place = remember { ArtifactReadingPlace() }
            current = place
            TesseraTheme { CompositionLocalProvider(LocalArtifactReadingPlace provides place) {
                ArtifactDocumentView(file, file.name, Modifier.fillMaxSize())
            } }
        }
        compose.awaitReadingCondition("mounted text content", describe = {
            "address=${file.absolutePath} offsetNativePx=${current?.scroll?.value} phase=text loading=true progress=n/a"
        }) { compose.onAllNodesWithText("SAVED_TEXT_", substring = true).fetchSemanticsNodes().isNotEmpty() }
        lateinit var old: ArtifactReadingPlace
        compose.runOnIdle { old = current!!; old.scroll.dispatchRawDelta(1379f) }
        compose.runOnIdle { assertEquals(1379, old.scroll.value) }
        restoration.emulateSavedInstanceStateRestore()
        compose.awaitReadingCondition("mounted text content", describe = {
            "address=${file.absolutePath} offsetNativePx=${current?.scroll?.value} phase=text loading=true progress=n/a"
        }) { compose.onAllNodesWithText("SAVED_TEXT_", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.runOnIdle { assertNotSame(old, current); assertEquals(1379, current!!.scroll.value) }
        file.delete()
    }

    @Test fun diffViewerSeedsANewHolderFromActivitySavedListState() {
        val diff = "@@ -1,0 +1,400 @@\n" + (0..399).joinToString("\n") { "+SAVED_DIFF_$it" }
        val restoration = StateRestorationTester(compose)
        var current: ArtifactReadingPlace? = null
        restoration.setContent {
            val place = remember { ArtifactReadingPlace() }
            current = place
            TesseraTheme { CompositionLocalProvider(LocalArtifactReadingPlace provides place) {
                ArtifactDiffView(diff, Modifier.fillMaxSize())
            } }
        }
        lateinit var old: ArtifactReadingPlace
        compose.runOnIdle { old = current!!; old.list.requestScrollToItem(47, 13) }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(47, old.list.firstVisibleItemIndex); assertEquals(13, old.list.firstVisibleItemScrollOffset) }
        restoration.emulateSavedInstanceStateRestore()
        compose.waitForIdle()
        compose.runOnIdle {
            assertNotSame(old, current)
            assertEquals(47, current!!.list.firstVisibleItemIndex)
            assertEquals(13, current!!.list.firstVisibleItemScrollOffset)
        }
    }
    @Test fun navigatingAwayWhileRestoreWaitsNeverAppliesTheOldOffsetToAnotherPage() {
        val reader = ArtifactRemoteReader { _, path, _ ->
            val height = if (path.endsWith("short.html")) 100 else 10000
            "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:${height}px'>$path</body>".toByteArray()
        }
        val source = ArtifactSftpInterceptor("reading-navigation", "/site/short.html", reader)
        val page = ArtifactRetainedWebPage("reading", "host-reading", source.pageUrl, source, 0, restoreYNativePx = 2137)
        compose.setContent { TesseraTheme {
            ArtifactWebView(source.pageUrl, "host-reading", Modifier.fillMaxSize(), interceptor = source, retainedPage = page)
        } }
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.loaded()
            probe.evaluate("location.href='${source.pageUrl.substringBeforeLast('/')}/tall.html';true")
            probe.waitFor("other document completed and cancelled the old restore") {
                it.documentAddress.endsWith("tall.html") && !it.loading && it.phase.startsWith("none")
            }
            probe.atCss(0.0, "another document never inherits the old offset")
            assertEquals("0", probe.evaluate("window.scrollY"))
            compose.runOnUiThread { org.junit.Assert.assertFalse(page.restorePending) }
        } finally { compose.runOnUiThread { page.discard() } }
    }

    @Test fun scriptScrollCancelsPendingAndEvictionSavesTheLivePlace() {
        val (store, page) = pendingReadingPage()
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            compose.runOnUiThread { assertEquals(page.restoreYNativePx, page.readingOffsetNativePx().second) }
            probe.scrollCss(500.0)
            probe.waitFor("script movement cancelled the pending restore") { it.phase.startsWith("none") }
            probe.evaluate("document.body.style.height='10000px';true")
            probe.atCss(500.0, "later growth leaves the reader at CSS500")
            val expectedNativePx = ArtifactWebNativePixels.fromCss(500.0, probe.sample().scale)
            compose.runOnUiThread {
                assertNativePx(expectedNativePx, page.readingOffsetNativePx().second)
                store.hide(); store.trim()
                val replacement = store.page("reading", "host-reading", page.initialUrl, page.sourceInterceptor, 0)
                assertNativePx(expectedNativePx, replacement.restoreYNativePx)
                assertEquals(0, replacement.restoreXNativePx)
                assertNotSame(page, replacement)
                replacement.discard()
            }
        } finally { compose.runOnUiThread { page.discard() } }
    }

    @Test fun sameDocumentAddressChangeClearsPendingAndUsesLivePlace() {
        val (_, page) = pendingReadingPage()
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.evaluate("history.pushState({},'', '#chosen');true")
            probe.waitFor("same-document address change cleared pending restoration") {
                it.documentAddress.endsWith("#chosen") && it.phase.startsWith("none")
            }
            probe.atCss(0.0, "same-document address change keeps the live top")
            compose.runOnUiThread {
                assertEquals(0, page.readingOffsetNativePx().second)
                org.junit.Assert.assertTrue(page.view.value!!.url!!.endsWith("#chosen"))
            }
        } finally { compose.runOnUiThread { page.discard() } }
    }

    @Test fun shorterDocumentClampsAtExpiryAndReportsTheLivePlace() {
        val (_, page) = pendingReadingPage()
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.waitFor("three-second deadline clamps to the nearest available native pixel", 6_000) {
                it.phase.startsWith("none") && it.maximumNativePx > 500 && kotlin.math.abs(it.nativeY - it.maximumNativePx.toInt()) <= 1
            }
            compose.runOnUiThread {
                val view = page.view.value!!
                val maximum = ArtifactWebNativePixels.maximum(view.contentHeight, view.scale, view.height).toInt()
                org.junit.Assert.assertTrue(maximum > 500)
                assertEquals(maximum, page.readingOffsetNativePx().second)
            }
        } finally { compose.runOnUiThread { page.discard() } }
    }

    @Test fun reloadWhileWaitingPreservesItsTargetAgainstThePreviousWorker() {
        val (_, page) = pendingReadingPage()
        compose.runOnUiThread { page.rememberOffsetNativePx() }
        // The old scheduled attempt must not clear a newly armed load.
        Thread.sleep(150)
        compose.runOnUiThread {
            org.junit.Assert.assertTrue(page.restorePending)
            assertEquals(page.restoreYNativePx, page.readingOffsetNativePx().second)
            page.discard()
        }
    }

    @Test fun missingRememberedSubpageAtZeroFallsBackToTheTabAtItsTop() {
        val remote = ArtifactRemoteReader { _, path, _ ->
            if (path.endsWith("missing.html")) throw java.io.FileNotFoundException(path)
            "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:1600px'>root</body>".toByteArray()
        }
        val source = ArtifactSftpInterceptor("reading-zero-fallback", "/site/root.html", remote)
        val missing = source.pageUrl.substringBeforeLast('/') + "/missing.html"
        val page = ArtifactRetainedWebPage("zero", "host-zero", source.pageUrl, source, 0, address = missing)
        compose.setContent { TesseraTheme {
            ArtifactWebView(source.pageUrl, "host-zero", Modifier.fillMaxSize(), interceptor = source, retainedPage = page)
        } }
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.waitFor("missing remembered subpage fell back to the root") {
                it.documentAddress == source.pageUrl && !it.loading && it.ready == "complete"
            }
            probe.atCss(0.0, "fallback opens atCSS0/native0")
            compose.runOnUiThread {
                assertEquals(source.pageUrl, page.view.value!!.url)
                assertEquals(0, page.readingOffsetNativePx().second)
                assertEquals(null, page.state.value.failure)
            }
        } finally { compose.runOnUiThread { page.discard() } }
    }

    @Test fun touchBeforeCompletionKeepsTheLivePlaceAfterCompletion() {
        val (_, page, finish) = slowReadingPage()
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.scrollCss(500.0)
            probe.waitFor("reader at500 in a committed, unfinished document") {
                it.phase.startsWith("committed") && it.loading && it.ready != "complete"
            }
            val expectedNativePx = ArtifactWebNativePixels.fromCss(500.0, probe.sample().scale)
            compose.runOnUiThread {
                assertEquals(page.restoreYNativePx, page.readingPlaceNativePx().yNativePx)
                val view = page.view.value!!
                val now = android.os.SystemClock.uptimeMillis()
                for ((action, time) in listOf(android.view.MotionEvent.ACTION_DOWN to now, android.view.MotionEvent.ACTION_UP to now + 40)) {
                    val event = android.view.MotionEvent.obtain(now, time, action, 10f, 10f, 0)
                    event.source = android.view.InputDevice.SOURCE_TOUCHSCREEN
                    try { view.dispatchTouchEvent(event) } finally { event.recycle() }
                }
                assertNativePx(expectedNativePx, page.readingPlaceNativePx().yNativePx)
            }
            probe.waitFor("touch cleared restoration before completion") { it.phase.startsWith("none") && it.loading }
            finish.complete(Unit)
            probe.loaded()
            probe.atCss(500.0, "completion respects the actual reader atCSS500")
        } finally { finish.complete(Unit); compose.runOnUiThread { page.discard() } }
    }

    @Test fun pushStateBeforeCompletionEvictsTheLiveAddressAndOffsetTogether() {
        val (store, page, finish) = slowReadingPage()
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.scrollCss(500.0)
            probe.waitFor("scroll500 settled before pushState in a committed, unfinished document") {
                it.phase.startsWith("committed") && it.loading
            }
            val address = page.initialUrl.substringBeforeLast('/') + "/chosen.html"
            probe.evaluate("history.pushState({},'', '${address}');true")
            probe.waitFor("pushState reached DOM/native/model addresses and cleared restoration") {
                it.documentAddress == address && it.address == address && it.modelAddress == address && it.phase.startsWith("none")
            }
            probe.atCss(500.0, "pushState keeps the liveCSS500 before eviction")
            val expectedNativePx = ArtifactWebNativePixels.fromCss(500.0, probe.sample().scale)
            compose.runOnUiThread {
                store.hide(); store.trim()
                val replacement = store.page("reading", "host-reading", page.initialUrl, page.sourceInterceptor, 0)
                assertEquals(address, replacement.readingPlaceNativePx().address)
                assertNativePx(expectedNativePx, replacement.readingPlaceNativePx().yNativePx)
                assertNotSame(page, replacement)
                replacement.discard()
            }
        } finally { finish.complete(Unit); compose.runOnUiThread { page.discard() } }
    }

    @Test fun initialFragmentScrollBeforeCompletionStillRestoresTheRememberedOffset() {
        val (_, page, finish) = slowReadingPage(fragment = true)
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.evaluate("document.getElementById('load-anchor').scrollIntoView();true")
            probe.atCss(900.0, "fragment really scrolled before completion")
            probe.waitFor("fragment is committed but not completed") { it.phase.startsWith("committed") && it.loading }
            compose.runOnUiThread {
                assertEquals(page.restoreYNativePx, page.readingPlaceNativePx().yNativePx)
                org.junit.Assert.assertTrue(page.readingPlaceNativePx().address.endsWith("#load-anchor"))
            }
            finish.complete(Unit)
            probe.loaded()
            probe.atCss(3000.0, "rememberedCSS3000 wins over the initial fragment")
        } finally { finish.complete(Unit); compose.runOnUiThread { page.discard() } }
    }

    @Test fun preCommitMismatchKeepsThePendingAddressAndOffsetPaired() {
        val (_, mounted) = pendingReadingPage()
        val probe = ArtifactReadingWebProbe(compose, mounted)
        try {
            probe.scrollCss(211.0)
            probe.waitFor("previous document completed and chose its own place") { it.ready == "complete" && it.phase.startsWith("none") }
            val expectedNativePx = ArtifactWebNativePixels.fromCss(3000.0, probe.sample().scale)
            compose.runOnUiThread {
                val address = mounted.initialUrl.substringBeforeLast('/') + "/next.html"
                val pending = ArtifactRetainedWebPage("armed", "host", mounted.initialUrl, null, 0,
                    address = address, restoreXNativePx = 7, restoreYNativePx = expectedNativePx)
                // The armed load still exposes the previous, genuinely scrolled document.
                pending.view.value = mounted.view.value
                pending.expectReadingLoad(address)
                assertEquals(address, pending.readingPlaceNativePx().address)
                assertEquals(7, pending.readingPlaceNativePx().xNativePx)
                assertEquals(expectedNativePx, pending.readingPlaceNativePx().yNativePx)
                pending.view.value = null
            }
            probe.atCss(211.0, "arming another address does not scroll the preceding document")
        } finally { compose.runOnUiThread { mounted.discard() } }
    }

    @Test fun nativePixelOffsetRoundTripsThroughReloadEvictionAndRendererRecovery() {
        val reads = java.util.concurrent.atomic.AtomicInteger(0)
        val remote = ArtifactRemoteReader { _, path, _ ->
            if (path.endsWith("/index.html")) reads.incrementAndGet()
            "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:6000px'>round trip</body>".toByteArray()
        }
        val source = ArtifactSftpInterceptor("reading-pixel-roundtrip", "/site/index.html", remote)
        val store = ArtifactBrowserReadingStore()
        val first = store.page("roundtrip", "host-reading", source.pageUrl, source, 0)
        var current by androidx.compose.runtime.mutableStateOf<ArtifactRetainedWebPage?>(first)
        var address by androidx.compose.runtime.mutableStateOf(source.pageUrl)
        val controller = com.bambouville.tessera.feature.artifacts.viewers.ArtifactWebViewController()
        store.show("roundtrip")
        compose.setContent { TesseraTheme {
            val shown = current
            if (shown != null) ArtifactWebView(address, "host-reading", Modifier.fillMaxSize(),
                interceptor = source, retainedPage = shown, controller = controller)
        } }
        try {
            var probe = ArtifactReadingWebProbe(compose, first)
            probe.loaded()
            probe.scrollCss(500.0)
            val nativePx = ArtifactWebNativePixels.fromCss(500.0, probe.sample().scale)
            val initialReads = reads.get()
            compose.runOnUiThread { controller.reload() }
            probe.waitFor("reload fetched another document") { reads.get() > initialReads && !it.loading && it.ready == "complete" }
            probe.loaded()
            probe.atCss(500.0, "reload returns CSS500 from native$nativePx")
            compose.runOnUiThread { store.hide(); current = null }
            compose.waitForIdle()
            lateinit var replacement: ArtifactRetainedWebPage
            compose.runOnUiThread {
                store.trim()
                org.junit.Assert.assertTrue(first.discarded)
                replacement = store.page("roundtrip", "host-reading", source.pageUrl, source, 0)
                assertNativePx(nativePx, replacement.restoreYNativePx)
                current = replacement
                store.show("roundtrip")
            }
            probe = ArtifactReadingWebProbe(compose, replacement)
            probe.loaded()
            probe.atCss(500.0, "eviction returns CSS500 from native$nativePx")
            compose.runOnUiThread {
                val old = replacement.view.value!!
                // Drive the platform callback on this real mounted WebView.
                org.junit.Assert.assertTrue(old.webViewClient.onRenderProcessGone(old,
                    object : android.webkit.RenderProcessGoneDetail() {
                        override fun didCrash() = false
                        override fun rendererPriorityAtExit() = android.webkit.WebView.RENDERER_PRIORITY_BOUND
                    }))
                assertNativePx(nativePx, replacement.restoreYNativePx)
                controller.reload()
            }
            probe.loaded()
            probe.atCss(500.0, "renderer recovery returns CSS500 from native$nativePx")
            compose.runOnUiThread {
                val old = replacement.view.value!!
                old.webViewClient.onRenderProcessGone(old, object : android.webkit.RenderProcessGoneDetail() {
                    override fun didCrash() = false
                    override fun rendererPriorityAtExit() = android.webkit.WebView.RENDERER_PRIORITY_BOUND
                })
                address = source.pageUrl.substringBeforeLast('/') + "/another.html"
            }
            probe.waitFor("new address recreated the dead renderer") {
                it.documentAddress.endsWith("another.html") && !it.loading && it.ready == "complete"
            }
            probe.atCss(0.0, "new document after renderer death does not inherit the old reading place")
        } finally {
            compose.runOnUiThread { current = null; store.remove("roundtrip"); source.close() }
            compose.waitForIdle()
        }
    }

    @Test fun rendererRecoveryFallsBackToTheLatestSubmittedAddress() {
        val missing = java.util.concurrent.atomic.AtomicBoolean(false)
        val remote = ArtifactRemoteReader { _, path, _ ->
            if (missing.get() && path.endsWith("/b/detail.html")) throw java.io.FileNotFoundException(path)
            "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:10000px'>$path</body>".toByteArray()
        }
        val source = ArtifactSftpInterceptor("submitted-fallback", "/site/a.html", remote)
        val submitted = source.pageUrl.substringBeforeLast('/') + "/b.html"
        val detail = source.pageUrl.substringBeforeLast('/') + "/b/detail.html"
        val page = ArtifactRetainedWebPage("submitted", "host", source.pageUrl, source, 0)
        var address by androidx.compose.runtime.mutableStateOf(source.pageUrl)
        val controller = com.bambouville.tessera.feature.artifacts.viewers.ArtifactWebViewController()
        compose.setContent { TesseraTheme {
            ArtifactWebView(address, "host", Modifier.fillMaxSize(), interceptor = source, retainedPage = page, controller = controller)
        } }
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.loaded()
            compose.runOnIdle { address = submitted }
            probe.waitFor("submitted B loaded") { it.documentAddress == submitted && !it.loading }
            probe.evaluate("location.href='$detail';true")
            probe.waitFor("B detail loaded") { it.documentAddress == detail && !it.loading }
            probe.scrollCss(731.0)
            compose.runOnUiThread {
                missing.set(true)
                val view = page.view.value!!
                view.webViewClient.onRenderProcessGone(view, object : android.webkit.RenderProcessGoneDetail() {
                    override fun didCrash() = false
                    override fun rendererPriorityAtExit() = android.webkit.WebView.RENDERER_PRIORITY_BOUND
                })
                controller.reload()
            }
            probe.waitFor("recovery must fall back to submitted B, never obsolete A") {
                it.documentAddress == submitted && it.modelAddress == submitted && !it.loading
            }
            probe.loaded()
            probe.atCss(0.0, "submitted fallback starts at the top")
            assertEquals(source.pageUrl, page.initialUrl) // The immutable origin anchor stays unchanged.
        } finally { compose.runOnUiThread { page.discard(); source.close() } }
    }

    private fun slowReadingPage(fragment: Boolean = false): Triple<ArtifactBrowserReadingStore, ArtifactRetainedWebPage, kotlinx.coroutines.CompletableDeferred<Unit>> {
        val finish = kotlinx.coroutines.CompletableDeferred<Unit>()
        val imageStarted = AtomicReference(false)
        val remote = ArtifactRemoteReader { _, path, _ ->
            if (path.endsWith("slow.png")) {
                imageStarted.set(true)
                finish.await()
                byteArrayOf()
            } else "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:6000px'><div id='load-anchor' style='position:absolute;top:900px'>anchor</div><img src='slow.png'></body>".toByteArray()
        }
        val source = ArtifactSftpInterceptor("reading-slow", "/site/tall.html", remote, timeoutMillis = 30_000)
        val store = ArtifactBrowserReadingStore()
        val address = source.pageUrl + if (fragment) "#load-anchor" else ""
        val page = store.page("reading", "host-reading", address, source, 0)
        // The fixture uses initial-scale=1; verify the actual scale after commit.
        page.restoreYNativePx = ArtifactWebNativePixels.fromCss(3000.0, compose.activity.resources.displayMetrics.density)
        page.restorePending = true
        store.show("reading")
        compose.setContent { TesseraTheme {
            ArtifactWebView(address, "host-reading", Modifier.fillMaxSize(), interceptor = source, retainedPage = page)
        } }
        val probe = ArtifactReadingWebProbe(compose, page)
        try {
            probe.waitFor("committed, scrollable document with an unfinished image", 15_000) {
                imageStarted.get() && it.phase.startsWith("committed") && it.loading && it.maximumCss > 3500
                    && it.viewportCss > 0 && it.documentAddress == address && it.attached
            }
            assertEquals(ArtifactWebNativePixels.fromCss(3000.0, probe.sample().scale), page.restoreYNativePx)
        } catch (failure: Throwable) {
            finish.complete(Unit)
            compose.runOnUiThread { page.discard() }
            throw failure
        }
        return Triple(store, page, finish)
    }

    private fun pendingReadingPage(): Pair<ArtifactBrowserReadingStore, ArtifactRetainedWebPage> {
        val remote = ArtifactRemoteReader { _, _, _ ->
            "<meta name='viewport' content='width=device-width,initial-scale=1'><body style='height:1600px'>waiting</body>".toByteArray()
        }
        val source = ArtifactSftpInterceptor("reading-pending", "/site/wait.html", remote)
        val store = ArtifactBrowserReadingStore()
        val page = store.page("reading", "host-reading", source.pageUrl, source, 0)
        store.show("reading")
        compose.setContent { TesseraTheme {
            ArtifactWebView(source.pageUrl, "host-reading", Modifier.fillMaxSize(), interceptor = source, retainedPage = page)
        } }
        val probe = ArtifactReadingWebProbe(compose, page)
        probe.loaded()
        val targetNativePx = ArtifactWebNativePixels.fromCss(3000.0, probe.sample().scale)
        compose.runOnUiThread {
            page.restoreYNativePx = targetNativePx
            page.restorePending = true
            page.expectReadingLoad(source.pageUrl)
            page.pageStarted(source.pageUrl)
            page.restoreAfterLoad(page.view.value!!, source.pageUrl)
        }
        return store to page
    }

    @Test fun servedLoadingRetainsItsPageButAReplacedInterceptorReleasesIt() {
        val reader = ArtifactRemoteReader { _, _, _ -> "<body>local fixture</body>".toByteArray() }
        val firstSource = ArtifactSftpInterceptor("served-source", "/site/index.html", reader)
        val store = ArtifactBrowserReadingStore()
        val first = store.page("served", "host", firstSource.pageUrl, firstSource, 0)
        store.show("served")
        store.reconcile(setOf("served")) { ArtifactContent.Loading }
        org.junit.Assert.assertFalse(first.discarded)
        val nextSource = ArtifactSftpInterceptor("served-source", "/site/index.html", reader)
        store.reconcile(setOf("served")) { ArtifactContent.ServedPage(nextSource.pageUrl, nextSource) }
        org.junit.Assert.assertTrue(first.discarded)
        val next = store.page("served", "host", nextSource.pageUrl, nextSource, 0)
        assertNotSame(first, next)
        store.remove("served")
        firstSource.close(); nextSource.close()
    }

}
