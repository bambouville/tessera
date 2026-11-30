package com.bambouville.tessera.feature.agentcenter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AgentActivitySummaryTest {
    @Test fun readAndEditNameTheirFileFromJsonOrABarePath() {
        val read = AgentActivitySummary.tool("Read", """{"file_path":"/repo/Tessera/Files/FilesPanelView.swift"}""")
        assertEquals(AgentActivitySummary.Kind.Read, read.kind)
        assertEquals("FilesPanelView.swift", read.file)
        val edit = AgentActivitySummary.tool("MultiEdit", "Sources/App/main.kt")
        assertEquals(AgentActivitySummary.Kind.Edit, edit.kind)
        assertEquals("main.kt", edit.file)
    }

    @Test fun argumentsThatNameNoFileStayBehindDisclosure() {
        assertNull(AgentActivitySummary.tool("Bash", """{"command":"swift build"}""").file)
        assertNull(AgentActivitySummary.tool("Bash", "swift build --target Tessera").file)
        assertNull(AgentActivitySummary.tool("Grep", "[\"a\", \"b\"]").file)
        assertEquals(AgentActivitySummary.Kind.Shell, AgentActivitySummary.kind("exec_command"))
        assertEquals(AgentActivitySummary.Kind.Other, AgentActivitySummary.kind("WebFetch"))
    }

    @Test fun diffCountsSkipFileHeaders() {
        val diff = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n+more"
        assertEquals(2 to 1, AgentActivitySummary.lineCounts(diff))
        assertNull(AgentActivitySummary.lineCounts(null))
    }

    @Test fun permissionAnswersReadDenyAlwaysAllowAllow() {
        val prompt = AgentPrompt("Allow?", "$ swift build\ncwd: ~/work", "token", listOf(
            AgentPromptOption("1", "Yes", isDefault = true),
            AgentPromptOption("2", "Always", isDefault = false),
            AgentPromptOption("3", "No", isDefault = false),
        ))
        assertEquals(listOf("3", "2", "1"), AgentActivitySummary.orderedOptions(prompt).map { it.id })
        // Digit 1 answers the first button, which says No.
        assertEquals("3", AgentActivitySummary.shortcutOption(prompt, 0)?.id)
        assertNull(AgentActivitySummary.shortcutOption(prompt, 3))
        assertEquals("1", AgentActivitySummary.prominentOptionID(prompt))
        assertEquals("swift build", AgentActivitySummary.permissionCommand(prompt))
        assertEquals("python3 hello.py", AgentActivitySummary.permissionCommand(prompt.copy(detail = "cwd: ~/work\n$ python3 hello.py")))
        assertEquals("ls -la", AgentActivitySummary.permissionCommand(prompt.copy(detail = "cwd: ~/work\nBash   ls -la")))
        assertNull(AgentActivitySummary.permissionCommand(prompt.copy(detail = null)))
        // Questions keep the agent's order and default.
        val question = prompt.copy(kind = "question", options = prompt.options.reversed())
        assertEquals(listOf("3", "2", "1"), AgentActivitySummary.orderedOptions(question).map { it.id })
    }

    @Test fun permissionHeadingsNameTheActionTheAgentAsksFor() {
        val base = AgentPrompt("permission requested", "Bash   swift build", "token", emptyList())
        fun action(title: String, question: String? = null, detail: String? = null) =
            AgentActivitySummary.permissionAction(base.copy(title = title, question = question, detail = detail))
        assertEquals(AgentActivitySummary.PermissionAction.Command, AgentActivitySummary.permissionAction(base))
        assertEquals(AgentActivitySummary.PermissionAction.Command, action("Permission requested", detail = "cwd: ~/work\n$ python3 hello.py"))
        assertEquals(AgentActivitySummary.PermissionAction.Command, action("Bash command", "Do you want to proceed?"))
        assertEquals(AgentActivitySummary.PermissionAction.Command, action("", "Would you like to run the following command?"))
        assertEquals(AgentActivitySummary.PermissionAction.Edit, action("Edit file", "Do you want to make this edit to main.kt?"))
        assertEquals(AgentActivitySummary.PermissionAction.Create, action("Create file", "Do you want to create notes.md?"))
        assertEquals(AgentActivitySummary.PermissionAction.Fetch, action("Fetch", "Do you want to allow Claude to fetch this content?"))
        assertEquals(AgentActivitySummary.PermissionAction.Read, action("Read file", "Do you want to proceed?"))
        assertEquals(AgentActivitySummary.PermissionAction.Tool, action("Tool use", "Do you want to proceed?"))
        // "Ready" is not "read": a plan keeps the agent's words, even when it quotes a command.
        assertNull(action("Ready to code?", "Would you like to proceed?"))
        assertNull(action("Ready to code?", "Would you like to proceed?", "1. Fix the parser\n$ ./gradlew test\n2. Commit"))
        // A file whose name contains "command" is still an edit; the title decides.
        assertEquals(AgentActivitySummary.PermissionAction.Edit, action("Edit file", "Do you want to make this edit to ChangesetCommands.kt?"))
        assertEquals(AgentActivitySummary.PermissionAction.Edit, action("Edit file", "Do you want to make this edit to commands.ts?"))
        assertEquals("Ready to code?", AgentActivitySummary.permissionQuestion(base.copy(title = "Ready to code?",
            question = "Would you like to proceed?", detail = null)))
        assertEquals("Exit plan mode?", AgentActivitySummary.permissionQuestion(base.copy(question = "Exit plan mode?", detail = null)))
        // Nothing but "permission requested" asks to continue.
        assertNull(AgentActivitySummary.permissionQuestion(base.copy(title = "Permission requested", detail = null)))
        assertNull(AgentActivitySummary.permissionQuestion(base.copy(title = "", question = "Do you want to proceed?")))
    }
}
