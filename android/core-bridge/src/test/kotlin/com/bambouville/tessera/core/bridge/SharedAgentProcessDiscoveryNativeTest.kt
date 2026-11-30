package com.bambouville.tessera.core.bridge

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The discovery program judges a foreground shell's arguments on the host
 * and reports only `"prompt":true|false`. tmux reports `bash` for any script
 * bash runs; a pane busy with one once read as an idle shell and warned
 * "Agent integration inactive here".
 */
class SharedAgentProcessDiscoveryNativeTest {
    private val scope = SharedAgentProcessDiscoveryScope.RootProcess(42)

    @Test
    fun aShellRunningAScriptIsAProgramNotAPrompt() {
        val script = discover(
            process(42, 1, "-bash", foreground = false),
            process(50, 42, "bash", foreground = true, prompt = false),
            process(51, 50, "xcodebuild", foreground = true),
        )
        assertEquals(SharedAgentIntegrationForeground.Other, script.foreground)
        assertEquals(emptySet<Int>(), script.foregroundShellProcessIDs)

        val command = discover(
            process(42, 1, "-zsh", foreground = false),
            process(50, 42, "make", foreground = true),
            process(51, 50, "sh", foreground = true, prompt = false),
        )
        assertEquals(SharedAgentIntegrationForeground.Other, command.foreground)
    }

    @Test
    fun aShellAtItsPromptStaysAShell() {
        // No flag: the arguments could not be read, and the shell counts as before.
        for (flag in listOf(true, null)) {
            val prompt = discover(process(42, 1, "bash", foreground = true, prompt = flag))
            assertEquals("$flag", SharedAgentIntegrationForeground.Shell, prompt.foreground)
            assertEquals("$flag", setOf(42), prompt.foregroundShellProcessIDs)
        }
    }

    @Test
    fun aProviderUnderAShimShellIsStillAnAgent() {
        val shim = discover(
            process(42, 1, "-bash", foreground = false),
            process(50, 42, "sh", foreground = true, prompt = false),
            process(51, 50, "codex", foreground = true),
        )
        assertEquals(SharedAgentIntegrationForeground.Agent, shim.foreground)
        assertEquals(setOf(51), shim.foregroundLifecycleProviderProcessIDs)
    }

    private fun discover(vararg processes: JSONObject): SharedAgentProcessDiscoveryFact {
        val frame = JSONObject().put("v", 1).put("kind", "processDiscovery")
            .put("processes", JSONArray().apply { processes.forEach { put(it) } })
            .put("truncated", false)
        return SharedAgentIntegrationParsing.processDiscovery(
            scope,
            ("TESSERA_AGENT_PROCESS_DISCOVERY $frame\n").encodeToByteArray(),
        )
    }

    private fun process(pid: Int, parent: Int, executable: String, foreground: Boolean, prompt: Boolean? = null) =
        JSONObject().put("pid", pid).put("ppid", parent).put("executable", executable).put("foreground", foreground)
            .also { process -> prompt?.let { process.put("prompt", it) } }
}
