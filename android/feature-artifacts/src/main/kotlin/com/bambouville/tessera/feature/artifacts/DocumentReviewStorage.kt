package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

/** Core draft bytes and the native crash fence settle in one atomic rename. No saved host data. */
internal data class DocumentLocalDrafts(val drafts: DocumentReviewDeviceDrafts, val pending: DocumentDeliveryRecord? = null)
data class DocumentDeliveryRecord(
    val id: String, val recipient: String, val pointer: String, val savedAt: String,
    val commentIds: Set<String>, val outgoingId: String? = null, val recipientName: String = recipient,
)
internal class DocumentReviewStorage(private val directory: File) {
    private fun base(host: String, identity: DocumentReviewIdentity): File {
        val key = SharedDocumentReview.storageKey(host, identity)
        val name = java.security.MessageDigest.getInstance("SHA-256").digest(key.encodeToByteArray()).joinToString("") { "%02x".format(it) }
        return File(directory, "$name.json")
    }
    private fun removeLegacy(base: File) {
        // Nothing shipped. Remove only this exact resource's superseded blobs.
        for (f in listOf(base, File(base.path + ".reviewed"), File(base.path + ".delivery"))) {
            if (f.exists()) check(f.delete())
        }
    }
    fun load(host: String, identity: DocumentReviewIdentity): DocumentLocalDrafts? {
        val base = base(host, identity)
        removeLegacy(base)
        val target = File(base.path + ".drafts")
        if (!target.exists()) return null
        require(target.length() <= SharedDocumentReview.MAX_DRAFT_BYTES * 2L)
        val json = JSONObject(target.readText())
        require(json.getInt("version") == 1)
        val drafts = SharedDocumentReview.decodeDrafts(Base64.getDecoder().decode(json.getString("draftBytes")), host, identity)
        val pending = if (json.isNull("pendingDelivery")) null else json.getJSONObject("pendingDelivery").let { j ->
            val ids = j.getJSONArray("commentIds"); require(ids.length() <= SharedDocumentReview.MAX_COMMENTS)
            DocumentDeliveryRecord(j.getString("id"), j.getString("recipient"), j.getString("pointer"), j.getString("savedAt"),
                (0 until ids.length()).map { ids.getString(it) }.toSet(), if(j.isNull("outgoingId")) null else j.getString("outgoingId"),j.optString("recipientName",j.getString("recipient")))
        }
        return DocumentLocalDrafts(drafts, pending)
    }
    fun save(drafts: DocumentReviewDeviceDrafts, pending: DocumentDeliveryRecord? = null) {
        val core = SharedDocumentReview.encodeDrafts(drafts)
        val bytes = JSONObject().put("version", 1).put("draftBytes", Base64.getEncoder().encodeToString(core))
            .put("pendingDelivery", pending?.let { p -> JSONObject().put("id",p.id).put("recipient",p.recipient)
                .put("pointer",p.pointer).put("savedAt",p.savedAt).put("commentIds",JSONArray(p.commentIds.toList())).put("outgoingId",p.outgoingId).put("recipientName",p.recipientName) })
            .toString().encodeToByteArray()
        val base = base(drafts.host, drafts.document)
        directory.mkdirs()
        val temporary = File.createTempFile("drafts-", ".part", directory)
        try {
            FileOutputStream(temporary).use { it.write(bytes); it.fd.sync() }
            Files.move(temporary.toPath(), File(base.path + ".drafts").toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            removeLegacy(base)
        } finally { temporary.delete() }
    }
}
