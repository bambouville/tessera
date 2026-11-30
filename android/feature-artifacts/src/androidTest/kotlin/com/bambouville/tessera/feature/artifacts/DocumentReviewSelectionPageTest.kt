package com.bambouville.tessera.feature.artifacts

import android.util.Base64
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.viewinterop.AndroidView
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Exercises the actual page script's selection refusals and form-control naming in a real WebView. */
@RunWith(AndroidJUnit4::class)
class DocumentReviewSelectionPageTest {
    @get:Rule val compose=createAndroidComposeRule<ArtifactsFixtureActivity>()

    /** Loads [html], injects the page script and returns a synchronous evaluator for the loaded page. */
    private fun reviewPage(html:String,mimeType:String="text/html"):(String)->String {
        val loaded=CompletableFuture<WebView>()
        // Point hit-testing needs a laid-out viewport; a wrap-content WebView can be 0 px tall.
        compose.activity.installFixture { AndroidView(modifier=Modifier.fillMaxSize(),factory={context->WebView(context).apply {
            settings.javaScriptEnabled=true
            webViewClient=object:WebViewClient() {
                override fun onPageFinished(view:WebView,url:String){loaded.complete(view)}
            }
            loadDataWithBaseURL("https://fixture.invalid/",html,mimeType,"UTF-8",null)
        }},onRelease={it.destroy()}) }
        compose.waitUntil(15_000){loaded.isDone}
        val web=loaded.get(15,TimeUnit.SECONDS)
        fun evaluate(script:String):String {
            val result=CompletableFuture<String>()
            compose.runOnUiThread{web.evaluateJavascript(script){result.complete(it)}}
            return result.get(10,TimeUnit.SECONDS)
        }
        evaluate(compose.activity.assets.open("document-review-v1.js").bufferedReader().use{it.readText()})
        assertEquals("true",evaluate("typeof window.__tesseraDocumentReview==='function'"))
        return { script -> evaluate(script) }
    }

    /** Hit-tests each control at its centre, as a mark tap does, and reports the element op per id. */
    private fun nameControls(evaluate:(String)->String,vararg ids:String)=JSONObject(evaluate("""(() => {
      const name=id=>{const e=document.getElementById(id);e.scrollIntoView({block:'center'});const r=e.getBoundingClientRect();
        return window.__tesseraDocumentReview({op:'element',id,x:r.left+r.width/2,y:r.top+r.height/2});};
      return Object.fromEntries(${ids.joinToString(",","[","]") { "'$it'" }}.map(id=>[id,name(id)]));
    })()"""))

    private fun JSONObject.markedElement(id:String):JSONObject {
        val report=getJSONObject(id)
        assertEquals("$id: $report","element",report.getString("type"))
        return report.getJSONObject("element")
    }

    @Test fun selectionEndingOnAnImageParagraphIsClippedToTheTextItTouches() {
        val evaluate=reviewPage("""<html><body><p id="text">hello</p><p id="image"><img width="16" height="16" alt=""></p></body></html>""")
        val report=JSONObject(evaluate("""(() => {
          const image=document.getElementById('image'),r=document.createRange();
          r.setStart(document.getElementById('text').firstChild,0);r.setEnd(image,1);
          getSelection().removeAllRanges();getSelection().addRange(r);
          const live=getSelection().getRangeAt(0);
          return {endsOnParagraph:live.endContainer===image && live.endOffset===1,
            result:window.__tesseraDocumentReview({op:'selection',id:'clipped'})};
        })()"""))
        assertTrue("fixture range must end on the image paragraph",report.getBoolean("endsOnParagraph"))
        val result=report.getJSONObject("result")
        assertFalse(result.toString(),result.has("selectionHint"));assertFalse(result.optBoolean("captureFailure"))
        assertEquals("selection",result.getString("type"));assertEquals("clipped",result.getString("requestID"))
        assertEquals("hello",result.getString("quote"))
        val start=result.getJSONObject("selection").getJSONObject("start")
        val end=result.getJSONObject("selection").getJSONObject("end")
        // Both ends land in the text paragraph's block: the end moved back from the image paragraph.
        assertEquals(start.getString("blockID"),end.getString("blockID"))
        assertEquals(0,start.getInt("offset"));assertEquals(5,end.getInt("offset"))
        val blocks=result.getJSONArray("blocks")
        val block=(0 until blocks.length()).map{blocks.getJSONObject(it)}.single{it.getString("id")==start.getString("blockID")}
        assertEquals("hello",String(Base64.decode(block.getJSONObject("text").getString("bytes"),Base64.DEFAULT),Charsets.UTF_8))
    }

    @Test fun optionalBoundsCoverTheSelectedWordsAndKeepTheV1MessageReadable() {
        val evaluate = reviewPage("""<p id="text">before <span id="quote">selected words</span> after</p>""")
        val report = JSONObject(evaluate("""(() => {
          const node=document.getElementById('quote').firstChild, range=document.createRange();
          range.selectNodeContents(node);
          getSelection().removeAllRanges();getSelection().addRange(range);
          const legacy=window.__tesseraDocumentReview({op:'selection',id:'legacy'});
          const report=window.__tesseraDocumentReview({op:'selection',id:'with-bounds',bounds:true});
          const rect=range.getBoundingClientRect();
          return {legacy,report,expected:{x:rect.x+scrollX,y:rect.y+scrollY,width:rect.width,height:rect.height}};
        })()"""))
        assertFalse(report.getJSONObject("legacy").has("bounds"))
        val bounded = report.getJSONObject("report")
        val message = com.bambouville.tessera.feature.artifacts.viewers.documentPageReviewMessage(bounded)
        val parsed = com.bambouville.tessera.core.bridge.SharedDocumentReview.pageMessage(message.toString().encodeToByteArray(), "with-bounds")
        assertEquals("selected words", parsed.quote)
        val bounds = checkNotNull(com.bambouville.tessera.feature.artifacts.viewers.documentPageBounds(bounded))
        val expected = report.getJSONObject("expected")
        assertEquals(expected.getDouble("x"), bounds.left.toDouble(), 0.5)
        assertEquals(expected.getDouble("y"), bounds.top.toDouble(), 0.5)
        assertEquals(expected.getDouble("width"), bounds.width.toDouble(), 0.5)
        assertEquals(expected.getDouble("height"), bounds.height.toDouble(), 0.5)

        val reflowed = JSONObject(evaluate("""(() => {
          document.getElementById('text').style.width='60px';
          return window.__tesseraDocumentReview({op:'composerBounds',id:'with-bounds'});
        })()"""))
        val wrapped = checkNotNull(com.bambouville.tessera.feature.artifacts.viewers.documentPageBounds(reflowed))
        assertTrue("the same range is measured again after reflow", wrapped.height > bounds.height)
    }

    @Test fun firstPinsPassReturnsProjectedBoundsAfterItsGutterReflowsThePage() {
        val evaluate = reviewPage("""<p id="text">selected words</p>""")
        val result = JSONObject(evaluate("""(() => {
          const range=document.createRange();
          range.selectNodeContents(document.getElementById('text'));
          const before=range.getBoundingClientRect().left+scrollX;
          const pins=window.__tesseraDocumentReview({op:'pins',composerToken:1,
            value:{version:1,type:'pins',pins:[{token:1,quote:{bytes:btoa('selected words')},position:0}]}});
          return {before,pins,after:range.getBoundingClientRect().left+scrollX};
        })()"""))
        val bounds = checkNotNull(com.bambouville.tessera.feature.artifacts.viewers.documentPageBounds(result.getJSONObject("pins")))
        assertTrue(result.getDouble("after") > result.getDouble("before"))
        assertEquals(result.getDouble("after"), bounds.left.toDouble(), 0.5)
    }

    @Test fun whitespaceOnlySelectionIsANoneHintNotAnEmptyQuote() {
        val evaluate=reviewPage("""<html><body><p id="w">foo bar</p></body></html>""")
        val report=JSONObject(evaluate("""(() => {
          const t=document.getElementById('w').firstChild,r=document.createRange();r.setStart(t,3);r.setEnd(t,4);
          getSelection().removeAllRanges();getSelection().addRange(r);
          return {selected:getSelection().toString(),result:window.__tesseraDocumentReview({op:'selection',id:'space'})};
        })()"""))
        assertEquals(" ",report.getString("selected"))
        val result=report.getJSONObject("result")
        assertEquals(result.toString(),"none",result.optString("selectionHint"))
        assertFalse(result.has("quote"));assertFalse(result.optBoolean("captureFailure"))
    }

    @Test fun selectionAboveTheQuoteByteLimitIsALongHintMeasuredInUtf8Bytes() {
        // 16384 ASCII bytes is the limit itself; 5462 CJK characters are only 5462 UTF-16 units but 16386 bytes.
        val evaluate=reviewPage("""<html><body style="word-break:break-all"><p id="limit">${"a".repeat(16384)}</p><p id="over">${"a".repeat(16385)}</p><p id="wide">${"名".repeat(5462)}</p></body></html>""")
        val report=JSONObject(evaluate("""(() => {
          const pick=id=>{const r=document.createRange();r.selectNodeContents(document.getElementById(id));
            getSelection().removeAllRanges();getSelection().addRange(r);
            return window.__tesseraDocumentReview({op:'selection',id});};
          const limit=pick('limit');
          return {limitType:limit.type,limitQuoteLength:limit.quote ? limit.quote.length : -1,over:pick('over'),wide:pick('wide')};
        })()"""))
        assertEquals(report.toString(),"selection",report.optString("limitType"))
        assertEquals(16384,report.getInt("limitQuoteLength"))
        for(key in listOf("over","wide")) {
            val result=report.getJSONObject(key)
            assertEquals("$key: $result","long",result.optString("selectionHint"))
            assertFalse(key,result.has("quote"))
        }
    }

    @Test fun collapsedSelectionHintsFrameOnlyWhileAnIframeHasFocus() {
        val evaluate=reviewPage("""<html><body><p id="text">outside the frame</p><iframe id="frame" srcdoc="<p>inside the frame</p>" style="width:200px;height:80px"></iframe></body></html>""")
        val report=JSONObject(evaluate("""(() => {
          const frame=document.getElementById('frame'),text=document.getElementById('text').firstChild;
          const observe=id=>({collapsed:getSelection().isCollapsed,active:document.activeElement ? document.activeElement.localName : null,
            frameActive:document.activeElement===frame,hint:window.__tesseraDocumentReview({op:'selection',id})});
          if(document.activeElement)document.activeElement.blur();
          getSelection().collapse(text,3);
          const unfocused=observe('unfocused');
          frame.focus();
          const focused=observe('focused');
          frame.blur();getSelection().collapse(text,3);
          return {unfocused,focused,blurred:observe('blurred')};
        })()"""))
        for(key in listOf("unfocused","focused","blurred"))assertTrue("$key: collapsed",report.getJSONObject(key).getBoolean("collapsed"))
        val unfocused=report.getJSONObject("unfocused")
        assertEquals("nothing may be focused before the frame is","body",unfocused.optString("active"))
        assertEquals(unfocused.toString(),"none",unfocused.getJSONObject("hint").optString("selectionHint"))
        val focused=report.getJSONObject("focused")
        assertTrue("iframe.focus() must make the frame document.activeElement: $focused",focused.getBoolean("frameActive"))
        assertEquals(focused.toString(),"frame",focused.getJSONObject("hint").optString("selectionHint"))
        val blurred=report.getJSONObject("blurred")
        assertFalse(blurred.toString(),blurred.getBoolean("frameActive"))
        assertEquals(blurred.toString(),"none",blurred.getJSONObject("hint").optString("selectionHint"))
    }

    @Test fun formControlsAreNamedByLabelThenPlaceholderThenTitleAndNeverByTheirValue() {
        val evaluate=reviewPage("""<html><meta name="viewport" content="width=device-width,initial-scale=1"><body>
            <p><label>Name <input id="named" value="secret value"></label></p>
            <p><input id="hinted" placeholder="Search files"></p>
            <p><input id="titled" title="Tooltip name"></p>
            <p><label>Shown label <input id="aria" aria-label="Accessible name" placeholder="ignored placeholder"></label></p>
            <p><input id="bare" value="typed value"></p>
        </body></html>""")
        val report=nameControls(evaluate,"named","hinted","titled","aria","bare")
        val named=report.markedElement("named")
        assertEquals("input",named.getString("tag"));assertEquals("Name",named.getString("excerpt"))
        assertEquals("Search files",report.markedElement("hinted").getString("excerpt"))
        assertEquals("Tooltip name",report.markedElement("titled").getString("excerpt"))
        assertEquals("Accessible name",report.markedElement("aria").getString("excerpt"))
        val bare=report.markedElement("bare")
        assertFalse(bare.toString(),bare.has("excerpt"))
        val whole=report.toString()
        for(value in listOf("secret value","typed value"))assertFalse(value,whole.contains(value))
    }

    @Test fun overLongControlLabelIsShortenedToTheExcerptLimitRatherThanDropped() {
        val label="名".repeat(800) // 2400 UTF-8 bytes
        val evaluate=reviewPage("""<html><meta name="viewport" content="width=device-width,initial-scale=1"><body><p><label>$label<input id="long" value="secret value"></label></p></body></html>""")
        val element=nameControls(evaluate,"long").markedElement("long")
        val excerpt=element.getString("excerpt")
        assertTrue(excerpt.encodeToByteArray().size<=2048)
        assertFalse(excerpt.contains('�'))
        assertTrue(label.startsWith(excerpt))
        // The longest whole-character prefix: 682 * 3 = 2046 bytes.
        assertEquals("名".repeat(682),excerpt)
        assertFalse(element.toString().contains("secret value"))
    }

    @Test fun xhtmlTextareaInsideALabelIsNamedByThatLabelAndALowercaseIframeStillHintsFrame() {
        val evaluate=reviewPage("""<html xmlns="http://www.w3.org/1999/xhtml"><head><meta name="viewport" content="width=device-width,initial-scale=1"/><title>xhtml fixture</title></head><body><p><label>Notes <textarea id="notes">secret draft</textarea></label></p><iframe id="frame" srcdoc="inside the frame" style="width:200px;height:80px"></iframe></body></html>""","application/xhtml+xml")
        val report=JSONObject(evaluate("""(() => {
          const notes=document.getElementById('notes'),frame=document.getElementById('frame');
          const result={contentType:document.contentType,tagName:notes.tagName,frameTagName:frame.tagName};
          notes.scrollIntoView({block:'center'});const r=notes.getBoundingClientRect();
          result.notes=window.__tesseraDocumentReview({op:'element',id:'notes',x:r.left+r.width/2,y:r.top+r.height/2});
          getSelection().removeAllRanges();frame.focus();
          result.frameActive=document.activeElement===frame;
          result.frame=window.__tesseraDocumentReview({op:'selection',id:'framed'});
          return result;
        })()"""))
        // The fixture must really be an XML document, where tag names keep their lowercase spelling.
        assertEquals("application/xhtml+xml",report.getString("contentType"))
        assertEquals("textarea",report.getString("tagName"));assertEquals("iframe",report.getString("frameTagName"))
        val notes=report.markedElement("notes")
        assertEquals("textarea",notes.getString("tag"));assertEquals("Notes",notes.getString("excerpt"))
        assertFalse(report.toString().contains("secret draft"))
        assertTrue("iframe.focus() must make the frame document.activeElement: $report",report.getBoolean("frameActive"))
        assertEquals("frame",report.getJSONObject("frame").optString("selectionHint"))
    }

    private fun pinScriptResult(evaluate:(String)->String,script:String):JSONObject {
        evaluate("""window.pinCheck=null;(async()=>{$script})().then(
          result=>{window.pinCheck=result;},error=>{window.pinCheck={error:String(error)};});void 0""")
        var result="null"
        compose.waitUntil(12_000){result=evaluate("window.pinCheck");result!="null"}
        return JSONObject(result).also{assertFalse(it.toString(),it.has("error"))}
    }

    @Test fun positionalPinStaysWithCapturedButtonDuringLiveDomEdits() {
        val evaluate=reviewPage("<style>button{display:block}</style><button>Preview</button><button>Publish</button>")
        val result=evaluate("""(() => {
          const review=window.__tesseraDocumentReview,publish=document.querySelectorAll('button')[1];
          const locator=review({op:'snapshot'}).elements.find(e=>e.excerpt==='Publish').locator;
          const groups=()=>review({op:'pins',value:{version:1,type:'pins',pins:[{token:1,locator}]}}).groups;
          const follows=()=>groups()[0]?.y===publish.getBoundingClientRect().y+scrollY;
          const initial=follows()&&!locator.includes('/*');
          const inserted=document.createElement('button');inserted.textContent='Draft';document.body.prepend(inserted);
          const afterInsert=follows();
          const rect=document.querySelectorAll('button')[1].getBoundingClientRect();
          const other=review({op:'element',id:'another',x:rect.left+2,y:rect.top+2}).element;
          const afterMark=other.locator!==locator && follows();
          publish.remove();
          const removed=groups().length===0;
          const parent=document.createElement('section'),wide=document.createElement('button');wide.textContent='Wide';
          parent.id='x'.repeat(2048-'section# > button:nth-of-type(1)'.length);
          document.body.append(parent);parent.append(wide);
          const long=review({op:'snapshot'}).elements.find(e=>e.excerpt==='Wide')?.locator;
          return initial && afterInsert && afterMark && removed && long?.length===2048 &&
            review({op:'pins',value:{version:1,type:'pins',pins:[{token:1,locator:long}]}}).groups[0]?.y===wide.getBoundingClientRect().y+scrollY;
        })()""")
        assertEquals("true",result)
    }

    @Test fun unrelatedTextMutationsCoalesceQuoteScansWithoutReplacingStableHighlights() {
        val evaluate=reviewPage("<p id='status'>0</p><p>pinned words</p>")
        val result=pinScriptResult(evaluate,"""
          const review=window.__tesseraDocumentReview;
          review({op:'pins',value:{version:1,type:'pins',pins:[{token:1,quote:{bytes:btoa('pinned words')},position:2}]}});
          const frame=()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)));
          const highlight=()=>document.querySelector('div[data-tessera-review-overlay]:not([data-tessera-review-marker])');
          const status=document.getElementById('status');
          const originalTop=highlight().getBoundingClientRect().top;
          const timers=new Map();let nextTimer=0,scans=0;
          window.setTimeout=callback=>{timers.set(++nextTimer,callback);return nextTimer;};
          window.clearTimeout=id=>timers.delete(id);
          const walk=document.createTreeWalker.bind(document);
          document.createTreeWalker=(...args)=>{scans++;return walk(...args);};
          status.style.marginBottom='70px';
          await frame();
          const settled=highlight(),moved=settled.getBoundingClientRect().top>originalTop,geometryQueued=timers.size;
          for(let i=1;i<=4;i++){status.firstChild.data=String(i);await frame();}
          const before=scans,queued=timers.size,same=highlight()===settled;
          const run=[...timers.values()];timers.clear();run.forEach(callback=>callback());
          await frame();
          const retained=highlight()===settled;
          status.firstChild.data='5';await frame();
          const pending=timers.size;review({op:'clear'});
          return {moved,geometryQueued,before,queued,same,after:scans,retained,pending,cancelled:timers.size===0};
        """)
        assertTrue(result.getBoolean("moved"))
        assertEquals(0,result.getInt("geometryQueued"))
        assertEquals(0,result.getInt("before"))
        assertEquals(1,result.getInt("queued"))
        assertTrue(result.getBoolean("same"))
        assertEquals(1,result.getInt("after"))
        assertTrue(result.getBoolean("retained"))
        assertEquals(1,result.getInt("pending"))
        assertTrue(result.getBoolean("cancelled"))
    }

    @Test fun quotePinsResolveAfterCssRevealsOrSwapsTargets() {
        val evaluate=reviewPage("""
          <style>.gone{display:none}.invisible{visibility:hidden}p{position:absolute;margin:0;left:100px}</style>
          <p id='first' style='top:30px'>shared words</p>
          <p id='second' class='gone' style='top:130px'>shared words</p>
          <p id='later' class='invisible' style='top:230px'>waiting words</p>
        """)
        val result=pinScriptResult(evaluate,"""
          const pin=(token,words,position)=>({token,quote:{bytes:btoa(words)},position});
          window.__tesseraDocumentReview({op:'pins',value:{version:1,type:'pins',pins:[pin(1,'shared words',0),pin(2,'waiting words',13)]}});
          const element=id=>document.getElementById(id);
          const highlights=id=>{
            const range=document.createRange();range.selectNodeContents(element(id).firstChild);
            const rect=range.getClientRects()[0];
            return rect&&[...document.querySelectorAll('div[data-tessera-review-overlay]:not([data-tessera-review-marker])')]
              .some(e=>Math.abs(e.getBoundingClientRect().top-rect.top)<1);
          };
          const waitFor=async(predicate,timeout=4000)=>{
            const deadline=performance.now()+timeout;
            while(!predicate()&&performance.now()<deadline)await new Promise(requestAnimationFrame);
            return predicate();
          };
          const initial=highlights('first')&&!highlights('later');
          element('later').classList.remove('invisible');
          const revealed=await waitFor(()=>highlights('later'));
          element('first').classList.add('gone');element('second').classList.remove('gone');
          return {initial,revealed,swapped:await waitFor(()=>highlights('second')&&highlights('later'))};
        """)
        assertTrue(result.getBoolean("initial"))
        assertTrue(result.getBoolean("revealed"))
        assertTrue(result.getBoolean("swapped"))
    }

    /** A same-size panel shown only by an attribute selector still resolves,
     * and a list the page can no longer project leaves no marker whose number
     * the new list would reuse. */
    @Test fun quotePinsFollowAttributeRevealsAndClearWhenTheListCannotResolve() {
        val evaluate=reviewPage("""
          <style>p{position:absolute;margin:0;left:100px;width:200px;height:20px}
          #tab[aria-expanded=false] + #panel, #more[aria-expanded=false] + #filler{visibility:hidden}</style>
          <p id='first' style='top:30px'>shown words</p>
          <button id='tab' aria-expanded='false'>Tab</button>
          <p id='panel' style='top:130px'>panel words</p>
          <button id='more' aria-expanded='true'>More</button><div id='filler'></div>
        """)
        val result=pinScriptResult(evaluate,"""
          const review=window.__tesseraDocumentReview;
          const pin=(token,words,position)=>({token,quote:{bytes:btoa(words)},position});
          review({op:'pins',value:{version:1,type:'pins',pins:[pin(1,'shown words',0),pin(2,'panel words',16)]}});
          const element=id=>document.getElementById(id);
          const overlays=()=>document.querySelectorAll('div[data-tessera-review-overlay]').length;
          const highlights=id=>{
            const range=document.createRange();range.selectNodeContents(element(id).firstChild);
            const rect=range.getClientRects()[0];
            return !!rect&&[...document.querySelectorAll('div[data-tessera-review-overlay]:not([data-tessera-review-marker])')]
              .some(e=>Math.abs(e.getBoundingClientRect().top-rect.top)<1);
          };
          const waitFor=async(predicate,timeout=4000)=>{
            const deadline=performance.now()+timeout;
            while(!predicate()&&performance.now()<deadline)await new Promise(requestAnimationFrame);
            return predicate();
          };
          const initial=highlights('first')&&!highlights('panel');
          element('tab').setAttribute('aria-expanded','true');
          const revealed=await waitFor(()=>highlights('panel'));
          // Grow the page past the projection limit, then send a shorter list.
          element('filler').textContent='x '.repeat(135000);
          const reply=review({op:'pins',value:{version:1,type:'pins',pins:[pin(1,'panel words',16)]}});
          const cleared=overlays()===0,hit=review({op:'hit',x:20,y:30});
          // A geometry frame must not drop the retry; hiding the filler through
          // an attribute selector brings the page back under the limit.
          dispatchEvent(new Event('resize'));
          for(let i=0;i<3;i++)await new Promise(requestAnimationFrame);
          element('more').setAttribute('aria-expanded','false');
          const recovered=await waitFor(()=>highlights('panel'),10000);
          return {initial,revealed,failed:!!(reply&&reply.captureFailure),cleared,hit,recovered};
        """)
        assertTrue(result.getBoolean("initial"))
        assertTrue(result.getBoolean("revealed"))
        assertTrue(result.getBoolean("failed"))
        assertTrue(result.getBoolean("cleared"))
        assertTrue(result.isNull("hit"))
        assertTrue(result.getBoolean("recovered"))
    }
}
