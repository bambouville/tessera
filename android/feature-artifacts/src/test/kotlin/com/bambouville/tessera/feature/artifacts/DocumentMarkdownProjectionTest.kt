package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class DocumentMarkdownProjectionTest {
    @Before fun nativeCore(){assumeTrue(CoreBridge.inspect() is CoreBridgeState.Ready)}
    @Test fun imageLeavesDoNotShiftSelectableBlocksAndKeepSourceMetadata(){
        val p=documentMarkdownProjection("# Plan\n\n![flow](flow.png)\n\nCount **per account**.\n".encodeToByteArray())
        assertEquals(listOf("Plan","Count per account."),p.blocks.map{it.text.text})
        assertEquals(listOf("b0","b1"),p.blocks.map{it.id})
        assertEquals(DocumentSourceRange(5,5),p.blocks.last().source)
        assertEquals("img",p.elements.single().tag)
        assertEquals(DocumentSourceRange(3,3),p.elements.single().source)
        assertEquals("flow.png",p.elements.single().src)
    }
    @Test fun aRepeatedImageStaysWithinThePageImageBudget(){
        val image=java.io.File.createTempFile("staged",".png"); image.deleteOnExit()
        image.writeBytes(ByteArray(3000){it.toByte()})
        val encoded=4000L // 3000 bytes in base64
        val source=(1..10).joinToString("\n\n"){"![row $it](shot.png)"}.encodeToByteArray()
        val p=documentMarkdownProjection(source,mapOf("shot.png" to image),imageBudget=encoded*3)
        val embedded=Regex("src=\"data:image/png;base64,").findAll(p.html).count()
        assertEquals(3,embedded)
        assertEquals(10,Regex("<img ").findAll(p.html).count())
        assertEquals(10,p.elements.count{it.tag=="img"})
        image.delete()
    }
    @Test fun tableCellsKeepCoreSourceRowsAndHeadingPaths(){
        val p=documentMarkdownProjection("# Plan\n\n## Limits\n\n| route | limit |\n| --- | --- |\n| /login | 5 |\n".encodeToByteArray())
        val cells=p.blocks.drop(2)
        assertEquals(listOf(5L,5L,7L,7L),cells.map{it.source!!.startLine})
        assertTrue(cells.all{it.headingPath==listOf("Plan","Limits")})
        assertEquals(listOf("table"),p.elements.map{it.tag})
    }
    @Test fun sourceRangesProjectToTheSameRenderedCommentIds(){
        val bytes="# Plan\n\nCount **per account**.\n".encodeToByteArray();val p=documentMarkdownProjection(bytes)
        val id=SharedDocumentReview.identity(path=ChangesetBytes("/plan.md"),kind="markdown",contents=bytes)
        val source=SharedDocumentReview.lines(id,bytes,DocumentSourceRange(3,3))
        assertEquals(listOf("b1"),SharedDocumentReview.renderedBlockIDs(source,p.blocks))
        val b=p.blocks.last();val selection=SharedDocumentReview.selection(id,p.blocks,DocumentTextSelection(documentSelectionPoint(b,6),documentSelectionPoint(b,17)),bytes)
        assertEquals("per account",selection.document!!.quote.text);assertEquals(3L,selection.startLine)
    }
    @Test fun oneWholeFileParseRetainsNestedContainersCodeAndReferenceLinks(){
        val source="> quote **words**\n>\n> - first\n>   continued\n>   - nested\n\n    indented code\n\n[reference][target]\n\n[target]: https://example.org/path\n"
        val p=documentMarkdownProjection(source.encodeToByteArray())
        assertTrue(p.html.contains("<blockquote>"));assertTrue(p.html.contains("<ul>"));assertEquals("https://example.org/path", p.linkDestination("https://document-review.tessera.invalid/link/0", "https://document-review.tessera.invalid/"))
        assertTrue(p.blocks.any{it.text.text.contains("indented code")})
        assertTrue(p.blocks.all{it.source!=null && it.source!!.startLine<=it.source!!.endLine})
        assertTrue(p.blocks.any{it.source!!.startLine==9L && it.text.text=="reference"})
        assertEquals(p.blocks.size,p.blocks.map{it.id}.toSet().size)
    }
    @Test fun reviewedLinksReturnOriginalDestinationsToTheHostRouter() {
        val source = "[local](../b.md#heading) [root](/work/a.md) [web](https://example.org/?a=1&b=2)"
        val projection = documentMarkdownProjection(source.encodeToByteArray())
        val base = "https://document-review.tessera.invalid/"
        for ((index, destination) in listOf("../b.md#heading", "/work/a.md", "https://example.org/?a=1&b=2").withIndex()) {
            assertTrue(projection.html.contains("href=\"link/$index\""))
            assertEquals(destination, projection.linkDestination(base + "link/$index", base))
        }
        assertNull(projection.linkDestination("https://example.org/link/0", base))
        assertNull(projection.linkDestination(base + "link/3", base))
    }

    @Test fun rawHtmlBlockRemainsLiteralReadingContent(){
        val p=documentMarkdownProjection("<section>literal</section>\n\nnormal\n".encodeToByteArray())
        assertTrue(p.html.contains("&lt;section&gt;literal&lt;/section&gt;"))
        assertTrue(p.blocks.any{it.text.text=="normal"})
    }
    @Test fun fullFileComparisonKeepsCrLfAndFinalNewlineState(){
        val old="same\r\nold\r\ntail".encodeToByteArray();val new="same\r\nnew\r\ntail".encodeToByteArray()
        val compared=documentReviewComparison(old,new)
        assertEquals(listOf("context","deletion","addition","context"),compared.full!!.rows.mapNotNull{it.line?.kind})
        assertFalse(compared.full!!.rows.last().line!!.hasNewline)
        assertEquals("same\r",compared.full!!.rows.first().line!!.content.text)
    }

    @Test fun comparisonCoversInsertionDeletionEmptyAndNoFinalLf(){
        for((old,new) in listOf("a\n" to "a\nb\n","a\nb\n" to "a\n","" to "last","last" to "")){
            val f=documentReviewComparison(old.encodeToByteArray(),new.encodeToByteArray())
            val h=f.file.hunks.single()
            assertTrue(h.header.text.contains("-${h.oldStart},${h.oldCount}"))
            assertTrue(h.header.text.contains("+${h.newStart},${h.newCount}"))
            assertTrue(f.full!!.complete)
        }
    }

}
