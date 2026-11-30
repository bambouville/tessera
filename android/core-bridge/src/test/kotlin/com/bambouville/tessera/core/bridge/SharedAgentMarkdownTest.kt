package com.bambouville.tessera.core.bridge

import java.io.File

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class SharedAgentMarkdownTest {
    @Test
    fun documentSourcePositionsMatchTheSwiftGoldenVectors() {
        val state = CoreBridge.inspect()
        assumeTrue("host-built shared core unavailable: $state", state is CoreBridgeState.Ready)
        val fixture = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { File(it, "Packages/TesseraCore/Tests/TesseraCoreABITests/Fixtures/markdown-source-positions-v1.json") }
            .first { it.exists() }
        val vectors = JSONArray(fixture.readText())
        val blockKinds = setOf("paragraph", "heading", "quote", "unorderedList", "orderedList", "listItem",
            "codeBlock", "thematicBreak", "table", "tableRow", "tableCell")
        for (index in 0 until vectors.length()) {
            val vector = vectors.getJSONObject(index)
            val source = vector.getString("source")
            val document = checkNotNull(SharedAgentMarkdown.parseDocument(source))
            val actual = mutableListOf<Triple<String, Int?, Int?>>()
            val destinations = mutableListOf<String>()
            fun collect(nodes: List<SharedAgentMarkdownNode>) {
                for (node in nodes) {
                    if (node.kind in blockKinds) actual += Triple(node.kind, node.sourceStartLine, node.sourceEndLine)
                    else {
                        assertNull(node.sourceStartLine)
                        assertNull(node.sourceEndLine)
                    }
                    if (node.kind == "link") node.destination?.let { destinations += it }
                    collect(node.children)
                }
            }
            collect(document.blocks)
            val ranges = vector.getJSONArray("ranges")
            val expected = (0 until ranges.length()).map { item ->
                val range = ranges.getJSONObject(item)
                Triple(range.getString("kind"), range.getInt("sourceStartLine"), range.getInt("sourceEndLine"))
            }
            assertEquals(vector.getString("name"), expected, actual)
            vector.optJSONArray("destinations")?.let { values ->
                assertEquals((0 until values.length()).map { values.getString(it) }, destinations)
            }
            // Distinct caches: a document's source fields never reach transcript output.
            val transcript = checkNotNull(SharedAgentMarkdown.parse(source))
            fun hasSource(nodes: List<SharedAgentMarkdownNode>): Boolean = nodes.any {
                it.sourceStartLine != null || it.sourceEndLine != null || hasSource(it.children)
            }
            assertFalse(hasSource(transcript.blocks))
        }
    }

    @Test
    fun decoderAcceptsOptionalOriginalSourceLinesAndRejectsInvalidRanges() {
        fun json(start: Any? = null, end: Any? = null): String {
            val node = JSONObject().put("kind", "paragraph")
            if (start != null) node.put("sourceStartLine", start)
            if (end != null) node.put("sourceEndLine", end)
            return JSONObject().put("blocks", JSONArray().put(node)).put("truncated", false).toString()
        }
        val positioned = checkNotNull(SharedAgentMarkdown.decodeJSONForTesting(json(3, 5))).blocks.single()
        assertEquals(3, positioned.sourceStartLine)
        assertEquals(5, positioned.sourceEndLine)
        val absent = checkNotNull(SharedAgentMarkdown.decodeJSONForTesting(json())).blocks.single()
        assertNull(absent.sourceStartLine)
        assertNull(absent.sourceEndLine)
        for ((start, end) in listOf(0 to 1, 3 to 2, -1 to 3)) {
            assertNull(SharedAgentMarkdown.decodeJSONForTesting(json(start, end)))
        }
        assertNull(SharedAgentMarkdown.decodeJSONForTesting(json(1)))
        assertNull(SharedAgentMarkdown.decodeJSONForTesting(json(end = 1)))
        assertNull(SharedAgentMarkdown.decodeJSONForTesting(json("3", 5)))
        assertNull(SharedAgentMarkdown.decodeJSONForTesting(json(3, 5.5)))
    }

    @Test
    fun aBareWebAddressArrivesAsALinkFromTheSharedParser() {
        val state = CoreBridge.inspect()
        assumeTrue("host-built shared core unavailable: $state", state is CoreBridgeState.Ready)
        val paragraph = checkNotNull(SharedAgentMarkdown.parseDocument("See https://example.com/docs.")).blocks.single()
        assertEquals(listOf("text", "link", "text"), paragraph.children.map { it.kind })
        assertEquals("https://example.com/docs", paragraph.children[1].destination)
        assertEquals(".", paragraph.children[2].text)
    }

    @Test
    fun decodesTheSharedMarkdownJSONWithoutImplementingMarkdownLocally() {
        val json = JSONObject()
            .put("blocks", JSONArray().put(
                JSONObject()
                    .put("kind", "heading")
                    .put("level", 1)
                    .put("children", JSONArray().put(JSONObject().put("kind", "text").put("text", "Heading"))),
            ))
            .put("truncated", false)
            .toString()

        val document = SharedAgentMarkdown.decodeJSONForTesting(json)
        assertEquals("heading", document?.blocks?.single()?.kind)
        assertEquals(1, document?.blocks?.single()?.level)
        assertEquals("Heading", document?.blocks?.single()?.children?.single()?.text)
        assertFalse(document?.truncated ?: true)
    }

    @Test
    fun decoderRejectsOverdeepOrOverlargeNativeTrees() {
        fun deep(level: Int): JSONObject = JSONObject().put("kind", "paragraph").put(
            "children",
            if (level == 0) JSONArray() else JSONArray().put(deep(level - 1)),
        )
        assertNull(SharedAgentMarkdown.decodeJSONForTesting(JSONObject().put("blocks", JSONArray().put(deep(26))).put("truncated", false).toString()))

        val nodes = JSONArray()
        repeat(8_193) { nodes.put(JSONObject().put("kind", "text").put("text", "x")) }
        assertNull(SharedAgentMarkdown.decodeJSONForTesting(JSONObject().put("blocks", nodes).put("truncated", false).toString()))
    }

    @Test
    fun clippingStopsBeforeAPartialUTF8Scalar() {
        val source = "a".repeat(128 * 1024 - 1) + "🙂"
        val (bytes, clipped) = SharedAgentMarkdown.clippedInputForNative(source)
        assertTrue(clipped)
        assertEquals("a".repeat(128 * 1024 - 1), bytes.decodeToString())
    }

    @Test
    fun parseCacheIsLeastRecentlyUsedAndByteBounded() {
        fun document(text: String) = SharedAgentMarkdownDocument(
            listOf(SharedAgentMarkdownNode("paragraph", children = listOf(SharedAgentMarkdownNode("text", text = text)))),
            truncated = false,
        )
        val cache = SharedAgentMarkdownCache(64 * 1024)
        val first = document("first")
        cache.put("first", first)
        repeat(200) { cache.put("filler-$it ".repeat(20), document("filler $it")) }
        assertTrue("retained bytes must stay within the budget", cache.bytes <= 64 * 1024)
        assertNull("the least recently used entry is evicted first", cache["first"])

        val control = document("control")
        cache.put("kept", first)
        cache.put("control", control)
        // ~700 estimated bytes each: 200 inserts turn the 64 KiB cache over
        // twice, so only access order can keep "kept" resident.
        repeat(200) {
            assertTrue(cache["kept"] === first) // Touching keeps it most recently used.
            cache.put("more-$it ".repeat(20), document("more $it"))
        }
        assertTrue(cache["kept"] === first)
        assertNull("an untouched entry of the same age is evicted", cache["control"])
        cache.put("huge", document("x".repeat(20_000)))
        assertNull("an entry over a quarter of the budget is not retained", cache["huge"])

        cache.put("medium", document("m".repeat(4_000)))
        assertTrue(cache["medium"] != null)
        cache.resize(16 * 1024)
        assertTrue("shrinking trims to the new budget", cache.bytes <= 16 * 1024)
        assertNull("entries over a quarter of the new budget go", cache["medium"])
        cache.clear()
        assertEquals(0, cache.size)
        assertEquals(0, cache.bytes)
    }
}
