package com.bambouville.tessera.feature.agentcenter

/**
 * Content-free wall timings for one native projection read (a thread open or
 * page): where it waited (projectNative stages), what the host read cost and
 * how crowded the client was. Mirrors iOS `AgentOpenTiming` (`v2-open-timing`).
 */
internal class AgentOpenTiming(
    private val initial: Boolean,
    /** Other projection reads in flight when this one began, on any host. */
    private val concurrent: Int,
    private val clock: () -> Long = System::nanoTime,
) {
    private val started = clock()
    private var stage = "binding"
    private var stageStarted = started
    private val spans = linkedMapOf<String, Long>()
    private var pages = 0
    private var busyRetries = 0
    private var records = 0
    private var frameBytes = 0L
    private var queued = 0L
    private var hostWait = 0L
    private var stream = 0L
    private var hostBytesRead = 0L
    private val hostTimings = mutableMapOf<String, Long>()

    fun enter(next: String) {
        val now = clock()
        spans[stage] = (spans[stage] ?: 0L) + (now - stageStarted)
        stage = next; stageStarted = now
    }

    fun note(reply: AgentIngestionConnection.Reply) {
        val timing = reply.timing
        pages += 1; busyRetries += timing.busyRetries; frameBytes += timing.frameBytes
        queued += timing.queuedNanos; hostWait += timing.hostWaitNanos; stream += timing.streamNanos
        records += reply.end.optInt("records", 0)
        hostBytesRead += reply.end.optLong("bytesRead", 0L).coerceAtLeast(0L)
        val host = reply.end.optJSONObject("timing") ?: return
        for ((wire, field) in HOST_FIELDS) {
            val value = when (val raw = host.opt(wire)) {
                is Int -> raw.toLong()
                is Long -> raw
                else -> continue
            }
            val previous = hostTimings[field] ?: 0L
            if (value in 0..(Long.MAX_VALUE - previous)) hostTimings[field] = previous + value
        }
    }

    val elapsedMillis: Long get() = (clock() - started) / 1_000_000

    /** Opens and reads of a second or more are worth a diagnostics line. */
    val worthLogging: Boolean get() = initial || elapsedMillis >= 1_000

    fun fields(provider: String, direction: String, result: String): Map<String, String> {
        enter("end")
        fun ms(nanos: Long) = (nanos / 1_000_000).toString()
        return linkedMapOf(
            "provider" to provider, "direction" to direction, "initial" to initial.toString(), "result" to result,
            "totalMs" to elapsedMillis.toString(), "concurrent" to concurrent.toString(),
            "stages" to spans.entries.joinToString(",") { "${it.key}:${ms(it.value)}" },
            "pages" to pages.toString(), "busy" to busyRetries.toString(), "queuedMs" to ms(queued),
            "hostWaitMs" to ms(hostWait), "streamMs" to ms(stream), "hostReadBytes" to hostBytesRead.toString(),
            "records" to records.toString(), "frameBytes" to frameBytes.toString(),
        ) + hostTimings.mapValues { it.value.toString() }
    }

    private companion object {
        val HOST_FIELDS = mapOf("queueMs" to "hostQueueMs", "runMs" to "hostRunMs",
            "slices" to "hostSlices", "indexMs" to "hostIndexMs")
    }
}
