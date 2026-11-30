package com.bambouville.tessera.feature.agentcenter

import org.junit.Assert.*
import org.junit.Test

class AgentTranscriptReplacementTest {
    // Literal twin: Packages/TesseraCore/Tests/TesseraAgentCoreTests/AgentTranscriptReplacementTests.swift.
    // name|old lower|old upper|budget|old:new overlap orders|lane,first,last,older,newer,head,step;...
    private val cases = """
    bottom_removed|20|39|3|30:30|bootstrap,30,35,true,false,true,before;before,20,29,true,true,true,release
    top_removed|20|39|3|39:39|bootstrap,30,39,true,false,true,before;before,21,29,true,true,true,before;before,10,19,true,true,true,release
    both_removed|20|39|3|30:30|bootstrap,30,35,true,false,true,before;before,21,29,true,true,true,before;before,10,19,true,true,true,release
    range_larger_than_window|0|99|2|99:99|bootstrap,90,99,true,false,true,before;before,80,89,true,true,true,release
    single_segment_budget|0|99|1|99:99|bootstrap,90,99,true,false,true,release
    conversation_shorter|20|39|3|none|bootstrap,0,9,false,false,true,release
    missing_first_is_bounded|0|99|2|99:99|bootstrap,90,99,true,false,true,before;before,81,89,true,true,true,release
    rebased_with_overlap|1200|1499|4|1499:1000|bootstrap,901,1000,true,false,true,before;before,801,900,true,true,true,before;before,701,800,true,true,true,release
    rebased_without_overlap|1200|1499|3|none|bootstrap,901,1000,true,false,true,before;before,801,900,true,true,true,before;before,701,800,true,true,true,release
    rewind|500|599|3|none|bootstrap,90,99,true,false,true,before;before,80,89,true,true,true,before;before,70,79,true,true,true,release
    stable|200|499|4|499:499|bootstrap,400,499,true,false,true,before;before,300,399,true,true,true,before;before,200,299,true,true,true,release
    unknown_identity|20|49|4|none|bootstrap,40,49,true,false,true,before;before,30,39,true,true,true,before;before,20,29,true,true,true,release
    empty_rebased|500|599|2|none|bootstrap,-,-,true,false,true,before;before,70,79,true,true,true,release
    """.trimIndent()

    @Test fun literalPolicyTable() {
        for (line in cases.lines()) {
            val fields = line.split('|')
            val name = fields[0]
            val budget = fields[3].toInt()
            val policy = AgentTranscriptReplacement("same", fields[1].toULong(), fields[2].toULong(), budget, "old-first")
            val overlap = fields[4].split(':').mapNotNull { it.toULongOrNull() }
            val previous = if (overlap.size == 2) mapOf("anchor" to overlap[0]) else emptyMap()
            val retained = mutableListOf<String>()
            for ((index, raw) in fields[5].split(';').withIndex()) {
                val input = raw.split(',')
                val lane = input[0]
                val id = "s$index"
                when (lane) {
                    "bootstrap" -> { retained.clear(); retained.add(id) }
                    "before" -> retained.add(0, id)
                }
                val head = input[5].toBoolean()
                val first = input[1].toULongOrNull(); val last = input[2].toULongOrNull()
                val records = if (first != null && last != null) (first..last).map { order ->
                    (if (overlap.size == 2 && order == overlap[1]) "anchor" else if (order == policy.first) "old-first" else "new-$order") to order
                } else emptyList()
                policy.observe("same", lane, id, first, last, retained,
                    input[3].toBoolean(), !head && input[4].toBoolean(), head,
                    AgentTranscriptOrderSpace.between(previous, records), records.map { it.first })
                assertEquals(name, input[6], policy.step.name.lowercase())
                assertTrue(name, policy.pages <= budget)
            }
            assertEquals(name, AgentTranscriptReplacement.Step.RELEASE, policy.step)
            policy.observe("same", "before", "late", 0uL, 1uL, listOf("late"), false, true, false)
            assertEquals(name, AgentTranscriptReplacement.Step.RELEASE, policy.step)
        }
    }

    @Test fun interruptedBootstrapKeepsPositionsWithRowsBefore() {
        val presented = AgentTranscriptPositions().applying("same", "bootstrap", "old", (10..19).map { "r$it" to it.toULong() },
            setOf("old"), emptyList(), false, "old")
        val staged = presented.applying("same", "bootstrap", "next", (30..39).map { "r$it" to it.toULong() },
            setOf("next"), emptyList(), false, "next")
        assertEquals(10uL, presented.position("r10"))
        assertEquals(19uL, presented.position("r19"))
        assertNull(staged.position("r10"))
        assertEquals(39uL, staged.position("r39"))
    }

    @Test fun positionIndexKeepsPresentedBridgeAfterHeadRoll() {
        var positions = AgentTranscriptPositions().applying("same", "bootstrap", "head", (10..19).map { "r$it" to it.toULong() },
            setOf("head"), emptyList(), false, "head")
        positions = positions.applying("same", "before", "older", (0..9).map { "r$it" to it.toULong() },
            setOf("head", "older"), emptyList(), false, "head")
        positions = positions.applying("same", "head", "head-15", (15..24).map { "r$it" to it.toULong() },
            setOf("head", "older", "head-15"), emptyList(), false, "head-15")
        positions = positions.applying("same", "head", "head-21", (21..30).map { "r$it" to it.toULong() },
            setOf("head", "older", "head-21"), emptyList(), true, "head-21")
        assertEquals(20uL, positions.position("r20"))
        assertEquals(30uL, positions.position("r30"))
    }

    @Test fun orderSpaceUsesAllOverlapsAndCheckedArithmetic() {
        assertEquals(AgentTranscriptOrderSpace.Unknown, AgentTranscriptOrderSpace.between(mapOf("a" to 500uL, "b" to 600uL),
            listOf("a" to 1uL, "b" to 2uL)))
        val down = AgentTranscriptOrderSpace.between(mapOf("a" to ULong.MAX_VALUE), listOf("a" to 0uL))
        assertEquals(0uL, down.translate(ULong.MAX_VALUE))
        assertNull(down.translate(ULong.MAX_VALUE - 1uL))
        val up = AgentTranscriptOrderSpace.between(mapOf("a" to 0uL), listOf("a" to ULong.MAX_VALUE))
        assertEquals(ULong.MAX_VALUE, up.translate(0uL))
        assertNull(up.translate(1uL))
        assertEquals(AgentTranscriptOrderSpace.Unknown, AgentTranscriptOrderSpace.between(mapOf("a" to 1uL), emptyList()))
    }

    @Test fun sourceChangeReleases() {
        val policy = AgentTranscriptReplacement("old", 1uL, 2uL, 2)
        policy.observe("new", "bootstrap", "s", 1uL, 2uL, listOf("s"), true, false, true)
        assertEquals(AgentTranscriptReplacement.Step.RELEASE, policy.step)
        assertEquals(8_000L, AgentTranscriptReplacement.DEADLINE_MILLIS)
    }
}
