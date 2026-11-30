package com.bambouville.tessera.core.bridge

import java.io.File
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SharedDocumentReviewTest {
    private val time = "2026-11-15T05:12:00-05:00"
    private fun text(s: String) = s.encodeToByteArray()
    private fun identity(raw: String = "", kind: String = "markdown") = SharedDocumentReview.identity(path = ChangesetBytes("/docs/plan.md"), kind = kind, contents = text(raw))
    private fun block(id: String, text: String, line: Long = 1) = DocumentRenderedBlock(id, ChangesetBytes(text), DocumentSourceRange(line, line), listOf("Plan"))
    private fun selection(id: String, lo: Int, end: String, hi: Int) = DocumentTextSelection(DocumentSelectionPoint(id, lo), DocumentSelectionPoint(end, hi))
    private fun bundlePath(d: DocumentReviewIdentity) = "/tmp/tessera-review/document-${SharedDocumentReview.documentKey(d)}-20261115T101200000Z-nonce"
    private fun element(locator: String = "svg#chart") = DocumentMarkedElement(locator, "svg", excerpt = "hourly refusals", box = DocumentCSSBox(22.0, 132.0, 398.0, 104.0))
    @Test fun sharedSwiftGoldenVectors() {
        val fixture = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { File(it, "Packages/TesseraCore/Tests/TesseraCoreABITests/Fixtures/document-review-v1.json") }.first { it.exists() }
        val vectors = JSONArray(fixture.readText())
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            if (v.optBoolean("refused", false)) assertThrows(v.getString("name"), IllegalArgumentException::class.java) { SharedDocumentReview.exchange(v.getJSONObject("request")) }
            else assertTrue(v.getString("name"), documentEqualJson(v.getJSONObject("response"), SharedDocumentReview.exchange(v.getJSONObject("request"))))
        }
    }
    @Test fun exactBytesIdentityStorageAndLimits() {
        assertEquals("sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", SharedDocumentReview.revision(byteArrayOf()))
        assertNotEquals(SharedDocumentReview.revision(text("a\n")), SharedDocumentReview.revision(text("a\r\n")))
        assertNotEquals(SharedDocumentReview.revision(byteArrayOf(0xff.toByte())), SharedDocumentReview.revision(byteArrayOf(0xfe.toByte())))
        assertEquals(SharedDocumentReview.storageKey("h", identity("old")), SharedDocumentReview.storageKey("h", identity("new")))
        assertNotEquals(SharedDocumentReview.storageKey("h", identity()), SharedDocumentReview.storageKey("other", identity()))
        assertEquals(SharedDocumentReview.documentKey(identity("old")), SharedDocumentReview.documentKey(identity("new", "text")))
        assertTrue(SharedDocumentReview.documentKey(identity()).matches(Regex("[0-9a-f]{64}")))
        val rawPath = SharedDocumentReview.identity(path = ChangesetBytes(byteArrayOf(47, 0xff.toByte())), kind = "text", contents = byteArrayOf())
        val otherPath = SharedDocumentReview.identity(path = ChangesetBytes(byteArrayOf(47, 0xfe.toByte())), kind = "text", contents = byteArrayOf())
        assertNotEquals(SharedDocumentReview.documentKey(rawPath), SharedDocumentReview.documentKey(otherPath))
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.revision(ByteArray(262145)) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.identity(address = "javascript:alert(1)", kind = "html", contents = byteArrayOf()) }
    }
    @Test fun portableCommandUsesSharedABIAndBounds() {
        val script = "# " + "é".repeat(2500) + "\nexit 37\n\n"
        val command = SharedDocumentReview.portableCommand(script)
        val encoded = Base64.getEncoder().encodeToString(script.encodeToByteArray())
        assertEquals("/bin/sh -c 'tessera_review_script=\$(printf %s " + encoded +
            " | base64 -d && printf .) || exit; eval \"\${tessera_review_script%.}\"'", command)
        assertFalse(command.contains('\n')); assertFalse(command.contains('\r'))
        assertEquals(2, command.count { it == '\'' }); assertFalse(command.contains('!'))
        assertTrue(SharedDocumentReview.portableCommand("x".repeat(49000)).encodeToByteArray().size <= 65536)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.portableCommand("x\u0000y") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.portableCommand("x".repeat(49152)) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.portableCommand("😀".repeat(16384)) }
    }
    @Test fun selectionsCrossParagraphsListItemsTableCellsAndEmptyBlocks() {
        val blocks = listOf(block("p", "one", 3), block("empty", " \n", 4), block("li", "two", 5), block("cell", "three", 8))
        val a = SharedDocumentReview.selection(identity(), blocks, selection("p", 1, "cell", 3))
        assertEquals("ne two thr", a.document?.quote?.text); assertEquals(3L, a.startLine); assertEquals(8L, a.endLine)
        assertEquals(listOf("p", "li", "cell"), a.document?.blocks?.map { it.id })
        assertEquals(2, SharedDocumentReview.selection(identity(), listOf(block("p", "a a")), selection("p", 2, "p", 3)).document?.position)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.selection(identity(), listOf(block("p", "é")), selection("p", 1, "p", 2)) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.selection(identity(), listOf(block("p", "x"), block("p", "x")), selection("p", 0, "p", 1)) }
    }
    @Test fun nearestReanchorMissingRetainedAndRecovered() {
        val d = identity()
        val a = SharedDocumentReview.selection(d, listOf(block("old", "phrase", 10)), selection("old", 0, "old", 6))
        val moved = SharedDocumentReview.reanchor(a, d, blocks = listOf(block("a", "phrase", 1), block("b", "phrase", 11)))
        assertEquals("moved", moved.state); assertEquals(11L, moved.anchor.startLine)
        assertEquals(9L, SharedDocumentReview.reanchor(a, d, blocks = listOf(block("a", "phrase", 9), block("b", "phrase", 11))).anchor.startLine)
        val c = ChangesetComment("c", a, "check", time)
        val gone = SharedDocumentReview.reanchorComments(listOf(c), d, blocks = listOf(block("p", "gone"))).single()
        assertEquals("noLongerOnPage", gone.placement); assertEquals(time, gone.sentAt); assertEquals(a, gone.anchor)
        assertEquals("onPage", SharedDocumentReview.reanchorComments(listOf(gone), d, blocks = listOf(block("p", "phrase"))).single().placement)
        val dense = "x ".repeat(100000)
        val repeated = SharedDocumentReview.selection(d, listOf(block("p", dense)), selection("p", 199998, "p", 199999))
        assertEquals(199998, SharedDocumentReview.reanchor(repeated, d, blocks = listOf(block("p", dense))).anchor.document?.position)
    }
    @Test fun rawLinesCRLFNonUtf8AndMarkdownSourceProjection() {
        val raw = byteArrayOf(0xff.toByte(), 13, 10, 97, 13, 10, 0xfe.toByte())
        val d = SharedDocumentReview.identity(path = ChangesetBytes("/raw"), kind = "text", contents = raw)
        val a = SharedDocumentReview.lines(d, raw, DocumentSourceRange(1, 2))
        assertArrayEquals(raw.copyOfRange(0, 6), a.document?.quote?.bytes)
        val changed = text("new\n") + raw
        val next = SharedDocumentReview.identity(path = d.path, kind = "text", contents = changed)
        assertEquals(2L, SharedDocumentReview.reanchor(a, next, changed).anchor.startLine)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.lines(d, text("different"), DocumentSourceRange(1, 1)) }
        val source = "# Plan\n\n**foo**\n"
        val sa = SharedDocumentReview.lines(identity(source), text(source), DocumentSourceRange(3, 3))
        assertEquals(listOf("p"), SharedDocumentReview.renderedBlockIDs(sa, listOf(block("h", "Plan"), block("p", "foo", 3))))
        assertEquals("**foo**\n", sa.document?.quote?.text)
    }
    @Test fun htmlUniqueLiteralSourceAndForwardedAddress() {
        val raw = "<p>words</p>\r\n"
        val blocks = listOf(DocumentRenderedBlock("p", ChangesetBytes("words")))
        val sel = selection("p", 0, "p", 5)
        assertEquals(1L, SharedDocumentReview.selection(identity(raw, "html"), blocks, sel, text(raw)).startLine)
        assertEquals(0L, SharedDocumentReview.selection(identity(raw + "words", "html"), blocks, sel, text(raw + "words")).startLine)
        val web = SharedDocumentReview.identity(address = "http://localhost:5173/settings", kind = "html", contents = text(raw))
        assertEquals(0L, SharedDocumentReview.selection(web, blocks, sel, text(raw)).startLine)
    }
    @Test fun wholeElementFallbackAndEveryAllowedTag() {
        val d = identity(kind = "html")
        val e = element()
        val a = SharedDocumentReview.element(d, e)
        val changed = e.copy(locator = "main > svg:nth-of-type(2)")
        val moved = SharedDocumentReview.reanchor(a, d, elements = listOf(changed))
        assertEquals(changed.locator, moved.anchor.document?.element?.locator); assertNull(moved.anchor.document?.element?.box)
        assertEquals("missing", SharedDocumentReview.reanchor(a, d, elements = listOf(changed, changed)).state)
        for (tag in listOf("img", "table", "pre", "button", "a", "input", "textarea", "select", "svg", "canvas")) assertEquals(tag, SharedDocumentReview.element(d, e.copy(tag = tag)).document?.element?.tag)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.element(d, e.copy(tag = "iframe")) }
        assertNull(a.document?.element?.box)
        assertFalse(a.json().toString().contains("picture"))
    }
    @Test fun markdownImageMarksKeepNativeSourceMapping() {
        val d = identity()
        val e = element("image-block-9").copy(tag = "img", source = DocumentSourceRange(9, 9), headingPath = listOf("Plan", "Flow"))
        val a = SharedDocumentReview.element(d, e)
        assertEquals(9L, a.startLine); assertEquals(listOf("Plan", "Flow"), a.document?.element?.headingPath)
        assertEquals(12L, SharedDocumentReview.reanchor(a, d, elements = listOf(e.copy(source = DocumentSourceRange(12, 12)))).anchor.startLine)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.element(identity(kind = "html"), e) }
    }
    @Test fun noTargetIsRequestBoundPayloadFreeAndCannotBecomeAnAnchor() {
        val m=DocumentPageMessage(type="noTarget",requestID="r1")
        assertEquals("noTarget",SharedDocumentReview.pageMessage(text(m.json().toString()),"r1").type)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.pageMessage(text(m.json().toString()),"stale") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.pageAnchor(m,identity(kind="html")) }
        for(key in listOf("element","blocks","selection","quote","comment")) {
            assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.pageMessage(text(m.json().put(key,JSONObject.NULL).toString()),"r1") }
        }
    }
    @Test fun untrustedPageMessagesNormalizeAndNeverGetUserComments() {
        val m = DocumentPageMessage(type = "selection", requestID = "r1", blocks = listOf(DocumentRenderedBlock("p", ChangesetBytes("a a"))), selection = selection("p", 2, "p", 3), quote = "a")
        val parsed = SharedDocumentReview.pageMessage(text(m.json().toString()), "r1")
        val a = SharedDocumentReview.pageAnchor(parsed, identity(kind = "html"))
        assertEquals(2, a.document?.position)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.pageMessage(text(m.json().toString()), "other") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.pageMessage(text(m.json().put("comment", "forged").toString()), "r1") }
        val safe = SharedDocumentReview.pageAnchor(DocumentPageMessage(type = "element", requestID = "r1", element = element()), identity(kind = "html"))
        assertEquals("svg", safe.document?.element?.tag)
        val c = ChangesetComment("secret-id", a, "private user comment", time)
        val pin = SharedDocumentReview.pins(listOf(c)).pins.single()
        assertEquals(1, pin.token); assertEquals("a", pin.quote?.text); assertEquals(2, pin.position)
        assertTrue(SharedDocumentReview.pins(listOf(c.copy(placement = "noLongerOnPage"))).pins.isEmpty())
    }
    @Test fun agentDocumentDraftRestartAndMetadataRoundTrip() {
        val d = identity("line\n", "text")
        val a = SharedDocumentReview.lines(d, text("line\n"), DocumentSourceRange(1, 1))
        val draft = ChangesetComment("c", a, "check", placement = "noLongerOnPage")
        val drafts = DocumentReviewDeviceDrafts(host = "h", document = d, comments = listOf(draft),
            composer = draft.copy(id = "composer", text = ""))
        val encoded = SharedDocumentReview.encodeDrafts(drafts)
        assertEquals(drafts, SharedDocumentReview.decodeDrafts(encoded, "h", identity("new", "text")))
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeDrafts(encoded, "other", d) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.encodeDrafts(drafts.copy(version = 2)) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.encodeDrafts(drafts.copy(kind = "tessera.document-review-state")) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.encodeDrafts(drafts.copy(comments = listOf(draft.copy(sentAt = time)))) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.encodeDrafts(drafts.copy(comments = listOf(draft.copy(firstSavedAt = time)))) }
        val doc = SharedDocumentReview.prepareSave(drafts, savedStatus = "none", savedAt = time, recipient = "Codex", summary = "overall")
        val bytes = SharedDocumentReview.document(doc)
        assertEquals(doc, SharedDocumentReview.decodeDocument(bytes))
        val wire = JSONObject(bytes.decodeToString()).getJSONArray("comments").getJSONObject(0)
        assertEquals("check", wire.getString("comment")); assertFalse(wire.has("text"))
        assertEquals(time, wire.getString("first_saved_at")); assertEquals("Codex", wire.getString("recipient"))
        assertEquals("noLongerOnPage", wire.getString("placement"))
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.document(doc.copy(comments = listOf(doc.comments.single(), doc.comments.single()))) }
        val untouched = encoded.copyOf()
        val future = JSONObject(encoded.decodeToString()).put("version", 2).toString().encodeToByteArray()
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeDrafts(future, "h", d) }
        assertArrayEquals(untouched, encoded)
    }
    @Test fun cumulativeSaveMergeAndUnconfirmedDraftWins() {
        val d = identity("line", "text")
        val a = SharedDocumentReview.lines(d, text("line"), DocumentSourceRange(1, 1))
        val draft = ChangesetComment("earlier", a, "first", placement = "noLongerOnPage")
        val first = SharedDocumentReview.prepareSave(DocumentReviewDeviceDrafts(host = "h", document = d, comments = listOf(draft)),
            savedStatus = "none", savedAt = time, recipient = "Claude", summary = "overall")
        val saved = DocumentReviewSavedReview(first, bundlePath(d))
        val newDraft = draft.copy(id = "new", text = "second")
        val drafts = DocumentReviewDeviceDrafts(host = "h", document = d, comments = listOf(draft, newDraft))
        val merged = SharedDocumentReview.merge(drafts, saved, "loaded")
        assertEquals(listOf("earlier", "new"), merged.comments.map { it.id })
        assertNull(merged.comments.first().firstSavedAt) // written but unconfirmed on this device remains a draft
        assertEquals("overall", merged.summary); assertEquals(saved.bundlePath, merged.bundlePath)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.prepareSave(drafts, saved, "loaded", time) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.prepareSave(drafts, saved, "loaded", "2026-11-15T09:00:00Z") }
        val later = "2026-11-15T12:00:00Z"
        val second = SharedDocumentReview.prepareSave(drafts, saved, "loaded", later)
        assertEquals(2, second.comments.size)
        // The earlier write's send was never confirmed: this save stamps its draft again.
        assertEquals(later, second.comments.first { it.id == "earlier" }.firstSavedAt)
        assertNull(second.comments.first { it.id == "earlier" }.recipient) // Copy
        assertEquals(later, second.comments.first { it.id == "new" }.firstSavedAt)
        assertNull(second.comments.first { it.id == "new" }.recipient) // Copy
        assertNull(second.summary) // each save has its own note
        assertEquals("noLongerOnPage", second.comments.first().placement)
        assertEquals(a.document?.quote, second.comments.first().anchor.document?.quote)
        val preview = SharedDocumentReview.preview(second)
        // Comment text is a line of its own ("first saved" heads every comment).
        assertTrue(preview.lines().contains("first")); assertTrue(preview.lines().contains("second")); assertFalse(preview.contains("Claude"))
        // A comment saved earlier and no longer a draft keeps its metadata and is not sent again.
        val third = SharedDocumentReview.prepareSave(drafts.copy(comments = listOf(newDraft)), saved, "loaded", later)
        assertEquals(time, third.comments.first { it.id == "earlier" }.firstSavedAt)
        assertEquals("Claude", third.comments.first { it.id == "earlier" }.recipient)
        val sentOnly = SharedDocumentReview.preview(third)
        assertTrue(sentOnly.lines().contains("second")); assertFalse(sentOnly.lines().contains("first")); assertFalse(sentOnly.contains("Claude"))
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.prepareSave(drafts, savedStatus = "notLoaded", savedAt = later) }
        assertEquals("notLoaded", SharedDocumentReview.merge(drafts, savedStatus = "notLoaded").savedStatus)
        assertEquals("none", SharedDocumentReview.merge(drafts, savedStatus = "none").savedStatus)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.merge(drafts, savedStatus = "loaded") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.merge(drafts.copy(composer = draft.copy(text = "")), saved, "loaded") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.merge(drafts.copy(comments = listOf(draft, draft)), saved, "loaded") }
    }
    @Test fun exactReviewedBytesUseStdinAndReadPlansAreBounded() {
        val raw = text("<p>reviewed</p>\r\n")
        val d = SharedDocumentReview.identity(address = "http://localhost:5173/plan", kind = "html", contents = raw)
        val c = ChangesetComment("c", SharedDocumentReview.element(d, element()), "$(touch /tmp/never) ' \ncheck")
        val doc = SharedDocumentReview.prepareSave(DocumentReviewDeviceDrafts(host = "h", document = d, comments = listOf(c)),
            savedStatus = "none", savedAt = time)
        val plan = SharedDocumentReview.write(doc, raw, "nonce")
        assertTrue(SharedDocumentReview.portableCommand(plan.shell).encodeToByteArray().size <= 65536)
        assertTrue(plan.shell.length < 65536); assertFalse(plan.shell.contains("touch /tmp/never"))
        // Reviewed bytes, the agent's file (this save's comments), then the history JSON.
        val records = checkNotNull(plan.stdin).decodeToString().trimEnd('\n').split('\n')
        assertEquals(3, records.size)
        assertEquals("comments.json", plan.filename)
        assertTrue(records.map { Base64.getDecoder().decode(it) }.any { it.contentEquals(raw) })
        assertTrue(records.map { Base64.getDecoder().decode(it) }.any { it.contentEquals(SharedDocumentReview.document(doc)) })
        val path = "/tmp/space\nand newline/" + plan.filename
        assertEquals(path, SharedDocumentReview.receipt(text(path + "\u0000"), 0, plan.filename))
        assertFalse(SharedDocumentReview.pointer(path).contains('\n')); assertTrue(SharedDocumentReview.pointer(path).contains("tessera.document-review v1"))
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.receipt(text(path + "\u0000"), 2, plan.filename) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.write(doc, text("changed"), "nonce") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.write(doc, raw, "bad;nonce") }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.receipt(text("/tmp/\u0000"), 0, "") }
        for (fraction in listOf("0001", "123456", "123001", "123999")) {
            assertThrows(IllegalArgumentException::class.java) {
                SharedDocumentReview.write(doc.copy(savedAt = "2026-11-15T10:12:00." + fraction + "Z"), raw, "nonce")
            }
        }
        val load = SharedDocumentReview.load(d)
        assertTrue(load.shell.length < 65536); assertTrue(load.maximumOutputBytes > SharedDocumentReview.MAX_JSON_BYTES)
        val saved = DocumentReviewSavedReview(doc, bundlePath(d))
        val snapshot = SharedDocumentReview.snapshot(saved)
        assertTrue(snapshot.maximumOutputBytes > SharedDocumentReview.MAX_SOURCE_BYTES)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeLoad(byteArrayOf(), 0, d) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeLoad(ByteArray(load.maximumOutputBytes + 1), 0, d) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeSnapshot(byteArrayOf(), 0, saved) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeSnapshot(ByteArray(snapshot.maximumOutputBytes + 1), 0, saved) }
    }
    @Test fun framedHostLoadAndLazySnapshotDecode() {
        val raw = text("line\r\n😀")
        val d = SharedDocumentReview.identity(path = ChangesetBytes("/docs/plan.md"), kind = "text", contents = raw)
        val a = SharedDocumentReview.lines(d, raw, DocumentSourceRange(1, 1))
        val c = ChangesetComment("c", a, "check", placement = "noLongerOnPage")
        val doc = SharedDocumentReview.prepareSave(DocumentReviewDeviceDrafts(host = "h", document = d, comments = listOf(c)),
            savedStatus = "none", savedAt = time, recipient = "Codex", summary = "note")
        val bytes = SharedDocumentReview.document(doc)
        val path = bundlePath(d)
        val frame = text("TDR1\u0000found\u0000" + path + "\u0000") + bytes
        val newer = SharedDocumentReview.identity(path = d.path, kind = "text", contents = text("newer"))
        val loaded = SharedDocumentReview.decodeLoad(frame, 0, newer)
        assertEquals("found", loaded.status); assertEquals(doc, loaded.saved?.review); assertEquals(path, loaded.saved?.bundlePath)
        assertEquals(time, loaded.saved?.review?.comments?.single()?.firstSavedAt)
        assertEquals("Codex", loaded.saved?.review?.comments?.single()?.recipient)
        assertEquals("noLongerOnPage", loaded.saved?.review?.comments?.single()?.placement)
        assertEquals("none", SharedDocumentReview.decodeLoad(text("TDR1\u0000none\u0000"), 0, d).status)
        assertNull(SharedDocumentReview.decodeLoad(text("TDR1\u0000none\u0000"), 0, d).saved)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeLoad(frame, 2, d) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeLoad(text("TDR1\u0000none\u0000extra"), 0, d) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeLoad(frame + byteArrayOf(0), 0, d) }
        val other = SharedDocumentReview.identity(path = ChangesetBytes("/other"), kind = "text", contents = raw)
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeLoad(frame, 0, other) }
        val saved = checkNotNull(loaded.saved)
        assertArrayEquals(raw, SharedDocumentReview.decodeSnapshot(text("TDS1\u0000") + raw, 0, saved))
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeSnapshot(text("TDS1\u0000changed"), 0, saved) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeSnapshot(text("TDS1\u0000") + raw, 1, saved) }
        assertThrows(IllegalArgumentException::class.java) { SharedDocumentReview.decodeSnapshot(text("TDS2\u0000") + raw, 0, saved) }
    }
    @Test fun changesetNilExtensionsDoNotChangeWireFormat() {
        val a = ChangesetAnchor(path = ChangesetBytes("f"), startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("line")))
        val c = ChangesetComment("c", a, "check")
        assertFalse(a.json().has("document")); assertFalse(c.json().has("sentAt")); assertFalse(c.json().has("placement")); assertFalse(c.json().has("firstSavedAt")); assertFalse(c.json().has("recipient"))
        assertEquals("Review comments: \"/tmp/review.json\" (tessera.changeset-review v1).", SharedChangesetReview.pointer("/tmp/review.json"))
        val doc = ChangesetDocument(workingTree = ChangesetBytes("/repo"), branch = "main", createdAt = time, comments = listOf(c.copy(sentAt = time)))
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.document(doc) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.document(doc.copy(comments = listOf(c.copy(firstSavedAt = time)))) }
        assertThrows(IllegalArgumentException::class.java) { SharedChangesetReview.document(doc.copy(comments = listOf(c.copy(recipient = "Codex")))) }
    }
}

private fun documentEqualJson(a: Any?, b: Any?): Boolean = when {
    a === JSONObject.NULL || a == null -> b === JSONObject.NULL || b == null
    a is JSONObject && b is JSONObject -> a.keys().asSequence().toSet().let { keys -> keys == b.keys().asSequence().toSet() && keys.all { documentEqualJson(a.get(it), b.get(it)) } }
    a is JSONArray && b is JSONArray -> a.length() == b.length() && (0 until a.length()).all { documentEqualJson(a.get(it), b.get(it)) }
    a is Number && b is Number -> java.math.BigDecimal(a.toString()).compareTo(java.math.BigDecimal(b.toString())) == 0
    else -> a == b
}
