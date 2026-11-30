package com.bambouville.tessera

import androidx.activity.ComponentActivity
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.UiAutomation
import android.content.MutableContextWrapper
import android.graphics.Rect
import android.os.SystemClock
import android.util.Log
import android.view.InputDevice
import android.view.MotionEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import android.webkit.WebView
import androidx.test.platform.app.InstrumentationRegistry
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.ComposeTimeoutException
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.feature.artifacts.ArtifactReadingShellFixture
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.atomic.AtomicReference

/** The real root bar disposes the real browser; the fixture cannot connect. */
class ReadingPlaceShellInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun rootSwitchKeepsTheLivePageIncludingDomFormHistoryAndOffset() {
        val fixture = ArtifactReadingShellFixture.create(compose.activity.applicationContext)
        compose.setContent {
            TesseraTheme {
                var selected by remember { mutableStateOf(CompactRootTab.Artifacts) }
                CompactRootScaffold(selected, true, { selected = it }, Modifier.fillMaxSize()) { padding ->
                    when (selected) {
                        CompactRootTab.Artifacts -> fixture.Content(Modifier.padding(padding))
                        else -> Text(selected.label, Modifier.padding(padding))
                    }
                }
            }
        }
        val ready = AtomicReference(false)
        // The WebView's initial blank document is already 'complete': wait for
        // the served page itself, with its body parsed, before seeding it.
        waitFor("served page ready", 20_000) {
            compose.runOnUiThread {
                fixture.webView()?.evaluateJavascript(
                    "location.protocol === 'https:' && document.readyState === 'complete' && document.body !== null"
                ) { ready.set(it == "true") }
            }
            ready.get()
        }
        val first = AtomicReference<android.webkit.WebView>()
        val seeded = AtomicReference(false)
        compose.runOnIdle {
            first.set(fixture.webView())
            first.get().evaluateJavascript("""
                document.body.style.minHeight='14000px';
                const field=document.createElement('input');field.id='reading-draft';field.value='unsent review';document.body.append(field);
                window.reviewState=731;history.pushState({review:731},'', '#review');window.scrollTo(0,1731);
                const select=document.createElement('select');select.id='reading-select';
                select.innerHTML='<option value="first">First review</option><option value="second">Second review</option>';
                select.style='position:fixed;left:20px;top:20px;z-index:10000';document.body.append(select);
                const button=document.createElement('button');button.id='reading-confirm';button.textContent='Confirm review';
                button.style='position:fixed;left:20px;top:90px;z-index:10000';
                button.onclick=()=>{window.reviewConfirmed=confirm('Review decision?')};document.body.append(button);true;
            """.trimIndent()) { seeded.set(it == "true") }
        }
        waitFor("seed script result") { seeded.get() }
        // Chromium snaps scrollTo to whole device pixels (1731 reads back as
        // 1730.67 at 2.625x). The switch must keep exactly the offset it found.
        val offset = evaluate(first.get(), "String(window.scrollY)").trim('"')
        assertTrue("Seeded offset $offset is not about 1731", kotlin.math.abs(offset.toDouble() - 1731) < 1)
        verifyNativeControls(first.get(), "Second review", "second")
        compose.onNodeWithTag("root-agents").performClick()
        compose.runOnIdle { assertSame(compose.activity.applicationContext, (first.get().context as MutableContextWrapper).baseContext) }
        compose.onNodeWithTag("root-artifacts").performClick()
        compose.waitForIdle()
        compose.runOnIdle {
            assertSame(first.get(), fixture.webView())
            assertSame(compose.activity, (first.get().context as MutableContextWrapper).baseContext)
        }
        verifyNativeControls(first.get(), "First review", "first")
        val state = AtomicReference<String>()
        compose.runOnIdle {
            fixture.webView()!!.evaluateJavascript("[window.scrollY,window.reviewState,document.getElementById('reading-draft').value,history.state.review].join('|')") { state.set(it) }
        }
        waitFor("restored page state") { state.get() != null }
        assertEquals("\"$offset|731|unsent review|731\"", state.get())
        compose.runOnIdle { fixture.release() }
    }
    /// Names the step a timeout interrupted: a cold emulator failed here once
    /// with only "Condition still not satisfied" to go on.
    private fun waitFor(step: String, timeoutMillis: Long = 5_000, condition: () -> Boolean) {
        try {
            compose.waitUntil(timeoutMillis, condition)
        } catch (failure: ComposeTimeoutException) {
            throw AssertionError("Timed out waiting for $step", failure)
        }
    }

    private fun evaluate(view: WebView, script: String): String {
        val result = AtomicReference<String>()
        compose.runOnUiThread { view.evaluateJavascript(script) { result.set(it) } }
        waitFor("script result: ${script.take(60)}") { result.get() != null }
        return result.get()
    }

    private fun verifyNativeControls(view: WebView, option: String, value: String) {
        clickDom(view, "reading-select")
        clickNativeText(option)
        // Native dialog selection is posted back to Chromium. Observe the DOM
        // acknowledgement before asserting it or opening another native dialog.
        try {
            waitFor("select value $value") {
                evaluate(view, "document.getElementById('reading-select').value") == "\"$value\""
            }
        } catch (failure: AssertionError) {
            throw AssertionError("Select '$value' was not acknowledged: " +
                evaluate(view, "[location.href,document.getElementById('reading-select')?.value].join('|')") +
                "\n${describeWindows(InstrumentationRegistry.getInstrumentation().uiAutomation)}", failure)
        }
        assertEquals("\"$value\"", evaluate(view, "document.getElementById('reading-select').value"))
        evaluate(view, "window.reviewConfirmed='pending'")
        clickDom(view, "reading-confirm")
        clickNativeText(compose.activity.getString(android.R.string.ok))
        waitFor("confirm dialog result") { evaluate(view, "window.reviewConfirmed") == "true" }
        assertEquals("true", evaluate(view, "window.reviewConfirmed"))
    }

    private fun clickDom(view: WebView, id: String) {
        val position = evaluate(view, "(()=>{const r=document.getElementById('$id').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2].join(',')})()")
            .trim('"').split(',').map(String::toFloat)
        val screen = IntArray(2)
        var scale = 1f
        compose.runOnUiThread {
            assertTrue("Cannot tap $id: WebView detached (token=${view.windowToken})", view.isAttachedToWindow && view.windowToken != null)
            assertTrue("Cannot tap $id: WebView not shown (${view.width}x${view.height})", view.isShown && view.width > 0 && view.height > 0)
            view.getLocationOnScreen(screen)
            scale = view.scale
        }
        val x = screen[0] + position[0] * scale
        val y = screen[1] + position[1] * scale
        if (trace) Log.i("RPS", "dom $id css=$position webview=${screen.toList()} scale=$scale")
        tapScreen(x, y)
    }

    /// `-e readingPlaceTrace 1` logs (tag RPS) where each tap goes and the
    /// windows around it, for the tablet's intermittent unchosen <select>.
    private val trace = InstrumentationRegistry.getArguments().getString("readingPlaceTrace") == "1"

    private fun traceWindows(automation: UiAutomation, label: String) {
        if (!trace) return
        val windows = automation.windows.joinToString("; ") { window ->
            val bounds = Rect().also(window::getBoundsInScreen)
            "id=${window.id} type=${window.type} layer=${window.layer} active=${window.isActive} title=${window.title} $bounds"
        }
        Log.i("RPS", "$label t=${SystemClock.uptimeMillis()} windows=[$windows]")
    }

    private fun tapScreen(x: Float, y: Float) {
        if (trace) Log.i("RPS", "tap $x,$y t=${SystemClock.uptimeMillis()}")
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val down = SystemClock.uptimeMillis()
        for ((action, time) in listOf(MotionEvent.ACTION_DOWN to down, MotionEvent.ACTION_UP to down + 80)) {
            val event = MotionEvent.obtain(down, time, action, x, y, 0)
            event.source = InputDevice.SOURCE_TOUCHSCREEN
            try { instrumentation.sendPointerSync(event) } finally { event.recycle() }
        }
    }

    private fun clickNativeText(text: String) {
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        val oldFlags = automation.serviceInfo.flags
        try {
            automation.serviceInfo = automation.serviceInfo.apply {
                flags = flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
            }
            val deadline = SystemClock.uptimeMillis() + 5_000
            var previousGeometry: String? = null
            var heldSince = 0L
            compose.waitUntil(5_000) {
                // Text is exposed before a tablet dropdown finishes placing its
                // window, and Chromium places it in steps: after a root switch
                // one showed its rows 255 px left of the <select> for a while,
                // read the same twice 16 ms apart, then moved under the select
                // as the tap arrived (rpstrace, 1 in 20). Tap a row only once
                // its window and bounds have held for 500 ms. Keep the original
                // five-second budget for the whole operation.
                val candidate = automation.windows.sortedWith(
                    compareBy<AccessibilityWindowInfo> { it.isActive }.thenByDescending { it.layer },
                ).firstNotNullOfOrNull { window ->
                    val windowBounds = Rect().also(window::getBoundsInScreen)
                    window.root?.findAccessibilityNodeInfosByText(text).orEmpty().firstNotNullOfOrNull node@{ node ->
                        if (node.text?.toString() != text && node.contentDescription?.toString() != text) return@node null
                        val bounds = nativeNodeBounds(node) ?: return@node null
                        // Never tap a cached row outside its current popup.
                        if (!windowBounds.contains(bounds)) return@node null
                        Triple("${window.id}:$windowBounds:$bounds", node, bounds)
                    }
                }
                if (trace) Log.i("RPS", "poll '$text' t=${SystemClock.uptimeMillis()} candidate=${candidate?.first}")
                if (candidate == null) {
                    previousGeometry = null
                    false
                } else if (candidate.first != previousGeometry) {
                    previousGeometry = candidate.first
                    heldSince = SystemClock.uptimeMillis()
                    val remaining = deadline - SystemClock.uptimeMillis()
                    if (remaining > 0) automation.waitForIdle(100, remaining)
                    false
                } else if (SystemClock.uptimeMillis() - heldSince < 500) {
                    false
                } else {
                    traceWindows(automation, "before tap '$text'")
                    clickNativeNode(candidate.second, candidate.third).also { clicked ->
                        if (!clicked) previousGeometry = null
                        if (clicked && trace) {
                            for (delay in listOf(0L, 50L, 150L, 400L)) {
                                SystemClock.sleep(delay)
                                traceWindows(automation, "after tap '$text' +$delay")
                            }
                        }
                    }
                }
            }
        } catch (failure: java.util.concurrent.TimeoutException) {
            throw AssertionError("Native popup did not settle for '$text':\n${describeWindows(automation)}", failure)
        } catch (failure: ComposeTimeoutException) {
            throw AssertionError("Waiting for native text '$text':\n${describeWindows(automation)}", failure)
        } finally {
            automation.serviceInfo = automation.serviceInfo.apply { flags = oldFlags }
        }
    }

    private fun nativeNodeBounds(node: AccessibilityNodeInfo): Rect? {
        if (!node.refresh() || !node.isVisibleToUser || !node.isEnabled) return null
        // The page's own <option> rows are in the WebView's tree too. Tapping
        // one taps the closed <select>; only Chromium's native popup chooses.
        var owner: AccessibilityNodeInfo? = node
        while (owner != null) {
            if (owner.className?.toString() == "android.webkit.WebView") return null
            owner = owner.parent
        }
        return Rect().also(node::getBoundsInScreen).takeUnless { it.isEmpty }
    }

    private fun clickNativeNode(node: AccessibilityNodeInfo, expectedBounds: Rect): Boolean {
        val bounds = nativeNodeBounds(node) ?: return false
        if (bounds != expectedBounds) return false
        var current: AccessibilityNodeInfo? = node
        val ancestors = mutableListOf<AccessibilityNodeInfo>()
        repeat(5) {
            val candidate = current ?: return@repeat
            ancestors += candidate
            current = candidate.parent
        }
        val listItem = ancestors.any { candidate ->
            candidate.collectionItemInfo != null || candidate.collectionInfo != null || candidate.className?.toString() in
                setOf("android.widget.ListView", "androidx.recyclerview.widget.RecyclerView")
        }
        // A phone select uses ListView rows. A generic ACTION_CLICK on a row
        // or its ListView can report success without choosing an item.
        if (listItem) {
            tapScreen(bounds.exactCenterX(), bounds.exactCenterY())
            return true
        }
        for (candidate in ancestors) {
            if (candidate.isVisibleToUser && candidate.isEnabled && candidate.isClickable &&
                candidate.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return true
        }
        return false
    }

    private fun describeWindows(automation: UiAutomation): String = buildString {
        val windows = automation.windows.sortedByDescending { it.layer }
        appendLine("flags=${automation.serviceInfo.flags} windows=${windows.size}")
        for (window in windows) {
            appendLine("window id=${window.id} type=${window.type} title=${window.title} layer=${window.layer} active=${window.isActive}")
            appendLine("texts=${windowTexts(window.root)}")
        }
        // Keep the active root in diagnostics even if window retrieval failed.
        val active = automation.rootInActiveWindow
        appendLine("active-root id=${active?.windowId} texts=${windowTexts(active)}")
    }

    private fun windowTexts(root: AccessibilityNodeInfo?): Set<String> {
        val texts = linkedSetOf<String>()
        val pending = ArrayDeque<AccessibilityNodeInfo>()
        root?.let(pending::addLast)
        while (pending.isNotEmpty()) {
            val node = pending.removeFirst()
            node.text?.toString()?.takeIf(String::isNotBlank)?.let(texts::add)
            node.contentDescription?.toString()?.takeIf(String::isNotBlank)?.let(texts::add)
            for (index in 0 until node.childCount) node.getChild(index)?.let(pending::addLast)
        }
        return texts
    }

}
