package com.bambouville.tessera.core.bridge

import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class SharedPaneThreadChipNativeTest {
    @Before fun nativeCore() {
        assumeTrue("host-built core required", CoreBridge.inspect() is CoreBridgeState.Ready)
    }

    @Test fun finalTableRoutesAndPhoneVariantUseSharedCore() {
        fun project(input: SharedPaneThreadChip.Input) = SharedPaneThreadChip.project(input)
        assertEquals("thread", project(SharedPaneThreadChip.Input(status = "working")).route)
        assertEquals("idle", project(SharedPaneThreadChip.Input(status = "idle")).state)
        val other = project(SharedPaneThreadChip.Input(status = "working", waiting = 1))
        assertEquals("list", other.route); assertEquals("working", other.state); assertEquals(1, other.waiting)
        val own = project(SharedPaneThreadChip.Input(status = "waitingForInput", ownTone = "waiting", waiting = 1))
        assertEquals("thread", own.route); assertEquals("needsYou", own.state); assertEquals(0, own.waiting)
        assertFalse(project(SharedPaneThreadChip.Input()).visible)
        assertEquals("list", project(SharedPaneThreadChip.Input(finished = 1)).route)
        assertNull(project(SharedPaneThreadChip.Input(enabled = false, status = "working", failed = 1)).state)
        assertFalse(project(SharedPaneThreadChip.Input(enabled = false, status = "working")).visible)
        val phone = project(SharedPaneThreadChip.Input(status = "working", waiting = 9, compact = true))
        assertEquals("thread", phone.route); assertEquals(0, phone.waiting)
        assertFalse(project(SharedPaneThreadChip.Input(waiting = 1, compact = true)).visible)
    }

    @Test fun roundTwoColourCountsAndMotionUseNativeProjection() {
        for ((status, state, tone) in listOf(
            Triple("working", "working", "green"), Triple("finished", "finished", "green"),
            Triple("idle", "idle", "neutral"), Triple("waitingForInput", "needsYou", "amber"),
            Triple("unavailable", "failed", "red"))) {
            for (waiting in listOf(0, 1, 4)) for (compact in listOf(false, true)) {
                for (reduced in listOf(false, true)) for (active in listOf(false, true)) {
                    val chip = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = status,
                        lifecycleEvents = if (state == "failed") listOf("StopFailure") else emptyList(),
                        waiting = waiting, failed = 2, finished = 3, compact = compact, reduceMotion = reduced, active = active))
                    assertEquals(state, chip.state)
                    assertEquals(if (compact) tone else if (waiting > 0 || state == "needsYou") "amber" else "red", chip.glyphTone)
                    assertEquals(state == "working" && !reduced && active, chip.breathes)
                    assertEquals(state == "working" && reduced, chip.workingMark)
                    val expected = if (compact) emptyList() else listOfNotNull(
                        SharedPaneThreadChip.CountGlyph("waiting", waiting, "amber").takeIf { waiting > 0 },
                        SharedPaneThreadChip.CountGlyph("failed", 2, "red"), SharedPaneThreadChip.CountGlyph("finished", 3, "green"))
                    assertEquals(expected, chip.countGlyphs)
                    assertEquals(if (compact) "thread" else "list", chip.route)
                }
            }
        }
        val own = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", ownTone = "waiting", waiting = 1))
        assertEquals("green", own.glyphTone); assertTrue(own.countGlyphs.isEmpty())
        assertEquals("neutral", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", waiting = -1)).glyphTone)
        assertEquals("amber", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(waiting = 2)).glyphTone)
        assertEquals("amber", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(enabled = false, status = "working", waiting = 2)).glyphTone)
        for (input in listOf(SharedPaneThreadChip.Input(), SharedPaneThreadChip.Input(enabled = false, status = "working"))) {
            assertNull(SharedPaneThreadChip.project(input).glyphTone)
        }
        for (transport in listOf("raw ssh", "raw mosh", "ssh+tmux", "mosh+tmux", "restarted")) {
            assertEquals(transport, "thread", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working")).route)
        }
    }

    @Test fun mostUrgentOwnStateOrDisplayedCountSetsSparkleAndCapsuleTone() {
        for (status in listOf(null, "working", "finished", "idle", "waitingForInput", "unavailable")) {
            for (waiting in listOf(0, 1)) for (failed in listOf(0, 2)) for (finished in listOf(0, 3)) {
                for (reduced in listOf(false, true)) for (active in listOf(false, true)) {
                    val chip = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = status,
                        lifecycleEvents = if (status == "unavailable") listOf("StopFailure") else emptyList(),
                        agentWaiting = 0, waiting = waiting, failed = failed, finished = finished,
                        reduceMotion = reduced, active = active))
                    val expected = when {
                        waiting > 0 || status == "waitingForInput" -> "amber"
                        failed > 0 || status == "unavailable" -> "red"
                        finished > 0 || status == "working" || status == "finished" -> "green"
                        status == null -> null
                        else -> "neutral"
                    }
                    assertEquals(expected, chip.glyphTone)
                    assertEquals(status == "working" && !reduced && active, chip.breathes)
                    assertEquals(status == "working" && reduced, chip.workingMark)
                }
            }
        }
        val own = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", ownTone = "waiting", agentWaiting = 1, waiting = 2))
        assertEquals("amber", own.glyphTone); assertEquals(1, own.waiting)
        assertEquals("neutral", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", ownTone = "failed", failed = 1)).glyphTone)
        assertEquals("neutral", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", ownTone = "finished", finished = 1)).glyphTone)
    }

    @Test fun unrelatedOwnProgramCannotHideAnotherAgentThroughNativeProjection() {
        for (compact in listOf(false, true)) {
            val chip = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", programState = "working",
                ownTone = "waiting", agentWaiting = 1, waiting = 2, compact = compact))
            assertEquals("working", chip.state)
            assertEquals(if (compact) "green" else "amber", chip.glyphTone)
            assertEquals(if (compact) 0 else 1, chip.waiting)
        }
    }

    @Test fun lifecycleResultsAreIndependentOfUnreadAttention() {
        assertEquals("finished", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", lifecycleEvents = listOf("Stop", "Notification"))).state)
        assertEquals("failed", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "unavailable", lifecycleEvents = listOf("StopFailure"))).state)
        assertEquals("working", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", lifecycleEvents = listOf("StopFailure", "UserPromptSubmit"))).state)
        assertEquals("idle", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", lifecycleEvents = listOf("Stop", "SessionStart"))).state)
    }

    @Test fun currentReportsOverrideRetainedResultsAndSubtractOnlyOwnTone() {
        for (event in listOf("Stop", "StopFailure")) {
            for (program in listOf("blocked", "working", null)) {
                val tone = if (program == "blocked") "waiting" else null
                val chip = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(
                    status = if (event == "Stop") "idle" else "unavailable",
                    lifecycleEvents = listOf(event), programState = program, ownTone = tone,
                    waiting = 2, failed = 2, finished = 2))
                val expected = when (program) {
                    "blocked" -> "needsYou"
                    "working" -> "working"
                    else -> if (event == "Stop") "finished" else "failed"
                }
                assertEquals(expected, chip.state)
                assertEquals(if (tone == "waiting") 1 else 2, chip.waiting)
                assertEquals(2, chip.failed)
                assertEquals(2, chip.finished)
            }
        }
        for ((event, status, program, tone, expected) in listOf(
            listOf("Stop", "idle", "done", "finished", "finished"),
            listOf("StopFailure", "unavailable", "error", "failed", "failed"))) {
            val chip = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(
                status = status, lifecycleEvents = listOf(event), programState = program, ownTone = tone,
                waiting = 2, failed = 2, finished = 2))
            assertEquals(expected, chip.state)
            assertEquals(2, chip.waiting)
            assertEquals(if (tone == "failed") 1 else 2, chip.failed)
            assertEquals(if (tone == "finished") 1 else 2, chip.finished)
        }
    }

    @Test fun everyStateMotionAndBackgroundVariant() {
        for ((status, expected) in listOf("working" to "working", "finished" to "finished", "waitingForInput" to "needsYou", "idle" to "idle")) {
            for (reduced in listOf(false, true)) for (active in listOf(false, true)) {
                val chip = SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = status, reduceMotion = reduced, active = active))
                assertEquals(expected, chip.state)
                assertEquals(status == "working" && !reduced && active, chip.breathes)
                assertEquals(status == "working" && reduced, chip.workingMark)
            }
        }
        assertEquals("working", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", programState = "done")).state)
        assertEquals("working", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "working", programState = "error")).state)
        assertEquals("failed", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", programState = "error")).state)
        assertEquals("working", SharedPaneThreadChip.project(SharedPaneThreadChip.Input(status = "idle", attention = "needsYou", programState = "working")).state)
    }
}
