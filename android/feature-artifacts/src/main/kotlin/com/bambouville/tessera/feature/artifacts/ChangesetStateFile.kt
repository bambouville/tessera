package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.NoSuchFileException
import java.nio.file.attribute.BasicFileAttributes
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

private const val CHANGESET_STATE_BYTES = 2 * 1024 * 1024
// Up to 64 unfinished comments, including JSON escapes and quote anchors.
private const val CHANGESET_PARKED_BYTES = 32 * 1024 * 1024
private const val CHANGESET_SNAPSHOT_BYTES = CHANGESET_STATE_BYTES + CHANGESET_PARKED_BYTES + 32

/** App-owned reader preferences/drafts; tab identity remains in the ordinary Artifacts manifest. */
internal class ChangesetStateFile(
    private val directory: File,
    private val readBytes: (File) -> ByteArray = File::readBytes,
    private val attributes: (File) -> BasicFileAttributes? = ::artifactFileAttributes,
    private val parkedByteLimit: Int = CHANGESET_PARKED_BYTES,
) {
    private val generations = mutableMapOf<String, Long>()
    private val minimumGenerations = mutableMapOf<String, Long>()
    private val writeFenced = mutableSetOf<String>()
    @Synchronized fun load(key: String, host: String? = null, root: ChangesetBytes? = null, defaults: ChangesetReviewState = ChangesetReviewState()): ChangesetReviewState {
        val file = File(directory, "$key.json")
        return try {
            // File.isFile/exists suppress I/O errors. Only a proven absent path
            // permits empty defaults; every unreadable snapshot keeps its bytes.
            val j = readSnapshot(file) ?: return defaults
            if (host != null && (j.optString("host") != host || j.optString("root") != root?.let(::encode))) return defaults
            val drafts = j.getJSONArray("drafts").let { a -> List(a.length().coerceAtMost(1536)) { i ->
                val d = a.getJSONObject(i)
                ChangesetDraft(ChangesetComment(d.getString("id"), anchor(d.getJSONObject("anchor")), d.getString("text")), d.optBoolean("outdated"))
            } }
            val viewed = j.getJSONArray("viewed").let { a -> List(a.length().coerceAtMost(512)) { i -> a.getJSONObject(i).let { bytes(it.getString("path")) to it.getString("signature") } }.toMap() }
            ChangesetReviewState(drafts = drafts, viewed = viewed, lastBranch = j.optString("branch").takeIf { it.isNotEmpty() }, lastHead = j.optString("head").takeIf { it.isNotEmpty() },
                file = j.optString("file").takeIf { it.isNotEmpty() }?.let(::bytes),
                wrap = if (j.has("wrap")) j.getBoolean("wrap") else null, split = j.optBoolean("split"), full = j.optBoolean("full"),
                viewport = j.optJSONObject("viewport")?.let(::anchor), protectedViewport = j.optJSONObject("protectedViewport")?.let(::anchor), viewportOffset = j.optInt("offset").coerceAtLeast(0), listRow = j.optInt("listRow").coerceAtLeast(0),
                expandedGaps = j.optJSONArray("gaps")?.let { a -> List(a.length().coerceAtMost(512)) { a.getString(it) }.toSet() }.orEmpty(),
                expanded = j.optJSONArray("expanded")?.let { a -> List(a.length().coerceAtMost(512)) { bytes(a.getString(it)) }.toSet() }.orEmpty(),
                selection = j.optJSONObject("selection")?.let(::anchor), composer = j.optBoolean("composer"),
                composerText = j.optString("composerText").also { require(it.encodeToByteArray().size <= CHANGESET_COMPOSER_BYTES) }, selectionOutdated = j.optBoolean("selectionOutdated"),
                deliveryUnconfirmed = j.optBoolean("deliveryUnconfirmed"), overall = j.optString("overall"), compareRef = j.optString("compare").takeIf { it.isNotEmpty() }, compareSwapped = j.optBoolean("compareSwapped"),
                // Absent in files written before per-file composer drafts.
                parked = j.optJSONArray("parked")?.let { a -> List(a.length().coerceAtMost(CHANGESET_PARKED_LIMIT)) { i ->
                    val p = a.getJSONObject(i)
                    bytes(p.getString("path")) to ChangesetParkedComposer(anchor(p.getJSONObject("selection")),
                        p.getString("text").also { require(it.encodeToByteArray().size <= CHANGESET_COMPOSER_BYTES) }, p.optBoolean("outdated"),
                        p.optString("signature").takeIf { it.isNotEmpty() })
                }.toMap() }.orEmpty())
        } catch (_: NoSuchFileException) { defaults
        } catch (failure: Exception) {
            writeFenced += key
            throw IOException("changeset state is unavailable", failure)
        }
    }
    /** Publish restored state first; pre-restore debounces must stay obsolete. */
    @Synchronized fun resumeWrites(key: String, generation: Long) {
        minimumGenerations[key] = maxOf(minimumGenerations[key] ?: -1, generation)
        writeFenced -= key
    }
    private fun readSnapshot(file: File): JSONObject? {
        val stat = attributes(file) ?: return null
        require(stat.isRegularFile && stat.size() <= CHANGESET_SNAPSHOT_BYTES)
        val data = readBytes(file)
        require(data.size <= CHANGESET_SNAPSHOT_BYTES)
        return JSONObject(data.decodeToString(throwOnInvalidSequence = true))
    }

    /** False means the rest was saved, and some parked text remains only in memory. */
    @Synchronized fun save(key: String, state: ChangesetReviewState, generation: Long = 0, host: String? = null, root: ChangesetBytes? = null): Boolean {
        if (key in writeFenced) throw IOException("changeset state is unavailable")
        if (generation < maxOf(generations[key] ?: -1, minimumGenerations[key] ?: -1)) return true
        check(directory.isDirectory || directory.mkdirs())
        val j = JSONObject().put("version", 1).put("host", host).put("root", root?.let(::encode)).put("branch", state.lastBranch).put("head", state.lastHead).put("file", state.file?.let(::encode)).put("wrap", state.wrap)
            .put("split", state.split).put("full", state.full).put("viewport", state.viewport?.let(::anchorJSON)).put("protectedViewport", state.protectedViewport?.let(::anchorJSON))
            .put("gaps", JSONArray(state.expandedGaps.toList())).put("expanded", JSONArray(state.expanded.map(::encode)))
            .put("selection", state.selection?.let(::anchorJSON)).put("composer", state.composer)
            .put("deliveryUnconfirmed", state.deliveryUnconfirmed).put("composerText", state.composerText).put("selectionOutdated", state.selectionOutdated)
            .put("offset", state.viewportOffset).put("listRow", state.listRow).put("overall", state.overall).put("compare", state.compareRef).put("compareSwapped", state.compareSwapped)
            .put("drafts", JSONArray(state.drafts.map { d -> JSONObject().put("id", d.comment.id).put("anchor", anchorJSON(d.comment.anchor)).put("text", d.comment.text).put("outdated", d.outdated) }))
            .put("viewed", JSONArray(state.viewed.map { (path, signature) -> JSONObject().put("path", encode(path)).put("signature", signature) }))
        require(j.toString().encodeToByteArray().size <= CHANGESET_STATE_BYTES)

        val target = File(directory, "$key.json")
        var parked = JSONArray()
        var parkedBytes = 2
        val savedParked = state.parked.entries.all { (path, draft) ->
            val item = JSONObject().put("path", encode(path)).put("selection", anchorJSON(draft.selection))
                .put("text", draft.text).put("outdated", draft.outdated).put("signature", draft.signature)
            parkedBytes += item.toString().encodeToByteArray().size + 1
            if (parkedBytes > parkedByteLimit) false else { parked.put(item); true }
        }
        if (!savedParked) {
            // Preserve earlier parked text for entries still parked. Write
            // viewed marks and submitted drafts even when this budget fills.
            parked = JSONArray()
            val old = readSnapshot(target)
            val prior = old?.takeIf { host == null || it.optString("host") == host && it.optString("root") == root?.let(::encode) }
                ?.optJSONArray("parked")
            if (prior != null) for (i in 0 until prior.length()) {
                val item = prior.getJSONObject(i)
                if (bytes(item.getString("path")) in state.parked) parked.put(item)
            }
        }

        val data = j.put("parked", parked).toString().encodeToByteArray()
        require(data.size <= CHANGESET_SNAPSHOT_BYTES)
        val temp = File.createTempFile("review-", ".tmp", directory)
        try { FileOutputStream(temp).use { it.write(data); it.fd.sync() }; replaceArtifactFile(temp, target) }
        finally { temp.delete() }
        generations[key] = generation
        return savedParked
    }
    @Synchronized fun remove(key: String, generation: Long = 0) {
        if (generation < (generations[key] ?: -1)) return
        // Host removal is an explicit discard, permitted even while read-fenced.
        File(directory, "$key.json").delete(); generations[key] = generation
        writeFenced -= key
    }
    private fun encode(value: ChangesetBytes) = Base64.getEncoder().encodeToString(value.bytes)
    private fun bytes(value: String) = ChangesetBytes(Base64.getDecoder().decode(value).also { require(it.size <= 98368) })
    private fun anchorJSON(a: ChangesetAnchor) = JSONObject().put("kind", a.resourceKind).put("path", encode(a.path)).put("side", a.side)
        .put("start", a.startLine).put("end", a.endLine).put("quote", JSONArray(a.quotedLines.map(::encode)))
        .put("before", JSONArray(a.contextBefore.map(::encode))).put("after", JSONArray(a.contextAfter.map(::encode)))
        .put("hunk", a.hunkHeader?.let(::encode))
    private fun anchor(j: JSONObject): ChangesetAnchor {
        fun lines(key: String) = j.getJSONArray(key).let { a -> List(a.length().coerceAtMost(1536)) { bytes(a.getString(it)) } }
        return ChangesetAnchor(j.getString("kind"), bytes(j.getString("path")), j.optString("side").takeIf { it.isNotEmpty() },
            j.getLong("start"), j.getLong("end"), lines("quote"), j.optString("hunk").takeIf { it.isNotEmpty() }?.let(::bytes), lines("before"), lines("after"))
    }
}
