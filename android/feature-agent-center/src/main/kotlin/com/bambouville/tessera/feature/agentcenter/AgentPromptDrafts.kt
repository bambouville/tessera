package com.bambouville.tessera.feature.agentcenter

import androidx.compose.runtime.Stable
import androidx.compose.runtime.mutableStateMapOf

/**
 * An answer being typed into a prompt card: the option that takes text, or
 * null for a text-entry prompt's own field, and the text.
 */
internal data class AgentPromptDraft(val actionToken: String, val optionID: String?, val text: String)

/**
 * Each thread's typed answer, held above the detail so a thread closed and
 * opened again keeps the text.
 * A draft answers one question: the next question starts empty. One per
 * thread, replaced as it is typed, so the map stays as small as the list.
 */
@Stable
internal class AgentPromptDrafts {
    private val drafts = mutableStateMapOf<String, AgentPromptDraft>()
    private val disclosures = mutableMapOf<String, Pair<String, androidx.compose.runtime.MutableState<Boolean>>>()

    fun disclosure(threadKey: String, token: String): androidx.compose.runtime.MutableState<Boolean> {
        val current = disclosures[threadKey]
        if (current?.first == token) return current.second
        return androidx.compose.runtime.mutableStateOf(false).also { disclosures[threadKey] = token to it }
    }

    fun retain(keys: Set<String>) { drafts.keys.retainAll(keys); disclosures.keys.retainAll(keys) }


    operator fun get(threadKey: String, actionToken: String): AgentPromptDraft? =
        drafts[threadKey]?.takeIf { it.actionToken == actionToken }

    operator fun set(threadKey: String, draft: AgentPromptDraft) {
        drafts[threadKey] = draft
    }
}
