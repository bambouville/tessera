package com.bambouville.tessera.design

import org.junit.Assert.*
import org.junit.Test

class AgentCountMarkTest {
    @Test fun countsUseStatusVectorsAndNeverTheAgentSparkle() {
        for ((kind, expected) in listOf("waiting" to TesseraIcons.Exclamation,
            "failed" to TesseraIcons.Close, "finished" to TesseraIcons.Check, "unknown" to TesseraIcons.Check)) {
            assertSame(expected, TesseraIcons.agentCountMark(kind))
            assertNotSame(TesseraIcons.Agents, TesseraIcons.agentCountMark(kind))
        }
    }
}
