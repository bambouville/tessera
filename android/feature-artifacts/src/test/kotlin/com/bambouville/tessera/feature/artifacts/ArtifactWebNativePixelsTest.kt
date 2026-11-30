package com.bambouville.tessera.feature.artifacts

import org.junit.Assert.assertEquals
import org.junit.Test

class ArtifactWebNativePixelsTest {
    @Test fun css500IsNative1000AtScale2AndRoundTripsWithoutDoubling() {
        for (scale in listOf(1f, 2f, 3f)) {
            val nativePx = ArtifactWebNativePixels.fromCss(500.0, scale)
            assertEquals((500 * scale).toInt(), nativePx)
            assertEquals(500.0, ArtifactWebNativePixels.toCss(nativePx, scale), 0.0)
        }
    }

    @Test fun maximumAndClampingUseTheSameNativeUnitAsScrollTo() {
        val maximum = ArtifactWebNativePixels.maximum(1600, 2f, 1000)
        assertEquals(2200.0, maximum, 0.0)
        assertEquals(1100.0, ArtifactWebNativePixels.toCss(maximum.toInt(), 2f), 0.0)
        assertEquals(ArtifactWebReadingRestore.Decision.CLAMP,
            ArtifactWebReadingRestore.decide(3000.0, 0.0, 0.0, maximum, false, true, 0))
    }

    @Test fun policyDetectsReaderMovementInNativePixels() {
        val live = ArtifactWebNativePixels.fromCss(500.0, 2f).toDouble()
        val target = ArtifactWebNativePixels.fromCss(3000.0, 2f).toDouble()
        assertEquals(ArtifactWebReadingRestore.Decision.CANCEL,
            ArtifactWebReadingRestore.decide(target, live, 0.0, 7000.0, false, true, 60))
        assertEquals(ArtifactWebReadingRestore.Decision.WAIT,
            ArtifactWebReadingRestore.decide(target, live, 0.0, 7000.0, false, true, 60, completed = false))
    }
}
