package com.bambouville.tessera

import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

internal data class FixtureConnectConfiguration(
    val name: String,
    val mode: String,
    val address: String,
    val port: Int = 22,
    val user: String,
    val password: String? = null,
    val privateKeyPEM: String? = null,
    val hostKeySHA256: String? = null,
    val tmuxSessionName: String? = null,
    val startDirectory: String? = null,
    val connect: Boolean? = null,
) {
    val usesTmux get() = mode.endsWith("-tmux")

    companion object {
        fun decode(encoded: String?): List<FixtureConnectConfiguration> {
            if (encoded == null) return emptyList()
            return try {
                val json = Base64.getDecoder().decode(encoded.filterNot(Char::isWhitespace)).toString(Charsets.UTF_8).trim()
                val objects = if (json.startsWith("[")) {
                    val array = JSONArray(json)
                    (0 until array.length()).map { array.getJSONObject(it) }
                } else listOf(JSONObject(json))
                objects.map { value ->
                    FixtureConnectConfiguration(
                        name = value.getString("name").trim(), mode = value.getString("mode"),
                        address = value.getString("address"), port = if (value.has("port")) value.getInt("port") else 22,
                        user = value.getString("user"), password = value.optionalString("password"),
                        privateKeyPEM = value.optionalString("privateKeyPEM"),
                        hostKeySHA256 = value.optionalString("hostKeySHA256"),
                        tmuxSessionName = value.optionalString("tmuxSessionName"),
                        startDirectory = value.optionalString("startDirectory"),
                        connect = if (value.has("connect") && !value.isNull("connect")) value.getBoolean("connect") else null,
                    )
                }.filter { value ->
                    value.name.isNotBlank() && value.name.none(Char::isISOControl) && value.address.isNotBlank() &&
                        value.user.isNotBlank() && value.port in 1..65535 &&
                        value.mode in setOf("ssh", "ssh-tmux", "mosh", "mosh-tmux") &&
                        (value.hostKeySHA256 == null || normalizedFingerprint(value.hostKeySHA256) != null)
                }
            } catch (_: Exception) { emptyList() }
        }

        fun shouldConnect(value: FixtureConnectConfiguration, index: Int, values: List<FixtureConnectConfiguration>) =
            if (values.any { it.connect != null }) value.connect == true else index == 0

        fun normalizedFingerprint(value: String): String? {
            if (!value.startsWith("SHA256:")) return null
            val raw = value.removePrefix("SHA256:").trimEnd('=')
            return try {
                raw.takeIf { it.length == 43 && Base64.getDecoder().decode(it).size == 32 }
            } catch (_: IllegalArgumentException) { null }
        }

        private fun JSONObject.optionalString(key: String): String? =
            if (has(key) && !isNull(key)) getString(key) else null
    }
}
