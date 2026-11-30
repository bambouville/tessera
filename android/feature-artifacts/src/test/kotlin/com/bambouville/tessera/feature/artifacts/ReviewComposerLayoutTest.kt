package com.bambouville.tessera.feature.artifacts

import org.junit.Assert.*
import org.junit.Test

class ReviewComposerLayoutTest {
    @Test fun compactHeightIsLimitedToPhonesAndKeepsPortraitAndUnfoldedRails() {
        assertTrue(reviewCompactPhone(393, 402))
        assertTrue(reviewCompactPhone(599, 479))
        assertFalse(reviewCompactPhone(393, 480))
        assertFalse(reviewCompactPhone(393, 874))
        assertFalse(reviewCompactPhone(600, 402))
        assertFalse(reviewCompactPhone(840, 402))
    }

    @Test fun chromeReturnsAsSoonAsReviewFocusEnds() {
        assertTrue(reviewCollapsesChrome(compactPhone = true, composerFocused = true))
        assertFalse(reviewCollapsesChrome(compactPhone = true, composerFocused = false))
        assertFalse(reviewCollapsesChrome(compactPhone = false, composerFocused = true))
        assertFalse(reviewCollapsesChrome(compactPhone = false, composerFocused = false))
    }

    @Test fun compactEditorCanUseAllSpaceAboveImeWhileOtherLayoutsKeepTheirCap() {
        assertEquals(178f, 178f * reviewComposerHeightFraction(true), 0.001f)
        assertEquals(260f, 400f * reviewComposerHeightFraction(false), 0.001f)
    }
}
