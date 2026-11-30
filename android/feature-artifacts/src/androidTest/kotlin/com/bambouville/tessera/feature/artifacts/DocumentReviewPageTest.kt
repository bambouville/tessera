package com.bambouville.tessera.feature.artifacts

import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.test.onAllNodesWithTag
import com.bambouville.tessera.design.TesseraTheme
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier

/** Exercises the actual page script, including descendants that must never enter an excerpt. */
@RunWith(AndroidJUnit4::class)
class DocumentReviewPageTest {
    @get:Rule val compose=createAndroidComposeRule<ArtifactsFixtureActivity>()
    @Test fun containerExcerptsExcludePrivateLeavesAndLargeOptionalTextDoesNotBreakSnapshot() {
        val loaded=CompletableFuture<WebView>()
        compose.activity.installFixture { AndroidView(factory={context->WebView(context).apply {
            settings.javaScriptEnabled=true
            webViewClient=object:WebViewClient() {
                override fun onPageFinished(view:WebView,url:String){loaded.complete(view)}
            }
            loadDataWithBaseURL("https://fixture.invalid/","""<html><body><table id="safe"><tr><td>visible<textarea>secret-form</textarea><span hidden>secret-hidden</span><span style="display:none">secret-css</span><script>/*secret-script*/</script><style>/*secret-style*/</style></td></tr></table><pre id="large">${"😀".repeat(1000)}</pre></body></html>""","text/html","UTF-8",null)
        }}) }
        compose.waitUntil(15_000) { loaded.isDone }
        val view=loaded.get(15,TimeUnit.SECONDS)
        val result=CompletableFuture<String>()
        compose.runOnUiThread {
            val script=compose.activity.assets.open("document-review-v1.js").bufferedReader().use{it.readText()}
            view.evaluateJavascript(script) {
                view.evaluateJavascript("window.__tesseraDocumentReview({op:'snapshot'})"){json->result.complete(json)}
            }
        }
        val json=JSONObject(result.get(15,TimeUnit.SECONDS))
        assertFalse(json.optBoolean("captureFailure"))
        val elements=json.getJSONArray("elements")
        val table=(0 until elements.length()).map{elements.getJSONObject(it)}.first{it.getString("tag")=="table"}
        assertEquals("visible",table.getString("excerpt"))
        val large=(0 until elements.length()).map{elements.getJSONObject(it)}.first{it.getString("tag")=="pre"}
        val excerpt=large.getString("excerpt")
        assertTrue(excerpt.encodeToByteArray().size<=2048)
        assertFalse(excerpt.contains('\uFFFD'))
        val whole=json.toString()
        for(secret in listOf("secret-form","secret-hidden","secret-css","secret-script","secret-style"))assertFalse(whole.contains(secret))
        compose.runOnUiThread{view.destroy()}
    }
    @Test fun samePositionPinsMergeAndDistinctLinesKeepTheirSingleMarker() {
        val loaded=CompletableFuture<WebView>()
        compose.activity.installFixture { AndroidView(factory={context->WebView(context).apply {
            settings.javaScriptEnabled=true
            webViewClient=object:WebViewClient() {
                override fun onPageFinished(view:WebView,url:String){loaded.complete(view)}
            }
            loadDataWithBaseURL("https://fixture.invalid/","<html><body><p id='a'>same position</p><p id='b'>separate line <br>wraps here</p></body></html>","text/html","UTF-8","https://fixture.invalid/")
        }}) }
        compose.waitUntil(15_000) { loaded.isDone }
        val view=loaded.get(15,TimeUnit.SECONDS);val result=CompletableFuture<String>()
        compose.runOnUiThread {
            val script=compose.activity.assets.open("document-review-v1.js").bufferedReader().use{it.readText()}
            view.evaluateJavascript(script) {
                view.evaluateJavascript("""(() => {
                  const pins=[{token:1,locator:'p#a'},{token:2,locator:'p#a'},{token:3,locator:'p#a'},
                    {token:4,quote:{bytes:btoa('separate line wraps here')},position:0}];
                  const update=pins=>window.__tesseraDocumentReview({op:'pins',value:{version:1,type:'pins',markerLabel:'comments {numbers}',markerLocale:'en',pins}});
                  const text=document.createRange();text.selectNodeContents(document.getElementById('b'));
                  const originalLeft=text.getBoundingClientRect().left;
                  update([pins[3]]);
                  const singleOnly=document.querySelector('[data-tessera-review-marker="4"]').getBoundingClientRect();
                  const singleOnlyClear=Array.from(text.getClientRects()).every(t=>singleOnly.right<=t.left);
                  const result=update(pins);
                  const marker=document.querySelector('[data-tessera-review-marker="1"]');
                  const single=document.querySelector('[data-tessera-review-marker="4"]');
                  const r=marker.getBoundingClientRect(),s=single.getBoundingClientRect();
                  const geometry={groups:result.groups,title:marker.textContent,label:marker.getAttribute('aria-label'),
                    hit:window.__tesseraDocumentReview({op:'hit',x:r.left+r.width/2,y:r.top+r.height/2}),
                    singleHit:window.__tesseraDocumentReview({op:'hit',x:s.left+s.width/2,y:s.top+s.height/2}),
                    clearOfText:r.right<=document.getElementById('a').getBoundingClientRect().left,
                    singleClearOfText:Array.from(text.getClientRects()).every(t=>s.right<=t.left),singleOnlyClear,
                    sameGutter:r.left===s.left && s.left===singleOnly.left && s.left===0,
                    firstLine:Math.abs(s.top+14-text.getClientRects()[0].top)<1,
                    touchTarget:s.width>=48 && s.height>=48,
                    singleTitle:single.textContent,singleLabel:single.getAttribute('aria-label')};
                  update([pins[3]]);
                  geometry.singleAfterMergeClear=document.querySelector('[data-tessera-review-marker="4"]').getBoundingClientRect().right<=text.getBoundingClientRect().left;
                  update([]);
                  geometry.gutterRemoved=text.getBoundingClientRect().left===originalLeft && !document.querySelector('[data-tessera-review-marker]');
                  return geometry;
                })()"""){json->result.complete(json)}
            }
        }
        val json=JSONObject(result.get(15,TimeUnit.SECONDS))
        val groups=json.getJSONArray("groups");assertEquals(2,groups.length())
        assertEquals(listOf(1,2,3),(0..2).map{groups.getJSONObject(0).getJSONArray("tokens").getInt(it)})
        assertEquals("1 +2",json.getString("title"));assertEquals(1,json.getInt("hit"));assertEquals(4,json.getInt("singleHit"))
        assertEquals("4",json.getString("singleTitle"));assertEquals("comments 4",json.getString("singleLabel"))
        for(key in listOf("singleOnlyClear","singleClearOfText","sameGutter","firstLine","touchTarget","singleAfterMergeClear","gutterRemoved"))assertTrue(key,json.getBoolean(key))
        assertTrue(json.getBoolean("clearOfText"));assertTrue(json.getString("label").contains("1, 2"));assertTrue(json.getString("label").contains("3"))
        compose.runOnUiThread{view.destroy()}
    }

    @Test fun outlineTracksTargetRootResizeAndGutterAndClearsOnBlank() {
        val loaded=CompletableFuture<WebView>()
        // Point hit-testing needs a laid-out viewport; a wrap-content WebView can be 0 px tall.
        compose.activity.installFixture { AndroidView(modifier=Modifier.fillMaxSize(),factory={context->WebView(context).apply {
            settings.javaScriptEnabled=true
            webViewClient=object:WebViewClient() {
                override fun onPageFinished(view:WebView,url:String){loaded.complete(view)}
            }
            loadDataWithBaseURL("https://fixture.invalid/","""<html><meta name="viewport" content="width=device-width,initial-scale=1"><body style="margin:0;padding:24px"><svg id="chart" style="width:100%;height:100px"></svg><p>empty space below</p></body></html>""","text/html","UTF-8",null)
        }}) }
        compose.waitUntil(15_000){loaded.isDone}
        val web=loaded.get(15,TimeUnit.SECONDS)
        fun evaluate(script:String):String {
            val result=CompletableFuture<String>()
            compose.runOnUiThread{web.evaluateJavascript(script){result.complete(it)}}
            return result.get(10,TimeUnit.SECONDS)
        }
        evaluate(compose.activity.assets.open("document-review-v1.js").bufferedReader().use{it.readText()})
        val report=JSONObject(evaluate("""(() => {
          const r=document.getElementById('chart').getBoundingClientRect();
          const result=window.__tesseraDocumentReview({op:'element',id:'chart',x:r.left+5,y:r.top+5});
          window.testOutline=document.querySelector('div[data-tessera-review-overlay]');
          window.testInitialWidth=testOutline.getBoundingClientRect().width;
          return result;
        })()"""))
        assertEquals("element",report.getString("type"))
        fun followsTarget() {
            compose.waitUntil(10_000) {
                evaluate("""(() => {
                  const a=testOutline.getBoundingClientRect(),b=document.getElementById('chart').getBoundingClientRect();
                  return testOutline.isConnected && Math.abs(a.width-b.width)<0.5 && Math.abs(a.left-b.left)<0.5 && Math.abs(a.top-b.top)<0.5;
                })()""")=="true"
            }
        }
        evaluate("document.getElementById('chart').style.width='60%'");followsTarget()
        assertEquals("true",evaluate("testOutline.getBoundingClientRect().width<testInitialWidth"))
        evaluate("document.getElementById('chart').style.width='100%';document.body.style.paddingTop='60px'");followsTarget()
        // Exercise window-resize dispatch independently of the observer delivery.
        evaluate("window.dispatchEvent(new Event('resize'))");followsTarget()
        evaluate("window.__tesseraDocumentReview({op:'pins',value:{version:1,type:'pins',pins:[{token:1,locator:'svg#chart'}]}})");followsTarget()
        evaluate("window.__tesseraDocumentReview({op:'pins',value:{version:1,type:'pins',pins:[]}})");followsTarget()
        val empty=JSONObject(evaluate("window.__tesseraDocumentReview({op:'element',id:'blank',x:10,y:8})"))
        assertEquals("noTarget",empty.getString("type"));assertEquals("blank",empty.getString("requestID"))
        assertEquals("false",evaluate("testOutline.isConnected"))
        evaluate("document.body.style.paddingTop='80px';window.dispatchEvent(new Event('resize'))")
        assertEquals("0",evaluate("document.querySelectorAll('div[data-tessera-review-overlay]').length"))
        val next=JSONObject(evaluate("""(() => {
          const r=document.getElementById('chart').getBoundingClientRect();
          return window.__tesseraDocumentReview({op:'element',id:'next',x:r.left+5,y:r.top+5});
        })()"""))
        assertEquals("element",next.getString("type"));assertEquals("next",next.getString("requestID"))
        compose.runOnUiThread{web.destroy()}
    }

    @Test fun savedPinAndGutterTrackTargetRootAndViewportReflowWithoutRedrawLoop() {
        val loaded=CompletableFuture<WebView>()
        val viewport=mutableStateOf(1f)
        compose.activity.installFixture {
            AndroidView(modifier=Modifier.fillMaxSize(viewport.value),factory={context->WebView(context).apply {
                settings.javaScriptEnabled=true
                webViewClient=object:WebViewClient() {
                    override fun onPageFinished(view:WebView,url:String){loaded.complete(view)}
                }
                loadDataWithBaseURL("https://fixture.invalid/","""<html><meta name="viewport" content="width=device-width,initial-scale=1"><body style="margin:0;padding:24px"><svg id="chart" style="display:block;width:100%;height:100px"></svg></body></html>""","text/html","UTF-8",null)
            }})
        }
        compose.waitUntil(15_000){loaded.isDone}
        val web=loaded.get(15,TimeUnit.SECONDS)
        fun evaluate(script:String):String {
            val result=CompletableFuture<String>()
            compose.runOnUiThread{web.evaluateJavascript(script){result.complete(it)}}
            return result.get(10,TimeUnit.SECONDS)
        }
        evaluate(compose.activity.assets.open("document-review-v1.js").bufferedReader().use{it.readText()})
        evaluate("window.__tesseraDocumentReview({op:'pins',value:{version:1,type:'pins',pins:[{token:1,locator:'svg#chart'}]}})")
        val initial=evaluate("document.querySelector('div[data-tessera-review-overlay]:not([data-tessera-review-marker])').getBoundingClientRect().width").toDouble()
        fun followsTarget() {
            compose.waitUntil(10_000) {
                evaluate("""(() => {
                  const overlays=document.querySelectorAll('div[data-tessera-review-overlay]:not([data-tessera-review-marker])');
                  const marker=document.querySelector('[data-tessera-review-marker="1"]');
                  if(overlays.length!==1||!marker)return false;
                  const a=overlays[0].getBoundingClientRect(),b=document.getElementById('chart').getBoundingClientRect(),m=marker.getBoundingClientRect();
                  return ['left','top','width','height'].every(k=>Math.abs(a[k]-b[k])<=0.5) &&
                    (!window.beforeViewportWidth||b.width<beforeViewportWidth) && Math.abs(m.top+14-b.top)<=0.5 && m.right<=b.left && Math.abs(m.left)<=0.5 && m.width>=48 && m.height>=48;
                })()""")=="true"
            }
        }
        followsTarget()
        evaluate("document.getElementById('chart').style.width='60%'");followsTarget()
        assertTrue(evaluate("document.querySelector('div[data-tessera-review-overlay]:not([data-tessera-review-marker])').getBoundingClientRect().width").toDouble()<initial)
        evaluate("document.getElementById('chart').style.width='100%';document.documentElement.style.width='85%';document.body.style.paddingTop='60px'");followsTarget()
        evaluate("window.beforeViewportWidth=document.getElementById('chart').getBoundingClientRect().width")
        compose.runOnUiThread{viewport.value=0.7f}
        compose.waitForIdle();followsTarget()
        evaluate("window.beforeViewportWidth=0")
        evaluate("document.body.style.paddingTop='80px';window.dispatchEvent(new Event('resize'))");followsTarget()
        // Keep the same nodes for several frames after observer delivery settles.
        evaluate("""window.savedPinsStable=null;requestAnimationFrame(()=>requestAnimationFrame(()=>{
          const node=document.querySelector('[data-tessera-review-marker]');
          let frames=0;const check=()=>{if(++frames<5)requestAnimationFrame(check);else window.savedPinsStable=node===document.querySelector('[data-tessera-review-marker]');};check();
        }));""")
        compose.waitUntil(10_000){evaluate("window.savedPinsStable")!="null"}
        assertEquals("true",evaluate("window.savedPinsStable"))
        evaluate("window.__tesseraDocumentReview({op:'clear'});document.getElementById('chart').style.width='40%';window.dispatchEvent(new Event('resize'))")
        assertEquals("0",evaluate("document.querySelectorAll('div[data-tessera-review-overlay]').length"))
        compose.runOnUiThread{web.destroy()}
    }

    @Test fun renderedPathsOnlyShowDraftMarkersAndKeepThemClearOfQuote() {
        for(kind in listOf(DocumentHarnessKind.Markdown,DocumentHarnessKind.Html,DocumentHarnessKind.Forwarded)) {
            for(scene in listOf(DocumentHarnessScene.Drafts,DocumentHarnessScene.Loaded)) {
                compose.activity.installFixture { TesseraTheme(darkTheme=true) { key(kind,scene) { DocumentReviewHarness(kind,scene) } } }
                compose.waitUntil(15000) { compose.onAllNodesWithTag("document-harness-ready").fetchSemanticsNodes().isNotEmpty() }
                var geometry:JSONObject?=null
                compose.waitUntil(10000) {
                    val result=CompletableFuture<JSONObject?>()
                    compose.runOnUiThread { documentReviewPageMarkerGeometry(compose.activity.window.decorView) { result.complete(it) } }
                    geometry=result.get(5,TimeUnit.SECONDS)
                    geometry?.optString("title") == "1"
                }
                assertDocumentReviewPageMarkerGeometry("$kind-$scene",requireNotNull(geometry))
            }
        }
    }
}

/** Shared by the page regression and capture probe; observes the actual rendered quote, not its container. */
internal fun documentReviewPageMarkerGeometry(root: View, report: (JSONObject?) -> Unit) {
    fun find(view: View): WebView? = when {
        view is WebView -> view
        view is ViewGroup -> (0 until view.childCount).firstNotNullOfOrNull { find(view.getChildAt(it)) }
        else -> null
    }
    val web=find(root) ?: return report(null)
    web.evaluateJavascript("""(() => {
      const markers=document.querySelectorAll('[data-tessera-review-marker]');
      const marker=markers[0];
      if(!marker)return {count:0};
      const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);let node;
      while(node=walker.nextNode()) {
        const at=node.data.indexOf('per account');if(at<0)continue;
        const range=document.createRange();range.setStart(node,at);range.setEnd(node,at+11);
        const r=marker.getBoundingClientRect(),text=Array.from(range.getClientRects());
        return {count:markers.length,title:marker.textContent,label:marker.getAttribute('aria-label'),x:r.left,
          clearOfText:text.length>0 && text.every(t=>r.right<=t.left || r.left>=t.right || r.bottom<=t.top || r.top>=t.bottom),
          touchTarget:r.width>=48 && r.height>=48,firstLine:Math.abs(r.top+14-text[0].top)<1};
      }
      return null;
    })()""") { report(runCatching { JSONObject(it) }.getOrNull()) }
}
internal fun assertDocumentReviewPageMarkerGeometry(context: String, geometry: JSONObject) {
    assertEquals(context,1,geometry.getInt("count"))
    assertEquals(context,"1",geometry.getString("title"))
    assertEquals(context,0.0,geometry.getDouble("x"),0.5)
    for(key in listOf("clearOfText","touchTarget","firstLine"))assertTrue("$context: $key",geometry.getBoolean(key))
    assertTrue("$context: label",geometry.getString("label").contains("1"))
}
