package com.bambouville.tessera.feature.artifacts.viewers

import androidx.core.net.toUri
import android.annotation.SuppressLint
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.ContextWrapper
import android.content.MutableContextWrapper
import android.app.Activity
import android.app.AlertDialog
import android.widget.EditText
import android.content.Intent
import android.graphics.Bitmap
import android.os.Message
import androidx.compose.ui.platform.LocalContext
import com.bambouville.tessera.core.bridge.SharedArtifacts
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.view.ViewGroup
import android.view.MotionEvent
import com.bambouville.tessera.feature.artifacts.ArtifactWebNativePixels
import com.bambouville.tessera.feature.artifacts.ArtifactWebReadingRestore
import com.bambouville.tessera.feature.artifacts.ArtifactSurfaceActivation
import android.webkit.CookieManager
import android.webkit.JsPromptResult
import android.webkit.JsResult
import android.webkit.RenderProcessGoneDetail
import android.webkit.URLUtil
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import android.view.View
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.bambouville.tessera.feature.artifacts.LocalArtifactsLocked
import com.bambouville.tessera.feature.artifacts.ArtifactWebRestoreNavigation
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.webkit.Profile
import androidx.webkit.ProfileStore
import androidx.webkit.WebStorageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraHairline
import com.bambouville.tessera.design.TesseraIconButton
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.TesseraProgressTrack
import com.bambouville.tessera.design.TesseraType
import com.bambouville.tessera.feature.artifacts.DocumentReviewForwardedCapture
import com.bambouville.tessera.feature.artifacts.ArtifactContentLoader
import com.bambouville.tessera.feature.artifacts.R
import java.io.File
import java.net.URI
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume
import org.json.JSONObject
import org.json.JSONTokener

data class ArtifactWebViewState(
    val url: String,
    val title: String = "",
    val canGoBack: Boolean = false,
    val canGoForward: Boolean = false,
    val isLoading: Boolean = true,
    val progress: Int = 0,
    val failure: String? = null,
    val networkFailure: Boolean = false,
)

/** Remember one per viewer when the browser screen supplies its own chrome. Call on the UI thread. */
class ArtifactWebViewController {
    private var owner: Any? = null
    private var view: WebView? = null
    private var beforeReload: () -> Unit = {}
    private var afterStop: () -> Unit = {}

    fun goBack(): Boolean {
        val current = view ?: return false
        if (!current.canGoBack()) return false
        current.goBack()
        return true
    }

    fun goForward(): Boolean {
        val current = view ?: return false
        if (!current.canGoForward()) return false
        current.goForward()
        return true
    }

    fun reload() {
        beforeReload()
        view?.reload()
    }

    fun stopLoading() {
        val current = view ?: return
        current.stopLoading()
        afterStop()
    }

    internal fun attach(owner: Any, view: WebView, beforeReload: () -> Unit, afterStop: () -> Unit) {
        this.owner = owner
        this.view = view
        this.beforeReload = beforeReload
        this.afterStop = afterStop
    }

    internal fun discard(view: WebView) {
        // Keep reload available until this viewer's composition is disposed.
        if (this.view === view) this.view = null
    }

    internal fun detach(owner: Any) {
        if (this.owner !== owner) return
        this.owner = null
        this.view = null
        beforeReload = {}
        afterStop = {}
    }
}

/** A page can outlive its AndroidView surface without retaining an Activity. */
class ArtifactRetainedWebPage internal constructor(
    internal val tabId: String,
    internal val hostId: String,
    internal val initialUrl: String,
    internal val sourceInterceptor: ArtifactSftpInterceptor?,
    navigation: Long,
    address: String = initialUrl,
    internal var restoreXNativePx: Int = 0,
    internal var restoreYNativePx: Int = 0,
    internal val isExternal: Boolean = false,
) {
    internal var pageInterceptor = if (isExternal) null else sourceInterceptor?.copyForWebView()
    internal val state = mutableStateOf(ArtifactWebViewState(address))
    internal val view = mutableStateOf<WebView?>(null)
    internal val rendererGone = mutableStateOf(false)
    internal val generation = mutableIntStateOf(0)
    internal var appliedReloadToken = 0L
    internal var applied = initialUrl to navigation
    private var submittedUrl = initialUrl
    internal var onStateChanged: (ArtifactWebViewState) -> Unit = {}
    internal var onTitleChanged: (String) -> Unit = {}
    internal var onCommittedUrl: (String) -> Unit = {}
    internal var controller: ArtifactWebViewController? = null
    internal var surfaceOwner: Any? = null
    internal var discarded = false
    internal var surfaceActive = false
    internal var download: Job? = null
    // Made on the first download: a page also exists where no main
    // dispatcher does (JVM tests), and most pages never download.
    private val downloadJob = Job()
    internal val downloadScope by lazy { CoroutineScope(Dispatchers.Main.immediate + downloadJob) }
    // Pending belongs to an armed load or its retry worker; every retry exit clears it.
    // Touch always wins; an address change wins after our navigation commits.
    // Initial anchor/script movement is part of loading, deliberately ignored until
    // completion supplies the baseline. A snapshot pairs pending address+offset
    // until cancelled, then live address+offset; never one of each.
    internal var restorePending = restoreXNativePx != 0 || restoreYNativePx != 0 || address != initialUrl
    internal var restoreCommitted = false
        private set
    private var offsetAtStartNativePx = 0 to 0
    private var offsetAtLoadNativePx: Int? = null
    private var offsetAtLoadXNativePx = 0
    private val activation = ArtifactSurfaceActivation()
    private var restoreGeneration = 0
    private val restoreNavigation = ArtifactWebRestoreNavigation()
    private var restoreAddress = address
    private var contextWrapper: MutableContextWrapper? = null
    private var jsDialog: AlertDialog? = null
    internal val popups = mutableSetOf<ArtifactPopupClient>()

    internal fun attachContext(context: Context): MutableContextWrapper {
        val wrapper = contextWrapper ?: MutableContextWrapper(context).also { contextWrapper = it }
        wrapper.baseContext = artifactActivity(context) ?: context
        return wrapper
    }

    internal fun detachContext() {
        download?.cancel()
        cancelDialog()
        popups.toList().forEach { it.close() }
        contextWrapper?.let { it.baseContext = it.baseContext.applicationContext }
    }

    private fun cancelDialog() { jsDialog?.dismiss(); jsDialog = null }

    internal fun showDialog(view: WebView, message: String, result: JsResult, confirm: Boolean = false, defaultValue: String? = null): Boolean {
        val activity = artifactActivity(view.context)
        if (!surfaceActive || !view.isAttachedToWindow || activity == null || activity.isFinishing || activity.isDestroyed) {
            result.cancel()
            return true
        }
        cancelDialog()
        val input = if (result is JsPromptResult) EditText(activity).apply { setText(defaultValue.orEmpty()) } else null
        var resolved = false
        val builder = AlertDialog.Builder(activity).setMessage(message)
            .setPositiveButton(android.R.string.ok) { _, _ ->
                resolved = true
                if (result is JsPromptResult) result.confirm(input?.text?.toString().orEmpty()) else result.confirm()
            }
        if (confirm || input != null) builder.setNegativeButton(android.R.string.cancel) { _, _ -> resolved = true; result.cancel() }
        if (input != null) builder.setView(input)
        val dialog = builder.create()
        dialog.setOnDismissListener {
            if (!resolved) result.cancel()
            if (jsDialog === dialog) jsDialog = null
        }
        jsDialog = dialog
        dialog.show()
        return true
    }


    companion object {
        // Pause WebAudio as well as media elements on providers without native
        // muting. Installed before page scripts, including child frames.
        internal val mediaScript = """
            (() => {
              if (window.__tesseraArtifactSurface) return;
              let active = !document.hidden;
              const contexts = new Set();
              for (const name of ['AudioContext', 'webkitAudioContext']) {
                const Base = window[name];
                if (!Base) continue;
                const resume = Base.prototype.resume;
                Base.prototype.resume = function() { return active ? resume.call(this) : Promise.resolve(); };
                window[name] = new Proxy(Base, {construct(target, args) {
                  const context = new target(...args); contexts.add(context);
                  context.addEventListener('statechange', () => { if (context.state === 'closed') contexts.delete(context); });
                  if (!active) context.suspend().catch(() => {});
                  return context;
                }});
              }
              const play = HTMLMediaElement.prototype.play;
              HTMLMediaElement.prototype.play = function() { return active ? play.call(this) : Promise.resolve(); };
              window.__tesseraArtifactSurface = shown => {
                active = shown && !document.hidden;
                if (!active) {
                  document.activeElement?.blur();
                  document.querySelectorAll('video,audio').forEach(media => media.pause());
                  contexts.forEach(context => { if (context.state !== 'closed') context.suspend().catch(() => {}); });
                }
              };
              document.addEventListener('visibilitychange', () => window.__tesseraArtifactSurface(!document.hidden));
            })();
        """.trimIndent()
    }

    /** All offsets, targets and policy inputs are native WebView pixels, never CSS pixels. */
    internal data class ReadingPlace(val address: String, val xNativePx: Int, val yNativePx: Int)

    internal val readingRestoreDiagnostics: String get() {
        val phase = if (!restorePending) "none" else if (offsetAtLoadNativePx != null) "waiting"
            else if (restoreCommitted) "committed" else "armed/provisional"
        return "$phase pending=$restoreAddress targetNativePx=($restoreXNativePx,$restoreYNativePx) " +
            "startNativePx=$offsetAtStartNativePx completedNativePx=($offsetAtLoadXNativePx,$offsetAtLoadNativePx)"
    }

    internal fun readingPlaceNativePx(touched: Boolean = false): ReadingPlace {
        view.value?.let { current ->
            val atLoad = offsetAtLoadNativePx
            if (restorePending && ArtifactWebReadingRestore.decide(
                    restoreYNativePx.toDouble(), current.scrollY.toDouble(), (atLoad ?: offsetAtStartNativePx.second).toDouble(),
                    ArtifactWebNativePixels.maximum(current.contentHeight, current.scale, current.height),
                    touched, current.url == restoreAddress, 1, committed = restoreCommitted,
                    completed = atLoad != null, horizontalMoved = current.scrollX != (if (atLoad != null) offsetAtLoadXNativePx else offsetAtStartNativePx.first)
                ) == ArtifactWebReadingRestore.Decision.CANCEL) cancelRestore()
        }
        return if (restorePending) ReadingPlace(restoreAddress, restoreXNativePx, restoreYNativePx)
            else ReadingPlace(view.value?.url ?: state.value.url, view.value?.scrollX ?: restoreXNativePx, view.value?.scrollY ?: restoreYNativePx)
    }
    internal fun readingOffsetNativePx(): Pair<Int, Int> = readingPlaceNativePx().let { it.xNativePx to it.yNativePx }
    internal fun rememberOffsetNativePx() {
        val place = readingPlaceNativePx()
        cancelRestore() // Invalidate the previous load worker before arming a reload.
        restoreXNativePx = place.xNativePx; restoreYNativePx = place.yNativePx
        restoreAddress = place.address
        restorePending = true
        offsetAtStartNativePx = (view.value?.scrollX ?: 0) to (view.value?.scrollY ?: 0)
        restoreNavigation.expect(restoreAddress)
    }
    internal fun expectReadingLoad(address: String) {
        if (restorePending && restoreAddress == address) {
            offsetAtStartNativePx = (view.value?.scrollX ?: 0) to (view.value?.scrollY ?: 0)
            restoreNavigation.expect(address)
        }
    }
    internal fun resetReadingPlaceForNavigation(address: String) {
        noteSubmittedAddress(address)
        cancelRestore()
        restoreXNativePx = 0; restoreYNativePx = 0
        restoreAddress = address
    }
    internal fun pageStarted(address: String) {
        if (!restoreNavigation.started(address) || restoreAddress != address) cancelRestore()
    }
    internal fun pageCommitted(address: String) {
        // onPageCommitVisible identifies our committed main-frame navigation.
        if (restorePending && restoreNavigation.finished(address) != null) {
            restoreCommitted = true
            readingPlaceNativePx()
        }
    }
    internal fun restoreAfterLoad(view: WebView, address: String) {
        if (!restorePending) return
        val navigation = restoreNavigation.finished(address) ?: return // Still armed for a newer load.
        restoreCommitted = true
        readingPlaceNativePx()
        if (!restorePending) return
        val generation = ++restoreGeneration
        offsetAtLoadNativePx = view.scrollY
        offsetAtLoadXNativePx = view.scrollX
        fun attempt(remaining: Int) {
            if (generation != restoreGeneration) return // A newer load owns pending now.
            if (this.view.value !== view || !restorePending || !restoreNavigation.current(navigation)) { cancelRestore(); return }
            val maximum = ArtifactWebNativePixels.maximum(view.contentHeight, view.scale, view.height)
            when (ArtifactWebReadingRestore.decide(restoreYNativePx.toDouble(), view.scrollY.toDouble(),
                offsetAtLoadNativePx!!.toDouble(), maximum, false, view.url == restoreAddress, remaining,
                committed = restoreCommitted, completed = true, horizontalMoved = view.scrollX != offsetAtLoadXNativePx)) {
                ArtifactWebReadingRestore.Decision.CANCEL -> cancelRestore()
                ArtifactWebReadingRestore.Decision.RESTORE, ArtifactWebReadingRestore.Decision.CLAMP -> {
                    val x = restoreXNativePx
                    val y = restoreYNativePx.coerceIn(0, maximum.toInt())
                    cancelRestore() // Our scroll is not a reader's cancellation.
                    view.scrollTo(x, y)
                }
                ArtifactWebReadingRestore.Decision.WAIT -> {
                    if (!view.postDelayed({ attempt(remaining - 1) }, 50)) cancelRestore()
                }
            }
        }
        // Three seconds for a growing document; expiry uses its nearest available place.
        attempt(60)
    }
    internal fun noteSubmittedAddress(address: String) { submittedUrl = address }
    internal fun readingFallbackAddress(): String? = submittedUrl.takeIf { !isExternal && restorePending && restoreAddress != it }
    internal fun fallbackReadingLoad(view: WebView): Boolean {
        val address = readingFallbackAddress() ?: return false
        cancelRestore()
        restoreXNativePx = 0; restoreYNativePx = 0
        restoreAddress = address
        state.value = state.value.copy(url = address)
        view.loadUrl(address)
        return true
    }
    internal fun cancelRestore() { restoreGeneration++; restorePending = false; restoreCommitted = false; offsetAtLoadNativePx = null; restoreNavigation.cancel() }
    internal fun setActive(value: Boolean) {
        surfaceActive = value
        if (!value) download?.cancel()
        view.value?.let { view -> activation.apply(view, value) {
            view.visibility = if (value) View.VISIBLE else View.INVISIBLE
            view.isFocusable = value
            view.isFocusableInTouchMode = value
            if (WebViewFeature.isFeatureSupported(WebViewFeature.MUTE_AUDIO)) WebViewCompat.setAudioMuted(view, !value)
            if (!isExternal) view.evaluateJavascript(artifactScopedScript(initialUrl, "window.__tesseraArtifactSurface?.(${value})"), null)
            if (value) view.onResume() else {
                cancelDialog()
                view.clearFocus()
                if (!isExternal) view.evaluateJavascript(artifactScopedScript(initialUrl, "document.activeElement?.blur();document.querySelectorAll('video,audio').forEach(m=>m.pause())"), null)
                view.onPause()
            }
        } }
    }
    internal fun discard() {
        discarded = true
        downloadJob.cancel()
        detachContext()
        cancelRestore()
        pageInterceptor?.close()
        pageInterceptor = null
        val current = view.value
        view.value = null
        onStateChanged = {}; onTitleChanged = {}; onCommittedUrl = {}
        current?.let {
            it.stopLoading()
            it.webChromeClient = null
            (it.parent as? ViewGroup)?.removeView(it)
            it.removeAllViews()
            it.destroy()
        }
    }
}

/**
 * Embeddable page content, with no dialog or system-bar ownership. A forwarded
 * page uses its leased http://127.0.0.1:<port> URL; an HTML file uses
 * [ArtifactSftpInterceptor.pageUrl]. The caller retains the forwarding lease.
 * Exhausted history falls through to the screen's back handler unless [onBack]
 * is supplied. Hide these controls and pass a remembered [controller] when the
 * browser screen draws its own chrome. Remember the interceptor for the tab;
 * changing it or the controller recreates the WebView. Another [url] on the
 * same origin keeps the WebView and its history: a new [navigation] value
 * loads it, as the address bar does.
 */
@SuppressLint("SetJavaScriptEnabled")
@Composable
fun ArtifactWebView(
    url: String,
    hostId: String,
    modifier: Modifier = Modifier,
    interceptor: ArtifactSftpInterceptor? = null,
    reloadToken: Long = 0L,
    navigation: Long = 0L,
    showControls: Boolean = true,
    controller: ArtifactWebViewController? = null,
    onTitleChanged: (String) -> Unit = {},
    onStateChanged: (ArtifactWebViewState) -> Unit = {},
    onBack: (() -> Unit)? = null,
    retainedPage: ArtifactRetainedWebPage? = null,
    isExternal: Boolean = false,
    onOpenExternalTab: (String) -> Unit = {},
    throughHostLabel: String? = null,
    onLoadThroughHost: ((String) -> Unit)? = null,
    reviewForwardAvailable: (suspend (String) -> Boolean)? = null,
    throughHostURL: String? = null,
) {
    val documentOutline = LocalDocumentReviewOutline.current
    val documentReview = LocalDocumentReview.current.takeUnless { isExternal }
    val documentReviewState = documentReview?.state?.collectAsState()?.value
    val documentReviewScope = rememberCoroutineScope()
    val reviewFetch = LocalDocumentReviewPageFetcher.current
    val forwardAvailable by rememberUpdatedState(reviewForwardAvailable)
    val openTab by rememberUpdatedState(onOpenExternalTab)
    val context = LocalContext.current
    if (!artifactProfileAllowed(isExternal, WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE))) {
        Column(modifier.padding(24.dp)) {
            Text(stringResource(R.string.artifacts_external_profile_unavailable))
            if (!SharedArtifacts.webPolicy(url).loopback) androidx.compose.material3.TextButton(onClick = { artifactSystemOpen(context, url) }) {
                Text(stringResource(R.string.artifacts_open_in_browser))
            }
        }
        return
    }
    val stateChanged by rememberUpdatedState(onStateChanged)
    val back by rememberUpdatedState(onBack)
    val tokens = LocalTesseraTokens.current
    val privateDestination = remember(throughHostURL) {
        throughHostURL?.let { SharedArtifacts.webPolicy(it).destination }?.let { "${it.scheme}:${it.host}:${it.port}" }
    }

    key(hostId, artifactWebViewOrigin(url), interceptor, controller, retainedPage, privateDestination) {
        val page = retainedPage ?: remember { ArtifactRetainedWebPage("", hostId, url, if (isExternal) null else interceptor, navigation, isExternal = isExternal) }
        val initialUrl = page.initialUrl
        val owner = remember { Any() }
        var pageInterceptor = page.pageInterceptor
        var state by page.state
        var webView by page.view
        var rendererGone by page.rendererGone
        var generation by page.generation
        var appliedReloadToken by page::appliedReloadToken
        var applied by page::applied
        val locked = LocalArtifactsLocked.current
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        val reviewView = webView as? DocumentReviewWebView
        val reviewBridge = remember(reviewView, documentReview, state.url.substringBefore('#')) {
            if (reviewView != null && documentReview != null && artifactScriptOrigins(initialUrl).isNotEmpty())
                DocumentReviewWebBridge(reviewView, documentReview, documentReviewScope, initialUrl,
                    // The bytes this navigation displayed; a forwarded page has
                    // them only through an interceptor, else none (no refetch).
                    rawBytes = { page.pageInterceptor?.reviewSnapshot?.takeIf { it.first == reviewView.url }?.second },
                    forwarded = if (reviewForwardAvailable != null) DocumentReviewForwardedCapture(reviewFetch) { address -> forwardAvailable?.invoke(address) == true } else null,
                    outlineFirst = documentOutline, resourceURL = state.url) else null
        }
        LaunchedEffect(reviewBridge, state.isLoading, state.failure) {
            if (!state.isLoading && !isExternal && reviewBridge != null && !locked) {
                if (state.failure != null) { documentReview?.refreshFailed(); return@LaunchedEffect }
                val script = context.assets.open("document-review-v1.js").bufferedReader().use { it.readText() }
                reviewView?.evaluateJavascript(artifactScopedScript(initialUrl, script)) { reviewBridge.finished() }
            }
        }
        DisposableEffect(reviewBridge) { onDispose { reviewBridge?.detach() } }
        SideEffect {
            reviewView?.review = reviewBridge
            if (!locked) reviewBridge?.sync()
            page.controller = controller
            page.onStateChanged = onStateChanged
            page.onTitleChanged = onTitleChanged
            page.setActive(!locked && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
        }
        LaunchedEffect(page) { stateChanged(state) }
        DisposableEffect(page, lifecycle, locked) {
            val observer = LifecycleEventObserver { _, _ ->
                page.setActive(!locked && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
            }
            lifecycle.addObserver(observer)
            onDispose { lifecycle.removeObserver(observer) }
        }

        fun publish(value: ArtifactWebViewState) {
            state = value
            page.onStateChanged(value)
        }

        fun sync(view: WebView) {
            if (webView !== view) return
            publish(state.copy(
                url = view.url ?: state.url,
                canGoBack = view.canGoBack(),
                canGoForward = view.canGoForward(),
            ))
        }

        fun reviveRenderer() {
            if (!rendererGone) return
            page.pageInterceptor = interceptor?.copyForWebView()
            pageInterceptor = page.pageInterceptor
            generation++
            rendererGone = false
        }

        fun beforeReload() {
            page.rememberOffsetNativePx()
            reviveRenderer()
            pageInterceptor?.resetReadGeneration()
            publish(state.copy(failure = null, isLoading = true, progress = 0))
        }

        LaunchedEffect(page, owner) {
            if (rendererGone) beforeReload()
        }

        LaunchedEffect(reloadToken) {
            if (appliedReloadToken != reloadToken) {
                appliedReloadToken = reloadToken
                beforeReload()
                webView?.reload()
            }
        }

        LaunchedEffect(navigation, url) {
            if (applied == (url to navigation)) return@LaunchedEffect
            applied = url to navigation
            page.resetReadingPlaceForNavigation(url)
            publish(state.copy(url = url, failure = null, isLoading = true, progress = 0))
            // A new address starts at its top, including after renderer death.
            if (rendererGone) reviveRenderer() else webView?.loadUrl(url)
        }

        // Review steps (an open composer or comment sheet, an armed element request)
        // take Back before page history. This handler registers after the review
        // layout's, so it would otherwise win.
        val reviewTakesBack = documentReviewState?.let {
            com.bambouville.tessera.feature.artifacts.documentReviewBack(it.enabled && it.composer != null, it.sheet, it.elementMarkArmed) !=
                com.bambouville.tessera.feature.artifacts.DocumentReviewBack.Document
        } == true
        BackHandler(enabled = (state.canGoBack || onBack != null) && !reviewTakesBack) {
            val view = webView
            if (view != null && view.canGoBack()) view.goBack() else back?.invoke()
        }

        Column(modifier.fillMaxSize().background(tokens.bg).imePadding()) {
            if (showControls) {
                Row(
                    Modifier.fillMaxWidth().background(tokens.panelBg).padding(horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    TesseraIconButton(
                        TesseraIcons.ChevronLeft, stringResource(R.string.artifacts_back), { webView?.goBack() },
                        enabled = state.canGoBack,
                        modifier = Modifier.testTag("artifact-web-back"),
                    )
                    TesseraIconButton(
                        TesseraIcons.ChevronRight, stringResource(R.string.artifacts_forward), { webView?.goForward() },
                        enabled = state.canGoForward,
                    )
                    TesseraIconButton(
                        if (state.isLoading) TesseraIcons.Close else TesseraIcons.Refresh,
                        stringResource(if (state.isLoading) R.string.artifacts_stop else R.string.artifacts_reload),
                        {
                            if (state.isLoading) {
                                pageInterceptor?.resetReadGeneration()
                                webView?.stopLoading()
                                publish(state.copy(isLoading = false))
                            } else {
                                beforeReload()
                                webView?.reload()
                            }
                        },
                    )
                    Text(
                        state.url,
                        Modifier.weight(1f).padding(horizontal = 8.dp).testTag("artifact-web-address"),
                        style = TesseraType.rowMicro,
                        color = tokens.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                    )
                }
                TesseraHairline()
            }
            Box(Modifier.fillMaxWidth().height(3.dp)) {
                if (state.isLoading) TesseraProgressTrack(state.progress / 100f)
            }
            state.failure?.let { failure ->
                if (isExternal && state.networkFailure && onLoadThroughHost != null) {
                    androidx.compose.material3.TextButton(onClick = { onLoadThroughHost(state.url) }) {
                        Text(stringResource(R.string.artifacts_load_through_host, throughHostLabel.orEmpty()))
                    }
                }
                Text(
                    failure,
                    Modifier.fillMaxWidth().background(tokens.panelBg).padding(12.dp),
                    style = TesseraType.bodySmall,
                    color = tokens.fgMuted,
                )
            }
            key(generation) {
                if (!rendererGone) AndroidView(
                    modifier = Modifier.fillMaxWidth().weight(1f).testTag("artifact-web-content"),
                    factory = { context ->
                        page.surfaceOwner = owner
                        val activeInterceptor = pageInterceptor
                        val cached = webView
                        if (cached != null) {
                            (cached.parent as? ViewGroup)?.removeView(cached)
                            page.attachContext(context)
                            controller?.attach(owner, cached, ::beforeReload) { pageInterceptor?.resetReadGeneration() }
                            page.setActive(!locked)
                            cached
                        } else createArtifactWebView(page.attachContext(context), hostId, external = isExternal,
                            privateDestination = privateDestination, ready = { view ->
                            // A disposed tab's view is already destroyed. The
                            // address may have moved on while the profile was set up.
                            if (webView === view) { page.expectReadingLoad(state.url); view.loadUrl(state.url) }
                        }).apply {
                            settings.javaScriptEnabled = true
                            val scriptOrigins = artifactScriptOrigins(initialUrl)
                            if (!isExternal && scriptOrigins.isNotEmpty() && WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                                // Never install artifact scripts in a redirected document or foreign subframe.
                                // Future message listeners/bridges must use this same exact origin set.
                                WebViewCompat.addDocumentStartJavaScript(this, ArtifactRetainedWebPage.mediaScript, scriptOrigins)
                                WebViewCompat.addDocumentStartJavaScript(this, context.assets.open("document-review-v1.js").bufferedReader().use { it.readText() }, scriptOrigins)
                            }
                            settings.setSupportMultipleWindows(true)
                            settings.javaScriptCanOpenWindowsAutomatically = false
                            val downloadView = this
                            val provisionalNonGet = AtomicReference<String?>(null)
                            setDownloadListener { address, _, disposition, mimeType, length ->
                                val source = downloadView.url ?: return@setDownloadListener
                                val sameDocumentOrigin = {
                                    webView === downloadView && artifactSameOrigin(source, downloadView.url.orEmpty())
                                }
                                val active = { sameDocumentOrigin() && page.surfaceActive && downloadView.isAttachedToWindow }
                                if (!active() || page.download?.isActive == true) return@setDownloadListener
                                fun fail(resource: Int) = publish(state.copy(failure = downloadView.context.getString(resource)))
                                if (!address.startsWith("blob:", ignoreCase = true) && provisionalNonGet.get() != null) {
                                    fail(R.string.artifacts_popup_form_refused)
                                    return@setDownloadListener
                                }
                                if (!artifactDownloadAllowed(source, address, isExternal)) {
                                    fail(R.string.artifacts_share_failed)
                                    return@setDownloadListener
                                }
                                if (length > ArtifactContentLoader.MAX_BYTES) {
                                    fail(R.string.artifacts_share_too_large)
                                    return@setDownloadListener
                                }
                                val name = URLUtil.guessFileName(address, disposition, mimeType)
                                page.download = page.downloadScope.launch {
                                    try {
                                        val file = stageWebDownload(downloadView, source, address, name, isExternal, active, sameDocumentOrigin)
                                        if (active()) {
                                            val activity = artifactActivity(downloadView.context) ?: error("missing download surface")
                                            activity.startActivity(artifactShareChooser(activity, file, name, activity.getString(R.string.artifacts_share_chooser, name)))
                                        }
                                    } catch (failure: CancellationException) {
                                        throw failure
                                    } catch (_: ArtifactDownloadTooLarge) {
                                        if (active()) fail(R.string.artifacts_share_too_large)
                                    } catch (_: Exception) {
                                        if (active()) fail(R.string.artifacts_share_failed)
                                    }
                                }
                            }
                            settings.domStorageEnabled = true
                            settings.useWideViewPort = true
                            settings.loadWithOverviewMode = true
                            settings.allowFileAccess = false
                            settings.allowContentAccess = false
                            CookieManager.getInstance().setAcceptThirdPartyCookies(this, false)
                            webChromeClient = object : WebChromeClient() {
                                override fun onCreateWindow(view: WebView, isDialog: Boolean, isUserGesture: Boolean, resultMsg: Message): Boolean {
                                    val sourceAddress = view.url
                                    val sourceActive = { webView === view && page.surfaceActive && view.isAttachedToWindow && view.url == sourceAddress }
                                    if (!isUserGesture || !sourceActive()) return false
                                    if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
                                        publish(state.copy(failure = view.context.getString(R.string.artifacts_external_profile_unavailable)))
                                        return false
                                    }
                                    val popup = createArtifactWebView(view.context, hostId, external = true) { }
                                    val client = ArtifactPopupClient(popup, isUserGesture,
                                        open = { openTab(it) },
                                        failure = { resource -> publish(state.copy(failure = view.context.getString(resource))) },
                                        closed = { page.popups.remove(it) },
                                        sourceActive = sourceActive,
                                        openInSource = { address ->
                                            val allowed = !isExternal && artifactSameOrigin(initialUrl, address)
                                            if (allowed) view.loadUrl(address)
                                            allowed
                                        })
                                    page.popups += client
                                    popup.webViewClient = client
                                    (resultMsg.obj as WebView.WebViewTransport).webView = popup
                                    resultMsg.sendToTarget()
                                    return true
                                }

                                override fun onJsAlert(view: WebView, url: String, message: String, result: JsResult): Boolean =
                                    page.showDialog(view, message, result)

                                override fun onJsConfirm(view: WebView, url: String, message: String, result: JsResult): Boolean =
                                    page.showDialog(view, message, result, confirm = true)

                                override fun onJsPrompt(view: WebView, url: String, message: String, defaultValue: String?, result: JsPromptResult): Boolean =
                                    page.showDialog(view, message, result, defaultValue = defaultValue)

                                // Leaving is never vetoed, as in WebKit without a panel delegate.
                                override fun onJsBeforeUnload(view: WebView, url: String, message: String, result: JsResult): Boolean {
                                    result.confirm()
                                    return true
                                }

                                override fun onReceivedTitle(view: WebView, title: String?) {
                                    if (webView !== view) return
                                    val learned = title.orEmpty()
                                    publish(state.copy(title = learned))
                                    if (learned.isNotBlank()) page.onTitleChanged(learned)
                                }

                                override fun onProgressChanged(view: WebView, newProgress: Int) {
                                    if (webView !== view) return
                                    publish(state.copy(progress = newProgress.coerceIn(0, 100)))
                                }
                            }
                            webViewClient = object : WebViewClient() {
                                private fun rejectForeignDocument(view: WebView, address: String): Boolean {
                                    if (webView !== view) return true
                                    if (!artifactDocumentIsForeign(initialUrl, address, isExternal)) return false
                                    // Redirects after POST can skip both request callbacks. The URL
                                    // alone is insufficient to restart that navigation as a new tab.
                                    val failure = if (provisionalNonGet.get() != null) R.string.artifacts_popup_form_refused else R.string.artifacts_link_failed
                                    page.cancelRestore()
                                    page.resetReadingPlaceForNavigation(initialUrl)
                                    webView = null
                                    page.controller?.discard(view)
                                    activeInterceptor?.close()
                                    page.popups.toList().forEach { it.close() }
                                    rendererGone = true
                                    publish(state.copy(url = initialUrl, canGoBack = false, canGoForward = false,
                                        isLoading = false, progress = 0, networkFailure = false,
                                        failure = view.context.getString(failure)))
                                    view.stopLoading()
                                    (view.parent as? ViewGroup)?.removeView(view)
                                    view.destroy()
                                    return true
                                }

                                override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                                    val address = request.url.toString()
                                    if (request.isForMainFrame) provisionalNonGet.set(address.takeUnless { request.method.equals("GET", true) })
                                    if (isExternal) return null
                                    // POST navigations do not reliably visit shouldOverrideUrlLoading.
                                    // Block their cross-origin request before the artifact profile sends it.
                                    // WebView also asks here for data: documents, so the viewer's own opaque
                                    // initial document must pass the same rule as the page callbacks.
                                    if (request.isForMainFrame && artifactDocumentIsForeign(initialUrl, address, external = false)) {
                                        return WebResourceResponse("text/plain", "UTF-8", java.io.ByteArrayInputStream(ByteArray(0)))
                                    }
                                    return activeInterceptor?.intercept(address, request.method, request.isForMainFrame)
                                }

                                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                    if (webView !== view) return true
                                    when (artifactWebNavigation(initialUrl, request.url.toString(), request.isForMainFrame, request.hasGesture(), external = isExternal,
                                        linkActivated = artifactLinkActivated(request.hasGesture(), view.hitTestResult.type), currentUrl = view.url)) {
                                        ArtifactWebNavigation.InPage -> return false
                                        ArtifactWebNavigation.Blocked -> {
                                            publish(state.copy(failure = view.context.getString(R.string.artifacts_link_failed)))
                                            return true
                                        }
                                        ArtifactWebNavigation.External -> Unit
                                    }
                                    val address = request.url.toString()
                                    if (request.url.scheme in setOf("http", "https")) {
                                        if (artifactCanOpenForeignRequest(request.method, request.isRedirect, provisionalNonGet.get() != null)) {
                                            openTab(address)
                                        } else {
                                            publish(state.copy(failure = view.context.getString(R.string.artifacts_popup_form_refused)))
                                        }
                                    } else artifactSystemOpen(view.context, address, userTap = request.hasGesture())
                                    return true
                                }

                                override fun onPageStarted(view: WebView, address: String, favicon: Bitmap?) {
                                    if (webView !== view) return
                                    page.download?.cancel()
                                    if (rejectForeignDocument(view, address)) return
                                    (view as? DocumentReviewWebView)?.review?.started() ?: documentReview?.navigating()
                                    page.pageStarted(address)
                                    publish(state.copy(url = address, isLoading = true, progress = 0, failure = null, networkFailure = false))
                                    sync(view)
                                }

                                override fun onPageCommitVisible(view: WebView, address: String) {
                                    if (rejectForeignDocument(view, address)) return
                                    val pending = provisionalNonGet.get()
                                    if (pending == address) provisionalNonGet.compareAndSet(pending, null)
                                    page.pageCommitted(address)
                                    page.onCommittedUrl(address)
                                }

                                override fun onScaleChanged(view: WebView, oldScale: Float, newScale: Float) {
                                    (view as? DocumentReviewWebView)?.review?.resized()
                                }

                                override fun onPageFinished(view: WebView, address: String) {
                                    if (webView !== view) return
                                    if (rejectForeignDocument(view, address)) return
                                    page.onCommittedUrl(address)
                                    publish(state.copy(url = address, isLoading = false, progress = 100))
                                    sync(view)
                                    page.restoreAfterLoad(view, address)
                                    if (!page.surfaceActive) page.setActive(false)
                                }

                                override fun doUpdateVisitedHistory(view: WebView, address: String, isReload: Boolean) {
                                    if (rejectForeignDocument(view, address)) return
                                    if (SharedArtifacts.webPolicy(address).valid) page.onCommittedUrl(address)
                                    page.readingOffsetNativePx()
                                    publish(state.copy(url = address))
                                    sync(view)
                                }

                                override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                                    if (webView !== view || !request.isForMainFrame) return
                                    if (page.fallbackReadingLoad(view)) return
                                    publish(state.copy(isLoading = false, url = request.url.toString(), networkFailure = error.errorCode in setOf(WebViewClient.ERROR_HOST_LOOKUP, WebViewClient.ERROR_CONNECT, WebViewClient.ERROR_TIMEOUT, WebViewClient.ERROR_IO), failure = error.description?.toString() ?: view.context.getString(R.string.artifacts_page_no_answer)))
                                    sync(view)
                                }

                                override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
                                    if (webView !== view || !request.isForMainFrame) return
                                    if (page.fallbackReadingLoad(view)) return
                                    publish(state.copy(isLoading = false, failure = view.context.getString(R.string.artifacts_page_returned, response.statusCode)))
                                    sync(view)
                                }

                                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                                    if (webView !== view) { discardArtifactWebRenderer(view, detail); return true }
                                    page.download?.cancel()
                                    (view as? DocumentReviewWebView)?.review?.let { it.started(); it.detach() }
                                    page.popups.toList().forEach { it.close() }
                                    page.rememberOffsetNativePx()
                                    webView = null
                                    page.controller?.discard(view)
                                    activeInterceptor?.close()
                                    rendererGone = true
                                    publish(state.copy(canGoBack = false, canGoForward = false, isLoading = false,
                                        progress = 0, networkFailure = false, failure = view.context.getString(R.string.artifacts_page_no_answer)))
                                    discardArtifactWebRenderer(view, detail)
                                    return true
                                }
                            }
                            // AndroidView owns measurement, as in TunnelWebBrowserContent.
                            // MATCH_PARENT params here can cover the Compose chrome.
                            // Returns false for every event, so the WebView still
                            // handles finger taps and accessibility clicks itself.
                            @SuppressLint("ClickableViewAccessibility")
                            val readingTouch = View.OnTouchListener { _, event ->
                                if (event.actionMasked == MotionEvent.ACTION_DOWN) page.readingPlaceNativePx(touched = true)
                                false
                            }
                            setOnTouchListener(readingTouch)
                            setOnScrollChangeListener { _, _, _, _, _ -> page.readingOffsetNativePx() }
                            webView = this
                            page.setActive(!locked)
                            controller?.attach(
                                owner,
                                this,
                                beforeReload = ::beforeReload,
                                afterStop = {
                                    pageInterceptor?.resetReadGeneration()
                                    publish(state.copy(isLoading = false))
                                },
                            )
                        }
                    },
                )
            }
        }

        DisposableEffect(page) {
            onDispose {
                if (page.surfaceOwner === owner) {
                    page.surfaceOwner = null
                    page.setActive(false)
                    page.onStateChanged = {}; page.onTitleChanged = {}
                    controller?.detach(owner)
                    page.controller = null
                    (webView?.parent as? ViewGroup)?.removeView(webView)
                    page.detachContext()
                    if (retainedPage == null) page.discard()
                }
            }
        }
    }
}

/** The scheme and authority one viewer serves; any other part of the address may change under it. */
internal fun artifactWebViewOrigin(url: String): String = runCatching {
    // A blob: document has the origin it was created in (`blob:https://host/uuid`).
    if (url.startsWith("blob:", ignoreCase = true)) return@runCatching artifactWebViewOrigin(url.substring(5))
    val schemeEnd = url.indexOf("://")
    if (schemeEnd < 1) url else {
        val end = url.indexOfAny(charArrayOf('/', '?', '#'), schemeEnd + 3).let { if (it < 0) url.length else it }
        val origin = url.substring(0, end)
        val uri = URI(origin)
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        val host = uri.host?.lowercase(Locale.ROOT)
        if (scheme == null || host == null || uri.rawUserInfo != null) origin else {
            val port = uri.port.takeUnless { it < 0 || it == 80 && scheme == "http" || it == 443 && scheme == "https" }
            "$scheme://$host" + (port?.let { ":$it" } ?: "")
        }
    }
}.getOrDefault(url)

/** A dead renderer must leave the hierarchy before WebView is destroyed. */
internal fun discardArtifactWebRenderer(view: WebView, detail: RenderProcessGoneDetail) {
    Log.w("artifacts", "artifacts_web_renderer_gone: crashed=${detail.didCrash()}")
    (view.parent as? ViewGroup)?.removeView(view)
    if (view is DocumentReviewWebView) view.reviewRendererDestroyed = true
    view.destroy()
}

/** Browser pages own their canvas; only bundled token-colored viewers are clear. */
internal enum class ArtifactWebCanvas {
    BrowserPage, RenderedViewer;

    val isOpaque: Boolean get() = this == BrowserPage
}

internal fun WebView.applyArtifactCanvas(canvas: ArtifactWebCanvas) {
    setBackgroundColor(if (canvas.isOpaque) android.graphics.Color.WHITE else android.graphics.Color.TRANSPARENT)
    // API 33+: preserve author dark styles without synthesizing them for light pages.
    settings.isAlgorithmicDarkeningAllowed = false
}

/**
 * UI thread only. Assign the host profile before touching settings, cookies,
 * or navigation. [ready] runs on a later UI turn, once the profile may load a page.
 */
internal fun createArtifactWebView(context: Context, hostId: String, external: Boolean = false,
    privateDestination: String? = null, ready: (WebView) -> Unit,
): WebView {
    require(hostId.isNotBlank())
    check(artifactProfileAllowed(external, WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)))
    val view = DocumentReviewWebView(context)
    val readyWithCanvas = {
        view.applyArtifactCanvas(ArtifactWebCanvas.BrowserPage)
        ready(view)
    }
    val main = Handler(Looper.getMainLooper())
    if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
        val store = ProfileStore.getInstance()
        val name = artifactProfileName(hostId, external, privateDestination)
        // getProfile cannot ask: some WebView builds throw for a missing name.
        val created = name !in store.allProfileNames
        val profile = store.getOrCreateProfile(name)
        WebViewCompat.setProfile(view, profile.name)
        if (external) { view.settings.allowFileAccess = false; view.settings.allowContentAccess = false }
        // WebView saves its profile list on a timer. After a process death
        // before that save, a new profile can be handed the lost profile's
        // directory, with another host's cookies, storage and cache. No page
        // of that profile loads until they are gone, including later tabs.
        pendingArtifactProfilePurges[name]?.let { waiting ->
            waiting += readyWithCanvas
            return view
        }
        if (created) {
            view.clearCache(true)
            pendingArtifactProfilePurges[name] = mutableListOf(readyWithCanvas)
            clearArtifactProfileData(profile) { pendingArtifactProfilePurges.remove(name)?.forEach { it() } }
            return view
        }
    } else if (artifactProfileFallbackLogged.compareAndSet(false, true)) {
        Log.w("artifacts", "artifacts_web_profile_unavailable: MULTI_PROFILE is not supported")
    }
    main.post { readyWithCanvas() }
    return view
}

/**
 * UI thread only. WebView never unloads a profile this process has used, so a
 * loaded profile cannot be deleted before the next start. Its cookies and
 * storage go now; the next start's reconciliation deletes the profile itself.
 */
fun deleteArtifactProfile(hostId: String) {
    if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return
    deleteArtifactProfiles(ChromiumArtifactProfiles, listOf(hostId))
}

/** UI thread only. Call at startup with every saved host's ID, before any artifacts WebView loads. */
fun reconcileArtifactProfiles(liveHostIds: Set<String>) {
    if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return
    reconcileArtifactProfiles(ChromiumArtifactProfiles, liveHostIds)
}

internal interface ArtifactProfileStore {
    val names: List<String>
    /** Throws IllegalStateException while this process has the profile loaded. */
    fun delete(name: String)
    fun clearData(name: String)
}

internal fun reconcileArtifactProfiles(store: ArtifactProfileStore, liveHostIds: Set<String>) {
    deleteArtifactProfileNames(store, store.names.filter { artifactProfileHost(it)?.let { host -> host !in liveHostIds } == true })
}

internal fun deleteArtifactProfiles(store: ArtifactProfileStore, hostIds: Collection<String>) {
    deleteArtifactProfileNames(store, store.names.filter { artifactProfileHost(it)?.let { host -> host in hostIds } == true })
}

private fun deleteArtifactProfileNames(store: ArtifactProfileStore, names: List<String>) {
    for (name in names) {
        try {
            store.delete(name)
        } catch (_: IllegalStateException) {
            try { store.clearData(name) } catch (_: RuntimeException) {}
        } catch (_: RuntimeException) {
        }
    }
}

private object ChromiumArtifactProfiles : ArtifactProfileStore {
    override val names: List<String> get() {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return emptyList()
        return ProfileStore.getInstance().allProfileNames
    }
    override fun delete(name: String) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return
        ProfileStore.getInstance().deleteProfile(name)
    }
    override fun clearData(name: String) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return
        val store = ProfileStore.getInstance()
        if (name in store.allProfileNames) clearArtifactProfileData(store.getOrCreateProfile(name))
    }
}

/** UI thread only. [done] runs on the UI thread once cookies and storage are gone. */
private fun clearArtifactProfileData(profile: Profile, done: () -> Unit = {}) {
    if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) return done()
    val cookies = profile.cookieManager
    val main = Handler(Looper.getMainLooper())
    val pending = AtomicInteger(2)
    val finished = Runnable {
        if (pending.decrementAndGet() != 0) return@Runnable
        // flush() blocks on disk, so it never runs on the UI thread.
        Dispatchers.IO.asExecutor().execute { cookies.flush() }
        main.post(done)
    }
    profile.geolocationPermissions.clearAll()
    cookies.removeAllCookies { finished.run() }
    if (WebViewFeature.isFeatureSupported(WebViewFeature.DELETE_BROWSING_DATA)) {
        WebStorageCompat.deleteBrowsingData(profile.webStorage, finished)
    } else {
        // Without this feature, storage deletion has no completion signal.
        profile.webStorage.deleteAllData()
        finished.run()
    }
}

private const val ARTIFACT_PROFILE_PREFIX = "artifacts-"
private const val ARTIFACT_PRIVATE_PROFILE_PREFIX = "private-artifacts-v1-"
// UI thread only: readiness callbacks waiting for a new profile's purge.
private val pendingArtifactProfilePurges = mutableMapOf<String, MutableList<() -> Unit>>()
private val artifactProfileFallbackLogged = AtomicBoolean(false)

internal enum class ArtifactWebNavigation { InPage, External, Blocked }

internal fun artifactProfileAllowed(external: Boolean, multiProfileSupported: Boolean): Boolean = !external || multiProfileSupported

internal fun artifactProfileName(hostId: String, external: Boolean, privateDestination: String? = null): String {
    if (external) return "external-web-v1"
    if (privateDestination == null) return ARTIFACT_PROFILE_PREFIX + hostId
    val key = MessageDigest.getInstance("SHA-256").digest(privateDestination.encodeToByteArray())
        .joinToString("") { "%02x".format(Locale.ROOT, it) }
    return "$ARTIFACT_PRIVATE_PROFILE_PREFIX$hostId-$key"
}

private fun artifactProfileHost(name: String): String? = when {
    name.startsWith(ARTIFACT_PRIVATE_PROFILE_PREFIX) -> name.removePrefix(ARTIFACT_PRIVATE_PROFILE_PREFIX).substringBeforeLast('-', "")
    name.startsWith(ARTIFACT_PROFILE_PREFIX) -> name.removePrefix(ARTIFACT_PROFILE_PREFIX)
    else -> ""
}.takeIf { it.isNotEmpty() }

internal fun artifactSystemOpen(context: Context, address: String, userTap: Boolean = false): Boolean {
    val uri = address.toUri()
    val scheme = uri.scheme?.lowercase(Locale.ROOT)
    val allowed = if (scheme in setOf("http", "https")) SharedArtifacts.webPolicy(address).valid
        else userTap && scheme in setOf("mailto", "tel")
    if (!allowed) return false
    return try { context.startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); true }
    catch (_: ActivityNotFoundException) { false } catch (_: SecurityException) { false }
}

/** GET forms also carry hasGesture. Distinguish anchor taps without changing browser history. */
internal fun artifactLinkActivated(hasGesture: Boolean, hitType: Int): Boolean = hasGesture &&
    hitType in setOf(WebView.HitTestResult.SRC_ANCHOR_TYPE, WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE)

internal fun artifactCanOpenForeignRequest(method: String, redirect: Boolean, provisionalNonGet: Boolean): Boolean =
    method.equals("GET", true) && (!redirect || !provisionalNonGet)

internal fun artifactDownloadAllowed(source: String, address: String, external: Boolean,
    validWeb: (String) -> Boolean = { SharedArtifacts.webPolicy(it).valid },
): Boolean {
    if (address.startsWith("blob:", ignoreCase = true)) {
        return artifactSameOrigin(source, address.substring(5)) && artifactScriptOrigins(source).isNotEmpty()
    }
    if (artifactScriptOrigins(address).isEmpty()) return false
    return artifactSameOrigin(source, address) || external && validWeb(address)
}

private class ArtifactDownloadTooLarge : Exception()

private suspend fun stageWebDownload(view: WebView, source: String, address: String, name: String, external: Boolean,
    active: () -> Boolean, sameDocumentOrigin: () -> Boolean,
): File {
    val key = "window[${JSONObject.quote("__tesseraDownload_${UUID.randomUUID()}")}]"
    val root = File(view.context.cacheDir, "exports/artifacts")
    val directory = File(root, UUID.randomUUID().toString())
    val file = File(directory, artifactExportName(name))
    val redirect = if (external) "follow" else "error"
    var finished = false
    // Fetch in the originating document, where Chromium owns cookies, auth
    // and blob URLs. Pull bounded chunks and expose no native script bridge.
    val start = """
        const transfer = $key = { value: "", abort: new AbortController() };
        let reader, bytes;
        async function pump() {
            transfer.value = "";
            try {
                while (!bytes?.length) {
                    const part = await reader.read();
                    if (part.done) { transfer.value = "!done"; return; }
                    bytes = part.value;
                }
                const piece = bytes.subarray(0, 48 * 1024);
                transfer.value = btoa(String.fromCharCode(...piece));
                bytes = bytes.subarray(piece.length);
            } catch (_) { transfer.value = "!error"; }
        }
        transfer.take = () => {
            const value = transfer.value;
            if (value && !value.startsWith("!")) pump();
            return value;
        };
        fetch(${JSONObject.quote(address)}, { credentials: "include", redirect: "$redirect", signal: transfer.abort.signal })
            .then(response => {
                if (!response.ok || !response.body) throw Error();
                reader = response.body.getReader();
                pump();
            }).catch(() => { transfer.value = "!error"; });
    """.trimIndent()
    try {
        check(active())
        view.evaluateJavascript(artifactScopedScript(source, start), null)
        withContext(Dispatchers.IO) {
            reapArtifactExports(root, System.currentTimeMillis())
            check(directory.mkdirs())
            file.outputStream().buffered().use { output ->
                var total = 0L
                while (true) {
                    val piece = withContext(Dispatchers.Main.immediate) {
                        withTimeoutOrNull(30_000) {
                            var next: String
                            do {
                                check(active())
                                next = evaluateWebDownload(view, source, key)
                                if (next.isEmpty()) delay(40)
                            } while (next.isEmpty())
                            next
                        } ?: error("download timed out")
                    }
                    if (piece == "!done") break
                    check(piece != "!error" && piece.length <= 64 * 1024)
                    val bytes = Base64.decode(piece, Base64.NO_WRAP)
                    total += bytes.size
                    if (total > ArtifactContentLoader.MAX_BYTES) throw ArtifactDownloadTooLarge()
                    output.write(bytes)
                }
            }
        }
        finished = true
        return file
    } finally {
        if (sameDocumentOrigin()) runCatching {
            view.evaluateJavascript(artifactScopedScript(source, "$key?.abort.abort(); delete $key;"), null)
        }
        if (!finished) withContext(Dispatchers.IO + NonCancellable) { directory.deleteRecursively() }
    }
}

private suspend fun evaluateWebDownload(view: WebView, source: String, key: String): String =
    suspendCancellableCoroutine<String?> { continuation ->
        view.evaluateJavascript(artifactScopedScript(source, "return $key?.take();")) { result ->
            continuation.resume(runCatching { JSONTokener(result).nextValue() as? String }.getOrNull())
        }
    } ?: error("download document changed")

internal fun artifactWebNavigation(initialUrl: String, targetUrl: String, mainFrame: Boolean, hasGesture: Boolean, external: Boolean = false,
    validWeb: (String) -> Boolean = { SharedArtifacts.webPolicy(it).valid },
    loopback: (String) -> Boolean = { SharedArtifacts.classifyLink(it) is com.bambouville.tessera.core.bridge.SharedArtifactsLinkClass.RemoteLoopback },
    linkActivated: Boolean = hasGesture,
    currentUrl: String? = null,
): ArtifactWebNavigation {
    val scheme = targetUrl.substringBefore(':', "").lowercase(Locale.ROOT)
    if (targetUrl.startsWith("$scheme://", true) && artifactWebViewOrigin(targetUrl).substringAfter("://").contains('@')) return ArtifactWebNavigation.Blocked
    if (scheme in setOf("mailto", "tel")) return if (mainFrame && hasGesture) ArtifactWebNavigation.External else ArtifactWebNavigation.Blocked
    if (mainFrame && linkActivated && artifactSameDocument(currentUrl ?: initialUrl, targetUrl)) return ArtifactWebNavigation.InPage
    if (!external && artifactSameOrigin(initialUrl, targetUrl)) return ArtifactWebNavigation.InPage
    if (scheme !in setOf("http", "https") || !validWeb(targetUrl)) return ArtifactWebNavigation.Blocked
    if (!external && loopback(targetUrl)) return ArtifactWebNavigation.Blocked
    // Public subframes stay embedded. Only a top-level foreign document needs
    // a new external tab; document-start/runtime scripts retain exact origins.
    return if (external || !mainFrame) ArtifactWebNavigation.InPage else ArtifactWebNavigation.External
}

/**
 * A started top-level document this artifact viewer must abandon. The viewer's own initial
 * document never is, even when it is opaque (a `data:` fixture has no origin to compare).
 */
internal fun artifactDocumentIsForeign(initialUrl: String, address: String, external: Boolean): Boolean =
    !external && address != initialUrl && !artifactSameOrigin(initialUrl, address)

/** Compare the live document, keeping encoded paths and queries significant. */
internal fun artifactSameDocument(current: String, destination: String): Boolean = runCatching {
    val a = URI(current)
    val b = URI(destination)
    b.scheme?.lowercase(Locale.ROOT) in setOf("http", "https") && artifactSameOrigin(current, destination) &&
        (a.rawPath.takeUnless { it.isNullOrEmpty() } ?: "/") == (b.rawPath.takeUnless { it.isNullOrEmpty() } ?: "/") &&
        a.rawQuery == b.rawQuery
}.getOrDefault(false)

internal fun artifactSameOrigin(first: String, second: String): Boolean = runCatching {
    val a = URI(artifactWebViewOrigin(first))
    val b = URI(artifactWebViewOrigin(second))
    fun port(value: URI) = if (value.port >= 0) value.port else if (value.scheme.equals("https", true)) 443 else 80
    a.rawUserInfo == null && b.rawUserInfo == null && a.host != null && b.host != null && a.scheme.equals(b.scheme, true) && a.host.equals(b.host, true) && port(a) == port(b)
}.getOrDefault(false)

/** Resolve each time: a retained wrapper may now belong to another Activity. */
internal fun artifactActivity(context: Context): Activity? {
    var current: Context? = context
    val seen = mutableSetOf<Context>()
    while (current != null && seen.add(current)) {
        if (current is Activity) return current
        current = (current as? ContextWrapper)?.baseContext
    }
    return null
}

/**
 * Exact rules for document-start scripts and any future web-message listener. No wildcard.
 * Only a clean http(s) origin qualifies: an opaque document (data:, about:) has no rule
 * WebView accepts, and an invalid rule throws inside composition. Those get no artifact script.
 */
internal fun artifactScriptOrigins(url: String): Set<String> {
    val origin = artifactWebViewOrigin(url)
    val scheme = origin.substringBefore("://", "").lowercase(Locale.ROOT)
    val authority = origin.substringAfter("://", "")
    return if ((scheme == "http" || scheme == "https") && authority.isNotEmpty() && '@' !in authority && '/' !in authority) {
        setOf(origin)
    } else emptySet()
}

/** Runtime evaluations have the same boundary, including a redirect racing a lifecycle change. */
internal fun artifactScopedScript(initialUrl: String, script: String): String =
    "(() => { if (location.origin !== ${org.json.JSONObject.quote(artifactWebViewOrigin(initialUrl))}) return; $script })();"

internal enum class ArtifactPopupRoute { Open, Refuse }
internal fun artifactPopupRoute(method: String): ArtifactPopupRoute =
    if (method.equals("GET", true)) ArtifactPopupRoute.Open else ArtifactPopupRoute.Refuse

/** An unmounted popup is only a routing surrogate, never a place to load a document. */
internal class ArtifactPopupClient(
    private val popup: WebView,
    private val userGesture: Boolean,
    private val open: (String) -> Unit,
    private val failure: (Int) -> Unit,
    private val closed: (ArtifactPopupClient) -> Unit,
    private val timeoutMillis: Long = 5_000,
    private val sourceActive: () -> Boolean = { true },
    private val openInSource: (String) -> Boolean = { false },
) : WebViewClient() {
    private val main = Handler(Looper.getMainLooper())
    private var finished = false // Main-thread only.
    private val timeout = Runnable { if (!finished) { if (sourceActive()) failure(R.string.artifacts_link_failed); close() } }
    init { main.postDelayed(timeout, timeoutMillis) }

    private fun route(address: String, method: String) {
        if (finished || address == "about:blank") return
        if (!sourceActive()) { close(); return }
        when {
            artifactPopupRoute(method) == ArtifactPopupRoute.Refuse -> failure(R.string.artifacts_popup_form_refused)
            openInSource(address) -> Unit
            SharedArtifacts.webPolicy(address).valid -> open(address)
            userGesture && address.toUri().scheme in setOf("mailto", "tel") -> {
                if (!artifactSystemOpen(popup.context, address, userTap = true)) failure(R.string.artifacts_link_failed)
            }
            else -> failure(R.string.artifacts_link_failed)
        }
        close()
    }

    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
        if (request.isForMainFrame) route(request.url.toString(), request.method)
        return true
    }

    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
        // POST skips shouldOverrideUrlLoading. Observe its method before refusing;
        // never replay a submitted body as GET and never let the surrogate commit.
        if (request.isForMainFrame) {
            val address = request.url.toString()
            val method = request.method
            main.post { route(address, method) }
        }
        return WebResourceResponse("text/plain", "UTF-8", java.io.ByteArrayInputStream(ByteArray(0)))
    }

    override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
        if (request.isForMainFrame && !finished) {
            if (sourceActive()) failure(R.string.artifacts_link_failed)
            close()
        }
    }

    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
        if (!finished && sourceActive()) failure(R.string.artifacts_page_no_answer)
        close(rendererGone = true)
        return true
    }

    internal fun close(rendererGone: Boolean = false) {
        if (finished) return
        finished = true
        main.removeCallbacks(timeout)
        closed(this)
        // After renderer loss WebView permits only destroy().
        if (!rendererGone) popup.stopLoading()
        // Cancel any in-flight request, including the empty response handed
        // to Chromium's IO thread for a refused POST. Destroying the WebView
        // while that thread still reads it trips Chromium's dangling-pointer
        // check (SIGTRAP on Chrome_IOThread), so let it settle first.
        if (!rendererGone) popup.loadUrl("about:blank")
        (popup.parent as? ViewGroup)?.removeView(popup)
        main.postDelayed({ popup.destroy() }, SURROGATE_DESTROY_DELAY_MILLIS)
    }

    private companion object {
        const val SURROGATE_DESTROY_DELAY_MILLIS = 1_000L
    }
}
