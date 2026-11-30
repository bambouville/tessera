package com.bambouville.tessera.feature.agentcenter

import java.util.Locale
import org.json.JSONObject

/**
 * Display-only summaries for quiet transcript rows and permission cards, the
 * counterpart of iOS's `AgentActivitySummary`. The original arguments and the
 * answer IDs stay authoritative: nothing here chooses what is sent.
 */
internal object AgentActivitySummary {
    /** What a tool call did, as far as its name says. */
    enum class Kind { Read, Edit, Shell, Other }

    /** [file] is the last path component the arguments named, if any. */
    data class Tool(val kind: Kind, val name: String, val file: String?)

    fun kind(name: String): Kind = when (name.lowercase(Locale.ROOT)) {
        "read", "read_file", "readfile" -> Kind.Read
        "edit", "edit_file", "write", "write_file", "multiedit" -> Kind.Edit
        "bash", "shell", "exec_command", "exec" -> Kind.Shell
        else -> Kind.Other
    }

    fun tool(name: String, preview: String): Tool {
        val trimmed = preview.trim()
        val arguments = if (trimmed.startsWith("{")) runCatching { JSONObject(trimmed) }.getOrNull() else null
        val path = arguments?.let { json ->
            listOf("file_path", "path", "filename").firstNotNullOfOrNull { key -> json.optString(key).takeIf(String::isNotBlank) }
        }
        // A bare path preview names its file; anything shaped like arguments stays behind disclosure.
        val plainPath = trimmed.takeIf {
            arguments == null && it.isNotEmpty() && '\n' !in it && '{' !in it && '[' !in it && ' ' !in it
        }
        val file = (path ?: plainPath)?.trimEnd('/')?.substringAfterLast('/')?.takeIf(String::isNotBlank)
        return Tool(kind(name), name, file)
    }

    /** Added and removed lines of a unified diff, without its file headers. */
    fun lineCounts(diff: String?): Pair<Int, Int>? {
        if (diff.isNullOrBlank()) return null
        val lines = diff.lineSequence()
        return lines.count { it.startsWith("+") && !it.startsWith("+++") } to
            lines.count { it.startsWith("-") && !it.startsWith("---") }
    }

    fun isPermission(prompt: AgentPrompt): Boolean = prompt.kind == "permission"

    /** A permission option's place in the Deny / Always allow / Allow row. */
    enum class PermissionRole { Deny, AlwaysAllow, Other, Allow }

    fun permissionRole(option: AgentPromptOption): PermissionRole = when (option.label.trim().lowercase(Locale.ROOT)) {
        "no", "deny", "reject" -> PermissionRole.Deny
        "always", "always allow" -> PermissionRole.AlwaysAllow
        "yes", "allow", "approve once" -> PermissionRole.Allow
        else -> PermissionRole.Other
    }

    /** Deny first and Allow last, as the platform orders a confirmation. Ties keep the agent's order. */
    fun orderedOptions(prompt: AgentPrompt): List<AgentPromptOption> =
        if (!isPermission(prompt)) prompt.options else prompt.options.sortedBy { permissionRole(it).ordinal }

    /** The option digit [index] answers: the card's own order, as iOS. */
    fun shortcutOption(prompt: AgentPrompt, index: Int): AgentPromptOption? = orderedOptions(prompt).getOrNull(index)

    /** The one filled answer: Allow, else the agent's default. */
    fun prominentOptionID(prompt: AgentPrompt): String? =
        prompt.options.firstOrNull { permissionRole(it) == PermissionRole.Allow }?.id
            ?: prompt.options.firstOrNull { it.isDefault }?.id

    /** What a permission would let the agent do, as far as the agent's title and question say. As iOS. */
    enum class PermissionAction { Command, Edit, Create, Fetch, Read, Tool }

    fun permissionAction(prompt: AgentPrompt): PermissionAction? {
        // The title first ("Bash command", "Edit file", "Create file"), then the question, which can
        // name a file whose name looks like an action. Whole words: "Ready to code?" is a plan, not a
        // read, and an edit to "ChangesetCommands.kt" is not a command.
        val title = prompt.title.trim().lowercase(Locale.ROOT)
        val titleWords = words(title)
        actionIn(titleWords, bash = "bash" in titleWords)?.let { return it }
        val question = prompt.question?.trim().orEmpty().lowercase(Locale.ROOT)
        actionIn(words(question))?.let { return it }
        // Only a generic title and question fall back to the command shown under them
        // ("Bash   swift build", "$ swift build"): a plan's text can quote commands.
        if (title !in GENERIC_HEADLINES || question !in GENERIC_HEADLINES) return null
        return if (prompt.detail?.lines().orEmpty().map(String::trim).any { it.startsWith("$ ") || it.startsWith("Bash ") })
            PermissionAction.Command else null
    }

    private fun words(text: String): Set<String> = text.split(NON_LETTERS).filter(String::isNotEmpty).toSet()

    private fun actionIn(words: Set<String>, bash: Boolean = false): PermissionAction? = when {
        bash || "command" in words -> PermissionAction.Command
        words.any { it == "edit" || it == "edits" || it == "overwrite" } -> PermissionAction.Edit
        "create" in words || "write" in words -> PermissionAction.Create
        "fetch" in words -> PermissionAction.Fetch
        "read" in words -> PermissionAction.Read
        "tool" in words || "mcp" in words -> PermissionAction.Tool
        else -> null
    }

    /**
     * The agent's own words for a permission that names no action ("Exit plan
     * mode?"): its specific question, else its title. Null when they say no
     * more than "permission requested" or "do you want to proceed?".
     */
    fun permissionQuestion(prompt: AgentPrompt): String? {
        val question = prompt.question?.trim().orEmpty()
        val generic = question.lowercase(Locale.ROOT) in GENERIC_QUESTIONS
        val headline = if (question.isEmpty() || (generic && prompt.title.isNotEmpty())) prompt.title.trim() else question
        return headline.takeUnless { it.lowercase(Locale.ROOT) in GENERIC_HEADLINES }
    }

    private val NON_LETTERS = Regex("[^\\p{L}]+")
    private val GENERIC_QUESTIONS = setOf("do you want to proceed?", "would you like to proceed?")
    private val GENERIC_HEADLINES = GENERIC_QUESTIONS + setOf("", "permission requested", "permission request", "permission")

    /**
     * The command a permission prompt asks about, as iOS finds it: the detail's
     * `$` line, else its first line that is not the working directory.
     */
    fun permissionCommand(prompt: AgentPrompt): String? {
        val lines = prompt.detail?.lines().orEmpty().map(String::trim)
        lines.firstOrNull { it.startsWith("$") }?.let { return it.drop(1).trim().takeIf(String::isNotEmpty) }
        return lines.firstOrNull { it.isNotEmpty() && !it.startsWith("cwd:") }?.removePrefix("Bash ")?.trim()
            ?.takeIf(String::isNotEmpty)
    }
}
