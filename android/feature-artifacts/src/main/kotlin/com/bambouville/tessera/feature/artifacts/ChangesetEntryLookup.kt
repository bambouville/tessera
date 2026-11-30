package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.ChangesetBytes
import com.bambouville.tessera.core.bridge.ChangesetRepository
import com.bambouville.tessera.core.bridge.SharedRedaction
import com.bambouville.tessera.design.ChangesetLocation
import com.bambouville.tessera.design.changesetDirectoryToken
import com.bambouville.tessera.files.ArtifactLiveFilesRegistry
import com.bambouville.tessera.files.ChangesetExec
import com.bambouville.tessera.files.ChangesetExecRegistry
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Production entry seam shared by Files and Agent Center, also exercised by the live gate.
 * Passive: neither route discovery nor execution can acquire a connection.
 */
class ChangesetEntryLookup(
    private val foreground: () -> Boolean,
    record: (String, Map<String, String>) -> Unit = { _, _ -> },
    private val route: (String) -> String = ChangesetExecRegistry::route,
    private val dispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.IO,
    private val exec: suspend (String, String, Int) -> com.bambouville.tessera.files.ChangesetExecResult? = ChangesetExecRegistry::run,
    private val routeIdentity: (String) -> String? = { host ->
        ChangesetExecRegistry.routeKey(host) ?: ArtifactLiveFilesRegistry.files(host)?.takeIf { it.hasLiveArtifactChannel }
            ?.let { "files:${System.identityHashCode(it)}:${it.artifactConnectionGeneration}" }
    },
) {
    private val diagnostics = ChangesetEntryDiagnostics(record)
    private data class Route(val host: String, val token: String)
    private data class Directory(val route: Route, val path: String)
    private data class Membership(val repository: ChangesetRepository, val checkedAt: Long)
    private class Summary {
        val gate = Mutex()
        var result: Result<ChangesetLocation>? = null
    }
    private class Burst {
        var readers = 0
        val summaries = mutableMapOf<String, Summary>()
    }
    private val lock = Any()
    private val memberships = LinkedHashMap<Directory, Membership>(16, 0.75f, true)
    private val bursts = mutableMapOf<Route, Burst>()
    fun updates(host: String, directory: String) = flow<ChangesetLocation?> {
        if (!directory.startsWith('/') && !directory.startsWith("tessera-changeset:")) { emit(null); return@flow }
        val start = System.nanoTime()
        var stage = "route"
        var usedRoute = route(host)
        val liveRoute = routeIdentity(host)?.let { Route(host, it) }
        val directoryKey = liveRoute?.let { Directory(it, directory) }
        fun record(reason: String, stderr: ByteArray = byteArrayOf()) = diagnostics.record(
            host, directory, if (reason == "no-route" || reason == "not-foreground") "route" else stage, reason, usedRoute, (System.nanoTime() - start) / 1_000_000, stderr)
        fun gate() {
            if (!foreground()) throw ChangesetReadFailure(reason = "not-foreground")
            usedRoute = route(host)
            if (usedRoute == "none" || (liveRoute != null && liveRoute.token != routeIdentity(host))) {
                throw ChangesetReadFailure(reason = "no-route")
            }
        }
        fun failed(failure: Exception) = record((failure as? ChangesetReadFailure)?.reason ?: failure.javaClass.simpleName,
            (failure as? ChangesetReadFailure)?.stderr ?: byteArrayOf())
        val reader = ChangesetReader(ChangesetExec { shell, bound -> gate(); exec(host, shell, bound).also { gate() } })
        val burst = liveRoute?.let { synchronized(lock) { bursts.getOrPut(it, ::Burst).also { it.readers++ } } }
        try {
            val cached = directoryKey?.let { key -> synchronized(lock) {
                memberships[key]?.takeIf { start - it.checkedAt < MEMBERSHIP_MAX_AGE_NANOS }
            } }
            val repository = try {
                gate()
                stage = "locate"
                cached?.repository ?: run {
                    val bytes = if (directory.startsWith("tessera-changeset:")) {
                        java.util.Base64.getDecoder().decode(directory.removePrefix("tessera-changeset:"))
                    } else directory.encodeToByteArray()
                    reader.locate(ChangesetBytes(bytes)).also { repo ->
                        if (directoryKey != null) synchronized(lock) {
                            memberships[directoryKey] = Membership(repo, System.nanoTime())
                            if (memberships.size > MAXIMUM_MEMBERSHIPS) memberships.remove(memberships.keys.first())
                        }
                    }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { failed(failure); emit(null); return@flow }
            val token = changesetDirectoryToken(repository.worktree.bytes)
            val found = ChangesetLocation(repository.worktree.text, repository.branch, -1, token)
            record("success")
            emit(found)
            stage = "summary"
            val result = try {
                val summary = burst?.let { synchronized(lock) { it.summaries.getOrPut(token, ::Summary) } } ?: Summary()
                summary.gate.withLock {
                    summary.result?.getOrThrow() ?: run {
                        val measured: Result<ChangesetLocation> = try {
                            // A checkout can change the branch while the directory still belongs here.
                            val fresh = if (cached != null) reader.locate(repository.worktree) else repository
                            check(fresh.worktree == repository.worktree) { "worktreeChanged" }
                            Result.success(found.copy(branch = fresh.branch, count = reader.entryCount(fresh)))
                        } catch (cancelled: CancellationException) { throw cancelled }
                        catch (failure: Exception) { Result.failure(failure) }
                        summary.result = measured
                        measured.getOrThrow()
                    }
                }.also { gate() }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (directoryKey != null) synchronized(lock) { memberships.remove(directoryKey) }
                failed(failure)
                return@flow
            }
            emit(result)
        } finally {
            if (liveRoute != null && burst != null) synchronized(lock) {
                if (--burst.readers == 0) bursts.remove(liveRoute)
            }
        }
    }.flowOn(dispatcher)

    private companion object {
        const val MAXIMUM_MEMBERSHIPS = 256
        const val MEMBERSHIP_MAX_AGE_NANOS = 30_000_000_000L
    }
}

/** Lifetime is the process-owned store, not a composition or poll. Raw keys never leave memory. */
internal class ChangesetEntryDiagnostics(private val record: (String, Map<String, String>) -> Unit) {
    companion object { const val MAXIMUM_SEEN = 256 }
    private val seen = LinkedHashSet<Triple<String, String, String>>()
    fun record(host: String, directory: String, stage: String, reason: String, route: String, elapsed: Long, stderr: ByteArray) {
        // A folder outside any repository is the ordinary answer, not a
        // failure (git runs with LC_ALL=C, so its message is stable).
        if (stage == "locate" && "not a git repository" in stderr.decodeToString()) return
        // Bounded like the store's other de-duplication: browsing many
        // folders must not grow memory or push older lines out of the log.
        if (!synchronized(seen) {
                seen.add(Triple(host, directory, reason)).also { while (seen.size > MAXIMUM_SEEN) seen.remove(seen.first()) }
            }) return
        // SharedRedaction scrubs credentials/endpoints, not paths. Scrub absolute
        // POSIX paths before taking the byte prefix (paths can contain spaces).
        val bytes = SharedRedaction.redact(stderr.decodeToString())
            .lineSequence().joinToString(" ") { it.replace(Regex("/.*"), "<path>") }.encodeToByteArray()
        var end = minOf(120, bytes.size)
        var safe: String
        while (true) {
            try { safe = bytes.decodeToString(0, end, throwOnInvalidSequence = true); break }
            catch (_: java.nio.charset.CharacterCodingException) { end-- }
        }
        record("changeset-entry", mapOf("stage" to stage, "reason" to reason, "route" to route,
            "elapsed-ms" to elapsed.toString(), "stderr" to safe))
    }
}
