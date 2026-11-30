package com.bambouville.tessera.security

import com.bambouville.tessera.core.bridge.SharedSSHAgent
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

class SSHAgentRequestLease internal constructor(internal val gate: SSHAgentApprovalGate, internal val owner: String, internal val deadlineNanos: Long) {
    internal val id: UUID = UUID.randomUUID()
    internal var job: Job? = null
    internal var requestJob: Job? = null
    internal var writeJob: Job? = null
    internal var abortWrite: (() -> Unit)? = null
    internal var failureWrite = false
    internal val revoked = CompletableDeferred<Unit>()
    internal var cancelled = false
    internal var released = false
    internal var hostIDs: Set<String> = emptySet()
    internal var keyIDs: Set<String> = emptySet()
    internal var authorityUnchanged: (suspend () -> Boolean)? = null
}

/** One owner prompt per device; admission includes decoded frames awaiting it. */
class SSHAgentApprovalGate(
    private val maximumPending: () -> Int = { SharedSSHAgent.limits().pendingSigns },
    private val timeoutMilliseconds: () -> Long = { SharedSSHAgent.limits().timeoutSeconds * 1000L },
) {
    private val lock = Any()
    private val prompts = Mutex()
    private val channels = linkedSetOf<UUID>()
    fun reserveChannel(): UUID? = synchronized(lock) {
        if (channels.size >= maximumPending()) null else UUID.randomUUID().also { channels += it }
    }
    fun releaseChannel(id: UUID) { synchronized(lock) { channels.remove(id) } }
    private val pending = linkedMapOf<UUID, SSHAgentRequestLease>()
    private val workers = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    fun reserve(owner: String): SSHAgentRequestLease? = synchronized(lock) {
        if (pending.size >= maximumPending()) null
        else SSHAgentRequestLease(this, owner, System.nanoTime() + timeoutMilliseconds() * 1_000_000L).also { pending[it.id] = it }
    }

    fun remainingMilliseconds(lease: SSHAgentRequestLease): Long =
        ((lease.deadlineNanos - System.nanoTime()) / 1_000_000L).coerceAtLeast(0)

    private fun active(lease: SSHAgentRequestLease): Boolean = synchronized(lock) {
        pending[lease.id] === lease && !lease.cancelled && !lease.released && lease.job?.isCancelled != true && lease.requestJob?.isCancelled != true && lease.writeJob?.isCancelled != true && remainingMilliseconds(lease) > 0
    }

    /** Atomically choose response versus cancellation; retain stalled OS work. */
    fun release(lease: SSHAgentRequestLease): Boolean = synchronized(lock) {
        val accepted = pending[lease.id] === lease && !lease.cancelled && !lease.released && lease.job?.isCancelled != true && lease.requestJob?.isCancelled != true && lease.writeJob?.isCancelled != true && remainingMilliseconds(lease) > 0
        lease.released = true
        if (!unfinished(lease)) pending.remove(lease.id)
        accepted
    }

    private fun unfinished(lease: SSHAgentRequestLease): Boolean =
        lease.job?.isCompleted == false || lease.requestJob?.isCompleted == false || lease.writeJob?.isCompleted == false

    fun isAuthorised(lease: SSHAgentRequestLease): Boolean = active(lease)

    /** A lease remains revocable until SSHJ has actually flushed the response. */
    suspend fun transmit(lease: SSHAgentRequestLease, abort: () -> Unit,
                         abortUnstarted: Boolean = true, write: () -> Unit): Boolean {
        val remaining = minOf(remainingMilliseconds(lease), 5_000L)
        if (remaining <= 0 || !active(lease)) { if (abortUnstarted) abort(); return false }
        val task = workers.async(start = CoroutineStart.LAZY) {
            runInterruptible(Dispatchers.IO) {
                if (!active(lease)) throw CancellationException("SSH agent reply revoked")
                write()
            }
        }
        val attached = synchronized(lock) {
            if (pending[lease.id] !== lease || lease.cancelled || lease.released || lease.writeJob != null) false
            else { lease.writeJob = task; lease.abortWrite = abort; true }
        }
        if (!attached) { if (abortUnstarted) abort(); task.cancel(); return false }
        task.invokeOnCompletion {
            synchronized(lock) { if (lease.released && !unfinished(lease)) pending.remove(lease.id) }
        }
        task.start()
        var success = false
        try {
            val delivered = withTimeoutOrNull(remaining) {
                select<Boolean> {
                    lease.revoked.onAwait { false }
                    task.onAwait { true }
                }
            } == true
            // Delivered: the connection must outlive this lease now. A client
            // that reads its reply and closes (ssh-add -L) cancels the lease
            // before release; that retires the channel, never the transport.
            success = delivered && synchronized(lock) { active(lease).also { if (it) lease.abortWrite = null } }
            return success
        } finally {
            if (!success) { abort(); cancelLease(lease) }
            task.cancel()
        }
    }

    /** Revocation can deny before transmission without granting signature authority.
     * The fixed frame retains the original admission, with its own drain deadline.
     */
    suspend fun transmitFailure(lease: SSHAgentRequestLease, abort: () -> Unit,
                                write: (ByteArray) -> Unit): Boolean {
        val task = workers.async(start = CoroutineStart.LAZY) {
            runInterruptible(Dispatchers.IO) { write(SharedSSHAgent.failure()) }
        }
        val attached = synchronized(lock) {
            if (pending[lease.id] !== lease || lease.released || lease.writeJob != null) false
            else { lease.failureWrite = true; lease.writeJob = task; lease.abortWrite = abort; true }
        }
        if (!attached) { task.cancel(); abort(); return false }
        task.invokeOnCompletion {
            synchronized(lock) { if (lease.released && !unfinished(lease)) pending.remove(lease.id) }
        }
        task.start()
        var delivered = false
        try {
            // The original revoked signal is already complete. Only delivery or
            // this bounded timeout decides a failure reply; it contains no key data.
            delivered = withTimeoutOrNull(5_000L) { task.await(); true } == true
            if (delivered) synchronized(lock) { lease.abortWrite = null }
            return delivered
        } finally {
            if (!delivered) abort()
            task.cancel()
        }
    }

    fun isFailureReplyInFlight(lease: SSHAgentRequestLease): Boolean = synchronized(lock) {
        pending[lease.id] === lease && !lease.released && lease.failureWrite && lease.writeJob?.isActive == true
    }

    private fun cancelLease(lease: SSHAgentRequestLease) {
        val cancellation = synchronized(lock) {
            lease.cancelled = true
            (if (lease.failureWrite) null else lease.abortWrite) to
                listOfNotNull(lease.job, lease.requestJob, lease.writeJob.takeUnless { lease.failureWrite })
        }
        SSHAgentDebugTrace.emit("revoked", lease)
        try { cancellation.first?.invoke() }
        finally {
            lease.revoked.complete(Unit)
            cancellation.second.forEach { it.cancel() }
        }
    }

    /** Also bounds metadata/Keystore reads before signing admission is used. */
    suspend fun <T> request(lease: SSHAgentRequestLease, operation: suspend () -> T): T? {
        val remaining = remainingMilliseconds(lease)
        if (remaining <= 0 || !active(lease)) return null
        val task = workers.async(start = CoroutineStart.LAZY) { operation() }
        val attached = synchronized(lock) {
            if (lease.gate !== this || pending[lease.id] !== lease || lease.cancelled || lease.released || lease.requestJob != null) false
            else { lease.requestJob = task; true }
        }
        if (!attached) { task.cancel(); return null }
        task.invokeOnCompletion {
            synchronized(lock) { if (lease.released && !unfinished(lease)) pending.remove(lease.id) }
        }
        task.start()
        return try {
            withTimeout(remaining) { task.await() }
        } catch (_: CancellationException) {
            null
        } finally {
            task.cancel()
        }
    }

    suspend fun <T> perform(owner: String, allowed: suspend () -> Boolean,
                            approve: suspend () -> Boolean, sign: suspend () -> T,
                            admission: SSHAgentRequestLease? = null): T? {
        val lease = admission ?: reserve(owner) ?: return null
        val remaining = remainingMilliseconds(lease)
        if (remaining <= 0) { if (admission == null) release(lease); return null }
        // An OS signer cannot be interrupted. Await it cancellably, retaining
        // its admission until it exits and discarding any late signature.
        val task = workers.async(start = CoroutineStart.LAZY) {
            prompts.withLock {
                if (!allowed() || !active(lease) || !currentCoroutineContext().isActive || !approve() ||
                    !allowed() || !active(lease) || !currentCoroutineContext().isActive) return@withLock null
                val result = sign()
                if (currentCoroutineContext().isActive && allowed() && active(lease)) result else null
            }
        }
        val attached = synchronized(lock) {
            if (lease.gate !== this || pending[lease.id] !== lease || lease.cancelled || lease.released || lease.job != null) false
            else { lease.job = task; true }
        }
        if (!attached) { task.cancel(); if (admission == null) release(lease); return null }
        task.invokeOnCompletion {
            synchronized(lock) { if (lease.released && !unfinished(lease)) pending.remove(lease.id) }
        }
        task.start()
        return try {
            withTimeout(remaining) { task.await() }
        } catch (_: CancellationException) {
            null
        } finally {
            task.cancel()
            if (admission == null) release(lease)
        }
    }

    fun watch(lease: SSHAgentRequestLease, hostIDs: Set<String>, keyIDs: Set<String>, unchanged: suspend () -> Boolean) {
        synchronized(lock) {
            if (pending[lease.id] === lease) {
                lease.hostIDs = hostIDs; lease.keyIDs = keyIDs; lease.authorityUnchanged = unchanged
            }
        }
    }
    suspend fun refreshAuthorities(owner: String) {
        val leases = synchronized(lock) { pending.values.filter { it.owner == owner || it.owner.startsWith("$owner/") }.toList() }
        for (lease in leases) {
            val unchanged = try { lease.authorityUnchanged?.invoke() != false }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { false }
            if (!unchanged) cancelLease(lease)
        }
    }
    fun cancelHost(hostID: String) {
        val leases = synchronized(lock) { pending.values.filter { hostID in it.hostIDs }.toList() }
        leases.forEach(::cancelLease)
    }
    fun cancelKey(keyID: String) {
        val leases = synchronized(lock) { pending.values.filter { keyID in it.keyIDs }.toList() }
        leases.forEach(::cancelLease)
    }
    private fun cancelMatching(matches: (String) -> Boolean) {
        val leases = synchronized(lock) { pending.values.filter { matches(it.owner) }.toList() }
        leases.forEach(::cancelLease)
    }
    fun cancel(owner: String) = cancelMatching { it == owner || it.startsWith("$owner/") }
    fun cancelAll() = cancelMatching { true }
    companion object { val shared = SSHAgentApprovalGate() }
}
