package com.bambouville.tessera.feature.agentcenter

import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import com.bambouville.tessera.core.bridge.SharedProgramStatusEntry
import com.bambouville.tessera.core.bridge.SharedProgramStatusState
import com.bambouville.tessera.core.bridge.SharedProgramStatusBlockedKind
import com.bambouville.tessera.core.bridge.SharedProgramStatusTerminalSnapshot
import java.text.NumberFormat

/** Display-only resolution; protocol parsing remains in shared Core. */
data class AgentThreadTitleStatus(val word: Word, val tone: Tone, val progress: Int? = null,
    val workingWithAttention: Boolean = false) {
    val dotStatus: String get() = if (word == Word.Working || workingWithAttention) "working" else "steady"
    enum class Word { Ready, Working, NeedsInput, NeedsApproval, NeedsAnswer, SignInNeeded, Finished, Failed, Unavailable }
    enum class Tone { Green, Amber, Red, Muted }
}

/**
 * The terminal's current record. Core's `primaryEntry` can still name a historical
 * root after a reconnect while a child reports fresh state; attention never comes
 * from a historical record, so only that root fallback needs skipping.
 */
fun currentProgramStatusEntry(terminal: SharedProgramStatusTerminalSnapshot?): SharedProgramStatusEntry? {
    terminal ?: return null
    terminal.primaryEntry?.takeUnless { it.isHistorical }?.let { return it }
    val current = terminal.entries.filterNot { it.isHistorical }
    return current.firstOrNull { it.idPath.isEmpty() } ?: current.maxByOrNull { it.updateToken }
}

fun resolveAgentThreadTitleStatus(program: SharedProgramStatusEntry?, enabled: Boolean,
    status: String, attention: String): AgentThreadTitleStatus? {
    if (enabled && program != null && !program.isHistorical) {
        val word = when (program.state) {
            SharedProgramStatusState.IDLE -> AgentThreadTitleStatus.Word.Ready
            SharedProgramStatusState.WORKING -> AgentThreadTitleStatus.Word.Working
            SharedProgramStatusState.BLOCKED -> when (program.kind) {
                SharedProgramStatusBlockedKind.PERMISSION -> AgentThreadTitleStatus.Word.NeedsApproval
                SharedProgramStatusBlockedKind.QUESTION -> AgentThreadTitleStatus.Word.NeedsAnswer
                SharedProgramStatusBlockedKind.AUTH -> AgentThreadTitleStatus.Word.SignInNeeded
                null -> AgentThreadTitleStatus.Word.NeedsInput
            }
            SharedProgramStatusState.DONE -> AgentThreadTitleStatus.Word.Finished
            SharedProgramStatusState.ERROR -> AgentThreadTitleStatus.Word.Failed
        }
        val tone = when (program.state) {
            SharedProgramStatusState.WORKING, SharedProgramStatusState.DONE -> AgentThreadTitleStatus.Tone.Green
            SharedProgramStatusState.BLOCKED -> AgentThreadTitleStatus.Tone.Amber
            SharedProgramStatusState.ERROR -> AgentThreadTitleStatus.Tone.Red
            SharedProgramStatusState.IDLE -> AgentThreadTitleStatus.Tone.Muted
        }
        return AgentThreadTitleStatus(word, tone, program.progress)
    }
    return when {
        attention == "needsYou" || status == "waitingForInput" -> AgentThreadTitleStatus(AgentThreadTitleStatus.Word.NeedsInput, AgentThreadTitleStatus.Tone.Amber, workingWithAttention = status == "working")
        status == "working" -> AgentThreadTitleStatus(AgentThreadTitleStatus.Word.Working, AgentThreadTitleStatus.Tone.Green)
        status == "finished" -> AgentThreadTitleStatus(AgentThreadTitleStatus.Word.Finished, AgentThreadTitleStatus.Tone.Green)
        status == "idle" -> AgentThreadTitleStatus(AgentThreadTitleStatus.Word.Ready, AgentThreadTitleStatus.Tone.Muted)
        status == "unavailable" -> AgentThreadTitleStatus(AgentThreadTitleStatus.Word.Unavailable, AgentThreadTitleStatus.Tone.Muted)
        else -> null
    }
}

@Composable
internal fun AgentThreadTitleStatus.text(): String {
    val word = stringResource(when (word) {
        AgentThreadTitleStatus.Word.Ready -> R.string.agent_title_status_ready
        AgentThreadTitleStatus.Word.Working -> R.string.agent_title_status_working
        AgentThreadTitleStatus.Word.NeedsInput -> R.string.agent_title_status_needs_input
        AgentThreadTitleStatus.Word.NeedsApproval -> R.string.agent_title_status_needs_approval
        AgentThreadTitleStatus.Word.NeedsAnswer -> R.string.agent_title_status_needs_answer
        AgentThreadTitleStatus.Word.SignInNeeded -> R.string.agent_title_status_sign_in_needed
        AgentThreadTitleStatus.Word.Finished -> R.string.agent_title_status_finished
        AgentThreadTitleStatus.Word.Failed -> R.string.agent_title_status_failed
        AgentThreadTitleStatus.Word.Unavailable -> R.string.agent_center_unavailable
    })
    val percent = progress?.let { NumberFormat.getPercentInstance().apply { maximumFractionDigits = 0 }.format(it / 100.0) }
    return listOfNotNull(word, percent).joinToString(" ")
}
