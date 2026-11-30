package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.core.bridge.SharedAgentValue
import org.json.JSONArray
import org.json.JSONObject

/**
 * One prompt the person sent, as the prompt bar and list show it: shared
 * Core's `AgentUserPrompt`, classified there from loaded history (a thread
 * snapshot's `prompts`) or from an Agent Host scan (`prompts.v1`).
 */
data class AgentUserPrompt(
    val recordID: String,
    /** Where the record stands, for a seek; absent for a prompt known only
     * from loaded history, which is on screen already. */
    val sequence: String? = null,
    val sourceOffset: String? = null,
    val seekToken: String? = null,
    val displayTimeMillis: Long? = null,
    /** One line: line breaks and code fences folded away. */
    val line: String,
    /** The prompt as written, when it says more than [line] (host entries only). */
    val text: String? = null,
    val longer: Boolean = false,
    val attachments: List<String> = emptyList(),
    val isCommand: Boolean = false,
    val positionSource: String? = null,
    val textIsIncomplete: Boolean = false,
) {
    /** The jump to this prompt, as a search match opens. */
    fun landing(threadKey: String): AgentSearchResultRow {
        val excerpt = line.take(200).let { if (it.lastOrNull()?.isHighSurrogate() == true) it.dropLast(1) else it }
        return AgentSearchResultRow(threadKey, recordID, excerpt, sequence, sourceOffset, seekToken)
    }

    internal fun keepingPosition(other: AgentUserPrompt): AgentUserPrompt = copy(
        sequence = other.sequence ?: sequence,
        sourceOffset = other.sourceOffset ?: sourceOffset,
        seekToken = other.seekToken ?: seekToken,
        displayTimeMillis = displayTimeMillis ?: other.displayTimeMillis,
        text = text ?: other.text,
        positionSource = positionSource ?: other.positionSource,
        textIsIncomplete = if (text == null && other.text != null) other.textIsIncomplete else textIsIncomplete,
        longer = longer || other.longer,
    )
}

/** A thread snapshot's `prompts`, oldest first. */
internal fun agentUserPrompts(values: List<SharedAgentValue>?): List<AgentUserPrompt> =
    values.orEmpty().mapNotNull { value ->
        val entry = value as? SharedAgentValue.ObjectValue ?: return@mapNotNull null
        AgentUserPrompt(
            recordID = entry.string("recordID") ?: return@mapNotNull null,
            sequence = entry.number("sequence"),
            sourceOffset = entry.number("sourceOffset"),
            seekToken = entry.string("seekToken"),
            displayTimeMillis = entry.agentABIDateMillis("displayTime"),
            line = entry.string("line") ?: return@mapNotNull null,
            text = entry.string("text"),
            longer = entry.bool("longer") == true,
            attachments = entry.array("attachments").orEmpty().mapNotNull { (it as? SharedAgentValue.StringValue)?.value },
            isCommand = entry.bool("isCommand") == true,
            positionSource = entry.string("positionSource"),
            textIsIncomplete = entry.bool("textIsIncomplete") == true,
        )
    }

/** One host scan reply's prompts (`SharedAgentHostPrompts`), newest first. */
internal fun agentUserPrompts(values: JSONArray): List<AgentUserPrompt> =
    (0 until values.length()).mapNotNull { index ->
        val entry = values.optJSONObject(index) ?: return@mapNotNull null
        fun string(name: String) = if (entry.has(name) && !entry.isNull(name)) entry.optString(name) else null
        // Orders arrive as JSON integers; one already rounded was dropped.
        fun order(name: String) = entry.opt(name)?.takeIf { it is Int || it is Long || it is java.math.BigInteger }?.toString()
        val attachments = entry.optJSONArray("attachments")
        AgentUserPrompt(
            recordID = string("recordID") ?: return@mapNotNull null,
            sequence = order("sequence"),
            sourceOffset = order("sourceOffset"),
            seekToken = string("seekToken"),
            displayTimeMillis = agentABIDateMillis(entry),
            line = string("line") ?: return@mapNotNull null,
            text = string("text"),
            longer = entry.optBoolean("longer", false),
            attachments = attachments?.let { list -> (0 until list.length()).mapNotNull { list.optString(it, null) } }.orEmpty(),
            isCommand = entry.optBoolean("isCommand", false),
            positionSource = string("positionSource"),
            textIsIncomplete = entry.optBoolean("textIsIncomplete", false),
        )
    }

private fun agentABIDateMillis(entry: JSONObject): Long? {
    if (!entry.has("displayTime") || entry.isNull("displayTime")) return null
    val seconds = entry.optDouble("displayTime", Double.NaN)
    val millis = seconds * 1_000.0 + 978_307_200_000.0
    if (!millis.isFinite() || millis < -2_208_988_800_000.0 || millis > 7_258_118_400_000.0) return null
    return millis.toLong()
}

/**
 * The prompts of one thread: what the Agent Host's scan found (`prompts.v1`)
 * and what loaded history holds, merged by record. A port of shared Core's
 * `AgentUserPromptIndex` scan bookkeeping and merge; what counts as a prompt
 * stays Core's (both inputs arrive classified).
 */
data class AgentUserPromptIndex(
    /** The host's scan, newest first as found. */
    val scanned: List<AgentUserPrompt> = emptyList(),
    /** The scan reached the transcript's start: numbering is exact. */
    val scanComplete: Boolean = false,
    /** The scan stopped at [MAXIMUM_PROMPTS]: older prompts exist unlisted. */
    val capped: Boolean = false,
    /** A scan ran or runs; without one, the list is loaded history. */
    val hasScan: Boolean = false,
    private val textBytes: Int = 0,
    internal val retainedBytes: Int = 0,
    internal val scanOmitted: Boolean = false,
) {
    /** A scan starts (again): what it finds replaces the last one's. */
    fun beginScan() = AgentUserPromptIndex(hasScan = true)

    /**
     * One scan reply's prompts, older than those before it. [finished] when
     * the host has no more of the thread. The result's [stops] says whether
     * the scan should stop (finished or capped).
     */
    fun appendScan(found: List<AgentUserPrompt>, finished: Boolean, omitted: Boolean = false): AgentUserPromptIndex {
        val list = scanned.toMutableList()
        val known = scanned.mapTo(HashSet()) { it.recordID }
        var bytes = textBytes
        var retained = retainedBytes
        var capped = capped
        for (candidate in found) {
            if (!known.add(candidate.recordID)) continue
            if (list.size >= MAXIMUM_PROMPTS) { capped = true; break }
            var entry = candidate
            val text = entry.text
            if (text != null) {
                val size = text.encodeToByteArray().size
                if (bytes + size > MAXIMUM_TEXT_BUDGET) entry = entry.copy(text = null, longer = true, textIsIncomplete = true)
                else bytes += size
            }
            val size = 192 + 2 * (entry.recordID.length + entry.line.length + (entry.text?.length ?: 0) +
                (entry.seekToken?.length ?: 0) + (entry.positionSource?.length ?: 0) +
                (entry.sequence?.length ?: 0) + (entry.sourceOffset?.length ?: 0) + entry.attachments.sumOf { it.length })
            if (retained + size > MAXIMUM_RETAINED_BYTES) { capped = true; break }
            retained += size
            list += entry
        }
        if (list.size >= MAXIMUM_PROMPTS && !finished) capped = true
        return copy(scanned = list, scanComplete = scanComplete || (finished && !capped), capped = capped, textBytes = bytes, retainedBytes = retained, scanOmitted = scanOmitted || omitted)
    }

    /** Whether a scan that produced this index should stop. */
    fun stops(finished: Boolean) = finished || capped

    internal data class Merge(val entries: List<AgentUserPrompt>, val exact: Boolean, val capped: Boolean, val usedScan: Boolean)

    fun merged(loaded: List<AgentUserPrompt>): List<AgentUserPrompt> = merge(loaded, hasOlder = false, hasNewer = false).entries

    internal fun merge(loaded: List<AgentUserPrompt>, hasOlder: Boolean, hasNewer: Boolean): Merge {
        val scan = scanned.asReversed()
        val positions = scan.withIndex().associate { (index, entry) -> entry.recordID to index }
        val source = scan.firstOrNull()?.transcriptOrder()?.first
        val comparable = source != null && scan.all { it.transcriptOrder()?.first == source } &&
            loaded.all { it.transcriptOrder()?.first == source }
        // Native orders count from the beginning of each read. Use shared IDs
        // as anchors, or show the readable window alone if there are none.
        val useScan = hasScan && (loaded.isEmpty() || scan.isEmpty() || comparable || loaded.any { it.recordID in positions })
        val result = when {
            !useScan || scan.isEmpty() -> loaded
            comparable -> buildList {
                var next = 0
                for (entry in loaded) {
                    val order = checkNotNull(entry.transcriptOrder()).second
                    while (next < scan.size && checkNotNull(scan[next].transcriptOrder()).second < order) add(scan[next++])
                    if (scan.getOrNull(next)?.recordID == entry.recordID) add(entry.keepingPosition(scan[next++]))
                    else add(entry)
                }
                addAll(scan.subList(next, scan.size))
            }
            else -> buildList {
                var next = 0
                val pending = mutableListOf<AgentUserPrompt>()
                for (entry in loaded) {
                    val anchor = positions[entry.recordID]
                    if (anchor == null) pending += entry
                    else if (anchor >= next) {
                        addAll(scan.subList(next, anchor))
                        addAll(pending)
                        pending.clear()
                        add(entry.keepingPosition(scan[anchor]))
                        next = anchor + 1
                    }
                }
                addAll(scan.subList(next, scan.size))
                addAll(pending)
            }
        }
        val capped = result.size > MAXIMUM_PROMPTS || useScan && this.capped
        return Merge(result.takeLast(MAXIMUM_PROMPTS),
            exact = !capped && (if (useScan) scanComplete && !scanOmitted else !hasOlder && !hasNewer),
            capped = capped, usedScan = useScan)
    }

    companion object {
        const val MAXIMUM_PROMPTS = 2_000
        /** Whole prompts kept from scans; past it, older prompts keep their line. */
        const val MAXIMUM_TEXT_BUDGET = 2 * 1_048_576
        internal const val MAXIMUM_RETAINED_BYTES = 8 * 1_048_576
    }
}

/** Mirrors Core's file-backed generations. Native orders are relative to a read. */
internal fun agentPromptTranscriptOrder(recordID: String, order: ULong?): Pair<String, ULong>? {
    if (order == null || !recordID.endsWith(":$order") || promptOrderPrefixes.none { recordID.startsWith(it) }) return null
    return recordID.substringBeforeLast(':') to order
}

private val promptOrderPrefixes = listOf("claude-chain:", "pi-chain:", "kimi-history:", "codex-history:")

internal fun AgentUserPrompt.transcriptOrder(): Pair<String, ULong>? {
    val order = sequence?.toULongOrNull()
    return if (positionSource != null && order != null) positionSource to order else agentPromptTranscriptOrder(recordID, order)
}

internal data class AgentPromptText(val value: String, val complete: Boolean)

internal fun agentPromptFullText(entry: AgentUserPrompt, loaded: List<AgentBlock>, loadedIncomplete: Boolean = false): AgentPromptText {
    // The transcript uses Core's normalized text, including Claude's unwrapped pastes.
    val loadedText = loaded.asSequence().map { it.body }.filter { it.isNotBlank() }.joinToString("\n\n").ifEmpty { null }
    val loadedBody = if (loadedText != null && entry.isCommand) {
        val fence = loadedText.takeWhile { it == '`' }
        when {
            fence.length == 1 && loadedText.endsWith(fence) -> loadedText.removeSurrounding(fence)
            fence.length >= 3 -> loadedText.removeSurrounding("$fence\n", "\n$fence")
            else -> loadedText
        }
    } else loadedText
    val scan = AgentPromptText(entry.text ?: entry.line, !entry.textIsIncomplete && (entry.text != null || !entry.longer))
    if (loadedBody == null) return scan
    val local = AgentPromptText(loadedBody, !loadedIncomplete)
    return if (local.complete || !scan.complete && local.value.length >= scan.value.length) local else scan
}
