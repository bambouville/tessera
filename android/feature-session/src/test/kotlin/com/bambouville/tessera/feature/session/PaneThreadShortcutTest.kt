package com.bambouville.tessera.feature.session

import android.view.KeyEvent
import org.junit.Assert.*
import org.junit.Test

class PaneThreadShortcutTest {
    @Test fun onlyCommandShiftAOnFirstDownIsConsumed() {
        assertTrue(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_DOWN, true, true, false, false, 0))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_UP, true, true, false, false, 0))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_DOWN, false, true, false, false, 0))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_DOWN, true, false, false, false, 0))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_DOWN, true, true, true, false, 0))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_DOWN, true, true, false, true, 0))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_A, KeyEvent.ACTION_DOWN, true, true, false, false, 1))
        assertFalse(isPaneThreadShortcut(KeyEvent.KEYCODE_B, KeyEvent.ACTION_DOWN, true, true, false, false, 0))
    }
    @Test fun threadAndFallbackOpeningsBothReturnToTheirOrigin() {
        val live = setOf("A", "B")
        // The thread route from A, then a later shortcut fallback from B.
        var target = paneThreadReturnHostForNavigation("A", true, null, live)
        assertEquals("A", target)
        target = paneThreadReturnHostForNavigation(target, true, "A", live)
        assertNull(target) // Presenting a session consumes the old visit.
        target = paneThreadReturnHostForNavigation("B", true, null, live)
        assertEquals("B", target)
        assertEquals("B", paneThreadReturnHostForNavigation(target, true, null, live))
    }

    @Test fun unrelatedNavigationAndClosedSessionsCannotKeepAReturnRoute() {
        val live = setOf("A", "B")
        assertNull(paneThreadReturnHostForNavigation("A", false, null, live)) // Tab change.
        assertNull(paneThreadReturnHostForNavigation("A", true, "B", live)) // Another host.
        assertNull(paneThreadReturnHostForNavigation("A", true, null, setOf("B"))) // Closed.
        assertNull(paneThreadReturnHostForNavigation(null, true, null, live)) // Agents tab.
    }
}
