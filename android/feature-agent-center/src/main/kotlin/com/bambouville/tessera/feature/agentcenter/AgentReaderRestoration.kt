package com.bambouville.tessera.feature.agentcenter

import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal fun agentRestoredRowOffset(fraction: Float, size: Int): Int =
    (fraction * size).toInt().coerceIn(0, (size - 1).coerceAtLeast(0))

// The outgoing pane can capture its fraction while the new row is awaited.
internal suspend fun restoreAgentReadingPlace(
    key: String?, fraction: () -> Float,
    findIndex: suspend (String) -> Int,
    scroll: suspend (Int, Int) -> Unit,
    measuredSize: suspend (String) -> Int,
    timeoutMillis: Long = 2_000,
    interrupted: () -> Boolean = { false },
): Boolean = try {
    withTimeoutOrNull(timeoutMillis) {
        val held = key ?: return@withTimeoutOrNull true
        val index = findIndex(held)
        if (interrupted()) return@withTimeoutOrNull false
        scroll(index, 0)
        val size = measuredSize(held)
        if (interrupted()) return@withTimeoutOrNull false
        scroll(index, agentRestoredRowOffset(fraction(), size))
        true
    } ?: false
} catch (cancelled: CancellationException) {
    // UserInput can cancel a child mutation without disposing this reader.
    // Propagate the parent's cancellation, but return control after a gesture.
    currentCoroutineContext().ensureActive()
    false
}

internal fun agentLandingIndex(items: List<AgentTranscriptItem>, recordID: String, savedKey: String?): Int {
    if (savedKey != null) {
        val saved = items.indexOfFirst { it.key == savedKey }
        if (saved >= 0) return saved
    }
    val child = items.indexOfFirst { it is AgentTranscriptItem.Block && it.block.recordID == recordID }
    return if (child >= 0) child else items.indexOfFirst {
        it is AgentTranscriptItem.ToolRun && it.entries.any { entry -> entry.block.recordID == recordID }
    }
}
