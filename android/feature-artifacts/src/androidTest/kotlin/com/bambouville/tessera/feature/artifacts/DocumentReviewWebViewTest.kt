package com.bambouville.tessera.feature.artifacts

import android.view.View
import android.view.MotionEvent
import android.os.SystemClock
import androidx.compose.runtime.key
import org.json.JSONObject
import android.view.ViewGroup
import android.view.accessibility.AccessibilityNodeInfo
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.viewinterop.AndroidView
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.feature.artifacts.viewers.*
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DocumentReviewWebViewTest {
    @get:Rule val compose=createAndroidComposeRule<ArtifactsFixtureActivity>()
    private fun reviewView(view: View): DocumentReviewWebView? = when {
        view is DocumentReviewWebView && !view.reviewRendererDestroyed -> view
        view is ViewGroup -> (0 until view.childCount).firstNotNullOfOrNull { reviewView(view.getChildAt(it)) }
        else -> null
    }
    @Test fun ordinaryIndentedHtmlWithSpriteIsReadyAndSupportsBothCommentKinds() {
        val html = """<html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head><body>
            <svg id="sprite" width="0" height="0" style="position:absolute"><symbol id="check" viewBox="0 0 24 24"><path d="M2 12L10 20L22 2"/></symbol></svg>
            <a id="top" style="display:inline-block;width:0;height:0"></a>
            <img id="empty" width="0" height="0" style="width:0;height:0">
            <h1>ordinary page</h1>
            <p id="paragraph">review this paragraph</p>
            <svg id="icon" width="24" height="24"><use href="#check"/></svg>
            <table id="data"><tr><td>visible cell</td></tr></table>
        </body></html>""".encodeToByteArray()
        val identity = SharedDocumentReview.identity(path=ChangesetBytes("/ordinary.html"),kind="html",contents=html)
        var holder: DocumentReviewController? = null
        lateinit var web: DocumentReviewWebView
        compose.activity.installFixture {
            val scope = rememberCoroutineScope()
            val controller = androidx.compose.runtime.remember {
                DocumentReviewController(DocumentReviewDeviceDrafts(host="fixture",document=identity),scope,DocumentCannedExec())
            }
            androidx.compose.runtime.SideEffect { holder=controller }
            // Commenting and element marks both need comment mode.
            DisposableEffect(controller) { controller.agentCenter(true,emptyList()); controller.commentMode(true); onDispose {} }
            AndroidView(modifier=Modifier.fillMaxSize(),factory={context->DocumentReviewWebView(context).apply {
                web=this; settings.javaScriptEnabled=true
                review=DocumentReviewWebBridge(this,controller,scope,"https://fixture.invalid/",rawBytes={html})
                webViewClient=object:WebViewClient() {
                    override fun onPageStarted(view:WebView,url:String,icon:android.graphics.Bitmap?) { review?.started() }
                    override fun onPageFinished(view:WebView,url:String) {
                        view.evaluateJavascript(context.assets.open("document-review-v1.js").bufferedReader().use { it.readText() }) { review?.finished() }
                    }
                }
                loadDataWithBaseURL("https://fixture.invalid/",html.decodeToString(),"text/html","UTF-8","https://fixture.invalid/")
            }},onRelease={it.review?.detach();it.destroy()})
        }
        compose.waitUntil(15_000) { holder?.state?.value?.let { it.ready || it.error } == true }
        val controller = requireNotNull(holder)
        assertTrue(controller.state.value.ready); assertFalse(controller.state.value.error)
        fun js(script: String): String {
            val result=CompletableFuture<String>()
            compose.runOnUiThread { web.evaluateJavascript(script) { result.complete(it) } }
            return result.get(10,TimeUnit.SECONDS)
        }
        val snapshot=JSONObject(js("window.__tesseraDocumentReview({op:'snapshot'})"))
        val elements=snapshot.getJSONArray("elements")
        assertEquals(setOf("svg#icon","table#data"),(0 until elements.length()).map { elements.getJSONObject(it).getString("locator") }.toSet())
        for(i in 0 until elements.length()) {
            val box=elements.getJSONObject(i).getJSONObject("box")
            assertTrue(box.getDouble("width")>0); assertTrue(box.getDouble("height")>0)
        }
        // Force hit testing to return degenerate elements: these must finish as noTarget.
        assertEquals("true",js("""(() => {
          const hit=document.elementFromPoint;
          try { return ['sprite','top','empty'].every(id=>{
            document.elementFromPoint=()=>document.getElementById(id);
            return window.__tesseraDocumentReview({op:'element',id:'empty-hit',x:0,y:0}).type==='noTarget';
          }); } finally { document.elementFromPoint=hit; }
        })()"""))
        assertEquals("true",js("""(() => {
          const el=document.getElementById('icon'),rect=el.getBoundingClientRect,hit=document.elementFromPoint;
          try {return [[0,24],[24,0],[NaN,24],[24,Infinity]].every(([width,height])=>{
            el.getBoundingClientRect=()=>({x:0,y:0,width,height});document.elementFromPoint=()=>el;
            window.__tesseraDocumentReview({op:'outline',first:true});
            const outline=document.querySelector('div[data-tessera-review-overlay]');
            const table=document.getElementById('data').getBoundingClientRect();
            const skipsIcon=!!outline && Math.abs(outline.getBoundingClientRect().width-table.width)<0.5;
            return skipsIcon && window.__tesseraDocumentReview({op:'element',id:'geometry',x:0,y:0}).type==='noTarget' &&
              !window.__tesseraDocumentReview({op:'snapshot'}).elements.some(e=>e.locator==='svg#icon');
          });}finally{el.getBoundingClientRect=rect;document.elementFromPoint=hit;}
        })()"""))
        js("""(() => { const original=window.__tesseraDocumentReview;window.pinsPasses=0;
          window.__tesseraDocumentReview=request=>{if(request.op==='pins')window.pinsPasses++;return original(request);};
          const r=document.createRange();r.selectNodeContents(document.getElementById('paragraph'));
          getSelection().removeAllRanges();getSelection().addRange(r);return true; })()""")
        compose.runOnUiThread { web.review?.comment() }
        compose.waitUntil(10_000) { controller.composerPosition.value != null }
        assertEquals("review this paragraph",controller.state.value.composer?.anchor?.document?.quote?.text)
        val beforeGutter = checkNotNull(controller.composerPosition.value).bounds
        compose.runOnUiThread { web.review?.sync() }
        compose.waitUntil(10_000) { controller.composerPosition.value?.bounds?.left?.let { it > beforeGutter.left } == true }
        assertEquals("1", js("window.pinsPasses"))
        compose.runOnUiThread { web.review?.sync() }
        assertEquals("1", js("window.pinsPasses"))
        compose.runOnUiThread { controller.editComment("text note"); controller.addComment() }
        compose.waitUntil(10_000) { controller.state.value.comments.size==1 }
        compose.runOnUiThread { assertFalse(controller.state.value.mark);controller.toggleElementMark();assertTrue(controller.state.value.mark);web.review?.sync() }
        val point=JSONObject(js("""(() => {const r=document.getElementById('data').getBoundingClientRect();return {x:r.left+r.width/2,y:r.top+r.height/2};})()"""))
        compose.runOnUiThread {
            @Suppress("DEPRECATION") val scale=web.scale
            web.review?.tap(point.getDouble("x").toFloat()*scale,point.getDouble("y").toFloat()*scale)
        }
        compose.waitUntil(10_000) { controller.state.value.composer!=null }
        assertEquals("table",controller.state.value.composer?.anchor?.document?.element?.tag)
        assertFalse(controller.state.value.mark)
        compose.runOnUiThread { controller.editComment("element note");controller.addComment() }
        compose.waitUntil(10_000) { controller.state.value.comments.size==2 }
        assertFalse(controller.state.value.error)
        // Defense in depth: a stale/hostile script cannot poison a good snapshot with one bad element.
        js("""window.originalReview=window.__tesseraDocumentReview;
          window.__tesseraDocumentReview=request=>{const result=originalReview(request);
            if(request.op==='snapshot')result.elements.push({locator:'svg#sprite',tag:'svg',box:{x:0,y:0,width:0,height:0,unit:'css_px'}});
            return result;};true""")
        compose.runOnUiThread { web.review?.started();web.review?.finished() }
        compose.waitUntil(10_000) { controller.state.value.ready || controller.state.value.error }
        assertTrue(controller.state.value.ready);assertFalse(controller.state.value.error)
        assertEquals(2,controller.state.value.snapshot?.elements?.size)
        // Invalid blocks still fail closed; filtering elements must not sanitize the text projection.
        js("""window.__tesseraDocumentReview=request=>{const result=originalReview(request);
          if(request.op==='snapshot')result.blocks=[{id:'invalid',text:{bytes:'/w=='}}];return result;};true""")
        compose.runOnUiThread { web.review?.started();web.review?.finished() }
        compose.waitUntil(10_000) { controller.state.value.error }
        assertFalse(controller.state.value.ready)
        compose.runOnUiThread { assertFalse(requireNotNull(web.review).canComment()) }
    }
    @Test fun commentModeClearsAndRestoresPinsAndGatesTheNativeSelectionMenu() {
        var holder:DocumentReviewController?=null
        compose.activity.installFixture { TesseraTheme(darkTheme=true) {
            DocumentReviewHarness(DocumentHarnessKind.Html,DocumentHarnessScene.Drafts,onController={holder=it},browserChrome=true)
        } }
        compose.waitUntil(15000){holder?.state?.value?.ready==true && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
        lateinit var web:DocumentReviewWebView
        compose.runOnUiThread { web=requireNotNull(reviewView(compose.activity.window.decorView)) }
        val controller=requireNotNull(holder)
        val drafts: DocumentReviewDeviceDrafts = controller.state.value.device
        val comments: List<ChangesetComment> = controller.state.value.comments
        fun evaluate(script:String):String {
            val result=CompletableFuture<String>()
            compose.runOnUiThread { web.evaluateJavascript(script){result.complete(it)} }
            return result.get(10,TimeUnit.SECONDS)
        }
        val automation=androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
        automation.executeShellCommand("mkdir -p /sdcard/Pictures/tessera-chrome-042").close()
        for(on in listOf(false,true,false,true)) {
            if (controller.state.value.commentMode != on) compose.onNodeWithTag("document-comment-mode").performClick()
            compose.runOnUiThread {
                assertEquals(drafts,controller.state.value.device)
                assertEquals(comments,controller.state.value.comments)
                web.review?.sync()
            }
            compose.waitUntil(10000) {
                val count=evaluate("document.querySelectorAll('[data-tessera-review-marker]').length").toIntOrNull() ?: -1
                if(on)count>0 else count==0
            }
            evaluate("""(()=>{const p=document.querySelector('p').firstChild;const r=document.createRange();r.setStart(p,0);r.setEnd(p,5);getSelection().removeAllRanges();getSelection().addRange(r);})()""")
            var mode:android.view.ActionMode?=null
            compose.runOnUiThread {
                assertEquals(on,requireNotNull(web.review).canComment())
                assertFalse(requireNotNull(web.review).shield()) // HTML stays available for native text selection.
                mode=web.startActionMode(object:android.view.ActionMode.Callback {
                    override fun onCreateActionMode(mode:android.view.ActionMode,menu:android.view.Menu):Boolean { menu.add("Copy");return true }
                    override fun onPrepareActionMode(mode:android.view.ActionMode,menu:android.view.Menu)=true
                    override fun onActionItemClicked(mode:android.view.ActionMode,item:android.view.MenuItem)=false
                    override fun onDestroyActionMode(mode:android.view.ActionMode) {}
                },android.view.ActionMode.TYPE_FLOATING)
                val menu=requireNotNull(mode).menu
                val titles=(0 until menu.size()).map { menu.getItem(it).title.toString() }
                assertTrue(titles.contains("Copy"))
                assertEquals(on,titles.contains(compose.activity.getString(R.string.changeset_comment)))
            }
            compose.waitForIdle()
            val device=if(compose.activity.resources.configuration.smallestScreenWidthDp>=600)"tablet-landscape" else "phone-portrait"
            automation.executeShellCommand("screencap -p /sdcard/Pictures/tessera-chrome-042/$device-05-selection-comment-${if(on)"on"else"off"}.png")
                .let{android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use{stream->stream.readBytes()}}
            compose.runOnUiThread { mode?.finish() }
        }

    }

    @Test fun markdownThemeSwitchKeepsMountedPageSelectionScrollAndComposer() {
        val dark=androidx.compose.runtime.mutableStateOf(true)
        compose.activity.installFixture {
            TesseraTheme(darkTheme=dark.value) {
                DocumentReviewHarness(DocumentHarnessKind.Markdown,DocumentHarnessScene.Composer,Modifier.fillMaxSize(),wide=true)
            }
        }
        compose.waitUntil(15_000) {
            compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty() &&
                compose.onAllNodesWithTag("document-comment-text").fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag("document-comment-text").performTextReplacement("unfinished theme comment")
        lateinit var original:DocumentReviewWebView
        fun js(script:String):String {
            val result=CompletableFuture<String>()
            compose.runOnUiThread { original.evaluateJavascript(script){result.complete(it)} }
            return result.get(10,TimeUnit.SECONDS)
        }
        compose.runOnUiThread { original=requireNotNull(reviewView(compose.activity.window.decorView)) }
        js("""(() => {
            const node=Array.from(document.querySelectorAll('p')).find(e=>e.textContent.length>8).firstChild;
            const range=document.createRange();range.setStart(node,0);range.setEnd(node,5);
            getSelection().removeAllRanges();getSelection().addRange(range);
            document.body.style.minHeight='3000px';scrollTo(0,100);window.themeProbe='retained';
        })()""")
        val before=JSONObject(js("JSON.stringify({color:getComputedStyle(document.body).color,selection:getSelection().toString(),y:scrollY})").let { org.json.JSONTokener(it).nextValue() as String })
        compose.runOnUiThread { dark.value=false }
        compose.waitForIdle()
        compose.runOnUiThread { assertSame(original,reviewView(compose.activity.window.decorView)) }
        assertFalse(before.getString("selection").isEmpty())
        assertTrue(before.getDouble("y")>0)
        compose.waitUntil(5_000) {
            val color=org.json.JSONTokener(js("getComputedStyle(document.body).color")).nextValue() as String
            color!=before.getString("color")
        }
        val after=JSONObject(org.json.JSONTokener(js("JSON.stringify({color:getComputedStyle(document.body).color,selection:getSelection().toString(),y:scrollY,probe:window.themeProbe})")).nextValue() as String)
        assertNotEquals(before.getString("color"),after.getString("color"))
        assertEquals(before.getString("selection"),after.getString("selection"))
        assertEquals(before.getDouble("y"),after.getDouble("y"),1.0)
        assertEquals("retained",after.getString("probe"))
        compose.onNodeWithTag("document-comment-text").assertTextContains("unfinished theme comment")
    }

    @Test fun accessibilityClickCommentsOnOffCenterOutlinedTargetWithoutActivatingPage() {
        val html="""<html><meta name="viewport" content="width=device-width,initial-scale=1"><body style="min-height:1600px"><button id="choice" onclick="this.textContent='activated'">off-center mark target</button><p>the viewport center has no mark target</p></body></html>""".encodeToByteArray()
        val identity=SharedDocumentReview.identity(path=ChangesetBytes("/fixture.html"),kind="html",contents=html)
        var holder:DocumentReviewController?=null
        lateinit var web:DocumentReviewWebView
        var nativeClicks=0
        compose.activity.installFixture {
            val scope=rememberCoroutineScope()
            val controller=androidx.compose.runtime.remember { DocumentReviewController(DocumentReviewDeviceDrafts(host="fixture",document=identity),scope,DocumentCannedExec()) }
            androidx.compose.runtime.SideEffect { holder=controller }
            DisposableEffect(controller) { controller.commentMode(true);controller.agentCenter(true,emptyList()); onDispose {} }
            AndroidView(modifier=Modifier.fillMaxSize(),factory={context->DocumentReviewWebView(context).apply {
                web=this
                @android.annotation.SuppressLint("SetJavaScriptEnabled")
                val reviewSettings=settings.apply{javaScriptEnabled=true}
                reviewSettings.allowFileAccess=false;reviewSettings.allowContentAccess=false
                setOnClickListener { nativeClicks++ }
                review=DocumentReviewWebBridge(this,controller,scope,"https://fixture.invalid/",rawBytes={html})
                webViewClient=object:WebViewClient() {
                    override fun onPageStarted(view:WebView,url:String,icon:android.graphics.Bitmap?){review?.started()}
                    override fun onPageFinished(view:WebView,url:String){
                        val script=context.assets.open("document-review-v1.js").bufferedReader().use{it.readText()}
                        view.evaluateJavascript(script){review?.finished()}
                    }
                    override fun onRenderProcessGone(view:WebView,detail:RenderProcessGoneDetail):Boolean { review?.started();review?.detach();discardArtifactWebRenderer(view,detail);return true }
                }
                loadDataWithBaseURL("https://fixture.invalid/",html.decodeToString(),"text/html","UTF-8","https://fixture.invalid/")
            }},onRelease={it.review?.detach();if(!it.reviewRendererDestroyed)it.destroy()})
        }
        compose.waitUntil(15000){holder?.state?.value?.ready==true}
        val controller=requireNotNull(holder)
        compose.runOnUiThread { controller.toggleElementMark();web.review?.sync() }
        val outlined=CompletableFuture<String>()
        compose.runOnUiThread { web.evaluateJavascript("!!document.querySelector('[data-tessera-review-overlay]')"){outlined.complete(it)} }
        assertEquals("true",outlined.get(10,TimeUnit.SECONDS))
        compose.runOnUiThread { assertTrue(web.performAccessibilityAction(AccessibilityNodeInfo.ACTION_CLICK,null)) }
        compose.waitUntil(10000){controller.state.value.composer!=null}
        assertEquals("button",controller.state.value.composer?.anchor?.document?.element?.tag)
        assertEquals(1,nativeClicks)
        val title=CompletableFuture<String>()
        compose.runOnUiThread { web.evaluateJavascript("document.getElementById('choice').textContent"){title.complete(it)} }
        assertEquals("\"off-center mark target\"",title.get(10,TimeUnit.SECONDS))
    }
    @Test fun blankMarkTapKeepsComposerAndNextElementWorksOnCompactAndWidePages() {
        for(wide in listOf(false,true)) {
            var holder:DocumentReviewController?=null
            compose.activity.installFixture { TesseraTheme(darkTheme=true) { key(wide) {
                DocumentReviewHarness(DocumentHarnessKind.Html,DocumentHarnessScene.Drafts,wide=wide,onController={holder=it})
            } } }
            compose.waitUntil(15_000){holder?.state?.value?.ready==true}
            val controller=requireNotNull(holder)
            lateinit var web:DocumentReviewWebView
            compose.runOnUiThread {
                web=requireNotNull(reviewView(compose.activity.window.decorView))
                controller.commentMode(true);controller.toggleElementMark();web.review?.sync()
            }
            fun evaluate(script:String):String {
                val result=CompletableFuture<String>()
                compose.runOnUiThread{web.evaluateJavascript(script){result.complete(it)}}
                return result.get(10,TimeUnit.SECONDS)
            }
            fun tap(x:Float,y:Float) {
                compose.runOnUiThread {
                    @Suppress("DEPRECATION") val scale=web.scale
                    val now=SystemClock.uptimeMillis()
                    for(action in listOf(MotionEvent.ACTION_DOWN,MotionEvent.ACTION_UP)) {
                        val event=MotionEvent.obtain(now,now+if(action==MotionEvent.ACTION_UP)50 else 0,action,x*scale,y*scale,0)
                        try { assertTrue(web.dispatchTouchEvent(event)) } finally { event.recycle() }
                    }
                }
            }
            // The right page margin stays empty even after composer/keyboard scrolling.
            val blankX=evaluate("innerWidth-2").toFloat()
            assertNull(controller.state.value.composer)
            tap(blankX,8f)
            // Wait beyond the posted native tap and its asynchronous WebView response.
            evaluate("window.testTapSettled=false;requestAnimationFrame(()=>requestAnimationFrame(()=>window.testTapSettled=true))")
            compose.waitUntil(10_000){evaluate("window.testTapSettled")=="true"}
            compose.waitForIdle()
            assertNull(controller.state.value.composer);assertFalse(controller.state.value.error)
            assertTrue(controller.state.value.mark)
            val point=JSONObject(evaluate("""(() => {
              const r=document.querySelector('svg').getBoundingClientRect();return {x:r.left+5,y:r.top+5};
            })()"""))
            tap(point.getDouble("x").toFloat(),point.getDouble("y").toFloat())
            compose.waitUntil(10_000){controller.state.value.composer!=null}
            assertFalse(controller.state.value.mark)
            compose.runOnUiThread { controller.toggleElementMark();web.review?.sync() }
            compose.runOnUiThread { controller.editComment("keep this draft") }
            compose.waitUntil(10_000){controller.state.value.composer?.text=="keep this draft"}
            val original=controller.state.value.composer
            tap(blankX,8f)
            evaluate("window.testTapSettled=false;requestAnimationFrame(()=>requestAnimationFrame(()=>window.testTapSettled=true))")
            compose.waitUntil(10_000){evaluate("window.testTapSettled")=="true"}
            compose.waitForIdle()
            assertEquals(original,controller.state.value.composer);assertFalse(controller.state.value.error)
            assertEquals("svg",controller.state.value.composer?.anchor?.document?.element?.tag)
        }
    }
    @Test fun renderedMarkdownKeepsItsOwnedVisibleURLAndShowsAnAccessibleDraftMarker() {
        androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().uiAutomation
        for(wide in listOf(false,true)) {
            var holder:DocumentReviewController?=null
            compose.activity.installFixture { TesseraTheme(darkTheme=true) { key(wide) {
                DocumentReviewHarness(DocumentHarnessKind.Markdown,DocumentHarnessScene.Loaded,wide=wide,onController={holder=it})
            } } }
            compose.waitUntil(15000){holder?.state?.value?.ready==true && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
            val markerLabel = compose.activity.getString(R.string.document_marker_comments, "1")
            lateinit var web:DocumentReviewWebView
            compose.runOnUiThread {
                web=requireNotNull(reviewView(compose.activity.window.decorView))
                assertEquals("https://document-review.tessera.invalid/",web.url)
                assertTrue(requireNotNull(web.review).canComment())
            }
            compose.waitUntil(10000) {
                var exists=false
                compose.runOnUiThread { exists=(0 until web.childCount).any { web.getChildAt(it).let { child -> child.width>0 && child.contentDescription?.toString()==markerLabel } } }
                exists
            }
            compose.waitUntil(10000) {
                var exposed=false
                compose.runOnUiThread {
                    val root=web.accessibilityNodeProvider?.createAccessibilityNodeInfo(View.NO_ID)
                    exposed=(root?.childCount ?: 0)>=2 // Chrome document plus the draft's native target
                    root?.recycle()
                }
                exposed
            }
            var initialWidth=0
            compose.runOnUiThread {
                initialWidth=(0 until web.childCount).map { web.getChildAt(it) }.single { it.contentDescription?.toString()==markerLabel }.width
                web.zoomBy(1.2f)
            }
            compose.waitUntil(10000) {
                var updated=false
                compose.runOnUiThread { updated=(0 until web.childCount).map { web.getChildAt(it) }.any { it.contentDescription?.toString()==markerLabel && it.width>initialWidth } }
                updated
            }
            compose.runOnUiThread {
                val marker=(0 until web.childCount).map { web.getChildAt(it) }.single { it.contentDescription?.toString()==markerLabel }
                marker.performClick()
            }
            compose.waitUntil(10000){holder?.state?.value?.focus?.id=="fixture-comment"}
            compose.waitForIdle()
            val controller=requireNotNull(holder)
            assertEquals("fixture-comment",controller.state.value.focus?.id)
            assertEquals(if(wide)DocumentReviewSheet.None else DocumentReviewSheet.Comments,controller.state.value.sheet)
            if(wide) {
                compose.onNodeWithTag("document-comment-list").assertDoesNotExist()
                compose.onNodeWithTag("document-review-rail").assertExists()
            } else compose.onNodeWithTag("document-comment-list").assertExists()
            compose.onNodeWithTag("document-comment-fixture-comment").assertIsDisplayed().assertIsSelected()
        }
    }
    @Test fun nearbyCapsuleCentresDispatchToTheirOwnCommentAtOverviewScale() {
        // An explicit wide viewport: without one the tablet's WebView lays the page out at its own
        // width (scale == density) and never shows the overview scaling this test is about.
        val html="""<html><head><meta name="viewport" content="width=1600"></head><body style="margin:0;padding-top:40px;min-height:1600px"><button id="a" style="display:block;height:20px;padding:0">first marker</button><button id="b" style="display:block;height:20px;padding:0">second marker</button></body></html>""".encodeToByteArray()
        val identity=SharedDocumentReview.identity(path=ChangesetBytes("/nearby.html"),kind="html",contents=html)
        val comments=listOf("a","b").map { id->ChangesetComment(id,
            SharedDocumentReview.element(identity,DocumentMarkedElement("button#$id","button",excerpt=if(id=="a")"first marker" else "second marker")),"comment $id") }
        var holder:DocumentReviewController?=null
        lateinit var web:DocumentReviewWebView
        compose.activity.installFixture {
            val scope=rememberCoroutineScope()
            val controller=androidx.compose.runtime.remember { DocumentReviewController(DocumentReviewDeviceDrafts(host="fixture",document=identity,comments=comments),scope,DocumentCannedExec()) }
            androidx.compose.runtime.SideEffect { holder=controller }
            DisposableEffect(controller) { controller.commentMode(true);controller.agentCenter(true,emptyList());controller.layout(true);onDispose {} }
            // Observe readiness/merge so the bridge projects pins after its asynchronous snapshot.
            val state=controller.state.collectAsState().value
            AndroidView(modifier=Modifier.width(400.dp).fillMaxHeight(),factory={context->DocumentReviewWebView(context).apply {
                web=this
                settings.javaScriptEnabled=true;settings.useWideViewPort=true;settings.loadWithOverviewMode=true
                review=DocumentReviewWebBridge(this,controller,scope,"https://fixture.invalid/",rawBytes={html})
                webViewClient=object:WebViewClient() {
                    override fun onPageStarted(view:WebView,url:String,icon:android.graphics.Bitmap?){review?.started()}
                    override fun onScaleChanged(view:WebView,oldScale:Float,newScale:Float){review?.resized()}
                    override fun onPageFinished(view:WebView,url:String){
                        view.evaluateJavascript(context.assets.open("document-review-v1.js").bufferedReader().use{it.readText()}){review?.finished()}
                    }
                }
                loadDataWithBaseURL("https://fixture.invalid/",html.decodeToString(),"text/html","UTF-8","https://fixture.invalid/")
            }},update={state.ready;it.review?.sync()},onRelease={it.review?.detach();it.destroy()})
        }
        compose.waitUntil(15_000) { holder?.state?.value?.ready==true }
        // Overview scaling can land after the first marker layout (seen on the tablet); wait for
        // the zoomed-out scale and for the bridge to re-lay its targets at that scale.
        var seen=""
        try {
            compose.waitUntil(15_000) {
                var settled=false
                compose.runOnUiThread {
                    @Suppress("DEPRECATION") val scale=web.scale
                    val density=web.resources.displayMetrics.density
                    val targets=(0 until web.childCount).map { web.getChildAt(it) }.filter { it.contentDescription!=null && it.height>0 }.sortedBy { it.top }
                    seen="scale=$scale density=$density webWidth=${web.width} targets=${targets.map { "${it.left},${it.top}-${it.right},${it.bottom}" }}"
                    settled=scale<density && targets.size==2 && targets[0].bottom==targets[1].top && targets.all { it.width>=48*density }
                }
                settled
            }
        } catch (timeout: androidx.compose.ui.test.ComposeTimeoutException) {
            throw AssertionError("overview targets never settled: $seen", timeout)
        }
        val boundaryHit=CompletableFuture<String>()
        compose.runOnUiThread {
            @Suppress("DEPRECATION") val scale=web.scale
            val minimum=48*web.resources.displayMetrics.density
            assertTrue("fixture must use overview scaling",scale<web.resources.displayMetrics.density)
            val targets=(0 until web.childCount).map { web.getChildAt(it) }.filter { it.contentDescription!=null }.sortedBy { it.top }
            assertTrue(targets.all { it.width>=minimum })
            assertTrue("the complete target must be on screen", targets.all { it.left >= web.scrollX && it.right <= web.scrollX + web.width })
            assertEquals(targets[0].bottom,targets[1].top)
            // The old centred target missed this visible rightmost strip at overview scale.
            val x=(targets[0].right-1.0-web.scrollX)/scale
            val boundary=targets[0].bottom-web.scrollY
            web.evaluateJavascript("""[${listOf(-0.25,0.25).joinToString(",") { offset->
                "window.__tesseraDocumentReview({op:'hit',x:$x,y:${(boundary+offset)/scale},minimum:${minimum/scale},scale:$scale})"
            }}]"""){boundaryHit.complete(it)}
        }
        val boundary=org.json.JSONArray(boundaryHit.get(10,TimeUnit.SECONDS))
        assertEquals(1,boundary.getInt(0));assertEquals(2,boundary.getInt(1))
        val controller=requireNotNull(holder)
        for((index,id) in listOf("a","b","a").withIndex()) {
            val token=if(id=="a")1 else 2
            val result=CompletableFuture<String>()
            compose.runOnUiThread {
                @Suppress("DEPRECATION") val minimum=48*web.resources.displayMetrics.density/web.scale
                web.evaluateJavascript("""(() => {
              const r=document.querySelector('[data-tessera-review-marker="$token"] span').getBoundingClientRect();
              const x=r.left+r.width/2,y=r.top+r.height/2;
              return {x,y,hit:window.__tesseraDocumentReview({op:'hit',x,y}),
                expandedHit:window.__tesseraDocumentReview({op:'hit',x,y,minimum:$minimum,scale:${web.scale}})};
            })()"""){result.complete(it)} }
            val point=JSONObject(result.get(10,TimeUnit.SECONDS))
            assertEquals(token,point.getInt("hit"));assertEquals(token,point.getInt("expandedHit"))
            compose.runOnUiThread {
                @Suppress("DEPRECATION") val scale=web.scale
                val x=point.getDouble("x").toFloat()*scale;val y=point.getDouble("y").toFloat()*scale
                val now=SystemClock.uptimeMillis()
                for(action in listOf(MotionEvent.ACTION_DOWN,MotionEvent.ACTION_UP)) {
                    val event=MotionEvent.obtain(now,now+if(action==MotionEvent.ACTION_UP)50 else 0,action,x,y,0)
                    try { assertTrue(web.dispatchTouchEvent(event)) } finally { event.recycle() }
                }
            }
            compose.waitUntil(10_000) { controller.state.value.focus?.id==id }
            assertEquals("tap $index",id,controller.state.value.focus?.id)
        }
        compose.runOnUiThread { web.zoomBy(2f) }
        compose.waitUntil(10_000) {
            var onScreen = false
            compose.runOnUiThread {
                web.scrollTo(100, web.scrollY)
                val targets = (0 until web.childCount).map { web.getChildAt(it) }.filter { it.contentDescription != null }
                onScreen = web.scrollX > 0 && targets.isNotEmpty() && targets.all {
                    val left = it.left + it.translationX - web.scrollX
                    left >= 0 && left + it.width <= web.width
                }
            }
            onScreen
        }
    }
    @Test fun rendererCallbackRecreatesMarkdownViewAndPreservesComposer() {
        compose.activity.installFixture { TesseraTheme(darkTheme=true) { DocumentReviewHarness(DocumentHarnessKind.Markdown,DocumentHarnessScene.Composer) } }
        compose.waitUntil(15000){compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()}
        compose.onNodeWithTag("document-comment-text").assertTextContains("Decide this before rollout.")
        lateinit var previous:DocumentReviewWebView
        compose.runOnUiThread {
            previous=requireNotNull(reviewView(compose.activity.window.decorView))
            assertTrue(previous.webViewClient.onRenderProcessGone(previous,object:RenderProcessGoneDetail(){
                override fun didCrash()=true
                override fun rendererPriorityAtExit()=android.webkit.WebView.RENDERER_PRIORITY_IMPORTANT
            }))
        }
        compose.waitUntil(15000){
            var recreated=false
            compose.runOnUiThread { recreated=reviewView(compose.activity.window.decorView)?.let{it!==previous && it.review!=null}==true }
            recreated && compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag("document-comment-text").assertTextContains("Decide this before rollout.")
        compose.runOnUiThread { assertTrue(previous.reviewRendererDestroyed);assertNull(previous.review) }
    }
}
