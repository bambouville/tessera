package com.bambouville.tessera.feature.session

import org.junit.Assert.*
import org.junit.Test

class PaneThreadTooltipTextTest {
    @Test fun providerStateCountsAndAndroidChordKeepTheirOrder() {
        assertEquals("codex · working\n2 waiting, 1 failed\nMeta+Shift+A opens its thread",
            paneThreadTooltipText("codex", "working", "2 waiting, 1 failed", "Meta+Shift+A opens its thread", focused = true))
    }
    @Test fun unfocusedPaneOmitsShortcutButKeepsStateAndCounts() {
        assertEquals("codex · working\n1 waiting",
            paneThreadTooltipText("codex", "working", "1 waiting", "Meta+Shift+A opens its thread", focused = false))
    }
    @Test fun missingThreadSuppressesCountsAndShortcut() {
        assertNull(paneThreadTooltipText("", null, "1 failed", "Meta+Shift+A opens its thread", focused = true))
    }
    @Test fun emptyCountsAndUnboundShortcutLeaveOnlyTheState() {
        listOf("working", "finished", "needs you", "failed", "idle").forEach {
            assertEquals("claude · $it", paneThreadTooltipText("claude", it, "", null, focused = true))
        }
        assertEquals("claude · idle", paneThreadTooltipText("claude", "idle", "", "", focused = true))
    }
}
