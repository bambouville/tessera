package com.bambouville.tessera.feature.artifacts

import android.webkit.WebView
import androidx.compose.ui.test.ComposeTimeoutException
import androidx.compose.ui.test.junit4.ComposeTestRule
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactRetainedWebPage
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs

internal fun ComposeTestRule.awaitReadingCondition(
    name: String, timeoutMillis: Long = 5_000, describe: () -> String, condition: () -> Boolean,
) {
    try { waitUntil(name, timeoutMillis, condition) }
    catch (failure: ComposeTimeoutException) {
        throw AssertionError("Waiting for $name: ${runCatching(describe).getOrElse { it.toString() }}", failure)
    }
}

/** Samples the mounted DOM and native view, never a saved reading place. */
internal class ArtifactReadingWebProbe(private val compose: ComposeTestRule, val page: ArtifactRetainedWebPage) {
    private var pending: WebView? = null
    private var documentView: WebView? = null
    private var document = JSONObject()
    private var scriptError = "none"

    data class State(
        val address: String, val modelAddress: String, val documentAddress: String,
        val cssY: Double, val nativeY: Int, val scale: Float, val maximumCss: Double, val viewportCss: Double,
        val ready: String, val loading: Boolean, val progress: Int, val phase: String,
        val attached: Boolean, val active: Boolean, val visibility: Int, val maximumNativePx: Double,
        val title: String, val error: String,
    ) {
        override fun toString() = "address=$address model=$modelAddress document=$documentAddress " +
            "offsetCss=$cssY offsetNativePx=$nativeY scale=$scale maximumCss=$maximumCss viewportCss=$viewportCss " +
            "phase=$phase loading=$loading progress=$progress ready=$ready attached=$attached active=$active visibility=$visibility maximumNativePx=$maximumNativePx title=$title JavaScript=$error"
    }

    @Suppress("DEPRECATION")
    fun sample(): State = compose.runOnUiThread {
        val view = page.view.value
        if (documentView !== view) { documentView = view; document = JSONObject() }
        if (view != null && pending !== view) {
            pending = view
            view.evaluateJavascript("""
                ({url:document.URL,ready:document.readyState,y:window.scrollY,viewport:window.innerHeight,
                  maximum:Math.max(0,Math.max(document.body?.scrollHeight||0,document.documentElement.scrollHeight)-window.innerHeight)})
            """.trimIndent()) { raw ->
                if (page.view.value === view) {
                    runCatching { JSONObject(raw) }.onSuccess { document = it; scriptError = "none" }
                        .onFailure { scriptError = "$raw: $it" }
                }
                if (pending === view) pending = null
            }
        }
        State(view?.url ?: "none", page.state.value.url, document.optString("url", "none"),
            document.optDouble("y", Double.NaN), view?.scrollY ?: 0, view?.scale ?: 0f,
            document.optDouble("maximum", Double.NaN), document.optDouble("viewport", 0.0),
            document.optString("ready", "none"), page.state.value.isLoading, page.state.value.progress,
            page.readingRestoreDiagnostics, view?.isAttachedToWindow == true, page.surfaceActive, view?.visibility ?: -1,
            if (view != null) ArtifactWebNativePixels.maximum(view.contentHeight, view.scale, view.height) else 0.0,
            page.state.value.title, scriptError)
    }

    fun waitFor(name: String, timeoutMillis: Long = 5_000, predicate: (State) -> Boolean) {
        compose.awaitReadingCondition(name, timeoutMillis, describe = { sample().toString() }) { predicate(sample()) }
    }

    fun loaded() = waitFor("mounted document completed") {
        it.attached && it.documentAddress == it.address && it.address == it.modelAddress && it.ready == "complete"
            && !it.loading && it.progress == 100 && it.viewportCss > 0 && it.scale > 0f
    }

    fun evaluate(script: String): String {
        val result = AtomicReference<String?>(null)
        compose.runOnUiThread {
            checkNotNull(page.view.value) { "No mounted page: ${page.readingRestoreDiagnostics}" }
                .evaluateJavascript(script) { result.set(it) }
        }
        waitFor("JavaScript completed: $script") { result.get() != null }
        return result.get()!!
    }

    fun scrollCss(y: Double) {
        evaluate("window.scrollTo(0,$y);true")
        atCss(y, "the actual reader reached CSS $y")
    }

    fun atCss(y: Double, name: String) = waitFor(name) {
        it.attached && it.scale > 0f && abs(it.cssY - y) < 0.5 && abs(it.nativeY - ArtifactWebNativePixels.fromCss(y, it.scale)) <= 1
    }
}
