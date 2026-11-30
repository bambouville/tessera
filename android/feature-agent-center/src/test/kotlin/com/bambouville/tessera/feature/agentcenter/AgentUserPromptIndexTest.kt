package com.bambouville.tessera.feature.agentcenter

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentUserPromptIndexTest {
    private fun prompt(id: String, sequence: Long? = null, text: String? = null) =
        AgentUserPrompt(id, sequence = sequence?.toString(), seekToken = sequence?.let { "seek-$it" }, line = "line $id", text = text, longer = text != null)

    @Test fun aScanFinishesExactOnlyWhenTheHostRunsOutBeforeTheCap() {
        var index = AgentUserPromptIndex().beginScan()
        index = index.appendScan(listOf(prompt("p9", 9), prompt("p8", 8)), finished = false)
        assertFalse(index.stops(finished = false))
        index = index.appendScan(listOf(prompt("p8", 8), prompt("p7", 7)), finished = true)
        assertEquals(listOf("p9", "p8", "p7"), index.scanned.map { it.recordID })
        assertTrue(index.scanComplete); assertFalse(index.capped); assertTrue(index.stops(finished = true))
    }

    @Test fun aScanStopsAtTwoThousandPromptsAndSaysOlderOnesExist() {
        val found = (0 until 2_005).map { prompt("p$it", (3_000 - it).toLong()) }
        val index = AgentUserPromptIndex().beginScan().appendScan(found, finished = false)
        assertEquals(AgentUserPromptIndex.MAXIMUM_PROMPTS, index.scanned.size)
        assertTrue(index.capped); assertFalse(index.scanComplete); assertTrue(index.stops(finished = false))
        // Exactly the cap with more to read is capped too.
        val exact = AgentUserPromptIndex().beginScan().appendScan(found.take(2_000), finished = false)
        assertTrue(exact.capped)
    }

    @Test fun wholePromptsPastTheTextBudgetKeepTheirLineAndStayExpandable() {
        val big = "x".repeat(1_048_576)
        val index = AgentUserPromptIndex().beginScan()
            .appendScan(listOf(prompt("a", 3, big), prompt("b", 2, big), prompt("c", 1, big)), finished = true)
        assertEquals(listOf(big, big, null), index.scanned.map { it.text })
        assertTrue(index.scanned.last().longer)
    }

    @Test fun oversizedPreviewsStopAtTheRetentionBudgetBeforeTheRecordCap() {
        val line = "x".repeat(8_192)
        val prompts = (1..1_000).map { AgentUserPrompt("r$it", line = line) }
        val index = AgentUserPromptIndex().beginScan().appendScan(prompts, finished = true)
        assertTrue(index.capped)
        assertFalse(index.scanComplete)
        assertTrue(index.scanned.size in 1 until prompts.size)
        assertTrue(index.retainedBytes <= AgentUserPromptIndex.MAXIMUM_RETAINED_BYTES)
    }

    @Test fun loadedPromptsMergeByRecordAroundTheScan() {
        val index = AgentUserPromptIndex().beginScan()
            .appendScan(listOf(prompt("p3", 30), prompt("p2", 20), prompt("p1", 10)), finished = true)
        // Loaded: the scan's p2 (without a position), a prompt the scan lacks
        // between p2 and p3, p3, and one sent after the scan.
        val loaded = listOf(AgentUserPrompt("p2", line = "loaded p2"), AgentUserPrompt("x", line = "x"),
            AgentUserPrompt("p3", line = "loaded p3"), AgentUserPrompt("new", line = "new"))
        val merged = index.merged(loaded)
        assertEquals(listOf("p1", "p2", "x", "p3", "new"), merged.map { it.recordID })
        assertEquals("loaded p2", merged[1].line)
        assertEquals("20", merged[1].sequence)
        assertEquals("seek-20", merged[1].seekToken)
        // Without a scan, loaded history is the whole list.
        assertEquals(loaded, AgentUserPromptIndex().merged(loaded))
    }

    @Test fun theNewestStayWhenLoadedHistoryAddsPastTheCap() {
        val index = AgentUserPromptIndex().beginScan()
            .appendScan((0 until 2_000).map { prompt("s$it", (5_000 - it).toLong()) }, finished = false)
        val merged = index.merged(listOf(prompt("s0", 5_000), AgentUserPrompt("newest", line = "newest")))
        assertEquals(AgentUserPromptIndex.MAXIMUM_PROMPTS, merged.size)
        assertEquals("newest", merged.last().recordID)
        assertEquals("s1998", merged.first().recordID)
    }

    @Test fun theBarFollowsTheReaderAndWrapsPastTheFirstPrompt() {
        val loaded = listOf(AgentUserPrompt("u1", line = "1"), AgentUserPrompt("u2", line = "2"), AgentUserPrompt("u3", line = "3"))
        val list = agentPromptList(loaded, null, hasOlder = false)
        val order = listOf("u1", "a1", "u2", "a2", "u3", "a3")
        val positions = agentPromptReadingPositions(list, order, null)
        assertEquals(2, agentPromptBarShown(list, null, followingLatest = true, firstVisibleRecordID = "a1", readingPositions = positions))
        assertEquals(1, agentPromptBarShown(list, null, followingLatest = false, firstVisibleRecordID = "a2", readingPositions = positions))
        assertEquals(0, agentPromptBarShown(list, null, followingLatest = false, firstVisibleRecordID = "u1", readingPositions = positions))
        // A tap's held step wins over the place.
        assertEquals(0, agentPromptBarShown(list, "u1", followingLatest = true, firstVisibleRecordID = "a3", readingPositions = positions))
        // Above every prompt: the latest.
        assertEquals(2, agentPromptBarShown(list, null, followingLatest = false, firstVisibleRecordID = "top", readingPositions = positions))
        assertTrue(list.exact); assertFalse(list.loadedOnly)
        // Older history unloaded and no scan: loaded only, inexact.
        val partial = agentPromptList(loaded, null, hasOlder = true)
        assertTrue(partial.loadedOnly); assertFalse(partial.exact)
        // Above the loaded prompts of a scanned list: the scan's prompt before them.
        val scanned = AgentUserPromptIndex().beginScan()
            .appendScan(listOf(prompt("u3", 30), prompt("u2", 20), prompt("u1", 10), prompt("u0", 5)), finished = true)
        val withScan = agentPromptList(loaded, scanned, hasOlder = true)
        assertEquals(0, agentPromptBarShown(withScan, null, false, "top", agentPromptReadingPositions(withScan, listOf("top") + order, null)))
        assertTrue(withScan.exact)
    }

    @Test fun detachedFileWindowUsesItsGenerationAndKeepsOldestAtTheFront() {
        val index = AgentUserPromptIndex().beginScan().appendScan(
            listOf(prompt("claude-chain:g:100", 100), prompt("claude-chain:g:80", 80)), finished = false)
        val list = agentPromptList(listOf(prompt("claude-chain:g:1", 1), prompt("claude-chain:g:2", 2)), index, hasOlder = true)
        assertEquals(listOf("claude-chain:g:1", "claude-chain:g:2", "claude-chain:g:80", "claude-chain:g:100"),
            list.entries.map { it.recordID })
        val stale = agentPromptList(listOf(prompt("claude-chain:new:1", 1)), index, hasOlder = false, hasNewer = true)
        assertEquals(listOf("claude-chain:new:1"), stale.entries.map { it.recordID })
        assertTrue(stale.loadedOnly)
        assertFalse(stale.exact)
    }

    @Test fun assistantOnlyViewportUsesTheScannedPromptPrecedingItsFirstRecord() {
        val index = AgentUserPromptIndex().beginScan().appendScan(
            listOf(prompt("claude-chain:g:100", 100), prompt("claude-chain:g:80", 80)), finished = true)
        val list = agentPromptList(emptyList(), index, hasOlder = true)
        val record = "claude-chain:g:90"
        val positions = agentPromptReadingPositions(list, listOf(record), agentPromptTranscriptOrder(record, 90UL))
        assertEquals(0, agentPromptBarShown(list, null, false, record, positions))
    }

    @Test fun directionalActionsHoldTheirDestinationAndOrdinaryTapsStepBack() {
        val count = 5
        var shown = 1
        shown = agentPromptIndexAfterLanding(shown + 1, count, directional = true)
        assertEquals(2, shown)
        shown = agentPromptIndexAfterLanding(shown + 1, count, directional = true)
        assertEquals(3, shown)
        assertEquals(2, agentPromptIndexAfterLanding(shown - 1, count, directional = true))
        assertEquals(2, agentPromptIndexAfterLanding(shown, count, directional = false))
        assertEquals(4, agentPromptIndexAfterLanding(0, count, directional = false))
    }

    @Test fun aLoadedCommandAndLongMultiblockPromptWinOverTheirScanPreviews() {
        val command = "/review " + "a".repeat(620)
        val entry = prompt("command").copy(line = "/review…", longer = true, isCommand = true)
        assertEquals(AgentPromptText(command, true),
            agentPromptFullText(entry, listOf(AgentBlock("", "`${command}`", "text"))))
        val blocks = listOf("A", "B", "C").map { AgentBlock("", it.repeat(6_000), "text") }
        val clipped = prompt("long", text = "A…").copy(textIsIncomplete = true)
        assertEquals(AgentPromptText("A…", false), agentPromptFullText(clipped, emptyList()))
        assertEquals(AgentPromptText(blocks.joinToString("\n\n") { it.body }, true), agentPromptFullText(clipped, blocks))
    }

    @Test fun promptSegmentsSplitFencedCode() {
        val segments = agentPromptSegments("Look at this:\n\n```swift\nlet a = 1\n```\n\nThanks")
        assertEquals(listOf(false to "Look at this:", true to "let a = 1", false to "Thanks"), segments)
    }

    @Test fun hostReplyEntriesKeepExactOrdersAndDecodeAppleDates() {
        val values = JSONArray()
            .put(JSONObject().put("recordID", "r1").put("sequence", java.math.BigInteger("9007199254740993"))
                .put("seekToken", "t").put("displayTime", 780_000_000.5).put("line", "hello")
                .put("text", "hello\nthere").put("longer", true).put("attachments", JSONArray().put("shot.png")).put("isCommand", false))
            .put(JSONObject().put("recordID", "r2").put("sequence", 1.5e17).put("line", "/review").put("isCommand", true))
            .put(JSONObject().put("line", "no id"))
        val entries = agentUserPrompts(values)
        assertEquals(2, entries.size)
        assertEquals("9007199254740993", entries[0].sequence)
        assertEquals(780_000_000_500L + 978_307_200_000L, entries[0].displayTimeMillis)
        assertEquals(listOf("shot.png"), entries[0].attachments)
        assertTrue(entries[0].longer)
        assertNull("a rounded order is dropped", entries[1].sequence)
        assertTrue(entries[1].isCommand)
        assertEquals(AgentSearchResultRow("thread", "r1", "hello", "9007199254740993", null, "t"), entries[0].landing("thread"))
    }
}
