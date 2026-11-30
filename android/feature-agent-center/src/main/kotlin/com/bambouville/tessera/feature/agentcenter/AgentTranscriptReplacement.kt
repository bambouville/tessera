package com.bambouville.tessera.feature.agentcenter

/** Only shared record identities relate native order spaces across bootstrap. */
internal sealed class AgentTranscriptOrderSpace {
    object Unknown : AgentTranscriptOrderSpace()
    data class Shift(val subtract: Boolean, val magnitude: ULong) : AgentTranscriptOrderSpace()

    fun translate(order: ULong): ULong? = when (this) {
        Unknown -> null
        is Shift -> if (subtract) { if (order < magnitude) null else order - magnitude }
            else { if (ULong.MAX_VALUE - order < magnitude) null else order + magnitude }
    }

    companion object {
        fun between(previous: Map<String, ULong>, incoming: List<Pair<String, ULong>>): AgentTranscriptOrderSpace {
            var relation: Shift? = null
            for ((id, next) in incoming) {
                val old = previous[id] ?: continue
                val shift = Shift(next < old, if (next < old) old - next else next - old)
                if (relation != null && relation != shift) return Unknown
                relation = shift
            }
            return relation ?: Unknown
        }
    }
}

/** Position metadata aligned with presented rows; never a refill target. */
internal class AgentTranscriptPositions(val source: String? = null,
    private val segments: Map<String, List<Pair<String, ULong>>> = emptyMap(),
    private val bridge: List<Pair<String, ULong>> = emptyList()) {
    data class Partition(val original: String, val id: String, val offset: Int, val count: Int)
    fun position(id: String): ULong? = segments.values.firstNotNullOfOrNull { rows -> rows.firstOrNull { it.first == id }?.second }
        ?: bridge.firstOrNull { it.first == id }?.second
    fun orderSpace(records: List<Pair<String, ULong>>): AgentTranscriptOrderSpace =
        AgentTranscriptOrderSpace.between((segments.values.flatten() + bridge).toMap(), records)
    fun applying(source: String?, lane: String, segment: String?, records: List<Pair<String, ULong>>,
                 retained: Set<String>, partitions: List<Partition>, bridgesToHead: Boolean, headID: String?): AgentTranscriptPositions {
        val originals = if (source != this.source || lane == "bootstrap") emptyMap() else segments
        val next = originals.toMutableMap()
        for (part in partitions) originals[part.original]?.let { next[part.id] = it.drop(part.offset).take(part.count) }
        if (segment != null) next[segment] = records
        val lower = next.filterKeys { it != headID && retained.contains(it) }.values.mapNotNull { it.lastOrNull()?.second }.maxOrNull()
        val upper = headID?.let { next[it]?.firstOrNull()?.second }
        val bridgeRows = if (bridgesToHead && source == this.source && lower != null && upper != null)
            (bridge + next.filterKeys { !retained.contains(it) }.values.flatten()).filter { it.second > lower && it.second < upper }.distinctBy { it.first }.sortedBy { it.second }.takeLast(100)
            else emptyList()
        next.keys.retainAll(retained)
        return AgentTranscriptPositions(source, next, bridgeRows)
    }
}

/** Twin: Packages/TesseraCore/Sources/TesseraAgentCore/Projection/AgentTranscriptReplacement.swift. */
internal class AgentTranscriptReplacement(val source: String, val first: ULong, val last: ULong, pageBudget: Int, private val firstRecordID: String? = null) {
    companion object { const val DEADLINE_MILLIS = 8_000L }
    enum class Step { HOLD, BEFORE, RELEASE }
    val pageBudget = pageBudget.coerceAtLeast(1)
    var pages = 0
        private set
    var step = Step.HOLD
        private set
    private data class Segment(val first: ULong, val last: ULong, val containsFirst: Boolean)
    private val segments = mutableMapOf<String, Segment>()
    private var comparableFirst: ULong? = null
    private var comparableLast: ULong? = null

    fun observe(source: String?, lane: String, segment: String?, first: ULong?, last: ULong?,
                retained: List<String>, hasOlder: Boolean, hasNewer: Boolean, atLiveHead: Boolean,
                orderSpace: AgentTranscriptOrderSpace = AgentTranscriptOrderSpace.Unknown, recordIDs: List<String> = emptyList()) {
        if (step == Step.RELEASE) return
        if (source != this.source || lane !in setOf("bootstrap", "before")) { step = Step.RELEASE; return }
        if (lane == "bootstrap") {
            segments.clear()
            comparableFirst = orderSpace.translate(this.first)
            comparableLast = orderSpace.translate(this.last)
            if (comparableFirst == null || comparableLast == null) { comparableFirst = null; comparableLast = null }
        }
        pages++
        if (segment != null && first != null && last != null) segments[segment] = Segment(first, last, firstRecordID != null && recordIDs.contains(firstRecordID))
        segments.keys.retainAll(retained.toSet())
        val lower = comparableFirst?.let { bound -> segments.values.any { it.first <= bound } } == true ||
            segments.values.any { it.containsFirst } || !hasOlder
        val upper = comparableLast?.let { bound -> segments.values.any { it.last >= bound } } == true || atLiveHead && !hasNewer
        step = if (lower || !upper || pages >= pageBudget || retained.size >= pageBudget) Step.RELEASE else Step.BEFORE
    }
}
