package com.bambouville.tessera.feature.artifacts

import android.graphics.pdf.PdfDocument
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.width
import androidx.compose.ui.unit.dp
import androidx.compose.ui.test.onAllNodesWithContentDescription
import com.bambouville.tessera.feature.artifacts.viewers.LocalArtifactImagesBeforeDecode
import com.bambouville.tessera.feature.artifacts.viewers.LocalArtifactImagesBeforeMeasure
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performScrollToIndex
import androidx.compose.ui.unit.height
import androidx.compose.ui.unit.width
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactDocumentView
import com.bambouville.tessera.feature.artifacts.viewers.LocalArtifactPdfBeforeRender
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactDiffView
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class ArtifactViewerReadingPlaceTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val scroll = SemanticsMatcher.keyIsDefined(SemanticsProperties.VerticalScrollAxisRange)

    @Test fun markdownPositionSurvivesLeavingComposition() = documentReturns("md")
    @Test fun plainTextPositionSurvivesLeavingComposition() = documentReturns("txt")

    private fun documentReturns(extension: String) {
        val file = File(compose.activity.cacheDir, "mounted-reading.$extension")
        file.writeText((0..180).joinToString(if (extension == "md") "\n\n" else "\n") { "MOUNT_LINE_$it review paragraph" })
        val place = ArtifactBrowserReadingStore().place("document")
        var shown by mutableStateOf(true)
        try {
            compose.setContent { TesseraTheme {
                if (shown) CompositionLocalProvider(LocalArtifactReadingPlace provides place) {
                    ArtifactDocumentView(file, file.name, Modifier.fillMaxSize())
                } else Text("other section")
            } }
            waitForScroll()
            compose.onNode(scroll, useUnmergedTree = true).performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, 1379f) }
            compose.waitForIdle()
            val before = mountedOffset()
            assertTrue(before > 1000f)
            compose.runOnIdle { shown = false }
            compose.waitForIdle()
            compose.runOnIdle { shown = true }
            waitForScroll()
            assertEquals(before, mountedOffset(), 1f)
        } finally {
            compose.runOnIdle { shown = false }
            file.delete()
        }
    }

    @Test fun diffPositionSurvivesLeavingComposition() {
        val diff = "@@ -1,0 +1,400 @@\n" + (0..399).joinToString("\n") { "+MOUNT_DIFF_$it" }
        val place = ArtifactBrowserReadingStore().place("diff")
        var shown by mutableStateOf(true)
        compose.setContent { TesseraTheme {
            if (shown) CompositionLocalProvider(LocalArtifactReadingPlace provides place) {
                ArtifactDiffView(diff, Modifier.fillMaxSize())
            } else Text("other section")
        } }
        waitForScroll("diff", lazy = true)
        compose.onNode(scroll, useUnmergedTree = true).performScrollToIndex(48)
        compose.waitForIdle()
        val before = mountedOffset()
        val row = compose.onNodeWithText("MOUNT_DIFF_47", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue(before > 0f)
        compose.runOnIdle { shown = false }
        compose.waitForIdle()
        compose.runOnIdle { shown = true }
        waitForScroll("diff", lazy = true)
        assertEquals(before, mountedOffset(), 0.001f)
        val returned = compose.onNodeWithText("MOUNT_DIFF_47", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertEquals(row.top.value, returned.top.value, 1f)
    }

    @Test fun tallPdfPositionSurvivesLeavingCompositionBeforeBitmapsReturn() {
        val file = File(compose.activity.cacheDir, "mounted-tall-reading.pdf")
        // PdfDocument has close() but is not Closeable.
        val document = PdfDocument()
        try {
            repeat(4) { index ->
                val page = document.startPage(PdfDocument.PageInfo.Builder(240, 2400, index + 1).create())
                page.canvas.drawColor(android.graphics.Color.WHITE)
                document.finishPage(page)
            }
            file.outputStream().use(document::writeTo)
        } finally { document.close() }
        val place = ArtifactBrowserReadingStore().place("pdf")
        val gate = java.util.concurrent.atomic.AtomicReference<kotlinx.coroutines.CompletableDeferred<Unit>?>(null)
        val beforeRender: suspend () -> Unit = { gate.get()?.await(); Unit }
        var shown by mutableStateOf(true)
        try {
            compose.setContent { TesseraTheme {
                if (shown) CompositionLocalProvider(
                    LocalArtifactReadingPlace provides place, LocalArtifactPdfBeforeRender provides beforeRender,
                ) {
                    ArtifactDocumentView(file, file.name, Modifier.fillMaxSize())
                } else Text("other section")
            } }
            waitForPdfPageOne()
            val page = compose.onNodeWithTag("artifacts-pdf-page-1").getUnclippedBoundsInRoot()
            val offset = page.height.value * compose.density.density * 0.35f
            // A tenth-width ratio is much taller than the A4 fallback. This
            // offset would normalize past page one against that placeholder.
            assertTrue(offset > page.width.value * compose.density.density * 1.4142f)
            compose.onNodeWithTag("artifacts-pdf-pages").performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, offset) }
            compose.waitForIdle()
            val before = mountedOffset()
            val frame = compose.onNodeWithTag("artifacts-pdf-page-1").getUnclippedBoundsInRoot()
            assertTrue(before > 0f)
            val blocked = kotlinx.coroutines.CompletableDeferred<Unit>()
            gate.set(blocked)
            compose.runOnIdle { shown = false }
            compose.waitForIdle()
            compose.runOnIdle { shown = true }
            compose.awaitReadingCondition("PDF placeholders mounted before rendering", describe = { scrollDiagnostics("pdf") }) {
                compose.onAllNodesWithTag("artifacts-pdf-pages").fetchSemanticsNodes().isNotEmpty()
            }
            compose.waitForIdle()
            // No new bitmap can have corrected the placeholder's height yet.
            assertEquals(before, mountedOffset(), 0.001f)
            blocked.complete(Unit)
            waitForPdfPageOne()
            assertEquals(before, mountedOffset(), 0.001f)
            val returned = compose.onNodeWithTag("artifacts-pdf-page-1").getUnclippedBoundsInRoot()
            assertEquals(frame.top.value, returned.top.value, 1f)
        } finally {
            gate.get()?.complete(Unit)
            compose.runOnIdle { shown = false }
            compose.waitForIdle()
            file.delete()
        }
    }

    @Test fun markdownTallImagePlaceholdersKeepTheMountedPlaceBeforeDecode() {
        val directory = File(compose.activity.cacheDir, "mounted-markdown-images").apply { mkdirs() }
        val file = File(directory, "review.md")
        val images = (0..2).associate { index ->
            val image = File(directory, "tall$index.png")
            val bitmap = android.graphics.Bitmap.createBitmap(120, 1200, android.graphics.Bitmap.Config.ARGB_8888)
            try { image.outputStream().use { bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) } }
            finally { bitmap.recycle() }
            "tall$index.png" to image
        }
        file.writeText(images.keys.mapIndexed { index, name -> "![TALL_IMAGE_$index]($name)" }.joinToString("\n\n") +
            "\n\n" + (0..40).joinToString("\n\n") { "AFTER_IMAGES_$it review paragraph" })
        val place = ArtifactReadingPlace()
        val gate = java.util.concurrent.atomic.AtomicReference<kotlinx.coroutines.CompletableDeferred<Unit>?>(null)
        var shown by mutableStateOf(true)
        var staging by mutableStateOf(images)
        var reload by mutableStateOf(0L)
        val measureGate = java.util.concurrent.atomic.AtomicReference<kotlinx.coroutines.CompletableDeferred<Unit>?>(null)
        val beforeDecode: suspend () -> Unit = { gate.get()?.await(); Unit }
        val beforeMeasure: suspend () -> Unit = { measureGate.get()?.await(); Unit }
        try {
            compose.setContent { TesseraTheme {
                if (shown) CompositionLocalProvider(LocalArtifactReadingPlace provides place,
                    LocalArtifactImagesBeforeDecode provides beforeDecode,
                    LocalArtifactImagesBeforeMeasure provides beforeMeasure) {
                    ArtifactDocumentView(file, file.name, Modifier.fillMaxSize(), stagedImages = staging, reloadToken = reload)
                } else Text("other section")
            } }
            compose.awaitReadingCondition("three tall Markdown images decoded", describe = { scrollDiagnostics("markdown-images") }) {
                compose.onAllNodesWithContentDescription("TALL_IMAGE_2").fetchSemanticsNodes().isNotEmpty()
            }
            compose.onNode(scroll, useUnmergedTree = true).performSemanticsAction(SemanticsActions.ScrollBy) {
                it(0f, place.scroll.maxValue.toFloat() - 100)
            }
            compose.waitForIdle()
            val before = mountedOffset()
            val maximum = compose.onNode(scroll, useUnmergedTree = true).fetchSemanticsNode()
                .config[SemanticsProperties.VerticalScrollAxisRange].maxValue()
            assertTrue(before > 1000)
            val blocked = kotlinx.coroutines.CompletableDeferred<Unit>()
            gate.set(blocked)
            compose.runOnIdle { shown = false }
            compose.waitForIdle()
            compose.runOnIdle { shown = true }
            waitForScroll("markdown-images")
            assertTrue("pixels must still be blocked", compose.onAllNodesWithContentDescription("TALL_IMAGE_2").fetchSemanticsNodes().isEmpty())
            val returnedMaximum = compose.onNode(scroll, useUnmergedTree = true).fetchSemanticsNode()
                .config[SemanticsProperties.VerticalScrollAxisRange].maxValue()
            assertEquals("Markdown image placeholders must keep the measured scroll range", maximum, returnedMaximum, 1f)
            assertEquals("Markdown placeholders must not clamp the mounted reading place", before, mountedOffset(), 1f)
            blocked.complete(Unit)
            compose.awaitReadingCondition("Markdown pixels returned", describe = { scrollDiagnostics("markdown-images") }) {
                compose.onAllNodesWithContentDescription("TALL_IMAGE_2").fetchSemanticsNodes().isNotEmpty()
            }
            assertEquals(before, mountedOffset(), 1f)
            val metadata = kotlinx.coroutines.CompletableDeferred<Unit>()
            val pixels = kotlinx.coroutines.CompletableDeferred<Unit>()
            measureGate.set(metadata); gate.set(pixels)
            val fresh = images.mapValues { (name, old) -> old.copyTo(File(directory, "fresh-$name")) }
            compose.runOnIdle { staging = fresh; reload = 1 }
            compose.waitForIdle()
            assertTrue("old preview must not measure new staging before geometry", compose.onAllNodes(scroll, useUnmergedTree = true).fetchSemanticsNodes().isEmpty())
            compose.runOnIdle { assertEquals(before.toInt(), place.scroll.value) }
            metadata.complete(Unit)
            waitForScroll("reloaded-markdown-images")
            assertTrue(compose.onAllNodesWithContentDescription("TALL_IMAGE_2").fetchSemanticsNodes().isEmpty())
            assertEquals(before, mountedOffset(), 1f)
            pixels.complete(Unit)
            compose.awaitReadingCondition("reloaded Markdown pixels returned", describe = { scrollDiagnostics("markdown-images") }) {
                compose.onAllNodesWithContentDescription("TALL_IMAGE_2").fetchSemanticsNodes().isNotEmpty()
            }
            assertEquals(before, mountedOffset(), 1f)
        } finally {
            measureGate.get()?.complete(Unit)
            gate.get()?.complete(Unit)
            compose.runOnIdle { shown = false }
            directory.deleteRecursively()
        }
    }

    @Test fun tallPdfKeepsPageAndFractionAcrossAHiddenWidthChange() {
        val file = File(compose.activity.cacheDir, "mounted-resized-reading.pdf")
        val document = PdfDocument()
        try {
            repeat(4) { index ->
                val page = document.startPage(PdfDocument.PageInfo.Builder(240, 2400, index + 1).create())
                page.canvas.drawColor(android.graphics.Color.WHITE)
                document.finishPage(page)
            }
            file.outputStream().use(document::writeTo)
        } finally { document.close() }
        val place = ArtifactReadingPlace()
        val gate = java.util.concurrent.atomic.AtomicReference<kotlinx.coroutines.CompletableDeferred<Unit>?>(null)
        val beforeRender: suspend () -> Unit = { gate.get()?.await(); Unit }
        var shown by mutableStateOf(true)
        var width by mutableStateOf(300.dp)
        fun fraction(): Float {
            val row = compose.onNodeWithTag("artifacts-pdf-row-1").getUnclippedBoundsInRoot()
            val viewport = compose.onNodeWithTag("artifacts-pdf-pages").getUnclippedBoundsInRoot()
            return (viewport.top.value - row.top.value) / row.height.value
        }
        try {
            compose.setContent { TesseraTheme {
                if (shown) CompositionLocalProvider(LocalArtifactReadingPlace provides place,
                    LocalArtifactPdfBeforeRender provides beforeRender) {
                    ArtifactDocumentView(file, file.name, Modifier.width(width).fillMaxSize())
                } else Text("other section")
            } }
            waitForPdfPageOne()
            val row = compose.onNodeWithTag("artifacts-pdf-row-1").getUnclippedBoundsInRoot()
            val offset = row.height.value * compose.density.density * 0.35f
            assertTrue(offset > row.width.value * compose.density.density * 1.4142f)
            compose.onNodeWithTag("artifacts-pdf-pages").performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, offset) }
            compose.waitForIdle()
            val before = fraction()
            val blocked = kotlinx.coroutines.CompletableDeferred<Unit>()
            gate.set(blocked)
            compose.runOnIdle { shown = false; width = 220.dp }
            compose.waitForIdle()
            compose.runOnIdle { shown = true }
            compose.awaitReadingCondition("resized PDF placeholder keeps page one and its fraction", describe = { scrollDiagnostics("resized-pdf") }) {
                compose.onAllNodesWithTag("artifacts-pdf-row-1").fetchSemanticsNodes().isNotEmpty() && kotlin.math.abs(fraction() - before) < 0.015f
            }
            assertTrue("new bitmap must still be blocked", compose.onAllNodesWithTag("artifacts-pdf-page-1").fetchSemanticsNodes().isEmpty())
            blocked.complete(Unit)
            waitForPdfPageOne()
            assertEquals(before, fraction(), 0.015f)
        } finally {
            gate.get()?.complete(Unit)
            compose.runOnIdle { shown = false }
            compose.waitForIdle()
            file.delete()
        }
    }

    private fun waitForPdfPageOne() = compose.awaitReadingCondition("mounted PDF page one rendered", 15_000,
        describe = { scrollDiagnostics("pdf") }) {
        compose.onAllNodesWithTag("artifacts-pdf-page-1").fetchSemanticsNodes().isNotEmpty()
    }
    private fun waitForScroll(name: String = "document", lazy: Boolean = false) {
        val container = if (lazy) scroll.and(SemanticsMatcher.keyIsDefined(SemanticsActions.ScrollToIndex)) else scroll
        compose.awaitReadingCondition("$name real scroll container mounted", describe = { scrollDiagnostics(name) }) {
            // Lazy lists start with a synthetic max of exactly100, not content pixels.
            compose.onAllNodes(container, useUnmergedTree = true).fetchSemanticsNodes().any {
                it.config[SemanticsProperties.VerticalScrollAxisRange].maxValue() > 0f
            }
        }
    }
    private fun scrollDiagnostics(name: String): String {
        val nodes = compose.onAllNodes(scroll, useUnmergedTree = true).fetchSemanticsNodes()
        val offsets = nodes.map { node -> node.config[SemanticsProperties.VerticalScrollAxisRange].let { "${it.value()}/${it.maxValue()} bounds=${node.boundsInRoot}" } }
        return "address=fixture:$name offsets=$offsets phase=mounted loading=${nodes.isEmpty()} progress=n/a"
    }
    // The mounted node's own scroll semantics, never the retained holder's value.
    private fun mountedOffset(): Float = compose.onNode(scroll, useUnmergedTree = true)
        .fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange].value()
}
