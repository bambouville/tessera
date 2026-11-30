package com.bambouville.tessera.feature.artifacts

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.*
import com.bambouville.tessera.files.*
import com.bambouville.tessera.feature.artifacts.viewers.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import java.io.File

/** Debug source set only. Every kind/state runs without a session, socket, host or agent. */
enum class DocumentHarnessKind { Markdown, Source, Html, Forwarded, Text }
enum class DocumentHarnessScene { Empty, Drafts, Sent, Missing, Mark, Composer, Send, Failure, AgentCenterOff, Offline, Loaded, LoadFailure, Stale, PendingDelivery, RetryRefused, Limit, Comparison }

private fun documentHarnessBundlePath(shell: String): String {
    val bundle = requireNotNull(Regex("review_bundle=\"[^/]+/(document-[A-Za-z0-9_-]+)\"").find(shell)).groupValues[1]
    return "/tmp/tessera-review/$bundle"
}

internal fun documentHarnessSavedReview(review: DocumentReviewDocument, bytes: ByteArray): DocumentReviewSavedReview =
    DocumentReviewSavedReview(review, documentHarnessBundlePath(SharedDocumentReview.write(review, bytes, "fixture").shell))

/** Exact core frames. No fixture shell ever executes. */
internal class DocumentCannedExec(var fail: Boolean = false) : DocumentReviewExec {
    var writes=0; var loads=0; var snapshots=0
    var input:ByteArray?=null
    var offline=false; var loadFailure=false; var stale=false
    var saved:DocumentReviewSavedReview?=null
    var source=byteArrayOf()
    override suspend fun run(shell:String,maximumBytes:Int,stdin:ByteArray?):ChangesetExecResult? {
        if(offline)return null
        require(!shell.contains('\n') && shell.startsWith("/bin/sh -c '"))
        if(stdin==null) {
            if(maximumBytes>70000) {
                snapshots++
                return ChangesetExecResult("TDS1\u0000".encodeToByteArray()+source,byteArrayOf(),0)
            }
            loads++
            if(loadFailure)return ChangesetExecResult("broken".encodeToByteArray(),byteArrayOf(),1)
            val value=saved
            val frame=if(value==null)"TDR1\u0000none\u0000".encodeToByteArray() else
                "TDR1\u0000found\u0000${value.bundlePath}\u0000".encodeToByteArray()+SharedDocumentReview.document(value.review)
            return ChangesetExecResult(frame,byteArrayOf(),0)
        }
        require(maximumBytes==4096 && stdin.last()==10.toByte())
        writes++; input=stdin.copyOf()
        if(stale){stale=false;return ChangesetExecResult(byteArrayOf(),byteArrayOf(),3)}
        if(fail)return ChangesetExecResult(byteArrayOf(),"fixture write failure".encodeToByteArray(),1)
        val records=stdin.decodeToString().trimEnd('\n').split('\n')
        // The snapshot is first and the cumulative history is the last record.
        val review=SharedDocumentReview.decodeDocument(java.util.Base64.getDecoder().decode(records.last()))
        source=java.util.Base64.getDecoder().decode(records.first())
        // Extract the planned filename from the portable script, never from generated preview text.
        val encoded=Regex("printf %s ([A-Za-z0-9+/=]+)").find(shell)!!.groupValues[1]
        val script=java.util.Base64.getDecoder().decode(encoded).decodeToString()
        val name = requireNotNull(Regex("""(?m)^printf '%s\\0' "[^/]+/([A-Za-z0-9_.-]+)"\)$""").find(script)).groupValues[1]
        val path = documentHarnessBundlePath(script)
        saved=DocumentReviewSavedReview(review,path)
        return ChangesetExecResult("$path/$name\u0000".encodeToByteArray(),byteArrayOf(),0)
    }
}
internal data class DocumentHarnessFixture(val device:DocumentReviewDeviceDrafts,val bytes:ByteArray,val name:String,val projection:DocumentMarkdownProjection?,
    val saved:DocumentReviewSavedReview?=null,val savedSource:ByteArray=bytes,val pending:DocumentDeliveryRecord?=null)
internal fun documentHarnessFixture(kind:DocumentHarnessKind,scene:DocumentHarnessScene,longQuote:Boolean=false):DocumentHarnessFixture {
    val paragraph = "Count attempts **per account**, falling back to the address." +
        if (longQuote) " Keep the account key through retries, and check the fallback before rollout.".repeat(12) else ""
    val markdown="# Rate limits for sign-in — plan\n\n## Approach\n\n$paragraph\n\nKeep counts in memory for now.\n\n## Rollout\n\nShip to 100 % of logins behind the flag.\n\n| route | limit |\n| --- | --- |\n| /login | 5/min |\n\n```kotlin\nlimit = 5\n```\n"
    val html="<!doctype html><html><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><style>body{font:16px/1.7 sans-serif;padding:20px;color:#888}svg,table{width:90%;height:100px;border:1px solid #888}button,input,a{min-height:48px;margin:8px}</style><body><h1>Sign-in health</h1><p>Count attempts per account, falling back to the address.</p><svg id=\"login-chart\" aria-label=\"hourly refusals\" viewBox=\"0 0 300 100\"><rect x=\"10\" y=\"50\" width=\"30\" height=\"50\" fill=\"#888\"/><rect x=\"60\" y=\"20\" width=\"30\" height=\"80\" fill=\"#888\"/></svg><p>Last 24 hours · all regions</p><button>Export CSV</button><a href=\"https://example.org\">Details</a><input aria-label=\"account\" value=\"unchanged\"><pre>limit = 5</pre><table><tr><td>/login</td><td>5/min</td></tr></table><canvas width=\"100\" height=\"48\" aria-label=\"canvas chart\"></canvas></body></html>"
    val text="Rollout checklist\n\n[x] middleware merged\n[x] login route uses it\n[ ] flag on for everyone\n[ ] old throttle deleted\n[ ] dashboard shows 429 rate\n\nOwner: lead\n"
    val name=when(kind){DocumentHarnessKind.Markdown,DocumentHarnessKind.Source->"rate-limits.md";DocumentHarnessKind.Html,DocumentHarnessKind.Forwarded->"dashboard.html";else->"rollout.txt"}
    val bytes=when(kind){DocumentHarnessKind.Markdown,DocumentHarnessKind.Source->markdown;DocumentHarnessKind.Html,DocumentHarnessKind.Forwarded->html;else->text}.encodeToByteArray()
    val docKind=when(kind){DocumentHarnessKind.Markdown,DocumentHarnessKind.Source->"markdown";DocumentHarnessKind.Html,DocumentHarnessKind.Forwarded->"html";else->"text"}
    val identity=SharedDocumentReview.identity(path=if(kind==DocumentHarnessKind.Forwarded)null else ChangesetBytes("/fixture/$name"),
        address=if(kind==DocumentHarnessKind.Forwarded)"http://localhost:5173/settings" else null,kind=docKind,contents=bytes)
    val projection=if(docKind=="markdown")documentMarkdownProjection(bytes)else null
    val anchor=when(docKind){
        "text"->SharedDocumentReview.lines(identity,bytes,DocumentSourceRange(5,6))
        "markdown"->{
            val block=projection!!.blocks.first{it.text.text.contains("per account")}
            val start=if(longQuote) 0 else block.text.text.indexOf("per account")
            val end=if(longQuote) block.text.text.length else start+11
            SharedDocumentReview.selection(identity,projection.blocks,DocumentTextSelection(documentSelectionPoint(block,start),documentSelectionPoint(block,end)),bytes)
        }
        else->{val block=DocumentRenderedBlock("p",ChangesetBytes("Count attempts per account, falling back to the address."));SharedDocumentReview.selection(identity,listOf(block),DocumentTextSelection(DocumentSelectionPoint("p",15),DocumentSelectionPoint("p",26)),if(identity.path!=null)bytes else null)}
    }
    val missingAnchor=if(scene==DocumentHarnessScene.Missing){
        if(docKind=="text"){
            val old="removed account key\n".encodeToByteArray()
            SharedDocumentReview.lines(SharedDocumentReview.identity(path=identity.path,kind="text",contents=old),old,DocumentSourceRange(1,1))
        }else anchor.copy(document=anchor.document!!.copy(quote=ChangesetBytes("removed account key")))
    }else anchor
    val draft=ChangesetComment("fixture-comment",missingAnchor,"Count by account before falling back to the address.",
        placement=if(scene==DocumentHarnessScene.Missing)"noLongerOnPage" else "onPage")
    val hasSaved=scene in setOf(DocumentHarnessScene.Sent,DocumentHarnessScene.Loaded,DocumentHarnessScene.Comparison,DocumentHarnessScene.PendingDelivery,DocumentHarnessScene.RetryRefused)
    val savedSource=if(scene==DocumentHarnessScene.Comparison)bytes+"\nEarlier review.\n".encodeToByteArray() else bytes
    val savedIdentity=SharedDocumentReview.identity(identity.path,identity.address,identity.kind,savedSource)
    val savedComment=draft.copy(id=if(scene==DocumentHarnessScene.Sent)draft.id else "fixture-sent", text="Check the fallback before rollout.")
    val hostReview=if(hasSaved)SharedDocumentReview.prepareSave(DocumentReviewDeviceDrafts(host="fixture",document=savedIdentity,comments=listOf(savedComment)),
        savedStatus="none",savedAt="2026-11-15T10:12:00Z",recipient="fixture-agent",
        summary=if(scene in setOf(DocumentHarnessScene.Sent,DocumentHarnessScene.Loaded)) "Earlier host note." else null) else null
    val cumulative=if(scene==DocumentHarnessScene.Loaded)hostReview!!.copy(comments=hostReview.comments+
        draft.copy(id="fixture-saved",text="Keep the account key through retries.",firstSavedAt="2026-11-15T10:11:00Z")) else hostReview
    val plan=cumulative?.let { SharedDocumentReview.write(it,savedSource,"fixture") }
    val saved=cumulative?.let { DocumentReviewSavedReview(it, documentHarnessBundlePath(requireNotNull(plan).shell)) }
    var device=DocumentReviewDeviceDrafts(host="fixture",document=identity,
        comments=if(scene in setOf(DocumentHarnessScene.Empty,DocumentHarnessScene.Composer,DocumentHarnessScene.Mark,DocumentHarnessScene.Sent,DocumentHarnessScene.Comparison))emptyList() else listOf(draft),
        composer=if(scene==DocumentHarnessScene.Composer)draft.copy(id="fixture-composer",text="Decide this before rollout.")else null)
    if(scene==DocumentHarnessScene.Limit) device=device.copy(
        comments=(1..3).map { draft.copy(id="large-$it",text="x".repeat(16384)) },
        composer=draft.copy(id="rejected",text="y".repeat(16384)))
    val pending=if(scene in setOf(DocumentHarnessScene.PendingDelivery,DocumentHarnessScene.RetryRefused))DocumentDeliveryRecord("fixture-delivery","fixture-agent",
        SharedDocumentReview.pointer("${saved!!.bundlePath}/${requireNotNull(plan).filename}"),saved.review.savedAt,setOf(draft.id))else null
    return DocumentHarnessFixture(device,bytes,name,projection,saved,savedSource,pending)
}

@Composable
internal fun DocumentReviewHarness(kind:DocumentHarnessKind,scene:DocumentHarnessScene,modifier:Modifier=Modifier,wide:Boolean?=null,
    onController:(DocumentReviewController)->Unit={}, browserChrome: Boolean = false, startCommenting: Boolean = true,
    onBrowserStore: (ArtifactHarnessStore) -> Unit = {}, longQuote: Boolean = false) {
    val context=LocalContext.current;val scope=rememberCoroutineScope()
    val fixture by produceState<DocumentHarnessFixture?>(null,kind,scene,longQuote){value=withContext(Dispatchers.Default){documentHarnessFixture(kind,scene,longQuote)}}
    val current=fixture
    if(current==null){CircularProgressIndicator();return}
    val exec=remember(current){DocumentCannedExec(scene==DocumentHarnessScene.Failure).apply {
        offline=scene==DocumentHarnessScene.Offline
        loadFailure=scene==DocumentHarnessScene.LoadFailure
        stale=scene==DocumentHarnessScene.Stale
        saved=current.saved; source=current.savedSource
    }}
    val review=remember(current){DocumentReviewController(current.device,scope,exec,send={_,_->if(scene==DocumentHarnessScene.RetryRefused)ChangesetReviewDelivery.NotDelivered else ChangesetReviewDelivery.Delivered},initialDelivery=current.pending)}
    SideEffect { onController(review) }
    val state by review.state.collectAsState()
    val file by produceState<File?>(null,current){value=withContext(Dispatchers.IO){File(context.cacheDir,"document-review-harness/${kind.name}-${scene.name}/${current.name}").apply{parentFile!!.mkdirs();writeBytes(current.bytes)}}}
    LaunchedEffect(review) {
        review.commentMode(startCommenting)
        review.agentCenter(scene!=DocumentHarnessScene.AgentCenterOff,listOf(ChangesetAgentChoice("fixture-agent","lead","fixture","/fixture",true)))
        if(kind==DocumentHarnessKind.Source)review.toggleSource()
    }
    var configured by remember(review){mutableStateOf(false)}
    LaunchedEffect(review) {
        review.state.first { it.ready && (it.savedStatus!="notLoaded" || scene in setOf(DocumentHarnessScene.Offline,DocumentHarnessScene.LoadFailure)) }
        when(scene){
            DocumentHarnessScene.Limit->review.addComment()
            DocumentHarnessScene.RetryRefused->review.sendAgain()
            DocumentHarnessScene.Mark->Unit
            DocumentHarnessScene.Missing->review.sheet(DocumentReviewSheet.Comments)
            DocumentHarnessScene.Send->review.sheet(DocumentReviewSheet.Send)
            DocumentHarnessScene.Failure->{review.submission()?.let{review.deliver(it)};review.sheet(DocumentReviewSheet.Send)}
            DocumentHarnessScene.Stale->{review.submission()?.let{review.deliver(it)}}
            DocumentHarnessScene.Comparison->review.comparison()
            else->Unit
        }
        configured=true
    }
    // Paint the theme background like ArtifactsRootScreen, so dark captures show real contrast.
    BoxWithConstraints(modifier.background(LocalTesseraTokens.current.bg).testTag("document-harness-${kind.name}-${scene.name}")) {
        // sendAgain launches its own mutation. Do not advertise the scene while
        // its recovery action is still disabled (a semantics click is then lost).
        if(state.ready && configured && !state.busy || scene==DocumentHarnessScene.AgentCenterOff) Box(Modifier.testTag("document-harness-ready"))
        CompositionLocalProvider(LocalDocumentReviewOutline provides (scene==DocumentHarnessScene.Mark),
            // Rendering stays in-memory; the real forwarded capture path consumes this fake GET.
            LocalDocumentReviewPageFetcher provides DocumentReviewPageFetcher { current.bytes.copyOf() }) {
        if (browserChrome && file != null) {
            val browser = remember(review, file) {
                val content = if (kind in listOf(DocumentHarnessKind.Html, DocumentHarnessKind.Forwarded)) {
                    val interceptor = ArtifactSftpInterceptor("review-chrome", "/fixture/dashboard.html", ArtifactRemoteReader { _, _, _ -> current.bytes })
                    ArtifactContent.ServedPage(interceptor.pageUrl, interceptor)
                } else ArtifactContent.Document(requireNotNull(file), current.name, 0, emptyMap())
                ArtifactHarnessStore.create(context).also { it.seedDocumentReview(review, content, current.name, startCommenting) }
            }
            SideEffect { onBrowserStore(browser) }
            val browserState by browser.state.collectAsState()
            val tab = browserState.tabs.first { it.id == (browserState.selectedId ?: "plan") }
            ArtifactTabScreen(browser, tab, 0, System.currentTimeMillis(), {}, {}, {}, Modifier.fillMaxSize(), wide = wide ?: (maxWidth >= 700.dp))
        } else {
        DocumentReviewLayout(review,wide?: (maxWidth>=700.dp),Modifier.fillMaxSize()) {
            if(kind==DocumentHarnessKind.Forwarded) {
                val interceptor=remember(current){ArtifactSftpInterceptor("review-fixture","/fixture/dashboard.html",ArtifactRemoteReader{_,path,_->if(path=="/fixture/dashboard.html")current.bytes else throw java.io.FileNotFoundException()})}
                ArtifactWebView(interceptor.pageUrl,"fixture",showControls=false,interceptor=interceptor,
                    reviewForwardAvailable={scene!=DocumentHarnessScene.Offline})
            } else file?.let{ArtifactDocumentView(it,current.name,reloadToken=0,onLink={})}
        }
        }
        }
    }
}
class DocumentReviewHarnessActivity:ComponentActivity(){
    override fun onCreate(savedInstanceState:Bundle?){
        super.onCreate(savedInstanceState)
        // adb cannot set process env; the debug launch extra is the environment gate used by probes.
        if(System.getenv("TESSERA_DOCUMENT_REVIEW_HARNESS")!="1" && !intent.getBooleanExtra("documentReviewHarness",false)){finish();return}
        val dark=intent.getStringExtra("theme")!="light"
        val bar=if(dark)androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT) else androidx.activity.SystemBarStyle.light(android.graphics.Color.TRANSPARENT,android.graphics.Color.TRANSPARENT)
        enableEdgeToEdge(statusBarStyle=bar,navigationBarStyle=bar)
        window.isNavigationBarContrastEnforced=false
        val kind=DocumentHarnessKind.entries.firstOrNull{it.name.equals(intent.getStringExtra("kind"),true)}?:DocumentHarnessKind.Markdown
        val scene=DocumentHarnessScene.entries.firstOrNull{it.name.equals(intent.getStringExtra("scene"),true)}?:DocumentHarnessScene.Drafts
        setContent{TesseraTheme(darkTheme=intent.getStringExtra("theme")!="light"){DocumentReviewHarness(kind,scene,Modifier.fillMaxSize().safeDrawingPadding())}}
    }
}
