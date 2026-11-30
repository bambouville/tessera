package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.SharedSessionBarFit
import com.bambouville.tessera.core.bridge.CoreBridge
import com.bambouville.tessera.core.bridge.CoreBridgeState
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class SessionBarFitTest {
    @Before fun nativeCore() { assumeTrue("host-built core required", CoreBridge.inspect() is CoreBridgeState.Ready) }
    private val controls = listOf(
        SharedSessionBarFit.Control("back", 48.0, true), SharedSessionBarFit.Control("session", 160.0, true),
        SharedSessionBarFit.Control("new", 48.0), SharedSessionBarFit.Control("find", 48.0),
        SharedSessionBarFit.Control("files", 48.0, true), SharedSessionBarFit.Control("agent", 48.0, true),
        SharedSessionBarFit.Control("tunnels", 48.0), SharedSessionBarFit.Control("continue", 48.0), SharedSessionBarFit.Control("disconnect", 48.0))
    private fun fit(width: Double) = SharedSessionBarFit.project(width, controls, 48.0)
    @Test fun exactFitHasNoMore() {
        assertEquals(controls.map { it.id }, fit(544.0).bar); assertTrue(fit(544.0).overflow.isEmpty())
    }
    @Test fun portraitAndZeroKeepPinnedControls() {
        for (width in listOf(0.0, 352.0)) {
            assertEquals(listOf("back", "session", "files", "agent"), fit(width).bar)
            assertEquals(listOf("new", "find", "tunnels", "continue", "disconnect"), fit(width).overflow)
        }
    }
    @Test fun partialFitReservesMoreAndPreservesOrder() {
        assertEquals(listOf("back", "session", "new", "find", "files", "agent"), fit(448.0).bar)
        assertEquals(listOf("tunnels", "continue", "disconnect"), fit(448.0).overflow)
        assertEquals(listOf("continue", "disconnect"), fit(543.0).overflow)
    }
    @Test fun missingControlsAndDifferentWidths() {
        val result = SharedSessionBarFit.project(188.0, listOf(SharedSessionBarFit.Control("session", 100.0, true),
            SharedSessionBarFit.Control("wide", 90.0), SharedSessionBarFit.Control("small", 44.0)), 44.0)
        assertEquals(listOf("session", "small"), result.bar); assertEquals(listOf("wide"), result.overflow)
        assertTrue(SharedSessionBarFit.project(0.0, emptyList(), 48.0).overflow.isEmpty())
    }
}
