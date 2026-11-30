package com.bambouville.tessera.core.bridge

import java.nio.ByteBuffer
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

/** Exact Git bytes. text is display-only; paths/anchors always use bytes. */
class ChangesetBytes(bytes: ByteArray, private val wirePreview: String? = null) {
    private val value = bytes.copyOf()
    constructor(text: String) : this(text.encodeToByteArray())
    val bytes: ByteArray get() = value.copyOf()
    val text: String get() = value.toString(Charsets.UTF_8)
    val preview: String get() = wirePreview ?: buildString {
        text.codePoints().limit(1024).forEach { code -> appendCodePoint(if (code < 32 && code !in listOf(9, 10, 13)) 0xfffd else code) }
    }
    internal fun json() = JSONObject().put("bytes", Base64.getEncoder().encodeToString(value)).put("preview", preview)
    override fun equals(other: Any?) = other is ChangesetBytes && value.contentEquals(other.value)
    override fun hashCode() = value.contentHashCode()
    companion object { internal fun from(j: JSONObject) = ChangesetBytes(Base64.getDecoder().decode(j.getString("bytes")), if (j.isNull("preview")) null else j.getString("preview")) }
}

// These value codecs mirror Codable. Decisions and parsing remain in Swift.
data class ChangesetCommandRequest(
    val operation: String,
    val directory: ChangesetBytes,
    val path: ChangesetBytes? = null,
    val originalPath: ChangesetBytes? = null,
    val revision: String? = null,
    val base: String? = null,
    val context: Int? = null,
    val maximumBytes: Int? = null,
    val side: String? = null,
    val paths: List<ChangesetBytes>? = null,
    val originalPaths: List<ChangesetBytes?>? = null,
    val checked: Boolean? = null,
    val offset: Long? = null,
    val prefixChecksum: Long? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("checked", checked)
        .put("offset", offset)
        .put("prefixChecksum", prefixChecksum)
        .put("paths", paths?.let { JSONArray(it.map { p -> p.json() }) })
        .put("originalPaths", originalPaths?.let { JSONArray(it.map { p -> p?.json() ?: JSONObject.NULL }) })
        .put("operation", operation)
        .put("directory", directory.json())
        .put("path", path?.let { it.json() })
        .put("originalPath", originalPath?.let { it.json() })
        .put("revision", revision?.let { it })
        .put("base", base?.let { it })
        .put("context", context?.let { it })
        .put("maximumBytes", maximumBytes?.let { it })
        .put("side", side?.let { it })
    companion object {
        internal fun from(j: JSONObject) = ChangesetCommandRequest(
            prefixChecksum = if (j.isNull("prefixChecksum")) null else j.getLong("prefixChecksum"),
            checked = if (j.isNull("checked")) null else j.getBoolean("checked"),
            offset = if (j.isNull("offset")) null else j.getLong("offset"),
            paths = if (j.isNull("paths")) null else j.objects("paths", ChangesetBytes::from),
            originalPaths = if (j.isNull("originalPaths")) null else j.getJSONArray("originalPaths").let { a -> List(a.length()) { i -> if (a.isNull(i)) null else ChangesetBytes.from(a.getJSONObject(i)) } },
            operation = j.getString("operation"),
            directory = ChangesetBytes.from(j.getJSONObject("directory")),
            path = if (j.isNull("path")) null else ChangesetBytes.from(j.getJSONObject("path")),
            originalPath = if (j.isNull("originalPath")) null else ChangesetBytes.from(j.getJSONObject("originalPath")),
            revision = if (j.isNull("revision")) null else j.getString("revision"),
            base = if (j.isNull("base")) null else j.getString("base"),
            context = if (j.isNull("context")) null else j.getInt("context"),
            maximumBytes = if (j.isNull("maximumBytes")) null else j.getInt("maximumBytes"),
            side = if (j.isNull("side")) null else j.getString("side"),
        )
    }
}

/** One bounded patch page plus untruncated evidence. Failed/missing frames
 * require a full-probe fallback. Byte arrays are exact fingerprint-op output. */
data class ChangesetCheckedDiff(
    val mode: String, val offset: Long, val head: String?, val headAfter: String?,
    val before: ByteArray, val after: ByteArray,
    val originalBefore: ByteArray?, val originalAfter: ByteArray?,
    val statusBefore: ByteArray, val statusAfter: ByteArray,
    val patch: ByteArray, val patchCapped: Boolean, val nextHunkOffset: Long?,
    val prefixChecksum: Long? = null,
) {
    internal fun json() = JSONObject().put("mode", mode).put("offset", offset).put("prefixChecksum", prefixChecksum)
        .put("head", head).put("headAfter", headAfter)
        .put("before", before.b64()).put("after", after.b64())
        .put("originalBefore", originalBefore?.b64()).put("originalAfter", originalAfter?.b64())
        .put("statusBefore", statusBefore.b64()).put("statusAfter", statusAfter.b64())
        .put("patch", patch.b64()).put("patchCapped", patchCapped).put("nextHunkOffset", nextHunkOffset)
    companion object {
        internal fun from(j: JSONObject) = ChangesetCheckedDiff(
            j.getString("mode"), j.getLong("offset"), j.nullableString("head"), j.nullableString("headAfter"),
            j.rawBytes("before"), j.rawBytes("after"), j.nullableBytes("originalBefore"), j.nullableBytes("originalAfter"),
            j.rawBytes("statusBefore"), j.rawBytes("statusAfter"), j.rawBytes("patch"), j.getBoolean("patchCapped"),
            if (j.isNull("nextHunkOffset")) null else j.getLong("nextHunkOffset"),
            if (j.isNull("prefixChecksum")) null else j.getLong("prefixChecksum"))
    }
}

/** Snapshot-bound state; no prior rows cross JNI. */
data class ChangesetHunkContinuation(
    val offset: Long, val hunkIndex: Int, val header: ChangesetBytes,
    val oldLine: Long, val newLine: Long, val lineIndex: Int,
    val prefixChecksum: Long? = null,
) {
    internal fun json() = JSONObject().put("offset", offset).put("hunkIndex", hunkIndex)
        .put("header", header.json()).put("oldLine", oldLine).put("newLine", newLine).put("lineIndex", lineIndex).put("prefixChecksum", prefixChecksum)
    companion object {
        internal fun from(j: JSONObject) = ChangesetHunkContinuation(j.getLong("offset"), j.getInt("hunkIndex"),
            ChangesetBytes.from(j.getJSONObject("header")), j.getLong("oldLine"), j.getLong("newLine"), j.getInt("lineIndex"),
            if (j.isNull("prefixChecksum")) null else j.getLong("prefixChecksum"))
    }
}

/** Resume using nextOffset, nextHunkIndex, metadata and continuation.
 * When continuesHunk is true, append the first segment's lines to the prior
 * hunk. requiresLargerWindow means no line/header can progress at this cap. */
data class ChangesetDiffPage(
    val file: ChangesetFile, val nextOffset: Long?, val nextHunkIndex: Int,
    val incompleteHunk: Boolean, val requiresLargerWindow: Boolean,
    val continuation: ChangesetHunkContinuation? = null, val continuesHunk: Boolean = false,
    val failure: String? = null,
) {
    /** Only metadata crosses JNI with the next page, never previous rows. */
    val metadata: ChangesetFile get() = file.copy(hunks = emptyList())
    companion object {
        internal fun from(j: JSONObject) = ChangesetDiffPage(ChangesetFile.from(j.getJSONObject("file")),
            if (j.isNull("nextOffset")) null else j.getLong("nextOffset"), j.getInt("nextHunkIndex"),
            j.getBoolean("incompleteHunk"), j.getBoolean("requiresLargerWindow"),
            if (j.isNull("continuation")) null else ChangesetHunkContinuation.from(j.getJSONObject("continuation")),
            j.getBoolean("continuesHunk"), j.nullableString("failure"))
    }
}

data class ChangesetPathFingerprint(val path: ChangesetBytes, val bytes: ByteArray) {
    companion object {
        internal fun from(j: JSONObject) = ChangesetPathFingerprint(ChangesetBytes.from(j.getJSONObject("path")), Base64.getDecoder().decode(j.getString("bytes")))
    }
}

data class ChangesetHostCommand(
    val shell: String,
    val maximumBytes: Int,
    val maximumWireBytes: Int,
    val readOnly: Boolean,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("shell", shell)
        .put("maximumBytes", maximumBytes)
        .put("maximumWireBytes", maximumWireBytes)
        .put("readOnly", readOnly)
    companion object {
        internal fun from(j: JSONObject) = ChangesetHostCommand(
            shell = j.getString("shell"),
            maximumBytes = j.getInt("maximumBytes"),
            maximumWireBytes = j.getInt("maximumWireBytes"),
            readOnly = j.getBoolean("readOnly"),
        )
    }
}

data class ChangesetCommandOutput(
    val bytes: ByteArray,
    val capped: Boolean,
    val exitCode: Int? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("bytes", Base64.getEncoder().encodeToString(bytes))
        .put("capped", capped)
        .put("exitCode", exitCode?.let { it })
    val complete: Boolean get() = !capped && exitCode == 0
    companion object {
        internal fun from(j: JSONObject) = ChangesetCommandOutput(
            bytes = Base64.getDecoder().decode(j.getString("bytes")),
            capped = j.getBoolean("capped"),
            exitCode = if (j.isNull("exitCode")) null else j.getInt("exitCode"),
        )
    }
}

data class ChangesetStatusEntry(
    val kind: String,
    val xy: String,
    val submodule: String,
    val path: ChangesetBytes,
    val originalPath: ChangesetBytes? = null,
    val fields: List<String> = emptyList(),
) {
    internal fun json(): JSONObject = JSONObject()
        .put("kind", kind)
        .put("xy", xy)
        .put("submodule", submodule)
        .put("path", path.json())
        .put("originalPath", originalPath?.let { it.json() })
        .put("fields", JSONArray(fields.map { it }))
    companion object {
        internal fun from(j: JSONObject) = ChangesetStatusEntry(
            kind = j.getString("kind"),
            xy = j.getString("xy"),
            submodule = j.getString("submodule"),
            path = ChangesetBytes.from(j.getJSONObject("path")),
            originalPath = if (j.isNull("originalPath")) null else ChangesetBytes.from(j.getJSONObject("originalPath")),
            fields = j.getJSONArray("fields").let { a -> List(a.length()) { i -> a.getString(i) } },
        )
    }
}

data class ChangesetStatus(
    val headers: Map<String, String> = emptyMap(),
    val entries: List<ChangesetStatusEntry> = emptyList(),
    val complete: Boolean = true,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("headers", JSONObject(headers))
        .put("entries", JSONArray(entries.map { it.json() }))
        .put("complete", complete)
    companion object {
        internal fun from(j: JSONObject) = ChangesetStatus(
            headers = j.getJSONObject("headers").let { o -> o.keys().asSequence().associateWith { o.getString(it) } },
            entries = j.getJSONArray("entries").let { a -> List(a.length()) { i -> ChangesetStatusEntry.from(a.getJSONObject(i)) } },
            complete = j.getBoolean("complete"),
        )
    }
}

data class ChangesetNumstat(
    val path: ChangesetBytes,
    val originalPath: ChangesetBytes? = null,
    val additions: Long? = null,
    val deletions: Long? = null,
    val binary: Boolean = false,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("path", path.json())
        .put("originalPath", originalPath?.let { it.json() })
        .put("additions", additions?.let { it })
        .put("deletions", deletions?.let { it })
        .put("binary", binary)
    companion object {
        internal fun from(j: JSONObject) = ChangesetNumstat(
            path = ChangesetBytes.from(j.getJSONObject("path")),
            originalPath = if (j.isNull("originalPath")) null else ChangesetBytes.from(j.getJSONObject("originalPath")),
            additions = if (j.isNull("additions")) null else j.getLong("additions"),
            deletions = if (j.isNull("deletions")) null else j.getLong("deletions"),
            binary = j.getBoolean("binary"),
        )
    }
}

data class ChangesetWorktree(
    val path: ChangesetBytes,
    val head: String? = null,
    val branch: String? = null,
    val detached: Boolean = false,
    val bare: Boolean = false,
    val locked: String? = null,
    val prunable: String? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("path", path.json())
        .put("head", head?.let { it })
        .put("branch", branch?.let { it })
        .put("detached", detached)
        .put("bare", bare)
        .put("locked", locked?.let { it })
        .put("prunable", prunable?.let { it })
    companion object {
        internal fun from(j: JSONObject) = ChangesetWorktree(
            path = ChangesetBytes.from(j.getJSONObject("path")),
            head = if (j.isNull("head")) null else j.getString("head"),
            branch = if (j.isNull("branch")) null else j.getString("branch"),
            detached = j.getBoolean("detached"),
            bare = j.getBoolean("bare"),
            locked = if (j.isNull("locked")) null else j.getString("locked"),
            prunable = if (j.isNull("prunable")) null else j.getString("prunable"),
        )
    }
}

data class ChangesetBranch(
    val ref: String,
    val `object`: String,
    val symbolicTarget: String? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("ref", ref)
        .put("object", `object`)
        .put("symbolicTarget", symbolicTarget?.let { it })
    companion object {
        internal fun from(j: JSONObject) = ChangesetBranch(
            ref = j.getString("ref"),
            `object` = j.getString("object"),
            symbolicTarget = if (j.isNull("symbolicTarget")) null else j.getString("symbolicTarget"),
        )
    }
}

data class ChangesetRepository(
    val worktree: ChangesetBytes,
    val gitDirectory: ChangesetBytes,
    val commonDirectory: ChangesetBytes,
    val branch: String,
    val head: String? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("worktree", worktree.json())
        .put("gitDirectory", gitDirectory.json())
        .put("commonDirectory", commonDirectory.json())
        .put("branch", branch)
        .put("head", head?.let { it })
    companion object {
        internal fun from(j: JSONObject) = ChangesetRepository(
            worktree = ChangesetBytes.from(j.getJSONObject("worktree")),
            gitDirectory = ChangesetBytes.from(j.getJSONObject("gitDirectory")),
            commonDirectory = ChangesetBytes.from(j.getJSONObject("commonDirectory")),
            branch = j.getString("branch"),
            head = if (j.isNull("head")) null else j.getString("head"),
        )
    }
}

data class ChangesetLine(
    val id: String,
    val kind: String,
    val oldLine: Long? = null,
    val newLine: Long? = null,
    val content: ChangesetBytes,
    val hasNewline: Boolean = true,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("id", id)
        .put("kind", kind)
        .put("oldLine", oldLine?.let { it })
        .put("newLine", newLine?.let { it })
        .put("content", content.json())
        .put("hasNewline", hasNewline)
    companion object {
        internal fun from(j: JSONObject) = ChangesetLine(
            id = j.getString("id"),
            kind = j.getString("kind"),
            oldLine = if (j.isNull("oldLine")) null else j.getLong("oldLine"),
            newLine = if (j.isNull("newLine")) null else j.getLong("newLine"),
            content = ChangesetBytes.from(j.getJSONObject("content")),
            hasNewline = j.getBoolean("hasNewline"),
        )
    }
}

data class ChangesetHunk(
    val id: String,
    val header: ChangesetBytes,
    val oldStart: Long,
    val oldCount: Long,
    val newStart: Long,
    val newCount: Long,
    val lines: List<ChangesetLine>,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("id", id)
        .put("header", header.json())
        .put("oldStart", oldStart)
        .put("oldCount", oldCount)
        .put("newStart", newStart)
        .put("newCount", newCount)
        .put("lines", JSONArray(lines.map { it.json() }))
    companion object {
        internal fun from(j: JSONObject) = ChangesetHunk(
            id = j.getString("id"),
            header = ChangesetBytes.from(j.getJSONObject("header")),
            oldStart = j.getLong("oldStart"),
            oldCount = j.getLong("oldCount"),
            newStart = j.getLong("newStart"),
            newCount = j.getLong("newCount"),
            lines = j.getJSONArray("lines").let { a -> List(a.length()) { i -> ChangesetLine.from(a.getJSONObject(i)) } },
        )
    }
}

data class ChangesetFile(
    val id: String,
    val oldPath: ChangesetBytes? = null,
    val newPath: ChangesetBytes? = null,
    val headers: List<ChangesetBytes> = emptyList(),
    val hunks: List<ChangesetHunk> = emptyList(),
    val binary: Boolean = false,
    val complete: Boolean = true,
    val nextPrefixChecksum: Long? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("id", id)
        .put("oldPath", oldPath?.let { it.json() })
        .put("newPath", newPath?.let { it.json() })
        .put("headers", JSONArray(headers.map { it.json() }))
        .put("hunks", JSONArray(hunks.map { it.json() }))
        .put("binary", binary)
        .put("complete", complete)
        .put("nextPrefixChecksum", nextPrefixChecksum)
    val path: ChangesetBytes get() = newPath ?: oldPath ?: ChangesetBytes("")
    companion object {
        internal fun from(j: JSONObject) = ChangesetFile(
            nextPrefixChecksum = if (j.isNull("nextPrefixChecksum")) null else j.getLong("nextPrefixChecksum"),
            id = j.getString("id"),
            oldPath = if (j.isNull("oldPath")) null else ChangesetBytes.from(j.getJSONObject("oldPath")),
            newPath = if (j.isNull("newPath")) null else ChangesetBytes.from(j.getJSONObject("newPath")),
            headers = j.getJSONArray("headers").let { a -> List(a.length()) { i -> ChangesetBytes.from(a.getJSONObject(i)) } },
            hunks = j.getJSONArray("hunks").let { a -> List(a.length()) { i -> ChangesetHunk.from(a.getJSONObject(i)) } },
            binary = j.getBoolean("binary"),
            complete = j.getBoolean("complete"),
        )
    }
}

data class ChangesetDiff(
    val files: List<ChangesetFile>,
    val complete: Boolean,
    val capped: Boolean = false,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("files", JSONArray(files.map { it.json() }))
        .put("complete", complete)
        .put("capped", capped)
    companion object {
        internal fun from(j: JSONObject) = ChangesetDiff(
            files = j.getJSONArray("files").let { a -> List(a.length()) { i -> ChangesetFile.from(a.getJSONObject(i)) } },
            complete = j.getBoolean("complete"),
            capped = j.getBoolean("capped"),
        )
    }
}

data class ChangesetPairedRow(
    val old: ChangesetLine? = null,
    val new: ChangesetLine? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("old", old?.let { it.json() })
        .put("new", new?.let { it.json() })
    companion object {
        internal fun from(j: JSONObject) = ChangesetPairedRow(
            old = if (j.isNull("old")) null else ChangesetLine.from(j.getJSONObject("old")),
            new = if (j.isNull("new")) null else ChangesetLine.from(j.getJSONObject("new")),
        )
    }
}

data class ChangesetStreamRow(
    val hunkID: String? = null,
    val header: ChangesetBytes? = null,
    val line: ChangesetLine? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("hunkID", hunkID?.let { it })
        .put("header", header?.let { it.json() })
        .put("line", line?.let { it.json() })
    companion object {
        internal fun from(j: JSONObject) = ChangesetStreamRow(
            hunkID = if (j.isNull("hunkID")) null else j.getString("hunkID"),
            header = if (j.isNull("header")) null else ChangesetBytes.from(j.getJSONObject("header")),
            line = if (j.isNull("line")) null else ChangesetLine.from(j.getJSONObject("line")),
        )
    }
}

data class ChangesetLineStream(
    val rows: List<ChangesetStreamRow>,
    val complete: Boolean,
    val capped: Boolean,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("rows", JSONArray(rows.map { it.json() }))
        .put("complete", complete)
        .put("capped", capped)
    companion object {
        internal fun from(j: JSONObject) = ChangesetLineStream(
            rows = j.getJSONArray("rows").let { a -> List(a.length()) { i -> ChangesetStreamRow.from(a.getJSONObject(i)) } },
            complete = j.getBoolean("complete"),
            capped = j.getBoolean("capped"),
        )
    }
}

data class ChangesetTarget(
    val fileID: String,
    val hunkID: String? = null,
    val lineID: String? = null,
    val fileIndex: Int,
    val changeIndex: Int,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("fileID", fileID)
        .put("hunkID", hunkID?.let { it })
        .put("lineID", lineID?.let { it })
        .put("fileIndex", fileIndex)
        .put("changeIndex", changeIndex)
    companion object {
        internal fun from(j: JSONObject) = ChangesetTarget(
            fileID = j.getString("fileID"),
            hunkID = if (j.isNull("hunkID")) null else j.getString("hunkID"),
            lineID = if (j.isNull("lineID")) null else j.getString("lineID"),
            fileIndex = j.getInt("fileIndex"),
            changeIndex = j.getInt("changeIndex"),
        )
    }
}

data class ChangesetAnchor(
    val resourceKind: String = "git",
    val path: ChangesetBytes,
    val side: String? = null,
    val startLine: Long,
    val endLine: Long,
    val quotedLines: List<ChangesetBytes>,
    val hunkHeader: ChangesetBytes? = null,
    val contextBefore: List<ChangesetBytes> = emptyList(),
    val contextAfter: List<ChangesetBytes> = emptyList(),
    val document: DocumentAnchorDetails? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("resourceKind", resourceKind)
        .put("path", path.json())
        .put("side", side?.let { it })
        .put("startLine", startLine)
        .put("endLine", endLine)
        .put("quotedLines", JSONArray(quotedLines.map { it.json() }))
        .put("hunkHeader", hunkHeader?.let { it.json() })
        .put("contextBefore", JSONArray(contextBefore.map { it.json() }))
        .put("contextAfter", JSONArray(contextAfter.map { it.json() }))
        .put("document", document?.json())
    companion object {
        internal fun from(j: JSONObject) = ChangesetAnchor(
            resourceKind = j.getString("resourceKind"),
            path = ChangesetBytes.from(j.getJSONObject("path")),
            side = if (j.isNull("side")) null else j.getString("side"),
            startLine = j.getLong("startLine"),
            endLine = j.getLong("endLine"),
            quotedLines = j.getJSONArray("quotedLines").let { a -> List(a.length()) { i -> ChangesetBytes.from(a.getJSONObject(i)) } },
            hunkHeader = if (j.isNull("hunkHeader")) null else ChangesetBytes.from(j.getJSONObject("hunkHeader")),
            contextBefore = j.getJSONArray("contextBefore").let { a -> List(a.length()) { i -> ChangesetBytes.from(a.getJSONObject(i)) } },
            contextAfter = j.getJSONArray("contextAfter").let { a -> List(a.length()) { i -> ChangesetBytes.from(a.getJSONObject(i)) } },
            document = if (j.isNull("document")) null else DocumentAnchorDetails.from(j.getJSONObject("document")),
        )
    }
}

data class ChangesetComment(
    val id: String,
    val anchor: ChangesetAnchor,
    val text: String,
    val sentAt: String? = null,
    val placement: String? = null,
    val firstSavedAt: String? = null,
    val recipient: String? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("id", id)
        .put("anchor", anchor.json())
        .put("text", text)
        .put("sentAt", sentAt)
        .put("placement", placement)
        .put("firstSavedAt", firstSavedAt)
        .put("recipient", recipient)
    companion object {
        internal fun from(j: JSONObject) = ChangesetComment(
            id = j.getString("id"),
            anchor = ChangesetAnchor.from(j.getJSONObject("anchor")),
            text = j.getString("text"),
            sentAt = if (j.isNull("sentAt")) null else j.getString("sentAt"),
            placement = if (j.isNull("placement")) null else j.getString("placement"),
            firstSavedAt = if (j.isNull("firstSavedAt")) null else j.getString("firstSavedAt"),
            recipient = if (j.isNull("recipient")) null else j.getString("recipient"),
        )
    }
}

data class ChangesetAnchorResult(
    val state: String,
    val anchor: ChangesetAnchor,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("state", state)
        .put("anchor", anchor.json())
    companion object {
        internal fun from(j: JSONObject) = ChangesetAnchorResult(
            state = j.getString("state"),
            anchor = ChangesetAnchor.from(j.getJSONObject("anchor")),
        )
    }
}

data class ChangesetDocument(
    val kind: String = "tessera.changeset-review",
    val version: Int = 1,
    val workingTree: ChangesetBytes,
    val branch: String,
    val headCommit: String? = null,
    val compareBase: String? = null,
    val compareBranch: String? = null,
    val compareTip: String? = null,
    val compareSwapped: Boolean? = null,
    val createdAt: String,
    val comments: List<ChangesetComment> = emptyList(),
    val overallComment: String = "",
) {
    internal fun json(): JSONObject = JSONObject()
        .put("kind", kind)
        .put("version", version)
        .put("workingTree", workingTree.json())
        .put("branch", branch)
        .put("headCommit", headCommit?.let { it })
        .put("compareBase", compareBase?.let { it })
        .put("compareBranch", compareBranch?.let { it })
        .put("compareTip", compareTip)
        .put("compareSwapped", compareSwapped)
        .put("createdAt", createdAt)
        .put("comments", JSONArray(comments.map { it.json() }))
        .put("overallComment", overallComment)
    companion object {
        internal fun from(j: JSONObject) = ChangesetDocument(
            kind = j.getString("kind"),
            version = j.getInt("version"),
            workingTree = ChangesetBytes.from(j.getJSONObject("workingTree")),
            branch = j.getString("branch"),
            headCommit = if (j.isNull("headCommit")) null else j.getString("headCommit"),
            compareBase = if (j.isNull("compareBase")) null else j.getString("compareBase"),
            compareBranch = if (j.isNull("compareBranch")) null else j.getString("compareBranch"),
            compareTip = if (j.isNull("compareTip")) null else j.getString("compareTip"),
            compareSwapped = if (j.isNull("compareSwapped")) null else j.getBoolean("compareSwapped"),
            createdAt = j.getString("createdAt"),
            comments = j.getJSONArray("comments").let { a -> List(a.length()) { i -> ChangesetComment.from(a.getJSONObject(i)) } },
            overallComment = j.getString("overallComment"),
        )
    }
}

data class ChangesetPreview(val text: String?, val failure: String?) {
    companion object {
        internal fun from(j: JSONObject) = ChangesetPreview(
            if (j.isNull("text")) null else j.getString("text"),
            if (j.isNull("failure")) null else j.getString("failure"))
    }
}

data class ChangesetWritePlan(
    val shell: String,
    val filename: String,
    val pointerPrefix: String,
    val stdin: ByteArray? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("shell", shell)
        .put("filename", filename)
        .put("pointerPrefix", pointerPrefix)
        .put("stdin", stdin?.let { Base64.getEncoder().encodeToString(it) })
    companion object {
        internal fun from(j: JSONObject) = ChangesetWritePlan(
            shell = j.getString("shell"),
            filename = j.getString("filename"),
            pointerPrefix = j.getString("pointerPrefix"),
            stdin = if (j.isNull("stdin")) null else Base64.getDecoder().decode(j.getString("stdin")),
        )
    }
}

data class ChangesetAgent(
    val id: String,
    val host: String,
    val cwd: ChangesetBytes? = null,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("id", id)
        .put("host", host)
        .put("cwd", cwd?.let { it.json() })
    companion object {
        internal fun from(j: JSONObject) = ChangesetAgent(
            id = j.getString("id"),
            host = j.getString("host"),
            cwd = if (j.isNull("cwd")) null else ChangesetBytes.from(j.getJSONObject("cwd")),
        )
    }
}

data class ChangesetAgentGroups(
    val workingTree: List<ChangesetAgent> = emptyList(),
    val repository: List<ChangesetAgent> = emptyList(),
    val host: List<ChangesetAgent> = emptyList(),
) {
    internal fun json(): JSONObject = JSONObject()
        .put("workingTree", JSONArray(workingTree.map { it.json() }))
        .put("repository", JSONArray(repository.map { it.json() }))
        .put("host", JSONArray(host.map { it.json() }))
    companion object {
        internal fun from(j: JSONObject) = ChangesetAgentGroups(
            workingTree = j.getJSONArray("workingTree").let { a -> List(a.length()) { i -> ChangesetAgent.from(a.getJSONObject(i)) } },
            repository = j.getJSONArray("repository").let { a -> List(a.length()) { i -> ChangesetAgent.from(a.getJSONObject(i)) } },
            host = j.getJSONArray("host").let { a -> List(a.length()) { i -> ChangesetAgent.from(a.getJSONObject(i)) } },
        )
    }
}

data class ChangesetFileFingerprint(
    val path: ChangesetBytes,
    val signature: String,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("path", path.json())
        .put("signature", signature)
    companion object {
        internal fun from(j: JSONObject) = ChangesetFileFingerprint(
            path = ChangesetBytes.from(j.getJSONObject("path")),
            signature = j.getString("signature"),
        )
    }
}

data class ChangesetFingerprint(
    val scope: String,
    val metadata: String,
    val files: List<ChangesetFileFingerprint>,
    val complete: Boolean = true,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("scope", scope)
        .put("metadata", metadata)
        .put("files", JSONArray(files.map { it.json() }))
        .put("complete", complete)
    companion object {
        internal fun from(j: JSONObject) = ChangesetFingerprint(
            scope = j.getString("scope"),
            metadata = j.getString("metadata"),
            files = j.getJSONArray("files").let { a -> List(a.length()) { i -> ChangesetFileFingerprint.from(a.getJSONObject(i)) } },
            complete = j.getBoolean("complete"),
        )
    }
}

data class ChangesetRefreshState(
    val fingerprint: ChangesetFingerprint? = null,
    val nextPollMillis: Long = 0L,
    val failures: Int = 0,
    val wasVisible: Boolean = false,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("fingerprint", fingerprint?.let { it.json() })
        .put("nextPollMillis", nextPollMillis)
        .put("failures", failures)
        .put("wasVisible", wasVisible)
    companion object {
        internal fun from(j: JSONObject) = ChangesetRefreshState(
            fingerprint = if (j.isNull("fingerprint")) null else ChangesetFingerprint.from(j.getJSONObject("fingerprint")),
            nextPollMillis = j.getLong("nextPollMillis"),
            failures = j.getInt("failures"),
            wasVisible = j.getBoolean("wasVisible"),
        )
    }
}

data class ChangesetRefreshDecision(
    val state: ChangesetRefreshState,
    val probeMetadata: Boolean,
    val probeContents: Boolean,
    val fetchPaths: List<ChangesetBytes>,
    val removedPaths: List<ChangesetBytes>,
    val retry: Boolean,
    val delayMillis: Long,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("state", state.json())
        .put("probeMetadata", probeMetadata)
        .put("probeContents", probeContents)
        .put("fetchPaths", JSONArray(fetchPaths.map { it.json() }))
        .put("removedPaths", JSONArray(removedPaths.map { it.json() }))
        .put("retry", retry)
        .put("delayMillis", delayMillis)
    companion object {
        internal fun from(j: JSONObject) = ChangesetRefreshDecision(
            state = ChangesetRefreshState.from(j.getJSONObject("state")),
            probeMetadata = j.getBoolean("probeMetadata"),
            probeContents = j.getBoolean("probeContents"),
            fetchPaths = j.getJSONArray("fetchPaths").let { a -> List(a.length()) { i -> ChangesetBytes.from(a.getJSONObject(i)) } },
            removedPaths = j.getJSONArray("removedPaths").let { a -> List(a.length()) { i -> ChangesetBytes.from(a.getJSONObject(i)) } },
            retry = j.getBoolean("retry"),
            delayMillis = j.getLong("delayMillis"),
        )
    }
}

data class ChangesetFileSummary(
    val id: String, val path: ChangesetBytes, val originalPath: ChangesetBytes?,
    val change: String, val submodule: String?, val additions: Long?, val deletions: Long?, val binary: Boolean,
) {
    companion object {
        internal fun from(j: JSONObject) = ChangesetFileSummary(j.getString("id"), ChangesetBytes.from(j.getJSONObject("path")),
            if (j.isNull("originalPath")) null else ChangesetBytes.from(j.getJSONObject("originalPath")), j.getString("change"),
            if (j.isNull("submodule")) null else j.getString("submodule"), if (j.isNull("additions")) null else j.getLong("additions"),
            if (j.isNull("deletions")) null else j.getLong("deletions"), j.getBoolean("binary"))
    }
}
data class ChangesetFileList(val files: List<ChangesetFileSummary>, val clean: Boolean, val complete: Boolean, val canCompare: Boolean) {
    companion object { internal fun from(j: JSONObject) = ChangesetFileList(j.objects("files", ChangesetFileSummary::from), j.getBoolean("clean"), j.getBoolean("complete"), j.getBoolean("canCompare")) }
}

data class ChangesetComparisonRange(val base: String, val tip: String)

/** One status/numstat list page (TESSERA_LIST_PAGE_V1), decoded by the core.
 * totalEntries is reported on the first page only. */
data class ChangesetListPage(
    val operation: String,
    val offset: Long,
    val totalBytes: Long,
    val totalEntries: Long?,
    val prefixChecksum: Long,
    val bytes: ByteArray,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("operation", operation).put("offset", offset).put("totalBytes", totalBytes)
        .put("totalEntries", totalEntries).put("prefixChecksum", prefixChecksum).put("bytes", bytes.b64())
    override fun equals(other: Any?) = other is ChangesetListPage && operation == other.operation && offset == other.offset &&
        totalBytes == other.totalBytes && totalEntries == other.totalEntries && prefixChecksum == other.prefixChecksum && bytes.contentEquals(other.bytes)
    override fun hashCode() = listOf(operation, offset, totalBytes, totalEntries, prefixChecksum, bytes.contentHashCode()).hashCode()
    companion object {
        internal fun from(j: JSONObject) = ChangesetListPage(j.getString("operation"), j.getLong("offset"), j.getLong("totalBytes"),
            if (j.isNull("totalEntries")) null else j.getLong("totalEntries"), j.getLong("prefixChecksum"), j.rawBytes("bytes"))
    }
}

/** A decoded page, or the producer's exit status when the host printed
 * `TESSERA_LIST_EXIT:<code>` instead of a frame. */
data class ChangesetListPageResult(val page: ChangesetListPage?, val exitCode: Int?)

/** ReviewListAssembly without its accumulated bytes: the caller keeps the
 * consumed slices (each ends on a whole record) and passes only this state. */
data class ChangesetListAssembly(
    val operation: String,
    val maximumEntries: Int,
    val nextOffset: Long = 0,
    val checksum: Long = 1,
    val entries: Int = 0,
    val totalEntries: Long = 0,
    val complete: Boolean = false,
    val restarts: Int = 0,
) {
    /** Entries past the cap; honest only once complete. */
    val omittedEntries: Int get() = if (complete) maxOf(0L, totalEntries - entries).coerceAtMost(Int.MAX_VALUE.toLong()).toInt() else 0
    internal fun json(): JSONObject = JSONObject()
        .put("operation", operation).put("maximumEntries", maximumEntries).put("bytes", "")
        .put("nextOffset", nextOffset).put("checksum", checksum).put("entries", entries)
        .put("totalEntries", totalEntries).put("complete", complete).put("restarts", restarts)
    companion object {
        internal fun from(j: JSONObject) = ChangesetListAssembly(j.getString("operation"), j.getInt("maximumEntries"),
            j.getLong("nextOffset"), j.getLong("checksum"), j.getInt("entries"), j.getLong("totalEntries"),
            j.getBoolean("complete"), j.getInt("restarts"))
    }
}

enum class ChangesetListStep { Next, Restarted, Done }

/** consumed: the whole records this page added (empty after a restart). */
class ChangesetListAppend(val assembly: ChangesetListAssembly, val step: ChangesetListStep, val consumed: ByteArray, val omittedEntries: Int)

/** Shared host conditions; each app words the message with the host name. */
enum class ChangesetHostProblem(internal val wire: String) {
    GitMissing("gitMissing"), GitTooOld("gitTooOld"), TimedOut("timedOut");
    companion object { internal fun from(wire: String) = entries.firstOrNull { it.wire == wire } }
}

data class ChangesetGitVersion(val version: String, val tooOld: Boolean)

/** One per-file signature input for fileFingerprints. */
class ChangesetFileFingerprintInput(val path: ChangesetBytes, val status: ByteArray, val numstat: ByteArray, val contentHash: ByteArray) {
    internal fun json(): JSONObject = JSONObject().put("path", path.json()).put("statusBytes", status.b64())
        .put("numstatBytes", numstat.b64()).put("contentHash", contentHash.b64())
    internal val weight: Int get() = 256 + 3 * path.bytes.size + 2 * (status.size + numstat.size + contentHash.size)
}

/** v1 pure shared runtime. No Agent Center, SSH connection, timers or UI ownership. */
object SharedChangesetReview {
    const val VERSION = 1
    const val MAXIMUM_BYTES = 98304
    const val MAXIMUM_PATHS = 32
    const val MAXIMUM_COMMAND_BYTES = 122880
    /** Fingerprint/untracked-numstat batches opted in with batchPaths (diffs keep MAXIMUM_PATHS). */
    const val MAXIMUM_BATCH_PATHS = 256
    /** Hard cap on listed change-set entries; the rest are counted, not listed. */
    const val MAXIMUM_LISTED_ENTRIES = 10000
    /** A list page's hex wire (2 x cap + 256 bytes) must cross back in one
     * bounded ABI request, so request status/numstat pages at most this big. */
    const val MAXIMUM_LIST_PAGE_BYTES = 32000
    /** classifyHostProblem reads at most this much stderr. */
    const val MAXIMUM_STDERR_BYTES = 16384
    /** Use for checked:true or any explicit offset, including zero. */
    fun decodeCheckedDiff(bytes: ByteArray, request: ChangesetCommandRequest) = ChangesetCheckedDiff.from(
        call("decodeCheckedDiff", "bytes" to bytes.b64(), "command" to request.json()).getJSONObject("checkedDiff"))
    /** accepted / changed / unverifiable. Both apps pass true and use
     * interpretationChanged on accepted snapshots to discard every cached diff,
     * page and row when .gitattributes signature/status changes. This matches
     * the old before/after design (which only noticed tracked attribute edits).
     * stableInterpretation defaults to false:
     * attributes/config/index flags and ABA writes are outside raw signatures.
     * Submodule dirty contents require full probing. */
    fun validateCheckedDiff(value: ChangesetCheckedDiff, request: ChangesetCommandRequest,
        acceptedHead: String?, status: ChangesetStatus, expected: ByteArray, originalExpected: ByteArray? = null,
        stableInterpretation: Boolean = false): String = call("validateCheckedDiff", "checkedDiff" to value.json(),
            "command" to request.json(), "acceptedHead" to acceptedHead, "status" to status.json(),
            "expected" to expected.b64(), "originalExpected" to originalExpected?.b64(), "stableInterpretation" to stableInterpretation).getString("validation")
    fun diffPage(bytes: ByteArray, capped: Boolean = false, offset: Long = 0, metadata: ChangesetFile? = null,
        firstHunkIndex: Int = 0, nextHunkOffset: Long? = null, lookaheadComplete: Boolean = false, continuation: ChangesetHunkContinuation? = null, prefixChecksum: Long? = null) = ChangesetDiffPage.from(
        call("diffPage", "bytes" to bytes.b64(), "capped" to capped, "offset" to offset,
            "file" to metadata?.copy(hunks = emptyList())?.json(), "firstHunkIndex" to firstHunkIndex,
            "nextHunkOffset" to nextHunkOffset, "lookaheadComplete" to lookaheadComplete, "continuation" to continuation?.json(), "prefixChecksum" to prefixChecksum).getJSONObject("page"))
    fun diffPage(output: ChangesetCheckedDiff, metadata: ChangesetFile? = null, firstHunkIndex: Int = 0, continuation: ChangesetHunkContinuation? = null) =
        diffPage(output.patch, output.patchCapped, output.offset, metadata, firstHunkIndex, output.nextHunkOffset, lookaheadComplete = true, continuation = continuation, prefixChecksum = output.prefixChecksum)
    fun decodeFingerprints(bytes: ByteArray, paths: List<ChangesetBytes>) = call("decodeFingerprints", "bytes" to bytes.b64(), "paths" to JSONArray(paths.map { it.json() })).objects("pathFingerprints", ChangesetPathFingerprint::from)
    fun comparisonRange(head: String, chosen: String, swapped: Boolean): ChangesetComparisonRange {
        val range = call("comparisonRange", "head" to head, "chosen" to chosen, "swapped" to swapped).getJSONObject("comparisonRange")
        return ChangesetComparisonRange(range.getString("base"), range.getString("tip"))
    }
    fun fileList(status: ChangesetStatus?, stats: List<ChangesetNumstat>, diff: ChangesetDiff?, hasHead: Boolean) = ChangesetFileList.from(call("fileList", "status" to status?.json(), "stats" to JSONArray(stats.map { it.json() }), "diff" to diff?.json(), "hasHead" to hasHead).getJSONObject("fileList"))
    fun workingTreeKey(host: String, path: ChangesetBytes): String = call("scopeKey", "host" to host, "workingTree" to path.json()).getString("scopeKey")
    /** Compare accepted snapshots. Any attributes signature/status change
     * requires discarding all cached/prefetched diffs, pages and display rows. */
    fun interpretationChanged(from: ChangesetFingerprint?, to: ChangesetFingerprint,
        previousStatus: ChangesetStatus?, currentStatus: ChangesetStatus): Boolean =
        call("interpretationChanged", "fingerprint" to from?.json(), "afterFingerprint" to to.json(),
            "previousStatus" to previousStatus?.json(), "status" to currentStatus.json()).getBoolean("interpretationChanged")
    fun accepts(before: ChangesetFingerprint, after: ChangesetFingerprint): Boolean = call("acceptRefresh", "fingerprint" to before.json(), "afterFingerprint" to after.json()).getBoolean("accepted")
    fun command(request: ChangesetCommandRequest) = ChangesetHostCommand.from(call("command", "command" to request.json()).getJSONObject("command"))
    fun decodeOutput(bytes: ByteArray, maximumBytes: Int) = ChangesetCommandOutput.from(call("decodeOutput", "bytes" to bytes.b64(), "maximumBytes" to maximumBytes).getJSONObject("output"))
    fun status(bytes: ByteArray, capped: Boolean = false) = ChangesetStatus.from(call("status", "bytes" to bytes.b64(), "capped" to capped).getJSONObject("status"))
    fun numstat(bytes: ByteArray) = call("numstat", "bytes" to bytes.b64()).objects("stats", ChangesetNumstat::from)
    fun diff(bytes: ByteArray, capped: Boolean = false) = ChangesetDiff.from(call("diff", "bytes" to bytes.b64(), "capped" to capped).getJSONObject("diff"))
    fun repository(bytes: ByteArray) = ChangesetRepository.from(call("repository", "bytes" to bytes.b64()).getJSONObject("repository"))
    fun worktrees(bytes: ByteArray) = call("worktrees", "bytes" to bytes.b64()).objects("worktrees", ChangesetWorktree::from)
    fun branches(bytes: ByteArray) = call("branches", "bytes" to bytes.b64()).objects("branches", ChangesetBranch::from)
    fun pairedRows(hunk: ChangesetHunk) = call("pairedRows", "hunk" to hunk.json()).objects("rows", ChangesetPairedRow::from)
    fun changes(file: ChangesetFile) = ChangesetLineStream.from(call("changes", "file" to file.json()).getJSONObject("stream"))
    fun fullFile(file: ChangesetFile, old: ByteArray, new: ByteArray) = ChangesetLineStream.from(call("fullFile", "file" to file.json(), "oldContents" to old.b64(), "newContents" to new.b64()).getJSONObject("stream"))
    fun changeIndex(files: List<ChangesetFile>) = call("changeIndex", "files" to JSONArray(files.map { it.json() })).objects("targets", ChangesetTarget::from)
    fun step(targets: List<ChangesetTarget>, current: ChangesetTarget?, fileIndex: Int, forward: Boolean): ChangesetTarget? =
        call("step", "targets" to JSONArray(targets.map { it.json() }), "current" to current?.json(), "fileIndex" to fileIndex, "forward" to forward).let { if (it.isNull("target")) null else ChangesetTarget.from(it.getJSONObject("target")) }
    fun stepFile(count: Int, current: Int, forward: Boolean): Int? = call("stepFile", "fileCount" to count, "fileIndex" to current, "forward" to forward).let { if (it.isNull("fileIndex")) null else it.getInt("fileIndex") }
    fun reanchor(anchor: ChangesetAnchor, path: ChangesetBytes, contents: ByteArray) = ChangesetAnchorResult.from(call("reanchor", "anchor" to anchor.json(), "path" to path.json(), "bytes" to contents.b64()).getJSONObject("anchor"))
    fun preview(document: ChangesetDocument, overallNote: String): ChangesetPreview =
        ChangesetPreview.from(call("preview", "document" to document.json(), "overallNote" to overallNote).getJSONObject("preview"))
    fun document(document: ChangesetDocument): ByteArray = Base64.getDecoder().decode(call("document", "document" to document.json()).getString("documentBytes"))
    fun write(document: ChangesetDocument, timestamp: String, nonce: String) = ChangesetWritePlan.from(call("write", "document" to document.json(), "timestamp" to timestamp, "nonce" to nonce).getJSONObject("write"))
    fun pointer(path: String): String = call("pointer", "pointerPath" to path).getString("message")
    fun agents(agents: List<ChangesetAgent>, host: String, workingTree: ChangesetBytes, worktrees: List<ChangesetWorktree>) = ChangesetAgentGroups.from(call("agents", "agents" to JSONArray(agents.map { it.json() }), "host" to host, "workingTree" to workingTree.json(), "worktrees" to JSONArray(worktrees.map { it.json() })).getJSONObject("groups"))
    fun refresh(state: ChangesetRefreshState, nowMillis: Long, visible: Boolean, observed: ChangesetFingerprint? = null, failed: Boolean = false) = ChangesetRefreshDecision.from(call("refresh", "refreshState" to state.json(), "nowMillis" to nowMillis, "visible" to visible, "fingerprint" to observed?.json(), "failed" to failed).getJSONObject("refresh"))
    fun fingerprint(scope: String, status: ByteArray, numstat: ByteArray, files: List<ChangesetFileFingerprint>, complete: Boolean) = ChangesetFingerprint.from(call("fingerprint", "scope" to scope, "statusBytes" to status.b64(), "numstatBytes" to numstat.b64(), "fingerprints" to JSONArray(files.map { it.json() }), "complete" to complete).getJSONObject("fingerprint"))
    fun fileFingerprint(path: ChangesetBytes, status: ByteArray, numstat: ByteArray, contentHash: ByteArray) = ChangesetFileFingerprint.from(call("fileFingerprint", "path" to path.json(), "statusBytes" to status.b64(), "numstatBytes" to numstat.b64(), "contentHash" to contentHash.b64()).getJSONObject("fileFingerprint"))
    /** fileFingerprint for many files, in input order, in bounded chunks. */
    fun fileFingerprints(inputs: List<ChangesetFileFingerprintInput>): List<ChangesetFileFingerprint> {
        val result = ArrayList<ChangesetFileFingerprint>(inputs.size)
        var start = 0
        while (start < inputs.size) {
            var end = start; var weight = 0
            while (end < inputs.size && end - start < FILE_FINGERPRINT_CHUNK && (end == start || weight + inputs[end].weight <= FILE_FINGERPRINT_BYTES)) {
                weight += inputs[end].weight; end++
            }
            result += call("fileFingerprints", "fileInputs" to JSONArray(inputs.subList(start, end).map { it.json() }))
                .objects("fileFingerprints", ChangesetFileFingerprint::from)
            start = end
        }
        return result
    }
    /** Opt-in batch bound (1...MAXIMUM_BATCH_PATHS) for fingerprints/untrackedNumstats; diffs keep MAXIMUM_PATHS. */
    fun command(request: ChangesetCommandRequest, batchPaths: Int) =
        ChangesetHostCommand.from(call("command", "command" to request.json(), "batchPaths" to batchPaths).getJSONObject("command"))
    /** Decode fingerprints for a batch built with the same batchPaths bound. */
    fun decodeFingerprints(bytes: ByteArray, paths: List<ChangesetBytes>, maximumPaths: Int) = call("decodeFingerprints", "bytes" to bytes.b64(),
        "paths" to JSONArray(paths.map { it.json() }), "maximumPaths" to maximumPaths).objects("pathFingerprints", ChangesetPathFingerprint::from)
    /** Decode one list page; request must be the status/numstat request (with
     * offset and maximumBytes <= MAXIMUM_LIST_PAGE_BYTES) that produced it. */
    fun listPage(wire: ByteArray, request: ChangesetCommandRequest): ChangesetListPageResult {
        val result = call("listPage", "bytes" to wire.b64(), "command" to request.json())
        return ChangesetListPageResult(if (result.isNull("listPage")) null else ChangesetListPage.from(result.getJSONObject("listPage")),
            if (result.isNull("exitCode")) null else result.getInt("exitCode"))
    }
    fun listAssemblyAppend(assembly: ChangesetListAssembly, page: ChangesetListPage): ChangesetListAppend {
        val result = call("listAssemblyAppend", "assembly" to assembly.json(), "listPage" to page.json())
        val next = result.getJSONObject("assembly")
        val step = when (result.getString("step")) { "next" -> ChangesetListStep.Next; "restarted" -> ChangesetListStep.Restarted; else -> ChangesetListStep.Done }
        return ChangesetListAppend(ChangesetListAssembly.from(next), step, next.rawBytes("bytes"), result.getInt("omittedEntries"))
    }
    /** Parse whole status records from assembled list pages (one slice at a time). */
    fun status(bytes: ByteArray, maximumEntries: Int, maximumBytes: Int, capped: Boolean) = ChangesetStatus.from(call("status", "bytes" to bytes.b64(),
        "capped" to capped, "maximumEntries" to maximumEntries, "maximumBytes" to maximumBytes).getJSONObject("status"))
    fun numstat(bytes: ByteArray, maximumEntries: Int, maximumBytes: Int) = call("numstat", "bytes" to bytes.b64(),
        "maximumEntries" to maximumEntries, "maximumBytes" to maximumBytes).objects("stats", ChangesetNumstat::from)
    /** Shared classification of a failed review command; null for anything unclassified. */
    fun classifyHostProblem(exitCode: Int?, stderr: ByteArray, timedOut: Boolean): ChangesetHostProblem? {
        val result = call("classifyHostProblem", "exitCode" to exitCode, "stderr" to stderr.copyOf(minOf(stderr.size, MAXIMUM_STDERR_BYTES)).b64(), "timedOut" to timedOut)
        return if (result.isNull("hostProblem")) null else ChangesetHostProblem.from(result.getString("hostProblem"))
    }
    /** "git version 2.25.1" -> 2.25.1 and whether it is older than the minimum (Core). */
    fun gitVersion(bytes: ByteArray): ChangesetGitVersion? {
        val result = call("gitVersion", "bytes" to bytes.copyOf(minOf(bytes.size, 256)).b64())
        return if (result.isNull("gitVersion")) null else ChangesetGitVersion(result.getString("gitVersion"), result.getBoolean("gitTooOld"))
    }
    private const val FILE_FINGERPRINT_CHUNK = 1024
    private const val FILE_FINGERPRINT_BYTES = 768 * 1024

    internal fun exchange(request: JSONObject): JSONObject {
        NativeLibraries.ensureLoaded()
        val bytes = request.toString().encodeToByteArray()
        val result = JSONObject(NativeChangesetReviewBindings.exchange(bytes.toDirectBuffer(), bytes.size))
        require(result.getInt("version") == VERSION)
        return result
    }
    private fun call(operation: String, vararg fields: Pair<String, Any?>): JSONObject = exchange(
        JSONObject().put("version", VERSION).put("operation", operation).also { j -> fields.forEach { (key, value) -> j.put(key, value) } },
    )
}
internal object NativeChangesetReviewBindings { external fun exchange(request: ByteBuffer, count: Int): String }
private fun ByteArray.b64(): String = Base64.getEncoder().encodeToString(this)
private fun <T> JSONObject.objects(key: String, read: (JSONObject) -> T): List<T> = getJSONArray(key).let { a -> List(a.length()) { read(a.getJSONObject(it)) } }

private fun JSONObject.nullableString(key: String): String? = if (isNull(key)) null else getString(key)
private fun JSONObject.rawBytes(key: String): ByteArray = Base64.getDecoder().decode(getString(key))
private fun JSONObject.nullableBytes(key: String): ByteArray? = if (isNull(key)) null else rawBytes(key)
