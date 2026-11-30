package com.bambouville.tessera.core.bridge

import java.nio.ByteBuffer
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

// Value codecs only; all decisions/validation/normalization execute in Swift.

data class DocumentReviewIdentity(
    val path: ChangesetBytes? = null,
    val address: String? = null,
    val kind: String,
    val revision: String,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("path", path?.let { it.json() })
        .put("address", address?.let { it })
        .put("kind", kind)
        .put("revision", revision)
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewIdentity(
            path = if (j.isNull("path")) null else ChangesetBytes.from(j.getJSONObject("path")),
            address = if (j.isNull("address")) null else j.getString("address"),
            kind = j.getString("kind"),
            revision = j.getString("revision"),
        )
    }
}

data class DocumentSourceRange(
    val startLine: Long,
    val endLine: Long,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("startLine", startLine)
        .put("endLine", endLine)
    companion object {
        internal fun from(j: JSONObject) = DocumentSourceRange(
            startLine = j.getLong("startLine"),
            endLine = j.getLong("endLine"),
        )
    }
}

data class DocumentRenderedBlock(
    val id: String,
    val text: ChangesetBytes,
    val source: DocumentSourceRange? = null,
    val headingPath: List<String> = emptyList(),
) {
    internal fun json(): JSONObject = JSONObject()
        .put("id", id)
        .put("text", text.json())
        .put("source", source?.let { it.json() })
        .put("headingPath", JSONArray(headingPath.map { it }))
    companion object {
        internal fun from(j: JSONObject) = DocumentRenderedBlock(
            id = j.getString("id"),
            text = ChangesetBytes.from(j.getJSONObject("text")),
            source = if (j.isNull("source")) null else DocumentSourceRange.from(j.getJSONObject("source")),
            headingPath = j.getJSONArray("headingPath").let { a -> List(a.length()) { i -> a.getString(i) } },
        )
    }
}

data class DocumentSelectionPoint(
    val blockID: String,
    val offset: Int,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("blockID", blockID)
        .put("offset", offset)
    companion object {
        internal fun from(j: JSONObject) = DocumentSelectionPoint(
            blockID = j.getString("blockID"),
            offset = j.getInt("offset"),
        )
    }
}

data class DocumentTextSelection(
    val start: DocumentSelectionPoint,
    val end: DocumentSelectionPoint,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("start", start.json())
        .put("end", end.json())
    companion object {
        internal fun from(j: JSONObject) = DocumentTextSelection(
            start = DocumentSelectionPoint.from(j.getJSONObject("start")),
            end = DocumentSelectionPoint.from(j.getJSONObject("end")),
        )
    }
}

data class DocumentCSSBox(
    val x: Double,
    val y: Double,
    val width: Double,
    val height: Double,
    val unit: String = "css_px",
) {
    internal fun json(): JSONObject = JSONObject()
        .put("x", x)
        .put("y", y)
        .put("width", width)
        .put("height", height)
        .put("unit", unit)
    companion object {
        internal fun from(j: JSONObject) = DocumentCSSBox(
            x = j.getDouble("x"),
            y = j.getDouble("y"),
            width = j.getDouble("width"),
            height = j.getDouble("height"),
            unit = j.getString("unit"),
        )
    }
}

data class DocumentMarkedElement(
    val locator: String,
    val tag: String,
    val alt: String? = null,
    val src: String? = null,
    val excerpt: String? = null,
    /** Ephemeral page geometry; Core drops this from anchors and saved reviews. */
    val box: DocumentCSSBox? = null,
    val source: DocumentSourceRange? = null,
    val headingPath: List<String>? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("locator", locator)
        .put("tag", tag)
        .put("alt", alt?.let { it })
        .put("src", src?.let { it })
        .put("excerpt", excerpt?.let { it })
        .put("box", box?.json())
        .put("source", source?.json())
        .put("headingPath", headingPath?.let { JSONArray(it) })
    companion object {
        internal fun from(j: JSONObject) = DocumentMarkedElement(
            locator = j.getString("locator"),
            tag = j.getString("tag"),
            alt = if (j.isNull("alt")) null else j.getString("alt"),
            src = if (j.isNull("src")) null else j.getString("src"),
            excerpt = if (j.isNull("excerpt")) null else j.getString("excerpt"),
            box = if (j.isNull("box")) null else DocumentCSSBox.from(j.getJSONObject("box")),
            source = if (j.isNull("source")) null else DocumentSourceRange.from(j.getJSONObject("source")),
            headingPath = if (j.isNull("headingPath")) null else j.getJSONArray("headingPath").let { a -> List(a.length()) { a.getString(it) } },
        )
    }
}

data class DocumentAnchorDetails(
    val kind: String,
    val quote: ChangesetBytes,
    val position: Int = 0,
    val blocks: List<DocumentRenderedBlock> = emptyList(),
    val element: DocumentMarkedElement? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("kind", kind)
        .put("quote", quote.json())
        .put("position", position)
        .put("blocks", JSONArray(blocks.map { it.json() }))
        .put("element", element?.let { it.json() })
    companion object {
        internal fun from(j: JSONObject) = DocumentAnchorDetails(
            kind = j.getString("kind"),
            quote = ChangesetBytes.from(j.getJSONObject("quote")),
            position = j.getInt("position"),
            blocks = j.getJSONArray("blocks").let { a -> List(a.length()) { i -> DocumentRenderedBlock.from(a.getJSONObject(i)) } },
            element = if (j.isNull("element")) null else DocumentMarkedElement.from(j.getJSONObject("element")),
        )
    }
}

data class DocumentPageMessage(
    val version: Int = 1,
    val type: String,
    val requestID: String,
    val blocks: List<DocumentRenderedBlock>? = null,
    val selection: DocumentTextSelection? = null,
    val quote: String? = null,
    val element: DocumentMarkedElement? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("version", version)
        .put("type", type)
        .put("requestID", requestID)
        .put("blocks", blocks?.let { JSONArray(it.map { it.json() }) })
        .put("selection", selection?.let { it.json() })
        .put("quote", quote?.let { it })
        .put("element", element?.let { it.json() })
    companion object {
        internal fun from(j: JSONObject) = DocumentPageMessage(
            version = j.getInt("version"),
            type = j.getString("type"),
            requestID = j.getString("requestID"),
            blocks = if (j.isNull("blocks")) null else j.getJSONArray("blocks").let { a -> List(a.length()) { i -> DocumentRenderedBlock.from(a.getJSONObject(i)) } },
            selection = if (j.isNull("selection")) null else DocumentTextSelection.from(j.getJSONObject("selection")),
            quote = if (j.isNull("quote")) null else j.getString("quote"),
            element = if (j.isNull("element")) null else DocumentMarkedElement.from(j.getJSONObject("element")),
        )
    }
}

/** Only unsaved comments and the unfinished composer belong in device storage. */
data class DocumentReviewDeviceDrafts(
    val kind: String = "tessera.document-review-drafts",
    val version: Int = 1,
    val host: String,
    val document: DocumentReviewIdentity,
    val comments: List<ChangesetComment> = emptyList(),
    val composer: ChangesetComment? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("kind", kind).put("version", version).put("host", host).put("document", document.json())
        .put("comments", JSONArray(comments.map { it.json() })).put("composer", composer?.json())
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewDeviceDrafts(
            kind = j.getString("kind"), version = j.getInt("version"), host = j.getString("host"),
            document = DocumentReviewIdentity.from(j.getJSONObject("document")),
            comments = j.documentObjects("comments", ChangesetComment::from),
            composer = if (j.isNull("composer")) null else ChangesetComment.from(j.getJSONObject("composer")),
        )
    }
}

/** Cumulative host JSON; firstSavedAt distinguishes this save's new comments. */
data class DocumentReviewDocument(
    val kind: String = "tessera.document-review",
    val version: Int = 1,
    val document: DocumentReviewIdentity,
    val savedAt: String,
    val summary: String? = null,
    val comments: List<ChangesetComment>,
    val recipient: String? = null,
) {
    internal fun json() = JSONObject().put("kind", kind).put("version", version).put("document", document.json())
        .put("saved_at", savedAt).put("summary", summary).put("recipient", recipient)
        .put("comments", JSONArray(comments.map { c -> JSONObject().put("id", c.id).put("anchor", c.anchor.json())
            .put("comment", c.text).put("sent_at", c.sentAt).put("placement", c.placement)
            .put("first_saved_at", c.firstSavedAt).put("recipient", c.recipient) }))
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewDocument(
            kind = j.getString("kind"), version = j.getInt("version"),
            document = DocumentReviewIdentity.from(j.getJSONObject("document")), savedAt = j.getString("saved_at"),
            summary = if (j.isNull("summary")) null else j.getString("summary"),
            comments = j.documentObjects("comments") { c -> ChangesetComment(
                id = c.getString("id"), anchor = ChangesetAnchor.from(c.getJSONObject("anchor")), text = c.getString("comment"),
                sentAt = if (c.isNull("sent_at")) null else c.getString("sent_at"),
                placement = if (c.isNull("placement")) null else c.getString("placement"),
                firstSavedAt = if (c.isNull("first_saved_at")) null else c.getString("first_saved_at"),
                recipient = if (c.isNull("recipient")) null else c.getString("recipient"),
            ) },
            recipient = if (j.isNull("recipient")) null else j.getString("recipient"),
        )
    }
}

/** A loaded review is in-memory host data; never encode it as device drafts. */
data class DocumentReviewSavedReview(val review: DocumentReviewDocument, val bundlePath: String) {
    internal fun json() = JSONObject().put("review", review.json()).put("bundlePath", bundlePath)
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewSavedReview(
            DocumentReviewDocument.from(j.getJSONObject("review")), j.getString("bundlePath"),
        )
    }
}

data class DocumentReviewDisplayedCollection(
    val comments: List<ChangesetComment>,
    val composer: ChangesetComment?,
    /** loaded, none, or notLoaded (including offline). */
    val savedStatus: String,
    val summary: String?,
    val bundlePath: String?,
    val savedAt: String?,
) {
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewDisplayedCollection(
            comments = j.documentObjects("comments", ChangesetComment::from),
            composer = if (j.isNull("composer")) null else ChangesetComment.from(j.getJSONObject("composer")),
            savedStatus = j.getString("savedStatus"),
            summary = if (j.isNull("summary")) null else j.getString("summary"),
            bundlePath = if (j.isNull("bundlePath")) null else j.getString("bundlePath"),
            savedAt = if (j.isNull("savedAt")) null else j.getString("savedAt"),
        )
    }
}

/** Execute one command with no stdin and retain raw stdout plus exit status. */
data class DocumentReviewReadPlan(val shell: String, val maximumOutputBytes: Int) {
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewReadPlan(j.getString("shell"), j.getInt("maximumOutputBytes"))
    }
}

data class DocumentReviewLoadResult(val status: String, val saved: DocumentReviewSavedReview?) {
    companion object {
        internal fun from(j: JSONObject) = DocumentReviewLoadResult(j.getString("status"),
            if (j.isNull("saved")) null else DocumentReviewSavedReview.from(j.getJSONObject("saved")))
    }
}
data class DocumentPagePin(val token: Int, val quote: ChangesetBytes?, val position: Int?, val locator: String?) {
    companion object { internal fun from(j: JSONObject) = DocumentPagePin(j.getInt("token"),
        if (j.isNull("quote")) null else ChangesetBytes.from(j.getJSONObject("quote")),
        if (j.isNull("position")) null else j.getInt("position"), if (j.isNull("locator")) null else j.getString("locator")) }
}
data class DocumentPagePins(val version: Int, val type: String, val pins: List<DocumentPagePin>) {
    companion object { internal fun from(j: JSONObject) = DocumentPagePins(j.getInt("version"), j.getString("type"), j.documentObjects("pins", DocumentPagePin::from)) }
}

/** Pure v1 shared runtime; apps own storage, capture, navigation and sending. */
object SharedDocumentReview {
    const val VERSION = 1
    const val MAX_SOURCE_BYTES = 262144
    const val MAX_JSON_BYTES = 65536
    const val MAX_DRAFT_BYTES = 524288
    const val MAX_COMMENTS = 128
    /** Wrap plan.shell (including any status trailer) before raw SSH exec. */
    fun portableCommand(script: String): String = call("portableCommand", "script" to script).getString("command")
    fun identity(path: ChangesetBytes? = null, address: String? = null, kind: String, contents: ByteArray) =
        DocumentReviewIdentity.from(call("identity", "path" to path?.json(), "address" to address, "documentKind" to kind, "contents" to contents.documentBase64()).getJSONObject("identity"))
    fun revision(contents: ByteArray): String = call("revision", "contents" to contents.documentBase64()).getString("revision")
    fun storageKey(host: String, document: DocumentReviewIdentity): String = call("storageKey", "host" to host, "identity" to document.json()).getString("storageKey")
    fun documentKey(document: DocumentReviewIdentity): String = call("documentKey", "identity" to document.json()).getString("documentKey")
    fun selection(document: DocumentReviewIdentity, blocks: List<DocumentRenderedBlock>, selection: DocumentTextSelection, contents: ByteArray? = null) =
        ChangesetAnchor.from(call("selection", "identity" to document.json(), "blocks" to JSONArray(blocks.map { it.json() }), "selection" to selection.json(), "contents" to contents?.documentBase64()).getJSONObject("anchor"))
    fun lines(document: DocumentReviewIdentity, contents: ByteArray, range: DocumentSourceRange) =
        ChangesetAnchor.from(call("lines", "identity" to document.json(), "contents" to contents.documentBase64(), "range" to range.json()).getJSONObject("anchor"))
    fun element(document: DocumentReviewIdentity, element: DocumentMarkedElement) =
        ChangesetAnchor.from(call("element", "identity" to document.json(), "element" to element.json()).getJSONObject("anchor"))
    fun reanchor(anchor: ChangesetAnchor, document: DocumentReviewIdentity, contents: ByteArray? = null,
        blocks: List<DocumentRenderedBlock> = emptyList(), elements: List<DocumentMarkedElement> = emptyList()) =
        ChangesetAnchorResult.from(call("reanchor", "anchor" to anchor.json(), "identity" to document.json(), "contents" to contents?.documentBase64(),
            "blocks" to JSONArray(blocks.map { it.json() }), "elements" to JSONArray(elements.map { it.json() })).getJSONObject("result"))
    fun reanchorComments(comments: List<ChangesetComment>, document: DocumentReviewIdentity, contents: ByteArray? = null,
        blocks: List<DocumentRenderedBlock> = emptyList(), elements: List<DocumentMarkedElement> = emptyList()) =
        call("reanchorComments", "comments" to JSONArray(comments.map { it.json() }), "identity" to document.json(), "contents" to contents?.documentBase64(),
            "blocks" to JSONArray(blocks.map { it.json() }), "elements" to JSONArray(elements.map { it.json() })).documentObjects("comments", ChangesetComment::from)
    fun renderedBlockIDs(anchor: ChangesetAnchor, blocks: List<DocumentRenderedBlock>): List<String> =
        call("renderedBlockIDs", "anchor" to anchor.json(), "blocks" to JSONArray(blocks.map { it.json() })).getJSONArray("blockIDs").let { a -> List(a.length()) { a.getString(it) } }
    fun document(document: DocumentReviewDocument): ByteArray = Base64.getDecoder().decode(call("document", "document" to document.json()).getString("documentBytes"))
    fun decodeDocument(bytes: ByteArray) = DocumentReviewDocument.from(call("decodeDocument", "documentBytes" to bytes.documentBase64()).getJSONObject("document"))
    fun encodeDrafts(drafts: DocumentReviewDeviceDrafts): ByteArray =
        Base64.getDecoder().decode(call("encodeDrafts", "drafts" to drafts.json()).getString("draftBytes"))
    fun decodeDrafts(bytes: ByteArray, host: String, document: DocumentReviewIdentity) =
        DocumentReviewDeviceDrafts.from(call("decodeDrafts", "draftBytes" to bytes.documentBase64(), "host" to host, "identity" to document.json()).getJSONObject("drafts"))
    fun merge(drafts: DocumentReviewDeviceDrafts, saved: DocumentReviewSavedReview? = null, savedStatus: String) =
        DocumentReviewDisplayedCollection.from(call("merge", "drafts" to drafts.json(), "saved" to saved?.json(), "savedStatus" to savedStatus).getJSONObject("collection"))
    fun prepareSave(drafts: DocumentReviewDeviceDrafts, saved: DocumentReviewSavedReview? = null, savedStatus: String,
        savedAt: String, recipient: String? = null, summary: String? = null) =
        DocumentReviewDocument.from(call("prepareSave", "drafts" to drafts.json(), "saved" to saved?.json(), "savedStatus" to savedStatus,
            "savedAt" to savedAt, "recipient" to recipient, "summary" to summary).getJSONObject("document"))
    fun preview(document: DocumentReviewDocument): String = call("preview", "document" to document.json()).getString("preview")
    fun write(document: DocumentReviewDocument, contents: ByteArray, nonce: String, saved: DocumentReviewSavedReview? = null) =
        ChangesetWritePlan.from(call("write", "document" to document.json(), "contents" to contents.documentBase64(), "nonce" to nonce, "saved" to saved?.json()).getJSONObject("write"))
    fun load(document: DocumentReviewIdentity) =
        DocumentReviewReadPlan.from(call("load", "identity" to document.json()).getJSONObject("read"))
    fun decodeLoad(stdout: ByteArray, exitCode: Int, document: DocumentReviewIdentity) =
        DocumentReviewLoadResult.from(call("decodeLoad", "stdout" to stdout.documentBase64(), "exitCode" to exitCode, "identity" to document.json()).getJSONObject("loadResult"))
    fun snapshot(saved: DocumentReviewSavedReview) =
        DocumentReviewReadPlan.from(call("snapshot", "saved" to saved.json()).getJSONObject("read"))
    fun decodeSnapshot(stdout: ByteArray, exitCode: Int, saved: DocumentReviewSavedReview): ByteArray =
        Base64.getDecoder().decode(call("decodeSnapshot", "stdout" to stdout.documentBase64(), "exitCode" to exitCode, "saved" to saved.json()).getString("contents"))
    fun receipt(stdout: ByteArray, exitCode: Int, filename: String): String =
        call("receipt", "stdout" to stdout.documentBase64(), "exitCode" to exitCode, "filename" to filename).getString("path")
    fun pointer(path: String): String = call("pointer", "pointerPath" to path).getString("message")
    fun pageMessage(bytes: ByteArray, expectedRequestID: String) =
        DocumentPageMessage.from(call("pageMessage", "pageBytes" to bytes.documentBase64(), "requestID" to expectedRequestID).getJSONObject("pageMessage"))
    fun pageAnchor(message: DocumentPageMessage, document: DocumentReviewIdentity, contents: ByteArray? = null) =
        ChangesetAnchor.from(call("pageAnchor", "pageMessage" to message.json(), "identity" to document.json(), "contents" to contents?.documentBase64()).getJSONObject("anchor"))
    fun pins(comments: List<ChangesetComment>) = DocumentPagePins.from(call("pins", "comments" to JSONArray(comments.map { it.json() })).getJSONObject("pins"))
    internal fun exchange(request: JSONObject): JSONObject {
        NativeLibraries.ensureLoaded()
        val bytes = request.toString().encodeToByteArray()
        val result = JSONObject(NativeDocumentReviewBindings.exchange(bytes.toDirectBuffer(), bytes.size))
        require(result.getInt("version") == VERSION)
        return result
    }
    private fun call(operation: String, vararg fields: Pair<String, Any?>) = exchange(
        JSONObject().put("version", VERSION).put("operation", operation).also { j -> fields.forEach { (key, value) -> j.put(key, value) } },
    )
}
internal object NativeDocumentReviewBindings { external fun exchange(request: ByteBuffer, count: Int): String }
private fun ByteArray.documentBase64(): String = Base64.getEncoder().encodeToString(this)
private fun <T> JSONObject.documentObjects(key: String, read: (JSONObject) -> T): List<T> = getJSONArray(key).let { a -> List(a.length()) { read(a.getJSONObject(it)) } }
