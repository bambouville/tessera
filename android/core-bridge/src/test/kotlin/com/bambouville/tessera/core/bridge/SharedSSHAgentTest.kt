package com.bambouville.tessera.core.bridge

import java.io.File
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test

class SharedSSHAgentTest {
    @Test fun sharedProtocolVectors() {
        val fixture = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { File(it, "Packages/TesseraCore/Tests/TesseraCoreABITests/Fixtures/ssh-agent-v1.json") }
            .first { it.exists() }
        NativeLibraries.ensureLoaded()
        val vectors = JSONArray(fixture.readText())
        for (index in 0 until vectors.length()) {
            val vector = vectors.getJSONObject(index)
            val bytes = vector.getJSONObject("request").toString().encodeToByteArray()
            val actual = org.json.JSONObject(NativeSSHAgentBindings.exchange(bytes.toDirectBuffer(), bytes.size))
            assertTrue(vector.getString("name"), structurallyEqual(actual, vector.getJSONObject("response")))
        }
    }
    @Test fun maximumFrameByteAtATimeHasConstantBridgeCallsAndLinearCopies() {
        val reader = SharedSSHAgent.FrameReader()
        val byte = ByteArray(1)
        var frames = emptyList<ByteArray>()
        for (value in byteArrayOf(0,4,0,0)) { byte[0] = value; assertTrue(reader.feed(byte).isEmpty()) }
        repeat(262144) { byte[0] = 27; frames = reader.feed(byte) }
        assertEquals(1, frames.size)
        assertArrayEquals(ByteArray(262144) { 27 }, frames.single())
        assertEquals(1L, reader.bridgeValidationCalls)
        assertEquals(262148L, reader.copiedBytes)
        assertNull(reader.incompleteGeneration)
        reader.finish()
    }

    @Test fun partialFrameGenerationDoesNotRenewWhileBytesTrickle() {
        val reader = SharedSSHAgent.FrameReader()
        reader.feed(byteArrayOf(0))
        val initial = requireNotNull(reader.incompleteGeneration)
        for (byte in byteArrayOf(0,0,3,1,2)) {
            reader.feed(byteArrayOf(byte))
            assertEquals(initial, reader.incompleteGeneration)
        }
        reader.feed(byteArrayOf(3))
        assertNull(reader.incompleteGeneration)
        reader.feed(byteArrayOf(0))
        assertNotEquals(initial, reader.incompleteGeneration)
    }

    @Test fun sharedFramingAssemblyVectors() {
        val fixture = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { File(it, "Packages/TesseraCore/Tests/TesseraCoreABITests/Fixtures/ssh-agent-framing-v1.json") }.first { it.exists() }
        val vectors = JSONArray(fixture.readText())
        for (index in 0 until vectors.length()) {
            val vector = vectors.getJSONObject(index)
            val bytes = java.io.ByteArrayOutputStream()
            val expectedFrames = vector.getJSONArray("frames")
            for (frameIndex in 0 until expectedFrames.length()) {
                val frame = expectedFrames.getJSONObject(frameIndex)
                val header = frame.getJSONArray("header")
                for (headerIndex in 0 until header.length()) bytes.write(header.getInt(headerIndex))
                bytes.write(ByteArray(frame.getInt("body")) { 27 })
            }
            val reader = SharedSSHAgent.FrameReader()
            val frames = mutableListOf<ByteArray>()
            val wire = bytes.toByteArray()
            val sizes = vector.getJSONArray("chunks")
            var offset = 0
            var chunkIndex = 0
            var fatal = false
            try {
                while (offset < wire.size) {
                    val count = minOf(sizes.getInt(chunkIndex++ % sizes.length()), wire.size - offset)
                    frames += reader.feed(wire.copyOfRange(offset, offset + count))
                    offset += count
                }
                reader.finish()
            } catch (_: IllegalArgumentException) { fatal = true }
            assertEquals(vector.getString("name"), vector.getBoolean("fatal"), fatal)
            if (!fatal) {
                val lengths = vector.getJSONArray("lengths")
                assertEquals(lengths.length(), frames.size)
                frames.forEachIndexed { frameIndex, frame ->
                    assertEquals(lengths.getInt(frameIndex), frame.size)
                    assertTrue(frame.all { it == 27.toByte() })
                }
            }
        }
    }

    @Test fun partialAndManyFrames() {
        val reader = SharedSSHAgent.FrameReader()
        assertTrue(reader.feed(byteArrayOf(0, 0)).isEmpty())
        val frames = reader.feed(byteArrayOf(0,1,11,0,0,0,1,11))
        assertEquals(2, frames.size)
        frames.forEach { assertEquals(SSHAgentRequest.Identities, SharedSSHAgent.parse(it)) }
        reader.finish()
    }
    @Test fun truncationAndOversizeFailClosed() {
        val reader = SharedSSHAgent.FrameReader()
        reader.feed(byteArrayOf(0,0,0))
        assertThrows(IllegalArgumentException::class.java) { reader.finish() }
        assertThrows(IllegalArgumentException::class.java) { reader.feed(byteArrayOf(0)) }
        assertThrows(IllegalStateException::class.java) { reader.feed(byteArrayOf(0,0,0,1,11)) }
    }
}

// Android's org.json has no JSONObject.similar; compare only portable accessors.
private fun structurallyEqual(a: Any?, b: Any?): Boolean = when {
    a === org.json.JSONObject.NULL || a == null -> b === org.json.JSONObject.NULL || b == null
    a is org.json.JSONObject && b is org.json.JSONObject -> {
        val keys = a.keys().asSequence().toSet()
        keys == b.keys().asSequence().toSet() && keys.all { structurallyEqual(a.get(it), b.get(it)) }
    }
    a is JSONArray && b is JSONArray -> a.length() == b.length() &&
        (0 until a.length()).all { structurallyEqual(a.get(it), b.get(it)) }
    a is Number && b is Number -> java.math.BigDecimal(a.toString()).compareTo(java.math.BigDecimal(b.toString())) == 0
    else -> a == b
}
