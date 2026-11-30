package com.bambouville.tessera.core.bridge

import java.nio.ByteBuffer
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

data class SSHAgentIdentity(val id: String, val publicKey: ByteArray, val name: String, val allowed: Boolean) {
    internal fun json() = JSONObject().put("id", id).put("publicKey", publicKey.b64())
        .put("name", name).put("allowed", allowed)
}

data class SSHAgentPolicy(
    val hostEnabled: Boolean,
    val supportsTransport: Boolean,
    val serverAccepted: Boolean,
    val appActive: Boolean,
    val deviceUnlocked: Boolean,
    val sessionVisible: Boolean,
) {
    internal fun json() = JSONObject().put("hostEnabled", hostEnabled).put("supportsTransport", supportsTransport)
        .put("serverAccepted", serverAccepted).put("appActive", appActive)
        .put("deviceUnlocked", deviceUnlocked).put("sessionVisible", sessionVisible)
}

sealed interface SSHAgentRequest {
    data object Identities : SSHAgentRequest
    data object Refused : SSHAgentRequest
    data class Sign(val publicKey: ByteArray, val data: ByteArray, val flags: Long,
                    val purpose: String, val user: String?, val namespace: String?) : SSHAgentRequest
}

data class SSHAgentPromptLine(val kind: String, val name: String?, val address: String?,
                              val purpose: String?, val peerText: String?)

data class SSHAgentLimits(val channels: Int, val pendingSigns: Int, val timeoutSeconds: Int)

/** Swift validates lengths/requests/policy; Kotlin only assembles validated byte ranges. */
object SharedSSHAgent {
    fun socketCommand(sessionTarget: String, forwarding: Boolean, tmux: Boolean, mosh: Boolean,
                      preserveInitialGeometry: Boolean = false, restoreCapturedAgentSocket: Boolean = false): String = call(
        JSONObject().put("operation", "socketCommand").put("sessionTarget", sessionTarget)
            .put("forwarding", forwarding).put("tmux", tmux).put("mosh", mosh)
            .put("restoreCapturedAgentSocket", restoreCapturedAgentSocket).put("preserveInitialGeometry", preserveInitialGeometry),
    ).getString("command")

    fun socketDiagnostic(text: String): String? = call(
        JSONObject().put("operation", "socketDiagnostic").put("text", text),
    ).optionalText("outcome")

    fun limits(): SSHAgentLimits = call(JSONObject().put("operation", "limits")).let {
        SSHAgentLimits(it.getInt("maximumChannels"), it.getInt("maximumPendingSigns"), it.getInt("requestTimeoutSeconds"))
    }

    fun frameBodyLength(header: ByteArray): Int {
        val result = call(JSONObject().put("operation", "header").put("bytes", header.b64()))
        require(!result.getBoolean("fatal")) { "invalid SSH agent frame length" }
        return result.getInt("bodyLength")
    }

    class FrameReader {
        private val header = ByteArray(4)
        private var headerCount = 0
        private var body: ByteArray? = null
        private var bodyCount = 0
        private var poisoned = false
        private var generation = 0L
        val incompleteGeneration: Long? get() = generation.takeIf { headerCount != 0 || body != null }
        var bridgeValidationCalls = 0L
            private set
        var copiedBytes = 0L
            private set

        fun feed(bytes: ByteArray, count: Int = bytes.size): List<ByteArray> {
            check(!poisoned)
            require(count in 0..bytes.size)
            var frames: MutableList<ByteArray>? = null
            var offset = 0
            try {
                while (offset < count) {
                    if (body == null) {
                        if (headerCount == 0) generation++
                        val copied = minOf(4 - headerCount, count - offset)
                        bytes.copyInto(header, headerCount, offset, offset + copied)
                        copiedBytes += copied
                        headerCount += copied
                        offset += copied
                        if (headerCount < 4) continue
                        bridgeValidationCalls++
                        body = ByteArray(frameBodyLength(header))
                        bodyCount = 0
                        headerCount = 0
                    }
                    val target = checkNotNull(body)
                    val copied = minOf(target.size - bodyCount, count - offset)
                    bytes.copyInto(target, bodyCount, offset, offset + copied)
                    copiedBytes += copied
                    bodyCount += copied
                    offset += copied
                    if (bodyCount == target.size) {
                        if (frames == null) frames = mutableListOf()
                        frames.add(target)
                        body = null
                        bodyCount = 0
                    }
                }
            } catch (failure: IllegalArgumentException) {
                poisoned = true
                body = null
                headerCount = 0
                throw failure
            }
            return frames ?: emptyList()
        }
        fun finish() { require(!poisoned && incompleteGeneration == null) { "truncated SSH agent frame" } }
    }

    fun parse(body: ByteArray): SSHAgentRequest {
        val result = call(JSONObject().put("operation", "parse").put("bytes", body.b64()))
        return when (result.getString("kind")) {
            "identities" -> SSHAgentRequest.Identities
            "sign" -> SSHAgentRequest.Sign(result.getString("publicKey").unb64(), result.getString("data").unb64(),
                result.getLong("flags"), result.getString("purpose"), result.optionalText("user"), result.optionalText("namespace"))
            else -> SSHAgentRequest.Refused
        }
    }

    fun identities(policy: SSHAgentPolicy, keys: List<SSHAgentIdentity>): ByteArray = call(
        JSONObject().put("operation", "identities").put("policy", policy.json()).put("identities", keys.json()),
    ).getString("frame").unb64()

    fun refusal(policy: SSHAgentPolicy, request: SSHAgentRequest.Sign, keys: List<SSHAgentIdentity>, pendingSigns: Int): String? = call(
        JSONObject().put("operation", "policy").put("policy", policy.json()).put("identities", keys.json())
            .put("publicKey", request.publicKey.b64()).put("flags", request.flags).put("pendingSigns", pendingSigns),
    ).let { if (it.getBoolean("allowed")) null else it.getString("refusal") }

    fun signature(algorithm: String, signature: ByteArray): ByteArray = call(
        JSONObject().put("operation", "signature").put("algorithm", algorithm).put("signature", signature.b64()),
    ).getString("frame").unb64()

    fun prompt(hostName: String, address: String, keyName: String, request: SSHAgentRequest.Sign): List<SSHAgentPromptLine> {
        val lines = call(JSONObject().put("operation", "prompt").put("hostName", hostName)
            .put("address", address).put("keyName", keyName).put("purpose", request.purpose)
            .put("user", request.user).put("namespace", request.namespace)).getJSONArray("lines")
        return List(lines.length()) { index -> lines.getJSONObject(index).let {
            SSHAgentPromptLine(it.getString("kind"), it.optionalText("name"), it.optionalText("address"),
                it.optionalText("purpose"), it.optionalText("peerText"))
        } }
    }

    fun failure(): ByteArray = call(JSONObject().put("operation", "failure")).getString("frame").unb64()

    private fun call(request: JSONObject): JSONObject {
        NativeLibraries.ensureLoaded()
        val bytes = request.toString().encodeToByteArray()
        return JSONObject(NativeSSHAgentBindings.exchange(bytes.toDirectBuffer(), bytes.size))
    }
}

internal object NativeSSHAgentBindings {
    external fun exchange(request: ByteBuffer, count: Int): String
}

private fun ByteArray.b64(): String = Base64.getEncoder().encodeToString(this)
private fun String.unb64(): ByteArray = Base64.getDecoder().decode(this)
private fun JSONObject.optionalText(key: String): String? = if (isNull(key)) null else getString(key)
private fun List<SSHAgentIdentity>.json(): JSONArray = JSONArray().also { array -> forEach { array.put(it.json()) } }
