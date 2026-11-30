package com.bambouville.tessera.feature.artifacts

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class DocumentReviewNoCaptureTest {
    @Test fun aForwardedRefetchStandsForThePageOnlyWhenItMatchesTheDisplayedBody() {
        val root = listOf(File("src/main"), File("feature-artifacts/src/main")).first { it.isDirectory }
        val bridge = root.walkTopDown().first { it.name == "DocumentReviewWebBridge.kt" }.readText()
        val capture = bridge.substringAfter("fun finished(").substringBefore("private fun projectSnapshot")
        val project = bridge.substringAfter("private fun projectSnapshot").substringBefore("fun sync()")
        // Retained navigation bytes come first; a forwarded page without them is fetched
        // again (peer r18 S4: without the fetch it could never save), and the fetch is
        // checked against the navigation before it becomes the saved revision.
        assertTrue(capture.contains("rawBytes()"))
        assertTrue(capture.contains("forwarded.capture("))
        assertTrue(project.contains("documentReviewRefetchMatches(json.opt(\"bodySize\")"))
        val script = root.walkTopDown().first { it.name == "document-review-v1.js" }.readText()
        assertTrue(script.contains("decodedBodySize"))

        assertTrue(documentReviewRefetchMatches(1234, 1234))
        assertTrue(documentReviewRefetchMatches(1234L, 1234))
        assertTrue(documentReviewRefetchMatches(1234.0, 1234))
        // Another revision of a live page, an unknown size, or no body.
        assertFalse(documentReviewRefetchMatches(1235, 1234))
        assertFalse(documentReviewRefetchMatches(null, 1234))
        assertFalse(documentReviewRefetchMatches(org.json.JSONObject.NULL, 1234))
        assertFalse(documentReviewRefetchMatches("1234", 1234))
        assertFalse(documentReviewRefetchMatches(0, 0))
    }
    @Test fun reviewNeverCapturesOrEncodesPageBitmaps() {
        val root=listOf(File("src/main"),File("feature-artifacts/src/main")).first{it.isDirectory}
        val files=root.walkTopDown().filter{it.isFile && (it.name.startsWith("DocumentReview") || it.name=="document-review-v1.js")}.toList()
        assertTrue(files.isNotEmpty())
        for(file in files) {
            val source=file.readText()
            for(forbidden in listOf("Bitmap.createBitmap","BitmapFactory","CompressFormat.PNG","toDataURL","draw(canvas)","DocumentElementPicture"))
                assertFalse("${file.name}: $forbidden",source.contains(forbidden))
        }
        assertFalse(File("src/test/resources/document-crop.png").exists())
    }
}
