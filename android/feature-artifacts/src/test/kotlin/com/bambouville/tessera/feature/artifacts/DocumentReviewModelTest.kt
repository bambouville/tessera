package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import org.junit.Assert.*
import org.junit.Test

class DocumentReviewModelTest {
    @Test fun reviewRailUsesAvailablePaneWidth() {
        assertFalse(documentReviewUsesRail(700f - 300f - 1f))
        assertFalse(documentReviewUsesRail(699f))
        assertTrue(documentReviewUsesRail(700f))
    }

    @Test fun linkedPlainTextAndMarkdownCannotEnterHtmlReview() {
        assertTrue(documentReviewServedHtml("/work/docs/README.HTM"))
        assertTrue(documentReviewServedHtml("/work/docs/index.html"))
        assertFalse(documentReviewServedHtml("/work/docs/notes.txt"))
        assertFalse(documentReviewServedHtml("/work/docs/README.md"))
        assertFalse(documentReviewServedHtml("/work/docs/extensionless"))
    }

    @Test fun markingDefaultsAndRequestsFollowKindAndSource() {
        for (source in listOf(false, true)) {
            for ((kind, byDefault, onRequest) in listOf(
                Triple("text", false, false), Triple("html", false, true),
                Triple("markdown", true, false), Triple("other", true, false))) {
                assertEquals(!source && byDefault, documentMarksByDefault(kind, source))
                assertEquals(!source && onRequest, documentMarksOnRequest(kind, source))
            }
        }
    }
    @Test fun onlyFrameAndLongSelectionsShowAHint() {
        assertEquals(DocumentSelectionHint.Frame, documentSelectionHint("frame"))
        assertEquals(DocumentSelectionHint.TooLong, documentSelectionHint("long"))
        // A collapsed, outside or whitespace-only selection (and anything unknown) stays silent.
        assertNull(documentSelectionHint("none")); assertNull(documentSelectionHint(""))
    }
    @Test fun commentModeReplacesOnlyThePhoneToolbar() {
        for (wide in listOf(false, true)) for (available in listOf(false, true)) for (mode in listOf(false, true)) {
            assertEquals(!wide && !(available && mode), documentPhoneToolbar(wide, available, mode))
        }
    }
    @Test fun chromeProblemsHaveRecoveryPriorityWithoutHidingDraftCounts() {
        val doc = DocumentReviewIdentity(path = ChangesetBytes("/plan.txt"), kind = "text", revision = "sha256:" + "0".repeat(64))
        val clean = DocumentReviewState(DocumentReviewDeviceDrafts(host="h", document=doc), ready=true, savedStatus="none")
        assertNull(documentChromeProblem(clean))
        assertEquals(DocumentChromeProblem.Loading, documentChromeProblem(clean.copy(savedStatus="notLoaded")))
        assertEquals(DocumentChromeProblem.Unreadable, documentChromeProblem(clean.copy(error=true)))
        assertEquals(DocumentChromeProblem.SendFailed, documentChromeProblem(clean.copy(error=true,deliveryError=true)))
        // A save conflict whose reload worked leads back to Send, not "Page changed" (peer r9);
        // if the reload failed it is a read problem.
        assertEquals(DocumentChromeProblem.Conflict, documentChromeProblem(clean.copy(stale=true,deliveryError=true)))
        assertEquals(DocumentChromeProblem.Unreadable, documentChromeProblem(clean.copy(stale=true,deliveryError=true,loadFailure=true)))
        val earlier = DocumentReviewDocument(document=doc.copy(revision="sha256:"+"1".repeat(64)), savedAt="2026-11-15T10:00:00Z", comments=emptyList())
        assertEquals(DocumentChromeProblem.Changed, documentChromeProblem(clean.copy(snapshot=DocumentReviewSnapshot(doc,byteArrayOf()), saved=DocumentReviewSavedReview(earlier,"/tmp/review"))))
        val pending = DocumentDeliveryRecord("delivery", "lead", "pointer", "2026-11-15T10:00:00Z", emptySet())
        assertEquals(DocumentChromeProblem.PendingDelivery, documentChromeProblem(clean.copy(pendingDelivery=pending,error=true)))
        assertEquals(DocumentChromeProblem.Unreadable, documentChromeProblem(clean.copy(ready=false)))
    }

    @Test fun modeOffRetainsThePublicCollectionAndComposer() {
        val identity: DocumentReviewIdentity = DocumentReviewIdentity(path=ChangesetBytes("/plan.txt"),kind="text",revision="sha256:"+"0".repeat(64))
        val anchor: ChangesetAnchor = ChangesetAnchor(path=ChangesetBytes("/plan.txt"),side="new",startLine=1,endLine=1,quotedLines=listOf(ChangesetBytes("one")))
        val comment: ChangesetComment = ChangesetComment("draft",anchor,"keep this")
        val composer: ChangesetComment = comment.copy(id="composer",text="unfinished")
        val drafts: DocumentReviewDeviceDrafts = DocumentReviewDeviceDrafts(host="h",document=identity,comments=listOf(comment),composer=composer)
        val state: DocumentReviewState = DocumentReviewState(drafts,reviewAvailable=true)
        assertEquals(drafts.comments,state.comments);assertEquals(composer,state.composer)
        assertEquals(state.comments,state.copy(enabled=true,commentMode=true).comments)
        assertEquals(state.ordered,state.copy(enabled=true,commentMode=true).ordered)
    }

    @Test fun onlyDraftsGetOrderedNumbersEvenWhenEarlierCommentsComeFirst() {
        val path = ChangesetBytes("/plan.txt")
        val identity = DocumentReviewIdentity(path = path, kind = "text", revision = "sha256:" + "0".repeat(64))
        val anchor = ChangesetAnchor(path = path, side = "new", startLine = 2, endLine = 2, quotedLines = emptyList())
        val first = ChangesetComment("first", anchor, "first draft")
        val second = first.copy(id = "second", anchor = anchor.copy(startLine = 3, endLine = 3))
        val earlier = first.copy(id = "saved", anchor = anchor.copy(startLine = 1, endLine = 1),
            firstSavedAt = "2026-11-15T10:00:00Z")
        val device = DocumentReviewDeviceDrafts(host = "h", document = identity, comments = listOf(second, first))
        val state = DocumentReviewState(device, displayed = listOf(earlier, second, first))

        assertEquals(listOf(first, second), state.ordered)
        assertEquals(mapOf("first" to 1, "second" to 2), state.numbers)
        assertEquals(listOf(earlier), state.earlier)
    }

    @Test fun earlierCommentsUseDocumentOrderWithMissingAnchorsLastAndStableTies() {
        val path = ChangesetBytes("/plan.txt")
        val identity = DocumentReviewIdentity(path = path, kind = "text", revision = "sha256:" + "0".repeat(64))
        val anchor = ChangesetAnchor(path = path, side = "new", startLine = 1, endLine = 1, quotedLines = emptyList())
        val first = ChangesetComment("first", anchor, "saved", firstSavedAt = "2026-11-15T10:02:00Z")
        val second = first.copy(id = "second", anchor = anchor.copy(startLine = 2, endLine = 2))
        val tied = second.copy(id = "tied", firstSavedAt = "2026-11-15T10:00:00Z")
        val missing = first.copy(id = "missing", placement = "noLongerOnPage")
        val device = DocumentReviewDeviceDrafts(host = "h", document = identity, comments = emptyList())
        val state = DocumentReviewState(device, displayed = listOf(missing, second, tied, first))

        assertEquals(listOf(first, second, tied, missing), state.earlier)
        assertTrue(state.ordered.isEmpty())
        assertTrue(state.numbers.isEmpty())
    }

    @Test fun markerGeometryRejectsMalformedUnboundedAndForeignTokens() {
        val valid="""{"tokens":[1,2],"y":12,"width":44}"""
        val single="""{"tokens":[2],"y":32,"width":48}"""
        val result=org.json.JSONObject("""{"groups":[null,$valid,$single,{"tokens":[],"y":12,"width":48},{"tokens":[1,1],"y":12,"width":44},{"tokens":[1,3],"y":12,"width":44},{"tokens":[1,2],"width":44}]}""")
        assertEquals(listOf(DocumentReviewMarkerPosition(listOf(1,2),12.0,44.0),DocumentReviewMarkerPosition(listOf(2),32.0,48.0)),documentReviewPageMarkers(result,2))
        assertTrue(documentReviewPageMarkers(null,2).isEmpty())
        assertTrue(documentReviewPageMarkers(org.json.JSONObject("""{"groups":[${List(129){valid}.joinToString(",")}]}"""),2).isEmpty())
        val many=org.json.JSONObject().put("groups",org.json.JSONArray().put(org.json.JSONObject()
            .put("tokens",org.json.JSONArray((1..129).toList())).put("y",12).put("width",44)))
        assertTrue(documentReviewPageMarkers(many,129).isEmpty())
    }
    @Test fun markerTargetsStayInsideVisibleEdgeAtOverviewScale() {
        for(scale in listOf(0.4,0.73,1.0,3.0)) for(density in listOf(2.0,2.7)) {
            val group=DocumentReviewMarkerPosition(listOf(1),200.0,48.0)
            val target=documentReviewMarkerTargets(listOf(group),scale,density).single()
            assertTrue(target.width>=48*density);assertTrue(target.height>=48*density)
            assertEquals(0,target.left) // the whole 48 dp target stays on screen; the capsule is unchanged
            assertEquals(210*scale,target.top+target.height/2.0,1.0)
        }
    }
    @Test fun nearbyMarkerTargetsSortAndSplitAtSharedMidpoints() {
        val groups=listOf(140.0,100.0,120.0,500.0).mapIndexed { i,y->DocumentReviewMarkerPosition(listOf(i+1),y,48.0) }
        val targets=documentReviewMarkerTargets(groups,0.8,2.0)
        assertEquals(listOf(2,3,1,4),targets.map { it.numbers.single() })
        targets.zipWithNext().forEach { (a,b)->assertTrue(a.top+a.height<=b.top) }
        for((group,target) in groups.sortedBy { it.y }.zip(targets)) {
            val centre=(group.y+10)*0.8
            assertTrue(centre>=target.top && centre<target.top+target.height)
        }
        assertEquals(96,targets[0].top+targets[0].height) // midpoint of capsule centres 88 and 104
        assertEquals(96,targets[1].top)
        assertTrue(targets[1].height<96)
        val fractional=documentReviewMarkerTargets(groups.filter { it.y in listOf(100.0,120.0) },0.73,2.0)
        assertEquals(88,fractional[0].top+fractional[0].height)
        assertEquals(88,fractional[1].top)
        assertTrue(documentReviewMarkerTargets(emptyList(),1.0,1.0).isEmpty())
    }
    @Test fun agentCenterOffHidesEveryControlForEveryLayout(){
        for(wide in listOf(true,false))for(elements in listOf(true,false))assertEquals(DocumentReviewControls(false,false,false,false),documentReviewControls(false,true,wide,elements))
        assertEquals(DocumentReviewControls(true,false,false,true),documentReviewControls(true,true,false,false))
        assertEquals(DocumentReviewControls(false,false,false,false),documentReviewControls(true,false,true,true))
        assertEquals(DocumentReviewControls(true,true,true,true),documentReviewControls(true,true,true,true))
    }
    @Test fun backDismissesComposerThenSheetsThenMarkBeforeDocument(){
        for(mark in listOf(false,true)) {
            for(sheet in DocumentReviewSheet.entries)assertEquals(DocumentReviewBack.Composer,documentReviewBack(true,sheet,mark))
            for(sheet in DocumentReviewSheet.entries.filter{it!=DocumentReviewSheet.None})assertEquals(DocumentReviewBack.Sheet,documentReviewBack(false,sheet,mark))
        }
        assertEquals(DocumentReviewBack.Mark,documentReviewBack(false,DocumentReviewSheet.None,true))
        assertEquals(DocumentReviewBack.Document,documentReviewBack(false,DocumentReviewSheet.None))
    }
    @Test fun onlyEnabledRenderedHtmlCanHaveAnArmedElementRequest() {
        for (kind in listOf("text", "html", "markdown", "other"))
            for (source in listOf(false, true)) for (enabled in listOf(false, true)) for (mark in listOf(false, true)) {
                val doc = DocumentReviewIdentity(path=ChangesetBytes("/plan"),kind=kind,revision="sha256:"+"0".repeat(64))
                val state = DocumentReviewState(DocumentReviewDeviceDrafts(host="h",document=doc),enabled=enabled,mark=mark,source=source)
                assertEquals(enabled && mark && !source && kind == "html",state.elementMarkArmed)
            }
    }
    @Test fun selectionConvertsEmojiAndCombiningCharactersToUtf8(){
        val b=DocumentRenderedBlock("b",ChangesetBytes("a😀éz"))
        assertEquals(5,documentSelectionPoint(b,3).offset)
        assertEquals(8,documentSelectionPoint(b,5).offset)
        assertThrows(IllegalArgumentException::class.java){documentSelectionPoint(b,2)}
        assertThrows(IllegalArgumentException::class.java){documentSelectionPoint(b,9)}
    }
    @Test fun validationCharacterSkipsWhitespaceBlocksAndLeadingIndentation() {
        val blocks = listOf(DocumentRenderedBlock("empty", ChangesetBytes("")),
            DocumentRenderedBlock("indent", ChangesetBytes(" \t\r\n  ")),
            DocumentRenderedBlock("body", ChangesetBytes("\n  hello")))
        assertEquals(DocumentTextSelection(DocumentSelectionPoint("body", 3), DocumentSelectionPoint("body", 4)),
            documentFirstReviewableCharacter(blocks))
    }
    @Test fun validationCharacterSelectsWholeMultibyteCodePointAtByteOffsets() {
        for ((text, end) in listOf("\t😀rest" to 5, " érest" to 3, "\n界rest" to 4)) {
            val block = DocumentRenderedBlock("body", ChangesetBytes(text))
            assertEquals(DocumentTextSelection(DocumentSelectionPoint("body", 1), DocumentSelectionPoint("body", end)),
                documentFirstReviewableCharacter(listOf(block)))
        }
        val leading = DocumentRenderedBlock("leading", ChangesetBytes("😀rest"))
        assertEquals(DocumentTextSelection(DocumentSelectionPoint("leading", 0), DocumentSelectionPoint("leading", 4)),
            documentFirstReviewableCharacter(listOf(leading)))
        // NBSP is reviewable: the core normalizer only strips tab/LF/CR/space.
        val nbsp = DocumentRenderedBlock("nbsp", ChangesetBytes("\u00a0"))
        assertEquals(DocumentSelectionPoint("nbsp", 2), documentFirstReviewableCharacter(listOf(nbsp))?.end)
    }
    @Test fun validationCharacterHasNoAnchorForAllWhitespaceOrEmptyPages() {
        assertNull(documentFirstReviewableCharacter(emptyList()))
        assertNull(documentFirstReviewableCharacter(listOf(DocumentRenderedBlock("indent", ChangesetBytes("\t\r\n ")))))
    }
    @Test fun exclusiveSelectionEndDoesNotIncludeTheNextLine(){
        assertEquals(DocumentSourceRange(1,1),documentLineRange("a\r\nb\n",0,3))
        assertEquals(DocumentSourceRange(2,2),documentLineRange("a\r\nb\n",3,5))
        assertThrows(IllegalArgumentException::class.java){documentLineRange("a",0,0)}
    }
    @Test fun everyPageGateMustHoldAndElementNeedsMark(){
        val selection=DocumentPageRequest("id",4,"selection",true)
        assertTrue(documentPageAllowed(selection,4,true,true,true,true,false))
        assertFalse(documentPageAllowed(null,4,true,true,true,true,true))
        assertFalse(documentPageAllowed(selection,5,true,true,true,true,true))
        assertFalse(documentPageAllowed(selection,4,false,true,true,true,true))
        assertFalse(documentPageAllowed(selection,4,true,false,true,true,true))
        assertFalse(documentPageAllowed(selection,4,true,true,false,true,true))
        assertFalse(documentPageAllowed(selection,4,true,true,true,false,true))
        assertFalse(documentPageAllowed(selection.copy(gesture=false),4,true,true,true,true,true))
        assertFalse(documentPageAllowed(selection.copy(type="send"),4,true,true,true,true,true))
        assertFalse(documentPageAllowed(selection.copy(type="element"),4,true,true,true,true,false))
        assertTrue(documentPageAllowed(selection.copy(type="element"),4,true,true,true,true,true))
    }
    @Test fun reviewKindsExcludeStandaloneBinariesAndUtf16(){
        assertEquals("markdown",documentReviewKind("plan.md","# plan".encodeToByteArray()))
        assertEquals("html",documentReviewKind("plan.html","<p>plan</p>".encodeToByteArray()))
        assertEquals("text",documentReviewKind("main.kt","val a = 1".encodeToByteArray()))
        for(name in listOf("image.svg","image.png","report.pdf"))assertNull(documentReviewKind(name,"text".encodeToByteArray()))
        assertNull(documentReviewKind("utf16.txt",byteArrayOf(0xff.toByte(),0xfe.toByte(),65,0)))
    }
    @Test fun nativeMarkShieldNeverDependsOnPageScriptState(){
        assertTrue(documentMarkShield(true,true,true,true))
        assertFalse(documentMarkShield(false,true,true,true))
        assertFalse(documentMarkShield(true,false,true,true))
        assertFalse(documentMarkShield(true,true,false,true))
        assertFalse(documentMarkShield(true,true,true,false))
        // Rendered Markdown marks on tap but keeps long-press text selection for prose comments.
        assertFalse(documentMarkShield(true,true,true,true,interceptsGesture=false))
    }
    @Test fun reviewPointerPathReadsTheEscapedHostPath(){
        assertEquals("/tmp/tessera-review/a \"b\".json",reviewPointerPath("Review comments: \"/tmp/tessera-review/a \\\"b\\\".json\" (tessera.document-review v1)."))
        assertNull(reviewPointerPath("Review comments: \"relative.json\" (x)."))
        assertNull(reviewPointerPath(null))
    }
    @Test fun optionalExcerptClipsOnScalarBoundary(){
        val text="😀".repeat(600)
        assertEquals(2048,boundedDocumentText(text,2048).encodeToByteArray().size)
        assertEquals(2044,boundedDocumentText(text,2047).encodeToByteArray().size)
    }
    @Test fun htmlEscapesSourceAsData(){assertEquals("&lt;&amp;&gt;&quot;&#39;",documentHtmlEscape("<&>\"'"))}
    @Test fun forwardedIdentityRetainsHostPortAndCurrentPathWithoutEphemeralPort(){
        assertEquals("http://localhost:5173/reports?q=2",documentReviewAddress("http://localhost:5173/settings","http://127.0.0.1:49152/reports?q=2#chart"))
        assertEquals("https://host.example/page?q=1",documentReviewAddress("https://host.example/page?q=1#old",null))
        assertNull(documentReviewAddress("https://user:secret@example.com/",null))
        assertNull(documentReviewAddress("file:///tmp/a",null))
    }
    @Test fun reviewClockUsesUserLocaleAndTimeZoneAndPreservesInvalidInput(){
        val locale=java.util.Locale.getDefault();val zone=java.util.TimeZone.getDefault()
        try {
            java.util.Locale.setDefault(java.util.Locale.US);java.util.TimeZone.setDefault(java.util.TimeZone.getTimeZone("America/New_York"))
            val instant="2026-11-15T10:12:00Z"
            val expected=java.time.Instant.parse(instant).atZone(java.time.ZoneId.of("America/New_York"))
                .format(java.time.format.DateTimeFormatter.ofLocalizedTime(java.time.format.FormatStyle.SHORT).withLocale(java.util.Locale.US))
            assertEquals(expected,documentReviewClock(instant));assertTrue(documentReviewClock(instant).contains("5:12"))
            java.util.Locale.setDefault(java.util.Locale.FRANCE)
            assertEquals("05:12",documentReviewClock(instant));assertEquals("invalid",documentReviewClock("invalid"))
        } finally {java.util.Locale.setDefault(locale);java.util.TimeZone.setDefault(zone)}
    }

}
