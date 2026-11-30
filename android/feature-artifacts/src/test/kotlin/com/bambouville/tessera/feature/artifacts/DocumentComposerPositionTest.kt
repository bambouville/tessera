package com.bambouville.tessera.feature.artifacts

import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.unit.IntOffset
import com.bambouville.tessera.core.bridge.SharedDocumentReview
import com.bambouville.tessera.feature.artifacts.viewers.documentPageBounds
import com.bambouville.tessera.feature.artifacts.viewers.documentPageReviewMessage
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DocumentComposerPositionTest {
    @Test fun cardUsesRoomBelowTheSelection() {
        val bounds = Rect(40f, 90f, 180f, 120f)
        assertEquals(IntOffset(40, 124), offset(bounds, height = 500))
    }

    @Test fun smallerImeViewportFlipsCardAboveAndClampsItsHorizontalPosition() {
        val bounds = Rect(500f, 210f, 580f, 245f)
        assertEquals(IntOffset(292, 46), offset(bounds, height = 300))
    }

    @Test fun restoredComposerWithoutABoundsReportHasAVisibleFallback() {
        assertEquals(IntOffset(150, 132), offset(null, height = 300))
    }

    @Test fun optionalPageBoundsAreValidatedIndependentlyFromTheSelection() {
        val legacy = JSONObject().put("version", 1).put("type", "selection")
        assertNull(documentPageBounds(legacy))
        val bounds = JSONObject().put("x", 8).put("y", 32).put("width", 50).put("height", 20)
        assertEquals(Rect(8f, 32f, 58f, 52f), documentPageBounds(legacy.put("bounds", bounds)))
        assertNull(documentPageBounds(legacy.put("bounds", bounds.put("width", -1))))
    }

    @Test fun geometryEnvelopeKeepsTheStrictVersionOneParserCompatible() {
        val message = JSONObject("""{
            "version":1,"type":"selection","requestID":"r1",
            "blocks":[{"id":"p","text":{"bytes":"YSBh","preview":"a a"}}],
            "selection":{"start":{"blockID":"p","offset":2},"end":{"blockID":"p","offset":3}},
            "quote":"a"
        }""")
        val wrapped = JSONObject().put("message", message).put("bounds",
            JSONObject().put("x", 8).put("y", 32).put("width", 50).put("height", 20))
        for (report in listOf(message, wrapped)) {
            val bytes = documentPageReviewMessage(report).toString().encodeToByteArray()
            assertEquals("a", SharedDocumentReview.pageMessage(bytes, "r1").quote)
        }
    }

    private fun offset(bounds: Rect?, height: Int) =
        documentComposerOffset(bounds, width = 600, height = height, cardWidth = 300, cardHeight = 160, margin = 8, gap = 4)
}
