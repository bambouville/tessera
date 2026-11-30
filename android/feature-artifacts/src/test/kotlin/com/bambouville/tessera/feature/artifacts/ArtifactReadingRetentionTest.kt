package com.bambouville.tessera.feature.artifacts

import org.junit.Assert.*
import org.junit.Test

class ArtifactReadingRetentionTest {
    private val url = "https://review.invalid/page"
    private fun ArtifactBrowserReadingStore.open(id: String) = page(id, "host", "$url/$id", null, 0).also { show(id) }

    @Test fun surfacesTabsAndOverviewHandBackTheExactLivePage() {
        val store = ArtifactBrowserReadingStore()
        val first = store.open("a")
        first.restoreXNativePx = 13; first.restoreYNativePx = 1743; first.restorePending = true
        store.hide()
        assertSame(first, store.open("a"))
        store.open("b")
        assertSame(first, store.open("a"))
        store.show(null)
        assertSame(first, store.open("a"))
        assertFalse(first.discarded)
        assertEquals(1743, first.restoreYNativePx)
        store.remove("a")
        assertTrue(first.discarded)
    }

    @Test fun fifthShownPageEvictsLeastRecentAndRemembersItsOffset() {
        val store = ArtifactBrowserReadingStore()
        val first = store.open("a")
        first.restoreXNativePx = 7; first.restoreYNativePx = 2317; first.restorePending = true
        val second = store.open("b")
        store.open("c"); store.open("d"); store.open("b"); store.open("e")
        assertTrue(first.discarded)
        assertFalse(second.discarded)
        val restored = store.open("a")
        assertNotSame(first, restored)
        assertEquals(7, restored.restoreXNativePx)
        assertEquals(2317, restored.restoreYNativePx)
        assertTrue(restored.restorePending)
    }

    @Test fun criticalPressureKeepsOnlyTheScreenPageAndRetargetDoesNotRestoreOldAddress() {
        val store = ArtifactBrowserReadingStore()
        val hidden = store.open("a")
        val shown = store.open("b")
        store.trim()
        assertTrue(hidden.discarded)
        assertFalse(shown.discarded)
        store.hide(); store.trim()
        assertTrue(shown.discarded)
        val moved = store.page("b", "host", "$url/new", null, 1)
        assertEquals("$url/new", moved.state.value.url)
        assertFalse(moved.restorePending)
    }

    @Test fun pdfRatiosBelongToOneFileReloadAndCloseWithTheirPlace() {
        val store = ArtifactBrowserReadingStore()
        val place = store.place("pdf")
        val ratios = place.pdfRatios("/report.pdf", 1, 640)
        ratios[0] = 0.1f; ratios[47] = 0.31f
        assertSame(ratios, store.place("pdf").pdfRatios("/report.pdf", 1, 640))
        assertEquals(0.1f, store.place("pdf").pdfRatios("/report.pdf", 1, 640)[0])
        assertSame(ratios, place.pdfRatios("/report.pdf", 1, 320))
        assertEquals(0.1f, place.pdfRatios("/report.pdf", 1, 320)[0])
        assertEquals(0.31f, place.pdfRatios("/report.pdf", 1, 320)[47])
        place.pdfRatios("/report.pdf", 1, 320)[0] = 0.2f
        assertTrue(place.pdfRatios("/report.pdf", 2, 320).isEmpty())
        place.pdfRatios("/report.pdf", 2, 320)[0] = 0.3f
        assertTrue(place.pdfRatios("/other.pdf", 2, 320).isEmpty())
        store.remove("pdf")
        assertNotSame(place, store.place("pdf"))
        assertTrue(store.place("pdf").pdfRatios("/report.pdf", 1, 640).isEmpty())
    }

    @Test fun lightweightPlaceEntriesRemainSeparateAcrossScreenRecreation() {
        val store = ArtifactBrowserReadingStore()
        val places = listOf("document", "diff", "text", "pdf").map { store.place(it) }
        places.forEachIndexed { index, place -> place.webYNativePx = 1207 + index * 127 }
        store.hide()
        listOf("document", "diff", "text", "pdf").forEachIndexed { index, key ->
            assertSame(places[index].scroll, store.place(key).scroll)
            assertSame(places[index].list, store.place(key).list)
            assertEquals(1207 + index * 127, store.place(key).webYNativePx)
        }
    }
}

class ArtifactSecondPassRetentionTest {
    @Test fun forwardLeavingForwardedContentInvalidatesEvenWhenItsAddressReturnsUnchanged() {
        val store = ArtifactBrowserReadingStore()
        val url = "http://127.0.0.1:5173/review"
        val first = store.page("forward", "host", url, null, 0)
        first.restoreYNativePx = 1973; first.restorePending = true
        store.show("forward")
        store.reconcile(setOf("forward")) { ArtifactContent.Loading }
        assertTrue(first.discarded)
        store.reconcile(setOf("forward")) { ArtifactContent.ForwardedPage(url, "rule", true) }
        val next = store.page("forward", "host", url, null, 0)
        assertNotSame(first, next)
        assertEquals(1973, next.restoreYNativePx)
    }

    @Test fun aDifferentMainFrameStartCancelsTheOldDocumentsRestore() {
        val navigation = ArtifactWebRestoreNavigation()
        val address = "https://review.invalid/short"
        navigation.expect(address)
        assertTrue(navigation.started(address))
        val token = requireNotNull(navigation.finished(address))
        assertTrue(navigation.current(token))
        assertFalse(navigation.started("https://review.invalid/tall"))
        assertFalse(navigation.current(token))
        assertNull(navigation.finished("https://review.invalid/tall"))
        assertNull(navigation.finished(address))
        navigation.expect(address)
        assertTrue(navigation.started(address))
        assertNotNull(navigation.finished(address))
        assertFalse("even another start at the same address is a different navigation", navigation.started(address))
    }

    @Test fun documentPlaceIsBoundToTheTargetAndFreshHoldersAdoptRestoredState() {
        val store = ArtifactBrowserReadingStore()
        val a = com.bambouville.tessera.core.bridge.SharedArtifactsTarget.File("/a.txt")
        val b = com.bambouville.tessera.core.bridge.SharedArtifactsTarget.File("/b.txt")
        val first = store.place("file", a)
        first.scroll.dispatchRawDelta(1437f)
        assertSame(first, store.place("file", a))
        assertNotSame(first, store.place("file", b))
        assertEquals(0, store.place("file", b).scroll.value)
        val fresh = ArtifactReadingPlace(a)
        val restored = androidx.compose.foundation.ScrollState(1783)
        assertSame(restored, fresh.seedScroll(restored))
        assertEquals(1783, fresh.scroll.value)
        assertSame(restored, fresh.seedScroll(androidx.compose.foundation.ScrollState(0)))
    }
}

class ArtifactPdfWidthRetentionTest {
    @Test fun intrinsicPdfRatiosSurviveAWidthChange() {
        val place = ArtifactReadingPlace()
        val first = place.pdfRatios("/tall.pdf", 7, 640)
        first[0] = 0.1f; first[3] = 0.23f
        val resized = place.pdfRatios("/tall.pdf", 7, 280)
        assertSame("intrinsic page proportions must survive a width change", first, resized)
        assertEquals(0.1f, resized[0])
        assertEquals(0.23f, resized[3])
    }
}

class ArtifactFourthReviewPlaceTest {
    @Test fun pdfFractionUsesTheNewMeasuredPageHeight() {
        val held = ArtifactPdfPosition(3, 0.37f)
        assertEquals(3, held.index)
        assertEquals(740, held.offset(2000))
        assertEquals(370, held.offset(1000))
        assertEquals(19, ArtifactPdfPosition(3, 1.7f).offset(20))
    }

    @Test fun submittedFallbackDoesNotChangeWithInPageNavigation() {
        val page = com.bambouville.tessera.feature.artifacts.viewers.ArtifactRetainedWebPage("tab", "host", "https://review.invalid/a", null, 0)
        page.resetReadingPlaceForNavigation("https://review.invalid/b")
        page.state.value = page.state.value.copy(url = "https://review.invalid/b/detail")
        page.rememberOffsetNativePx()
        assertEquals("https://review.invalid/b", page.readingFallbackAddress())
        assertEquals("https://review.invalid/a", page.initialUrl)
        page.resetReadingPlaceForNavigation("https://review.invalid/b")
        page.state.value = page.state.value.copy(url = "https://review.invalid/b")
        page.rememberOffsetNativePx()
        assertNull("a failed submitted address must not fall back again", page.readingFallbackAddress())
    }

    @Test fun markdownGeometryHasOneSourceGenerationAndNoPixels() {
        val place = ArtifactReadingPlace()
        val ratios = place.imageRatios("/review.md", 7)
        ratios["/image/tall.png"] = 0.1f
        assertSame(ratios, place.imageRatios("/review.md", 7))
        assertEquals(0.1f, place.imageRatios("/review.md", 7)["/image/tall.png"])
        assertTrue(place.imageRatios("/review.md", 8).isEmpty())
        assertTrue(place.imageRatios("/another.md", 8).isEmpty())
    }
}
