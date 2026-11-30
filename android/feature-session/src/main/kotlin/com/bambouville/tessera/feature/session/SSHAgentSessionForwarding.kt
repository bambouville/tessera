package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.data.*
import com.bambouville.tessera.networking.SSHAgentForwarding
import com.bambouville.tessera.networking.SshRouteHop
import com.bambouville.tessera.security.*
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*

internal data class AgentSignaturePrompt(
    val id: UUID, val lines: List<SSHAgentPromptLine>,
    val decision: CompletableDeferred<Boolean> = CompletableDeferred(),
)

/** The slot is installed before any suspension; late owners cannot consume replacements. */
internal class SSHAgentGenerationSlot<T> {
    @Volatile var current: T? = null
        private set
    @Synchronized fun replace(value: T): T? = current.also { current = value }
    @Synchronized fun take(expected: T?): T? {
        if (expected == null || current !== expected) return null
        return current.also { current = null }
    }
    suspend fun <R> replaceAndRead(value: T, retire: (T) -> Unit, read: suspend () -> R): R? {
        replace(value)?.let(retire)
        return try {
            val result = read()
            if (current === value) result else null
        } catch (failure: Throwable) { take(value)?.let(retire); throw failure }
    }
    @Synchronized fun install(expected: T, operation: () -> Unit): Boolean {
        if (current !== expected) return false
        operation()
        return true
    }
}

internal data class SSHAgentAuthorityKey(val id: String, val publicKey: ByteArray)

/** The production projection deliberately has no name, note or OS-hint input. */
internal fun projectSSHAgentAuthority(route: List<SavedHost>, identities: List<SavedIdentity>,
                                      publicKeys: List<SSHAgentAuthorityKey>, keyID: String?): List<List<String>>? {
    val host = route.lastOrNull() ?: return null
    if (!host.agentForwarding || host.transportKind != TransportKinds.SSH) return null
    val keys = identities.filter { row -> row.agentForwarding && row.credentialKind == CredentialKinds.ANDROID_KEYSTORE_P256 &&
        (keyID == null || row.id == keyID) && publicKeys.any { it.id == row.id } }.sortedBy { it.id }
    if (keyID != null && keys.isEmpty()) return null
    return buildList {
        for (hop in route) {
            val identity = identities.firstOrNull { it.id == hop.identityId }
            if (hop.identityId != null && identity == null) return null
            add(listOf(hop.id, hop.hostname, hop.port.toString(), hop.username, hop.transportKind,
                hop.identityId.orEmpty(), hop.jumpHostId.orEmpty(), identity?.credentialKind.orEmpty(),
                identity?.credentialReference.orEmpty()))
        }
        for (key in keys) {
            val publicKey = publicKeys.first { it.id == key.id }.publicKey
            add(listOf(key.id, key.credentialKind, key.credentialReference,
                java.util.Base64.getEncoder().encodeToString(publicKey)))
        }
    }
}

/** Device-local settings are reread for every request and after every approval. */
internal class SSHAgentSessionForwarding(
    private val host: SavedHost,
    private val hosts: HostRepository,
    private val identities: IdentityRepository,
    private val credentials: AndroidKeystoreCredentialStore,
    private val presented: () -> Boolean,
    private val foreground: () -> Boolean,
) {
    private val mutablePrompt = MutableStateFlow<AgentSignaturePrompt?>(null)
    val prompt = mutablePrompt.asStateFlow()
    private var ready: (() -> Boolean)? = null
    internal class Generation(val attemptID: UUID, val token: String = UUID.randomUUID().toString()) {
        var bridge: SSHAgentForwarding? = null
        var watch: Job? = null
    }
    private val generation = SSHAgentGenerationSlot<Generation>()
    private val owner: String? get() = generation.current?.token
    private val observedToken = java.util.concurrent.atomic.AtomicReference<String?>(null)

    fun currentGeneration(): Generation? = generation.current
    fun generationForAttempt(attemptID: UUID): Generation? = generation.current?.takeIf { it.attemptID == attemptID }
    fun setDeviceReadiness(provider: (() -> Boolean)?) { ready = provider; if (provider == null) cancel() }
    fun canPresent(): Boolean = ready?.invoke() == true && presented() && foreground()
    fun cancel() { owner?.let { SSHAgentApprovalGate.shared.cancel(it) } }
    fun retire(expected: Generation?) { generation.take(expected)?.let(::retireResources) }
    private fun retireResources(value: Generation) {
        observedToken.compareAndSet(value.token, null)
        SSHAgentApprovalGate.shared.cancel(value.token)
        value.watch?.cancel()
        value.bridge?.close()
    }

    suspend fun open(hops: List<SshRouteHop>, attemptID: UUID): SSHAgentForwarding? {
        val value = Generation(attemptID)
        try {
            val current = generation.replaceAndRead(value, ::retireResources) { hosts.host(host.id) }
            if (current == null || !current.agentForwarding || current.transportKind != TransportKinds.SSH) {
                retire(value)
                return null
            }
            val token = value.token
            val bridge = SSHAgentForwarding(token) { channelOwner, body, active, lease -> respond(token, hops, channelOwner, body, active, lease) }
            val watch = CoroutineScope(SupervisorJob() + Dispatchers.IO).launch(start = CoroutineStart.LAZY) {
                try {
                    combine(hosts.observeHosts(), identities.observeIdentities()) { _, _ -> Unit }.collect {
                        SSHAgentApprovalGate.shared.refreshAuthorities(token)
                    }
                } catch (_: Exception) {
                    // A failed store observer cannot authorize future requests.
                } finally {
                    observedToken.compareAndSet(token, null)
                    SSHAgentApprovalGate.shared.cancel(token)
                }
            }
            val installed = generation.install(value) {
                observedToken.set(token)
                value.bridge = bridge
                value.watch = watch
            }
            if (!installed) { watch.cancel(); bridge.close(); return null }
            watch.start()
            return bridge
        } catch (failure: Throwable) { retire(value); throw failure }
    }

    private data class Key(val row: SavedIdentity, val credential: StoredKeystoreCredential) {
        fun identity() = SSHAgentIdentity(row.id, credential.publicKeyBlob, row.displayName, row.agentForwarding)
    }
    private data class Snapshot(val host: SavedHost, val policy: SSHAgentPolicy, val keys: List<Key>,
                                val route: List<SavedHost>, val identities: List<SavedIdentity>) {
        fun authority(keyID: String?): List<List<String>>? = projectSSHAgentAuthority(route, identities,
            keys.map { SSHAgentAuthorityKey(it.row.id, it.credential.publicKeyBlob) }, keyID)
    }

    private suspend fun snapshot(token: String, hops: List<SshRouteHop>): Snapshot? = withContext(Dispatchers.IO) {
        if (owner != token || observedToken.get() != token) return@withContext null
        val route = hosts.resolveRoute(host.id)
        if (route.size != hops.size || route.zip(hops).any { (saved, frozen) ->
            saved.id != frozen.id || saved.hostname != frozen.endpoint.host ||
                saved.port != frozen.endpoint.port || saved.username != frozen.username
        }) return@withContext null
        val current = route.last()
        val rows = identities.observeIdentities().first()
        val keys = rows.filter { it.credentialKind == CredentialKinds.ANDROID_KEYSTORE_P256 && it.agentForwarding }
            .mapNotNull { row -> runCatching { Key(row, credentials.load(row.credentialReference)) }.getOrNull() }
        val unlockedAndResumed = withContext(Dispatchers.Main.immediate) { ready?.invoke() == true }
        Snapshot(current, SSHAgentPolicy(current.agentForwarding, current.transportKind == TransportKinds.SSH,
            owner == token, foreground(), unlockedAndResumed, presented()), keys, route, rows)
    }

    private suspend fun respond(token: String, hops: List<SshRouteHop>, channelOwner: String, body: ByteArray, active: () -> Boolean, lease: SSHAgentRequestLease): ByteArray {
        return try {
            if (!active()) return SharedSSHAgent.failure()
            val request = SharedSSHAgent.parse(body)
            if (request == SSHAgentRequest.Refused) return SharedSSHAgent.failure()
            val current = snapshot(token, hops) ?: return SharedSSHAgent.failure()
            suspend fun track(keyID: String?) {
                val baseline = current.authority(keyID)
                SSHAgentApprovalGate.shared.watch(lease, setOf(current.host.id),
                    current.keys.filter { keyID == null || it.row.id == keyID }.map { it.row.id }.toSet()) {
                    val fresh = snapshot(token, hops)
                    baseline != null && fresh != null && fresh.authority(keyID) == baseline
                }
                SSHAgentApprovalGate.shared.refreshAuthorities(channelOwner)
            }
            when (request) {
                SSHAgentRequest.Identities -> {
                    track(null)
                    SharedSSHAgent.identities(current.policy, current.keys.map { it.identity() })
                }
                is SSHAgentRequest.Sign -> {
                    if (SharedSSHAgent.refusal(current.policy, request, current.keys.map { it.identity() }, 0) != null)
                        return SharedSSHAgent.failure()
                    val key = current.keys.firstOrNull { it.credential.publicKeyBlob.contentEquals(request.publicKey) }
                        ?: return SharedSSHAgent.failure()
                    track(key.row.id)
                    suspend fun allowed(): Boolean {
                        if (!active()) return false
                        val fresh = snapshot(token, hops) ?: return false
                        return active() && fresh.authority(key.row.id) == current.authority(key.row.id) && fresh.keys.any { it.row.id == key.row.id && it.credential.publicKeyBlob.contentEquals(request.publicKey) } &&
                            SharedSSHAgent.refusal(fresh.policy, request, fresh.keys.map { it.identity() }, 0) == null
                    }
                    val signature = SSHAgentApprovalGate.shared.perform(channelOwner, ::allowed, approve = {
                        val prompt = AgentSignaturePrompt(UUID.randomUUID(), SharedSSHAgent.prompt(current.host.displayName,
                            "${current.host.hostname}:${current.host.port}", key.row.displayName, request))
                        mutablePrompt.value = prompt
                        SSHAgentDebugTrace.emit("prompt_shown", lease)
                        try {
                            prompt.decision.await().also { SSHAgentDebugTrace.emit("decision", lease, if (it) 1L else 0L) }
                        } catch (cancelled: CancellationException) {
                            SSHAgentDebugTrace.emit("decision", lease, -1L)
                            throw cancelled
                        } finally {
                            prompt.decision.cancel()
                            SSHAgentDebugTrace.emit("prompt_dismissed", lease)
                            withContext(NonCancellable + Dispatchers.Main.immediate) {
                                if (mutablePrompt.value === prompt) mutablePrompt.value = null
                            }
                        }
                    }, sign = {
                        val job = currentCoroutineContext().job
                        credentials.signer(key.credential) { _, _ -> job.isActive && owner == token }
                            .sign(UUID.randomUUID(), 0, request.data, SshSignatureAlgorithm.ECDSA_SHA2_NISTP256)
                    }, admission = lease) ?: return SharedSSHAgent.failure()
                    if (active() && allowed()) SharedSSHAgent.signature("ecdsa-sha2-nistp256", signature) else SharedSSHAgent.failure()
                }
                else -> SharedSSHAgent.failure()
            }
        } catch (_: Exception) { SharedSSHAgent.failure() }
    }
}
