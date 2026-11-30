package com.bambouville.tessera.feature.session

import android.app.KeyguardManager
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.Lifecycle
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.core.bridge.SSHAgentPromptLine
import com.bambouville.tessera.core.bridge.SharedTmuxCommands
import com.bambouville.tessera.data.*
import com.bambouville.tessera.networking.*
import com.bambouville.tessera.security.AndroidKeystoreCredentialStore
import com.bambouville.tessera.security.SSHAgentDebugTrace
import android.os.SystemClock
import org.junit.AssumptionViolatedException
import org.junit.rules.TestRule
import org.junit.runners.model.Statement
import java.io.InputStream
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Base64
import java.util.Properties
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import org.junit.AfterClass
import org.junit.BeforeClass
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.rules.TestWatcher
import org.junit.runner.Description

/** Only this androidTest APK answers prompts; no release hook or environment switch. */
@RunWith(AndroidJUnit4::class)
class SSHAgentLiveInstrumentedTest {
    @Volatile private var proposedMarker: String? = null
    // The outermost rule observes failures from Compose teardown as well.
    @get:Rule(order = 0) val xmlSafety: TestRule = agentLiveXmlRule()
    @get:Rule(order = 1) val evidence: TestWatcher = agentLiveEvidenceRule({ proposedMarker }, ::commit)
    @get:Rule(order = 2) val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun tmuxReconnect() = runBlocking<Unit> {
        fixture { live -> live.tmuxReconnect(skipRC = false); stage("TESSERA_AGENT_FWD_TMUX_RECONNECT_OK") }
    }
    @Test fun tmuxRC() = runBlocking<Unit> {
        fixture { live -> live.tmuxReconnect(skipRC = true); stage("TESSERA_AGENT_FWD_TMUX_RC_OK") }
    }

    @Test fun list() = runBlocking<Unit> { run("list") }
    @Test fun signAndVerify() = runBlocking<Unit> { run("sign", prompts = 1, purpose = "sshSignature", peer = "file") }
    @Test fun onwardSSH() = runBlocking<Unit> { run("ssh", prompts = 1, purpose = "userAuthentication") }
    @Test fun gitOverSSH() = runBlocking<Unit> { run("git", prompts = 1, purpose = "userAuthentication") }
    @Test fun notAllowed() = runBlocking<Unit> { run("not_allowed") }
    @Test fun forwardingOff() = runBlocking<Unit> { run("off", enabled = false) }
    @Test fun fifthConnection() = runBlocking<Unit> { run("fifth") }
    @Test fun hostileUInt32() = runBlocking<Unit> { run("hostile_uint32") }
    @Test fun hostileOverCap() = runBlocking<Unit> { run("hostile_over_cap") }
    @Test fun byteAtATime() = runBlocking<Unit> { run("hostile_split") }
    @Test fun incompleteDeadline() = runBlocking<Unit> { run("hostile_incomplete") }
    @Test fun garbageAfterRequest() = runBlocking<Unit> { run("hostile_garbage") }

    @Test fun declinedThenApproved() = runBlocking<Unit> {
        fixture { live ->
            live.approve = false
            live.command("decline")
            live.assertUsable()
            live.approve = true
            live.command("sign")
            live.assertPrompts(2, "sshSignature", "file")
            stage("TESSERA_AGENT_FWD_DECLINED_OK")
        }
    }
    @Test fun heldApprovalKeepsOtherChannelTraffic() = runBlocking<Unit> {
        fixture { live ->
            live.holdPrompt = true
            coroutineScope {
                val signing = async { live.command("held") }
                try {
                    live.await("held approval", 15_000) { live.forwarding.prompt.value != null }
                    repeat(3) { index ->
                        delay(10_000)
                        assertNotNull("held approval unexpectedly dismissed", live.forwarding.prompt.value)
                        live.assertHeldTraffic(index)
                    }
                    requireNotNull(live.forwarding.prompt.value).decision.complete(false)
                    signing.await()
                    live.assertPrompts(1, "sshSignature", "file")
                    live.assertUsable()
                    stage("TESSERA_AGENT_FWD_HELD_TRAFFIC_OK")
                } finally { signing.cancel() }
            }
        }
    }

    @Test fun hostRevocation() = runBlocking<Unit> { revoke(host = true) }
    @Test fun keyRevocation() = runBlocking<Unit> { revoke(host = false) }

    private suspend fun revoke(host: Boolean) = fixture { live ->
        live.holdPrompt = true
        coroutineScope {
            val signing = async { live.command("pending") }
            try {
                live.await("pending approval", 15_000) { live.forwarding.prompt.value != null }
                if (host) live.disableHostForwarding()
                else live.identities.setAgentForwarding(live.allowedID, false)
                live.await("dismissed approval", 5_000) { live.forwarding.prompt.value == null }
                signing.await()
                live.command("revoked")
                live.assertUsable()
                live.assertPrompts(1, "sshSignature", "file")
                stage("TESSERA_AGENT_FWD_${if (host) "HOST" else "KEY"}_REVOKED_OK")
            } finally { signing.cancel() }
        }
    }

    private suspend fun run(mode: String, enabled: Boolean = true, prompts: Int = 0,
                            purpose: String? = null, peer: String? = null) = fixture(enabled) { live ->
        val output = live.command(mode)
        if (mode == "git" && output.contains("TESSERA_AGENT_REMOTE_GIT_SKIP missing=git")) {
            live.assertPrompts(0)
            stage("TESSERA_AGENT_FWD_GIT_SKIP")
        } else {
            val marker = "TESSERA_AGENT_FWD_${mode.uppercase()}_OK"
            assertTrue(agentLiveXmlSafe(output), output.contains("TESSERA_AGENT_REMOTE_${mode.uppercase()}_OK"))
            live.assertPrompts(prompts, purpose, peer ?: if (purpose == "userAuthentication") live.user else null)
            stage(marker)
        }
        live.assertUsable()
    }

    private suspend fun fixture(enabled: Boolean = true, body: suspend (Live) -> Unit) {
        assumeTrue("agent forwarding live lane is opt-in",
            InstrumentationRegistry.getArguments().getString("agentForwarding") == "1")
        val descriptor = InstrumentationRegistry.getInstrumentation().uiAutomation
            .executeShellCommand("cat /data/local/tmp/tessera-native-ssh-fixture.properties")
        val properties = ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input -> Properties().apply { load(input) } }
        val live = Live(properties, enabled)
        var failed: Throwable? = null
        try { live.connect(); body(live) } catch (failure: Throwable) { failed = failure }
        try { withContext(NonCancellable) { live.close() } }
        catch (cleanup: Throwable) { if (failed == null) failed = cleanup else failed.addSuppressed(cleanup) }
        failed?.let { throw it }
    }

    private inner class Live(private val properties: Properties, enabled: Boolean) {
        private fun required(name: String) = requireNotNull(properties.getProperty(name)?.takeIf { it.isNotBlank() }) {
            "missing live agent fixture $name"
        }
        private val address = required("stableHost")
        private val port = required("port").toInt()
        val user = required("user")
        private val helper = required("agentHelperBase64")
        private val runTag = UUID.randomUUID().toString()
        private val alias = "tessera-agent-live-v8-$runTag-allowed"
        private val deniedAlias = "tessera-agent-live-v8-$runTag-denied"
        lateinit var allowedID: String
            private set
        private var deniedID: String? = null
        private val password = String(Base64.getDecoder().decode(required("passwordBase64")))
        private val credentials = AndroidKeystoreCredentialStore()
        private val root = "/tmp/tessera-agent-live-android-${required("token")}-${UUID.randomUUID()}"
        private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        private val outputLock = Any()
        private var output = ""
        @Volatile private var lastSentLineBytes = 0
        @Volatile var approve = true
        @Volatile var holdPrompt = false
        private val seen = java.util.Collections.synchronizedList(mutableListOf<List<SSHAgentPromptLine>>())
        private var route: SshRouteOwner? = null
        private var terminal: SshTerminalConnection? = null
        private var tmux: SshTmuxConnection? = null
        private var tmuxName: String? = null
        private val socketKeyQuery get() = "tmux show-options -qv -t ${quote("=$tmuxName:")} @tessera_agent_socket"
        private var installed = false
        private var reader: AgentLivePTYReader? = null
        private val startedAt = SystemClock.elapsedRealtime()
        private val diagnosticCount = java.util.concurrent.atomic.AtomicInteger()
        private val ptyByteCount = java.util.concurrent.atomic.AtomicLong()
        private val lastByteLog = java.util.concurrent.atomic.AtomicLong()
        private var generation: SSHAgentSessionForwarding.Generation? = null
        private lateinit var host: SavedHost
        private val appContext = compose.activity.applicationContext
        private val hosts: HostRepository = AndroidHostRepository(appContext)
        val identities: IdentityRepository = AndroidIdentityRepository(appContext)
        lateinit var forwarding: SSHAgentSessionForwarding
            private set
        private lateinit var hops: List<SshRouteHop>
        private val hostEnabled = enabled

        suspend fun connect() {
            SSHAgentDebugTrace.observer = { event, request, value -> trace(event, request, value) }
            trace("case_start")
            recoverStaleKeys()
            // A run-owned Keystore key is offered by the real stored permission.
            // The fixture login itself continues to use the app password.
            val key = credentials.generateP256(alias, ownerAuthenticationRequired = false)
            val denied = credentials.generateP256(deniedAlias, ownerAuthenticationRequired = false)
            allowedID = identities.save("Live fixture allowed", CredentialKinds.ANDROID_KEYSTORE_P256, alias).id
            identities.setAgentForwarding(allowedID, true)
            deniedID = identities.save("Live fixture denied", CredentialKinds.ANDROID_KEYSTORE_P256, deniedAlias).id
            identities.setAgentForwarding(requireNotNull(deniedID), false)
            host = hosts.save(HostDraft(displayName = "Agent live fixture", hostname = address,
                port = port, username = user, agentForwarding = hostEnabled,
                notes = "tessera-agent-live-v8:$runTag"))
            hops = listOf(SshRouteHop(host.id, SshEndpoint(address, port), user, SshAuthentication.Password))
            forwarding = SSHAgentSessionForwarding(host, hosts, identities, credentials,
                presented = { true }, foreground = { compose.activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) })
            withContext(Dispatchers.Main.immediate) {
                forwarding.setDeviceReadiness {
                    compose.activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                        !compose.activity.getSystemService(KeyguardManager::class.java).isDeviceLocked
                }
            }
            scope.launch {
                // Substitute only the confirmation/BiometricPrompt step. All
                // production request/generation/authority gates still execute.
                forwarding.prompt.filterNotNull().collect { prompt ->
                    seen.add(prompt.lines)
                    if (!holdPrompt) prompt.decision.complete(approve)
                }
            }
            val bridge = forwarding.open(hops, UUID.randomUUID())
            generation = forwarding.currentGeneration()
            route = withTimeout(30_000) { AndroidSshBackend().openRoute(SshRouteRequest(hops),
                SshPasswordProvider { password.toCharArray() }, SshHostKeyPolicy { true }) }
            terminal = withTimeout(20_000) { requireNotNull(route).openTerminal(100, 30, agentForwarding = bridge) }
            startReader(requireNotNull(terminal).standardOutput)
            fun publicLine(blob: ByteArray) = "ecdsa-sha2-nistp256 ${Base64.getEncoder().encodeToString(blob)}\n"
            fingerprint = "SHA256:" + Base64.getEncoder().withoutPadding().encodeToString(MessageDigest.getInstance("SHA-256").digest(key.publicKeyBlob))
            installed = true
            shell("umask 077; mkdir ${quote(root)}", 5)
            upload(helper, "$root/helper.py")
            upload(base64(publicLine(key.publicKeyBlob)), "$root/allowed.pub")
            upload(base64(publicLine(denied.publicKeyBlob)), "$root/denied.pub")
            shell("for tool in python3 timeout base64 ssh-add ssh-keygen ssh; do command -v \"${'$'}tool\" >/dev/null || { printf 'TESSERA_AGENT_FWD_PREREQUISITE_MISSING tool=%s\\n' \"${'$'}tool\"; exit 1; }; done", 5)
            command("preflight")
        }
        private fun startReader(input: InputStream) {
            reader = AgentLivePTYReader(scope, input) { bytes, count ->
                val total = ptyByteCount.addAndGet(count.toLong())
                synchronized(outputLock) { output = (output + bytes.decodeToString(0, count)).takeLast(32 * 1024) }
                val now = SystemClock.elapsedRealtime()
                val previous = lastByteLog.get()
                if (now - previous >= 1000 && lastByteLog.compareAndSet(previous, now)) trace("pty_bytes", value = total)
            }
        }

        suspend fun tmuxReconnect(skipRC: Boolean) {
            val name = "tessera-agent-live-${UUID.randomUUID()}"
            tmuxName = name
            if (skipRC) auxiliary("(umask 077; set -C; printf '%s\\n' ${quote("# " + root)} > \"${'$'}HOME/.ssh/rc\")")
            // OpenSSH honours one auth-agent-req per connection (session.c
            // `called`), so a second forwarding channel on the setup route is
            // refused. Open tmux on its own route, exactly as production does.
            reader?.beginClose()
            terminal?.close()
            route?.close()
            reader?.awaitClosed()
            terminal = null
            route = withTimeout(30_000) { AndroidSshBackend().openRoute(SshRouteRequest(hops),
                SshPasswordProvider { password.toCharArray() }, SshHostKeyPolicy { true }) }
            openTmux(name)
            auxiliary("cp ${quote("$root/source")} ${quote("$root/initial-source")}")
            val oldPane = auxiliary("tmux list-panes -t ${quote("=$name")} -F '#{pane_id}'").trim()
            assertTrue(oldPane, oldPane.startsWith("%"))
            probePane(oldPane, skipRC)
            reader?.beginClose()
            tmux?.close()
            route?.close()
            reader?.awaitClosed()
            route = withTimeout(30_000) { AndroidSshBackend().openRoute(SshRouteRequest(hops),
                SshPasswordProvider { password.toCharArray() }, SshHostKeyPolicy { true }) }
            openTmux(name)
            assertEquals(oldPane, auxiliary("tmux list-panes -t ${quote("=$name")} -F '#{pane_id}'").trim())
            if (!skipRC) {
                val gone = "while [ -S \"${'$'}(cat ${quote("$root/initial-source")})\" ]; do sleep 0.05; done; printf gone"
                assertEquals("gone", auxiliary("timeout -k 2 10 sh -c ${quote(gone)}"))
            }
            probePane(oldPane, skipRC)
            if (!skipRC) {
                // A pane target needs `=name:`; a bare `=name` prints an empty line.
                val session = auxiliary("tmux display-message -p -t ${quote("=$name:")} '#{session_id}'").trim().removePrefix("$").toInt()
                val window = auxiliary("tmux display-message -p -t ${quote(oldPane)} '#{window_id}'").trim().removePrefix("@").toInt()
                val splitCommand = SharedTmuxCommands.splitPane(oldPane, true, false, session, window)
                val split = auxiliary("tmux $splitCommand -d -P -F '#{pane_id}'").trim()
                probePane(split, false)
                val newCommand = SharedTmuxCommands.newWindowAtEnd(target = "$$session", detached = true, printFormat = "#{pane_id}")
                val newPane = auxiliary("tmux $newCommand").trim()
                probePane(newPane, false)
            }
            assertPrompts(0)
        }

        private suspend fun openTmux(name: String) {
            val bridge = forwarding.open(hops, UUID.randomUUID())
            generation = forwarding.currentGeneration()
            synchronized(outputLock) { output = "" }
            tmux = withTimeout(20_000) { requireNotNull(route).openTmux(name, agentForwarding = bridge,
                commandTransform = { "printf %s \"${'$'}SSH_AUTH_SOCK\" > ${quote("$root/source")}; $it" }) }
            startReader(requireNotNull(tmux).standardOutput)
            await("control-mode attach", 15_000) { synchronized(outputLock) { output.contains("%session-changed ") } }
        }

        private suspend fun auxiliary(command: String): String {
            val transcript = withTimeout(20_000) { requireNotNull(route).executeBoundedCommand(command) }
            check(transcript.exitStatus == 0) { agentLiveXmlSafe(transcript.standardOutput + transcript.standardError) }
            return transcript.standardOutput
        }

        private suspend fun probePane(pane: String, skipRC: Boolean) {
            auxiliary("rm -f ${quote("$root/probe-status")}")
            val probe = if (skipRC) {
                "printf %s \"${'$'}SSH_AUTH_SOCK\" > ${quote("$root/pane-source")}; printf 0 > ${quote("$root/probe-status")}"
            } else {
                "test \"${'$'}SSH_AUTH_SOCK\" = \"${'$'}HOME/.ssh/ta-${'$'}($socketKeyQuery)\" && ssh-add -l > ${quote("$root/probe")} 2>&1; printf %s \"${'$'}?\" > ${quote("$root/probe-status")}"
            }
            auxiliary("tmux send-keys -t ${quote(pane)} -l ${quote(probe)}; tmux send-keys -t ${quote(pane)} Enter")
            val wait = "while [ ! -f ${quote("$root/probe-status")} ]; do sleep 0.05; done; cat ${quote("$root/probe-status")}"
            assertEquals("0", auxiliary("timeout -k 2 10 sh -c ${quote(wait)}").trim())
            if (skipRC) {
                val original = auxiliary("cat ${quote("$root/initial-source")}")
                val paneSource = auxiliary("cat ${quote("$root/pane-source")}")
                assertEquals(original, paneSource)
                assertTrue(auxiliary(socketKeyQuery).isBlank())
            } else {
                val listed = auxiliary("cat ${quote("$root/probe")}")
                assertTrue(agentLiveXmlSafe(listed), listed.contains(fingerprint))
            }
        }

        private fun cleanupSocketFixture(): String {
            val name = tmuxName ?: return ""
            var command = "key=\$($socketKeyQuery); link=\"\$HOME/.ssh/ta-\$key\"; " +
                "case \"\$key\" in ''|*[!0-9a-f]*) ;; *) if [ \"\${#key}\" = 32 ] && [ -L \"\$link\" ] " +
                "&& grep -Fqx \"\$(readlink \"\$link\")\" ${quote("$root/source")} ${quote("$root/initial-source")} 2>/dev/null; then rm -f \"\$link\"; fi ;; esac; "
            command += "tmux kill-session -t ${quote("=$name")} 2>/dev/null; "
            command += "if [ \"\$(cat \"\$HOME/.ssh/rc\" 2>/dev/null)\" = ${quote("# " + root)} ]; then rm -f \"\$HOME/.ssh/rc\"; fi; "
            return command
        }

        private var fingerprint = ""
        private suspend fun upload(base64: String, destination: String) {
            for (command in AgentLivePTYTransport.uploadCommands(base64, destination)) shell(command, 5)
        }
        suspend fun command(mode: String) = shell("python3 ${quote("$root/helper.py")} ${quote(mode)} --root ${quote(root)} --user ${quote(user)} --port $port --fingerprint ${quote(fingerprint)} --destination run-sshd", 90)
        private suspend fun shell(command: String, seconds: Int): String {
            val token = "TESSERA_DONE_${UUID.randomUUID().toString().replace("-", "")}"
            val line = AgentLivePTYTransport.line(command, seconds, token)
            reader?.checkHealthy()
            synchronized(outputLock) { output = "" }
            lastSentLineBytes = line.encodeToByteArray().size
            trace("pty_write", value = lastSentLineBytes.toLong())
            writePTY(line.encodeToByteArray())
            await("remote completion", (seconds + 5) * 1000L) { synchronized(outputLock) { AgentLivePTYTransport.exitStatus(output, token) != null } }
            return synchronized(outputLock) { output.also { check(AgentLivePTYTransport.exitStatus(it, token) == 0) { agentLiveXmlSafe(it) } } }
        }
        suspend fun assertUsable() {
            shell("printf 'TESSERA_SESSION_%s\\n' USABLE", 5)
            assertTrue("shell route disconnected", route?.isConnected == true)
        }
        suspend fun assertHeldTraffic(index: Int) {
            val echo = "TESSERA_HELD_${UUID.randomUUID()}"
            writePTY(echo.encodeToByteArray())
            await("PTY echo during approval", 5000) { synchronized(outputLock) { output.contains(echo) } }
            // Erase the unterminated canonical input; it must not become a
            // command after the foreground signer returns.
            writePTY(byteArrayOf(21))
            val auxiliary = scope.async {
                requireNotNull(route).executeBoundedCommand("timeout -k 2 5 printf TESSERA_AUX_OK")
            }
            val transcript = try { withTimeout(10_000) { auxiliary.await() } }
            catch (failure: TimeoutCancellationException) {
                route?.abortLiveTestRoute()
                forwarding.retire(generation)
                throw timeoutFailure("auxiliary channel during approval", failure)
            } finally { auxiliary.cancel() }
            check(transcript.exitStatus == 0 && transcript.standardOutput == "TESSERA_AUX_OK") {
                agentLiveXmlSafe("auxiliary channel failed: ${transcript.standardOutput} ${transcript.standardError}")
            }
            trace("held_traffic", value = index.toLong())
        }

        private suspend fun writePTY(bytes: ByteArray) {
            // A blocked SSHJ writer cannot be a child of its own deadline.
            val writing = scope.async { requireNotNull(terminal).write(bytes) }
            try { withTimeout(5_000) { writing.await() } }
            catch (failure: TimeoutCancellationException) {
                route?.abortLiveTestRoute()
                forwarding.retire(generation)
                throw timeoutFailure("PTY write", failure)
            } finally { writing.cancel() }
        }

        fun assertPrompts(count: Int, purpose: String? = null, peer: String? = null) {
            val prompts = synchronized(seen) { seen.toList() }
            assertEquals(agentLiveXmlSafe(prompts.toString()), count, prompts.size)
            for (lines in prompts) {
                assertEquals(listOf("host", "key", "hostClaim"), lines.map { it.kind })
                assertEquals(host.displayName, lines[0].name)
                assertEquals("$address:$port", lines[0].address)
                assertEquals("Live fixture allowed", lines[1].name)
                if (purpose != null) assertEquals(purpose, lines[2].purpose)
                if (peer != null) assertEquals(peer, lines[2].peerText)
            }
        }
        suspend fun await(label: String, milliseconds: Long, predicate: () -> Boolean) {
            try { withTimeout(milliseconds) { while (!predicate()) { reader?.checkHealthy(); delay(25) }; reader?.checkHealthy() } }
            catch (failure: TimeoutCancellationException) {
                throw timeoutFailure(label, failure)
            }
        }
        private fun timeoutFailure(label: String, failure: Throwable): AssertionError {
            val tail = synchronized(outputLock) { output.takeLast(2000) }
            return AssertionError("$label sentLineBytes=$lastSentLineBytes continuationPrompt=${AgentLivePTYTransport.continuationPrompt(tail)} ptyBytes=${ptyByteCount.get()}: ${agentLiveXmlSafe(tail)}", failure)
        }
        suspend fun disableHostForwarding() {
            hosts.save(HostDraft(id = host.id, displayName = host.displayName, hostname = host.hostname,
                port = host.port, username = host.username, notes = host.notes, agentForwarding = false))
        }

        private suspend fun recoverStaleKeys() {
            val owned = Regex("tessera-agent-live-v8-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-(allowed|denied)")
            val tag = Regex("tessera-agent-live-v8:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
            for (row in hosts.observeHosts().first()) if (tag.matches(row.notes.orEmpty())) hosts.delete(row.id)
            for (row in identities.observeIdentities().first()) {
                if (row.credentialKind == CredentialKinds.ANDROID_KEYSTORE_P256 && owned.matches(row.credentialReference)) {
                    identities.setAgentForwarding(row.id, false)
                    identities.delete(row.id)
                }
            }
            // Alias tagging survives a crash between generation and DB save.
            val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            for (old in keyStore.aliases().toList()) if (owned.matches(old)) credentials.delete(old)
        }

        private fun trace(event: String, request: Int = 0, value: Long = 0) {
            val count = diagnosticCount.incrementAndGet()
            if (count <= 256) Log.i("TesseraAgentFwd", "t_ms=${SystemClock.elapsedRealtime() - startedAt} event=$event request=$request value=$value thread=${Thread.currentThread().id}")
        }

        suspend fun close() {
            try {
                // Cleanup kills the tmux session, which ends its -CC stream.
                // That end is expected here, not a live-case failure.
                reader?.beginClose()
                if (installed) {
                    // A separate bounded helper connection cleans up even if the
                    // tested PTY was lost. It never requests agent forwarding.
                    val result = withTimeout(45_000) { AndroidSshBackend().executeRouteCommand(SshRouteRequest(hops),
                        cleanupSocketFixture() + "printf %s ${quote(helper)} | base64 -d | timeout -k 2 20 python3 - cleanup --root ${quote(root)}", SshPasswordProvider { password.toCharArray() }, SshHostKeyPolicy { true }) }
                    check(result.exitStatus == 0) { "agent fixture cleanup failed" }
                }
            } finally {
                reader?.beginClose()
                if (::forwarding.isInitialized) forwarding.retire(generation)
                scope.cancel()
                try { withContext(Dispatchers.IO) { terminal?.close(); tmux?.close(); route?.close() }; reader?.awaitClosed() }
                finally {
                    trace("case_close", value = ptyByteCount.get())
                    SSHAgentDebugTrace.observer = null
                    try {
                        if (::host.isInitialized) hosts.delete(host.id)
                        if (::allowedID.isInitialized) identities.delete(allowedID)
                        deniedID?.let { identities.delete(it) }
                    } finally { credentials.delete(alias); credentials.delete(deniedAlias) }
                }
            }
        }
    }

    private fun stage(marker: String) { proposedMarker = marker }

    companion object {
        private val markers = java.util.Collections.synchronizedSet(sortedSetOf<String>())
        private fun commit(marker: String) { markers.add(marker); Log.i("TesseraNativeSsh", marker) }
        @JvmStatic @BeforeClass fun resetEvidence() { markers.clear() }
        @JvmStatic @AfterClass fun summary() {
            Log.i("TesseraNativeSsh", "TESSERA_AGENT_FWD_SUMMARY platform=android markers=${synchronized(markers) { markers.joinToString(",") }}")
        }
        private fun base64(value: String) = Base64.getEncoder().encodeToString(value.encodeToByteArray())
        private fun quote(value: String) = "'" + value.replace("'", "'\\''") + "'"
    }
}


/** JUnit invokes succeeded only after the complete wrapped statement returns. */
internal fun agentLiveEvidenceRule(proposed: () -> String?, commit: (String) -> Unit): TestWatcher =
    object : TestWatcher() {
        override fun succeeded(description: Description) { proposed()?.let(commit) }
    }


/** Outermost: even a cleanup/Compose exception must be safe for JUnit XML. */
internal fun agentLiveXmlRule(): TestRule = TestRule { base, _ ->
    object : Statement() {
        override fun evaluate() {
            try { base.evaluate() }
            catch (skip: AssumptionViolatedException) { throw AssumptionViolatedException(agentLiveXmlSafe(skip.message.orEmpty())) }
            catch (failure: Throwable) { throw agentLiveSafeFailure(failure) }
        }
    }
}
