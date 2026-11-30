package com.bambouville.tessera.core.bridge

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SharedPaneThreadChipTest {
    @Test fun decodesAbsentGlyphAndExplicitFalseMotionFlags() {
        val result = SharedPaneThreadChip.decode(JSONObject("""{"waiting":1,"failed":0,"finished":0,"route":"list","breathes":false,"workingMark":false,"countGlyphs":[]}"""))
        assertNull(result.state)
        assertNull(result.glyphTone)
        assertTrue(result.visible)
        assertFalse(result.breathes)
        assertFalse(result.workingMark)
        assertEquals(1, result.waiting)
    }

    @Test fun decodesEveryGlyphStateAndNullState() {
        for (state in listOf("working", "finished", "needsYou", "failed", "idle", null)) {
            val json = JSONObject().put("state", state ?: JSONObject.NULL)
                .put("waiting", 0).put("failed", 0).put("finished", 0)
                .put("route", if (state == null) "none" else "thread")
                .put("breathes", state == "working").put("workingMark", false).put("countGlyphs", org.json.JSONArray())
                .put("glyphTone", if (state == null) JSONObject.NULL else "amber")
            val result = SharedPaneThreadChip.decode(json)
            assertEquals(state, result.state)
            assertEquals(if (state == null) null else "amber", result.glyphTone)
            assertTrue(result.countGlyphs.isEmpty())
            assertEquals(state != null, result.visible)
            assertEquals(state == "working", result.breathes)
        }
    }

    @Test fun decodesIndependentAmberWorkingAndOrderedCountGlyphs() {
        val chip = SharedPaneThreadChip.decode(JSONObject("""{"state":"working","glyphTone":"amber",
            "waiting":1,"failed":2,"finished":3,"route":"list","breathes":true,"workingMark":false,
            "countGlyphs":[{"kind":"waiting","count":1,"tone":"amber"},
            {"kind":"failed","count":2,"tone":"red"},{"kind":"finished","count":3,"tone":"green"}]}"""))
        assertEquals("working", chip.state); assertEquals("amber", chip.glyphTone)
        assertTrue(chip.breathes)
        assertEquals(listOf(SharedPaneThreadChip.CountGlyph("waiting", 1, "amber"),
            SharedPaneThreadChip.CountGlyph("failed", 2, "red"), SharedPaneThreadChip.CountGlyph("finished", 3, "green")), chip.countGlyphs)
    }

    @Test fun decodesRedWorkingAndCountOnlySparkleWithoutChangingSchema() {
        for (state in listOf("working", null)) {
            val chip = SharedPaneThreadChip.decode(JSONObject("""{"state":${if (state == null) "null" else "\"$state\""},
                "glyphTone":"red","waiting":0,"failed":1,"finished":0,"route":"list",
                "breathes":${state == "working"},"workingMark":false,
                "countGlyphs":[{"kind":"failed","count":1,"tone":"red"}]}"""))
            assertEquals(state, chip.state)
            assertEquals("red", chip.glyphTone)
            assertEquals(state == "working", chip.breathes)
            assertFalse(chip.workingMark)
            assertEquals(listOf(SharedPaneThreadChip.CountGlyph("failed", 1, "red")), chip.countGlyphs)
        }
    }

    @Test(expected = org.json.JSONException::class)
    fun missingCountGlyphArrayIsRejected() {
        SharedPaneThreadChip.decode(JSONObject("""{"waiting":0,"failed":0,"finished":0,"route":"none","breathes":false,"workingMark":false}"""))
    }

    @Test(expected = org.json.JSONException::class)
    fun missingRequiredMotionFlagIsRejected() {
        SharedPaneThreadChip.decode(JSONObject("""{"waiting":0,"failed":0,"finished":0,"route":"none","breathes":false,"countGlyphs":[]}"""))
    }
}
