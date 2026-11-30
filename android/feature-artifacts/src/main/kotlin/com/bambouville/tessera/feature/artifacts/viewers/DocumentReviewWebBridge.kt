package com.bambouville.tessera.feature.artifacts.viewers

import com.bambouville.tessera.feature.artifacts.R
import android.content.Context
import android.view.ActionMode
import android.view.Menu
import android.view.MenuItem
import android.view.MotionEvent
import android.webkit.WebView
import android.webkit.CookieManager
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.geometry.Rect
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.feature.artifacts.*
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import java.util.Base64
import kotlin.math.*

internal val LocalDocumentReviewPageFetcher = staticCompositionLocalOf<DocumentReviewPageFetcher> { DocumentReviewForwardedFetcher() }
internal val LocalDocumentReviewOutline = staticCompositionLocalOf { false }
internal val LocalDocumentReview = staticCompositionLocalOf<DocumentReviewController?> { null }

/** Native ActionMode adds Comment beside Copy. No JavaScriptInterface is exposed. */
internal class DocumentReviewWebView(context: Context) : WebView(context) {
    var review: DocumentReviewWebBridge? = null
    // A theme switch changes CSS variables on the mounted document, preserving
    // DOM selection, scroll, bridge generation and the native composer.
    var reviewPalette: String = ""
    fun applyReviewPalette() { evaluateJavascript(reviewPalette, null) }
    var reviewRendererDestroyed = false
    /** A selection made in a page's text field is the person's own typing,
     *  not page text: it isn't offered as a page comment (H-05). WebView's
     *  hit test names the element the selecting touch landed on. */
    private fun offersComment(): Boolean = review?.canComment() == true && hitTestResult.type != HitTestResult.EDIT_TEXT_TYPE
    private fun wrapCallback(original: ActionMode.Callback): ActionMode.Callback = object : ActionMode.Callback2() {
        override fun onCreateActionMode(mode: ActionMode, menu: Menu): Boolean = original.onCreateActionMode(mode, menu).also { created ->
            if (created && offersComment() && menu.findItem(COMMENT)==null) menu.add(0, COMMENT, 1, context.getString(R.string.changeset_comment)).setShowAsAction(MenuItem.SHOW_AS_ACTION_IF_ROOM)
        }
        override fun onPrepareActionMode(mode: ActionMode, menu: Menu) = original.onPrepareActionMode(mode, menu).also {
            menu.findItem(COMMENT)?.isVisible = offersComment()
        }
        override fun onActionItemClicked(mode: ActionMode, item: MenuItem): Boolean {
            if (item.itemId != COMMENT) return original.onActionItemClicked(mode, item)
            review?.comment(); return true // keep selection until native composer opens
        }
        override fun onDestroyActionMode(mode: ActionMode) = original.onDestroyActionMode(mode)
        override fun onGetContentRect(mode: ActionMode, view: android.view.View, out: android.graphics.Rect) {
            if (original is ActionMode.Callback2) original.onGetContentRect(mode, view, out) else super.onGetContentRect(mode, view, out)
        }
    }
    override fun startActionMode(callback: ActionMode.Callback): ActionMode? = super.startActionMode(wrapCallback(callback))
    override fun startActionMode(callback: ActionMode.Callback, type: Int): ActionMode? = super.startActionMode(wrapCallback(callback), type)
    override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
        if (event.keyCode == android.view.KeyEvent.KEYCODE_ESCAPE) {
            if (review?.elementMarkArmed() == true) {
                if (event.action == android.view.KeyEvent.ACTION_UP) review?.disarmElementMark()
                return true
            }
            return super.dispatchKeyEvent(event)
        }
        if(review?.markActivation()==true && event.keyCode != android.view.KeyEvent.KEYCODE_BACK) {
            if (event.action == android.view.KeyEvent.ACTION_UP && event.keyCode in setOf(android.view.KeyEvent.KEYCODE_ENTER, android.view.KeyEvent.KEYCODE_DPAD_CENTER, android.view.KeyEvent.KEYCODE_SPACE)) performClick()
            return true
        }
        return super.dispatchKeyEvent(event)
    }
    /** Esc that nothing focused took. Arming clears the page's focus (see
     *  [DocumentReviewWebBridge.sync]) and the mark button takes none, so a
     *  keyboard Esc never reaches [dispatchKeyEvent] (H-09). Taking the press
     *  captures its release, which disarms. */
    private val unhandledEscape = android.view.View.OnUnhandledKeyEventListener { _, event ->
        if (event.keyCode != android.view.KeyEvent.KEYCODE_ESCAPE || review?.elementMarkArmed() != true) return@OnUnhandledKeyEventListener false
        if (event.action == android.view.KeyEvent.ACTION_UP) review?.disarmElementMark()
        true
    }
    override fun onAttachedToWindow() { super.onAttachedToWindow(); addOnUnhandledKeyEventListener(unhandledEscape) }
    override fun onDetachedFromWindow() { removeOnUnhandledKeyEventListener(unhandledEscape); super.onDetachedFromWindow() }
    override fun onCreateInputConnection(outAttrs: android.view.inputmethod.EditorInfo): android.view.inputmethod.InputConnection? =
        if(review?.markActivation()==true) null else super.onCreateInputConnection(outAttrs)
    private var clickPosition: Pair<Float, Float>? = null
    private var shielded = false
    private var downX = 0f; private var downY = 0f; private var moved = false
    private val gestures = android.view.GestureDetector(context, object : android.view.GestureDetector.SimpleOnGestureListener() {
        override fun onDown(e: MotionEvent) = true
        override fun onScroll(e1: MotionEvent?, e2: MotionEvent, distanceX: Float, distanceY: Float): Boolean {
            scrollBy(distanceX.toInt(), distanceY.toInt()); return true
        }
        override fun onFling(e1: MotionEvent?, e2: MotionEvent, velocityX: Float, velocityY: Float): Boolean {
            flingScroll(-velocityX.toInt(), -velocityY.toInt()); return true
        }
    })
    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_DOWN) {
            shielded = review?.shield() == true
            downX = event.x; downY = event.y; moved = false
        }
        if (shielded) {
            gestures.onTouchEvent(event)
            when(event.actionMasked) {
                MotionEvent.ACTION_DOWN -> review?.preview(event.x,event.y)
                MotionEvent.ACTION_MOVE -> {
                    val slop = android.view.ViewConfiguration.get(context).scaledTouchSlop
                    if(abs(event.x-downX)>slop || abs(event.y-downY)>slop) moved=true
                    review?.preview(event.x,event.y)
                }
                MotionEvent.ACTION_UP -> { if(!moved) { clickPosition = event.x to event.y; performClick() }; shielded=false }
                MotionEvent.ACTION_CANCEL -> shielded=false
            }
            return true
        }
        if(event.actionMasked == MotionEvent.ACTION_MOVE && (abs(event.x-downX)>android.view.ViewConfiguration.get(context).scaledTouchSlop || abs(event.y-downY)>android.view.ViewConfiguration.get(context).scaledTouchSlop)) moved=true
        // A long press selects text (then Comment beside Copy); only a short tap marks or opens a pin.
        if (event.actionMasked == MotionEvent.ACTION_UP && moved) review?.settleComposerBounds()
        if(event.actionMasked == MotionEvent.ACTION_UP && !moved &&
            event.eventTime - event.downTime < android.view.ViewConfiguration.getLongPressTimeout()) { clickPosition = event.x to event.y; performClick() }
        return super.onTouchEvent(event)
    }
    override fun getAccessibilityNodeProvider(): android.view.accessibility.AccessibilityNodeProvider? {
        val chrome=super.getAccessibilityNodeProvider() ?: return null
        return object:android.view.accessibility.AccessibilityNodeProvider() {
            override fun createAccessibilityNodeInfo(id:Int):android.view.accessibility.AccessibilityNodeInfo? {
                val info=chrome.createAccessibilityNodeInfo(id)
                // Chromium's virtual host omits real WebView children. Keep its
                // document tree and explicitly expose the native marker targets.
                if(id==android.view.View.NO_ID && info!=null)review?.appendAccessibilityMarkers(info)
                return info
            }
            override fun performAction(id:Int,action:Int,arguments:android.os.Bundle?)=chrome.performAction(id,action,arguments)
            override fun findAccessibilityNodeInfosByText(text:String?,id:Int)=chrome.findAccessibilityNodeInfosByText(text,id)
            override fun findFocus(focus:Int)=chrome.findFocus(focus)
            override fun addExtraDataToAccessibilityNodeInfo(id:Int,info:android.view.accessibility.AccessibilityNodeInfo,key:String,arguments:android.os.Bundle?) {
                chrome.addExtraDataToAccessibilityNodeInfo(id,info,key,arguments)
            }
        }
    }
    override fun onInitializeAccessibilityNodeInfo(info: android.view.accessibility.AccessibilityNodeInfo) {
        super.onInitializeAccessibilityNodeInfo(info)
        if (review?.markActivation() == true) {
            info.isClickable = true
            info.addAction(android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction(
                android.view.accessibility.AccessibilityNodeInfo.ACTION_CLICK, context.getString(R.string.changeset_comment)))
        }
    }
    override fun performAccessibilityAction(action: Int, arguments: android.os.Bundle?): Boolean {
        if (action == android.view.accessibility.AccessibilityNodeInfo.ACTION_CLICK && review?.markActivation() == true) return performClick()
        return super.performAccessibilityAction(action, arguments)
    }
    override fun performClick(): Boolean {
        super.performClick()
        // Accessibility activation has no MotionEvent: choose the outlined Mark target.
        val point = clickPosition
        clickPosition = null
        if (point != null) review?.tap(point.first,point.second) else review?.activateOutlined()
        return true
    }
    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w,h,oldw,oldh)
        if (w != oldw) post { review?.resized() }
        else if (h != oldh) post { review?.settleComposerBounds() }
    }
    override fun onScrollChanged(l: Int, t: Int, oldl: Int, oldt: Int) {
        super.onScrollChanged(l, t, oldl, oldt)
        review?.scrolled(l != oldl)
    }
    private companion object { const val COMMENT = 0x746472 }
}

internal fun documentReviewDebug(context: Context, reason: String) {
    if (context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
        android.util.Log.d("DocumentReview", reason)
}

internal class DocumentReviewWebBridge(
    private val view: DocumentReviewWebView,
    private val controller: DocumentReviewController,
    private val scope: CoroutineScope,
    private val initialURL: String,
    private val rawBytes: () -> ByteArray? = { null },
    private val forwarded: DocumentReviewForwardedCapture? = null,
    /** Native Markdown adapter retains source positions before HTML lowering. */
    private val markdown: DocumentMarkdownProjection? = null,
    private val outlineFirst: Boolean = false,
    private val resourceURL: String = initialURL,
) {
    // A retained controller may already have an exact snapshot from an earlier visit.
    // Binding to this document must require a new load/capture before any save.
    @Volatile private var generation = controller.navigating()
    @Volatile private var active = true
    init {
        if (forwarded != null) controller.bindPageAvailability(this) { own() && forwarded.isAvailable(view.url.orEmpty()) }
    }
    private var markerButtons=emptyList<android.widget.Button>()
    fun appendAccessibilityMarkers(info:android.view.accessibility.AccessibilityNodeInfo) {
        if(canComment())markerButtons.forEach { info.addChild(it) }
    }
    private fun clearMarkers() { markerButtons.forEach { view.removeView(it) };markerButtons=emptyList() }
    fun scrolled(horizontal: Boolean) {
        if (horizontal) markerButtons.forEach { it.translationX = view.scrollX.toFloat() }
        publishComposerBounds()
        settleComposerBounds()
    }

    private data class ComposerBounds(val anchor: ChangesetAnchor, val bounds: Rect, val requestId: String?)
    private var composerBounds: ComposerBounds? = null
    private var boundsRefresh: Job? = null
    private var boundsRevision = 0L

    fun settleComposerBounds() {
        val state = controller.state.value
        val composer = state.composer?.takeIf { state.enabled } ?: return
        if (!own()) return
        boundsRefresh?.cancel()
        val revision = ++boundsRevision
        boundsRefresh = scope.launch {
            // Use native scroll deltas during gestures. Re-measure responsive, fixed and sticky
            // targets from the DOM once the viewport has settled.
            delay(80)
            val requestId = composerBounds?.takeIf { it.anchor == composer.anchor }?.requestId
            val index = pins.indexOfFirst { it.id == composer.id }
            val render = pinRevision
            if (requestId == null && index < 0) return@launch
            evaluate(JSONObject().put("op", "composerBounds").put("id", requestId)
                .put("token", (index + 1).takeIf { index >= 0 })) { result ->
                val bounds = documentPageBounds(result)
                if (bounds != null && boundsRevision == revision && (requestId != null || render == pinRevision) &&
                    controller.state.value.composer?.anchor == composer.anchor) {
                    composerBounds = ComposerBounds(composer.anchor, bounds, requestId)
                    publishComposerBounds()
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun publishComposerBounds() {
        val (anchor, bounds) = composerBounds ?: return
        if (!own() || view.width <= 0 || controller.state.value.composer?.anchor != anchor) return
        val scale = view.scale.coerceAtLeast(.01f)
        val origin = IntArray(2).also(view::getLocationInWindow)
        val x = (origin[0] - view.scrollX).toFloat()
        val y = (origin[1] - view.scrollY).toFloat()
        controller.positionComposer(anchor, generation, Rect(bounds.left * scale + x, bounds.top * scale + y,
            bounds.right * scale + x, bounds.bottom * scale + y))
    }

    private fun captureComposerBounds(report: JSONObject?, anchor: ChangesetAnchor, requestId: String? = null) {
        val bounds = documentPageBounds(report) ?: return
        if (!own()) return
        boundsRevision++
        composerBounds = ComposerBounds(anchor, bounds, requestId)
        publishComposerBounds()
    }

    private fun submitPageComment(report: JSONObject, request: DocumentPageRequest) {
        scope.launch {
            val bytes = withContext(Dispatchers.Default) { documentPageReviewMessage(report).toString().encodeToByteArray() }
            val onComposed: (ChangesetAnchor) -> Unit = { captureComposerBounds(report, it, request.id) }
            if (request.type == "selection" && markdown != null) controller.renderedSelection(bytes, request, own(), onComposed)
            else controller.page(bytes, request, true, own(), onComposed)
        }
    }
    @Suppress("DEPRECATION")
    private fun accessibleMarkers(result: JSONObject?, token: Long, render: Long) {
        if(!own() || token!=generation || render!=pinRevision) { debug("marker accessibility dropped: stale projection");return }
        clearMarkers()
        val scale=view.scale.coerceAtLeast(.01f)
        markerButtons=documentReviewMarkerTargets(documentReviewPageMarkers(result,pins.size), scale.toDouble(), view.resources.displayMetrics.density.toDouble()).map { target ->
            val numbers=target.numbers
            val comment=pins[numbers.first()-1]
            android.widget.Button(view.context).apply {
                // The page paints the capsule; this native hit target owns accessibility and activation.
                setBackgroundColor(android.graphics.Color.TRANSPARENT)
                translationX = view.scrollX.toFloat()
                contentDescription=view.context.getString(R.string.document_marker_comments,
                    android.icu.text.ListFormatter.getInstance().format(numbers.map { it.toString() }))
                setOnClickListener { if(canComment() && token==generation && render==pinRevision) { controller.reveal(comment) } }
                view.addView(this,android.widget.AbsoluteLayout.LayoutParams(target.width,target.height,target.left,target.top))
            }
        }
    }
    private var pinRevision=0L
    private var pins = emptyList<ChangesetComment>()
    private var lastComments: List<ChangesetComment>? = null
    private var lastComposerAnchor:ChangesetAnchor?=null
    private var lastEnabled: Boolean? = null
    private var lastMark: Boolean? = null
    private var lastFocus: ChangesetComment? = null
    private fun debug(reason: String) = documentReviewDebug(view.context, reason)
    private fun own() = active && view.url?.substringBefore('#')==resourceURL.substringBefore('#') && artifactSameOrigin(initialURL, view.url.orEmpty()) && !artifactDocumentIsForeign(initialURL, view.url.orEmpty(), false)
    /** Touch interception: only an armed HTML element mark. Rendered Markdown keeps long-press selection. */
    fun shield() = controller.state.value.let { documentMarkShield(it.enabled,it.ready,it.mark,own(),documentMarksOnRequest(it.device.document.kind,it.source)) }
    /** Keyboard and accessibility activation of the outlined element, whenever marking is on. */
    fun markActivation() = controller.state.value.let { documentMarkShield(it.enabled,it.ready,it.mark,own()) }
    /** Links never navigate while a tap marks elements; the tap comments on the link instead. */
    fun suppressesNavigation() = controller.state.value.let { it.enabled && it.mark }
    fun elementMarkArmed() = controller.state.value.elementMarkArmed
    fun disarmElementMark() { if (controller.disarmElementMark()) sync() }
    @Suppress("DEPRECATION")
    fun preview(x: Float, y: Float) {
        if (!shield()) return
        val scale = view.scale.toDouble().coerceAtLeast(.01)
        evaluate(JSONObject().put("op","outline").put("x",x/scale).put("y",y/scale))
    }
    fun canComment() = own() && controller.state.value.let { it.enabled && it.ready }
    fun started() { boundsRefresh?.cancel(); composerBounds = null; clearMarkers(); forwarded?.invalidate(); generation = controller.navigating(); pinRevision++; pins = emptyList(); lastComments = null; lastComposerAnchor=null; lastMark = null; lastEnabled = null }
    fun resized() { lastComments = null; sync(); settleComposerBounds() }
    fun detach() { boundsRefresh?.cancel(); clearMarkers(); forwarded?.invalidate(); controller.unbindPageAvailability(this); if (own()) evaluate(JSONObject().put("op", "clear")); active = false; if (view.review === this) view.review = null }
    private fun evaluate(request: JSONObject, callback: (JSONObject?) -> Unit = {}) {
        if (!own()) { debug("evaluate dropped: inactive or foreign page"); return }
        val token = generation
        view.evaluateJavascript(artifactScopedScript(initialURL, "if(window===window.top) return window.__tesseraDocumentReview?.(${request});")) { value ->
            if (!own() || token != generation || token != controller.state.value.generation) { debug("evaluate dropped: ownership/generation token=$token bridge=$generation controller=${controller.state.value.generation}"); return@evaluateJavascript }
            if (value.length > 393216) { debug("refreshFailed: observation exceeds byte limit"); controller.refreshFailed(); return@evaluateJavascript }
            scope.launch {
                val decoded = withContext(Dispatchers.Default) { runCatching { JSONObject(value) }.getOrNull()?.takeUnless { it.optBoolean("captureFailure") } }
                if (own() && token == generation && token == controller.state.value.generation) callback(decoded)
                else debug("decoded observation dropped: ownership/generation changed")
            }
        }
    }
    fun finished(fetchBytes: Boolean = true) {
        if (!own()) { debug("finished dropped: inactive or foreign page"); return }
        debug("finished: bridge=$generation controller=${controller.state.value.generation} markdown=${markdown!=null}")
        lastMark = null; lastEnabled = null; lastComments = null
        sync()
        val token = generation
        scope.launch {
            var refetched = false
            val exact = try {
                // Bytes retained from the navigation identify the page on screen.
                val retained = rawBytes()?.copyOf()
                when {
                    forwarded == null -> retained
                    retained != null -> retained.takeIf { forwarded.isAvailable(view.url.orEmpty()) }
                    !fetchBytes -> null
                    else -> {
                        // A forwarded page has no interceptor, so fetch it again.
                        // projectSnapshot keeps these bytes only when they match
                        // the body this navigation displayed.
                        val manager = if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE))
                            WebViewCompat.getProfile(view).cookieManager else CookieManager.getInstance()
                        refetched = true
                        forwarded.capture(DocumentReviewPageFetchRequest(initialURL, view.url.orEmpty(), view.settings.userAgentString) { manager.getCookie(it) })
                    }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                if (forwarded == null) { if (own() && token == generation) { debug("refreshFailed: local bytes unavailable"); controller.refreshFailed() }; return@launch }
                null
            }
            if (own() && token == generation && token == controller.state.value.generation) projectSnapshot(exact,token,refetched)
            else debug("captured bytes dropped: ownership/generation changed")
        }
    }
    /** Observe after the GET: dynamic DOM changes while it was in flight must re-anchor too. */
    private fun projectSnapshot(captured: ByteArray?, token: Long, refetched: Boolean = false) {
        evaluate(JSONObject().put("op", "snapshot")) { json ->
            if (json == null) { debug("refreshFailed: snapshot observation missing or captureFailure"); controller.refreshFailed(); return@evaluate }
            // A second GET can return another revision of a live page. Keep it
            // only if its size matches the body the WebView received for this
            // navigation; otherwise the page keeps drafts without saving.
            val exact = if (refetched && captured != null && !documentReviewRefetchMatches(json.opt("bodySize"), captured.size)) {
                debug("forwarded bytes dropped: refetch differs from the displayed navigation"); null
            } else captured
            val fallback = refetched && exact != null
            scope.launch {
                try {
                    val snapshot = withContext(Dispatchers.Default) {
                        require(json.toString().encodeToByteArray().size <= 393216)
                        val blocks = json.getJSONArray("blocks").let { a ->
                            require(a.length() <= 1024)
                            List(a.length()) { i ->
                                val j = a.getJSONObject(i); val id = j.getString("id")
                                val mapped = markdown?.blocks?.getOrNull(i)
                                val bytes = Base64.getDecoder().decode(j.getJSONObject("text").getString("bytes"))
                                if (mapped != null) require(mapped.text.bytes.contentEquals(bytes)) { "markdown block $i differs: DOM=${bytes.size} native=${mapped.text.bytes.size}" }
                                // Projection bytes cross JNI again with the source; previews are display-only.
                                DocumentRenderedBlock(id, ChangesetBytes(bytes, ""), mapped?.source, mapped?.headingPath.orEmpty())
                            }
                        }
                        val identity = controller.state.value.device.document
                        if(identity.path!=null && markdown==null)require(exact!=null)
                        val contents = markdown?.bytes ?: exact ?: byteArrayOf()
                        val fresh = SharedDocumentReview.identity(identity.path, identity.address, identity.kind, contents)
                        blocks.forEach{it.text.bytes.decodeToString(throwOnInvalidSequence=true)}
                        documentFirstReviewableCharacter(blocks)?.let { selection ->
                            val first = blocks.first { it.id == selection.start.blockID }
                            val quote = first.text.bytes.copyOfRange(selection.start.offset, selection.end.offset).decodeToString(throwOnInvalidSequence = true)
                            if (markdown != null) SharedDocumentReview.selection(fresh,blocks,selection,contents)
                            else SharedDocumentReview.pageAnchor(DocumentPageMessage(type="selection",requestID="snapshot",blocks=blocks,selection=selection,
                                quote=quote),fresh,if (fresh.path != null) contents else null)
                        }
                        val elements = json.getJSONArray("elements").let { a ->
                            require(a.length() <= 1024)
                            val valid = (0 until a.length()).mapNotNull { i ->
                                val report = JSONObject().put("version", 1).put("type", "element").put("requestID", "snapshot").put("element", a.getJSONObject(i))
                                // Only individual element contract failures are recoverable. Snapshot/block limits stay strict.
                                val element = runCatching {
                                    SharedDocumentReview.pageMessage(report.toString().encodeToByteArray(), "snapshot").element!!
                                }.getOrNull() ?: return@mapNotNull null
                                val trusted=markdown?.elements?.firstOrNull { it.locator==element.locator && it.tag==element.tag }
                                if(trusted==null)element else element.copy(source=trusted.source,headingPath=trusted.headingPath,src=trusted.src ?: element.src,alt=trusted.alt ?: element.alt)
                            }
                            val dropped = a.length() - valid.size
                            if (dropped > 0) debug("snapshot dropped $dropped invalid elements")
                            valid
                        }
                        DocumentReviewSnapshot(fresh, contents, blocks, elements, exactBytes = markdown != null || exact != null)
                    }
                    if (own() && token == generation && token == controller.state.value.generation) controller.refresh(snapshot, token,
                        onRejected = {
                            debug("refreshFailed: controller rejected snapshot")
                            // Fetched bytes the review cannot use still leave drafts.
                            if (fallback && own() && token == generation) finished(fetchBytes = false)
                        })
                    else debug("snapshot dropped: ownership/generation changed")
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (error: Exception) {
                    debug("snapshot validation failed: ${error.javaClass.simpleName}: ${error.message}")
                    if (own() && token == generation && token == controller.state.value.generation) {
                        if (fallback) finished(fetchBytes = false)
                        else { debug("refreshFailed: snapshot validation"); controller.refreshFailed() }
                    } else debug("snapshot validation failure dropped: ownership/generation changed")
                }
            }
        }
    }
    fun sync() {
        if (!own()) { debug("sync dropped: inactive or foreign page"); return }
        val state = controller.state.value
        if (composerBounds?.anchor != state.composer?.anchor) composerBounds = null
        publishComposerBounds()
        if (lastEnabled != state.enabled || lastMark != state.mark) {
            lastComments = null
            // A late page/bridge initialization can follow the native composer
            // taking focus. The window token is shared: hiding its IME then
            // dismisses the composer's keyboard too. Reset only page-owned input.
            if(state.enabled && state.mark && view.hasFocus()) {
                view.clearFocus()
                (view.context.getSystemService(Context.INPUT_METHOD_SERVICE) as android.view.inputmethod.InputMethodManager).let { manager ->
                    manager.hideSoftInputFromWindow(view.windowToken,0); manager.restartInput(view)
                }
            }
            evaluate(JSONObject().put("op", if(state.enabled && state.mark) "outline" else "clearOutline").put("first", true))
            lastEnabled = state.enabled; lastMark = state.mark
        }
        if(!state.ready){
            clearMarkers()
            lastComments=null;lastComposerAnchor=null;pins=emptyList();pinRevision++
            evaluate(JSONObject().put("op","pins").put("value",JSONObject().put("version",1).put("type","pins").put("pins",JSONArray())))
            return
        }
        if (lastComments != state.ordered || lastComposerAnchor!=state.composer?.anchor || !state.enabled && pins.isNotEmpty()) {
            clearMarkers()
            lastComments = state.ordered
            lastComposerAnchor=state.composer?.anchor
            val token = generation
            val render=++pinRevision
            scope.launch {
                try {
                    val visible = if (state.enabled) (state.ordered+listOfNotNull(state.composer)).filter { it.placement != "noLongerOnPage" } else emptyList()
                    val projection = withContext(Dispatchers.Default) {
                        if (markdown != null) {
                            val snapshot = requireNotNull(controller.state.value.snapshot)
                            return@withContext JSONObject().put("version",1).put("type","pins").put("pins",JSONArray(visible.mapIndexed { index, c ->
                                val d = requireNotNull(c.anchor.document)
                                JSONObject().put("token",index+1).also { j ->
                                    if(d.kind == "lines") j.put("blockIDs",JSONArray(SharedDocumentReview.renderedBlockIDs(c.anchor,snapshot.blocks)))
                                    else if(d.kind == "element") j.put("locator",d.element?.locator)
                                    else j.put("quote",JSONObject().put("bytes",Base64.getEncoder().encodeToString(d.quote.bytes))).put("position",d.position)
                                }
                            }))
                        }
                        val html = visible
                        val value = SharedDocumentReview.pins(html)
                        JSONObject().put("version", value.version).put("type", value.type).put("pins", JSONArray(value.pins.map { pin ->
                            JSONObject().put("token", pin.token).also { j ->
                                pin.quote?.let { j.put("quote", JSONObject().put("bytes", Base64.getEncoder().encodeToString(it.bytes))) }
                                pin.position?.let { j.put("position", it) }; pin.locator?.let { j.put("locator", it) }
                            }
                        }))
                    }
                    if (active && token == generation && render == pinRevision) {
                        pins = visible
                        val request = JSONObject().put("op", "pins").put("value", projection
                            .put("markerLabel",view.context.getString(R.string.document_marker_comments,"{numbers}"))
                            .put("markerLocale",java.util.Locale.getDefault().toLanguageTag()))
                        val anchor = state.composer?.anchor
                        val index = visible.indexOfFirst { it.id == state.composer?.id }
                        val requestId = composerBounds?.takeIf { it.anchor == anchor }?.requestId
                        if (index >= 0) request.put("composerToken", index + 1).put("id", requestId)
                        evaluate(request) { result ->
                            accessibleMarkers(result, token, render)
                            // Position is published separately from the state that schedules pins.
                            if (index >= 0 && anchor != null && render == pinRevision &&
                                controller.state.value.composer?.anchor == anchor) captureComposerBounds(result, anchor, requestId)
                        }
                    } else debug("pins dropped: bridge generation or pin revision changed")
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { debug("refreshFailed: pin projection"); controller.refreshFailed() }
            }
        }
        if (lastFocus != state.focus) {
            lastFocus = state.focus
            val index = pins.indexOfFirst { it.id == state.focus?.id }
            if (index >= 0) evaluate(JSONObject().put("op", "scroll").put("token", index + 1))
        }
    }
    fun comment() {
        val request = controller.request("selection", canComment()) ?: return
        evaluate(JSONObject().put("op", "selection").put("id", request.id).put("bounds", true)) { result ->
            // No selection left, one inside an embedded frame, or one too long: a hint, never a page failure.
            val refusal = result?.takeIf { it.has("selectionHint") }
            if (refusal != null) { controller.selectionHint(request, documentSelectionHint(refusal.optString("selectionHint"))); return@evaluate }
            // Rendered Markdown falls back to its source instead of failing the page.
            if(result==null) { if (markdown != null) controller.renderedSelectionUnavailable(request) else controller.observationFailed() }
            result?.let { submitPageComment(it, request) }
        }
    }
    fun activateOutlined() {
        if (!markActivation()) return
        val request = controller.request("element", true) ?: return
        evaluate(JSONObject().put("op", "element").put("id",request.id).put("outlined",true).put("bounds", true)) { result ->
            if (result == null) controller.observationFailed()
            result?.let { submitPageComment(it, request) }
        }
    }
    @Suppress("DEPRECATION")
    fun tap(x: Float, y: Float) {
        if (!canComment()) return
        val scale = view.scale.toDouble().coerceAtLeast(.01)
        val request = controller.request("element", controller.state.value.mark)
        if (request == null) {
            // Pin activation is handled below through the scalar evaluation because it is not a page observation.
            val hitGeneration=generation
            view.evaluateJavascript(artifactScopedScript(initialURL, "return window.__tesseraDocumentReview?.(${JSONObject().put("op","hit").put("x", x/scale).put("y", y/scale).put("minimum",48 * view.resources.displayMetrics.density / scale).put("scale",scale)});")) { value ->
                if (own() && hitGeneration==generation && generation==controller.state.value.generation && canComment()) value.toIntOrNull()?.let { pins.getOrNull(it - 1) }?.let { controller.reveal(it) }
                else debug("pin hit dropped: ownership/generation/readiness changed")
            }
            return
        }
        // Post after DOM capture handlers suppressed the activation. Native ACTION_UP is the gesture gate.
        view.post {
            evaluate(JSONObject().put("op", "element").put("id", request.id).put("x", x/scale).put("y", y/scale).put("bounds", true)) { result ->
                if(result==null)controller.observationFailed()
                result?.let { submitPageComment(it, request) }
            }
        }
    }
}

/** Geometry-aware pages wrap the original v1 payload. Earlier reports go through unchanged. */
internal fun documentPageReviewMessage(report: JSONObject): JSONObject = report.optJSONObject("message") ?: report

/** Optional presentation geometry. Missing or malformed bounds never reject a review selection. */
internal fun documentPageBounds(report: JSONObject?): Rect? {
    val bounds = report?.optJSONObject("bounds") ?: return null
    val x = bounds.optDouble("x").toFloat()
    val y = bounds.optDouble("y").toFloat()
    val width = bounds.optDouble("width").toFloat()
    val height = bounds.optDouble("height").toFloat()
    val right = x + width
    val bottom = y + height
    if (!x.isFinite() || !y.isFinite() || !right.isFinite() || !bottom.isFinite() || right <= x || bottom <= y) return null
    return Rect(x, y, right, bottom)
}
