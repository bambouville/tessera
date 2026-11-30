package com.bambouville.tessera.core.bridge

import org.json.JSONArray
import org.json.JSONObject

/** The same pure packing decision used by the iPhone chrome. */
object SharedSessionBarFit {
    data class Control(val id: String, val width: Double, val pinned: Boolean = false)
    data class Result(val bar: List<String>, val overflow: List<String>)
    fun project(availableWidth: Double, controls: List<Control>, moreWidth: Double): Result {
        val input = JSONObject().put("availableWidth", availableWidth).put("moreWidth", moreWidth)
            .put("controls", JSONArray().also { array -> controls.forEach { control ->
                array.put(JSONObject().put("id", control.id).put("width", control.width).put("pinned", control.pinned))
            } }).toString().encodeToByteArray()
        NativeLibraries.ensureLoaded()
        val json = JSONObject(NativeCoreBindings.sessionBarFit(input.toDirectBuffer(), input.size))
        fun ids(key: String) = json.getJSONArray(key).let { array -> List(array.length()) { array.getString(it) } }
        return Result(ids("bar"), ids("overflow"))
    }
}
