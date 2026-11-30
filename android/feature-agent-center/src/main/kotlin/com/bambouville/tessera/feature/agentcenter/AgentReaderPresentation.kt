package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** Process-only state; a presenter owns it, never a root section composition. */
internal class AgentReaderPresentation {
    private val threads = mutableMapOf<String, AgentThreadReader>()
    var compactDetail by mutableStateOf(false)
    // Survive compact list -> thread -> list and split-width changes.
    val threadList = LazyListState()
    val searchList = LazyListState()
    val promptDrafts = AgentPromptDrafts()

    fun thread(key: String, following: Boolean): AgentThreadReader =
        threads.getOrPut(key) { AgentThreadReader(following) }

    fun retain(keys: Set<String>) { threads.keys.retainAll(keys); promptDrafts.retain(keys) }
}

internal class AgentThreadReader(following: Boolean) {
    val list = LazyListState()
    val rowKeys = AgentTranscriptRowKeys()
    var followingLatest by mutableStateOf(following)
    var observedOutgoingTail by mutableStateOf<String?>(null)
    private var entries by mutableStateOf(emptyList<String>())
    private var entriesSeeded = false
    var expandedToolEntries: List<String>
        get() = entries
        set(value) { entriesSeeded = true; entries = value }
    fun seedToolEntries(value: List<String>) {
        if (!entriesSeeded) { entries = value; entriesSeeded = true }
    }
    val expandedBlocks = mutableStateMapOf<String, Boolean>()
    var visibleKey: String? = null
    var visibleOffset = 0
    var visibleFraction = 0f
}

internal fun AgentThreadReader.capture(rowKey: Any, offset: Int, size: Int) {
    visibleKey = rowKey as? String
    visibleOffset = offset
    visibleFraction = offset.toFloat() / size.coerceAtLeast(1)
}

internal suspend fun restoreAgentReader(
    reader: AgentThreadReader,
    findIndex: suspend (String) -> Int,
    scroll: suspend (Int, Int) -> Unit,
    measuredSize: suspend (String) -> Int,
    timeoutMillis: Long = 2_000,
    interrupted: () -> Boolean = { false },
): Boolean = restoreAgentReadingPlace(reader.visibleKey, { reader.visibleFraction }, findIndex, scroll, measuredSize, timeoutMillis, interrupted)

@Composable
internal fun rememberAgentToolEntries(reader: AgentThreadReader): AgentThreadReader {
    val saver = remember(reader) { Saver<AgentThreadReader, List<String>>(
        save = { it.expandedToolEntries },
        restore = { saved -> reader.seedToolEntries(saved); reader },
    ) }
    return rememberSaveable(reader, saver = saver) { reader }
}
