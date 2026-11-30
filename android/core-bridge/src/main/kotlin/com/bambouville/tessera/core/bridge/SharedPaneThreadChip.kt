package com.bambouville.tessera.core.bridge

import org.json.JSONObject

/** Typed adapter for TesseraAgentCore's single pane/chip decision function. */
object SharedPaneThreadChip {
    data class Input(
        val enabled: Boolean = true, val status: String? = null, val attention: String = "none",
        val lifecycleEvents: List<String> = emptyList(),
        val programState: String? = null, val ownTone: String? = null,
        val agentWaiting: Int? = null, val waiting: Int = 0, val failed: Int = 0, val finished: Int = 0,
        val compact: Boolean = false, val reduceMotion: Boolean = false, val active: Boolean = true,
    )
    data class CountGlyph(val kind: String, val count: Int, val tone: String)
    data class Presentation(
        val glyphTone: String?, val countGlyphs: List<CountGlyph>,
        val state: String?, val waiting: Int, val failed: Int, val finished: Int,
        val route: String, val breathes: Boolean, val workingMark: Boolean,
    ) { val visible: Boolean get() = route != "none" }

    fun project(input: Input): Presentation {
        val bytes = JSONObject().put("enabled", input.enabled).putOpt("status", input.status)
            .put("attention", input.attention).put("lifecycleEvents", org.json.JSONArray(input.lifecycleEvents)).putOpt("programState", input.programState)
            .putOpt("ownTone", input.ownTone).putOpt("agentWaiting", input.agentWaiting).put("waiting", input.waiting).put("failed", input.failed)
            .put("finished", input.finished).put("compact", input.compact)
            .put("reduceMotion", input.reduceMotion).put("active", input.active)
            .toString().encodeToByteArray()
        NativeLibraries.ensureLoaded()
        return decode(JSONObject(NativeCoreBindings.paneThreadChipProject(bytes.toDirectBuffer(), bytes.size)))
    }

    internal fun decode(json: JSONObject): Presentation = Presentation(
        json.optString("glyphTone").takeIf { it.isNotEmpty() && it != "null" },
        json.getJSONArray("countGlyphs").let { glyphs -> List(glyphs.length()) { index ->
            glyphs.getJSONObject(index).let { CountGlyph(it.getString("kind"), it.getInt("count"), it.getString("tone")) }
        } },
        json.optString("state").takeIf { it.isNotEmpty() && it != "null" },
        json.getInt("waiting"), json.getInt("failed"), json.getInt("finished"),
        json.getString("route"), json.getBoolean("breathes"), json.getBoolean("workingMark"),
    )
}
