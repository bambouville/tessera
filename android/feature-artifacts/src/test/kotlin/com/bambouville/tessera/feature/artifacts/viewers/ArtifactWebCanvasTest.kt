package com.bambouville.tessera.feature.artifacts.viewers

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ArtifactWebCanvasTest {
    @Test fun networkAndRawHtmlUseAnOpaqueBrowserCanvas() {
        assertTrue(ArtifactWebCanvas.BrowserPage.isOpaque)
    }

    @Test fun bundledTokenColoredViewersKeepTheirTransparency() {
        assertFalse(ArtifactWebCanvas.RenderedViewer.isOpaque)
    }
}
