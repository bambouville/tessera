package com.bambouville.tessera.feature.artifacts

import org.junit.Assert.assertEquals
import org.junit.Test

class ArtifactWebReadingRestoreTest {
    // Literal twin: Swift ArtifactWebReadingRestoreTests.testDecisionVectors.
    @Test fun decisionVectors() {
        data class Vector(val remembered: Double, val current: Double, val atLoad: Double, val maximum: Double,
                          val tracking: Boolean, val matches: Boolean, val remaining: Int,
                          val committed: Boolean, val completed: Boolean, val horizontal: Boolean,
                          val expected: ArtifactWebReadingRestore.Decision)
        val vectors = listOf(
            Vector(3000.0, 0.0, 0.0, 2500.0, false, true, 60, true, true, false, ArtifactWebReadingRestore.Decision.WAIT),
            Vector(3000.0, 0.0, 0.0, 3500.0, false, true, 60, true, true, false, ArtifactWebReadingRestore.Decision.RESTORE),
            Vector(3000.0, 500.0, 0.0, 2500.0, false, true, 60, true, true, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 0.25, 0.0, 2500.0, false, true, 60, true, true, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 0.0, 0.0, 2500.0, true, true, 60, true, true, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 0.0, 0.0, 2500.0, false, false, 60, true, true, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 0.0, 0.0, 2500.0, false, true, 0, true, true, false, ArtifactWebReadingRestore.Decision.CLAMP),
            Vector(3000.0, 500.0, 0.0, 3500.0, false, true, 0, true, true, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 0.0, 0.0, 3500.0, false, false, 0, true, true, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 500.0, 0.0, 3500.0, true, false, 60, false, false, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 500.0, 0.0, 3500.0, true, true, 60, true, false, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 500.0, 0.0, 3500.0, false, false, 60, true, false, false, ArtifactWebReadingRestore.Decision.CANCEL),
            Vector(3000.0, 900.0, 0.0, 3500.0, false, true, 60, true, false, false, ArtifactWebReadingRestore.Decision.WAIT),
            Vector(3000.0, 500.0, 0.0, 3500.0, false, false, 60, false, false, false, ArtifactWebReadingRestore.Decision.WAIT),
            Vector(3000.0, 0.0, 0.0, 3500.0, false, true, 60, true, false, true, ArtifactWebReadingRestore.Decision.WAIT),
            Vector(3000.0, 0.0, 0.0, 3500.0, false, true, 60, true, true, true, ArtifactWebReadingRestore.Decision.CANCEL),
        )
        vectors.forEach { v -> assertEquals(v.expected, ArtifactWebReadingRestore.decide(
            v.remembered, v.current, v.atLoad, v.maximum, v.tracking, v.matches, v.remaining,
            v.committed, v.completed, v.horizontal)) }
    }

    @Test fun rememberedAddressAtZeroStillArmsRestorationAndRootFallback() {
        val page = com.bambouville.tessera.feature.artifacts.viewers.ArtifactRetainedWebPage(
            "tab", "host", "https://review.invalid/root", null, 0,
            address = "https://review.invalid/missing", restoreXNativePx = 0, restoreYNativePx = 0)
        org.junit.Assert.assertTrue(page.restorePending)
        assertEquals(0, page.readingOffsetNativePx().second)
    }

    @Test fun activationAppliesOncePerTransitionAndNativeInstance() {
        val activation = ArtifactSurfaceActivation()
        val first = Any(); val replacement = Any()
        val applications = mutableListOf<String>()
        repeat(8) { activation.apply(first, false) { applications += "first hidden" } }
        repeat(8) { activation.apply(first, true) { applications += "first shown" } }
        repeat(8) { activation.apply(first, false) { applications += "first hidden again" } }
        repeat(8) { activation.apply(replacement, false) { applications += "replacement hidden" } }
        assertEquals(listOf("first hidden", "first shown", "first hidden again", "replacement hidden"), applications)
    }
}
