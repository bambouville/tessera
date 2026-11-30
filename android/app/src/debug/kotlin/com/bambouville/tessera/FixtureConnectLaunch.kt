package com.bambouville.tessera

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.annotation.SuppressLint
import android.util.Log
import androidx.core.content.edit
import com.bambouville.tessera.data.HostDraft
import com.bambouville.tessera.data.HostRepository
import com.bambouville.tessera.data.HostTrustEvaluation
import com.bambouville.tessera.data.IdentityRepository
import com.bambouville.tessera.data.KnownHostKeys
import com.bambouville.tessera.data.KnownHostsRepository
import com.bambouville.tessera.data.SavedHost
import com.bambouville.tessera.data.TmuxModes
import com.bambouville.tessera.networking.DebugFixtureAuthentication
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext

/** One pending explicit launch, retained over Activity/Compose recreation. */
internal object FixtureConnectLaunch {
    private const val EXTRA = "tessera.fixture.connect.b64"
    val pending = MutableStateFlow<String?>(null)
    @Volatile private var configurations = emptyList<FixtureConnectConfiguration>()

    @Volatile private var pins: SharedPreferences? = null

    fun initialize(context: Context) {
        DebugFixtureAuthentication.initialize(context)
        pins = context.applicationContext.getSharedPreferences("debug_fixture_pending_pins", Context.MODE_PRIVATE)
    }

    private fun endpoint(host: String, port: Int) =
        com.bambouville.tessera.data.AndroidKnownHostsRepository.normalizeEndpoint(host, port)

    fun accept(intent: Intent?) {
        val encoded = intent?.getStringExtra(EXTRA) ?: return
        intent.removeExtra(EXTRA)
        val decoded = FixtureConnectConfiguration.decode(encoded)
        if (decoded.isEmpty()) return
        configurations = decoded
        // A fresh request token also permits an intentional identical am-start launch.
        pending.value = UUID.randomUUID().toString()
    }

    fun knownHosts(delegate: KnownHostsRepository): KnownHostsRepository =
        object : KnownHostsRepository by delegate {
            override suspend fun evaluate(hostname: String, port: Int, algorithm: String, canonicalKeyBlob: ByteArray): HostTrustEvaluation {
                val expected = configurations.firstOrNull {
                    endpoint(it.address, it.port) == endpoint(hostname, port)
                }?.hostKeySHA256 ?: pins?.getString(endpoint(hostname, port), null)
                    ?: return delegate.evaluate(hostname, port, algorithm, canonicalKeyBlob)
                val actual = KnownHostKeys.fingerprint(canonicalKeyBlob).removePrefix("SHA256:").trimEnd('=')
                if (actual != FixtureConnectConfiguration.normalizedFingerprint(expected)) {
                    return HostTrustEvaluation.Changed(canonicalKeyBlob.copyOf())
                }
                // The fingerprint becomes a real known-host record only after the
                // handshake supplies its public key. A mismatch never auto-trusts.
                delegate.trust(hostname, port, algorithm, canonicalKeyBlob)
                pins?.edit { remove(endpoint(hostname, port)) }
                return HostTrustEvaluation.Trusted
            }
        }

    suspend fun connect(request: String, hosts: HostRepository, identities: IdentityRepository, open: suspend (SavedHost) -> Boolean) {
        val values = configurations
        for ((index, config) in values.withIndex()) {
            // Names the step that failed in the error line (peer D-22/D-28: the bare
            // error could not tell a key parse from a storage or launch failure).
            var stage = "lookup"
            try {
                val host = withContext(Dispatchers.IO) {
                    val existing = hosts.observeHosts().first().firstOrNull { it.displayName == config.name }
                    val hostId = existing?.id ?: UUID.randomUUID().toString()
                    val hasCredential = config.privateKeyPEM != null || config.password != null
                    val identityName = "Fixture: " + config.name
                    val prior = identities.observeIdentities().first().firstOrNull { it.displayName == identityName }
                    val identityId = if (hasCredential) prior?.id ?: UUID.randomUUID().toString() else null
                    val draft = HostDraft(
                        id = hostId, displayName = config.name, hostname = config.address,
                        port = config.port, username = config.user, identityId = identityId,
                        transportKind = if (config.mode.startsWith("mosh")) "mosh" else "ssh",
                        tmuxMode = if (!config.usesTmux) TmuxModes.OFF
                            else if (config.tmuxSessionName.isNullOrEmpty()) TmuxModes.AUTOMATIC else TmuxModes.PINNED,
                        tmuxTarget = config.tmuxSessionName.takeIf { config.usesTmux },
                        startupSnippet = config.startDirectory?.let { "cd -- '" + it.replace("'", "'\\''") + "'" },
                        notes = existing?.notes, envVars = existing?.envVars,
                    )
                    // Reject invalid targets before staging any secret or identity.
                    stage = "host-validation"
                    com.bambouville.tessera.data.HostDraftValidator.normalize(draft)
                    stage = "credential-snapshot"
                    val previousCredential = DebugFixtureAuthentication.snapshot(hostId)
                    var identityWritten = false
                    try {
                        stage = "credential"
                        DebugFixtureAuthentication.save(hostId, config.password, config.privateKeyPEM)
                        if (identityId != null) {
                            stage = "identity"
                            identities.save(identityName, DebugFixtureAuthentication.CREDENTIAL_KIND, hostId, identityId)
                            identityWritten = true
                        }
                        stage = "host"
                        hosts.save(draft)
                    } catch (failure: Exception) {
                        // Cancellation also compensates before returning to Compose.
                        withContext(kotlinx.coroutines.NonCancellable) {
                            DebugFixtureAuthentication.restore(hostId, previousCredential)
                            if (identityWritten && identityId != null) {
                                if (prior == null) identities.delete(identityId)
                                else identities.save(prior.displayName, prior.credentialKind, prior.credentialReference, prior.id)
                            }
                        }
                        throw failure
                    }
                }
                // commit() is checked: a pin that did not persist must not connect.
                stage = "pin"
                @SuppressLint("UseKtx") val pinEditor = checkNotNull(pins).edit()
                val endpoint = endpoint(config.address, config.port)
                if (config.hostKeySHA256 == null) pinEditor.remove(endpoint)
                else pinEditor.putString(endpoint, config.hostKeySHA256)
                check(pinEditor.commit())
                stage = "launch"
                val result = if (FixtureConnectConfiguration.shouldConnect(config, index, values)) {
                    if (open(host)) "started" else "skipped"
                } else "skipped"
                log(config, result)
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { log(config, "error:configuration-storage-or-launch stage=$stage cause=${describe(failure, stage)}") }
        }
        pending.compareAndSet(request, null)
    }

    /** Exception classes, outermost first. Messages only outside the credential
     * steps: a key parser's message may quote the key. */
    private fun describe(failure: Throwable, stage: String): String {
        val chain = generateSequence(failure) { it.cause }.take(4).toList()
        val classes = chain.joinToString(">") { it.javaClass.name.substringAfterLast('.') }
        if (stage.startsWith("credential")) return classes
        val message = chain.last().message?.replace(Regex("\\s+"), " ")?.take(160)
        return if (message.isNullOrEmpty()) classes else "$classes \"$message\""
    }

    private fun log(config: FixtureConnectConfiguration, result: String) {
        Log.i("Tessera", "fixture-connect host=${config.name} mode=${config.mode} result=$result")
    }
}
