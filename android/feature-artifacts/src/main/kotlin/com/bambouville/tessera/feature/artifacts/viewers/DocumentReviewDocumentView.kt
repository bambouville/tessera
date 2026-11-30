package com.bambouville.tessera.feature.artifacts.viewers

import com.bambouville.tessera.feature.artifacts.R
import android.graphics.Typeface
import android.annotation.SuppressLint
import android.webkit.RenderProcessGoneDetail
import android.text.SpannableString
import android.text.Spanned
import android.text.style.BackgroundColorSpan
import android.view.ActionMode
import android.view.Menu
import android.view.MenuItem
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.TextView
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.*
import com.bambouville.tessera.feature.artifacts.*
import kotlinx.coroutines.*
import java.io.File

@Composable
internal fun DocumentReviewDocumentView(file: File, displayName: String, reloadToken: Long, stagedImages: Map<String,File>,
    controller: DocumentReviewController, modifier: Modifier, onLink: ((String)->Unit)?) {
    val state by controller.state.collectAsState()
    val tokens=LocalTesseraTokens.current
    val scope=rememberCoroutineScope()
    val context=LocalContext.current
    val outlineFirst=LocalDocumentReviewOutline.current
    var renderedView by remember {mutableStateOf<DocumentReviewWebView?>(null)}
    var bridge by remember {mutableStateOf<DocumentReviewWebBridge?>(null)}
    var rendererGeneration by remember { mutableLongStateOf(0L) }
    val loaded by produceState<Pair<ByteArray,DocumentMarkdownProjection?>?>(null,file,reloadToken,stagedImages) {
        val generation=controller.navigating()
        try {
            val snapshot=withContext(Dispatchers.IO) {
                require(file.isFile && file.length()<=SharedDocumentReview.MAX_SOURCE_BYTES)
                val bytes=file.readBytes()
                val projection=if(state.device.document.kind=="markdown") runCatching{documentMarkdownProjection(bytes,stagedImages)}.getOrNull() else null
                bytes to projection
            }
            value=snapshot
            if(state.device.document.kind=="text" || state.source || state.device.document.kind=="markdown" && snapshot.second==null) {
                val identity=withContext(Dispatchers.Default){SharedDocumentReview.identity(state.device.document.path,state.device.document.address,state.device.document.kind,snapshot.first)}
                if(snapshot.second==null && state.displayed.any{it.anchor.document?.kind!="lines"}) { documentReviewDebug(context,"refreshFailed: rendered projection unavailable for comments");controller.refreshFailed() }
                else controller.refresh(DocumentReviewSnapshot(identity,snapshot.first,snapshot.second?.blocks.orEmpty(),
                    elements=snapshot.second?.elements ?: controller.state.value.snapshot?.takeIf{it.identity.revision==identity.revision}?.elements.orEmpty()),generation)
            }
        } catch(cancelled:CancellationException){throw cancelled}
        catch(_:Exception){documentReviewDebug(context,"refreshFailed: document file read/projection");controller.refreshFailed()}
    }
    val pair=loaded
    if(pair==null){Text(stringResource(R.string.artifacts_loading),modifier.padding(16.dp));return}
    val (bytes,projection)=pair
    if(state.device.document.kind=="html") {
        val path=requireNotNull(state.device.document.path).text
        // A path the page server can't address reads as source text.
        if(!ArtifactSftpPaths.serves(path)) { DocumentReviewText(controller,bytes,modifier); return }
        val interceptor=remember(controller,bytes){ArtifactSftpInterceptor("review-${controller.hashCode()}",path,
            ArtifactRemoteReader{_,absolute,max->if(absolute==path && bytes.size<=max)bytes else throw java.io.FileNotFoundException()})}
        val opener=LocalArtifactOpener.current
        ArtifactWebView(interceptor.pageUrl,state.device.host,modifier,interceptor=interceptor,showControls=false,
            onOpenExternalTab={address->opener?.open(ArtifactOpenRequest.Web(state.device.host,address,ArtifactOpenOrigin.DocumentLink))})
        return
    }
    if(state.device.document.kind=="markdown" && projection==null && !state.source) {
        LaunchedEffect(bytes){documentReviewDebug(context,"refreshFailed: markdown projection unavailable");controller.refreshFailed()}
        Column(modifier.fillMaxSize()) {
            Text(stringResource(R.string.document_source_required),Modifier.padding(12.dp),color=tokens.fgMuted,style=TesseraType.rowMicro)
            CompositionLocalProvider(LocalDocumentReview provides null){
                ArtifactDocumentView(file,displayName,Modifier.weight(1f),stagedImages,reloadToken,onLink)
            }
        }
        return
    }
    val source=state.source || state.device.document.kind=="text" || state.device.document.kind=="markdown" && projection==null
    LaunchedEffect(source,bytes) {
        if(source) {
            val generation=controller.navigating()
            val identity=withContext(Dispatchers.Default){SharedDocumentReview.identity(state.device.document.path,state.device.document.address,state.device.document.kind,bytes)}
            // Retain the rendered projection when switching Markdown to source so rendered comments re-anchor correctly.
            val previous=controller.state.value.snapshot
            if(projection==null && state.displayed.any{it.anchor.document?.kind!="lines"}) { documentReviewDebug(context,"refreshFailed: source mode has no rendered anchors");controller.refreshFailed() }
            else controller.refresh(DocumentReviewSnapshot(identity,bytes,projection?.blocks.orEmpty(),
                elements=projection?.elements ?: previous?.takeIf{it.identity.revision==identity.revision}?.elements.orEmpty()),generation)
        }
    }
    if(source) {
        Column(modifier.fillMaxSize()) {
            if(state.device.document.kind=="markdown" && projection==null)Text(stringResource(R.string.document_source_required),Modifier.padding(12.dp),color=tokens.fgMuted,style=TesseraType.rowMicro)
            else if(state.sourceFallback && state.enabled)Text(stringResource(R.string.document_source_fallback),Modifier.padding(horizontal=16.dp,vertical=8.dp).testTag("document-source-fallback"),
                color=tokens.fgMuted,style=TesseraType.bodySmall)
            DocumentReviewText(controller,bytes,Modifier.weight(1f))
        }
    } else {
        val base="https://document-review.tessera.invalid/"
        val script=remember(context){context.assets.open("document-review-v1.js").bufferedReader().use{it.readText()}}
        val fg=tokens.fg.toArgb(); val bg=tokens.bg.toArgb()
        val input=tokens.inputBg.toArgb(); val border=tokens.border.toArgb(); val accent=tokens.accent.toArgb()
        val fontScale=androidx.compose.ui.platform.LocalDensity.current.fontScale
        fun css(color:Int)="#${"%06x".format(color and 0xffffff)}"
        // Seed the first paint; subsequent theme changes update inline variables
        // on this same document instead of replacing its WebView.
        val html=remember(bytes,projection,fontScale) {
            if(projection==null) bytes.decodeToString() else """<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'"><style>
:root{--review-fg:${css(fg)};--review-bg:${css(bg)};--review-input:${css(input)};--review-border:${css(border)};--review-accent:${css(accent)}}
body{margin:0;padding:16px 16px 24px;background:var(--review-bg);color:var(--review-fg);font:${15*fontScale}px/${21*fontScale}px sans-serif;overflow-wrap:anywhere}
body>*{margin:0 0 8px}p{white-space:pre-wrap;margin:0}h1,h2,h3,h4,h5,h6{font-family:sans-serif;font-weight:600;margin:0}h1{font-size:${25*fontScale}px;line-height:${31*fontScale}px}h2,h3,h4,h5,h6{font-size:${19*fontScale}px;line-height:${25*fontScale}px}
blockquote{margin:0;border-left:2px solid var(--review-border);padding-left:10px}blockquote>*+*{margin-top:6px}ul,ol{margin:0;padding-left:22px}li+li,li>*+*{margin-top:5px}li ul,li ol{padding-left:24px}img{display:block;max-width:100%;min-height:24px;margin:8px 0}
pre,code{font:${12*fontScale}px/${18*fontScale}px monospace}pre{white-space:pre;overflow:auto;padding:10px;background:var(--review-input);border:1px solid var(--review-border);border-radius:8px;margin:0}.table-scroll{overflow-x:auto;border:1px solid var(--review-border);border-radius:8px}table{border-collapse:collapse;table-layout:fixed}td,th{box-sizing:border-box;min-width:144px;width:144px;padding:7px 8px;font:${13*fontScale}px/${18*fontScale}px sans-serif;text-align:left;vertical-align:top}th{background:var(--review-input);font-weight:600}a{color:var(--review-accent)}hr{border:0;border-top:1px solid var(--review-border);margin:4px 0}
.code-language{font:${11*fontScale}px/${16*fontScale}px monospace;opacity:.6;margin-bottom:5px}body > :not(:last-child){margin-bottom:8px}</style></head><body>${projection.html}</body></html>"""
        }
        val palette="""document.documentElement.style.cssText += '--review-fg:${css(fg)};--review-bg:${css(bg)};--review-input:${css(input)};--review-border:${css(border)};--review-accent:${css(accent)}';"""
        key(html, projection, rendererGeneration) { AndroidView(modifier=modifier.fillMaxSize().testTag("document-rendered"),factory={ctx->
            DocumentReviewWebView(ctx).apply {
                applyArtifactCanvas(ArtifactWebCanvas.RenderedViewer)
                // The bundled, native-requested review projection needs JavaScript, as ArtifactWebView does.
                @SuppressLint("SetJavaScriptEnabled")
                val reviewSettings = settings.apply { javaScriptEnabled = true }
                reviewSettings.allowFileAccess=false;reviewSettings.allowContentAccess=false
                settings.domStorageEnabled=false
                webViewClient=object:WebViewClient(){
                    override fun onPageStarted(view:WebView,url:String,icon:android.graphics.Bitmap?){review?.started()}
                    override fun onScaleChanged(view:WebView,oldScale:Float,newScale:Float){review?.resized()}
                    override fun onPageFinished(view:WebView,url:String){
                        (view as? DocumentReviewWebView)?.applyReviewPalette()
                        view.evaluateJavascript(script+"\ntypeof window.__tesseraDocumentReview;") { status ->
                            documentReviewDebug(ctx,"page script installed: $status");review?.finished()
                        }
                    }
                    override fun onRenderProcessGone(view:WebView,detail:RenderProcessGoneDetail):Boolean {
                        review?.started();review?.detach()
                        if (renderedView === view) { renderedView=null;bridge=null;rendererGeneration++ }
                        discardArtifactWebRenderer(view,detail)
                        return true
                    }
                    override fun shouldOverrideUrlLoading(view:WebView,request:android.webkit.WebResourceRequest):Boolean {
                        // While marking, the tap comments on the link instead of following it (as iOS).
                        if(request.isForMainFrame && request.hasGesture() && (view as? DocumentReviewWebView)?.review?.suppressesNavigation()!=true)
                            projection?.linkDestination(request.url.toString(), base)?.let { onLink?.invoke(it) }
                        return true
                    }
                }
                reviewPalette=palette
                renderedView=this
                val binding=DocumentReviewWebBridge(this,controller,scope,base,rawBytes={bytes},markdown=projection,outlineFirst=outlineFirst)
                bridge=binding;review=binding
                // WebView.getUrl() is the visible/history URL. A null history URL becomes
                // about:blank, which the bridge correctly rejects as a foreign document.
                loadDataWithBaseURL(base,html,"text/html","UTF-8",base)
            }
        },update={view->
            if(view.reviewPalette!=palette) {
                view.reviewPalette=palette
                view.applyReviewPalette()
            }
            view.review?.sync()
        },onReset=null,onRelease={view->
            view.review?.detach()
            if (renderedView===view) renderedView=null
            if (!view.reviewRendererDestroyed) { view.stopLoading();view.destroy();view.reviewRendererDestroyed=true }
        }) }
        val attachedBridge = bridge
        DisposableEffect(attachedBridge){onDispose{attachedBridge?.detach()}}
        // Read all review state so edits trigger native pin/mark projection updates.
        SideEffect {state.ordered;state.mark;state.focus;renderedView?.review?.sync()}
    }
}

@Composable
private fun DocumentReviewText(controller:DocumentReviewController,bytes:ByteArray,modifier:Modifier) {
    val source = remember(bytes) { decodeArtifactText(bytes) }
    key(source) { DocumentReviewSourceText(controller, source, modifier) }
}

@Composable
private fun DocumentReviewSourceText(controller: DocumentReviewController, source: String, modifier: Modifier) {
    val state by controller.state.collectAsState();val tokens=LocalTesseraTokens.current
    val color=tokens.fg.toArgb();val highlight=tokens.accentSoft.toArgb()
    var firstLine by remember{mutableStateOf<Long?>(null)}
    var textView by remember{mutableStateOf<DocumentReviewTextView?>(null)}
    val logicalOffsets by produceState(IntArray(0),source){value=withContext(Dispatchers.Default){
        source.mapIndexedNotNull{i,c->if(c=='\n')i+1 else null}.let{listOf(0)+it}.toIntArray()
    }}
    val composerAnchor = state.composer?.takeUnless { it.placement == "noLongerOnPage" }?.anchor
    val commentAnchors = remember(state.ordered) {
        state.ordered.filter { it.placement != "noLongerOnPage" }.map { it.anchor }
    }
    val offsets = logicalOffsets
    val highlighted by produceState<CharSequence>(source, source, offsets, highlight, state.enabled, commentAnchors, composerAnchor) {
        value = if (!state.enabled || offsets.isEmpty()) source else withContext(Dispatchers.Default) {
            SpannableString(source).apply {
                for (anchor in commentAnchors + listOfNotNull(composerAnchor)) {
                    val a = anchor.startLine.toInt() - 1; val b = anchor.endLine.toInt()
                    if (a in offsets.indices) setSpan(BackgroundColorSpan(highlight), offsets[a], offsets.getOrElse(b) { source.length }, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
            }
        }
    }
    val markers = remember(state.enabled, state.ordered) {
        documentReviewLineMarkers(if (state.enabled) state.ordered else emptyList())
    }
    AndroidView(modifier=modifier.fillMaxSize().testTag("document-source-text"),factory={ctx->
        DocumentReviewTextView(ctx).apply {
            textView=this;setTextColor(color);setTextSize(14f);typeface=Typeface.MONOSPACE;setPadding((64*resources.displayMetrics.density).toInt(),16,16,16)
            setTextIsSelectable(true);movementMethod=android.text.method.ArrowKeyMovementMethod.getInstance()
            customSelectionActionModeCallback=object:ActionMode.Callback{
                override fun onCreateActionMode(mode:ActionMode,menu:Menu):Boolean {if(controller.state.value.enabled)menu.add(0,0x746472,1,ctx.getString(R.string.changeset_comment));return true}
                override fun onPrepareActionMode(mode:ActionMode,menu:Menu)=true
                override fun onDestroyActionMode(mode:ActionMode){}
                override fun onActionItemClicked(mode:ActionMode,item:MenuItem):Boolean {
                    if(item.itemId!=0x746472 || !controller.state.value.enabled)return false
                    val a=minOf(selectionStart,selectionEnd);val b=maxOf(selectionStart,selectionEnd)
                    if(a>=0 && b>a)controller.lines(documentLineRange(source,a,b),controller.state.value.generation)
                    return true
                }
            }
            setOnTouchListener{touched,event->
                // The gutter uses source logical lines, independent of layout wrapping.
                if(event.x<totalPaddingLeft && event.actionMasked==android.view.MotionEvent.ACTION_UP && controller.state.value.enabled){
                    val textLayout=layout;val y=(event.y+scrollY-totalPaddingTop).toInt()
                    // Below the text (past the empty line after a final newline) is no line.
                    if(textLayout==null || y>textLayout.height) return@setOnTouchListener false
                    touched.performClick()
                    val line=textLayout.getLineForVertical(y)
                    val offset=textLayout.getLineStart(line)
                    // Below a final newline the layout has an empty last line; that tap is on the file's last line.
                    val lastLine=maxOf(1L,source.count{it=='\n'}.toLong()+if(source.isNotEmpty()&&!source.endsWith('\n'))1L else 0L)
                    val number=minOf(1L+source.take(offset).count{it=='\n'},lastLine)
                    val comment=controller.state.value.ordered.firstOrNull{it.placement!="noLongerOnPage" && it.anchor.startLine==number}
                    if(comment!=null){controller.reveal(comment);return@setOnTouchListener true}
                    val first=firstLine?:number;firstLine=if(firstLine==null)number else null
                    controller.lines(DocumentSourceRange(minOf(first,number),maxOf(first,number)),controller.state.value.generation);true
                }else false
            }
        }
    },update={view->
        if(view.lastPresentation!==highlighted){view.text=highlighted;view.lastPresentation=highlighted}
        view.setTextColor(color)
        view.lineOffsets=logicalOffsets
        view.composerAnchor = composerAnchor.takeIf { state.enabled }
        val generation = state.generation
        view.onComposerBounds = { anchor, bounds -> controller.positionComposer(anchor, generation, bounds) }
        view.publishComposerBounds()
        view.markers(markers) { line ->
            controller.state.value.ordered.firstOrNull { it.placement != "noLongerOnPage" && it.anchor.startLine.toInt() == line }?.let {
                controller.reveal(it)
            }
        }
        view.invalidate()
    })
    LaunchedEffect(state.composer?.anchor,state.focus) {
        val anchor=state.composer?.anchor?:state.focus?.anchor?:return@LaunchedEffect
        val offset=source.lineSequence().take((anchor.startLine.toInt()-1).coerceAtLeast(0)).sumOf{it.length+1}.coerceAtMost(source.length)
        textView?.post {
            textView?.let { view ->
                view.bringPointIntoView(offset)
                view.publishComposerBounds()
            }
        }
    }
}

/** Source/selection text stays untouched; numbers live in native drawing only. */
private class DocumentReviewTextView(context:android.content.Context):TextView(context){
    var lastPresentation:CharSequence?=null
    var lineOffsets=IntArray(0)
    var composerAnchor: ChangesetAnchor? = null
    var onComposerBounds: (ChangesetAnchor, Rect) -> Unit = { _, _ -> }

    fun publishComposerBounds() {
        val anchor = composerAnchor ?: return
        val layout = layout ?: return
        val start = lineOffsets.getOrNull((anchor.startLine - 1).toInt()) ?: return
        val end = lineOffsets.getOrElse(anchor.endLine.toInt()) { text.length }
        val first = layout.getLineForOffset(start)
        val last = layout.getLineForOffset(maxOf(start, end - 1))
        val origin = IntArray(2).also(::getLocationInWindow)
        val x = (origin[0] + totalPaddingLeft - scrollX).toFloat()
        val y = (origin[1] + totalPaddingTop - scrollY).toFloat()
        onComposerBounds(anchor, Rect(x, y + layout.getLineTop(first), x + layout.width, y + layout.getLineBottom(last)))
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        super.onLayout(changed, left, top, right, bottom)
        publishComposerBounds()
    }

    override fun onScrollChanged(l: Int, t: Int, oldl: Int, oldt: Int) {
        super.onScrollChanged(l, t, oldl, oldt)
        publishComposerBounds()
    }
    private var commentNumbers=emptyMap<Int,List<Int>>()
    private var markerActions=emptyList<Int>()
    fun markers(numbers: Map<Int,List<Int>>, focus: (Int)->Unit) {
        if (commentNumbers == numbers) return
        commentNumbers=numbers
        markerActions.forEach { androidx.core.view.ViewCompat.removeAccessibilityAction(this,it) }
        markerActions=numbers.filterValues { it.size>1 }.map { (line,group) ->
            val list=android.icu.text.ListFormatter.getInstance().format(group.map { it.toString() })
            androidx.core.view.ViewCompat.addAccessibilityAction(this,context.getString(R.string.document_marker_comments,list)) { _,_ -> focus(line);true }
        }
        numberPaint.textSize=12*resources.displayMetrics.scaledDensity
        val gutter=numbers.values.filter { it.size>1 }.maxOfOrNull { numberPaint.measureText(documentReviewMarkerTitle(it))+12*resources.displayMetrics.density } ?: 0f
        val left=maxOf((64*resources.displayMetrics.density).toInt(),(gutter+36*resources.displayMetrics.density).toInt())
        if(left!=paddingLeft)setPadding(left,paddingTop,paddingRight,paddingBottom)
    }
    private val numberPaint=android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    override fun onDraw(canvas:android.graphics.Canvas){
        super.onDraw(canvas)
        val layout=layout?:return
        numberPaint.color=currentTextColor;numberPaint.alpha=140;numberPaint.textSize=12*resources.displayMetrics.scaledDensity
        val first=layout.getLineForVertical(scrollY)
        val last=layout.getLineForVertical(scrollY+height)
        for(row in first..last){
            val index=lineOffsets.binarySearch(layout.getLineStart(row));if(index<0)continue
            val line=index+1;val baseline=(layout.getLineBaseline(row)+totalPaddingTop).toFloat()
            canvas.drawText(line.toString(),4*resources.displayMetrics.density,baseline,numberPaint)
            commentNumbers[line]?.let { numbers ->
                val x=28*resources.displayMetrics.density
                if(numbers.size==1)canvas.drawText("[${numbers.first()}]",x,baseline,numberPaint)
                else {
                    val title=documentReviewMarkerTitle(numbers);val inset=6*resources.displayMetrics.density
                    numberPaint.alpha=28
                    canvas.drawRoundRect(x-inset,baseline+numberPaint.ascent()-2, x+numberPaint.measureText(title)+inset,baseline+numberPaint.descent()+2,8f,8f,numberPaint)
                    numberPaint.alpha=140;canvas.drawText(title,x,baseline,numberPaint)
                }
            }
        }
    }
}
