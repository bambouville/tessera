package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.ChangesetExec
import kotlinx.coroutines.*

private data class ReviewedRawLine(val bytes:ChangesetBytes,val newline:Boolean)
/** Exact raw-line replacement hunk; the existing shared change-set full-file engine validates it. */
internal fun documentReviewComparison(before:ByteArray,after:ByteArray):ChangesetLoadedFile {
    fun lines(bytes:ByteArray):List<ReviewedRawLine> = buildList{
        var start=0
        bytes.forEachIndexed{i,b->if(b==10.toByte()){add(ReviewedRawLine(ChangesetBytes(bytes.copyOfRange(start,i)),true));start=i+1}}
        if(start<bytes.size)add(ReviewedRawLine(ChangesetBytes(bytes.copyOfRange(start,bytes.size)),false))
    }
    require(before.size<=SharedChangesetReview.MAXIMUM_BYTES && after.size<=SharedChangesetReview.MAXIMUM_BYTES)
    val old=lines(before);val new=lines(after);var prefix=0;var suffix=0
    while(prefix<minOf(old.size,new.size) && old[prefix]==new[prefix])prefix++
    while(suffix<minOf(old.size,new.size)-prefix && old[old.lastIndex-suffix]==new[new.lastIndex-suffix])suffix++
    val oldCount=old.size-prefix-suffix;val newCount=new.size-prefix-suffix
    val rows=old.subList(prefix,old.size-suffix).mapIndexed{i,l->ChangesetLine("review-old-$i","deletion",oldLine=prefix+i+1L,content=l.bytes,hasNewline=l.newline)}+
        new.subList(prefix,new.size-suffix).mapIndexed{i,l->ChangesetLine("review-new-$i","addition",newLine=prefix+i+1L,content=l.bytes,hasNewline=l.newline)}
    val path=ChangesetBytes("document")
    val oldStart=(prefix+if(oldCount==0)0 else 1).toLong();val newStart=(prefix+if(newCount==0)0 else 1).toLong()
    val hunk=ChangesetHunk("review-change",ChangesetBytes("@@ -$oldStart,$oldCount +$newStart,$newCount @@"),
        oldStart,oldCount.toLong(),newStart,newCount.toLong(),rows)
    val file=ChangesetFile("review-comparison",oldPath=path,newPath=path,hunks=if(rows.isEmpty())emptyList()else listOf(hunk))
    val full=SharedChangesetReview.fullFile(file,before,after)
    require(full.complete && !full.capped)
    return ChangesetLoadedFile(file,SharedChangesetReview.changes(file),SharedChangesetReview.pairedRows(hunk),full,before,after)
}
@Composable
internal fun DocumentReviewComparison(before:ByteArray,after:ByteArray,modifier:Modifier=Modifier){
    val scope=rememberCoroutineScope()
    val comparison by produceState<Result<ChangesetLoadedFile>?>(null,before,after){value=withContext(Dispatchers.Default){runCatching{documentReviewComparison(before,after)}}}
    val loaded=comparison?.getOrNull()
    if(loaded==null){Text(stringResource(if(comparison==null)R.string.changeset_loading else R.string.changeset_limited),Modifier.padding(16.dp));return}
    val state=remember(loaded){ChangesetReviewState(page=ChangesetPage.Ready,loaded=mapOf(loaded.file.path to loaded),file=loaded.file.path,full=true,wrap=true)}
    val controller=remember(state){ChangesetReviewController("comparison",ChangesetBytes("/"),ChangesetReader(ChangesetExec{_,_->error("comparison never executes")}),scope,state)}
    ChangesetDiff(controller,state,false,true,modifier)
}
