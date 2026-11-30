package com.bambouville.tessera.files

import com.bambouville.tessera.networking.sshExecFailureCode
import java.io.Closeable
import kotlinx.coroutines.sync.Semaphore
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Passive raw exec on a live session; Files supplies the held side SSH route for mosh. */
data class ChangesetExecResult(val stdout: ByteArray, val stderr: ByteArray, val exitStatus: Int?, val capped: Boolean = false)
fun interface ChangesetExec {
    suspend fun run(shell: String, maximumBytes: Int): ChangesetExecResult?
    suspend fun write(shell: String, maximumBytes: Int): ChangesetExecResult? = run(shell, maximumBytes)
}
object ChangesetExecRegistry {
    private data class Entry(val host: String, val live: () -> Boolean, val exec: ChangesetExec, val document: DocumentReviewExec?, val routeKey: () -> String?)
    private val entries = mutableListOf<Entry>()
    private class Lane {
        private val permits = Semaphore(3)
        // Only admission holds this gate for reads. A document holds it while
        // draining all permits, so documents cannot deadlock on partial drains
        // and later reads cannot overtake a waiting document.
        private val admission = Mutex()

        private val serialRoute = AtomicReference<String?>(null)

        private suspend fun <T> command(route: String, block: suspend () -> T): T {
            var acquired = 0
            try {
                admission.withLock {
                    permits.acquire(); acquired++
                    if (serialRoute.get() == route) {
                        repeat(2) { permits.acquire(); acquired++ }
                    }
                }
                return block()
            } finally { repeat(acquired) { permits.release() } }
        }

        suspend fun <T> run(route: String, readOnly: Boolean, block: suspend () -> T): T {
            val alreadySerial = serialRoute.get() == route
            try {
                return command(route) {
                    try { block() }
                    catch (failure: Exception) {
                        // OpenSSH can report a full session pool as CONNECT_FAILED.
                        if (readOnly && sshExecFailureCode(failure) in channelRefusals) serialRoute.set(route)
                        throw failure
                    }
                }
            } catch (failure: Exception) {
                if (alreadySerial || !readOnly || sshExecFailureCode(failure) !in channelRefusals) throw failure
                return command(route, block)
            }
        }

        suspend fun <T> document(block: suspend () -> T): T = admission.withLock {
            var acquired = 0
            try {
                repeat(3) { permits.acquire(); acquired++ }
                block()
            } finally { repeat(acquired) { permits.release() } }
        }
    }
    private val channelRefusals = setOf("OpenFailException:RESOURCE_SHORTAGE", "OpenFailException:CONNECT_FAILED")
    private val lanes = mutableMapOf<String, Lane>()
    private fun Entry.key() = "session:${System.identityHashCode(this)}:${routeKey()}"
    fun register(host: String, live: () -> Boolean, exec: ChangesetExec, document: DocumentReviewExec? = null, routeKey: () -> String? = { null }): Closeable {
        val entry = Entry(host, live, exec, document, routeKey)
        synchronized(entries) { entries += entry }
        return Closeable { synchronized(entries) { entries.remove(entry) } }
    }
    /** Passive identity of the exact raw-exec route; never acquires a connection. */
    fun routeKey(host: String): String? = synchronized(entries) {
        entries.lastOrNull { it.host == host && it.live() }?.key()
    }
    /** The route run() would use now; passive, including the held Files route. */
    fun route(host: String): String = when {
        synchronized(entries) { entries.any { it.host == host && it.live() } } -> "session"
        ArtifactLiveFilesRegistry.files(host)?.hasLiveArtifactChannel == true -> "files-channel"
        else -> "none"
    }
    suspend fun run(host: String, shell: String, maximumBytes: Int): ChangesetExecResult? =
        execute(host, shell, maximumBytes, readOnly = true)

    suspend fun write(host: String, shell: String, maximumBytes: Int): ChangesetExecResult? =
        execute(host, shell, maximumBytes, readOnly = false)

    private suspend fun execute(host: String, shell: String, maximumBytes: Int, readOnly: Boolean): ChangesetExecResult? {
        val lane = synchronized(entries) { lanes.getOrPut(host) { Lane() } }
        val source = synchronized(entries) { entries.lastOrNull { it.host == host && it.live() } }
        if (source != null) {
            val route = source.key()
            return lane.run(route, readOnly) {
                val current = synchronized(entries) { entries.lastOrNull { it.host == host && it.live() } }
                if (current !== source || source.key() != route) null
                else source.exec.run(shell, maximumBytes)?.takeIf { source.live() && source.key() == route }
            }
        }
        val files = ArtifactLiveFilesRegistry.files(host) ?: return null
        val generation = files.artifactConnectionGeneration
        return lane.run("files:${System.identityHashCode(files)}:$generation", readOnly) {
            if (files.artifactConnectionGeneration != generation || ArtifactLiveFilesRegistry.files(host) !== files) null
            else files.rawCommandOnLiveChannel(shell, maximumBytes)
        }
    }
    suspend fun document(host: String, shell: String, stdin: ByteArray?, maximumBytes: Int = 4096): ChangesetExecResult? {
        val lane = synchronized(entries) { lanes.getOrPut(host) { Lane() } }
        return lane.document {
            val source = synchronized(entries) { entries.lastOrNull { it.host == host && it.live() && it.document != null } }
            if (source != null) source.document!!.run(shell, maximumBytes, stdin)?.takeIf { source.live() }
            else ArtifactLiveFilesRegistry.files(host)?.documentReviewCommand(shell, maximumBytes, stdin)
        }
    }

    /** Passive identity of the exact route used by document reads and writes. */
    fun documentRouteKey(host: String): String? {
        val source = synchronized(entries) { entries.lastOrNull { it.host == host && it.live() && it.document != null } }
        if (source != null) return "session:${System.identityHashCode(source)}:${source.routeKey()}"
        val files = ArtifactLiveFilesRegistry.files(host) ?: return null
        return "files:${System.identityHashCode(files)}:${files.artifactConnectionGeneration}"
    }
}

/** Same held SSH route and admission lane; exact stdin, independent raw receipt. */
fun interface DocumentReviewExec { suspend fun run(shell: String, maximumBytes: Int, stdin: ByteArray?): ChangesetExecResult? }

/** Non-document scripts use POSIX stdin, independent of the account's login shell.
 * The raw API's 1 MiB stdin limit exceeds the shared command bound plus newline.
 * Keep this adapter out of document delivery and other raw command callers.
 */
object ChangesetShell {
    suspend fun run(script: String, maximumBytes: Int,
                    execute: suspend (String, Int, ByteArray?) -> ChangesetExecResult?): ChangesetExecResult? {
        require(script.encodeToByteArray().size <= com.bambouville.tessera.core.bridge.SharedChangesetReview.MAXIMUM_COMMAND_BYTES)
        return execute("/bin/sh -s", maximumBytes, (script + "\n").encodeToByteArray())
    }
}
