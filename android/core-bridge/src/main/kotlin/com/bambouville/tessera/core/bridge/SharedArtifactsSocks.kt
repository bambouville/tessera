package com.bambouville.tessera.core.bridge

import java.nio.ByteBuffer
import org.json.JSONArray
import org.json.JSONObject

data class SharedArtifactsSocksEndpoint(val host: String, val port: Int)
data class SharedArtifactsSocksCredentials(val username: String, val password: String)
enum class SharedArtifactsSocksNonAllowed(val wire: String) { Direct("direct"), Refuse("refuse") }
enum class SharedArtifactsSocksRoute { ThroughHost, Direct }
data class SharedArtifactsSocksConfiguration(
    val allowed: List<SharedArtifactsSocksEndpoint>,
    val credentials: SharedArtifactsSocksCredentials? = null,
    val nonAllowed: SharedArtifactsSocksNonAllowed = SharedArtifactsSocksNonAllowed.Refuse,
)
/** Opaque, negotiation-only state from the shared runtime. */
data class SharedArtifactsSocksState internal constructor(internal val json: String) {
    constructor() : this("{\"phase\":\"greeting\",\"buffered\":[]}")
}
data class SharedArtifactsSocksStep(
    val state: SharedArtifactsSocksState, val output: ByteArray,
    val destination: SharedArtifactsSocksEndpoint?, val route: SharedArtifactsSocksRoute?,
    val payload: ByteArray, val close: Boolean,
)

/** JNI transports the pure shared machine; it owns no sockets, SSH clients or DNS.
 * canonical/endpoint are strict approval keys; step accepts valid unapproved
 * punycode destinations only under the configured nonAllowed routing policy.
 */
object SharedArtifactsSocks {
    private fun call(request: JSONObject): JSONObject {
        val bytes = request.toString().toByteArray(Charsets.UTF_8)
        require(bytes.size <= 1024 * 1024)
        NativeLibraries.ensureLoaded()
        val buffer = ByteBuffer.allocateDirect(bytes.size).apply { put(bytes); flip() }
        return JSONObject(NativeCoreBindings.artifactsSocks(buffer, bytes.size))
    }
    private fun endpoint(value: JSONObject?) = value?.let { SharedArtifactsSocksEndpoint(it.getString("host"), it.getInt("port")) }
    private fun encode(value: SharedArtifactsSocksEndpoint) = JSONObject().put("host", value.host).put("port", value.port)
    private fun bytes(value: ByteArray) = JSONArray().apply { value.forEach { put(it.toInt() and 255) } }
    private fun bytes(value: JSONArray) = ByteArray(value.length()) { value.getInt(it).toByte() }

    fun canonical(host: String, port: Int): SharedArtifactsSocksEndpoint? {
        if (port !in 1..65535) return null
        return endpoint(call(JSONObject().put("operation", "canonical").put("host", host).put("port", port)).optJSONObject("endpoint"))
    }
    fun endpoint(url: String): SharedArtifactsSocksEndpoint? = endpoint(call(
        JSONObject().put("operation", "endpoint").put("url", url),
    ).optJSONObject("endpoint"))

    fun step(state: SharedArtifactsSocksState, input: ByteArray, configuration: SharedArtifactsSocksConfiguration): SharedArtifactsSocksStep {
        require(input.size <= 65536)
        require(configuration.allowed.size <= 256)
        val config = JSONObject().put("allowed", JSONArray().apply { configuration.allowed.forEach { put(encode(it)) } })
            .put("nonAllowed", configuration.nonAllowed.wire)
        configuration.credentials?.let { config.put("credentials", JSONObject().put("username", it.username).put("password", it.password)) }
        val result = call(JSONObject().put("operation", "step").put("state", JSONObject(state.json))
            .put("input", bytes(input)).put("configuration", config))
        return SharedArtifactsSocksStep(SharedArtifactsSocksState(result.getJSONObject("state").toString()),
            bytes(result.getJSONArray("output")), endpoint(result.optJSONObject("destination")),
            when (result.optString("route")) { "throughHost" -> SharedArtifactsSocksRoute.ThroughHost; "direct" -> SharedArtifactsSocksRoute.Direct; else -> null },
            bytes(result.getJSONArray("payload")), result.getBoolean("close"))
    }
    fun reply(success: Boolean): ByteArray = bytes(call(JSONObject().put("operation", "reply").put("success", success)).getJSONArray("output"))
}
