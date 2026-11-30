package com.bambouville.tessera.feature.agentcenter

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentOpenTimingTest {
    private var now = 0L
    private fun advance(millis: Long) { now += millis * 1_000_000 }

    @Test fun stagesAndHostCostsAddUpWithoutContent() {
        val timing = AgentOpenTiming(initial = true, concurrent = 3, clock = { now })
        advance(5); timing.enter("connection")
        advance(400); timing.enter("resolve")
        advance(30); timing.enter("pageRead")
        val page = AgentIngestionConnection.Reply(
            JSONObject().put("kind", "page.end").put("records", 100).put("bytesRead", 131_116_768L),
            wire = ByteArray(1234),
            timing = AgentIngestionConnection.ReadTiming(busyRetries = 2, queuedNanos = 150_000_000,
                hostWaitNanos = 1_600_000_000, streamNanos = 4_000_000, frameBytes = 1234))
        advance(1760); timing.note(page); timing.enter("pageCommit")
        advance(20)
        val fields = timing.fields("claude", "latest", "ok")
        assertEquals("2215", fields["totalMs"])
        assertEquals("binding:5,connection:400,resolve:30,pageRead:1760,pageCommit:20", fields["stages"])
        assertEquals("1", fields["pages"]); assertEquals("2", fields["busy"])
        assertEquals("150", fields["queuedMs"]); assertEquals("1600", fields["hostWaitMs"]); assertEquals("4", fields["streamMs"])
        assertEquals("131116768", fields["hostReadBytes"]); assertEquals("100", fields["records"])
        assertEquals("1234", fields["frameBytes"]); assertEquals("3", fields["concurrent"])
        assertEquals("true", fields["initial"]); assertEquals("ok", fields["result"])
        // Only fixed tokens and numbers: no paths, titles or host names can appear.
        fields.values.forEach { assertTrue(it, it.matches(Regex("[A-Za-z0-9:,_.-]*"))) }
    }

    @Test fun optionalHostCountersAggregateIntegersAndKeepZeroDistinctFromUnavailable() {
        val timing = AgentOpenTiming(initial = true, concurrent = 0, clock = { now })
        fun note(host: Any?) = timing.note(AgentIngestionConnection.Reply(JSONObject().put("kind", "page.end").putOpt("timing", host)))
        note(null)
        note("invalid")
        assertFalse(timing.fields("pi", "latest", "ok").containsKey("hostSlices"))
        note(JSONObject().put("queueMs", 0).put("runMs", 7).put("slices", 2).put("indexMs", "9"))
        note(JSONObject().put("queueMs", -1).put("runMs", 4L).put("slices", 0.5).put("indexMs", JSONObject.NULL))
        val fields = timing.fields("pi", "latest", "ok")
        assertEquals("0", fields["hostQueueMs"])
        assertEquals("11", fields["hostRunMs"])
        assertEquals("2", fields["hostSlices"])
        assertFalse(fields.containsKey("hostIndexMs"))
    }

    @Test fun onlyOpensAndSlowReadsAreWorthALine() {
        val quick = AgentOpenTiming(initial = false, concurrent = 0, clock = { now })
        advance(999)
        assertFalse(quick.worthLogging)
        advance(1)
        assertTrue(quick.worthLogging)
        assertTrue(AgentOpenTiming(initial = true, concurrent = 0, clock = { now }).worthLogging)
    }
}
