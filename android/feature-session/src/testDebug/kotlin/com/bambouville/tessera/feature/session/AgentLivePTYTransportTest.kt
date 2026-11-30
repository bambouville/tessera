package com.bambouville.tessera.feature.session

import java.util.Base64
import org.junit.Assert.*
import org.junit.Test

class AgentLivePTYTransportTest {
    @Test fun sixtyFourKiBUploadUsesBoundedLinesAndReassembles() {
        val payload = ByteArray(64 * 1024) { (it % 256).toByte() }
        val commands = AgentLivePTYTransport.uploadCommands(Base64.getEncoder().encodeToString(payload),
            "/tmp/tessera-agent-live-test/helper.py")
        val reconstructed = StringBuilder()
        for ((index, command) in commands.withIndex()) {
            assertTrue(command.encodeToByteArray().size <= 512)
            val token = "TESSERA_DONE_0123456789_$index"
            val line = AgentLivePTYTransport.line(command, 5, token)
            assertTrue(line.encodeToByteArray().size <= 1000)
            assertEquals(1, line.count { it == '\n' })
            assertFalse("terminal echo must not acknowledge a chunk", line.contains(token))
            if (command.startsWith("printf %s '")) reconstructed.append(command.removePrefix("printf %s '").substringBefore("' >>"))
        }
        assertArrayEquals(payload, Base64.getDecoder().decode(reconstructed.toString()))
    }
    @Test fun oversizedLinesFailAndContinuationPromptIsDiagnosed() {
        try { AgentLivePTYTransport.line("x".repeat(1000), 5, "token"); fail("oversize line accepted") }
        catch (_: IllegalArgumentException) { }
        assertTrue(AgentLivePTYTransport.continuationPrompt("echo\r\n\u001b[?2004h> "))
        assertFalse(AgentLivePTYTransport.continuationPrompt("echo\r\nfixture$ "))
        assertNull(AgentLivePTYTransport.exitStatus("TESSERA_DONE_x=", "TESSERA_DONE_x"))
        assertNull(AgentLivePTYTransport.exitStatus("TESSERA_DONE_x=0", "TESSERA_DONE_x"))
        assertNull(AgentLivePTYTransport.exitStatus("TESSERA_DONE_x=0\r", "TESSERA_DONE_x"))
        assertEquals(0, AgentLivePTYTransport.exitStatus("TESSERA_DONE_x=0\r\n", "TESSERA_DONE_x"))
        assertEquals(12, AgentLivePTYTransport.exitStatus("TESSERA_DONE_x=12\n", "TESSERA_DONE_x"))
    }
}
