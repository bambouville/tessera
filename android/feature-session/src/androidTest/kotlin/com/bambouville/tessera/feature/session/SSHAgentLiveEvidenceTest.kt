package com.bambouville.tessera.feature.session

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.Description
import org.junit.runners.model.Statement

class SSHAgentLiveEvidenceTest {
    private val description = Description.createTestDescription(javaClass, "fixture")

    @Test fun assertionsAndTeardownMustFinishBeforeMarkerCommit() {
        for (fails in listOf(false, true)) {
            var staged: String? = null
            val committed = mutableListOf<String>()
            val rule = agentLiveEvidenceRule({ staged }, { committed += it })
            val wrapped = rule.apply(object : Statement() {
                override fun evaluate() {
                    staged = "TESSERA_AGENT_FWD_LIST_OK"
                    assertTrue("marker emitted before teardown", committed.isEmpty())
                    if (fails) throw AssertionError("fixture cleanup failed")
                }
            }, description)
            var failed = false
            try { wrapped.evaluate() } catch (_: AssertionError) { failed = true }
            assertEquals(fails, failed)
            assertEquals(if (fails) emptyList<String>() else listOf("TESSERA_AGENT_FWD_LIST_OK"), committed)
        }
    }

    @Test fun failingPromptAssertionNeverCommitsProposedMarker() {
        val committed = mutableListOf<String>()
        val rule = agentLiveEvidenceRule({ "TESSERA_AGENT_FWD_SSH_OK" }, { committed += it })
        val wrapped = rule.apply(object : Statement() {
            override fun evaluate() { assertEquals("userAuthentication", "unrecognised") }
        }, description)
        var failed = false
        try { wrapped.evaluate() } catch (_: AssertionError) { failed = true }
        assertTrue("failure swallowed", failed)
        assertTrue(committed.isEmpty())
    }
}
